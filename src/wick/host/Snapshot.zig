// macOS 27.2 SDK sys/clonefile.h and sys/fcntl.h. Capture each pinned
// regular file once. Cross-file consistency requires a quiescent source.
const Snapshot = @This();
const std = @import("std");
const Io = std.Io;
const c = std.c;
const sdk = @import("hvf");
const name = ".wick-input";
const confined: u32 = sdk.O_RESOLVE_BENEATH | sdk.O_NOFOLLOW_ANY |
    sdk.O_NONBLOCK | sdk.O_CLOEXEC | sdk.O_NOCTTY;
const max_depth = 16;
const max_entries = 4096;

io: Io,
store: Io.Dir,
source: Io.Dir,
automatic: bool = false,
entries: usize = 0,
bytes: u64 = 0,

// The caller owns the returned descriptor. Remove the private directory
// only after the VM and export have released all their descriptors.
pub fn capture(self: *Snapshot) !Io.Dir {
    const start = Io.Clock.awake.now(self.io);
    try self.store.createDir(self.io, name, .fromMode(0o700));
    errdefer remove(self.io, self.store);
    const dest = try self.store.openDir(self.io, name, .{ .follow_symlinks = false });
    errdefer dest.close(self.io);
    try self.walk(self.source, dest, "", 0, null);
    const elapsed = start.durationTo(Io.Clock.awake.now(self.io));
    std.log.info("snapshot entries={d} bytes={d} ns={d}", .{
        self.entries, self.bytes, elapsed.toNanoseconds(),
    });
    return dest;
}

pub fn remove(io: Io, store: Io.Dir) void {
    store.deleteTree(io, name) catch |err| {
        std.log.err("snapshot cleanup failed: {s}", .{@errorName(err)});
    };
}

// Compare exact directory spellings even on case-insensitive volumes.
// Slice storage and scratch space are shared across the bounded walk.
// Large files are cheaper to clone than to read twice on APFS.
const Discovery = struct {
    const small_max = 64 * 1024;
    const Entry = struct {
        component: []const u8,
        directory: bool,
        seen: bool = false,

        fn less(_: void, left: Entry, right: Entry) bool {
            return std.mem.lessThan(u8, left.component, right.component);
        }

        fn order(component: []const u8, entry: Entry) std.math.Order {
            return std.mem.order(u8, component, entry.component);
        }
    };

    names: [max_entries]Entry = undefined,
    storage: [max_entries]@import("PathPool.zig").Buffer = undefined,
    count: usize = 0,
    current: [small_max]u8 = undefined,
    previous: [small_max]u8 = undefined,
    reused: usize = 0,
    cloned: usize = 0,

    fn children(self: *Discovery, io: Io, dest: Io.Dir, prefix: []const u8) ![]Entry {
        const dir = try dest.openDir(io, if (prefix.len == 0) "." else prefix, .{
            .iterate = true,
            .follow_symlinks = false,
        });
        defer dir.close(io);
        const start = self.count;
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (self.count == max_entries) return error.SnapshotFull;
            if (entry.kind != .file and entry.kind != .directory) return error.UnsupportedEntry;
            const buffer = &self.storage[self.count];
            if (entry.name.len >= buffer.len) return error.InvalidName;
            const component = buffer[0..entry.name.len];
            @memcpy(component, entry.name);
            self.names[self.count] = .{
                .component = component,
                .directory = entry.kind == .directory,
            };
            self.count += 1;
        }
        const list = self.names[start..self.count];
        std.mem.sort(Entry, list, {}, Entry.less);
        return list;
    }

    fn match(list: []Entry, component: []const u8, directory: bool) !void {
        const index = std.sort.binarySearch(Entry, list, component, Entry.order) orelse
            return error.TreeChanged;
        const entry = &list[index];
        if (entry.seen or entry.directory != directory) return error.TreeChanged;
        entry.seen = true;
    }

    fn unchanged(self: *Discovery, fd: c.fd_t, stat: c.Stat, old: c.fd_t) !bool {
        if (stat.size > small_max) return false;
        var prior: c.Stat = undefined;
        if (c.fstat(old, &prior) != 0) return error.StatEntry;
        if (stat.size != prior.size or stat.mode != prior.mode or
            !std.meta.eql(stat.mtimespec, prior.mtimespec)) return false;
        const size: usize = @intCast(stat.size);
        if (c.pread(fd, &self.current, size, 0) != size) return error.ShortRead;
        if (c.pread(old, &self.previous, size, 0) != size) return error.ShortRead;
        return std.mem.eql(u8, self.current[0..size], self.previous[0..size]);
    }

    fn refresh(self: *Discovery, dest: Io.Dir, path: [:0]const u8, fd: c.fd_t, stat: c.Stat) !bool {
        const old = try Publication.regular(dest, path);
        defer if (c.close(old) != 0) std.log.err("clone close failed", .{});
        if (try self.unchanged(fd, stat, old)) {
            self.reused += 1;
            return false;
        }
        if (c.unlinkat(dest.handle, path.ptr, 0) != 0) return error.RemoveClone;
        self.cloned += 1;
        return true;
    }
};

