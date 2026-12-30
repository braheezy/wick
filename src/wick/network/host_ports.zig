// Wick pool v1 "1 n <slot> <snapshot>". Three printable digits encode
// each protocol/port pair. No guest-selected Mac address or translation.
const std = @import("std");
const publish = @import("publish.zig");
const Set = publish.Set;
const linux = std.os.linux;
const Io = std.Io;
const Str = []const u8;
comptime {
    // The banked pool console accepts 32 bytes including framing.
    if (publish.per_service * 3 + 8 > 32) @compileError("listener snapshot exceeds console frame");
}
const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_";

pub fn encode(set: *const Set, buf: *[24]u8) Str {
    for (set.slice(), 0..) |b, i| {
        const key = b.key();
        for (0..3) |j| buf[i * 3 + j] = alphabet[(key >> @intCast(j * 6)) & 63];
    }
    return buf[0 .. set.len * 3];
}

pub fn decode(data: Str) !Set {
    if (data.len > 24 or data.len % 3 != 0) return error.BadGuestFrame;
    var result = Set{};
    for (0..data.len / 3) |i| {
        var key: usize = 0;
        for (data[i * 3 ..][0..3], 0..) |digit, j| {
            const n = std.mem.indexOfScalar(u8, alphabet, digit) orelse return error.BadGuestFrame;
            key |= n << @intCast(j * 6);
        }
        if (key >= 1 << 17) return error.BadGuestFrame;
        const port: u16 = @truncate(key);
        try result.append(.{ .host = port, .guest = port, .protocol = if (key > 65535) .udp else .tcp });
    }
    return result;
}

// Linux v6.12.121 net/ipv4/{tcp_ipv4,udp}.c seq_file columns.
// Only wildcard or eth0 listeners can receive traffic sent by libslirp.
const Listener = struct { inode: u64, binding: publish.Binding };
fn listener(line: Str, protocol: publish.Protocol) ?Listener {
    var tokens = std.mem.tokenizeAny(u8, line, " \t");
    _ = tokens.next() orelse return null;
    const local = tokens.next() orelse return null;
    if (local.len != 13 or local[8] != ':') return null;
    const addr = std.fmt.parseInt(u32, local[0..8], 16) catch return null;
    if (addr != 0 and addr != @as(u32, @bitCast(@import("link.zig").guest))) return null;
    const port = std.fmt.parseInt(u16, local[9..], 16) catch return null;
    if (port == 0) return null;
    _ = tokens.next() orelse return null;
    const state = tokens.next() orelse return null;
    if (!std.mem.eql(u8, state, if (protocol == .tcp) "0A" else "07")) return null;
    for (0..5) |_| _ = tokens.next() orelse return null;
    const inode = std.fmt.parseInt(u64, tokens.next() orelse return null, 10) catch return null;
    if (inode == 0) return null;
    return .{ .inode = inode, .binding = .{ .host = port, .guest = port, .protocol = protocol } };
}

const root = "/wick-listeners";
pub fn mount() !void {
    if (linux.mkdirat(linux.AT.FDCWD, root, 0o700) != 0) return error.ListenerMount;
    const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC | linux.MS.RDONLY;
    if (linux.mount("proc", root, "proc", flags, 0) != 0) return error.ListenerMount;
}

pub const Scan = struct {
    // SAFETY: read initializes each element before incrementing len.
    listeners: [256]Listener = undefined,
    len: usize = 0,

    pub fn read(self: *Scan, io: Io) void {
        var buf: [65536]u8 = undefined;
        inline for (.{ publish.Protocol.tcp, publish.Protocol.udp }) |proto| {
            const path = root ++ "/net/" ++ @tagName(proto);
            const bytes = Io.Dir.cwd().readFile(io, path, &buf) catch "";
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                if (self.len == self.listeners.len) break;
                self.listeners[self.len] = listener(line, proto) orelse continue;
                self.len += 1;
            }
        }
    }

    pub fn owned(self: *const Scan, io: Io, slot: usize) Set {
        var result = Set{};
        var buf: [2048]u8 = undefined;
        const cgroup = @import("../guest/cgroup.zig");
        // SAFETY: slotPath initializes the returned sentinel-terminated path.
        var path_buffer: cgroup.PathBuffer = undefined;
        const path = cgroup.slotPath(slot, "/cgroup.procs", &path_buffer);
        const bytes = Io.Dir.cwd().readFile(io, path, &buf) catch return result;
        var pids = std.mem.tokenizeScalar(u8, bytes, '\n');
        var budget: usize = 2048;
        for (0..128) |_| {
            const pid = std.fmt.parseInt(u32, pids.next() orelse break, 10) catch continue;
            self.collect(io, pid, &budget, &result);
            if (budget == 0 or result.len == publish.per_service) break;
        }
        return result;
    }

    fn collect(self: *const Scan, io: Io, pid: u32, budget: *usize, result: *Set) void {
        var name: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&name, root ++ "/{d}/fd", .{pid}) catch return;
        const dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (budget.* != 0 and result.len < publish.per_service) {
            const e = (it.next(io) catch return) orelse return;
            budget.* -= 1;
            var buf: [48]u8 = undefined;
            const n = dir.readLink(io, e.name, &buf) catch continue;
            const raw = std.mem.cutPrefix(u8, buf[0..n], "socket:[") orelse continue;
            const number = std.mem.cutSuffix(u8, raw, "]") orelse continue;
            const ino = std.fmt.parseInt(u64, number, 10) catch continue;
            for (self.listeners[0..self.len]) |item| {
                if (item.inode != ino) continue;
                if (!result.containsBinding(item.binding)) result.append(item.binding) catch return;
                break;
            }
        }
    }
};

test "listener snapshots accept only equal ports on loopback" {
    const t = std.testing;
    var set = Set{};
    const line = "0: 00000000:7E90 00000000:0000 0A 0:0 0:0 0 1000 0 4239";
    const tcp = listener(line, .tcp).?;
    try t.expectEqual(4239, tcp.inode);
    try t.expect(listener(line, .udp) == null);
    try set.append(tcp.binding);
    try set.append(.{ .guest = 65535, .host = 65535, .protocol = .udp });
    var buf: [24]u8 = undefined;
    try t.expectEqualDeep(set, try decode(encode(&set, &buf)));
    try t.expectError(error.BadGuestFrame, decode("___"));
    try t.expectError(error.BadGuestFrame, decode("0"));
    try t.expectError(error.BadGuestFrame, decode("!!!"));
    try t.expectError(error.DuplicatePort, decode("100100"));
    try t.expectError(error.BadGuestFrame, decode("100100100100100100100100100"));
    try t.expect(listener("0: 0100007F:7E90 00000000:0000 0A 0:0 0:0 0 1000 0 4239", .tcp) == null);
    try t.expectError(error.InvalidPort, decode("000"));
}
