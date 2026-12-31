// FSEvents is a wakeup, never an authority for paths. Snapshot only roots
// with pending events. An editor replacing a file changes its inode even if
// size and modification time were preserved.
const std = @import("std");
const u = @import("../runtime/util.zig");
const rootfs = @import("../guest/rootfs.zig");
const Patterns = @import("../buildkit/filter.zig");
const Feed = @import("watch_feed");
const A = u.A;
const Str = u.Str;
const Io = std.Io;
const Tree = @This();

parent: Io.Dir,
leaf: Str,
directory: bool,
filter: Filter,
path: [:0]const u8,
notify: i32,
pending: std.atomic.Value(bool) = .init(false),
feed: ?Feed = null,
previous: Snapshot = .{},
next: Snapshot = .{},
writes: std.ArrayList(Str) = .empty,
deletes: std.ArrayList(Str) = .empty,

// Build-context patterns match from the context root. A later negation
// in the rule itself may re-include a file excluded by .dockerignore.
pub const Filter = struct {
    context: Patterns = .{},
    rule: Patterns = .{},
    prefix: Str = "",

    fn allowed(f: Filter, path: Str, dir: bool, single: bool) !bool {
        var buf: [2048]u8 = undefined;
        const relative = if (single)
            f.prefix
        else if (f.prefix.len == 0)
            path
        else
            try std.fmt.bufPrint(&buf, "{s}/{s}", .{ f.prefix, path });
        const excluded = !try f.context.allowed(relative, dir);
        return f.rule.allowedFrom(path, dir, excluded);
    }
};

const Stamp = struct {
    inode: Io.File.INode,
    size: u64,
    modified: i96,
    changed: i96,
};

const Snapshot = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    files: std.StringHashMapUnmanaged(Stamp) = .empty,
    remaining: usize = 65536,
    bytes: usize = 8 << 20,

    fn record(self: *Snapshot, path: Str, stat: Io.File.Stat) !void {
        if (path.len > self.bytes) return error.WatchPathsTooLarge;
        self.bytes -= path.len;
        const a = self.arena.allocator();
        try self.files.put(a, try a.dupe(u8, path), .{
            .inode = stat.inode,
            .size = stat.size,
            .modified = stat.mtime.nanoseconds,
            .changed = stat.ctime.nanoseconds,
        });
    }

    fn walk(
        self: *Snapshot,
        io: Io,
        dir: Io.Dir,
        filter: Filter,
        prefix: Str,
        depth: u8,
    ) anyerror!void {
        if (depth >= 40) return error.WatchTooDeep;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (self.remaining == 0) return error.WatchTooLarge;
            self.remaining -= 1;
            if (u.eq(u8, entry.name, ".git")) continue;
            var buf: [1024]u8 = undefined;
            const path = if (prefix.len == 0) entry.name else try std.fmt.bufPrint(
                &buf,
                "{s}/{s}",
                .{ prefix, entry.name },
            );
            if (!try filter.allowed(path, entry.kind == .directory, false)) continue;
            switch (entry.kind) {
                .directory => {
                    const child = try dir.openDir(io, entry.name, .{
                        .iterate = true,
                        .follow_symlinks = false,
                    });
                    defer child.close(io);
                    try self.walk(io, child, filter, path, depth + 1);
                },
                .file => {
                    const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
                    if (stat.kind == .file) try self.record(path, stat);
                },
                else => continue,
            }
        }
    }
};

pub fn open(a: A, io: Io, source: Str, filter: Filter, notify: i32) !Tree {
    if (source.len < 2 or source[0] != '/') return error.InvalidWatchPath;
    try rootfs.safe(source[1..]);
    const root = try u.cwd.openDir(io, "/", .{});
    defer root.close(io);
    const parent = try rootfs.walkParent(io, root, source[1..], false);
    errdefer parent.close(io);
    const leaf = std.fs.path.basename(source);
    const stat = try parent.statFile(io, leaf, .{ .follow_symlinks = false });
    if (stat.kind != .file and stat.kind != .directory) return error.InvalidWatchPath;
    return .{
        .parent = parent,
        .leaf = leaf,
        .directory = stat.kind == .directory,
        .filter = filter,
        .path = try a.dupeSentinel(u8, source, 0),
        .notify = notify,
    };
}