fn discover(self: *Snapshot, store: Io.Dir) !bool {
    const scan = try std.heap.page_allocator.create(Discovery);
    defer std.heap.page_allocator.destroy(scan);
    scan.* = .{};
    const dest = try store.openDir(self.io, name, .{ .follow_symlinks = false });
    defer dest.close(self.io);
    // Retain the caller's untouched source cursor for a possible recapture.
    const source = try self.source.openDir(self.io, ".", .{ .iterate = true });
    defer source.close(self.io);
    var probe = self.*;
    probe.walk(source, dest, "", 0, scan) catch |err| switch (err) {
        error.TreeChanged => return false,
        else => return err,
    };
    std.debug.assert(scan.count == probe.entries);
    std.log.info("discovery reused={d} cloned={d}", .{ scan.reused, scan.cloned });
    return true;
}

fn walk(
    self: *Snapshot,
    dir: Io.Dir,
    dest: Io.Dir,
    prefix: []const u8,
    depth: usize,
    scan: ?*Discovery,
) !void {
    if (depth > max_depth) return error.SnapshotDepth;
    const list: []Discovery.Entry = if (scan) |state|
        try state.children(self.io, dest, prefix)
    else
        &.{};
    var matched: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(self.io)) |entry| {
        if (self.entries == max_entries) return error.SnapshotFull;
        if (entry.kind != .file and entry.kind != .directory) return error.UnsupportedEntry;
        if (scan != null) {
            try Discovery.match(list, entry.name, entry.kind == .directory);
            matched += 1;
        }
        self.entries += 1;
        var buf: @import("PathPool.zig").Buffer = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}", .{
            prefix, if (depth == 0) "" else "/", entry.name,
        }, 0);
        // Reopen from the original root even when a parent moves mid-walk.
        const fd = c.openat(self.source.handle, path.ptr, @bitCast(confined));
        if (fd < 0) return error.OpenEntry;
        defer if (c.close(fd) != 0) std.log.err("snapshot close failed", .{});
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatEntry;
        if (entry.kind == .directory and c.S.ISDIR(stat.mode)) {
            if (scan == null) try dest.createDir(self.io, path, .fromMode(0o755));
            try self.walk(.{ .handle = fd }, dest, path, depth + 1, scan);
            continue;
        }
        if (entry.kind != .file or !c.S.ISREG(stat.mode) or stat.nlink != 1)
            return error.UnsupportedEntry;
        const size = std.math.cast(u64, stat.size) orelse return error.InvalidSize;
        self.bytes = try std.math.add(u64, self.bytes, size);
        if (scan) |state| {
            if (!try state.refresh(dest, path, fd, stat)) continue;
        }
        if (sdk.fclonefileat(fd, dest.handle, path.ptr, sdk.CLONE_NOOWNERCOPY) != 0)
            return error.CloneFailed;
    }
    if (matched != list.len) return error.TreeChanged;
}

test "private clones isolate source writes and reject name collisions" {
    const t = std.testing;
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var store = t.tmpDir(.{});
    defer store.cleanup();
    try source.dir.writeFile(t.io, .{ .sub_path = "f", .data = "before" });
    for ([_][]const u8{ "before", "after" }) |expected| {
        const input = try source.dir.openDir(t.io, ".", .{ .iterate = true });
        defer input.close(t.io);
        var snapshot = Snapshot{ .io = t.io, .source = input, .store = store.dir };
        const dest = try snapshot.capture();
        defer remove(t.io, store.dir);
        defer dest.close(t.io);
        try t.expectError(error.PathAlreadyExists, snapshot.capture());
        try source.dir.writeFile(t.io, .{ .sub_path = "f", .data = "after" });
        const data = try dest.readFileAlloc(t.io, "f", t.allocator, .limited(7));
        defer t.allocator.free(data);
        try t.expectEqualStrings(expected, data);
    }
}

