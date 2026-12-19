// Worker-owned Wick v3 scheduling. The stopped owner still validates and
// snapshots each grant. A blocked stream retains only its own framed batch.
const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig");
const wire = @import("../transport/binary.zig");
const Self = @This();
const Request = Server.Request;
const Command = wire.Command;

const Client = struct {
    fd: i32 = -1,
    bytes: [8192]u8 = undefined,
    used: usize = 0,
    opened: std.Io.Timestamp = .zero,

    fn release(self: *Client) void {
        Server.close(self.fd);
        self.fd = -1;
        self.used = 0;
    }
};

const Job = struct {
    api: Server = .{ .listener = -1, .job_id = 0, .scheduled = true },
    generation: u32 = 0,
    streaming: bool = false,
    draining: ?u8 = null,
    parked: ?Command = null,
    parked_at: ?std.Io.Timestamp = null,
    partial_bytes: u32 = 0,
    window: Server.Bulk.Window = .{},
    kill: i32 = -1,
    start: i32 = -1,

    fn release(self: *Job) void {
        self.api.deinit();
        Server.close(self.kill);
        Server.close(self.start);
        self.* = .{};
    }

    // Docker Engine v1.52 multiplexed attach, network byte order.
    fn frame(self: *Job, meta: Server.ring.Frame, data: []const u8) void {
        std.debug.assert(meta.channel == 1 or meta.channel == 2);
        std.debug.assert(meta.length > 0 and meta.length <= wire.batch);
        const window = &self.window;
        std.debug.assert(window.sent == 0);
        window.limit = 8 + meta.length;
        window.bytes[0..4].* = .{ meta.channel, 0, 0, 0 };
        std.mem.writeInt(u32, window.bytes[4..8], meta.length, .big);
        @memcpy(window.bytes[8..window.limit], data[0..meta.length]);
        window.state = .buffered;
    }

    fn flush(self: *Job) !void {
        const window = &self.window;
        if (window.state != .buffered) return;
        if (self.api.attached >= 0) {
            window.flush(self.api.attached) catch |err| {
                if (err != error.ClientDisconnected) return err;
                Server.close(self.api.attached);
                self.api.attached = -1;
            };
            if (self.api.attached >= 0 and window.sent < window.limit) return;
        }
        window.sent = 0;
        window.state = .ready;
        window.sequence += 1;
    }

    fn complete(self: *Job, code: u8) !void {
        self.api.markExited(code);
        if (self.api.waiting >= 0) try self.api.replyWait();
        if (self.kill >= 0) {
            if (code == 137) {
                Server.acknowledgeKill(self.kill);
            } else {
                reject(self.kill, "409 Conflict");
                Server.close(self.kill);
            }
            self.kill = -1;
        }
        if (self.api.automatic) self.release();
    }
};

pub const Readiness = enum { @"poll-all", narrow, bounded, interruptible };
const clients_max = 12;
clients: [clients_max]Client = @splat(.{}),
jobs: [2]Job = .{ .{}, .{} },
created: u32 = 0,
last: u32 = 0,
cursor: usize = 0,
shutdown: i32 = -1,
opened: std.Io.Timestamp = .zero,
closing: bool = false,
readiness: Readiness = .interruptible,
skipped: u8 = 0,
// A wide grant is issued only to a lone producer. A new peer may
// start while its remaining batches await writable socket space.
spill: [(wire.depth - 1) * wire.batch]u8 = undefined,
spill_owner: u32 = 0,
spill_offset: usize = 0,
spill_frames: Server.ring.Frames = .{},
last_poll: std.Io.Timestamp = .zero,
poll_ns: i96 = 0,
drain_ns: i96 = 0,
polls: u32 = 0,
handoff_ns: i96 = 0,
submitted: std.Io.Timestamp = .zero,
network_started: usize = 0,
network_finished: usize = 0,

pub fn deinit(self: *Self) void {
    for (&self.clients) |*client| client.release();
    for (&self.jobs) |*job| job.release();
    Server.close(self.shutdown);
    self.shutdown = -1;
}

// Reserve on accepting start, including the time before dispatch and
// while kill is pending. Only guest exit releases the reservation.
fn writerBusy(self: *const Self) bool {
    for (&self.jobs) |*job| {
        if (job.api.state == .running and job.api.plan == .build) return true;
    }
    return false;
}

fn find(self: *Self, generation: u32) !*Job {
    const job = &self.jobs[generation % 2];
    if (generation == 0 or generation != job.generation or job.api.state != .running)
        return error.StaleGeneration;
    return job;
}

pub fn sequence(self: *Self, generation: u32) !u32 {
    return (try self.find(generation)).window.sequence;
}

