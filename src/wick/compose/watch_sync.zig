// Engine API v1.52 PutContainerArchive and Wick pool v1 regular-file unlink.
// Reuse one tar buffer across all replicas. Guest extraction and deletion walk
// the container root without following links and never invoke a shell.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Engine = @import("execute.zig").Engine;
const Tree = @import("watch_tree.zig");
const wire = @import("../copy/wire.zig");
const rootfs = @import("../guest/rootfs.zig");
const A = u.A;
const Str = u.Str;

pub fn validate(target: Str, directory: bool) !void {
    if (!std.fs.path.isAbsolute(target)) return error.InvalidWatchTarget;
    const name = std.mem.trim(u8, target, "/");
    if (name.len == 0 and directory) return;
    try rootfs.safe(name);
}

fn destination(a: A, target: Str, tree: *const Tree, name: Str) !Str {
    const base = std.mem.trim(u8, target, "/");
    const path = if (!tree.directory) base else if (base.len == 0)
        name
    else
        try u.fmt(a, "{s}/{s}", .{ base, name });
    if (path.len >= wire.path_max) return error.WatchPathTooLong;
    try rootfs.safe(path);
    return path;
}

pub fn apply(
    a: A,
    io: std.Io,
    engine: *Engine,
    ids: []const Str,
    tree: *const Tree,
    target: Str,
) !void {
    for (tree.deletes.items) |name| {
        const path = try destination(a, target, tree, name);
        for (ids) |id| {
            const route = try u.fmt(a, "/containers/{s}/wick-watch-file?path={s}", .{
                id, try u.encode(a, path),
            });
            _ = engine.response.request(engine.path, "DELETE", route, 200) catch |err| {
                if (engine.response.status == 404) continue;
                return err;
            };
        }
    }
    if (tree.writes.items.len == 0) return;
    const buffer = try std.heap.page_allocator.alloc(u8, wire.limit - 4096);
    defer std.heap.page_allocator.free(buffer);
    var writer = std.Io.Writer.fixed(buffer);
    var archive = std.tar.Writer{ .underlying_writer = &writer };
    var count: usize = 0;
    for (tree.writes.items) |name| {
        const size = tree.next.files.get(name).?.size;
        if (size > buffer.len - 4096) return error.WatchFileTooLarge;
        if (count == wire.entries_max - 1 or writer.end + size + 4096 > buffer.len) {
            try upload(a, engine, ids, &archive, &writer);
            writer.end = 0;
            archive = .{ .underlying_writer = &writer };
            count = 0;
        }
        const path = try destination(a, target, tree, name);
        try tree.write(io, &archive, name, path);
        count += 1;
    }
    try upload(a, engine, ids, &archive, &writer);
}

fn upload(
    a: A,
    engine: *Engine,
    ids: []const Str,
    archive: *std.tar.Writer,
    writer: *std.Io.Writer,
) !void {
    try archive.finishPedantically();
    for (ids) |id| {
        const route = try u.fmt(a, "/containers/{s}/archive?path=/", .{id});
        const fd = try engine.response.openWith(
            engine.path,
            "PUT",
            route,
            writer.buffered(),
            200,
            .{ .tar = true },
        );
        defer _ = std.c.close(fd);
        try engine.response.finish(fd);
    }
}

test "watch targets cannot escape the container or replace the root" {
    try validate("/", true);
    try validate("/srv/code", false);
    try std.testing.expectError(error.BadPath, validate("/", false));
    try std.testing.expectError(error.BadPath, validate("/srv/../file", true));
    try std.testing.expectError(error.InvalidWatchTarget, validate("relative", false));
}
