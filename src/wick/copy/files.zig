// Docker Engine v1.52 archive path stat and POSIX ustar. All calls run
// after chroot in a disposable helper. Extraction never follows archive links.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const root = @import("../guest/rootfs.zig");
const wire = @import("wire.zig");
const ownership = @import("ownership.zig");

pub fn perform(io: Io, bytes: []u8, n: usize) !usize {
    if (n < 3) return error.BadRequest;
    const verb = bytes[0];
    if (verb == 'E') {
        if (!std.mem.eql(u8, bytes[0..n], "E/\x00")) return error.BadRequest;
        bytes[0] = '+';
        return 1 + try exportRoot(io, .cwd(), bytes[1..]);
    }
    const end = std.mem.findScalar(u8, bytes[1..n], 0) orelse return error.BadRequest;
    if (end > wire.path_max) return error.BadPath;
    var buf: [wire.path_max]u8 = undefined;
    @memcpy(buf[0..end], bytes[1..][0..end]);
    var path = std.mem.trim(u8, buf[0..end], "/");
    if (std.mem.cutSuffix(u8, path, "/.")) |dir| path = dir;
    if (path.len == 0) path = ".";
    if (!std.mem.eql(u8, path, ".")) try root.safe(path);
    var read_path: [wire.path_max]u8 = undefined;
    if (verb == 'H' or verb == 'G') {
        path = try resolveReadPath(io, .cwd(), path, &read_path, false);
    }
    const parent = try root.walkParent(io, .cwd(), path, false);
    defer parent.close(io);
    const leaf = if (std.mem.indexOfScalar(u8, path, '/') != null) std.fs.path.basename(path) else path;
    if (verb == 'D' or verb == 'R') {
        // Never recurse into guest-created contents or follow links.
        if (std.mem.eql(u8, path, ".") or n != end + 2) return error.BadPath;
        const kind = (try parent.statFile(io, leaf, .{ .follow_symlinks = false })).kind;
        if (verb == 'R') {
            if (kind != .directory) return error.UnsupportedType;
            parent.deleteDir(io, leaf) catch |err| if (err != error.DirNotEmpty) return err;
        } else {
            if (kind != .file) return error.UnsupportedType;
            try parent.deleteFile(io, leaf);
        }
        bytes[0] = '+';
        return 1;
    }
    if (verb == 'P' or verb == 'A' or verb == 'W') {
        const dir = try parent.openDir(io, leaf, .{ .follow_symlinks = false });
        defer dir.close(io);
        const input = bytes[end + 2 .. n];
        try unpack(io, dir, input, false, verb == 'A', null, verb == 'W');
        try unpack(io, dir, input, true, verb == 'A', null, verb == 'W');
        bytes[0] = '+';
        return 1;
    }
    const stat = try parent.statFile(io, leaf, .{ .follow_symlinks = false });
    var out = Io.Writer.fixed(bytes);
    try out.writeByte('+');
    var link_path: [wire.path_max]u8 = undefined;
    const link_target = if (stat.kind == .sym_link and verb == 'H')
        resolveReadPath(io, .cwd(), path, &link_path, true) catch
            return error.UnsupportedLinkTarget
    else
        "";
    const mode: u32 = switch (stat.kind) {
        .directory => 1 << 31,
        .file => 0,
        .sym_link => if (verb == 'H') 1 << 27 else return error.UnsupportedType,
        else => return error.UnsupportedType,
    };
    var timestamp: [31]u8 = undefined;
    const stamp = @import("../engine/timestamp.zig").stamp(@intCast(std.math.clamp(stat.mtime.nanoseconds, 0, std.math.maxInt(u64))), &timestamp);
    var absolute: [wire.path_max + 1]u8 = undefined;
    const link = if (link_target.len != 0)
        try std.fmt.bufPrint(&absolute, "/{s}", .{link_target})
    else
        "";
    try std.json.Stringify.value(.{
        .name = leaf,
        .size = stat.size,
        .mode = mode | (stat.permissions.toMode() & 0o777),
        .mtime = stamp[0 .. stamp.len - 1],
        .linkTarget = link,
    }, .{}, &out);
    try out.writeByte('\n');
    if (verb == 'G') {
        var archive = Archive{ .writer = .{ .underlying_writer = &out } };
        try archive.add(io, parent, leaf, leaf, 0);
        try archive.writer.finishPedantically();
    }
    return out.buffered().len;
}

