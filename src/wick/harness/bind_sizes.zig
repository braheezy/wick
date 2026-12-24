// Linux 6.12.121 fs/read_write.c ksys_pread64 and fs/fuse/file.c fuse_direct_io.
// A fixed batch belongs to one process. Two lanes share a descriptor and
// alternate disjoint chunks. Neither lane reads beyond the requested batch.
const std = @import("std");
const linux = std.os.linux;
const batch_bytes = 32 * 1024 * 1024;
const sizes_kib = [_]usize{ 4, 16, 64, 128, 256, 512, 1024 };

const Lane = struct {
    fd: i32,
    buffer: []u8,
    chunk: usize,
    first: usize,
    stride: usize,
    complete: bool = false,

    fn run(self: *Lane) void {
        std.debug.assert(self.first < self.stride);
        std.debug.assert(self.buffer.len % (self.chunk * self.stride) == 0);
        const count = @divExact(self.buffer.len, self.chunk * self.stride);
        for (0..count) |index| {
            const offset = (self.first + index * self.stride) * self.chunk;
            const dest = self.buffer[offset..][0..self.chunk];
            if (linux.pread(self.fd, dest.ptr, dest.len, @intCast(offset)) != dest.len) return;
        }
        self.complete = true;
    }
};

pub fn run(io: std.Io, args: struct {
    size: []const u8,
    lanes: []const u8,
    digest: []const u8,
}) !void {
    const kib = try std.fmt.parseInt(usize, args.size, 10);
    const lanes = try std.fmt.parseInt(usize, args.lanes, 10);
    if (std.mem.indexOfScalar(usize, &sizes_kib, kib) == null) return error.BadSize;
    if (lanes != 1 and lanes != 2) return error.BadLanes;
    const digest = args.digest;
    var expected: [32]u8 = undefined;
    if (digest.len != 2 * expected.len) return error.InvalidDigest;
    _ = try std.fmt.hexToBytes(&expected, digest);
    const file = try std.Io.Dir.cwd().openFile(io, "/d/f", .{});
    defer file.close(io);
    if ((try file.stat(io)).size != batch_bytes) return error.UnexpectedSize;
    const buf = try std.heap.page_allocator.alloc(u8, batch_bytes);
    defer std.heap.page_allocator.free(buf);
    @memset(buf, 0);
    var first = Lane{
        .fd = file.handle,
        .buffer = buf,
        .chunk = kib * 1024,
        .first = 0,
        .stride = lanes,
    };
    var second = first;
    second.first = 1;
    const start = std.Io.Clock.awake.now(io);
    if (lanes == 2) {
        const thread = try std.Thread.spawn(.{}, Lane.run, .{&second});
        first.run();
        thread.join();
        if (!second.complete) return error.SecondLaneRead;
    } else first.run();
    const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    if (!first.complete) return error.FirstLaneRead;
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(buf, &actual, .{});
    if (!std.mem.eql(u8, &actual, &expected)) return error.BadData;
    var line: [24]u8 = undefined;
    const result = try std.fmt.bufPrint(&line, "{d}\n", .{ns});
    try std.Io.File.stdout().writeStreamingAll(io, result);
}
