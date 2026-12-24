// Wick v3 replay worker. One outstanding grant globally and at most one
// undrained window per job. No guest pointers or client I/O on the vCPU.
const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig");
const wire = @import("../transport/binary.zig");
const Self = @This();

port: wire.Port,
policy: Policy = .baseline,
scheduler: ?*Server.Scheduler = null,
retained: bool = false,
peer_send_bytes: c_int = 0,
kill_fd: i32 = -1,
steady_start: std.Io.Timestamp = .zero,
steady_ns: i96 = 0,
snapshot_ns: i96 = 0,
offer_ns: i96 = 0,
published: std.Io.Timestamp = .zero,
dispatched: std.Io.Timestamp = .zero,

receiver: wire.Receiver = .{},
frames: Server.ring.Frames = .{},
clients: [2]?Server = .{ null, null },
pending: wire.Command = .{ .op = .done, .id = 0 },
round: u32 = 0,
windows: [2]Window = .{ .{}, .{} },
shutdown: std.Io.Timestamp = .zero,
started: std.Io.Timestamp = .zero,
cpu: std.Io.Timestamp = .zero,
cancellation: ?struct { target: u32, arrived: std.Io.Timestamp } = null,
cancel_ns: i96 = 0,
cancellations: [2]i96 = @splat(0),
first_ns: i96 = 0,

pub const Policy = enum {
    baseline,
    ring16,
    priority,
    large_reads,
    adaptive,
    interrupt,
    blocked,
    polling,
    live,
    silent,
    clients,
    scheduled,

    pub fn paused(self: Policy) bool {
        return self == .silent or self == .clients;
    }
};

pub fn deinit(self: *Self) void {
    if (self.scheduler) |scheduler| scheduler.deinit();
    Server.close(self.kill_fd);
    self.kill_fd = -1;
    for (&self.clients) |*client| {
        if (client.*) |*server| server.deinit();
        client.* = null;
    }
}

fn lookup(self: *Self, id: u32) !*Server {
    const slot = &self.clients[id % 2];
    if (slot.* == null or slot.*.?.job_id != id) return error.StaleGeneration;
    return &slot.*.?;
}

fn start(self: *Self, base: *Server, id: u32) !wire.Command {
    const slot = &self.clients[id % 2];
    if (slot.* != null) return error.SlotOccupied;
    self.windows[id % 2] = .{};
    const mixed = base.network and (id == 2 or id == 3);
    slot.* = .{
        .cache = mixed,
        .network = mixed,
        .job_id = id,
        .listener = base.listener,
        .inputs = base.inputs,
        .cancel = base.cancel,
        .replay = self.policy != .clients,
        .source = base.source,
    };
    const server = &slot.*.?;
    try server.beginJob();
    if (server.connected != mixed) return error.UnexpectedNetwork;
    if (server.replay) try verifyUpgrade(server);
    if (self.policy.paused() and id == 1) return .{ .op = .silent, .id = id };
    if (self.policy.paused() and id == 4) return .{ .op = .paused, .id = id };
    if (self.policy == .blocked and (id == 1 or id == 4)) return .{ .op = .paused, .id = id };
    if (id == 1) return .{ .op = switch (self.port) {
        .shared => .shared,
        .separate => .separate,
        .ring => .ring,
        .coalesced => .coalesced,
    }, .id = id };
    return .{ .op = if (mixed) .mixed else .start, .id = id };
}

fn finish(self: *Self, id: u32, code: u8) !void {
    const server = try self.lookup(id);
    try server.finish(code);
    if (server.replay) {
        Server.close(server.peers[1]);
        server.peers[1] = -1;
        const expected = if (code == 7) "{\"StatusCode\":7}\n" else "{\"StatusCode\":137}\n";
        try server.verifyRemaining(expected);
    }
    server.deinit();
    self.clients[id % 2] = null;
}

