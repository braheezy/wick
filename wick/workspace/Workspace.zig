// macOS 27.2 SDK sys/event.h, sys/fcntl.h. The coordinator borrows the
// pinned project root and staging directory until the session worker joins.
const Workspace = @This();
const std = @import("std");
const Io = std.Io;
const c = std.c;
const sdk = @import("c");
const Bulk = @import("WorkspaceBulk.zig").For(wire.max_entries);
const Disk = @import("DiskWorkspace.zig");
const wire = @import("replica.zig");
pub const confined: u32 = sdk.O_NOFOLLOW_ANY | sdk.O_RESOLVE_BENEATH |
    sdk.O_NONBLOCK | sdk.O_CLOEXEC | sdk.O_NOCTTY;

pub const Transport = @import("disk_wire.zig").Transport;
pub const watch_default = 384;
pub const watch_limit = wire.max_entries;
comptime {
    std.debug.assert(watch_default <= wire.max_entries);
}

root: c_int,
stage: Io.Dir,
io: Io,
queue: c_int = -1,
watch_budget: usize = watch_default,
watched: [watch_limit]c_int = undefined,
scan_only: bool = false,
use_bulk: bool = false,
persistent: bool = false,
trace_follow: bool = false,
recent: ?*@import("RecentWatches.zig") = null,
profile_disk: bool = false,
transport: Transport = .files,
upload: []const u8 = &.{},
disk: ?*Disk = null,
publication: Io.Mutex = .init,
events: [2]i32 = .{ -1, -1 },
lost: std.atomic.Value(bool) = .init(false),
prefix: []const u8 = "",
hints_lock: Io.Mutex = .init,
hints: Hints = .{},
direct: usize = 0,
signalled: std.atomic.Value(bool) = .init(false),
bulk: ?*Bulk = null,
bulk_passes: usize = 0,
bulk_reads: usize = 0,
bulk_fallbacks: usize = 0,
count: usize = 0,
published: bool = false,
last_digest: wire.Digest = undefined,
stale: bool = true,
changed: std.StaticBitSet(wire.max_entries + 1) = .empty,
scan: ?*Scan = null,

const Scan = struct {
    paths: [wire.max_entries][256]u8 = undefined,
    entries: [wire.max_entries]wire.Entry = undefined,
    data: [wire.file_max + 1]u8 = undefined,
    manifest: [wire.manifest_max]u8 = undefined,
    offsets: wire.Offsets = undefined,
    manifest_len: usize = 0,
    sizes: [wire.max_entries]usize = undefined,
    sorted: wire.Index = .{},
    remaining: usize = wire.total_max,
};

fn reset(self: *Workspace) void {
    if (self.queue >= 0) std.debug.assert(c.close(self.queue) == 0);
    self.queue = -1;
    self.stale = true;
    if (!self.scan_only) {
        for (self.watched[0..self.count]) |fd| std.debug.assert(c.close(fd) == 0);
    }
    self.scan_only = false;
    self.count = 0;
    self.changed = .empty;
}

pub const Hints = struct {
    paths: [@import("disk_wire.zig").changes_max][256]u8 = undefined,
    count: usize = 0,

    fn add(self: *Hints, prefix: []const u8, absolute: []const u8) bool {
        if (self.count == self.paths.len or absolute.len <= prefix.len) return false;
        if (!std.mem.startsWith(u8, absolute, prefix) or absolute[prefix.len] != '/') return false;
        const relative = absolute[prefix.len + 1 ..];
        return self.addRelative(relative);
    }

    fn addRelative(self: *Hints, relative: []const u8) bool {
        if (self.count == self.paths.len) return false;
        wire.validate(relative) catch return false;
        const path = &self.paths[self.count];
        @memcpy(path[0..relative.len], relative);
        path[relative.len] = 0;
        self.count += 1;
        return true;
    }
};

pub fn subscribe(self: *Workspace, prefix: []const u8) !void {
    self.prefix = prefix;
    std.debug.assert(self.persistent and self.events[0] == -1);
    if (sdk.socketpair(sdk.AF_UNIX, sdk.SOCK_STREAM, 0, &self.events) != 0)
        return error.SocketPairFailed;
}

