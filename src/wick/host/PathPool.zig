// Worker-owned storage. Blocks never move, so releasing any path immediately
// makes its space available to another lookup without compacting live paths.
const Pool = @This();
const std = @import("std");
const assert = std.debug.assert;

pub const Buffer = [1024]u8; // Includes the terminating NUL used by openat.
const payload = 62;
const Block = struct { bytes: [payload]u8, next: u16 };
const end = std.math.maxInt(u16);
const blocks_per_path = std.math.divCeil(usize, @sizeOf(Buffer) - 1, payload) catch unreachable;
pub const capacity = 8192;
pub const storage_bytes = capacity * @sizeOf(Block);
pub const Path = struct { first: u16 = end, len: u16 = 0 };

blocks: []Block = &.{},
unused: u16 = 0,
free: u16 = end,
live: usize = 0,
peak: usize = 0,

comptime {
    assert(@sizeOf(Block) == 64);
    assert(capacity < end);
    assert(@sizeOf(Buffer) < end);
}

pub fn init() !Pool {
    return .{ .blocks = try std.heap.page_allocator.alloc(Block, capacity) };
}

pub fn deinit(self: *Pool) void {
    std.heap.page_allocator.free(self.blocks);
    self.* = .{};
}

pub fn reset(self: *Pool) void {
    self.unused = 0;
    self.free = end;
    self.live = 0;
}

pub fn pressured(self: *const Pool, reserved_paths: usize) bool {
    return capacity - self.live < (reserved_paths + 1) * blocks_per_path;
}

pub fn store(self: *Pool, bytes: []const u8) error{Full}!Path {
    assert(bytes.len > 0 and bytes.len < @sizeOf(Buffer));
    // Check the entire chain before modifying the free list.
    if (bytes.len > (capacity - self.live) * payload) return error.Full;
    var path = Path{ .len = @intCast(bytes.len) };
    const last = (bytes.len - 1) / payload;
    for (0..last + 1) |i| {
        var index = self.free;
        if (index == end) {
            index = self.unused;
            self.unused += 1;
        } else {
            self.free = self.blocks[index].next;
        }
        const block = &self.blocks[index];
        const suffix = bytes[(last - i) * payload ..];
        const length = @min(payload, suffix.len);
        @memcpy(block.bytes[0..length], suffix[0..length]);
        block.next = path.first;
        path.first = index;
        self.live += 1;
    }
    self.peak = @max(self.peak, self.live);
    return path;
}

pub fn load(self: *const Pool, path: Path, buffer: *Buffer) [:0]u8 {
    var index = path.first;
    var offset: usize = 0;
    while (offset < path.len) {
        const block = &self.blocks[index];
        const length = @min(payload, path.len - offset);
        @memcpy(buffer[offset..][0..length], block.bytes[0..length]);
        offset += length;
        index = block.next;
    }
    assert(index == end);
    buffer[offset] = 0;
    return buffer[0..offset :0];
}

// A repeated LOOKUP already has a contiguous path. Compare in place instead
// of copying the stored path into another 1 KiB buffer on every cache hit.
pub fn eql(self: *const Pool, path: Path, bytes: []const u8) bool {
    if (bytes.len != path.len) return false;
    var index = path.first;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const block = &self.blocks[index];
        const length = @min(payload, bytes.len - offset);
        if (!std.mem.eql(u8, block.bytes[0..length], bytes[offset..][0..length])) return false;
        offset += length;
        index = block.next;
    }
    assert(index == end);
    return true;
}

pub fn release(self: *Pool, path: Path) void {
    var index = path.first;
    var offset: usize = 0;
    while (offset < path.len) : (offset += payload) {
        const block = &self.blocks[index];
        const next = block.next;
        block.next = self.free;
        self.free = index;
        self.live -= 1;
        index = next;
    }
    assert(index == end);
}

test "fragmented paths round trip, failed admissions are atomic and reset reclaims all blocks" {
    var pool = try Pool.init();
    defer pool.deinit();
    var bytes: Buffer = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @intCast(1 + i % 255);
    var out: Buffer = undefined;
    for ([_]usize{ 1, payload, payload + 1, bytes.len - 1 }) |len| {
        const path = try pool.store(bytes[0..len]);
        const restored = pool.load(path, &out);
        try std.testing.expectEqualSlices(u8, bytes[0..len], restored);
        try std.testing.expectEqual(@as(u8, 0), out[len]);
        pool.release(path);
    }
    var paths: [capacity]Path = undefined;
    for (&paths) |*path| path.* = try pool.store("a");
    for (0..blocks_per_path - 1) |i| pool.release(paths[2 * i]);
    try std.testing.expectError(error.Full, pool.store(bytes[0 .. bytes.len - 1]));
    pool.release(paths[2 * (blocks_per_path - 1)]);
    const long = try pool.store(bytes[0 .. bytes.len - 1]);
    try std.testing.expectEqualSlices(u8, bytes[0 .. bytes.len - 1], pool.load(long, &out));
    try std.testing.expect(pool.eql(long, bytes[0 .. bytes.len - 1]));
    try std.testing.expect(!pool.eql(long, &bytes));
    bytes[bytes.len - 2] ^= 1;
    try std.testing.expect(!pool.eql(long, bytes[0 .. bytes.len - 1]));
    try std.testing.expectEqualStrings("a", pool.load(paths[1], &out));
    try std.testing.expectEqual(capacity, pool.live);
    pool.reset();
    try std.testing.expectEqual(@as(usize, 0), pool.live);
    try std.testing.expectEqualStrings("new", pool.load(try pool.store("new"), &out));
}