// Docker Engine v1.52 attach multiplexing. Keep unsent tails until the
// reader progresses or its generation is cancelled. Only one grant per slot.
pub const Window = struct {
    const stride = 8 + wire.record;
    bytes: [4 * stride]u8 = undefined,
    limit: usize = 4 * stride,
    state: enum { ready, granted, buffered } = .ready,
    sent: usize = 0,
    consumed: usize = 0,
    sequence: u32 = 0,

    pub fn credit(self: *Window, id: u32) !wire.Command {
        if (self.state != .ready or self.sequence >= wire.batches) return error.NoCredit;
        self.state = .granted;
        return .{ .op = .grant, .id = id };
    }

    pub fn load(self: *Window, payload: []const u8, sequence: u32) !void {
        if (sequence != self.sequence or self.state != .granted or payload.len != wire.batch)
            return error.BadSequence;
        self.state = .buffered;
        for (0..4) |i| {
            const frame = self.bytes[i * stride ..][0..stride];
            frame[0..4].* = .{ @intCast(1 + i % 2), 0, 0, 0 };
            std.mem.writeInt(u32, frame[4..8], wire.record, .big);
            @memcpy(frame[8..], payload[i * wire.record ..][0..wire.record]);
        }
    }

    pub fn flush(self: *Window, fd: i32) !void {
        std.debug.assert(self.state == .buffered);
        while (self.sent < self.limit) {
            const rest = self.bytes[self.sent..self.limit];
            const n = c.send(fd, rest.ptr, rest.len, c.MSG_DONTWAIT);
            if (n < 0 and std.c._errno().* == c.EAGAIN) return;
            if (n <= 0) return error.ClientDisconnected;
            self.sent += @intCast(n);
        }
    }

    fn stall(self: *Window, server: *Server) !void {
        // macOS 27.2 SDK sys/socket.h. Exercise an actual short nonblocking
        // send and a saturated socket in each slot, including shutdown.
        const size: c_int = 4096;
        if (c.setsockopt(server.attached, c.SOL_SOCKET, c.SO_SNDBUF, &size, @sizeOf(c_int)) != 0)
            return error.SocketOptionFailed;
        try self.flush(server.attached);
        if ((server.replay and self.sent == 0) or self.sent == self.bytes.len)
            return error.MissingBackpressure;
    }

    fn drain(self: *Window, server: *Server, io: std.Io, owner: *Self) !void {
        if (!server.replay) {
            for (0..self.bytes.len + 1) |_| {
                try self.flush(server.attached);
                if (self.sent == self.bytes.len) break;
                try server.waitWritable();
            } else return error.ShortDelivery;
            if (owner.first_ns == 0) {
                const now = std.Io.Clock.awake.now(io);
                owner.first_ns = owner.started.durationTo(now).toNanoseconds();
            }
            self.sequence += 1;
            self.state = .ready;
            self.sent = 0;
            return;
        }
        var received: [4 * stride]u8 = undefined;
        while (self.consumed < received.len) {
            try self.flush(server.attached);
            if (self.sent == self.consumed) return error.ShortDelivery;
            while (self.consumed < self.sent) {
                // Deliberately split reads across record boundaries.
                const limit: usize = if (owner.policy == .large_reads) received.len else 3071;
                const size = @min(limit, self.sent - self.consumed);
                const rest = received[self.consumed..];
                const n = c.recv(server.peers[1], rest.ptr, size, c.MSG_DONTWAIT);
                if (n <= 0) return error.ShortDelivery;
                if (owner.first_ns == 0) {
                    const now = std.Io.Clock.awake.now(io);
                    owner.first_ns = owner.started.durationTo(now).toNanoseconds();
                }
                self.consumed += @intCast(n);
            }
        }
        var expected: [wire.record]u8 = undefined;
        for (0..4) |i| {
            const frame = received[i * stride ..][0..stride];
            wire.fill(&expected, self.sequence * 4 + @as(u32, @intCast(i)));
            if (frame[0] != 1 + i % 2 or std.mem.readInt(u32, frame[4..8], .big) != wire.record or
                !std.mem.eql(u8, frame[8..], &expected)) return error.CorruptStream;
        }
        self.sequence += 1;
        self.state = .ready;
        self.sent = 0;
        self.consumed = 0;
    }
};

