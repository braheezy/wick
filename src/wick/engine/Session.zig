// One outstanding exchange. Only the owner touches guest memory. The worker
// borrows the copied frames from submit until ready and exclusively owns Server.
const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig");
const Request = @import("../transport/protocol.zig").Request;
const Session = @This();
const word_count = (Server.slots.max + 63) / 64;
const stream_wire = @import("../transport/stream_wire.zig");
const HostLoop = @import("HostLoop.zig");
pub const BuildStream = @import("../replay/BuildStream.zig");

// Optional scale fixture. One numbered round trip borrows the same worker
// and response slot as an ordinary Wick exchange.
probe: ?u16 = null,
build: ?@import("../replay/Build.zig") = null,
io: std.Io,
server: *Server,
bulk: ?*Server.Bulk = null,
region: ?*const @import("../transport/ring.zig").Region = null,
stream_pages: ?*Server.ring.Region = null,
transfer: @import("Attach.zig").Transfer = .{},
grant: ?@import("../transport/ring.zig").Grant = null,
arrival_armed: bool = false,
kill_sent: bool = false,
timer: ?std.Thread = null,
timer_ready: std.atomic.Value(bool) = .init(false),
timer_at: ?std.Io.Timestamp = null,
overlap: ?@import("../replay/Overlap.zig") = null,
context: *anyopaque,
wake: *const fn (*anyopaque) void,
thread: std.Thread = undefined,
cancel: i32 = -1,
// Detached runs use a second wake source for guest frames while the worker
// accepts Docker requests. Only the owner touches detached and signal_frame.
notify: [2]i32 = .{ -1, -1 },
detached: bool = false,
failed: std.atomic.Value(bool) = .init(false),
signal_frame: [32]u8 = undefined,
commands: [Server.slots.max]Commands = @splat(.{}),
// The worker publishes after filling a mailbox. Only the vCPU owner
// touches draining. A stale bit is harmless after retire clears the data.
published: [word_count]std.atomic.Value(u64) = @splat(.init(0)),
draining: [word_count]u64 = @splat(0),
// Worker owns the buffer until publication. Only a guest reply permits reuse.
volume_command: [32]u8 = undefined,
volume_len: std.atomic.Value(usize) = .init(0),
volume_pending: bool = false,
pool_done: std.atomic.Value(bool) = .init(false),
host_loop: ?*HostLoop = null,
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

// The active slots share one exclusive workspace grant. Only the stopped
// vCPU owner writes guest pages, immediately before delivering the exec.
pub fn setUpload(self: *Session, pages: *Server.ring.Region) void {
    for (&self.commands) |*commands| commands.pages = pages;
}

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
    if (self.server.pool != null) {
        try Server.nonblocking(self.server.listener);
        self.host_loop = try HostLoop.create(self.server, self.notify[0]);
    }
    self.thread = try std.Thread.spawn(.{}, work, .{self});
}

fn closePair(self: *Session) void {
    if (self.host_loop) |loop| loop.destroy();
    self.host_loop = null;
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
    for (&self.commands) |*commands| {
        if (commands.startup) |packet| packet.destroy();
        commands.startup = null;
    }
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
        if (self.server.pool == null and self.notify[0] >= 0 and self.count == 1 and
            self.lengths[0] >= 3 and self.frames[0][2] == 'X')
        {
            self.commands[0].retire();
        }
        self.result = self.process();
        const pooled = self.server.pool != null and self.server.volume_store.op != .scan;
        const listen = pooled or (self.notify[0] >= 0 and self.server.detached.enabled and
            self.server.state == .running);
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
        if (self.host_loop) |loop| {
            if (try loop.next(server) == .guest) return self.consumeNotify();
        } else {
            if (server.stopping) {
                fds[1].fd = -1;
                fds[3].fd = -1;
            }
            const delay = server.detached.logs.timeout();
            const n = std.c.poll(&fds, fds.len, delay);
            if (n < 0) return error.PollFailed;
            if (n == 0) continue;
            if (fds[2].revents != 0) return error.Cancelled;
            if (fds[0].revents != 0) return self.consumeNotify();
            if (fds[3].revents != 0) {
                server.stopping = true;
            } else try server.acceptRequest();
        }
        var pending = false;
        if (server.pool) |pool| {
            if (server.stopping) pool.dirty.setRangeValue(.{ .start = 0, .end = pool.all().len }, true);
            var touched = pool.dirty.iterator(.{});
            while (touched.next()) |i| {
                if (try self.publishSlot(pool.records[i])) pending = true;
            }
            pool.dirty = .empty;
            if (try self.publishVolume()) pending = true;
            if (!self.volume_pending and server.stopping and !pool.running()) {
                self.pool_done.store(true, .release);
                pending = true;
            }
        } else pending = try self.publishSlot(server);
        if (pending) self.wake(self.context);
    }
}

fn publishVolume(self: *Session) !bool {
    const catalog = &self.server.volume_store;
    if (self.volume_pending or !catalog.ready()) return false;
    const len = try catalog.command(&self.volume_command);
    self.volume_pending = true;
    self.volume_len.store(len, .release);
    return true;
}

fn publishSlot(self: *Session, record: *Server) !bool {
    const i = record.index;
    if (!try self.commands[i].publish(record, self.server.stopping, self.io)) return false;
    if (self.server.pool != null) {
        const bit = @as(u64, 1) << @intCast(i % 64);
        _ = self.published[i / 64].fetchOr(bit, .release);
    }
    return true;
}

fn consumeNotify(self: *Session) !void {
    var byte: u8 = undefined;
    if (c.recv(self.notify[0], &byte, 1, c.MSG_DONTWAIT) != 1) return error.NotifyFailed;
}

pub fn pollControl(self: *Session, writable: bool) !?[]const u8 {
    if (self.notify[0] < 0) return self.poll();
    if (self.failed.load(.acquire)) return error.DetachedWorkerFailed;
    if (!writable) return null;
    if (!self.detached or self.phase != .running) return self.poll();
    if (self.server.pool != null) {
        if (self.pool_done.load(.acquire)) {
            self.phase = .done;
            return "1 STOP\n";
        }
        const len = self.volume_len.swap(0, .acquire);
        if (len != 0) {
            @memcpy(self.signal_frame[0..len], self.volume_command[0..len]);
            return self.signal_frame[0..len];
        }
        // Claim a batch before draining it. Concurrent publications stay
        // in the atomic word. Revisit a slot until all ordered commands
        // have been sent, even if several arrived under one bit.
        for (&self.published, &self.draining, 0..) |*word, *mask, group| {
            if (word.load(.acquire) != 0) mask.* |= word.swap(0, .acquire);
            while (mask.* != 0) {
                const i = group * 64 + @ctz(mask.*);
                std.debug.assert(i < self.server.pool.?.all().len);
                const cmd = &self.commands[i];
                if (cmd.start.load(.acquire) != 0) {
                    if (cmd.peer) |peer| {
                        return self.takeJoin(i, peer);
                    }
                }
                if (try cmd.take(Server.slots.id(i), &self.signal_frame)) |bytes| {
                    self.signal_frame[1] = Server.slots.bank(i);
                    return bytes;
                }
                // A busy startup page defers this start. Keep the slot in
                // the draining set until the guest consumes the prior grant.
                if (self.commands[i].start.load(.acquire) != 0) return null;
                mask.* &= mask.* - 1;
            }
        }
        return null;
    }
    return self.commands[0].take(self.number, &self.signal_frame);
}

