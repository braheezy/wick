//! Exercise the embedded libslirp through the same callbacks as both VM helpers.
const std = @import("std");
const t = std.testing;
const Nat = @import("network/Nat.zig");
const publish = @import("network/publish.zig");

test "pinned libslirp headers match the linked runtime" {
    const c = @import("c");
    try t.expectEqualStrings("4.9.8", c.SLIRP_VERSION_STRING);
    try t.expectEqualStrings(c.SLIRP_VERSION_STRING, std.mem.span(c.slirp_version_string()));
}

fn wake(_: *anyopaque) void {}

test "libslirp rejects a busy port, updates a live stack and releases listeners" {
    var context: u8 = 0;
    var nat = Nat{ .context = &context, .wake = wake };
    try nat.init();
    defer nat.deinit();

    var request = publish.Set{};
    request.entries[0] = .{ .host = 0, .guest = 8080 };
    request.len = 1;
    const first = try nat.acquire(request, null, false);
    try t.expect(first.entries[0].host != 0);
    try t.expectError(error.PortUnavailable, nat.acquire(first, null, false));
    try t.expectEqual(1, nat.users);

    const second = try nat.acquire(request, null, false);
    try t.expect(!second.conflicts(&first));
    nat.release(second);
    const rebound = try nat.acquire(second, null, false);
    nat.release(rebound);
    nat.release(first);
    try t.expect(nat.thread == null);

    const restarted = try nat.acquire(first, null, false);
    nat.release(restarted);
    try t.expect(!nat.failed.load(.acquire));
}

test "libslirp builder listener supports cleanup before and after activation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |activate| {
        var context: u8 = 0;
        var nat = Nat{ .context = &context, .wake = wake };
        try nat.init();
        defer nat.deinit();
        try t.expectError(error.InvalidSocketPath, nat.prepareBuilder(""));
        var buf: [104]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/{s}", .{
            tmp.sub_path, if (activate) "live" else "pending",
        });
        try nat.prepareBuilder(path);
        try t.expect(nat.listener >= 0 and nat.pending != null);
        if (activate) {
            try nat.activateBuilder();
            try t.expect(nat.pending == null and nat.thread != null);
            nat.stop();
            try t.expect(!nat.failed.load(.acquire));
        }
    }
}

const link = @import("network/link.zig");
const Guest = struct {
    arp: bool = false,
    response: ?[54]u8 = null,
    established: bool = false,

    // Ethernet II, RFC 826 ARP and RFC 791/9293 IPv4/TCP. A host connection
    // must resolve the guest MAC and send a SYN before it can carry data.
    pub fn inject(self: *Guest, bytes: []const u8) !void {
        if (bytes.len < 42) return error.ShortFrame;
        switch (std.mem.readInt(u16, bytes[12..14], .big)) {
            0x0806 => {
                try t.expectEqualSlices(u8, &.{ 0, 1 }, bytes[20..22]);
                try t.expectEqualSlices(u8, &link.guest, bytes[38..42]);
                self.arp = true;
            },
            0x0800 => {
                try t.expectEqualSlices(u8, &link.guest_mac, bytes[0..6]);
                try t.expectEqualSlices(u8, &link.guest, bytes[30..34]);
                try t.expectEqual(6, bytes[23]);
                const tcp = 14 + @as(usize, bytes[14] & 15) * 4;
                if (tcp < 34 or bytes.len < tcp + 20) return error.ShortTcp;
                try t.expectEqual(8080, std.mem.readInt(u16, bytes[tcp + 2 ..][0..2], .big));
                if (bytes[tcp + 13] & 2 != 0) {
                    self.response = synAck(bytes, tcp);
                } else {
                    try t.expect(bytes[tcp + 13] & 16 != 0);
                    try t.expectEqual(2, std.mem.readInt(u32, bytes[tcp + 8 ..][0..4], .big));
                    self.established = true;
                }
            },
            else => return error.UnexpectedFrame,
        }
    }
};

