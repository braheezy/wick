// macOS 26 SDK dns_sd.h DNSServiceQueryRecord, DNSServiceRefSockFD,
// DNSServiceProcessResult. The NAT worker owns all refs, poll entries
// and copied frames. No callback can outlive its slot or the stack.
const std = @import("std");
const c = @import("c");
const Resolver = @This();
pub const capacity = 64;
slots: [capacity]Lookup = @splat(.{}),
const dns_offset = 42;
const server = [_]u8{
    10,
    73,
    0,
    3,
};

const Lookup = struct {
    ref: c.DNSServiceRef = null,
    deadline: i64 = 0,
    kind: u16 = 0,
    complete: bool = false,
    used: usize = 0,
    frame: [dns_offset + 512]u8 = undefined,

    fn close(self: *Lookup) void {
        if (self.ref) |ref| c.DNSServiceRefDeallocate(ref);
        self.ref = null;
    }

    fn start(self: *Lookup, packet: []const u8, time: i64) bool {
        var name: [256:0]u8 = undefined;
        const q = @import("question.zig").parse(packet[dns_offset..], &name) orelse return false;
        self.used = dns_offset + q.end;
        self.kind = q.kind;
        self.complete = false;
        self.deadline = time + 2 * std.time.ns_per_s;
        const b = &self.frame;
        @memcpy(b[0..self.used], packet[0..self.used]);
        @memcpy(b[0..6], packet[6..12]);
        @memcpy(b[6..12], packet[0..6]);
        @memcpy(b[26..30], &server);
        @memcpy(b[30..34], packet[26..30]);
        @memcpy(b[34..36], packet[36..38]);
        @memcpy(b[36..38], packet[34..36]);
        @memset(b[40..42], 0);
        const dns = b[dns_offset..];
        dns[2] |= 0x80;
        dns[3] = 0x80;
        @memset(dns[10..12], 0);
        // Only self-contained record data can be copied into a new message.
        switch (q.kind) {
            1, 16, 28, 33 => {},
            else => {
                dns[3] |= 4;
                return false;
            },
        }
        if (c.DNSServiceQueryRecord(&self.ref, c.kDNSServiceFlagsReturnIntermediates, 0, &name, q.kind, 1, answer, self) != 0) {
            self.ref = null;
            dns[3] |= 2;
            return false;
        }
        return true;
    }

    fn answer(_: c.DNSServiceRef, flags: u32, _: u32, err: c.DNSServiceErrorType, _: [*c]const u8, kind: u16, class: u16, len: u16, data: ?*const anyopaque, ttl: u32, ctx: ?*anyopaque) callconv(.c) void {
        // SAFETY: start registers a stable slot until close on this thread.
        const self: *Lookup = @ptrCast(@alignCast(ctx.?));
        if (self.complete) return;
        const dns = self.frame[dns_offset..];
        if (err != 0) {
            self.complete = true;
            if (err != c.kDNSServiceErr_NoSuchRecord) dns[3] |= 2;
            return;
        }
        if (kind != self.kind or class != 1 or flags & c.kDNSServiceFlagsAdd == 0 or data == null) return;
        self.complete = flags & c.kDNSServiceFlagsMoreComing == 0;
        if (self.used + 12 + len > self.frame.len) {
            dns[2] |= 2;
            self.complete = true;
            return;
        }
        const record = self.frame[self.used..];
        @memcpy(record[0..2], &[_]u8{ 0xc0, 0x0c });
        put(record[2..4], kind);
        put(record[4..6], 1);
        std.mem.writeInt(u32, record[6..10], ttl, .big);
        put(record[10..12], len);
        // SAFETY: dns_sd supplies len bytes during this callback.
        const bytes: [*]const u8 = @ptrCast(data.?);
        @memcpy(record[12..][0..len], bytes[0..len]);
        dns[7] += 1;
        self.used += 12 + len;
    }

    // RFC 791 §3.1 and RFC 768. IPv4 permits an omitted UDP checksum.
    fn finish(self: *Lookup, owner: anytype) void {
        const b = &self.frame;
        put(b[16..18], self.used - 14);
        put(b[38..40], self.used - 34);
        b[22] = 64;
        put(b[24..26], 0);
        var sum: u32 = 0;
        for (0..10) |i| sum += std.mem.readInt(u16, b[14 + i * 2 ..][0..2], .big);
        while (sum > 65535) sum = (sum & 65535) + (sum >> 16);
        put(b[24..26], 65535 - sum);
        owner.dnsReply(b[0..self.used]);
        self.close();
    }
};

