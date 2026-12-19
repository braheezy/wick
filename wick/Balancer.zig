// Linux 6.12.121 arm64 socket(2), accept4(2), connect(2), poll(2),
// getsockopt(SO_ERROR) and shutdown(2), via Zig 0.17.0 std.os.linux.
// Guest PID 1 owns the listeners and both halves of every connection.
// No relay thread, per-packet allocation or blocking call on a data socket.
const std = @import("std");
const linux = std.os.linux;
const net = @import("network.zig");
const dns = @import("discovery.zig");
const Balancer = @This();
const Timestamp = std.Io.Timestamp;
const max_flows = 64;
const Buffer = [16 * 1024]u8;
const Storage = [max_flows][2]Buffer;
pub const descriptors = 2 + 2 * max_flows;
const Mask = std.StaticBitSet(max_flows);
const flags = linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC;

listeners: [2]i32,
port: u16,
name: [63]u8 = undefined,
name_len: usize,
members: std.StaticBitSet(dns.addresses.len) = .empty,
cursor: usize = 0,
active: Mask = .empty,
flows: [max_flows]Flow = undefined,
// Keep payload pages separate so reusing a slot only resets metadata.
buffers: *Storage,

fn close(fd: i32) void {
    if (fd >= 0 and linux.close(fd) != 0) std.process.exit(53);
}

fn socket() !i32 {
    const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | flags, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    return @intCast(raw);
}

fn listen(ip: [4]u8, port: u16) !i32 {
    const fd = try socket();
    errdefer close(fd);
    const one: i32 = 1;
    const bytes = std.mem.asBytes(&one);
    if (linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, bytes, bytes.len) != 0)
        return error.SocketOption;
    const address = net.address(ip, port);
    if (linux.bind(fd, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0)
        return error.BindFailed;
    if (linux.listen(fd, max_flows) != 0) return error.ListenFailed;
    return fd;
}

pub fn create(name: []const u8, port: u16, published: bool) !*Balancer {
    std.debug.assert(dns.valid(name) and port != 0);
    const self = try std.heap.page_allocator.create(Balancer);
    errdefer std.heap.page_allocator.destroy(self);
    const buffers = try std.heap.page_allocator.create(Storage);
    errdefer std.heap.page_allocator.destroy(buffers);
    const internal = try listen(dns.vip, port);
    errdefer close(internal);
    const external = if (published) blk: {
        const ip = @import("link.zig").guest;
        try net.configureLink("eth0", ip);
        break :blk try listen(ip, port);
    } else -1;
    self.* = .{ .buffers = buffers, .listeners = .{ internal, external }, .port = port, .name_len = name.len };
    @memcpy(self.name[0..name.len], name);
    return self;
}

pub fn label(self: *const Balancer) []const u8 {
    return self.name[0..self.name_len];
}

pub fn destroy(self: *Balancer) void {
    for (self.listeners) |fd| close(fd);
    var iter = self.active.iterator(.{});
    while (iter.next()) |i| self.release(i);
    std.heap.page_allocator.destroy(self.buffers);
    std.heap.page_allocator.destroy(self);
}

fn release(self: *Balancer, i: usize) void {
    for (self.flows[i].fds) |fd| close(fd);
    self.active.unset(i);
}

pub fn busy(self: *const Balancer, slot: usize) bool {
    var iter = self.active.iterator(.{});
    while (iter.next()) |i| if (self.flows[i].slot == slot) return true;
    return false;
}

// Retire both sockets before the IP can be handed to another generation.
pub fn remove(self: *Balancer, slot: usize) void {
    self.members.unset(slot);
    var iter = self.active.iterator(.{});
    while (iter.next()) |i| {
        if (self.flows[i].slot == slot) self.release(i);
    }
}

const Pipe = struct {
    begin: usize = 0,
    end: usize = 0,
    eof: bool = false,

    fn pending(self: *const Pipe) bool {
        return self.begin != self.end;
    }

    // Read only when empty. Never propagate FIN ahead of a partial write.
    fn pump(self: *Pipe, bytes: *Buffer, from: i32, to: i32, input: i16, output: i16) !bool {
        if (self.eof) return false;
        var progress = false;
        if (!self.pending()) {
            if (input & (linux.POLL.IN | linux.POLL.HUP) == 0) return false;
            const n = linux.read(from, bytes, bytes.len);
            if (n == 0) {
                self.eof = true;
                if (linux.shutdown(to, linux.SHUT.WR) != 0) return error.Shutdown;
                return true;
            }
            if (n > bytes.len) {
                if (retry(n)) return false;
                return error.Read;
            }
            self.begin = 0;
            self.end = n;
            progress = true;
        } else if (output & linux.POLL.OUT == 0) {
            if (output & linux.POLL.HUP != 0) return error.Write;
            return false;
        }
        const data = bytes[self.begin..self.end];
        const sent = linux.sendto(to, data.ptr, data.len, linux.MSG.NOSIGNAL, null, 0);
        if (sent == 0 or sent > data.len) {
            if (retry(sent)) return progress;
            return error.Write;
        }
        self.begin += sent;
        return true;
    }
};

