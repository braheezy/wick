// Docker Compose v5.8.1 cmd/compose/pull.go and pkg/compose/pull.go.
// Selection happens before I/O. Build-only services have no registry name.
const std = @import("std");
const Allocator = std.mem.Allocator;
const pulls = @import("pulls.zig");
const wire = @import("wire.zig");
const Ref = @import("../images/reference.zig").Ref;
const Selection = @import("profiles.zig").Selection;
const eq = std.mem.eql;
const Policy = enum { always, missing };

pub const Options = struct {
    push: ?@import("push.zig").Options = null,
    preview: bool = false,
    quiet: bool = false,
    progress_mode: ?[]const u8 = null,
    skip_build: bool = false,
    legacy_no_parallel: bool = false,
    legacy_parallel: bool = false,
    ignore_errors: bool = false,
    policy: ?Policy = null,
    dry: bool = false,

    pub fn parse(self: *Options, arena: Allocator, args: []const [:0]const u8, selection: *Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        selection.mode = .pull;
        selection.dependencies = false;
        if (self.push) |*push| return push.parse(arena, args, selection, diagnostic, &self.dry, &self.quiet);
        var scanner = @import("../compat/parser.zig").Compose.init(.pull, args).reportTo(diagnostic);
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                try selection.targets.put(arena, token.value, .null);
                continue;
            };
            switch (flag) {
                .preview => self.preview = eq(u8, token.value, "true"),
                .progress => self.progress_mode = token.value,
                .@"include-deps" => selection.dependencies = eq(u8, token.value, "true"),
                .@"ignore-buildable" => self.skip_build = eq(u8, token.value, "true"),
                .@"no-parallel" => self.legacy_no_parallel = true,
                .parallel => self.legacy_parallel = true,
                .@"ignore-pull-failures" => self.ignore_errors = eq(u8, token.value, "true"),
                .@"dry-run" => self.dry = eq(u8, token.value, "true"),
                .quiet => self.quiet = eq(u8, token.value, "true"),
                .policy => self.policy = std.meta.stringToEnum(Policy, token.value) orelse return error.Usage,
                else => return error.NotYetSupported,
            }
        }
    }

    // cmd/compose/pull.go PreRunE warns once whenever the hidden flag is supplied.
    pub fn warnDeprecated(self: Options) void {
        if (self.legacy_no_parallel) {
            std.log.warn("option '--no-parallel' is DEPRECATED and will be ignored.", .{});
        }
        if (self.legacy_parallel) {
            std.log.warn("option '--parallel' is DEPRECATED and will be ignored.", .{});
        }
    }

    fn images(self: Options, arena: Allocator, services: std.json.ObjectMap) !std.json.ObjectMap {
        var result: std.json.ObjectMap = .empty;
        for (services.values()) |item| {
            const service = item.object;
            const image = service.get("image") orelse continue;
            if (self.skip_build and service.contains("build")) continue;
            const policy = service.get("pull_policy");
            if (self.policy == null and policy != null and
                (eq(u8, policy.?.string, "never") or eq(u8, policy.?.string, "build"))) continue;
            const ref = try Ref.parseName(image.string);
            // Compose v5.8.1 pkg/compose/pull.go shouldPullImage treats
            // explicit pulls as due even inside a timed refresh window.
            const effective = self.policy orelse if (policy != null and eq(u8, policy.?.string, "missing"))
                Policy.missing
            else
                Policy.always;
            const missing = effective == .missing and !eq(u8, ref.tag, "latest");
            const entry = try result.getOrPut(arena, image.string);
            if (!entry.found_existing or !missing) entry.value_ptr.* = .{ .bool = missing };
        }
        return result;
    }

    pub fn run(self: Options, arena: Allocator, services: std.json.ObjectMap, env: std.process.Environ, width: u8, out: *std.Io.Writer) !void {
        if (self.push) |push| return push.run(arena, services, env, out, self.dry, self.quiet);
        const targets = try self.images(arena, services);
        if (targets.count() == 0) return;
        if (self.dry) {
            for (targets.keys()) |name| try out.print("Would pull {s}\n", .{name});
            return;
        }
        const host = env.getPosix("DOCKER_HOST") orelse try @import("../runtime/local.zig").manage(arena, env, .start);
        const engine = try arena.create(@import("execute.zig").Engine);
        try engine.init(host, env);
        var query: [wire.query_max]u8 = undefined;
        var writer = std.Io.Writer.fixed(&query);
        try writer.writeAll(wire.images_query);
        for (targets.keys(), 0..) |name, i| {
            if (i != 0) try writer.writeByte(',');
            try writer.writeAll(name);
        }
        const snapshot = try engine.read(arena, writer.buffered());
        const jobs = try arena.alloc(pulls.Job, snapshot.images.len);
        var count: usize = 0;
        for (snapshot.images, targets.values()) |image, missing| {
            const progress = @import("../progress/report.zig");
            if (missing.bool and image.digest != null) {
                progress.start("cache", image.name, 1).done();
                continue;
            }
            jobs[count] = .{ .image = image.name };
            count += 1;
        }
        try pulls.run(engine, jobs[0..count], width, self.ignore_errors);
    }
};

test "explicit pulls bypass service refresh windows unless policy missing overrides them" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try @import("model.zig").normalize(arena,
        \\services:
        \\  app: {image: alpine:3, pull_policy: every_2d}
        \\  db: {image: busybox:1, pull_policy: if_not_present}
    , .{ .fallback = "demo" });
    const services = project.object.get("services").?.object;
    const normal = try (Options{}).images(arena, services);
    try t.expect(!normal.get("alpine:3").?.bool);
    try t.expect(normal.get("busybox:1").?.bool);
    const forced = try (Options{ .policy = .missing }).images(arena, services);
    try t.expect(forced.get("alpine:3").?.bool);
}