fn put(dest: *[2]u8, value: usize) void {
    std.mem.writeInt(u16, dest, @intCast(value), .big);
}

pub fn deinit(self: *Resolver) void {
    for (&self.slots) |*slot| slot.close();
}

pub fn input(self: *Resolver, owner: anytype, packet: []const u8, time: i64) bool {
    if (packet.len < dns_offset or !std.mem.eql(u8, packet[12..15], &.{ 8, 0, 0x45 }) or packet[23] != 17) return false;
    if (!std.mem.eql(u8, packet[30..34], &server) or !std.mem.eql(u8, packet[36..38], &.{ 0, 53 })) return false;
    const len = std.mem.readInt(u16, packet[16..18], .big);
    if (len < 28 or len + @as(usize, 14) > packet.len or packet[20] & 0x3f != 0 or packet[21] != 0) return true;
    if (std.mem.readInt(u16, packet[38..40], .big) != len - 20) return true;
    for (&self.slots) |*slot| {
        if (slot.ref != null) continue;
        slot.used = 0;
        if (!slot.start(packet[0 .. 14 + len], time) and slot.used != 0) slot.finish(owner);
        return true;
    }
    return true;
}

pub fn prepare(self: *Resolver, polls: []std.c.pollfd, time: i64, timeout: *u32) usize {
    var n: usize = 0;
    for (&self.slots) |*slot| {
        if (slot.ref == null) continue;
        polls[n] = .{ .fd = c.DNSServiceRefSockFD(slot.ref), .events = c.POLLIN };
        const wait = @max(0, slot.deadline - time);
        timeout.* = @min(timeout.*, @as(u32, @intCast((wait + std.time.ns_per_ms - 1) / std.time.ns_per_ms)));
        n += 1;
    }
    return n;
}

pub fn step(self: *Resolver, owner: anytype, polls: []std.c.pollfd, time: i64) void {
    var n: usize = 0;
    for (&self.slots) |*slot| {
        if (slot.ref == null) continue;
        const events = polls[n].revents;
        n += 1;
        if (events & c.POLLIN != 0 and c.DNSServiceProcessResult(slot.ref) != 0) slot.deadline = time;
        if (!slot.complete and events & (c.POLLERR | c.POLLHUP | c.POLLNVAL) == 0 and time < slot.deadline) continue;
        if (!slot.complete) slot.frame[dns_offset + 3] |= 2;
        slot.finish(owner);
    }
}

test "Mac records preserve transaction ID and return to the guest source port" {
    const Capture = struct {
        bytes: [554]u8 = undefined,
        size: usize = 0,
        pub fn dnsReply(self: *@This(), packet: []const u8) void {
            self.size = packet.len;
            @memcpy(self.bytes[0..packet.len], packet);
        }
    };
    var capture = Capture{};
    const query = "\xa5\xab\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03api\x07example\x00\x00\xff\x00\x01";
    var packet: [42 + query.len]u8 = @splat(0);
    @memcpy(packet[42..], query);
    @memcpy(packet[12..15], &[_]u8{ 8, 0, 0x45 });
    packet[23] = 17;
    @memcpy(packet[26..30], &[_]u8{ 10, 73, 0, 2 });
    @memcpy(packet[30..34], &server);
    put(packet[16..18], packet.len - 14);
    put(packet[34..36], 42000);
    put(packet[36..38], 53);
    put(packet[38..40], packet.len - 34);
    var resolver = Resolver{};
    // ANY gets an immediate NOTIMP without contacting the host.
    try std.testing.expect(resolver.input(&capture, &packet, 0));
    try std.testing.expectEqual(packet.len, capture.size);
    try std.testing.expectEqual(0x84, capture.bytes[45]);
    try std.testing.expectEqualSlices(u8, packet[34..36], capture.bytes[36..38]);
    try std.testing.expectEqualSlices(u8, packet[42..44], capture.bytes[42..44]);
    var lookup = &resolver.slots[0];
    lookup.kind = 1;
    lookup.frame[45] = 0x80;
    const ip = [_]u8{ 192, 0, 2, 1 };
    Lookup.answer(null, c.kDNSServiceFlagsAdd, 0, 0, null, 1, 1, 4, &ip, 30, lookup);
    lookup.finish(&capture);
    try std.testing.expectEqual(packet.len + 16, capture.size);
    try std.testing.expectEqual(1, capture.bytes[49]);
    try std.testing.expectEqualSlices(u8, &ip, capture.bytes[capture.size - 4 .. capture.size]);
}
