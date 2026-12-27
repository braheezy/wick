//! Prepare the private Darwin build from the pinned libslirp v4.9.8 tree.
//! The dependency is immutable. Only the build cache receives generated files.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const max_file = Io.Limit.limited(256 * 1024);

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.ExpectedSourceAndDestination;
    const root = try Io.Dir.cwd().openDir(io, args[1], .{});
    defer root.close(io);
    const src = try root.openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    const out = try Io.Dir.cwd().createDirPathOpen(io, args[2], .{});
    defer out.close(io);
    const meson = try root.readFileAlloc(io, "meson.build", a, max_file);
    if (std.mem.find(u8, meson, "version : '4.9.8'") == null) return error.UnexpectedSlirpVersion;

    var version: Str = try src.readFileAlloc(io, "libslirp-version.h.in", a, max_file);
    for ([_]Str{ "MAJOR_VERSION", "MINOR_VERSION", "MICRO_VERSION", "VERSION_STRING" }, [_]Str{ "4", "9", "8", "\"4.9.8\"" }) |key, value| {
        const token = try a.print("@SLIRP_{s}@", .{key});
        version = try std.mem.replaceOwned(u8, a, version, token, value);
    }
    if (std.mem.findScalar(u8, version, '@') != null) return error.UnknownVersionToken;
    try out.writeFile(io, .{ .sub_path = "libslirp-version.h", .data = version });
    const license = try prepareSources(a, io, root, src, out);
    try out.writeFile(io, .{ .sub_path = "LICENSE.libslirp", .data = license });
}

fn adapt(a: Allocator, name: Str, file: Str) !Str {
    const eq = std.mem.eql;
    // v4.9.8 ip_input.c ip_reass receives a null queue for the first
    // fragment. Do not apply container_of until a queue exists.
    if (eq(u8, name, "ip_input.c")) return replaceOnce(a, file, "struct ipas *first = container_of(q, struct ipas, ipq);\n    register struct ipas *cursor;", "struct ipas *first = q ? container_of(q, struct ipas, ipq) : NULL;\n    register struct ipas *cursor;");
    if (eq(u8, name, "socket.c")) return udpForward(a, file);
    if (eq(u8, name, "socket.h")) return replaceOnce(a, file, "    int32_t so_state;", "#define WICK_UDP_PEERS 64\n    uint16_t wick_port[WICK_UDP_PEERS];\n    uint16_t wick_token[WICK_UDP_PEERS];\n    struct in_addr wick_addr[WICK_UDP_PEERS];\n    int64_t wick_until[WICK_UDP_PEERS];\n    int32_t so_state;");
    if (eq(u8, name, "misc.c")) return selectMisc(a, file);
    if (eq(u8, name, "slirp.c")) return routeBridge(a, try alignFrames(a, file, &.{ "arp_reply", "arp_req", "buf" }));
    if (eq(u8, name, "ncsi.c")) return alignFrames(a, file, &.{"ncsi_reply"});
    if (eq(u8, name, "tcpip.h")) return alignTcp(a, file);
    return file;
}

