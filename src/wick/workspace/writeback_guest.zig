// Linux v6.12.121 fs/namei.c (RENAME_EXCHANGE) and fs/sync.c.
// The pair agent services checkpoints only between workloads. A fresh
// tree is durable before exchange. A failed build never mutates "tree".
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const wb = @import("checkpoint.zig");
const cache = "/image/cache";
const name = "wick-writeback-v1";
const path = "/image/src";

fn root(io: Io, create: bool) !Io.Dir {
    const parent = try Io.Dir.openDirAbsolute(io, cache, wb.options);
    defer parent.close(io);
    if (create) {
        parent.createDir(io, name, .fromMode(0o700)) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
    }
    const dir = try parent.openDir(io, name, wb.options);
    errdefer dir.close(io);
    const stage = try Io.Dir.openDirAbsolute(io, path, wb.options);
    defer stage.close(io);
    var expected: [33]u8 = undefined;
    const id = try stage.readFile(io, wb.identity, &expected);
    if (id.len != 32) return error.BadOwner;
    var buf: [33]u8 = undefined;
    const owner = dir.readFile(io, "owner", &buf) catch |err| blk: {
        if (!create or err != error.FileNotFound) return err;
        var it = dir.iterate();
        if (try it.next(io) != null) return error.MissingOwner;
        var file = try dir.createFileAtomic(io, "owner", .{});
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, id);
        try file.link(io);
        break :blk id;
    };
    if (!std.mem.eql(u8, owner, id)) return error.WrongOwner;
    if (create) {
        dir.createDir(io, "tree", .fromMode(0o700)) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        const tree = try dir.openDir(io, "tree", wb.options);
        defer tree.close(io);
        try tree.setOwner(io, 65534, 65534);
        if (linux.syncfs(dir.handle) != 0) return error.Sync;
    }
    return dir;
}

pub fn prepare(io: Io) !Io.Dir {
    const dir = try root(io, false);
    defer dir.close(io);
    return dir.openDir(io, "tree", wb.options);
}

pub fn run(io: Io, apply: bool, initial: bool) !void {
    const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
    if (linux.mount("wisp", path, "virtiofs", flags, 0) != 0) return error.Mount;
    defer if (linux.umount(path) != 0) std.process.exit(54);
    const dir = try root(io, initial);
    defer dir.close(io);
    const tree = try wb.allocator.create(wb.Tree);
    defer wb.allocator.destroy(tree);
    const data = try wb.allocator.create(wb.Buffer);
    defer wb.allocator.destroy(data);
    const stage = try Io.Dir.openDirAbsolute(io, path, wb.options);
    defer stage.close(io);
    if (apply) {
        try tree.decode(try stage.readFile(io, wb.incoming, data));
        return install(io, dir, tree);
    }
    const current = try dir.openDir(io, "tree", wb.options);
    defer current.close(io);
    if (linux.syncfs(dir.handle) != 0) return error.Sync;
    try tree.scan(io, current, data);
    const encoded = try wb.allocator.create(wb.Buffer);
    defer wb.allocator.destroy(encoded);
    const file = try stage.createFile(io, "project/" ++ wb.outgoing, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, try tree.encode(encoded));
    try file.sync(io);
}

fn install(io: Io, dir: Io.Dir, tree: *const wb.Tree) !void {
    try dir.deleteTree(io, "next");
    try dir.createDir(io, "next", .fromMode(0o700));
    const next = try dir.openDir(io, "next", wb.options);
    defer next.close(io);
    try next.setOwner(io, 65534, 65534);
    for (tree.items()) |item| {
        if (item.bytes) |bytes| {
            const file = try next.createFile(io, item.path, .{ .exclusive = true });
            defer file.close(io);
            try file.writeStreamingAll(io, bytes);
            try file.setOwner(io, 65534, 65534);
        } else {
            try next.createDir(io, item.path, .fromMode(0o700));
            const child = try next.openDir(io, item.path, wb.options);
            defer child.close(io);
            try child.setOwner(io, 65534, 65534);
        }
    }
    if (linux.syncfs(dir.handle) != 0) return error.Sync;
    if (linux.renameat2(dir.handle, "next", dir.handle, "tree", .{ .EXCHANGE = true }) != 0)
        return error.Exchange;
    if (linux.syncfs(dir.handle) != 0) return error.Sync;
}
