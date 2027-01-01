// libxev 451a2bc0 src/backend/kqueue.zig, ReadBuffer.slice and Loop.run.
// The pool worker owns every completion and partial request. Callbacks only
// record readiness. Dispatch happens after run returns, before reusing a slot.
const HostLoop = @This();
const std = @import("std");
const c = @import("c");
const xev = @import("xev").Kqueue;
const Prune = @import("../images/Prune.zig");
const Server = @import("../server.zig");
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

preparations: [@import("../compose/wire.zig").parallel_max]Preparation = @splat(.{}),
follow: Follow = .{},
transfer: Transfer = .{},
pulls: [@import("../compose/wire.zig").parallel_max]Transfer = @splat(.{}),
archive: @import("../copy/Socket.zig") = .{},
archive_watch: Watch = .{},
archive_byte: [1]u8 = undefined,
owner: ?*Server = null,
transfer_ticket: u64 = 0,
timer: xev.Completion = .{},
timer_armed: bool = false,
log_timer: xev.Completion = .{},
log_armed: bool = false,
idle_timer: xev.Completion = .{},
idle_armed: bool = false,
idle_since: ?i64 = null,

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
    const image = @import("../images/image.zig");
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
        errdefer @import("../container/runtime_secrets.zig").wipe(self.buffer[0..self.count]);
        if (self.digest) |digest| {
            for (&host.preparations) |*other| {
                if (other.thread == null) continue;
                if (other.target.base_index != target.base_index) continue;
                std.debug.assert(std.mem.eql(u8, &digest, &other.digest.?));
                self.leader = other;
                return;
            }
        }
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &self.signal) != 0)
            return error.SocketPairFailed;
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
        defer @import("../container/runtime_secrets.zig").wipe(self.buffer[0..self.count]);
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
            const budget = server.image_store.?.budget;
            var buffer: [256]u8 = undefined;
            const fallback = "{\"message\":\"Image preparation failed. Check wick engine logs\"}";
            const body: []const u8 = if (err == error.LayerTooLarge)
                std.fmt.bufPrint(&buffer, "{{\"message\":\"Unpacked image exceeds Wick limits of {d} MiB per layer or {d} MiB total\"}}", .{
                    budget.layer >> 20, budget.archive >> 20,
                }) catch fallback
            else
                std.fmt.bufPrint(&buffer, "{{\"message\":\"Image preparation failed: {s}\"}}", .{@errorName(err)}) catch fallback;
            Server.respond(fd, "400 Bad Request", body) catch |failure| {
                std.log.warn("image preparation response: {s}", .{@errorName(failure)});
            };
            return;
        };
        const req = Server.Request.parse(&self.buffer, self.count) catch unreachable;
        target.resumeCreate(req.?) catch |err| {
            if (err != error.ClientDisconnected)
                Server.respond(fd, "400 Bad Request", "{\"message\":\"image create failed\"}") catch {};
        };
    }
};

