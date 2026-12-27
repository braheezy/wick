// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187 06-networks.md
// IPAM and 05-services.md ipv4_address. Engine v1.52 IPAM.Config.
const std = @import("std");
const Str = []const u8;
const V = std.json.Value;
pub const Endpoint = struct { pool: Pool, ip: u32 };
pub const Request = struct { pool: Pool, ip: u32 = 0, reserved: []const u32 = &.{} };

pub fn networkId(name: Str, pool: Pool) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("wick-ipam-v1");
    hash.update(name);
    hash.update(&bytes(pool.network));
    hash.update(&.{pool.prefix});
    hash.update(&bytes(pool.gateway));
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

pub fn parse(s: Str) !u32 {
    var parts = std.mem.splitScalar(u8, s, '.');
    var n: u32 = 0;
    for (0..4) |_| {
        const part = parts.next() orelse return error.InvalidIPv4Address;
        if (part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return error.InvalidIPv4Address;
        for (part) |c| if (!std.ascii.isDigit(c)) return error.InvalidIPv4Address;
        n = n << 8 | (std.fmt.parseInt(u8, part, 10) catch return error.InvalidIPv4Address);
    }
    if (parts.next() != null or n == 0) return error.InvalidIPv4Address;
    return n;
}

pub fn bytes(ip: u32) [4]u8 {
    return @bitCast(std.mem.nativeToBig(u32, ip));
}
pub fn text(buf: *[15]u8, ip: u32) Str {
    const b = bytes(ip);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }) catch unreachable;
}
pub const Pool = struct {
    network: u32,
    prefix: u8,
    gateway: u32,

    pub fn mask(self: Pool) u32 {
        return @as(u32, 0xffffffff) << @intCast(32 - self.prefix);
    }

    pub fn validate(self: Pool) !void {
        if (self.prefix < 8 or self.prefix > 30) return error.InvalidSubnet;
        const end = self.network | ~self.mask();
        if (self.network & self.mask() != self.network or self.network < 0x01000000 or end >= 0xe0000000) return error.InvalidSubnet;
        if ((self.network <= 0x7fffffff and end >= 0x7f000000) or (self.network <= 0x0a5203ff and end >= 0x0a490000)) return error.NetworkOverlap;
        if (!self.usable(self.gateway)) return error.InvalidGateway;
    }

    fn usable(self: Pool, ip: u32) bool {
        return ip > self.network and ip < (self.network | ~self.mask());
    }
    pub fn check(self: Pool, ip: u32) !void {
        if (!self.usable(ip) or ip == self.gateway) return error.AddressOutsidePool;
    }

    pub fn init(cidr: Str, gateway: ?Str) !Pool {
        const slash = std.mem.indexOfScalar(u8, cidr, '/') orelse return error.InvalidSubnet;
        const bits = cidr[slash + 1 ..];
        if (bits.len == 0 or bits.len > 2) return error.InvalidSubnet;
        for (bits) |c| if (!std.ascii.isDigit(c)) return error.InvalidSubnet;
        const network = try parse(cidr[0..slash]);
        const pool = Pool{ .network = network, .prefix = try std.fmt.parseInt(u8, bits, 10), .gateway = if (gateway) |gw| try parse(gw) else network +| 1 };
        try pool.validate();
        return pool;
    }
    pub fn cidrText(self: Pool, buf: *[18]u8) Str {
        var tmp: [15]u8 = undefined;
        return std.fmt.bufPrint(buf, "{s}/{d}", .{ text(&tmp, self.network), self.prefix }) catch unreachable;
    }
    pub fn next(self: Pool, used: []const u32) !u32 {
        // At most one candidate per occupied address plus the gateway.
        var ip = self.network + 1;
        for (0..used.len + 2) |_| {
            if (!self.usable(ip)) break;
            if (ip != self.gateway and std.mem.indexOfScalar(u32, used, ip) == null) return ip;
            ip += 1;
        }
        return error.AddressPoolExhausted;
    }
};

pub fn config(v: V, comptime compose: bool) !Pool {
    const subnet = if (compose) "subnet" else "Subnet";
    const gateway = if (compose) "gateway" else "Gateway";
    if (v != .object) return error.InvalidSubnet;
    for (v.object.keys(), v.object.values()) |key, item| {
        if (!std.mem.eql(u8, key, subnet) and !std.mem.eql(u8, key, gateway)) return error.UnsupportedIPAM;
        if (item != .string) return error.InvalidSubnet;
    }
    const range = v.object.get(subnet) orelse return error.InvalidSubnet;
    return Pool.init(range.string, if (v.object.get(gateway)) |gw| gw.string else null);
}

test "IPv4 reserves gateway, network and broadcast and bounds allocation" {
    const t = std.testing;
    const p = try Pool.init("172.20.0.0/30", "172.20.0.2");
    const ip = try parse("172.20.0.1");
    try t.expectEqual(ip, try p.next(&.{}));
    try t.expectError(error.AddressPoolExhausted, p.next(&.{ip}));
    for ([_]u32{ ip - 1, ip + 1, ip + 2, ip + 3 }) |bad| try t.expectError(error.AddressOutsidePool, p.check(bad));
    try t.expectError(error.NetworkOverlap, Pool.init("10.74.0.0/24", null));
    try t.expectError(error.InvalidSubnet, Pool.init("172.20.0.1/24", null));
    try t.expectError(error.InvalidGateway, Pool.init("172.20.0.0/24", "172.21.0.1"));
}