// Resolve read-side symlinks as text beneath the container root. Every
// filesystem lookup uses no-follow directory traversal, including after a
// concurrent rename. Absolute link targets restart at the container root.
fn resolveReadPath(
    io: Io,
    dir: Io.Dir,
    path: Str,
    output: []u8,
    follow_leaf: bool,
) !Str {
    var pending: [wire.path_max]u8 = undefined;
    std.debug.assert(path.len <= wire.path_max);
    std.debug.assert(output.len >= wire.path_max);
    @memcpy(pending[0..path.len], path);
    var rest = pending[0..path.len];
    var used: usize = 0;
    var links: usize = 0;
    for (0..wire.path_max * 40) |_| {
        const component = std.mem.sliceTo(rest, '/');
        rest = if (component.len == rest.len) rest[rest.len..] else rest[component.len + 1 ..];
        if (component.len == 0 or std.mem.eql(u8, component, ".")) {
            if (rest.len == 0) break;
            continue;
        }
        if (std.mem.eql(u8, component, "..")) {
            used = if (std.mem.lastIndexOfScalar(u8, output[0..used], '/')) |index| index else 0;
            if (rest.len == 0) break;
            continue;
        }
        try root.safe(component);
        const previous = used;
        const separator: Str = if (used == 0) "" else "/";
        const candidate = try std.fmt.bufPrint(output[used..], "{s}{s}", .{ separator, component });
        used += candidate.len;
        try root.safe(output[0..used]);
        const parent = try root.walkParent(io, dir, output[0..used], false);
        defer parent.close(io);
        const stat = try parent.statFile(io, component, .{ .follow_symlinks = false });
        if (stat.kind == .sym_link and (follow_leaf or rest.len != 0)) {
            if (links == 40) return error.TooManyLinks;
            links += 1;
            var target: [wire.path_max]u8 = undefined;
            const size = try parent.readLink(io, component, &target);
            if (size == 0 or size == target.len) return error.BadPath;
            used = if (target[0] == '/') 0 else previous;
            const suffix = if (rest.len == 0) "" else "/";
            var next: [wire.path_max]u8 = undefined;
            const remaining = try std.fmt.bufPrint(&next, "{s}{s}{s}", .{ target[0..size], suffix, rest });
            @memcpy(pending[0..remaining.len], remaining);
            rest = pending[0..remaining.len];
            continue;
        }
        if (rest.len == 0) break;
        if (stat.kind != .directory) return error.NotDir;
    } else return error.BadPath;
    if (used == 0) return ".";
    return output[0..used];
}

fn exportRoot(io: Io, root_dir: Io.Dir, bytes: []u8) !usize {
    var out = Io.Writer.fixed(bytes);
    var archive = Archive{ .writer = .{ .underlying_writer = &out }, .exporting = true };
    const dir = try root_dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| try archive.add(io, dir, entry.name, entry.name, 0);
    try archive.writer.finishPedantically();
    return out.buffered().len;
}

pub const Archive = struct {
    exporting: bool = false,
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
                const ids = try ownership.read(file.handle);
                try self.writer.writeFileStream(path, stat.size, &reader.interface, opts);
                try ownership.stamp(self.writer.underlying_writer, stat.size, ids);
            },
            .directory => {
                const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
                defer dir.close(io);
                const ids = try ownership.read(dir.handle);
                try self.writer.writeDir(path, opts);
                try ownership.stamp(self.writer.underlying_writer, 0, ids);
                var it = dir.iterate();
                while (try it.next(io)) |entry| {
                    var sub: [wire.path_max]u8 = undefined;
                    const next = try std.fmt.bufPrint(&sub, "{s}/{s}", .{ path, entry.name });
                    try self.add(io, dir, entry.name, next, depth + 1);
                }
            },
            .sym_link => {
                if (!self.exporting) return error.UnsupportedType;
                var link: [wire.path_max + 1]u8 = undefined;
                const len = try parent.readLink(io, name, &link);
                if (len > wire.path_max) return error.UnsupportedLinkTarget;
                try self.writer.writeLink(path, link[0..len], opts);
            },
            else => return error.UnsupportedType,
        }
    }
};

