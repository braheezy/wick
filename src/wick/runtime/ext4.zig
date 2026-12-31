// Linux v6.12.121 Documentation/filesystems/ext4/{overview,globals,dynamic}.rst,
// fs/ext4/{ext4.h,ext4_extents.h}. Only the fresh Wick layouts are supported.
// Each group starts with a contiguous allocated prefix. The initial tree fits
// in group zero, with one extent per inode and one block per directory.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const assert = std.debug.assert;
const block_bytes = 4096;
const blocks_per_group = block_bytes * 8;
const group_mib = 128;
const max_groups = 128 * 1024 / group_mib;
const descriptor_bytes = 64;
const inode_bytes = 256;
const inodes_per_block = block_bytes / inode_bytes;
const journal_inode = 8;
const root_inode = 2;
const first_inode = 11;
const max_entries = 64;
const Block = [block_bytes]u8;
const Inode = [inode_bytes]u8;
const UUID = [16]u8;

comptime {
    assert(blocks_per_group * block_bytes == group_mib * 1024 * 1024);
    assert(blocks_per_group <= 32768); // Largest initialized ext4 extent.
    assert(max_groups * blocks_per_group <= std.math.maxInt(u32));
    assert(max_entries + first_inode <= 1024);
}

// The caller supplies a bounded, parent-first manifest and owns all open
// files until format returns. No guest pathname is opened on the host.
pub const Entry = struct {
    path: Str,
    source: union(enum) {
        directory,
        file: Io.File,
        executable: Io.File,
        text: Str,
        program: Str,
    } = .directory,

    fn size(self: Entry, io: Io) !u32 {
        const bytes = switch (self.source) {
            .directory => return block_bytes,
            .text, .program => |text| text.len,
            .file, .executable => |file| blk: {
                const stat = try file.stat(io);
                if (stat.kind != .file) return error.InvalidSeedFile;
                break :blk stat.size;
            },
        };
        if (bytes == 0 or bytes > group_mib * 1024 * 1024) return error.InvalidSeedSize;
        return @intCast(bytes);
    }
};

const Image = struct {
    io: Io,
    file: Io.File,
    uuid: UUID,
    time: u32,
    blocks: u32,
    groups: u32,
    inodes_per_group: u32,
    descriptor_blocks: u32,
    journal_blocks: u32,
    journal_group: u32,

    fn bitmaps(self: *const Image, group: u32) u32 {
        const prefix = if (hasSuper(group)) 1 + self.descriptor_blocks else 0;
        return group * blocks_per_group + prefix;
    }

    fn dataStart(self: *const Image, group: u32) u32 {
        return self.bitmaps(group) + 2 + self.inodes_per_group / inodes_per_block;
    }

    fn write(self: *const Image, block: u32, bytes: Str) !void {
        assert(block < self.blocks);
        assert(bytes.len <= offset(self.blocks - block));
        try self.file.writePositionalAll(self.io, bytes, offset(block));
    }

    fn writeInode(self: *const Image, number: u32, inode: *Inode) !void {
        assert(number > 0 and number <= self.inodes_per_group);
        const sum = self.inodeChecksum(number, inode);
        put16(inode, 0x7c, @truncate(sum));
        if (inode[0x80] != 0) put16(inode, 0x82, @truncate(sum >> 16));
        const table = offset(self.bitmaps(0) + 2);
        try self.file.writePositionalAll(self.io, inode, table + (number - 1) * inode_bytes);
    }

    fn inodeChecksum(self: *const Image, number: u32, bytes: Str) u32 {
        // New inodes have generation zero. Directory blocks use the same prefix.
        return checksum(&.{ &self.uuid, &little(number), &little(0), bytes });
    }
};

fn offset(block: u32) u64 {
    return @as(u64, block) * block_bytes;
}

fn put16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

fn put32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

fn little(value: u32) [4]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u32, value));
}

