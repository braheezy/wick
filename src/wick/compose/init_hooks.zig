// Compose v5.8.1 pre_start and compose-go v2.17.0 loader/normalize.go.
// An init container is a one-off. It uses service aliases but skips
// published ports, health checks and restart policies.
const std = @import("std");
const execute = @import("execute.zig");
const model = @import("model.zig");
const plan = @import("plan.zig");
const wire = @import("wire.zig");
const anonymous = @import("anonymous.zig");
const A = std.mem.Allocator;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Engine = execute.Engine;

pub const Preview = struct {
    seen: [model.services_max]bool = @splat(false),

    pub fn describe(self: *Preview, services: Map, step: plan.Step, out: *std.Io.Writer) !void {
        if (step.action != .create and !(step.action == .start and step.id != null)) return;
        if (step.request) |req| if (req.owner.one_off_service != null) return;
        const index = services.getIndex(step.service) orelse return;
        const hooks = services.values()[index].object.get("pre_start") orelse return;
        for (hooks.array.items, 0..) |hook, i| {
            if (self.seen[index] and !hook.object.contains("per_replica")) continue;
            try out.print("pre_start {s}[{d}] step {d}\n", .{ step.service, step.number, i + 1 });
        }
        self.seen[index] = true;
    }
};

pub const State = struct {
    project: Map = .empty,
    seen: [model.services_max]bool = @splat(false),
    policy: ?@import("startup_pull.zig").Policy = null,

    pub fn before(self: *State, engine: *Engine, step: plan.Step) !void {
        const services = self.project.get("services") orelse return;
        const index = services.object.getIndex(step.service) orelse return;
        const parent = services.object.values()[index].object;
        const hooks = parent.get("pre_start") orelse return;
        for (hooks.array.items, 0..) |item, i| {
            if (self.seen[index] and !item.object.contains("per_replica")) continue;
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const project = try ephemeral(a, self.project, step.service, item.object);
            run(a, engine, project, services.object, step, self.policy) catch |err| {
                std.log.err("services.{s}.pre_start[{d}] failed for replica {d} ({s})", .{ step.service, i, step.number, @errorName(err) });
                return err;
            };
        }
        self.seen[index] = true;
    }
};

fn ephemeral(a: A, project: Map, key: Str, hook: Map) !Map {
    var init = try hook.clone(a);
    _ = init.orderedRemove("per_replica");
    if (init.contains("network_mode")) _ = init.orderedRemove("networks");
    if (!init.contains("image")) {
        try init.put(a, "image", .{ .string = try model.imageName(a, project, key) });
        try init.put(a, "pull_policy", .{ .string = "never" });
    }
    try @import("volumes_from.zig").inheritHook(a, &init, project.get("services").?.object, key);
    var services: Map = .empty;
    try services.put(a, key, .{ .object = init });
    var result = try project.clone(a);
    try result.put(a, "services", .{ .object = services });
    return result;
}

