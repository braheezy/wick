// Disposable HTTP/1.1 fixture (RFC 9112 §§2, 6, 9). Both ends of the
// preconnected stream belong to one thread. Alternate bounded writes and
// reads so neither side depends on a large socket buffer.
const std = @import("std");
const linux = std.os.linux;
// Zig 0.17.0 Linux arm64 syscall bindings and selected macOS SDK
// sys/socket.h, netinet/{in,tcp}.h and poll.h supply both socket ABIs.
const guest = @import("builtin").os.tag == .linux;
const c = if (guest) linux else @import("c");
const link = @import("../network/link.zig");
pub const Chunk = [link.payload]u8;
pub const count = 1025;
pub const window = 8;
comptime {
    std.debug.assert((count - 1) % window == 0);
}
pub const small = "GET /small HTTP/1.1\r\nHost: fixture\r\n\r\n";
pub const bulk = "GET /artifact HTTP/1.1\r\nHost: fixture\r\nConnection: close\r\n\r\n";
const first = "HTTP/1.1 200 OK\r\nContent-Length: 1024\r\n\r\n";
const last = "HTTP/1.1 200 OK\r\nContent-Length: 1048576\r\nConnection: close\r\n\r\n";

comptime {
    std.debug.assert(@sizeOf(Chunk) == 1024);
    std.debug.assert((count - 1) * @sizeOf(Chunk) == 1048576);
}

pub fn artifact(index: u32) Chunk {
    var bytes: Chunk = @splat(@truncate(index ^ 0x5a));
    std.mem.writeInt(u32, bytes[0..4], index, .big);
    return bytes;
}

// Wick pull v1. Big-endian chunk index and exact GET on each object's
// first chunk, zero padding elsewhere. No guest-selected destination.
pub fn request(index: u32) Chunk {
    var bytes: Chunk = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], index, .big);
    const get: []const u8 = switch (index) {
        0 => small,
        1 => bulk,
        else => "",
    };
    @memcpy(bytes[4..][0..get.len], get);
    return bytes;
}

fn close(fd: i32) void {
    if (c.close(fd) != 0) std.log.err("stream close failed", .{});
}

fn wait(fd: i32, writing: bool, timeout_ms: i32) !void {
    if (guest) {
        const events: i16 = if (writing) linux.POLL.OUT else linux.POLL.IN;
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        if (linux.poll(&fds, 1, timeout_ms) != 1) return error.StreamTimeout;
    } else {
        const events: i16 = if (writing) c.POLLOUT else c.POLLIN;
        var fds = [_]c.struct_pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        if (c.poll(&fds, 1, timeout_ms) != 1) return error.StreamTimeout;
    }
}

fn send(fd: i32, bytes: []const u8) !void {
    var sent: usize = 0;
    for (0..bytes.len) |_| {
        try wait(fd, true, 500);
        // Force the partial progress paths in pure tests.
        const limit = if (@import("builtin").is_test) 17 else bytes.len;
        const part = bytes[sent..@min(bytes.len, sent + limit)];
        const n = if (guest)
            linux.sendto(fd, part.ptr, part.len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0)
        else
            c.send(fd, part.ptr, part.len, c.MSG_DONTWAIT);
        if (n <= 0 or n > part.len) return error.StreamWrite;
        sent += @intCast(n);
        if (sent == bytes.len) return;
    }
    return error.StreamWrite;
}

fn read(fd: i32, bytes: []u8) !usize {
    try wait(fd, false, 500);
    const n = if (guest)
        linux.recvfrom(fd, bytes.ptr, bytes.len, linux.MSG.DONTWAIT, null, null)
    else
        c.recv(fd, bytes.ptr, bytes.len, c.MSG_DONTWAIT);
    if (n < 0 or n > bytes.len) return error.StreamRead;
    return @intCast(n);
}

fn receive(fd: i32, bytes: []u8) !void {
    var got: usize = 0;
    for (0..bytes.len) |_| {
        const limit = if (@import("builtin").is_test) 11 else bytes.len;
        const n = try read(fd, bytes[got..@min(bytes.len, got + limit)]);
        if (n == 0) return error.TruncatedStream;
        got += n;
        if (got == bytes.len) return;
    }
    return error.StreamRead;
}

fn halfClose(writer: i32, reader: i32) !void {
    if (c.shutdown(writer, if (guest) linux.SHUT.WR else c.SHUT_WR) != 0) return error.Shutdown;
    var byte: [1]u8 = undefined;
    if (try read(reader, &byte) != 0) return error.TrailingData;
}

fn tcpSocket() !i32 {
    const fd = if (guest)
        linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0)
    else
        c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0 or fd > std.math.maxInt(i32)) return error.Socket;
    return @intCast(fd);
}

