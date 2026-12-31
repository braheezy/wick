// Engine API v1.52 ContainerAttach. The lifecycle worker owns the socket.
// A stalled client holds at most one unsent packet. PID 1 retries that
// slot independently without blocking the control path or other slots.
const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig");
const wire = @import("../transport/stream_wire.zig");
const Attach = @This();

mode: wire.Mode = .none,
wake_input: bool = false,
pending: []u8 = &.{},
sent: usize = 0,
size: ?u32 = null,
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

fn write(fd: *i32, bytes: []const u8) usize {
    if (fd.* < 0) return bytes.len;
    var sent: usize = 0;
    for (0..8) |_| {
        const rest = bytes[sent..];
        const n = c.send(fd.*, rest.ptr, rest.len, c.MSG_DONTWAIT);
        if (n > 0) {
            sent += @intCast(n);
            if (sent == bytes.len) return sent;
            continue;
        }
        if (n < 0 and std.c._errno().* == c.EAGAIN) return sent;
        if (n >= 0 or std.c._errno().* != c.EINTR) break;
    } else return sent;
    Server.close(fd.*);
    fd.* = -1;
    return bytes.len;
}

pub fn readInput(fd: i32, tty: bool, transfer: *Transfer) ?usize {
    if (fd < 0) return 0;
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
        const n = c.recv(fd, rest.ptr, rest.len, c.MSG_DONTWAIT);
        if (n == 0) break;
        if (n < 0) {
            const err = std.c._errno().*;
            if (err != c.EAGAIN and err != c.EINTR) break;
            if (transfer.input_len == 0) return null;
            if (transfer.input_len < 8192 or tty or misses == misses_max) break;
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
    const restarting = server.detached.control >= @import("../transport/protocol.zig").Lifecycle.restart;
    if (frame.kind == 'I') {
        if (!self.mode.input() and !self.mode.held()) return error.BadStreamFrame;
        // A late attachment borrows the held writer. Zero releases this
        // subscription, without sending EOF to the service.
        if (self.mode.held() and !server.detached.attach_stdin) return 0;
        if (stopping) return 0;
        if (restarting) return null;
        const terminal = server.detached.tty;
        if (terminal and (!server.detached.attach_stdin or server.attached < 0)) return null;
        const n = readInput(server.attached, terminal, transfer) orelse {
            self.retries +|= 1;
            return null;
        };
        if (terminal and n == 0) {
            // A detached terminal remains available to the next attachment.
            Server.reapClosedPeer(&server.attached);
            if (server.attached < 0) return null;
        }
        self.total +|= n;
        return n;
    }
    if (frame.kind == 'P') return self.retry(&server.attached, stopping or restarting);
    if (self.pending.len != 0) return error.BadStreamFrame;
    const d = &server.detached;
    const data = transfer.packet[8..][0..frame.size];
    d.logs.append(frame.kind, data);
    if (server.attached < 0) return 1;
    if (self.truncated) return 1;
    // The guest sends merged terminal output as stdout.
    if (frame.kind == 'O' and !d.attach_stdout) return 1;
    if (frame.kind == 'E' and !d.attach_stderr) return 1;
    return self.output(&server.attached, transfer, frame.kind == 'O');
}

pub fn retry(self: *Attach, fd: *i32, stopping: bool) !?usize {
    if (self.pending.len == 0) return error.BadStreamFrame;
    std.debug.assert(self.sent <= self.pending.len);
    if (self.sent < self.pending.len) self.sent += write(fd, self.pending[self.sent..]);
    if (self.sent < self.pending.len) {
        if (!stopping) return null;
        // A stalled reader must not veto shutdown. Keep draining the
        // guest and report incomplete delivery even on a clean exit.
        self.truncated = true;
    }
    self.clear();
    return 1;
}

pub fn output(self: *Attach, fd: *i32, transfer: *Transfer, stdout: bool) !?usize {
    if (self.pending.len != 0) return error.BadStreamFrame;
    if (self.truncated) return 1;
    const data = transfer.packet[8..][0..transfer.frame.size];
    const header = transfer.packet[0..8];
    header.* = @splat(0);
    header[0] = if (stdout) 1 else 2;
    std.mem.writeInt(u32, header[4..8], @intCast(data.len), .big);
    const packet = if (self.mode.terminal()) data else transfer.packet[0 .. 8 + data.len];
    const n = write(fd, packet);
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

test "TTY input survives a closed attachment and accepts a replacement" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running };
    server.detached.tty = true;
    server.detached.open_stdin = true;
    server.detached.attach_stdin = true;
    const attach = &server.detached.attach;
    attach.mode = server.detached.streamMode(false);
    var transfer: Transfer = .{ .frame = try wire.Frame.decode("I0") };
    try t.expectEqual(.interactive, attach.mode);
    try t.expectEqual(null, try attach.exchange(&server, &transfer));
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    server.attached = pair[0];
    Server.close(pair[1]);
    try t.expectEqual(null, try attach.exchange(&server, &transfer));
    try t.expectEqual(-1, server.attached);
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    server.attached = pair[0];
    defer Server.close(server.attached);
    defer Server.close(pair[1]);
    try t.expectEqual(1, c.write(pair[1], "x", 1));
    try t.expectEqual(1, (try attach.exchange(&server, &transfer)).?);
    try t.expectEqual('x', transfer.packet[8]);
    // A retry from the old subscriber must leave the new socket open.
    attach.pending = try std.heap.page_allocator.dupe(u8, "old tail");
    defer attach.clear();
    attach.sent = attach.pending.len;
    try t.expectEqual(1, (try attach.retry(&server.attached, false)).?);
    try t.expectEqual(pair[0], server.attached);
    try t.expectEqual(0, attach.pending.len);
}