// Linux v6.12.121 fs/ext4/{super,bitmap,inode,namei}.c. ext4 stores the
// running CRC-32C without the final complement used by iSCSI.
fn checksum(parts: []const Str) u32 {
    var crc = std.hash.crc.@"CRC-32/ISCSI".init();
    for (parts) |part| crc.update(part);
    return ~crc.final();
}

pub fn format(io: Io, file: Io.File, size_mib: u32, entries: []const Entry) !void {
    if (size_mib != 16 and (size_mib < group_mib or size_mib % group_mib != 0 or
        size_mib > max_groups * group_mib)) return error.InvalidDiskSize;
    if (entries.len > max_entries - 2) return error.TooManyEntries;
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size != 0) return error.ExpectedEmptyDisk;
    const groups = (size_mib + group_mib - 1) / group_mib;
    const now = Io.Clock.real.now(io).toSeconds();
    // SAFETY: random fills every byte before the version and variant bits are set.
    var uuid: UUID = undefined;
    io.random(&uuid);
    uuid[6] = (uuid[6] & 0x0f) | 0x40;
    uuid[8] = (uuid[8] & 0x3f) | 0x80;
    const image = Image{
        .io = io,
        .file = file,
        .uuid = uuid,
        .time = std.math.cast(u32, now) orelse return error.InvalidTime,
        .blocks = size_mib * (1024 * 1024 / block_bytes),
        .groups = groups,
        // The 768 MiB workspace fixture needs at least 145,000 inodes.
        .inodes_per_group = switch (size_mib) {
            16 => 1024,
            768 => 24576,
            else => 8192,
        },
        .descriptor_blocks = (groups * descriptor_bytes + block_bytes - 1) / block_bytes,
        .journal_blocks = if (size_mib == 16) 1024 else if (size_mib <= 1024) 8192 else 16384,
        .journal_group = if (groups > 1) 1 else 0,
    };
    // Unwritten blocks of this newly extended file read as zero, including
    // the unused inode tables and the empty journal transaction area.
    try file.setLength(io, offset(image.blocks));
    for (1..first_inode) |number| {
        if (number == root_inode or number == journal_inode) continue;
        var reserved: Inode = @splat(0);
        try image.writeInode(@intCast(number), &reserved);
    }
    const journal = try writeJournal(&image);
    const usage = try writeTree(&image, entries);
    try writeGroups(&image, usage, &journal);
}

const FileInfo = struct {
    mode: u16,
    links: u16,
    bytes: u32,
    start: u32,

    fn blocks(self: FileInfo) u32 {
        return (self.bytes + block_bytes - 1) / block_bytes;
    }

    fn encode(self: FileInfo, time: u32) Inode {
        const count = self.blocks();
        assert(count > 0 and count <= blocks_per_group);
        var inode: Inode = @splat(0);
        put16(&inode, 0, self.mode);
        put32(&inode, 4, self.bytes);
        for ([_]usize{ 8, 12, 16, 0x90 }) |at| put32(&inode, at, time);
        put16(&inode, 26, self.links);
        put32(&inode, 28, count * (block_bytes / 512));
        put32(&inode, 32, 0x80000); // EXT4_EXTENTS_FL.
        put16(&inode, 0x80, 32); // i_extra_isize.
        // ext4_extent_header followed by a leaf mapping logical block zero.
        put16(&inode, 40, 0xf30a);
        put16(&inode, 42, 1);
        put16(&inode, 44, 4);
        put16(&inode, 56, @intCast(count));
        put32(&inode, 60, self.start);
        return inode;
    }
};

