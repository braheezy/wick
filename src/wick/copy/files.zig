// Docker Engine v1.52 archive path stat and POSIX ustar. All calls run
// after chroot in a disposable helper. Never follow archive path links.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const root = @import("../guest/rootfs.zig");
const wire = @import("wire.zig");

pub fn perform(io: Io, bytes: []u8, n: usize) !usize {
    if (n < 3) return error.BadRequest;
    const verb = bytes[0];
    const end = std.mem.findScalar(u8, bytes[1..n], 0) orelse return error.BadRequest;
    if (end > wire.path_max) return error.BadPath;
    var buf: [wire.path_max]u8 = undefined;
    @memcpy(buf[0..end], bytes[1..][0..end]);
    var path = std.mem.trim(u8, buf[0..end], "/");
    if (std.mem.cutSuffix(u8, path, "/.")) |dir| path = dir;
    if (path.len == 0) path = ".";
    if (!std.mem.eql(u8, path, ".")) try root.safe(path);
    const parent = try root.walkParent(io, .cwd(), path, false);
    defer parent.close(io);
    const leaf = if (std.mem.indexOfScalar(u8, path, '/') != null) std.fs.path.basename(path) else path;
    if (verb == 'D') {
        // Watch only unlinks known files. Never remove a directory or follow a link.
        if (std.mem.eql(u8, path, ".") or n != end + 2) return error.BadPath;
        if ((try parent.statFile(io, leaf, .{ .follow_symlinks = false })).kind != .file) {
            return error.UnsupportedType;
        }
        try parent.deleteFile(io, leaf);
        bytes[0] = '+';
        return 1;
    }
    if (verb == 'P') {
        const dir = try parent.openDir(io, leaf, .{ .follow_symlinks = false });
        defer dir.close(io);
        const input = bytes[end + 2 .. n];
        try extract(io, dir, input, false);
        try extract(io, dir, input, true);
        bytes[0] = '+';
        return 1;
    }
    const stat = try parent.statFile(io, leaf, .{ .follow_symlinks = false });
    var out = Io.Writer.fixed(bytes);
    try out.writeByte('+');
    const mode: u32 = switch (stat.kind) {
        .directory => 1 << 31,
        .file => 0,
        else => return error.UnsupportedType,
    };
    var timestamp: [31]u8 = undefined;
    const stamp = @import("../engine/timestamp.zig").stamp(@intCast(std.math.clamp(stat.mtime.nanoseconds, 0, std.math.maxInt(u64))), &timestamp);
    try std.json.Stringify.value(.{ .name = leaf, .size = stat.size, .mode = mode | (stat.permissions.toMode() & 0o777), .mtime = stamp[0 .. stamp.len - 1], .linkTarget = "" }, .{}, &out);
    try out.writeByte('\n');
    if (verb == 'G') {
        var archive = Archive{ .writer = .{ .underlying_writer = &out } };
        try archive.add(io, parent, leaf, leaf, 0);
        try archive.writer.finishPedantically();
    }
    return out.buffered().len;
}

pub const Archive = struct {
    writer: std.tar.Writer,
    count: usize = 0,
    pub fn add(self: *Archive, io: Io, parent: Io.Dir, name: Str, path: Str, depth: usize) anyerror!void {
        if (depth >= 32 or self.count >= wire.entries_max) return error.TooManyEntries;
        self.count += 1;
        const stat = try parent.statFile(io, name, .{ .follow_symlinks = false });
        const opts = std.tar.Writer.Options{ .mode = stat.permissions.toMode() & 0o777, .mtime = @intCast(@max(0, stat.mtime.toSeconds())) };
        switch (stat.kind) {
            .file => {
                const file = try parent.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
                defer file.close(io);
                if ((try file.stat(io)).kind != .file) return error.UnsupportedType;
                var buffer: [8192]u8 = undefined;
                var reader = file.reader(io, &buffer);
                try self.writer.writeFileStream(path, stat.size, &reader.interface, opts);
            },
            .directory => {
                const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
                defer dir.close(io);
                try self.writer.writeDir(path, opts);
                var it = dir.iterate();
                while (try it.next(io)) |entry| {
                    var sub: [wire.path_max]u8 = undefined;
                    const next = try std.fmt.bufPrint(&sub, "{s}/{s}", .{ path, entry.name });
                    try self.add(io, dir, entry.name, next, depth + 1);
                }
            },
            else => return error.UnsupportedType,
        }
    }
};

pub fn extract(io: Io, dest: Io.Dir, input: Str, write: bool) !void {
    if (input.len < 1024 or input.len % 512 != 0) return error.InvalidTar;
    var reader = Io.Reader.fixed(input);
    var names: [1024]u8 = undefined;
    var links: [1024]u8 = undefined;
    var it = std.tar.Iterator.init(&reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    for (0..wire.entries_max + 1) |index| {
        const item = try it.next() orelse return;
        if (index == wire.entries_max) return error.TooManyEntries;
        var path = std.mem.trimEnd(u8, item.name, "/");
        if (std.mem.cutPrefix(u8, path, "./")) |p| path = p;
        if (item.kind == .directory and std.mem.eql(u8, path, ".")) continue;
        try root.safe(path);
        if (item.kind != .file and item.kind != .directory) return error.UnsupportedType;
        if (item.size > reader.bufferedLen()) return error.ShortArchive;
        if (!write) continue;
        const dir = try root.walkParent(io, dest, path, true);
        defer dir.close(io);
        const leaf = std.fs.path.basename(path);
        const perms = Io.File.Permissions.fromMode(@intCast(item.mode & 0o777));
        if (item.kind == .directory) {
            dir.createDir(io, leaf, perms) catch |err| if (err != error.PathAlreadyExists) return err;
            const sub = try dir.openDir(io, leaf, .{ .follow_symlinks = false });
            sub.close(io);
            continue;
        }
        var file = try dir.createFileAtomic(io, leaf, .{ .permissions = perms, .replace = true });
        defer file.deinit(io);
        var writer = file.file.writer(io, &.{});
        try it.streamRemaining(item, &writer.interface);
        try writer.interface.flush();
        try file.replace(io);
    }
    return error.TooManyEntries;
}
