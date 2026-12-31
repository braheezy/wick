// Linux 6.12.121 kernel/pid.c pidfd_getfd. Only the trusted launch child
// can write setup frames. It waits for the acknowledgement before closing
// the sockets and executing image code.
const std = @import("std");
const linux = std.os.linux;
const net = @import("network.zig");
const Upstreams = @This();

fds: [3]i32 = @splat(-1),
count: usize = 0,

pub fn close(self: *Upstreams) void {
    for (self.fds[0..self.count]) |fd| _ = linux.close(fd);
    self.* = .{};
}

fn connect(ip: [4]u8) !?i32 {
    if (std.mem.eql(u8, &ip, &@import("discovery.zig").gateway)) return null;
    const raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    const fd: i32 = @intCast(raw);
    const addr = net.address(ip, 53);
    if (linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)) == 0) return fd;
    _ = linux.close(fd);
    return null;
}

pub const Frame = [13]u8;

pub fn publish(setup: i32, servers: []const []const u8) !void {
    if (servers.len == 0) return;
    var sockets = Upstreams{};
    defer sockets.close();
    if (servers.len > sockets.fds.len) return error.TooManyDnsServers;
    var frame: Frame = @splat(0xff);
    frame[0] = '%';
    for (servers) |server| {
        const ip = try std.Io.net.Ip4Address.parse(server, 53);
        const fd = try connect(ip.bytes) orelse continue;
        std.mem.writeInt(i32, frame[1 + sockets.count * 4 ..][0..4], fd, .little);
        sockets.fds[sockets.count] = fd;
        sockets.count += 1;
    }
    // Even zero reachable servers must suppress the default upstream.
    var ack: [1]u8 = undefined;
    if (linux.sendto(setup, &frame, frame.len, linux.MSG.NOSIGNAL, null, 0) != frame.len or
        linux.read(setup, &ack, 1) != 1 or ack[0] != '+') return error.DnsSetup;
}

fn validate(fd: i32) !void {
    var peer = net.address(@splat(0), 0);
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.getpeername(fd, @ptrCast(&peer), &len) != 0 or len != @sizeOf(linux.sockaddr.in) or
        peer.family != linux.AF.INET or peer.port != std.mem.nativeToBig(u16, 53)) return error.DnsSetup;
    var kind: i32 = 0;
    len = @sizeOf(i32);
    if (linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.TYPE, @ptrCast(&kind), &len) != 0 or
        kind != linux.SOCK.DGRAM) return error.DnsSetup;
}

pub fn acquire(target: i32, frame: *const Frame) !Upstreams {
    var sockets = Upstreams{};
    errdefer sockets.close();
    for (&sockets.fds, 0..) |*fd, i| {
        const source = std.mem.readInt(i32, frame[1 + 4 * i ..][0..4], .little);
        if (source == -1) break;
        const raw = linux.pidfd_getfd(target, source, 0);
        if (raw > std.math.maxInt(i32)) return error.DnsSetup;
        fd.* = @intCast(raw);
        sockets.count += 1;
        try validate(fd.*);
    }
    return sockets;
}
