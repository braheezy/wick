// One outstanding exchange. Only the owner touches guest memory. The worker
// borrows the copied frames from submit until ready and exclusively owns Server.
const std = @import("std");
const c = @import("c");
const Server = @import("server.zig");
const Request = @import("protocol.zig").Request;
const Session = @This();
pub const BuildStream = @import("BuildStream.zig");

// Optional scale fixture. One numbered round trip borrows the same worker
// and response slot as an ordinary Wick exchange.
probe: ?u16 = null,
build: ?@import("Build.zig") = null,
io: std.Io,
server: *Server,
bulk: ?*Server.Bulk = null,
region: ?*const @import("ring.zig").Region = null,
grant: ?@import("ring.zig").Grant = null,
arrival_armed: bool = false,
kill_sent: bool = false,
timer: ?std.Thread = null,
timer_ready: std.atomic.Value(bool) = .init(false),
timer_at: ?std.Io.Timestamp = null,
overlap: ?@import("Overlap.zig") = null,
context: *anyopaque,
wake: *const fn (*anyopaque) void,
thread: std.Thread = undefined,
cancel: i32 = -1,
// Detached runs use a second wake source for guest frames while the worker
// accepts Docker requests. Only the owner touches detached and signal_frame.
notify: [2]i32 = .{ -1, -1 },
detached: bool = false,
exec_request: std.atomic.Value(u8) = .init(0),
stop_request: std.atomic.Value(u8) = .init(0),
failed: std.atomic.Value(bool) = .init(false),
signal_frame: [16]u8 = undefined,
submit: std.Io.Event = .unset,
ready: std.Io.Event = .unset,
closing: std.atomic.Value(bool) = .init(false),
phase: enum { opening, pending, running, volume, done } = .opening,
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
    if (self.server.image_stage != null) {
        if (c.socketpair(c.AF_UNIX, c.SOCK_DGRAM, 0, &self.notify) != 0)
            return error.SocketPairFailed;
    }
    self.thread = try std.Thread.spawn(.{}, work, .{self});
}

fn closePair(self: *Session) void {
    Server.close(self.cancel);
    Server.close(self.server.cancel);
    for (self.notify) |fd| Server.close(fd);
    self.server.cancel = -1;
}

// The owner revokes abandoned credits before joining the worker. Only
// host-owned snapshots can still be in use when the region is released.
fn revoke(self: *Session) void {
    self.phase = .done;
    self.grant = null;
    self.arrival_armed = false;
    self.kill_sent = false;
    if (self.timer) |thread| thread.join();
    self.timer = null;
    self.region = null;
}

pub fn stop(self: *Session) void {
    self.closing.store(true, .release);
    Server.close(self.cancel); // EOF interrupts poll on a listener or partial request.
    self.cancel = -1;
    self.revoke();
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
        // Retire unsent control requests before accepting a new generation.
        if (self.notify[0] >= 0 and self.count == 1 and self.lengths[0] >= 3 and
            self.frames[0][2] == 'X')
        {
            self.stop_request.store(0, .release);
            self.exec_request.store(0, .release);
        }
        self.result = self.process();
        const listen = self.notify[0] >= 0 and self.server.detached.enabled and
            self.server.state == .running;
        self.ready.set(self.io);
        self.wake(self.context);
        if (listen) self.waitDetached() catch {
            if (self.closing.load(.acquire)) return;
            self.failed.store(true, .release);
            self.wake(self.context);
            return;
        };
    }
}

