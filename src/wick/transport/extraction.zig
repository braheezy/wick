// Wick pool v1, g frame. Two fixed-width hexadecimal byte counters leave
// room for slot addressing and LF in the 32-byte console frame.
const std = @import("std");
const Sequence = @This();
pub const setup_failure = "{\"message\":\"container setup failed before exec\"}";
pub const request = "X-Wick-Extract: 1";
// RFC 9110 section 15.2, RFC 2518 section 10.1. Only negotiated clients
// receive these informational responses before the final ContainerStart.
pub const header = "HTTP/1.1 102 Processing\r\nX-Wick-Extract: ";
pub const intervals = 32;
current: u48 = 0,
total: u48 = 0,
count: u8 = 0,

pub fn packet(current: u48, total: u48) [25]u8 {
    std.debug.assert(current <= total and total > 0);
    var bytes: [12]u8 = @splat(0);
    std.mem.writeInt(u48, bytes[0..6], current, .big);
    std.mem.writeInt(u48, bytes[6..12], total, .big);
    return "@".* ++ std.fmt.bytesToHex(bytes, .lower);
}

pub fn accept(self: *Sequence, data: []const u8) !void {
    if (data.len != 24 or self.count >= intervals + 1) return error.BadGuestFrame;
    for (data) |byte| if (!std.ascii.isHex(byte)) return error.BadGuestFrame;
    const current = std.fmt.parseInt(u48, data[0..12], 16) catch return error.BadGuestFrame;
    const total = std.fmt.parseInt(u48, data[12..], 16) catch return error.BadGuestFrame;
    if (total == 0 or current > total) return error.BadGuestFrame;
    if (self.count != 0 and (self.total != total or current <= self.current)) return error.BadGuestFrame;
    self.* = .{ .current = current, .total = total, .count = self.count + 1 };
}

test "extraction rejects inconsistent, repeated and malformed samples" {
    var seq = Sequence{};
    try seq.accept("000000000000000100000000");
    for ([_][]const u8{ "", "000000000000000100000000", "000000000001000000000002", "000100000001000100000000", "0000000000_g000100000000" }) |bad| {
        try std.testing.expectError(error.BadGuestFrame, seq.accept(bad));
    }
    try seq.accept("000100000000000100000000");
    try std.testing.expectEqual(1 << 32, seq.current);
}

test "setup packets preserve wide counters and bound each stream" {
    var seq = Sequence{};
    const total = std.math.maxInt(u48);
    for (0..intervals + 1) |i| {
        const data = packet(@intCast(i), total);
        try seq.accept(data[1..]);
    }
    try std.testing.expectEqual(total, seq.total);
    const extra = packet(total, total);
    try std.testing.expectError(error.BadGuestFrame, seq.accept(extra[1..]));
}
