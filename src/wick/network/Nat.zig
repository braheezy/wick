// libslirp 4.9.8 libslirp.h, SlirpConfig v6 and socket poll API.
// Only the network thread enters the stack between start and join.
// Two SPSC rings transfer copied Ethernet frames, never guest pointers.
const Nat = @This();
const std = @import("std");
const c = @import("c");
const link = @import("link.zig");
const publish = @import("publish.zig");
const Change = enum(u32) { idle, insert, remove, rejected, failed };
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
pending: ?*c.Slirp = null,
// The serial session worker owns users and submits one change at a time.
// Only the stack thread touches libslirp between activation and join.
users: usize = 0,
change: Atomic(Change) = .init(.idle),
requested: publish.Set = .{},
listener: i32 = -1,
binding_builder: bool = false,
// The network thread owns the list. A closed peer may remain registered
// for TCP teardown well after Buildx exits. Only live peers hold the VM.
peers: [256]i32 = undefined,
peers_len: usize = 0,
clients: Atomic(usize) = .init(0),
sample: Atomic(bool) = .init(false),
draining: Atomic(bool) = .init(false),
generation: u64 = 0,
active: Atomic(u64) = .init(0),
failed: Atomic(bool) = .init(false),
tx: Queue = .{},
rx: Queue = .{},
kick: bool = false,
signal: bool = false,
polls: [256 + @import("Resolver.zig").capacity]std.c.pollfd = undefined,
count: usize = 0,

pub fn init(self: *Nat) !void {
    if (c.socketpair(c.AF_UNIX, c.SOCK_DGRAM, 0, &self.pair) != 0) return error.SocketPairFailed;
}

