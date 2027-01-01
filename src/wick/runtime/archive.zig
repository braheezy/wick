// Docker Engine v1.52 ImageLoad, ImageGet and ContainerArchive.
const std = @import("std");
const c = @import("c");
const u = @import("util.zig");
const Str = u.Str;
const A = u.A;
const client = @import("../client.zig");
const files = @import("../copy/files.zig");
const limit = @import("../copy/wire.zig").limit;

pub fn pathStat(head: Str, response: *client.Response) !void {
    const key = "X-Docker-Container-Path-Stat: ";
    const at = std.mem.indexOf(u8, head, key) orelse return error.MissingPathStat;
    const data = std.mem.sliceTo(head[at + key.len ..], '\r');
    var tmp: [4096]u8 = undefined;
    const dec = std.base64.standard.Decoder;
    const n = try dec.calcSizeForSlice(data);
    if (n > tmp.len) return error.InvalidPathStat;
    try dec.decode(tmp[0..n], data);
    const stat = try std.json.parseFromSlice(struct { mode: u32, linkTarget: Str = "" }, std.heap.page_allocator, tmp[0..n], .{ .ignore_unknown_fields = true });
    defer stat.deinit();
    response.archive_directory = stat.value.mode & (1 << 31) != 0;
    response.archive_link_len = 0;
    if (stat.value.mode & (1 << 27) != 0) {
        const link = stat.value.linkTarget;
        if (link.len == 0 or link.len > response.archive_link.len or
            std.mem.findScalar(u8, link, 0) != null) return error.InvalidPathStat;
        @memcpy(response.archive_link[0..link.len], link);
        response.archive_link_len = link.len;
    }
}
pub fn load(io: std.Io, path: Str, source: Str, options: struct { quiet: bool, show_result: bool }) !void {
    const stdin = u.eq(u8, source, "-");
    const file = if (stdin) std.Io.File.stdin() else try u.cwd.openFile(io, source, .{});
    defer if (!stdin) file.close(io);
    var buffer: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var r = client.Response{ .receive_timeout_s = 300 };
    const route = if (options.quiet or c.isatty(1) != 1)
        "/images/load?quiet=1"
    else
        "/images/load";
    const fd = try r.openWith(path, "POST", route, "", 200, .{ .tar = true, .archive = &reader.interface });
    defer _ = c.close(fd);
    try r.finish(fd);
    var lines = std.mem.tokenizeScalar(u8, r.data[0..r.len], '\n');
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    while (lines.next()) |line| {
        const message = try u.parse(arena.allocator(), line);
        if (u.get(message, "error") != null) return error.ImageLoadFailed;
        if (options.show_result) {
            if (u.get(message, "stream")) |value| try client.writeAll(1, try u.str(value));
        }
        _ = arena.reset(.retain_capacity);
    }
}
pub fn saveRoute(a: A, names: []const Str) !Str {
    if (names.len == 0 or names.len > 32) return error.InvalidArguments;
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("/images/get?");
    for (names, 0..) |name, i| {
        if (i != 0) try out.writer.writeByte('&');
        try out.writer.print("names={s}", .{try u.encode(a, name)});
    }
    return out.written();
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

const CopyOptions = struct { preserve_owner: bool, follow_link: bool };

pub fn copy(
    a: A,
    io: std.Io,
    path: Str,
    args: []const Str,
    r: *client.Response,
    options: CopyOptions,
) !void {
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
        var rebase: ?files.Rebase = null;
        if (options.follow_link) {
            if (try followedSource(a, path, base, target, r)) |resolved| {
                route = try u.fmt(a, "{s}{s}", .{ base, try u.encode(a, resolved) });
                rebase = .{
                    .source = std.fs.path.basename(resolved),
                    .target = std.fs.path.basename(target),
                };
            }
        }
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
            if (count == 0) return extract(a, io, local, buf[0..n], options.preserve_owner, rebase);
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
            if (r.archive_link_len != 0) return error.UnsupportedType;
            break :exists r.archive_directory;
        };
        const leaf = std.fs.path.basename(if (dir) local else target);
        try @import("../guest/rootfs.zig").safe(leaf);
        if (!dir) route = try u.fmt(a, "{s}{s}", .{ base, try u.encode(a, std.fs.path.dirname(target) orelse ".") });
        var writer = std.Io.Writer.fixed(try a.alloc(u8, limit));
        var archive = files.Archive{ .writer = .{ .underlying_writer = &writer } };
        const source = if (options.follow_link)
            try u.cwd.realPathFileAlloc(io, local, a)
        else
            local;
        try archive.add(io, u.cwd, source, leaf, 0);
        try archive.writer.finishPedantically();
        break :blk writer.buffered();
    };
    if (options.preserve_owner) route = try u.fmt(a, "{s}&copyUIDGID=1", .{route});
    const fd = try r.openWith(path, "PUT", route, data, 200, .{ .tar = true });
    defer _ = c.close(fd);
    try r.finish(fd);
}
// Docker CLI v29.10.2 cli/command/container/cp.go uses ContainerArchiveInfo,
// then fetches the target archive. For stdout the original tar is streamed.
fn followedSource(a: A, socket: Str, base: Str, source: Str, r: *client.Response) !?Str {
    var target = source;
    for (0..40) |_| {
        const route = try u.fmt(a, "{s}{s}", .{ base, try u.encode(a, target) });
        _ = try r.request(socket, "HEAD", route, 200);
        if (r.archive_link_len == 0) return if (u.eq(u8, target, source)) null else target;
        const link = r.archive_link[0..r.archive_link_len];
        target = if (std.fs.path.isAbsolutePosix(link))
            try a.dupe(u8, link)
        else
            try std.fs.path.resolveAllocPosix(a, &.{
                std.fs.path.dirname(target) orelse "/", link,
            });
    }
    return error.TooManyLinks;
}

fn extract(
    a: A,
    io: std.Io,
    local: Str,
    bytes: Str,
    preserve_owner: bool,
    rebase: ?files.Rebase,
) !void {
    const existing = u.cwd.openDir(io, local, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => return err,
    };
    const tmp = if (existing == null) try u.dir(a, std.fs.path.dirname(local) orelse ".") else null;
    defer if (tmp) |t| u.removeTemp(io, t);
    const dest = existing orelse try u.cwd.openDir(io, tmp.?, .{ .iterate = true });
    defer dest.close(io);
    try files.extractRebased(io, dest, bytes, false, preserve_owner, rebase);
    try files.extractRebased(io, dest, bytes, true, preserve_owner, rebase);
    if (tmp != null) {
        var it = dest.iterate();
        const entry = try it.next(io) orelse return error.EmptyArchive;
        const leaf = try a.dupe(u8, entry.name);
        if (try it.next(io) != null) return error.MultipleEntries;
        try dest.rename(leaf, u.cwd, local, io);
    }
}
