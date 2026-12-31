// Linux 6.12.121 net/core/net-procfs.c dev_seq_printf_stats and
// Documentation/admin-guide/cgroup-v2.rst, memory.stat and io.stat.
const std = @import("std");
const linux = std.os.linux;
const Meter = @import("../transport/protocol.zig").Meter;
const cgroup = @import("cgroup.zig");
const Str = []const u8;

fn read(path: [*:0]const u8, buf: []u8) !Str {
    const raw = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true, .NOFOLLOW = true }, 0);
    if (raw > std.math.maxInt(i32)) return error.Unavailable;
    const fd: i32 = @intCast(raw);
    defer if (linux.close(fd) != 0) std.process.exit(66);
    var used: usize = 0;
    while (used < buf.len) {
        const n = linux.read(fd, buf[used..].ptr, buf.len - used);
        if (n > buf.len - used) return error.Unavailable;
        if (n == 0) return buf[0..used];
        used += n;
    }
    return error.Overflow;
}

fn devices(data: Str) !Meter {
    var total = Meter{ .kind = .network };
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    _ = lines.next() orelse return error.InvalidHeader;
    _ = lines.next() orelse return error.InvalidHeader;
    while (lines.next()) |line| {
        const colon = std.mem.findScalarLast(u8, line, ':') orelse return error.InvalidDevice;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " "), "lo")) continue;
        var fields = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
        total.input = try std.math.add(u64, total.input, try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidDevice, 10));
        for (0..7) |_| _ = fields.next() orelse return error.InvalidDevice;
        total.output = try std.math.add(u64, total.output, try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidDevice, 10));
    }
    return total;
}

pub fn network(pid: i32) !Meter {
    // The supervisor retains the unreaped service PID. Never read a path
    // relative to the container root or enter its network namespace.
    const root = "/wick-stats";
    if (linux.mkdirat(linux.AT.FDCWD, root, 0o700) != 0) return error.Unavailable;
    defer _ = linux.unlinkat(linux.AT.FDCWD, root, linux.AT.REMOVEDIR);
    const flags = linux.MS.RDONLY | linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC;
    if (linux.mount("proc", root, "proc", flags, 0) != 0) return error.Unavailable;
    defer if (linux.umount2(root, 0) != 0) std.process.exit(66);
    var path: [64]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&path, root ++ "/{d}/net/dev", .{pid}, 0);
    var buf: [4096]u8 = undefined;
    return devices(try read(file, &buf));
}

fn disk(data: Str) !Meter {
    var total = Meter{ .kind = .block };
    var fields = std.mem.tokenizeAny(u8, data, " \n\t");
    while (fields.next()) |field| {
        if (std.mem.cutPrefix(u8, field, "rbytes=")) |value|
            total.input = try std.math.add(u64, total.input, try std.fmt.parseInt(u64, value, 10));
        if (std.mem.cutPrefix(u8, field, "wbytes=")) |value|
            total.output = try std.math.add(u64, total.output, try std.fmt.parseInt(u64, value, 10));
    }
    return total;
}

pub fn block(slot: u16) !Meter {
    // SAFETY: slotPath initializes the returned sentinel-terminated slice.
    var path: cgroup.PathBuffer = undefined;
    var buf: [4096]u8 = undefined;
    return disk(try read(cgroup.slotPath(slot, "/io.stat", &path), &buf));
}

pub fn cache(slot: u16) !Meter {
    // SAFETY: slotPath initializes the returned sentinel-terminated slice.
    var path: cgroup.PathBuffer = undefined;
    var buf: [8192]u8 = undefined;
    const data = try read(cgroup.slotPath(slot, "/memory.stat", &path), &buf);
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const value = std.mem.cutPrefix(u8, line, "inactive_file ") orelse continue;
        return .{ .kind = .cache, .input = try std.fmt.parseInt(u64, value, 10) };
    }
    return error.Unavailable;
}

test "aggregate interfaces except loopback and disks except discard" {
    const net = try devices("header\ncolumns\n lo: 900\n svc0: 5 1 2 3 4 5 6 7 9\n svc1: 12 0 0 0 0 0 0 0 4\n");
    try std.testing.expectEqual(17, net.input);
    try std.testing.expectEqual(13, net.output);
    try std.testing.expectError(error.InvalidDevice, devices("a\nb\n svc0: 1\n"));
    const io = try disk("8:1 rbytes=1 wbytes=2 dbytes=900\n8:2 wbytes=3 rbytes=7\n");
    try std.testing.expectEqual(8, io.input);
    try std.testing.expectEqual(5, io.output);
    try std.testing.expectError(error.Overflow, disk("8:0 rbytes=18446744073709551615 rbytes=1"));
}