pub fn step(self: *Self, io: std.Io, base: *Server, out: []u8) !usize {
    if (self.scheduler) |scheduler| return scheduler.step(io, base, self, out);
    if (self.receiver.used == 0) {
        self.started = std.Io.Clock.awake.now(io);
        self.cpu = std.Io.Clock.cpu_process.now(io);
        self.pending = if (self.port == .ring)
            .{ .op = .offer, .id = Server.ring.layout_id }
        else
            try self.start(base, 1);
    } else {
        const event = try wire.Event.decode(self.receiver.bytes[0..wire.header]);
        if (event.id != self.pending.id) return error.StaleGeneration;
        if (self.pending.op == .kill and event.kind != .exited) return error.CancelFailed;
        if (self.pending.op == .offer) {
            self.offer_ns = self.started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            self.port = try selectPort(event);
            if (self.port != .ring and self.policy == .clients) return error.MissingRing;
            if (self.port != .ring) self.policy = .baseline;
            std.log.info("Wick negotiated {s}", .{@tagName(self.port)});
            self.pending = try self.start(base, 1);
            return self.pending.encode(out);
        }
        if (self.pending.op == .probe) {
            try self.interruptGrant(event);
            return self.pending.encode(out);
        }
        const wide = self.pending.op == .burst or self.pending.op == .live or
            self.pending.op == .resume_grant;
        if (wide and self.port != .ring and event.kind != .burst) return error.BadEvent;
        const count: usize = if (wide) wire.depth else 1;
        for (0..count) |i| {
            if (i != 0 and self.pending.op != .grant) return error.ExcessBytes;
            var item = event;
            if (wide or event.kind == .published) {
                if (self.port != .ring and !wide) return error.InvalidPort;
                if (event.value >= wire.batches and self.pending.op != .tail)
                    return error.BadSequence;
                item.value += @as(u32, @intCast(i));
                item.kind = .data;
            }
            const payload = self.receiver.bytes[wire.header + i * wire.batch ..][0..wire.batch];
            self.pending = try self.advance(io, base, item, payload);
        }
        if (self.pending.op == .grant and (self.port == .coalesced or self.port == .ring)) {
            const fast: u32 = if (self.round == 0) 2 else 3;
            if (self.wideCredit(fast)) {
                self.pending.op = switch (self.policy) {
                    .polling, .live, .silent, .clients => .live,
                    else => .burst,
                };
            }
            if (self.policy.paused() and self.round < 2 and self.pending.id != fast)
                self.pending.op = .live;
            if (self.policy == .interrupt and self.armArrival(base.network))
                self.pending.op = .probe;
            if (self.policy == .blocked and self.round < 2 and self.pending.id != fast)
                self.pending.op = .probe;
        }
    }
    return self.pending.encode(out);
}

fn interruptGrant(self: *Self, event: wire.Event) !void {
    const request = self.cancellation orelse return error.MissedArrival;
    if (event.kind != .progress or event.value != try wire.checkpoint(self.pending.id))
        return error.BadCheckpoint;
    if (self.policy == .interrupt and self.round == 1) try self.disconnect(request.target);
    std.log.info("bulk interrupt id={d} offset={d} target={d}", .{
        event.id, event.value, request.target,
    });
    self.pending = .{ .op = .kill, .id = request.target };
}

fn wideCredit(self: *const Self, fast: u32) bool {
    if (self.round >= 2 or self.pending.id != fast) return false;
    const peer = 1 - fast % 2;
    return switch (self.policy) {
        .ring16 => false,
        .adaptive => self.clients[peer] == null or self.windows[peer].state != .buffered,
        else => true,
    };
}

fn deferDrain(self: *const Self, window: *const Window, mixed: bool) bool {
    if (self.policy != .priority and self.policy != .adaptive) return false;
    return self.cancellation != null and
        window.sequence + 1 == cancelAt(mixed);
}