// The worker owns one socket, a copy of the request and exclusive use of
// Registry. Pruning exclusively owns the store and stage until join.
// Other transfers only publish immutable blobs and atomically replace refs.
// A create already in preparation checks the digest again before staging.
const Transfer = struct {
    registry: @import("../pull.zig").Registry = .{},
    cancelled: std.atomic.Value(bool) = .init(false),
    pruning: bool = false,
    prune: Prune = .{},
    watch: Watch = .{},
    signal: [2]i32 = .{ -1, -1 },
    byte: [1]u8 = undefined,
    worker: ?std.Thread = null,
    fd: i32 = -1,
    buffer: [32768]u8 = undefined,
    count: usize = 0,

    fn run(self: *Transfer, server: *Server) void {
        defer Server.close(self.signal[1]);
        const req = (Server.Request.parse(&self.buffer, self.count) catch unreachable).?;
        if (self.pruning) return self.prune.run(server.image_store.?, req);
        const path = std.mem.sliceTo(req.path, '?');
        const result = if (std.mem.eql(u8, path, "/images/create"))
            server.pullImage(self.fd, req, &self.registry, &self.cancelled)
        else if (@import("../images/push.zig").matches(req))
            @import("../images/push.zig").handle(server.image_store.?, self.fd, req, &self.cancelled)
        else
            @import("../images/archive.zig").handle(server.image_store.?, self.fd, req, &server.import_cache);
        result catch |err| {
            std.log.warn("image transfer: {s}", .{@errorName(err)});
            if (err != error.ClientDisconnected) {
                const body = "{\"message\":\"image transfer failed\"}";
                Server.respond(self.fd, "400 Bad Request", body) catch {};
            }
        };
    }

    fn start(self: *Transfer, loop: *xev.Loop, server: *Server, fd: i32, data: []const u8) !void {
        std.debug.assert(self.worker == null);
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &self.signal) != 0)
            return error.SocketPairFailed;
        errdefer for (self.signal) |socket| Server.close(socket);
        @memcpy(self.buffer[0..data.len], data);
        self.count = data.len;
        errdefer @import("../container/runtime_secrets.zig").wipe(self.buffer[0..self.count]);
        self.fd = fd;
        self.cancelled.store(false, .monotonic);
        self.worker = try std.Thread.spawn(.{}, run, .{ self, server });
        self.watch.arm(loop, self.signal[0], &self.byte);
    }

    fn finish(self: *Transfer, cancel: bool) void {
        const worker = self.worker orelse return;
        if (cancel and self.pruning) self.prune.cancelled.store(true, .monotonic);
        if (cancel and c.shutdown(self.fd, c.SHUT_RDWR) != 0 and std.c._errno().* != c.ENOTCONN)
            std.log.warn("image transfer shutdown failed", .{});
        worker.join();
        if (self.pruning) self.prune.complete(if (cancel) -1 else self.fd) catch |err| {
            std.log.warn("prune response: {s}", .{@errorName(err)});
        };
        @import("../container/runtime_secrets.zig").wipe(self.buffer[0..self.count]);
        self.pruning = false;
        Server.close(self.fd);
        Server.close(self.signal[0]);
        self.worker = null;
        self.watch.ready = false;
    }
};

const Client = struct {
    watch: Watch = .{},
    fd: i32 = -1,
    count: usize = 0,
    deadline_ms: i64 = 0,
    queued: ?u64 = null,
    queued_pull: bool = false,
    buffer: [32768]u8 = undefined,

    fn read(self: *Client, loop: *xev.Loop) void {
        std.debug.assert(self.count < self.buffer.len);
        self.deadline_ms = loop.now() +| idle_ms;
        self.watch.arm(loop, self.fd, self.buffer[self.count..]);
    }

    fn handle(self: *Client, host: *HostLoop, server: *Server) !void {
        const loop = &host.loop;
        const fd = self.fd;
        self.fd = -1;
        self.watch.ready = false;
        var transferred = false;
        defer if (!transferred and self.fd < 0) server.releaseClient(fd);
        if (self.watch.bytes == 0 or self.deadline_ms == 0) return;
        self.count += self.watch.bytes;
        const request = Server.Request.parse(&self.buffer, self.count) catch return;
        if (request) |req| {
            const path = std.mem.sliceTo(req.path, '?');
            const prune = Prune.matches(req);
            const images = std.mem.startsWith(u8, path, "/images/");
            if (host.transfer.pruning and (images or prune or std.mem.eql(u8, path, @import("../compose/wire.zig").prepare_route) or std.mem.eql(u8, path, "/system/df") or
                std.mem.eql(u8, path, "/info") or
                std.mem.eql(u8, path, "/containers/create") or
                std.mem.eql(u8, path, @import("../compose/wire.zig").route)))
            {
                Server.respond(fd, "409 Conflict", "{\"message\":\"image scan busy\"}") catch {};
                return;
            }
            if (server.image_store != null and (images or prune)) {
                const get = std.mem.eql(u8, req.method, "GET");
                const pull = std.mem.eql(u8, req.method, "POST") and
                    std.mem.eql(u8, path, "/images/create");
                const save = get and std.mem.eql(u8, path, "/images/get");
                if (pull or req.upload or @import("../images/push.zig").matches(req)) {
                    const slot = host.availableTransfer(pull);
                    if (slot == null or host.firstQueued() != null) {
                        self.queued_pull = pull;
                        if (host.enqueue(self, fd)) return;
                        return Server.respond(fd, "503 Service Unavailable", "{\"message\":\"image transfer queue full\"}");
                    }
                    slot.?.start(loop, server, fd, self.buffer[0..self.count]) catch
                        return Server.respond(fd, "503 Service Unavailable", "{}");
                    server.catalog.clear();
                    server.catalog.suspended = true;
                    transferred = true;
                    return;
                }
                if ((!get or save or prune) and host.busy()) {
                    const body = "{\"message\":\"image transfer busy\"}";
                    Server.respond(fd, "409 Conflict", body) catch {};
                    return;
                }
                if (save or prune) {
                    if (prune) {
                        host.transfer.prune.capture(server) catch {
                            const msg = "{\"message\":\"image preparation busy\"}";
                            Server.respond(fd, "409 Conflict", msg) catch {};
                            return;
                        };
                        host.transfer.pruning = true;
                    }
                    host.transfer.start(loop, server, fd, self.buffer[0..self.count]) catch {
                        host.transfer.pruning = false;
                        Server.respond(fd, "503 Service Unavailable", "{}") catch {};
                        return;
                    };
                    server.catalog.clear();
                    server.catalog.suspended = true;
                    transferred = true;
                    return;
                }
            }
            return server.dispatch(fd, req);
        }
        if (self.count == self.buffer.len) return;
        self.fd = fd;
        self.read(loop);
    }
};

