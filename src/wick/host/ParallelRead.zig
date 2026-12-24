// macOS 27.2 SDK dispatch/queue.h dispatch_apply_f (NULL is DISPATCH_APPLY_AUTO)
// and sys/uio.h preadv. Both callbacks finish before dispatch_apply_f returns.
// Only the prefix may write guest RAM until the returned length is known.
const ParallelRead = @This();
const std = @import("std");
const c = std.c;
const Reply = @import("wisp").fs.Reply;
const page_bytes = 4096;
const pages = @divExact(Reply.payload_max, page_bytes);
const head_pages = @divExact(pages * 5, 8);
pub const head_bytes = head_pages * page_bytes;
const tail_bytes = Reply.payload_max - head_bytes;

fd: c_int,
offset: i64,
vectors: []const std.posix.iovec,
scratch: []u8,
head: isize = -1,
tail: isize = -1,

extern "c" fn dispatch_apply_f(
    iterations: usize,
    queue: ?*anyopaque,
    context: *anyopaque,
    work: *const fn (*anyopaque, usize) callconv(.c) void,
) void;

pub fn eligible(reply: *const Reply, offset: u64) bool {
    if (reply.vectors.len != pages) return false;
    if (offset > std.math.maxInt(i64) - Reply.payload_max) return false;
    for (reply.vectors) |v| {
        if (v.len != page_bytes) return false;
    }
    return true;
}

pub fn read(fd: c_int, offset: u64, reply: *Reply) isize {
    std.debug.assert(eligible(reply, offset));
    var job = ParallelRead{
        .fd = fd,
        .offset = @intCast(offset),
        .vectors = reply.vectors,
        .scratch = reply.payload()[0..tail_bytes],
    };
    dispatch_apply_f(2, null, &job, part);
    return job.finish();
}

fn part(context: *anyopaque, index: usize) callconv(.c) void {
    const job: *ParallelRead = @ptrCast(@alignCast(context));
    std.debug.assert(index < 2);
    if (index == 0) {
        job.head = c.preadv(job.fd, job.vectors.ptr, head_pages, job.offset);
    } else {
        job.tail = c.pread(job.fd, job.scratch.ptr, tail_bytes, job.offset + head_bytes);
    }
}

fn finish(job: *const ParallelRead) isize {
    // A short prefix discards the entire speculative suffix. A failed
    // suffix leaves a successful prefix, like a partial POSIX read.
    if (job.head != head_bytes or job.tail <= 0) return job.head;
    const count: usize = @intCast(job.tail);
    std.debug.assert(count <= tail_bytes);
    var copied: usize = 0;
    for (job.vectors[head_pages..]) |v| {
        const n = @min(count - copied, page_bytes);
        @memcpy(v.base[0..n], job.scratch[copied..][0..n]);
        copied += n;
        if (copied == count) break;
    }
    std.debug.assert(copied == count);
    return job.head + job.tail;
}

test "parallel reads preserve vector order and leave bytes beyond EOF untouched" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const data = try t.allocator.alloc(u8, Reply.payload_max);
    defer t.allocator.free(data);
    for (data, 0..) |*byte, i| byte.* = @intCast(i % 251);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = data });
    const file = try tmp.dir.openFile(t.io, "file", .{});
    defer file.close(t.io);

    const dest = try t.allocator.alloc(u8, data.len);
    defer t.allocator.free(dest);
    var vectors: [pages]std.posix.iovec = undefined;
    for (&vectors, 0..) |*v, i| {
        v.* = .{ .base = dest[(pages - 1 - i) * page_bytes ..].ptr, .len = page_bytes };
    }
    const reply = try t.allocator.create(Reply);
    defer t.allocator.destroy(reply);
    reply.* = .{ .vectors = &vectors };
    try t.expect(!eligible(reply, std.math.maxInt(i64)));
    for ([_]usize{ 0, tail_bytes - 317, tail_bytes, tail_bytes + 1, data.len }) |offset| {
        @memset(dest, 0xff);
        const expected: isize = @intCast(data.len - offset);
        try t.expectEqual(expected, read(file.handle, offset, reply));
        for (vectors, 0..) |v, i| {
            const begin = i * page_bytes + offset;
            const count = @min(page_bytes, data.len -| begin);
            if (count > 0) try t.expectEqualSlices(u8, data[begin..][0..count], v.base[0..count]);
            try t.expect(std.mem.allEqual(u8, v.base[count..page_bytes], 0xff));
        }
    }
    // Model a truncation between the two calls. No speculative bytes
    // may escape even when the tail completed in full before the head.
    var job = ParallelRead{
        .fd = file.handle,
        .offset = 0,
        .vectors = &vectors,
        .scratch = data[0..tail_bytes],
        .head = head_bytes - 1,
        .tail = tail_bytes,
    };
    try t.expectEqual(head_bytes - 1, job.finish());
    job.head = -1;
    try t.expectEqual(-1, job.finish());
    job.head = head_bytes;
    job.tail = -1;
    try t.expectEqual(head_bytes, job.finish());
    try t.expect(std.mem.allEqual(u8, dest, 0xff));
}
