const std = @import("std");
const linux = std.os.linux;

const protocol = @import("transport/protocol.zig");
const Mode = protocol.Mode;
const cgroup = @import("guest/cgroup.zig");
pub const binary = @import("transport/binary.zig");

// Fault in a repeatable working set without keeping a live reference
// across the idle interval. Verify newly allocated anonymous pages are zero.
pub fn pressure(comptime size_mib: u16) !void {
    // Linux v6.8 mmap(2) MAP_ANONYMOUS supplies zero-filled pages. Zig
    // allocator.alloc would mark the returned storage undefined.
    const size = @as(usize, size_mib) * 1024 * 1024;
    const raw = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{
        .TYPE = .PRIVATE,
        .ANONYMOUS = true,
    }, -1, 0);
    if (linux.errno(raw) != .SUCCESS or raw == 0) return error.PressureMapping;
    const bytes: [*]u8 = @ptrFromInt(raw);
    defer if (linux.munmap(bytes, size) != 0) std.process.exit(41);
    for (0..size / 4096) |i| {
        const page: *volatile u8 = &bytes[i * 4096];
        if (page.* != 0) return error.DirtyAnonymousPage;
        page.* = 0x5a;
    }
}

// Linux 6.12.121 kernel/exit.c forget_original_parent, wait4(2).
// Only PID 1 adopts orphans. The pool supervisor remains the sole waiter
// for service leaders and helpers, so a catch-all wait cannot steal status.
fn serveWithReaper(fd: i32, volumes: bool, network: bool, greeting: protocol.PoolMode.Greeting) !void {
    const supervisor = linux.syscall5(.clone, @backingInt(linux.SIG.CHLD), 0, 0, 0, 0);
    if (supervisor > std.math.maxInt(i32)) return error.CloneFailed;
    if (supervisor == 0) {
        @import("guest/service.zig").servePool(fd, volumes, network, greeting) catch |err| {
            std.debug.print("Wick pool failed: {s}\n", .{@errorName(err)});
            std.process.exit(20);
        };
        std.process.exit(0);
    }
    while (true) {
        var status: i32 = 0;
        const pid = linux.wait4(-1, &status, 0, null);
        if (linux.errno(pid) == .INTR) continue;
        if (pid > std.math.maxInt(i32)) return error.WaitFailed;
        if (pid != supervisor) continue;
        if (status != 0) return error.SupervisorFailed;
        return;
    }
}

fn idleCycle(fd: i32) !void {
    try pressure(96);
    const idle = "1 IDLE\n";
    if (linux.write(fd, idle, idle.len) != idle.len) return error.Disconnected;
    var reply: [32]u8 = undefined;
    if (linux.read(fd, &reply, reply.len) != 5 or !std.mem.eql(u8, reply[0..5], "1 GO\n"))
        return error.InvalidResume;
    try pressure(96);
    const hot = "1 HOT\n";
    if (linux.write(fd, hot, hot.len) != hot.len) return error.Disconnected;
}