// Only the opt-in diagnostic uses host wall time to align Python save
// boundaries with Wick. No paths or guest bytes enter these records.
pub fn trace(self: *const Workspace, comptime phase: []const u8) void {
    if (!self.trace_follow) return;
    std.log.info("follow_trace " ++ phase ++ " {d}", .{Io.Clock.real.now(self.io).nanoseconds});
}

// FSEvents paths are never authority. One unread byte covers any number
// of hints. Loss is sticky until the next serialized disk publication.
pub fn hint(self: *Workspace, path: ?[]const u8) void {
    if (path != null and self.hints_lock.tryLock()) {
        defer self.hints_lock.unlock(self.io);
        if (!self.hints.add(self.prefix, path.?)) self.lost.store(true, .release);
    } else self.lost.store(true, .release);
    self.signal();
}

pub fn enableRecent(self: *Workspace) void {
    std.debug.assert(self.events[0] >= 0 and self.recent == null);
    self.recent = @import("RecentWatches.zig").start(self) catch {
        std.log.warn("workspace vnode acceleration unavailable", .{});
        return;
    };
}

pub fn relativeHint(self: *Workspace, path: []const u8) void {
    // Supplemental hints may be dropped on contention. The tree feed
    // independently delivers the change and maintains its own loss flag.
    if (!self.hints_lock.tryLock()) return;
    const accepted = self.hints.addRelative(path);
    self.hints_lock.unlock(self.io);
    if (accepted) self.signal();
}

fn signal(self: *Workspace) void {
    if (self.signalled.swap(true, .acq_rel)) return;
    self.trace("hint");
    if (sdk.send(self.events[1], "!", 1, sdk.MSG_DONTWAIT) != 1) {
        self.signalled.store(false, .release);
        self.lost.store(true, .release);
        std.log.warn("workspace notification failed", .{});
    }
}

pub fn deinit(self: *Workspace) void {
    if (self.recent) |recent| recent.stop(self);
    if (self.events[0] >= 0 and !@import("builtin").is_test)
        std.log.info("workspace direct={d}", .{self.direct});
    for (self.events) |fd| {
        if (fd >= 0) std.debug.assert(c.close(fd) == 0);
    }
    self.reset();
    if (self.scan) |scan| std.heap.page_allocator.destroy(scan);
    self.scan = null;
    if (self.disk) |disk| std.heap.page_allocator.destroy(disk);
    self.disk = null;
    if (self.bulk) |bulk| std.heap.page_allocator.destroy(bulk);
    self.bulk = null;
    if (self.use_bulk and !@import("builtin").is_test) {
        std.log.info("workspace bulk_passes={d} bulk_reads={d} bulk_fallbacks={d} bulk_bytes={d}", .{
            self.bulk_passes, self.bulk_reads, self.bulk_fallbacks, @sizeOf(Bulk),
        });
    }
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
        if (!self.scan_only and self.count == self.watch_budget) return error.WatchBudget;
        const slot = self.count;
        const separator: []const u8 = if (prefix.len == 0) "" else "/";
        const path = try std.fmt.bufPrintSentinel(&scan.paths[slot], "{s}{s}{s}", .{
            prefix, separator, entry.name,
        }, 0);
        try wire.validate(path);
        const fd = c.openat(self.root, path.ptr, @bitCast(confined));
        if (fd < 0) {
            if (!self.scan_only and c._errno().* == @backingInt(c.E.MFILE))
                return error.WatchBudget;
            return error.OpenEntry;
        }
        defer if (self.scan_only) {
            std.debug.assert(c.close(fd) == 0);
        };
        self.count += 1;
        if (!self.scan_only) {
            self.watched[slot] = fd;
            try self.watch(fd, slot);
        }
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatEntry;
        scan.entries[slot] = .{ .path = path, .digest = null };
        if (c.S.ISDIR(stat.mode)) {
            try self.walk(scan, .{ .handle = fd }, path);
        } else {
            try self.readEntry(scan, slot, fd, stat);
        }
    }
}

