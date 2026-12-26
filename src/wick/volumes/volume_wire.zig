// Wick volume protocol v1. T carries a single RFC 4648 section 4 base64
// chunk before a labeled create (M) or before one inventory name.
// 18 bytes expand to 24, leaving room for "1 V T " and LF in 32 bytes.
const std = @import("std");
// Wick volume protocol v1 extension. N stages exactly 23 name bytes.
// This leaves a 2..24 byte suffix in the original command or inventory
// record, so even a trailing "-" cannot be mistaken for end of inventory.
const mounts = @import("../container/mount.zig");
pub const name_chunk = 23;
pub const tail_max = 24;
pub const NameParts = struct {
    bytes: [mounts.name_max]u8 = undefined,
    len: usize = 0,

    pub fn append(self: *NameParts, part: []const u8) !void {
        if (part.len != name_chunk or self.len + name_chunk + 2 > self.bytes.len)
            return error.BadVolumeChunk;
        @memcpy(self.bytes[self.len..][0..part.len], part);
        self.len += part.len;
    }

    // The returned slice is borrowed until the next append or finish.
    pub fn finish(self: *NameParts, tail: []const u8) ![]const u8 {
        defer self.len = 0;
        if (tail.len < 2 or tail.len > tail_max or self.len + tail.len > self.bytes.len)
            return error.InvalidVolumeName;
        @memcpy(self.bytes[self.len..][0..tail.len], tail);
        const name = self.bytes[0 .. self.len + tail.len];
        if (!mounts.validName(name)) return error.InvalidVolumeName;
        return name;
    }
};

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
