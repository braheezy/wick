// Wick v3 replay worker. One outstanding grant globally and at most one
// undrained batch per job. No guest pointers or client I/O on the vCPU.
const std = @import("std");
const c = @import("c");
const Server = @import("server.zig");
const wire = @import("binary.zig");
const Self = @This();

port: wire.Port,
receiver: wire.Receiver = .{},
clients: [2]?Server = .{ null, null },
pending: wire.Command = .{ .op = .done, .id = 0 },
round: u32 = 0,
windows: [2]Window = .{ .{}, .{} },
shutdown: std.Io.Timestamp = .zero,
started: std.Io.Timestamp = .zero,
cpu: std.Io.Timestamp = .zero,
cancelled: std.Io.Timestamp = .zero,
cancel_ns: i96 = 0,
first_ns: i96 = 0,

pub fn deinit(self: *Self) void {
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
    slot.* = .{
        .job_id = id,
        .listener = -1,
        .cancel = base.cancel,
        .replay = true,
        .source = base.source,
    };
    const server = &slot.*.?;
    try server.beginJob();
    var headers: [512]u8 = undefined;
    const n = c.recv(server.peers[1], &headers, headers.len, c.MSG_DONTWAIT);
    if (n <= 0) return error.MissingUpgrade;
    const text = headers[0..@intCast(n)];
    if (!std.mem.startsWith(u8, text, "HTTP/1.1 101 ") or !std.mem.endsWith(u8, text, "\r\n\r\n"))
        return error.BadUpgrade;
    if (id == 1) return .{ .op = if (self.port == .shared) .shared else .separate, .id = id };
    return .{ .op = .start, .id = id };
}

fn finish(self: *Self, id: u32, code: u8) !void {
    const server = try self.lookup(id);
    try server.finish(code);
    Server.close(server.peers[1]);
    server.peers[1] = -1;
    try server.verifyRemaining(if (code == 7) "{\"StatusCode\":7}\n" else "{\"StatusCode\":137}\n");
    server.deinit();
    self.clients[id % 2] = null;
}

// Docker Engine v1.52 attach multiplexing. Keep unsent tails until the
// reader progresses or its generation is cancelled. Only one grant per slot.
const Window = struct {
    const stride = 8 + wire.record;
    bytes: [4 * stride]u8 = undefined,
    state: enum { ready, granted, buffered } = .ready,
    sent: usize = 0,
    consumed: usize = 0,
    sequence: u32 = 0,

    fn credit(self: *Window, id: u32) !wire.Command {
        if (self.state != .ready or self.sequence >= wire.batches) return error.NoCredit;
        self.state = .granted;
        return .{ .op = .grant, .id = id };
    }

    fn load(self: *Window, payload: []const u8, sequence: u32) !void {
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

    fn flush(self: *Window, fd: i32) !void {
        std.debug.assert(self.state == .buffered);
        while (self.sent < self.bytes.len) {
            const rest = self.bytes[self.sent..];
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
        if (self.sent == 0 or self.sent == self.bytes.len) return error.MissingBackpressure;
    }

    fn drain(self: *Window, server: *Server, io: std.Io, owner: *Self) !void {
        var received: [4 * stride]u8 = undefined;
        while (self.consumed < received.len) {
            try self.flush(server.attached);
            if (self.sent == self.consumed) return error.ShortDelivery;
            while (self.consumed < self.sent) {
                // Deliberately split reads across record boundaries.
                const size = @min(3071, self.sent - self.consumed);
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
    if (self.receiver.used == 0) {
        self.started = std.Io.Clock.awake.now(io);
        self.cpu = std.Io.Clock.cpu_process.now(io);
        self.pending = try self.start(base, 1);
    } else {
        const event = try wire.Event.decode(self.receiver.bytes[0..wire.header]);
        if (event.id != self.pending.id) return error.StaleGeneration;
        self.pending = try self.advance(io, base, event);
    }
    return self.pending.encode(out);
}

fn advance(self: *Self, io: std.Io, base: *Server, event: wire.Event) !wire.Command {
    const slow: u32 = if (self.round == 0) 1 else 4;
    const fast: u32 = if (self.round == 0) 2 else 3;
    const server = try self.lookup(event.id);
    const window = &self.windows[event.id % 2];
    switch (self.pending.op) {
        .shared, .separate, .start => {
            if (event.kind != .started or event.value != 0) return error.BadStart;
            if (event.id % 2 == 1) return self.start(base, event.id + 1);
            const first: u32 = if (self.round == 2) 5 else slow;
            return self.windows[first % 2].credit(first);
        },
        .grant => {
            if (event.kind != .data) return error.BadEvent;
            try window.load(self.receiver.bytes[wire.header..], event.value);
            if (self.round == 2) {
                try window.stall(server);
                if (event.id == 5) return self.windows[0].credit(6);
                self.shutdown = std.Io.Clock.awake.now(io);
                return .{ .op = .stop, .id = 6 };
            }
            if (event.id == slow) {
                try window.stall(server);
            } else {
                try window.drain(server, io, self);
                if (window.sequence == 8) {
                    if (self.round == 1) try self.disconnect(slow);
                    self.cancelled = std.Io.Clock.awake.now(io);
                    return .{ .op = .kill, .id = slow };
                }
                if (window.sequence == wire.batches) return .{ .op = .finish, .id = fast };
            }
            return self.windows[fast % 2].credit(fast);
        },
        .kill => {
            if (event.kind != .exited or event.value != 137) return error.CancelFailed;
            try self.finish(slow, 137);
            const elapsed = self.cancelled.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            self.cancel_ns = @max(self.cancel_ns, elapsed);
            return self.windows[fast % 2].credit(fast);
        },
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
            const delivered = 2 * wire.batches * wire.batch;
            std.log.info("bulk port={s} bytes={d} ns={d} cpu_ns={d} first_ns={d} cancel_ns={d}", .{
                @tagName(self.port), delivered, ns, cpu_ns, self.first_ns, self.cancel_ns,
            });
            return .{ .op = .done, .id = 0 };
        },
        .done => return error.UnexpectedEvent,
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