fn advance(
    self: *Self,
    io: std.Io,
    base: *Server,
    event: wire.Event,
    payload: []const u8,
) !wire.Command {
    const slow: u32 = if (self.round == 0) 1 else 4;
    const fast: u32 = if (self.round == 0) 2 else 3;
    const server = try self.lookup(event.id);
    const window = &self.windows[event.id % 2];
    switch (self.pending.op) {
        .cache => return error.BadStart,
        .shared, .separate, .coalesced, .ring, .start, .mixed, .paused, .silent => {
            if (event.kind != .started or event.value != 0) return error.BadStart;
            if (event.id % 2 == 1) return self.start(base, event.id + 1);
            const first: u32 = if (self.round == 2)
                5
            else if (self.policy.paused()) fast else slow;
            return self.windows[first % 2].credit(first);
        },
        .grant, .burst, .live, .resume_grant => {
            if (event.kind != .data) return error.BadEvent;
            try window.load(payload, event.value);
            if (self.round == 2) {
                try window.stall(server);
                if (event.id == 5) return self.windows[0].credit(6);
                self.shutdown = std.Io.Clock.awake.now(io);
                return .{ .op = .stop, .id = 6 };
            }
            if (self.policy.paused() and event.id == fast and window.sequence == wire.depth - 1) {
                // Leave the final batch in the peer's window across the
                // producer cancellation, without granting it another slot.
                var size: c.socklen_t = @sizeOf(c_int);
                if (c.getsockopt(
                    server.attached,
                    c.SOL_SOCKET,
                    c.SO_SNDBUF,
                    &self.peer_send_bytes,
                    &size,
                ) != 0 or size != @sizeOf(c_int))
                    return error.SocketOptionFailed;
                try window.stall(server);
                return self.windows[slow % 2].credit(slow);
            }
            if (event.id == slow) {
                try window.stall(server);
            } else {
                // Keep the final framed batch in its existing host window until
                // cancellation completes. No further credit can reuse it.
                const deferred = self.deferDrain(window, base.network);
                if (!deferred) try window.drain(server, io, self);
                if (self.policy != .interrupt and self.policy != .blocked and
                    self.policy != .live and !self.policy.paused() and
                    (deferred or window.sequence == cancelAt(base.network)))
                {
                    if (self.round == 1) try self.disconnect(slow);
                    const request = self.cancellation orelse return error.MissedArrival;
                    if (request.target != slow) return error.StaleGeneration;
                    return .{ .op = .kill, .id = request.target };
                }
                if (window.sequence == wire.batches) {
                    if (self.policy.paused()) {
                        const end = std.Io.Clock.awake.now(io);
                        self.steady_ns += self.steady_start.durationTo(end).toNanoseconds();
                    }
                    const op: @FieldType(wire.Command, "op") = if (self.port == .ring)
                        .tail
                    else
                        .finish;
                    return .{ .op = op, .id = fast };
                }
            }
            return self.windows[fast % 2].credit(fast);
        },
        .tail => {
            if (event.kind != .data or event.value != wire.batches) return error.BadTail;
            try deliverTail(server, payload[0..wire.tail]);
            return .{ .op = .finish, .id = fast };
        },
        .kill => return self.completeKill(io, event, slow, fast),
        .finish => {
            if (event.kind != .exited or event.value != 7) return error.ChildFailed;
            try self.finish(fast, 7);
            self.round += 1;
            return self.start(base, if (self.round == 1) 3 else 5);
        },
        .stop => {
            if (event.kind != .drained or event.value != 2) return error.BadShutdown;
            try self.finish(5, 137);
            try self.finish(6, 137);
            const elapsed = self.shutdown.durationTo(std.Io.Clock.awake.now(io));
            std.log.info("bulk shutdown_ns={d}", .{elapsed.toNanoseconds()});
            const ns = self.started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            const cpu_ns = self.cpu.durationTo(std.Io.Clock.cpu_process.now(io)).toNanoseconds();
            std.log.info("bulk cancellations_ns={d},{d}", .{
                self.cancellations[0], self.cancellations[1],
            });
            std.log.info("bulk offer_ns={d} snapshot_ns={d}", .{ self.offer_ns, self.snapshot_ns });
            if (self.policy.paused()) {
                const bytes = 2 * (wire.batches - wire.depth) * wire.batch;
                std.log.info("bulk steady_bytes={d} steady_ns={d}", .{ bytes, self.steady_ns });
            }
            const delivered = 2 * wire.batches * wire.batch;
            std.log.info("bulk port={s} bytes={d} ns={d} cpu_ns={d} first_ns={d} cancel_ns={d}", .{
                @tagName(self.port), delivered, ns, cpu_ns, self.first_ns, self.cancel_ns,
            });
            return .{ .op = .done, .id = 0 };
        },
        .stream, .streams, .inspect, .build, .edits, .relay => return error.UnexpectedEvent,
        .probe, .offer, .done, .cooperative => return error.UnexpectedEvent,
        .pause_out, .pause_err, .delayed => return error.UnexpectedEvent,
    }
}

fn disconnect(self: *Self, id: u32) !void {
    const server = try self.lookup(id);
    Server.close(server.peers[1]);
    server.peers[1] = -1;
    self.windows[id % 2].flush(server.attached) catch |err| {
        if (err == error.ClientDisconnected) return;
        return err;
    };
    return error.MissedDisconnect;
}

