const std = @import("std");
// Linux v6.12.121 kernel/signal.c. Namespace PID 1 needs a handler to
// receive SIGTERM. Exit directly without touching the interrupted runtime.
fn terminate(_: std.os.linux.SIG) callconv(.c) void {
    std.os.linux.exit(0);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const arg = args.next() orelse return error.NoArg;
    if (std.mem.eql(u8, arg, "image-boot")) {
        // Linux 6.12.121 include/uapi/linux/random.h GRND_NONBLOCK.
        var bytes: [32]u8 = undefined;
        if (std.os.linux.getrandom(&bytes, bytes.len, 1) != bytes.len) return error.RandomNotReady;
        const maps = try cwd.openFile(io, "/proc/self/smaps", .{});
        defer maps.close(io);
        if (cwd.statFile(io, "/proc/sys/kernel", .{})) |_| {
            return error.GlobalProcVisible;
        } else |err| if (err != error.FileNotFound) return err;
        if (std.os.linux.getpid() != 1) return error.MissingPidNamespace;
        return std.Io.File.stdout().writeStreamingAll(io, "ready\n");
    }
    // PID 1 ignores default SIGTERM. USR1 exercises the graceful path.
    if (std.mem.eql(u8, arg, "stop-timeout")) return waitForSignal(io, .USR1);
    if (std.mem.eql(u8, arg, "bind-prime")) return;
    if (std.mem.eql(u8, arg, "bind-pipeline")) {
        return @import("harness/bind_pipeline.zig").run(io, args.next() orelse return error.NoSize);
    }
    if (std.mem.eql(u8, arg, "bind-sizes")) {
        const size = args.next() orelse return error.NoSize;
        const lanes = args.next() orelse return error.NoLanes;
        const digest = args.next() orelse return error.NoDigest;
        return @import("harness/bind_sizes.zig").run(io, .{
            .size = size,
            .lanes = lanes,
            .digest = digest,
        });
    }
    if (std.mem.eql(u8, arg, "bind-race")) return @import("harness/bind_race.zig").run(io, true);
    if (std.mem.eql(u8, arg, "bind-race-mapped")) return @import("harness/bind_race.zig").run(io, false);
    if (std.mem.eql(u8, arg, "bind-refill")) return transfer(io, .refill);
    if (std.mem.eql(u8, arg, "bind-read")) return transfer(io, .read);
    if (std.mem.eql(u8, arg, "bind-sendfile")) return transfer(io, .sendfile);
    if (std.mem.eql(u8, arg, "verify-edit")) {
        const count = try std.fmt.parseInt(u8, args.next() orelse return error.NoCount, 10);
        const version = try std.fmt.parseInt(u8, args.next() orelse return error.NoVersion, 10);
        const width = try std.fmt.parseInt(u8, args.next() orelse return error.NoWidth, 10);
        if (count > 64 or width == 0) return error.BadSample;
        for (0..count) |i| {
            var name: [32]u8 = undefined;
            const path = try std.fmt.bufPrint(&name, "d{d:0>4}/f{d:0>3}", .{
                i / width, i % width,
            });
            var data: [1025]u8 = undefined;
            const bytes = try cwd.readFile(io, path, &data);
            const value: u8 = version ^ @as(u8, @intCast(i));
            if (bytes.len != 1024 or !std.mem.allEqual(u8, bytes, value)) return error.BadData;
        }
        return;
    }
    if (std.mem.eql(u8, arg, "watch")) return watch(io);
    if (std.mem.eql(u8, arg, "read-save")) {
        var value: [64]u8 = undefined;
        try std.Io.File.stdout().writeStreamingAll(io, try cwd.readFile(io, "save", &value));
        return;
    }
    if (std.mem.eql(u8, arg, "hold")) {
        try std.Io.sleep(io, .fromSeconds(2), .awake);
        return;
    }
    if (std.mem.eql(u8, arg, "mirror")) {
        return @import("harness/workspace_probe.zig").run(io, args.next() orelse return error.NoDigest);
    }
    var buf: [32]u8 = undefined;
    if (!std.mem.eql(u8, try cwd.readFile(io, "data", &buf), "upper")) return error.BadData;
    if (!std.mem.eql(u8, try cwd.readFile(io, "opaque/upper", &buf), "keep")) return error.Opaque;
    if (std.mem.eql(u8, arg, "check-root")) {
        // The fixture's /work is mode 0777. Require EROFS, not a DAC denial.
        const linux = std.os.linux;
        const fd = linux.openat(linux.AT.FDCWD, "/work/write", .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .CLOEXEC = true,
        }, 0o600);
        switch (linux.errno(fd)) {
            .ROFS => return std.Io.File.stdout().writeStreamingAll(io, "read-only\n"),
            .SUCCESS => {
                if (linux.close(@intCast(fd)) != 0) return error.CloseFailed;
                return std.Io.File.stdout().writeStreamingAll(io, "writable\n");
            },
            else => return error.RootWriteFailed,
        }
    }
    const guard_policy = std.mem.eql(u8, arg, "guard-policy");
    if (guard_policy or std.mem.eql(u8, arg, "policy")) {
        try verifyPolicy();
        try verifyDevices(io);
        try std.Io.File.stdout().writeStreamingAll(io, "restricted\n");
        if (guard_policy) try std.Io.sleep(io, .fromSeconds(60), .awake);
        return;
    }
    if (std.mem.eql(u8, arg, "hold-exec")) {
        try std.Io.File.stdout().writeStreamingAll(io, "busy\n");
        try std.Io.sleep(io, .fromSeconds(30), .awake);
        return;
    }
    if (std.mem.eql(u8, arg, "pressure")) {
        const size = 48 * 1024 * 1024;
        const memory = try std.heap.page_allocator.alloc(u8, size);
        defer std.heap.page_allocator.free(memory);
        for (0..size / 4096) |i| {
            const byte: *volatile u8 = &memory[i * 4096];
            byte.* = 1;
        }
        try std.Io.File.stdout().writeStreamingAll(io, "allocated\n");
        return;
    }
    if (std.mem.eql(u8, arg, "cpu")) {
        const start = try cpuNs();
        for (0..10_000_000) |_| {
            if (try cpuNs() - start >= 80 * std.time.ns_per_ms) return;
        }
        return error.MissingCpuTime;
    }
    if (std.mem.eql(u8, arg, "pids")) {
        const linux = std.os.linux;
        const pid = linux.syscall5(.clone, @backingInt(linux.SIG.CHLD), 0, 0, 0, 0);
        if (pid == 0) std.process.exit(1);
        if (linux.errno(pid) != .AGAIN) return error.ExpectedPidLimit;
        return;
    }
    if (std.mem.eql(u8, arg, "volume-write")) {
        try cwd.writeFile(io, .{ .sub_path = "/data/value", .data = "from-wick\n" });
        return;
    }
    if (std.mem.eql(u8, arg, "volume-read")) {
        if (cwd.writeFile(io, .{ .sub_path = "/data/denied", .data = "bad" })) {
            return error.WritableVolume;
        } else |err| if (err != error.ReadOnlyFileSystem) return err;
        const data = try cwd.readFile(io, "/data/value", &buf);
        try std.Io.File.stdout().writeStreamingAll(io, data);
        return;
    }
    const guard = std.mem.eql(u8, arg, "volume-guard");
    if (guard or std.mem.eql(u8, arg, "volume-empty")) {
        if (cwd.access(io, "/data/value", .{})) return error.Leak else |err| {
            if (err != error.FileNotFound) return err;
        }
        if (guard) try cwd.writeFile(io, .{ .sub_path = "/data/value", .data = "guard\n" });
        return;
    }
    if (std.mem.eql(u8, arg, "exec")) {
        const marker = try cwd.readFile(io, "marker", &buf);
        if (!std.mem.eql(u8, marker, "written")) return error.NoMarker;
        try std.Io.File.stdout().writeStreamingAll(io, "written\x00\n");
        try std.Io.File.stderr().writeStreamingAll(io, "diagnostic");
        std.process.exit(9);
    }
    for ([_][]const u8{ "removed", "marker", "opaque/lower", "/fixture" }) |name| {
        if (cwd.access(io, name, .{})) return error.Leak else |err| if (err != error.FileNotFound) return err;
    }
    try cwd.writeFile(io, .{ .sub_path = "marker", .data = "written" });
    if (std.mem.eql(u8, arg, "copyup")) {
        const before = try cwd.openFile(io, "payload", .{});
        var first: [1]u8 = undefined;
        if (try before.readPositionalAll(io, &first, 0) != 1 or first[0] != 0) return error.DirtyBase;
        before.close(io);
        const a = try overwrite(io, "A");
        const b = try overwrite(io, "B");
        const result = try std.fmt.bufPrint(&buf, "{d} {d}\n", .{ a, b });
        try std.Io.File.stdout().writeStreamingAll(io, result);
        return;
    }
    if (std.mem.eql(u8, arg, "scale")) return waitForSignal(io, .TERM);
    if (std.mem.eql(u8, arg, "service")) {
        try std.Io.File.stdout().writeStreamingAll(io, "service started\nsecond line\n");
        try std.Io.File.stderr().writeStreamingAll(io, "diagnostic\n");
        try std.Io.sleep(io, .fromSeconds(60), .awake);
        return;
    }
    if (std.mem.eql(u8, arg, "timeout")) {
        try std.Io.sleep(io, .fromSeconds(15), .awake);
        return error.MissedTimeout;
    }
    if (std.mem.eql(u8, arg, "overflow") or std.mem.eql(u8, arg, "noisy")) {
        const block: [4096]u8 = @splat('x');
        for (0..64) |_| try std.Io.File.stdout().writeStreamingAll(io, &block);
        if (std.mem.eql(u8, arg, "noisy")) return;
        return error.MissedOutputLimit;
    }
    if (std.mem.eql(u8, arg, "fail")) {
        try std.Io.File.stderr().writeStreamingAll(io, "diagnostic\n");
        std.process.exit(9);
    }
    try std.Io.File.stdout().writeStreamingAll(io, arg);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");
}