// Wick pool v1. The PID target follows the optional startup marker.
// Keep generation checks on the VM owner thread, independent of slot reuse.
fn takeJoin(self: *Session, i: usize, peer: @import("Detached.zig").PidPeer) !?[]const u8 {
    const cmd = &self.commands[i];
    const owner = &self.commands[peer.index];
    // A lower numbered joiner may be drained first.
    // Dispatch the owner before selecting its namespace.
    if (owner.start.load(.acquire) != 0 and
        std.mem.eql(u8, &owner.next_id, &peer.id))
    {
        const first = try owner.take(Server.slots.id(peer.index), &self.signal_frame) orelse return null;
        self.signal_frame[1] = Server.slots.bank(peer.index);
        return first;
    }
    const bytes = try cmd.take(Server.slots.id(i), &self.signal_frame) orelse return null;
    // Never join a replacement in a recycled slot. A
    // self reference selects the failed-launch path.
    const index = if (std.mem.eql(u8, &owner.dispatched_id, &peer.id)) peer.index else i;
    self.signal_frame[1] = Server.slots.bank(i);
    if (bytes.len == 6 and bytes[2] == 'D') return bytes;
    const end = if (bytes.len == 25) blk: {
        self.signal_frame[24..26].* = .{ ' ', '0' };
        break :blk @as(usize, 26);
    } else bytes.len - 1;
    self.signal_frame[end..][0..4].* = .{ @backingInt(peer.kind), Server.slots.bank(index), Server.slots.id(index), '\n' };
    return self.signal_frame[0 .. end + 4];
}

fn exchangePage(self: *Session, server: *Server, slot: u16) !usize {
    const kind = self.transfer.frame.kind;
    const result = if (kind == 'D')
        try server.control_proxy.exchange(server, &self.transfer)
    else if (kind == 'C' or kind == 'T') blk: {
        const store = &self.server.volume_store;
        if (store.op != .archive or store.slot_index != slot or !self.volume_pending) return error.BadCopyFrame;
        break :blk try store.copy.exchange(&self.transfer);
    } else if (kind == 'J' or kind == 'o' or kind == 'e' or kind == 'p') blk: {
        const stopping = self.server.stopping or server.detached.stop_fd >= 0;
        break :blk try server.execution.exchange(&self.transfer, stopping);
    } else try server.detached.attach.exchange(server, &self.transfer);
    const reply = if (result) |n|
        try std.fmt.bufPrint(&self.response, "1 b {c} {d}\n", .{ Server.slots.id(slot), n })
    else
        try std.fmt.bufPrint(&self.response, "1 b {c} -\n", .{server.number});
    self.response[1] = Server.slots.bank(slot);
    return reply.len;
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
        var server = self.server;
        if (server.pool) |pool| {
            const hello = std.mem.eql(u8, line, "1 HELLO");
            if (hello or std.mem.startsWith(u8, line, "1 V ")) {
                const catalog = &server.volume_store;
                if (hello) {
                    if (server.volumes) catalog.begin();
                } else {
                    if (catalog.op != .scan and (!self.volume_pending or self.volume_len.load(.acquire) != 0))
                        return error.UnexpectedVolumeReply;
                    const target = pool.all()[catalog.slot_index];
                    try catalog.reply(target, line[4..]);
                    if (catalog.op == .apply) return catalog.command(&self.response);
                    if (self.volume_pending) {
                        // Stage the next name or label fragment behind the
                        // ACK. The client waits for the entire operation.
                        if (catalog.op != .idle and catalog.op != .scan) {
                            const len = try catalog.command(&self.volume_command);
                            self.volume_len.store(len, .release);
                            @memcpy(self.response[0..6], "1 A V\n");
                            return 6;
                        }
                        self.volume_pending = false;
                        const stopping = server.stopping and !pool.running();
                        const reply: []const u8 = if (stopping) "1 STOP\n" else "1 A V\n";
                        @memcpy(self.response[0..reply.len], reply);
                        return reply.len;
                    }
                }
                if (catalog.op == .scan) return catalog.command(&self.response);
                const mode: @import("../transport/protocol.zig").PoolMode = if (self.commands[0].pages != null)
                    .PAGE
                else if (server.streams)
                    .PIPE
                else if (server.writeback != null)
                    .SYNC
                else
                    .PAIR;
                if (mode == .PIPE) std.log.info("Wick streaming capacity={d}", .{stream_wire.capacity});
                return mode.encodePool(&self.response, pool.all().len, server.host_pid != null);
            }
            const slot = try Server.slots.resolve(line[1], line[4], pool.all().len);
            server = pool.all()[slot];
            line[1] = ' ';
            if (line[2] == 'B') return self.exchangePage(server, slot);
            if (line[2] == 'l' and self.commands[slot].lifecycle.load(.acquire) != 0)
                return error.BadGuestFrame;
            if (line[2] == 's' and self.commands[slot].stats.load(.acquire) != 0)
                return error.BadGuestFrame;
            if (line[2] == 'r' and self.commands[slot].refresh.load(.acquire))
                return error.BadGuestFrame;
            if (line[2] == 'X') {
                self.commands[slot].retire();
            }
        }
        const size = try Server.exchange(server, line, &self.response);
        // A force-remove completes on X, outside the client dispatch loop.
        if (server.drop_root) _ = try self.publishSlot(server);
        if (server.pool != null and size == 6 and std.mem.startsWith(u8, &self.response, "1 A "))
            self.response[1] = Server.slots.bank(server.index);
        if (try self.afterSlotExchange()) return 7;
        if (size != 0) {
            if (index + 1 != self.count) return error.EarlyResponse;
            return size;
        }
    }
    return error.MissingResponse;
}

fn afterSlotExchange(self: *Session) !bool {
    const pool = self.server.pool orelse return false;
    _ = try self.publishVolume();
    if (self.volume_pending or !self.server.stopping or pool.running()) return false;
    self.server.drainExec();
    @memcpy(self.response[0..7], "1 STOP\n");
    return true;
}