fn retry(n: usize) bool {
    return linux.errno(n) == .AGAIN or linux.errno(n) == .INTR;
}

const Flow = struct {
    slot: usize,
    fds: [2]i32,
    pipes: [2]Pipe = @splat(.{}),
    connecting: bool,
    last: Timestamp,

    fn remaining(self: *const Flow, now: Timestamp) i32 {
        const limit: i64 = if (self.connecting) 3000 else 120000;
        return @intCast(@max(0, limit - self.last.durationTo(now).toMilliseconds()));
    }

    fn watch(self: *const Flow, pair: *[2]linux.pollfd) void {
        for (pair, 0..) |*p, i| {
            var events: i16 = 0;
            if (self.connecting) {
                if (i == 1) events = linux.POLL.OUT;
            } else {
                if (!self.pipes[i].eof and !self.pipes[i].pending()) events |= linux.POLL.IN;
                if (self.pipes[1 - i].pending()) events |= linux.POLL.OUT;
            }
            p.* = .{ .fd = if (events != 0) self.fds[i] else -1, .events = events, .revents = 0 };
        }
    }

    fn step(self: *Flow, buffers: *[2]Buffer, pair: *const [2]linux.pollfd, now: Timestamp) !bool {
        if (self.remaining(now) == 0) return false;
        const events = pair[0].revents | pair[1].revents;
        if (events == 0) return true;
        if (events & (linux.POLL.ERR | linux.POLL.NVAL) != 0) return false;
        if (self.connecting) {
            var status: i32 = 0;
            var len: linux.socklen_t = @sizeOf(i32);
            if (linux.getsockopt(self.fds[1], linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&status), &len) != 0 or status != 0) return false;
            self.connecting = false;
            self.last = now;
            return true;
        }
        for (&self.pipes, 0..) |*pipe, i| {
            const opposite = 1 - i;
            if (try pipe.pump(&buffers[i], self.fds[i], self.fds[opposite], pair[i].revents, pair[opposite].revents)) self.last = now;
        }
        return !self.pipes[0].eof or !self.pipes[1].eof;
    }
};

fn accept(self: *Balancer, listener: i32, ready: []const u16, now: Timestamp) !void {
    const raw = linux.accept4(listener, null, null, flags);
    if (raw > std.math.maxInt(i32)) return;
    const client: i32 = @intCast(raw);
    errdefer close(client);
    if (ready.len == 0) return error.NoBackend;
    var unused = self.active.iterator(.{ .kind = .unset });
    const index = unused.next() orelse return error.Full;
    const selected = self.cursor % ready.len;
    self.cursor = (selected + 1) % ready.len;
    const slot = ready[selected];
    const backend = try socket();
    errdefer close(backend);
    const addr = net.address(dns.addresses[slot], self.port);
    const result = linux.connect(backend, &addr, @sizeOf(@TypeOf(addr)));
    if (result != 0 and linux.errno(result) != .INPROGRESS) return error.Connect;
    self.flows[index] = .{
        .slot = slot,
        .fds = .{ client, backend },
        .connecting = result != 0,
        .last = now,
    };
    self.active.set(index);
}

pub fn prepare(self: *const Balancer, polls: []linux.pollfd, now: Timestamp, delay: *i32) usize {
    for (self.listeners, polls[0..2]) |fd, *p| {
        p.* = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
    }
    var n: usize = 2;
    var iter = self.active.iterator(.{});
    while (iter.next()) |i| {
        const flow = &self.flows[i];
        flow.watch(polls[n..][0..2]);
        n += 2;
        delay.* = @import("stream_guest.zig").minimum(delay.*, flow.remaining(now));
    }
    return n;
}

// Resolve old watches before accepting new sockets. One accept per listener
// and one bounded transfer per direction leave time for lifecycle commands.
pub fn step(self: *Balancer, polls: []const linux.pollfd, now: Timestamp, pool: anytype) void {
    var n: usize = 2;
    var iter = self.active.iterator(.{});
    while (iter.next()) |i| {
        const keep = self.flows[i].step(&self.buffers[i], polls[n..][0..2], now) catch false;
        if (!keep) self.release(i);
        n += 2;
    }
    std.debug.assert(n == polls.len);
    if (polls[0].revents == 0 and polls[1].revents == 0) return;
    var ready: [dns.addresses.len]u16 = undefined;
    var count: usize = 0;
    var members = self.members.iterator(.{});
    while (members.next()) |slot| {
        if (!pool.routable(slot)) continue;
        ready[count] = @intCast(slot);
        count += 1;
    }
    for (polls[0..2]) |p| {
        if (p.revents & linux.POLL.IN != 0) self.accept(p.fd, ready[0..count], now) catch continue;
    }
}
