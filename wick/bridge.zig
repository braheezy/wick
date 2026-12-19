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
index: i32 = 0,

pub fn join(fd: i32, name: []const u8, slot_index: u16) !void {
    if (!dns.valid(name)) return error.InvalidName;
    if (linux.sendto(fd, name.ptr, name.len, linux.MSG.NOSIGNAL, null, 0) != name.len) return error.SetupFailed;
    var reply: [1]u8 = undefined;
    if (linux.read(fd, &reply, 1) != 1 or (reply[0] != '+' and reply[0] != 'P')) return error.NoLink;
    try net.configure(.LOC);
    // Only a direct publisher receives the VM's virtio NIC. Its
    // connected route reaches the forwarder without a default route.
    if (reply[0] == 'P') try net.configureLink("eth0", @import("link.zig").guest);
    try net.configureSubnet("svc0", dns.addresses[slot_index], dns.mask);
}

fn init(self: *Bridge) !void {
    const raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    const fd: i32 = @intCast(raw);
    errdefer _ = linux.close(fd);
    const name = "wick0";
    if (linux.ioctl(fd, linux.SIOCBRADDBR, @intFromPtr(name)) != 0) return error.CreateBridge;
    errdefer _ = linux.ioctl(fd, linux.SIOCBRDELBR, @intFromPtr(name));
    var req = net.interface(name);
    // A bridge otherwise inherits a port MAC. Replacing that port
    // invalidates the surviving service's cached DNS neighbor.
    if (linux.ioctl(fd, linux.SIOCGIFHWADDR, @intFromPtr(&req)) != 0) return error.BridgeAddress;
    @memcpy(req.ifru.hwaddr.data[0..6], &[_]u8{ 2, 0, 0, 0, 1, 1 });
    if (linux.ioctl(fd, linux.SIOCSIFHWADDR, @intFromPtr(&req)) != 0) return error.BridgeAddress;
    if (linux.ioctl(fd, linux.SIOCGIFINDEX, @intFromPtr(&req)) != 0) return error.BridgeIndex;
    try net.configureSubnet(name, dns.gateway, dns.mask);
    // A bridge must be down before SIOCBRDELBR can roll back a failed bind.
    errdefer {
        var down = net.interface(name);
        _ = linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&down));
    }
    const addr = net.address(dns.gateway, 53);
    if (linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)) != 0) return error.Bind;
    self.* = .{ .fd = fd, .index = req.ifru.ivalue };
}

pub fn respond(self: *Bridge, names: []const []const u8, virtual: []const u8) void {
    var buf: [512]u8 = undefined;
    var from: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    const size = linux.recvfrom(self.fd, &buf, buf.len, linux.MSG.TRUNC, @ptrCast(&from), &len);
    if (size > buf.len or len != @sizeOf(linux.sockaddr.in)) return;
    const reply = dns.resolve(&self.rotation, &buf, size, names, virtual) orelse return;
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

pub fn attach(self: *Bridge, pid: i32, slot_index: u16, published: bool) !void {
    if (self.fd < 0) try self.init();
    if (published) try moveUplink(pid);
    // Preserve neighbors' ARP entries across slot reuse.
    const peer = Peer{ .pid = pid, .mac = .{ 2, 0, 0, dns.addresses[slot_index][2], 1, dns.addresses[slot_index][3], 0, 0 } };
    const request = Request{ .index = self.index, .info = .{ .data = .{ .peer = peer } } };
    try submit(std.mem.asBytes(&request));
}

// Linux v6.12.121 net/core/dev.c default_device_exit_batch
// returns the physical device to the initial namespace at teardown.
fn moveUplink(pid: i32) !void {
    const raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    const fd: i32 = @intCast(raw);
    defer _ = linux.close(fd);
    var req = net.interface("eth0");
    if (linux.ioctl(fd, linux.SIOCGIFINDEX, @intFromPtr(&req)) != 0) return error.NoUplink;
    const Move = extern struct {
        header: abi.struct_nlmsghdr,
        info: abi.struct_ifinfomsg,
        namespace: abi.struct_rtattr = attr(abi.IFLA_NET_NS_PID, 4),
        target: i32,
    };
    comptime std.debug.assert(@sizeOf(Move) == 40);
    const move = Move{
        .header = .{
            .nlmsg_len = @sizeOf(Move),
            .nlmsg_type = abi.RTM_NEWLINK,
            .nlmsg_flags = linux.NLM_F_REQUEST | linux.NLM_F_ACK,
            .nlmsg_seq = 1,
        },
        .info = .{ .ifi_index = req.ifru.ivalue },
        .target = pid,
    };
    try submit(std.mem.asBytes(&move));
}

fn submit(bytes: []const u8) !void {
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
        std.mem.readInt(u32, ack[8..12], .little) != 1 or std.mem.readInt(i32, ack[16..20], .little) != 0)
        return error.LinkRejected;
}
