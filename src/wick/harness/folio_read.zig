// Linux 7.4 mm/filemap.c:filemap_read and lib/iov_iter.c:copy_page_to_iter.
// Run inside a disposable ARM64 guest. Exercise both a read-only Mac bind
// and a named volume, then race volume reads against truncation and regrowth.
const std = @import("std");
const linux = std.os.linux;
const page_bytes = 4096;
const chunk_bytes = 1024 * 1024;
const file_bytes = 2 * chunk_bytes;
const cut_bytes = 17 * page_bytes + 3;
// SAFETY: main fills the source before starting any reader. Only compare
// bytes in the destination after checking how many the syscall returned.
var source: [file_bytes]u8 align(page_bytes) = undefined;
var target: [file_bytes + page_bytes]u8 align(page_bytes) = undefined;

pub fn main() !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    for (&source, 0..) |*byte, i| byte.* = @truncate(i * 73 + i / page_bytes + 31);
    const dir = std.Io.Dir.cwd();
    const bind = try dir.openFile(io, "/project/data", .{});
    defer bind.close(io);
    try exercise(bind.handle);

    const file = try dir.createFile(io, "/volume/data", .{ .exclusive = true, .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, &source);
    try file.sync(io);
    try exercise(file.handle);
    try sparseTail(file.handle);
    try truncateRace(file.handle);
    try std.Io.File.stdout().writeStreamingAll(io, "folio reads passed\n");
}

fn exercise(fd: i32) !void {
    if (linux.pread(fd, &target, file_bytes, 0) != file_bytes) return error.ShortRead;
    if (!std.mem.eql(u8, target[0..file_bytes], &source)) return error.WrongData;
    for ([_]usize{ 0, 1, 4095, 4096, 4097, 65536, 65537, chunk_bytes - 1, chunk_bytes + 1 }) |n| {
        for ([_]usize{ page_bytes - 3, file_bytes - n / 2, file_bytes }) |start| {
            const expected = @min(n, file_bytes - start);
            @memset(target[0 .. n + 2], 0);
            if (linux.pread(fd, target[1..].ptr, n, @intCast(start)) != expected)
                return error.WrongCount;
            if (!std.mem.eql(u8, target[1..][0..expected], source[start..][0..expected]))
                return error.BadOffset;
            if (target[0] != 0 or target[1 + expected] != 0) return error.Overrun;
        }
    }
    const split = 65537;
    const parts = [_]std.posix.iovec{
        .{ .base = &target, .len = split },
        .{ .base = &target, .len = 0 },
        .{ .base = target[split..].ptr, .len = chunk_bytes - split },
    };
    if (linux.preadv(fd, &parts, parts.len, 1) != chunk_bytes) return error.ShortVector;
    if (!std.mem.eql(u8, target[0..chunk_bytes], source[1..][0..chunk_bytes]))
        return error.BadVector;
    try faults(fd);
}

fn faults(fd: i32) !void {
    const addr = linux.mmap(null, file_bytes, .{ .READ = true, .WRITE = true }, .{
        .TYPE = .PRIVATE,
        .ANONYMOUS = true,
    }, -1, 0);
    if (linux.errno(addr) != .SUCCESS) return error.Map;
    const buf: [*]u8 = @ptrFromInt(addr);
    defer if (linux.munmap(buf, file_bytes) != 0) std.process.exit(52);
    // Move the inaccessible suffix toward the start, keeping each prefix writable.
    for ([_]usize{ chunk_bytes, 33 * page_bytes, 2 * page_bytes, page_bytes }) |end| {
        if (linux.mprotect(buf + end, file_bytes - end, .{}) != 0) return error.Protect;
        const failed = linux.pread(fd, buf + end, chunk_bytes, 0);
        if (linux.errno(failed) != .FAULT) return error.ExpectedFault;
        for ([_]usize{ 0, 1, 7, 15, page_bytes - 1 }) |shift| {
            @memset(buf[0..end], 0);
            if (linux.lseek(fd, 0, linux.SEEK.SET) != 0) return error.Rewind;
            const n = linux.read(fd, buf + shift, chunk_bytes + page_bytes);
            if (n == 0 or n > end - shift) return error.InvalidPrefix;
            if (shift == 0 and n != end) return error.ShortAlignedPrefix;
            if (!std.mem.eql(u8, (buf + shift)[0..n], source[0..n])) return error.BadPrefix;
            if (linux.lseek(fd, 0, linux.SEEK.CUR) != n) return error.BadPosition;
            if (linux.read(fd, &target, chunk_bytes) != chunk_bytes) return error.ShortResume;
            if (!std.mem.eql(u8, target[0..chunk_bytes], source[n..][0..chunk_bytes]))
                return error.BadResume;
        }
    }
}

// Shrink in the middle of a page, then extend without writing. A new
// buffered read must see zeroes across both the partial page and the hole.
fn sparseTail(fd: i32) !void {
    if (linux.ftruncate(fd, cut_bytes) != 0) return error.Shrink;
    if (linux.pread(fd, &target, file_bytes, 0) != cut_bytes) return error.BadEof;
    if (linux.ftruncate(fd, file_bytes) != 0) return error.Grow;
    @memset(&target, 0xff);
    if (linux.pread(fd, &target, file_bytes, 0) != file_bytes) return error.ShortSparse;
    if (!std.mem.eql(u8, target[0..cut_bytes], source[0..cut_bytes])) return error.BadHead;
    for (target[cut_bytes..file_bytes]) |byte| {
        if (byte != 0) return error.StaleTail;
    }
}

const Writer = struct {
    fd: i32,
    complete: bool = false,

    fn run(self: *Writer) void {
        for (0..256) |_| {
            if (linux.ftruncate(self.fd, cut_bytes) != 0) return;
            const tail = source[cut_bytes..];
            if (linux.pwrite(self.fd, tail.ptr, tail.len, cut_bytes) != tail.len) return;
        }
        self.complete = true;
    }
};

fn truncateRace(fd: i32) !void {
    var writer = Writer{ .fd = fd };
    {
        const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
        defer thread.join();
        for (0..256) |_| {
            const n = linux.pread(fd, &target, file_bytes, 0);
            if (n < cut_bytes or n > file_bytes) return error.InvalidLength;
            if (!std.mem.eql(u8, target[0..cut_bytes], source[0..cut_bytes]))
                return error.PrefixChanged;
            // An overlapping read can see zeroes in the truncated range.
            for (target[cut_bytes..n], source[cut_bytes..n]) |got, expected| {
                if (got != 0 and got != expected) return error.UnexpectedData;
            }
        }
    }
    if (!writer.complete) return error.WriterFailed;
    if (linux.pread(fd, &target, file_bytes, 0) != file_bytes) return error.ShortFinal;
    if (!std.mem.eql(u8, target[0..file_bytes], &source)) return error.BadFinal;
}