fn consumeStream(self: *Self, job: *Job, bulk: *Server.Bulk, event: wire.Event) !void {
    const cmd = bulk.pending;
    const window = &job.window;
    const payload = bulk.receiver.bytes[wire.header..];
    if (!job.streaming or window.state != .granted) return error.NoCredit;
    const count = try event.streamCount(cmd.id, window.sequence);
    if (event.kind == .eof) {
        const code: u8 = @truncate(event.value);
        if (job.draining) |expected| {
            if (code != expected) return error.BadExit;
        }
        return job.complete(code);
    }
    if (count == 0 or count != bulk.frames.count) return error.InvalidLength;
    if (count > 1) {
        std.debug.assert(self.spill_owner == 0);
        self.spill_frames = bulk.frames;
        self.spill_owner = cmd.id;
        self.spill_offset = 0;
        for (1..count) |i| {
            const n = bulk.frames.slots[i].length;
            const dest = self.spill[(i - 1) * wire.batch ..][0..n];
            @memcpy(dest, payload[i * wire.batch ..][0..n]);
        }
    }
    return job.frame(bulk.frames.slots[0], payload);
}

fn consume(self: *Self, bulk: *Server.Bulk) !void {
    const cmd = bulk.pending;
    const event = try wire.Event.decode(bulk.receiver.bytes[0..wire.header]);
    if (event.id != cmd.id) return error.StaleGeneration;
    if (cmd.op == .offer or cmd.op == .cooperative) {
        if (event.kind != .capability or event.value != 1) return error.MissingRing;
        return;
    }
    const job = try self.find(cmd.id);
    const window = &job.window;
    const payload = bulk.receiver.bytes[wire.header..];
    switch (cmd.op) {
        .start,
        .ring,
        .cache,
        .mixed,
        .silent,
        .pause_out,
        .pause_err,
        .delayed,
        .inspect,
        .build,
        .edits,
        .relay,
        => {
            if (event.kind != .started or event.value != 0) return error.BadStart;
            Server.respond(job.start, "204 No Content", "") catch |err| {
                if (err != error.ClientDisconnected) return err;
            };
            Server.close(job.start);
            job.start = -1;
        },
        .grant, .burst, .tail, .stream, .streams => {
            if (event.kind == .parked) {
                const bytes = event.value & 0xffff;
                if (self.readiness != .interruptible or bytes < job.partial_bytes)
                    return error.BadCheckpoint;
                if (!job.streaming and job.api.fixture != null and
                    (job.parked == null or bytes != job.partial_bytes))
                    std.log.info("park id={d} bytes={d}", .{ cmd.id, bytes });
                // Short cache writes often finish during the control scan.
                // Retry once without sleeping, then back off on repeated stalls.
                job.parked_at = if (job.parked == null) null else self.submitted;
                job.parked = cmd;
                job.partial_bytes = bytes;
                return;
            }
            job.parked = null;
            job.partial_bytes = 0;
            if (cmd.op == .stream or cmd.op == .streams)
                return self.consumeStream(job, bulk, event);
            if (event.kind != .published or event.value != window.sequence)
                return error.StalePublication;
            if (cmd.op == .burst) {
                std.debug.assert(self.spill_owner == 0);
                @memcpy(&self.spill, payload[wire.batch..]);
                self.spill_owner = cmd.id;
                self.spill_offset = 0;
                return window.load(payload[0..wire.batch], event.value);
            }
            if (cmd.op == .grant) return window.load(payload[0..wire.batch], event.value);
            if (window.sequence != wire.batches or window.state != .ready) return error.BadTail;
            job.frame(.{ .channel = 1, .length = wire.tail }, payload);
        },
        .kill, .finish => {
            if (event.value > 255) return error.BadExit;
            if (job.streaming and cmd.op == .kill and event.kind == .draining) {
                if (job.draining != null) return error.BadExit;
                job.draining = @intCast(event.value);
                if (job.kill >= 0) {
                    reject(job.kill, "409 Conflict");
                    Server.close(job.kill);
                    job.kill = -1;
                }
                return;
            }
            if (event.kind != .exited) return error.BadExit;
            if (job.streaming and event.value != 137) return error.CancelFailed;
            if (!job.streaming and event.value != 7 and !(cmd.op == .kill and event.value == 137))
                return error.ChildFailed;
            if (job.api.connected and event.value == 7) self.network_finished += 1;
            if (self.spill_owner == cmd.id) self.spill_owner = 0;
            job.parked = null;
            try job.complete(@intCast(event.value));
        },
        else => return error.UnexpectedEvent,
    }
}

