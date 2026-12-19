// libxev 451a2bc0 src/backend/kqueue.zig, ReadBuffer.slice and Loop.run.
// The pool worker owns every completion and partial request. Callbacks only
// record readiness. Dispatch happens after run returns, before reusing a slot.
const HostLoop = @This();
const std = @import("std");
const c = @import("c");
const xev = @import("xev").Kqueue;
const Server = @import("server.zig");
const idle_ms = 15_000;
const min_clients = 8;
const Readers = std.StaticBitSet(Server.slots.max);

loop: xev.Loop,
cancel: Watch = .{},
guest: Watch = .{ .persistent = true },
shutdown: Watch = .{},
listener: Watch = .{},
clients: []Client = &.{},
ready: Readers = .empty,
occupied: Readers = .empty,

preparations: [@import("compose/wire.zig").parallel_max]Preparation = @splat(.{}),
follow: Follow = .{},
timer: xev.Completion = .{},
timer_armed: bool = false,
log_timer: xev.Completion = .{},
log_armed: bool = false,

const Watch = struct {
    completion: xev.Completion = .{},
    ready: bool = false,
    persistent: bool = false,
    bytes: usize = 0,
    readers: ?*Readers = null,
    index: usize = 0,

    fn arm(self: *Watch, loop: *xev.Loop, fd: i32, buffer: []u8) void {
        std.debug.assert(fd >= 0);
        self.ready = false;
        self.completion = .{
            .op = .{ .read = .{ .fd = fd, .buffer = .{ .slice = buffer } } },
            .userdata = self,
            .callback = complete,
        };
        loop.add(&self.completion);
    }

    fn complete(ctx: ?*anyopaque, _: *xev.Loop, _: *xev.Completion, result: xev.Result) xev.CallbackAction {
        const self: *Watch = @ptrCast(@alignCast(ctx.?));
        self.bytes = result.read catch 0;
        self.ready = true;
        if (self.readers) |bits| bits.set(self.index);
        return if (self.persistent) .rearm else .disarm;
    }
};

// Keep an event unread during a scan or guest apply. An edit that
// crosses either boundary then schedules exactly one more pass.
const Follow = struct {
    event: Watch = .{},
    completion: Watch = .{},
    byte: [1]u8 = undefined,
    signal: [2]i32 = .{ -1, -1 },
    worker: ?std.Thread = null,
    result: anyerror!void = {},
    scans: usize = 0,

    fn run(self: *Follow, ws: *Server.Workspace) void {
        defer Server.close(self.signal[1]);
        ws.trace("worker");
        for (0..3) |attempt| {
            const result = if (attempt == 0) ws.follow() else ws.publish();
            result catch |err| {
                if (attempt < 2 and (err == error.WorkspaceChanging or err == error.OpenEntry))
                    continue;
                self.result = err;
                return;
            };
            ws.trace("published");
            self.result = {};
            return;
        }
        unreachable;
    }

    fn join(self: *Follow) void {
        self.worker.?.join();
        self.worker = null;
        Server.close(self.signal[0]);
        self.completion.ready = false;
    }

    fn active(server: *Server) ?*Server {
        for (server.pool.?.all()) |slot| {
            if (slot.state == .running and slot.detached.project) return slot;
        }
        return null;
    }

    fn step(self: *Follow, loop: *xev.Loop, server: *Server) !bool {
        const ws = server.workspace orelse return false;
        if (ws.events[0] < 0) return false;
        if (self.completion.ready) {
            // The atomic stage can be prepared during the previous apply.
            // Keep a single guest refresh in flight until its acknowledgement.
            if (active(server)) |target| {
                if (target.refresh != .idle) return false;
            }
            self.join();
            self.event.arm(loop, ws.events[0], &self.byte);
            self.result catch |err| {
                std.log.warn("background workspace scan failed: {s}", .{@errorName(err)});
                return false;
            };
            const target = active(server) orelse return false;
            std.debug.assert(target.refresh == .idle);
            ws.trace("dispatch");
            target.refresh = .pending;
            server.pool.?.dirty.set(target.index);
            return true;
        }
        if (!self.event.ready) return false;
        if (self.event.bytes != 1) return error.WorkspaceFeed;
        // Retain a wake across startup until the project has a live owner.
        if (active(server) == null) return false;
        self.event.ready = false;
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &self.signal) != 0)
            return error.SocketPairFailed;
        errdefer for (self.signal) |fd| Server.close(fd);
        self.worker = try std.Thread.spawn(.{}, run, .{ self, ws });
        self.scans += 1;
        self.completion.arm(loop, self.signal[0], &self.byte);
        return false;
    }
};