test "unsupported entries abort the entire snapshot without following links" {
    const t = std.testing;
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var store = t.tmpDir(.{});
    defer store.cleanup();
    try source.dir.createDir(t.io, "sub", .default_dir);
    try store.dir.writeFile(t.io, .{ .sub_path = "secret", .data = "private" });
    try source.dir.symLink(t.io, "../../secret", "sub/link", .{});
    for (0..2) |index| {
        if (index == 1) {
            try source.dir.deleteFile(t.io, "sub/link");
            try store.dir.hardLink("secret", source.dir, "sub/link", t.io, .{});
        }
        const input = try source.dir.openDir(t.io, ".", .{ .iterate = true });
        defer input.close(t.io);
        var snapshot = Snapshot{ .io = t.io, .source = input, .store = store.dir };
        try t.expectError(error.UnsupportedEntry, snapshot.capture());
        try t.expectError(error.FileNotFound, store.dir.access(t.io, name, .{}));
        try store.dir.access(t.io, "secret", .{});
    }
}

// A trusted supervisor owns one disposable store per fixed project tree.
// Only a completed session hands the directory to the next generation.
// A failed update or crash strands the active tree until store disposal.
pub const Publication = struct {
    dir: Io.Dir,
    next: [96]u8 = undefined,
    next_len: usize = 0,

    const private = ".wick-publication";
    const limit = 256;

    pub fn begin(
        self: *Publication,
        snapshot: *Snapshot,
        base: u64,
        changes: ?[]const [:0]const u8,
    ) !Io.Dir {
        const start = Io.Clock.awake.now(snapshot.io);
        const edits = changes orelse &.{};
        if (snapshot.automatic and changes != null) return error.InvalidBatch;
        if (edits.len > limit or (base == 0 and edits.len != 0)) return error.InvalidBatch;
        const next = try std.math.add(u64, base, 1);
        var stat: c.Stat = undefined;
        if (c.fstat(snapshot.source.handle, &stat) != 0) return error.StatEntry;
        const pattern = "ready-{d}-{d}-{d}";
        const identity = .{ stat.dev, stat.ino };
        const ready = try std.fmt.bufPrintSentinel(&self.next, pattern, identity ++ .{next}, 0);
        self.next_len = ready.len;
        const io = snapshot.io;
        if (base == 0) try snapshot.store.createDir(io, private, .fromMode(0o700));
        self.dir = try snapshot.store.openDir(io, private, .{ .follow_symlinks = false });
        errdefer self.dir.close(io);
        var fresh = snapshot.*;
        fresh.store = self.dir;
        var rebuild = base == 0 or changes == null;
        if (base != 0) {
            var buf: [96]u8 = undefined;
            const previous = try std.fmt.bufPrintSentinel(&buf, pattern, identity ++ .{base}, 0);
            try self.move(previous, name);
            if (snapshot.automatic) {
                rebuild = !try snapshot.discover(self.dir);
            } else if (!rebuild) {
                rebuild = !try self.apply(snapshot, edits);
            }
            // Only the exclusively claimed tree may be discarded. A failed
            // recapture leaves no ready generation for another session.
            if (rebuild) try self.dir.deleteTree(io, name);
        }
        const dest = if (rebuild)
            try fresh.capture()
        else
            try self.dir.openDir(io, name, .{ .follow_symlinks = false });
        const elapsed = start.durationTo(Io.Clock.awake.now(io));
        std.log.info("publication generation={d} edits={d} ns={d} rebuilt={}", .{
            next, edits.len, elapsed.toNanoseconds(), rebuild,
        });
        return dest;
    }

    // macOS 27.2 SDK stdio.h. Exclusive rename consumes a generation once.
    fn move(self: *Publication, from: [:0]const u8, to: [:0]const u8) !void {
        const fd = self.dir.handle;
        if (sdk.renameatx_np(fd, from.ptr, fd, to.ptr, sdk.RENAME_EXCL) != 0)
            return error.GenerationUnavailable;
    }

    pub fn finish(self: *Publication) !void {
        try self.move(name, self.next[0..self.next_len :0]);
    }

    fn apply(self: *Publication, snapshot: *Snapshot, edits: []const [:0]const u8) !bool {
        if (edits.len == 0) return true;
        const dest = try self.dir.openDir(snapshot.io, name, .{ .follow_symlinks = false });
        defer dest.close(snapshot.io);
        for (edits) |path| {
            replace(snapshot.source, dest, path) catch |err| switch (err) {
                error.TreeChanged => return false,
                else => return err,
            };
        }
        return true;
    }

    fn replace(source: Io.Dir, dest: Io.Dir, path: [:0]const u8) !void {
        if (path.len >= @sizeOf(@import("PathPool.zig").Buffer)) return error.InvalidEdit;
        var parts = std.mem.splitScalar(u8, path, '/');
        var depth: usize = 0;
        while (parts.next()) |part| {
            if (depth > max_depth or part.len == 0 or std.mem.eql(u8, part, ".") or
                std.mem.eql(u8, part, "..")) return error.InvalidEdit;
            depth += 1;
        }
        const fd = try regular(source, path);
        defer if (c.close(fd) != 0) std.log.err("source close failed", .{});
        const old = try regular(dest, path);
        defer if (c.close(old) != 0) std.log.err("clone close failed", .{});
        // The private destination has no concurrent readers or writers.
        if (c.unlinkat(dest.handle, path.ptr, 0) != 0) return error.RemoveClone;
        if (sdk.fclonefileat(fd, dest.handle, path.ptr, sdk.CLONE_NOOWNERCOPY) != 0)
            return error.CloneFailed;
    }

    fn regular(dir: Io.Dir, path: [:0]const u8) !c.fd_t {
        const fd = c.openat(dir.handle, path.ptr, @bitCast(confined));
        if (fd < 0) {
            const code = c._errno().*;
            if (code == sdk.ENOENT or code == sdk.ENOTDIR) return error.TreeChanged;
            return error.OpenEntry;
        }
        errdefer if (c.close(fd) != 0) std.log.err("entry close failed", .{});
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatEntry;
        if (c.S.ISDIR(stat.mode)) return error.TreeChanged;
        if (!c.S.ISREG(stat.mode) or stat.nlink != 1) return error.UnsupportedEntry;
        return fd;
    }
};

