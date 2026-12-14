// libslirp 4.9.8 libslirp.h, SlirpConfig v6 and socket poll API.
// Only the network thread enters the stack between start and join.
// Two SPSC rings transfer copied Ethernet frames, never guest pointers.
const Nat = @This();
const std = @import("std");
const c = @import("c");
const link = @import("link.zig");
const Binding = @import("publish.zig").Binding;
const Atomic = std.atomic.Value;
const Queue = struct {
    const Frame = struct { id: u64, len: usize, bytes: [1514]u8 };
    entries: [64]Frame = undefined,
    head: Atomic(u8) = .init(0),
    tail: Atomic(u8) = .init(0),

    fn push(q: *Queue, id: u64, bytes: []const u8) bool {
        const index = q.tail.load(.monotonic);
        if (index -% q.head.load(.acquire) >= q.entries.len) return false;
        const frame = &q.entries[index % q.entries.len];
        if (bytes.len < 14 or bytes.len > frame.bytes.len) return false;
        frame.id = id;
        frame.len = bytes.len;
        @memcpy(frame.bytes[0..bytes.len], bytes);
        q.tail.store(index +% 1, .release);
        return true;
    }

    fn peek(q: *Queue) ?*const Frame {
        const index = q.head.load(.monotonic);
        if (index == q.tail.load(.acquire)) return null;
        return &q.entries[index % q.entries.len];
    }

    fn pop(q: *Queue) void {
        q.head.store(q.head.load(.monotonic) +% 1, .release);
    }
};

context: *anyopaque,
wake: *const fn (*anyopaque) void,
pair: [2]i32 = undefined,
thread: ?std.Thread = null,
generation: u64 = 0,
active: Atomic(u64) = .init(0),
failed: Atomic(bool) = .init(false),
tx: Queue = .{},
rx: Queue = .{},
kick: bool = false,
signal: bool = false,
polls: [256]std.c.pollfd = undefined,
count: usize = 0,

pub fn init(self: *Nat) !void {
    if (c.socketpair(c.AF_UNIX, c.SOCK_DGRAM, 0, &self.pair) != 0) return error.SocketPairFailed;
}

pub fn deinit(self: *Nat) void {
    self.stop();
    for (self.pair) |fd| @import("server.zig").close(fd);
}

fn notify(self: *Nat) void {
    // A full datagram buffer already guarantees a wake.
    while (c.send(self.pair[0], "!", 1, c.MSG_DONTWAIT) != 1) {
        switch (c.__error().*) {
            c.EINTR => continue,
            c.EAGAIN => return,
            else => {
                self.failed.store(true, .release);
                _ = c.shutdown(self.pair[1], c.SHUT_RD);
                return;
            },
        }
    }
}

pub fn stop(self: *Nat) void {
    if (self.thread) |thread| {
        self.active.store(0, .release);
        self.notify();
        thread.join();
        self.thread = null;
    }
}

fn ip(bytes: [4]u8) c.struct_in_addr {
    return .{ .s_addr = @bitCast(bytes) };
}

pub fn start(self: *Nat, binding: ?Binding) !void {
    std.debug.assert(self.thread == null);
    // Both slots reuse the same rings. Never reuse a frame generation.
    const id = try std.math.add(u64, self.generation, 1);
    self.generation = id;
    comptime std.debug.assert(c.SLIRP_MAJOR_VERSION == 4 and c.SLIRP_CONFIG_VERSION_MAX >= 6);
    const config = c.SlirpConfig{
        .version = 6,
        .in_enabled = true,
        .vnetwork = ip(.{ 10, 73, 0, 0 }),
        .vnetmask = ip(.{ 255, 255, 255, 0 }),
        .vhost = ip(link.host),
        .vdhcp_start = ip(link.guest),
        .vnameserver = ip(.{ 10, 73, 0, 3 }),
        .disable_host_loopback = true,
        .disable_dhcp = true,
    };
    const stack = c.slirp_new(&config, &callbacks, self) orelse return error.NatFailed;
    errdefer c.slirp_cleanup(stack);
    if (binding) |b| {
        if (c.slirp_add_hostfwd(stack, 0, ip(link.local), b.host, ip(link.guest), b.guest) != 0)
            return error.PortUnavailable;
    }
    self.active.store(id, .release);
    errdefer self.active.store(0, .release);
    self.thread = try std.Thread.spawn(.{}, run, .{ self, stack, id });
}

pub fn transmit(ctx: *anyopaque, frame: []u8) bool {
    const self: *Nat = @ptrCast(@alignCast(ctx));
    const id = self.active.load(.acquire);
    if (id == 0 or !self.tx.push(id, frame)) return false;
    self.kick = true;
    return true;
}

// The VM owner calls this after MMIO and after host wakeups.
pub fn service(self: *Nat, device: anytype) !void {
    if (self.failed.load(.acquire)) return error.NetworkWorkerFailed;
    if (self.kick) {
        self.kick = false;
        self.notify();
    }
    for (0..self.rx.entries.len) |_| {
        const frame = self.rx.peek() orelse break;
        defer self.rx.pop();
        if (frame.id != self.active.load(.acquire)) continue;
        try device.inject(frame.bytes[0..frame.len]);
    }
}

