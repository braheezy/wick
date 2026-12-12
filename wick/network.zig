// Linux v6.8 include/uapi/linux/{if,sockios}.h and asm-generic/socket.h.
// Zig 0.17.0 std.os.linux supplies the ARM64 syscall ABI and layouts.
const std = @import("std");
const linux = std.os.linux;
const link = @import("link.zig");
const Mode = @import("protocol.zig").Mode;
const Address = linux.sockaddr.in;

comptime {
    std.debug.assert(@sizeOf(linux.ifreq) == 40);
    std.debug.assert(@offsetOf(linux.ifreq, "ifru") == 16);
    std.debug.assert(@sizeOf(Address) == 16);
}

fn socket() !i32 {
    const raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    return @intCast(raw);
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(119);
}

fn address(ip: [4]u8, port: u16) Address {
    return .{ .addr = @bitCast(ip), .port = std.mem.nativeToBig(u16, port) };
}

fn interface(name: []const u8) linux.ifreq {
    var req = std.mem.zeroes(linux.ifreq);
    @memcpy(req.ifrn.name[0..name.len], name);
    return req;
}

pub fn configure(mode: Mode) !void {
    const fd = try socket();
    defer close(fd);
    var req = interface(if (mode == .NET) "eth0" else "lo");
    if (mode == .NET) {
        @memcpy(std.mem.asBytes(&req.ifru.addr), std.mem.asBytes(&address(link.guest, 0)));
        if (linux.ioctl(fd, linux.SIOCSIFADDR, @intFromPtr(&req)) != 0) return error.AssignAddress;
        @memcpy(std.mem.asBytes(&req.ifru.netmask), std.mem.asBytes(&address(.{ 255, 255, 255, 0 }, 0)));
        if (linux.ioctl(fd, linux.SIOCSIFNETMASK, @intFromPtr(&req)) != 0) return error.Netmask;
    }
    if (linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&req)) != 0) return error.NoLink;
    req.ifru.flags.UP = true;
    if (linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&req)) != 0) return error.LinkDown;
}

pub fn isolated() !void {
    const fd = try socket();
    defer close(fd);
    var req = interface("eth0");
    if (linux.errno(linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&req))) != .NODEV)
        return error.UnexpectedLink;
    const dest = address(link.host, link.port);
    if (linux.errno(linux.sendto(fd, "x", 1, 0, @ptrCast(&dest), @sizeOf(Address))) != .NETUNREACH)
        return error.UnexpectedRoute;
}

const Payload = [link.payload]u8;
fn receive(fd: i32, bytes: *Payload) !Address {
    var poll = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&poll, 1, 1000) != 1) return error.EchoTimeout;
    var from: Address = undefined;
    var size: linux.socklen_t = @sizeOf(Address);
    if (linux.recvfrom(fd, bytes, bytes.len, linux.MSG.TRUNC, @ptrCast(&from), &size) != bytes.len or
        size != @sizeOf(Address) or from.family != linux.AF.INET) return error.BadDatagram;
    return from;
}

fn send(fd: i32, to: Address, bytes: *const Payload) !void {
    if (linux.sendto(fd, bytes, bytes.len, 0, @ptrCast(&to), @sizeOf(Address)) != bytes.len)
        return error.Send;
}

const Trial = struct {
    local: bool,
    ready: std.atomic.Value(bool) = .init(false),
    completed: std.atomic.Value(u32) = .init(0),
    elapsed: anyerror!u64 = error.NoResult,

    fn worker(self: *Trial) void {
        self.elapsed = self.measure();
        self.ready.store(true, .release);
    }

    fn measure(self: *Trial) !u64 {
        const client = try socket();
        defer close(client);
        const dest = address(if (self.local) link.local else link.host, link.port);
        const server = if (self.local) try socket() else -1;
        defer if (self.local) close(server);
        if (self.local and linux.bind(server, @ptrCast(&dest), @sizeOf(Address)) != 0)
            return error.Bind;
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        var request: Payload = @splat(0x5a);
        var reply: Payload = undefined;
        const start = std.Io.Clock.awake.now(io);
        for (0..link.rounds) |i| {
            std.mem.writeInt(u32, request[0..4], @intCast(i), .big);
            try send(client, dest, &request);
            if (i == 0) {
                self.ready.store(true, .release);
                _ = linux.sched_yield();
            }
            if (self.local) {
                const sender = try receive(server, &reply);
                try send(server, sender, &reply);
            }
            const sender = try receive(client, &reply);
            if (sender.addr != dest.addr or sender.port != dest.port or !std.mem.eql(u8, &request, &reply))
                return error.BadEcho;
            self.completed.store(@intCast(i + 1), .monotonic);
        }
        return @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
    }
};

pub fn concurrent(io: std.Io, mode: Mode) ![]const u8 {
    var trial = Trial{ .local = mode == .LOC };
    const thread = try std.Thread.spawn(.{}, Trial.worker, .{&trial});
    for (0..1000) |_| {
        if (trial.ready.load(.acquire)) break;
        _ = linux.sched_yield();
    }
    const before = trial.completed.load(.monotonic);
    const cache = @import("cache.zig").run(io, mode);
    const overlap = trial.completed.load(.monotonic) - before;
    thread.join();
    const ns = try trial.elapsed;
    var buf: [144]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buf, "tree net {s} rounds={d} payload={d} elapsed_ns={d} overlap={d}\n", .{
        @tagName(mode), link.rounds, link.payload, ns, overlap,
    }));
    return cache;
}