fn run(a: A, engine: *Engine, project: Map, providers: Map, parent: plan.Step, policy: ?@import("startup_pull.zig").Policy) !void {
    const key = parent.service;
    const name = try model.imageName(a, project, key);
    _ = try @import("../images/reference.zig").Ref.parseName(name);
    const snapshot = try engine.read(a, try std.mem.concat(a, u8, &.{ wire.images_query, name }));
    const init = project.get("services").?.object.get(key).?.object;
    try @import("volumes_from.zig").checkHookProviders(init, project.get("name").?.string, snapshot.containers);
    _ = try @import("image_mounts.zig").resolve(a, engine, project.get("services").?.object, policy);
    const recreate = plan.Recreate{
        .remove_one_off = false,
        .hook_providers = providers,
        .use_aliases = true,
    };
    var steps = try plan.reconcile(a, project, snapshot, .run, recreate, key);
    if (steps.len < 2 or steps[steps.len - 2].action != .create or steps[steps.len - 1].action != .start) return error.InvalidRunPlan;
    const image = snapshot.images[0];
    const missing = image.digest == null;
    const raw = if (init.get("pull_policy")) |v| v.string else "missing";
    const same = if (parent.request) |req| std.mem.eql(u8, req.image, name) else false;
    if (missing and (model.neverPull(init) or policy == .never or std.mem.eql(u8, raw, "build"))) return error.MissingImage;
    if (missing or (!same and policy != .never and (policy == .always or (policy == null and try @import("startup_pull.zig").due(raw, image)))))
        try engine.pull(name);
    if (snapshot.image_volumes) {
        const service = &project.get("services").?.object.values()[0].object;
        try @import("image_volumes.zig").hook(a, engine, service, name);
        steps = try plan.reconcile(a, project, snapshot, .run, recreate, key);
        if (steps.len < 2 or steps[steps.len - 2].action != .create or steps[steps.len - 1].action != .start) return error.InvalidRunPlan;
    }
    var request = steps[steps.len - 2].request.?;
    var warmed: Map = .empty;
    try @import("image_mounts.zig").warm(a, engine, request.mounts_list, &warmed);
    try anonymous.resolve(a, engine, &request, null, &.{parent}, snapshot);
    if (request.secrets.len != 0) try execute.resolveSecrets(a, &request, engine.env orelse return error.MissingEnvironment);
    defer if (request.sensitive_body) |bytes| @import("../container/runtime_secrets.zig").wipe(bytes);
    defer anonymous.cleanup(engine, request);
    const id = try engine.create(request);
    errdefer {
        const path = "/containers/" ++ id ++ "?force=1";
        _ = engine.response.request(engine.path, "DELETE", path, 204) catch |err| std.log.warn("init cleanup failed ({s})", .{@errorName(err)});
    }
    try engine.startContainer(&id, key, parent.number);
    try engine.wait(&id, key);
    try engine.mutate(.remove, &id, 0);
}

test "init hooks inherit inputs, override volumes and defer until start" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const yaml =
        \\services:
        \\  app:
        \\    image: alpine
        \\    environment: {A: original, B: inherited}
        \\    volumes: [cache:/cache, data:/data, /scratch]
        \\    pre_start:
        \\      - command: echo ready
        \\        environment: {A: override}
        \\        volumes: [other:/cache]
        \\      - command: echo replica
        \\        per_replica: true
        \\volumes: {cache: {}, data: {}, other: {}}
    ;
    const project = (try model.normalize(a, yaml, .{ .fallback = "demo", .scope = .lifecycle, .starting_existing = true })).object;
    const services = project.get("services").?.object;
    try t.expectEqual(1, services.count());
    const parent = services.get("app").?.object;
    const hook = parent.get("pre_start").?.array.items[0].object;
    const env = hook.get("environment").?.object;
    try t.expectEqualStrings("override", env.get("A").?.string);
    try t.expectEqualStrings("inherited", env.get("B").?.string);
    try t.expectEqualStrings("original", parent.get("environment").?.object.get("A").?.string);
    const init = try ephemeral(a, project, "app", hook);
    const service = init.get("services").?.object.get("app").?.object;
    const mounts = service.get("volumes").?.array.items;
    try t.expectEqual(3, mounts.len);
    try t.expectEqualStrings("other", mounts[0].object.get("source").?.string);
    try t.expectEqualStrings("data", mounts[1].object.get("source").?.string);
    try t.expectEqual(1, hook.get("volumes").?.array.items.len);
    var preview = Preview{};
    var out: std.Io.Writer.Allocating = .init(a);
    for (1..3) |number| try preview.describe(services, .{ .action = .start, .service = "app", .id = "id", .number = @intCast(number) }, &out.writer);
    try t.expectEqualStrings("pre_start app[1] step 1\npre_start app[1] step 2\npre_start app[2] step 2\n", out.written());
}

test "init containers reject nested workload controls" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    for ([_][]const u8{ "ports: [80]", "pre_start: []", "build: .", "per_replica: maybe" }) |field| {
        const yaml = try std.fmt.allocPrint(storage.allocator(), "services: {{web: {{image: x, pre_start: [{{{s}}}]}}}}", .{field});
        try std.testing.expectError(error.InvalidPreStart, model.normalize(storage.allocator(), yaml, .{ .fallback = "demo" }));
    }
}