pub fn poll(self: *Session) !?[]const u8 {
    if (self.phase != .pending or !self.ready.isSet()) return null;
    self.ready.reset();
    self.count = 0;
    const bytes = self.response[0..try self.result];
    if (self.transfer.input_len != 0) {
        const n = self.transfer.input_len;
        @memcpy(self.stream_pages.?[0..n], self.transfer.packet[8..][0..n]);
        self.transfer.input_len = 0;
    }
    if (self.server.pool != null) {
        if (std.mem.startsWith(u8, bytes, "1 V W ")) {
            self.phase = .running;
            return bytes;
        }
        if (std.mem.startsWith(u8, bytes, "1 V ")) {
            self.phase = .volume;
            return bytes;
        }
        self.detached = true;
        self.phase = if (std.mem.eql(u8, bytes, "1 STOP\n")) .done else .running;
        return bytes;
    }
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
        self.phase = if (std.mem.eql(u8, bytes, @import("../transport/protocol.zig").Frame.done)) .done else .running;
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

fn negotiate(self: *Session, incoming: []const u8) []const u8 {
    const launch = self.phase == .opening and std.mem.eql(u8, incoming, "1 HELLO IO S G L");
    const progress = launch or (self.phase == .opening and std.mem.eql(u8, incoming, "1 HELLO IO S G"));
    if (progress) self.server.guest_progress = true;
    const secrets = progress or (self.phase == .opening and std.mem.eql(u8, incoming, "1 HELLO IO S"));
    const capable = secrets or (self.phase == .opening and std.mem.eql(u8, incoming, "1 HELLO IO"));
    if (secrets and self.stream_pages != null and self.commands[0].pages == null and self.server.pool != null) {
        @memset(self.stream_pages.?[stream_wire.capacity..], 0);
        for (&self.commands) |*commands| commands.startup_pages = self.stream_pages;
        self.server.runtime_secrets = true;
        self.server.inline_launch = launch;
    }
    const line = if (capable) incoming[0..7] else incoming;
    if (capable and self.stream_pages != null) self.server.streams = true;
    return line;
}

// Wick v1. Payload checks run on the session worker after matching the
// outstanding operation. The VM thread only classifies the frame.
fn volumeResponse(line: []const u8) bool {
    const value = std.mem.cutPrefix(u8, line, "1 V ") orelse return false;
    return std.mem.eql(u8, value, "+") or std.mem.eql(u8, value, "!") or
        std.mem.eql(u8, value, "C") or std.mem.startsWith(u8, value, "S ") or std.mem.startsWith(u8, value, "+ ");
}

test "running pool admits volume capacity and prune acknowledgements" {
    try std.testing.expect(volumeResponse("1 V S 40000 2 8888"));
    try std.testing.expect(volumeResponse("1 V + 10"));
    try std.testing.expect(!volumeResponse("1 V D data"));
    try std.testing.expect(!volumeResponse("1 V S"));
}

pub fn exchange(context: *anyopaque, incoming: []const u8, _: []u8) !usize {
    const self: *Session = @ptrCast(@alignCast(context));
    const line = self.negotiate(incoming);
    switch (self.phase) {
        .pending, .done => return error.ControlBusy,
        .volume => if (!std.mem.startsWith(u8, line, "1 V ")) return error.BadGuestFrame,
        .opening => if (!std.mem.eql(u8, line, "1 HELLO")) return error.ExpectedHello,
        .running => if (self.overlap == null) frames: {
            if (self.server.pool != null and self.server.volumes and volumeResponse(line)) break :frames;
            if (self.memory == .ready and std.mem.eql(u8, line, "1 IDLE")) {
                self.memory = .idle;
                return 0;
            }
            if (self.memory == .resuming and std.mem.eql(u8, line, "1 HOT")) {
                self.memory = .hot;
                if (self.connected) self.cpu_start = std.Io.Clock.cpu_process.now(self.io);
                return 0;
            }
            if (line.len < 7 or line[0] != '1' or
                line[3] != ' ' or line[5] != ' ') return error.BadGuestFrame;
            if (self.server.pool) |pool| {
                _ = try Server.slots.resolve(line[1], line[4], pool.all().len);
            } else if (line[1] != ' ' or line[4] != self.number) return error.BadGuestFrame;
            switch (line[2]) {
                'B' => {
                    if (!self.detached or !self.server.streams or self.count != 0) return error.BadGuestFrame;
                    const pages = self.stream_pages orelse return error.BadGuestFrame;
                    const frame = try stream_wire.Frame.decode(line[6..]);
                    self.transfer.frame = frame;
                    @memcpy(self.transfer.packet[8..][0..frame.size], pages[0..frame.size]);
                },
                'X', 'O', 'E' => {},
                'x', 'o', 'e', 'r', 's', 'l', 'h', 'i', 'P', 'g', 'n' => if (!self.detached) return error.BadGuestFrame,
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
        if (!stream and self.server.pool == null) self.detached = false;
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
        if (self.grant != null and bulk.receiver.used >= @import("../transport/binary.zig").header)
            return error.BadSize;
        return;
    }
    if (self.grant) |grant| {
        const wire = @import("../transport/binary.zig");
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
    const wire = @import("../transport/binary.zig");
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
    const ring = @import("../transport/ring.zig");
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
    const wire = @import("../transport/binary.zig");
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
    const wire = @import("../transport/binary.zig");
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
    const ring = @import("../transport/ring.zig");
    const wire = @import("../transport/binary.zig");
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
    const wire = @import("../transport/binary.zig");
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
    const wire = @import("../transport/binary.zig");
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
    session.commands[0].stop.store(4, .release);
    try std.testing.expect(try session.pollControl(false) == null);
    try std.testing.expectEqualStrings("1 K 2 3\n", (try session.pollControl(true)).?);
    try std.testing.expect(try session.pollControl(true) == null);
}

// Bounded single-producer mailboxes. Snapshot later operations first so
// acquiring them also observes the preceding start for the same slot.
const Commands = struct {
    stream_mode: stream_wire.Mode = .none,
    host_pid: bool = false,
    host_network: bool = false,
    shareable_shm: ?u32 = null,
    extraction: bool = false,
    resume_root: bool = false,
    discard: std.atomic.Value(bool) = .init(false),
    peer: ?@import("Detached.zig").PidPeer = null,
    next_id: [64]u8 = @splat(0),
    // Only the VM owner reads/writes this copy after taking a start.
    dispatched_id: [64]u8 = @splat(0),
    exec_resize: std.atomic.Value(u64) = .init(0),
    resize: std.atomic.Value(u32) = .init(0),
    wake_input: std.atomic.Value(bool) = .init(false),
    start: std.atomic.Value(u64) = .init(0),
    exec: std.atomic.Value(u8) = .init(0),
    pages: ?*Server.ring.Region = null,
    startup_pages: ?*Server.ring.Region = null,
    inline_stage: bool = false,
    startup: ?*@import("../container/runtime_secrets.zig").Packet = null,
    upload: []const u8 = &.{},
    inline_exec: @import("../transport/protocol.zig").InlineExec = .{},
    refresh: std.atomic.Value(bool) = .init(false),
    lifecycle: std.atomic.Value(u16) = .init(0),
    stats: std.atomic.Value(u8) = .init(0),
    stop: std.atomic.Value(u16) = .init(0),

    fn publish(self: *Commands, record: *Server, stopping: bool, io: std.Io) !bool {
        if (record.drop_root) {
            std.debug.assert(record.state == .empty);
            record.drop_root = false;
            self.discard.store(true, .release);
            return true;
        }
        if (record.state != .running) return false;
        var pending = false;
        if (record.start_pending) {
            record.start_pending = false;
            const ns = std.Io.Clock.real.now(io).nanoseconds;
            const timestamp = std.math.cast(u63, ns) orelse return error.InvalidHostTime;
            const publish_bit = @as(u64, @intFromBool(record.online)) << 63;
            self.resume_root = record.root_saved;
            record.root_saved = false;
            self.stream_mode = record.detached.attach.mode;
            self.peer = record.detached.namespacePeer();
            self.host_pid = record.detached.host_pid;
            self.host_network = record.detached.host_network;
            self.shareable_shm = if (record.detached.ipc_shareable) try record.detached.mount_limits.sharedAllocation() else null;
            self.extraction = record.extraction.fd >= 0;
            self.next_id = record.identity;
            // Release transfers sole packet ownership to the VM owner.
            self.inline_stage = record.inline_stage;
            self.startup = record.startup;
            record.startup = null;
            self.start.store(publish_bit | timestamp, .release);
            pending = true;
        }
        if (record.execution.stream.size) |size| {
            record.execution.stream.size = null;
            self.exec_resize.store(@as(u64, record.execution.serial) << 32 | size, .release);
            pending = true;
        }
        if (record.detached.attach.wake_input) {
            record.detached.attach.wake_input = false;
            self.wake_input.store(true, .release);
            pending = true;
        }
        if (record.detached.attach.size) |size| {
            record.detached.attach.size = null;
            self.resize.store(size, .release);
            pending = true;
        }
        if (record.detached.pending_control) {
            record.detached.pending_control = false;
            const lifecycle = @import("../transport/protocol.zig").Lifecycle;
            const code = record.detached.control;
            const sig = if (code >= lifecycle.restart) record.detached.restart_override orelse record.detached.stop_signal.number else 15;
            record.detached.restart_override = null;
            self.lifecycle.store((lifecycle.Command{ .code = code, .sig = sig }).pack(), .release);
            pending = true;
        }
        if (record.detached.stats.pending != 0) {
            self.stats.store(record.detached.stats.pending, .release);
            record.detached.stats.pending = 0;
            pending = true;
        }
        if (record.refresh == .pending and !stopping) {
            record.refresh = .sent;
            self.refresh.store(true, .release);
            pending = true;
        }
        if (record.execution.pending) {
            record.execution.pending = false;
            // The coordinator cannot publish again until this exec
            // retires. Background follow never uses shared pages.
            self.upload = &.{};
            if (self.pages != null and record.detached.project) {
                self.upload = record.workspace.?.upload;
            }
            self.inline_exec = record.execution.inline_exec;
            self.exec.store(record.execution.serial, .release);
            pending = true;
        }
        if (stopping and record.detached.stop_fd < 0) record.detached.grace = 1;
        if (record.detached.grace) |seconds| {
            record.detached.grace = null;
            const command = @import("../transport/protocol.zig").Lifecycle.Command{
                .code = seconds + 1,
                .sig = record.detached.stop_override orelse record.detached.stop_signal.number,
            };
            record.detached.stop_override = null;
            self.stop.store(command.pack(), .release);
            pending = true;
        }
        return pending;
    }

    fn retire(self: *Commands) void {
        self.refresh.store(false, .release);
        self.exec.store(0, .release);
        self.stop.store(0, .release);
        self.lifecycle.store(0, .release);
        self.stats.store(0, .release);
        self.wake_input.store(false, .release);
        self.resize.store(0, .release);
        self.exec_resize.store(0, .release);
    }

    fn startFrame(self: *const Commands, output: *[32]u8, id: u8, ns: u64, packet_pending: bool) ![]const u8 {
        const request = Request{ .mode = if (ns >> 63 != 0) .PUB else .DET, .id = id, .unix_ns = @as(u63, @truncate(ns)) };
        const n = try request.encode(output);
        if (self.stream_mode == .none and !packet_pending and !self.host_pid and !self.host_network and !self.extraction and self.shareable_shm == null) return output[0..n];
        std.debug.assert(n == 25);
        // Wick pool v1 G replaces the separator to keep PID joins within 31 bytes.
        const marker: u8 = if (self.host_network)
            (if (self.extraction) 'B' else 'N')
        else if (self.extraction) 'G' else ' ';
        output[24..26].* = .{ marker, @backingInt(self.stream_mode) };
        var end: usize = 26;
        if (packet_pending) {
            output[end] = if (self.inline_stage) 'L' else 'S';
            end += 1;
        }
        if (self.shareable_shm) |size| {
            std.debug.assert(self.peer == null and !self.host_pid);
            output[end..][0..3].* = @import("../transport/protocol.zig").StartOptions.shareable(size);
            end += 3;
        }
        if (self.host_pid) {
            std.debug.assert(self.peer == null);
            output[end] = 'H';
            end += 1;
        }
        output[end] = '\n';
        return output[0 .. end + 1];
    }

    fn take(self: *Commands, id: u8, output: *[32]u8) !?[]const u8 {
        const stopping = self.stop.load(.acquire) != 0;
        const waking = self.wake_input.load(.acquire);
        const resizing = self.resize.load(.acquire) != 0;
        const controlling = self.lifecycle.load(.acquire) != 0;
        const sampling = self.stats.load(.acquire) != 0;
        const refreshing = self.refresh.load(.acquire);
        const executing = self.exec.load(.acquire) != 0;
        // Observe start before checking discard. A new generation may
        // already be queued behind the previous generation's deletion.
        const starting = self.start.load(.acquire) != 0;
        if (self.discard.load(.acquire) and self.discard.swap(false, .acquire))
            return try std.fmt.bufPrint(output, "1 D {c}\n", .{id});
        if (starting) {
            const packet_pending = self.startup != null;
            if (self.startup) |packet| {
                if (!packet.publish(self.startup_pages.?, id)) return null;
                packet.destroy();
                self.startup = null;
            }
            self.dispatched_id = self.next_id;
            const ns = self.start.swap(0, .acquire);
            if (self.resume_root) {
                std.debug.assert(!packet_pending and self.peer == null);
                const mode = @backingInt(self.stream_mode);
                return try std.fmt.bufPrint(output, "1 U {c} {c} {d}\n", .{ id, mode, ns >> 63 });
            }
            return try self.startFrame(output, id, ns, packet_pending);
        }
        if (waking and self.wake_input.swap(false, .acquire))
            return try std.fmt.bufPrint(output, "1 I {c}\n", .{id});
        if (resizing) {
            const size = self.resize.swap(0, .acquire);
            if (size != 0) return try std.fmt.bufPrint(output, "1 W {c} {x}\n", .{ id, size });
        }
        if (executing) {
            const serial = self.exec.swap(0, .acquire);
            if (serial != 0) {
                if (self.upload.len == 0)
                    return try std.fmt.bufPrint(output, "1 J {c} {x:0>2}{s}{s}\n", .{ id, serial, if (self.inline_exec.detached) "D" else "", self.inline_exec.suffix() });
                const pages = self.pages.?;
                std.debug.assert(self.upload.len <= @import("../workspace/disk_wire.zig").payload_max);
                std.mem.writeInt(u32, pages[0..4], @intCast(self.upload.len), .little);
                @memcpy(pages[4..][0..self.upload.len], self.upload);
                return try std.fmt.bufPrint(output, "1 M {c} {x:0>2}{s}{s}\n", .{ id, serial, if (self.inline_exec.detached) "D" else "", self.inline_exec.suffix() });
            }
        }
        if (self.exec_resize.load(.acquire) != 0) {
            const size = self.exec_resize.swap(0, .acquire);
            if (size != 0) return try std.fmt.bufPrint(output, "1 W {c} {x:0>10}\n", .{ id, size });
        }
        if (controlling) {
            const code = self.lifecycle.swap(0, .acquire);
            if (code != 0) return try @import("../transport/protocol.zig").Lifecycle.Command.frame(code, output, 'L', id);
        }
        if (sampling) {
            const n = self.stats.swap(0, .acquire);
            if (n != 0) return try std.fmt.bufPrint(output, "1 S {c} {d}\n", .{ id, n });
        }
        if (refreshing and self.refresh.swap(false, .acquire))
            return try std.fmt.bufPrint(output, "1 R {c}\n", .{id});
        if (stopping) {
            const seconds = self.stop.swap(0, .acquire);
            if (seconds != 0) return try @import("../transport/protocol.zig").Lifecycle.Command.frame(seconds, output, 'K', id);
        }
        return null;
    }
};

test "release precedes slot reuse and resume skips fresh launch" {
    const t = std.testing;
    var record = Server{ .listener = -1, .drop_root = true };
    var commands = Commands{};
    var frame: [32]u8 = undefined;
    try t.expect(try commands.publish(&record, false, t.io));
    record.state = .running;
    record.start_pending = true;
    try t.expect(try commands.publish(&record, false, t.io));
    try t.expectEqualStrings("1 D 1\n", (try commands.take('1', &frame)).?);
    const launch = try Request.decode((try commands.take('1', &frame)).?);
    try t.expect(launch.mode == .DET and launch.id == '1');

    record.root_saved = true;
    record.start_pending = true;
    record.detached.attach.mode = .logs;
    try t.expect(try commands.publish(&record, false, t.io));
    try t.expectEqualStrings("1 U 1 5 0\n", (try commands.take('1', &frame)).?);
    try t.expect(!record.root_saved and try commands.take('1', &frame) == null);
}

test "pair commands preserve start before exec and stop across backpressure" {
    const t = std.testing;
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var primary = Server{ .listener = -1, .state = .running };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &primary, 2);
    defer pool.deinit(t.allocator);
    const peer = pool.records[1];
    peer.state = .running;
    peer.start_pending = true;
    var session = Session{
        .io = t.io,
        .server = &primary,
        .context = &primary,
        .wake = Wake.notify,
        .phase = .running,
        .detached = true,
        .notify = .{ 0, -1 },
    };
    peer.execution.pending = true;
    peer.execution.serial = 7;
    peer.detached.grace = 0;
    try t.expect(try session.publishSlot(peer));
    try t.expect(!try session.publishSlot(peer));
    try t.expect(try session.pollControl(false) == null);
    const launch = try Request.decode((try session.pollControl(true)).?);
    try t.expect(launch.mode == .DET and launch.id == '2' and launch.unix_ns != null);
    try t.expectEqualStrings("1 J 2 07\n", (try session.pollControl(true)).?);
    try t.expectEqualStrings("1 K 2 0\n", (try session.pollControl(true)).?);
    try t.expect(try session.pollControl(true) == null);
    peer.online = true;
    peer.start_pending = true;
    try t.expect(try session.publishSlot(peer));
    const published = try Request.decode((try session.pollControl(true)).?);
    try t.expect(published.mode == .PUB and published.id == '2' and published.unix_ns != null);
    try t.expectError(error.UnknownService, exchange(&session, "1 X 0 0", &.{}));
    try t.expectError(error.UnknownService, exchange(&session, "1 o 3 01 fa", &.{}));
    try t.expect(session.phase == .running and session.count == 0);
}

test "pair exit acknowledges only the exiting slot and retires its unsent controls" {
    const t = std.testing;
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var primary = Server{ .listener = -1, .state = .running, .number = '1' };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &primary, 2);
    defer pool.deinit(t.allocator);
    const peer = pool.records[1];
    peer.state = .running;
    peer.number = '2';
    peer.detached.enabled = true;
    var session = Session{
        .io = t.io,
        .server = &primary,
        .context = &primary,
        .wake = Wake.notify,
        .count = 1,
    };
    session.commands[0].stop.store(1, .release);
    session.commands[1].exec.store(5, .release);
    session.commands[1].stop.store(2, .release);
    const line = "1 X 2 17";
    @memcpy(session.frames[0][0..line.len], line);
    session.lengths[0] = line.len;
    const size = try session.process();
    try t.expectEqualStrings("1 A 2\n", session.response[0..size]);
    try t.expect(peer.state == .exited and peer.exit_code == 17);
    try t.expect(primary.state == .running);
    try t.expect(try session.commands[1].take('2', &session.signal_frame) == null);
    try t.expectEqualStrings("1 K 1 0\n", (try session.commands[0].take('1', &session.signal_frame)).?);
    try t.expectError(error.BadGuestFrame, session.process());
}

test "pair volume scan precedes service starts and failed create only cancels its slot" {
    const t = std.testing;
    const Harness = struct {
        fn wake(_: *anyopaque) void {}
        fn frame(session: *Session, line: []const u8) ![]const u8 {
            @memcpy(session.frames[0][0..line.len], line);
            session.lengths[0] = line.len;
            return session.response[0..try session.process()];
        }
    };
    var primary = Server{ .listener = -1, .volumes = true };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &primary, 2);
    defer pool.deinit(t.allocator);
    const peer = pool.records[1];

    var session = Session{
        .io = t.io,
        .server = &primary,
        .context = &primary,
        .wake = Harness.wake,
        .count = 1,
        .notify = .{ 0, -1 },
    };
    try t.expectEqualStrings("1 V L\n", try Harness.frame(&session, "1 HELLO"));
    try t.expectEqualStrings("1 V L\n", try Harness.frame(&session, "1 V saved"));
    try t.expectEqualStrings("1 PAIR\n", try Harness.frame(&session, "1 V -"));
    primary.state = .running;
    peer.state = .created;
    const catalog = &primary.volume_store;
    try t.expect(try catalog.mountAll(-1, &.{
        .{ .name = "fresh", .target = "/data" },
        .{ .name = "another", .target = "/cache" },
        .{ .name = "fresh", .target = "/alias" },
    }));
    catalog.slot_index = 1;
    session.phase = .running;
    session.detached = true;
    session.volume_pending = true;
    session.volume_len.store(try catalog.command(&session.volume_command), .release);
    try t.expectError(error.UnexpectedVolumeReply, Harness.frame(&session, "1 V +"));
    try t.expect(try session.pollControl(false) == null);
    try t.expectEqualStrings("1 V C another\n", (try session.pollControl(true)).?);
    try t.expectEqualStrings("1 A V\n", try Harness.frame(&session, "1 V +"));
    try t.expect(peer.state == .created and session.volume_pending);
    try t.expectEqualStrings("1 V C fresh\n", (try session.pollControl(true)).?);
    try t.expect(try session.pollControl(true) == null);
    try t.expectEqualStrings("1 A V\n", try Harness.frame(&session, "1 V !"));
    try t.expect(primary.state == .running and peer.state == .empty);
    try t.expect(catalog.slot_index == 0 and catalog.count == 2 and !session.volume_pending);
    try t.expectError(error.UnexpectedVolumeReply, Harness.frame(&session, "1 V +"));
}

test "refresh is acknowledged once, independently of exec and retired with the slot" {
    const t = std.testing;
    var slot = Server{ .listener = -1, .index = 1, .state = .running, .number = '2' };
    slot.refresh = .pending;
    var commands = Commands{};
    var output: [32]u8 = undefined;
    try t.expect(try commands.publish(&slot, false, t.io));
    try t.expect(!try commands.publish(&slot, false, t.io));
    try t.expectEqualStrings("1 R 2\n", (try commands.take('2', &output)).?);
    try t.expect(try commands.take('2', &output) == null);
    try t.expectError(error.BadGuestFrame, Server.exchange(&slot, "1 r 2 ++", &output));
    const size = try Server.exchange(&slot, "1 r 2 +", &output);
    try t.expectEqualStrings("1 A 2\n", output[0..size]);
    try t.expectError(error.BadGuestFrame, Server.exchange(&slot, "1 r 2 +", &output));
    slot.refresh = .pending;
    try t.expect(try commands.publish(&slot, false, t.io));
    commands.retire();
    try t.expect(try commands.take('2', &output) == null);
}

test "workspace pages are populated only when delivering a live exec" {
    const t = std.testing;
    var pages: Server.ring.Region = @splat(0);
    var commands = Commands{ .pages = &pages, .upload = "abc" };
    var output: [32]u8 = undefined;
    commands.exec.store(1, .release);
    commands.retire();
    try t.expect(try commands.take('1', &output) == null);
    try t.expectEqual(0, pages[0]);
    commands.exec.store(2, .release);
    try t.expectEqualStrings("1 M 1 02\n", (try commands.take('1', &output)).?);
    try t.expectEqualStrings("\x03\x00\x00\x00abc", pages[0..7]);
    commands.inline_exec = try @import("../transport/protocol.zig").InlineExec.decode(" echo ok");
    commands.exec.store(3, .release);
    try t.expectEqualStrings("1 M 1 03 echo ok\n", (try commands.take('1', &output)).?);
    commands.inline_exec.detached = true;
    commands.exec.store(4, .release);
    try t.expectEqualStrings("1 M 1 04D echo ok\n", (try commands.take('1', &output)).?);
    try t.expect(try commands.take('1', &output) == null);
}

test "one-slot session ignores inactive mailboxes and rejects out-of-pool replies" {
    const t = std.testing;
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var server = Server{ .listener = -1 };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    var session = Session{
        .io = t.io,
        .server = &server,
        .context = &server,
        .wake = Wake.notify,
        .count = 1,
        .notify = .{ 0, -1 },
    };
    const hello = "1 HELLO";
    @memcpy(session.frames[0][0..hello.len], hello);
    session.lengths[0] = hello.len;
    const size = try session.process();
    try t.expectEqualStrings("1 PAIR 1\n", session.response[0..size]);
    session.phase = .running;
    session.detached = true;
    session.count = 0;
    session.commands[1].stop.store(1, .release);
    try t.expect(try session.pollControl(true) == null);
    try t.expectError(error.UnknownService, exchange(&session, "1 X 2 0", &.{}));
    try t.expect(session.phase == .running and session.count == 0);
    try t.expectEqual(1, session.commands[1].stop.load(.acquire));
}

test "stats controls deliver once and retire before slot reuse" {
    const t = std.testing;
    var slot = Server{ .listener = -1, .state = .running, .number = '1' };
    var commands = Commands{};
    var output: [32]u8 = undefined;
    try t.expectError(error.BadGuestFrame, Server.exchange(&slot, "1 s 1 !", &output));
    slot.detached.stats.pending = 2;
    try t.expect(try commands.publish(&slot, false, t.io));
    try t.expect(!try commands.publish(&slot, false, t.io));
    try t.expectEqualStrings("1 S 1 2\n", (try commands.take('1', &output)).?);
    try t.expect(try commands.take('1', &output) == null);
    slot.detached.stats.pending = 1;
    try t.expect(try commands.publish(&slot, false, t.io));
    commands.retire();
    try t.expect(try commands.take('1', &output) == null);
}

test "ready words span the pool and skip retired commands under backpressure" {
    const t = std.testing;
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var primary = Server{ .listener = -1 };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &primary, Server.slots.max);
    defer pool.deinit(t.allocator);
    var session = Session{
        .io = t.io,
        .server = &primary,
        .context = &primary,
        .wake = Wake.notify,
        .phase = .running,
        .detached = true,
        .notify = .{ 0, -1 },
    };
    for ([_]usize{ 999, 128, 127, 64, 63, 62 }) |index| {
        const record = pool.records[index];
        record.state = .running;
        record.detached.grace = 0;
        try t.expect(try session.publishSlot(record));
    }
    session.commands[62].retire();
    try t.expect(try session.pollControl(false) == null);
    for ([_]usize{ 63, 64, 127, 128, 999 }) |index| {
        var expected = "1 K ? 0\n".*;
        expected[1] = Server.slots.bank(index);
        expected[4] = Server.slots.id(index);
        try t.expectEqualStrings(&expected, (try session.pollControl(true)).?);
    }
    try t.expect(try session.pollControl(true) == null);
}

