// Linux v6.8 include/uapi/asm-generic/termbits.h. Keep canonical input for
// commands and disable output processing so the tty cannot expand binary LF.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("../transport/binary.zig");
const ring = @import("../transport/ring.zig");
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
    const size = wire.header + event.payload();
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
        try readRecord(fd, dest);
    }
}

pub fn serve(fd: i32, first: []const u8, network: bool) !void {
    var initial = try wire.Command.decode(first);
    if (initial.op == .ring or initial.op == .paused or initial.op == .silent or
        initial.op == .mixed or initial.op == .cache)
        return error.MissingOffer;
    try rawOutput(fd);
    var buf: [wire.maximum]u8 = undefined;
    var map_ns: i96 = 0;
    const cooperative = initial.op == .cooperative;
    const region = if (initial.op == .offer or cooperative)
        try negotiate(fd, &initial, &buf, &map_ns)
    else
        null;
    if (cooperative and region == null) return error.NoRegion;
    defer if (region) |pages| {
        if (linux.munmap(pages, ring.size) != 0) std.process.exit(54);
    };
    var data = fd;
    if (initial.op == .separate) {
        const raw = linux.openat(linux.AT.FDCWD, "/dev/hvc1", .{
            .ACCMODE = .RDWR,
            .CLOEXEC = true,
        }, 0);
        if (raw > std.math.maxInt(i32)) return error.OpenConsole;
        data = @intCast(raw);
    } else if (initial.op != .shared and initial.op != .ring and
        initial.op != .cache and initial.op != .mixed and
        initial.op != .paused and initial.op != .silent and initial.op != .done and
        initial.op != .coalesced and !cooperativeFixture(initial))
        return error.BadNegotiation;
    defer if (data != fd and linux.close(data) != 0) std.process.exit(49);
    if (data != fd) try rawOutput(data);
    var pump = Pump{
        .fd = fd,
        .data = data,
        .buf = &buf,
        .network = network,
        .region = region,
        .cooperative = cooperative,
        .coalesced = initial.op == .coalesced,
    };
    defer pump.abortAll();
    try pump.run(initial);
    if (region != null) try reportMapping(map_ns);
}

