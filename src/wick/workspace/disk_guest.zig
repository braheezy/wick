// Linux 6.12.121 fs/sync.c and fs/ext4/fsync.c. The VM owns a locked
// ext4 disk. A single admitted project owns this private subtree. Every
// container start verifies the actual tree, even with a matching marker.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const wire = @import("replica.zig");
const disk = @import("disk_wire.zig");
const cache = "/image/cache";
const ring = @import("../transport/ring.zig");
var pages: ?*ring.Region = null;
var copied: disk.Packet = .{};
var copy_us: i64 = 0;

pub fn map() !void {
    pages = try @import("../transport/uio.zig").map() orelse return error.MissingWorkspacePages;
}

pub fn unmap() void {
    if (linux.munmap(pages.?, ring.size) != 0) std.process.exit(52);
    pages = null;
}

// Snapshot in PID 1 before fork. The UIO mapping itself is DONTFORK.
// Device memory requires naturally aligned loads on arm64.
pub fn snapshot(upload: bool) !void {
    copied.len = 0;
    copy_us = 0;
    if (!upload) return;
    const io = Io.Threaded.global_single_threaded.io();
    const start = Io.Clock.awake.now(io);
    const region = pages orelse return error.NoMapping;
    const words: *volatile [ring.size / 4]u32 = @ptrCast(@alignCast(region));
    const len = words[0];
    if (len == 0 or len > copied.bytes.len) return error.BadLength;
    for (0..(len + 3) / 4) |i| {
        std.mem.writeInt(u32, copied.bytes[i * 4 ..][0..4], words[1 + i], .little);
    }
    copied.len = len;
    copy_us = start.durationTo(Io.Clock.awake.now(io)).toMicroseconds();
}

const Profile = struct {
    enabled: bool = false,
    reads_us: i64 = 0,
};

var profile: Profile = .{};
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
    // Linux 6.12.121 Documentation/filesystems/tmpfs.rst. Only the
    // service mount namespace and helpers joining it share readiness.
    // A new namespace always starts without a trusted disk generation.
    const dir = try ensure(io, root, "session", true);
    dir.close(io);
    const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
    const opts = "size=16k,nr_inodes=4,mode=0700";
    const path = cache ++ "/" ++ name ++ "/session";
    if (linux.mount("tmpfs", path, "tmpfs", flags, @intFromPtr(opts)) != 0)
        return error.WorkspaceMount;
    try discard(io, root, "ready"); // Retire the legacy on-disk marker.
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
    const started = if (profile.enabled) Io.Clock.awake.now(io) else undefined;
    const bytes = try src.readFile(io, item.path, data);
    if (profile.enabled) {
        profile.reads_us += started.durationTo(Io.Clock.awake.now(io)).toMicroseconds();
    }
    return install(io, root, tree, item, bytes, remaining);
}

fn install(
    io: Io,
    root: Io.Dir,
    tree: Io.Dir,
    item: wire.Entry,
    bytes: []const u8,
    remaining: *usize,
) !void {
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
    var rest: []const u8 = switch (batch.transport) {
        .files => &.{},
        .shared => copied.bytes[0..copied.len],
        .bundle => data[0..batch.payload_len],
    };
    if (rest.len != batch.payload_len) return error.BadLength;
    for (batch.changes[0..batch.count], 0..) |item, i| {
        const offset = batch.offsets[i];
        const len = item.path.len + 2;
        var record: [257]u8 = undefined;
        if (offset + 32 > stat.size or try index.readPositionalAll(io, record[0..len], offset - len) != len or
            record[0] != item.path.len or record[1] != 1 or !std.mem.eql(u8, record[2..len], item.path))
            return error.BadOffset;
        if (batch.transport == .files) {
            try replace(io, root, tree, src, item, data, &remaining);
        } else {
            try install(io, root, tree, item, try disk.Packet.take(&rest), &remaining);
        }
        try index.writePositionalAll(io, &item.digest.?, offset);
    }
    if (rest.len != 0) return error.BadLength;
}

fn reconcile(io: Io, root: Io.Dir, tree: Io.Dir, start: bool) !void {
    const started = Io.Clock.awake.now(io);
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
    profile = .{ .enabled = batch.profile and !start };
    const inline_len = if (batch.transport == .bundle) batch.payload_len else 0;
    const session = try root.openDir(io, "session", options);
    defer session.close(io);
    var current: [33]u8 = undefined;
    const previous = session.readFile(io, "ready", &current) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    if (start and previous.len != 0) return error.StaleSession;
    if (std.mem.eql(u8, &batch.target, previous)) return;

    const data = try std.heap.page_allocator.create(Data);
    defer std.heap.page_allocator.destroy(data);
    // A cancelled exec may leave a staged generation without its page grant.
    const available = batch.transport != .shared or copied.len != 0;
    const incremental = available and batch.count != 0 and std.mem.eql(u8, &batch.base, previous);
    // Skip inline contents entirely on a warm hit or full audit.
    if (incremental and inline_len != 0) {
        if (try file.readPositionalAll(io, data[0..inline_len], size) != inline_len)
            return error.BadLength;
    }
    const received = Io.Clock.awake.now(io);
    const needs_source = !incremental or batch.transport == .files;
    const src = if (needs_source)
        try stage.openDir(io, "project", .{ .follow_symlinks = false })
    else
        stage;
    const opened = Io.Clock.awake.now(io);
    defer if (needs_source) src.close(io);
    // The flock serializes readers. A killed helper leaves either the
    // untouched prior generation or no marker, forcing an audit on retry.
    try discard(io, session, "ready");
    try discard(io, session, "pending");
    try discard(io, root, "pending");
    const invalidated = Io.Clock.awake.now(io);
    if (incremental) {
        try patch(io, root, tree, src, &batch, data);
    } else {
        const audit = try std.heap.page_allocator.create(Audit);
        defer std.heap.page_allocator.destroy(audit);
        const reuse = try cached(io, root, audit, batch.target);
        var n: usize = 0;
        if (!reuse) {
            n = try file.readPositionalAll(io, &audit.body, size + inline_len);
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
    const applied = Io.Clock.awake.now(io);
    // Acknowledge only a durable tree and index. Readiness itself must
    // never survive namespace teardown, even after a successful commit.
    if (linux.syncfs(root.handle) != 0) return error.WorkspaceSync;
    const token = try session.createFile(io, "pending", .{ .exclusive = true });
    defer token.close(io);
    try token.writeStreamingAll(io, &batch.target);
    try session.rename("pending", session, "ready", io);
    if (profile.enabled) {
        const done = Io.Clock.awake.now(io);
        std.debug.print("transport_guest {s} {d} {d} {d} {d} {d} {d}\n", .{
            @tagName(batch.transport),
            batch.count,
            started.durationTo(received).toMicroseconds(),
            profile.reads_us,
            copy_us,
            opened.durationTo(invalidated).toMicroseconds() +
                applied.durationTo(done).toMicroseconds(),
            started.durationTo(done).toMicroseconds() + copy_us,
        });
    }
}
