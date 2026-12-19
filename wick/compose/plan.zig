// Compose-spec 2109aa20513b6aa60c40c994b7b1496911734187 05-services.md,
// depends_on. Order the operations, without pinning dependent container IDs.
// Everything in a plan borrows the command arena until apply returns.
const std = @import("std");
const wire = @import("wire.zig");
const model = @import("model.zig");
const mounts = @import("../mount.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const Command = enum { up, down, stop, restart, ps, plan, build };
pub const Action = enum { pull, keep, wait, healthy, restart, stop, remove, create, start };
pub const Step = struct {
    action: Action,
    service: Str,
    id: ?Str = null,
    request: ?Request = null,
    grace_s: u8 = @import("lifecycle.zig").default_s,
};

pub const Request = struct {
    route: Str,
    image: Str,
    body: Str,
    owner: wire.Owner,
    dependencies: []const Str,
    mounted: bool,
    secrets: []const @import("../secret_source.zig").Source = &.{},
    sensitive_body: ?[]u8 = null,
};

const Budget = struct {
    count: usize = 0,
    foreign_network: bool = false,
    published: bool = false,
    bound: bool = false,
};

fn find(snapshot: wire.Snapshot, project: Str, service: Str) !?wire.Container {
    var result: ?wire.Container = null;
    for (snapshot.containers) |container| {
        const owner = container.owner orelse continue;
        if (eq(u8, owner.project, project) and eq(u8, owner.service, service)) {
            if (result != null) return error.AmbiguousService;
            result = container;
        }
    }
    return result;
}

pub fn validate(snapshot: wire.Snapshot) !void {
    if (snapshot.capacity == 0 or snapshot.capacity > wire.slots) return error.InvalidCapacity;
    if (snapshot.containers.len > snapshot.capacity or snapshot.images.len > wire.slots) {
        return error.InvalidSnapshot;
    }
    for (snapshot.containers, 0..) |container, i| {
        if (container.id.len != 64) return error.InvalidId;
        for (container.id) |byte| if (!std.ascii.isHex(byte)) return error.InvalidId;
        if (container.owner) |owner| {
            _ = try wire.Identity.init(owner, container.name);
        }
        for (snapshot.containers[0..i]) |other| {
            if (eq(u8, container.id, other.id)) return error.DuplicateId;
        }
    }
}

pub fn build(
    arena: Allocator,
    project: Map,
    snapshot: wire.Snapshot,
    command: Command,
) ![]Step {
    return reconcile(arena, project, snapshot, command, false);
}

pub fn reconcile(arena: std.mem.Allocator, project: Map, snapshot: wire.Snapshot, command: Command, force: bool) ![]Step {
    try validate(snapshot);
    const name = project.get("name").?.string;
    const services = project.get("services").?.object;
    const indices = try model.order(services);
    const order = indices[0..services.count()];
    var budget = Budget{};
    for (snapshot.containers) |container| {
        const own = if (container.owner) |o| eq(u8, o.project, name) else false;
        if (own and services.contains(container.owner.?.service)) continue;
        budget.count += 1;
        if (!own and container.private) budget.foreign_network = true;
        if (container.published) budget.published = true;
        if (container.bound) budget.bound = true;
    }
    const starting = command == .up or command == .plan;
    if (starting and services.count() + budget.count > snapshot.capacity) {
        return error.InsufficientServiceSlots;
    }

    var steps: std.ArrayList(Step) = .empty;
    var teardown: std.ArrayList(Step) = .empty;
    var startup: std.ArrayList(Step) = .empty;
    var checked: [model.services_max]bool = @splat(false);
    var waited: [model.services_max]bool = @splat(false);
    for (order, 0..) |index, pos| {
        const key = services.keys()[index];
        const current = try find(snapshot, name, key);
        const service = services.values()[index].object;
        const lifecycle = @import("lifecycle.zig");
        const grace_s = if (service.get("stop_grace_period")) |v|
            try lifecycle.seconds(v.string[0 .. v.string.len - 1])
        else
            lifecycle.default_s;
        if (command == .stop or command == .restart) {
            const old = current orelse continue;
            if (old.state != .running) continue;
            const list = if (command == .stop) &teardown else &startup;
            try list.append(arena, .{
                .service = key,
                .id = old.id,
                .grace_s = grace_s,
                .action = if (command == .stop) .stop else .restart,
            });
            continue;
        }
        if (starting) {
            if (service.get("depends_on")) |deps| {
                for (deps.object.keys(), deps.object.values()) |dep, options| {
                    const dep_index = services.getIndex(dep).?;
                    const condition = options.object.get("condition").?.string;
                    if (eq(u8, condition, "service_healthy")) {
                        if (!checked[dep_index]) {
                            try startup.append(arena, .{ .action = .healthy, .service = dep });
                        }
                        checked[dep_index] = true;
                        continue;
                    }
                    if (waited[dep_index] or !eq(u8, condition, "service_completed_successfully")) continue;
                    try startup.append(arena, .{ .action = .wait, .service = dep });
                    waited[dep_index] = true;
                }
            }
            const request = try prepare(arena, .{
                .project = project,
                .key = key,
                .service = services.values()[index].object,
                .snapshot = snapshot,
            }, &budget);
            for (order[0..pos]) |previous| {
                if (std.ascii.eqlIgnoreCase(key, services.keys()[previous])) {
                    return error.DuplicateDNSName;
                }
            }
            const local = for (snapshot.images) |image| {
                if (eq(u8, image.name, request.image)) break image.digest;
            } else return error.MissingImageStatus;
            if (local == null) {
                for (steps.items) |pull| {
                    if (eq(u8, pull.request.?.image, request.image)) break;
                } else {
                    try steps.append(arena, .{
                        .service = key,
                        .action = .pull,
                        .request = request,
                    });
                }
            }
            if (current) |old| {
                const same = local != null and old.digest != null and
                    eq(u8, local.?, old.digest.?);
                const unchanged = eq(u8, old.owner.?.hash, request.owner.hash);
                if (!force and same and old.state == .running and unchanged) {
                    try startup.append(arena, .{ .service = key, .action = .keep, .id = old.id });
                    continue;
                }
            }
            try startup.append(arena, .{ .service = key, .action = .create, .request = request, .grace_s = grace_s });
            try startup.append(arena, .{ .service = key, .action = .start });
        }
        if (current) |old| {
            // Reverse the entire list below, including each stop/remove pair.
            try teardown.append(arena, .{ .service = key, .action = .remove, .id = old.id });
            if (old.state == .running) {
                try teardown.append(arena, .{ .service = key, .action = .stop, .id = old.id, .grace_s = grace_s });
            }
        }
    }
    std.mem.reverse(Step, teardown.items);
    try steps.appendSlice(arena, teardown.items);
    try steps.appendSlice(arena, startup.items);
    return steps.items;
}

const Input = struct {
    project: Map,
    key: Str,
    service: Map,
    snapshot: wire.Snapshot,
};

// Engine API v1.52 ContainerCreate. Hash the effective request in fixed field
// order, excluding dependency order, project metadata and YAML spelling.
fn prepare(arena: Allocator, in: Input, budget: *Budget) !Request {
    const service = in.service;
    const name = in.project.get("name").?.string;
    const image = try model.imageName(arena, in.project, in.key);
    const private = service.contains("networks");
    if (private and budget.foreign_network) return error.NetworkInUse;
    const cwd = if (service.get("working_dir")) |v| v.string else "";
    if (cwd.len > 256) return error.InvalidWorkingDirectory;
    const cmd = service.get("command").?;
    const entry = service.get("entrypoint").?;
    const argc = if (cmd == .array) cmd.array.items.len else 0;
    const prefix = if (entry == .array) entry.array.items.len else 0;
    if (argc + prefix > 32) return error.TooManyArguments;
    if (argc + prefix == 0 and entry != .null) return error.EmptyCommand;
    const env = try environment(arena, service.get("environment"));
    const bindings = try ports(arena, in, budget);
    const volumes = try mount(arena, in, budget);
    const Config = struct {
        Image: Str,
        Cmd: Value,
        Entrypoint: Value,
        Env: []const Str,
        WorkingDir: Str,
        HostConfig: struct {
            NetworkMode: Str,
            PortBindings: ?Value,
            Mounts: []const mounts.Mount,
        },
        WickCompose: ?wire.Owner = null,
        // Preserve the original create bytes and hashes for projects
        // without explicit checks. Health settings participate in both.
        fn encode(self: @This(), allocator: Allocator, probe: ?Str) !Str {
            const body = try std.json.Stringify.valueAlloc(allocator, self, .{});
            const json = probe orelse return body;
            std.debug.assert(body[body.len - 1] == '}');
            return std.fmt.allocPrint(allocator, "{s},\"Healthcheck\":{s}}}", .{ body[0 .. body.len - 1], json });
        }
    };
    var config = Config{
        .Image = image,
        .Cmd = cmd,
        .Entrypoint = entry,
        .Env = env,
        .WorkingDir = cwd,
        .HostConfig = .{
            .NetworkMode = if (private) @as(Str, "wick") else "none",
            .PortBindings = bindings,
            .Mounts = volumes,
        },
    };
    const probe = if (service.get("healthcheck")) |v|
        try std.json.Stringify.valueAlloc(arena, try @import("healthcheck.zig").config(arena, v.object), .{})
    else
        null;
    const bytes = try config.encode(arena, probe);
    if (bytes.len > 8192) return error.ServiceTooLarge;
    var digest: [32]u8 = undefined;
    const runtime = @import("../runtime_secrets.zig");
    var grants: [runtime.limit]@import("../secret_source.zig").Source = undefined;
    const definitions = in.project.get("secrets") orelse Value{ .object = .empty };
    const inputs = try @import("secrets.zig").runtimeSources(service, definitions.object, &grants);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(bytes);
    if (inputs.len != 0) {
        if (!in.snapshot.runtime_secrets) return error.RuntimeSecretsUnavailable;
        if (service.contains("secrets") and volumes.len != 0 and runtime.conflicts(volumes[0].Target)) return error.SecretMountConflict;
        // Source descriptors only. Rotation is explicit via --force-recreate.
        hash.update(try std.json.Stringify.valueAlloc(arena, inputs, .{}));
    }
    hash.final(&digest);
    const owner = wire.Owner{
        .project = name,
        .service = in.key,
        .hash = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower)),
    };
    var buffer: [64]u8 = undefined;
    const container_name = try owner.name(&buffer);
    for (in.snapshot.containers) |other| {
        if (!std.ascii.eqlIgnoreCase(container_name, other.name)) continue;
        const existing = other.owner orelse return error.NameInUse;
        if (!eq(u8, existing.project, name) or !eq(u8, existing.service, in.key)) {
            return error.NameInUse;
        }
    }
    config.WickCompose = owner;
    return .{
        .owner = owner,
        .dependencies = if (service.get("depends_on")) |deps| deps.object.keys() else &.{},
        .mounted = volumes.len != 0,
        .secrets = try arena.dupe(@import("../secret_source.zig").Source, inputs),
        .image = image,
        .route = try std.fmt.allocPrint(arena, "/create?name={s}", .{container_name}),
        .body = try config.encode(arena, probe),
    };
}