fn reject(fd: i32, status: []const u8) void {
    Server.respond(fd, status, "{\"message\":\"request rejected\"}") catch |err| {
        std.log.debug("reply dropped: {s}", .{@errorName(err)});
    };
}

fn create(self: *Self, base: *Server, fd: i32, request: Request) !void {
    if (self.created == wire.scheduled_jobs_max) return reject(fd, "409 Conflict");
    for (&self.jobs) |*job| {
        if (job.api.state != .empty) continue;
        job.api.source = base.source;
        job.api.allow_commands = self.readiness == .interruptible;
        job.api.cache = base.cache;
        job.api.network = base.network;
        job.api.job_id = self.created + 1;
        try job.api.handle(fd, request);
        if (job.api.state == .created) self.created += 1;
        return;
    }
    reject(fd, "409 Conflict");
}

// Docker Engine API v1.52 /containers/{id}/{attach,start,wait,kill}.
// An accepted socket has exactly one owner, even on duplicate requests.
fn route(self: *Self, base: *Server, client: *Client, request: Request) !void {
    const fd = client.fd;
    const path = std.mem.sliceTo(request.path, '?');
    const post = std.mem.eql(u8, request.method, "POST");
    if (self.closing) return reject(fd, "409 Conflict");
    if (post and std.mem.eql(u8, path, "/wick/shutdown")) {
        self.closing = true;
        self.shutdown = fd;
        client.fd = -1;
        return;
    }
    if (std.mem.eql(u8, path, "/_ping")) {
        const head = std.mem.eql(u8, request.method, "HEAD");
        return Server.respond(fd, "200 OK", if (head) "" else "OK");
    }
    if (post and std.mem.eql(u8, path, "/containers/create"))
        return self.create(base, fd, request);
    for (&self.jobs) |*job| {
        const api = &job.api;
        if (api.state == .empty) continue;
        var buf: [80]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&buf, "/containers/{d:0>64}", .{api.job_id.?});
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        const action = path[prefix.len..];
        if (post and std.mem.eql(u8, action, "/start")) {
            if (api.state != .created) return reject(fd, "409 Conflict");
            if (api.plan == .build and self.writerBusy()) return reject(fd, "409 Conflict");
            api.state = .running;
            job.start = fd;
            client.fd = -1;
            return;
        }
        if (post and std.mem.eql(u8, action, "/kill")) {
            if (try Server.killTarget(request) != api.job_id.?) return error.BadRequest;
            if (api.state != .running or job.kill >= 0 or job.draining != null)
                return reject(fd, "409 Conflict");
            job.kill = fd;
            client.fd = -1;
            return;
        }
        if (self.readiness != .@"poll-all" and post and std.mem.eql(u8, action, "/attach")) {
            // Darwin sys/socket.h (macOS 27.2 SDK). Allow one complete
            // framed ring grant before a slow reader applies backpressure.
            const size: c_int = wire.depth * job.window.bytes.len;
            if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDBUF, &size, @sizeOf(c_int)) != 0)
                return error.SocketOptionFailed;
        }
        try api.handle(fd, request);
        if (api.attached == fd or api.waiting == fd) client.fd = -1;
        if (api.state == .exited and api.waiting >= 0) try api.replyWait();
        if (api.state == .empty) job.release();
        return;
    }
    reject(fd, "404 Not Found");
}

fn readClient(self: *Self, base: *Server, client: *Client) void {
    const rest = client.bytes[client.used..];
    const n = c.recv(client.fd, rest.ptr, rest.len, c.MSG_DONTWAIT);
    if (n < 0 and std.c._errno().* == c.EAGAIN) return;
    if (n <= 0) return client.release();
    client.used += @intCast(n);
    const parsed = Request.parse(&client.bytes, client.used) catch {
        reject(client.fd, "400 Bad Request");
        return client.release();
    };
    if (parsed) |request| {
        self.route(base, client, request) catch {
            if (client.fd >= 0) reject(client.fd, "400 Bad Request");
        };
        client.release();
    } else if (client.used == client.bytes.len) {
        reject(client.fd, "413 Payload Too Large");
        client.release();
    }
}

// Inherited streams stand in for the listener in the sandbox. A client
// that has sent no bytes must not hide a later readable connection.
fn listeners(base: *Server, out: []std.c.pollfd) []std.c.pollfd {
    const inputs = base.inputs orelse {
        out[0] = .{ .fd = base.listener, .events = std.c.POLL.IN };
        return out[0..1];
    };
    const remaining = inputs.fds[inputs.next..inputs.count];
    for (remaining, 0..) |fd, i| out[i] = .{ .fd = fd, .events = std.c.POLL.IN };
    return out[0..remaining.len];
}