fn readEntry(self: *Workspace, scan: *Scan, slot: usize, fd: c_int, stat: c.Stat) !void {
    if (!c.S.ISREG(stat.mode) or stat.nlink != 1) return error.UnsupportedEntry;
    const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
    const size = try file.readPositionalAll(self.io, &scan.data, 0);
    if (size > wire.file_max or size > scan.remaining) return error.WorkspaceFull;
    scan.remaining -= size;
    if (self.bulk) |bulk| bulk.record(slot, stat);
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
        defer if (self.scan_only) {
            std.debug.assert(c.close(fd) == 0);
        };
        if (!self.scan_only) {
            std.debug.assert(c.close(self.watched[slot]) == 0);
            self.watched[slot] = fd;
            try self.watch(fd, slot);
        }
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatEntry;
        if (c.S.ISDIR(stat.mode)) return false;
        scan.remaining += scan.sizes[slot];
        try self.readEntry(scan, slot, fd, stat);
        if (self.scan_only) {
            self.bulk_reads += 1;
            if (c.fstat(fd, &stat) != 0 or !self.bulk.?.matches(slot, stat)) return false;
        }
        // Membership and file kind are unchanged. WR01 uses fixed-size
        // digests, so only the corresponding bytes need replacement.
        const i = scan.sorted.position(path) orelse return false;
        const digest = scan.entries[slot].digest.?;
        scan.sorted.entries[i].digest = digest;
        @memcpy(scan.manifest[scan.offsets[i]..][0..digest.len], &digest);
    }
    self.changed = .empty;
    return true;
}

// The event loop consumes one bounded event batch. Keep it latched until a
// worker has published a stable scan, even if spawning that worker fails.
pub fn needsScan(self: *Workspace) !bool {
    if (self.persistent or self.stale) return true;
    self.stale = try self.dirty();
    return self.stale;
}

fn fullScan(self: *Workspace, scan: *Scan, scan_only: bool) !void {
    self.reset();
    self.scan_only = scan_only;
    if (!scan_only) {
        self.queue = c.kqueue();
        if (self.queue < 0) return error.Watch;
        try self.watch(self.root, wire.max_entries);
    }
    const root = Io.Dir{ .handle = self.root };
    const dir = try root.openDir(self.io, ".", .{ .iterate = true });
    defer dir.close(self.io);
    scan.remaining = wire.total_max;
    try self.walk(scan, dir, "");
}

fn encode(self: *Workspace, scan: *Scan) ![]const u8 {
    scan.sorted.count = self.count;
    const entries = scan.sorted.entries[0..self.count];
    @memcpy(entries, scan.entries[0..self.count]);
    const body = try wire.encode(&scan.sorted, &scan.manifest, &scan.offsets);
    scan.manifest_len = body.len;
    return body;
}

// Inspect the complete prior membership, even with no notifications.
// Unknown records and changes to the tree shape require two content walks.
fn refreshBulk(self: *Workspace, scan: *Scan) !bool {
    const bulk = self.bulk.?;
    bulk.inspect(&scan.sorted, self.root, confined) catch return false;
    if (bulk.changed.count() != 0) {
        var changes = bulk.changed.iterator(.{});
        while (changes.next()) |slot| self.changed.set(slot);
        if (!try self.refresh(scan)) return false;
    }
    self.bulk_passes += 1;
    return true;
}