// The two slots share a single console and reply buffer. The caller owns
// the mapping and consoles until both children have been reaped.
const Pump = struct {
    fd: i32,
    data: i32,
    buf: *[wire.maximum]u8,
    network: bool,
    region: ?*ring.Region,
    cooperative: bool,
    coalesced: bool,
    jobs: [2]Job = .{ .{}, .{} },
    sequence: [2]u32 = .{ 0, 0 },
    transfers: [2]Transfer = .{ .{}, .{} },
    last: u32 = 0,

    fn abortAll(self: *Pump) void {
        for (&self.jobs) |*job| _ = job.abort();
    }

    fn run(self: *Pump, initial: wire.Command) !void {
        var cmd = initial;
        // One immediate retry per grant, then one per ms per slot for 90 s.
        const immediate = wire.scheduled_jobs_max * (wire.stream_max + 1);
        const retries: usize = if (self.cooperative) 2 * immediate + 2 * 90_000 else 0;
        for (0..wire.scheduled_jobs_max * (wire.batches + 4) + retries + 1) |iteration| {
            if (iteration != 0) {
                var bytes: [32]u8 = undefined;
                const n = linux.read(self.fd, &bytes, bytes.len);
                if (n > bytes.len) return error.Disconnected;
                cmd = try wire.Command.decode(bytes[0..n]);
            }
            if (cmd.op == .done) {
                if (self.jobs[0].id != 0 or self.jobs[1].id != 0) return error.ActiveChildren;
                return;
            }
            if (iteration == 0 or isLaunch(cmd)) {
                try self.launch(cmd);
            } else {
                try self.dispatch(cmd);
            }
        }
        return error.CommandLimit;
    }

    fn isLaunch(cmd: wire.Command) bool {
        return switch (cmd.op) {
            .start, .cache, .mixed, .paused, .silent => true,
            else => cooperativeFixture(cmd),
        };
    }

    fn launch(self: *Pump, cmd: wire.Command) !void {
        const index = cmd.id % self.jobs.len;
        const job = &self.jobs[index];
        const region = self.region;
        const writer = switch (cmd.op) {
            .cache, .mixed, .build, .edits => true,
            else => false,
        };
        if (cmd.id <= self.last or job.id != 0) return error.BadGeneration;
        const mixed = cmd.op == .mixed;
        if (mixed and !self.network) return error.BadNetworkJob;
        if (cmd.op == .cache and region == null) return error.NoRegion;
        if (writer) {
            for (&self.jobs) |*active| {
                if (active.id != 0 and active.writer) return error.CacheBusy;
            }
        }
        const paused = cmd.op == .paused;
        if (paused and (region == null or (cmd.id != 1 and cmd.id != 4))) return error.BadPause;
        if (cooperativeFixture(cmd) and !self.cooperative) return error.BadNegotiation;
        if (!self.cooperative and cmd.op == .silent and cmd.id != 1) return error.BadGeneration;
        const name: [*:0]const u8 = switch (cmd.op) {
            .inspect => "INSPECT",
            .build => "BUILD",
            .edits => "EDITS",
            .relay => "TAIL",
            .silent => "SILENT",
            .pause_out => "PAUSE_OUT",
            .pause_err => "PAUSE_ERR",
            .delayed => "DELAYED",
            .paused => if (cmd.id == 1) "PAUSE_OUT" else "PAUSE_ERR",
            .mixed => if (region != null) "MIXTAIL" else "MIX",
            .cache => "CACHE",
            else => if (region != null) "TAIL" else "BINARY",
        };
        const mode: @import("../transport/protocol.zig").Mode = switch (cmd.op) {
            .mixed => .NET,
            .cache, .build, .edits => .BLD,
            else => .SRC,
        };
        const child = try @import("../agent.zig").spawnFixture(self.fd, mode, true, name);
        job.* = .{
            .id = cmd.id,
            .child = child,
            .writer = writer,
            .mixed_report = mixed,
            .streams = .{ .{ .fd = child.out }, .{ .fd = child.err } },
        };
        self.transfers[index] = .{ .streaming = switch (cmd.op) {
            .inspect, .build, .edits, .relay => true,
            else => false,
        } };
        self.last = cmd.id;
        self.sequence[index] = 0;
        try reply(self.fd, .{ .kind = .started, .id = cmd.id, .value = 0 }, self.buf);
    }

    fn dispatch(self: *Pump, cmd: wire.Command) !void {
        const index = cmd.id % self.jobs.len;
        const job = &self.jobs[index];
        const seq = &self.sequence[index];
        const fd = self.fd;
        const region = self.region;
        if (job.id != cmd.id) return error.BadGeneration;
        const transfer_state = &self.transfers[index];
        if (transfer_state.streaming and cmd.op != .stream and cmd.op != .streams and
            cmd.op != .kill)
            return error.BadCommand;
        switch (cmd.op) {
            .stream, .streams => {
                if (!transfer_state.streaming) return error.BadCommand;
                const width: usize = if (cmd.op == .streams) wire.depth else 1;
                const event = try transfer_state.readStream(job, seq, region.?, width);
                try reply(fd, event, self.buf);
            },
            .live => {
                const pages = region orelse return error.NoRegion;
                try liveGrant(fd, &self.jobs, cmd, seq, pages, self.buf);
            },
            .probe => {
                const pages = region orelse return error.NoRegion;
                try probeGrant(fd, &self.jobs, cmd, seq, pages, self.buf);
            },
            .grant, .burst, .tail => {
                if (self.cooperative) {
                    try transfer_state.run(fd, cmd, job, seq, region.?, self.buf);
                } else try transfer(cmd, job, seq, region, self.coalesced, self.data, self.buf);
            },
            .stop => {
                for (&self.jobs) |*active| {
                    if (active.id == 0 or active.abort() != 137) return error.BadShutdown;
                }
                try reply(fd, .{ .kind = .drained, .id = cmd.id, .value = self.jobs.len }, self.buf);
            },
            .finish, .kill => try self.finish(cmd),
            else => return error.BadCommand,
        }
    }

    fn finish(self: *Pump, cmd: wire.Command) !void {
        const index = cmd.id % self.jobs.len;
        const job = &self.jobs[index];
        std.debug.assert(job.id == cmd.id);
        if (self.transfers[index].streaming) {
            std.debug.assert(cmd.op == .kill);
            try job.cancelStream();
            try reply(self.fd, .{
                .id = cmd.id,
                .kind = if (job.draining == null) .exited else .draining,
                .value = job.draining orelse 137,
            }, self.buf);
            return;
        }
        const code = if (cmd.op == .kill) job.abort() else code: {
            const goal = wire.batches + @as(u32, @intFromBool(self.region != null));
            if (self.sequence[index] != goal) return error.PendingData;
            if (job.mixed_report) try reportMixed(job.child.out);
            for (&job.streams) |*stream| stream.close();
            break :code try job.reap();
        };
        try reply(self.fd, .{ .kind = .exited, .id = cmd.id, .value = code }, self.buf);
    }
};

