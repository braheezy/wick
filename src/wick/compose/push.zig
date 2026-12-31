// Docker Compose v5.8.1 pkg/compose/push.go. Never publish an inferred tag.
const std = @import("std");
const Ref = @import("../images/reference.zig").Ref;
const A = std.mem.Allocator;
const Str = []const u8;
const Config = @import("../runtime/registry.zig");
const Engine = @import("execute.zig").Engine;

pub const Options = struct {
    missing: bool = false,
    failures: bool = false,

    pub fn parse(self: *Options, a: A, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig"), dry: *bool, quiet: *bool) !void {
        var scanner = @import("../compat/parser.zig").Compose.init(.push, args).reportTo(diagnostic);
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                try selection.targets.put(a, token.value, .null);
                continue;
            };
            const enabled = std.mem.eql(u8, token.value, "true");
            switch (flag) {
                .@"include-deps" => selection.dependencies = enabled,
                .@"ignore-missing" => self.missing = enabled,
                .@"ignore-push-failures" => self.failures = enabled,
                .@"dry-run" => dry.* = enabled,
                .quiet => quiet.* = enabled,
                else => return error.Usage,
            }
        }
    }

    pub fn run(self: Options, a: A, services: std.json.ObjectMap, env: std.process.Environ, out: *std.Io.Writer, dry: bool, quiet: bool) !void {
        const targets = try plan(a, services, false);
        if (targets.count() == 0) return;
        if (dry) {
            for (targets.keys()) |name| try out.print("Would push {s}\n", .{name});
            return;
        }
        try self.upload(a, targets, env, if (quiet) null else out);
    }

    pub fn upload(self: Options, a: A, targets: std.json.ObjectMap, env: std.process.Environ, out: ?*std.Io.Writer) !void {
        if (targets.count() == 0) return;
        const host = env.getPosix("DOCKER_HOST") orelse try @import("../runtime/local.zig").manage(a, env, .start);
        const engine = try a.create(Engine);
        try engine.init(host, env);
        engine.response.receive_timeout_s = 300;
        var threaded = std.Io.Threaded.init(a, .{ .environ = env });
        defer threaded.deinit();
        const cfg = try Config.load(a, threaded.io(), env);
        for (targets.keys()) |name| {
            send(a, engine, cfg, name) catch |err| {
                if (self.missing and err == error.MissingLocalImage) continue;
                if (!self.failures) return err;
                std.log.warn("Push failed for {s} ({s})", .{ name, @errorName(err) });
                continue;
            };
            if (out) |writer| try writer.print("Pushed {s}\n", .{name});
        }
    }
};

fn add(a: A, targets: *std.json.ObjectMap, value: std.json.Value, publishing: bool) !void {
    if (value != .string) return error.InvalidReference;
    const ref = Ref.parseName(value.string) catch |err| {
        if (!publishing) return err;
        // BuildKit can export directly to registries outside Wick's local store.
        _ = try Ref.buildTag(a, value.string, true);
        return;
    };
    if (ref.pinned()) {
        if (publishing) return;
        return error.InvalidReference;
    }
    var buf: [224]u8 = undefined;
    try targets.put(a, try a.dupe(u8, try ref.label(&buf)), .null);
}

// Compose v5.8.1 internal/publish/publish.go preChecks and pkg/compose/push.go.
// Validate every build before contacting the Engine. The upstream push
// loop visits services only, even though jobs also need explicit images.
pub fn publication(a: A, project: std.json.Value) !std.json.ObjectMap {
    if (project.object.get("jobs")) |jobs| {
        for (jobs.object.values()) |job| {
            if (job.object.contains("build") and !job.object.contains("image")) return error.MissingImage;
        }
    }
    const services = project.object.get("services") orelse return .empty;
    return plan(a, services.object, true);
}

fn plan(a: A, services: std.json.ObjectMap, mandatory: bool) !std.json.ObjectMap {
    var targets: std.json.ObjectMap = .empty;
    for (services.values()) |item| {
        if (mandatory and !item.object.contains("image") and !item.object.contains("provider")) return error.MissingImage;
        const build = item.object.get("build") orelse continue;
        const name = item.object.get("image") orelse continue;
        if (build != .object and build != .string) return error.ExpectedBuild;
        try add(a, &targets, name, mandatory);
        if (build == .string) continue;
        const tags = build.object.get("tags") orelse continue;
        if (tags != .array or tags.array.items.len == 0 or tags.array.items.len >= 32) return error.InvalidBuildTags;
        for (tags.array.items) |tag| try add(a, &targets, tag, mandatory);
    }
    return targets;
}

fn send(a: A, engine: *Engine, cfg: Config, name: Str) !void {
    const ref = try Ref.parseName(name);
    const route = try std.fmt.allocPrint(a, "/images/{s}/push?tag={s}", .{ ref.name, ref.tag });
    const r = &engine.response;
    const fd = r.openWith(engine.path, "POST", route, "", 200, .{ .auth = try cfg.authHeader(ref) }) catch |err| {
        if (r.status == 404) return error.MissingLocalImage;
        return err;
    };
    defer _ = @import("c").close(fd);
    try r.finish(fd);
    var lines = std.mem.tokenizeAny(u8, r.data[0..r.len], "\r\n");
    var success = false;
    while (lines.next()) |line| {
        const msg = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        if (msg != .object or msg.object.contains("error") or msg.object.contains("errorDetail")) return error.PushFailed;
        success = success or msg.object.contains("status") or msg.object.contains("aux");
    }
    if (!success) return error.PushFailed;
}