fn stable(self: *Workspace, scan: *Scan, attempt: usize) !?[]const u8 {
    if (attempt == 0 and self.scan_only and self.count > self.watch_budget and self.bulk != null) {
        if (try self.refreshBulk(scan)) return scan.manifest[0..scan.manifest_len];
        self.bulk_fallbacks += 1;
        self.changed = .empty;
    }
    if (attempt == 0 and !self.scan_only and try self.refresh(scan)) {
        return if (try self.dirty()) null else scan.manifest[0..scan.manifest_len];
    }
    const large = self.scan_only and self.count > self.watch_budget;
    self.fullScan(scan, large) catch |err| switch (err) {
        error.WatchBudget => try self.fullScan(scan, true),
        else => return err,
    };
    const body = try self.encode(scan);
    if (!self.scan_only) return if (try self.dirty()) null else body;
    const first = wire.hash(body);
    try self.fullScan(scan, true);
    const second = try self.encode(scan);
    if (!std.mem.eql(u8, &first, &wire.hash(second))) return null;
    if (self.bulk) |bulk| {
        for (scan.entries[0..self.count], 0..) |entry, slot| {
            const pos = scan.sorted.position(entry.path) orelse return error.MissingEntry;
            bulk.slots[pos] = slot;
        }
    }
    return second;
}

pub fn follow(self: *Workspace) !void {
    std.debug.assert(self.persistent);
    var batch: Hints = .{};
    self.hints_lock.lockUncancelable(self.io);
    self.signalled.store(false, .release);
    batch.count = self.hints.count;
    @memcpy(batch.paths[0..batch.count], self.hints.paths[0..batch.count]);
    self.hints.count = 0;
    self.hints_lock.unlock(self.io);
    return self.publishDisk(&batch);
}

fn publishDisk(self: *Workspace, hints: ?*const Hints) !void {
    self.publication.lockUncancelable(self.io);
    defer self.publication.unlock(self.io);
    if (self.disk == null) {
        self.disk = try std.heap.page_allocator.create(Disk);
        self.disk.?.valid = false;
    }
    if (self.lost.swap(false, .acq_rel)) self.disk.?.valid = false;
    return self.disk.?.publish(self, hints);
}

pub fn publish(self: *Workspace) !void {
    if (self.persistent) return self.publishDisk(null);
    if (self.watch_budget > watch_limit) return error.InvalidWatchBudget;
    errdefer self.reset();
    if (!try self.needsScan()) return;
    const started = Io.Clock.awake.now(self.io);
    if (self.scan == null) self.scan = try std.heap.page_allocator.create(Scan);
    if (self.use_bulk and self.bulk == null) self.bulk = try std.heap.page_allocator.create(Bulk);
    const scan = self.scan.?;
    for (0..3) |attempt| {
        const body = try self.stable(scan, attempt) orelse continue;
        const digest = wire.hash(body);
        if (self.published and std.mem.eql(u8, &digest, &self.last_digest)) {
            self.stale = false;
            return;
        }
        var file = try self.stage.createFileAtomic(self.io, wire.name, .{
            .permissions = .fromMode(0o400),
            .replace = self.published,
        });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, &digest);
        try file.file.writeStreamingAll(self.io, body);
        if (self.published) try file.replace(self.io) else try file.link(self.io);
        if (!self.published and !@import("builtin").is_test) {
            const elapsed = started.durationTo(Io.Clock.awake.now(self.io));
            std.log.info("workspace initial_ns={d} entries={d} watches={d} scan_bytes={d} manifest_bytes={d}", .{
                elapsed.toNanoseconds(), self.count, if (self.scan_only) @as(usize, 0) else self.count, @sizeOf(Scan), body.len + digest.len,
            });
        }
        self.last_digest = digest;
        self.published = true;
        self.stale = false;
        return;
    }
    return error.WorkspaceChanging;
}

