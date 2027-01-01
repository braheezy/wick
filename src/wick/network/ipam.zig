// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187 06-networks.md
// IPAM and 05-services.md ipv4_address. Engine v1.52 IPAM.Config.
const std = @import("std");
const Str = []const u8;
const V = std.json.Value;
pub const Requests = [8]?Request;
pub const Endpoints = [8]?Endpoint;

pub fn any(entries: anytype) bool {
    for (entries) |entry| if (entry != null) return true;
    return false;
}

pub fn checkPair(left: Endpoints, right: Endpoints, shared: u8) !void {
    for (left, right, 0..) |lhs, rhs, lane| {
        if (shared & (@as(u8, 1) << @intCast(lane)) != 0) {
            if ((lhs == null) != (rhs == null)) return error.NetworkOverlap;
            if (lhs) |ep| {
                if (!std.meta.eql(ep.pool, rhs.?.pool) or ep.ip == rhs.?.ip) return error.NetworkOverlap;
            }
        }
        const ep = lhs orelse continue;
        for (right, 0..) |other, index| {
            if (index != lane and other != null and ep.pool.overlaps(other.?.pool)) return error.NetworkOverlap;
        }
    }
}

pub const Endpoint = struct { pool: Pool, ip: u32 };
// An attachable endpoint must retain the network's reservations after
// the creating request and after the original service has gone away.
pub const Reservations = struct {
    requested: bool = false,
    dynamic: ?Range = null,
    count: u8 = 0,
    addresses: [128]u32 = @splat(0),

    pub fn save(self: *Reservations, req: Request) !void {
        if (req.reserved.len > self.addresses.len) return error.TooManyReservedAddresses;
        self.count = @intCast(req.reserved.len);
        self.requested = req.ip != 0;
        self.dynamic = req.dynamic;
        @memcpy(self.addresses[0..self.count], req.reserved);
    }
};

pub const Request = struct {
    pool: Pool,
    ip: u32 = 0,
    reserved: []const u32 = &.{},
    dynamic: ?Range = null,
};