test "lifecycle changes state only on acknowledgement and retires on exit" {
    const t = std.testing;
    var slot = Server{ .listener = -1, .state = .running, .number = '2' };
    var commands = Commands{};
    var output: [32]u8 = undefined;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer Server.close(pair[1]);
    defer Server.close(slot.detached.control_fd);
    slot.detached.control_fd = pair[0];
    slot.detached.control = @import("../transport/protocol.zig").Lifecycle.pause;
    slot.detached.pending_control = true;
    try t.expect(slot.detached.blocksExec() and !slot.detached.paused);
    try t.expectError(error.BadGuestFrame, Server.exchange(&slot, "1 l 2 +", &output));
    try t.expect(try commands.publish(&slot, false, t.io));
    try t.expectEqualStrings("1 L 2 32\n", (try commands.take('2', &output)).?);
    try t.expectError(error.BadGuestFrame, Server.exchange(&slot, "1 l 2 ++", &output));
    const size = try Server.exchange(&slot, "1 l 2 +", &output);
    try t.expectEqualStrings("1 A 2\n", output[0..size]);
    try t.expect(slot.detached.paused and slot.detached.control_fd == -1);
    try t.expectError(error.BadGuestFrame, Server.exchange(&slot, "1 l 2 +", &output));
    slot.detached.control = @import("../transport/protocol.zig").Lifecycle.unpause;
    slot.detached.pending_control = true;
    try t.expect(try commands.publish(&slot, false, t.io));
    commands.retire();
    slot.markExited(137);
    try t.expect(!slot.detached.paused);
    try t.expect(try commands.take('2', &output) == null);
}