// Only the sole writer can seal a complete set of replacements. Watcher
// hints cannot certify an unchanged file across sessions.
pub const SnapshotBatch = struct {
    pub const limit = 256;
    pub const Reason = enum { initial, complete, lost, incomplete, overflow, topology };

    reason: Reason,
    paths: [limit][:0]const u8 = undefined,
    count: usize = 0,

    pub fn prepare(
        self: *SnapshotBatch,
        base: u64,
        declared: ?u32,
        records: []const [:0]const u8,
    ) !void {
        if (base == 0) {
            if (records.len != 0) return error.InvalidBatch;
            self.* = .{ .reason = .initial };
            return;
        }
        self.* = .{ .reason = .lost };
        const expected = declared orelse return;
        if (expected != records.len) {
            self.reason = .incomplete;
            return;
        }
        if (expected > limit) {
            self.reason = .overflow;
            return;
        }
        const prefix = "replace=";
        for (records) |record| {
            if (std.mem.eql(u8, record, "tree-changed")) {
                self.reason = .topology;
                self.count = 0;
                return;
            }
            if (!std.mem.startsWith(u8, record, prefix)) return error.InvalidEdit;
            const path = record[prefix.len..];
            if (path.len == 0 or path.len > 1023) return error.InvalidEdit;
            self.paths[self.count] = path;
            self.count += 1;
        }
        // Replacement order is immaterial for a quiescent source. Sort
        // borrowed slices so a repeated record cannot hide a missing one.
        const paths = self.paths[0..self.count];
        if (paths.len > 1) {
            std.mem.sort([:0]const u8, paths, {}, less);
            for (paths[0 .. paths.len - 1], paths[1..]) |left, right| {
                if (std.mem.eql(u8, left, right)) {
                    self.reason = .incomplete;
                    self.count = 0;
                    return;
                }
            }
        }
        self.reason = .complete;
    }

    fn less(_: void, left: [:0]const u8, right: [:0]const u8) bool {
        return std.mem.lessThan(u8, left, right);
    }

    pub fn replacements(self: *const SnapshotBatch) ?[]const [:0]const u8 {
        if (self.reason != .complete) return null;
        return self.paths[0..self.count];
    }
};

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
    const patched = workspace.last_digest;
    workspace.reset();
    try workspace.publish();
    try t.expectEqual(patched, workspace.last_digest);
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

test "scan fallback detects unwatched edits and reacquires watches after shrink" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var workspace = Workspace{ .io = t.io, .root = source.dir.handle, .stage = stage.dir };
    defer workspace.deinit();
    var buf: [32]u8 = undefined;
    for (0..watch_default + 1) |i| {
        const name = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try source.dir.writeFile(t.io, .{ .sub_path = name, .data = "old" });
    }
    try workspace.publish();
    try t.expect(workspace.scan_only);
    try t.expectEqual(-1, workspace.queue);
    try t.expect(try workspace.needsScan());
    try source.dir.writeFile(t.io, .{ .sub_path = "0", .data = "new" });
    try workspace.publish();
    try t.expectEqual(wire.hash("new"), workspace.scan.?.sorted.find("0").?.digest.?);
    try source.dir.symLink(t.io, "../outside", "escape", .{});
    try t.expectError(error.UnsupportedEntry, workspace.publish());
    try source.dir.deleteFile(t.io, "escape");
    try workspace.publish();
    for (1..watch_default + 1) |i| {
        const name = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try source.dir.deleteFile(t.io, name);
    }
    try workspace.publish();
    try t.expectEqual(1, workspace.count);
    try workspace.publish();
    try t.expect(!workspace.scan_only);
    try t.expect(!try workspace.needsScan());
}

test "a saturated event batch reconciles edits beyond the first batch" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var workspace = Workspace{ .io = t.io, .root = source.dir.handle, .stage = stage.dir };
    defer workspace.deinit();
    var buf: [32]u8 = undefined;
    for ([_][]const u8{ "old", "new" }) |contents| {
        for (0..96) |i| {
            const name = try std.fmt.bufPrint(&buf, "{d}", .{i});
            try source.dir.writeFile(t.io, .{ .sub_path = name, .data = contents });
        }
        try t.expect(try workspace.needsScan());
        try t.expectEqual(0, workspace.changed.count());
        try workspace.publish();
        try t.expectEqual(96, workspace.count);
        for (workspace.scan.?.sorted.items()) |entry| {
            try t.expectEqual(wire.hash(contents), entry.digest.?);
        }
        try t.expect(!try workspace.needsScan());
    }
}