fn waitForSignal(io: std.Io, signal: std.os.linux.SIG) !void {
    if (std.os.linux.sigaction(signal, &.{
        .handler = .{ .handler = terminate },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null) != 0) return error.SignalHandler;
    try std.Io.File.stdout().writeStreamingAll(io, "ready\n");
    try std.Io.sleep(io, .fromSeconds(60), .awake);
    return error.MissedStop;
}

// Linux v6.12 fs/read_write.c do_sendfile and drivers/char/mem.c
// splice_write_null. Both paths consume a GiB in 1 MiB requests. Only
// read(2) needs to copy the contents into the process's address space.
fn transfer(io: std.Io, mode: enum { read, sendfile, refill }) !void {
    const linux = std.os.linux;
    const source = try std.Io.Dir.cwd().openFile(io, "/d/f", .{});
    defer source.close(io);
    const sink = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io);
    const chunk = 1024 * 1024;
    const buffer = try std.heap.page_allocator.alloc(u8, chunk);
    defer std.heap.page_allocator.free(buffer);
    @memset(buffer, 0);
    if ((try source.stat(io)).size != 1024 * chunk) return error.UnexpectedSize;
    // Time both readbacks on the same descriptor. A later process could
    // change page residency or invalidate the cached inode on reopen.
    var first_us: u64 = 0;
    var elapsed_us: [3]u64 = undefined;
    for (&elapsed_us, 0..) |*elapsed, pass| {
        if (linux.lseek(source.handle, 0, linux.SEEK.SET) != 0) return error.Rewind;
        const start = std.Io.Clock.awake.now(io);
        // On the first bulk read after expiry Linux discards all cached
        // pages before copying the first MiB. Time that prefix separately.
        const prefix = mode == .refill and pass == 0;
        if (prefix) {
            if (linux.read(source.handle, buffer.ptr, chunk) != chunk) return error.ShortPrefix;
            first_us = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toMicroseconds());
        }
        for (@as(usize, @intFromBool(prefix))..1024) |_| {
            const n = if (mode == .sendfile and pass == 0)
                linux.sendfile(sink.handle, source.handle, null, chunk)
            else
                linux.read(source.handle, buffer.ptr, chunk);
            if (n != chunk) return error.IncompleteTransfer;
        }
        elapsed.* = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toMicroseconds());
    }
    // Check every cached byte after timing. Byte counts alone cannot catch
    // misdirected writes or accidental publication of stale staging data.
    const expected = try std.heap.page_allocator.alloc(u8, chunk);
    defer std.heap.page_allocator.free(expected);
    std.crypto.hash.sha3.Shake256.hash("wick", expected, .{});
    if (linux.lseek(source.handle, 0, linux.SEEK.SET) != 0) return error.Rewind;
    for (0..1024) |_| {
        if (linux.read(source.handle, buffer.ptr, chunk) != chunk) return error.IncompleteTransfer;
        if (!equalChunk(expected, buffer)) return error.BadData;
    }
    var line: [24]u8 = undefined;
    const result = try std.fmt.bufPrint(&line, "{d} {d} {d}\n", .{
        if (mode == .refill) first_us else elapsed_us[0],
        if (mode == .refill) elapsed_us[0] else elapsed_us[1],
        elapsed_us[2],
    });
    try std.Io.File.stdout().writeStreamingAll(io, result);
}