test "launch packets require negotiated PIPE space and transfer once before restart" {
    const t = std.testing;
    const Packet = @import("../container/runtime_secrets.zig").Packet;
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var primary = Server{ .listener = -1 };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &primary, 2);
    defer pool.deinit(t.allocator);
    var pages: Server.ring.Region = @splat(0);
    var session = Session{ .io = t.io, .server = &primary, .context = &primary, .wake = Wake.notify };
    try t.expectEqualStrings("1 HELLO", session.negotiate("1 HELLO IO S G L"));
    try t.expect(!primary.inline_launch);
    session.stream_pages = &pages;
    try t.expectEqualStrings("1 HELLO", session.negotiate("1 HELLO IO S G"));
    try t.expect(primary.runtime_secrets and !primary.inline_launch);
    try t.expectEqualStrings("1 HELLO", session.negotiate("1 HELLO IO S G L"));
    try t.expect(primary.inline_launch);

    const record = pool.records[1];
    record.state = .running;
    record.staged = true;
    record.inline_stage = true;
    record.start_pending = true;
    record.startup = try std.heap.page_allocator.create(Packet);
    defer record.clearStage();
    record.startup.?.len = 2;
    record.startup.?.bytes[0..2].* = "{}".*;
    const command = &session.commands[1];
    defer if (command.startup) |pending| pending.destroy();
    var frame: [32]u8 = undefined;
    try t.expect(try command.publish(record, false, t.io));
    try t.expect(record.startup == null);
    try t.expectEqualStrings(" 0L\n", (try command.take('2', &frame)).?[24..]);
    var bytes: [2]u8 = undefined;
    try t.expectError(error.InvalidSecretPacket, Packet.receive(bytes[0..1], &pages, '2'));
    try t.expectEqual(2, try Packet.receive(&bytes, &pages, '2'));
    try t.expectEqualStrings("{}", &bytes);
    try t.expectError(error.InvalidSecretSlot, Packet.receive(&bytes, &pages, '2'));
    record.root_saved = true;
    record.start_pending = true;
    try t.expect(try command.publish(record, false, t.io));
    try t.expectEqualStrings("1 U 2 0 0\n", (try command.take('2', &frame)).?);
    record.clearStage();
    try t.expect(!record.staged and !record.inline_stage);
}

