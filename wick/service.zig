// Linux 6.12.121 include/uapi/asm-generic/unistd.h, pidfd_open, ppoll,
// kill and wait4. The guest agent owns the child until it has been reaped.
const std = @import("std");
const linux = std.os.linux;
const protocol = @import("protocol.zig");
const agent = @import("agent.zig");
const Job = @import("supervisor.zig").Job;
const Service = @This();
const ExecChild = @import("ExecChild.zig");

fd: i32,
id: u8,
pid: i32,
target: i32,
pending: u8 = 0,
last: u8 = 0,
execution: ?ExecChild = null,
retained: usize = 0,
grace_ms: i64 = -1,
stop_at: std.Io.Timestamp = .zero,
killed: bool = false,

pub fn serve(fd: i32, id: u8, connected: bool) !u8 {
    // The final writer closes on execve or startup failure. Do not join
    // the child's mount namespace while it is still assembling the root.
    var ready: [2]i32 = undefined;
    if (linux.pipe2(&ready, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    defer close(ready[0]);
    const child = blk: {
        defer close(ready[1]);
        break :blk try agent.spawn(fd, if (connected) .NAT else .IMG, false, false);
    };
    defer close(child.out);
    defer close(child.err);
    var job = Job{ .id = id, .child = child };
    errdefer _ = job.abort();
    const raw = linux.pidfd_open(child.pid, 0);
    if (raw > std.math.maxInt(i32)) return error.PidfdFailed;
    const pidfd: i32 = @intCast(raw);
    defer close(pidfd);
    var service = Service{ .fd = fd, .id = id, .pid = child.pid, .target = pidfd };
    defer if (service.execution) |*execution| execution.deinit();
    try service.monitor(child, ready[0]);
    return job.reap();
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(53);
}

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
}

fn signal(self: *Service, sig: linux.SIG) !void {
    const result = linux.kill(self.pid, sig);
    if (result != 0 and linux.errno(result) != .SRCH) return error.SignalFailed;
}

fn timeout(self: *Service) !i32 {
    if (self.grace_ms < 0 or self.killed) return -1;
    const remaining = self.grace_ms - self.stop_at.durationTo(now()).toMilliseconds();
    if (remaining > 0) return @intCast(remaining);
    try self.signal(.KILL);
    self.killed = true;
    return -1;
}

fn control(self: *Service, awaiting_ack: bool) !bool {
    var buf: [32]u8 = undefined;
    const n = linux.read(self.fd, &buf, buf.len);
    if (n < 6 or n > buf.len or buf[n - 1] != '\n' or buf[4] != self.id)
        return error.BadServiceCommand;
    if (awaiting_ack and n == 6 and std.mem.eql(u8, buf[0..4], "1 A ")) return true;
    if (n == 9 and std.mem.eql(u8, buf[0..4], "1 J ") and buf[5] == ' ') {
        var tag: [1]u8 = undefined;
        _ = try std.fmt.hexToBytes(&tag, buf[6..8]);
        if (tag[0] != protocol.nextSerial(self.last) or self.execution != null or self.pending != 0)
            return error.BadServiceCommand;
        self.pending = tag[0];
        return false;
    }
    if (self.grace_ms >= 0 or n < 8 or !std.mem.eql(u8, buf[0..4], "1 K ") or buf[5] != ' ')
        return error.BadServiceCommand;
    const seconds = try std.fmt.parseInt(u8, buf[6 .. n - 1], 10);
    if (seconds > protocol.grace_max_s) return error.BadServiceCommand;
    self.stop_at = now();
    self.grace_ms = @as(i64, seconds) * 1000;
    if (seconds != 0) try self.signal(.TERM);
    _ = try self.timeout();
    return false;
}

fn monitor(self: *Service, child: agent.Child, ready: i32) !void {
    var polls: [8]linux.pollfd = @splat(.{ .fd = -1, .events = linux.POLL.IN, .revents = 0 });
    polls[0].fd = self.fd;
    polls[1].fd = child.out;
    polls[2].fd = child.err;
    polls[4].fd = ready;
    // Each wake handles at most one command and one chunk per stream.
    while (true) {
        if (polls[1].fd < 0 and polls[2].fd < 0) polls[3].fd = self.target;
        if (polls[4].fd < 0 and self.pending != 0) try self.launch(polls[5..8]);
        const count = linux.poll(&polls, polls.len, try self.timeout());
        if (linux.errno(count) == .INTR) continue;
        if (count > polls.len) return error.ServicePoll;
        if (polls[3].revents != 0) return;
        if (polls[4].revents != 0) polls[4].fd = -1;
        if (polls[0].revents != 0) _ = try self.control(false);
        for (polls[1..3], "OE") |*pipe, kind| {
            if (pipe.revents != 0) try self.drain(pipe, kind, null);
        }
        if (self.execution) |*execution| {
            for (polls[5..7], "oe") |*pipe, kind| {
                if (pipe.revents != 0) try self.drain(pipe, kind, execution);
            }
            if (polls[5].fd < 0 and polls[6].fd < 0) polls[7].fd = execution.pidfd;
            if (polls[7].revents != 0) {
                const code = try execution.job.reap();
                const status = if (execution.overflow) @as(u8, 125) else code;
                execution.deinit();
                self.execution = null;
                polls[7].fd = -1;
                try self.report(status);
            }
        }
    }
}

fn launch(self: *Service, polls: *[3]linux.pollfd) !void {
    self.last = self.pending;
    self.pending = 0;
    if (self.grace_ms >= 0) return self.report(125);
    const execution = ExecChild.spawn(self.fd, self.target, self.id, self.last) catch
        return self.report(125);
    self.execution = execution;
    polls[0].fd = execution.job.child.out;
    polls[1].fd = execution.job.child.err;
}

fn report(self: *Service, code: u8) !void {
    var frame: [32]u8 = undefined;
    const line = try std.fmt.bufPrint(&frame, "1 x {c} {x:0>2} {d}\n", .{ self.id, self.last, code });
    try self.send(line);
}

fn send(self: *Service, line: []const u8) !void {
    if (linux.write(self.fd, line.ptr, line.len) != line.len) return error.Disconnected;
    // One exec and one stop may cross the acknowledgement.
    for (0..3) |_| {
        if (try self.control(true)) return;
    }
    return error.MissingAck;
}

fn drain(self: *Service, pipe: *linux.pollfd, kind: u8, execution: ?*ExecChild) !void {
    var bytes: [4096]u8 = undefined;
    const retained = if (execution) |e| &e.sent else &self.retained;
    const left = protocol.log_limit - retained.*;
    const chunk: usize = if (execution != null) protocol.exec_chunk else protocol.log_chunk;
    const size = if (left == 0) bytes.len else @min(left, chunk);
    const n = linux.read(pipe.fd, &bytes, size);
    if (n > size) return error.ServiceRead;
    if (n == 0) {
        pipe.fd = -1;
        return;
    }
    if (left == 0) {
        if (execution) |e| e.overflow = true;
        return;
    }
    var frame: [32]u8 = undefined;
    const line = if (execution) |e|
        try std.fmt.bufPrint(&frame, "1 {c} {c} {x:0>2} {x}\n", .{ kind, self.id, e.serial, bytes[0..n] })
    else
        try std.fmt.bufPrint(&frame, "1 {c} {c} {x}\n", .{ kind, self.id, bytes[0..n] });
    retained.* += n;
    try self.send(line);
}