// macOS 27.2 SDK poll.h. Guest sends one notification per submitted
// frame. Closing cancel interrupts both poll and partial request reads.
fn waitDetached(self: *Session) !void {
    const server = self.server;
    var fds = [_]std.c.pollfd{
        .{ .fd = self.notify[0], .events = std.c.POLL.IN },
        .{ .fd = server.listener, .events = std.c.POLL.IN },
        .{ .fd = server.cancel, .events = std.c.POLL.IN },
        .{ .fd = server.shutdown_fd, .events = std.c.POLL.IN },
    };
    // One iteration per client until a guest frame or shutdown.
    while (true) {
        if (server.stopping) {
            fds[1].fd = -1;
            fds[3].fd = -1;
        }
        if (std.c.poll(&fds, fds.len, -1) < 0) return error.PollFailed;
        if (fds[2].revents != 0) return error.Cancelled;
        if (fds[0].revents != 0) {
            var byte: u8 = undefined;
            if (c.recv(self.notify[0], &byte, 1, c.MSG_DONTWAIT) != 1) return error.NotifyFailed;
            return;
        }
        if (fds[3].revents != 0) {
            server.stopping = true;
        } else try server.acceptRequest();
        if (server.stopping and server.detached.stop_fd < 0) {
            // Give the service a short TERM grace period before guest KILL.
            server.detached.grace = 1;
        }
        if (server.execution.pending) {
            server.execution.pending = false;
            self.exec_request.store(server.execution.serial, .release);
            self.wake(self.context);
        }
        if (server.detached.grace) |seconds| {
            server.detached.grace = null;
            self.stop_request.store(seconds + 1, .release);
            self.wake(self.context);
        }
    }
}

pub fn pollControl(self: *Session, writable: bool) !?[]const u8 {
    if (self.notify[0] < 0) return self.poll();
    if (self.failed.load(.acquire)) return error.DetachedWorkerFailed;
    if (!writable) return null;
    if (!self.detached or self.phase != .running) return self.poll();
    if (self.exec_request.load(.acquire) != 0) {
        const serial = self.exec_request.swap(0, .acquire);
        if (serial != 0) return try std.fmt.bufPrint(
            &self.signal_frame,
            "1 J {c} {x:0>2}\n",
            .{ self.number, serial },
        );
    }
    if (self.stop_request.load(.acquire) == 0) return null;
    const encoded = self.stop_request.swap(0, .acquire);
    if (encoded == 0) return null;
    return try std.fmt.bufPrint(&self.signal_frame, "1 K {c} {d}\n", .{ self.number, encoded - 1 });
}