// One writer per base. Followers keep their own requests. A scan borrows
// the coordinator until join. Client and slot state stay on the lifecycle
// worker. Teardown joins before closing the directory descriptors.
const Preparation = struct {
    const image = @import("image.zig");
    thread: ?std.Thread = null,
    leader: ?*Preparation = null,
    target: *Server = undefined,
    store: image.Store = undefined,
    dir: std.Io.Dir = undefined,
    cache: image.Prepared = .{},
    digest: ?image.Digest = null,
    result: anyerror!void = {},
    signal: [2]i32 = .{ -1, -1 },
    watch: Watch = .{},
    byte: [1]u8 = undefined,
    buffer: [32768]u8 = undefined,
    count: usize = 0,

    fn run(self: *Preparation) void {
        self.result = if (self.digest) |digest|
            self.store.prepare(self.dir, digest, &self.cache)
        else
            self.target.workspace.?.publish();
        Server.close(self.signal[1]); // EOF wakes the one-shot read.
    }

    fn start(self: *Preparation, host: *HostLoop, target: *Server, bytes: []const u8) !void {
        std.debug.assert(self.thread == null);
        if (target.preparation.?.digest != null) std.debug.assert(target.state == .empty);
        self.target = target;
        self.store = target.image_store.?;
        self.dir = target.image_stage.?;
        self.cache = target.imageBase().*;
        self.digest = target.preparation.?.digest;
        @memcpy(self.buffer[0..bytes.len], bytes);
        self.count = bytes.len;
        if (self.digest) |digest| {
            for (&host.preparations) |*other| {
                if (other.thread == null) continue;
                if (other.target.base_index != target.base_index) continue;
                std.debug.assert(std.mem.eql(u8, &digest, &other.digest.?));
                self.leader = other;
                return;
            }
        }
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &self.signal) != 0) return error.SocketPairFailed;
        errdefer for (self.signal) |fd| Server.close(fd);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.watch.arm(&host.loop, self.signal[0], &self.byte);
    }

    fn finish(self: *Preparation, host: *HostLoop, cancelled: bool) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
        Server.close(self.signal[0]);
        self.watch.ready = false;
        const target = self.target;
        if (self.digest != null) target.imageBase().* = self.cache;
        self.complete(cancelled);
        for (&host.preparations) |*other| {
            if (other.leader != self) continue;
            other.leader = null;
            other.result = self.result;
            other.complete(cancelled);
        }
    }

    fn complete(self: *Preparation, cancelled: bool) void {
        const target = self.target;
        const server = target.primary();
        const fd = target.preparation.?.fd;
        defer server.releaseClient(fd);
        defer target.preparation = null;
        if (cancelled) return;
        if (self.digest == null) {
            self.result catch |err| {
                std.log.warn("workspace scan failed: {s}", .{@errorName(err)});
                Server.respond(fd, "409 Conflict", "{}") catch {};
                return;
            };
            const request = Server.Request.parse(&self.buffer, self.count) catch unreachable;
            server.dispatch(fd, request.?) catch {};
            return;
        }
        self.result catch |err| {
            std.log.warn("image preparation failed: {s}", .{@errorName(err)});
            Server.respond(fd, "400 Bad Request", "{\"message\":\"image preparation failed\"}") catch {};
            return;
        };
        const req = Server.Request.parse(&self.buffer, self.count) catch unreachable;
        target.resumeCreate(req.?) catch |err| {
            if (err != error.ClientDisconnected)
                Server.respond(fd, "400 Bad Request", "{\"message\":\"image create failed\"}") catch {};
        };
    }
};