// Report once after the timed exchange, outside the offer round trip.
fn reportMapping(ns: i96) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const log = try std.Io.Dir.cwd().openFile(io, "/dev/kmsg", .{ .mode = .write_only });
    defer log.close(io);
    var buf: [64]u8 = undefined;
    try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "wick map_ns={d}\n", .{ns}));
}

fn negotiate(
    fd: i32,
    cmd: *wire.Command,
    buf: *[wire.maximum]u8,
    map_ns: *i96,
) !?*ring.Region {
    if (cmd.id != ring.layout_id) return error.BadLayout;
    const io = std.Io.Threaded.global_single_threaded.io();
    const start = std.Io.Clock.awake.now(io);
    const region = try @import("../transport/uio.zig").map();
    map_ns.* = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    errdefer if (region) |pages| {
        if (linux.munmap(pages, ring.size) != 0) std.process.exit(52);
    };
    try reply(fd, .{
        .kind = .capability,
        .id = ring.layout_id,
        .value = @intFromBool(region != null),
    }, buf);
    var bytes: [32]u8 = undefined;
    const n = linux.read(fd, &bytes, bytes.len);
    if (n > bytes.len) return error.Disconnected;
    cmd.* = try wire.Command.decode(bytes[0..n]);
    if (region != null and cmd.op != .ring and cmd.op != .paused and
        cmd.op != .silent and cmd.op != .cache and cmd.op != .mixed and cmd.op != .done and
        !cooperativeFixture(cmd.*))
        return error.BadNegotiation;
    if (region == null and cmd.op != .coalesced) return error.BadNegotiation;
    return region;
}

fn cooperativeFixture(cmd: wire.Command) bool {
    return switch (cmd.op) {
        .pause_out, .pause_err, .delayed, .inspect, .build, .edits, .relay => true,
        else => false,
    };
}