pub fn seedClock(ns: u63) !void {
    const wall = linux.timespec{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    if (linux.clock_settime(.REALTIME, &wall) != 0) return error.SetClock;
}

// Linux v6.12 fs/fuse/virtio_fs.c and include/uapi/linux/mount.h.
// PID 1 pins the superblock across image launches. Children inherit it
// in NEWNS and clone only the granted subtree into the container root.
const source_path = "/image/src";
const source_flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
var shared_source = false;

fn readWindowKiB(fd: i32) !u32 {
    var buf: [32]u8 = undefined;
    const n = linux.pread(fd, &buf, buf.len, 0);
    if (n < 2 or n >= buf.len or buf[n - 1] != '\n') return error.InvalidWindow;
    return std.fmt.parseInt(u32, buf[0 .. n - 1], 10);
}

// Linux v6.12 fs/fuse/inode.c fuse_bdi_init and process_init_reply,
// mm/backing-dev.c read_ahead_kb_store. INIT can only shrink the window.
// Change only this mount's backing device before cloning any namespaces.
fn tuneSource() !void {
    const kib = @import("diagnostics").readahead_kib;
    if (kib == 0) return;
    var stat: linux.Statx = undefined;
    if (linux.statx(linux.AT.FDCWD, source_path, 0, .{ .TYPE = true }, &stat) != 0)
        return error.SourceStat;
    var path: [80]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&path, "/sys/class/bdi/{d}:{d}/read_ahead_kb", .{
        stat.dev_major, stat.dev_minor,
    }, 0);
    if (linux.mkdir("/sys", 0o700) != 0) return error.SysDirectory;
    defer if (linux.unlinkat(linux.AT.FDCWD, "/sys", linux.AT.REMOVEDIR) != 0) std.process.exit(52);
    if (linux.mount("sysfs", "/sys", "sysfs", source_flags, 0) != 0) return error.SysMount;
    defer if (linux.umount("/sys") != 0) std.process.exit(52);
    const raw = linux.openat(linux.AT.FDCWD, name.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (raw > std.math.maxInt(i32)) return error.SourceWindow;
    const fd: i32 = @intCast(raw);
    defer close(fd);
    // Live binds and staging-only sessions negotiate zero. Preserve that.
    const initial = try readWindowKiB(fd);
    if (initial == 0 or initial == kib) return;
    const value = std.fmt.comptimePrint("{d}\n", .{kib});
    if (linux.pwrite(fd, value, value.len, 0) != value.len) return error.SetWindow;
    if (try readWindowKiB(fd) != kib) return error.WindowMismatch;
}

fn mountSource() !void {
    std.debug.assert(!shared_source);
    if (linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0) != 0)
        return error.PrivateNamespace;
    if (linux.mount("wisp", source_path, "virtiofs", source_flags, 0) != 0)
        return error.SourceMount;
    shared_source = true;
    try tuneSource();
}

