// macOS 27.2 SDK sys/attr.h, sys/vnode.h and getattrlistbulk(2).
// Record starts are 8-byte aligned. Scalar fields use 4-byte packing,
// including the timespec and off_t fields, so never cast a record to a struct.
const std = @import("std");
const c = std.c;
const sdk = @import("hvf");
const observer = @import("AssemblyObserver.zig");
const Stamp = observer.Stamp;
const common = sdk.ATTR_CMN_RETURNED_ATTRS | sdk.ATTR_CMN_ERROR | sdk.ATTR_CMN_NAME |
    sdk.ATTR_CMN_DEVID | sdk.ATTR_CMN_OBJTYPE | sdk.ATTR_CMN_MODTIME |
    sdk.ATTR_CMN_CHGTIME | sdk.ATTR_CMN_FILEID;
const file = sdk.ATTR_FILE_DATALENGTH;
const record_limit = 4096;

fn integer(comptime T: type, bytes: []const u8, start: usize) T {
    return std.mem.readInt(T, bytes[start..][0..@sizeOf(T)], .little);
}

fn indexOf(name: []const u8, count: usize) ?usize {
    std.debug.assert(count >= observer.names.len);
    for (observer.names, 0..) |known, i| {
        if (std.mem.eql(u8, known, name)) return i;
    }
    if (name.len < 8 or name.len > 11 or !std.mem.startsWith(u8, name, "extra") or
        !std.mem.endsWith(u8, name, ".s")) return null;
    const digits = name[5 .. name.len - 2];
    if (digits.len > 1 and digits[0] == '0') return null;
    var index: usize = 0;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
        index = index * 10 + (digit - '0');
    }
    index += observer.names.len;
    return if (index < count) index else null;
}

fn timestamp(record: []const u8, start: usize) !c.timespec {
    const nanos = integer(i64, record, start + 8);
    if (nanos < 0 or nanos >= std.time.ns_per_s) return error.BadTime;
    return .{ .sec = integer(i64, record, start), .nsec = nanos };
}

fn decode(bytes: []const u8, slots: []?Stamp) !usize {
    if (bytes.len < 4) return error.ShortRecord;
    const len = integer(u32, bytes, 0);
    if (len < 84 or len > bytes.len or len % 8 != 0) return error.InvalidRecord;
    const record = bytes[0..len];
    // Error follows the returned bitmap, before the name reference.
    if (integer(u32, record, 4) != common or integer(u32, record, 24) != 0)
        return error.IncompleteAttributes;
    const offset = integer(i32, record, 28);
    const size = integer(u32, record, 32);
    if (offset < 56 or size < 2) return error.InvalidName;
    const start = 28 + @as(usize, @intCast(offset));
    if (start > len or size > len - start) return error.InvalidName;
    const name = record[start..][0..size];
    if (name[size - 1] != 0 or std.mem.indexOfScalar(u8, name[0 .. size - 1], 0) != null)
        return error.InvalidName;
    const index = indexOf(name[0 .. size - 1], slots.len) orelse return len;
    if (slots[index] != null) return error.Unstable;
    if (integer(u32, record, 40) != sdk.VREG or integer(u32, record, 16) != file or start < 92)
        return error.InvalidFile;
    const length = integer(i64, record, 84);
    if (length <= 0 or length > 8192) return error.InvalidFile;
    // Validate both times before writing any part of the optional slot.
    const modified = try timestamp(record, 44);
    const changed = try timestamp(record, 60);
    slots[index] = .{
        .dev = integer(i32, record, 36),
        .inode = integer(u64, record, 76),
        .size = length,
        .modified = modified,
        .changed = changed,
    };
    return len;
}

pub fn scan(fd: c_int, slots: []?Stamp, metrics: *observer.Metrics) !void {
    @memset(slots, null);
    metrics.metadata += 1;
    if (c.lseek(fd, 0, c.SEEK.SET) != 0) return error.Rewind;
    var attrs = sdk.struct_attrlist{
        .bitmapcount = sdk.ATTR_BIT_MAP_COUNT,
        .commonattr = common,
        .fileattr = file,
    };
    var buffer: [32768]u8 align(8) = undefined;
    var remaining: usize = record_limit;
    // Always read through EOF. Unknown names consume the same record budget.
    for (0..record_limit + 1) |_| {
        metrics.metadata += 1;
        const count = sdk.getattrlistbulk(fd, &attrs, &buffer, buffer.len, sdk.FSOPT_PACK_INVAL_ATTRS);
        if (count < 0) return error.Enumeration;
        if (count == 0) return;
        if (count > remaining or count > buffer.len / 88) return error.DirectoryOverflow;
        remaining -= @intCast(count);
        var pos: usize = 0;
        for (0..@intCast(count)) |_| pos += try decode(buffer[pos..], slots);
        metrics.packed_bytes += pos;
    }
    return error.DirectoryOverflow;
}

// Independent byte fixture from a macOS 27.2 arm64 getattrlistbulk(2)
// record for a.s. Deliberately use raw offsets rather than SDK constants.
fn fixture() [96]u8 {
    var data: [96]u8 = @splat(0);
    data[0] = 96;
    data[4..8].* = .{ 11, 12, 0, 162 };
    data[17] = 2;
    data[28] = 64;
    data[32] = 4;
    data[36] = 18;
    data[40] = 1;
    data[44] = 31;
    data[52] = 32;
    data[60] = 41;
    data[68] = 42;
    data[76] = 123;
    data[84] = 3;
    data[92..95].* = "a.s".*;
    return data;
}

test "bulk record preserves identity, size and both timestamps" {
    var slots: [5]?Stamp = @splat(null);
    const data = fixture();
    try std.testing.expectEqual(data.len, try decode(&data, &slots));
    try std.testing.expectEqualDeep(Stamp{
        .dev = 18,
        .inode = 123,
        .size = 3,
        .modified = .{ .sec = 31, .nsec = 32 },
        .changed = .{ .sec = 41, .nsec = 42 },
    }, slots[0].?);
    try std.testing.expectError(error.Unstable, decode(&data, &slots));
}

test "all truncations and malformed packed fields fail before publication" {
    var slots: [5]?Stamp = @splat(null);
    const data = fixture();
    for (0..data.len) |len| {
        if (decode(data[0..len], &slots)) |_| return error.AcceptedTruncation else |_| {}
    }
    for ([_]usize{ 0, 4, 16, 24, 31, 35, 40, 59, 75, 91, 95 }) |i| {
        var bad = data;
        bad[i] = 255;
        if (decode(&bad, &slots)) |_| return error.AcceptedMalformed else |_| {}
        try std.testing.expectEqual(null, slots[0]);
    }
}

test "unrelated names cannot alias monitored indexes" {
    try std.testing.expectEqual(1024, indexOf("extra1019.s", 1025).?);
    for ([_][]const u8{ "a.s.tmp", "extra01.s", "extra1020.s", "extra-1.s", "extra.s" }) |name|
        try std.testing.expectEqual(null, indexOf(name, 1025));
}