// RFC 1071 section 1. Both the IPv4 header and TCP pseudoheader test
// vectors contain only complete 16-bit words.
fn checksum(bytes: []const u8) [2]u8 {
    std.debug.assert(bytes.len == 20 or bytes.len == 32);
    var sum: u32 = 0;
    for (0..bytes.len / 2) |i| sum += std.mem.readInt(u16, bytes[2 * i ..][0..2], .big);
    sum = (sum & 0xffff) + (sum >> 16);
    sum = (sum & 0xffff) + (sum >> 16);
    return @bitCast(std.mem.nativeToBig(u16, ~@as(u16, @intCast(sum))));
}

fn synAck(syn: []const u8, tcp: usize) [54]u8 {
    var pkt: [54]u8 = @splat(0);
    @memcpy(pkt[0..6], syn[6..12]);
    @memcpy(pkt[6..12], &link.guest_mac);
    @memcpy(pkt[12..24], &[_]u8{ 8, 0, 0x45, 0, 0, 40, 0, 1, 0, 0, 64, 6 });
    @memcpy(pkt[26..30], &link.guest);
    @memcpy(pkt[30..34], syn[26..30]);
    @memcpy(pkt[24..26], &checksum(pkt[14..34]));
    @memcpy(pkt[34..36], syn[tcp + 2 ..][0..2]);
    @memcpy(pkt[36..38], syn[tcp..][0..2]);
    pkt[41] = 1;
    const seq = std.mem.readInt(u32, syn[tcp + 4 ..][0..4], .big);
    std.mem.writeInt(u32, pkt[42..46], seq +% 1, .big);
    @memcpy(pkt[46..50], &[_]u8{ 0x50, 0x12, 0x20, 0 });
    const pseudo = pkt[26..34].* ++ [_]u8{ 0, 6, 0, 20 } ++ pkt[34..54].*;
    @memcpy(pkt[50..52], &checksum(&pseudo));
    return pkt;
}

test "published port resolves ARP and completes a TCP handshake" {
    const c = @import("c");
    var guest = Guest{};
    var nat = Nat{ .context = &guest, .wake = wake };
    try nat.init();
    defer nat.deinit();
    var request = publish.Set{};
    request.entries[0] = .{ .host = 0, .guest = 8080 };
    request.len = 1;
    const published = try nat.acquire(request, null, false);
    defer nat.release(published);

    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    defer _ = c.close(fd);
    var addr = std.mem.zeroes(c.struct_sockaddr_in);
    addr.sin_len = @sizeOf(@TypeOf(addr));
    addr.sin_family = c.AF_INET;
    addr.sin_addr.s_addr = @bitCast(link.local);
    addr.sin_port = std.mem.nativeToBig(u16, published.entries[0].host);
    if (c.connect(fd, @ptrCast(&addr), addr.sin_len) != 0) return error.ConnectFailed;

    const gateway = [_]u8{ 0x52, 0x55 } ++ link.host;
    var reply = gateway ++ link.guest_mac ++ [_]u8{ 8, 6, 0, 1, 8, 0, 6, 4, 0, 2 } ++
        link.guest_mac ++ link.guest ++ gateway ++ link.host;
    for (0..200) |_| {
        try nat.service(&guest);
        if (guest.established) return;
        if (guest.response) |*response| {
            try t.expect(Nat.transmit(&nat, response));
            guest.response = null;
        }
        if (guest.arp) {
            guest.arp = false;
            try t.expect(Nat.transmit(&nat, &reply));
        }
        try std.Io.sleep(t.io, .fromMilliseconds(5), .awake);
    }
    return error.HandshakeTimeout;
}

