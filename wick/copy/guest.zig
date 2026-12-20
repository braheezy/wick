// Linux arm64 v6.12 mmap(2), pidfd setns(2), chroot(2). The fork child
// alone enters the container. PID 1 owns the shared window until its ACK.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("wire.zig");
const stream = @import("../transport/stream_wire.zig");
const channels = @import("../guest/stream_guest.zig");
const Buffer = struct { size: usize, bytes: [wire.limit]u8 align(16) };
const Target = union(enum) { live: struct { pidfd: i32, merged: bool }, stopped: i32 };

pub fn run(pool: anytype, frame: []const u8) !void {
    const slot = try std.fmt.parseInt(u16, frame[6 .. frame.len - 1], 10);
    if (slot >= pool.slots.len or pool.pages == null) return error.UnknownService;
    const target: Target = if (pool.slots[slot]) |*live| blk: {
        const s = &live.service;
        if (!s.saved.prepared or live.polls[4].fd >= 0) return error.NotReady;
        break :blk .{ .live = .{ .pidfd = s.target, .merged = s.saved.merged } };
    } else if (pool.stopped[slot]) |old| .{ .stopped = old.root } else return error.UnknownService;
    const raw = linux.mmap(null, @sizeOf(Buffer), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(raw) != .SUCCESS or raw == 0) return error.Mapping;
    const buf: *Buffer = @ptrFromInt(raw);
    defer _ = linux.munmap(@ptrCast(buf), @sizeOf(Buffer));
    const pages = channels.blocks(pool.pages.?);
    var used: usize = 0;
    for (0..wire.limit / stream.capacity + 1) |_| {
        const n = try pool.transfer(slot, 'C', 0) orelse return error.BadCopy;
        if (n == 0) break;
        if (n > wire.limit - used) return error.BadCopy;
        asm volatile ("dmb sy" ::: .{ .memory = true });
        for (0..(n + 15) / 16) |i| buf.bytes[used + i * 16 ..][0..16].* = pages[i];
        used += n;
        if (n < stream.capacity) break;
    }
    try process(target, buf, used);
    if (buf.size == 0 or buf.size > wire.limit) return error.BadCopy;
    var pos: usize = 0;
    while (pos < buf.size) {
        const n = @min(stream.capacity, buf.size - pos);
        const end = std.mem.alignForward(usize, pos + n, 16);
        @memset(buf.bytes[pos + n .. end], 0);
        for (0..(n + 15) / 16) |i| pages[i] = buf.bytes[pos + i * 16 ..][0..16].*;
        asm volatile ("dmb sy" ::: .{ .memory = true });
        if ((try pool.transfer(slot, 'T', n)) != n) return error.BadCopy;
        pos += n;
    }
}

fn process(target: Target, buf: *Buffer, n: usize) !void {
    var pidfd: i32 = -1;
    const pid = try @import("../guest/ExecChild.zig").fork(&pidfd);
    if (pid == 0) {
        switch (target) {
            .live => |live| {
                if (linux.setns(live.pidfd, linux.CLONE.NEWNS) != 0) std.process.exit(125);
                const path: [*:0]const u8 = if (live.merged) "/mnt/merged" else "/mnt";
                if (linux.chroot(path) != 0) std.process.exit(125);
            },
            .stopped => |fd| {
                if (linux.fchdir(fd) != 0 or linux.chroot(".") != 0) std.process.exit(125);
            },
        }
        if (linux.chdir("/") != 0) std.process.exit(125);
        const io = std.Io.Threaded.global_single_threaded.io();
        buf.size = @import("files.zig").perform(io, &buf.bytes, n) catch |err| blk: {
            buf.bytes[0] = if (err == error.FileNotFound) 'N' else '!';
            break :blk 1;
        };
        std.process.exit(0);
    }
    defer _ = linux.close(pidfd);
    var poll = [_]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
    var timeout = linux.timespec{ .sec = 5, .nsec = 0 };
    if (linux.ppoll(&poll, 1, &timeout, null) != 1) _ = linux.kill(pid, .KILL);
    var status: i32 = 0;
    if (linux.wait4(pid, &status, 0, null) != @as(usize, @intCast(pid)) or status != 0) return error.CopyFailed;
}
