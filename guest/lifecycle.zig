// Linux v6.8 pipe2(2), poll(2), kill(2) and wait4(2). Only the agent
// accesses hvc0. One generation token authorizes one child result.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const agent = @import("agent");

fn ready(fd: i32) !void {
    var event = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&event, 1, 3000) != 1) return error.BuildTimeout;
}

fn expect(fd: i32, frame: []const u8) !void {
    try ready(fd);
    var buf: [32]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (n != frame.len or !std.mem.eql(u8, buf[0..n], frame)) return error.BadBuildFrame;
}

fn exchange(fd: i32, frame: []const u8, reply: []const u8) !void {
    if (linux.write(fd, frame.ptr, frame.len) != frame.len) return error.Disconnected;
    try expect(fd, reply);
}

fn writeToken(fd: i32, code: u8) !void {
    if (linux.write(fd, &[_]u8{code}, 1) != 1) return error.ChildInput;
}

fn readToken(fd: i32, code: u8) !void {
    try ready(fd);
    var byte: [1]u8 = undefined;
    if (linux.read(fd, &byte, 1) != 1 or byte[0] != code) return error.ChildOutput;
}

const Job = struct {
    child: agent.Child,
    input: i32,
    live: bool = true,

    fn start(fd: i32, arg: [*:0]const u8) !Job {
        var pipe: [2]i32 = undefined;
        if (linux.pipe2(&pipe, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        defer _ = linux.close(pipe[0]);
        errdefer _ = linux.close(pipe[1]);
        return .{ .child = try agent.spawnWithInput(fd, .SRC, false, arg, pipe[0]), .input = pipe[1] };
    }

    fn reap(self: *Job, cancel: bool) !void {
        if (cancel and linux.kill(self.child.pid, .KILL) != 0) return error.Kill;
        var status: i32 = 0;
        if (linux.wait4(self.child.pid, &status, 0, null) != @as(usize, @intCast(self.child.pid))) return error.Wait;
        self.live = false;
        if (status != @as(i32, if (cancel) 9 else 0)) return error.ChildExit;
    }

    fn close(self: *Job) void {
        if (self.live) self.reap(true) catch std.process.exit(52);
        _ = linux.close(self.input);
        _ = linux.close(self.child.out);
        _ = linux.close(self.child.err);
    }
};

fn forward(fd: i32, stream: u8, code: u8) !void {
    var frame = "1 O 2 @\n".*;
    var ack = "1 A 2 O@\n".*;
    frame[2] = stream;
    frame[6] = code;
    ack[6] = stream;
    ack[7] = code;
    try exchange(fd, &frame, &ack);
}

fn generation(io: Io, signal: Io.File, fd: i32, step: u8) !void {
    // Allow at most one retired-run notification before the live frame.
    for (0..2) |_| {
        try ready(fd);
        var buf: [16]u8 = undefined;
        const n = linux.read(fd, &buf, buf.len);
        if (n != 8 or !std.mem.startsWith(u8, &buf, "1 G ") or buf[5] != ' ' or buf[7] != '\n')
            return error.BadGeneration;
        if (buf[4] == '1') continue;
        if (buf[4] != '2' or buf[6] != '@' + step) return error.StaleGeneration;
        break;
    } else return error.TooManyStale;
    var marker: [1]u8 = undefined;
    if (try signal.readPositional(io, &.{&marker}, 0) != 1 or marker[0] != step)
        return error.StaleGeneration;
}

pub fn run(io: Io, log: Io.File, signal: Io.File, fd: i32, output: bool, burst: ?bool) !void {
    try exchange(fd, "1 HELLO\n", "1 SRC 1\n");
    {
        var first = try Job.start(fd, "INDEX_CANCEL");
        defer first.close();
        try writeToken(first.input, '@');
        try readToken(first.child.err, '@');
        try exchange(fd, "1 E 1 @\n", "1 K 1\n");
        try first.reap(true);
    }
    try exchange(fd, "1 X 1 137\n", "1 SRC 2\n");
    var job = try Job.start(fd, if (output) "INDEX_OUTPUT" else "INDEX");
    defer job.close();
    var other: ?Job = null;
    defer if (other) |*active| active.close();
    if (burst != null) {
        var tty: linux.termios = undefined;
        if (linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&tty)) != 0) return error.Terminal;
        tty.oflag.OPOST = false;
        if (linux.ioctl(fd, linux.T.CSETS, @intFromPtr(&tty)) != 0) return error.Terminal;
    }
    for (0..23) |step| {
        if (step == 1 and burst != null) other = try producer(fd);
        const code: u8 = @intCast('@' + step);
        if (step != 0) {
            try log.writeStreamingAll(io, "cycle edit\n");
            try generation(io, signal, fd, @intCast(step));
            try log.writeStreamingAll(io, "cycle awake\n");
        }
        try log.writeStreamingAll(io, "cycle begin\n");
        const start = Io.Clock.awake.now(io);
        var transfer: i128 = 0;
        if (other) |*active| {
            try writeToken(active.input, code);
            transfer += try batch(io, fd, active, code, 0, burst.?);
            try saturated(active);
        }
        try writeToken(job.input, code);
        if (output) {
            try readToken(job.child.err, code);
            try forward(fd, 'E', code);
            if (step == 21) {
                try readToken(job.child.err, '#');
                var event = [_]linux.pollfd{.{ .fd = job.child.out, .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&event, 1, 10) != 0) return error.EarlyResult;
            }
            try writeToken(job.input, code);
        }
        try readToken(job.child.out, code);
        if (other) |*active| try saturated(active);
        const result = Io.Clock.awake.now(io);
        try forward(fd, 'O', code);
        const end = Io.Clock.awake.now(io);
        var buf: [96]u8 = undefined;
        try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "cycle built {d} {d} ack={d}\n", .{
            step, start.durationTo(end).toNanoseconds(), result.durationTo(end).toNanoseconds(),
        }));
        if (other) |*active| {
            const stride: usize = if (burst.?) 16 else 4;
            var index = stride;
            while (index < 64) : (index += stride)
                transfer += try batch(io, fd, active, code, index, burst.?);
            try saturated(active);
            const kill = Io.Clock.awake.now(io);
            try active.reap(true);
            var exit = "1 X A 137\n".*;
            var retired = "1 D A\n".*;
            exit[4] = code;
            retired[4] = code;
            try exchange(fd, &exit, &retired);
            const elapsed = kill.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
            // Keep the old descriptors open across replacement. No old
            // bytes can be consumed via the new job's pipes.
            const replacement = if (step < 20) try producer(fd) else null;
            var old = active.*;
            other = replacement;
            defer old.close();
            try saturated(&old);
            try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "cycle stream {d} {d} {d}\n", .{ step, transfer, elapsed }));
        }
    }
    try job.reap(false);
    try exchange(fd, "1 X 2 0\n", "1 STOP\n");
    try log.writeStreamingAll(io, "cycle cancel\n");
    try expect(fd, "1 G 2 !\n");
    try log.writeStreamingAll(io, "cycle cancelled\n");
}

