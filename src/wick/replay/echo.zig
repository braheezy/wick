// Disposable in-process Ethernet peer. RFC 826 (ARP), RFC 894 (Ethernet),
// RFC 791 §3.1 (IPv4) and RFC 768 (UDP). Never open a host socket.
const std = @import("std");
const link = @import("../network/link.zig");
pub const mac = link.guest_mac;
pub const rounds = link.rounds;
pub const Broker = @import("Broker.zig");
pub const window = @import("http.zig").window;
pub const chunks = @import("http.zig").count;
pub const Peer = struct {
    broker: ?*Broker = null,
    authorized: ?*const bool = null,
    windowed: bool = false,
    // Explicit fault trial only. Lose a request, then one interior reply.
    loss: enum { off, request, reply, done } = .off,
    replies: u64 = 0,
    ipv6: u64 = 0,

    pub fn reset(context: *anyopaque) void {
        const self: *Peer = @ptrCast(@alignCast(context));
        if (self.broker) |broker| {
            if (broker.requested.load(.acquire) != 0) broker.cancel();
        }
    }

    pub fn next(context: *anyopaque, frame: []u8) bool {
        const self: *Peer = @ptrCast(@alignCast(context));
        if (frame.len != 42 + link.payload or !(self.authorized orelse return false).*) return false;
        const broker = self.broker orelse return false;
        if (!broker.next(frame[42..])) return false;
        if (self.loss == .reply and broker.cursor == 5) {
            self.loss = .done;
            if (!broker.next(frame[42..])) return false;
        }
        self.replies +|= 1;
        return true;
    }

    pub fn exchange(context: *anyopaque, frame: []u8) bool {
        const self: *Peer = @ptrCast(@alignCast(context));
        if (frame.len < 42 or !std.mem.eql(u8, frame[6..12], &mac)) return false;
        switch (word(frame[12..])) {
            0x86dd => {
                self.ipv6 +|= 1;
                return false;
            },
            0x0806 => {
                if (!arp(frame[14..])) return false;
            },
            0x0800 => {
                if (!std.mem.eql(u8, frame[0..6], &link.host_mac) or !udp(frame[14..])) return false;
                if (self.broker) |broker| {
                    if (!(self.authorized orelse return false).*) return false;
                    if (self.loss == .request and std.mem.readInt(u32, frame[42..46], .big) == 1) {
                        self.loss = .reply;
                        return false;
                    }
                    const ok = if (self.windowed)
                        broker.begin(frame[42..])
                    else
                        broker.pull(frame[42..]);
                    if (!ok) return false;
                    // RFC 768 permits IPv4 UDP without a checksum.
                    @memset(frame[40..42], 0);
                }
                self.replies +|= 1;
            },
            else => return false,
        }
        frame[0..6].* = mac;
        frame[6..12].* = link.host_mac;
        return true;
    }
};

fn word(bytes: []const u8) u16 {
    return std.mem.readInt(u16, bytes[0..2], .big);
}

fn arp(packet: []u8) bool {
    if (!std.mem.eql(u8, packet[0..8], &.{ 0, 1, 8, 0, 6, 4, 0, 1 }) or
        !std.mem.eql(u8, packet[8..14], &mac) or
        !std.mem.eql(u8, packet[14..18], &link.guest) or
        !std.mem.eql(u8, packet[24..28], &link.host)) return false;
    packet[7] = 2;
    packet[8..14].* = link.host_mac;
    packet[14..18].* = link.host;
    packet[18..24].* = mac;
    packet[24..28].* = link.guest;
    return true;
}

// RFC 1071 §1. Both accepted packet sizes are even and bounded.
fn validSum(bytes: []const u8, initial: u32) bool {
    std.debug.assert(bytes.len % 2 == 0 and bytes.len <= 1500);
    var sum = initial;
    for (0..bytes.len / 2) |i| sum += word(bytes[i * 2 ..]);
    sum = (sum & 0xffff) + (sum >> 16);
    return (sum & 0xffff) + (sum >> 16) == 0xffff;
}

fn udp(ip: []u8) bool {
    if (ip.len != 28 + link.payload or ip[0] != 0x45 or word(ip[2..]) != ip.len or
        word(ip[6..]) & 0xbfff != 0 or ip[8] == 0 or ip[9] != 17 or
        !std.mem.eql(u8, ip[12..16], &link.guest) or !std.mem.eql(u8, ip[16..20], &link.host) or
        !validSum(ip[0..20], 0)) return false;
    const data = ip[20..];
    if (word(data) == 0 or word(data[2..]) != link.port or word(data[4..]) != data.len) return false;
    const pseudo: u32 = 17 + @as(u32, @intCast(data.len));
    if (word(data[6..]) != 0 and !validSum(ip[12..], pseudo)) return false;
    // Swapping the addresses and ports preserves both ones-complement sums.
    ip[12..16].* = link.host;
    ip[16..20].* = link.guest;
    std.mem.swap([2]u8, data[0..2], data[2..4]);
    return true;
}

test "fixed IPv4 UDP wire fixture rejects corruption and reflects only the service" {
    var peer = Peer{};
    var frame: [42 + 1024]u8 = @splat(0x5a);
    frame[0..6].* = link.host_mac;
    frame[6..12].* = mac;
    frame[12..42].* = "\x08\x00\x45\x00\x04\x1c\x00\x00\x40\x00\x40\x11\x22\x3d\x0a\x49\x00\x02\x0a\x49\x00\x01\xab\xcd\x4a\x39\x04\x08\x38\x8e".*;
    for ([_]usize{ 0, 6, 14, 16, 20, 24, 30, 36, 38, 40, 42 }) |i| {
        frame[i] ^= 1;
        try std.testing.expect(!Peer.exchange(&peer, &frame));
        frame[i] ^= 1;
    }
    try std.testing.expect(!Peer.exchange(&peer, frame[0..41]));
    try std.testing.expect(Peer.exchange(&peer, &frame));
    try std.testing.expectEqual(1, peer.replies);
    try std.testing.expectEqual(link.port, word(frame[34..]));
    try std.testing.expectEqual(0xabcd, word(frame[36..]));
    try std.testing.expect(validSum(frame[14..34], 0));
    try std.testing.expect(validSum(frame[26..], 17 + 1032));
}

test "ARP answers only for the configured IPv4 peer" {
    var peer = Peer{};
    var frame: [42]u8 = @splat(0);
    @memset(frame[0..6], 0xff);
    frame[6..12].* = mac;
    frame[12..22].* = .{ 8, 6, 0, 1, 8, 0, 6, 4, 0, 1 };
    frame[22..28].* = mac;
    frame[28..32].* = link.guest;
    try std.testing.expect(!Peer.exchange(&peer, &frame));
    frame[38..42].* = link.host;
    try std.testing.expect(Peer.exchange(&peer, &frame));
    try std.testing.expectEqual(2, word(frame[20..]));
    try std.testing.expectEqualSlices(u8, &link.host_mac, frame[22..28]);
    try std.testing.expectEqualSlices(u8, &link.guest, frame[38..42]);
    try std.testing.expectEqual(0, peer.replies);
}

test "initial NIC reset preserves the unopened service and later reset revokes it" {
    var broker: Broker = undefined;
    try broker.start(std.testing.io, true);
    defer broker.shutdown();
    var peer = Peer{ .broker = &broker };
    Peer.reset(&peer);
    var request = @import("http.zig").request(0);
    try std.testing.expect(broker.pull(&request));
    Peer.reset(&peer);
    try std.testing.expect(broker.stop.load(.acquire));
}