pub fn serve(fd: i32, cache: bool, network: bool, balloon: bool, volumes: bool) !void {
    defer if (shared_source) {
        if (linux.umount(source_path) != 0) std.process.exit(38);
        shared_source = false;
    };
    // The fixture has bounded single-line streams. Each reply carries the request ID.
    var frame: [32]u8 = undefined;
    if (cache) try prepareCache();
    var previous_service: ?u8 = null;
    var cgroup_mounted = false;
    // Each iteration blocks for a host command. A staged image session
    // reuses this guest until STOP, while fixture protocols stay bounded.
    var index: usize = 0;
    while (true) : (index +|= 1) {
        var size = linux.read(fd, &frame, frame.len);
        // One exec, lifecycle request and stop can cross a natural exit.
        if (previous_service) |id| {
            for (0..3) |_| {
                if (size < 8 or size > frame.len or (size > 12 and frame[2] != 'J') or frame[4] != id or frame[5] != ' ' or
                    frame[size - 1] != '\n') break;
                if (!std.mem.startsWith(u8, &frame, "1 K ") and
                    !std.mem.startsWith(u8, &frame, "1 L ") and
                    !std.mem.startsWith(u8, &frame, "1 J ")) break;
                size = linux.read(fd, &frame, frame.len);
            }
            previous_service = null;
        }
        if (volumes) {
            // Volume requests never consume a container start slot.
            while (size <= frame.len and std.mem.startsWith(u8, frame[0..size], "1 V ")) {
                try @import("volumes/volume_guest.zig").control(fd, frame[0..size]);
                size = linux.read(fd, &frame, frame.len);
            }
        }
        if (index == 0 and size <= frame.len and std.mem.startsWith(u8, frame[0..size], "3 ")) {
            if (!cache or balloon) return error.UnsupportedSession;
            return @import("guest/pump.zig").serve(fd, frame[0..size], network);
        }
        if (index == 0 and size <= frame.len and std.mem.startsWith(u8, frame[0..size], "2 ")) {
            if (!cache or balloon or network) return error.UnsupportedSession;
            return @import("guest/supervisor.zig").serve(fd, frame[0..size]);
        }
        if (index == 0 and size <= frame.len) {
            if (try protocol.PoolMode.decode(frame[0..size])) |greeting| {
                if (cache or balloon) return error.UnsupportedSession;
                if (greeting.mode != .PAIR and greeting.mode != .PIPE and !volumes) return error.UnsupportedSession;
                try @import("guest/rootfs.zig").initBases(greeting.count);
                if (greeting.mode == .PAIR or greeting.mode == .PIPE) try mountSource();
                if (greeting.mode == .PAGE) try @import("workspace/disk_guest.zig").map();
                defer if (greeting.mode == .PAGE) @import("workspace/disk_guest.zig").unmap();
                const service = @import("guest/service.zig");
                if (greeting.host_pid) return serveWithReaper(fd, volumes, network, greeting);
                return service.servePool(fd, volumes, network, greeting);
            }
        }
        if (size == 7 and std.mem.eql(u8, frame[0..7], "1 STOP\n")) {
            if (trace_lifecycle) try reportLifecycle();
            return;
        }
        if (size > frame.len) return error.ReadRequest;
        const request = try protocol.Request.decode(frame[0..size]);
        if (!network and request.mode.connected()) return error.NetworkDisabled;
        if (balloon and (request.id == '1' or request.id == '2')) try idleCycle(fd);
        const detached = request.mode == .DET or request.mode == .PUB;
        const image = request.mode.image();
        // Linux v6.12 kernel/time/posix-timers.c clock_settime. Seed wall
        // time before the first image only. Keep later starts monotonic.
        if (!cgroup_mounted) {
            if (request.unix_ns) |ns| {
                try seedClock(ns);
            }
        }
        if (!image and index >= protocol.runs_max) return error.RunLimit;
        if (!cgroup_mounted and image) {
            try @import("guest/rootfs.zig").initBases(1);
            try cgroup.init();
            try mountSource();
            cgroup_mounted = true;
        }
        if (detached) {
            const online = request.mode == .PUB;
            const code = @import("guest/service.zig").serve(fd, request.id, online) catch 125;
            try cgroup.cleanup(0);
            try reportExit(fd, request.id, code);
            previous_service = request.id;
            continue;
        }
        if (request.mode == .LOS) {
            // Reproduce a lost exit after side effects. PID 1 returns to its
            // normal power-off path without replying to the outstanding run.
            const child = try spawn(fd, .IMG, false, false);
            defer close(child.out);
            defer close(child.err);
            const io = std.Io.Threaded.global_single_threaded.io();
            var streams: [2]ImageOutput = .{ .{}, .{} };
            if (try collect(io, child, &streams) != 0) return error.FailedLossProbe;
            try cgroup.cleanup(0);
            return;
        }
        try run(fd, request.id, request.mode, cache);
    }
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(31);
}

// Only the agent owns the parent of the cache directory. Never follow a
// supplied seed's symlink or expose the ext4 root to a fixture.
pub const mountRoots = @import("guest/rootfs.zig").mountRoots;
pub const unmountRoots = @import("guest/rootfs.zig").unmountRoots;
pub const initVolumes = @import("volumes/volume_guest.zig").init;

