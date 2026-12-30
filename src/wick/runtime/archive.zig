// Docker Engine v1.52 ImageLoad, ImageGet and ContainerArchive.
const std = @import("std");
const c = @import("c");
const u = @import("util.zig");
const Str = u.Str;
const A = u.A;
const client = @import("../client.zig");
const files = @import("../copy/files.zig");
const limit = @import("../copy/wire.zig").limit;

pub fn directory(head: Str) !bool {
    const key = "X-Docker-Container-Path-Stat: ";
    const at = std.mem.indexOf(u8, head, key) orelse return error.MissingPathStat;
    const data = std.mem.sliceTo(head[at + key.len ..], '\r');
    var tmp: [4096]u8 = undefined;
    const dec = std.base64.standard.Decoder;
    const n = try dec.calcSizeForSlice(data);
    if (n > tmp.len) return error.InvalidPathStat;
    try dec.decode(tmp[0..n], data);
    const stat = try std.json.parseFromSlice(struct { mode: u32 }, std.heap.page_allocator, tmp[0..n], .{ .ignore_unknown_fields = true });
    defer stat.deinit();
    return stat.value.mode & (1 << 31) != 0;
}
pub fn load(io: std.Io, path: Str, source: Str) !void {
    const stdin = u.eq(u8, source, "-");
    const file = if (stdin) std.Io.File.stdin() else try u.cwd.openFile(io, source, .{});
    defer if (!stdin) file.close(io);
    var buffer: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var r = client.Response{ .receive_timeout_s = 300 };
    const fd = try r.openWith(path, "POST", "/images/load?quiet=1", "", 200, .{ .tar = true, .archive = &reader.interface });
    defer _ = c.close(fd);
    try r.finish(fd);
    if (std.mem.indexOf(u8, r.data[0..r.len], "\"error\"") != null) return error.ImageLoadFailed;
}
pub fn stream(io: std.Io, path: Str, route: Str, output: Str, r: *client.Response) !void {
    r.receive_timeout_s = 300;
    const fd = try r.open(path, "GET", route, "", 200);
    defer _ = c.close(fd);
    const stdout = u.eq(u8, output, "-");
    const file = if (stdout) std.Io.File.stdout() else try u.cwd.createFile(io, output, .{ .exclusive = true });
    defer if (!stdout) file.close(io);
    try file.writeStreamingAll(io, r.data[0..r.len]);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n == 0) return;
        if (n < 0) return error.ReadFailed;
        try file.writeStreamingAll(io, buf[0..@intCast(n)]);
    }
}

pub fn copy(a: A, io: std.Io, path: Str, args: []const Str, r: *client.Response, preserve_owner: bool) !void {
    if (args.len != 2) return error.ExpectedCopyPaths;
    const receive = std.mem.findScalar(u8, args[0], ':') != null;
    if (receive == (std.mem.findScalar(u8, args[1], ':') != null)) return error.ExpectedContainerPath;
    const remote = args[@intFromBool(!receive)];
    const local = args[@intFromBool(receive)];
    const name = std.mem.sliceTo(remote, ':');
    try @import("docker.zig").validateName(name);
    const target = remote[name.len + 1 ..];
    const base = try u.fmt(a, "/containers/{s}/archive?path=", .{name});
    var route = try u.fmt(a, "{s}{s}", .{ base, try u.encode(a, target) });
    if (receive) {
        if (u.eq(u8, local, "-")) return stream(io, path, route, local, r);
        const fd = try r.open(path, "GET", route, "", 200);
        defer _ = c.close(fd);
        const buf = try a.alloc(u8, limit + 1);
        if (r.len > limit) return error.ArchiveTooLarge;
        @memcpy(buf[0..r.len], r.data[0..r.len]);
        var n = r.len;
        while (n <= limit) {
            const count = c.read(fd, buf[n..].ptr, buf.len - n);
            if (count < 0) return error.ReadFailed;
            if (count == 0) return extract(a, io, local, buf[0..n], preserve_owner);
            n += @intCast(count);
        }
        return error.ArchiveTooLarge;
    }
    const data = if (u.eq(u8, local, "-")) try u.read(a, io, local, limit) else blk: {
        const dir = exists: {
            _ = r.request(path, "HEAD", route, 200) catch |err| {
                if (r.status == 404) break :exists false;
                return err;
            };
            break :exists r.archive_directory;
        };
        const leaf = std.fs.path.basename(if (dir) local else target);
        try @import("../guest/rootfs.zig").safe(leaf);
        if (!dir) route = try u.fmt(a, "{s}{s}", .{ base, try u.encode(a, std.fs.path.dirname(target) orelse ".") });
        var writer = std.Io.Writer.fixed(try a.alloc(u8, limit));
        var archive = files.Archive{ .writer = .{ .underlying_writer = &writer } };
        try archive.add(io, u.cwd, local, leaf, 0);
        try archive.writer.finishPedantically();
        break :blk writer.buffered();
    };
    if (preserve_owner) route = try u.fmt(a, "{s}&copyUIDGID=1", .{route});
    const fd = try r.openWith(path, "PUT", route, data, 200, .{ .tar = true });
    defer _ = c.close(fd);
    try r.finish(fd);
}
fn extract(a: A, io: std.Io, local: Str, bytes: Str, preserve_owner: bool) !void {
    const existing = u.cwd.openDir(io, local, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => return err,
    };
    const tmp = if (existing == null) try u.dir(a, std.fs.path.dirname(local) orelse ".") else null;
    defer if (tmp) |t| u.removeTemp(io, t);
    const dest = existing orelse try u.cwd.openDir(io, tmp.?, .{ .iterate = true });
    defer dest.close(io);
    try files.extract(io, dest, bytes, false, preserve_owner);
    try files.extract(io, dest, bytes, true, preserve_owner);
    if (tmp != null) {
        var it = dest.iterate();
        const entry = try it.next(io) orelse return error.EmptyArchive;
        const leaf = try a.dupe(u8, entry.name);
        if (try it.next(io) != null) return error.MultipleEntries;
        try dest.rename(leaf, u.cwd, local, io);
    }
}