const Client = struct {
    watch: Watch = .{},
    fd: i32 = -1,
    count: usize = 0,
    deadline_ms: i64 = 0,
    buffer: [32768]u8 = undefined,

    fn read(self: *Client, loop: *xev.Loop) void {
        std.debug.assert(self.count < self.buffer.len);
        self.deadline_ms = loop.now() +| idle_ms;
        self.watch.arm(loop, self.fd, self.buffer[self.count..]);
    }

    fn handle(self: *Client, loop: *xev.Loop, server: *Server) !void {
        const fd = self.fd;
        self.fd = -1;
        self.watch.ready = false;
        defer if (self.fd < 0) server.releaseClient(fd);
        if (self.watch.bytes == 0 or self.deadline_ms == 0) return;
        self.count += self.watch.bytes;
        const request = Server.Request.parse(&self.buffer, self.count) catch return;
        if (request) |req| return server.dispatch(fd, req);
        if (self.count == self.buffer.len) return;
        self.fd = fd;
        self.read(loop);
    }
};

pub fn create(server: *Server, notify: i32) !*HostLoop {
    const self = try std.heap.page_allocator.create(HostLoop);
    errdefer std.heap.page_allocator.destroy(self);
    // A multi-container Docker command may connect every slot before
    // sending its first complete request. Keep read buffers stable until join.
    const capacity = @max(min_clients, server.pool.?.all().len);
    const clients = try std.heap.page_allocator.alloc(Client, capacity);
    errdefer std.heap.page_allocator.free(clients);
    @memset(clients, .{});
    self.* = .{ .loop = try xev.Loop.init(.{}), .clients = clients };
    for (clients, 0..) |*client, i| {
        client.watch.readers = &self.ready;
        client.watch.index = i;
    }
    if (server.workspace) |ws| {
        if (ws.events[0] >= 0) self.follow.event.arm(&self.loop, ws.events[0], &self.follow.byte);
    }
    self.cancel.arm(&self.loop, server.cancel, &.{});
    self.guest.arm(&self.loop, notify, &.{});
    self.shutdown.arm(&self.loop, server.shutdown_fd, &.{});
    self.listener.arm(&self.loop, server.listener, &.{});
    return self;
}

pub fn destroy(self: *HostLoop) void {
    // No pool or in-flight callbacks after the session worker joins.
    self.loop.deinit();
    if (self.follow.worker != null) self.follow.join();
    if (self.follow.scans != 0) std.log.info("workspace scans={d}", .{self.follow.scans});
    for (&self.preparations) |*job| job.finish(self, true);
    for (self.clients) |*client| Server.close(client.fd);
    std.heap.page_allocator.free(self.clients);
    std.heap.page_allocator.destroy(self);
}

fn expired(ctx: ?*anyopaque, _: *xev.Loop, _: *xev.Completion, _: xev.Result) xev.CallbackAction {
    const self: *HostLoop = @ptrCast(@alignCast(ctx.?));
    self.timer_armed = false;
    return .disarm;
}

