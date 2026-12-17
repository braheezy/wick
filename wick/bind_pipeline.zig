// Linux 6.12.121 fs/fuse/file.c fuse_direct_io and fs/read_write.c ksys_read.
// Check the returned prefix, file position and untouched suffix independently.
const std = @import("std");
const linux = std.os.linux;
const mib = 1024 * 1024;
const gib = 1024 * mib;
const period = 4 * mib;

pub fn run(io: std.Io, arg: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, "/d/f", .{});
    defer file.close(io);
    if ((try file.stat(io)).size != gib) return error.UnexpectedSize;
    const buffer = try std.heap.page_allocator.alloc(u8, period);
    defer std.heap.page_allocator.free(buffer);
    const expected = try std.heap.page_allocator.alloc(u8, period);
    defer std.heap.page_allocator.free(expected);
    std.crypto.hash.sha3.Shake256.hash("pair", expected, .{});
    @memset(buffer, 0);
    if (std.mem.eql(u8, arg, "check")) {
        for ([_]usize{ mib / 2, mib }) |chunk| {
            try boundaries(file.handle, buffer[0 .. 2 * chunk], expected);
        }
        return;
    }

    const size = try std.fmt.parseInt(usize, arg, 10);
    if (size != 1 and size != 2 and size != 4) return error.BadSize;
    const bytes = size * mib;
    const passes = @divExact(gib, bytes);
    var elapsed: [3]u64 = undefined;
    for (&elapsed) |*us| {
        if (linux.lseek(file.handle, 0, linux.SEEK.SET) != 0) return error.Seek;
        const start = std.Io.Clock.awake.now(io);
        for (0..passes) |_| {
            if (linux.read(file.handle, buffer.ptr, bytes) != bytes) return error.Short;
        }
        us.* = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toMicroseconds());
    }
    if (linux.lseek(file.handle, 0, linux.SEEK.SET) != 0) return error.Seek;
    for (0..passes) |i| {
        if (linux.read(file.handle, buffer.ptr, bytes) != bytes) return error.Short;
        const offset = (i * bytes) % period;
        if (!std.mem.eql(u8, buffer[0..bytes], expected[offset..][0..bytes])) return error.Data;
    }
    var line: [24]u8 = undefined;
    const result = try std.fmt.bufPrint(&line, "{d} {d} {d}\n", .{
        elapsed[0], elapsed[1], elapsed[2],
    });
    try std.Io.File.stdout().writeStreamingAll(io, result);
}

fn boundaries(fd: i32, buffer: []u8, expected: []const u8) !void {
    const half = @divExact(buffer.len, 2);
    for ([_]usize{ 0, 317, half - 1, half, half + 317, buffer.len }) |count| {
        @memset(buffer, 0xa5);
        const start = gib - count;
        if (linux.lseek(fd, @intCast(start), linux.SEEK.SET) != start) return error.Seek;
        if (linux.read(fd, buffer.ptr, buffer.len) != count) return error.EofCount;
        if (linux.lseek(fd, 0, linux.SEEK.CUR) != gib) return error.EofPosition;
        if (!std.mem.eql(u8, buffer[0..count], expected[period - count ..])) return error.EofData;
        if (!std.mem.allEqual(u8, buffer[count..], 0xa5)) return error.EofSuffix;
    }

    // The second half faults. The first must still be returned exactly once.
    @memset(buffer, 0xa5);
    if (linux.lseek(fd, 0, linux.SEEK.SET) != 0) return error.Seek;
    const guard = buffer[half..].ptr;
    if (linux.mprotect(guard, half, .{}) != 0) return error.Protect;
    const n = linux.read(fd, buffer.ptr, buffer.len);
    const bad = linux.read(fd, guard, half);
    if (linux.mprotect(guard, half, .{ .READ = true, .WRITE = true }) != 0) return error.Restore;
    if (n != half or linux.errno(bad) != .FAULT) return error.FaultCount;
    if (linux.lseek(fd, 0, linux.SEEK.CUR) != half) return error.FaultPosition;
    if (!std.mem.eql(u8, buffer[0..half], expected[0..half])) return error.FaultData;
    if (!std.mem.allEqual(u8, buffer[half..], 0xa5)) return error.FaultSuffix;
}
