// Compose spec 2109aa20, 05-services.md networks.link_local_ips.
// RFC 3927 sections 2.1 and 2.8. One /16 route per network namespace.
// Static addresses are reserved by the Engine on the managed bridge.
const std = @import("std");
const ipam = @import("ipam.zig");
const Self = @This();

lane: u8,
ips: [8]u32 = @splat(0),

// Every connected route shares the same namespace, including the
// 169.254/16 route installed on a different interface.
pub fn validateNetworks(self: Self, membership: u8, interfaces: []const []const u8, networks: anytype) !void {
    try self.validate(membership, interfaces, null);
    for (networks) |entry| {
        const network = entry orelse continue;
        try checkPool(network.pool);
    }
}

fn checkPool(pool: ipam.Pool) !void {
    try pool.validate();
    if (pool.network <= 0xa9feffff and pool.network | ~pool.mask() >= 0xa9fe0000) return error.NetworkOverlap;
}

pub fn validate(self: Self, membership: u8, interfaces: []const []const u8, pool: ?ipam.Pool) !void {
    if (self.lane >= 8 or membership & (@as(u8, 1) << @intCast(self.lane)) == 0) return error.InvalidLinkLocalLane;
    if (self.lane < interfaces.len and interfaces[self.lane].len > 13) return error.InvalidInterfaceName;
    if (pool) |p| try checkPool(p);
    if (self.ips[0] == 0) return error.InvalidLinkLocalAddress;
    var ended = false;
    for (self.ips, 0..) |ip, i| {
        if (ip == 0) {
            ended = true;
            continue;
        }
        if (ended or ip < 0xa9fe0100 or ip > 0xa9fefeff) return error.InvalidLinkLocalAddress;
        if (std.mem.indexOfScalar(u32, self.ips[0..i], ip) != null) return error.DuplicateIPAddress;
    }
}

pub fn overlaps(first: ?Self, second: ?Self) bool {
    const a = first orelse return false;
    const b = second orelse return false;
    if (a.lane != b.lane) return false;
    for (a.ips) |ip| {
        if (ip == 0) break;
        if (std.mem.indexOfScalar(u32, &b.ips, ip) != null) return true;
    }
    return false;
}

pub const Inspect = struct {
    local: ?Self = null,
    requested: ?u32 = null,
    pub fn jsonStringify(self: Inspect, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        if (self.requested) |ip| {
            var text: [15]u8 = undefined;
            try writer.objectField("IPv4Address");
            try writer.write(ipam.text(&text, ip));
        }
        if (self.local) |local| try writeLocal(local, writer);
        try writer.endObject();
    }

    fn writeLocal(local: Self, writer: *std.json.Stringify) !void {
        try writer.objectField("LinkLocalIPs");
        try writer.beginArray();
        for (local.ips) |ip| {
            if (ip == 0) break;
            var text: [15]u8 = undefined;
            try writer.write(ipam.text(&text, ip));
        }
        try writer.endArray();
    }
};

test "link-local admission limits aliases to the attached bridge and RFC 3927 range" {
    const t = std.testing;
    var local: Self = .{ .lane = 1 };
    local.ips[0] = try ipam.parse("169.254.1.0");
    local.ips[1] = try ipam.parse("169.254.254.255");
    try local.validate(2, &.{}, null);
    var endpoints: ipam.Endpoints = @splat(null);
    endpoints[0] = .{ .pool = try ipam.Pool.init("169.254.1.0/24", null), .ip = 0xa9fe0102 };
    try t.expectError(error.NetworkOverlap, local.validateNetworks(3, &.{}, endpoints));
    try t.expectError(error.InvalidLinkLocalLane, local.validate(1, &.{}, null));
    try t.expectError(error.NetworkOverlap, local.validate(2, &.{}, .{ .network = 0xa9fe0100, .prefix = 24, .gateway = 0xa9fe0101 }));
    try t.expect(overlaps(local, local));
    try t.expect(!overlaps(local, null));
    local.ips[2] = local.ips[1];
    try t.expectError(error.DuplicateIPAddress, local.validate(2, &.{}, null));
    for ([_]u32{ 0xa9fe00ff, 0xa9feff00, 0x7f000001 }) |ip| {
        local.ips[2] = ip;
        try t.expectError(error.InvalidLinkLocalAddress, local.validate(2, &.{}, null));
    }
}