test "bulk discovery rehashes only the changed leaf and rebuilds after recursive invalidation" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var workspace = Workspace{
        .io = t.io,
        .root = source.dir.handle,
        .stage = stage.dir,
        .watch_budget = 0,
        .use_bulk = true,
    };
    defer workspace.deinit();
    try source.dir.createDirPath(t.io, "a/b");
    try source.dir.writeFile(t.io, .{ .sub_path = "a/b/file", .data = "abc" });
    try source.dir.writeFile(t.io, .{ .sub_path = "keep", .data = "" });
    try workspace.publish();
    try workspace.publish();
    try t.expectEqual(1, workspace.bulk_passes);
    try t.expectEqual(0, workspace.bulk_reads);
    try source.dir.writeFile(t.io, .{ .sub_path = "a/b/file", .data = "xyz" });
    try workspace.publish();
    try t.expectEqual(1, workspace.bulk_reads);
    try t.expectEqual(wire.hash("xyz"), workspace.scan.?.sorted.find("a/b/file").?.digest.?);
    try source.dir.rename("a", source.dir, "other", t.io);
    try workspace.publish();
    try t.expectEqual(1, workspace.bulk_fallbacks);
    try t.expect(workspace.scan.?.sorted.find("a/b/file") == null);
    try t.expectEqual(wire.hash("xyz"), workspace.scan.?.sorted.find("other/b/file").?.digest.?);
    try source.dir.symLink(t.io, "../outside", "other/link", .{});
    try t.expectError(error.UnsupportedEntry, workspace.publish());
    try source.dir.deleteFile(t.io, "other/link");
    try workspace.publish();
    try workspace.publish();
    try t.expectEqual(3, workspace.bulk_passes);
    try t.expectEqual(-1, workspace.queue);
}

test "parallel discovery merges changes across buffers and joins before fallback" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var workspace = Workspace{
        .io = t.io,
        .root = source.dir.handle,
        .stage = stage.dir,
        .use_bulk = true,
    };
    defer workspace.deinit();
    var buf: [32]u8 = undefined;
    for ([_][]const u8{ "a", "z" }) |name| try source.dir.createDir(t.io, name, .default_dir);
    for (0..1024) |i| {
        const path = try std.fmt.bufPrint(&buf, "{s}/entry-{d}", .{
            if (i < 512) "a" else "z", i,
        });
        try source.dir.writeFile(t.io, .{ .sub_path = path, .data = "old" });
    }
    try workspace.publish();
    for (0..128) |i| {
        const path = try std.fmt.bufPrint(&buf, "{s}/entry-{d}", .{
            if (i < 64) "a" else "z", 8 * i,
        });
        try source.dir.writeFile(t.io, .{ .sub_path = path, .data = "new" });
    }
    try workspace.publish();
    try t.expectEqual(128, workspace.bulk_reads);
    try t.expectEqual(1, workspace.bulk_passes);
    const incremental = workspace.last_digest;
    workspace.reset();
    try workspace.publish();
    try t.expectEqual(incremental, workspace.last_digest);
    // A missing child in the worker and a concurrent change in the
    // caller's range must trigger reconciliation of the entire index.
    try source.dir.deleteFile(t.io, "a/entry-3");
    try source.dir.writeFile(t.io, .{ .sub_path = "z/entry-900", .data = "changed" });
    try workspace.publish();
    try t.expect(workspace.scan.?.sorted.find("a/entry-3") == null);
    const changed = workspace.scan.?.sorted.find("z/entry-900").?;
    try t.expectEqual(wire.hash("changed"), changed.digest.?);
    try workspace.publish();
    try t.expectEqual(1, workspace.bulk_fallbacks);
}