const callbacks = c.SlirpCb{
    .send_packet = receive,
    .guest_error = guestError,
    .clock_get_ns = clock,
    .register_poll_socket = socketChanged,
    .unregister_poll_socket = socketChanged,
    .notify = changed,
};

fn receive(data: ?*const anyopaque, len: usize, ctx: ?*anyopaque) callconv(.c) isize {
    const self: *Nat = @ptrCast(@alignCast(ctx.?));
    const bytes: [*]const u8 = @ptrCast(data.?);
    const id = self.active.load(.acquire);
    if (id != 0 and self.rx.push(id, bytes[0..len])) self.signal = true;
    return @intCast(len);
}

fn guestError(_: [*c]const u8, _: ?*anyopaque) callconv(.c) void {}
fn clock(_: ?*anyopaque) callconv(.c) i64 {
    return @intCast(c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW));
}
// Poll descriptors are rebuilt on each iteration. There are no other
// producers inside libslirp and IPv6 router advertisement timers are off.
fn socketChanged(_: i32, _: ?*anyopaque) callconv(.c) void {}
fn changed(_: ?*anyopaque) callconv(.c) void {}

fn add(fd: i32, events: i32, ctx: ?*anyopaque) callconv(.c) i32 {
    const self: *Nat = @ptrCast(@alignCast(ctx.?));
    if (self.count == self.polls.len) {
        self.failed.store(true, .release);
        return -1;
    }
    var mask: i16 = 0;
    if (events & c.SLIRP_POLL_IN != 0) mask |= c.POLLIN;
    if (events & c.SLIRP_POLL_OUT != 0) mask |= c.POLLOUT;
    if (events & c.SLIRP_POLL_PRI != 0) mask |= c.POLLPRI;
    self.polls[self.count] = .{ .fd = fd, .events = mask };
    self.count += 1;
    return @intCast(self.count - 1);
}

fn ready(index: i32, ctx: ?*anyopaque) callconv(.c) i32 {
    const self: *Nat = @ptrCast(@alignCast(ctx.?));
    if (index < 1 or index >= self.count) return 0;
    const mask = self.polls[@intCast(index)].revents;
    var events: i32 = 0;
    if (mask & c.POLLIN != 0) events |= c.SLIRP_POLL_IN;
    if (mask & c.POLLOUT != 0) events |= c.SLIRP_POLL_OUT;
    if (mask & c.POLLPRI != 0) events |= c.SLIRP_POLL_PRI;
    if (mask & c.POLLERR != 0) events |= c.SLIRP_POLL_ERR;
    if (mask & c.POLLHUP != 0) events |= c.SLIRP_POLL_HUP;
    return events;
}

fn run(self: *Nat, stack: *c.Slirp, id: u64) void {
    defer c.slirp_cleanup(stack);
    self.polls[0] = .{ .fd = self.pair[1], .events = c.POLLIN };
    while (self.active.load(.acquire) == id) {
        self.count = 1;
        var timeout: u32 = std.math.maxInt(u32);
        c.slirp_pollfds_fill_socket(stack, &timeout, add, self);
        if (self.failed.load(.acquire)) break;
        const delay: i32 = if (timeout == std.math.maxInt(u32))
            -1
        else
            std.math.lossyCast(i32, timeout);
        const n = std.c.poll(&self.polls, @intCast(self.count), delay);
        if (n < 0) {
            if (c.__error().* == c.EINTR) continue;
            break;
        }
        c.slirp_pollfds_poll(stack, 0, ready, self);
        if (self.polls[0].revents != 0) {
            var byte: u8 = undefined;
            if (c.recv(self.pair[1], &byte, 1, c.MSG_DONTWAIT) != 1) break;
            for (0..self.tx.entries.len) |_| {
                const frame = self.tx.peek() orelse break;
                defer self.tx.pop();
                if (frame.id == id) c.slirp_input(stack, &frame.bytes, @intCast(frame.len));
            }
        }
        if (self.signal) {
            self.signal = false;
            self.wake(self.context);
        }
    } else return;
    self.failed.store(true, .release);
    self.wake(self.context);
}

test "Ethernet ring copies bytes, rejects excess and wraps without losing run identity" {
    var queue: Queue = .{};
    var payload: [14]u8 = @splat(0);
    for (0..6) |cycle| {
        const id: u64 = @intCast(cycle + 1);
        for (0..queue.entries.len) |i| {
            payload[0] = @intCast(i);
            try std.testing.expect(queue.push(id, &payload));
        }
        try std.testing.expect(!queue.push(id, &payload));
        for (0..queue.entries.len) |i| {
            const entry = queue.peek().?;
            try std.testing.expectEqual(id, entry.id);
            try std.testing.expectEqual(i, entry.bytes[0]);
            queue.pop();
        }
        try std.testing.expect(queue.peek() == null);
    }
}
