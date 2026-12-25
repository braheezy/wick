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
    progress_mode: ?[]const u8 = null,
    skip_build: bool = false,
    ignore_errors: bool = false,
    policy: ?Policy = null,
    dry: bool = false,

    pub fn parse(self: *Options, arena: Allocator, args: []const [:0]const u8, selection: *Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        selection.mode = .pull;
        selection.dependencies = false;
        var scanner = @import("../compat/parser.zig").Compose.init(.pull, args).reportTo(diagnostic);
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                try selection.targets.put(arena, token.value, .null);
                continue;
            };
            switch (flag) {
                .progress => {
                    if (self.progress_mode != null) return error.Usage;
                    self.progress_mode = token.value;
                },
                .@"include-deps" => selection.dependencies = true,
                .@"ignore-buildable" => self.skip_build = true,
                .@"ignore-pull-failures" => self.ignore_errors = true,
                .@"dry-run" => self.dry = true,
                .quiet => self.quiet = true,
                .policy => self.policy = std.meta.stringToEnum(Policy, token.value) orelse return error.Usage,
                else => return error.NotYetSupported,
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
