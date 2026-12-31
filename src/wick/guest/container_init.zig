// Compose spec 2109aa20 05-services.md init, Engine v1.52 HostConfig.Init.
// Linux 6.12.121 kernel/{signal,exit,pid_namespace}.c. A private namespace
// reaper accepts catchable signals with installed handlers. Synchronously
// consume them so the forwarder never needs async signal handler state.
const std = @import("std");
const linux = std.os.linux;

fn caught(_: linux.SIG) callconv(.c) void {}

fn exitStatus(status: i32) u8 {
    const sig = status & 127;
    return @intCast(if (sig == 0) (status >> 8) & 255 else 128 + sig);
}

fn supervise(child: i32, signals: *const linux.sigset_t) noreturn {
    // Otherwise a duplicate of the launch socket prevents the host from
    // observing close-on-exec. The init never consumes container stdio.
    if (linux.close_range(0, -1, .{ .UNSHARE = false, .CLOEXEC = false }) != 0) std.process.exit(125);
    while (true) {
        // SIGCHLD notifications coalesce. Drain every exited orphan and
        // report only the main child's status, even when both exit together.
        // Bound each pass so orphan churn cannot starve stop signals.
        var drained = false;
        for (0..64) |_| {
            var status: i32 = 0;
            const pid = linux.wait4(-1, &status, linux.W.NOHANG, null);
            if (pid == 0) {
                drained = true;
                break;
            }
            if (linux.errno(pid) == .INTR) continue;
            if (pid > std.math.maxInt(i32)) std.process.exit(125);
            if (pid == child) std.process.exit(exitStatus(status));
        }
        const poll = linux.timespec{ .sec = 0, .nsec = 0 };
        const timeout = if (drained) 0 else @intFromPtr(&poll);
        const raw = linux.syscall4(.rt_sigtimedwait, @intFromPtr(signals), 0, timeout, @sizeOf(linux.sigset_t));
        if (!drained and linux.errno(raw) == .AGAIN) continue;
        if (linux.errno(raw) == .INTR or raw == @backingInt(linux.SIG.CHLD)) continue;
        if (raw < 1 or raw > 64) std.process.exit(125);
        const result = linux.kill(child, @fromBackingInt(@intCast(raw)));
        if (result != 0 and linux.errno(result) != .SRCH) std.process.exit(125);
    }
}

// Called after namespace, credential, capability and seccomp setup. Only
// the child returns to execve. The namespace init retains no supervisor fds.
pub fn start() !void {
    if (linux.getpid() != 1) return error.InitRequiresPrivatePid;
    // Protect the unexecuted reaper's inherited address space. The ordinary
    // image exec resets dumpability according to Linux fs/exec.c.
    if (linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0) != 0) return error.InitProtection;
    var previous: linux.sigset_t = @splat(0);
    const signals: linux.sigset_t = @splat(std.math.maxInt(usize));
    if (linux.sigprocmask(linux.SIG.SETMASK, &signals, &previous) != 0) return error.InitSignalMask;
    for (1..65) |n| {
        const sig: linux.SIG = @fromBackingInt(@intCast(n));
        if (sig == .KILL or sig == .STOP) continue;
        if (linux.sigaction(sig, &.{ .handler = .{ .handler = caught }, .mask = signals, .flags = 0 }, null) != 0)
            return error.InitSignalHandler;
    }
    const child = linux.syscall5(.clone, @backingInt(linux.SIG.CHLD), 0, 0, 0, 0);
    if (child > std.math.maxInt(i32)) return error.InitFork;
    if (child != 0) supervise(@intCast(child), &signals);
    // execve resets caught dispositions. Restore the original mask first.
    if (linux.sigprocmask(linux.SIG.SETMASK, &previous, null) != 0) return error.InitSignalMask;
}

test "container init returns ordinary exits and signal status without the core bit" {
    try std.testing.expectEqual(0, exitStatus(0));
    try std.testing.expectEqual(42, exitStatus(42 << 8));
    try std.testing.expectEqual(143, exitStatus(15));
    try std.testing.expectEqual(139, exitStatus(11 | 128));
}
