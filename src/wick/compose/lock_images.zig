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

pub fn resolveProject(a: A, project: std.json.Value, environ: std.process.Environ) !void {
    var cache: Map = .empty;
    var socket: ?Str = null;
    var threaded = std.Io.Threaded.init(a, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    var config: ?registry = null;
    const services = project.object.get("services").?.object;
    for (services.values()) |*service| {
        if (service.object.getPtr("image")) |value| {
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
}

pub fn renderLock(a: A, project: std.json.Value, options: Options, out: *std.Io.Writer) !void {
    if (options.quiet) return;
    var lock: Map = .empty;
    const services = project.object.get("services").?.object;
    for (services.keys(), services.values()) |name, service| {
        var entry: Map = .empty;
        if (service.object.get("image")) |value| try entry.put(a, "image", value);
        try lock.put(a, name, .{ .object = entry });
    }
    var buffered: std.Io.Writer.Allocating = .init(a);
    const writer = if (options.path.len == 0) out else &buffered.writer;
    try render(a, lock, options, writer);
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

fn render(a: A, lock: Map, options: Options, out: *std.Io.Writer) !void {
    if (options.json) {
        if (!options.interpolate) {
            try std.json.Stringify.value(.{
                .services = std.json.Value{ .object = lock },
            }, .{ .whitespace = .indent_2 }, out);
            return out.writeByte('\n');
        }
        for (lock.values()) |*entry| {
            try entry.object.put(a, "command", .null);
            try entry.object.put(a, "entrypoint", .null);
        }
        try std.json.Stringify.value(.{ .name = "", .services = std.json.Value{ .object = lock } }, .{ .whitespace = .indent_2 }, out);
        return out.writeByte('\n');
    }
    if (lock.count() == 0) return out.writeAll("services: {}\n");
    try out.writeAll("services:\n");
    for (lock.keys(), lock.values()) |name, entry| {
        try out.writeAll("  ");
        try std.json.Stringify.value(name, .{}, out);
        if (entry.object.get("image")) |value| {
            try out.writeAll(":\n    image: ");
            try std.json.Stringify.value(value.string, .{}, out);
            try out.writeByte('\n');
        } else try out.writeAll(": {}\n");
    }
}
