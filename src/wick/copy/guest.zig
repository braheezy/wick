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
    const io = std.Io.Threaded.global_single_threaded.io();
    var stage: ?std.Io.File = null;
    defer if (stage) |file| file.close(io);
    var used: usize = 0;
    for (0..wire.limit / stream.capacity + 1) |_| {
        const n = try pool.transfer(slot, 'C', 0) orelse return error.BadCopy;
        if (n == 0) break;
        if (n > wire.limit - used) return error.BadCopy;
        asm volatile ("dmb sy" ::: .{ .memory = true });
        for (0..(n + 15) / 16) |i| buf.bytes[used + i * 16 ..][0..16].* = pages[i];
        if (used == 0 and buf.bytes[0] == 'S') {
            stage = try receiveStream(pool, slot, buf, n, io);
            used = n;
            break;
        }
        used += n;
        if (n < stream.capacity) break;
    }
    if (std.mem.eql(u8, buf.bytes[0..used], "K/\x00")) {
        if (pool.slots[slot]) |*live| {
            if (live.service.freezing != null) return error.NotReady;
            try snapshot(slot, target, buf, live.service.frozen);
        } else return error.NotReady;
    } else try process(slot, target, buf, used, stage);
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

// Keep the freeze lifetime inside PID 1, independent of the client
// socket. The export child and its timeout run outside the target cgroup.
fn snapshot(slot: u16, target: Target, buf: *Buffer, paused: bool) !void {
    const groups = @import("../guest/cgroup.zig");
    if (!paused) try groups.freeze(slot, true);
    const result = frozenExport(slot, target, buf);
    if (!paused) try groups.freeze(slot, false);
    try result;
}

fn frozenExport(slot: u16, target: Target, buf: *Buffer) !void {
    const groups = @import("../guest/cgroup.zig");
    for (0..500) |_| {
        if (try groups.frozen(slot)) break;
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
    } else return error.FreezeTimeout;
    buf.bytes[0] = 'E';
    try process(slot, target, buf, 3, null);
}

// Linux v6.12 open(2) O_TMPFILE. Keep the upload outside the container
// mount namespace. Even a killed helper cannot strand the staging file.
fn receiveStream(pool: anytype, slot: u16, buf: *Buffer, first: usize, io: std.Io) !std.Io.File {
    const fd = linux.openat(linux.AT.FDCWD, "/bases", .{ .ACCMODE = .RDWR, .TMPFILE = true, .DIRECTORY = true, .CLOEXEC = true }, 0o600);
    if (fd > std.math.maxInt(i32)) return error.CreateTemporaryFile;
    const file = std.Io.File{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    const pages = channels.blocks(pool.pages.?);
    const limit = wire.watch_max + wire.path_max + 2 + wire.watch_header;
    var used: usize = first;
    try file.writeStreamingAll(io, buf.bytes[0..first]);
    if (first == stream.capacity) {
        const scratch = buf.bytes[stream.capacity..][0..stream.capacity];
        while (used <= limit) {
            const n = try pool.transfer(slot, 'C', 0) orelse return error.BadCopy;
            if (n == 0) break;
            if (n > stream.capacity or n > limit - used) return error.BadCopy;
            asm volatile ("dmb sy" ::: .{ .memory = true });
            for (0..(n + 15) / 16) |i| scratch[i * 16 ..][0..16].* = pages[i];
            try file.writeStreamingAll(io, scratch[0..n]);
            used += n;
            if (n < stream.capacity) break;
        }
    }
    return file;
}

fn process(slot: u16, target: Target, buf: *Buffer, n: usize, stage: ?std.Io.File) !void {
    var pidfd: i32 = -1;
    const pid = try @import("../guest/ExecChild.zig").fork(&pidfd);
    if (pid == 0) {
        if (std.mem.eql(u8, buf.bytes[0..n], "T/\x00")) {
            if (target != .live) std.process.exit(125);
            buf.size = @import("../guest/top.zig").collect(slot, buf.bytes[0..wire.top_limit]) catch std.process.exit(125);
            std.process.exit(0);
        }
        switch (target) {
            .live => |live| {
                if (linux.setns(live.pidfd, linux.CLONE.NEWNS) != 0) std.process.exit(125);
                const path: [*:0]const u8 = if (live.merged) "/mnt/merged" else "/mnt";
                if (n != 0 and buf.bytes[0] == 'E') {
                    // Linux 6.12.121 fs/namespace.c open_tree(OPEN_TREE_CLONE).
                    // A non-recursive clone excludes all container mounts,
                    // including secrets, configs, binds and private procfs.
                    const fd = linux.syscall3(.open_tree, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path), 1);
                    if (fd > std.math.maxInt(i32) or linux.fchdir(@intCast(fd)) != 0 or linux.chroot(".") != 0)
                        std.process.exit(125);
                    if (linux.close(@intCast(fd)) != 0) std.process.exit(125);
                } else if (linux.chroot(path) != 0) std.process.exit(125);
            },
            .stopped => |fd| {
                if (linux.fchdir(fd) != 0 or linux.chroot(".") != 0) std.process.exit(125);
            },
        }
        if (linux.chdir("/") != 0) std.process.exit(125);
        const io = std.Io.Threaded.global_single_threaded.io();
        if (stage) |file| {
            @import("files.zig").installStream(io, .cwd(), file, buf.bytes[0..n]) catch std.process.exit(125);
            buf.bytes[0] = '+';
            buf.size = 1;
            std.process.exit(0);
        }
        buf.size = @import("files.zig").perform(io, &buf.bytes, n) catch |err| blk: {
            buf.bytes[0] = if (err == error.FileNotFound) 'N' else '!';
            break :blk 1;
        };
        std.process.exit(0);
    }
    defer _ = linux.close(pidfd);
    var poll = [_]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
    var timeout = linux.timespec{ .sec = if (stage != null) 30 else 5, .nsec = 0 };
    if (linux.ppoll(&poll, 1, &timeout, null) != 1) _ = linux.kill(pid, .KILL);
    var status: i32 = 0;
    if (linux.wait4(pid, &status, 0, null) != @as(usize, @intCast(pid)) or status != 0) return error.CopyFailed;
}
