// macOS 27.2 SDK sys/attr.h, sys/vnode.h and getattrlistbulk(2).
// The owner holds only one directory open during each membership check.
// No path from an attribute record authorizes a file open.
const std = @import("std");
const sdk = @import("c");
const c = std.c;
const wire = @import("replica.zig");

const common = sdk.ATTR_CMN_RETURNED_ATTRS | sdk.ATTR_CMN_ERROR | sdk.ATTR_CMN_NAME |
    sdk.ATTR_CMN_DEVID | sdk.ATTR_CMN_OBJTYPE | sdk.ATTR_CMN_MODTIME |
    sdk.ATTR_CMN_CHGTIME | sdk.ATTR_CMN_FILEID;
const file = sdk.ATTR_FILE_LINKCOUNT | sdk.ATTR_FILE_DATALENGTH;
const Stamp = struct {
    device: i32,
    inode: u64,
    size: i64,
    modified: c.timespec,
    changed: c.timespec,

    fn from(stat: c.Stat) Stamp {
        return .{
            .device = stat.dev,
            .inode = stat.ino,
            .size = stat.size,
            .modified = stat.mtimespec,
            .changed = stat.ctimespec,
        };
    }
};

const Record = struct {
    length: usize,
    name: []const u8,
    stamp: ?Stamp,
};

// Directory names can follow the common fields immediately (offset 84).
// The returned bitmap precedes errno and the four-byte packed fields.
fn int(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn time(bytes: []const u8, offset: usize) !c.timespec {
    const ns = int(i64, bytes, offset + 8);
    if (ns < 0 or ns >= std.time.ns_per_s) return error.BadTime;
    return .{ .sec = int(i64, bytes, offset), .nsec = ns };
}

fn decode(bytes: []const u8) !Record {
    if (bytes.len < 88) return error.ShortRecord;
    const length = int(u32, bytes, 0);
    if (length < 88 or length > bytes.len or length % 8 != 0) return error.BadLength;
    if (int(u32, bytes, 4) != common or int(u32, bytes, 24) != 0) return error.MissingAttributes;
    const relative = int(i32, bytes, 28);
    const size = int(u32, bytes, 32);
    if (relative < 56 or size < 2 or size > 256) return error.BadName;
    const start = 28 + @as(usize, @intCast(relative));
    if (start > length or size > length - start) return error.BadName;
    const name = bytes[start..][0 .. size - 1];
    if (bytes[start + size - 1] != 0 or std.mem.indexOfAny(u8, name, "/\x00") != null)
        return error.BadName;
    const stamp: ?Stamp = switch (int(u32, bytes, 40)) {
        sdk.VDIR => null,
        sdk.VREG => blk: {
            if (start < 96 or int(u32, bytes, 16) != file or int(u32, bytes, 84) != 1)
                return error.UnsupportedEntry;
            const data_len = int(i64, bytes, 88);
            if (data_len < 0 or data_len > wire.file_max) return error.BadSize;
            break :blk .{
                .device = int(i32, bytes, 36),
                .inode = int(u64, bytes, 76),
                .size = data_len,
                .modified = try time(bytes, 44),
                .changed = try time(bytes, 60),
            };
        },
        else => return error.UnsupportedEntry,
    };
    return .{ .length = length, .name = name, .stamp = stamp };
}

pub fn For(comptime capacity: usize) type {
    return struct {
        const Bulk = @This();
        const Bits = std.StaticBitSet(capacity);
        stamps: [capacity]Stamp,
        slots: [capacity]usize,
        seen: Bits,
        changed: Bits,
        buffer: [32768]u8 align(8),

        pub fn record(self: *Bulk, slot: usize, stat: c.Stat) void {
            self.stamps[slot] = Stamp.from(stat);
        }

        pub fn matches(self: *const Bulk, slot: usize, stat: c.Stat) bool {
            return stat.nlink == 1 and c.S.ISREG(stat.mode) and
                std.meta.eql(self.stamps[slot], Stamp.from(stat));
        }

        fn directory(self: *Bulk, index: *const wire.IndexFor(capacity), fd: c_int, prefix: []const u8) !void {
            var attrs = sdk.struct_attrlist{
                .bitmapcount = sdk.ATTR_BIT_MAP_COUNT,
                .commonattr = common,
                .fileattr = file,
            };
            for (0..index.count + 1) |_| {
                const n = sdk.getattrlistbulk(fd, &attrs, &self.buffer, self.buffer.len, sdk.FSOPT_PACK_INVAL_ATTRS);
                if (n == 0) return;
                if (n < 0 or n > self.buffer.len / 88) return error.Enumeration;
                var offset: usize = 0;
                for (0..@intCast(n)) |_| {
                    const item = try decode(self.buffer[offset..]);
                    offset += item.length;
                    var buf: [255]u8 = undefined;
                    const path = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{
                        prefix, if (prefix.len == 0) "" else "/", item.name,
                    });
                    const pos = index.position(path) orelse return error.Membership;
                    if (self.seen.isSet(pos)) return error.Membership;
                    self.seen.set(pos);
                    if ((index.entries[pos].digest == null) != (item.stamp == null))
                        return error.Membership;
                    if (item.stamp) |stamp| {
                        const slot = self.slots[pos];
                        if (!std.meta.eql(stamp, self.stamps[slot])) self.changed.set(slot);
                    }
                }
            }
            return error.Enumeration;
        }

        // Editors often rename an unindexed temporary file over a known
        // sibling. Verify that whole directory, including missing children.
        pub fn inspectParent(
            self: *Bulk,
            index: *const wire.IndexFor(capacity),
            root: c_int,
            confined: u32,
            parent: []const u8,
        ) !void {
            const prefix = if (parent.len == 0) "" else blk: {
                const pos = index.position(parent) orelse return error.Membership;
                const entry = index.entries[pos];
                if (entry.digest != null) return error.Membership;
                break :blk entry.path;
            };
            var buf: [256]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&buf, "{s}", .{
                if (prefix.len == 0) "." else prefix,
            }, 0);
            const fd = c.openat(root, name.ptr, @bitCast(confined | sdk.O_DIRECTORY));
            if (fd < 0) return error.OpenDirectory;
            defer std.debug.assert(c.close(fd) == 0);
            self.seen = .empty;
            self.changed = .empty;
            try self.directory(index, fd, prefix);
            for (index.items(), 0..) |item, pos| {
                if (!std.mem.startsWith(u8, item.path, prefix)) continue;
                if (prefix.len > 0 and (item.path.len == prefix.len or
                    item.path[prefix.len] != '/')) continue;
                const start = prefix.len + @as(usize, @intFromBool(prefix.len != 0));
                if (std.mem.indexOfScalar(u8, item.path[start..], '/') != null) continue;
                if (!self.seen.isSet(pos)) return error.Membership;
            }
        }

        pub fn inspect(self: *Bulk, index: *const wire.IndexFor(capacity), root: c_int, confined: u32) !void {
            self.seen = .empty;
            self.changed = .empty;
            // A fresh open gives each scan an independent directory cursor.
            const flags: c.O = @bitCast(confined | sdk.O_DIRECTORY);
            {
                const fd = c.openat(root, ".", flags);
                if (fd < 0) return error.OpenRoot;
                defer std.debug.assert(c.close(fd) == 0);
                try self.directory(index, fd, "");
            }
            for (index.items(), 0..) |entry, pos| {
                if (entry.digest != null) continue;
                if (!self.seen.isSet(pos)) return error.Membership;
                var buf: [256]u8 = undefined;
                const path = try std.fmt.bufPrintSentinel(&buf, "{s}", .{entry.path}, 0);
                const fd = c.openat(root, path.ptr, flags);
                if (fd < 0) return error.OpenDirectory;
                defer std.debug.assert(c.close(fd) == 0);
                try self.directory(index, fd, entry.path);
            }
            if (self.seen.count() != index.count) return error.Membership;
        }
    };
}