fn environment(arena: Allocator, value: ?Value) ![]const Str {
    const map = (value orelse return &.{}).object;
    if (map.count() > 64) return error.TooManyVariables;
    const env = try arena.alloc(Str, map.count());
    for (map.keys(), map.values(), env) |key, v, *entry| {
        if (std.mem.findScalar(u8, key, '=') != null) return error.InvalidEnvironment;
        entry.* = if (v == .null) key else try std.fmt.allocPrint(arena, "{s}={s}", .{ key, v.string });
    }
    std.mem.sort(Str, env, {}, struct {
        fn less(_: void, a: Str, b: Str) bool {
            // Apply removals before additions so a full image environment
            // can trade one variable for another at the 64-entry limit.
            const remove_a = std.mem.findScalar(u8, a, '=') == null;
            const remove_b = std.mem.findScalar(u8, b, '=') == null;
            if (remove_a != remove_b) return remove_a;
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return env;
}

fn ports(arena: Allocator, in: Input, budget: *Budget) !?Value {
    const values = in.service.get("ports") orelse return null;
    if (!in.snapshot.publish or !in.service.contains("networks")) return error.NoPublisher;
    if (values.array.items.len != 1 or budget.published) return error.PublisherInUse;
    budget.published = true;
    const port = values.array.items[0].object;
    const ip = port.get("host_ip") orelse return error.ExplicitLoopbackRequired;
    const key = try std.fmt.allocPrint(arena, "{d}/tcp", .{port.get("target").?.integer});
    var binding: Map = .empty;
    try binding.put(arena, "HostIp", ip);
    try binding.put(arena, "HostPort", port.get("published").?);
    var list = std.json.Array.init(arena);
    try list.append(.{ .object = binding });
    var bindings: Map = .empty;
    try bindings.put(arena, key, .{ .array = list });
    return .{ .object = bindings };
}

fn mount(arena: Allocator, in: Input, budget: *Budget) ![]const mounts.Mount {
    const values = in.service.get("volumes") orelse return &.{};
    if (values.array.items.len != 1) return error.OneMountPerService;
    const m = values.array.items[0].object;
    const source = m.get("source").?.string;
    const ro = m.contains("read_only");
    const bind = m.contains("bind");
    if (bind) {
        const path = in.snapshot.export_path orelse return error.NoExport;
        if (!eq(u8, path, source)) return error.NoExport;
        if (!ro and !in.snapshot.writable) return error.ReadOnlyProject;
        if (budget.bound) return error.ProjectInUse;
        budget.bound = true;
    } else if (!in.snapshot.volumes) return error.NoVolumeDisk;
    const resolved = if (bind)
        source
    else
        in.project.get("volumes").?.object.get(source).?.object.get("name").?.string;
    const target = m.get("target").?.string;
    const named = mounts.Named{ .name = if (bind) "project" else resolved, .target = target };
    try named.validate();
    const result = try arena.alloc(mounts.Mount, 1);
    result[0] = .{
        .Source = resolved,
        .Target = target,
        .ReadOnly = ro,
        .Type = m.get("type").?.string,
    };
    return result;
}

test "plan deduplicates pulls, retains equivalent settings and detects changed image contents" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  web: {image: alpine, depends_on: [db]}
        \\  db: {image: alpine, environment: {B: two, A: one}}
    , .{ .fallback = "test" });
    var images = [_]wire.Image{.{ .name = "alpine", .digest = null }};
    var snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &images,
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    snapshot.capacity = 1;
    try std.testing.expectError(error.InsufficientServiceSlots, build(
        arena,
        project.object,
        snapshot,
        .up,
    ));
    snapshot.capacity = 2;
    const steps = try build(arena, project.object, snapshot, .up);
    try std.testing.expectEqual(5, steps.len);
    try std.testing.expectEqual(Action.pull, steps[0].action);
    try std.testing.expectEqualStrings("db", steps[1].service);
    try std.testing.expectEqualStrings("web", steps[3].service);

    const id: [64]u8 = @splat('a');
    const digest: [64]u8 = @splat('b');
    const db = wire.Container{
        .id = &id,
        .name = "test-db-1",
        .owner = steps[1].request.?.owner,
        .state = .running,
        .digest = &digest,
        .private = true,
        .published = false,
        .bound = false,
    };
    snapshot.containers = &.{db};
    images[0].digest = &digest;
    const reordered = try model.normalize(arena,
        \\services: {db: {environment: [A=one, B=two], image: alpine}}
    , .{ .fallback = "test" });
    const kept = try build(arena, reordered.object, snapshot, .up);
    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqual(Action.keep, kept[0].action);
    images[0].digest = &id;
    const changed = try build(arena, reordered.object, snapshot, .up);
    try std.testing.expectEqual(4, changed.len);
    try std.testing.expectEqual(Action.stop, changed[0].action);
    try std.testing.expectEqualStrings(&id, changed[0].id.?);
    try std.testing.expectEqual(Action.remove, changed[1].action);
    try std.testing.expectEqual(Action.create, changed[2].action);
    try std.testing.expectEqual(Action.start, changed[3].action);

    const other = try model.normalize(arena,
        \\services: {db: {image: alpine}}
    , .{ .fallback = "other" });
    try std.testing.expectError(error.NetworkInUse, build(arena, other.object, snapshot, .up));
    try std.testing.expectEqual(0, (try build(arena, other.object, snapshot, .down)).len);
}

test "reject invalid capabilities and untrusted IDs before any mutations" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = true,
        .export_path = "/safe",
        .writable = false,
    };
    const cases = [_]struct { Str, anyerror }{
        .{ "ports: ['8080:80']", error.ExplicitLoopbackRequired },
        .{ "volumes: ['/safe:/data']", error.ReadOnlyProject },
        .{ "volumes: ['/other:/data:ro']", error.NoExport },
        .{ "volumes: ['/safe:/../data:ro']", error.InvalidVolumeTarget },
    };
    for (cases) |case| {
        const yaml = try std.fmt.allocPrint(arena, "services: {{app: {{image: alpine, {s}}}}}", .{
            case[0],
        });
        const project = try model.normalize(arena, yaml, .{ .fallback = "test" });
        try std.testing.expectError(case[1], build(arena, project.object, snapshot, .up));
    }
    var bad = snapshot;
    bad.containers = &.{.{
        .name = "x",
        .id = "x/stop",
        .owner = null,
        .digest = null,
        .state = .created,
        .private = false,
        .published = false,
        .bound = false,
    }};
    try std.testing.expectError(error.InvalidId, validate(bad));
}

