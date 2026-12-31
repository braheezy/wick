// Linux v6.12.121 include/uapi/linux/{if_link,rtnetlink,veth,netlink,sockios}.h.
// PID 1 owns the bridge and UDP socket. Each child owns its network
// namespace. Linux removes both veth ends when that namespace goes away.
const std = @import("std");
const linux = std.os.linux;
const abi = @import("guest_abi");
const net = @import("network.zig");
const dns = @import("discovery.zig");
const Bridge = @This();

fd: i32 = -1,
rotation: dns.Rotation = .{},
forward: @import("Forward.zig") = .{},
custom_gateway: [8]u32 = @splat(0),
indices: [9]i32 = @splat(0),

// Default published services use a separate /22 with no Compose DNS.
// The setup marker cannot be a valid service label.
pub const standalone = "*";

pub fn address(index: usize, default_network: bool) [4]u8 {
    var ip = dns.addresses[index];
    if (default_network) ip[1] = 75;
    return ip;
}

pub fn join(fd: i32, name: []const u8, alias: []const u8, slot_index: u16, membership: u8, interfaces: []const []const u8, macs: *const @import("interfaces.zig").Macs) !void {
    const isolated = std.mem.eql(u8, name, standalone);
    if (!isolated and !dns.validName(name)) return error.InvalidName;
    var buffer: [dns.labels_max]u8 = undefined;
    const labels = if (!isolated and alias.len != 0)
        try std.fmt.bufPrint(&buffer, "{s}\x00{s}", .{ name, alias })
    else
        name;
    if (!isolated and !dns.validLabels(labels)) return error.InvalidName;
    if (linux.sendto(fd, labels.ptr, labels.len, linux.MSG.NOSIGNAL, null, 0) != labels.len) return error.SetupFailed;
    var reply: [1]u8 = undefined;
    if (linux.read(fd, &reply, 1) != 1 or reply[0] != '+') return error.NoLink;
    try net.configure(.LOC);
    if (isolated) return net.configureSubnet("svc0", address(slot_index, true), dns.mask);
    var bits = membership;
    while (bits != 0) : (bits &= bits - 1) {
        const lane: u8 = @ctz(bits);
        var device = "svc0".*;
        device[3] += lane;
        const custom = lane < interfaces.len and interfaces[lane].len != 0;
        const target = if (custom) interfaces[lane] else &device;
        if (!std.mem.eql(u8, &macs[lane], &@import("interfaces.zig").empty)) try net.setMac(&device, macs[lane]);
        if (custom) try net.renamePeer(&device, target);
        try net.configureSubnet(target, dns.endpoint(slot_index, lane), dns.mask);
    }
}

fn init(self: *Bridge, id: u8) !void {
    const raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    const fd: i32 = @intCast(raw);
    errdefer _ = linux.close(fd);
    var device = "wick0".*;
    device[4] += id;
    const name: [:0]const u8 = &device;
    if (linux.ioctl(fd, linux.SIOCBRADDBR, @intFromPtr(name.ptr)) != 0) return error.CreateBridge;
    errdefer _ = linux.ioctl(fd, linux.SIOCBRDELBR, @intFromPtr(name.ptr));
    var req = net.interface(name);
    // A bridge otherwise inherits a port MAC. Replacing that port
    // invalidates the surviving service's cached DNS neighbor.
    if (linux.ioctl(fd, linux.SIOCGIFHWADDR, @intFromPtr(&req)) != 0) return error.BridgeAddress;
    @memcpy(req.ifru.hwaddr.data[0..6], &[_]u8{ 2, 0, 0, 0, 1, 1 + id });
    if (linux.ioctl(fd, linux.SIOCSIFHWADDR, @intFromPtr(&req)) != 0) return error.BridgeAddress;
    if (linux.ioctl(fd, linux.SIOCGIFINDEX, @intFromPtr(&req)) != 0) return error.BridgeIndex;
    var router = dns.gateway;
    router[1] += id;
    try net.configureSubnet(name, router, dns.mask);
    if (id != 0) {
        self.indices[id] = req.ifru.ivalue;
        _ = linux.close(fd);
        return;
    }
    // A bridge must be down before SIOCBRDELBR can roll back a failed bind.
    errdefer {
        var down = net.interface(name);
        _ = linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&down));
    }
    const addr = net.address(dns.gateway, 53);
    if (linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)) != 0) return error.Bind;
    self.fd = fd;
    self.indices[0] = req.ifru.ivalue;
}

