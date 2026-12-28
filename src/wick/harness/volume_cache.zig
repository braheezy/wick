// Linux 6.12.121 mm/fadvise.c, mm/mincore.c and fs/read_write.c.
// Measure a private, synced volume file. Never touch the mapping through
// userspace. Faulting it in could pin pages during the eviction probe.
const std = @import("std");
const linux = std.os.linux;
const page_bytes = 4096;
const chunk_bytes = 1024 * 1024;
const chunks = 128;
const size = chunks * chunk_bytes;
const pages = @divExact(size, page_bytes);
const Fill = enum { written, small, sequential };

// Single-threaded. Reuse the destination for every pass.
var buffer: [chunk_bytes]u8 align(page_bytes) = @splat(0);

fn resident(mapping: [*]u8) !usize {
    // SAFETY: mincore fills one byte for each page on success.
    var vector: [pages]u8 = undefined;
    if (linux.mincore(mapping, size, &vector) != 0) return error.Mincore;
    var count: usize = 0;
    for (vector) |byte| count += byte & 1;
    return count;
}

fn refill(fd: i32, mapping: [*]u8, fill: Fill) !void {
    std.debug.assert(fill != .written);
    if (linux.fadvise(fd, 0, size, linux.POSIX_FADV.DONTNEED) != 0) return error.Drop;
    if (try resident(mapping) != 0) return error.StillResident;
    const advice: usize = if (fill == .small) linux.POSIX_FADV.RANDOM else linux.POSIX_FADV.SEQUENTIAL;
    if (linux.fadvise(fd, 0, size, advice) != 0) return error.Advice;
    const step: usize = if (fill == .small) page_bytes else chunk_bytes;
    for (0..@divExact(size, step)) |i| {
        if (linux.pread(fd, &buffer, step, @intCast(i * step)) != step) return error.ShortFill;
    }
}

fn transfer(io: std.Io, fd: i32, sink: i32, send: bool) !i64 {
    if (linux.lseek(fd, 0, linux.SEEK.SET) != 0) return error.Rewind;
    const start = std.Io.Clock.awake.now(io);
    for (0..chunks) |_| {
        if (!send) {
            if (linux.read(fd, &buffer, chunk_bytes) != chunk_bytes) return error.ShortRead;
            continue;
        }
        // sendfile can split a chunk across several pipe-sized transfers.
        var left: usize = chunk_bytes;
        for (0..chunk_bytes / page_bytes) |_| {
            const n = linux.sendfile(sink, fd, null, left);
            if (n == 0 or n > left) return error.ShortSend;
            left -= n;
            if (left == 0) break;
        }
        if (left != 0) return error.ShortSend;
    }
    return @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
}

pub fn main() !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = try std.Io.Dir.cwd().openFile(io, "/d/f", .{});
    defer file.close(io);
    if ((try file.stat(io)).size != size) return error.UnexpectedSize;
    const sink = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io);
    const fd = file.handle;
    const addr = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(addr) != .SUCCESS) return error.Map;
    const mapping: [*]u8 = @ptrFromInt(addr);
    defer if (linux.munmap(mapping, size) != 0) std.process.exit(52);

    for ([_]Fill{ .written, .small, .sequential }) |fill| {
        if (fill != .written) try refill(fd, mapping, fill);
        if (try resident(mapping) != pages) return error.IncompleteFill;
        var samples: [23][2]i64 = @splat(@splat(0));
        for (&samples) |*pair| {
            pair[0] = try transfer(io, fd, sink.handle, false);
            pair[1] = try transfer(io, fd, sink.handle, true);
        }
        // Request eviction of the second page in each MiB. Advice is a
        // hint. Count resident pages without assuming an allocation order.
        for (0..chunks) |i| {
            const offset: i64 = @intCast(i * chunk_bytes + page_bytes);
            if (linux.fadvise(fd, offset, page_bytes, linux.POSIX_FADV.DONTNEED) != 0)
                return error.Evict;
        }
        const dropped = pages - try resident(mapping);
        var buf: [2048]u8 = @splat(0);
        var writer = std.Io.Writer.fixed(&buf);
        try std.json.Stringify.value(.{ .fill = @tagName(fill), .dropped = dropped, .pairs_ns = samples }, .{}, &writer);
        try writer.writeByte('\n');
        try std.Io.File.stdout().writeStreamingAll(io, writer.buffered());
    }
}
