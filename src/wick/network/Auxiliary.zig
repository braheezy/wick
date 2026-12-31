// Compose spec 2109aa20 06-networks.md ipam. Wick compose v1 carries
// named auxiliary addresses separately from static and pre_start reservations.
const std = @import("std");
const ipam = @import("ipam.zig");
const Self = @This();
const storage = std.heap.smp_allocator;
pub const Wire = [8]?std.json.Value;
pub const bytes_max = 16 * 1024;

lanes: [8]View = @splat(.{}),

// Borrow only for the duration of inspection or a synchronous bridge join.
pub const View = struct {
    json: []const u8 = "",

    pub fn jsonStringify(self: View, writer: *std.json.Stringify) !void {
        if (self.json.len == 0) return writer.write(null);
        try writer.beginWriteRaw();
        try writer.writer.writeAll(self.json);
        writer.endWriteRaw();
    }
};

pub fn clear(self: *Self) void {
    for (self.lanes) |lane| if (lane.json.len != 0) storage.free(lane.json);
    self.* = .{};
}

pub fn inherit(self: *Self, lane: u3, view: View) !void {
    std.debug.assert(self.lanes[lane].json.len == 0);
    if (view.json.len != 0) self.lanes[lane].json = try storage.dupe(u8, view.json);
}

pub fn save(self: *Self, input: Wire, endpoints: *const ipam.Endpoints, reservations: *const [8]ipam.Reservations) !void {
    var buffer: [bytes_max]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    errdefer self.clear();
    for (input, 0..) |entry, i| {
        const value = entry orelse continue;
        const ep = endpoints[i] orelse return error.InvalidAuxAddresses;
        const limits = &reservations[i];
        if (value != .object or value.object.count() > limits.count) return error.InvalidAuxAddresses;
        var seen: [128]bool = @splat(false);
        for (value.object.keys(), value.object.values()) |name, addr| {
            if (name.len == 0 or addr != .string) return error.InvalidAuxAddresses;
            const ip = try ipam.parse(addr.string);
            const index = std.mem.indexOfScalar(u32, limits.addresses[0..limits.count], ip) orelse return error.InvalidAuxAddresses;
            if (seen[index] or ip == ep.ip) return error.DuplicateIPAddress;
            seen[index] = true;
        }
        const start = out.end;
        std.json.Stringify.value(value, .{}, &out) catch return error.InvalidAuxAddresses;
        try self.inherit(@intCast(i), .{ .json = out.buffered()[start..] });
    }
}

test "auxiliary addresses must already be reserved and distinct from the endpoint" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const pool = try ipam.Pool.init("172.28.0.0/24", null);
    var endpoints: ipam.Endpoints = @splat(null);
    endpoints[0] = .{ .pool = pool, .ip = pool.network + 2 };
    var reservations: [8]ipam.Reservations = @splat(.{});
    try reservations[0].save(.{ .pool = pool, .reserved = &.{ pool.network + 2, pool.network + 3 } });
    var entries: Wire = @splat(null);
    var aux: Self = .{};
    defer aux.clear();
    var map: std.json.ObjectMap = .empty;
    try map.put(arena.allocator(), "router", .{ .string = "172.28.0.2" });
    entries[0] = .{ .object = map };
    try t.expectError(error.DuplicateIPAddress, aux.save(entries, &endpoints, &reservations));
    map.getPtr("router").?.string = "172.28.0.4";
    try t.expectError(error.InvalidAuxAddresses, aux.save(entries, &endpoints, &reservations));
    map.getPtr("router").?.string = "172.28.0.3";
    entries[1] = entries[0];
    try t.expectError(error.InvalidAuxAddresses, aux.save(entries, &endpoints, &reservations));
    try t.expectEqual(0, aux.lanes[0].json.len);
}