pub fn respond(self: *Bridge, names: [][]const u8, memberships: []const u8, custom: []const dns.Addresses, egress: []const bool, upstreams: []const ?@import("Upstreams.zig"), virtual: []const u8) void {
    var buf: [512]u8 = undefined;
    var from: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    const size = linux.recvfrom(self.fd, &buf, buf.len, linux.MSG.TRUNC, @ptrCast(&from), &len);
    if (size > buf.len or len != @sizeOf(linux.sockaddr.in)) return;
    const ip: [4]u8 = @bitCast(from.addr);
    const host = @as(usize, ip[2]) * 256 + ip[3];
    if (host < 2 or host - 2 >= names.len) return;
    const bits = memberships[host - 2];
    if (bits == 0 or !std.mem.eql(u8, &ip, &dns.endpoint(host - 2, @ctz(bits)))) return;

    var resolved: [dns.addresses.len][4]u8 = undefined;
    for (memberships, names, 0..) |other, *name, i| {
        const shared = other & bits;
        if (shared == 0) {
            name.* = "";
        } else resolved[i] = dns.laneAddress(custom, i, @intCast(@ctz(shared)));
    }
    const reply = dns.scoped(&self.rotation, &buf, size, names, virtual, .{ .client = bits, .memberships = memberships, .resolved = resolved[0..names.len], .custom = custom }, names[host - 2]) orelse pending: {
        if (!egress[host - 2] and upstreams[host - 2] == null) break :pending @import("question.zig").refuse(buf[0..size]) orelse return;
        self.forward.submit(self.fd, from, buf[0..size], host - 2, upstreams[host - 2]);
        return;
    };
    _ = linux.sendto(self.fd, reply.ptr, reply.len, 0, @ptrCast(&from), len);
}

// Fixed RTM_NEWLINK layout. Attribute lengths exclude their own alignment
// padding. The kernel picks an unused name for the bridge end.
fn attr(kind: u16, payload: u16) abi.struct_rtattr {
    return .{ .rta_type = kind, .rta_len = 4 + payload };
}
const Peer = extern struct {
    info: abi.struct_ifinfomsg = .{},
    name_attr: abi.struct_rtattr = attr(abi.IFLA_IFNAME, 5),
    name: [8]u8 = "svc0\x00\x00\x00\x00".*,
    address: abi.struct_rtattr = attr(abi.IFLA_ADDRESS, 6),
    mac: [8]u8,
    namespace: abi.struct_rtattr = attr(abi.IFLA_NET_NS_PID, 4),
    pid: i32,
};
const Data = extern struct {
    peer_attr: abi.struct_rtattr = attr(abi.VETH_INFO_PEER, @sizeOf(Peer)),
    peer: Peer,
};
const Info = extern struct {
    kind: abi.struct_rtattr = attr(abi.IFLA_INFO_KIND, 5),
    driver: [8]u8 = "veth\x00\x00\x00\x00".*,
    data_attr: abi.struct_rtattr = attr(abi.IFLA_INFO_DATA, @sizeOf(Data)),
    data: Data,
};
const Request = extern struct {
    header: abi.struct_nlmsghdr = .{
        .nlmsg_len = @sizeOf(Request),
        .nlmsg_type = abi.RTM_NEWLINK,
        .nlmsg_flags = linux.NLM_F_REQUEST | linux.NLM_F_CREATE | linux.NLM_F_EXCL | linux.NLM_F_ACK,
        .nlmsg_seq = 1,
    },
    link: abi.struct_ifinfomsg = .{ .ifi_flags = 1, .ifi_change = 1 },
    master: abi.struct_rtattr = attr(abi.IFLA_MASTER, 4),
    index: i32,
    info_attr: abi.struct_rtattr = attr(abi.IFLA_LINKINFO, @sizeOf(Info)),
    info: Info,
};
comptime {
    std.debug.assert(@sizeOf(abi.struct_rtattr) == 4 and @sizeOf(abi.struct_nlmsghdr) == 16);
    std.debug.assert(@sizeOf(Peer) == 48 and @offsetOf(Peer, "pid") == 44);
    std.debug.assert(@offsetOf(Request, "info") == 44 and @sizeOf(Request) == 112);
}

// The per-slot /22 stays the transport for the resolver, egress and port
// relays. Only the service namespaces install connected IPAM subnet routes.
// Linux v6.12.121 net/ipv4/devinet.c devinet_ioctl, SIOCSIFADDR aliases.
pub fn gateway(self: *Bridge, lane: u3, ip: u32) !void {
    var device = "wick0:ipam".*;
    device[4] += dns.subnet(lane) - 74;
    if (self.custom_gateway[lane] == ip) return;
    if (self.custom_gateway[lane] != 0) {
        var req = net.interface(&device);
        if (linux.ioctl(self.fd, linux.SIOCSIFFLAGS, @intFromPtr(&req)) != 0) return error.GatewayRemoval;
        self.custom_gateway[lane] = 0;
    }
    if (ip != 0) {
        try net.configureSubnet(&device, @import("ipam.zig").bytes(ip), @splat(255));
        self.custom_gateway[lane] = ip;
    }
}