fn deadlines(self: *HostLoop) !void {
    if (self.timer_armed) return;
    var delay: ?u64 = null;
    const now = self.loop.now();
    var readers = self.occupied.iterator(.{});
    while (readers.next()) |i| {
        const client = &self.clients[i];
        if (client.fd < 0 or client.deadline_ms == 0) continue;
        if (client.deadline_ms <= now) {
            // Wake the pending read with EOF. Keep its fd and storage until
            // libxev has disarmed the completion, even on timeout.
            client.deadline_ms = 0;
            if (c.shutdown(client.fd, c.SHUT_RDWR) != 0 and std.c._errno().* != c.ENOTCONN)
                return error.ClientShutdown;
            continue;
        }
        const ms: u64 = @intCast(client.deadline_ms - now);
        delay = @min(delay orelse ms, ms);
    }
    if (delay) |ms| {
        self.loop.timer(&self.timer, ms, self, expired);
        self.timer_armed = true;
    }
}

fn logExpired(ctx: ?*anyopaque, _: *xev.Loop, _: *xev.Completion, _: xev.Result) xev.CallbackAction {
    const self: *HostLoop = @ptrCast(@alignCast(ctx.?));
    self.log_armed = false;
    return .disarm;
}

// Only timed subscriptions need a wakeup. Bound the delay so an earlier
// deadline admitted while the timer is armed is served within 50 ms.
fn logDeadlines(self: *HostLoop, pool: *Server.Pool) void {
    if (self.log_armed) return;
    var delay: i32 = -1;
    var it = pool.log_slots.iterator(.{});
    while (it.next()) |i| {
        const logs = &pool.records[i].detached.logs;
        const ms = logs.timeout();
        if (!logs.active()) pool.log_slots.unset(i);
        if (ms >= 0 and (delay < 0 or ms < delay)) delay = ms;
    }
    if (delay >= 0) {
        self.loop.timer(&self.log_timer, @intCast(@min(delay, 50)), self, logExpired);
        self.log_armed = true;
    }
}

fn accept(self: *HostLoop, server: *Server) !void {
    self.listener.arm(&self.loop, server.listener, &.{});
    // Drain the nonblocking listener before parsing requests. Bound each
    // burst by the negotiated reader count so a flood cannot starve reads.
    var free = self.occupied.iterator(.{ .kind = .unset });
    for (0..self.clients.len) |_| {
        const fd = server.acceptReady() catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };
        const i = free.next() orelse self.clients.len;
        if (i >= self.clients.len) {
            Server.respond(fd, "503 Service Unavailable", "{}") catch {};
            Server.close(fd);
            return;
        }
        self.occupied.set(i);
        const client = &self.clients[i];
        std.debug.assert(client.fd < 0);
        client.fd = fd;
        client.count = 0;
        client.read(&self.loop);
    }
}

// Return after one complete client action or one guest notification.
// The caller publishes commands before admitting another request.
pub fn next(self: *HostLoop, server: *Server) !enum { guest, client } {
    while (true) {
        if (self.cancel.ready) return error.Cancelled;
        if (self.guest.ready) {
            self.guest.ready = false;
            return .guest;
        }
        if (!server.stopping) {
            if (self.shutdown.ready) {
                server.stopping = true;
                return .client;
            }
            for (&self.preparations) |*job| {
                if (!job.watch.ready) continue;
                job.finish(self, false);
                return .client;
            }
            if (try self.follow.step(&self.loop, server)) return .client;
            if (self.listener.ready) try self.accept(server);
            if (self.ready.findFirstSet()) |i| {
                self.ready.unset(i);
                const client = &self.clients[i];
                std.debug.assert(client.watch.ready);
                const fd = client.fd;
                server.pool.?.target = null;
                try client.handle(&self.loop, server);
                if (client.fd < 0) self.occupied.unset(i);
                // Only this request can have made a new reservation. A prior
                // worker may still be writing a different base.
                const target = server.pool.?.target orelse return .client;
                if (target.preparation) |reservation| {
                    if (reservation.fd != fd) return .client;
                    const job = for (&self.preparations) |*candidate| {
                        if (candidate.thread == null and candidate.leader == null) break candidate;
                    } else unreachable;
                    job.start(self, target, client.buffer[0..client.count]) catch {
                        target.preparation = null;
                        Server.respond(fd, "503 Service Unavailable", "{}") catch {};
                        Server.close(fd);
                    };
                }
                return .client;
            }
            self.logDeadlines(server.pool.?);
            try self.deadlines();
        }
        try self.loop.run(.once);
        self.loop.update_now();
    }
}