fn busy(self: *const HostLoop) bool {
    if (self.transfer.worker != null) return true;
    for (&self.pulls) |*slot| if (slot.worker != null) return true;
    return false;
}

// Pulls publish verified blobs and refs atomically. Archive operations and
// pruning still require exclusive access. Never bypass a waiting writer.
fn availableTransfer(self: *HostLoop, pull: bool) ?*Transfer {
    if (self.transfer.worker != null) return null;
    if (!pull) return if (self.busy()) null else &self.transfer;
    for (&self.pulls) |*slot| if (slot.worker == null) return slot;
    return null;
}

// Compose and Bake may deliver simultaneous pulls and uploads. Keep just
// the received prefix in the existing client slot. Socket backpressure
// bounds the rest. Reserve two slots for lifecycle and metadata requests.
fn enqueue(self: *HostLoop, client: *Client, fd: i32) bool {
    var count: usize = 0;
    for (self.clients) |*other| {
        if (other.queued != null) count += 1;
    }
    if (count + 2 >= self.clients.len) return false;
    std.debug.assert(client.fd < 0 and !client.watch.ready);
    client.fd = fd;
    client.queued = self.transfer_ticket;
    self.transfer_ticket += 1;
    // A queued pull has no active network request yet. Capacity and FIFO
    // order bound waiters even when an earlier image takes minutes.
    client.deadline_ms = if (client.queued_pull) 0 else self.loop.now() +| 120_000;
    return true;
}

fn firstQueued(self: *HostLoop) ?*Client {
    var first: ?*Client = null;
    for (self.clients) |*candidate| {
        const ticket = candidate.queued orelse continue;
        if (first == null or ticket < first.?.queued.?) first = candidate;
    }
    return first;
}

fn drainTransfers(self: *HostLoop, server: *Server) void {
    defer server.catalog.suspended = self.busy();
    for (0..self.clients.len) |_| {
        const client = self.firstQueued() orelse return;
        const slot = self.availableTransfer(client.queued_pull) orelse return;
        const fd = client.fd;
        client.fd = -1;
        client.queued = null;
        self.occupied.unset(client.watch.index);
        defer @import("../container/runtime_secrets.zig").wipe(client.buffer[0..client.count]);
        if (client.deadline_ms != 0 and client.deadline_ms <= self.loop.now()) {
            Server.close(fd);
            continue;
        }
        slot.start(&self.loop, server, fd, client.buffer[0..client.count]) catch {
            Server.respond(fd, "503 Service Unavailable", "{}") catch {};
            Server.close(fd);
            continue;
        };
    }
}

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
    self.owner = server;
    server.archive_socket = &self.archive;
    return self;
}

