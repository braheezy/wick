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

pub fn run(io: Io, log: Io.File, signal: Io.File, fd: i32, output: bool) !void {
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
    for (0..23) |step| {
        const code: u8 = @intCast('@' + step);
        if (step != 0) {
            try log.writeStreamingAll(io, "cycle edit\n");
            try generation(io, signal, fd, @intCast(step));
            try log.writeStreamingAll(io, "cycle awake\n");
        }
        try log.writeStreamingAll(io, "cycle begin\n");
        const start = Io.Clock.awake.now(io);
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
        const result = Io.Clock.awake.now(io);
        try forward(fd, 'O', code);
        const end = Io.Clock.awake.now(io);
        var buf: [96]u8 = undefined;
        try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "cycle built {d} {d} ack={d}\n", .{
            step, start.durationTo(end).toNanoseconds(), result.durationTo(end).toNanoseconds(),
        }));
    }
    try job.reap(false);
    try exchange(fd, "1 X 2 0\n", "1 STOP\n");
    try log.writeStreamingAll(io, "cycle cancel\n");
    try expect(fd, "1 G 2 !\n");
    try log.writeStreamingAll(io, "cycle cancelled\n");
}