// Linux v6.12.121 include/linux/jbd2.h, journal_superblock_s. Unlike ext4,
// JBD2 uses big-endian integers. Sequence one and start zero mean clean.
fn writeJournal(image: *const Image) !Inode {
    const info = FileInfo{
        .mode = 0o100600,
        .links = 1,
        .bytes = image.journal_blocks * block_bytes,
        .start = image.dataStart(image.journal_group),
    };
    var block: Block = @splat(0);
    std.mem.writeInt(u32, block[0..4], 0xc03b3998, .big);
    std.mem.writeInt(u32, block[4..8], 4, .big); // JBD2_SUPERBLOCK_V2.
    std.mem.writeInt(u32, block[12..16], block_bytes, .big);
    std.mem.writeInt(u32, block[16..20], image.journal_blocks, .big);
    std.mem.writeInt(u32, block[20..24], 1, .big);
    std.mem.writeInt(u32, block[24..28], 1, .big);
    @memcpy(block[48..64], &image.uuid);
    std.mem.writeInt(u32, block[64..68], 1, .big);
    try image.write(info.start, &block);
    var inode = info.encode(image.time);
    try image.writeInode(journal_inode, &inode);
    return inode;
}

const Usage = struct {
    blocks: u32 = 0,
    inodes: u16,
    directories: u16 = 0,
};

