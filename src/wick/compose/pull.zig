// Docker Compose v5.8.1 cmd/compose/pull.go and pkg/compose/pull.go.
// Selection happens before I/O. Build-only services have no registry name.
const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");
const Ref = @import("../images/reference.zig").Ref;
const Selection = @import("profiles.zig").Selection;
const eq = std.mem.eql;
const Policy = enum { always, missing };

pub const Options = struct {
    quiet: bool = false,
    skip_build: bool = false,
    ignore_errors: bool = false,
    policy: ?Policy = null,
    dry: bool = false,

    pub fn parse(self: *Options, arena: Allocator, args: []const [:0]const u8, selection: *Selection) !void {
        selection.mode = .pull;
        selection.dependencies = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(u8, arg, "--include-deps")) {
                selection.dependencies = true;
            } else if (eq(u8, arg, "--ignore-buildable")) {
                self.skip_build = true;
            } else if (eq(u8, arg, "--ignore-pull-failures")) {
                self.ignore_errors = true;
            } else if (eq(u8, arg, "--dry-run")) {
                self.dry = true;
            } else if (eq(u8, arg, "--quiet") or eq(u8, arg, "-q")) {
                self.quiet = true;
            } else if (eq(u8, arg, "--policy") or std.mem.startsWith(u8, arg, "--policy=")) {
                const value = std.mem.cutPrefix(u8, arg, "--policy=") orelse blk: {
                    i += 1;
                    if (i == args.len) return error.Usage;
                    break :blk args[i];
                };
                self.policy = std.meta.stringToEnum(Policy, value) orelse return error.Usage;
            } else {
                if (std.mem.startsWith(u8, arg, "-")) return error.Usage;
                try selection.targets.put(arena, arg, .null);
            }
        }
    }

    fn images(self: Options, arena: Allocator, services: std.json.ObjectMap) !std.json.ObjectMap {
        var result: std.json.ObjectMap = .empty;
        for (services.values()) |item| {
            const service = item.object;
            const image = service.get("image") orelse continue;
            if (self.skip_build and service.contains("build")) continue;
            const policy = service.get("pull_policy");
            if (self.policy == null and policy != null and !eq(u8, policy.?.string, "missing")) continue;
            const ref = try Ref.parseName(image.string);
            const effective = self.policy orelse if (policy != null) Policy.missing else Policy.always;
            const missing = effective == .missing and !eq(u8, ref.tag, "latest");
            const entry = try result.getOrPut(arena, image.string);
            if (!entry.found_existing or !missing) entry.value_ptr.* = .{ .bool = missing };
        }
        return result;
    }

    pub fn run(self: Options, arena: Allocator, services: std.json.ObjectMap, env: std.process.Environ, out: *std.Io.Writer) !void {
        const targets = try self.images(arena, services);
        if (targets.count() == 0) return;
        if (self.dry) {
            for (targets.keys()) |name| try out.print("Would pull {s}\n", .{name});
            return;
        }
        const host = env.getPosix("DOCKER_HOST") orelse try @import("../runtime/local.zig").manage(arena, env, .start);
        var engine = try @import("execute.zig").Engine.init(host, env);
        var query: [wire.query_max]u8 = undefined;
        var writer = std.Io.Writer.fixed(&query);
        try writer.writeAll(wire.images_query);
        for (targets.keys(), 0..) |name, i| {
            if (i != 0) try writer.writeByte(',');
            try writer.writeAll(name);
        }
        const snapshot = try engine.read(arena, writer.buffered());
        for (snapshot.images, targets.values()) |image, missing| {
            const progress = @import("../progress/report.zig");
            if (missing.bool and image.digest != null) {
                progress.start("cache", image.name, 1).done();
                continue;
            }
            const task = progress.start("image", image.name, 1);
            engine.pull(image.name) catch |err| {
                task.fail(err);
                if (!self.ignore_errors) return err;
                std.debug.print("wick compose: {s}: {s}\n", .{ image.name, @errorName(err) });
                continue;
            };
            task.done();
        }
    }
};