pub const Rebase = struct { source: Str, target: Str };

pub fn extract(io: Io, dest: Io.Dir, input: Str, write: bool, preserve_owner: bool) !void {
    return extractRebased(io, dest, input, write, preserve_owner, null);
}

pub fn extractRebased(
    io: Io,
    dest: Io.Dir,
    input: Str,
    write: bool,
    preserve_owner: bool,
    rebase: ?Rebase,
) !void {
    return unpack(io, dest, input, write, preserve_owner, rebase, false);
}

// POSIX.1-2017 pax ustar header, mtime at byte 136. Watch sends
// whole seconds in the fixed octal field, including epoch zero.
fn watchTime(header: *const [512]u8) !Io.File.SetTimestamp {
    comptime std.debug.assert(@offsetOf(std.tar.Writer.Header, "mtime") == 136);
    const digits = std.mem.trim(u8, header[136..148], " \x00");
    if (digits.len == 0 or digits.len > 11) return error.InvalidTar;
    var seconds: i96 = 0;
    for (digits) |digit| {
        if (digit < '0' or digit > '7') return error.InvalidTar;
        seconds = seconds * 8 + (digit - '0');
    }
    return .{ .new = .{ .nanoseconds = seconds * std.time.ns_per_s } };
}

fn unpack(
    io: Io,
    dest: Io.Dir,
    input: Str,
    write: bool,
    preserve_owner: bool,
    rebase: ?Rebase,
    watch: bool,
) !void {
    if (input.len < 1024 or input.len % 512 != 0) return error.InvalidTar;
    var reader = Io.Reader.fixed(input);
    var names: [1024]u8 = undefined;
    var links: [1024]u8 = undefined;
    var it = std.tar.Iterator.init(&reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    var entry_offset: usize = 0;
    for (0..wire.entries_max + 1) |index| {
        const item = try it.next() orelse return;
        if (index == wire.entries_max) return error.TooManyEntries;
        var path = std.mem.trimEnd(u8, item.name, "/");
        if (std.mem.cutPrefix(u8, path, "./")) |p| path = p;
        if (item.kind != .file and item.kind != .directory) return error.UnsupportedType;
        if (item.size > reader.bufferedLen()) return error.ShortArchive;
        const payload_offset = input.len - reader.bufferedLen();
        const padded = std.mem.alignForward(usize, @intCast(item.size), 512);
        if (padded > reader.bufferedLen()) return error.ShortArchive;
        if (payload_offset < 512 or entry_offset > payload_offset - 512)
            return error.InvalidTar;
        const ids = if (preserve_owner) try ownership.entryOwner(
            input[entry_offset .. payload_offset - 512],
            &it.header_buffer,
        ) else null;
        const mtime = if (watch) try watchTime(&it.header_buffer) else .unchanged;
        entry_offset = payload_offset + padded;
        if (item.kind == .directory and std.mem.eql(u8, path, ".")) continue;
        try root.safe(path);
        var rebased: [wire.path_max]u8 = undefined;
        if (rebase) |mapping| {
            try root.safe(mapping.target);
            const first = std.mem.sliceTo(path, '/');
            if (!std.mem.eql(u8, first, mapping.source)) return error.InvalidTar;
            path = try std.fmt.bufPrint(&rebased, "{s}{s}", .{ mapping.target, path[first.len..] });
            try root.safe(path);
        }
        if (!write) continue;
        const dir = try root.walkParent(io, dest, path, true);
        defer dir.close(io);
        const leaf = std.fs.path.basename(path);
        const perms = Io.File.Permissions.fromMode(@intCast(item.mode & 0o777));
        if (item.kind == .directory) {
            dir.createDir(io, leaf, perms) catch |err| if (err != error.PathAlreadyExists) return err;
            // Linux O_PATH descriptors cannot be used with fchmod.
            const sub = try dir.openDir(io, leaf, .{ .follow_symlinks = false, .iterate = watch });
            defer sub.close(io);
            if (watch) {
                try sub.setTimestamps(io, ".", .{ .modify_timestamp = mtime });
                try sub.setPermissions(io, perms);
            }
            if (ids) |owner| try ownership.apply(sub.handle, owner);
            continue;
        }
        var file = try dir.createFileAtomic(io, leaf, .{ .permissions = perms, .replace = true });
        defer file.deinit(io);
        var writer = file.file.writer(io, &.{});
        try it.streamRemaining(item, &writer.interface);
        try writer.interface.flush();
        if (watch) {
            try file.file.setTimestamps(io, .{ .modify_timestamp = mtime });
            try file.file.setPermissions(io, perms);
        }
        if (ids) |owner| try ownership.apply(file.file.handle, owner);
        try file.replace(io);
    }
    return error.TooManyEntries;
}

// An invalid owner in a later entry must fail preflight before any writes.
test "archive ownership preflight checks every entry" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [4096]u8 = @splat(0);
    var writer = Io.Writer.fixed(&bytes);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer };
    try tar.writeFileBytes("valid", "data", .{});
    try tar.writeFileBytes("invalid", "", .{});
    const header: *std.tar.Writer.Header = @ptrCast(bytes[1024..][0..512]);
    @memset(&header.uid, '9');
    @memset(&header.checksum, ' ');
    try header.updateChecksum();
    try tar.finishPedantically();
    try testing.expectError(error.InvalidCopyOwner, extract(testing.io, tmp.dir, writer.buffered(), false, true));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "valid", .{}));
    try extract(testing.io, tmp.dir, writer.buffered(), false, false);
}