// Linux v6.8 ppoll(2). A stalled pipe relinquishes the console to the
// scheduler. Keep all bytes in this generation's ring slots until the
// entire grant is ready. Another generation owns the other four slots.
const Transfer = struct {
    streaming: bool = false,
    next_pipe: usize = 0,
    pending: ?wire.Command = null,
    used: u32 = 0,

    // Linux v6.8 ppoll(2), read(2), wait4(2). POLLHUP can coexist with
    // buffered data. Only a zero-length read retires that pipe.
    fn readStream(
        self: *Transfer,
        job: *Job,
        seq: *u32,
        pages: *ring.Region,
        width: usize,
    ) !wire.Event {
        std.debug.assert(seq.* <= wire.stream_max);
        const id = job.id;
        const first = seq.*;
        const tag = first << 16;
        const parked = wire.Event{ .kind = .parked, .id = id, .value = tag };
        for (0..width) |i| {
            if (job.streams[0].fd < 0 and job.streams[1].fd < 0) break;
            if (i > 0 and seq.* == wire.stream_max) break;
            if (!try self.readSlot(job, seq.*, pages, i == 0)) break;
            seq.* += 1;
        }
        if (seq.* != first) {
            asm volatile ("dmb sy" ::: .{ .memory = true });
            return .{ .kind = .frames, .id = id, .value = tag | (seq.* - first) };
        }
        if (job.streams[0].fd >= 0 or job.streams[1].fd >= 0) return parked;
        const code = try job.wait(true) orelse return parked;
        return .{ .kind = .eof, .id = id, .value = tag | code };
    }

    fn readSlot(self: *Transfer, job: *Job, seq: u32, pages: *ring.Region, block: bool) !bool {
        var polls: [2]linux.pollfd = undefined;
        for (&job.streams, &polls) |*pipe, *entry| {
            entry.* = .{ .fd = pipe.fd, .events = linux.POLL.IN, .revents = 0 };
        }
        var timeout = linux.timespec{ .sec = 0, .nsec = if (block) 250_000 else 0 };
        const ready = linux.ppoll(&polls, polls.len, &timeout, null);
        if (ready > polls.len) return error.ProducerPoll;
        if (ready == 0) return false;
        for (0..2) |offset| {
            const index = (self.next_pipe + offset) % 2;
            if (polls[index].revents == 0) continue;
            const pipe = &job.streams[index];
            const dest = ring.slot(pages, job.id, seq);
            const n = linux.read(pipe.fd, dest, dest.len);
            if (n > dest.len) return error.ProducerRead;
            if (n == 0) {
                pipe.close();
                continue;
            }
            if (seq == wire.stream_max) return error.StreamLimit;
            self.next_pipe = 1 - index;
            const flag: u32 = if (index == 0) 0 else ring.stderr_bit;
            ring.publish(pages, job.id, seq, flag | @as(u32, @intCast(n)));
            return true;
        }
        return false;
    }

    fn run(
        self: *Transfer,
        fd: i32,
        cmd: wire.Command,
        job: *Job,
        seq: *u32,
        pages: *ring.Region,
        buf: *[wire.maximum]u8,
    ) !void {
        if (self.pending) |old| {
            if (old.id != cmd.id or old.op != cmd.op) return error.BadResume;
        }
        const grant = try ring.Grant.init(cmd, seq.*);
        const total = grant.count * grant.length;
        std.debug.assert(self.used < total);
        // Linux v6.8 fs/select.c, do_sys_poll / poll_select_finish.
        // The raw ppoll syscall writes back the remaining timeout. Limit
        // even a byte-at-a-time producer to one grant's worth of reads.
        var timeout = linux.timespec{ .sec = 0, .nsec = 250_000 };
        const reads_max = wire.depth * (wire.batch / wire.record);
        for (0..reads_max + 1) |reads| {
            const pipe = job.streams[self.used / wire.record % 2].fd;
            var poll = [_]linux.pollfd{.{ .fd = pipe, .events = linux.POLL.IN, .revents = 0 }};
            const ready = if (reads == reads_max) 0 else linux.ppoll(&poll, 1, &timeout, null);
            if (ready == 0) {
                self.pending = cmd;
                return reply(fd, .{
                    .kind = .parked,
                    .id = cmd.id,
                    .value = (grant.first << 16) | self.used,
                }, buf);
            }
            if (ready != 1) return error.ProducerPoll;
            const slot = ring.slot(pages, cmd.id, grant.first + self.used / wire.batch);
            const dest = slot[self.used % wire.batch ..];
            const limit = @min(total - self.used, wire.record - self.used % wire.record);
            const n = linux.read(pipe, dest.ptr, limit);
            if (n == 0 or n > limit) return error.ShortRecord;
            self.used += @intCast(n);
            if (self.used == total) break;
        } else return error.GrantLimit;
        for (0..grant.count) |_| {
            ring.publish(pages, cmd.id, seq.*, @intCast(grant.length));
            seq.* += 1;
        }
        self.* = .{};
        asm volatile ("dmb sy" ::: .{ .memory = true });
        try reply(fd, .{ .kind = .published, .id = cmd.id, .value = grant.first }, buf);
    }
};

fn transfer(
    cmd: wire.Command,
    job: *Job,
    seq: *u32,
    region: ?*ring.Region,
    coalesced: bool,
    data: i32,
    buf: *[wire.maximum]u8,
) !void {
    const grant = try ring.Grant.init(cmd, seq.*);
    if (cmd.op == .burst and region == null and !coalesced)
        return error.BadNegotiation;
    if (cmd.op == .tail and region == null) return error.BadNegotiation;
    for (0..grant.count) |i| {
        const target = if (region) |pages|
            ring.slot(pages, cmd.id, seq.*)
        else
            buf[wire.header + i * wire.batch ..][0..wire.batch];
        if (cmd.op == .tail) {
            try readRecord(job.child.out, target[0..wire.tail]);
        } else try batch(job, target);
        if (region) |pages| ring.publish(pages, cmd.id, seq.*, @intCast(grant.length));
        seq.* += 1;
    }
    const event = wire.Event{
        .kind = if (region != null) .published else if (cmd.op == .burst) .burst else .data,
        .id = cmd.id,
        .value = grant.first,
    };
    // Complete all shared writes before the console doorbell.
    if (region != null) asm volatile ("dmb sy" ::: .{ .memory = true });
    try reply(data, event, buf);
}