test "a busy PIPE secret grant keeps a banked log-only start pending" {
    const t = std.testing;
    const Packet = @import("../container/runtime_secrets.zig").Packet;
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    const index = Server.slots.bank_size;
    var primary = Server{ .listener = -1 };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &primary, index + 1);
    defer pool.deinit(t.allocator);
    var session = Session{
        .io = t.io,
        .server = &primary,
        .context = &primary,
        .wake = Wake.notify,
        .phase = .running,
        .detached = true,
        .notify = .{ 0, -1 },
    };
    var pages: Server.ring.Region = @splat(0);
    var first = Packet{};
    try first.append(.{ .target = "key", .value = "first" });
    try t.expect(first.publish(&pages, '1'));
    const record = pool.records[index];
    record.state = .running;
    record.start_pending = true;
    record.detached.attach.mode = .logs;
    record.startup = try std.heap.page_allocator.create(Packet);
    record.startup.?.* = .{};
    try record.startup.?.append(.{ .target = "key", .value = "second" });
    const command = &session.commands[index];
    command.startup_pages = &pages;
    defer if (command.startup) |pending| pending.destroy();
    try t.expect(try session.publishSlot(record));
    try t.expect(try session.pollControl(true) == null);
    var received = Packet{};
    try received.consume(&pages, '1');
    const frame = (try session.pollControl(true)).?;
    try t.expectEqual(Server.slots.bank(index), frame[1]);
    try t.expectEqualStrings(" 5S\n", frame[24..]);
    try received.consume(&pages, Server.slots.id(index));
    var entries: [@import("../container/runtime_secrets.zig").limit]@import("../container/runtime_secrets.zig").Entry = undefined;
    try t.expectEqualStrings("second", (try received.parse(&entries))[0].value);
    try t.expect(try session.pollControl(true) == null);
}