fn prepareCache() !void {
    const path = "/mnt/wick-build";
    const created = linux.errno(linux.mkdirat(linux.AT.FDCWD, path, 0o700));
    if (created != .SUCCESS and created != .EXIST) return error.CreateCache;
    const raw = linux.openat(linux.AT.FDCWD, path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    if (raw > std.math.maxInt(i32)) return error.OpenCache;
    const dir: i32 = @intCast(raw);
    defer close(dir);
    if (linux.fchown(dir, 65534, 65534) != 0) return error.CacheOwner;
}

fn run(fd: i32, id: u8, mode: Mode, cache: bool) !void {
    const child = try spawn(fd, mode, cache, false);
    const pid = child.pid;
    defer close(child.out);
    defer close(child.err);
    const io = std.Io.Threaded.global_single_threaded.io();
    if (mode == .IMG or mode == .NAT) return runImage(fd, id, io, child);
    if (mode != .RUN) metrics(io, child.out, child.started, mode) catch |err| {
        var failed: i32 = 0;
        _ = linux.wait4(@intCast(pid), &failed, 0, null);
        return err;
    };
    var status: i32 = 0;
    if (linux.wait4(pid, &status, 0, null) != @as(usize, @intCast(pid))) return error.WaitFailed;
    try forward(fd, .{ .source = child.out, .stream = 'O', .id = id });
    try forward(fd, .{ .source = child.err, .stream = 'E', .id = id });
    const code = if (status & 127 == 0) status >> 8 else 128 + (status & 127);
    try reportExit(fd, id, @intCast(code));
}

// Control v1 has room for one short line per stream. Drain before wait4,
// refuse oversized or embedded frames, and reap on every failure.
const ImageOutput = struct {
    data: [25]u8 = undefined,
    len: usize = 0,

    fn read(self: *ImageOutput, poll: *linux.pollfd) !void {
        const part = self.data[self.len..];
        const n = linux.read(poll.fd, part.ptr, part.len);
        if (n >= part.len) return error.OutputLimit;
        if (n == 0) {
            poll.fd = -1;
            if (self.len == 0) return;
            const text = self.data[0 .. self.len - 1];
            if (self.data[self.len - 1] != '\n' or std.mem.indexOfAny(u8, text, "\r\n") != null)
                return error.InvalidLine;
        }
        self.len += n;
    }
};

// PID 1 is the sole writer. Emit totals once at shutdown to keep UART
// traffic outside the timed guest path.
const trace_lifecycle = @import("diagnostics").lifecycle;
var completions: u64 = 0;
var late_exits: u64 = 0;
var waiting_ns: u64 = 0;

fn reportLifecycle() !void {
    // UART has a 16-byte FIFO and expands LF to CRLF. Allow the polling
    // driver to drain each diagnostic before the disk shutdown marker.
    var buf: [15]u8 = undefined;
    for ("ILU", [_]u64{ completions, late_exits, waiting_ns / 1000 }) |kind, value| {
        const line = try std.fmt.bufPrint(&buf, "WL{c} {d}\n", .{ kind, value });
        if (linux.write(1, line.ptr, line.len) != line.len) return error.TraceFailed;
        if (linux.nanosleep(&.{ .sec = 0, .nsec = 100 * std.time.ns_per_ms }, null) != 0)
            return error.TraceFailed;
    }
}

fn collect(io: std.Io, child: Child, streams: *[2]ImageOutput) !u8 {
    var job = @import("guest/supervisor.zig").Job{ .id = 1, .child = child };
    errdefer {
        const result = linux.kill(child.pid, .KILL);
        if (result != 0 and linux.errno(result) != .SRCH) std.process.exit(51);
        _ = job.reap() catch std.process.exit(52);
    }
    var polls: [2]linux.pollfd = @splat(.{ .fd = -1, .events = linux.POLL.IN, .revents = 0 });
    polls[0].fd = child.out;
    polls[1].fd = child.err;
    for (0..5120) |_| {
        const elapsed = child.started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        if (elapsed >= 5000) return error.CommandTimeout;
        if (polls[0].fd < 0 and polls[1].fd < 0) {
            if (try job.wait(true)) |code| return code;
            const before = if (trace_lifecycle) std.Io.Clock.awake.now(io) else undefined;
            if (trace_lifecycle) late_exits +|= 1;
            try waitExit(child.pid, @intCast(5000 - elapsed));
            if (trace_lifecycle) waiting_ns +|= @intCast(before.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
            return job.reap();
        }
        const count = linux.poll(&polls, 2, @intCast(5000 - elapsed));
        if (count == 0 or count > 2) return error.CommandTimeout;
        for (&polls, streams) |*poll, *stream| {
            if (poll.revents != 0) try stream.read(poll);
        }
    }
    return error.CommandTimeout;
}

// Linux 6.12.121 kernel/pid.c pidfd_open and pidfd_poll. PID 1 alone
// reaps this child, so it cannot be reused between WNOHANG and open.
// A process may close both pipes and keep running. Preserve its deadline.
fn waitExit(pid: i32, remaining_ms: i32) !void {
    const raw = linux.pidfd_open(pid, 0);
    if (raw > std.math.maxInt(i32)) return error.PidfdFailed;
    const fd: i32 = @intCast(raw);
    defer close(fd);
    var event = linux.pollfd{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
    const count = linux.poll(@ptrCast(&event), 1, remaining_ms);
    if (count == 0) return error.CommandTimeout;
    if (count != 1 or event.revents & linux.POLL.IN == 0) return error.WaitFailed;
}

fn runImage(fd: i32, id: u8, io: std.Io, child: Child) !void {
    var streams: [2]ImageOutput = .{ .{}, .{} };
    const code = collect(io, child, &streams) catch |err| {
        try cgroup.cleanup(0);
        return reportExit(fd, id, if (err == error.CommandTimeout) 124 else 125);
    };
    if (trace_lifecycle) completions +|= 1;
    try cgroup.cleanup(0);
    for (&streams, "OE") |*stream, kind| {
        if (stream.len == 0) continue;
        var line: [32]u8 = undefined;
        line[0..6].* = .{ '1', ' ', kind, ' ', id, ' ' };
        @memcpy(line[6..][0..stream.len], stream.data[0..stream.len]);
        if (linux.write(fd, &line, 6 + stream.len) != 6 + stream.len) return error.Disconnected;
    }
    try reportExit(fd, id, code);
}

fn reportExit(fd: i32, id: u8, code: u8) !void {
    var buffer: [32]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "1 X {c} {d}\n", .{ id, code });
    if (linux.write(fd, line.ptr, line.len) != line.len) return error.Disconnected;
}

fn forward(fd: i32, options: struct { source: i32, stream: u8, id: u8 }) !void {
    var line: [32]u8 = undefined;
    line[0..6].* = .{ '1', ' ', options.stream, ' ', options.id, ' ' };
    const size = linux.read(options.source, line[6..].ptr, 24);
    if (size > 24) return error.ReadFailed;
    if (size == 0) return;
    if (linux.write(fd, &line, size + 6) != size + 6) return error.Disconnected;
}

// Only the fixed fixture emits this bounded prelude before its Docker streams.
// Read it while the child runs so the live-edit host can react to each marker.
fn metrics(io: std.Io, pipe: i32, started: std.Io.Timestamp, mode: Mode) !void {
    const log = try std.Io.Dir.cwd().openFile(io, "/dev/kmsg", .{ .mode = .write_only });
    defer log.close(io);
    var buf: [192]u8 = undefined;
    for (0..3) |index| {
        for (&buf, 0..) |*byte, pos| {
            const size = linux.read(pipe, @ptrCast(byte), 1);
            if (size == 0) return;
            if (size != 1) return error.ReadFailed;
            if (byte.* != '\n') continue;
            const line = buf[0 .. pos + 1];
            if (index == 0) {
                if (!std.mem.eql(u8, line, "ready\n")) return error.BadPrelude;
                const ns = started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
                try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "wick startup_ns={d}\n", .{ns}));
            } else {
                if (!std.mem.startsWith(u8, line, "tree ")) return error.BadPrelude;
                const more = std.mem.eql(u8, line, "tree waiting for edit\n") or std.mem.eql(u8, line, "tree waiting for cache edit\n");
                try log.writeStreamingAll(io, line);
                if (!more and !(index == 1 and mode.connected())) return;
            }
            break;
        } else return error.LineTooLong;
    }
}

