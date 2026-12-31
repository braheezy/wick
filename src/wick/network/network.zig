// Linux v6.8 include/uapi/linux/{if,sockios}.h and asm-generic/socket.h.
// Zig 0.17.0 std.os.linux supplies the ARM64 syscall ABI and layouts.
const std = @import("std");
const linux = std.os.linux;
const link = @import("link.zig");
const Mode = @import("../transport/protocol.zig").Mode;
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

pub fn address(ip: [4]u8, port: u16) Address {
    return .{ .addr = @bitCast(ip), .port = std.mem.nativeToBig(u16, port) };
}

pub fn interface(name: []const u8) linux.ifreq {
    var req = std.mem.zeroes(linux.ifreq);
    @memcpy(req.ifrn.name[0..name.len], name);
    return req;
}

// Linux v6.12.121 include/uapi/linux/sockios.h SIOCSIFNAME, before IFF_UP.
pub fn renamePeer(old: []const u8, name: []const u8) !void {
    try @import("interfaces.zig").check(name);
    if (std.mem.eql(u8, old, name)) return;
    const fd = try socket();
    defer close(fd);
    var req = interface(old);
    @memcpy(req.ifru.newname[0..name.len], name);
    if (linux.ioctl(fd, linux.SIOCSIFNAME, @intFromPtr(&req)) != 0) return error.RenameInterface;
}

pub fn setMac(name: []const u8, mac: [6]u8) !void {
    const fd = try socket();
    defer close(fd);
    var req = interface(name);
    if (linux.ioctl(fd, linux.SIOCGIFHWADDR, @intFromPtr(&req)) != 0) return error.InterfaceAddress;
    @memcpy(req.ifru.hwaddr.data[0..6], &mac);
    if (linux.ioctl(fd, linux.SIOCSIFHWADDR, @intFromPtr(&req)) != 0) return error.InterfaceAddress;
}

pub fn configure(mode: Mode) !void {
    try configureLink(if (mode.host()) "eth0" else "lo", if (mode.host()) link.guest else null);
}

pub fn configureLink(name: []const u8, ip: ?[4]u8) !void {
    return configureSubnet(name, ip, .{ 255, 255, 255, 0 });
}

pub fn configureSubnet(name: []const u8, ip: ?[4]u8, mask: [4]u8) !void {
    const fd = try socket();
    defer close(fd);
    var req = interface(name);
    if (ip) |local| {
        @memcpy(std.mem.asBytes(&req.ifru.addr), std.mem.asBytes(&address(local, 0)));
        if (linux.ioctl(fd, linux.SIOCSIFADDR, @intFromPtr(&req)) != 0) return error.AssignAddress;
        @memcpy(std.mem.asBytes(&req.ifru.netmask), std.mem.asBytes(&address(mask, 0)));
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
    return receiveTimeout(fd, bytes, 1000);
}

fn receiveTimeout(fd: i32, bytes: *Payload, timeout_ms: i32) !Address {
    var poll = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&poll, 1, timeout_ms) != 1) return error.EchoTimeout;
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

const http = @import("../replay/http.zig");

// Let a descheduled producer catch up instead of exhausting all 256
// retries in a few milliseconds when storage and the VM compete for CPU.
fn retryDelay(attempt: usize) !void {
    if (attempt < 8) {
        _ = linux.sched_yield();
        return;
    }
    if (linux.nanosleep(&.{ .sec = 0, .nsec = 500_000 }, null) != 0)
        return error.RetryInterrupted;
}

fn pull(fd: i32, index: u32, reply: *Payload) !void {
    const dest = address(link.host, link.port);
    const request = http.request(index);
    for (0..256) |attempt| {
        try send(fd, dest, &request);
        const sender = try receive(fd, reply);
        if (sender.addr != dest.addr or sender.port != dest.port) return error.BadPeer;
        if (reply[0] != 0xff) return;
        try retryDelay(attempt);
    }
    return error.BrokerTimeout;
}