test "terminal attachment only sends selected output" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running };
    server.detached.tty = true;
    const attach = &server.detached.attach;
    attach.mode = .tty;
    defer server.detached.logs.clear();
    defer attach.clear();
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    server.attached = pair[0];
    defer Server.close(server.attached);
    defer Server.close(pair[1]);

    var transfer: Transfer = .{ .frame = try wire.Frame.decode("O1") };
    transfer.packet[8] = 'x';
    try server.detached.selectStreams("/attach?stream=1&stderr=1");
    try t.expectEqual(1, (try attach.exchange(&server, &transfer)).?);
    var byte: u8 = 0;
    try t.expectEqual(-1, c.recv(pair[1], &byte, 1, c.MSG_DONTWAIT));
    try t.expectEqual(c.EAGAIN, std.c._errno().*);
    try server.detached.selectStreams("/attach?stream=1&stdout=1");
    try t.expectEqual(1, (try attach.exchange(&server, &transfer)).?);
    try t.expectEqual(1, c.recv(pair[1], &byte, 1, c.MSG_DONTWAIT));
    try t.expectEqual('x', byte);
}

test "a detached pipe can deliver future output to a live subscriber" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running };
    const attach = &server.detached.attach;
    attach.mode = .logs;
    defer server.detached.logs.clear();
    defer attach.clear();
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer Server.close(pair[1]);
    defer Server.close(server.attached);

    var transfer: Transfer = .{ .frame = try wire.Frame.decode("O1") };
    transfer.packet[8] = 'x';
    try t.expectEqual(1, (try attach.exchange(&server, &transfer)).?);
    server.attached = pair[0];
    try server.detached.selectStreams("/attach?stream=1&stdout=1");
    transfer.packet[8] = 'y';
    try t.expectEqual(1, (try attach.exchange(&server, &transfer)).?);
    var data: [9]u8 = undefined;
    try t.expectEqual(9, c.recv(pair[1], &data, data.len, c.MSG_DONTWAIT));
    try t.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 1, 'y' }, &data);
}
