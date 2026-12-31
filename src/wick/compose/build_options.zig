// Compose spec 2109aa20 build.md cache_from, cache_to, no_cache_filter,
// extra_hosts, shm_size and ulimits. Compose v5.8.1 pkg/compose/build_bake.go.
const std = @import("std");
const A = std.mem.Allocator;
const V = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const eq = std.mem.eql;

fn string(v: V) !Str {
    if (v != .string or v.string.len == 0 or std.mem.findAny(u8, v.string, "\r\n\x00") != null) return error.InvalidBuildAttribute;
    return v.string;
}

fn caches(a: A, value: V, importing: bool) !void {
    if (value != .array or value.array.items.len > 64) return error.InvalidBuildCache;
    for (value.array.items) |entry| {
        const raw = try string(entry);
        if (std.mem.findScalar(u8, raw, '=') == null) {
            if (std.mem.findAny(u8, raw, ", \"") != null) return error.InvalidBuildCache;
            continue;
        }
        const attrs = try @import("../buildkit/request.zig").Fields.parse(a, raw);
        const kind = attrs.values.get("type") orelse return error.UnknownCacheType;
        if (!importing and eq(u8, kind, "inline")) continue;
        const key: Str = if (eq(u8, kind, "local")) (if (importing) "src" else "dest") else if (eq(u8, kind, "registry")) "ref" else return error.UnknownCacheType;
        const target = attrs.values.get(key) orelse return error.InvalidBuildCache;
        if (target.len == 0) return error.InvalidBuildCache;
    }
}

pub fn stages(a: A, value: *V, launch: bool) !void {
    if (value.* == .string) {
        var array = std.json.Array.init(a);
        try array.append(value.*);
        value.* = .{ .array = array };
    }
    if (value.* != .array or value.array.items.len > 128) return error.InvalidBuildStages;
    for (value.array.items) |item| {
        if (item != .string or (launch and std.mem.findAny(u8, try string(item), ", \t") != null)) return error.InvalidBuildStages;
    }
}

fn count(value: V, launch: bool) !V {
    const n = try std.fmt.parseInt(i64, try string(value), 10);
    if (launch and n < -1) return error.InvalidUlimit;
    return .{ .integer = n };
}

pub fn limits(value: V, launch: bool) !void {
    if (value != .object or value.object.count() > 32) return error.InvalidUlimit;
    for (value.object.keys(), value.object.values()) |key, *item| {
        const Limit = @import("../container/ProcessLimits.zig").Kind;
        if (launch) _ = std.meta.stringToEnum(Limit, key) orelse return error.InvalidUlimit;
        if (item.* == .string) {
            item.* = try count(item.*, launch);
            continue;
        }
        if (item.* != .object or item.object.count() != 2) return error.InvalidUlimit;
        const soft = item.object.getPtr("soft") orelse return error.InvalidUlimit;
        const hard = item.object.getPtr("hard") orelse return error.InvalidUlimit;
        soft.* = try count(soft.*, launch);
        hard.* = try count(hard.*, launch);
        if (launch and hard.integer >= 0 and (soft.integer < 0 or soft.integer > hard.integer)) return error.InvalidUlimit;
    }
}

const BuildMode = enum {
    preview,
    managed,
    external,

    fn resolve(self: BuildMode, address: Str) !Str {
        if (!eq(u8, address, "host-gateway")) return address;
        // builder_init.zig calls network.configureNat. This is the worker
        // default route, independent of service bridges and Mac loopback.
        const ip = @import("../network/link.zig").host;
        return switch (self) {
            .preview => address,
            .managed => std.fmt.comptimePrint("{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }),
            .external => error.UnsupportedBuildHost,
        };
    }
};

pub fn bake(a: A, target: *Map, build: Map, mode: BuildMode) !void {
    for ([_]Str{ "cache_from", "cache_to", "no_cache_filter", "shm_size" }, [_]Str{ "cache-from", "cache-to", "no-cache-filter", "shm-size" }) |key, flag| {
        if (build.get(key)) |value| {
            if (mode != .preview and (eq(u8, key, "cache_from") or eq(u8, key, "cache_to")))
                try caches(a, value, eq(u8, key, "cache_from"));
            try target.put(a, flag, value);
        }
    }
    if (build.get("extra_hosts")) |hosts| {
        var map: Map = .empty;
        for (hosts.array.items) |item| {
            const name = std.mem.sliceTo(item.string, '=');
            const ip = try mode.resolve(item.string[name.len + 1 ..]);
            const addresses = if (map.get(name)) |previous|
                try std.mem.join(a, ",", &.{ previous.string, ip })
            else
                ip;
            try map.put(a, name, .{ .string = addresses });
        }
        try target.put(a, "extra-hosts", .{ .object = map });
    }
    if (build.get("ulimits")) |entries| {
        var list = std.json.Array.init(a);
        for (entries.object.keys(), entries.object.values()) |key, item| {
            const raw = if (item == .integer)
                try std.fmt.allocPrint(a, "{s}={d}", .{ key, item.integer })
            else
                try std.fmt.allocPrint(a, "{s}={d}:{d}", .{ key, @import("limits.zig").bound(item, "soft"), @import("limits.zig").bound(item, "hard") });
            try list.append(.{ .string = raw });
        }
        try target.put(a, "ulimits", .{ .array = list });
    }
}

test "only the managed builder resolves the Wick NAT gateway" {
    const t = std.testing;
    try t.expectEqualStrings("10.73.0.1", try BuildMode.managed.resolve("host-gateway"));
    try t.expectEqualStrings("host-gateway", try BuildMode.preview.resolve("host-gateway"));
    try t.expectError(error.UnsupportedBuildHost, BuildMode.external.resolve("host-gateway"));
    try t.expectEqualStrings("192.0.2.7", try BuildMode.external.resolve("192.0.2.7"));
}

test "cache backend checks precede solves while previews preserve descriptors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Str{ "type=local", "type=unsupported" }, [_]anyerror{ error.InvalidBuildCache, error.UnknownCacheType }) |spec, expected| {
        var build: Map = .empty;
        var entries = std.json.Array.init(a);
        try entries.append(.{ .string = spec });
        try build.put(a, "cache_from", .{ .array = entries });
        var target: Map = .empty;
        try bake(a, &target, build, .preview);
        try std.testing.expectEqualStrings(spec, target.get("cache-from").?.array.items[0].string);
        try std.testing.expectError(expected, bake(a, &target, build, .managed));
    }
}