// RFC 768 and RFC 791. An IPv4 UDP checksum of zero means omitted.
fn udpReply(destination: u16) [43]u8 {
    const gateway = [_]u8{ 0x52, 0x55 } ++ link.host;
    var packet = gateway ++ link.guest_mac ++ [_]u8{ 8, 0, 0x45, 0, 0, 29, 0, 1, 0, 0, 64, 17, 0, 0 } ++
        link.guest ++ link.host ++ [_]u8{ 0x1f, 0x90, 0, 0, 0, 9, 0, 0, 'u' };
    @memcpy(packet[24..26], &checksum(packet[14..34]));
    std.mem.writeInt(u16, packet[36..38], destination, .big);
    return packet;
}

const UdpGuest = struct {
    source_port: u16 = 0,
    pub fn inject(self: *UdpGuest, bytes: []const u8) !void {
        if (bytes.len >= 43 and bytes[23] == 17 and bytes[42] == 'q') self.source_port = std.mem.readInt(u16, bytes[34..36], .big);
    }
};

test "published UDP only replies to a recent sender on this listener" {
    const c = @import("c");
    var guest = UdpGuest{};
    var nat = Nat{ .context = &guest, .wake = wake };
    try nat.init();
    defer nat.deinit();
    var request = publish.Set{};
    request.entries[0] = .{ .host = 0, .guest = 8080, .protocol = .udp };
    request.len = 1;
    const published = try nat.acquire(request, null, false);
    defer nat.release(published);

    var peers: [2]std.c.pollfd = @splat(.{ .fd = -1, .events = c.POLLIN });
    defer for (peers) |peer| {
        if (peer.fd >= 0) _ = c.close(peer.fd);
    };
    var addr = std.mem.zeroes(c.struct_sockaddr_in);
    addr.sin_len = @sizeOf(@TypeOf(addr));
    addr.sin_family = c.AF_INET;
    addr.sin_addr.s_addr = @bitCast(link.local);
    var ports: [2]u16 = undefined;
    for (&peers, &ports) |*peer, *port| {
        peer.fd = c.socket(c.AF_INET, c.SOCK_DGRAM, 0);
        if (peer.fd < 0) return error.SocketFailed;
        addr.sin_port = 0;
        if (c.bind(peer.fd, @ptrCast(&addr), addr.sin_len) != 0) return error.BindFailed;
        var len: c.socklen_t = addr.sin_len;
        if (c.getsockname(peer.fd, @ptrCast(&addr), &len) != 0) return error.SocketFailed;
        port.* = std.mem.bigToNative(u16, addr.sin_port);
    }
    addr.sin_port = std.mem.nativeToBig(u16, published.entries[0].host);
    if (c.connect(peers[0].fd, @ptrCast(&addr), addr.sin_len) != 0) return error.ConnectFailed;
    const gateway = [_]u8{ 0x52, 0x55 } ++ link.host;
    var arp = gateway ++ link.guest_mac ++ [_]u8{ 8, 6, 0, 1, 8, 0, 6, 4, 0, 2 } ++
        link.guest_mac ++ link.guest ++ gateway ++ link.host;
    for (0..100) |_| {
        try t.expect(Nat.transmit(&nat, &arp));
        try nat.service(&guest);
        if (guest.source_port != 0) break;
        try t.expectEqual(1, c.send(peers[0].fd, "q", 1, 0));
        try std.Io.sleep(t.io, .fromMilliseconds(5), .awake);
    }
    try t.expect(guest.source_port != 0);
    // The virtual gateway translates the peer tuple. Reply to the observed UDP source.
    var unsolicited = udpReply(if (guest.source_port == ports[1]) ports[0] else ports[1]);
    var allowed = udpReply(guest.source_port);
    try t.expect(Nat.transmit(&nat, &unsolicited));
    try t.expect(Nat.transmit(&nat, &allowed));
    try nat.service(&guest);
    try t.expectEqual(1, std.c.poll(&peers, 2, 1000));
    try t.expectEqual(0, peers[1].revents);
    var byte: [1]u8 = undefined;
    try t.expectEqual(1, c.recv(peers[0].fd, &byte, 1, c.MSG_DONTWAIT));
    try t.expectEqual('u', byte[0]);
}