test "disk workspace bounds deltas and restores a full generation after rejected input" {
    const disk_wire = @import("disk_wire.zig");
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var ws = Workspace{
        .io = t.io,
        .root = source.dir.handle,
        .stage = stage.dir,
        .persistent = true,
    };
    defer ws.deinit();
    var path: [16]u8 = undefined;
    var buffer: [32768]u8 = undefined;
    var previous: wire.Digest = @splat(0);
    for ([_]usize{ 65, 64, 65 }, 0..) |count, turn| {
        for (0..count) |i| {
            const leaf = try std.fmt.bufPrint(&path, "item-{d}", .{i});
            try source.dir.writeFile(t.io, .{ .sub_path = leaf, .data = "abc"[turn..] });
        }
        try ws.publish();
        const staged = try stage.dir.readFile(t.io, wire.name, &buffer);
        const header_len = try disk_wire.headerSize(staged);
        const batch = try disk_wire.decode(staged[0..header_len]);
        const size = header_len + batch.payload_len;
        try t.expectEqual(previous, batch.base);
        try t.expectEqual(wire.hash(staged[size..]), batch.target);
        try t.expectEqual(if (turn == 1) @as(usize, 64) else 0, batch.count);
        try t.expectEqual(if (turn == 1) disk_wire.Transport.bundle else .files, batch.transport);
        var rest: []const u8 = staged[header_len..size];
        for (batch.changes[0..batch.count], 0..) |item, i| {
            try t.expectEqualStrings("bc", try disk_wire.Packet.take(&rest));
            const offset = batch.offsets[i];
            try t.expectEqual(item.digest.?, staged[size + offset ..][0..32].*);
        }
        try t.expectEqual(0, rest.len);
        previous = batch.target;
    }
    // One oversized member falls back to source reads for the whole patch.
    const large: [disk_wire.payload_max]u8 = @splat('x');
    for (0..16) |i| {
        const leaf = try std.fmt.bufPrint(&path, "item-{d}", .{i});
        const data: []const u8 = if (i == 9) &large else "changed";
        try source.dir.writeFile(t.io, .{ .sub_path = leaf, .data = data });
    }
    try ws.publish();
    const fallback = try stage.dir.readFile(t.io, wire.name, &buffer);
    const decoded = try disk_wire.decode(fallback[0..try disk_wire.headerSize(fallback)]);
    try t.expectEqual(disk_wire.Transport.files, decoded.transport);
    try t.expectEqual(16, decoded.count);
    previous = decoded.target;
    try source.dir.symLink(t.io, "../outside", "escape", .{});
    try t.expectError(error.UnsupportedEntry, ws.publish());
    try t.expectEqual(previous, ws.last_digest);
    try source.dir.deleteFile(t.io, "escape");
    try source.dir.deleteFile(t.io, "item-0");
    try ws.publish();
    const staged = try stage.dir.readFile(t.io, wire.name, &buffer);
    const batch = try disk_wire.decode(staged[0..try disk_wire.headerSize(staged)]);
    try t.expectEqual(0, batch.count);
    try t.expect(!std.mem.eql(u8, &previous, &batch.target));
}

test "follow coalesces hints and rebuilds after loss, overflow or invalid paths" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var ws = Workspace{
        .io = t.io,
        .root = source.dir.handle,
        .stage = stage.dir,
        .persistent = true,
    };
    defer ws.deinit();
    try ws.subscribe("/project");
    try source.dir.writeFile(t.io, .{ .sub_path = "save", .data = "a" });
    try ws.publish();
    for (0..5) |turn| {
        try source.dir.writeFile(t.io, .{ .sub_path = "save", .data = "bcdef"[turn..] });
        const previous = ws.last_digest;
        ws.hint("/project/save");
        switch (turn) {
            0 => ws.hint("/project/save"),
            1 => ws.hint(null),
            2 => for (0..64) |_| ws.hint("/project/save"),
            3 => ws.hint("/project/../outside"),
            4 => ws.hint("/project-other/save"),
            else => unreachable,
        }
        var bytes: [2]u8 = undefined;
        try t.expect(sdk.recv(ws.events[0], &bytes, bytes.len, sdk.MSG_DONTWAIT) == 1);
        try t.expectEqual(turn != 0, ws.lost.load(.acquire));
        try ws.follow();
        try t.expectEqual(1, ws.direct);
        try t.expect(!std.mem.eql(u8, &previous, &ws.last_digest));
        const current = ws.last_digest;
        try ws.publish();
        try t.expectEqual(current, ws.last_digest);
    }
    try source.dir.deleteFile(t.io, "save");
    ws.hint("/project/save");
    try ws.follow();
    try t.expectEqual(0, ws.disk.?.index.count);
}

