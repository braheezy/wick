const std = @import("std");
const Str = []const u8;

pub const mask = [4]u8{ 255, 255, 252, 0 };
pub const gateway = [4]u8{ 10, 74, 0, 1 };
pub const addresses = blk: {
    @setEvalBranchQuota(5000);
    var table: [@import("slots.zig").max][4]u8 = undefined;
    for (&table, 0..) |*ip, i| ip.* = .{ 10, 74, @intCast((i + 2) >> 8), @truncate(i + 2) };
    break :blk table;
};

// RFC 1123 §2.1. Each networked slot owns one single-label hostname.
pub fn valid(name: Str) bool {
    if (name.len == 0 or name.len > 63 or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    return !std.ascii.eqlIgnoreCase(name, "localhost");
}

// RFC 1035 §§4.1–4.2. One uncompressed IN question over UDP. Strip
// additional records (including EDNS). Never forward or cache a lookup.
pub fn answer(packet: *[512]u8, size: usize, names: []const Str) ?Str {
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
    for (names, addresses[0..names.len]) |name, ip| {
        if (!std.ascii.eqlIgnoreCase(name, packet[13..][0..n])) continue;
        if (kind != 1) return packet[0..end];
        packet[7] = 1;
        @memcpy(packet[end..][0..12], &[_]u8{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 0, 0, 4 });
        @memcpy(packet[end + 12 ..][0..4], &ip);
        return packet[0 .. end + 16];
    }
    packet[3] = 3;
    return packet[0..end];
}

test "guest DNS bounds questions and retires records on slot reuse" {
    const t = std.testing;
    const query = "\x77\x12\x01\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x03Api\x00\x00\x01\x00\x01";
    var buf: [512]u8 = undefined;
    @memcpy(buf[0..query.len], query);
    const names = &[_]Str{ "db", "api" };
    for (0..query.len) |size| try t.expect(answer(&buf, size, names) == null);
    const result = answer(&buf, query.len, names).?;
    try t.expectEqualSlices(u8, &addresses[1], result[query.len + 12 ..]);
    try t.expect(answer(&buf, result.len, names) == null);
    @memcpy(buf[0..query.len], query);
    buf[query.len - 3] = 28;
    try t.expectEqual(query.len, answer(&buf, query.len, names).?.len);
    try t.expect(buf[3] == 0 and buf[7] == 0);
    @memcpy(buf[0..query.len], query);
    try t.expect(answer(&buf, query.len, &.{ "db", "new" }).?[3] == 3);
    @memcpy(buf[0..query.len], query);
    buf[12] = 0xc0;
    try t.expect(answer(&buf, query.len, names) == null);
    for ([_]Str{ "", "-a", "a-", "localhost", "a.b", &@as([64]u8, @splat('x')) }) |name| try t.expect(!valid(name));
}
