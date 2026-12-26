// PID 1 multiplexes external questions over one connected UDP socket.
// RFC 1035 §4.1.1, RFC 5452 §9.1. Validate the peer, ID and question.
const std = @import("std");
const linux = std.os.linux;
const net = @import("network.zig");
const Forward = @This();
const Entry = struct {
    size: usize = 0,
    client: linux.sockaddr.in = undefined,
    started: std.Io.Timestamp = undefined,
    id: u16 = undefined,
    query: [512]u8 = undefined,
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

pub fn submit(self: *Forward, fd: i32, client: linux.sockaddr.in, packet: []u8) void {
    var name: [256:0]u8 = undefined;
    const question = @import("question.zig").parse(packet, &name) orelse return;
    const query = packet[0..question.end];
    @memset(query[10..12], 0);
    if (self.fd >= 0) for (0..self.pending.len) |_| {
        self.next +%= 1;
        const entry = &self.pending[self.next % self.pending.len];
        if (entry.size != 0) continue;
        entry.id = self.next;
        entry.client = client;
        entry.started = now();
        @memcpy(entry.query[0..query.len], query);
        std.mem.writeInt(u16, query[0..2], entry.id, .big);
        if (linux.sendto(self.fd, query.ptr, query.len, 0, null, 0) == query.len) {
            entry.size = query.len;
            return;
        }
        @memcpy(query[0..2], entry.query[0..2]);
        break;
    };
    failure(fd, client, query);
}

pub fn prepare(self: *Forward, delay: *i32) linux.pollfd {
    const time = now();
    for (&self.pending) |*entry| {
        if (entry.size == 0) continue;
        const left: i32 = @intCast(@max(0, 2500 - entry.started.durationTo(time).toMilliseconds()));
        if (delay.* < 0 or delay.* > left) delay.* = left;
    }
    return .{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 };
}

pub fn step(self: *Forward, fd: i32, poll: linux.pollfd) void {
    if (poll.revents != 0) self.receive(fd);
    const time = now();
    for (&self.pending) |*entry| {
        if (entry.size == 0 or entry.started.durationTo(time).toMilliseconds() < 2500) continue;
        failure(fd, entry.client, entry.query[0..entry.size]);
        entry.size = 0;
    }
}

fn receive(self: *Forward, fd: i32) void {
    var buf: [512]u8 = undefined;
    const size = linux.recvfrom(self.fd, &buf, buf.len, linux.MSG.TRUNC, null, null);
    if (size > buf.len or size < 12 or buf[2] & 0x80 == 0) return;
    const id = std.mem.readInt(u16, buf[0..2], .big);
    const entry = &self.pending[id % self.pending.len];
    if (entry.size == 0 or entry.id != id or size < entry.size) return;
    if (!std.mem.eql(u8, buf[12..entry.size], entry.query[12..entry.size])) return;
    @memcpy(buf[0..2], entry.query[0..2]);
    _ = linux.sendto(fd, &buf, size, 0, @ptrCast(&entry.client), @sizeOf(linux.sockaddr.in));
    entry.size = 0;
}