pub const Child = struct { pid: i32, out: i32, err: i32, started: std.Io.Timestamp };

pub fn spawn(fd: i32, mode: Mode, cache: bool, hold: bool) !Child {
    return spawnFixture(fd, mode, cache, if (hold) "HOLD" else null);
}

pub fn spawnFixture(fd: i32, mode: Mode, cache: bool, arg: ?[*:0]const u8) !Child {
    return spawnWithInput(fd, mode, cache, arg, null);
}

pub fn spawnWithInput(fd: i32, mode: Mode, cache: bool, arg: ?[*:0]const u8, input: ?i32) !Child {
    return spawnSlot(fd, mode, cache, arg, input, 0, null, null, false);
}

// Linux 6.12.121 kernel/pid_namespace.c pidns_install and
// kernel/nsproxy.c setns(pidfd). Only future children switch PID
// namespaces. Restore the single-threaded supervisor before any other fork.
fn cloneService(flags: u32, owner: ?i32) usize {
    if (owner) |target| {
        const original = linux.pidfd_open(linux.getpid(), 0);
        if (original <= std.math.maxInt(i32)) {
            const fd: i32 = @intCast(original);
            defer close(fd);
            if (target >= 0 and linux.setns(target, linux.CLONE.NEWPID) == 0) {
                const child = linux.syscall5(.clone, flags, 0, 0, 0, 0);
                if (child == 0) return child;
                if (linux.setns(fd, linux.CLONE.NEWPID) != 0) std.process.exit(53);
                if (child <= std.math.maxInt(i32)) return child;
            }
        }
    }
    const child = linux.syscall5(.clone, flags | linux.CLONE.NEWPID, 0, 0, 0, 0);
    // Preserve normal exit reporting if the owner exited during launch.
    // Never execute the requested image in a substitute namespace.
    if (child == 0 and owner != null) std.process.exit(126);
    return child;
}

