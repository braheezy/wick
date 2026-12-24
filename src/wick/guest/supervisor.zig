// Linux v6.8 arm64 ppoll(2), kill(2), wait4(2). PID 1 owns both children.
// A slot remains occupied until both streams close and wait4 reaps the PID.
const std = @import("std");
const linux = std.os.linux;
const agent = @import("../agent.zig");
const Frame = @import("../transport/protocol.zig").Frame;
pub const Job = struct {
    id: u32 = 0,
    child: agent.Child = undefined,
    writer: bool = false,
    // A late kill can reap a naturally exited child with unread pipe data.
    // Keep the generation reserved, but never signal that PID again.
    draining: ?u8 = null,
    mixed_report: bool = false,
    streams: [2]Stream = .{ .{}, .{} },

    fn kill(self: *Job) !void {
        std.debug.assert(self.draining == null);
        const result = linux.kill(self.child.pid, .KILL);
        if (result != 0 and linux.errno(result) != .SRCH) return error.KillFailed;
    }

    pub fn reap(self: *Job) !u8 {
        return (try self.wait(false)) orelse error.WaitFailed;
    }

    fn waitStatus(self: *Job, nonblocking: bool) !?i32 {
        var status: i32 = 0;
        const flags: u32 = if (nonblocking) linux.W.NOHANG else 0;
        const pid = linux.wait4(self.child.pid, &status, flags, null);
        if (nonblocking and pid == 0) return null;
        if (pid != @as(usize, @intCast(self.child.pid))) return error.WaitFailed;
        return status;
    }

    fn exitCode(status: i32) u8 {
        return @intCast(if (status & 127 == 0) status >> 8 else 128 + (status & 127));
    }

    pub fn wait(self: *Job, nonblocking: bool) !?u8 {
        const code = self.draining orelse
            exitCode(try self.waitStatus(nonblocking) orelse return null);
        self.id = 0;
        return code;
    }

    pub fn cancelStream(self: *Job) !void {
        if (self.draining != null) return error.DuplicateCancellation;
        try self.kill();
        const status = try self.waitStatus(false) orelse return error.WaitFailed;
        if (status & 127 != @backingInt(linux.SIG.KILL)) {
            self.draining = exitCode(status);
            return;
        }
        for (&self.streams) |*stream| stream.close();
        self.id = 0;
    }

    pub fn abort(self: *Job) u8 {
        if (self.id == 0) return 0;
        if (self.draining == null) self.kill() catch std.process.exit(45);
        for (&self.streams) |*stream| stream.close();
        return self.reap() catch std.process.exit(46);
    }
};

const Stream = struct {
    fd: i32 = -1,
    bytes: [192]u8 = undefined,
    len: usize = 0,

    pub fn close(self: *Stream) void {
        if (self.fd >= 0 and linux.close(self.fd) != 0) std.process.exit(47);
        self.fd = -1;
    }

    fn line(self: *Stream) !?[]const u8 {
        if (std.mem.indexOfScalar(u8, self.bytes[0..self.len], '\n')) |end| {
            return self.bytes[0..end];
        }
        if (self.len == self.bytes.len) return error.LongLine;
        if (self.fd == -1 and self.len != 0) return error.ShortLine;
        return null;
    }

    fn read(self: *Stream) !void {
        const rest = self.bytes[self.len..];
        const n = linux.read(self.fd, rest.ptr, rest.len);
        if (n > rest.len) return error.ReadFailed;
        if (n == 0) self.close();
        self.len += n;
    }
};

fn send(fd: i32, event: Frame) !void {
    var buf: [32]u8 = undefined;
    const n = try event.encode(&buf);
    if (linux.write(fd, &buf, n) != n) return error.Disconnected;
}

