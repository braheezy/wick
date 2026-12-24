// Docker CLI 29.10.2 cli/command/system/prune.go, Engine API v1.52
// ContainerPrune, NetworkPrune, ImagePrune and BuildPrune.
const std = @import("std");
const Server = @import("../server.zig");
const Str = []const u8;
const Kind = enum { containers, networks, images, build };
pub const Filter = struct {
    until_ns: ?i96 = null,
    all: bool = false,

    pub fn accepts(self: Filter, created_ns: i96) bool {
        const limit = self.until_ns orelse return true;
        return created_ns > 0 and created_ns < limit;
    }
};

fn cutoff(value: Str, now: i96) !i96 {
    var rest = value;
    var elapsed: i64 = 0;
    if (rest.len == 0) return error.UnsupportedFilter;
    while (rest.len != 0) {
        var n: usize = 0;
        while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
        if (n == 0) return error.UnsupportedFilter;
        const amount = try std.fmt.parseInt(i64, rest[0..n], 10);
        if (n == value.len) return @as(i96, amount) * std.time.ns_per_s;
        rest = rest[n..];
        const units = std.StaticStringMap(i64).initComptime(.{
            .{ "h", std.time.ns_per_hour }, .{ "m", std.time.ns_per_min }, .{ "s", std.time.ns_per_s },
            .{ "ms", std.time.ns_per_ms },  .{ "us", std.time.ns_per_us }, .{ "ns", 1 },
        });
        const len: usize = if (rest.len >= 2 and rest[1] == 's') 2 else 1;
        if (rest.len < len) return error.UnsupportedFilter;
        const unit = units.get(rest[0..len]) orelse return error.UnsupportedFilter;
        elapsed = try std.math.add(i64, elapsed, try std.math.mul(i64, amount, unit));
        rest = rest[len..];
    }
    return now - elapsed;
}

fn single(value: std.json.Value) !Str {
    if (value != .object or value.object.count() != 1) return error.UnsupportedFilter;
    const flag = value.object.values()[0];
    if (flag != .bool or !flag.bool) return error.UnsupportedFilter;
    return value.object.keys()[0];
}

pub fn parse(req: Server.Request, kind: Kind, now: i96) !Filter {
    if (req.body.len != 0) return error.UnsupportedFilter;
    const start = std.mem.indexOfScalar(u8, req.path, '?') orelse return .{};
    var query = req.path[start + 1 ..];
    if (kind == .build) {
        if (std.mem.eql(u8, query, "all=1")) return .{};
        if (std.mem.startsWith(u8, query, "all=1&")) query = query[6..];
    }
    if (!std.mem.startsWith(u8, query, "filters=")) return error.UnsupportedFilter;
    var buffer: [1024]u8 = undefined;
    const data = try @import("../pull.zig").decode(query[8..], &buffer);
    var memory: [16384]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    const obj = try std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), data, .{});
    if (obj != .object) return error.UnsupportedFilter;
    var result = Filter{};
    for (obj.object.keys(), obj.object.values()) |key, value| {
        if (std.mem.eql(u8, key, "until")) {
            result.until_ns = try cutoff(try single(value), now);
        } else if (kind == .images and std.mem.eql(u8, key, "dangling")) {
            const mode = try single(value);
            result.all = std.mem.eql(u8, mode, "false");
            if (!result.all and !std.mem.eql(u8, mode, "true")) return error.UnsupportedFilter;
        } else return error.UnsupportedFilter;
    }
    return result;
}

pub fn handle(server: *Server, fd: i32, req: Server.Request, path: Str) !bool {
    const kind: Kind = if (std.mem.eql(u8, path, "/containers/prune")) .containers else if (std.mem.eql(u8, path, "/networks/prune")) .networks else if (std.mem.eql(u8, path, "/build/prune")) .build else return false;
    const store = server.image_store orelse return error.MissingStore;
    const pool = server.pool.?;
    const filter = parse(req, kind, std.Io.Clock.real.now(store.io).nanoseconds) catch {
        try Server.respond(fd, "400 Bad Request", "{\"message\":\"unsupported prune filters\"}");
        return true;
    };
    if (kind == .build) {
        // The separate BuildKit instance owns its own cache.
        try Server.respond(fd, "200 OK", "{\"CachesDeleted\":[],\"SpaceReclaimed\":0}");
    } else if (pool.preparing() != null or server.volume_store.op != .idle) {
        try Server.respond(fd, "409 Conflict", "{\"message\":\"container operation in progress\"}");
    } else if (kind == .networks) {
        try pool.bridge.prune(pool, store, fd, filter);
    } else {
        try containers(server, fd, filter);
    }
    return true;
}

fn containers(server: *Server, fd: i32, filter: Filter) !void {
    const pool = server.pool.?;
    const allocator = server.image_store.?.allocator;
    const bytes = try allocator.alloc(u8, 64 + 67 * pool.all().len);
    defer allocator.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    try out.writeAll("{\"ContainersDeleted\":[");
    var first = true;
    for (pool.all()) |slot| {
        if (slot.state != .created and slot.state != .exited) continue;
        if (!filter.accepts(slot.detached.created_ns)) continue;
        if (!first) try out.writeByte(',');
        try out.print("\"{s}\"", .{slot.identity});
        first = false;
        try slot.removeStopped();
        pool.dirty.set(slot.index);
    }
    try out.writeAll("],\"SpaceReclaimed\":0}");
    try Server.respond(fd, "200 OK", out.buffered());
}

test "prune cutoffs reject ambiguous filters and keep unknown or equal ages" {
    const t = std.testing;
    const now = 200 * std.time.ns_per_hour;
    const filter = try parse(.{ .method = "POST", .path = "/build/prune?all=1&filters={\"until\":{\"120h\":true}}", .body = "" }, .build, now);
    const boundary = 80 * std.time.ns_per_hour;
    try t.expect(!filter.accepts(0));
    try t.expect(!filter.accepts(boundary));
    try t.expect(filter.accepts(boundary - 1));
    try t.expectEqual(boundary, try cutoff("119h60m", now));
    try t.expectEqual(123 * std.time.ns_per_s, try cutoff("123", now));
    for ([_]Str{ "", "-1s", "1d", "3s2", "99999999999h" }) |value| {
        if (cutoff(value, now)) |_| return error.AcceptedInvalidAge else |_| {}
    }
    const prefix = "/containers/prune?filters=";
    for ([_]Str{ prefix ++ "{\"until\":null}", prefix ++ "{\"until\":{\"1s\":false}}", prefix ++ "{\"until\":{\"1s\":true,\"2s\":true}}", prefix ++ "{\"label\":{}}" }) |path| {
        try t.expectError(error.UnsupportedFilter, parse(.{ .method = "POST", .path = path, .body = "" }, .containers, now));
    }
}
