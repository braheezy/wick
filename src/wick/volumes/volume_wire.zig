// Wick volume protocol v1. T carries a single RFC 4648 section 4 base64
// chunk before a labeled create (M) or before one inventory name.
// 18 bytes expand to 24, leaving room for "1 V T " and LF in 32 bytes.
const std = @import("std");
pub const maximum = 2048;
pub const chunk = 18;
const encoded = std.base64.standard.Encoder.calcSize(chunk);
comptime {
    std.debug.assert(encoded + 7 <= 32);
}

pub fn encode(bytes: []const u8, buffer: *[encoded]u8) []const u8 {
    std.debug.assert(bytes.len > 0);
    return std.base64.standard.Encoder.encode(buffer, bytes[0..@min(bytes.len, chunk)]);
}

pub const Packet = struct {
    bytes: [maximum]u8 = undefined,
    len: usize = 0,

    pub fn append(self: *Packet, text: []const u8) !void {
        if (text.len == 0 or text.len > encoded or self.len % chunk != 0)
            return error.BadVolumeChunk;
        const decoder = std.base64.standard.Decoder;
        const size = try decoder.calcSizeForSlice(text);
        if (size == 0 or size > maximum - self.len) return error.BadVolumeChunk;
        try decoder.decode(self.bytes[self.len..][0..size], text);
        self.len += size;
    }
};

test "volume label chunks round trip at capacity and reject trailing bytes" {
    const t = std.testing;
    const bytes: [maximum]u8 = @splat(0xaf);
    var packet = Packet{};
    var buffer: [encoded]u8 = undefined;
    while (packet.len < maximum) try packet.append(encode(bytes[packet.len..], &buffer));
    try t.expectEqualSlices(u8, &bytes, &packet.bytes);
    try t.expectError(error.BadVolumeChunk, packet.append("YQ=="));
    packet.len = 0;
    try t.expectError(error.BadVolumeChunk, packet.append(""));
    try t.expectError(error.BadVolumeChunk, packet.append("abcdefghijklmnopqrstuvwxyz"));
}