test "dispatch a banked PID owner first and reject stale slot reuse" {
    const t = std.testing;
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    const index = Server.slots.bank_size;
    var primary = Server{ .listener = -1 };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &primary, index + 1);
    defer pool.deinit(t.allocator);
    var session = Session{
        .io = t.io,
        .server = &primary,
        .context = &primary,
        .wake = Wake.notify,
        .phase = .running,
        .detached = true,
        .notify = .{ 0, -1 },
    };
    const owner = pool.records[index];
    owner.state = .running;
    owner.identity = @splat('a');
    owner.start_pending = true;
    primary.state = .running;
    primary.start_pending = true;
    primary.detached.pid_peer = .{ .index = index, .id = owner.identity };
    try t.expect(try session.publishSlot(&primary));
    try t.expect(try session.publishSlot(owner));
    const first = (try session.pollControl(true)).?;
    try t.expectEqual(Server.slots.bank(index), first[1]);
    const second = (try session.pollControl(true)).?;
    try t.expectEqualStrings(" 0P11\n", second[24..]);
    try t.expect(try session.pollControl(true) == null);

    primary.detached.network_peer = .{ .index = index, .id = owner.identity, .kind = .network };
    primary.detached.pid_peer = null;
    primary.start_pending = true;
    try t.expect(try session.publishSlot(&primary));
    try t.expectEqualStrings(" 0N11\n", (try session.pollControl(true)).?[24..]);

    owner.identity = @splat('b');
    owner.start_pending = true;
    try t.expect(try session.publishSlot(owner));
    _ = (try session.pollControl(true)).?;
    primary.start_pending = true;
    primary.detached.attach.mode = .logs;
    try t.expect(try session.publishSlot(&primary));
    const stale = (try session.pollControl(true)).?;
    try t.expectEqualStrings(" 5N 1\n", stale[24..]);
    primary.detached.ipc_peer = primary.detached.network_peer;
    primary.detached.ipc_peer.?.kind = .ipc;
    primary.detached.network_peer = null;
    primary.start_pending = true;
    try t.expect(try session.publishSlot(&primary));
    try t.expectEqualStrings(" 5I 1\n", (try session.pollControl(true)).?[24..]);
    primary.detached.pid_peer = primary.detached.ipc_peer;
    primary.detached.ipc_peer = null;
    primary.detached.pid_peer.?.kind = .pid;
    primary.start_pending = true;
    try t.expect(try session.publishSlot(&primary));
    try t.expectEqualStrings(" 5P 1\n", (try session.pollControl(true)).?[24..]);
}

