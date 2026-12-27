// Format only a fresh sparse file. Sync it before atomic publication so
// interrupted setup can never turn an existing user disk into a format target.
const std = @import("std");
const Io = std.Io;
const ext4 = @import("ext4.zig");

pub const Options = struct {
    size_mib: u32 = 1024,
    entries: []const ext4.Entry = &.{},
};

pub fn create(io: Io, dir: Io.Dir, name: []const u8, options: Options) !void {
    var pending = try dir.createFileAtomic(io, name, .{
        .permissions = .fromMode(0o600),
        .replace = false,
    });
    defer pending.deinit(io);
    try ext4.format(io, pending.file, options.size_mib, options.entries);
    try pending.file.sync(io);
    try pending.link(io);
}

// Only format a newly created, unlinked file. The VM borrows the handle
// through worker shutdown. Crashes leave no stage or volume to recover.
pub fn roots(io: Io, dir: Io.Dir, gib: u8, volume_gib: u8) !Io.File {
    const launch = @import("../container/launch.zig");
    if (gib == 0 or gib > launch.root_disk_max_gib) return error.InvalidDiskSize;
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const name = ".roots-".* ++ std.fmt.bytesToHex(nonce, .lower);
    const file = try dir.createFile(io, &name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer file.close(io);
    try dir.deleteFile(io, &name);
    try ext4.format(io, file, @as(u32, gib) * 1024, &.{});
    const header = launch.root_disk_magic.* ++ [_]u8{ gib, volume_gib };
    try file.writePositionalAll(io, &header, 0);
    return file;
}

// Standalone seed creation for the disposable guest and benchmark fixtures.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or !std.fs.path.isAbsolute(args[1])) return error.ExpectedAbsolutePathAndMiB;
    const size_mib = try std.fmt.parseInt(u32, args[2], 10);
    try create(init.io, .cwd(), args[1], .{ .size_mib = size_mib });
}

test "native volume geometry, journal, backup, and private publication" {
    // Independent field offsets from e2fsprogs 1.47.4 lib/ext2fs/ext2_fs.h
    // and the JBD2 superblock layout in Linux v6.12.121 include/linux/jbd2.h.
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try create(io, tmp.dir, "disk", .{});
    const file = try tmp.dir.openFile(io, "disk", .{});
    defer file.close(io);
    const stat = try file.stat(io);
    try t.expectEqual(1024 * 1024 * 1024, stat.size);
    try t.expectEqual(0o600, stat.permissions.toMode() & 0o777);

    var sb: [1024]u8 = undefined;
    try t.expectEqual(sb.len, try file.readPositionalAll(io, &sb, 1024));
    try t.expectEqual(65536, std.mem.readInt(u32, sb[0..4], .little));
    try t.expectEqual(262144, std.mem.readInt(u32, sb[4..8], .little));
    try t.expectEqual(249828, std.mem.readInt(u32, sb[12..16], .little));
    try t.expectEqual(65525, std.mem.readInt(u32, sb[16..20], .little));
    try t.expectEqual(0xef53, std.mem.readInt(u16, sb[56..58], .little));
    try t.expectEqual(8, std.mem.readInt(u32, sb[224..228], .little));
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(sb[0..1020]);
    try t.expectEqual(~crc, std.mem.readInt(u32, sb[1020..1024], .little));

    var backup: [1024]u8 = undefined;
    try t.expectEqual(backup.len, try file.readPositionalAll(io, &backup, 32768 * 4096));
    try t.expectEqual(1, std.mem.readInt(u16, backup[90..92], .little));
    try t.expectEqualSlices(u8, sb[104..120], backup[104..120]);
    var journal: [68]u8 = undefined;
    try t.expectEqual(journal.len, try file.readPositionalAll(io, &journal, 33284 * 4096));
    try t.expectEqual(0xc03b3998, std.mem.readInt(u32, journal[0..4], .big));
    try t.expectEqual(4096, std.mem.readInt(u32, journal[12..16], .big));
    try t.expectEqual(8192, std.mem.readInt(u32, journal[16..20], .big));
    try t.expectEqualSlices(u8, sb[104..120], journal[48..64]);
}

test "a seeded executable spans blocks and its final block is zero padded" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const data: [65537]u8 = @splat(0xa5);
    try tmp.dir.writeFile(io, .{ .sub_path = "tool", .data = &data });
    const tool = try tmp.dir.openFile(io, "tool", .{});
    defer tool.close(io);
    try create(io, tmp.dir, "seed", .{ .size_mib = 16, .entries = &.{
        .{ .path = "bin" },
        .{ .path = "bin/tool", .source = .{ .executable = tool } },
    } });
    const seed = try tmp.dir.openFile(io, "seed", .{});
    defer seed.close(io);
    // The 16 MiB fixture has a single group. Inode 13 follows the root,
    // reserved inodes, lost+found and bin. Its first extent follows bin.
    var inode: [256]u8 = undefined;
    const position = 4 * 4096 + 12 * 256;
    try t.expectEqual(inode.len, try seed.readPositionalAll(io, &inode, position));
    try t.expectEqual(0o100755, std.mem.readInt(u16, inode[0..2], .little));
    try t.expectEqual(data.len, std.mem.readInt(u32, inode[4..8], .little));
    try t.expectEqual(17, std.mem.readInt(u16, inode[56..58], .little));
    const start = std.mem.readInt(u32, inode[60..64], .little);
    try t.expectEqual(1095, start);
    var last: [4096]u8 = undefined;
    try t.expectEqual(last.len, try seed.readPositionalAll(io, &last, (start + 16) * 4096));
    try t.expectEqual(0xa5, last[0]);
    try t.expect(std.mem.allEqual(u8, last[1..], 0));
}

test "invalid layouts clean up and repeated initialization preserves existing disks" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_]u32{ 0, 17, 129, 128 * 1024 + 128 }) |size| {
        const result = create(io, tmp.dir, "disk", .{ .size_mib = size });
        try t.expectError(error.InvalidDiskSize, result);
    }
    try t.expectError(error.MissingParent, create(io, tmp.dir, "disk", .{
        .entries = &.{.{ .path = "missing/bin" }},
    }));
    try t.expectError(error.DuplicateEntry, create(io, tmp.dir, "disk", .{
        .entries = &.{.{ .path = "lost+found" }},
    }));
    var entries = tmp.dir.iterate();
    try t.expect(try entries.next(io) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "disk", .data = "original" });
    try t.expectError(error.PathAlreadyExists, create(io, tmp.dir, "disk", .{}));
    var bytes: [16]u8 = undefined;
    try t.expectEqualStrings("original", try tmp.dir.readFile(io, "disk", &bytes));
}

test "image disk is unlinked before format and leaves named volumes alone" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "volumes.ext4", .data = "original" });
    const disk = try roots(t.io, tmp.dir, 2, 32);
    defer disk.close(t.io);
    const stat = try disk.stat(t.io);
    try t.expectEqual(0, stat.nlink);
    try t.expectEqual(2 << 30, stat.size);
    var buf: [10]u8 = undefined;
    try t.expectEqual(buf.len, try disk.readPositionalAll(t.io, &buf, 0));
    try t.expectEqualStrings("WICKROOT1\x02", &buf);
    try t.expectEqualStrings("original", try tmp.dir.readFile(t.io, "volumes.ext4", &buf));
}
