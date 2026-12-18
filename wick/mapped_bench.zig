// Host-only experiment. macOS 27.2 SDK mach/mach_vm.h, sys/mman.h,
// sys/uio.h and stdlib.h. Never expose a mapped destination to a VM.
const std = @import("std");
const c = std.c;
const page = 4096;
const chunk = 1024 * 1024;
const chunks = 1024;
const size = chunks * chunk;
const Vector = std.posix.iovec;
const pages = @divExact(chunk, page);

extern "c" fn mkstemp(path: [*:0]u8) c_int;
extern "c" fn mach_vm_read_overwrite(
    task: u32,
    address: u64,
    len: u64,
    destination: u64,
    copied: *u64,
) c_int;

fn guarded(src: [*]const u8, dest: []u8) bool {
    var copied: u64 = 0;
    const result = mach_vm_read_overwrite(
        c.mach_task_self(),
        @intFromPtr(src),
        dest.len,
        @intFromPtr(dest.ptr),
        &copied,
    );
    return result == 0 and copied == dest.len;
}

fn truncation(fd: c_int, mapped: []u8, scratch: []u8) !void {
    // A valid VM address need not be a valid file byte. Force real copies
    // into unaligned scratch so the kernel cannot just remap full pages.
    mapped[316] = 0x7b;
    if (!guarded(mapped.ptr, scratch) or scratch[316] != 0x7b) return error.MappedEdit;
    if (c.pwrite(fd, "X", 1, 316) != 1) return error.Write;
    if (!guarded(mapped.ptr, scratch) or scratch[316] != 'X') return error.HostEdit;
    if (c.ftruncate(fd, 317) != 0) return error.Truncate;
    @memset(scratch, 0xaa);
    const partial = guarded(mapped.ptr, scratch);
    const past_end = scratch[317];
    if (c.pread(fd, scratch.ptr, scratch.len, 0) != 317) return error.ShortRead;
    std.debug.print("317-byte file: Mach full page={} byte[317]={d}, pread=317\n", .{
        partial, past_end,
    });
    const beyond = guarded(mapped.ptr + 65536, scratch);
    std.debug.print("Mach full page beyond EOF={}\n", .{beyond});
}

pub fn main(init: std.process.Init) !void {
    var path = "/private/tmp/wick-mapped-XXXXXX".*;
    const fd = mkstemp(&path);
    if (fd < 0) return error.TemporaryFile;
    defer if (c.close(fd) != 0) @panic("close failed");
    if (c.unlink(&path) != 0) return error.Unlink;
    if (c.ftruncate(fd, chunk) != 0) return error.Resize;
    {
        const view = try std.posix.mmap(
            null,
            chunk,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        defer std.posix.munmap(view);
        var scratch: [page + 64]u8 align(16384) = undefined;
        try truncation(fd, view, scratch[64..]);
    }
    try benchmark(init.io, fd);
}

const Mode = enum {
    vector,
    mapped,
    mach_pages,
    mach_scratch,
    aligned,
    checked,
    vector_gib,
    mapped_gib,
};
fn sampleChunks(mode: Mode) usize {
    return switch (mode) {
        .vector_gib, .mapped_gib => chunks,
        else => 64,
    };
}

const Fixture = struct {
    fd: c_int,
    source: []const u8,
    vectors: [pages]Vector,
    scratch: []u8,

    fn checkSize(self: *const Fixture) !void {
        var stat: c.Stat = undefined;
        if (c.fstat(self.fd, &stat) != 0 or stat.size != size) return error.Size;
    }

    fn copy(self: *const Fixture, mode: Mode, offset: usize) !void {
        const src = self.source[offset..][0..chunk];
        switch (mode) {
            .vector, .vector_gib => {
                const n = c.preadv(self.fd, &self.vectors, pages, @intCast(offset));
                if (n != chunk) return error.ShortRead;
            },
            .mapped, .mapped_gib => self.scatter(src),
            .mach_pages => {
                for (&self.vectors, 0..) |v, i| {
                    if (!guarded(src.ptr + i * page, v.base[0..page])) return error.PageCopy;
                }
            },
            .mach_scratch, .aligned, .checked => {
                const start: usize = if (mode == .mach_scratch) 64 else 0;
                const scratch = self.scratch[start..][0..chunk];
                if (mode == .checked) try self.checkSize();
                if (!guarded(src.ptr, scratch)) return error.ChunkCopy;
                if (mode == .checked) try self.checkSize();
                self.scatter(scratch);
            },
        }
    }

    fn scatter(self: *const Fixture, bytes: []const u8) void {
        for (&self.vectors, 0..) |v, i| {
            @memcpy(v.base[0..page], bytes[i * page ..][0..page]);
        }
    }
};

// Only a private, fixed-size file reaches the raw load control. Alternate
// traversal order to reduce drift. Check the destination outside the timer.
fn benchmark(io: std.Io, fd: c_int) !void {
    const alloc = std.heap.page_allocator;
    const dest = try alloc.alloc(u8, chunk);
    defer alloc.free(dest);
    const scratch = try alloc.alloc(u8, chunk + 64);
    defer alloc.free(scratch);
    io.random(dest);
    for (0..chunks) |i| {
        std.mem.writeInt(u64, dest[0..8], i, .little);
        if (c.pwrite(fd, dest.ptr, chunk, @intCast(i * chunk)) != chunk) return error.Write;
    }
    if (c.fsync(fd) != 0) return error.Sync;
    const src = try std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    defer std.posix.munmap(src);
    var f = Fixture{ .fd = fd, .source = src, .vectors = undefined, .scratch = scratch };
    for (&f.vectors, 0..) |*v, i| {
        v.* = .{ .base = dest[((i * 37) % pages) * page ..].ptr, .len = page };
    }

    const modes = std.enums.values(Mode);
    var results: [modes.len][5]u64 = undefined;
    for (0..7) |pass| {
        for (0..modes.len) |index| {
            const slot = if (pass % 2 == 0) index else modes.len - 1 - index;
            const count = sampleChunks(modes[slot]);
            @memset(dest, 0xa5);
            const start = std.Io.Clock.awake.now(io);
            for (0..count) |i| try f.copy(modes[slot], i * chunk);
            const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            if (pass >= 2) results[slot][pass - 2] = @intCast(ns);
            for (&f.vectors, 0..) |v, i| {
                const off = (count - 1) * chunk + i * page;
                if (!std.mem.eql(u8, v.base[0..page], src[off..][0..page])) return error.Data;
            }
        }
    }
    for (modes, &results) |mode, *samples| {
        std.mem.sort(u64, samples, {}, std.sort.asc(u64));
        std.debug.print("{s} MiB={d} median_us={d} slowest_us={d}\n", .{
            @tagName(mode), sampleChunks(mode), samples[2] / 1000, samples[4] / 1000,
        });
    }
}
