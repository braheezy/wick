// Linux 6.12.121 fs/sync.c and fs/ext4/fsync.c. The VM owns a locked
// ext4 disk. A single admitted project owns this private subtree. Every
// container start verifies the actual tree, even with a matching marker.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const wire = @import("replica.zig");
const disk = @import("disk_wire.zig");
const cache = "/image/cache";
const name = "wick-replica-v1";
const options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };

fn ensure(io: Io, parent: Io.Dir, path: []const u8, private: bool) !Io.Dir {
    parent.createDir(io, path, .fromMode(if (private) 0o700 else 0o755)) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
    const dir = try parent.openDir(io, path, options);
    errdefer dir.close(io);
    if (!private and linux.fchown(dir.handle, 65534, 65534) != 0) return error.WorkspaceOwner;
    return dir;
}

pub fn prepare(io: Io) !Io.Dir {
    const parent = try Io.Dir.openDirAbsolute(io, cache, options);
    defer parent.close(io);
    const root = try ensure(io, parent, name, true);
    defer root.close(io);
    const tree = try ensure(io, root, "tree", false);
    errdefer tree.close(io);
    try reconcile(io, root, tree, true);
    return tree;
}

pub fn refresh(io: Io) !void {
    const root = try Io.Dir.openDirAbsolute(io, cache ++ "/" ++ name, options);
    defer root.close(io);
    const tree = try root.openDir(io, "tree", options);
    defer tree.close(io);
    // Linux v6.12.121 include/uapi/linux/fs.h LOCK_EX. Independent
    // opens serialize background and exec applies until root closes.
    if (linux.flock(root.handle, 2) != 0) return error.WorkspaceLock;
    try reconcile(io, root, tree, false);
}

const Data = [wire.file_max + 1]u8;
comptime {
    std.debug.assert(@sizeOf(Audit) + @sizeOf(Data) <= 32 * 1024 * 1024);
}

const Audit = struct {
    old: disk.Index,
    next: disk.Index,
    names: [disk.body_max]u8,
    body: [disk.body_max + 1]u8,
    used: usize,
    bytes: usize,

    fn walk(self: *Audit, io: Io, dir: Io.Dir, prefix: []const u8, data: *Data) !void {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (self.old.count == disk.capacity) return error.WorkspaceFull;
            const path = try std.fmt.bufPrint(self.names[self.used..], "{s}{s}{s}", .{
                prefix, if (prefix.len == 0) "" else "/", entry.name,
            });
            try wire.validate(path);
            self.used += path.len;
            const slot = self.old.count;
            self.old.count += 1;
            self.old.entries[slot] = .{ .path = path, .digest = null };
            switch (entry.kind) {
                .directory => {
                    const child = try dir.openDir(io, entry.name, options);
                    defer child.close(io);
                    try self.walk(io, child, path, data);
                },
                .file => {
                    const file = try dir.openFile(io, entry.name, .{ .follow_symlinks = false });
                    defer file.close(io);
                    const stat = try file.stat(io);
                    if (stat.kind != .file or stat.nlink != 1) return error.BadReplica;
                    const n = try file.readPositionalAll(io, data, 0);
                    // A crash can leave a mixture of two individually valid trees.
                    if (n > wire.file_max or n > 2 * disk.bytes_max - self.bytes) return error.WorkspaceFull;
                    self.bytes += n;
                    self.old.entries[slot].digest = wire.hash(data[0..n]);
                },
                else => return error.BadReplica,
            }
        }
    }

    fn apply(self: *Audit, io: Io, root: Io.Dir, tree: Io.Dir, src: Io.Dir, data: *Data) !void {
        self.old.count = 0;
        self.used = 0;
        self.bytes = 0;
        try self.walk(io, tree, "", data);
        std.mem.sort(wire.Entry, self.old.entries[0..self.old.count], {}, wire.Entry.less);
        const delta = wire.diffFor(disk.capacity, self.old.items(), self.next.items());
        var i = self.old.count;
        while (i > 0) {
            i -= 1;
            if (!delta.remove.isSet(i)) continue;
            const item = self.old.entries[i];
            if (item.digest == null) {
                try tree.deleteDir(io, item.path);
            } else try tree.deleteFile(io, item.path);
        }
        var remaining: usize = disk.bytes_max;
        for (self.next.items(), 0..) |item, pos| {
            if (delta.keep.isSet(pos)) continue;
            if (item.digest != null) {
                try replace(io, root, tree, src, item, data, &remaining);
            } else {
                const dir = try ensure(io, tree, item.path, false);
                dir.close(io);
            }
        }
    }
};