test "credit returns only after a partially written batch drains" {
    var bulk = Self{ .port = .shared };
    defer bulk.deinit();
    var base = Server{ .listener = -1, .source = "/fixture", .replay = true };
    _ = try bulk.start(&base, 1);
    const server = try bulk.lookup(1);
    const window = &bulk.windows[1];
    var payload: [wire.batch]u8 = undefined;
    for (0..4) |i| wire.fill(payload[i * wire.record ..][0..wire.record], @intCast(i));
    try std.testing.expectError(error.BadSequence, window.load(&payload, 0));
    _ = try window.credit(1);
    try std.testing.expectError(error.NoCredit, window.credit(1));
    try std.testing.expectError(error.BadSequence, window.load(&payload, 1));
    try window.load(&payload, 0);
    try window.stall(server);
    try std.testing.expectError(error.NoCredit, window.credit(1));
    bulk.started = std.Io.Clock.awake.now(std.testing.io);
    try window.drain(server, std.testing.io, &bulk);
    _ = try window.credit(1);
    try std.testing.expectError(error.BadSequence, window.load(&payload, 0));
    try std.testing.expectError(error.StaleGeneration, bulk.lookup(3));
}

test "a retired generation cannot advance the active replay" {
    var bulk = Self{ .port = .shared };
    defer bulk.deinit();
    var base = Server{ .listener = -1, .source = "/fixture", .replay = true };
    var output: [32]u8 = undefined;
    _ = try bulk.step(std.testing.io, &base, &output);
    const event = wire.Event{ .kind = .started, .id = 3, .value = 0 };
    var bytes: [wire.header]u8 = undefined;
    event.encode(&bytes);
    try std.testing.expect(try bulk.receiver.append(&bytes));
    try std.testing.expectError(error.StaleGeneration, bulk.step(std.testing.io, &base, &output));
    try std.testing.expectEqual(1, bulk.pending.id);
}

pub fn ringGrant(self: *Self) !?@import("../transport/ring.zig").Grant {
    switch (self.pending.op) {
        .grant, .burst, .tail, .probe, .resume_grant, .live, .stream, .streams => {},
        else => return null,
    }
    const seq = if (self.scheduler) |scheduler|
        try scheduler.sequence(self.pending.id)
    else
        self.windows[self.pending.id % 2].sequence;
    return try @import("../transport/ring.zig").Grant.init(self.pending, seq);
}

fn deliverTail(server: *Server, bytes: []const u8) !void {
    var packet: [8 + wire.tail]u8 = @splat(0);
    packet[0] = 1;
    std.mem.writeInt(u32, packet[4..8], wire.tail, .big);
    @memcpy(packet[8..], bytes);
    if (!server.replay) try server.waitWritable();
    try Server.send(server.attached, &packet);
    if (!server.replay) return;
    var received: [packet.len]u8 = undefined;
    var used: usize = 0;
    while (used < received.len) {
        const rest = received[used..];
        const n = c.recv(server.peers[1], rest.ptr, rest.len, c.MSG_DONTWAIT);
        if (n <= 0) return error.ShortTail;
        used += @intCast(n);
    }
    if (!std.mem.eql(u8, received[0..8], packet[0..8])) return error.InvalidTail;
    var expected: [wire.record]u8 = undefined;
    wire.fill(&expected, wire.batches * 4);
    if (!std.mem.eql(u8, expected[0..wire.tail], received[8..])) return error.InvalidTail;
}

fn selectPort(event: wire.Event) !wire.Port {
    if (event.kind != .capability or event.id != Server.ring.layout_id) return error.BadCapability;
    return switch (event.value) {
        0 => .coalesced,
        1 => .ring,
        else => error.BadCapability,
    };
}

// The owner injects the request at the first guest MMIO exit after
// granting output, before the console completion can reach the worker.
fn cancelAt(mixed: bool) u32 {
    return if (mixed) 64 else 8;
}

pub fn armArrival(self: *const Self, mixed: bool) bool {
    if (self.scheduler != null or self.round >= 2 or self.policy == .blocked) return false;
    if (self.policy.paused()) {
        const victim: u32 = if (self.round == 0) 1 else 4;
        return self.pending.op == .live and self.pending.id == victim;
    }
    const width: u32 = switch (self.pending.op) {
        .grant => 1,
        .burst, .live => wire.depth,
        else => return false,
    };
    const fast: u32 = if (self.round == 0) 2 else 3;
    return self.pending.id == fast and self.windows[fast % 2].sequence + width == cancelAt(mixed);
}