pub fn attach(self: *Bridge, pid: i32, slot_index: u16, isolated: bool, membership: u8) !void {
    if (isolated) return self.connect(pid, slot_index, 1, 0);
    if (self.indices[0] == 0) try self.init(0);
    var bits = membership;
    while (bits != 0) : (bits &= bits - 1) {
        const lane: u8 = @ctz(bits);
        try self.connect(pid, slot_index, dns.subnet(lane) - 74, lane);
    }
}

fn connect(self: *Bridge, pid: i32, slot_index: u16, id: u8, lane: u8) !void {
    if (self.indices[id] == 0) try self.init(id);
    // Preserve neighbors' ARP entries across slot reuse.
    var peer = Peer{ .pid = pid, .mac = .{ 2, 0, 0, dns.addresses[slot_index][2], 1, dns.addresses[slot_index][3], 0, 0 } };
    peer.name[3] += lane;
    peer.mac[2] = id;
    const request = Request{ .index = self.indices[id], .info = .{ .data = .{ .peer = peer } } };
    try submit(std.mem.asBytes(&request));
}

// Linux v6.12.121 include/uapi/linux/rtnetlink.h, RTM_NEWROUTE.
// Use the configured gateway for the default route. RTA_PREFSRC keeps
// replies on the slot transport that libslirp routes back to the VM.
pub fn defaultRoute(router: [4]u8, source: [4]u8) !void {
    const Route = extern struct {
        header: abi.struct_nlmsghdr = .{ .nlmsg_len = @sizeOf(@This()), .nlmsg_type = abi.RTM_NEWROUTE, .nlmsg_flags = linux.NLM_F_REQUEST | linux.NLM_F_CREATE | linux.NLM_F_EXCL | linux.NLM_F_ACK, .nlmsg_seq = 1 },
        route: abi.struct_rtmsg = .{ .rtm_family = linux.AF.INET, .rtm_table = abi.RT_TABLE_MAIN, .rtm_protocol = abi.RTPROT_BOOT, .rtm_scope = abi.RT_SCOPE_UNIVERSE, .rtm_type = abi.RTN_UNICAST },
        via: abi.struct_rtattr = attr(abi.RTA_GATEWAY, 4),
        gateway_ip: [4]u8,
        preferred: abi.struct_rtattr = attr(abi.RTA_PREFSRC, 4),
        ip: [4]u8,
    };
    comptime std.debug.assert(@sizeOf(Route) == 44 and @offsetOf(Route, "via") == 28);
    const req = Route{ .gateway_ip = router, .ip = source };
    try submit(std.mem.asBytes(&req));
}

// The stream kernel denies every non-GET rtnetlink message from tasks
// with no_new_privs before dispatch. This incomplete RTM_NEWROUTE has
// only a family byte, no rtmsg and no create flag. It cannot add a route.
// Require the guard's EACCES before allowing NET_ADMIN workloads to run.
pub fn requireRouteGuard() !void {
    const probe = extern struct {
        header: abi.struct_nlmsghdr = .{ .nlmsg_len = 17, .nlmsg_type = abi.RTM_NEWROUTE, .nlmsg_flags = linux.NLM_F_REQUEST | linux.NLM_F_ACK, .nlmsg_seq = 1 },
        family: u8 = linux.AF.INET,
        padding: [3]u8 = @splat(0),
    }{};
    if (try exchange(std.mem.asBytes(&probe)) != -@as(i32, @backingInt(linux.E.ACCES)))
        return error.MissingRouteGuard;
}

fn submit(bytes: []const u8) !void {
    if (try exchange(bytes) != 0) return error.LinkRejected;
}

fn exchange(bytes: []const u8) !i32 {
    const raw = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, linux.NETLINK.ROUTE);
    if (raw > std.math.maxInt(i32)) return error.Netlink;
    const fd: i32 = @intCast(raw);
    defer _ = linux.close(fd);
    const dest = linux.sockaddr.nl{ .pid = 0, .groups = 0 };
    if (linux.sendto(fd, bytes.ptr, bytes.len, 0, @ptrCast(&dest), @sizeOf(linux.sockaddr.nl)) != bytes.len)
        return error.NewLink;
    var poll = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&poll, 1, 500) != 1) return error.LinkTimeout;
    var ack: [256]u8 = undefined;
    const size = linux.recvfrom(fd, &ack, ack.len, linux.MSG.DONTWAIT, null, null);
    if (size < 20 or size > ack.len or std.mem.readInt(u16, ack[4..6], .little) != abi.NLMSG_ERROR or
        std.mem.readInt(u32, ack[8..12], .little) != 1) return error.LinkRejected;
    return std.mem.readInt(i32, ack[16..20], .little);
}
