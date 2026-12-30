// POSIX.1-2017 pax (ustar uid/gid fields), GNU tar base-256 numeric extension.
// Docker Engine v1.52 PutContainerArchive copyUIDGID.
const std = @import("std");
const native = @import("builtin").target.os.tag;
const Ids = @import("../container/identity.zig").Ids;
const linux = std.os.linux;
const Header = std.tar.Writer.Header;
comptime {
    std.debug.assert(@sizeOf(Header) == 512);
    std.debug.assert(@offsetOf(Header, "uid") == 108);
    std.debug.assert(@offsetOf(Header, "gid") == 116);
}

pub fn read(fd: i32) !Ids {
    if (native == .linux) {
        var stat: linux.Statx = std.mem.zeroes(linux.Statx);
        const mask: linux.STATX = .{ .UID = true, .GID = true };
        if (linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &stat) != 0)
            return error.CopyOwner;
        if (!stat.mask.UID or !stat.mask.GID) return error.CopyOwner;
        return .{ .uid = stat.uid, .gid = stat.gid };
    }
    var stat: std.c.Stat = std.mem.zeroes(std.c.Stat);
    if (std.c.fstat(fd, &stat) != 0) return error.CopyOwner;
    return .{ .uid = stat.uid, .gid = stat.gid };
}

pub fn apply(fd: i32, ids: Ids) !void {
    if (std.meta.eql(try read(fd), ids)) return;
    // Operate on the pinned file or directory descriptor, never on a path.
    if (native == .linux) {
        if (linux.fchown(fd, ids.uid, ids.gid) != 0) return error.CopyOwner;
    } else {
        if (std.c.fchown(fd, ids.uid, ids.gid) != 0) return error.CopyOwner;
    }
}

fn number(raw: *const [8]u8) !u32 {
    const value = if (raw[0] == 0x80) blk: {
        break :blk std.math.cast(u32, std.mem.readInt(u56, raw[1..8], .big)) orelse
            return error.InvalidCopyOwner;
    } else blk: {
        const digits = std.mem.trim(u8, raw, " \x00");
        if (digits.len == 0) break :blk 0;
        for (digits) |digit| if (digit < '0' or digit > '7') return error.InvalidCopyOwner;
        break :blk try std.fmt.parseInt(u32, digits, 8);
    };
    if (value == std.math.maxInt(u32)) return error.InvalidCopyOwner;
    return value;
}

pub fn decode(header: *const [512]u8) !Ids {
    return .{ .uid = try number(header[108..116]), .gid = try number(header[116..124]) };
}

// The standard iterator handles PAX paths and sizes but omits numeric owners.
// Inspect only the validated entry's intervening metadata records.
pub fn entryOwner(prefix: []const u8, header: *const [512]u8) !Ids {
    var ids = try decode(header);
    var remaining = prefix;
    for (0..prefix.len / 512) |_| {
        if (remaining.len == 0) return ids;
        if (remaining.len < 512) return error.InvalidCopyOwner;
        const size_digits = std.mem.trim(u8, remaining[124..136], " \x00");
        const size = try std.fmt.parseInt(usize, size_digits, 8);
        if (size > remaining.len - 512) return error.InvalidCopyOwner;
        const record_size = 512 + std.mem.alignForward(usize, size, 512);
        if (record_size > remaining.len) return error.InvalidCopyOwner;
        switch (remaining[156]) {
            'x' => ids = try paxOwner(remaining[512..][0..size], try decode(header)),
            'L', 'K' => {},
            // Global headers require state across entries. Reject them for archive copy.
            else => return error.UnsupportedCopyOwner,
        }
        remaining = remaining[record_size..];
    }
    if (remaining.len != 0) return error.InvalidCopyOwner;
    return ids;
}

fn paxOwner(data: []const u8, initial: Ids) !Ids {
    var ids = initial;
    var remaining = data;
    for (0..data.len) |_| {
        if (remaining.len == 0) return ids;
        const space = std.mem.findScalar(u8, remaining, ' ') orelse
            return error.InvalidCopyOwner;
        const length = try std.fmt.parseInt(usize, remaining[0..space], 10);
        if (length <= space + 1 or length > remaining.len) return error.InvalidCopyOwner;
        if (remaining[length - 1] != '\n') return error.InvalidCopyOwner;
        const attribute = remaining[space + 1 .. length - 1];
        if (std.mem.cutPrefix(u8, attribute, "uid=")) |value| {
            ids.uid = try decimalOwner(value);
        } else if (std.mem.cutPrefix(u8, attribute, "gid=")) |value| {
            ids.gid = try decimalOwner(value);
        }
        remaining = remaining[length..];
    }
    return error.InvalidCopyOwner;
}

fn decimalOwner(value: []const u8) !u32 {
    for (value) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidCopyOwner;
    const id = try std.fmt.parseInt(u32, value, 10);
    if (id == std.math.maxInt(u32)) return error.InvalidCopyOwner;
    return id;
}

fn encode(raw: *[8]u8, value: u32) !void {
    if (value == std.math.maxInt(u32)) return error.InvalidCopyOwner;
    if (value <= 0o7777777) {
        _ = try std.fmt.bufPrint(raw[0..7], "{o:0>7}", .{value});
        raw[7] = 0;
    } else {
        std.mem.writeInt(u64, raw, @as(u64, value) | (1 << 63), .big);
    }
}

pub fn stamp(writer: *std.Io.Writer, size: u64, ids: Ids) !void {
    // The fixed writer just completed this entry. Its actual header follows
    // any GNU long-name record and precedes the padded file payload.
    const bytes = writer.buffered();
    const padded = std.mem.alignForward(u64, size, 512);
    std.debug.assert(padded + 512 <= bytes.len);
    const offset = bytes.len - @as(usize, @intCast(padded)) - 512;
    const header: *Header = @ptrCast(bytes[offset..][0..512]);
    try encode(bytes[offset + 108 ..][0..8], ids.uid);
    try encode(bytes[offset + 116 ..][0..8], ids.gid);
    @memset(&header.checksum, ' ');
    try header.updateChecksum();
}

test "copy tar encodes and validates numeric ownership" {
    var buffer: [2048]u8 = @splat(0);
    var output = std.Io.Writer.fixed(&buffer);
    var tar: std.tar.Writer = .{ .underlying_writer = &output };
    try tar.writeFileBytes("file", "abc", .{});
    const ids: Ids = .{ .uid = 123, .gid = 4000000 };
    try stamp(&output, 3, ids);
    try std.testing.expectEqual(ids, try decode(buffer[0..512]));
    var reader = std.Io.Reader.fixed(output.buffered());
    var names: [64]u8 = @splat(0);
    var links: [64]u8 = @splat(0);
    var it = std.tar.Iterator.init(&reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    try std.testing.expectEqualStrings("file", (try it.next()).?.name);
    try std.testing.expectError(error.InvalidCopyOwner, number(&@as([8]u8, @splat(0xff))));
}

test "PAX numeric owner overrides header and rejects invalid owner" {
    const ids = try paxOwner("11 uid=123\n11 gid=456\n", .{ .uid = 0, .gid = 0 });
    try std.testing.expectEqual(Ids{ .uid = 123, .gid = 456 }, ids);
    try std.testing.expectError(error.InvalidCopyOwner, paxOwner("9 uid=-1\n", ids));
}
