// Fixed guest workload. The marker is an already-open direct I/O file so
// waiting for the host never refreshes a name in the directory under test.
const std = @import("std");
const linux = std.os.linux;
const cache = @import("../cache.zig");

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(121);
}

fn matches(path: [*:0]const u8, expected: ?[]const u8) !bool {
    const raw = linux.openat(linux.AT.FDCWD, path, .{ .NOFOLLOW = true, .NONBLOCK = true }, 0);
    if (linux.errno(raw) == .NOENT) return expected == null;
    if (linux.errno(raw) != .SUCCESS) return error.Open;
    const fd: i32 = @intCast(raw);
    defer close(fd);
    const text = expected orelse return false;
    var buf: [64]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (n > buf.len) return error.Read;
    return std.mem.eql(u8, buf[0..n], text);
}

fn listing(io: std.Io, extra: ?[]const u8) !bool {
    const dir = try std.Io.Dir.openDirAbsolute(io, "/src/pkg0", .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var it = dir.iterate();
    var seen: u16 = 0;
    for (0..14) |index| {
        const entry = try it.next(io) orelse return seen == @as(u16, if (extra == null) 0xfff else 0x1fff);
        var buf: [16]u8 = undefined;
        for (0..12) |i| {
            const name = try std.fmt.bufPrint(&buf, "mod{d}.zig", .{i});
            if (std.mem.eql(u8, entry.name, name)) {
                seen |= @as(u16, 1) << @intCast(i);
                break;
            }
        } else {
            if (!std.mem.eql(u8, entry.name, extra orelse return false)) return false;
            seen |= 0x1000;
        }
        if (@popCount(seen) != index + 1) return false;
    }
    return false;
}

// Host sets distinct whole-second timestamps even for same-size edits.
fn metadata(value: u32, size: usize) !bool {
    var stat: linux.Statx = undefined;
    if (linux.statx(linux.AT.FDCWD, "/src/pkg0/mod0.zig", linux.AT.SYMLINK_NOFOLLOW, .{
        .SIZE = true,
        .MTIME = true,
    }, &stat) != 0) return error.Stat;
    return stat.size == size and stat.mtime.sec == 1_700_000_000 + value;
}

fn inspect(io: std.Io, phase: usize, value: u32) !bool {
    const aux = phase == 3;
    const moved = phase == 4;
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "pub const value: u32 = {d};\n", .{value});
    if (phase <= 2) {
        if (!try matches("/src/pkg0/mod0.zig", text)) return false;
        if (!try metadata(value, text.len)) return false;
    }
    if (!try matches("/src/pkg0/aux.zig", if (aux) "extra" else null)) return false;
    if (!try matches("/src/pkg0/moved.zig", if (moved) "extra" else null)) return false;
    return listing(io, if (aux) "aux.zig" else if (moved) "moved.zig" else null);
}

fn waitMarker(fd: i32, step: u8) !void {
    for (0..32768) |_| {
        var buf: [1]u8 = undefined;
        if (linux.pread(fd, &buf, 1, 0) != 1) return error.MarkerRead;
        if (buf[0] == step) return;
        if (buf[0] != step - 1) return error.BadMarker;
    }
    return error.Timeout;
}

pub fn run(io: std.Io) !void {
    const raw = linux.openat(linux.AT.FDCWD, "/src/.step", .{ .NOFOLLOW = true, .NONBLOCK = true }, 0);
    if (linux.errno(raw) != .SUCCESS) return error.Open;
    const fd: i32 = @intCast(raw);
    defer close(fd);
    const out = std.Io.File.stdout();
    var value: u32 = 0;
    _ = try cache.run(io, .BLD);
    try cache.checkValue(value);
    for (1..21) |step| {
        const phase = (step - 1) % 5 + 1;
        if (!try inspect(io, phase - 1, value)) return error.Prime;
        try out.writeStreamingAll(io, "ready\n");
        try waitMarker(fd, @intCast(step));
        if (phase <= 2) value += 1;
        for (0..512) |attempt| {
            if (!try inspect(io, phase, value)) continue;
            var buf: [40]u8 = undefined;
            try out.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "seen {d}\n", .{attempt}));
            break;
        } else return error.Stale;
        _ = try cache.run(io, .BLD);
        try cache.checkValue(value);
    }
}
