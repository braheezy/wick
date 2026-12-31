// Docker Compose v5.8.1 cmd/compose/config.go and pkg/compose/resolve.go.
// Resolve service image references once for full config or a lock override.
const std = @import("std");
const c = @import("c");
const Ref = @import("../images/reference.zig").Ref;
const registry = @import("../runtime/registry.zig");
const client = @import("../client.zig");
const Map = std.json.ObjectMap;
const Str = []const u8;
const A = std.mem.Allocator;
const Options = struct {
    json: bool,
    interpolate: bool,
    quiet: bool,
    path: Str,
};

fn collect(a: A, references: *std.ArrayList(*std.json.Value), container: Map, mounts: bool) !void {
    if (container.getPtr("image")) |value| {
        if (value.* != .string) return error.InvalidReference;
        if (value.string.len != 0) try references.append(a, value);
    }
    if (!mounts) return;
    const list = container.get("volumes") orelse return;
    for (list.array.items) |item| {
        if (!@import("image_mounts.zig").matches(item)) continue;
        const source = item.object.getPtr("source") orelse return error.InvalidVolumeSource;
        if (source.* != .string or source.string.len == 0) return error.InvalidVolumeSource;
        try references.append(a, source);
    }
}

pub fn warnHooks(project: std.json.Value) void {
    const services = project.object.get("services") orelse return;
    for (services.object.keys(), services.object.values()) |name, service| {
        const hooks = service.object.get("pre_start") orelse continue;
        for (hooks.array.items) |hook| {
            const image = hook.object.get("image") orelse continue;
            if (image.string.len == 0) continue;
            std.log.warn("service {f} has pre_start images omitted by --lock-image-digests. Use --resolve-image-digests to pin them.", .{std.zig.fmtString(name)});
            break;
        }
    }
}

pub fn resolveProject(a: A, project: std.json.Value, environ: std.process.Environ, raw: bool) !void {
    var cache: Map = .empty;
    var socket: ?Str = null;
    var threaded = std.Io.Threaded.init(a, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    var config: ?registry = null;
    var references: std.ArrayList(*std.json.Value) = .empty;
    for ([_]Str{ "services", "jobs" }) |section| {
        const entries = project.object.get(section) orelse continue;
        for (entries.object.values()) |entry| {
            try collect(a, &references, entry.object, true);
            const hooks = entry.object.get("pre_start") orelse continue;
            // Compose v5.8.1 cmd/compose/config.go resolveServiceImageDigests
            // folds hook images, but only parent volume sources, into raw output.
            for (hooks.array.items) |hook| try collect(a, &references, hook.object, !raw);
        }
    }
    for (references.items) |value| {
        const canonical = try canonicalName(a, value.string);
        const cached = try cache.getOrPut(a, canonical);
        if (!cached.found_existing) {
            const locked = if (std.mem.indexOfScalar(u8, canonical, '@') != null)
                canonical
            else blk: {
                if (socket == null) {
                    const host = environ.getPosix("DOCKER_HOST") orelse
                        try @import("../runtime/local.zig").manage(a, environ, .start);
                    if (!std.mem.startsWith(u8, host, "unix:///"))
                        return error.ExpectedWickSocket;
                    socket = host["unix://".len..];
                    config = try registry.load(a, io, environ);
                }
                break :blk try resolve(a, config.?, socket.?, canonical);
            };
            cached.value_ptr.* = .{ .string = locked };
        }
        value.* = cached.value_ptr.*;
    }
}

pub fn renderLock(a: A, project: std.json.Value, options: Options, out: *std.Io.Writer) !void {
    if (options.quiet) return;
    var lock: Map = .empty;
    if (options.json and options.interpolate) try lock.put(a, "name", .{ .string = "" });
    for ([_]Str{ "services", "jobs" }) |section| {
        const entries = project.object.get(section) orelse continue;
        var rows: Map = .empty;
        for (entries.object.keys(), entries.object.values()) |name, item| {
            var entry: Map = .empty;
            if (item.object.get("image")) |value| try entry.put(a, "image", value);
            if (item.object.get("volumes")) |list| {
                var selected = std.json.Array.init(a);
                for (list.array.items) |mount| {
                    if (@import("image_mounts.zig").matches(mount)) try selected.append(mount);
                }
                if (selected.items.len != 0) try entry.put(a, "volumes", .{ .array = selected });
            }
            if (options.json and options.interpolate) {
                try entry.put(a, "command", .null);
                try entry.put(a, "entrypoint", .null);
            }
            try rows.put(a, name, .{ .object = entry });
        }
        try lock.put(a, section, .{ .object = rows });
    }
    var buffered: std.Io.Writer.Allocating = .init(a);
    const writer = if (options.path.len == 0) out else &buffered.writer;
    if (options.json) {
        try std.json.Stringify.value(std.json.Value{ .object = lock }, .{ .whitespace = .indent_2 }, writer);
        try writer.writeByte('\n');
    } else {
        for (lock.keys(), lock.values()) |section, rows| try renderSection(section, rows.object, writer);
    }
    if (options.path.len != 0) try std.Io.Dir.cwd().writeFile(
        std.Io.Threaded.global_single_threaded.io(),
        .{
            .sub_path = options.path,
            .data = buffered.written(),
            .flags = .{ .permissions = .fromMode(0o644) },
        },
    );
}

fn canonicalName(a: A, raw: Str) !Str {
    const ref = try Ref.parseName(raw);
    const domain: Str = if (ref.gitlab()) "" else "docker.io/";
    const prefix = ref.prefix();
    if (ref.pinned()) return std.fmt.allocPrint(a, "{s}{s}{s}@{s}", .{
        domain, prefix, ref.name, ref.tag,
    });
    return std.fmt.allocPrint(a, "{s}{s}{s}:{s}", .{ domain, prefix, ref.name, ref.tag });
}

fn resolve(a: A, config: registry, socket: Str, name: Str) !Str {
    const ref = try Ref.parseName(name);
    const header = try config.authHeader(ref);
    const route = try std.fmt.allocPrint(a, "/distribution/{s}/json", .{name});
    var response = client.Response{ .receive_timeout_s = 150 };
    const fd = try response.openWith(socket, "GET", route, "", 200, .{ .auth = header });
    defer _ = c.close(fd);
    try response.finish(fd);
    const parsed = try std.json.parseFromSliceLeaky(struct {
        Descriptor: struct { digest: Str },
    }, a, response.data[0..response.len], .{ .ignore_unknown_fields = true });
    _ = try @import("../images/reference.zig").key(parsed.Descriptor.digest);
    return std.fmt.allocPrint(a, "{s}@{s}", .{ name, parsed.Descriptor.digest });
}

fn renderSection(section: Str, lock: Map, out: *std.Io.Writer) !void {
    try out.writeAll(section);
    if (lock.count() == 0) return out.writeAll(": {}\n");
    try out.writeAll(":\n");
    for (lock.keys(), lock.values()) |name, entry| {
        try out.writeAll("  ");
        try std.json.Stringify.value(name, .{}, out);
        if (entry.object.contains("volumes")) {
            try out.writeAll(": ");
            try std.json.Stringify.value(entry, .{}, out);
            try out.writeByte('\n');
        } else if (entry.object.get("image")) |value| {
            try out.writeAll(":\n    image: ");
            try std.json.Stringify.value(value.string, .{}, out);
            try out.writeByte('\n');
        } else try out.writeAll(": {}\n");
    }
}