fn process(self: *Session) !usize {
    if (self.build) |*build| return build.exchange(self.frames[0][0..self.lengths[0]], &self.response);
    if (self.probe) |id| {
        if (self.count != 1 or self.lengths[0] != 5) return error.BadProbe;
        const frame = self.frames[0][0..5];
        if (frame[0] != 'P') return error.BadProbe;
        for (frame[1..]) |byte| if (!std.ascii.isDigit(byte)) return error.BadProbe;
        if (try std.fmt.parseInt(u16, frame[1..], 10) != id) return error.BadProbe;
        self.response[0] = 'R';
        @memcpy(self.response[1..5], frame[1..]);
        self.response[5] = '\n';
        return 6;
    }
    if (self.bulk) |bulk| {
        if (bulk.scheduler) |scheduler| {
            if (bulk.receiver.used != 0) {
                const elapsed = scheduler.submitted.durationTo(std.Io.Clock.awake.now(self.io));
                scheduler.handoff_ns += elapsed.toNanoseconds();
            }
        }
        return bulk.step(self.io, self.server, &self.response);
    }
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
    if (self.build) |build| {
        if (build.stream) |stream| stream.receiver.used = 0;
        self.phase = if (std.mem.eql(u8, bytes, "1 STOP\n")) .done else .running;
        return bytes;
    }
    if (self.probe != null) {
        self.phase = .running;
        return bytes;
    }
    if (self.bulk) |bulk| {
        if (bulk.pending.op == .kill) bulk.dispatched = std.Io.Clock.awake.now(self.io);
        bulk.receiver.used = 0;
        self.arrival_armed = bulk.armArrival(self.server.network);
        if (self.arrival_armed and bulk.policy.paused()) {
            std.debug.assert(self.timer == null);
            self.timer_ready.store(false, .monotonic);
            self.timer = try std.Thread.spawn(.{}, delayedRequest, .{self});
        }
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
    if (std.mem.startsWith(u8, bytes, "1 V ")) {
        self.phase = .volume;
        return bytes;
    }
    if (self.detached and bytes.len == 6 and std.mem.startsWith(u8, bytes, "1 A ")) {
        if (bytes[4] != self.number) return error.BadGuestFrame;
        self.phase = .running;
        return bytes;
    }
    if (std.mem.eql(u8, bytes, "1 STOP\n")) {
        self.phase = .done;
    } else {
        const request = try Request.decode(bytes);
        self.detached = request.mode == .DET or request.mode == .PUB;
        self.number = request.id;
        self.connected = request.mode.connected();
        if (self.connected) self.cpu_start = std.Io.Clock.cpu_process.now(self.io);
        self.phase = .running;
    }
    return bytes;
}

pub fn consumeBuild(context: *anyopaque, bytes: []const u8) !void {
    const self: *Session = @ptrCast(@alignCast(context));
    if (self.phase != .running) return error.ControlBusy;
    const stream = self.build.?.stream.?;
    if (stream.framing != null) {
        if (try stream.fragment(bytes)) |line| _ = try submitFixture(context, line, &.{});
        return;
    }
    if (try stream.append(bytes)) _ = try submitFixture(context, "", &.{});
}

pub fn submitFixture(context: *anyopaque, line: []const u8, _: []u8) !usize {
    const self: *Session = @ptrCast(@alignCast(context));
    if (self.phase == .pending or self.phase == .done) return error.ControlBusy;
    if (self.build != null) {
        if (line.len > self.frames[0].len) return error.ControlOverflow;
    } else {
        const previous = self.probe orelse return error.BadProbe;
        if (previous >= 9999 or line.len != 5) return error.BadProbe;
        self.probe = previous + 1;
    }
    @memcpy(self.frames[0][0..line.len], line);
    self.lengths[0] = line.len;
    self.count = 1;
    self.phase = .pending;
    self.submit.set(self.io);
    return 0;
}

pub fn exchange(context: *anyopaque, line: []const u8, _: []u8) !usize {
    const self: *Session = @ptrCast(@alignCast(context));
    switch (self.phase) {
        .pending, .done => return error.ControlBusy,
        .volume => if (!std.mem.startsWith(u8, line, "1 V ")) return error.BadGuestFrame,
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
            switch (line[2]) {
                'X', 'O', 'E' => {},
                'x', 'o', 'e' => if (!self.detached) return error.BadGuestFrame,
                else => return error.BadGuestFrame,
            }
        },
    }
    if (line.len > self.frames[0].len or self.count >= self.frames.len) return error.ControlOverflow;
    // Keep the last slot for exit, even if a peer floods stream frames.
    const stream = self.overlap == null and self.phase == .running and line[2] != 'X';
    if (stream and self.count == self.frames.len - 1) return error.ControlOverflow;
    @memcpy(self.frames[self.count][0..line.len], line);
    self.lengths[self.count] = line.len;
    self.count += 1;
    if (stream and !self.detached) return 0;
    if (self.connected) {
        const now = std.Io.Clock.cpu_process.now(self.io);
        std.log.info("net container_cpu_ns={d}", .{self.cpu_start.durationTo(now).toNanoseconds()});
        self.connected = false;
    }
    if (self.detached) {
        if (c.send(self.notify[1], "!", 1, c.MSG_DONTWAIT) != 1) return error.NotifyFailed;
        if (!stream) self.detached = false;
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
    if (self.kill_sent) return self.acceptKill(bytes);
    // Paused fixtures cannot publish. Keep the listener exclusively with
    // the request thread until the owner has joined it.
    if (self.timer != null) return error.UnexpectedPublication;
    if (!try bulk.receiver.append(bytes)) {
        // The ring has header-only replies. Never accumulate an advertised
        // payload while a second command could arrive.
        if (self.grant != null and bulk.receiver.used >= @import("binary.zig").header)
            return error.BadSize;
        return;
    }
    if (self.grant) |grant| {
        const wire = @import("binary.zig");
        const event = try wire.Event.decode(bulk.receiver.bytes[0..wire.header]);
        if (bulk.pending.op == .stream or bulk.pending.op == .streams) {
            const pages = self.region orelse return error.NoRegion;
            const begin = std.Io.Clock.awake.now(self.io);
            const output = bulk.receiver.bytes[wire.header..];
            bulk.frames = try grant.snapshotStream(pages, event, output);
            const end = std.Io.Clock.awake.now(self.io);
            bulk.snapshot_ns += begin.durationTo(end).toNanoseconds();
        } else if (event.kind == .parked) {
            // PID 1 keeps this grant. Never snapshot a partial record.
            if (bulk.scheduler == null or event.id != grant.id or
                event.value >> 16 != grant.first or
                event.value & 0xffff >= grant.length * grant.count)
                return error.BadCheckpoint;
        } else if (bulk.pending.op == .probe) {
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
    if (bulk.scheduler) |scheduler| scheduler.submitted = std.Io.Clock.awake.now(self.io);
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
    const policy = self.bulk.?.policy;
    if (policy == .live or policy.paused()) return;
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

// The owner joins before consuming the timestamp and accepted descriptor.
// Shutdown closes the cancellation pipe before joining a blocked reader.
fn delayedRequest(self: *Session) void {
    defer {
        self.timer_ready.store(true, .release);
        self.wake(self.context);
    }
    const bulk = self.bulk.?;
    if (bulk.policy == .clients) {
        const request = bulk.awaitClientKill(self.server, self.io) catch |err| {
            if (err != error.Cancelled) std.log.warn("kill failed: {s}", .{@errorName(err)});
            self.timer_at = null;
            return;
        };
        bulk.kill_fd = request.fd;
        self.timer_at = request.arrived;
        return;
    }
    self.timer_at = if (std.Io.sleep(self.io, .fromMilliseconds(10), .awake))
        std.Io.Clock.awake.now(self.io)
    else |_|
        null;
}

// Replay chooses arrival independently of the guest. The second live
// request races the TX kick, before the owner has inspected any reply.
pub fn independent(self: *Session, tx: bool) !?[]const u8 {
    if (!self.arrival_armed) return null;
    const bulk = self.bulk.?;
    var arrived = std.Io.Clock.awake.now(self.io);
    switch (bulk.policy) {
        .silent, .clients => {
            if (!self.timer_ready.load(.acquire)) return null;
            self.timer.?.join();
            self.timer = null;
            arrived = self.timer_at orelse return error.TimerFailed;
        },
        .live => if (bulk.round == 1 and !tx) return null,
        else => return null,
    }
    const n = try bulk.issueKill(arrived, &self.response);
    self.arrival_armed = false;
    self.kill_sent = true;
    bulk.dispatched = std.Io.Clock.awake.now(self.io);
    return self.response[0..n];
}

// A TX buffer can hold a fragmented header or both publication and
// exit. Never append a guest payload over a retained host snapshot.
fn acceptKill(self: *Session, bytes: []const u8) !void {
    const wire = @import("binary.zig");
    const bulk = self.bulk.?;
    const receiver = &bulk.receiver;
    if (receiver.used >= wire.header) return error.BadSize;
    var rest = bytes;
    for (0..2) |_| {
        const n = @min(rest.len, wire.header - receiver.used);
        @memcpy(receiver.bytes[receiver.used..][0..n], rest[0..n]);
        receiver.used += n;
        rest = rest[n..];
        if (receiver.used != wire.header) return;
        const event = try wire.Event.decode(receiver.bytes[0..wire.header]);
        const target = bulk.cancellation.?.target;
        if (event.kind == .published) {
            const grant = self.grant orelse return error.StalePublication;
            const pages = self.region orelse return error.NoRegion;
            const begin = std.Io.Clock.awake.now(self.io);
            try grant.snapshot(pages, event, receiver.bytes[wire.header..]);
            const end = std.Io.Clock.awake.now(self.io);
            bulk.snapshot_ns += begin.durationTo(end).toNanoseconds();
            bulk.retained = true;
            self.grant = null;
            receiver.used = 0;
            if (rest.len == 0) return;
            continue;
        }
        if (rest.len != 0) return error.ExcessBytes;
        if (event.id != target) return error.StaleGeneration;
        if (bulk.retained) {
            if (event.kind != .exited or event.value != 137) return error.CancelFailed;
        } else {
            if (event.kind != .preempted or event.value >> 24 != 137)
                return error.CancelFailed;
            if (event.value & 0xffffff >= wire.batch * wire.depth) return error.BadSequence;
        }
        const used = if (bulk.retained) wire.batch * wire.depth else event.value & 0xffffff;
        std.log.info("bulk independent target={d} bytes={d}", .{ target, used });
        const exit = wire.Event{ .kind = .exited, .id = target, .value = 137 };
        exit.encode(receiver.bytes[0..wire.header]);
        bulk.pending = .{ .op = .kill, .id = target };
        self.grant = null;
        self.kill_sent = false;
        self.phase = .pending;
        self.submit.set(self.io);
        return;
    }
    return error.ExcessBytes;
}

fn liveTestSession(server: *Server, bulk: *Server.Bulk) !Session {
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    bulk.* = .{ .port = .ring, .policy = .live, .pending = .{ .op = .live, .id = 2 } };
    return .{
        .io = std.testing.io,
        .server = server,
        .bulk = bulk,
        .grant = try bulk.ringGrant(),
        .phase = .running,
        .arrival_armed = true,
        .context = server,
        .wake = Wake.notify,
    };
}

test "publication racing kill preserves the stopped owner snapshot through split exit" {
    const ring = @import("ring.zig");
    const wire = @import("binary.zig");
    var server = Server{ .listener = -1 };
    var bulk: Server.Bulk = undefined;
    var session = try liveTestSession(&server, &bulk);
    var pages: ring.Region = @splat(42);
    for (0..wire.depth) |i| ring.publish(&pages, 2, @intCast(i), wire.batch);
    session.region = &pages;
    var bytes: [2 * wire.header]u8 = undefined;
    const publication = wire.Event{ .kind = .published, .id = 2, .value = 0 };
    const exit = wire.Event{ .kind = .exited, .id = 1, .value = 137 };
    publication.encode(bytes[0..wire.header]);
    exit.encode(bytes[wire.header..]);
    try consumeControl(&session, bytes[0..3]);
    try std.testing.expect(try session.independent(false) != null);
    try std.testing.expectError(error.ControlBusy, bulk.issueKill(.zero, &session.response));
    try consumeControl(&session, bytes[3 .. wire.header + 5]);
    try std.testing.expect(bulk.retained and session.grant == null);
    try std.testing.expect(!session.submit.isSet());
    @memset(&pages, 0);
    try consumeControl(&session, bytes[wire.header + 5 ..]);
    try std.testing.expect(session.submit.isSet() and bulk.pending.op == .kill);
    try std.testing.expect(std.mem.allEqual(u8, bulk.receiver.bytes[wire.header..], 42));
    try std.testing.expectError(error.ControlBusy, consumeControl(&session, &bytes));
}

test "live reply rejects an oversized payload, stale victim, impossible offset and late exit" {
    const wire = @import("binary.zig");
    var server = Server{ .listener = -1 };
    var bulk: Server.Bulk = undefined;
    var session = try liveTestSession(&server, &bulk);
    var bytes: [wire.header]u8 = undefined;
    var event = wire.Event{ .kind = .data, .id = 2, .value = 0 };
    event.encode(&bytes);
    try std.testing.expectError(error.BadSize, consumeControl(&session, &bytes));
    session = try liveTestSession(&server, &bulk);
    _ = try session.independent(false);
    event = .{ .kind = .preempted, .id = 3, .value = 137 << 24 };
    event.encode(&bytes);
    try std.testing.expectError(error.StaleGeneration, consumeControl(&session, &bytes));
    session = try liveTestSession(&server, &bulk);
    _ = try session.independent(false);
    event.id = 1;
    event.value |= wire.depth * wire.batch;
    event.encode(&bytes);
    try std.testing.expectError(error.BadSequence, consumeControl(&session, &bytes));
    session.revoke();
    try std.testing.expectError(error.ControlBusy, consumeControl(&session, &bytes));
}

test "reset joins timer before releasing the owner" {
    var server = Server{ .listener = -1 };
    var bulk: Server.Bulk = undefined;
    var session = try liveTestSession(&server, &bulk);
    session.timer = try std.Thread.spawn(.{}, delayedRequest, .{&session});
    session.revoke();
    try std.testing.expect(session.timer == null and session.timer_ready.load(.acquire));
    try std.testing.expect(try session.independent(false) == null);
}

test "only the negotiated policy can defer a console cancellation" {
    var server = Server{ .listener = -1 };
    var bulk: Server.Bulk = undefined;
    var session = try liveTestSession(&server, &bulk);
    for ([_]Server.Bulk.Policy{ .silent, .live }) |policy| {
        bulk.policy = policy;
        session.arrive();
        try std.testing.expect(session.arrival_armed and bulk.cancellation == null);
    }
    bulk.policy = .baseline;
    bulk.port = .coalesced;
    bulk.pending.op = .burst;
    session.arrive();
    try std.testing.expect(!session.arrival_armed and bulk.cancellation.?.target == 1);
}

test "shutdown interrupts a partial kill before joining the request reader" {
    var pair: [2]i32 = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) == 0);
    defer Server.close(pair[1]);
    var inputs = Server.Inputs{ .count = 1 };
    inputs.fds[0] = pair[0];
    defer inputs.deinit();
    var server = Server{ .listener = -1, .inputs = &inputs };
    var bulk: Server.Bulk = undefined;
    var session = try liveTestSession(&server, &bulk);
    bulk.policy = .clients;
    bulk.pending.id = 1;
    bulk.clients[1] = .{ .listener = -1, .job_id = 1, .state = .running };
    bulk.clients[0] = .{ .listener = -1, .job_id = 2, .state = .running };
    try Server.send(pair[1], "POST /v1.52/containers/");
    try session.start();
    {
        defer session.stop();
        session.timer = try std.Thread.spawn(.{}, delayedRequest, .{&session});
    }
    try std.testing.expect(session.timer == null and session.timer_at == null);
    try std.testing.expect(inputs.next == 1 and bulk.kill_fd == -1);
}

test "parked control validates the grant before any snapshot" {
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    const wire = @import("binary.zig");
    var scheduler = Server.Scheduler{};
    defer scheduler.deinit();
    var server = Server{ .listener = -1 };
    var bulk = Server.Bulk{
        .port = .ring,
        .scheduler = &scheduler,
        .pending = .{ .op = .tail, .id = 9 },
    };
    var session = Session{
        .io = std.testing.io,
        .server = &server,
        .context = &server,
        .wake = Wake.notify,
        .phase = .running,
        .bulk = &bulk,
        .grant = try Server.ring.Grant.init(bulk.pending, wire.batches),
    };
    var header: [wire.header]u8 = undefined;
    const first = wire.batches << 16;
    for ([_]wire.Event{
        .{ .kind = .parked, .id = 7, .value = first },
        .{ .kind = .parked, .id = 9, .value = first - 65536 },
        .{ .kind = .parked, .id = 9, .value = first + wire.tail },
    }) |invalid| {
        invalid.encode(&header);
        try std.testing.expectError(error.BadCheckpoint, consumeControl(&session, &header));
        try std.testing.expect(session.grant != null and !session.submit.isSet());
        bulk.receiver.used = 0;
    }
    const valid = wire.Event{ .kind = .parked, .id = 9, .value = first + wire.tail - 1 };
    valid.encode(&header);
    try consumeControl(&session, header[0..5]);
    try consumeControl(&session, header[5..]);
    try std.testing.expect(session.grant == null and session.submit.isSet());
    try std.testing.expectEqual(0, bulk.snapshot_ns);
    session.revoke();
    try std.testing.expectError(error.ControlBusy, consumeControl(&session, &header));
}

test "probe session enforces one credit, correlation and revocation" {
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var server = Server{ .listener = -1 };
    var session = Session{ .io = std.testing.io, .server = &server, .context = &server, .wake = Wake.notify, .probe = 0 };
    _ = try submitFixture(&session, "P0001", &.{});
    try std.testing.expectError(error.ControlBusy, submitFixture(&session, "P0002", &.{}));
    session.result = session.process();
    session.ready.set(session.io);
    try std.testing.expectEqualStrings("R0001\n", (try session.poll()).?);
    _ = try submitFixture(&session, "P0001", &.{});
    try std.testing.expectError(error.BadProbe, session.process());
    session.revoke();
    try std.testing.expectError(error.ControlBusy, submitFixture(&session, "P0002", &.{}));
}

test "detached stop survives backpressure and is delivered once to the current run" {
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
        .detached = true,
        .notify = .{ 0, -1 },
    };
    try std.testing.expectError(error.BadGuestFrame, exchange(&session, "1 O 1 ab", &.{}));
    session.stop_request.store(4, .release);
    try std.testing.expect(try session.pollControl(false) == null);
    try std.testing.expectEqualStrings("1 K 2 3\n", (try session.pollControl(true)).?);
    try std.testing.expect(try session.pollControl(true) == null);
}