const wire = agent.binary;

// Linux v6.8 include/uapi/linux/fcntl.h and asm-generic/ioctls.h.
fn producer(fd: i32) !Job {
    var job = try Job.start(fd, "STREAM_BUILD");
    errdefer job.close();
    for ([_]i32{ job.child.out, job.child.err }) |pipe| {
        if (linux.fcntl(pipe, linux.F.SETPIPE_SZ, wire.record) != wire.record) return error.PipeCapacity;
    }
    return job;
}

fn saturated(job: *const Job) !void {
    for ([_]i32{ job.child.out, job.child.err }) |pipe| {
        try ready(pipe);
        var queued: i32 = 0;
        if (linux.ioctl(pipe, linux.T.FIONREAD, @intFromPtr(&queued)) != 0 or queued != wire.record)
            return error.NotSaturated;
    }
}

fn batch(io: Io, fd: i32, job: *const Job, code: u8, first: usize, burst: bool) !i128 {
    const start = Io.Clock.awake.now(io);
    const event = wire.Event{ .kind = if (burst) .burst else .data, .id = code, .value = @intCast(first) };
    var buf: [wire.maximum]u8 = undefined;
    event.encode(buf[0..wire.header]);
    const records = event.payload() / wire.record;
    for (0..records) |i| {
        const pipe = if (i % 2 == 0) job.child.out else job.child.err;
        try ready(pipe);
        const offset = wire.header + i * wire.record;
        if (linux.read(pipe, buf[offset..].ptr, wire.record) != wire.record) return error.ShortRecord;
    }
    const len = wire.header + event.payload();
    var sent: usize = 0;
    for (0..256) |_| {
        const n = linux.write(fd, buf[sent..].ptr, len - sent);
        if (n == 0 or n > len - sent) return error.StreamSend;
        sent += n;
        if (sent == len) break;
    } else return error.SendLimit;
    var reply: [32]u8 = undefined;
    const op: u8 = if (first + records == 64) 'K' else 'B';
    try expect(fd, try std.fmt.bufPrint(&reply, "1 {c} {c} {d}\n", .{ op, code, first + records }));
    return start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
}
