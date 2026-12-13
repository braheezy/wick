// One outstanding exchange. Only the owner touches guest memory. The worker
// borrows the copied frames from submit until ready and exclusively owns Server.
const std = @import("std");
const c = @import("c");
const Server = @import("server.zig");
const Request = @import("protocol.zig").Request;
const Session = @This();

io: std.Io,
server: *Server,
bulk: ?*Server.Bulk = null,
region: ?*const @import("ring.zig").Region = null,
grant: ?@import("ring.zig").Grant = null,
arrival_armed: bool = false,
overlap: ?@import("Overlap.zig") = null,
context: *anyopaque,
wake: *const fn (*anyopaque) void,
thread: std.Thread = undefined,
cancel: i32 = -1,
submit: std.Io.Event = .unset,
ready: std.Io.Event = .unset,
closing: std.atomic.Value(bool) = .init(false),
phase: enum { opening, pending, running, done } = .opening,
number: u8 = '0',
memory: enum { disabled, ready, idle, resuming, hot } = .disabled,
connected: bool = false,
cpu_start: std.Io.Timestamp = .zero,
frames: [3][32]u8 = undefined,
lengths: [3]usize = undefined,
count: usize = 0,
response: [32]u8 = undefined,
result: anyerror!usize = undefined,

pub fn start(self: *Session) !void {
    var pair: [2]i32 = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) != 0) return error.SocketPairFailed;
    self.server.cancel = pair[0];
    self.cancel = pair[1];
    errdefer self.closePair();
    self.thread = try std.Thread.spawn(.{}, work, .{self});
}

fn closePair(self: *Session) void {
    Server.close(self.cancel);
    Server.close(self.server.cancel);
    self.server.cancel = -1;
}

// The owner revokes abandoned credits before joining the worker. Only
// host-owned snapshots can still be in use when the region is released.
fn revoke(self: *Session) void {
    self.phase = .done;
    self.grant = null;
    self.arrival_armed = false;
    self.region = null;
}

pub fn stop(self: *Session) void {
    self.revoke();
    self.closing.store(true, .release);
    Server.close(self.cancel); // EOF interrupts poll on a listener or partial request.
    self.cancel = -1;
    self.submit.set(self.io);
    self.thread.join();
    if (self.overlap) |*jobs| jobs.deinit();
    if (self.bulk) |bulk| bulk.deinit();
    self.closePair();
}

fn work(self: *Session) void {
    while (true) {
        self.submit.waitUncancelable(self.io);
        self.submit.reset();
        if (self.closing.load(.acquire)) return;
        self.result = self.process();
        self.ready.set(self.io);
        self.wake(self.context);
    }
}

fn process(self: *Session) !usize {
    if (self.bulk) |bulk| return bulk.step(self.io, self.server, &self.response);
    for (0..self.count) |index| {
        const line = self.frames[index][0..self.lengths[index]];
        if (self.overlap) |*jobs| return jobs.step(self.io, self.server, line, &self.response);
        const size = try Server.exchange(self.server, line, &self.response);
        if (size != 0) {
            if (index + 1 != self.count) return error.EarlyResponse;
            return size;
        }
    }
    return error.MissingResponse;
}

pub fn poll(self: *Session) !?[]const u8 {
    if (self.phase != .pending or !self.ready.isSet()) return null;
    self.ready.reset();
    self.count = 0;
    const bytes = self.response[0..try self.result];
    if (self.bulk) |bulk| {
        if (bulk.pending.op == .kill) bulk.dispatched = std.Io.Clock.awake.now(self.io);
        bulk.receiver.used = 0;
        self.arrival_armed = bulk.armArrival(self.server.network);
        if (bulk.port == .ring) {
            self.grant = try bulk.ringGrant();
        } else self.region = null;
        self.phase = if (bulk.pending.op == .done) .done else .running;
        return bytes;
    }
    if (self.overlap != null) {
        self.phase = if (std.mem.eql(u8, bytes, @import("protocol.zig").Frame.done)) .done else .running;
        return bytes;
    }
    if (std.mem.eql(u8, bytes, "1 STOP\n")) {
        self.phase = .done;
    } else {
        const request = try Request.decode(bytes);
        self.number = request.id;
        self.connected = request.mode.connected();
        if (self.connected) self.cpu_start = std.Io.Clock.cpu_process.now(self.io);
        self.phase = .running;
    }
    return bytes;
}

