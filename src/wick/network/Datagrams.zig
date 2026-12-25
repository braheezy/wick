// Linux v6.12.121 arm64 socket(2), connect(2), recvfrom(2), sendto(2),
// poll(2). PID 1 owns one connected backend per listener/source tuple.
// Listeners belong to Balancer. Retire peers before reusing a listener fd.
const std = @import("std");
const linux = std.os.linux;
const Time = std.Io.Timestamp;
const Address = linux.sockaddr.in;
const Self = @This();

pub const capacity = 64;
const Peer = struct {
    listener: i32,
    source: Address,
    backend: i32,
    last: Time,

    fn remaining(self: Peer, now: Time) i32 {
        return @intCast(@max(0, 120000 - self.last.durationTo(now).toMilliseconds()));
    }
};

peers: [capacity]?Peer = @splat(null),
// A single scratch buffer for both directions, including empty datagrams.
packet: [65507]u8 = @splat(0),

fn retire(entry: *?Peer) void {
    if (linux.close(entry.*.?.backend) != 0) std.process.exit(53);
    entry.* = null;
}

pub fn remove(self: *Self, listener: i32) void {
    for (&self.peers) |*entry| {
        const peer = entry.* orelse continue;
        if (peer.listener == listener) retire(entry);
    }
}

fn select(self: *Self, listener: i32, source: Address) *?Peer {
    var vacant: ?*?Peer = null;
    var oldest = &self.peers[0];
    for (&self.peers) |*entry| {
        const peer = entry.* orelse {
            vacant = entry;
            continue;
        };
        if (peer.listener == listener and peer.source.port == source.port and peer.source.addr == source.addr)
            return entry;
        if (vacant == null and peer.last.nanoseconds < oldest.*.?.last.nanoseconds) oldest = entry;
    }
    if (vacant) |entry| return entry;
    retire(oldest);
    return oldest;
}

pub fn forward(self: *Self, listener: i32, target: Address, now: Time) void {
    var source = std.mem.zeroes(Address);
    var len: linux.socklen_t = @sizeOf(Address);
    const n = linux.recvfrom(listener, &self.packet, self.packet.len, linux.MSG.TRUNC, @ptrCast(&source), &len);
    if (n > self.packet.len or len != @sizeOf(Address)) return;
    // Only the virtual gateway can originate a published host datagram.
    if (source.addr != @as(u32, @bitCast(@import("link.zig").host)) or source.port == 0) return;
    const entry = self.select(listener, source);
    if (entry.* == null) {
        const raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (raw > std.math.maxInt(i32)) return;
        const fd: i32 = @intCast(raw);
        if (linux.connect(fd, &target, @sizeOf(Address)) != 0) {
            _ = linux.close(fd);
            return;
        }
        entry.* = .{ .listener = listener, .source = source, .backend = fd, .last = now };
    }
    const peer = &entry.*.?;
    if (linux.sendto(peer.backend, &self.packet, n, 0, null, 0) == n) peer.last = now;
}

pub fn prepare(self: *const Self, polls: []linux.pollfd, now: Time, delay: *i32) usize {
    var count: usize = 0;
    for (self.peers) |entry| {
        const peer = entry orelse continue;
        polls[count] = .{ .fd = peer.backend, .events = linux.POLL.IN, .revents = 0 };
        count += 1;
        delay.* = @import("../guest/stream_guest.zig").minimum(delay.*, peer.remaining(now));
    }
    return count;
}

pub fn step(self: *Self, polls: []const linux.pollfd, now: Time) void {
    var count: usize = 0;
    for (&self.peers) |*entry| {
        const peer = entry.* orelse continue;
        const p = polls[count];
        count += 1;
        if (peer.remaining(now) == 0 or p.revents & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) {
            retire(entry);
            continue;
        }
        if (p.revents & linux.POLL.IN == 0) continue;
        const n = linux.recvfrom(peer.backend, &self.packet, self.packet.len, linux.MSG.TRUNC, null, null);
        if (n > self.packet.len) continue;
        if (linux.sendto(peer.listener, &self.packet, n, 0, @ptrCast(&peer.source), @sizeOf(Address)) == n)
            entry.*.?.last = now;
    }
    std.debug.assert(count == polls.len);
}
