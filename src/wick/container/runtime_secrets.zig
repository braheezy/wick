// Wick PIPE startup extension v1. Only the first 128 KiB belongs to
// stream_wire. One pending start owns the tail until PID 1 consumes it.
// ContainerCreate.WickSecrets is standard base64 of concatenated records.
// All integers are little endian. No paths or source lookups on the server.
const std = @import("std");
const ring = @import("../transport/ring.zig");
const offset = @import("../transport/stream_wire.zig").capacity;
const Str = []const u8;
const header = 14;
pub const maximum = 14 * 1024;
pub const encoded_max = std.base64.standard.Encoder.calcSize(maximum);
pub const limit = 16;
comptime {
    std.debug.assert(offset + 3 + maximum <= ring.size);
}

pub fn wipe(bytes: []u8) void {
    @memset(@as([]volatile u8, bytes), 0);
}

pub fn variable(name: Str) !void {
    if (name.len == 0 or name.len > 255 or std.ascii.isDigit(name[0])) return error.InvalidSecretVariable;
    for (name) |c| if (c != '_' and !std.ascii.isAlphanumeric(c)) return error.InvalidSecretVariable;
}

pub fn conflicts(path: Str) bool {
    return std.mem.eql(u8, path, "/run") or std.mem.eql(u8, path, "/run/secrets") or std.mem.startsWith(u8, path, "/run/secrets/");
}