const Node = struct {
    entry: Entry,
    parent: u32,
    number: u32,

    fn init(previous: []const Node, entry: Entry) !Node {
        const path = entry.path;
        if (path.len == 0 or path.len > 255 or path[0] == '/' or path[path.len - 1] == '/' or
            std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidSeedName;
        const split = std.mem.lastIndexOfScalar(u8, path, '/');
        const parent = if (split) |at| path[0..at] else "";
        const name = if (split) |at| path[at + 1 ..] else path;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
            return error.InvalidSeedName;
        var directory: ?u32 = null;
        for (previous) |node| {
            if (std.mem.eql(u8, path, node.entry.path)) return error.DuplicateEntry;
            if (node.entry.source == .directory and std.mem.eql(u8, parent, node.entry.path))
                directory = node.number;
        }
        return .{
            .entry = entry,
            .parent = directory orelse return error.MissingParent,
            .number = @intCast(first_inode + previous.len - 1),
        };
    }
};

fn writeTree(image: *const Image, entries: []const Entry) !Usage {
    var storage: [max_entries]Node = undefined;
    const nodes = storage[0 .. entries.len + 2];
    nodes[0] = .{ .entry = .{ .path = "" }, .parent = root_inode, .number = root_inode };
    nodes[1] = try Node.init(nodes[0..1], .{ .path = "lost+found" });
    for (entries, 2..) |entry, index| nodes[index] = try Node.init(nodes[0..index], entry);

    var usage = Usage{ .inodes = @intCast(nodes[nodes.len - 1].number) };
    var next = image.dataStart(0);
    if (image.journal_group == 0) next += image.journal_blocks;
    const limit = @min(blocks_per_group, image.blocks);
    for (nodes) |node| {
        var info = FileInfo{
            .mode = switch (node.entry.source) {
                .directory => if (node.number == first_inode) 0o40700 else 0o40755,
                .executable, .program => 0o100755,
                .file, .text => 0o100644,
            },
            .links = 1,
            .bytes = try node.entry.size(image.io),
            .start = next,
        };
        if (info.blocks() > limit - next) return error.SeedTooLarge;
        switch (node.entry.source) {
            .directory => {
                usage.directories += 1;
                info.links = try writeDirectory(image, node, nodes, next);
            },
            .text, .program => |text| try image.write(next, text),
            .file, .executable => |file| try copyFile(image, file, info),
        }
        var inode = info.encode(image.time);
        try image.writeInode(node.number, &inode);
        next += info.blocks();
        usage.blocks += info.blocks();
    }
    return usage;
}

fn copyFile(image: *const Image, input: Io.File, info: FileInfo) !void {
    var buffer: [64 * 1024]u8 = undefined;
    var pos: u32 = 0;
    while (pos < info.bytes) {
        const size = @min(buffer.len, info.bytes - pos);
        if (try input.readPositionalAll(image.io, buffer[0..size], pos) != size)
            return error.TruncatedSeed;
        try image.file.writePositionalAll(image.io, buffer[0..size], offset(info.start) + pos);
        pos += size;
    }
}

// ext4_dir_entry_2 records are four-byte aligned. The final record covers
// all free space up to the twelve-byte ext4_dir_entry_tail checksum.
const Directory = struct {
    data: Block = @splat(0),
    next: usize = 0,
    last: usize = 0,
    const end = block_bytes - 12;

    fn add(self: *Directory, number: u32, name: Str, directory: bool) !void {
        const length = std.mem.alignForward(usize, 8 + name.len, 4);
        if (length > end - self.next) return error.DirectoryFull;
        const record = self.data[self.next..][0..length];
        put32(record, 0, number);
        put16(record, 4, @intCast(length));
        record[6] = @intCast(name.len);
        record[7] = if (directory) 2 else 1;
        @memcpy(record[8..][0..name.len], name);
        self.last = self.next;
        self.next += length;
    }
};

fn writeDirectory(image: *const Image, node: Node, nodes: []const Node, block: u32) !u16 {
    var dir = Directory{};
    var links: u16 = 2;
    try dir.add(node.number, ".", true);
    try dir.add(node.parent, "..", true);
    for (nodes[1..]) |child| {
        if (child.parent != node.number) continue;
        const directory = child.entry.source == .directory;
        if (directory) links += 1;
        try dir.add(child.number, std.fs.path.basename(child.entry.path), directory);
    }
    const end = Directory.end;
    put16(&dir.data, dir.last + 4, @intCast(end - dir.last));
    put16(&dir.data, end + 4, 12);
    dir.data[end + 7] = 0xde;
    put32(&dir.data, end + 8, image.inodeChecksum(node.number, dir.data[0..end]));
    try image.write(block, &dir.data);
    return links;
}

// SPARSE_SUPER places backup copies in group one and powers of 3, 5 and 7.
fn hasSuper(group: u32) bool {
    if (group <= 1) return true;
    for ([_]u32{ 3, 5, 7 }) |base| {
        var power = base;
        while (power < group) power *= base;
        if (power == group) return true;
    }
    return false;
}

// Bits beyond the end of a short group or inode bitmap are never allocatable.
fn bitmap(used: u32, capacity: u32) Block {
    assert(used <= capacity and capacity <= blocks_per_group);
    assert(capacity % 8 == 0);
    var bits: Block = @splat(0xff);
    @memset(bits[used / 8 .. capacity / 8], 0);
    if (used % 8 != 0) bits[used / 8] = (@as(u8, 1) << @intCast(used % 8)) - 1;
    return bits;
}

fn writeGroups(image: *const Image, usage: Usage, journal: *const Inode) !void {
    var table: [max_groups * descriptor_bytes]u8 = @splat(0);
    var free_blocks: u32 = 0;
    for (0..image.groups) |index| {
        const group: u32 = @intCast(index);
        var used = image.dataStart(group) - group * blocks_per_group;
        if (group == image.journal_group) used += image.journal_blocks;
        if (group == 0) used += usage.blocks;
        const capacity = @min(image.blocks, blocks_per_group);
        const allocated = if (group == 0) usage.inodes else 0;
        const blocks = bitmap(used, capacity);
        const inodes = bitmap(allocated, image.inodes_per_group);
        const start = image.bitmaps(group);
        try image.write(start, &blocks);
        try image.write(start + 1, &inodes);

        const desc = table[index * descriptor_bytes ..][0..descriptor_bytes];
        put32(desc, 0, start);
        put32(desc, 4, start + 1);
        put32(desc, 8, start + 2);
        put16(desc, 12, @intCast(capacity - used));
        const free_inodes: u16 = @intCast(image.inodes_per_group - allocated);
        put16(desc, 14, free_inodes);
        if (group == 0) put16(desc, 16, usage.directories);
        put16(desc, 18, 4); // EXT4_BG_INODE_ZEROED.
        put16(desc, 28, free_inodes);
        const block_crc = checksum(&.{ &image.uuid, &blocks });
        const inode_crc = checksum(&.{ &image.uuid, inodes[0 .. image.inodes_per_group / 8] });
        put16(desc, 24, @truncate(block_crc));
        put16(desc, 26, @truncate(inode_crc));
        put16(desc, 56, @truncate(block_crc >> 16));
        put16(desc, 58, @truncate(inode_crc >> 16));
        put16(desc, 30, @truncate(checksum(&.{ &image.uuid, &little(group), desc })));
        free_blocks += capacity - used;
    }
    var super = superblock(image, usage, journal, free_blocks);
    for (0..image.groups) |index| {
        const group: u32 = @intCast(index);
        if (!hasSuper(group)) continue;
        const start = group * blocks_per_group;
        put16(&super, 0x3a, if (group == 0) 1 else 0);
        put16(&super, 0x5a, @intCast(group));
        put32(&super, 0x3fc, checksum(&.{super[0..0x3fc]}));
        const pos = if (group == 0) 1024 else offset(start);
        try image.file.writePositionalAll(image.io, &super, pos);
        try image.write(start + 1, table[0 .. image.descriptor_blocks * block_bytes]);
    }
}

fn superblock(image: *const Image, usage: Usage, journal: *const Inode, free: u32) [1024]u8 {
    // ext4_super_block offsets from Linux v6.12.121 fs/ext4/ext4.h.
    var sb: [1024]u8 = @splat(0);
    const inodes = image.inodes_per_group * image.groups;
    put32(&sb, 0x00, inodes);
    put32(&sb, 0x04, image.blocks);
    put32(&sb, 0x0c, free);
    put32(&sb, 0x10, inodes - usage.inodes);
    put32(&sb, 0x18, 2); // Block size and cluster size both 1024 << 2.
    put32(&sb, 0x1c, 2);
    put32(&sb, 0x20, blocks_per_group);
    put32(&sb, 0x24, blocks_per_group);
    put32(&sb, 0x28, image.inodes_per_group);
    put32(&sb, 0x30, image.time);
    put16(&sb, 0x36, 0xffff);
    put16(&sb, 0x38, 0xef53);
    put16(&sb, 0x3c, 2); // Remount read-only on filesystem errors.
    put32(&sb, 0x40, image.time);
    put32(&sb, 0x4c, 1); // Dynamic revision.
    put32(&sb, 0x54, first_inode);
    put16(&sb, 0x58, inode_bytes);
    put32(&sb, 0x5c, 0x2c); // HAS_JOURNAL | EXT_ATTR | DIR_INDEX.
    put32(&sb, 0x60, 0xc2); // FILETYPE | EXTENTS | 64BIT.
    // SPARSE_SUPER | LARGE_FILE | HUGE_FILE | DIR_NLINK | EXTRA_ISIZE | METADATA_CSUM.
    put32(&sb, 0x64, 0x46b);
    @memcpy(sb[0x68..0x78], &image.uuid);
    put32(&sb, 0xe0, journal_inode);
    image.io.random(sb[0xec..0xfc]);
    sb[0xfc] = 1; // Half MD4 directory hashing.
    sb[0xfd] = 1; // Backup of the journal's i_block and i_size.
    put16(&sb, 0xfe, descriptor_bytes);
    put32(&sb, 0x100, 0x0c); // Default user xattrs and ACLs.
    put32(&sb, 0x108, image.time);
    @memcpy(sb[0x10c..0x148], journal[40..100]);
    @memcpy(sb[0x14c..0x150], journal[4..8]);
    put16(&sb, 0x15c, 32);
    put16(&sb, 0x15e, 32);
    put32(&sb, 0x160, 1); // Signed directory hashes.
    sb[0x175] = 1; // CRC32C.
    put32(&sb, 0x248, image.blocks - free - usage.blocks);
    return sb;
}