test "offer opens no clients and only explicit absence falls back" {
    var bulk = Self{ .port = .ring };
    defer bulk.deinit();
    var server = Server{ .listener = -1, .replay = true, .source = "/fixture" };
    var out: [32]u8 = undefined;
    const n = try bulk.step(std.testing.io, &server, &out);
    const offer = try wire.Command.decode(out[0..n]);
    try std.testing.expect(offer.op == .offer and offer.id == Server.ring.layout_id);
    try std.testing.expect(bulk.clients[0] == null and bulk.clients[1] == null);
    var event = wire.Event{ .id = offer.id, .kind = .capability, .value = 1 };
    try std.testing.expectEqual(wire.Port.ring, try selectPort(event));
    event.value = 2;
    try std.testing.expectError(error.BadCapability, selectPort(event));
    event.value = 0;
    event.id +%= 1;
    try std.testing.expectError(error.BadCapability, selectPort(event));
    event.id = offer.id;
    event.kind = .started;
    try std.testing.expectError(error.BadCapability, selectPort(event));
    event.kind = .capability;
    event.encode(bulk.receiver.bytes[0..wire.header]);
    bulk.receiver.used = wire.header;
    const length = try bulk.step(std.testing.io, &server, &out);
    try std.testing.expectEqual(wire.Port.coalesced, bulk.port);
    try std.testing.expect((try wire.Command.decode(out[0..length])).op == .coalesced);
}

test "cancellation is armed only for the active generation's in-flight credit" {
    var bulk = Self{ .port = .ring, .pending = .{ .op = .burst, .id = 2 } };
    bulk.windows[0].sequence = 60;
    try std.testing.expect(bulk.armArrival(true));
    try std.testing.expect(!bulk.armArrival(false));
    bulk.pending.id = 1;
    try std.testing.expect(!bulk.armArrival(true));
    bulk.pending.id = 2;
    bulk.pending.op = .kill;
    try std.testing.expect(!bulk.armArrival(true));
}

// Called on the owner thread only between grant delivery and publication.
// The next worker submission transfers this request with the reply snapshot.
pub fn requestCancellation(self: *Self, now: std.Io.Timestamp) void {
    std.debug.assert(self.cancellation == null and self.round < 2);
    const target: u32 = if (self.round == 0) 1 else 4;
    self.cancellation = .{ .target = target, .arrived = now };
}

test "priority holds the last batch until cancellation while narrow credit stays single" {
    var bulk = Self{ .port = .ring, .policy = .ring16, .pending = .{ .op = .grant, .id = 2 } };
    try std.testing.expect(!bulk.wideCredit(2));
    bulk.policy = .priority;
    try std.testing.expect(bulk.wideCredit(2));
    const window = &bulk.windows[0];
    window.sequence = cancelAt(false) - 1;
    try std.testing.expect(!bulk.deferDrain(window, false));
    bulk.requestCancellation(.zero);
    try std.testing.expect(bulk.deferDrain(window, false));
    try std.testing.expect(!bulk.deferDrain(window, true));
    window.state = .buffered;
    try std.testing.expectError(error.NoCredit, window.credit(2));
}

test "adaptive grants widen after the stalled peer is retired" {
    var bulk = Self{ .port = .ring, .policy = .adaptive };
    for ([_]u32{ 2, 3 }, 0..) |fast, round| {
        bulk.round = @intCast(round);
        bulk.pending = .{ .op = .grant, .id = fast };
        const peer = 1 - fast % 2;
        bulk.clients[peer] = .{ .listener = -1 };
        bulk.windows[peer].state = .buffered;
        try std.testing.expect(!bulk.wideCredit(fast));
        bulk.clients[peer] = null;
        try std.testing.expect(bulk.wideCredit(fast));
    }
    bulk.round = 2;
    try std.testing.expect(!bulk.wideCredit(3));
}