pub const Pair = struct {
    client: i32,
    server: i32,

    pub fn open(unix: bool) !Pair {
        if (!guest and unix) {
            var pair: [2]i32 = undefined;
            if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) != 0) return error.SocketPair;
            return secure(pair[0], pair[1]);
        }
        const listener = try tcpSocket();
        defer close(listener);
        const client = try tcpSocket();
        errdefer close(client);
        if (guest) {
            const addr = linux.sockaddr.in{
                .addr = @bitCast(link.local),
                .port = std.mem.nativeToBig(u16, link.port),
            };
            if (linux.bind(listener, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) return error.Bind;
            // A bound but non-listening endpoint in this private namespace
            // must refuse the first connection. Use a fresh socket afterward.
            {
                const probe = try tcpSocket();
                defer close(probe);
                const result = linux.connect(probe, &addr, @sizeOf(@TypeOf(addr)));
                if (linux.errno(result) != .CONNREFUSED) return error.ExpectedRefusal;
            }
            if (linux.listen(listener, 1) != 0) return error.Listen;
            if (linux.connect(client, &addr, @sizeOf(@TypeOf(addr))) != 0) return error.Refused;
            try wait(listener, false, 500);
            const fd = linux.accept(listener, null, null);
            if (fd > std.math.maxInt(i32)) return error.Accept;
            errdefer close(@intCast(fd));
            try noDelay(@intCast(fd));
            return .{ .client = client, .server = @intCast(fd) };
        }
        // macOS SDK netinet/in.h. Only the ephemeral endpoint we just bound.
        var addr = std.mem.zeroes(c.struct_sockaddr_in);
        addr.sin_len = @sizeOf(@TypeOf(addr));
        addr.sin_family = c.AF_INET;
        addr.sin_addr.s_addr = @bitCast(link.local);
        var len: c.socklen_t = addr.sin_len;
        if (c.bind(listener, @ptrCast(&addr), len) != 0) return error.LoopbackBind;
        if (c.getsockname(listener, @ptrCast(&addr), &len) != 0) return error.Address;
        if (c.listen(listener, 1) != 0) return error.Listen;
        if (c.fcntl(client, c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.Nonblocking;
        if (c.connect(client, @ptrCast(&addr), len) != 0) {
            if (std.c._errno().* != c.EINPROGRESS) return error.Refused;
            try wait(client, true, 500);
            var result: c_int = 0;
            var size: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(client, c.SOL_SOCKET, c.SO_ERROR, &result, &size) != 0 or result != 0)
                return error.Refused;
        }
        var local = addr;
        if (c.getsockname(client, @ptrCast(&local), &len) != 0) return error.Address;
        try wait(listener, false, 500);
        const fd = c.accept(listener, @ptrCast(&addr), &len);
        if (fd < 0) return error.Accept;
        errdefer close(fd);
        if (addr.sin_port != local.sin_port or addr.sin_addr.s_addr != local.sin_addr.s_addr)
            return error.UnexpectedPeer;
        try noSignal(client, fd);
        try noDelay(fd);
        return .{ .client = client, .server = fd };
    }

    // The client reads the header before the first body chunk. Delaying
    // that chunk until the header ACK stalls progress on small responses.
    fn noDelay(fd: i32) !void {
        const yes: c_int = 1;
        if (guest) {
            const bytes = std.mem.asBytes(&yes);
            if (linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, bytes, bytes.len) != 0)
                return error.NoDelay;
        } else if (c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_NODELAY, &yes, @sizeOf(c_int)) != 0)
            return error.NoDelay;
    }

    fn secure(client: i32, server: i32) !Pair {
        errdefer close(client);
        errdefer close(server);
        try noSignal(client, server);
        return .{ .client = client, .server = server };
    }

    fn noSignal(client: i32, server: i32) !void {
        const yes: c_int = 1;
        for ([_]i32{ client, server }) |fd| {
            if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_NOSIGPIPE, &yes, @sizeOf(c_int)) != 0)
                return error.SocketOption;
        }
    }

    pub fn deinit(self: Pair) void {
        close(self.server);
        close(self.client);
    }

    pub fn transfer(self: Pair, index: u32, out: *Chunk) !void {
        if (index < 2) {
            const get: []const u8 = if (index == 0) small else bulk;
            const header: []const u8 = if (index == 0) first else last;
            var buf: [128]u8 = undefined;
            try send(self.client, get);
            try receive(self.server, buf[0..get.len]);
            if (!std.mem.eql(u8, buf[0..get.len], get)) return error.Denied;
            if (index == 1) try halfClose(self.client, self.server);
            try send(self.server, header);
            try receive(self.client, buf[0..header.len]);
            if (!std.mem.eql(u8, buf[0..header.len], header)) return error.BadResponse;
        }
        const data = artifact(index);
        try send(self.server, &data);
        try receive(self.client, out);
        if (index == count - 1) try halfClose(self.server, self.client);
    }
};

test "stream timeout, partial body, premature EOF and half-close" {
    const pair = try Pair.open(true);
    defer pair.deinit();
    try std.testing.expectError(error.StreamTimeout, wait(pair.client, false, 1));
    try send(pair.server, "ab");
    try send(pair.server, "c");
    var buf: [3]u8 = undefined;
    try receive(pair.client, &buf);
    try std.testing.expectEqualStrings("abc", &buf);
    try halfClose(pair.server, pair.client);
    try std.testing.expectError(error.TruncatedStream, receive(pair.client, &buf));
    try send(pair.client, "ack");
    try receive(pair.server, &buf);
}