// A relative or absolute link is interpreted within the supplied directory,
// even when its target attempts to walk above that directory.
test "archive read links resolve within the root and reject cycles" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "data", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "data/file", .data = "contents" });
    try tmp.dir.symLink(io, "data", "parent", .{ .is_directory = true });
    try tmp.dir.symLink(io, "/parent/file", "absolute", .{});
    try tmp.dir.symLink(io, "../../absolute", "data/relative", .{});
    try tmp.dir.symLink(io, "cycle", "cycle", .{});
    try tmp.dir.symLink(io, "missing", "dangling", .{});
    var buffer: [wire.path_max]u8 = undefined;
    try testing.expectEqualStrings(
        "data/file",
        try resolveReadPath(io, tmp.dir, "parent/file", &buffer, false),
    );
    try testing.expectEqualStrings(
        "data/file",
        try resolveReadPath(io, tmp.dir, "data/relative", &buffer, true),
    );
    try testing.expectEqualStrings(
        "absolute",
        try resolveReadPath(io, tmp.dir, "absolute", &buffer, false),
    );
    try testing.expectError(error.TooManyLinks, resolveReadPath(io, tmp.dir, "cycle", &buffer, true));
    try testing.expectError(error.FileNotFound, resolveReadPath(io, tmp.dir, "dangling", &buffer, true));
}

test "container export archives root children and preserves dangling links" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "etc", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/test", .data = "hello" });
    try tmp.dir.symLink(t.io, "/missing", "link", .{});
    var bytes: [8192]u8 = undefined;
    const size = try exportRoot(t.io, tmp.dir, &bytes);
    try t.expect(size % 512 == 0);
    var input = Io.Reader.fixed(bytes[0..size]);
    var names: [128]u8 = undefined;
    var links: [128]u8 = undefined;
    var it = std.tar.Iterator.init(&input, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    var seen: u8 = 0;
    while (try it.next()) |item| {
        switch (item.kind) {
            .file => {
                try t.expectEqualStrings("etc/test", item.name);
                try t.expectEqual(5, item.size);
                seen |= 1;
            },
            .directory => seen |= 2,
            .sym_link => {
                try t.expectEqualStrings("link", item.name);
                try t.expectEqualStrings("/missing", item.link_name);
                seen |= 4;
            },
        }
    }
    try t.expectEqual(7, seen);
    try t.expectError(error.WriteFailed, exportRoot(t.io, tmp.dir, bytes[0..64]));
}