fn drain(self: *Self, job: *Job) !void {
    for (0..wire.depth) |_| {
        try job.flush();
        if (job.window.state != .ready or self.spill_owner == 0 or
            self.spill_owner != job.generation) return;
        const offset = self.spill_offset;
        self.spill_offset += wire.batch;
        if (job.streaming) {
            const index = 1 + offset / wire.batch;
            job.frame(self.spill_frames.slots[index], self.spill[offset..]);
            if (index + 1 == self.spill_frames.count) self.spill_owner = 0;
        } else {
            _ = try job.window.credit(job.generation);
            try job.window.load(self.spill[offset..][0..wire.batch], job.window.sequence);
            if (self.spill_offset == self.spill.len) self.spill_owner = 0;
        }
    }
    unreachable;
}

// One receive per ready connection, one accept and one grant per job
// per turn. Always observe the shutdown pipe before touching clients.
fn service(self: *Self, io: std.Io, base: *Server, block: bool) !void {
    const Poll = std.c.pollfd;
    const fixed = 1 + clients_max + 2;
    var fds: [fixed + Server.Inputs.inputs_max]Poll = undefined;
    const incoming = listeners(base, fds[fixed..]);
    fds[0] = .{ .fd = base.cancel, .events = std.c.POLL.IN };
    for (&self.clients, 0..) |*client, i| {
        fds[1 + i] = .{ .fd = client.fd, .events = std.c.POLL.IN };
    }
    for (&self.jobs, 0..) |*job, i| {
        const fd = if (job.window.state == .buffered) job.api.attached else -1;
        fds[1 + clients_max + i] = .{ .fd = fd, .events = std.c.POLL.OUT };
    }
    const start = std.Io.Clock.awake.now(io);
    const parked = self.jobs[0].parked != null or self.jobs[1].parked != null;
    const timeout_ms: i32 = if (!block) 0 else if (parked) 1 else 100;
    const ready = std.c.poll(&fds, @intCast(fixed + incoming.len), timeout_ms);
    if (ready < 0) return error.PollFailed;
    if (fds[0].revents != 0) return error.Cancelled;
    const now = std.Io.Clock.awake.now(io);
    self.last_poll = now;
    self.skipped = 0;
    if (!block) {
        self.poll_ns += start.durationTo(now).toNanoseconds();
        self.polls += 1;
    }
    // Leave time to reap both jobs before the smoke probe's 120 s alarm.
    if (self.opened.durationTo(now).toMilliseconds() >= 90_000) self.closing = true;
    for (&self.jobs, 0..) |*job, i| {
        if (job.api.attached < 0 or fds[1 + clients_max + i].revents != 0)
            try self.drain(job);
    }
    self.drain_ns += now.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    if (self.closing) return;
    for (&self.clients, 0..) |*client, i| {
        if (client.fd < 0) continue;
        if (client.opened.durationTo(now).toMilliseconds() >= 3000) {
            client.release();
        } else if (fds[1 + i].revents != 0) self.readClient(base, client);
    }
    for (incoming, 0..) |entry, index| {
        if (entry.revents == 0) continue;
        if (base.inputs) |inputs| {
            const remaining = inputs.fds[inputs.next..inputs.count];
            std.mem.copyBackwards(i32, remaining[1..][0..index], remaining[0..index]);
            remaining[0] = entry.fd;
        }
        const fd = base.acceptReady() catch |err| switch (err) {
            // A peer can disappear between poll, accept and configuring
            // its stream. acceptReady closes the failed descriptor.
            error.WouldBlock, error.SocketOptionFailed => return,
            else => return err,
        };
        for (&self.clients) |*client| {
            if (client.fd >= 0) continue;
            client.fd = fd;
            client.opened = now;
            self.readClient(base, client);
            return;
        }
        reject(fd, "503 Service Unavailable");
        Server.close(fd);
        return;
    }
}