// libslirp 4.9.8 slirp.c if_encap4. Both /22s are behind the
// virtio router. ARP for the next hop, preserving the IP destination.
fn routeBridge(a: Allocator, file: Str) !Str {
    const routed = try replaceOnce(a, file, "rah->ar_tip = iph->ip_dst.s_addr;", "rah->ar_tip = htonl(hop);");
    return replaceOnce(a, routed, "if (!arp_table_search(slirp, iph->ip_dst.s_addr, ethaddr)) {",
        \\uint32_t dst = ntohl(iph->ip_dst.s_addr);
        \\    uint32_t subnet = dst & 0xfffffc00u;
        \\    uint32_t hop = (subnet == 0x0a4a0000u || subnet == 0x0a4b0000u) ? 0x0a490002u : dst;
        \\    if (!arp_table_search(slirp, htonl(hop), ethaddr)) {
    );
}

// v4.9.8 tcp_input.c AF_INET prepends a pseudoheader and a two-pointer
// qlink to an 8-byte aligned IPv4 packet. The original 68 - 40 byte shift
// leaves qlink misaligned. Grow the zeroed checksum union by four bytes.
// The 32-byte shift fits the existing TCPIPHDR_DELTA. No wire bytes change.
fn alignTcp(a: Allocator, file: Str) !Str {
    const end = "    } ti;";
    if (std.mem.count(u8, file, end) != 1) return error.UnexpectedTcpLayout;
    const padded = try std.mem.replaceOwned(u8, a, file, end, "        uint8_t wick_padding[40];\n" ++ end);
    return std.mem.concat(a, u8, &.{
        padded,
        "\n_Static_assert(sizeof(struct tcpiphdr) == 72, \"tcpiphdr size\");\n",
        "_Static_assert(TCPIPHDR_DELTA == 48, \"IPv4 queue headroom\");\n",
    });
}

// v4.9.8 slirp.c arp_input, if_encap4, if_encap and ncsi.c ncsi_input
// place struct ethhdr at offset 2 and the payload at 16. Byte arrays alone
// can start on an odd address, which trips Clang's alignment sanitizer.
fn alignFrames(a: Allocator, file: Str, frames: []const Str) !Str {
    var code = file;
    for (frames) |frame| {
        const decl = try a.print("uint8_t {s}[", .{frame});
        if (std.mem.count(u8, code, decl) != 1) return error.UnexpectedFrameLayout;
        const aligned = try a.print("_Alignas(4) {s}", .{decl});
        code = try std.mem.replaceOwned(u8, a, code, decl, aligned);
    }
    return code;
}

// src/misc.c mixes queue and socket helpers with process launching and two
// GString reports. Drop those entire sections. compat.zig rejects fork_exec.
fn selectMisc(a: Allocator, misc: Str) !Str {
    const launch = std.mem.find(u8, misc, "static int slirp_socketpair_with_oob(") orelse return error.MissingLauncher;
    const socket = std.mem.find(u8, misc, "int open_unix(") orelse return error.MissingSocket;
    const reports = std.mem.find(u8, misc, "SLIRP_EXPORT\nchar *slirp_connection_info(") orelse return error.MissingReports;
    const bind = std.mem.find(u8, misc, "int slirp_bind_outbound(") orelse return error.MissingBind;
    if (!(launch < socket and socket < reports and reports < bind)) return error.UnexpectedMiscLayout;
    return std.mem.concat(a, u8, &.{ misc[0..launch], misc[socket..reports], misc[bind..] });
}

fn less(_: void, lhs: Str, rhs: Str) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

// COPYRIGHT points to file-level BSD and MIT notices. Preserve the original
// leading comment blocks in stable filename order alongside the main license.
fn prepareSources(a: Allocator, io: Io, root: Io.Dir, src: Io.Dir, out: Io.Dir) !Str {
    var names: std.ArrayList(Str) = .empty;
    var iterator = src.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".h") and !std.mem.endsWith(u8, entry.name, ".c")) continue;
        try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort(Str, names.items, {}, less);
    var text: Io.Writer.Allocating = .init(a);
    for ([_]Str{ "LICENSE", "COPYRIGHT" }) |name| {
        try text.writer.writeAll(try root.readFileAlloc(io, name, a, max_file));
        try text.writer.writeByte('\n');
    }
    for (names.items) |name| {
        const file = try src.readFileAlloc(io, name, a, max_file);
        try out.writeFile(io, .{ .sub_path = name, .data = try adapt(a, name, file) });
        var tail: Str = file;
        while (std.mem.startsWith(u8, tail, "/*")) {
            const end = std.mem.find(u8, tail, "*/") orelse return error.InvalidNotice;
            tail = std.mem.trimStart(u8, tail[end + 2 ..], " \t\r\n");
        }
        if (std.mem.find(u8, tail, "Copyright") != null) return error.UnexpectedCopyright;
        try text.writer.print("src/{s}\n{s}\n", .{ name, file[0 .. file.len - tail.len] });
    }
    return text.written();
}

// v4.9.8 socket.c sorecvfrom/sosendto. The normal vhost translation
// denies host loopback. On a published IPv4 UDP socket, record only
// observed IPv4 sources and restrict sends to those recent peers.
fn replaceOnce(a: Allocator, file: Str, old: Str, new: Str) !Str {
    if (std.mem.count(u8, file, old) != 1) return error.UnexpectedSocketLayout;
    return std.mem.replaceOwned(u8, a, file, old, new);
}

fn udpForward(a: Allocator, file: Str) !Str {
    const start = "void sorecvfrom(struct socket *so)";
    const helpers = try replaceOnce(a, file, start, @embedFile("udp_peers.h") ++ "\n" ++ start);
    const receive = try replaceOnce(a, helpers, "sotranslate_in(so, &saddr);",
        \\if (wick_udp_forward(so)) {
        \\                struct sockaddr_in *source = (struct sockaddr_in *)&saddr;
        \\                if (saddr.ss_family != AF_INET || !source->sin_port || !wick_udp_receive(so, source)) {
        \\                    m_free(m);
        \\                    return;
        \\                }
        \\
        \\            } else {
        \\                sotranslate_in(so, &saddr);
        \\            }
    );
    return replaceOnce(a, receive, "if (sotranslate_out(so, &addr) < 0) {",
        \\if (wick_udp_forward(so)) {
        \\        if (addr.ss_family != AF_INET || wick_udp_reply(so, (struct sockaddr_in *)&addr) < 0)
        \\            return -1;
        \\    } else if (sotranslate_out(so, &addr) < 0) {
    );
}