test "publication consumes each generation once and never serves partial edits" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var store = t.tmpDir(.{});
    defer store.cleanup();
    var snapshot = Snapshot{ .io = t.io, .source = source.dir, .store = store.dir };
    try source.dir.writeFile(t.io, .{ .sub_path = "f", .data = "first" });
    var session: Publication = undefined;
    var other: Publication = undefined;
    const first = try session.begin(&snapshot, 0, &.{});
    first.close(t.io);
    defer session.dir.close(t.io);
    try t.expectError(error.GenerationUnavailable, other.begin(&snapshot, 1, &.{}));
    try session.finish();
    try source.dir.writeFile(t.io, .{ .sub_path = "f", .data = "later" });
    const second = try other.begin(&snapshot, 1, &.{"f"});
    defer other.dir.close(t.io);
    {
        defer second.close(t.io);
        const data = try second.readFileAlloc(t.io, "f", t.allocator, .limited(6));
        defer t.allocator.free(data);
        try t.expectEqualStrings("later", data);
    }
    try other.finish();
    var failed: Publication = undefined;
    try t.expectError(error.GenerationUnavailable, failed.begin(&snapshot, 1, &.{}));
    try t.expectError(error.InvalidEdit, failed.begin(&snapshot, 2, &.{
        "f", "../escape",
    }));
    for (2..4) |base| {
        try t.expectError(error.GenerationUnavailable, failed.begin(&snapshot, base, &.{}));
    }
}