pub const Entry = struct {
    env: bool = false,
    target: Str,
    mode: u16 = 0o444,
    uid: u32 = 0,
    gid: u32 = 0,
    value: Str = "",

    pub fn validate(self: Entry) !void {
        const name = self.target;
        if (self.env) {
            try variable(name);
            if (std.mem.findScalar(u8, self.value, 0) != null) return error.InvalidSecretEnvironment;
            if (self.mode != 0o444 or self.uid != 0 or self.gid != 0) return error.InvalidSecretOwner;
        } else {
            if (name.len == 0 or name.len > 255 or std.mem.findAny(u8, name, "/\x00") != null or
                std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidSecretTarget;
            if (self.mode > 0o777 or self.uid == 0xffffffff or self.gid == 0xffffffff) return error.InvalidSecretPermissions;
        }
    }
};

// The start frame selects secret records (S) or prepared launch JSON (L).
// Only S packets go through append, decode and parse.
pub const Packet = struct {
    len: usize = 0,
    bytes: [maximum]u8 = undefined,

    pub fn destroy(self: *Packet) void {
        wipe(&self.bytes);
        std.heap.page_allocator.destroy(self);
    }

    pub fn append(self: *Packet, entry: Entry) !void {
        try entry.validate();
        if (entry.value.len > maximum) return error.SecretTooLarge;
        const n = header + entry.target.len + entry.value.len;
        if (n > maximum - self.len) return error.SecretTooLarge;
        const dest = self.bytes[self.len..][0..n];
        dest[0] = @intFromBool(entry.env);
        dest[1] = @intCast(entry.target.len);
        std.mem.writeInt(u16, dest[2..4], entry.mode, .little);
        std.mem.writeInt(u32, dest[4..8], entry.uid, .little);
        std.mem.writeInt(u32, dest[8..12], entry.gid, .little);
        std.mem.writeInt(u16, dest[12..14], @intCast(entry.value.len), .little);
        @memcpy(dest[header..][0..entry.target.len], entry.target);
        @memcpy(dest[header + entry.target.len ..], entry.value);
        self.len += n;
    }

    pub fn parse(self: *const Packet, entries: *[limit]Entry) ![]const Entry {
        var rest = self.bytes[0..self.len];
        var count: usize = 0;
        while (rest.len != 0) {
            if (count == limit or rest.len < header or rest[0] > 1) return error.InvalidSecretPacket;
            const start = header + @as(usize, rest[1]);
            const end = start + std.mem.readInt(u16, rest[12..14], .little);
            if (end > rest.len) return error.InvalidSecretPacket;
            const entry = Entry{
                .env = rest[0] == 1,
                .target = rest[header..start],
                .mode = std.mem.readInt(u16, rest[2..4], .little),
                .uid = std.mem.readInt(u32, rest[4..8], .little),
                .gid = std.mem.readInt(u32, rest[8..12], .little),
                .value = rest[start..end],
            };
            try entry.validate();
            for (entries[0..count]) |other| {
                if (entry.env == other.env and std.mem.eql(u8, entry.target, other.target)) return error.DuplicateSecretTarget;
            }
            entries[count] = entry;
            count += 1;
            rest = rest[end..];
        }
        return entries[0..count];
    }

    pub fn encode(self: *const Packet, dest: *[encoded_max]u8) !Str {
        var entries: [limit]Entry = undefined;
        _ = try self.parse(&entries);
        return std.base64.standard.Encoder.encode(dest, self.bytes[0..self.len]);
    }

    pub fn decode(self: *Packet, src: Str, volume: ?Str) !void {
        const decoder = std.base64.standard.Decoder;
        if (src.len == 0 or src.len > encoded_max) return error.InvalidSecretPacket;
        const n = try decoder.calcSizeForSlice(src);
        if (n > maximum) return error.SecretTooLarge;
        try decoder.decode(self.bytes[0..n], src);
        self.len = n;
        var entries: [limit]Entry = undefined;
        for (try self.parse(&entries)) |entry| {
            if (!entry.env and volume != null and conflicts(volume.?)) return error.SecretMountConflict;
        }
    }

    pub fn publish(self: *const Packet, region: *ring.Region, id: u8) bool {
        const tail = region[offset..];
        if (@atomicLoad(u8, &tail[0], .acquire) != 0) return false;
        std.mem.writeInt(u16, tail[1..3], @intCast(self.len), .little);
        @memcpy(tail[3..][0..self.len], self.bytes[0..self.len]);
        @atomicStore(u8, &tail[0], id, .release);
        return true;
    }

    pub fn consume(self: *Packet, region: *ring.Region, id: u8) !void {
        self.len = try receive(&self.bytes, region, id);
    }

    pub fn receive(destination: []u8, region: *ring.Region, id: u8) !usize {
        const tail = region[offset..];
        if (@atomicLoad(u8, &tail[0], .acquire) != id) return error.InvalidSecretSlot;
        // ARM64 UIO is device memory. Use byte accesses even for the
        // unaligned length and wipe (ordinary memcpy can fault here).
        const device: [*]volatile u8 = tail.ptr;
        const n = @as(usize, device[1]) | (@as(usize, device[2]) << 8);
        if (n == 0 or n > maximum or n > destination.len) return error.InvalidSecretPacket;
        for (0..n) |i| {
            destination[i] = device[3 + i];
            device[3 + i] = 0;
        }
        device[1] = 0;
        device[2] = 0;
        @atomicStore(u8, &tail[0], 0, .release);
        return n;
    }
};

test "secret handoff is exclusive, binary safe and erased before reuse" {
    var packet = Packet{};
    try packet.append(.{ .target = "key", .value = "a\x00b" });
    try packet.append(.{ .target = "TOKEN", .env = true, .value = "a=b" });
    var buf: [encoded_max]u8 = undefined;
    const src = try packet.encode(&buf);
    var host = Packet{};
    try std.testing.expectError(error.SecretMountConflict, host.decode(src, "/run"));
    try host.decode(src, null);
    var region: ring.Region = @splat(0);
    try std.testing.expect(host.publish(&region, 'a'));
    try std.testing.expect(!host.publish(&region, 'b'));
    try std.testing.expectError(error.InvalidSecretSlot, packet.consume(&region, 'b'));
    try packet.consume(&region, 'a');
    for (region[offset..]) |v| try std.testing.expectEqual(0, v);
    var entries: [limit]Entry = undefined;
    const result = try packet.parse(&entries);
    try std.testing.expectEqualStrings("a\x00b", result[0].value);
    try std.testing.expectEqualStrings("a=b", result[1].value);
    packet.len -= 1;
    try std.testing.expectError(error.InvalidSecretPacket, packet.parse(&entries));
    try std.testing.expectError(error.InvalidSecretTarget, packet.append(.{ .target = "../bad" }));
    try std.testing.expectError(error.InvalidSecretEnvironment, packet.append(.{ .target = "A", .env = true, .value = "\x00" }));
}

test "runtime secrets reject duplicate targets and overflowing records" {
    var packet = Packet{};
    var entries: [limit]Entry = undefined;
    try packet.append(.{ .target = "key" });
    try packet.append(.{ .target = "key" });
    try std.testing.expectError(error.DuplicateSecretTarget, packet.parse(&entries));
    packet.len = 0;
    const data: [maximum]u8 = @splat('x');
    try std.testing.expectError(error.SecretTooLarge, packet.append(.{ .target = "x", .value = &data }));
    try packet.append(.{ .target = "x", .value = data[0 .. maximum - header - 1] });
    try std.testing.expectEqual(maximum, packet.len);
    var buf: [encoded_max]u8 = undefined;
    var decoded = Packet{};
    try decoded.decode(try packet.encode(&buf), null);
    try std.testing.expectEqualSlices(u8, &packet.bytes, &decoded.bytes);
    try std.testing.expectError(error.InvalidSecretPacket, decoded.decode("", null));
}