fn advance(fd: i32, jobs: *[2]Job) !void {
    for (0..32) |_| {
        var polls: [4]linux.pollfd = @splat(.{ .fd = -1, .events = linux.POLL.IN, .revents = 0 });
        var active = false;
        for (jobs, 0..) |*job, i| {
            if (job.id == 0) continue;
            active = true;
            for (&job.streams, 0..) |*stream, j| {
                polls[i * 2 + j].fd = stream.fd;
                while (try stream.line()) |line| {
                    const consumed = line.len + 1;
                    defer {
                        std.mem.copyForwards(u8, &stream.bytes, stream.bytes[consumed..stream.len]);
                        stream.len -= consumed;
                    }
                    if (j == 0 and (std.mem.eql(u8, line, "ready") or
                        std.mem.startsWith(u8, line, "tree "))) continue;
                    return send(fd, .{
                        .op = if (j == 0) .stdout else .stderr,
                        .id = job.id,
                        .data = line,
                    });
                }
            }
            if (job.streams[0].fd == -1 and job.streams[1].fd == -1) {
                const id = job.id;
                var code: [3]u8 = undefined;
                const data = try std.fmt.bufPrint(&code, "{d}", .{try job.reap()});
                return send(fd, .{ .op = .exit, .id = id, .data = data });
            }
        }
        if (!active) return error.NoJob;
        const count = linux.poll(&polls, polls.len, 100);
        if (count > polls.len) return error.PollFailed;
        if (count == 0) return send(fd, .{ .op = .tick });
        for (polls, 0..) |p, i| {
            if (p.revents != 0) try jobs[i / 2].streams[i % 2].read();
        }
    }
    return error.StreamBudget;
}

pub fn serve(fd: i32, first: []const u8) !void {
    var jobs: [2]Job = .{ .{}, .{} };
    defer {
        for (&jobs) |*job| _ = job.abort();
    }
    var last: u32 = 0;
    var buf: [32]u8 = undefined;
    for (0..256) |step| {
        const n = if (step == 0) first.len else linux.read(fd, &buf, buf.len);
        if (n == 0 or n > buf.len) return error.Disconnected;
        const bytes = if (step == 0) first else buf[0..n];
        if (bytes[n - 1] != '\n') return error.BadFrame;
        const cmd = try Frame.decode(bytes[0 .. n - 1]);
        switch (cmd.op) {
            .hold, .build => {
                if (cmd.id <= last) return error.StaleId;
                last = cmd.id;
                const slot = if (jobs[0].id == 0) &jobs[0] else &jobs[1];
                // A single table.tmp belongs to the volume. Never let two
                // publishers race its rename, even with a malformed schedule.
                const writing = (jobs[0].id != 0 and jobs[0].writer) or
                    (jobs[1].id != 0 and jobs[1].writer);
                if (slot.id != 0 or (cmd.op == .build and writing)) {
                    try send(fd, .{ .op = .busy, .id = cmd.id });
                    continue;
                }
                const hold = cmd.op == .hold;
                const child = try agent.spawn(fd, if (hold) .SRC else .BLD, true, hold);
                slot.* = .{
                    .id = cmd.id,
                    .child = child,
                    .writer = !hold,
                    .streams = .{ .{ .fd = child.out }, .{ .fd = child.err } },
                };
                try send(fd, .{ .op = .started, .id = cmd.id });
            },
            .cancel => {
                for (&jobs) |*job| {
                    if (job.id == cmd.id) {
                        try job.kill();
                        break;
                    }
                } else return error.StaleId;
                try advance(fd, &jobs);
            },
            .next => try advance(fd, &jobs),
            .stop => {
                for (&jobs) |*job| {
                    if (job.id != 0 and job.abort() != 137) return error.UnexpectedShutdownExit;
                }
                try send(fd, .{ .op = .drained });
                const ack = linux.read(fd, &buf, buf.len);
                if (ack != Frame.done.len or !std.mem.eql(u8, buf[0..ack], Frame.done))
                    return error.MissingAck;
                return;
            },
            else => return error.BadCommand,
        }
    }
    return error.CommandLimit;
}