test "temporary names recheck one indexed parent and detect deleted siblings" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    var ws = Workspace{
        .io = t.io,
        .root = source.dir.handle,
        .stage = stage.dir,
        .persistent = true,
    };
    defer ws.deinit();
    try ws.subscribe("/project");
    try source.dir.createDir(t.io, "src", .default_dir);
    try source.dir.createDir(t.io, "src2", .default_dir);
    try source.dir.writeFile(t.io, .{ .sub_path = "src/known", .data = "old" });
    try source.dir.writeFile(t.io, .{ .sub_path = "src/other", .data = "other" });
    try source.dir.writeFile(t.io, .{ .sub_path = "src2/known", .data = "unrelated" });
    try ws.publish();
    try source.dir.writeFile(t.io, .{ .sub_path = "src/known", .data = "new" });
    ws.hint("/project/src/.tmp");
    ws.hint("/project/src/known");
    try ws.follow();
    try t.expectEqual(1, ws.direct);
    try source.dir.deleteFile(t.io, "src/other");
    ws.hint("/project/src/.tmp");
    try ws.follow();
    try t.expect(ws.disk.?.index.position("src/other") == null);
    try t.expect(ws.disk.?.index.position("src2/known") != null);
}

test "recent vnode hints survive replacement and shutdown with a pending wake" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    for (0..2) |_| {
        var ws = Workspace{
            .io = t.io,
            .root = source.dir.handle,
            .stage = stage.dir,
            .persistent = true,
        };
        defer ws.deinit();
        try ws.subscribe("/project");
        ws.enableRecent();
        try t.expect(ws.recent != null);
        try source.dir.writeFile(t.io, .{ .sub_path = "save", .data = "a" });
        try ws.publish();
        try source.dir.writeFile(t.io, .{ .sub_path = "save", .data = "bb" });
        try ws.publish();
        // No FSEvents producer in this test. Each subsequent edit must
        // be detected by the retained file descriptor alone.
        for (0..3) |turn| {
            const path = if (turn == 0) "temp" else "save";
            try source.dir.writeFile(t.io, .{ .sub_path = path, .data = "cdef"[turn..] });
            if (turn == 0) try source.dir.rename("temp", source.dir, "save", t.io);
            var fds = [_]c.pollfd{.{ .fd = ws.events[0], .events = c.POLL.IN }};
            try t.expectEqual(1, c.poll(&fds, 1, 2000));
            if (turn == 2) break;
            var byte: [1]u8 = undefined;
            try t.expectEqual(1, sdk.recv(ws.events[0], &byte, 1, sdk.MSG_DONTWAIT));
            try ws.follow();
            const entry = ws.disk.?.index.find("save").?;
            try t.expectEqual(wire.hash("cdef"[turn..]), entry.digest.?);
        }
    }
}

test "only complete managed writer batches allow snapshot reuse" {
    const t = std.testing;
    var batch: SnapshotBatch = undefined;
    const edits = &[_][:0]const u8{"replace=p/a"};
    try batch.prepare(1, 1, edits);
    try t.expectEqualStrings("p/a", batch.replacements().?[0]);
    try batch.prepare(1, 2, edits);
    try t.expectEqual(.incomplete, batch.reason);
    try t.expect(batch.replacements() == null);
    try batch.prepare(1, 2, &.{ "replace=a", "replace=a" });
    try t.expectEqual(.incomplete, batch.reason);
    try batch.prepare(1, null, &.{});
    try t.expect(batch.replacements() == null);
    try batch.prepare(1, 0, &.{});
    try t.expectEqual(0, batch.replacements().?.len);
    try batch.prepare(1, 2, &.{ "replace=a", "tree-changed" });
    try t.expectEqual(.topology, batch.reason);
    try t.expect(batch.replacements() == null);
    var many: [SnapshotBatch.limit + 1][:0]const u8 = undefined;
    @memset(&many, "replace=a");
    try batch.prepare(1, many.len, &many);
    try t.expectEqual(.overflow, batch.reason);
    try t.expectError(error.InvalidEdit, batch.prepare(1, 1, &.{"replace="}));
}