fn choose(self: *Self) !?Command {
    for (&self.jobs) |*job| {
        if (job.api.state != .running or job.generation == 0) continue;
        if (job.draining != null) {
            if (self.closing) {
                Server.close(job.api.attached);
                job.api.attached = -1;
                try self.drain(job);
            }
            continue;
        }
        if (self.closing or job.kill >= 0)
            return .{ .op = .kill, .id = job.generation };
    }
    for (0..2) |n| {
        const i = (self.cursor + n) % 2;
        const job = &self.jobs[i];
        if (job.api.state != .running) continue;
        if (job.generation == 0) {
            const first = self.last == 0;
            self.last += 1;
            if (self.last % 2 != i) self.last += 1;
            job.generation = self.last;
            self.cursor = 1 - i;
            if (job.api.fixture) |fixture| {
                job.streaming = switch (fixture) {
                    .inspect, .build, .edits, .relay => true,
                    else => false,
                };
                return .{ .id = job.generation, .op = switch (fixture) {
                    .inspect => .inspect,
                    .build => .build,
                    .edits => .edits,
                    .relay => .relay,
                    .silent => .silent,
                    .pause_out => .pause_out,
                    .pause_err => .pause_err,
                    .delayed => .delayed,
                } };
            }
            if (job.api.plan == .build) {
                if (job.api.connected) self.network_started += 1;
                return .{ .op = if (job.api.connected) .mixed else .cache, .id = job.generation };
            }
            return .{ .op = if (first) .ring else .start, .id = job.generation };
        }
        if (job.parked) |cmd| {
            if (job.parked_at) |at| {
                if (at.durationTo(self.last_poll).toMilliseconds() < 1) continue;
            }
            self.cursor = 1 - i;
            return cmd;
        }
        if (job.window.state != .ready) continue;
        self.cursor = 1 - i;
        if (job.streaming) {
            job.window.state = .granted;
            const wide = self.jobs[1 - i].api.state != .running and self.spill_owner == 0;
            return .{ .op = if (wide) .streams else .stream, .id = job.generation };
        }
        const seq = job.window.sequence;
        if (seq < wire.batches) {
            var cmd = try job.window.credit(job.generation);
            const wide = self.readiness == .bounded or self.readiness == .interruptible;
            if (wide and seq <= wire.batches - wire.depth and
                self.jobs[1 - i].api.state != .running and self.spill_owner == 0)
                cmd.op = .burst;
            return cmd;
        }
        return .{ .op = if (seq == wire.batches) .tail else .finish, .id = job.generation };
    }
    if (self.closing) {
        for (&self.jobs) |*job| {
            if (job.api.state == .running) return null;
        }
        if (self.shutdown >= 0) {
            Server.respond(self.shutdown, "204 No Content", "") catch |err| {
                if (err != error.ClientDisconnected) return err;
            };
        }
        Server.close(self.shutdown);
        self.shutdown = -1;
        return .{ .op = .done, .id = 0 };
    }
    return null;
}

// Only skip readiness scans for flowing streams. A stalled or detached
// peer needs prompt cancellation even while the other producer makes progress.
fn fastDrain(self: *Self, io: std.Io, id: u32) !bool {
    if (self.readiness == .@"poll-all" or self.skipped >= 3) return false;
    const job = try self.find(id);
    if (job.api.attached < 0) return false;
    const peer = &self.jobs[1 - id % 2];
    if (peer.api.state == .running) {
        if (peer.api.attached < 0 or peer.parked != null or peer.window.state != .ready)
            return false;
    }
    const now = std.Io.Clock.awake.now(io);
    if (self.last_poll.durationTo(now).toNanoseconds() >= 150_000) return false;
    try self.drain(job);
    self.drain_ns += now.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    if (job.window.state != .ready or job.api.attached < 0) return false;
    self.skipped += 1;
    return true;
}

fn report(self: *const Self, io: std.Io, bulk: *const Server.Bulk) void {
    const cpu = bulk.cpu.durationTo(std.Io.Clock.cpu_process.now(io));
    const fmt = "schedule polls={d} poll_ns={d} drain_ns={d} handoff_ns={d} " ++
        "snapshot_ns={d} cpu_ns={d}";
    std.log.info(fmt, .{
        self.polls,      self.poll_ns,     self.drain_ns,
        self.handoff_ns, bulk.snapshot_ns, cpu.toNanoseconds(),
    });
}

pub fn step(self: *Self, io: std.Io, base: *Server, bulk: *Server.Bulk, out: []u8) !usize {
    if (bulk.receiver.used == 0) {
        if (base.inputs == null) try Server.nonblocking(base.listener);
        self.opened = std.Io.Clock.awake.now(io);
        bulk.cpu = std.Io.Clock.cpu_process.now(io);
        bulk.pending = .{
            .op = if (self.readiness == .interruptible) .cooperative else .offer,
            .id = Server.ring.layout_id,
        };
        return bulk.pending.encode(out);
    }
    try self.consume(bulk);
    const small = bulk.pending.op == .grant or
        (bulk.pending.op == .stream and bulk.frames.count == 1);
    if (small and try self.fastDrain(io, bulk.pending.id)) {
        if (try self.choose()) |command| {
            bulk.pending = command;
            return command.encode(out);
        }
    }
    for (0..4096) |turn| {
        try self.service(io, base, turn != 0);
        if (try self.choose()) |command| {
            if (command.op == .done) self.report(io, bulk);
            bulk.pending = command;
            return command.encode(out);
        }
    }
    return error.SchedulerBudget;
}