// The size-optimized guest's scalar comparison can extend verification
// past a second and trigger another refill. Check every byte in vector lanes.
fn equalChunk(expected: []const u8, actual: []const u8) bool {
    const Block = @Vector(16, u8);
    std.debug.assert(actual.len == expected.len);
    std.debug.assert(actual.len == 1024 * 1024);
    var difference: Block = @splat(0);
    for (0..@divExact(1024 * 1024, 16)) |i| {
        const a: Block = expected[i * 16 ..][0..16].*;
        const b: Block = actual[i * 16 ..][0..16].*;
        difference |= a ^ b;
    }
    return @reduce(.Or, difference) == 0;
}

// Time each open, non-truncating one-byte write and close in the guest.
fn overwrite(io: std.Io, data: []const u8) !i96 {
    const start = std.Io.Clock.awake.now(io);
    const file = try std.Io.Dir.cwd().openFile(io, "payload", .{ .mode = .read_write });
    {
        defer file.close(io);
        try file.writeStreamingAll(io, data);
    }
    return start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
}

fn verifyDevices(io: std.Io) !void {
    const dir = std.Io.Dir.cwd();
    const zero = try dir.openFile(io, "/dev/zero", .{});
    defer zero.close(io);
    const sink = try dir.openFile(io, "/dev/null", .{ .mode = .read_write });
    defer sink.close(io);
    var data: [16]u8 = @splat(1);
    if (try zero.readStreaming(io, &.{&data}) != data.len) return error.ShortZero;
    if (!std.mem.allEqual(u8, &data, 0)) return error.BadZero;
    try sink.writeStreamingAll(io, &data);
    if (sink.readStreaming(io, &.{&data})) |_| return error.BadNull else |err| {
        if (err != error.EndOfStream) return err;
    }
}

