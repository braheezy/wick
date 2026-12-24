// Wick disk protocol v1 uses magic WD01, u32 LE length, SHA-256(payload), payload,
// then the complete WR01 recovery body. The payload starts with the base
// and target WR01 hashes and optionally lists sorted file replacements.
// Each record has a u8 path length, path bytes, 32-byte digest and
// little-endian u32 location of that digest inside the WR01 body.
// The stage is private to the coordinator. This checksum is not a signature.
const std = @import("std");
const wire = @import("replica.zig");
pub const capacity = 101_000;
pub const Index = wire.IndexFor(capacity);
pub const bytes_max = 128 * 1024 * 1024;
pub const body_max = 8 * 1024 * 1024;
pub const changes_max = 64;
pub const prefix = 40;
// WD02 keeps the WD01 prefix, hashes and records. After the hashes
// come transport, profiling flag and u32 LE payload length. Inline packets
// follow the checked header before WR01. Each file has a LE u32 length
// and is verified against its record digest before installation.
pub const Transport = enum(u8) { files = 0, bundle = 1, shared = 2 };
pub const payload_max = 128 * 1024;
pub const header_max = prefix + 64 + 6 + changes_max * (1 + 255 + 32 + 4);
comptime {
    std.debug.assert(payload_max + 4 <= @import("../transport/ring.zig").size);
}

pub const Packet = struct {
    bytes: [payload_max]u8 = undefined,
    len: usize = 0,

    pub fn append(self: *Packet, data: []const u8) bool {
        const free = self.bytes.len - self.len;
        if (free < 4 or data.len > free - 4) return false;
        std.mem.writeInt(u32, self.bytes[self.len..][0..4], @intCast(data.len), .little);
        self.len += 4;
        @memcpy(self.bytes[self.len..][0..data.len], data);
        self.len += data.len;
        return true;
    }

    pub fn take(rest: *[]const u8) ![]const u8 {
        if (rest.len < 4) return error.BadLength;
        const n = std.mem.readInt(u32, rest.*[0..4], .little);
        if (n > rest.len - 4) return error.BadLength;
        const data = rest.*[4..][0..n];
        rest.* = rest.*[4 + n ..];
        return data;
    }
};

pub const Batch = struct {
    base: wire.Digest,
    target: wire.Digest,
    count: usize = 0,
    transport: Transport = .files,
    profile: bool = false,
    payload_len: usize = 0,
    offsets: [changes_max]u32 = undefined,
    changes: [changes_max]wire.Entry = undefined,

    pub fn add(self: *Batch, entry: wire.Entry, offset: usize) !void {
        if (self.count == changes_max or entry.digest == null) return error.BadChange;
        try wire.validate(entry.path);
        if (self.count > 0 and !wire.Entry.less({}, self.changes[self.count - 1], entry))
            return error.Unsorted;
        if (offset < wire.magic.len + 2 + entry.path.len or offset > body_max - 32)
            return error.BadOffset;
        if (self.count != 0 and offset < self.offsets[self.count - 1] + 32 + 2 + entry.path.len)
            return error.BadOffset;
        self.offsets[self.count] = @intCast(offset);
        self.changes[self.count] = entry;
        self.count += 1;
    }

    pub fn encode(self: *const Batch, buf: *[header_max]u8) []const u8 {
        buf[0..4].* = "WD01".*;
        buf[40..72].* = self.base;
        buf[72..104].* = self.target;
        var pos: usize = 104;
        if (self.transport != .files or self.profile) {
            std.debug.assert(self.payload_len <= payload_max);
            buf[0..4].* = "WD02".*;
            buf[104] = @backingInt(self.transport);
            buf[105] = @intFromBool(self.profile);
            std.mem.writeInt(u32, buf[106..110], @intCast(self.payload_len), .little);
            pos = 110;
        }
        for (self.changes[0..self.count], 0..) |entry, i| {
            buf[pos] = @intCast(entry.path.len);
            pos += 1;
            @memcpy(buf[pos..][0..entry.path.len], entry.path);
            pos += entry.path.len;
            buf[pos..][0..32].* = entry.digest.?;
            pos += 32;
            std.mem.writeInt(u32, buf[pos..][0..4], self.offsets[i], .little);
            pos += 4;
        }
        std.mem.writeInt(u32, buf[4..8], @intCast(pos - prefix), .little);
        buf[8..40].* = wire.hash(buf[prefix..pos]);
        return buf[0..pos];
    }
};

pub fn headerSize(buf: []const u8) !usize {
    if (buf.len < prefix or !std.mem.eql(u8, buf[0..3], "WD0")) return error.BadHeader;
    if (buf[3] != '1' and buf[3] != '2') return error.BadHeader;
    const size = std.mem.readInt(u32, buf[4..8], .little);
    if (size < 64 or size > header_max - prefix) return error.BadLength;
    return prefix + size;
}