fn readRecord(fd: i32, dest: []u8) !void {
    var used: usize = 0;
    while (used < dest.len) {
        var poll = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&poll, 1, 500) != 1) return error.ProducerTimeout;
        const n = linux.read(fd, dest[used..].ptr, dest.len - used);
        if (n == 0 or n > dest.len - used) return error.ShortRecord;
        used += n;
    }
}

// Only numeric counters leave the child. Never log arbitrary pipe bytes.
fn reportMixed(fd: i32) !void {
    var buf: [160]u8 = undefined;
    try readRecord(fd, buf[0..32]);
    const ns = std.mem.readInt(u64, buf[0..8], .little);
    const overlap = std.mem.readInt(u64, buf[8..16], .little);
    const hits = std.mem.readInt(u64, buf[16..24], .little);
    const cache_ns = std.mem.readInt(u64, buf[24..32], .little);
    if (ns == 0 or overlap == 0 or overlap > @import("../network/link.zig").rounds)
        return error.BadMixedReport;
    if (hits < 15 or hits > 16 or cache_ns == 0)
        return error.BadMixedReport;
    const io = std.Io.Threaded.global_single_threaded.io();
    const log = try std.Io.Dir.cwd().openFile(io, "/dev/kmsg", .{ .mode = .write_only });
    defer log.close(io);
    const format = "wick mixed udp_ns={d} overlap={d} hits={d} cache_ns={d}\n";
    const line = try std.fmt.bufPrint(&buf, format, .{
        ns,
        overlap,
        hits,
        cache_ns,
    });
    try log.writeStreamingAll(io, line);
}

// Linux v6.8 ppoll(2), canonical hvc0. A progress event reserves one
// control response. Even an immediately readable producer cannot publish
// ahead of it. Read at most the rest of this record while awaiting control.
fn interruptRecord(fd: i32, pipe: i32, remaining: *[]u8) !wire.Command {
    const io = std.Io.Threaded.global_single_threaded.io();
    const start = std.Io.Clock.awake.now(io);
    const rest = remaining.*;
    var used: usize = 0;
    for (0..rest.len + 1) |_| {
        var fds = [_]linux.pollfd{
            .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (used == rest.len) -1 else pipe, .events = linux.POLL.IN, .revents = 0 },
        };
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        const elapsed_ms = @divFloor(elapsed, std.time.ns_per_ms);
        if (elapsed_ms >= 500) return error.ControlTimeout;
        const n = linux.poll(&fds, fds.len, @intCast(500 - elapsed_ms));
        if (n == 0 or n > fds.len) return error.ControlTimeout;
        if (fds[0].revents != 0) {
            var bytes: [32]u8 = undefined;
            const count = linux.read(fd, &bytes, bytes.len);
            if (count > bytes.len) return error.Disconnected;
            const cmd = try wire.Command.decode(bytes[0..count]);
            if (cmd.op != .kill) return error.BadCommand;
            remaining.* = rest[used..];
            return cmd;
        }
        const read = linux.read(pipe, rest[used..].ptr, rest.len - used);
        if (read == 0 or read > rest.len - used) return error.ShortRecord;
        used += read;
    }
    return error.ControlTimeout;
}

