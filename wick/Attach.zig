// Engine API v1.52 ContainerAttach. The lifecycle worker owns the socket.
// A stalled client holds at most one unsent packet. PID 1 retries that
// slot independently without blocking the control path or other slots.
const std = @import("std");
const c = @import("c");
const Server = @import("server.zig");
const wire = @import("stream_wire.zig");
const Attach = @This();

mode: wire.Mode = .none,
pending: []u8 = &.{},
sent: usize = 0,
size: ?u32 = null,
winch: bool = false,
truncated: bool = false,
requests: u64 = 0,
retries: u64 = 0,
total: u64 = 0,

pub fn clear(self: *Attach) void {
    std.heap.page_allocator.free(self.pending);
    self.pending = &.{};
    self.sent = 0;
}

pub const Transfer = struct {
    packet: [8 + wire.capacity]u8 = undefined,
    input_len: usize = 0,
    frame: wire.Frame = undefined,
};

fn write(server: *Server, bytes: []const u8) usize {
    if (server.attached < 0) return bytes.len;
    var sent: usize = 0;
    for (0..8) |_| {
        const rest = bytes[sent..];
        const n = c.send(server.attached, rest.ptr, rest.len, c.MSG_DONTWAIT);
        if (n > 0) {
            sent += @intCast(n);
            if (sent == bytes.len) return sent;
            continue;
        }
        if (n < 0 and std.c._errno().* == c.EAGAIN) return sent;
        if (n >= 0 or std.c._errno().* != c.EINTR) break;
    } else return sent;
    Server.close(server.attached);
    server.attached = -1;
    return bytes.len;
}

fn read(server: *Server, transfer: *Transfer) ?usize {
    if (server.attached < 0) return 0;
    std.debug.assert(transfer.input_len == 0);
    // Darwin AF_UNIX peers can publish just 8 KiB per wake. Coalesce
    // active bursts, but never spin waiting for an idle or terminal peer.
    // Bound both consecutive empty reads and total calls so an active
    // sender cannot monopolize the lifecycle worker.
    const misses_max = 48;
    const calls_max = 256;
    var misses: usize = 0;
    for (0..calls_max) |_| {
        const rest = transfer.packet[8 + transfer.input_len ..];
        const n = c.recv(server.attached, rest.ptr, rest.len, c.MSG_DONTWAIT);
        if (n == 0) break;
        if (n < 0) {
            const err = std.c._errno().*;
            if (err != c.EAGAIN and err != c.EINTR) break;
            if (transfer.input_len == 0) return null;
            if (transfer.input_len < 8192 or server.detached.tty or misses == misses_max) break;
            misses += 1;
            continue;
        }
        misses = 0;
        transfer.input_len += @intCast(n);
        if (transfer.input_len == wire.capacity) break;
    }
    return transfer.input_len;
}

pub fn exchange(self: *Attach, server: *Server, transfer: *Transfer) !?usize {
    if (server.state != .running or self.mode == .none) return error.BadStreamFrame;
    const frame = transfer.frame;
    self.requests +|= 1;
    self.total +|= frame.size;
    if (frame.kind == 'P') self.retries +|= 1;
    const stopping = server.primary().stopping or server.detached.stop_fd >= 0;
    if (frame.kind == 'I') {
        if (!self.mode.input()) return error.BadStreamFrame;
        if (stopping) return 0;
        const n = read(server, transfer) orelse {
            self.retries +|= 1;
            return null;
        };
        self.total +|= n;
        return n;
    }
    if (frame.kind == 'P') {
        if (self.pending.len == 0) return error.BadStreamFrame;
        self.sent += write(server, self.pending[self.sent..]);
        if (self.sent < self.pending.len) {
            if (!stopping) return null;
            // A stalled reader must not veto shutdown. Keep draining the
            // guest and report incomplete delivery even on a clean exit.
            self.truncated = true;
        }
        self.clear();
        return 1;
    }
    if (self.pending.len != 0) return error.BadStreamFrame;
    const d = &server.detached;
    const data = transfer.packet[8..][0..frame.size];
    // Keep the ordinary bounded logs even when all output is forwarded.
    const end = @min(d.data.len, d.used + data.len);
    @memcpy(d.data[d.used..end], data[0 .. end - d.used]);
    if (frame.kind == 'O') d.stdout.setRangeValue(.{ .start = d.used, .end = end }, true);
    d.used = end;
    if (self.truncated) return 1;
    if (!self.mode.terminal()) {
        if (frame.kind == 'O' and !d.attach_stdout) return 1;
        if (frame.kind == 'E' and !d.attach_stderr) return 1;
    }
    const header = transfer.packet[0..8];
    header.* = @splat(0);
    header[0] = if (frame.kind == 'O') 1 else 2;
    std.mem.writeInt(u32, header[4..8], @intCast(data.len), .big);
    const packet = if (self.mode.terminal()) data else transfer.packet[0 .. 8 + data.len];
    const n = write(server, packet);
    if (n == packet.len) return 1;
    self.pending = try std.heap.page_allocator.dupe(u8, packet[n..]);
    return null;
}

test "a blocked stream can retire without consuming a different slot's data" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running };
    const a = &server.detached.attach;
    a.mode = .duplex;
    var transfer: Transfer = .{ .frame = try wire.Frame.decode("P0") };
    try t.expectError(error.BadStreamFrame, a.exchange(&server, &transfer));
    a.pending = try std.heap.page_allocator.dupe(u8, "remaining");
    defer a.clear();
    try t.expectEqual(1, (try a.exchange(&server, &transfer)).?);
    try t.expectEqual(0, a.pending.len);
    transfer.frame = try wire.Frame.decode("I0");
    try t.expectEqual(0, (try a.exchange(&server, &transfer)).?);
    a.mode = .output;
    try t.expectError(error.BadStreamFrame, a.exchange(&server, &transfer));
    a.truncated = true;
    try t.expectEqual(125, try server.detached.exitStatus("0", true));
    try t.expectEqual(137, try server.detached.exitStatus("137", true));
}