pub fn decode(buf: []const u8) !Batch {
    if (try headerSize(buf) != buf.len or !std.mem.eql(u8, &wire.hash(buf[prefix..]), buf[8..40]))
        return error.BadHeader;
    var batch = Batch{ .base = buf[40..72].*, .target = buf[72..104].* };
    var rest = buf[104..];
    if (buf[3] == '2') {
        if (rest.len < 6 or rest[1] > 1) return error.BadHeader;
        batch.transport = std.enums.fromInt(Transport, rest[0]) orelse return error.BadHeader;
        batch.profile = rest[1] != 0;
        batch.payload_len = std.mem.readInt(u32, rest[2..6], .little);
        if (batch.payload_len > payload_max) return error.BadLength;
        if ((batch.payload_len == 0) != (batch.transport == .files)) return error.BadLength;
        rest = rest[6..];
    }
    while (rest.len != 0) {
        const end = 1 + @as(usize, rest[0]);
        if (rest.len < end + 36) return error.BadLength;
        const offset = std.mem.readInt(u32, rest[end + 32 ..][0..4], .little);
        try batch.add(.{ .path = rest[1..end], .digest = rest[end..][0..32].* }, offset);
        rest = rest[end + 36 ..];
    }
    if (batch.transport != .files and batch.count == 0) return error.BadLength;
    return batch;
}

test "disk batch checks lengths, digest, duplicates and confined paths" {
    const t = std.testing;
    var batch = Batch{ .base = wire.hash("old"), .target = wire.hash("new") };
    try t.expectError(error.BadPath, batch.add(.{ .path = "../a", .digest = batch.base }, 22));
    try batch.add(.{ .path = "a/b", .digest = batch.target }, 12);
    try t.expectError(error.Unsorted, batch.add(batch.changes[0], 55));
    var buf: [header_max]u8 = undefined;
    const bytes = batch.encode(&buf);
    try t.expectEqualSlices(u8, "WD01\x68\x00\x00\x00", bytes[0..8]);
    const parsed = try decode(bytes);
    try t.expectEqualStrings("a/b", parsed.changes[0].path);
    try t.expectEqual(12, parsed.offsets[0]);
    try t.expectError(error.BadOffset, batch.add(.{ .path = "z", .digest = batch.target }, body_max));
    for (0..bytes.len) |n| {
        if (decode(bytes[0..n])) |_| return error.AcceptedTruncation else |_| {}
    }
    buf[105] ^= 1;
    try t.expectError(error.BadHeader, decode(bytes));
}

test "bounded packet rejects incomplete records and never partially appends" {
    const t = std.testing;
    var packet: Packet = .{};
    const data: [payload_max - 8]u8 = @splat(7);
    try t.expect(packet.append(&data));
    try t.expect(!packet.append("a"));
    try t.expect(packet.append(""));
    try t.expect(!packet.append(""));
    var rest: []const u8 = packet.bytes[0..packet.len];
    try t.expectEqualSlices(u8, &data, try Packet.take(&rest));
    try t.expectEqualStrings("", try Packet.take(&rest));
    try t.expectError(error.BadLength, Packet.take(&rest));
    rest = "\xff\xff\xff\xff";
    try t.expectError(error.BadLength, Packet.take(&rest));
}

test "WD02 binds transport and payload to a checked replacement header" {
    const t = std.testing;
    const payload = "\x01\x00\x00\x00z";
    var batch = Batch{
        .base = wire.hash("before"),
        .target = wire.hash("after"),
        .transport = .bundle,
        .payload_len = payload.len,
    };
    try batch.add(.{ .path = "a", .digest = wire.hash("z") }, 7);
    var buf: [header_max]u8 = undefined;
    const bytes = batch.encode(&buf);
    try t.expectEqualStrings("WD02", bytes[0..4]);
    try t.expectEqualStrings("\x01\x00\x05\x00\x00\x00", bytes[104..110]);
    try t.expectEqual(Transport.bundle, (try decode(bytes)).transport);
    buf[106] ^= 1;
    try t.expectError(error.BadHeader, decode(bytes));
    batch.transport = .shared;
    batch.profile = true;
    const shared = batch.encode(&buf);
    const parsed = try decode(shared);
    try t.expectEqual(bytes.len, shared.len);
    try t.expectEqual(Transport.shared, parsed.transport);
    try t.expect(parsed.profile);
    try t.expectEqual(payload.len, parsed.payload_len);
    for (104..106) |at| {
        const saved = buf[at];
        buf[at] = 255;
        buf[8..40].* = wire.hash(shared[prefix..]);
        try t.expectError(error.BadHeader, decode(shared));
        buf[at] = saved;
    }
    std.mem.writeInt(u32, buf[106..110], payload_max + 1, .little);
    buf[8..40].* = wire.hash(shared[prefix..]);
    try t.expectError(error.BadLength, decode(shared));
}