fn replace(io: Io, root: Io.Dir, tree: Io.Dir, src: Io.Dir, item: wire.Entry, data: *Data, remaining: *usize) !void {
    const bytes = try src.readFile(io, item.path, data);
    if (bytes.len > wire.file_max or bytes.len > remaining.*) return error.WorkspaceFull;
    remaining.* -= bytes.len;
    if (!std.mem.eql(u8, &wire.hash(bytes), &item.digest.?)) return error.WorkspaceChanged;
    const temp = try root.createFile(io, "pending", .{ .exclusive = true, .permissions = .fromMode(0o444) });
    defer temp.close(io);
    try temp.writeStreamingAll(io, bytes);
    if (linux.fchown(temp.handle, 65534, 65534) != 0) return error.WorkspaceOwner;
    try root.rename("pending", tree, item.path, io);
}

fn discard(io: Io, root: Io.Dir, path: []const u8) !void {
    root.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
}

// A cached index is only a candidate. Its complete hash must match the
// host generation and the actual tree is always walked on container start.
fn cached(io: Io, root: Io.Dir, audit: *Audit, target: wire.Digest) !bool {
    const index = root.openFile(io, "index", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer index.close(io);
    const stat = try index.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.BadReplica;
    const n = try index.readPositionalAll(io, &audit.body, 0);
    const bytes = audit.body[0..n];
    if (n > disk.body_max or !std.mem.eql(u8, &wire.hash(bytes), &target)) return false;
    try audit.next.decode(bytes);
    return true;
}

fn patch(io: Io, root: Io.Dir, tree: Io.Dir, src: Io.Dir, batch: *const disk.Batch, data: *Data) !void {
    const index = try root.openFile(io, "index", .{ .mode = .read_write, .follow_symlinks = false });
    defer index.close(io);
    const stat = try index.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or stat.size > disk.body_max) return error.BadReplica;
    var remaining: usize = disk.bytes_max;
    for (batch.changes[0..batch.count], 0..) |item, i| {
        const offset = batch.offsets[i];
        const len = item.path.len + 2;
        var record: [257]u8 = undefined;
        if (offset + 32 > stat.size or try index.readPositionalAll(io, record[0..len], offset - len) != len or
            record[0] != item.path.len or record[1] != 1 or !std.mem.eql(u8, record[2..len], item.path))
            return error.BadOffset;
        try replace(io, root, tree, src, item, data, &remaining);
        try index.writePositionalAll(io, &item.digest.?, offset);
    }
}

fn reconcile(io: Io, root: Io.Dir, tree: Io.Dir, start: bool) !void {
    const stage = try Io.Dir.openDirAbsolute(io, "/image/src", .{});
    defer stage.close(io);
    const file = try stage.openFile(io, wire.name, .{ .follow_symlinks = false });
    defer file.close(io);
    var header: [disk.header_max]u8 = undefined;
    if (try file.readPositionalAll(io, header[0..disk.prefix], 0) != disk.prefix) return error.BadHeader;
    const size = try disk.headerSize(&header);
    const rest = header[disk.prefix..size];
    if (try file.readPositionalAll(io, rest, disk.prefix) != rest.len) return error.BadHeader;
    const batch = try disk.decode(header[0..size]);
    var current: [33]u8 = undefined;
    const previous = if (start) "" else root.readFile(io, "ready", &current) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    if (std.mem.eql(u8, &batch.target, previous)) return;

    const data = try std.heap.page_allocator.create(Data);
    defer std.heap.page_allocator.destroy(data);
    const src = try stage.openDir(io, "project", .{ .follow_symlinks = false });
    defer src.close(io);
    try discard(io, root, "ready");
    try discard(io, root, "pending");
    if (linux.fsync(root.handle) != 0) return error.WorkspaceSync;
    if (batch.count != 0 and std.mem.eql(u8, &batch.base, previous)) {
        try patch(io, root, tree, src, &batch, data);
    } else {
        const audit = try std.heap.page_allocator.create(Audit);
        defer std.heap.page_allocator.destroy(audit);
        const reuse = try cached(io, root, audit, batch.target);
        var n: usize = 0;
        if (!reuse) {
            n = try file.readPositionalAll(io, &audit.body, size);
            const bytes = audit.body[0..n];
            if (n > disk.body_max or !std.mem.eql(u8, &wire.hash(bytes), &batch.target)) return error.BadManifest;
            try audit.next.decode(bytes);
        }
        try audit.apply(io, root, tree, src, data);
        if (!reuse) {
            const index = try root.createFile(io, "pending", .{ .exclusive = true });
            defer index.close(io);
            try index.writeStreamingAll(io, audit.body[0..n]);
            try root.rename("pending", root, "index", io);
        }
    }
    // Publish only after ext4 has committed the tree. Any error before
    // rename leaves the next exec on the full reconciliation path.
    if (linux.syncfs(root.handle) != 0) return error.WorkspaceSync;
    const token = try root.createFile(io, "pending", .{ .exclusive = true });
    defer token.close(io);
    try token.writeStreamingAll(io, &batch.target);
    try token.sync(io);
    try root.rename("pending", root, "ready", io);
    if (linux.fsync(root.handle) != 0) return error.WorkspaceSync;
}
