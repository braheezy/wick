// libxev 451a2bc0 src/backend/kqueue.zig, ReadBuffer.slice and Loop.run.
// The pair worker owns every completion and partial request. Callbacks only
// record readiness. Dispatch happens after run returns, before reusing a slot.
const HostLoop = @This();
const std = @import("std");
const c = @import("c");
const xev = @import("xev").Kqueue;
const Server = @import("server.zig");
const idle_ms = 15_000;
const max_clients = 8;

loop: xev.Loop,
cancel: Watch = .{},
guest: Watch = .{ .persistent = true },
shutdown: Watch = .{},
listener: Watch = .{},
clients: [max_clients]Client = @splat(.{}),
timer: xev.Completion = .{},
timer_armed: bool = false,

const Watch = struct {
    completion: xev.Completion = .{},
    ready: bool = false,
    persistent: bool = false,
    bytes: usize = 0,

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
        return if (self.persistent) .rearm else .disarm;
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
    self.* = .{ .loop = try xev.Loop.init(.{}) };
    self.cancel.arm(&self.loop, server.cancel, &.{});
    self.guest.arm(&self.loop, notify, &.{});
    self.shutdown.arm(&self.loop, server.shutdown_fd, &.{});
    self.listener.arm(&self.loop, server.listener, &.{});
    return self;
}

pub fn destroy(self: *HostLoop) void {
    // No pool or in-flight callbacks after the session worker joins.
    self.loop.deinit();
    for (&self.clients) |*client| Server.close(client.fd);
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
    for (&self.clients) |*client| {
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

fn accept(self: *HostLoop, server: *Server) !void {
    self.listener.arm(&self.loop, server.listener, &.{});
    const fd = server.acceptReady() catch |err| switch (err) {
        error.WouldBlock => return,
        else => return err,
    };
    for (&self.clients) |*client| {
        if (client.fd >= 0) continue;
        client.fd = fd;
        client.count = 0;
        client.read(&self.loop);
        return;
    }
    Server.respond(fd, "503 Service Unavailable", "{}") catch {};
    Server.close(fd);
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
            for (&self.clients) |*client| {
                if (!client.watch.ready) continue;
                try client.handle(&self.loop, server);
                return .client;
            }
            if (self.listener.ready) try self.accept(server);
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
    var host = HostLoop{ .loop = try xev.Loop.init(.{}) };
    const client = &host.clients[0];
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
