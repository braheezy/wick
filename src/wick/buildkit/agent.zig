// BuildKit v0.26.2 session/sshforward/sshprovider/agentprovider.go,
// RFC 9987 sections 5.5, 5.6 and 8.1. Only identities and signing are forwarded.
// No key management requests or raw socket forwarding.
const std = @import("std");
const u = @import("../runtime/util.zig");
const H2 = @import("http2.zig");
const p = @import("proto.zig");
const Agent = @This();
const max_packet = 256 * 1024;
fd: i32,
pending: std.ArrayList(u8) = .empty,
pub fn init(path: u.Str) !Agent {
    return .{ .fd = try @import("control.zig").connect(path, 20) };
}
pub fn deinit(s: *Agent) void {
    s.pending.deinit(std.heap.page_allocator);
    _ = std.c.close(s.fd);
}
fn readAll(fd: i32, bytes: []u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.read(fd, rest.ptr, rest.len);
        if (n <= 0) return error.AgentClosed;
        rest = rest[@intCast(n)..];
    }
}
fn exchange(s: *Agent, a: u.A, packet: u.Str) !u.Str {
    if (packet[4] != 11 and packet[4] != 13) return "\x00\x00\x00\x01\x05";
    try @import("../client.zig").writeAll(s.fd, packet);
    var header: [4]u8 = undefined;
    try readAll(s.fd, &header);
    const n = std.mem.readInt(u32, &header, .big);
    if (n < 1 or n > max_packet) return error.InvalidAgentMessage;
    const response = try a.alloc(u8, n + 4);
    @memcpy(response[0..4], &header);
    try readAll(s.fd, response[4..]);
    return response;
}
pub fn receive(s: *Agent, a: u.A, r: *H2.Rpc, message: u.Str) !void {
    const bytes = try p.get(message, p.tags.BytesMessage.data);
    if (s.pending.items.len + bytes.len > max_packet + 4) return error.InvalidAgentMessage;
    try s.pending.appendSlice(std.heap.page_allocator, bytes);
    for (0..64) |_| {
        if (s.pending.items.len < 4) return;
        const n = std.mem.readInt(u32, s.pending.items[0..4], .big);
        if (n < 1 or n > max_packet) return error.InvalidAgentMessage;
        if (s.pending.items.len < n + 4) return;
        var m = p.Encode{ .a = a };
        try m.put(p.tags.BytesMessage.data, try s.exchange(a, s.pending.items[0 .. n + 4]));
        try r.send(m.data());
        H2.discard(&s.pending, n + 4);
    }
    return error.AgentBatchTooLarge;
}
