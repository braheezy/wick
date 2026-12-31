// PID 1 multiplexes external questions over connected UDP sockets.
// RFC 1035 §4.1.1, RFC 5452 §9.1. Validate the peer, ID and question.
const std = @import("std");
const linux = std.os.linux;
const net = @import("network.zig");
const Forward = @This();
const Upstreams = @import("Upstreams.zig");
const Entry = struct {
    slot: usize = 0,
    servers: Upstreams = .{},
    index: usize = 0,

    size: usize = 0,
    client: linux.sockaddr.in = undefined,
    started: std.Io.Timestamp = undefined,
    id: u16 = undefined,
    query: [512]u8 = undefined,
    fn transmit(entry: *Entry) bool {
        var packet: [512]u8 = undefined;
        @memcpy(packet[0..entry.size], entry.query[0..entry.size]);
        std.mem.writeInt(u16, packet[0..2], entry.id, .big);
        while (entry.index < entry.servers.count) : (entry.index += 1) {
            const socket = entry.servers.fds[entry.index];
            if (linux.sendto(socket, &packet, entry.size, linux.MSG.DONTWAIT, null, 0) == entry.size) return true;
        }
        return false;
    }

    fn remaining(entry: *const Entry, time: std.Io.Timestamp) i32 {
        const deadline = 2500 * (entry.index + 1) / entry.servers.count;
        return @intCast(@max(0, @as(i64, @intCast(deadline)) - entry.started.durationTo(time).toMilliseconds()));
    }
};

fd: i32 = -1,
next: u16 = 0,
pending: [64]Entry = @splat(.{}),

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
}

pub fn open(self: *Forward) !void {
    const raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    const fd: i32 = @intCast(raw);
    errdefer _ = linux.close(fd);
    const addr = net.address(.{ 10, 73, 0, 3 }, 53);
    if (linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)) != 0) return error.NoResolver;
    self.fd = fd;
}

fn failure(fd: i32, client: linux.sockaddr.in, query: []u8) void {
    query[2] |= 0x80;
    query[3] = 0x82;
    _ = linux.sendto(fd, query.ptr, query.len, 0, @ptrCast(&client), @sizeOf(linux.sockaddr.in));
}

pub fn submit(self: *Forward, fd: i32, client: linux.sockaddr.in, packet: []u8, slot: usize, custom: ?Upstreams) void {
    var name: [256:0]u8 = undefined;
    const question = @import("question.zig").parse(packet, &name) orelse return;
    const query = packet[0..question.end];
    @memset(query[10..12], 0);
    const servers = custom orelse Upstreams{ .count = 1, .fds = .{ self.fd, -1, -1 } };
    for (0..self.pending.len) |_| {
        self.next +%= 1;
        const entry = &self.pending[self.next % self.pending.len];
        if (entry.size != 0) continue;
        entry.id = self.next;
        entry.client = client;
        entry.started = now();
        @memcpy(entry.query[0..query.len], query);
        entry.slot = slot;
        entry.servers = servers;
        entry.index = 0;
        entry.size = query.len;
        if (entry.transmit()) return;
        entry.size = 0;
        break;
    }
    failure(fd, client, query);
}

pub fn cancel(self: *Forward, slot: usize) void {
    for (&self.pending) |*entry| {
        if (entry.size != 0 and entry.slot == slot) entry.size = 0;
    }
}

pub fn prepare(self: *Forward, delay: *i32, polls: []linux.pollfd) usize {
    const time = now();
    var used: usize = 0;
    for (&self.pending) |*entry| {
        if (entry.size == 0) continue;
        const left = entry.remaining(time);
        if (delay.* < 0 or delay.* > left) delay.* = left;
        polls[used] = .{ .fd = entry.servers.fds[entry.index], .events = linux.POLL.IN, .revents = 0 };
        used += 1;
    }
    return used;
}

pub fn step(self: *Forward, fd: i32, polls: []const linux.pollfd) void {
    for (polls) |poll| if (poll.revents != 0) self.receive(fd, poll.fd);
    const time = now();
    for (&self.pending) |*entry| {
        if (entry.size == 0 or entry.remaining(time) != 0) continue;
        entry.index += 1;
        if (entry.transmit()) continue;
        failure(fd, entry.client, entry.query[0..entry.size]);
        entry.size = 0;
    }
}

fn receive(self: *Forward, fd: i32, socket: i32) void {
    var buf: [512]u8 = undefined;
    const size = linux.recvfrom(socket, &buf, buf.len, linux.MSG.TRUNC | linux.MSG.DONTWAIT, null, null);
    if (size > buf.len or size < 12 or buf[2] & 0x80 == 0) return;
    const id = std.mem.readInt(u16, buf[0..2], .big);
    const entry = &self.pending[id % self.pending.len];
    if (entry.size == 0 or entry.id != id or entry.servers.fds[entry.index] != socket or size < entry.size) return;
    if (!std.mem.eql(u8, buf[12..entry.size], entry.query[12..entry.size])) return;
    @memcpy(buf[0..2], entry.query[0..2]);
    _ = linux.sendto(fd, &buf, size, 0, @ptrCast(&entry.client), @sizeOf(linux.sockaddr.in));
    entry.size = 0;
}