test "publication rejects invalid batches, source switches and linked replacements" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var store = t.tmpDir(.{});
    defer store.cleanup();
    var snapshot = Snapshot{ .io = t.io, .source = source.dir, .store = store.dir };
    var session: Publication = undefined;
    var overflow: [Publication.limit + 1][:0]const u8 = undefined;
    @memset(&overflow, "f");
    try t.expectError(error.InvalidBatch, session.begin(&snapshot, 1, &overflow));
    try t.expectError(error.InvalidBatch, session.begin(&snapshot, 0, &.{"f"}));
    try t.expectError(error.Overflow, session.begin(&snapshot, std.math.maxInt(u64), &.{}));
    try source.dir.writeFile(t.io, .{ .sub_path = "f", .data = "input" });
    const dest = try session.begin(&snapshot, 0, &.{});
    dest.close(t.io);
    defer session.dir.close(t.io);
    try session.finish();
    var next: Publication = undefined;
    var wrong = snapshot;
    wrong.source = store.dir;
    try t.expectError(error.GenerationUnavailable, next.begin(&wrong, 1, &.{}));
    try source.dir.deleteFile(t.io, "f");
    try source.dir.symLink(t.io, "target", "f", .{});
    try source.dir.writeFile(t.io, .{ .sub_path = "target", .data = "secret" });
    try t.expectError(error.OpenEntry, next.begin(&snapshot, 1, &.{"f"}));
    try t.expectError(error.GenerationUnavailable, next.begin(&snapshot, 2, &.{}));
}

test "recapture discards partial replacements and fails closed on unsafe source" {
    const t = std.testing;
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var store = t.tmpDir(.{});
    defer store.cleanup();
    try source.dir.writeFile(t.io, .{ .sub_path = "a", .data = "first" });
    try source.dir.writeFile(t.io, .{ .sub_path = "b", .data = "second" });
    for (0..4) |base| {
        const input = try source.dir.openDir(t.io, ".", .{ .iterate = true });
        defer input.close(t.io);
        var snapshot = Snapshot{ .io = t.io, .source = input, .store = store.dir };
        var session: Publication = undefined;
        if (base == 2) {
            try source.dir.symLink(t.io, "a", "link", .{});
            try t.expectError(error.UnsupportedEntry, session.begin(&snapshot, base, null));
            continue;
        }
        if (base == 3) {
            try t.expectError(error.GenerationUnavailable, session.begin(&snapshot, base, null));
            continue;
        }
        if (base == 1) {
            try source.dir.writeFile(t.io, .{ .sub_path = "a", .data = "new" });
            try source.dir.rename("b", source.dir, "c", t.io);
        }
        const edits: ?[]const [:0]const u8 = if (base == 0) null else &.{ "a", "b", "c" };
        const tree = try session.begin(&snapshot, base, edits);
        defer session.dir.close(t.io);
        {
            defer tree.close(t.io);
            if (base == 1) {
                try t.expectError(error.FileNotFound, tree.access(t.io, "b", .{}));
                try tree.access(t.io, "c", .{});
                const data = try tree.readFileAlloc(t.io, "a", t.allocator, .limited(8));
                defer t.allocator.free(data);
                try t.expectEqualStrings("new", data);
            }
        }
        try session.finish();
    }
}

test "discovery compares equal-size files with restored mtime and detects layout changes" {
    const t = std.testing;
    var source = t.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    var store = t.tmpDir(.{});
    defer store.cleanup();
    try source.dir.createDir(t.io, "sub", .default_dir);
    try source.dir.writeFile(t.io, .{ .sub_path = "sub/a", .data = "first" });
    var snapshot = Snapshot{ .io = t.io, .source = source.dir, .store = store.dir };
    const tree = try snapshot.capture();
    defer tree.close(t.io);
    const file = try source.dir.openFile(t.io, "sub/a", .{ .mode = .read_write });
    defer file.close(t.io);
    const original = try file.stat(t.io);
    try file.writePositionalAll(t.io, "other", 0);
    try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = original.mtime } });
    var probe = Snapshot{ .io = t.io, .source = source.dir, .store = store.dir };
    try t.expect(try probe.discover(store.dir));
    const bytes = try tree.readFileAlloc(t.io, "sub/a", t.allocator, .limited(6));
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("other", bytes);
    try source.dir.rename("sub/a", source.dir, "sub/A", t.io);
    try t.expect(!try probe.discover(store.dir));
    try source.dir.deleteFile(t.io, "sub/A");
    try t.expect(!try probe.discover(store.dir));
    try source.dir.createDir(t.io, "sub/a", .default_dir);
    try t.expect(!try probe.discover(store.dir));
    try source.dir.symLink(t.io, "sub", "link", .{});
    // A full capture must reject the link even if a different entry
    // causes the scan to request a rebuild first.
    try source.dir.deleteDir(t.io, "sub/a");
    try source.dir.writeFile(t.io, .{ .sub_path = "sub/a", .data = "other" });
    try t.expectError(error.UnsupportedEntry, probe.discover(store.dir));
}
