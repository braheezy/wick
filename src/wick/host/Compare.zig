// macOS 27.2 SDK dispatch/queue.h and sys/unistd.h. Each job reuses a
// disjoint slice of the reply buffer. dispatch_apply_f joins every job
// before the export gate, descriptor or guest memory can be released.
const Compare = @This();
const std = @import("std");
const fs = @import("wisp").fs;
const Span = fs.Compare.Span;
const jobs = 4;
const step = fs.Compare.part_max;

fd: c_int,
offset: u64,
spans: []const Span,
scratch: []u8,
ok: [jobs]bool = @splat(false),

comptime {
    std.debug.assert(jobs * step <= fs.Reply.payload_max);
}

extern "c" fn dispatch_apply_f(
    iterations: usize,
    queue: ?*anyopaque,
    context: *anyopaque,
    work: *const fn (*anyopaque, usize) callconv(.c) void,
) void;

pub fn valid(read: fs.abi.fuse_read_in, spans: []const Span) bool {
    if (spans.len == 0 or spans.len > fs.Compare.parts_max) return false;
    if (read.offset % 4096 != 0 or read.offset >= 1 << 30) return false;
    if (read.size > (1 << 30) - read.offset) return false;
    var size: usize = 0;
    for (spans) |span| {
        if (span.len == 0 or span.len > step or span.len % 4096 != 0) return false;
        size += span.len;
    }
    return size == read.size;
}

pub fn matches(fd: c_int, offset: u64, reply: *fs.Reply) bool {
    std.debug.assert(reply.comparison.len > 0);
    var batch = Compare{
        .fd = fd,
        .offset = offset,
        .spans = reply.comparison,
        .scratch = reply.payload()[0 .. jobs * step],
    };
    const count = @min(batch.spans.len, jobs);
    dispatch_apply_f(count, null, &batch, part);
    for (batch.ok[0..count]) |ok| if (!ok) return false;
    return true;
}

fn part(context: *anyopaque, index: usize) callconv(.c) void {
    const batch: *Compare = @ptrCast(@alignCast(context));
    const spans = batch.spans;
    const count = @min(spans.len, jobs);
    std.debug.assert(index < count);
    const first = index * spans.len / count;
    const limit = (index + 1) * spans.len / count;
    var offset = batch.offset;
    for (spans[0..first]) |span| offset += span.len;
    const scratch = batch.scratch[index * step ..][0..step];
    for (spans[first..limit]) |span| {
        const buf = scratch[0..span.len];
        const n = std.c.pread(batch.fd, buf.ptr, buf.len, @intCast(offset));
        if (n != buf.len or !equal(buf, span)) return;
        offset += buf.len;
    }
    batch.ok[index] = true;
}

// The guest may change the data during comparison. Nothing read from the
// guest here controls an address, length or capability. Use unaligned
// vector loads even for a maliciously misaligned guest descriptor.
fn equal(host: []const u8, guest: Span) bool {
    std.debug.assert(host.len == guest.len and host.len % 64 == 0);
    const Vec = @Vector(16, u8);
    var diff: [4]Vec = @splat(@splat(0));
    var i: usize = 0;
    while (i < host.len) : (i += 64) {
        inline for (0..4) |j| {
            const at = i + j * 16;
            const x: Vec = host[at..][0..16].*;
            const y: *align(1) const volatile Vec = @ptrCast(guest[at..].ptr);
            diff[j] |= x ^ y.*;
        }
    }
    return @reduce(.Or, diff[0] | diff[1] | diff[2] | diff[3]) == 0;
}

test "comparison checks every variable-sized span including an unaligned tail" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const lengths = [_]usize{ 4096, step, 8192, 4096, 16384, step, 4096 };
    const data = try t.allocator.alloc(u8, 4 * step + 1);
    defer t.allocator.free(data);
    for (data, 0..) |*byte, i| byte.* = @intCast(i % 251);
    var spans: [lengths.len]Span = undefined;
    var size: usize = 0;
    for (lengths, &spans) |length, *span| {
        span.* = data[1 + size ..][0..length];
        size += length;
    }
    const file = try tmp.dir.createFile(t.io, "input", .{ .read = true });
    defer file.close(t.io);
    try file.writePositionalAll(t.io, data[1..][0..size], 4096);
    const reply = try t.allocator.create(fs.Reply);
    defer t.allocator.destroy(reply);
    reply.* = .{ .comparison = &spans };
    const read = fs.abi.fuse_read_in{ .offset = 4096, .size = @intCast(size) };
    try t.expect(valid(read, &spans));
    try t.expect(!valid(read, spans[1..]));
    try t.expect(!valid(.{ .offset = (1 << 30) - 4096, .size = read.size }, &spans));
    try t.expect(matches(file.handle, read.offset, reply));
    var last: usize = 0;
    for (lengths) |length| {
        last += length;
        data[last] ^= 1;
        try t.expect(!matches(file.handle, read.offset, reply));
        data[last] ^= 1;
    }
    try file.setLength(t.io, 4096 + size - 1);
    try t.expect(!matches(file.handle, read.offset, reply));
}