// Linux 6.12.121 include/uapi/linux/time.h. Measure actual process CPU
// time so throttled intervals cannot count toward the workload.
fn cpuNs() !i64 {
    const linux = std.os.linux;
    var now: linux.timespec = undefined;
    if (linux.clock_gettime(.PROCESS_CPUTIME_ID, &now) != 0) return error.ClockFailed;
    return now.sec * std.time.ns_per_s + now.nsec;
}

// Query kernel state after execve, including the second word of Linux
// 6.12.121 capability v3. unshare(0) requires no privilege without a filter.
fn verifyPolicy() !void {
    const linux = std.os.linux;
    const pr = linux.PR;
    const isolation = @import("guest/isolation.zig");
    if (linux.getuid() != 65534 or linux.getgid() != 65534) return error.Identity;
    if (linux.prctl(@backingInt(pr.GET_NO_NEW_PRIVS), 0, 0, 0, 0) != 1) return error.Privileges;
    if (linux.prctl(@backingInt(pr.GET_SECCOMP), 0, 0, 0, 0) != linux.SECCOMP.MODE.FILTER) {
        return error.NoFilter;
    }
    var header = isolation.Header{};
    var caps: isolation.Caps = undefined;
    if (linux.syscall2(.capget, @intFromPtr(&header), @intFromPtr(&caps)) != 0) {
        return error.CapabilityRead;
    }
    for (caps) |word| {
        if (word.effective | word.permitted | word.inheritable != 0) return error.Capability;
    }
    for (0..linux.CAP.LAST_CAP + 1) |cap| {
        if (linux.prctl(@backingInt(pr.CAPBSET_READ), cap, 0, 0, 0) != 0) return error.Bounding;
        if (linux.prctl(@backingInt(pr.CAP_AMBIENT), pr.CAP_AMBIENT_IS_SET, cap, 0, 0) != 0) {
            return error.Ambient;
        }
    }
    if (linux.errno(linux.syscall1(.unshare, 0)) != .PERM) return error.Unshare;
    if (linux.errno(linux.syscall2(.clone3, 0, 0)) != .NOSYS) return error.CloneFallback;
}

// Linux 6.12.121 include/uapi/linux/inotify.h. Watch the parent across
// atomic replacement, then reopen the file only on a kernel notification.
fn watch(io: std.Io) !void {
    const linux = std.os.linux;
    const raw = linux.inotify_init1(linux.IN.CLOEXEC);
    if (linux.errno(raw) != .SUCCESS) return error.Inotify;
    const fd: i32 = @intCast(raw);
    defer std.debug.assert(linux.close(fd) == 0);
    const mask = linux.IN.MOVED_TO | linux.IN.DELETE | linux.IN.MOVED_FROM;
    if (linux.errno(linux.inotify_add_watch(fd, ".", mask)) != .SUCCESS) return error.Watch;
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, "watching\n");
    for (0..1024) |_| {
        var events: [4096]u8 = undefined;
        const n = linux.read(fd, &events, events.len);
        if (n == 0 or n > events.len) return error.ReadEvent;
        var buf: [64]u8 = undefined;
        const value = std.Io.Dir.cwd().readFile(io, "save", &buf) catch |err| switch (err) {
            error.FileNotFound => "missing\n",
            else => return err,
        };
        try stdout.writeStreamingAll(io, value);
    }
    return error.EventLimit;
}