test "watch applies directory modes after implicit parent creation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    var archive = std.tar.Writer{ .underlying_writer = &writer };
    try archive.writeDir("parent/empty", .{ .mode = 0o40751 });
    try archive.writeFileBytes("parent/data", "abc", .{ .mtime = 1700000000 });
    try archive.writeDir("parent", .{ .mode = 0o40710, .mtime = 1600000000 });
    try archive.finishPedantically();
    for ([_]bool{ false, true }) |write| {
        try unpack(io, tmp.dir, writer.buffered(), write, false, null, true);
    }
    const parent = try tmp.dir.statFile(io, "parent", .{});
    const child = try tmp.dir.statFile(io, "parent/empty", .{});
    const data = try tmp.dir.statFile(io, "parent/data", .{});
    try std.testing.expectEqual(1700000000, data.mtime.toSeconds());
    try std.testing.expectEqual(1600000000, parent.mtime.toSeconds());
    try std.testing.expectEqual(0, child.mtime.toSeconds());
    try std.testing.expect(parent.permissions.toMode() & 0o777 == 0o710);
    try std.testing.expect(child.permissions.toMode() & 0o777 == 0o751);
}

test "watch rejects malformed ustar timestamps before extraction" {
    var header: [512]u8 = @splat(0);
    try std.testing.expectError(error.InvalidTar, watchTime(&header));
    @memcpy(header[136..148], "000000000008");
    try std.testing.expectError(error.InvalidTar, watchTime(&header));
    header[147] = 0;
    header[142] = '_';
    try std.testing.expectError(error.InvalidTar, watchTime(&header));
}

pub fn installStream(io: Io, dest: Io.Dir, source: Io.File, first: Str) !void {
    if (first.len < 3 or first[0] != 'S') return error.BadWatchStream;
    const end = std.mem.findScalar(u8, first, 0) orelse return error.BadWatchStream;
    if (end > wire.path_max + 1 or first.len < end + 1 + wire.watch_header) return error.BadWatchStream;
    const path = std.mem.trimStart(u8, first[1..end], "/");
    try root.safe(path);
    const header = first[end + 1 ..][0..wire.watch_header];
    const length = (try source.stat(io)).size;
    if (length < end + 1) return error.BadWatchStream;
    try wire.validateWatch(header, length - end - 1);
    const parent = try root.walkParent(io, dest, path, true);
    defer parent.close(io);
    var output = try parent.createFileAtomic(io, std.fs.path.basename(path), .{
        .permissions = .fromMode(0o600),
        .replace = true,
    });
    defer output.deinit(io);
    var buffer: [65536]u8 = undefined;
    var offset = end + 1 + wire.watch_header;
    while (offset < length) {
        const part = buffer[0..@min(buffer.len, length - offset)];
        if (try source.readPositionalAll(io, part, offset) != part.len) return error.ShortArchive;
        try output.file.writeStreamingAll(io, part);
        offset += part.len;
    }
    const seconds: i96 = std.mem.readInt(u64, header[8..16], .little);
    try output.file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = seconds * std.time.ns_per_s } } });
    try output.file.setPermissions(io, .fromMode(@intCast(std.mem.readInt(u32, header[16..20], .little))));
    try output.replace(io);
}

test "watch stream replaces a file beyond archive capacity only after complete upload" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "before" });
    const source = try tmp.dir.createFile(io, "stage", .{ .read = true });
    defer source.close(io);
    const path = "Sdata\x00";
    var first: [path.len + wire.watch_header]u8 = @splat(0);
    @memcpy(first[0..path.len], path);
    const header = first[path.len..];
    const size = wire.limit + 4;
    std.mem.writeInt(u64, header[0..8], size, .little);
    std.mem.writeInt(u64, header[8..16], 1700000000, .little);
    std.mem.writeInt(u32, header[16..20], 0o751, .little);
    try source.writePositionalAll(io, &first, 0);
    try t.expectError(error.BadWatchStream, installStream(io, tmp.dir, source, &first));
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("before", try tmp.dir.readFile(io, "data", &buf));
    try source.writePositionalAll(io, "tail", first.len + wire.limit);
    try installStream(io, tmp.dir, source, &first);
    const result = try tmp.dir.openFile(io, "data", .{});
    defer result.close(io);
    const stat = try result.stat(io);
    try t.expectEqual(size, stat.size);
    try t.expectEqual(1700000000, stat.mtime.toSeconds());
    try t.expect(stat.permissions.toMode() & 0o777 == 0o751);
    try t.expectEqual(4, try result.readPositionalAll(io, &buf, wire.limit));
    try t.expectEqualStrings("tail", buf[0..4]);
}
