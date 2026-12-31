const std = @import("std");
const Str = []const u8;

pub const mask = [4]u8{ 255, 255, 252, 0 };
// Reserve the final usable /22 address outside the 1000 slot range.
pub const vip = [4]u8{ 10, 74, 3, 254 };
comptime {
    std.debug.assert(addresses.len + 1 < 1022);
}
pub fn subnet(lane: u8) u8 {
    return if (lane == 0) 74 else 75 + lane;
}

pub fn endpoint(slot: usize, lane: u8) [4]u8 {
    var ip = addresses[slot];
    ip[1] = subnet(lane);
    return ip;
}

pub const gateway = [4]u8{ 10, 74, 0, 1 };
pub const addresses = blk: {
    @setEvalBranchQuota(5000);
    var table: [@import("../transport/slots.zig").max][4]u8 = undefined;
    for (&table, 0..) |*ip, i| ip.* = .{ 10, 74, @intCast((i + 2) >> 8), @truncate(i + 2) };
    break :blk table;
};

// RFC 1123 §2.1. Each networked slot owns one single-label hostname.
pub fn valid(name: Str) bool {
    if (name.len == 0 or name.len > 63 or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    return !std.ascii.eqlIgnoreCase(name, "localhost");
}

// The first matching slot owns the cursor for its group. No names or
// addresses survive a lookup, so slot reuse can only affect ordering.
// The private setup datagram carries a service label, an optional container
// label and explicit aliases, all NUL-separated and bound to the same slot.
pub const aliases_max = 8;
// A Compose one-off may add its service name alongside all user aliases.
pub const extra_names_max = aliases_max + 1;
pub const labels_max = 63 + 1 + 63 + extra_names_max * 64;

// The first label is the primary service, the second a fallback container
// name, and the remaining labels are explicit network aliases.
pub fn validLabels(labels: Str) bool {
    if (labels.len > labels_max) return false;
    var names = std.mem.splitScalar(u8, labels, 0);
    var count: usize = 0;
    while (names.next()) |name| {
        if (!valid(name)) return false;
        count += 1;
        if (count > extra_names_max + 2) return false;
    }
    return true;
}

pub const Aliases = struct {
    bytes: [extra_names_max * 64]u8 = @splat(0),
    len: usize = 0,
    count: usize = 0,

    pub fn append(self: *Aliases, alias: Str) !void {
        if (!valid(alias)) return error.InvalidAlias;
        var existing = std.mem.splitScalar(u8, self.slice(), 0);
        while (existing.next()) |name| {
            if (std.ascii.eqlIgnoreCase(name, alias)) return;
        }
        if (self.count == extra_names_max) return error.TooManyAliases;
        if (self.len != 0) {
            self.bytes[self.len] = 0;
            self.len += 1;
        }
        @memcpy(self.bytes[self.len..][0..alias.len], alias);
        self.len += alias.len;
        self.count += 1;
    }

    pub fn slice(self: *const Aliases) Str {
        return self.bytes[0..self.len];
    }
};

fn matchingSlots(names: []const Str, query: Str, matches: *[addresses.len]u16) usize {
    var count: usize = 0;
    var fallback: ?u16 = null;
    for (names, 0..) |labels, i| {
        var parts = std.mem.splitScalar(u8, labels, 0);
        const service = parts.first();
        const container = parts.next() orelse "";
        if (std.ascii.eqlIgnoreCase(container, query)) fallback = @intCast(i);
        var matched = std.ascii.eqlIgnoreCase(service, query);
        while (parts.next()) |explicit| {
            if (std.ascii.eqlIgnoreCase(explicit, query)) matched = true;
        }
        if (matched) {
            matches[count] = @intCast(i);
            count += 1;
        }
    }
    if (count != 0) return count;
    matches[0] = fallback orelse return 0;
    return 1;
}

pub const Rotation = struct {
    next: [addresses.len]u16 = @splat(0),
};

// RFC 1035 §§4.1–4.2. One uncompressed IN question over UDP. Strip
// additional records (including EDNS). Never forward or cache a lookup.
pub fn answer(rotation: *Rotation, packet: *[512]u8, size: usize, names: []const Str) ?Str {
    return resolve(rotation, packet, size, names, "");
}

pub fn resolve(
    rotation: *Rotation,
    packet: *[512]u8,
    size: usize,
    names: []const Str,
    virtual: Str,
) ?Str {
    return scoped(rotation, packet, size, names, virtual, null);
}

pub fn scoped(rotation: *Rotation, packet: *[512]u8, size: usize, names: []const Str, virtual: Str, resolved: ?[]const [4]u8) ?Str {
    if (size < 19 or size > packet.len) return null;
    if (packet[2] & 0xfe != 0 or packet[3] & ~@as(u8, 0x30) != 0) return null;
    if (!std.mem.eql(u8, packet[4..10], &.{ 0, 1, 0, 0, 0, 0 })) return null;
    const n: usize = packet[12];
    const end = 18 + n;
    if (end > size or !valid(packet[13..][0..n]) or packet[end - 5] != 0) return null;
    if (std.mem.readInt(u16, packet[end - 2 ..][0..2], .big) != 1) return null;
    const kind = std.mem.readInt(u16, packet[end - 4 ..][0..2], .big);
    packet[2] |= 0x84;
    packet[3] = 0;
    @memset(packet[10..12], 0);
    if (names.len > addresses.len) return null;
    if (std.ascii.eqlIgnoreCase(virtual, packet[13..][0..n])) {
        if (kind != 1) return packet[0..end];
        packet[7] = 1;
        record(packet, end, vip);
        return packet[0 .. end + 16];
    }
    var matches: [addresses.len]u16 = undefined;
    const count = matchingSlots(names, packet[13..][0..n], &matches);
    if (count != 0 and kind != 1) return packet[0..end];
    if (count == 0) {
        packet[3] = 3;
        return packet[0..end];
    }
    const cursor = &rotation.next[matches[0]];
    const first = cursor.* % count;
    cursor.* = @intCast((first + 1) % count);
    // Return a rotating subset when the full set exceeds one UDP packet.
    // Each compressed A record is exactly 16 bytes and has zero TTL.
    const records = @min(count, (packet.len - end) / 16);
    packet[7] = @intCast(records);
    for (0..records) |i| {
        const at = end + i * 16;
        const slot = matches[(first + i) % count];
        record(packet, at, if (resolved) |ips| ips[slot] else endpoint(slot, 0));
    }
    return packet[0 .. end + records * 16];
}

fn record(packet: *[512]u8, at: usize, ip: [4]u8) void {
    @memcpy(packet[at..][0..12], &[_]u8{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 0, 0, 4 });
    @memcpy(packet[at + 12 ..][0..4], &ip);
}

test "guest DNS bounds questions and retires records on slot reuse" {
    const t = std.testing;
    var rotation = Rotation{};
    const query = "\x77\x12\x01\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x03Api\x00\x00\x01\x00\x01";
    var buf: [512]u8 = undefined;
    @memcpy(buf[0..query.len], query);
    const names = &[_]Str{ "db", "api" };
    for (0..query.len) |size| try t.expect(answer(&rotation, &buf, size, names) == null);
    const result = answer(&rotation, &buf, query.len, names).?;
    try t.expectEqualSlices(u8, &addresses[1], result[query.len + 12 ..]);
    try t.expect(answer(&rotation, &buf, result.len, names) == null);
    @memcpy(buf[0..query.len], query);
    const virtual = resolve(&rotation, &buf, query.len, names, "api").?;
    try t.expectEqual(1, virtual[7]);
    try t.expectEqualSlices(u8, &vip, virtual[query.len + 12 ..]);
    @memcpy(buf[0..query.len], query);
    buf[query.len - 3] = 28;
    try t.expectEqual(query.len, resolve(&rotation, &buf, query.len, names, "api").?.len);
    try t.expect(buf[3] == 0 and buf[7] == 0);
    @memcpy(buf[0..query.len], query);
    buf[query.len - 3] = 28;
    try t.expectEqual(query.len, answer(&rotation, &buf, query.len, names).?.len);
    try t.expect(buf[3] == 0 and buf[7] == 0);
    @memcpy(buf[0..query.len], query);
    try t.expect(answer(&rotation, &buf, query.len, &.{ "db", "new" }).?[3] == 3);
    @memcpy(buf[0..query.len], query);
    buf[12] = 0xc0;
    try t.expect(answer(&rotation, &buf, query.len, names) == null);
    for ([_]Str{ "", "-a", "a-", "localhost", "a.b", &@as([64]u8, @splat('x')) }) |name| try t.expect(!valid(name));
}

test "DNS rotates each service independently and bounds large groups" {
    const t = std.testing;
    const query = "\x77\x12\x01\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++
        "\x03Api\x00\x00\x01\x00\x01";
    var buf: [512]u8 = undefined;
    var rotation = Rotation{};
    const names = [_]Str{ "dbx", "api", "dbx", "API", "", "api" };
    for ([_]usize{ 1, 3, 5, 1 }) |slot| {
        @memcpy(buf[0..query.len], query);
        const reply = answer(&rotation, &buf, query.len, &names).?;
        try t.expectEqual(3, reply[7]);
        try t.expectEqualSlices(u8, &addresses[slot], reply[query.len + 12 ..][0..4]);
        @memcpy(buf[0..query.len], query);
        @memcpy(buf[13..16], "dbx");
        try t.expectEqual(2, answer(&rotation, &buf, query.len, &names).?[7]);
    }
    const full: [addresses.len]Str = @splat("api");
    for (0..full.len) |slot| {
        @memcpy(buf[0..query.len], query);
        const reply = answer(&rotation, &buf, query.len, &full).?;
        try t.expectEqual(30, reply[7]);
        try t.expectEqualSlices(u8, &addresses[slot], reply[query.len + 12 ..][0..4]);
    }
}

test "custom DNS labels follow slots and cannot shadow services" {
    const t = std.testing;
    var matches: [addresses.len]u16 = undefined;
    try t.expect(validLabels("search\x00es"));
    for ([_]Str{ "\x00es", "search\x00", "search\x00bad.name" }) |labels|
        try t.expect(!validLabels(labels));
    try t.expectEqual(1, matchingSlots(&.{ "search\x00es", "other" }, "ES", &matches));
    try t.expectEqual(0, matches[0]);
    try t.expectEqual(1, matchingSlots(&.{ "search\x00es", "es" }, "es", &matches));
    try t.expectEqual(1, matches[0]);
    try t.expectEqual(0, matchingSlots(&.{ "search", "other" }, "es", &matches));
}

test "explicit aliases share DNS records and retire with the container" {
    const t = std.testing;
    var aliases: Aliases = .{};
    try aliases.append("web");
    try aliases.append("WEB");
    try aliases.append("api");
    try t.expectEqualStrings("web\x00api", aliases.slice());
    try t.expectError(error.InvalidAlias, aliases.append("bad.name"));
    try t.expect(validLabels("one\x00one\x00web\x00api"));
    var matches: [addresses.len]u16 = undefined;
    try t.expectEqual(2, matchingSlots(&.{ "api", "one\x00one\x00web\x00api" }, "API", &matches));
    try t.expectEqualSlices(u16, &.{ 0, 1 }, matches[0..2]);
    try t.expectEqual(1, matchingSlots(&.{ "api", "" }, "API", &matches));
    try t.expectEqual(0, matchingSlots(&.{ "api", "" }, "web", &matches));
}
