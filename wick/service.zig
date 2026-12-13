// Linux 6.12.121 include/uapi/asm-generic/unistd.h, pidfd_open, ppoll,
// kill and wait4. The guest agent owns the child until it has been reaped.
const std = @import("std");
const linux = std.os.linux;
const protocol = @import("protocol.zig");
const agent = @import("agent.zig");
const Job = @import("supervisor.zig").Job;
const Service = @This();

fd: i32,
id: u8,
pid: i32,
retained: usize = 0,
grace_ms: i64 = -1,
stop_at: std.Io.Timestamp = .zero,
killed: bool = false,

pub fn serve(fd: i32, id: u8, connected: bool) !u8 {
    const child = try agent.spawn(fd, if (connected) .NAT else .IMG, false, false);
    defer close(child.out);
    defer close(child.err);
    var job = Job{ .id = id, .child = child };
    errdefer _ = job.abort();
    const raw = linux.pidfd_open(child.pid, 0);
    if (raw > std.math.maxInt(i32)) return error.PidfdFailed;
    const pidfd: i32 = @intCast(raw);
    defer close(pidfd);
    var service = Service{ .fd = fd, .id = id, .pid = child.pid };
    try service.monitor(child, pidfd);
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

fn monitor(self: *Service, child: agent.Child, pidfd: i32) !void {
    var polls: [4]linux.pollfd = @splat(.{ .fd = -1, .events = linux.POLL.IN, .revents = 0 });
    polls[0].fd = self.fd;
    polls[1].fd = child.out;
    polls[2].fd = child.err;
    // Each wake handles at most one command and one chunk per stream.
    // Keep draining after the log cap so a noisy child cannot block on a pipe.
    while (true) {
        if (polls[1].fd < 0 and polls[2].fd < 0) polls[3].fd = pidfd;
        const count = linux.poll(&polls, polls.len, try self.timeout());
        if (linux.errno(count) == .INTR) continue;
        if (count > polls.len) return error.ServicePoll;
        if (polls[3].revents != 0) return;
        if (polls[0].revents != 0) _ = try self.control(false);
        for (polls[1..3], "OE") |*pipe, kind| {
            if (pipe.revents != 0) try self.drain(pipe, kind);
        }
    }
}

fn drain(self: *Service, pipe: *linux.pollfd, kind: u8) !void {
    var bytes: [4096]u8 = undefined;
    const left = protocol.log_limit - self.retained;
    const size = if (left == 0) bytes.len else @min(left, protocol.log_chunk);
    const n = linux.read(pipe.fd, &bytes, size);
    if (n > size) return error.ServiceRead;
    if (n == 0) {
        pipe.fd = -1;
        return;
    }
    if (left == 0) return;
    var frame: [32]u8 = undefined;
    const line = try std.fmt.bufPrint(&frame, "1 {c} {c} {x}\n", .{ kind, self.id, bytes[0..n] });
    if (linux.write(self.fd, line.ptr, line.len) != line.len) return error.Disconnected;
    self.retained += n;
    // At most one stop can cross the acknowledgement for this chunk.
    if (!try self.control(true) and !try self.control(true)) return error.MissingAck;
}
