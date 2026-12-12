// Linux v6.8 include/uapi/asm-generic/termbits.h. Keep canonical input for
// commands and disable output processing so the tty cannot expand binary LF.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("binary.zig");
const Job = @import("supervisor.zig").Job;

fn rawOutput(fd: i32) !void {
    var tty: linux.termios = undefined;
    if (linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&tty)) != 0) return error.GetTty;
    tty.oflag.OPOST = false;
    tty.lflag.ECHO = false;
    if (linux.ioctl(fd, linux.T.CSETS, @intFromPtr(&tty)) != 0) return error.SetTty;
}

fn reply(fd: i32, event: wire.Event, buf: *[wire.maximum]u8) !void {
    event.encode(buf[0..wire.header]);
    const size: usize = if (event.kind == .data) wire.maximum else wire.header;
    var sent: usize = 0;
    while (sent < size) {
        const n = linux.write(fd, buf[sent..].ptr, size - sent);
        if (n == 0 or n > size - sent) return error.Disconnected;
        sent += n;
    }
}

fn batch(job: *Job, buf: []u8) !void {
    // The fixture writes PIPE_BUF records in alternating order. Never wait
    // indefinitely for a producer that fails before filling a record.
    for (0..4) |i| {
        const fd = job.streams[i % 2].fd;
        const dest = buf[i * wire.record ..][0..wire.record];
        var used: usize = 0;
        while (used < dest.len) {
            var poll = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&poll, 1, 500) != 1) return error.ProducerTimeout;
            const n = linux.read(fd, dest[used..].ptr, dest.len - used);
            if (n == 0 or n > dest.len - used) return error.ShortRecord;
            used += n;
        }
    }
}

pub fn serve(fd: i32, first: []const u8) !void {
    const initial = try wire.Command.decode(first);
    try rawOutput(fd);
    var data = fd;
    if (initial.op == .separate) {
        const raw = linux.openat(linux.AT.FDCWD, "/dev/hvc1", .{
            .ACCMODE = .RDWR,
            .CLOEXEC = true,
        }, 0);
        if (raw > std.math.maxInt(i32)) return error.OpenConsole;
        data = @intCast(raw);
    } else if (initial.op != .shared) return error.BadNegotiation;
    defer if (data != fd and linux.close(data) != 0) std.process.exit(49);
    if (data != fd) try rawOutput(data);
    var jobs: [2]Job = .{ .{}, .{} };
    defer {
        for (&jobs) |*job| _ = job.abort();
    }
    var sequence = [_]u32{ 0, 0 };
    var last: u32 = 0;
    var buf: [wire.maximum]u8 = undefined;
    var cmd = initial;
    for (0..2 * wire.batches + 32) |iteration| {
        if (iteration != 0) {
            var bytes: [32]u8 = undefined;
            const n = linux.read(fd, &bytes, bytes.len);
            if (n > bytes.len) return error.Disconnected;
            cmd = try wire.Command.decode(bytes[0..n]);
        }
        if (cmd.op == .done) {
            if (jobs[0].id != 0 or jobs[1].id != 0) return error.ActiveChildren;
            return;
        }
        const index = cmd.id % 2;
        const job = &jobs[index];
        const seq = &sequence[index];
        if (iteration == 0 or cmd.op == .start) {
            if (cmd.id <= last or job.id != 0) return error.BadGeneration;
            last = cmd.id;
            const child = try @import("agent.zig").spawnFixture(fd, .SRC, true, "BINARY");
            job.* = .{
                .id = cmd.id,
                .child = child,
                .streams = .{ .{ .fd = child.out }, .{ .fd = child.err } },
            };
            seq.* = 0;
            try reply(fd, .{ .kind = .started, .id = cmd.id, .value = 0 }, &buf);
            continue;
        }
        if (job.id != cmd.id) return error.BadGeneration;
        switch (cmd.op) {
            .grant => {
                if (seq.* >= wire.batches) return error.CreditOverflow;
                try batch(job, buf[wire.header..]);
                try reply(data, .{ .kind = .data, .id = cmd.id, .value = seq.* }, &buf);
                seq.* += 1;
            },
            .stop => {
                for (&jobs) |*active| {
                    if (active.id == 0 or active.abort() != 137) return error.BadShutdown;
                }
                try reply(fd, .{ .kind = .drained, .id = cmd.id, .value = jobs.len }, &buf);
            },
            .finish, .kill => {
                const code = if (cmd.op == .kill) job.abort() else code: {
                    if (seq.* != wire.batches) return error.PendingData;
                    for (&job.streams) |*stream| stream.close();
                    break :code try job.reap();
                };
                try reply(fd, .{ .kind = .exited, .id = cmd.id, .value = code }, &buf);
            },
            else => return error.BadCommand,
        }
    }
    return error.CommandLimit;
}
