// Offline ARM64 fixture. Linux 6.12.121 include/uapi/asm-generic/mman-common.h
// MAP_SHARED, fs/read_write.c ksys_pread64. Each host marker follows all three
// data writes. A newer byte is legal if another edit overlapped this read.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const rounds = 200;

pub fn run(io: Io, retry: bool) !void {
    const dir = Io.Dir.cwd();
    const file = try dir.openFile(io, "/d/data", .{});
    defer file.close(io);
    const marker = try dir.openFile(io, "/d/marker", .{});
    defer marker.close(io);
    const mapped = try dir.openFile(io, "/d/mapped", .{});
    defer mapped.close(io);
    const splice = try dir.openFile(io, "/d/splice", .{});
    defer splice.close(io);
    var pipe: [2]i32 = undefined;
    if (linux.pipe2(&pipe, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    defer for (pipe) |fd| {
        if (linux.close(fd) != 0) std.process.exit(52);
    };
    if (try spliceByte(splice, pipe) != 0) return error.LateStart;
    const addr = linux.mmap(null, 4096, .{ .READ = true }, .{ .TYPE = .SHARED }, mapped.handle, 0);
    const page: ?*const volatile u8 = if (linux.errno(addr) == .SUCCESS) @ptrFromInt(addr) else null;
    defer if (page != null and linux.munmap(@ptrFromInt(addr), 4096) != 0) std.process.exit(52);
    if (try byte(file, io) != 0 or (page != null and page.?.* != 0)) return error.LateStart;
    var last: u64 = 0;
    var observed: usize = 0;
    var stale: usize = 0;
    var splice_stale: usize = 0;
    var mapped_stale: usize = 0;
    var worst_us: i64 = 0;
    for (0..100000) |_| {
        const version = (try marker.stat(io)).size;
        if (version < last or version > rounds) return error.BadMarker;
        const value = try byte(file, io);
        if (version == last) continue;
        last = version;
        observed += 1;
        if (try spliceByte(splice, pipe) < version) splice_stale += 1;
        if (page) |p| {
            if (p.* < version) mapped_stale += 1;
        }
        if (value < version) {
            stale += 1;
            // A mapped host store may never change file metadata. Sample
            // every marker even if the previous byte stays stale.
            if (!retry) {
                if (version == rounds) break;
                continue;
            }
            const start = Io.Clock.awake.now(io);
            for (0..100000) |_| {
                if (try byte(file, io) >= version) break;
            } else return error.StuckRead;
            const elapsed = start.durationTo(Io.Clock.awake.now(io)).toMicroseconds();
            worst_us = @max(worst_us, elapsed);
        }
        if (version == rounds) break;
    } else return error.MarkerTimeout;
    try Io.sleep(io, .fromMilliseconds(10), .awake);
    const final = try byte(file, io);
    // Control v1 accepts at most 24 bytes including the newline. Seven
    // single-byte values and one u32 retry interval fit as hex.
    const values = [7]u8{
        @intCast(observed),                       @intCast(stale), @intCast(splice_stale),
        @intCast(mapped_stale),                   final,           if (page) |p| p.* else 0,
        @intCast(@backingInt(linux.errno(addr))),
    };
    const elapsed_us: u32 = std.math.cast(u32, worst_us) orelse return error.BadDuration;
    var line: [24]u8 = undefined;
    const result = try std.fmt.bufPrint(&line, "{s}{x:0>8}\n", .{
        std.fmt.bytesToHex(values, .lower), elapsed_us,
    });
    try Io.File.stdout().writeStreamingAll(io, result);
}

fn byte(file: Io.File, io: Io) !u8 {
    var data: [1]u8 = undefined;
    if (try file.readPositionalAll(io, &data, 0) != 1) return error.ShortRead;
    return data[0];
}

// Linux 6.12.121 fs/read_write.c do_sendfile, fs/fuse/file.c fuse_splice_read.
// A separate inode prevents the ordinary read from refreshing the splice cache.
fn spliceByte(file: Io.File, pipe: [2]i32) !u8 {
    var offset: linux.off_t = 0;
    if (linux.sendfile(pipe[1], file.handle, &offset, 1) != 1) return error.SpliceFailed;
    var data: [1]u8 = undefined;
    if (linux.read(pipe[0], &data, 1) != 1) return error.ShortPipe;
    return data[0];
}