test "exec resize includes the serial and consumes the pending size once" {
    var commands: Commands = .{};
    var out: [32]u8 = undefined;
    commands.exec_resize.store(0x07_001f_0061, .release);
    try std.testing.expectEqualStrings("1 W 1 07001f0061\n", (try commands.take('1', &out)).?);
    try std.testing.expect(try commands.take('1', &out) == null);
}

test "force remove with volumes waits for guest exit and volume acknowledgement" {
    const t = std.testing;
    const Harness = struct {
        fn wake(_: *anyopaque) void {}
        fn frame(session: *Session, line: []const u8) ![]const u8 {
            @memcpy(session.frames[0][0..line.len], line);
            session.lengths[0] = line.len;
            return session.response[0..try session.process()];
        }
    };
    var primary = Server{ .listener = -1, .volumes = true };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &primary, 2);
    defer pool.deinit(t.allocator);
    const catalog = &primary.volume_store;
    defer catalog.clear();
    catalog.begin();
    const wire = @import("../volumes/volume_wire.zig");
    const tags = "{\"com.docker.volume.anonymous\":\"\"}";
    var offset: usize = 0;
    while (offset < tags.len) : (offset += wire.chunk) {
        var encoded: [24]u8 = undefined;
        var message: [26]u8 = undefined;
        const text = wire.encode(tags[offset..], &encoded);
        try catalog.reply(&primary, try std.fmt.bufPrint(&message, "T {s}", .{text}));
    }
    try catalog.reply(&primary, "private");
    try catalog.reply(&primary, "-");
    const peer = pool.records[1];
    peer.state = .running;
    peer.number = '2';
    peer.detached = try @import("Detached.zig").init("/containers/create?name=app", "alpine");
    peer.detached.enabled = true;
    peer.detached.setMounts(&.{.{ .name = "private", .target = "/data" }});
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer Server.close(pair[1]);
    try primary.handle(pair[0], .{
        .method = "DELETE",
        .path = "/containers/app?force=1&v=1",
        .body = "",
    });
    try t.expectEqual(.remove_wait, catalog.op);
    try t.expectEqual(pair[0], peer.detached.stop_fd);
    var session = Session{
        .io = t.io,
        .server = &primary,
        .context = &primary,
        .wake = Harness.wake,
        .count = 1,
        .notify = .{ 0, -1 },
        .phase = .running,
        .detached = true,
    };
    try t.expect(!try session.publishVolume());
    try t.expectEqualStrings("1 A 2\n", try Harness.frame(&session, "1 X 2 137"));
    try t.expectEqual(.empty, peer.state);
    try t.expectEqual(-1, peer.detached.stop_fd);
    try t.expectEqual(pair[0], catalog.fd);
    var response: [512]u8 = undefined;
    try t.expect(c.recv(pair[1], &response, response.len, c.MSG_DONTWAIT) < 0);
    try t.expectEqualStrings("1 V D private\n", (try session.pollControl(true)).?);
    try t.expectEqualStrings("1 A V\n", try Harness.frame(&session, "1 V +"));
    const size = c.read(pair[1], &response, response.len);
    try t.expect(size >= 12);
    try t.expectEqualStrings("204", response[9..12]);
    try t.expectEqual(0, catalog.count);
    try t.expectEqual(.idle, catalog.op);
}

test "pipe input wake follows startup and retires with its generation" {
    const t = std.testing;
    var record = Server{ .listener = -1, .state = .running, .start_pending = true };
    var commands = Commands{};
    var frame: [32]u8 = undefined;
    record.detached.attach.mode = .logs_open;
    record.detached.attach.wake_input = true;
    try t.expect(try commands.publish(&record, false, t.io));
    try t.expect(!try commands.publish(&record, false, t.io));
    try t.expect(std.mem.startsWith(u8, (try commands.take('1', &frame)).?, "1 DET "));
    try t.expectEqualStrings("1 I 1\n", (try commands.take('1', &frame)).?);
    try t.expect(try commands.take('1', &frame) == null);
    record.detached.attach.wake_input = true;
    try t.expect(try commands.publish(&record, false, t.io));
    commands.retire();
    try t.expect(try commands.take('1', &frame) == null);
}