pub fn deinit(self: *Nat) void {
    self.stop();
    if (self.pending) |stack| c.slirp_cleanup(stack);
    for (self.pair) |fd| {
        if (c.close(fd) != 0) std.log.warn("NAT wake socket close failed", .{});
    }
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

// Darwin sys/socket.h and netinet/in.h. Ask the kernel for a host
// candidate. libslirp 4.9.8 only accepts a port, not an open socket.
// Its successful bind is authoritative. Retry a lost race as a whole set.
fn candidate(binding: publish.Binding, preferred: u16, resolved: *const publish.Set) !u16 {
    const fd = c.socket(c.AF_INET, if (binding.protocol == .udp) c.SOCK_DGRAM else c.SOCK_STREAM, 0);
    if (fd < 0) return error.PortProbe;
    defer _ = c.close(fd);
    var addr = std.mem.zeroes(c.struct_sockaddr_in);
    addr.sin_len = @sizeOf(@TypeOf(addr));
    addr.sin_family = c.AF_INET;
    addr.sin_addr = ip(binding.address.bytes());
    if (binding.range) |span| {
        // Bound work on the lifecycle thread even if every port is occupied.
        const first = if (preferred == 0) span.first else preferred;
        for (0..span.attempts()) |offset| {
            // Exchange the preferred candidate with the first probe. A
            // lost race still permits every other port in the same budget.
            const low = span.first + @as(u16, @intCast(offset));
            const number = if (offset == 0) first else if (low == first) span.first else low;
            if (resolved.containsBinding(.{ .host = number, .guest = binding.guest, .protocol = binding.protocol })) continue;
            addr.sin_port = std.mem.nativeToBig(u16, number);
            if (c.bind(fd, @ptrCast(&addr), addr.sin_len) == 0) return number;
        }
        return error.PortUnavailable;
    }
    if (c.bind(fd, @ptrCast(&addr), addr.sin_len) != 0) return error.PortProbe;
    var len: c.socklen_t = addr.sin_len;
    if (c.getsockname(fd, @ptrCast(&addr), &len) != 0 or len != addr.sin_len or addr.sin_port == 0) return error.PortProbe;
    return std.mem.bigToNative(u16, addr.sin_port);
}

pub fn acquire(self: *Nat, requested: publish.Set, slot: ?u16, vip: bool) !publish.Set {
    const dynamic = requested.contains(0);
    var indices: [publish.per_service]usize = undefined;
    const order = publish.allocationOrder(requested.slice(), &indices);
    attempts: for (0..4) |_| {
        var resolved = requested;
        resolved.preferred = @splat(0);
        for (order) |i| {
            const b = requested.entries[i];
            if (b.host != 0) continue;
            const port = try candidate(b, requested.preferred[i], &resolved);
            if (resolved.containsBinding(.{ .host = port, .guest = b.guest, .protocol = b.protocol })) continue :attempts;
            resolved.entries[i].host = port;
            resolved.entries[i].range = null;
        }
        var forwards = resolved;
        if (slot) |index| {
            const routes = requested.relays(index, vip);
            for (routes.slice(), 0..) |route, i| forwards.entries[i].guest = route.host;
        }
        self.install(forwards) catch |err| {
            if (err == error.PortUnavailable and dynamic) continue;
            return err;
        };
        self.users += 1;
        return resolved;
    }
    return error.PortUnavailable;
}

fn install(self: *Nat, forwards: publish.Set) !void {
    if (self.users == 0) return self.startStack(forwards, null);
    if (forwards.len == 0) return;
    try self.update(forwards, .insert);
}

pub fn release(self: *Nat, bindings: publish.Set) void {
    std.debug.assert(self.users > 0);
    self.users -= 1;
    if (self.users == 0) return self.stop();
    if (bindings.len == 0) return;
    self.update(bindings, .remove) catch {
        self.failed.store(true, .release);
        self.wake(self.context);
    };
}

pub fn reconcile(self: *Nat, active: *publish.Set, desired: publish.Set, budget: usize) !void {
    var i = active.len;
    while (i > 0) {
        i -= 1;
        const b = active.entries[i];
        if (desired.containsBinding(b)) continue;
        var one = publish.Set{};
        try one.append(b);
        try self.update(one, .remove);
        active.len -= 1;
        active.entries[i] = active.entries[active.len];
    }
    for (desired.slice()) |b| {
        if (active.len >= budget or active.containsBinding(b)) continue;
        var one = publish.Set{};
        try one.append(b);
        self.update(one, .insert) catch |err| {
            if (err == error.PortUnavailable) continue;
            return err;
        };
        try active.append(b);
    }
}

fn update(self: *Nat, bindings: publish.Set, op: Change) !void {
    self.requested = bindings;
    if (self.change.cmpxchgStrong(.idle, op, .release, .monotonic) != null)
        return error.NetworkWorkerFailed;
    self.notify();
    const io = std.Io.Threaded.global_single_threaded.io();
    while (self.change.load(.acquire) == op)
        io.futexWaitUncancelable(Change, &self.change.raw, op);
    if (self.change.cmpxchgStrong(.rejected, .idle, .acq_rel, .acquire) == null)
        return error.PortUnavailable;
    if (self.change.load(.acquire) != .idle) return error.NetworkWorkerFailed;
}

fn complete(self: *Nat, state: Change) void {
    self.change.store(state, .release);
    std.Io.Threaded.global_single_threaded.io().futexWake(Change, &self.change.raw, 1);
}

// libslirp 4.9.8 libslirp.h slirp_{add,remove}_hostfwd.
fn changeForwards(stack: *c.Slirp, bindings: publish.Set, op: Change) Change {
    for (bindings.slice(), 0..) |b, i| {
        if (op == .remove) {
            if (c.slirp_remove_hostfwd(stack, @intFromBool(b.protocol == .udp), ip(b.address.bytes()), b.host) != 0) return .failed;
            continue;
        }
        if (c.slirp_add_hostfwd(stack, @intFromBool(b.protocol == .udp), ip(b.address.bytes()), b.host, ip(link.guest), b.guest) == 0) continue;
        for (bindings.slice()[0..i]) |previous| {
            if (c.slirp_remove_hostfwd(stack, @intFromBool(previous.protocol == .udp), ip(previous.address.bytes()), previous.host) != 0) return .failed;
        }
        return .rejected;
    }
    return .idle;
}

// libslirp 4.9.8 libslirp.h slirp_add_hostxfwd, macOS SDK sys/un.h.
// A private AF_UNIX listener never publishes a host TCP port.
pub fn prepareBuilder(self: *Nat, path: []const u8) !void {
    self.binding_builder = true;
    defer self.binding_builder = false;
    try self.startStack(.{}, path);
    if (self.listener < 0) return error.MissingListener;
}

pub fn activateBuilder(self: *Nat) !void {
    const stack = self.pending orelse return error.MissingListener;
    try self.activate(stack, self.generation);
    self.pending = null;
}

fn startStack(self: *Nat, bindings: publish.Set, path: ?[]const u8) !void {
    std.debug.assert(self.thread == null);
    // Both slots reuse the same rings. Never reuse a frame generation.
    const id = try std.math.add(u64, self.generation, 1);
    self.generation = id;
    const version = 6;
    comptime {
        if (c.SLIRP_MAJOR_VERSION != 4 or c.SLIRP_CONFIG_VERSION_MIN > version or
            c.SLIRP_CONFIG_VERSION_MAX < version)
            @compileError("Wick requires libslirp 4 with SlirpConfig v6 support");
    }
    const config = c.SlirpConfig{
        .version = version,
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
    if (changeForwards(stack, bindings, .insert) != .idle) return error.PortUnavailable;
    if (path) |name| {
        var host = std.mem.zeroes(c.struct_sockaddr_un);
        if (name.len == 0 or name.len >= host.sun_path.len) return error.InvalidSocketPath;
        host.sun_family = c.AF_UNIX;
        host.sun_len = @sizeOf(@TypeOf(host));
        @memcpy(host.sun_path[0..name.len], name);
        var guest = std.mem.zeroes(c.struct_sockaddr_in);
        guest.sin_family = c.AF_INET;
        guest.sin_len = @sizeOf(@TypeOf(guest));
        guest.sin_addr = ip(link.guest);
        guest.sin_port = std.mem.nativeToBig(u16, 1234);
        if (c.slirp_add_hostxfwd(stack, @ptrCast(&host), host.sun_len, @ptrCast(&guest), guest.sin_len, 0) != 0) return error.SocketUnavailable;
    }
    if (path != null) {
        self.pending = stack;
        return;
    }
    try self.activate(stack, id);
}

fn activate(self: *Nat, stack: *c.Slirp, id: u64) !void {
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
    .register_poll_socket = registered,
    .unregister_poll_socket = unregistered,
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
// libslirp v4.9.8 socket.c tcp_listen_fwd, tcp_subr.c tcp_connect
// and tcp_close. Registration follows listen/accept, removal precedes
// close. Only forwarded Unix connections are BuildKit client leases.
fn localSocket(fd: i32) bool {
    var addr: c.struct_sockaddr_un = undefined;
    var len: c.socklen_t = @sizeOf(@TypeOf(addr));
    return c.getsockname(fd, @ptrCast(&addr), &len) == 0 and addr.sun_family == c.AF_UNIX;
}

fn registered(fd: i32, ctx: ?*anyopaque) callconv(.c) void {
    const self: *Nat = @ptrCast(@alignCast(ctx.?));
    if (self.binding_builder) {
        self.listener = fd;
        return;
    }
    if (self.listener < 0 or !localSocket(fd)) return;
    const yes: c_int = 1;
    if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_NOSIGPIPE, &yes, @sizeOf(c_int)) != 0) {
        self.failed.store(true, .release);
        return;
    }
    if (self.draining.load(.acquire)) {
        _ = c.shutdown(fd, c.SHUT_RDWR);
        return;
    }
    if (self.peers_len == self.peers.len) {
        self.failed.store(true, .release);
        return;
    }
    self.peers[self.peers_len] = fd;
    self.peers_len += 1;
    self.clients.store(self.peers_len, .release);
}

fn unregistered(fd: i32, ctx: ?*anyopaque) callconv(.c) void {
    const self: *Nat = @ptrCast(@alignCast(ctx.?));
    if (self.listener < 0) return;
    for (self.peers[0..self.peers_len], 0..) |peer, i| {
        if (peer != fd) continue;
        self.peers_len -= 1;
        self.peers[i] = self.peers[self.peers_len];
        break;
    }
}

// Request a non-consuming liveness sample at guest heartbeat frequency.
// Only the libslirp owner can safely peek before descriptor reuse.
pub fn builderBusy(self: *Nat) bool {
    self.sample.store(true, .release);
    self.notify();
    return self.clients.load(.acquire) != 0;
}

// Release incomplete gRPC handshakes before BuildKit waits in GracefulStop.
// libslirp still owns close and forwards EOF to the guest.
pub fn drainBuilder(self: *Nat) void {
    self.draining.store(true, .release);
    self.sample.store(true, .release);
    self.notify();
}

fn sampleClients(self: *Nat) void {
    const draining = self.draining.load(.acquire);
    var live: usize = 0;
    for (self.peers[0..self.peers_len]) |fd| {
        if (draining) {
            _ = c.shutdown(fd, c.SHUT_RDWR);
            continue;
        }
        var byte: u8 = undefined;
        const n = c.recv(fd, &byte, 1, c.MSG_PEEK | c.MSG_DONTWAIT);
        if (n != 0) live += 1;
    }
    self.clients.store(live, .release);
}

fn changed(_: ?*anyopaque) callconv(.c) void {}

fn add(fd: i32, events: i32, ctx: ?*anyopaque) callconv(.c) i32 {
    const self: *Nat = @ptrCast(@alignCast(ctx.?));
    if (self.count == 256) {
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
    const descriptor = self.polls[@intCast(index)];
    const mask = descriptor.revents;
    // macOS poll(2) returns HUP even on a write-only watch. libslirp
    // v4.9.8 slirp.c:1096-1115 calls soread first and skips sowrite on EOF.
    // Once reading is disabled, let sowrite observe the disconnected peer
    // and retire the pending output instead of polling that EOF forever.
    if (self.listener >= 0 and disconnectedWriter(descriptor, self.peers[0..self.peers_len])) {
        return c.SLIRP_POLL_OUT;
    }
    var events: i32 = 0;
    if (mask & c.POLLIN != 0) events |= c.SLIRP_POLL_IN;
    if (mask & c.POLLOUT != 0) events |= c.SLIRP_POLL_OUT;
    if (mask & c.POLLPRI != 0) events |= c.SLIRP_POLL_PRI;
    if (mask & c.POLLERR != 0) events |= c.SLIRP_POLL_ERR;
    if (mask & c.POLLHUP != 0) events |= c.SLIRP_POLL_HUP;
    return events;
}

fn disconnectedWriter(descriptor: std.c.pollfd, peers: []const i32) bool {
    if (descriptor.events != c.POLLOUT) return false;
    if (descriptor.revents & (c.POLLHUP | c.POLLERR) == 0) return false;
    return std.mem.findScalar(i32, peers, descriptor.fd) != null;
}

test "forwarded hangups are writable only after libslirp disables reads" {
    const t = std.testing;
    var poll = std.c.pollfd{ .fd = 14, .events = c.POLLOUT, .revents = c.POLLHUP };
    try t.expect(disconnectedWriter(poll, &.{14}));
    try t.expect(!disconnectedWriter(poll, &.{15}));
    poll.events |= c.POLLIN;
    try t.expect(!disconnectedWriter(poll, &.{14}));
    poll.events = c.POLLOUT;
    poll.revents = c.POLLOUT;
    try t.expect(!disconnectedWriter(poll, &.{14}));
}

pub fn dnsReply(self: *Nat, bytes: []const u8) void {
    _ = receive(bytes.ptr, bytes.len, self);
}

fn run(self: *Nat, stack: *c.Slirp, id: u64) void {
    defer c.slirp_cleanup(stack);
    var resolver = @import("Resolver.zig"){};
    defer resolver.deinit();
    self.polls[0] = .{ .fd = self.pair[1], .events = c.POLLIN };
    while (self.active.load(.acquire) == id) {
        self.count = 1;
        var timeout: u32 = std.math.maxInt(u32);
        c.slirp_pollfds_fill_socket(stack, &timeout, add, self);
        if (self.failed.load(.acquire)) break;
        const extra = resolver.prepare(self.polls[self.count..], clock(null), &timeout);
        const delay: i32 = if (timeout == std.math.maxInt(u32))
            -1
        else
            std.math.lossyCast(i32, timeout);
        const n = std.c.poll(&self.polls, @intCast(self.count + extra), delay);
        if (n < 0) {
            if (c.__error().* == c.EINTR) continue;
            break;
        }
        c.slirp_pollfds_poll(stack, 0, ready, self);
        resolver.step(self, self.polls[self.count..][0..extra], clock(null));
        if (self.polls[0].revents != 0) {
            var byte: u8 = undefined;
            if (c.recv(self.pair[1], &byte, 1, c.MSG_DONTWAIT) != 1) break;
            for (0..self.tx.entries.len) |_| {
                const frame = self.tx.peek() orelse break;
                defer self.tx.pop();
                if (frame.id == id and !resolver.input(self, frame.bytes[0..frame.len], clock(null))) c.slirp_input(stack, &frame.bytes, @intCast(frame.len));
            }
        }
        const op = self.change.load(.acquire);
        if (op == .insert or op == .remove) {
            const result = changeForwards(stack, self.requested, op);
            if (result == .failed) break;
            self.complete(result);
        }
        if (self.listener >= 0 and self.sample.swap(false, .acquire)) self.sampleClients();
        if (self.signal) {
            self.signal = false;
            self.wake(self.context);
        }
    } else return;
    self.complete(.failed);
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
