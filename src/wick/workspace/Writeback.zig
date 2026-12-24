// macOS 27.2 SDK stdio.h renameatx_np, sys/fcntl.h and sys/file.h.
// The lifecycle worker owns a checkpoint while both slots are stopped.
// Only "transfer" is exported. State and project are separate locked roots.
const Self = @This();
const std = @import("std");
const Io = std.Io;
const sdk = @import("c");
const wb = @import("checkpoint.zig");
const wire = @import("replica.zig");
const flags: c_uint = sdk.RENAME_NOFOLLOW_ANY | sdk.RENAME_RESOLVE_BENEATH;

io: Io,
project: Io.Dir,
state: Io.Dir,
transfer: Io.Dir,
stage: Io.Dir,
access: *std.atomic.Value(u8),
initial: bool = true,
apply_required: bool = false,
archive_name: [37]u8 = undefined,
archive_len: usize = 0,
conflict: wb.Conflict = .{},

fn sync(dir: Io.Dir) !void {
    if (std.c.fsync(dir.handle) != 0) return error.DirectorySync;
}

fn save(io: Io, dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{
        .permissions = .fromMode(0o600),
        .replace = true,
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
    try sync(dir);
}

fn stat(dir: Io.Dir) !std.c.Stat {
    var value: std.c.Stat = undefined;
    if (std.c.fstat(dir.handle, &value) != 0) return error.StatDirectory;
    return value;
}

pub fn bind(self: *Self, disk_inode: u64) !void {
    const host = try stat(self.project);
    const state = try stat(self.state);
    if (state.uid != std.c.getuid() or state.mode & 0o077 != 0) return error.PrivateStateRequired;
    if (host.dev != state.dev) return error.SameFilesystemRequired;
    for ([_]Io.Dir{ self.state, self.project }) |dir| {
        const file = Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        if (!try file.tryLock(self.io, .exclusive)) return error.CheckpointBusy;
    }
    var bytes: [160]u8 = undefined;
    const key = try std.fmt.bufPrint(&bytes, "WB01/{d}/{d}/{d}/{d}", .{
        host.dev, host.ino, state.ino, disk_inode,
    });
    const owner = wire.hash(key);
    var old: [33]u8 = undefined;
    const existing = self.state.readFile(self.io, "owner", &old) catch |err| blk: {
        if (err != error.FileNotFound) return err;
        var iter = self.state.iterate();
        while (try iter.next(self.io)) |entry| {
            if (!std.mem.eql(u8, entry.name, "transfer")) return error.UnrecognizedState;
        }
        var inbox = self.transfer.iterate();
        if (try inbox.next(self.io) != null) return error.UnrecognizedState;
        try save(self.io, self.state, "owner", &owner);
        break :blk &owner;
    };
    if (!std.mem.eql(u8, existing, &owner)) return error.WrongWorkspace;
    try save(self.io, self.stage, wb.identity, &owner);
    self.initial = !try self.exists("base");
    if (try self.exists("plan") or try self.exists("pending")) {
        std.log.warn("unfinished workspace checkpoint, retry sync and inspect undo archives", .{});
    }
}

fn exists(self: *Self, path: []const u8) !bool {
    self.state.access(self.io, path, .{}) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };
    return true;
}

pub fn begin(self: *Self) !void {
    self.conflict.len = 0;
    self.archive_len = 0;
    self.transfer.deleteFile(self.io, wb.outgoing) catch |err| {
        if (err != error.FileNotFound) return err;
    };
    self.access.store(2, .release);
}

