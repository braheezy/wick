// Compose spec 2109aa20 05-services.md volumes.image, Engine v1.52
// Mount.ImageOptions. Always mount an immutable image directory read-only.
const std = @import("std");
const mounts = @import("../container/mount.zig");
const wire = @import("wire.zig");
const Engine = @import("execute.zig").Engine;
const A = std.mem.Allocator;
const Map = std.json.ObjectMap;
const V = std.json.Value;
const Str = []const u8;
const eq = std.mem.eql;
const marker = "\x00wick_image_manifest";

pub fn matches(value: V) bool {
    if (value != .object) return false;
    const kind = value.object.get("type") orelse return false;
    return kind == .string and eq(u8, kind.string, "image");
}

fn text(item: Map, key: Str) !Str {
    const value = item.get(key) orelse return error.InvalidImageMount;
    if (value != .string) return error.InvalidImageMount;
    return value.string;
}

pub fn normalize(item: *Map, launch: bool) !Str {
    for (item.keys()) |key| {
        if (!eq(u8, key, "type") and !eq(u8, key, "source") and !eq(u8, key, "target") and !eq(u8, key, "image") and !eq(u8, key, "read_only")) return error.InvalidImageMount;
    }
    if (item.getPtr("read_only")) |ro| {
        if (@import("yaml_scalar.zig").boolean(ro.*) orelse return error.InvalidMountFlag) {
            ro.* = .{ .bool = true };
        } else _ = item.orderedRemove("read_only");
    }
    const name = try text(item.*, "source");
    if (name.len > 192) return error.InvalidImageMount;
    _ = try @import("../images/reference.zig").Ref.parseName(name);
    const target = try text(item.*, "target");
    if (launch) try mounts.Named.validateTarget(target);
    if (item.get("image")) |options| {
        if (options != .object) return error.InvalidImageMount;
        if (options.object.count() != 0) {
            if (options.object.count() != 1) return error.InvalidImageMount;
            try mounts.validateSubpath(try text(options.object, "subpath"));
        }
    }
    return target;
}

pub fn request(item: Map, supported: bool) !mounts.Mount {
    if (!supported) return error.ImageMountUnavailable;
    const opts = if (item.get("image")) |v| v.object else Map.empty;
    return .{ .Type = "image", .ReadOnly = true, .Source = try text(item, "source"), .Target = try text(item, "target"), .ImageOptions = .{
        .Subpath = if (opts.get("subpath")) |v| v.string else "",
        .WickManifest = if (item.get(marker)) |v| v.string else "",
    } };
}

fn lookup(a: A, engine: *Engine, name: Str) !?Str {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    const status = try engine.read(tmp, try std.mem.concat(tmp, u8, &.{ wire.images_query, name }));
    const digest = status.images[0].digest orelse return null;
    if (digest.len != 64) return error.InvalidSnapshot;
    return try a.dupe(u8, digest);
}

// Resolve tags before the final reconcile so an updated mounted image
// changes the container hash even when the workload image did not change.
pub fn resolve(a: A, engine: *Engine, services: Map, policy: ?@import("startup_pull.zig").Policy) !bool {
    var seen: Map = .empty;
    for (services.values()) |service| {
        const list = service.object.get("volumes") orelse continue;
        for (list.array.items) |*item| {
            if (!matches(item.*)) continue;
            const name = try text(item.object, "source");
            const entry = try seen.getOrPut(a, name);
            if (!entry.found_existing) {
                const cached = try lookup(a, engine, name);
                if (cached == null and (policy == .never or @import("model.zig").neverPull(service.object))) return error.MissingImage;
                const digest = if (cached == null or policy == .always) blk: {
                    try engine.pull(name);
                    break :blk try lookup(a, engine, name) orelse return error.MissingImage;
                } else cached.?;
                entry.value_ptr.* = .{ .string = digest };
            }
            try item.object.put(a, marker, entry.value_ptr.*);
        }
    }
    return seen.count() != 0;
}

pub fn warm(a: A, engine: *Engine, list: []const mounts.Mount, seen: *Map) !void {
    for (list) |item| {
        if (!eq(u8, item.Type, "image")) continue;
        const digest = item.ImageOptions.?.WickManifest;
        if (digest.len != 64) return error.MissingImage;
        if (seen.contains(digest)) continue;
        try seen.put(a, digest, .null);
        if (engine.eager) |eager| eager.finish();
        const extraction = engine.response.extraction;
        defer engine.response.extraction = extraction;
        engine.response.extraction = .{ .action = "extract", .name = item.Source, .replica = 1, .phase = .progress, .detail = "Extracting" };
        const previous = engine.response.receive_timeout_s;
        defer engine.response.receive_timeout_s = previous;
        engine.response.receive_timeout_s = 300;
        const fd = try engine.response.open(engine.path, "POST", wire.prepare_route, item.Source, 204);
        defer _ = @import("c").close(fd);
        try engine.response.finish(fd);
    }
}