test "reverse starts map to distinct slots and recycled slots reject old publications" {
    var scheduler = Self{};
    defer scheduler.deinit();
    scheduler.jobs[1].api.state = .running;
    const second = (try scheduler.choose()).?;
    try std.testing.expect(second.op == .ring and second.id % 2 == 1);
    scheduler.jobs[0].api.state = .running;
    const first = (try scheduler.choose()).?;
    try std.testing.expect(first.op == .start and first.id > second.id and first.id % 2 == 0);
    scheduler.jobs[1].release();
    scheduler.jobs[1].api.state = .running;
    const replacement = (try scheduler.choose()).?;
    try std.testing.expect(replacement.op == .start and replacement.id > first.id);
    try std.testing.expectError(error.StaleGeneration, scheduler.sequence(second.id));
    try std.testing.expectEqual(0, try scheduler.sequence(replacement.id));
    const a = (try scheduler.choose()).?;
    const b = (try scheduler.choose()).?;
    try std.testing.expect(a.id == first.id and b.id == replacement.id);
}

test "shutdown retires both blocked generations before done" {
    var scheduler = Self{ .closing = true };
    defer scheduler.deinit();
    var bulk = Server.Bulk{ .port = .ring };
    for (&scheduler.jobs, 0..) |*job, i| {
        job.api.state = .running;
        job.generation = @intCast(2 + i);
        job.window.state = .buffered;
    }
    for (0..2) |i| {
        bulk.pending = (try scheduler.choose()).?;
        try std.testing.expect(bulk.pending.op == .kill and bulk.pending.id == 2 + i);
        const exit = wire.Event{ .kind = .exited, .id = bulk.pending.id, .value = 137 };
        exit.encode(bulk.receiver.bytes[0..wire.header]);
        try scheduler.consume(&bulk);
    }
    try std.testing.expect((try scheduler.choose()).?.op == .done);
}

test "partial clients have a deadline and newly accepted streams are nonblocking" {
    var pair: [2]i32 = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) == 0);
    defer Server.close(pair[1]);
    var inputs = Server.Inputs{ .count = 1 };
    inputs.fds[0] = pair[0];
    defer inputs.deinit();
    const io = std.testing.io;
    var scheduler = Self{ .opened = std.Io.Clock.awake.now(io) };
    defer scheduler.deinit();
    var base = Server{ .listener = -1, .inputs = &inputs };
    try Server.send(pair[1], "POST /");
    try scheduler.service(io, &base, false);
    const client = &scheduler.clients[0];
    try std.testing.expect(client.fd == pair[0] and client.used == 6);
    const flags = c.fcntl(client.fd, c.F_GETFL);
    try std.testing.expect(flags >= 0 and flags & c.O_NONBLOCK != 0);
    client.opened = .zero;
    try scheduler.service(io, &base, false);
    try std.testing.expect(client.fd == -1);
}

test "writer reservation survives pending cancellation and releases on reap" {
    var scheduler = Self{};
    defer scheduler.deinit();
    var bulk = Server.Bulk{ .port = .ring };
    const writer = &scheduler.jobs[0];
    writer.api.plan = .build;
    writer.api.state = .running;
    try std.testing.expect(scheduler.writerBusy());
    const start = (try scheduler.choose()).?;
    try std.testing.expectEqual(.cache, start.op);
    var pair: [2]i32 = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) == 0);
    defer Server.close(pair[1]);
    writer.kill = pair[0];
    bulk.pending = (try scheduler.choose()).?;
    try std.testing.expectEqual(.kill, bulk.pending.op);
    try std.testing.expect(scheduler.writerBusy());
    const exit = wire.Event{ .kind = .exited, .id = start.id, .value = 137 };
    exit.encode(bulk.receiver.bytes[0..wire.header]);
    try scheduler.consume(&bulk);
    try std.testing.expect(!scheduler.writerBusy());

    const retry = &scheduler.jobs[1];
    retry.api.state = .running;
    retry.api.plan = .build;
    retry.api.connected = true;
    const next = (try scheduler.choose()).?;
    try std.testing.expectEqual(.mixed, next.op);
    try std.testing.expect(next.id > start.id);
    try std.testing.expectEqual(1, scheduler.network_started);
    try std.testing.expectEqual(0, scheduler.network_finished);
}