pub fn prepare(self: *Self) !void {
    self.access.store(0, .release);
    const buffers = try wb.allocator.create([4]wb.Buffer);
    defer wb.allocator.destroy(buffers);
    const trees = try wb.allocator.create([4]wb.Tree);
    defer wb.allocator.destroy(trees);
    const base = &trees[0];
    const host = &trees[1];
    const guest = &trees[2];
    const merged = &trees[3];
    if (self.initial) {
        base.* = .{};
    } else {
        try base.decode(try self.state.readFile(self.io, "base", &buffers[0]));
    }
    try host.scan(self.io, self.project, &buffers[1]);
    const file = try wb.openHost(self.transfer, wb.outgoing);
    defer file.close(self.io);
    const info = try file.stat(self.io);
    if (info.kind != .file or info.nlink != 1 or info.size > wb.limit) return error.BadCheckpoint;
    const n = try file.readPositionalAll(self.io, &buffers[2], 0);
    if (n != info.size) return error.BadCheckpoint;
    const snapshot = buffers[2][0..n];
    try guest.decode(snapshot);
    // Only a target verified on the host can become pending. An exact
    // guest match recovers a lost acknowledgement, even if a host editor
    // has already made another change. Never replay a stale plan.
    if (try self.exists("pending")) {
        const pending = try self.state.readFile(self.io, "pending", &buffers[3]);
        if (std.mem.eql(u8, pending, snapshot)) {
            try self.commit();
            try base.decode(snapshot);
        } else {
            try self.state.deleteFile(self.io, "pending");
            try sync(self.state);
        }
    }
    try wb.merge(.{ base, host, guest }, merged, &self.conflict);
    self.conflict.len = 0;
    const target = try merged.encode(&buffers[3]);
    try save(self.io, self.state, "plan", target);
    self.apply_required = !std.mem.eql(u8, target, buffers[2][0..n]);
    if (self.apply_required) try save(self.io, self.stage, wb.incoming, target);
    try self.publish(host, merged, &buffers[0]);
    // Verify membership and bytes after publication. A racing editor can
    // still change the tree later. That becomes a new edit against base.
    try host.scan(self.io, self.project, &buffers[1]);
    if (!std.mem.eql(u8, target, try host.encode(&buffers[0]))) return error.HostChanged;
    try self.state.rename("plan", self.state, "pending", self.io);
    try sync(self.state);
}

pub fn commit(self: *Self) !void {
    try self.state.rename("pending", self.state, "base", self.io);
    self.initial = false;
    try sync(self.state);
}

fn publish(self: *Self, host: *const wb.Tree, target: *const wb.Tree, scratch: *wb.Buffer) !void {
    // Reject type changes before making any part of a plan visible.
    for (host.items()) |old| {
        const new = target.find(old.path) orelse continue;
        if ((new.bytes == null) != (old.bytes == null)) {
            self.conflict.record(old.path);
            return error.TypeConflict;
        }
    }
    var archive: ?Io.Dir = null;
    defer if (archive) |dir| dir.close(self.io);
    var i = host.count;
    while (i > 0) {
        i -= 1;
        const old = host.entries[i];
        const new = target.find(old.path);
        if (wb.same(old, new)) continue;
        self.conflict.record(old.path);
        if (archive == null) {
            var nonce: [16]u8 = undefined;
            try self.io.randomSecure(&nonce);
            const name = "undo-".* ++ std.fmt.bytesToHex(nonce, .lower);
            try self.state.createDir(self.io, &name, .fromMode(0o700));
            self.archive_name = name;
            self.archive_len = name.len;
            archive = try self.state.openDir(self.io, &name, wb.options);
            try save(self.io, archive.?, "before", try host.encode(scratch));
            var paths = Io.Writer.fixed(scratch);
            for (host.items(), 0..) |item, slot| {
                try paths.print("{d}\t{s}\n", .{ slot, item.path });
            }
            try save(self.io, archive.?, "paths", paths.buffered());
            try sync(self.state);
        }
        var label: [24]u8 = undefined;
        const key = try std.fmt.bufPrintSentinel(&label, "{d}", .{i}, 0);
        try self.exchange(archive.?, key, old, new, scratch);
    }
    for (target.items()) |item| {
        if (host.find(item.path) != null) continue;
        self.conflict.record(item.path);
        if (item.bytes) |bytes| {
            try save(self.io, self.state, "create", bytes);
        } else {
            self.state.createDir(self.io, "mkdir", .fromMode(0o700)) catch |err| {
                if (err != error.PathAlreadyExists) return err;
            };
        }
        var buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}", .{item.path}, 0);
        const from: [*:0]const u8 = if (item.bytes != null) "create" else "mkdir";
        const result = sdk.renameatx_np(
            self.state.handle,
            from,
            self.project.handle,
            path.ptr,
            flags | sdk.RENAME_EXCL,
        );
        if (result != 0) return error.HostChanged;
        try self.syncParent(path);
        try sync(self.state);
    }
    self.conflict.len = 0;
}

fn syncParent(self: *Self, path: []const u8) !void {
    const parent = std.fs.path.dirnamePosix(path) orelse return sync(self.project);
    var buf: [256]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&buf, "{s}", .{parent}, 0);
    const confined = @import("Workspace.zig").confined | sdk.O_DIRECTORY;
    const fd = std.c.openat(self.project.handle, name.ptr, @bitCast(confined));
    if (fd < 0) return error.HostChanged;
    const dir = Io.Dir{ .handle = fd };
    defer dir.close(self.io);
    try sync(dir);
}

