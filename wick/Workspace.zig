// macOS 27.2 SDK sys/event.h, sys/fcntl.h. The coordinator borrows the
// pinned project root and staging directory until the session worker joins.
const Workspace = @This();
const std = @import("std");
const Io = std.Io;
const c = std.c;
const sdk = @import("c");
const wire = @import("replica.zig");
const confined: u32 = sdk.O_NOFOLLOW_ANY | sdk.O_RESOLVE_BENEATH |
    sdk.O_NONBLOCK | sdk.O_CLOEXEC | sdk.O_NOCTTY;

root: c_int,
stage: Io.Dir,
io: Io,
queue: c_int = -1,
watched: [wire.max_entries]c_int = undefined,
count: usize = 0,
published: bool = false,
stale: bool = true,
changed: std.StaticBitSet(wire.max_entries + 1) = .empty,
scan: ?*Scan = null,

const Scan = struct {
    paths: [wire.max_entries][256]u8 = undefined,
    entries: [wire.max_entries]wire.Entry = undefined,
    data: [wire.file_max + 1]u8 = undefined,
    manifest: [wire.manifest_max]u8 = undefined,
    sizes: [wire.max_entries]usize = undefined,
    sorted: wire.Index = .{},
    remaining: usize = wire.total_max,
};

fn reset(self: *Workspace) void {
    if (self.queue >= 0) std.debug.assert(c.close(self.queue) == 0);
    self.queue = -1;
    self.stale = true;
    for (self.watched[0..self.count]) |fd| std.debug.assert(c.close(fd) == 0);
    self.count = 0;
    self.changed = .empty;
}

pub fn deinit(self: *Workspace) void {
    self.reset();
    if (self.scan) |scan| std.heap.page_allocator.destroy(scan);
    self.scan = null;
    if (self.published) self.stage.deleteFile(self.io, wire.name) catch |err| {
        std.log.warn("workspace cleanup failed: {s}", .{@errorName(err)});
    };
    self.published = false;
}

fn watch(self: *Workspace, fd: c_int, slot: usize) !void {
    const change = [_]c.Kevent{.{
        .ident = @intCast(fd),
        .filter = c.EVFILT.VNODE,
        .flags = c.EV.ADD | c.EV.CLEAR,
        .fflags = c.NOTE.WRITE | c.NOTE.ATTRIB | c.NOTE.LINK |
            c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.REVOKE,
        .data = 0,
        .udata = slot,
    }};
    var unused: [1]c.Kevent = undefined;
    if (c.kevent(self.queue, &change, 1, &unused, 0, null) != 0) return error.Watch;
}

fn dirty(self: *Workspace) !bool {
    if (self.queue < 0) return true;
    var events: [64]c.Kevent = undefined;
    const zero = c.timespec{ .sec = 0, .nsec = 0 };
    const n = c.kevent(self.queue, &events, 0, &events, events.len, &zero);
    if (n < 0) return error.Watch;
    for (events[0..@intCast(n)]) |event| {
        if (event.flags & c.EV.ERROR != 0 or event.fflags & c.NOTE.REVOKE != 0 or
            event.udata > wire.max_entries)
        {
            self.changed = .empty;
            return true;
        }
        if (event.fflags & (c.NOTE.DELETE | c.NOTE.RENAME) != 0 and
            (event.udata == wire.max_entries or
                self.scan.?.entries[event.udata].digest == null))
        {
            self.changed = .empty;
            return true;
        }
        self.changed.set(event.udata);
    }
    if (n == events.len) self.changed = .empty;
    return n != 0;
}

// Only descend through descriptors reopened from the pinned root. Never
// authorize a file via a parent directory that may have moved out of scope.
fn walk(self: *Workspace, scan: *Scan, dir: Io.Dir, prefix: []const u8) !void {
    var iter = dir.iterate();
    while (try iter.next(self.io)) |entry| {
        if (self.count == wire.max_entries) return error.WorkspaceFull;
        if (entry.kind != .file and entry.kind != .directory) return error.UnsupportedEntry;
        const slot = self.count;
        const separator: []const u8 = if (prefix.len == 0) "" else "/";
        const path = try std.fmt.bufPrintSentinel(&scan.paths[slot], "{s}{s}{s}", .{
            prefix, separator, entry.name,
        }, 0);
        try wire.validate(path);
        const fd = c.openat(self.root, path.ptr, @bitCast(confined));
        if (fd < 0) return error.OpenEntry;
        self.watched[slot] = fd;
        self.count += 1;
        try self.watch(fd, slot);
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatEntry;
        scan.entries[slot] = .{ .path = path, .digest = null };
        if (c.S.ISDIR(stat.mode)) {
            try self.walk(scan, .{ .handle = fd }, path);
        } else {
            try self.readEntry(scan, slot, stat);
        }
    }
}

fn readEntry(self: *Workspace, scan: *Scan, slot: usize, stat: c.Stat) !void {
    if (!c.S.ISREG(stat.mode) or stat.nlink != 1) return error.UnsupportedEntry;
    const file = Io.File{ .handle = self.watched[slot], .flags = .{ .nonblocking = true } };
    const size = try file.readPositionalAll(self.io, &scan.data, 0);
    if (size > wire.file_max or size > scan.remaining) return error.WorkspaceFull;
    scan.remaining -= size;
    scan.sizes[slot] = size;
    scan.entries[slot].digest = wire.hash(scan.data[0..size]);
}