test "a queued burst belongs only to the live generation" {
    var scheduler = Self{};
    defer scheduler.deinit();
    var bulk = Server.Bulk{ .port = .ring };
    const producer = &scheduler.jobs[0];
    producer.api.state = .running;
    producer.generation = 2;
    scheduler.last = 2;
    bulk.pending = (try scheduler.choose()).?;
    try std.testing.expectEqual(.burst, bulk.pending.op);
    const event = wire.Event{ .id = 2, .kind = .published, .value = 0 };
    event.encode(bulk.receiver.bytes[0..wire.header]);
    @memset(bulk.receiver.bytes[wire.header..], 42);
    try scheduler.consume(&bulk);
    try std.testing.expectEqual(2, scheduler.spill_owner);
    const peer = &scheduler.jobs[1];
    peer.api.state = .running;
    try std.testing.expectEqual(.start, (try scheduler.choose()).?.op);
    try std.testing.expectEqual(.grant, (try scheduler.choose()).?.op);
    bulk.pending = .{ .op = .kill, .id = 2 };
    const exit = wire.Event{ .id = 2, .kind = .exited, .value = 137 };
    exit.encode(bulk.receiver.bytes[0..wire.header]);
    try scheduler.consume(&bulk);
    try std.testing.expectEqual(0, scheduler.spill_owner);
    producer.release();
    producer.api.state = .running;
    const next = (try scheduler.choose()).?;
    try std.testing.expect(next.id > 2);
    try std.testing.expectEqual(0, try scheduler.sequence(next.id));
}

test "wide grant drains exactly to the short tail boundary" {
    var scheduler = Self{};
    defer scheduler.deinit();
    var bulk = Server.Bulk{ .port = .ring };
    const job = &scheduler.jobs[1];
    job.api.state = .running;
    job.generation = 1;
    job.window.sequence = wire.batches - wire.depth;
    bulk.pending = (try scheduler.choose()).?;
    try std.testing.expectEqual(.burst, bulk.pending.op);
    const event = wire.Event{ .id = 1, .kind = .published, .value = job.window.sequence };
    event.encode(bulk.receiver.bytes[0..wire.header]);
    @memset(bulk.receiver.bytes[wire.header..], 0);
    try scheduler.consume(&bulk);
    try scheduler.drain(job);
    try std.testing.expectEqual(0, scheduler.spill_owner);
    try std.testing.expectEqual(wire.batches, job.window.sequence);
    try std.testing.expectEqual(.tail, (try scheduler.choose()).?.op);
}

test "shortcuts never bypass control for stalled or detached peers" {
    var scheduler = Self{};
    defer scheduler.deinit();
    const io = std.testing.io;
    const job = &scheduler.jobs[0];
    const peer = &scheduler.jobs[1];
    var pair: [2]i32 = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) == 0);
    job.api.attached = pair[0];
    peer.api.attached = pair[1];
    job.api.state = .running;
    job.generation = 2;
    peer.api.state = .running;
    peer.generation = 3;
    peer.window.state = .buffered;
    scheduler.last_poll = std.Io.Clock.awake.now(io);
    try std.testing.expect(!try scheduler.fastDrain(io, 2));
    peer.window.state = .ready;
    Server.close(peer.api.attached);
    peer.api.attached = -1;
    try std.testing.expect(!try scheduler.fastDrain(io, 2));
    peer.api.state = .exited;
    scheduler.skipped = 3;
    try std.testing.expect(!try scheduler.fastDrain(io, 2));
    scheduler.skipped = 0;
    scheduler.last_poll = .zero;
    try std.testing.expect(!try scheduler.fastDrain(io, 2));
}

test "a parked burst resumes at its original width or yields to shutdown" {
    var scheduler = Self{};
    defer scheduler.deinit();
    const job = &scheduler.jobs[0];
    job.api.state = .running;
    job.generation = 6;
    scheduler.last = 6;
    var bulk = Server.Bulk{ .port = .ring, .pending = (try scheduler.choose()).? };
    try std.testing.expectEqual(.burst, bulk.pending.op);
    var park = wire.Event{ .kind = .parked, .id = 6, .value = wire.batch + 137 };
    park.encode(bulk.receiver.bytes[0..wire.header]);
    try scheduler.consume(&bulk);
    try std.testing.expectEqual(.burst, (try scheduler.choose()).?.op);
    try scheduler.consume(&bulk);
    try std.testing.expect(try scheduler.choose() == null);
    try std.testing.expectEqual(0, job.window.sequence);
    try std.testing.expectEqual(0, scheduler.spill_owner);

    const peer = &scheduler.jobs[1];
    peer.api.state = .running;
    try std.testing.expectEqual(.start, (try scheduler.choose()).?.op);
    scheduler.last_poll = std.Io.Clock.awake.now(std.testing.io);
    const retry = (try scheduler.choose()).?;
    try std.testing.expect(retry.id == 6 and retry.op == .burst);
    park.value -= 1;
    park.encode(bulk.receiver.bytes[0..wire.header]);
    try std.testing.expectError(error.BadCheckpoint, scheduler.consume(&bulk));
    scheduler.closing = true;
    const kill = (try scheduler.choose()).?;
    try std.testing.expect(kill.op == .kill and kill.id == 6);
}