pub fn exchange(context: *anyopaque, line: []const u8, _: []u8) !usize {
    const self: *Session = @ptrCast(@alignCast(context));
    switch (self.phase) {
        .pending, .done => return error.ControlBusy,
        .opening => if (!std.mem.eql(u8, line, "1 HELLO")) return error.ExpectedHello,
        .running => if (self.overlap == null) {
            if (self.memory == .ready and std.mem.eql(u8, line, "1 IDLE")) {
                self.memory = .idle;
                return 0;
            }
            if (self.memory == .resuming and std.mem.eql(u8, line, "1 HOT")) {
                self.memory = .hot;
                if (self.connected) self.cpu_start = std.Io.Clock.cpu_process.now(self.io);
                return 0;
            }
            if (line.len < 7 or !std.mem.startsWith(u8, line, "1 ") or
                line[3] != ' ' or line[4] != self.number or line[5] != ' ') return error.BadGuestFrame;
            if (line[2] != 'X' and line[2] != 'O' and line[2] != 'E') return error.BadGuestFrame;
        },
    }
    if (line.len > self.frames[0].len or self.count >= self.frames.len) return error.ControlOverflow;
    // Keep the last slot for exit, even if a peer floods stream frames.
    const stream = self.overlap == null and self.phase == .running and line[2] != 'X';
    if (stream and self.count == self.frames.len - 1) return error.ControlOverflow;
    @memcpy(self.frames[self.count][0..line.len], line);
    self.lengths[self.count] = line.len;
    self.count += 1;
    if (stream) return 0;
    if (self.connected) {
        const now = std.Io.Clock.cpu_process.now(self.io);
        std.log.info("net container_cpu_ns={d}", .{self.cpu_start.durationTo(now).toNanoseconds()});
        self.connected = false;
    }
    self.phase = .pending;
    self.submit.set(self.io);
    return 0;
}

test "stale and excess stream frames cannot consume the exit slot" {
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var server = Server{ .listener = -1 };
    var session = Session{
        .io = std.testing.io,
        .server = &server,
        .context = &server,
        .wake = Wake.notify,
        .phase = .running,
        .number = '2',
    };
    try std.testing.expectError(error.BadGuestFrame, exchange(&session, "1 X 1 7", &.{}));
    _ = try exchange(&session, "1 O 2 out", &.{});
    _ = try exchange(&session, "1 E 2 err", &.{});
    try std.testing.expectError(error.ControlOverflow, exchange(&session, "1 O 2 excess", &.{}));
    _ = try exchange(&session, "1 X 2 7", &.{});
    try std.testing.expect(session.phase == .pending);
    try std.testing.expectEqualStrings("1 X 2 7", session.frames[2][0..session.lengths[2]]);
}

pub fn consumeControl(context: *anyopaque, bytes: []const u8) !void {
    return consume(context, bytes, false);
}

pub fn consumeData(context: *anyopaque, bytes: []const u8) !void {
    return consume(context, bytes, true);
}

fn consume(context: *anyopaque, bytes: []const u8, data: bool) !void {
    const self: *Session = @ptrCast(@alignCast(context));
    if (self.phase != .running) return error.ControlBusy;
    const bulk = self.bulk orelse return error.UnexpectedData;
    if (data != (bulk.port == .separate and bulk.pending.op == .grant)) return error.WrongPort;
    if (!try bulk.receiver.append(bytes)) return;
    if (self.grant) |grant| {
        const wire = @import("binary.zig");
        const event = try wire.Event.decode(bulk.receiver.bytes[0..wire.header]);
        if (bulk.pending.op == .probe) {
            if (event.kind != .progress or event.id != grant.id or
                event.value != try wire.checkpoint(grant.id)) return error.BadCheckpoint;
            // Arrival is injected only after the guest reaches the selected
            // byte. No descriptor is inspected until a resumed publication.
            bulk.requestCancellation(std.Io.Clock.awake.now(self.io));
        } else {
            const pages = self.region orelse return error.NoRegion;
            const snapshot_start = std.Io.Clock.awake.now(self.io);
            try grant.snapshot(pages, event, bulk.receiver.bytes[wire.header..]);
            const end = std.Io.Clock.awake.now(self.io);
            bulk.snapshot_ns += snapshot_start.durationTo(end).toNanoseconds();
        }
        self.grant = null;
    }
    if (bulk.cancellation != null and bulk.pending.op != .kill) {
        bulk.published = std.Io.Clock.awake.now(self.io);
    }
    self.phase = .pending;
    self.submit.set(self.io);
}