test "idle reader retires through EOF before its completion storage is reused" {
    const t = std.testing;
    var sockets: [2]i32 = undefined;
    try t.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets) == 0);
    defer Server.close(sockets[1]);
    var clients: [1]Client = .{.{}};
    var host = HostLoop{ .loop = try xev.Loop.init(.{}), .clients = &clients };
    const client = &host.clients[0];
    host.occupied.set(0);
    client.fd = sockets[0];
    defer Server.close(client.fd);
    defer host.loop.deinit();
    var server = Server{ .listener = -1 };
    client.read(&host.loop);
    client.deadline_ms = host.loop.now() + 5;
    try host.deadlines();
    try t.expect(host.timer_armed);
    try host.loop.run(.once);
    host.loop.update_now();
    try host.deadlines();
    try t.expectEqual(0, client.deadline_ms);
    try t.expect(client.fd >= 0);
    try host.loop.run(.once);
    try t.expect(client.watch.ready);
    try client.handle(&host.loop, &server);
    try t.expectEqual(-1, client.fd);
}

test "shutdown joins distinct writers and releases coalesced clients" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root = Server{
        .listener = -1,
        .image_stage = tmp.dir,
        .image_store = .{ .io = t.io, .dir = tmp.dir, .allocator = std.heap.page_allocator },
    };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &root, 4);
    defer pool.deinit(t.allocator);
    var peers: [4]i32 = @splat(-1);
    defer for (peers) |fd| Server.close(fd);
    {
        const host = try std.heap.page_allocator.create(HostLoop);
        host.* = .{ .loop = try xev.Loop.init(.{}) };
        defer host.destroy();
        for (pool.all(), 0..) |target, i| {
            var sockets: [2]i32 = undefined;
            try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets));
            peers[i] = sockets[1];
            const digest: @import("image.zig").Digest = @splat(if (i % 2 == 0) 'a' else 'b');
            target.base_index = try pool.selectBase(digest);
            target.preparation = .{ .fd = sockets[0], .digest = digest, .exclusive = false };
            try host.preparations[i].start(host, target, "");
        }
        for (0..2) |i| {
            try t.expect(host.preparations[i].thread != null);
            try t.expect(host.preparations[i + 2].leader == &host.preparations[i]);
            try t.expect(host.preparations[i + 2].thread == null);
        }
    }
    for (pool.all(), peers) |target, fd| {
        try t.expect(target.preparation == null and target.state == .empty);
        var byte: u8 = undefined;
        try t.expectEqual(0, c.recv(fd, &byte, 1, c.MSG_DONTWAIT));
    }
}

test "shutdown joins workspace scan and releases its reserved client" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var workspace = Server.Workspace{ .io = t.io, .root = source.dir.handle, .stage = stage.dir };
    defer workspace.deinit();
    var sockets: [2]i32 = undefined;
    try t.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets) == 0);
    defer Server.close(sockets[1]);
    var target = Server{
        .listener = -1,
        .state = .running,
        .image_stage = stage.dir,
        .image_store = .{ .io = t.io, .dir = stage.dir, .allocator = std.heap.page_allocator },
        .workspace = &workspace,
        .preparation = .{ .fd = sockets[0], .digest = null },
    };
    const loop = try std.heap.page_allocator.create(HostLoop);
    loop.* = .{ .loop = try xev.Loop.init(.{}) };
    try loop.preparations[0].start(loop, &target, "");
    loop.destroy();
    try t.expect(target.preparation == null and target.state == .running);
    var byte: u8 = undefined;
    try t.expectEqual(0, c.recv(sockets[1], &byte, 1, c.MSG_DONTWAIT));
}