test "EOF retires an automatic stream before the next peer grant" {
    var scheduler = Self{ .opened = std.Io.Clock.awake.now(std.testing.io) };
    defer scheduler.deinit();
    var inputs = Server.Inputs{};
    var base = Server{ .listener = -1, .inputs = &inputs };
    var bulk = Server.Bulk{ .port = .ring, .scheduler = &scheduler };
    for (&scheduler.jobs, 0..) |*job, i| {
        job.api.state = .running;
        job.api.automatic = true;
        job.streaming = true;
        job.generation = @intCast(2 + i);
    }
    bulk.pending = (try scheduler.choose()).?;
    try std.testing.expectEqual(.stream, bulk.pending.op);
    const exit = wire.Event{ .kind = .eof, .id = 2, .value = 0 };
    exit.encode(bulk.receiver.bytes[0..wire.header]);
    bulk.receiver.used = wire.header;
    var response: [32]u8 = undefined;
    const n = try scheduler.step(std.testing.io, &base, &bulk, &response);
    const next = try Command.decode(response[0..n]);
    try std.testing.expect(next.id == 3 and next.op == .streams);
    try std.testing.expectError(error.StaleGeneration, scheduler.sequence(2));
}

test "a short stderr frame and its buffered successor drain before EOF credit" {
    var scheduler = Self{};
    defer scheduler.deinit();
    var bulk = Server.Bulk{ .port = .ring };
    const job = &scheduler.jobs[0];
    job.api.state = .running;
    job.streaming = true;
    job.generation = 2;
    bulk.pending = (try scheduler.choose()).?;
    const event = wire.Event{ .kind = .frames, .id = 2, .value = 2 };
    event.encode(bulk.receiver.bytes[0..wire.header]);
    bulk.frames.count = 2;
    bulk.frames.slots[0] = .{ .channel = 2, .length = 1 };
    bulk.frames.slots[1] = .{ .channel = 1, .length = 3 };
    bulk.receiver.bytes[wire.header] = 42;
    bulk.receiver.bytes[wire.header + wire.batch ..][0..3].* = .{ 1, 0, 2 };
    try scheduler.consume(&bulk);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 1, 42 }, job.window.bytes[0..9]);
    try std.testing.expect(try scheduler.choose() == null);
    bulk.frames = .{};
    @memset(&bulk.receiver.bytes, 0);
    try scheduler.drain(job);
    try std.testing.expectEqual(2, job.window.sequence);
    try std.testing.expectEqual(0, scheduler.spill_owner);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 2 }, job.window.bytes[8..11]);
    try std.testing.expectEqual(.streams, (try scheduler.choose()).?.op);
}

test "a kill that lost to natural exit preserves buffered bytes until EOF" {
    var scheduler = Self{};
    defer scheduler.deinit();
    var bulk = Server.Bulk{ .port = .ring };
    const job = &scheduler.jobs[0];
    job.api.state = .running;
    job.streaming = true;
    job.generation = 2;
    var kill: [2]i32 = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &kill) == 0);
    defer Server.close(kill[1]);
    job.kill = kill[0];
    job.frame(.{ .channel = 2, .length = 3 }, "end");
    bulk.pending = (try scheduler.choose()).?;
    try std.testing.expectEqual(.kill, bulk.pending.op);
    const late = wire.Event{ .kind = .draining, .id = 2, .value = 7 };
    late.encode(bulk.receiver.bytes[0..wire.header]);
    try scheduler.consume(&bulk);
    var response: [128]u8 = undefined;
    const n = c.recv(kill[1], &response, response.len, 0);
    try std.testing.expect(n >= 12);
    try std.testing.expectEqualStrings("HTTP/1.1 409", response[0..12]);
    try std.testing.expect(job.api.state == .running and job.kill == -1);
    try std.testing.expect(try scheduler.choose() == null);
    try std.testing.expectEqualStrings("end", job.window.bytes[8..job.window.limit]);
    try scheduler.drain(job);
    bulk.pending = (try scheduler.choose()).?;
    var exit = wire.Event{ .kind = .eof, .id = 2, .value = (1 << 16) | 9 };
    exit.encode(bulk.receiver.bytes[0..wire.header]);
    try std.testing.expectError(error.BadExit, scheduler.consume(&bulk));
    exit.value = (1 << 16) | 7;
    exit.encode(bulk.receiver.bytes[0..wire.header]);
    try scheduler.consume(&bulk);
    try std.testing.expect(job.api.state == .exited and job.api.exit_code == 7);
}
