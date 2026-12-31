// RFC 1035 §§2.3.4 and 4.1. Only one uncompressed IN question.
// Discard EDNS options. Never send a search label to the host.
const std = @import("std");
pub const Question = struct { end: usize, kind: u16, name_len: usize, qualified: bool };

pub fn parse(packet: []const u8, name: *[256:0]u8) ?Question {
    const question = local(packet, name) orelse return null;
    if (!question.qualified) return null;
    return question;
}

pub fn local(packet: []const u8, name: *[256:0]u8) ?Question {
    if (packet.len < 19 or packet.len > 512) return null;
    if (packet[2] & 0xfe != 0 or packet[3] & ~@as(u8, 0x30) != 0) return null;
    if (!std.mem.eql(u8, packet[4..10], &.{ 0, 1, 0, 0, 0, 0 })) return null;
    var at: usize = 12;
    var labels: usize = 0;
    while (at < packet.len and packet[at] != 0) {
        const len: usize = packet[at];
        const end = at + 1 + len;
        if (len > 63 or end >= 12 + 255 or end >= packet.len) return null;
        for (packet[at + 1 .. end]) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return null;
        }
        @memcpy(name[at - 12 ..][0..len], packet[at + 1 .. end]);
        name[end - 13] = '.';
        at = end;
        labels += 1;
    }
    if (labels == 0 or at + 5 > packet.len) return null;
    if (std.mem.readInt(u16, packet[at + 3 ..][0..2], .big) != 1) return null;
    name[at - 12] = 0;
    return .{ .end = at + 5, .name_len = at - 13, .qualified = labels > 1, .kind = std.mem.readInt(u16, packet[at + 1 ..][0..2], .big) };
}

test "only absolute multi-label IN lookups leave the bridge" {
    var name: [256:0]u8 = undefined;
    const header = "\x01\x02\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00";
    const tail = "\x00\x00\x01\x00\x01";
    const good = header ++ "\x03api\x07example" ++ tail;
    try std.testing.expectEqual(good.len, parse(good, &name).?.end);
    try std.testing.expectEqualStrings("api.example.", std.mem.sliceTo(&name, 0));
    for (0..good.len) |i| try std.testing.expect(parse(good[0..i], &name) == null);
    for ([_][]const u8{ "\x02db", "\xc0\x0c", "\x03a.b\x02co", "\x02a\x00\x02co" }) |bad| {
        var buf: [512]u8 = undefined;
        try std.testing.expect(parse(try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ header, bad, tail }), &name) == null);
    }
}

// RFC 1035 section 4.1.1. An internal-only endpoint gets REFUSED for
// qualified names without queuing any request on the upstream socket.
pub fn refuse(packet: []u8) ?[]const u8 {
    var name: [256:0]u8 = @splat(0);
    const question = parse(packet, &name) orelse return null;
    packet[2] |= 0x80;
    packet[3] = 5;
    @memset(packet[10..12], 0);
    return packet[0..question.end];
}

test "internal DNS refusal echoes only a valid qualified question" {
    const t = std.testing;
    const query = "\x01\x02\x01\x00\x00\x01\x00\x00\x00\x00\x00\x01\x03api\x07example\x00\x00\x01\x00\x01";
    var bytes = (query ++ "additional").*;
    try t.expect(refuse(bytes[0..16]) == null);
    const response = refuse(&bytes).?;
    try t.expectEqual(query.len, response.len);
    try t.expectEqualSlices(u8, "\x01\x02\x81\x05", response[0..4]);
    try t.expectEqualSlices(u8, "\x00\x00", response[10..12]);
    try t.expectEqualSlices(u8, query[12..], response[12..]);
}