// Compose IPAM ip_range restricts dynamic leases. Routing and the network
// and broadcast addresses still belong to the parent subnet.
pub const Range = struct {
    base: u32,
    prefix: u8,

    pub fn cidrText(self: Range, buffer: *[18]u8) error{WriteFailed}!Str {
        var addr: [15]u8 = undefined;
        return std.fmt.bufPrint(buffer, "{s}/{d}", .{ text(&addr, self.base), self.prefix }) catch error.WriteFailed;
    }

    pub fn init(pool: Pool, cidr: Str) !Range {
        const slash = std.mem.indexOfScalar(u8, cidr, '/') orelse return error.InvalidIPRange;
        const bits = cidr[slash + 1 ..];
        if (bits.len == 0 or bits.len > 2) return error.InvalidIPRange;
        for (bits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidIPRange;
        const result = Range{ .base = try parse(cidr[0..slash]), .prefix = try std.fmt.parseInt(u8, bits, 10) };
        try result.validate(pool);
        return result;
    }

    fn mask(self: Range) u32 {
        return @as(u32, 0xffffffff) << @intCast(32 - self.prefix);
    }

    pub fn validate(self: Range, pool: Pool) !void {
        try pool.validate();
        if (self.prefix < pool.prefix or self.prefix > 32) return error.InvalidIPRange;
        if (self.base & self.mask() != self.base or self.base & pool.mask() != pool.network)
            return error.InvalidIPRange;
    }
};

// The native transport subnet is reserved, never a user-supplied IPAM pool.
pub fn lanePool(lane: u3) Pool {
    const base = @as(u32, 10) << 24 | @as(u32, @import("discovery.zig").subnet(lane)) << 16;
    return .{ .network = base, .prefix = 22, .gateway = base + 1 };
}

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

    pub fn overlaps(self: Pool, other: Pool) bool {
        const common = self.mask() & other.mask();
        return self.network & common == other.network & common;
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
        return self.nextIn(null, used);
    }

    pub fn nextIn(self: Pool, dynamic: ?Range, used: []const u32) !u32 {
        const range = dynamic orelse Range{ .base = self.network, .prefix = self.prefix };
        try range.validate(self);
        const last = range.base | ~range.mask();
        // At most one candidate per occupied address plus the gateway.
        var ip = @max(self.network + 1, range.base);
        for (0..used.len + 2) |_| {
            if (ip > last or !self.usable(ip)) break;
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
        if (std.mem.eql(u8, key, if (compose) "aux_addresses" else "AuxiliaryAddresses")) continue;
        if (std.mem.eql(u8, key, if (compose) "ip_range" else "IPRange")) continue;
        if (!std.mem.eql(u8, key, subnet) and !std.mem.eql(u8, key, gateway)) return error.UnsupportedIPAM;
        if (item != .string) return error.InvalidSubnet;
    }
    const range = v.object.get(subnet) orelse return error.InvalidSubnet;
    const pool = try Pool.init(range.string, if (v.object.get(gateway)) |gw| gw.string else null);
    if (compose) _ = try constraints(pool, v.object);
    return pool;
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

const Constraints = struct {
    dynamic: ?Range = null,
    addresses: [128]u32 = @splat(0),
    count: usize = 0,

    pub fn reserve(self: *Constraints, pool: Pool, address: u32) !void {
        try pool.check(address);
        if (std.mem.indexOfScalar(u32, self.addresses[0..self.count], address) != null) return error.DuplicateIPAddress;
        if (self.count == self.addresses.len) return error.TooManyReservedAddresses;
        self.addresses[self.count] = address;
        self.count += 1;
    }
};

pub fn constraints(pool: Pool, row: std.json.ObjectMap) !Constraints {
    return parseConstraints(pool, row.get("ip_range"), row.get("aux_addresses"));
}

// Engine API v1.52 IPAMConfig and Compose ipam.config differ only in key names.
pub fn parseConstraints(pool: Pool, dynamic: ?V, addresses: ?V) !Constraints {
    var result: Constraints = .{};
    if (dynamic) |value| {
        if (value != .string) return error.InvalidIPRange;
        result.dynamic = try Range.init(pool, value.string);
    }
    const aux = addresses orelse return result;
    if (aux != .object or aux.object.count() > result.addresses.len) return error.InvalidAuxAddresses;
    for (aux.object.keys(), aux.object.values()) |name, value| {
        if (name.len == 0 or value != .string) return error.InvalidAuxAddresses;
        try result.reserve(pool, try parse(value.string));
    }
    return result;
}

test "IPAM dynamic range uses the parent subnet boundaries and skips reservations" {
    const t = std.testing;
    const p = try Pool.init("172.28.0.0/24", null);
    const small = try Range.init(p, "172.28.0.64/31");
    const first = try parse("172.28.0.64");
    try t.expectEqual(first, try p.nextIn(small, &.{}));
    try t.expectEqual(first + 1, try p.nextIn(small, &.{first}));
    try t.expectError(error.AddressPoolExhausted, p.nextIn(small, &.{ first, first + 1 }));
    try t.expectError(error.AddressPoolExhausted, p.nextIn(try Range.init(p, "172.28.0.1/32"), &.{}));
    try t.expectError(error.AddressPoolExhausted, p.nextIn(try Range.init(p, "172.28.0.255/32"), &.{}));
    for ([_]Str{ "172.28.1.0/24", "172.28.0.1/30", "172.28.0.0/23", "172.28.0.0/33" }) |bad|
        try t.expectError(error.InvalidIPRange, Range.init(p, bad));
}

test "independent bridge leases reject overlaps and inconsistent peers" {
    const t = std.testing;
    const front = try Pool.init("172.28.0.0/24", null);
    const back = try Pool.init("172.29.0.0/24", null);
    var a: Endpoints = @splat(null);
    var b: Endpoints = @splat(null);
    a[0] = .{ .pool = front, .ip = front.network + 2 };
    a[1] = .{ .pool = back, .ip = back.network + 2 };
    b[1] = .{ .pool = back, .ip = back.network + 3 };
    try checkPair(a, b, 2);
    try t.expectError(error.NetworkOverlap, checkPair(a, b, 3));
    b[1] = a[1];
    try t.expectError(error.NetworkOverlap, checkPair(a, b, 2));
    b[1] = null;
    b[2] = .{ .pool = try Pool.init("172.28.0.128/25", null), .ip = front.network + 130 };
    try t.expectError(error.NetworkOverlap, checkPair(a, b, 0));
}
