// Compose v5.8.1 bridge transformations create. Read Engine v1.52
// ImageGetAll directly so no container or host process runs image code.
const std = @import("std");
const c = @import("c");
const archive = @import("../images/archive.zig");
const pages = @import("../images/pages.zig");
const Engine = @import("execute.zig").Engine;
const Str = []const u8;
const A = std.mem.Allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const dockerfile = "FROM docker/compose-bridge-transformer\nLABEL com.docker.compose.bridge=transformation\nCOPY templates /templates\n";

pub fn create(a: A, engine: *Engine, source: Str, dest: Str, out: *std.Io.Writer) !void {
    const ref = try @import("../images/reference.zig").Ref.parseName(source);
    var label: [210]u8 = undefined;
    const route = try @import("../runtime/archive.zig").saveRoute(a, &.{try ref.label(&label)});
    const bytes = try pages.allocPages(archive.max_bytes + 1);
    defer pages.freePages(bytes);
    const files = try collect(a, try download(engine, route, bytes));
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, dest, .fromMode(0o700));
    const root = try cwd.openDir(io, dest, .{ .follow_symlinks = false });
    defer root.close(io);
    var it = files.files.iterator();
    while (it.next()) |entry| try write(root, entry.key_ptr.*, entry.value_ptr.*);
    try write(root, "Dockerfile", dockerfile);
    try out.print("Transformer created in \"{s}\"\n", .{try cwd.realPathFileAlloc(io, dest, a)});
}

pub fn download(engine: *Engine, route: Str, bytes: []u8) !Str {
    const r = &engine.response;
    const fd = try r.open(engine.path, "GET", route, "", 200);
    defer _ = c.close(fd);
    var n = r.len;
    @memcpy(bytes[0..n], r.data[0..n]);
    while (n < bytes.len) {
        const got = c.read(fd, bytes[n..].ptr, bytes.len - n);
        if (got < 0) return error.ReadFailed;
        if (got == 0) return bytes[0..n];
        n += @intCast(got);
    }
    return error.ImageTooLarge;
}

fn collect(a: A, bytes: Str) !Templates {
    const blobs = try archive.indexTar(a, bytes);
    const manifest = blobs.get("manifest.json") orelse return error.InvalidArchive;
    if (manifest.len > 512 * 1024) return error.InvalidArchive;
    const Record = struct { Layers: []const Str };
    const records = try std.json.parseFromSliceLeaky([]const Record, a, manifest, .{ .ignore_unknown_fields = true });
    if (records.len != 1 or records[0].Layers.len > 32) return error.InvalidArchive;
    var remaining: usize = 256 * 1024 * 1024;
    const scratch = try pages.allocPages(remaining);
    defer pages.freePages(scratch);
    var result: Templates = .{};
    for (records[0].Layers) |path| {
        const blob = blobs.get(path) orelse return error.InvalidArchive;
        const layer = try unpack(blob, scratch[0..remaining]);
        remaining -= layer.len;
        try result.scan(a, layer);
    }
    if (result.files.count() == 0) return error.MissingTemplates;
    return result;
}

fn unpack(blob: Str, scratch: []u8) !Str {
    if (!std.mem.startsWith(u8, blob, "\x1f\x8b")) {
        if (blob.len > scratch.len) return error.ImageTooLarge;
        return blob;
    }
    var reader = std.Io.Reader.fixed(blob);
    var writer = std.Io.Writer.fixed(scratch);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder = std.compress.flate.Decompress.init(&reader, .gzip, &window);
    _ = try decoder.reader.streamRemaining(&writer);
    if (reader.bufferedLen() != 0) return error.InvalidArchive;
    return writer.buffered();
}

const Templates = struct {
    files: std.StringHashMapUnmanaged(Str) = .empty,
    budget: usize = 8 * 1024 * 1024,
    entries: usize = 512,

    fn scan(self: *Templates, a: A, bytes: Str) !void {
        var reader = std.Io.Reader.fixed(bytes);
        var name: [512]u8 = undefined;
        var link: [512]u8 = undefined;
        var it = std.tar.Iterator.init(&reader, .{ .file_name_buffer = &name, .link_name_buffer = &link });
        for (0..65536) |_| {
            const entry = try it.next() orelse return;
            if (entry.size > reader.bufferedLen()) return error.InvalidArchive;
            const path = std.mem.cutPrefix(u8, entry.name, "./") orelse entry.name;
            if (std.mem.eql(u8, path, ".wh.templates") or std.mem.eql(u8, path, ".wh..wh..opq")) return error.UnsupportedWhiteout;
            if (!std.mem.eql(u8, path, "templates") and !std.mem.startsWith(u8, path, "templates/")) continue;
            try validate(std.mem.trimEnd(u8, path, "/"));
            if (entry.kind == .directory) continue;
            if (entry.kind != .file or path.len <= "templates/".len or path[path.len - 1] == '/') return error.InvalidTemplate;
            if (self.entries == 0 or entry.size > self.budget) return error.TemplatesTooLarge;
            self.entries -= 1;
            self.budget -= entry.size;
            try self.files.put(a, try a.dupe(u8, path), try a.dupe(u8, reader.buffered()[0..entry.size]));
        }
        return error.TooManyFiles;
    }
};

pub fn validate(path: Str) !void {
    var parts = std.mem.splitScalar(u8, path, '/');
    for (0..32) |_| {
        const part = parts.next() orelse return;
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
            std.mem.startsWith(u8, part, ".wh.") or std.mem.findAny(u8, part, "\x00\\") != null) return error.InvalidTemplate;
    }
    return error.InvalidTemplate;
}

fn write(root: std.Io.Dir, path: Str, data: Str) !void {
    return writeOutput(root, path, data, false);
}

pub fn writeOutput(root: std.Io.Dir, path: Str, data: Str, replace: bool) !void {
    var dir = root;
    defer if (dir.handle != root.handle) dir.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (parts.peek() == null) {
            if (replace) {
                var atomic = try dir.createFileAtomic(io, part, .{ .replace = true, .permissions = .fromMode(0o600) });
                defer atomic.deinit(io);
                try atomic.file.writeStreamingAll(io, data);
                return atomic.replace(io);
            }
            const file = try dir.createFile(io, part, .{ .exclusive = true, .permissions = .fromMode(0o600) });
            defer file.close(io);
            return file.writeStreamingAll(io, data);
        }
        dir.createDir(io, part, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
        const next = try dir.openDir(io, part, .{ .follow_symlinks = false });
        if (dir.handle != root.handle) dir.close(io);
        dir = next;
    }
    unreachable;
}