// Accept out-of-order datagrams within this window. A duplicate never
// satisfies a missing slot. Keep the bitmap across bounded retransmissions.
fn fetchWindow(fd: i32, base: u32) !void {
    const dest = address(link.host, link.port);
    const request = http.request(base);
    const count: u32 = if (base == 0) 1 else http.window;
    var seen: std.StaticBitSet(http.window) = .empty;
    var timeouts: u8 = 0;
    for (0..256) |attempt| {
        try send(fd, dest, &request);
        for (0..2 * http.window) |_| {
            var reply: Payload = undefined;
            const sender = receiveTimeout(fd, &reply, 20) catch |err| {
                if (err != error.EchoTimeout or timeouts == 3) return err;
                timeouts += 1;
                break;
            };
            if (sender.addr != dest.addr or sender.port != dest.port) return error.BadPeer;
            if (reply[0] == 0xff) break;
            const index = std.mem.readInt(u32, reply[0..4], .big);
            if (index < base) continue;
            if (index >= base + count) return error.BadSequence;
            if (!std.mem.eql(u8, &reply, &http.artifact(index))) return error.BadArtifact;
            seen.set(index - base);
            if (seen.count() == count) return;
        }
        try retryDelay(attempt);
    }
    return error.BrokerTimeout;
}

pub const Trial = struct {
    windowed: bool,
    local: bool,
    http_trial: bool,
    small_ns: u64 = 0,
    ready: std.atomic.Value(bool) = .init(false),
    completed: std.atomic.Value(u32) = .init(0),
    elapsed: anyerror!u64 = error.NoResult,

    fn download(self: *Trial) !u64 {
        const fd = if (self.local) -1 else try socket();
        defer if (!self.local) close(fd);
        const pair = if (self.local) try http.Pair.open(false) else undefined;
        defer if (self.local) pair.deinit();
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        var start = std.Io.Clock.awake.now(io);
        for (0..http.count) |i| {
            var chunk: Payload = undefined;
            const index: u32 = @intCast(i);
            if (self.windowed) {
                if (index != 0 and (index - 1) % http.window != 0) continue;
                try fetchWindow(fd, index);
            } else {
                if (self.local) try pair.transfer(index, &chunk) else try pull(fd, index, &chunk);
                if (!std.mem.eql(u8, &chunk, &http.artifact(index))) return error.BadArtifact;
            }
            const step: u32 = if (self.windowed and i != 0) http.window else 1;
            self.completed.store(index + step, .monotonic);
            if (i == 0) {
                self.small_ns = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
                start = std.Io.Clock.awake.now(io);
            } else if (i == 1) {
                self.ready.store(true, .release);
            }
        }
        return @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
    }

    pub fn worker(self: *Trial) void {
        self.elapsed = if (self.http_trial) self.download() else self.measure();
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
    var trial = Trial{
        .local = !mode.host(),
        .windowed = mode == .WIN,
        .http_trial = mode == .GET or mode == .TCP or mode == .WIN,
    };
    const thread = try std.Thread.spawn(.{}, Trial.worker, .{&trial});
    for (0..1000) |_| {
        if (trial.ready.load(.acquire)) break;
        _ = linux.sched_yield();
    }
    const before = trial.completed.load(.monotonic);
    const cache = @import("../cache.zig").run(io, mode);
    const overlap = trial.completed.load(.monotonic) - before;
    thread.join();
    const ns = try trial.elapsed;
    var buf: [144]u8 = undefined;
    if (trial.http_trial) {
        const line = try std.fmt.bufPrint(&buf, "tree http {s} small_ns={d} bulk_ns={d} overlap={d}\n", .{
            @tagName(mode), trial.small_ns, ns, overlap,
        });
        try std.Io.File.stdout().writeStreamingAll(io, line);
        return cache;
    }
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buf, "tree net {s} rounds={d} payload={d} elapsed_ns={d} overlap={d}\n", .{
        @tagName(mode), link.rounds, link.payload, ns, overlap,
    }));
    return cache;
}