// Never unlink displaced inodes. An editor can still hold a writable fd
// after the exchange. The numbered archive and "before" preserve provenance.
fn exchange(
    self: *Self,
    archive: Io.Dir,
    key: [:0]const u8,
    old: wb.Item,
    new: ?wb.Item,
    scratch: *wb.Buffer,
) !void {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}", .{old.path}, 0);
    if (new) |item| try save(self.io, archive, key, item.bytes.?);
    const mode: c_uint = if (new != null) sdk.RENAME_SWAP else sdk.RENAME_EXCL;
    try self.verify(self.project, old.path, old, scratch);
    const result = sdk.renameatx_np(
        self.project.handle,
        path.ptr,
        archive.handle,
        key.ptr,
        flags | mode,
    );
    if (result != 0) return error.HostChanged;
    try sync(archive);
    try self.syncParent(path);
    try self.verify(archive, key, old, scratch);
}

fn verify(self: *Self, root: Io.Dir, key: []const u8, old: wb.Item, scratch: *wb.Buffer) !void {
    if (old.bytes) |expected| {
        const file = try wb.openHost(root, key);
        defer file.close(self.io);
        const info = try file.stat(self.io);
        if (info.kind != .file or info.nlink != 1) return error.HostChanged;
        const n = try file.readPositionalAll(self.io, scratch[0 .. expected.len + 1], 0);
        if (!std.mem.eql(u8, scratch[0..n], expected)) return error.HostChanged;
    } else {
        const dir = Io.Dir{ .handle = try wb.confined(root, key, true) };
        defer dir.close(self.io);
        var iter = dir.iterate();
        if (try iter.next(self.io) != null) return error.HostChanged;
    }
}

test "publication refuses a racing save and preserves open writers across exchange" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var private = t.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var access = std.atomic.Value(u8).init(0);
    var self = Self{
        .project = source.dir,
        .io = t.io,
        .state = private.dir,
        .transfer = undefined,
        .stage = undefined,
        .access = &access,
    };
    const scratch = try t.allocator.create(wb.Buffer);
    defer t.allocator.destroy(scratch);
    const original = wb.Item{ .path = "src", .bytes = "old" };
    const guest = wb.Item{ .path = "src", .bytes = "new" };
    try source.dir.writeFile(t.io, .{ .sub_path = "src", .data = "race" });
    try t.expectError(error.HostChanged, self.exchange(private.dir, "0", original, guest, scratch));
    try t.expectEqualStrings("race", try source.dir.readFile(t.io, "src", scratch));
    const writer = try source.dir.createFile(t.io, "src", .{});
    defer writer.close(t.io);
    try writer.writeStreamingAll(t.io, "old");
    try self.exchange(private.dir, "1", original, guest, scratch);
    try writer.writeStreamingAll(t.io, "-late");
    try t.expectEqualStrings("old-late", try private.dir.readFile(t.io, "1", scratch));
    try t.expectEqualStrings("new", try source.dir.readFile(t.io, "src", scratch));
}

test "recover a lost guest acknowledgement without discarding a later host edit" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var private = t.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var transfer = t.tmpDir(.{ .iterate = true });
    defer transfer.cleanup();
    var stage = t.tmpDir(.{ .iterate = true });
    defer stage.cleanup();
    var access = std.atomic.Value(u8).init(0);
    var self = Self{
        .project = source.dir,
        .io = t.io,
        .state = private.dir,
        .transfer = transfer.dir,
        .stage = stage.dir,
        .access = &access,
        .initial = false,
    };
    const scratch = try t.allocator.create(wb.Buffer);
    defer t.allocator.destroy(scratch);
    var tree = wb.Tree{};
    try tree.add(.{ .path = "doc", .bytes = "base" });
    try save(t.io, private.dir, "base", try tree.encode(scratch));
    tree.entries[0].bytes = "both";
    const applied = try tree.encode(scratch);
    try save(t.io, transfer.dir, wb.outgoing, applied);
    try save(t.io, private.dir, "pending", applied);
    try source.dir.writeFile(t.io, .{ .sub_path = "doc", .data = "later" });
    try self.prepare();
    try t.expect(self.apply_required);
    try tree.decode(try stage.dir.readFile(t.io, wb.incoming, scratch));
    try t.expectEqualStrings("later", tree.find("doc").?.bytes.?);
    try tree.decode(try private.dir.readFile(t.io, "base", scratch));
    try t.expectEqualStrings("both", tree.find("doc").?.bytes.?);
    try private.dir.writeFile(t.io, .{ .sub_path = "base", .data = "broken" });
    try t.expectError(error.BadCheckpoint, self.prepare());
    try t.expectEqualStrings("later", try source.dir.readFile(t.io, "doc", scratch));
}