pub fn destroy(self: *HostLoop) void {
    // No pool or in-flight callbacks after the session worker joins.
    self.loop.deinit();
    // Wake every watchdog before joining the first pull.
    for (&self.pulls) |*slot| slot.cancelled.store(true, .monotonic);
    self.transfer.finish(true);
    for (&self.pulls) |*slot| {
        slot.finish(true);
        slot.registry.deinit();
    }
    self.archive.finish(null);
    if (self.owner) |server| server.archive_socket = null;
    if (self.follow.worker != null) self.follow.join();
    if (self.follow.scans != 0) std.log.info("workspace scans={d}", .{self.follow.scans});
    for (&self.preparations) |*job| job.finish(self, true);
    for (self.clients) |*client| {
        @import("../container/runtime_secrets.zig").wipe(client.buffer[0..client.count]);
        Server.close(client.fd);
    }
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
            if (client.queued != null) {
                // Queued clients have no outstanding read completion.
                Server.close(client.fd);
                client.fd = -1;
                client.queued = null;
                self.occupied.unset(i);
                @import("../container/runtime_secrets.zig").wipe(client.buffer[0..client.count]);
                continue;
            }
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
    var delay: i32 = pool.events.timeout();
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
        self.idle_since = null;
        self.occupied.set(i);
        const client = &self.clients[i];
        std.debug.assert(client.fd < 0);
        client.fd = fd;
        client.count = 0;
        client.read(&self.loop);
    }
}

fn idleExpired(ctx: ?*anyopaque, _: *xev.Loop, _: *xev.Completion, _: xev.Result) xev.CallbackAction {
    const self: *HostLoop = @ptrCast(@alignCast(ctx.?));
    self.idle_armed = false;
    return .disarm;
}

// A stopped container still owns inspectable state. Only an empty pool
// can disappear automatically. Timer callbacks never perform teardown.
fn idle(self: *HostLoop, server: *Server) bool {
    if (server.idle_seconds == 0) return false;
    if (self.occupied.count() != 0 or self.busy() or self.archive.thread != null or
        server.volume_store.op != .idle or server.pool.?.preparing() != null)
    {
        self.idle_since = null;
        return false;
    }
    for (server.pool.?.all()) |slot| if (slot.state != .empty) {
        self.idle_since = null;
        return false;
    };
    const now = self.loop.now();
    if (self.idle_since == null) self.idle_since = now;
    if (self.idle_armed) return false;
    const remaining = self.idle_since.? + @as(i64, server.idle_seconds) * 1000 - now;
    if (remaining <= 0) {
        // A BuildKit solve can be working remotely before its Docker import.
        const fd = c.open("build.lock", c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC);
        if (fd >= 0) {
            defer Server.close(fd);
            if (c.flock(fd, c.LOCK_EX | c.LOCK_NB) != 0) {
                self.idle_since = null;
                return self.armIdle(@as(u64, server.idle_seconds) * 1000);
            }
        } else if (std.c._errno().* != c.ENOENT) return false;
        return true;
    }
    return self.armIdle(@intCast(remaining));
}