fn probeGrant(
    fd: i32,
    jobs: *[2]Job,
    cmd: wire.Command,
    seq: *u32,
    region: *ring.Region,
    buf: *[wire.maximum]u8,
) !void {
    const grant = try ring.Grant.init(cmd, seq.*);
    const checkpoint = try wire.checkpoint(cmd.id);
    const job = &jobs[cmd.id % 2];
    for (0..grant.count) |i| {
        const slot = ring.slot(region, cmd.id, seq.*);
        for (0..4) |j| {
            const dest = slot[j * wire.record ..][0..wire.record];
            const pipe = job.streams[j % 2].fd;
            if (i * 4 + j != checkpoint / wire.record) {
                try readRecord(pipe, dest);
                continue;
            }
            try readRecord(pipe, dest[0..wire.tail]);
            try reply(fd, .{ .id = cmd.id, .kind = .progress, .value = checkpoint }, buf);
            var remaining: []u8 = dest[wire.tail..];
            const kill = try interruptRecord(fd, pipe, &remaining);
            const victim = &jobs[kill.id % 2];
            if (victim.id != kill.id) return error.BadGeneration;
            if (victim.abort() != 137) return error.CancelFailed;
            try reply(fd, .{ .id = kill.id, .kind = .exited, .value = 137 }, buf);
            if (kill.id == cmd.id) return;
            try awaitResume(fd, cmd.id);
            try readRecord(pipe, remaining);
        }
        ring.publish(region, cmd.id, seq.*, wire.batch);
        seq.* += 1;
    }
    asm volatile ("dmb sy" ::: .{ .memory = true });
    try reply(fd, .{ .kind = .published, .id = cmd.id, .value = grant.first }, buf);
}

// Linux v6.8 ppoll(2). Control has priority before each pipe read, even
// when both descriptors are ready. A single deadline covers the grant.
fn liveGrant(
    fd: i32,
    jobs: *[2]Job,
    cmd: wire.Command,
    seq: *u32,
    region: *ring.Region,
    buf: *[wire.maximum]u8,
) !void {
    const grant = try ring.Grant.init(cmd, seq.*);
    const job = &jobs[cmd.id % 2];
    const io = std.Io.Threaded.global_single_threaded.io();
    const start = std.Io.Clock.awake.now(io);
    var used: usize = 0;
    var cancelled = false;
    for (0..wire.batch * wire.depth + 1) |_| {
        const pipe = job.streams[used / wire.record % 2].fd;
        var fds = [_]linux.pollfd{
            .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = pipe, .events = linux.POLL.IN, .revents = 0 },
        };
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        const ms = @divFloor(elapsed, std.time.ns_per_ms);
        if (ms >= 500) return error.ProducerTimeout;
        const ready = linux.poll(&fds, fds.len, @intCast(500 - ms));
        if (ready == 0 or ready > fds.len) return error.ProducerTimeout;
        if (fds[0].revents != 0) {
            if (cancelled) return error.DuplicateCancellation;
            if (try preempt(fd, jobs, cmd.id, @intCast(used), buf)) return;
            cancelled = true;
            continue;
        }
        const slot = ring.slot(region, cmd.id, seq.*);
        const dest = slot[used % wire.batch ..];
        const limit = wire.record - used % wire.record;
        const n = linux.read(pipe, dest.ptr, limit);
        if (n == 0 or n > limit) return error.ShortRecord;
        used += n;
        if (used % wire.batch != 0) continue;
        ring.publish(region, cmd.id, seq.*, wire.batch);
        seq.* += 1;
        if (used == grant.count * wire.batch) {
            asm volatile ("dmb sy" ::: .{ .memory = true });
            return reply(fd, .{ .kind = .published, .id = cmd.id, .value = grant.first }, buf);
        }
    }
    return error.GrantLimit;
}

fn preempt(fd: i32, jobs: *[2]Job, id: u32, used: u32, buf: *[wire.maximum]u8) !bool {
    const kill = try readCommand(fd);
    if (kill.op != .kill) return error.BadCommand;
    const victim = &jobs[kill.id % 2];
    if (victim.id != kill.id) return error.BadGeneration;
    const code = victim.abort();
    if (code != 137) return error.CancelFailed;
    try reply(fd, .{
        .kind = .preempted,
        .id = kill.id,
        .value = (@as(u32, code) << 24) | used,
    }, buf);
    if (kill.id == id) return true;
    try awaitResume(fd, id);
    return false;
}

fn readCommand(fd: i32) !wire.Command {
    var bytes: [32]u8 = undefined;
    const n = linux.read(fd, &bytes, bytes.len);
    if (n > bytes.len) return error.Disconnected;
    return wire.Command.decode(bytes[0..n]);
}

fn awaitResume(fd: i32, id: u32) !void {
    var poll = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&poll, 1, 500) != 1) return error.ResumeTimeout;
    const cmd = try readCommand(fd);
    if (cmd.op != .resume_grant or cmd.id != id) return error.BadResume;
}