test "scalar commands and long dependencies reconcile like equivalent lists" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const scalar = try model.normalize(arena,
        \\services:
        \\  api:
        \\    image: alpine
        \\    command: >-
        \\      'echo "$$MESSAGE"'
        \\    entrypoint: sh -ec
        \\    depends_on: {db: {condition: service_started, restart: false}}
        \\  db: {image: alpine, command: sleep 30}
    , .{ .fallback = "demo" });
    const list = try model.normalize(arena,
        \\services:
        \\  api:
        \\    image: alpine
        \\    command: ['echo "$$MESSAGE"']
        \\    entrypoint: [sh, -ec]
        \\    depends_on: [db]
        \\  db: {image: alpine, command: [sleep, "30"]}
    , .{ .fallback = "demo" });
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const first = try build(arena, scalar.object, snapshot, .up);
    const second = try build(arena, list.object, snapshot, .up);
    try std.testing.expectEqualStrings("db", first[1].service);
    try std.testing.expectEqualStrings(first[1].request.?.body, second[1].request.?.body);
    const api = first[3].request.?;
    try std.testing.expectEqualStrings("db", api.dependencies[0]);
    try std.testing.expectEqualStrings(api.body, second[3].request.?.body);
    const request = try std.json.parseFromSliceLeaky(Value, arena, api.body, .{});
    try std.testing.expectEqualStrings("echo \"$MESSAGE\"", request.object.get("Cmd").?.array.items[0].string);
}

test "a shared completion barrier separates a job from both consumers" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  api: {image: alpine, depends_on: {job: {condition: service_completed_successfully}}}
        \\  job: {image: alpine, stop_grace_period: 3000ms}
        \\  web: {image: alpine, depends_on: {job: {condition: service_completed_successfully}}}
    , .{ .fallback = "test" });
    const snapshot = wire.Snapshot{
        .capacity = 3,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const steps = try build(arena, project.object, snapshot, .up);
    const expected = [_]Action{ .pull, .create, .start, .wait, .create, .start, .create, .start };
    try t.expectEqual(expected.len, steps.len);
    for (steps, expected) |step, action| try t.expectEqual(action, step.action);
    try t.expectEqualStrings("job", steps[3].service);
    try t.expectEqual(3, steps[1].grace_s);
    try t.expectEqual(10, steps[4].grace_s);
}
