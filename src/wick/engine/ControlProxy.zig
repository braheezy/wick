// Wick PIPE D: channel byte, operation, optional request bytes. The reply
// is a count, zero on EOF or "-" on backpressure. Only R returns bytes.
// Darwin 27.2 SDK sys/{socket,un}.h. No guest-supplied host path or fd.
const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig");
const Proxy = @This();

fds: [16]i32 = @splat(-1),

fn drop(fd: *i32) void {
    Server.close(fd.*);
    fd.* = -1;
}

pub fn clear(self: *Proxy) void {
    for (&self.fds) |*fd| drop(fd);
}

fn connect(server: *Server) !i32 {
    const path = std.mem.sliceTo(&server.primary().path, 0);
    var address = std.mem.zeroes(c.struct_sockaddr_un);
    if (path.len == 0 or path.len >= address.sun_path.len) return error.InvalidSocketPath;
    address.sun_family = c.AF_UNIX;
    address.sun_len = @sizeOf(@TypeOf(address));
    @memcpy(address.sun_path[0..path.len], path);
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer Server.close(fd);
    try Server.nonblocking(fd);
    const flag: c_int = 1;
    if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_NOSIGPIPE, &flag, @sizeOf(c_int)) != 0)
        return error.SocketOptionFailed;
    if (c.connect(fd, @ptrCast(&address), address.sun_len) != 0) return error.ConnectionFailed;
    return fd;
}

pub fn exchange(self: *Proxy, server: *Server, transfer: *@import("Attach.zig").Transfer) !?usize {
    if (server.state != .running or !server.detached.control_socket) return error.BadGuestFrame;
    const data = transfer.packet[8..][0..transfer.frame.size];
    if (data.len < 2 or data[0] >= self.fds.len) return error.BadGuestFrame;
    const fd = &self.fds[data[0]];
    const op = data[1];
    if ((op == 'W') != (data.len > 2)) return error.BadGuestFrame;
    switch (op) {
        'O' => {
            drop(fd);
            fd.* = connect(server) catch return 0;
            return 1;
        },
        'X' => {
            drop(fd);
            return 0;
        },
        'R', 'W', 'H' => {},
        else => return error.BadGuestFrame,
    }
    if (fd.* < 0) return 0;
    if (op == 'H') {
        _ = c.shutdown(fd.*, c.SHUT_WR);
        return 1;
    }
    const buf = transfer.packet[8..][0..16384];
    const n = if (op == 'W')
        c.send(fd.*, data[2..].ptr, data.len - 2, c.MSG_DONTWAIT)
    else
        c.recv(fd.*, buf.ptr, buf.len, c.MSG_DONTWAIT);
    if (n < 0 and (std.c._errno().* == c.EAGAIN or std.c._errno().* == c.EINTR)) return null;
    if (n <= 0) {
        drop(fd);
        return 0;
    }
    if (op == 'R') transfer.input_len = @intCast(n);
    return @intCast(n);
}

test "socket requests require a running grant and a valid channel" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running };
    var transfer = @import("Attach.zig").Transfer{ .frame = .{ .kind = 'D', .size = 2 } };
    transfer.packet[8..10].* = .{ 0, 'O' };
    const proxy = &server.control_proxy;
    try t.expectError(error.BadGuestFrame, proxy.exchange(&server, &transfer));
    server.detached.control_socket = true;
    for ([_][2]u8{ .{ 16, 'O' }, .{ 0, '?' }, .{ 0, 'W' } }) |pair| {
        transfer.packet[8..10].* = pair;
        try t.expectError(error.BadGuestFrame, proxy.exchange(&server, &transfer));
    }
    server.state = .exited;
    transfer.packet[8..10].* = .{ 0, 'R' };
    try t.expectError(error.BadGuestFrame, proxy.exchange(&server, &transfer));
}
