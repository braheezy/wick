// Engine API v1.52 ContainerTop. Linux 6.12.121 Documentation/filesystems/proc.rst
// and Documentation/admin-guide/cgroup-v2.rst (cgroup.procs). Called in a
// disposable helper in the supervisor PID namespace, before any setns.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Str = []const u8;
const cgroup = @import("cgroup.zig");

fn member(data: Str, group: Str) bool {
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const path = std.mem.cutPrefix(u8, line, "0::") orelse continue;
        return std.mem.eql(u8, path, group);
    }
    return false;
}

fn effectiveUid(status: Str) !Str {
    var lines = std.mem.tokenizeScalar(u8, status, '\n');
    while (lines.next()) |line| {
        const ids = std.mem.cutPrefix(u8, line, "Uid:") orelse continue;
        var fields = std.mem.tokenizeAny(u8, ids, " \t");
        _ = fields.next() orelse return error.InvalidStatus;
        return fields.next() orelse error.InvalidStatus;
    }
    return error.InvalidStatus;
}

fn command(buf: []u8) Str {
    for (buf) |*ch| {
        if (ch.* < 32 or ch.* == 127) ch.* = ' ';
    }
    if (!std.unicode.utf8ValidateSlice(buf)) {
        for (buf) |*ch| {
            if (ch.* >= 128) ch.* = '?';
        }
    }
    return std.mem.trimEnd(u8, buf, " ");
}

const Stat = struct { state: Str, parent: Str, seconds: u64 };

fn statFields(stat: Str) !Stat {
    // comm can contain whitespace and closing parentheses. Fields 14 and
    // 15 are user and system time in arm64 USER_HZ (100 ticks per second).
    const end = std.mem.findScalarLast(u8, stat, ')') orelse return error.InvalidStat;
    var fields = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    const state = fields.next() orelse return error.InvalidStat;
    const parent = fields.next() orelse return error.InvalidStat;
    for (5..14) |_| _ = fields.next() orelse return error.InvalidStat;
    const user = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
    const system = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
    return .{ .state = state, .parent = parent, .seconds = (user +| system) / 100 };
}

fn row(io: Io, proc: Io.Dir, group: Str, pid: Str, out: *Io.Writer, first: bool) !bool {
    // Pin the proc directory and check membership before reading arguments.
    // An exited process or reused PID cannot redirect reads into a sibling.
    const dir = try proc.openDir(io, pid, .{ .follow_symlinks = false });
    defer dir.close(io);
    var membership: [1024]u8 = undefined;
    if (!member(try dir.readFile(io, "cgroup", &membership), group)) return false;
    var status: [4096]u8 = undefined;
    const uid = try effectiveUid(try dir.readFile(io, "status", &status));
    var stat: [2048]u8 = undefined;
    const fields = try statFields(try dir.readFile(io, "stat", &stat));
    var args: [512]u8 = undefined;
    const cmd = command(try dir.readFile(io, "cmdline", &args));
    const name = if (cmd.len != 0) cmd else command(try dir.readFile(io, "comm", &args));
    var buf: [32]u8 = undefined;
    const seconds = fields.seconds;
    const time = try std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 });
    if (!first) try out.writeByte(',');
    try std.json.Stringify.value([_]Str{ uid, pid, fields.parent, fields.state, time, name }, .{}, out);
    return true;
}

pub fn collect(slot: u16, bytes: []u8) !usize {
    const io = Io.Threaded.global_single_threaded.io();
    if (linux.unshare(linux.CLONE.NEWNS) != 0) return error.PrivateMounts;
    const flags = linux.MS.RDONLY | linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
    if (linux.mount("proc", "/mnt", "proc", flags, 0) != 0) return error.ProcessMount;
    const proc = try Io.Dir.openDirAbsolute(io, "/mnt", .{});
    defer proc.close(io);
    // SAFETY: slotPath and relativePath initialize the returned slices.
    var path: cgroup.PathBuffer = undefined;
    var buffer: [8192]u8 = undefined;
    const data = try Io.Dir.cwd().readFile(io, cgroup.slotPath(slot, "/cgroup.procs", &path), &buffer);
    if (data.len == buffer.len) return error.TooManyProcesses;
    const group = cgroup.relativePath(slot, &path);
    var pids = std.mem.tokenizeScalar(u8, data, '\n');
    var out = Io.Writer.fixed(bytes);
    try out.writeAll("+{\"Titles\":[\"UID\",\"PID\",\"PPID\",\"STAT\",\"TIME\",\"CMD\"],\"Processes\":[");
    var first = true;
    for (0..256) |_| {
        const pid = pids.next() orelse break;
        _ = try std.fmt.parseUnsigned(u32, pid, 10);
        const included = row(io, proc, group, pid, &out, first) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (included) first = false;
    }
    if (pids.next() != null) return error.TooManyProcesses;
    try out.writeAll("]}");
    return out.buffered().len;
}

test "top reads only exact cgroup members and parses process names with parentheses" {
    const t = std.testing;
    try t.expect(member("0::/ci/work-2\n", "/ci/work-2"));
    try t.expect(!member("0::/work-20\n", "/work-2"));
    try t.expectEqualStrings("1000", try effectiveUid("Pid:\t21\nUid:\t0\t1000\t0\t0\n"));
    const fields = try statFields("21 (a)b c) S 5 0 0 0 0 0 0 0 0 0 150 65 0");
    try t.expectEqualStrings("5", fields.parent);
    try t.expectEqual(2, fields.seconds);
    var args = "sleep\x0042\x1b\x00".*;
    try t.expectEqualStrings("sleep 42", command(&args));
}

test "process row skips a reused PID and encodes arguments as one column" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "21", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "21/cgroup", .data = "0::/work-2\n" });
    var buffer: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buffer);
    try t.expect(!try row(t.io, tmp.dir, "/work", "21", &out, true));
    try t.expectEqual(0, out.buffered().len);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "21/status", .data = "Uid:\t0\t1000\t0\t0\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "21/stat", .data = "21 (a)b c) S 5 0 0 0 0 0 0 0 0 0 150 65 0" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "21/cmdline", .data = "sleep\x0042\x00" });
    try t.expect(try row(t.io, tmp.dir, "/work-2", "21", &out, true));
    try t.expectEqualStrings("[\"1000\",\"21\",\"5\",\"S\",\"00:00:02\",\"sleep 42\"]", out.buffered());
}