// A publication already in transit beats a kill. Its validated snapshot
// stays behind the receiver header until the exit has been verified.
fn drainRetained(self: *Self, io: std.Io, fast: u32) !wire.Command {
    const window = &self.windows[fast % 2];
    const server = try self.lookup(fast);
    self.retained = false;
    for (0..wire.depth) |i| {
        const payload = self.receiver.bytes[wire.header + i * wire.batch ..][0..wire.batch];
        try window.load(payload, window.sequence);
        try window.drain(server, io, self);
        const next = try window.credit(fast);
        if (i == wire.depth - 1) return next;
    }
    unreachable;
}

pub fn issueKill(self: *Self, arrived: std.Io.Timestamp, out: []u8) !usize {
    if (self.pending.op != .live or self.round >= 2 or self.cancellation != null)
        return error.ControlBusy;
    self.requestCancellation(arrived);
    self.published = arrived;
    const cmd = wire.Command{ .op = .kill, .id = self.cancellation.?.target };
    return cmd.encode(out);
}

fn completeKill(self: *Self, io: std.Io, event: wire.Event, slow: u32, fast: u32) !wire.Command {
    if (event.kind != .exited or event.value != 137) return error.CancelFailed;
    if (self.policy == .live and self.round == 1) try self.disconnect(slow);
    try self.finish(slow, 137);
    const request = self.cancellation orelse return error.MissedArrival;
    self.cancellation = null;
    const end = std.Io.Clock.awake.now(io);
    if (self.policy == .clients) {
        if (self.kill_fd < 0) return error.MissingClient;
        Server.acknowledgeKill(self.kill_fd);
        self.kill_fd = -1;
    }
    const elapsed = request.arrived.durationTo(end).toNanoseconds();
    std.log.info("bulk grant_ns={d} dispatch_ns={d} verify_ns={d}", .{
        request.arrived.durationTo(self.published).toNanoseconds(),
        self.published.durationTo(self.dispatched).toNanoseconds(),
        self.dispatched.durationTo(end).toNanoseconds(),
    });
    if (self.policy.paused()) {
        const peer = try self.lookup(fast);
        if (self.windows[fast % 2].state != .buffered) return error.MissingDeferredBatch;
        if (c.setsockopt(
            peer.attached,
            c.SOL_SOCKET,
            c.SO_SNDBUF,
            &self.peer_send_bytes,
            @sizeOf(c_int),
        ) != 0) return error.SocketOptionFailed;
        try self.windows[fast % 2].drain(peer, io, self);
        self.steady_start = std.Io.Clock.awake.now(io);
    }
    if (self.policy == .priority or self.policy == .adaptive) {
        const peer = &self.windows[fast % 2];
        if (peer.state != .buffered) return error.MissingDeferredBatch;
        try peer.drain(try self.lookup(fast), io, self);
    }
    self.cancel_ns = @max(self.cancel_ns, elapsed);
    self.cancellations[self.round] = elapsed;
    if (self.retained) {
        if (self.policy == .live) return self.drainRetained(io, fast);
        // The victim itself published before cancellation. Its window
        // is retired, so the retained bytes must never reach the peer.
        self.retained = false;
    }
    if (self.policy == .interrupt or self.policy == .live) {
        if (self.windows[fast % 2].state != .granted) return error.NoCredit;
        return .{ .op = .resume_grant, .id = fast };
    }
    return self.windows[fast % 2].credit(fast);
}

fn verifyUpgrade(server: *Server) !void {
    var headers: [512]u8 = undefined;
    const n = c.recv(server.peers[1], &headers, headers.len, c.MSG_DONTWAIT);
    if (n <= 0) return error.MissingUpgrade;
    const text = headers[0..@intCast(n)];
    if (!std.mem.startsWith(u8, text, "HTTP/1.1 101 ") or !std.mem.endsWith(u8, text, "\r\n\r\n"))
        return error.BadUpgrade;
}

// Only the live producer can accept this grant's cancellation. Resolve
// both full generations while the lifecycle worker has yielded the listener.
pub fn awaitClientKill(self: *Self, base: *Server, io: std.Io) !Server.Kill {
    if (self.pending.op != .live or self.round >= 2) return error.NoCredit;
    const id = self.pending.id;
    const producer = try self.lookup(id);
    const peer = if (self.clients[1 - id % 2]) |*job| job else return error.StaleGeneration;
    if (producer.state != .running or peer.state != .running) return error.StaleGeneration;
    return base.awaitKill(io, id, peer.job_id orelse return error.StaleGeneration);
}