fn joinNamespace(saved: ?*@import("guest/rootfs.zig").LaunchRecord) void {
    if (saved) |record| record.joinNamespace();
}

fn checkSlot(mode: Mode, cache: bool) !void {
    if (shared_source and !mode.image()) return error.UnsupportedSession;
    const volume = mode.volume();
    if (volume and !cache) return error.NoCache;
}

fn setupReason(err: anyerror) []const u8 {
    return switch (err) {
        error.RootIdentity => "the image or requested account resolves to a disallowed root identity",
        error.SharedPidIdentity => "UID or GID 0 requires a private PID namespace",
        error.UnknownImageUser => "user not found in the image's /etc/passwd",
        error.UnknownImageGroup => "group not found in the image's /etc/group",
        else => @errorName(err),
    };
}

pub fn spawnSlot(
    fd: i32,
    mode: Mode,
    cache: bool,
    arg: ?[*:0]const u8,
    input: ?i32,
    slot_index: u16,
    setup: ?[2]i32,
    saved: ?*@import("guest/rootfs.zig").LaunchRecord,
    terminal: bool,
) !Child {
    try checkSlot(mode, cache);
    const mounted = mode != .RUN;
    const volume = mode.volume();
    var output: [2]i32 = undefined;
    var diagnostic: [2]i32 = undefined;
    if (linux.pipe2(&output, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    errdefer close(output[0]);
    if (linux.pipe2(&diagnostic, .{ .CLOEXEC = true }) != 0) {
        close(output[1]);
        return error.PipeFailed;
    }
    errdefer close(diagnostic[0]);
    const io = std.Io.Threaded.global_single_threaded.io();
    const started = std.Io.Clock.awake.now(io);
    // Linux 6.8 arm64 clone(2), with a private address space and SIGCHLD.
    // Only explicit connected workloads share the dedicated VM's eth0.
    const host_network = saved != null and saved.?.host_network;
    const network_flags: u32 = if (mode.host() or host_network) 0 else linux.CLONE.NEWNET;
    const flags = linux.CLONE.NEWNS | linux.CLONE.NEWUTS |
        linux.CLONE.NEWIPC | network_flags | @as(u32, @backingInt(linux.SIG.CHLD));
    const pid = if (saved != null and saved.?.host_pid)
        linux.syscall5(.clone, flags, 0, 0, 0, 0)
    else
        cloneService(flags, if (saved) |record| record.pidOwner() else null);
    if (pid > std.math.maxInt(i32)) {
        close(output[1]);
        close(diagnostic[1]);
        return error.CloneFailed;
    }
    if (pid == 0) {
        close(fd);
        joinNamespace(saved);
        if (setup) |ends| close(ends[0]);
        close(output[0]);
        close(diagnostic[0]);
        @import("guest/stream_guest.zig").installStdin(input) catch std.process.exit(32);
        if (terminal) {
            // Linux 6.12.121 drivers/tty/tty_jobctrl.c, TIOCSCTTY.
            if (linux.setsid() > std.math.maxInt(i32) or linux.ioctl(0, linux.T.IOCSCTTY, 0) != 0)
                std.process.exit(32);
        }
        if (linux.dup3(if (terminal) 0 else output[1], 1, 0) != 1) std.process.exit(32);
        if (linux.dup3(if (terminal) 0 else diagnostic[1], 2, 0) != 2) std.process.exit(33);
        close(output[1]);
        close(diagnostic[1]);
        // Fixture and workspace protocols retain their independent mounts.
        if (mounted and !shared_source) {
            if (linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0) != 0) std.process.exit(37);
            // The host only authorizes writes to an explicitly selected project.
            const image = mode == .IMG or mode == .NAT;
            const ro: u32 = if (image) 0 else linux.MS.RDONLY;
            if (linux.mount("wisp", source_path, "virtiofs", ro | source_flags, 0) != 0)
                std.process.exit(38);
        }
        if (mode == .IMG or mode == .NAT) {
            if (mode == .NAT) @import("network/network.zig").configureNat() catch std.process.exit(40);
            @import("guest/rootfs.zig").run(
                io,
                mode == .NAT or host_network,
                slot_index,
                if (setup) |ends| ends[1] else null,
                saved,
            ) catch |err| {
                std.debug.print("container setup failed: {s}\n", .{setupReason(err)});
                std.process.exit(126);
            };
        }
        // Linux v6.8 Documentation/filesystems/tmpfs.rst. Only the assembly
        // worker sees these objects. Namespace teardown drops the entire cache.
        if (arg) |name| {
            if (std.mem.eql(u8, std.mem.span(name), "INDEX_ASM")) {
                const flags_cache = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
                if (linux.mount("tmpfs", "/image/cache", "tmpfs", flags_cache, @intFromPtr("size=1m,mode=0700,uid=65534,gid=65534")) != 0) std.process.exit(41);
            }
        }
        if (volume and linux.mount("/mnt/wick-build", "/image/cache", null, linux.MS.BIND, 0) != 0)
            std.process.exit(39);
        if (mode.connected()) {
            @import("network/network.zig").configure(mode) catch std.process.exit(40);
        }
        if (linux.chroot("/image") != 0 or linux.chdir("/") != 0) std.process.exit(34);
        if (linux.setgid(65534) != 0 or linux.setuid(65534) != 0) std.process.exit(35);
        const argv: [*:null]const ?[*:0]const u8 = if (arg) |name|
            &.{ "/fixture", name }
        else if (mounted) &.{ "/fixture", @tagName(mode) } else &.{"/fixture"};
        const program = if (mode == .BAD or mode == .ERR) "/missing" else "/fixture";
        if (linux.execve(program, argv, &.{}) != 0) std.process.exit(36);
        unreachable;
    }
    close(output[1]);
    close(diagnostic[1]);
    return .{ .pid = @intCast(pid), .out = output[0], .err = diagnostic[0], .started = started };
}