pub fn start(self: *Tree, a: A) !void {
    const path = if (self.directory) self.path else try a.dupeSentinel(
        u8,
        std.fs.path.dirname(self.path).?,
        0,
    );
    self.feed = try Feed.open(path, self);
}

// The owner drains this pipe before clearing any pending bit. At most one
// byte per rule is queued between drains, even during a build.
pub fn hint(self: *Tree, path: ?Str) void {
    if (!self.directory) {
        if (path) |name| {
            if (!u.eq(u8, self.path, name)) return;
        }
    }
    if (self.pending.swap(true, .acq_rel)) return;
    _ = std.c.write(self.notify, "w", 1);
}

pub fn pause(self: *Tree) void {
    if (self.feed) |feed| feed.close();
    self.feed = null;
    self.pending.store(false, .release);
}

pub fn resetBaseline(self: *Tree) void {
    std.debug.assert(self.feed == null);
    self.previous.arena.deinit();
    self.previous = .{};
}

pub fn close(self: *Tree, io: Io) void {
    self.pause();
    self.parent.close(io);
    self.previous.arena.deinit();
    self.next.arena.deinit();
}

fn scan(self: *Tree, io: Io) !void {
    const stat = self.parent.statFile(io, self.leaf, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    if (!self.directory) {
        if (stat.kind != .file) return error.WatchTypeChanged;
        if (try self.filter.allowed(self.leaf, false, true)) try self.next.record(self.leaf, stat);
        return;
    }
    if (stat.kind != .directory) return error.WatchTypeChanged;
    const dir = try self.parent.openDir(io, self.leaf, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer dir.close(io);
    try self.next.walk(io, dir, self.filter, "", 0);
}

pub fn diff(self: *Tree, io: Io) !void {
    self.next.arena.deinit();
    self.next = .{};
    self.writes = .empty;
    self.deletes = .empty;
    try self.scan(io);
    const a = self.next.arena.allocator();
    var fresh = self.next.files.iterator();
    while (fresh.next()) |item| {
        const key = item.key_ptr.*;
        if (self.previous.files.get(key)) |prior| {
            if (std.meta.eql(prior, item.value_ptr.*)) continue;
        }
        try self.writes.append(a, key);
    }
    var old = self.previous.files.keyIterator();
    while (old.next()) |key| {
        if (!self.next.files.contains(key.*)) try self.deletes.append(a, key.*);
    }
}

pub fn allFiles(self: *Tree) !void {
    self.writes.clearRetainingCapacity();
    var keys = self.next.files.keyIterator();
    while (keys.next()) |key| try self.writes.append(self.next.arena.allocator(), key.*);
}

pub fn commit(self: *Tree) void {
    self.previous.arena.deinit();
    self.previous = self.next;
    self.next = .{};
    self.writes = .empty;
    self.deletes = .empty;
}

pub fn write(self: *const Tree, io: Io, writer: *std.tar.Writer, name: Str, target: Str) !void {
    var buf: [1280]u8 = undefined;
    const local = if (self.directory)
        try std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.leaf, name })
    else
        self.leaf;
    const parent = try rootfs.walkParent(io, self.parent, local, false);
    defer parent.close(io);
    const file = try parent.openFile(io, std.fs.path.basename(local), .{
        .follow_symlinks = false,
        .allow_directory = false,
    });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.WatchTypeChanged;
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try writer.writeFileStream(target, stat.size, &reader.interface, .{
        .mode = stat.permissions.toMode() & 0o777,
        .mtime = @intCast(@max(0, stat.mtime.toSeconds())),
    });
}

test "ignore files are context relative and rule negations apply last" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var f = Filter{ .prefix = "src" };
    try f.context.add(a, "src/**/private*", true);
    try f.rule.add(a, "**/*.txt", false);
    try f.rule.add(a, "!nested/private-ok.txt", true);
    try std.testing.expect(try f.allowed("nested/private-ok.txt", false, false));
    try std.testing.expect(!try f.allowed("nested/private-other.txt", false, false));
    try std.testing.expect(!try f.allowed("public.bin", false, false));
    try std.testing.expect(try f.allowed("public.txt", false, false));
}
