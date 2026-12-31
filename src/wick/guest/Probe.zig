// Linux 6.12.121 setns(2), pidfd_open(2), poll(2), kill(2).
// PID 1 watches the launcher pidfd. Only the launcher joins namespaces and
// waits for a timeout, independently of interactive exec and the service loop.
const std = @import("std");
const linux = std.os.linux;
const health = @import("../container/health.zig");
const Record = @import("rootfs.zig").LaunchRecord;
const Probe = @This();

pid: i32 = -1,
timer: i32 = -1,
start: ?std.Io.Timestamp = null,
last: std.Io.Timestamp = .zero,
elapsed_ms: i64 = 0,
state: health.State = .{},

pub fn delay(self: *Probe, timing: health.Timing, now: std.Io.Timestamp) i32 {
    if (self.pid >= 0) return -1;
    if (self.start == null) {
        self.start = now;
        self.last = now;
    }
    const elapsed_ms = self.start.?.durationTo(self.last).toMilliseconds();
    const starting = self.state.Status == .starting and elapsed_ms < timing.start_ms;
    const interval = if (starting) timing.initial_ms else timing.interval_ms;
    return @intCast(@max(0, interval - self.last.durationTo(now).toMilliseconds()));
}

// Linux 6.12.121 timerfd_create(2) and timerfd_settime(2). A parked
// service watches either a running probe or this one-shot wakeup. If
// descriptors are scarce the existing active poll deadline still works.
pub fn arm(self: *Probe, ms: i32) bool {
    std.debug.assert(self.pid < 0 and self.timer < 0);
    if (ms <= 0) return false;
    const raw = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (raw > std.math.maxInt(i32)) return false;
    self.timer = @intCast(raw);
    const spec = linux.itimerspec{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = @divTrunc(ms, 1000), .nsec = @rem(ms, 1000) * std.time.ns_per_ms },
    };
    if (linux.timerfd_settime(self.timer, .{}, &spec, null) == 0) return true;
    self.disarm();
    return false;
}

pub fn disarm(self: *Probe) void {
    if (self.timer < 0) return;
    if (linux.close(self.timer) != 0) std.process.exit(53);
    self.timer = -1;
}

pub fn launch(
    self: *Probe,
    target: i32,
    index: u16,
    saved: *Record,
    fd: *i32,
    now: std.Io.Timestamp,
) !void {
    std.debug.assert(self.pid < 0 and fd.* < 0);
    self.elapsed_ms = self.start.?.durationTo(now).toMilliseconds();
    saved.probe_timeout = false;
    self.pid = try @import("ExecChild.zig").fork(fd);
    if (self.pid == 0) std.process.exit(run(target, index, saved) catch 125);
}

fn run(target: i32, index: u16, saved: *Record) !u8 {
    const flags = linux.CLONE.NEWNS | linux.CLONE.NEWPID | linux.CLONE.NEWNET |
        linux.CLONE.NEWIPC | linux.CLONE.NEWUTS | linux.CLONE.NEWCGROUP;
    if (linux.setns(target, flags) != 0) return error.JoinFailed;
    // No console, other slots' pipes, or host-visible probe output.
    const options = linux.CLOSE_RANGE{ .UNSHARE = false, .CLOEXEC = false };
    if (linux.close_range(3, -1, options) != 0) return error.CloseFailed;
    const sink = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (sink > std.math.maxInt(i32)) return error.OpenFailed;
    for (0..3) |i| {
        if (sink == i) continue;
        if (linux.dup3(@intCast(sink), @intCast(i), 0) != i) return error.RedirectFailed;
    }
    if (sink >= 3 and linux.close(@intCast(sink)) != 0) return error.CloseFailed;
    const pid = try @import("cgroup.zig").forkExec(index);
    if (pid == 0) {
        if (linux.setpgid(0, 0) != 0) std.process.exit(125);
        const io = std.Io.Threaded.global_single_threaded.io();
        @import("rootfs.zig").execExisting(io, 0, 0, null, saved, index) catch
            std.process.exit(126);
    }
    const raw = linux.pidfd_open(pid, 0);
    var timed_out = true;
    if (raw <= std.math.maxInt(i32)) {
        var poll = linux.pollfd{ .fd = @intCast(raw), .events = linux.POLL.IN, .revents = 0 };
        const result = linux.poll(@ptrCast(&poll), 1, saved.timing.?.timeout_ms);
        saved.probe_timeout = result == 0;
        timed_out = result != 1;
        // The launcher exits immediately after reaping. Close the pidfd on exit.
    }
    // The unreaped leader pins its PID until group cleanup completes.
    const group = linux.errno(linux.kill(-pid, .KILL));
    if (timed_out) {
        // The command may still be between fork and setpgid.
        const child = linux.errno(linux.kill(pid, .KILL));
        if (child != .SUCCESS and child != .SRCH) return error.SignalFailed;
    }
    const code = try reap(pid);
    if (group != .SUCCESS and group != .SRCH) return error.SignalFailed;
    if (!timed_out) return code;
    return if (saved.probe_timeout) 124 else 125;
}

fn reap(pid: i32) !u8 {
    var status: i32 = 0;
    if (linux.wait4(pid, &status, 0, null) != @as(usize, @intCast(pid))) return error.WaitFailed;
    return @intCast(if (status & 127 == 0) status >> 8 else 128 + (status & 127));
}

pub fn finish(self: *Probe, fd: *i32) !u8 {
    std.debug.assert(self.pid > 0);
    const code = try reap(self.pid);
    self.pid = -1;
    if (linux.close(fd.*) != 0) return error.CloseFailed;
    fd.* = -1;
    return code;
}