test "arm64 packed file attributes reject invalid bounds, links and incomplete results" {
    const t = std.testing;
    var bytes: [104]u8 = @splat(0);
    bytes[0] = 104;
    bytes[4..8].* = .{ 11, 12, 0, 162 };
    bytes[16..18].* = .{ 1, 2 };
    bytes[28] = 68;
    bytes[32] = 2;
    bytes[40] = 1;
    bytes[76] = 37;
    bytes[84] = 1;
    bytes[88] = 3;
    bytes[96] = 'a';
    var dir = bytes[0..88].*;
    dir[0] = 88;
    dir[16..18].* = .{ 0, 0 };
    dir[28] = 56;
    dir[40] = 2;
    dir[84] = 'd';
    const directory_record = try decode(&dir);
    try t.expectEqualStrings("d", directory_record.name);
    try t.expect(directory_record.stamp == null);
    const item = try decode(&bytes);
    try t.expectEqualStrings("a", item.name);
    try t.expectEqual(37, item.stamp.?.inode);
    try t.expectEqual(3, item.stamp.?.size);
    for (0..bytes.len) |length| {
        if (decode(bytes[0..length])) |_| return error.AcceptedShortRecord else |_| {}
    }
    for ([_]usize{ 0, 4, 16, 24, 31, 35, 40, 59, 75, 84, 95, 97 }) |offset| {
        var bad = bytes;
        bad[offset] = 255;
        if (decode(&bad)) |_| return error.AcceptedBadRecord else |_| {}
    }
}