// Linux 6.12.121 include/uapi/linux/route.h struct rtentry on arm64.
// The dedicated VM has a single Ethernet interface and one active image.
pub fn configureNat() !void {
    try configure(.LOC);
    try configure(.NAT);
    try addRoute(link.host, null);
}

// Linux 6.12.121 Documentation/networking/ip-sysctl.rst. Only PID 1
// enables forwarding. Children have neither NET_ADMIN nor NET_RAW.
pub fn router() !void {
    try configureNat();
    if (linux.mkdirat(linux.AT.FDCWD, "/wickproc", 0o700) != 0) return error.Forwarding;
    defer _ = linux.unlinkat(linux.AT.FDCWD, "/wickproc", linux.AT.REMOVEDIR);
    if (linux.mount("proc", "/wickproc", "proc", linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC, 0) != 0) return error.Forwarding;
    defer _ = linux.umount2("/wickproc", 0);
    const raw = linux.openat(linux.AT.FDCWD, "/wickproc/sys/net/ipv4/ip_forward", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (raw > std.math.maxInt(i32)) return error.Forwarding;
    const fd: i32 = @intCast(raw);
    defer close(fd);
    if (linux.write(fd, "1", 1) != 1) return error.Forwarding;
}

pub fn outbound(standalone: bool, membership: u8, egress: bool, gateway: u3, endpoint: ?@import("ipam.zig").Endpoint, slot: u16) !void {
    // RTF_REJECT keeps the other bridge and the router's relay ports
    // unreachable. The default route is installed last.
    const dns = @import("discovery.zig");
    const gw = [4]u8{ 10, if (standalone) 75 else dns.subnet(@ctz(membership)), 0, 1 };
    // DNS validates the source on the first attached transport lane.
    // Keep its host route independent of the service default gateway.
    if (!standalone and membership & 1 == 0) try addRoute(gw, dns.gateway);
    if (!egress) return;
    if (!standalone) try addRoute(null, .{ 10, 75, 0, 0 });
    for (0..8) |lane| {
        if (standalone or membership & (@as(u8, 1) << @intCast(lane)) == 0)
            try addRoute(null, .{ 10, dns.subnet(@intCast(lane)), 0, 0 });
    }
    try addRoute(null, link.guest);
    if (endpoint) |ep| return @import("bridge.zig").defaultRoute(@import("ipam.zig").bytes(ep.pool.gateway), dns.endpoint(slot, gateway));
    try addRoute(.{ 10, if (standalone) 75 else dns.subnet(gateway), 0, 1 }, null);
}

fn addRoute(gateway: ?[4]u8, reject: ?[4]u8) !void {
    const Route = extern struct {
        pad: usize = 0,
        dst: Address = .{ .port = 0, .addr = 0 },
        gateway: Address,
        mask: Address = .{ .port = 0, .addr = 0 },
        flags: u16 = 3, // RTF_UP | RTF_GATEWAY
        unused: [62]u8 = @splat(0),
    };
    comptime {
        std.debug.assert(@offsetOf(Route, "flags") == 56);
        std.debug.assert(@sizeOf(Route) == 120);
    }
    const fd = try socket();
    defer close(fd);
    var route = Route{ .gateway = address(gateway orelse @splat(0), 0) };
    if (gateway != null and reject != null) {
        route.flags = 7; // RTF_UP | RTF_GATEWAY | RTF_HOST
        route.dst = address(reject.?, 0);
        route.mask = address(@splat(255), 0);
    } else if (reject) |ip| {
        route.flags = if (ip[1] == 73) 0x205 else 0x201;
        route.dst = address(ip, 0);
        route.mask = address(if (ip[1] == 73) @splat(255) else @import("discovery.zig").mask, 0);
    }
    const result = linux.ioctl(fd, linux.SIOCADDRT, @intFromPtr(&route));
    if (result != 0 and linux.errno(result) != .EXIST) return error.DefaultRoute;
}