test "separate data is rejected on control and no second frame can overwrite a handoff" {
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    const wire = @import("binary.zig");
    var server = Server{ .listener = -1 };
    var bulk = Server.Bulk{ .port = .separate, .pending = .{ .op = .grant, .id = 5 } };
    var session = Session{
        .io = std.testing.io,
        .server = &server,
        .context = &server,
        .wake = Wake.notify,
        .phase = .running,
        .bulk = &bulk,
    };
    var frame: [wire.header + wire.batch]u8 = @splat(0);
    const event = wire.Event{ .kind = .data, .id = 5, .value = 0 };
    event.encode(frame[0..wire.header]);
    try std.testing.expectError(error.WrongPort, consumeControl(&session, &frame));
    try consumeData(&session, frame[0..8]);
    try std.testing.expect(!session.submit.isSet());
    try consumeData(&session, frame[8..]);
    try std.testing.expect(session.submit.isSet());
    try std.testing.expectError(error.ControlBusy, consumeData(&session, &frame));
}

test "reset abandons pending grant and rejects late publication" {
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    const ring = @import("ring.zig");
    var server = Server{ .listener = -1 };
    var pages: ring.Region = undefined;
    var session = Session{
        .io = std.testing.io,
        .server = &server,
        .context = &server,
        .wake = Wake.notify,
        .phase = .running,
        .region = &pages,
        .grant = try ring.Grant.init(.{ .op = .burst, .id = 2 }, 4),
    };
    session.revoke();
    try std.testing.expect(session.grant == null and session.region == null);
    try std.testing.expectError(error.ControlBusy, consumeControl(&session, "WK"));
}

pub fn arrive(self: *Session) void {
    if (!self.arrival_armed) return;
    std.debug.assert(self.phase == .running);
    self.bulk.?.requestCancellation(std.Io.Clock.awake.now(self.io));
    self.arrival_armed = false;
}

test "checkpoint never snapshots guest slots and replay cannot retire the wrong generation" {
    const wire = @import("binary.zig");
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var server = Server{ .listener = -1 };
    var bulk = Server.Bulk{
        .port = .ring,
        .policy = .interrupt,
        .pending = .{ .op = .probe, .id = 2 },
    };
    var session = Session{
        .io = std.testing.io,
        .server = &server,
        .context = &server,
        .wake = Wake.notify,
        .phase = .running,
        .bulk = &bulk,
        .grant = try bulk.ringGrant(),
    };
    var header: [wire.header]u8 = undefined;
    var event = wire.Event{ .kind = .progress, .id = 2, .value = 0 };
    event.encode(&header);
    try std.testing.expectError(error.BadCheckpoint, consumeControl(&session, &header));
    try std.testing.expect(bulk.cancellation == null and session.grant != null);
    bulk.receiver.used = 0;
    event.value = try wire.checkpoint(2);
    event.encode(&header);
    try consumeControl(&session, header[0..5]);
    try std.testing.expect(bulk.cancellation == null);
    try consumeControl(&session, header[5..]);
    try std.testing.expect(session.grant == null and bulk.snapshot_ns == 0);
    try std.testing.expectError(error.ControlBusy, consumeControl(&session, &header));
    var response: [32]u8 = undefined;
    const n = try bulk.step(session.io, &server, &response);
    const command = try wire.Command.decode(response[0..n]);
    try std.testing.expect(command.op == .kill and command.id == 1);
    try std.testing.expectError(error.StaleGeneration, bulk.step(session.io, &server, &response));
    bulk.receiver.used = 0;
    event = .{ .kind = .published, .id = 1, .value = 0 };
    event.encode(&header);
    try std.testing.expect(try bulk.receiver.append(&header));
    try std.testing.expectError(error.CancelFailed, bulk.step(session.io, &server, &response));
}
