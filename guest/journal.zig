// Fixture v1. The single writer atomically replaces .journal before changing
// any inputs (busy), then publishes a stable batch before signaling the guest.
// Little-endian head u32, state u8, count u8, four (generation u32, file u8)
// slots. No host-supplied strings become guest paths.
const std = @import("std");
const Io = std.Io;
const slots = 4;
const width = 5;
const header = 6;
const Record = [header + width * slots]u8;
pub const packages = 8;
pub const parts = 12;
pub const large = 64 * 1024;
const file_count = packages * (parts + 1);
const Files = std.bit_set.Static(file_count);
const all = Files.full;

comptime {
    std.debug.assert(@sizeOf(Record) == 26);
    std.debug.assert(file_count <= std.math.maxInt(u8));
    std.debug.assert(packages == @bitSizeOf(u8));
}

pub fn size(group: usize, index: usize) usize {
    std.debug.assert(group < packages and index <= parts);
    if (index == parts) return 1;
    return if (group == packages - 1 and index == parts - 1) large else 128;
}

pub const Transfer = struct {
    files: usize = 0,
    bytes: usize = 0,
    records: usize = 0,
    dirty: u8 = 0,
};

fn number(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

fn changes(record: *const Record, previous: ?u32) Files {
    const base = previous orelse return all;
    const head = number(record);
    const count = record[5];
    // A directory change, overflow or unknown event requires a clean scan.
    if (record[4] != 0 or count > slots or head <= base) return all;
    if (head - base != count) return all;
    var files = Files.empty;
    for (0..count) |i| {
        const event = record[header + i * width ..][0..width];
        if (number(event) != base + i + 1 or event[4] >= file_count) return all;
        files.set(event[4]);
    }
    return files;
}

fn fetch(io: Io, dir: Io.Dir, name: []const u8, buf: []u8) !void {
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    if (try file.readPositionalAll(io, buf, 0) != buf.len - 1) return error.WrongLength;
}

fn snapshot(io: Io, root: Io.Dir, stats: *Transfer) !Record {
    var buf: [@sizeOf(Record) + 1]u8 = undefined;
    try fetch(io, root, ".journal", &buf);
    stats.records += 1;
    return buf[0..@sizeOf(Record)].*;
}

pub const Hook = union(enum) {
    none,
    interrupt,
    race: struct { log: Io.File, marker: Io.File, step: u8 = 22 },
};

pub fn wait(io: Io, marker: Io.File, step: u8) !void {
    for (0..32768) |_| {
        var byte: [1]u8 = undefined;
        if (try marker.readPositional(io, &.{&byte}, 0) != 1) return error.BadMarker;
        if (byte[0] == step) return;
        if (byte[0] != step - 1) return error.BadMarker;
    }
    return error.EditTimeout;
}

pub const Mirror = struct {
    source: Io.Dir,
    dir: Io.Dir,
    generation: ?u32 = null,

    fn copy(self: *Mirror, io: Io, id: usize, stats: *Transfer) !void {
        const group = id / (parts + 1);
        const part = id % (parts + 1);
        var path: [32]u8 = undefined;
        const name = if (part == parts)
            try std.fmt.bufPrint(&path, "pkg{d}/dep", .{group})
        else
            try std.fmt.bufPrint(&path, "pkg{d}/part{d}", .{ group, part });
        const len = size(group, part);
        var buf: [large + 1]u8 = undefined;
        try fetch(io, self.source, name, buf[0 .. len + 1]);
        try self.dir.writeFile(io, .{ .sub_path = name, .data = buf[0..len] });
        stats.files += 1;
        stats.bytes += len;
        stats.dirty |= @as(u8, 1) << @intCast(group);
    }

    // The sole guest owner joins readers before starting another sync.
    // No reader sees partial writes. Errors invalidate the replica until
    // a complete, stable pass succeeds. Retries never extend the budget.
    pub fn sync(self: *Mirror, io: Io, hook: Hook) !Transfer {
        var previous = self.generation;
        self.generation = null;
        var stats = Transfer{};
        for (0..8) |_| {
            const before = try snapshot(io, self.source, &stats);
            if (before[4] == 1) {
                previous = null;
                continue;
            }
            const files = changes(&before, previous);
            var it = files.iterator(.{});
            for (0..file_count) |_| {
                const id = it.next() orelse break;
                try self.copy(io, id, &stats);
                if (stats.files == 1) switch (hook) {
                    .none => {},
                    .interrupt => return error.Cancelled,
                    .race => |peer| {
                        try peer.log.writeStreamingAll(io, "cycle edit\n");
                        try wait(io, peer.marker, peer.step);
                    },
                };
            }
            const after = try snapshot(io, self.source, &stats);
            if (std.mem.eql(u8, &before, &after)) {
                self.generation = number(&after);
                return stats;
            }
            previous = null;
        }
        return error.UnstableJournal;
    }
};

test "only a contiguous bounded batch can select individual inputs" {
    var record: Record = @splat(0);
    record[0..16].* = .{ 9, 0, 0, 0, 0, 2, 8, 0, 0, 0, 103, 9, 0, 0, 0, 1 };
    try std.testing.expectEqual(2, changes(&record, 7).count());
    try std.testing.expectEqual(file_count, changes(&record, 6).count());
    try std.testing.expectEqual(file_count, changes(&record, 10).count());
    record[15] = 103;
    try std.testing.expectEqual(1, changes(&record, 7).count());
    record[15] = 104;
    try std.testing.expectEqual(file_count, changes(&record, 7).count());
    record[5] = 255;
    try std.testing.expectEqual(file_count, changes(&record, 7).count());
}