// Atomic saves signal the containing directory. Verify the exact child
// names before retaining the old watch set. Tree changes force a full walk.
fn sameChildren(self: *Workspace, scan: *Scan, slot: usize) !bool {
    const root = slot == wire.max_entries;
    const prefix = if (root) "" else scan.entries[slot].path;
    const dir = Io.Dir{ .handle = if (root) self.root else self.watched[slot] };
    var remaining: usize = 0;
    for (scan.sorted.items()) |entry| {
        if (std.mem.eql(u8, std.fs.path.dirname(entry.path) orelse "", prefix))
            remaining += 1;
    }
    var it = dir.iterate();
    while (try it.next(self.io)) |entry| {
        if (remaining == 0) return false;
        remaining -= 1;
        var buf: [255]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{
            prefix, if (root) "" else "/", entry.name,
        });
        const item = scan.sorted.find(path) orelse return false;
        if (entry.kind != .file and entry.kind != .directory) return false;
        if ((item.digest == null) != (entry.kind == .directory)) return false;
    }
    return remaining == 0;
}

fn refresh(self: *Workspace, scan: *Scan) !bool {
    if (self.changed.count() == 0) return false;
    var it = self.changed.iterator(.{});
    while (it.next()) |slot| {
        if (slot == wire.max_entries or scan.entries[slot].digest == null) {
            if (!try self.sameChildren(scan, slot)) return false;
            continue;
        }
        const path = scan.paths[slot][0..scan.entries[slot].path.len :0];
        const fd = c.openat(self.root, path.ptr, @bitCast(confined));
        if (fd < 0) return false;
        std.debug.assert(c.close(self.watched[slot]) == 0);
        self.watched[slot] = fd;
        try self.watch(fd, slot);
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatEntry;
        if (c.S.ISDIR(stat.mode)) return false;
        scan.remaining += scan.sizes[slot];
        try self.readEntry(scan, slot, stat);
    }
    self.changed = .empty;
    return true;
}

// The event loop consumes one bounded event batch. Keep it latched until a
// worker has published a stable scan, even if spawning that worker fails.
pub fn needsScan(self: *Workspace) !bool {
    if (self.stale) return true;
    self.stale = try self.dirty();
    return self.stale;
}

pub fn publish(self: *Workspace) !void {
    errdefer self.reset();
    if (!try self.needsScan()) return;
    if (self.scan == null) self.scan = try std.heap.page_allocator.create(Scan);
    const scan = self.scan.?;
    for (0..3) |attempt| {
        if (attempt != 0 or !try self.refresh(scan)) {
            self.reset();
            self.queue = c.kqueue();
            if (self.queue < 0) return error.Watch;
            try self.watch(self.root, wire.max_entries);
            const root = Io.Dir{ .handle = self.root };
            const dir = try root.openDir(self.io, ".", .{ .iterate = true });
            defer dir.close(self.io);
            scan.remaining = wire.total_max;
            try self.walk(scan, dir, "");
        }
        scan.sorted.count = self.count;
        const entries = scan.sorted.entries[0..self.count];
        @memcpy(entries, scan.entries[0..self.count]);
        const body = try wire.encode(entries, &scan.manifest);
        if (try self.dirty()) continue;
        const digest = wire.hash(body);
        var file = try self.stage.createFileAtomic(self.io, wire.name, .{
            .permissions = .fromMode(0o400),
            .replace = self.published,
        });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, &digest);
        try file.file.writeStreamingAll(self.io, body);
        if (self.published) try file.replace(self.io) else try file.link(self.io);
        self.published = true;
        self.stale = false;
        return;
    }
    return error.WorkspaceChanging;
}

test "pinned workspace retries a rejected change and keeps unchanged watches" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var workspace = Workspace{ .io = t.io, .root = source.dir.handle, .stage = stage.dir };
    defer workspace.deinit();
    try source.dir.writeFile(t.io, .{ .sub_path = "a", .data = "old" });
    try source.dir.writeFile(t.io, .{ .sub_path = "b", .data = "keep" });
    try workspace.publish();
    try t.expect(!try workspace.needsScan());
    const untouched = workspace.scan.?.sorted.find("b").?.digest.?;
    try source.dir.writeFile(t.io, .{ .sub_path = "a", .data = "new" });
    try t.expect(try workspace.needsScan());
    try t.expect(try workspace.needsScan());
    try workspace.publish();
    try t.expectEqual(wire.hash("new"), workspace.scan.?.sorted.find("a").?.digest.?);
    try t.expectEqual(untouched, workspace.scan.?.sorted.find("b").?.digest.?);
    try source.dir.symLink(t.io, "../outside", "escape", .{});
    try t.expectError(error.UnsupportedEntry, workspace.publish());
    try t.expectEqual(0, workspace.count);
    try source.dir.deleteFile(t.io, "escape");
    try workspace.publish();
    try t.expectEqual(2, workspace.count);
    workspace.deinit();
    var buf: [32]u8 = undefined;
    try t.expectError(error.FileNotFound, stage.dir.readFile(t.io, wire.name, &buf));
}
