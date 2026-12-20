// Linux 6.12.121 kernel/nsproxy.c setns(pidfd, flags) and
// include/uapi/linux/sched.h. Only a disposable launcher changes namespaces.
// Joining a PID namespace applies to its next child, never the launcher.
const ExecChild = @This();
const std = @import("std");
const linux = std.os.linux;
const Job = @import("supervisor.zig").Job;

job: Job,
input: @import("stream_guest.zig"),
pidfd: i32,
serial: u8,
sent: usize = 0,
overflow: bool = false,

pub fn spawn(
    console: i32,
    target: i32,
    run_id: u8,
    serial: u8,
    inline_exec: *const @import("../transport/protocol.zig").InlineExec,
    slot_index: u16,
    saved: *const @import("rootfs.zig").LaunchRecord,
) !ExecChild {
    var input = @import("stream_guest.zig"){ .mode = if (inline_exec.stdin) .duplex else .none };
    if (inline_exec.tty) input.mode = if (inline_exec.stdin) .interactive else .tty;
    errdefer input.deinit(false);
    const reader = try input.prepare();
    defer if (reader) |fd| close(fd);
    // In terminal mode Channel owns the master until successful fork.
    // Both child streams share the slave. No diagnostic pipe is needed.
    var out = [2]i32{ input.writer, -1 };
    var err = [2]i32{ -1, -1 };
    if (inline_exec.tty) {
        try input.resize(inline_exec.size);
    } else if (linux.pipe2(&out, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    defer if (out[1] >= 0) close(out[1]);
    errdefer if (!inline_exec.tty) close(out[0]);
    if (!inline_exec.tty and linux.pipe2(&err, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    defer if (err[1] >= 0) close(err[1]);
    errdefer if (err[0] >= 0) close(err[0]);
    // CLONE_PIDFD reserves the tracking descriptor before either child runs.
    var pidfd: i32 = -1;
    const pid = try fork(&pidfd);
    if (pid == 0) {
        close(console);
        close(out[0]);
        if (err[0] >= 0) close(err[0]);
        if (reader) |fd| {
            if (!inline_exec.tty) close(input.writer);
            if (linux.dup3(fd, 0, 0) != 0) std.process.exit(125);
            close(fd);
        } else close(0);
        if (linux.dup3(if (inline_exec.tty) 0 else out[1], 1, 0) != 1 or
            linux.dup3(if (inline_exec.tty) 0 else err[1], 2, 0) != 2) std.process.exit(125);
        if (!inline_exec.tty) {
            close(out[1]);
            close(err[1]);
        }
        const code = enter(target, run_id, serial, inline_exec, slot_index, saved) catch |failure| {
            std.debug.print("exec: {s}\n", .{@errorName(failure)});
            std.process.exit(126);
        };
        std.process.exit(code);
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    const job = Job{ .id = serial, .child = .{
        .pid = pid,
        .out = out[0],
        .err = err[0],
        .started = std.Io.Clock.awake.now(io),
    } };
    std.debug.assert(pidfd >= 0);
    return .{ .input = input, .job = job, .pidfd = pidfd, .serial = serial };
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(53);
}

pub fn fork(pidfd: *i32) !i32 {
    const flags = @as(u32, @backingInt(linux.SIG.CHLD)) | linux.CLONE.PIDFD;
    const pid = linux.syscall5(.clone, flags, 0, @intFromPtr(pidfd), 0, 0);
    if (pid > std.math.maxInt(i32)) return error.ForkFailed;
    return @intCast(pid);
}

fn enter(
    target: i32,
    run_id: u8,
    serial: u8,
    inline_exec: *const @import("../transport/protocol.zig").InlineExec,
    slot_index: u16,
    saved: *const @import("rootfs.zig").LaunchRecord,
) !u8 {
    const flags = linux.CLONE.NEWNS | linux.CLONE.NEWPID | linux.CLONE.NEWNET |
        linux.CLONE.NEWIPC | linux.CLONE.NEWUTS;
    if (linux.setns(target, flags) != 0) return error.JoinFailed;
    const pid = try @import("cgroup.zig").forkExec(slot_index);
    if (pid == 0) {
        // Linux 6.12.121 drivers/tty/tty_jobctrl.c. Give the command,
        // not its namespace launcher, the foreground process group.
        if (inline_exec.tty and (linux.setsid() > std.math.maxInt(i32) or
            linux.ioctl(0, linux.T.IOCSCTTY, 0) != 0)) return error.ExecTerminal;
        const io = std.Io.Threaded.global_single_threaded.io();
        try @import("rootfs.zig").execExisting(io, run_id, serial, inline_exec, saved, slot_index);
    }
    var status: i32 = 0;
    if (linux.wait4(pid, &status, 0, null) != @as(usize, @intCast(pid))) return error.WaitFailed;
    return @intCast(if (status & 127 == 0) status >> 8 else 128 + (status & 127));
}

pub fn deinit(self: *ExecChild) void {
    self.input.deinit(true);
    _ = self.job.abort();
    close(self.job.child.out);
    if (self.job.child.err >= 0) close(self.job.child.err);
    close(self.pidfd);
}