fn armIdle(self: *HostLoop, ms: u64) bool {
    self.loop.timer(&self.idle_timer, ms, self, idleExpired);
    self.idle_armed = true;
    return false;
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
            if (self.archive.thread != null) {
                if (!self.archive.armed) {
                    self.archive_watch.arm(&self.loop, self.archive.signal[0], &self.archive_byte);
                    self.archive.armed = true;
                } else if (self.archive_watch.ready) {
                    self.archive.finish(server);
                    return .client;
                }
            }
            if (self.transfer.watch.ready) self.transfer.finish(false);
            for (&self.pulls) |*slot| {
                if (slot.watch.ready) slot.finish(false);
            }
            if (server.catalog.suspended) self.drainTransfers(server);
            for (&self.preparations) |*job| {
                if (!job.watch.ready) continue;
                job.finish(self, false);
                return .client;
            }
            if (try self.follow.step(&self.loop, server)) return .client;
            if (self.listener.ready) try self.accept(server);
            // One volume mutation owns the guest channel. Leave overlapping
            // Compose requests in the bounded reader set until its last ACK.
            const available = switch (server.volume_store.op) {
                .create, .mount, .remove, .remove_wait, .usage, .inspect_size => false,
                else => true,
            };
            if (if (available) self.ready.findFirstSet() else null) |i| {
                self.ready.unset(i);
                const client = &self.clients[i];
                std.debug.assert(client.watch.ready);
                const fd = client.fd;
                server.pool.?.target = null;
                defer if (client.fd < 0 and client.queued == null)
                    @import("../container/runtime_secrets.zig").wipe(client.buffer[0..client.count]);
                try client.handle(self, server);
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
            if (self.idle(server)) {
                if (server.activation) |activation| activation.idle = true;
                server.stopping = true;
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
    try client.handle(&host, &server);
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
            const digest: @import("../images/image.zig").Digest = @splat(if (i % 2 == 0) 'a' else 'b');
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

test "queued uploads reserve lifecycle capacity and expire without an armed read" {
    const t = std.testing;
    var clients: [3]Client = @splat(.{});
    var host = HostLoop{ .loop = try xev.Loop.init(.{}), .clients = &clients };
    defer host.loop.deinit();
    var sockets: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets));
    defer Server.close(sockets[1]);
    host.occupied.set(0);
    try t.expect(host.enqueue(&clients[0], sockets[0]));
    defer Server.close(clients[0].fd);
    try t.expect(!host.enqueue(&clients[1], sockets[1]));
    clients[0].deadline_ms = host.loop.now();
    try host.deadlines();
    try t.expect(!host.occupied.isSet(0));
    try t.expect(clients[0].queued == null and clients[0].fd == -1);
    var byte: u8 = undefined;
    try t.expectEqual(0, c.recv(sockets[1], &byte, 1, c.MSG_DONTWAIT));
}

test "pull slots accept concurrent requests and hand off queued work before idle" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var server = Server{
        .listener = -1,
        .image_store = .{ .io = t.io, .dir = tmp.dir, .allocator = t.allocator },
    };
    const host = try std.heap.page_allocator.create(HostLoop);
    host.* = .{ .loop = try xev.Loop.init(.{}) };
    defer host.destroy();
    host.clients = try std.heap.page_allocator.alloc(Client, host.pulls.len + 1);
    @memset(host.clients, .{});
    var peers: [@import("../compose/wire.zig").parallel_max + 1]i32 = @splat(-1);
    defer for (peers) |fd| Server.close(fd);
    // Invalid references exercise the actual HTTP workers without networking.
    // Hold completion dispatch until the last request has queued.
    const request = "POST /v1.52/images/create HTTP/1.1\r\nContent-Length: 0\r\n\r\n";
    for (host.clients, 0..) |*client, i| {
        var sockets: [2]i32 = undefined;
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets));
        peers[i] = sockets[1];
        client.fd = sockets[0];
        client.watch.index = i;
        client.watch.bytes = request.len;
        client.deadline_ms = host.loop.now() + idle_ms;
        @memcpy(client.buffer[0..request.len], request);
        try client.handle(host, &server);
        if (client.fd >= 0) host.occupied.set(i);
    }
    for (&host.pulls) |*slot| try t.expect(slot.worker != null);
    try t.expect(host.availableTransfer(false) == null);
    try t.expectEqual(1, host.occupied.count());
    try t.expect(server.catalog.suspended);
    for (0..peers.len) |_| {
        try host.loop.run(.once);
        for (&host.pulls) |*slot| if (slot.watch.ready) {
            slot.finish(false);
        };
        host.drainTransfers(&server);
        if (!host.busy()) break;
    }
    try t.expect(!server.catalog.suspended and !host.busy());
    try t.expectEqual(0, host.occupied.count());
    for (peers) |peer| {
        var response: [256]u8 = undefined;
        const n = c.recv(peer, &response, response.len, c.MSG_DONTWAIT);
        try t.expect(n > 0);
        try t.expect(std.mem.startsWith(u8, response[0..@intCast(n)], "HTTP/1.1 400"));
    }
}