test "unpublished egress shares the stack with other slots and survives release" {
    var context: u8 = 0;
    var nat = Nat{ .context = &context, .wake = wake };
    try nat.init();
    defer nat.deinit();
    const first = try nat.acquire(.{}, 0, false);
    const second = try nat.acquire(.{}, 1, false);
    nat.release(first);
    try t.expect(nat.thread != null);
    nat.release(second);
    try t.expect(nat.thread == null);
}

test "ranged TCP and UDP requests skip occupied ports and keep relay slots concrete" {
    var context: u8 = 0;
    var nat = Nat{ .context = &context, .wake = wake };
    try nat.init();
    defer nat.deinit();
    for ([_]publish.Protocol{ .tcp, .udp }) |protocol| {
        var req = publish.Set{};
        req.entries[0] = .{ .host = 0, .guest = 8080, .protocol = protocol };
        req.len = 1;
        const first = try nat.acquire(req, 1, false);
        defer nat.release(first);
        const busy = first.entries[0].host;
        req.entries[0].range = .{ .first = busy, .last = busy };
        try t.expectError(error.PortUnavailable, nat.acquire(req, 2, false));
        const start = @min(busy, 65520);
        req.entries[0].range = .{ .first = start, .last = start + 15 };
        req.entries[1] = req.entries[0];
        req.entries[1].guest = 8081;
        req.len = 2;
        const second = try nat.acquire(req, 2, false);
        defer nat.release(second);
        try t.expect(second.entries[0].host != second.entries[1].host);
        for (second.slice()) |b| {
            try t.expect(b.host >= start and b.host <= start + 15);
            try t.expect(b.host != busy and b.range == null);
        }
        for (req.relays(2, false).slice()) |relay| try t.expect(relay.host != 0 and relay.range == null);
    }
}

test "overlapping TCP and UDP ranges leave the constrained mapping its only free port" {
    var context: u8 = 0;
    var nat = Nat{ .context = &context, .wake = wake };
    try nat.init();
    defer nat.deinit();
    for ([_]publish.Protocol{ .tcp, .udp }) |protocol| {
        var req = publish.Set{};
        req.entries[0] = .{ .host = 0, .guest = 80, .protocol = protocol, .range = .{ .first = 32000, .last = 32100 } };
        req.len = 1;
        const free = try nat.acquire(req, 1, false);
        const busy = try nat.acquire(req, 2, false);
        defer nat.release(busy);
        nat.release(free);
        req.entries[1] = req.entries[0];
        req.entries[1].guest = 81;
        req.entries[1].range.?.last = busy.entries[0].host;
        req.len = 2;
        const assigned = try nat.acquire(req, 3, false);
        defer nat.release(assigned);
        try t.expectEqual(free.entries[0].host, assigned.entries[1].host);
        try t.expect(assigned.entries[0].host > busy.entries[0].host);
        try t.expectEqual(80, assigned.entries[0].guest);
        try t.expectEqual(81, assigned.entries[1].guest);
    }
}

test "preflight hints steer separate services regardless of start order and retry a busy choice" {
    var context: u8 = 0;
    var nat = Nat{ .context = &context, .wake = wake };
    try nat.init();
    defer nat.deinit();
    for ([_]publish.Protocol{ .tcp, .udp }) |protocol| {
        var request = publish.Set{};
        request.entries[0] = .{ .host = 0, .guest = 80, .protocol = protocol, .range = .{ .first = 32200, .last = 32300 } };
        request.len = 1;
        const first = try nat.acquire(request, 1, false);
        const second = try nat.acquire(request, 2, false);
        nat.release(second);
        nat.release(first);
        var hints: publish.Hints = @splat(0);
        hints[0] = second.entries[0].host;
        try request.prefer(hints);
        const early = try nat.acquire(request, 2, false);
        defer nat.release(early);
        try t.expectEqual(second.entries[0].host, early.entries[0].host);
        const late = try nat.acquire(request, 1, false);
        defer nat.release(late);
        try t.expectEqual(first.entries[0].host, late.entries[0].host);
    }
}
