// macOS 27.2 SDK sys/event.h and sys/stat.h. One owner retains descriptors.
// Notifications force hashing. Final path checks cover replacement and absence.
const std = @import("std");
const c = std.c;
const tree = @import("TreeDetector.zig");
const Self = @This();
pub const Mode = enum { retained, directory, bulk };
pub const names = [_][:0]const u8{ "a.s", "b.s", "moved.s", "c.s", "value.h" };
// One extra name covers the alternate spelling of b.s.
const maximum = 1024 + 1;
const Hash = [32]u8;
pub const Stamp = struct {
    dev: i64,
    inode: u64,
    size: i64,
    changed: c.timespec,
    modified: c.timespec,

    fn from(st: c.Stat) !Stamp {
        if (!c.S.ISREG(st.mode) or st.size <= 0 or st.size > 8192) return error.InvalidFile;
        return .{ .dev = st.dev, .inode = st.ino, .size = st.size, .changed = st.ctimespec, .modified = st.mtimespec };
    }
};
const Entry = struct { stamp: Stamp, hash: Hash };
pub const Metrics = struct {
    packed_bytes: usize = 0,
    stats: usize = 0,
    opens: usize = 0,
    metadata: usize = 0,
    bytes: usize = 0,
    hashed: usize = 0,
};
path: [:0]const u8,
root: c_int,
count: usize,
queue: c_int = -1,
mode: Mode = .retained,
retained: usize = 0,
// Lifetime high water includes the root, queue and temporary replacements.
peak_fds: usize = 1,
fds: [maximum]c_int = @splat(-1),
baseline: [maximum]?Entry = @splat(null),
dirty: [maximum]bool = @splat(false),
metrics: Metrics = .{},
changed: u96 = 0,

fn nameAt(i: usize, buf: *[32]u8) ![:0]const u8 {
    if (i < names.len) return names[i];
    return std.fmt.bufPrintSentinel(buf, "extra{d}.s", .{i - names.len}, 0);
}

fn drop(self: *Self) void {
    tree.close(self.queue);
    self.queue = -1;
    self.retained = 0;
    for (self.fds[0..self.count]) |*fd| {
        tree.close(fd.*);
        fd.* = -1;
    }
}

fn drain(self: *Self, final: bool) !bool {
    var events: [maximum + 2]c.Kevent = undefined;
    const zero = c.timespec{ .sec = 0, .nsec = 0 };
    const n = c.kevent(self.queue, &events, 0, &events, events.len, &zero);
    if (n < 0) return error.Queue;
    if (final) return n != 0;
    if (n > self.count + 1) return true;
    for (events[0..@intCast(n)]) |event| {
        if (event.flags & c.EV.ERROR != 0 or event.fflags & c.NOTE.REVOKE != 0) return true;
        if (event.udata == self.count) continue; // Parent, all names checked below.
        if (event.udata > self.count) return true;
        self.dirty[event.udata] = true;
    }
    return false;
}

fn lookup(self: *Self, name: [:0]const u8) !?Stamp {
    self.metrics.metadata += 1;
    var st: c.Stat = undefined;
    const rc = c.fstatat(self.root, name.ptr, &st, c.AT.SYMLINK_NOFOLLOW);
    if (rc == 0) {
        self.metrics.stats += 1;
        return try Stamp.from(st);
    }
    if (c.errno(rc) == .NOENT) return null;
    return error.Lookup;
}

fn openChecked(self: *Self, name: [:0]const u8, before: Stamp) !c_int {
    self.metrics.opens += 1;
    const fd = c.openat(self.root, name.ptr, @bitCast(tree.confined));
    if (fd < 0) {
        if (c.errno(fd) == .NOENT) return error.Unstable;
        return error.Open;
    }
    errdefer tree.close(fd);
    self.peak_fds = @max(self.peak_fds, self.retained + 3);
    var opened: c.Stat = undefined;
    self.metrics.metadata += 1;
    self.metrics.stats += 1;
    if (c.fstat(fd, &opened) != 0 or !std.meta.eql(before, try Stamp.from(opened)))
        return error.Unstable;
    return fd;
}

// A missing exact spelling can still resolve on a case-insensitive volume.
// Never authorize reuse from an incomplete or ambiguous negative result.
fn snapshot(self: *Self, slots: []?Stamp) !void {
    if (self.mode != .bulk) return;
    try @import("AssemblyBulk.zig").scan(self.root, slots, &self.metrics);
    for (slots, 0..) |item, i| {
        if (item != null) continue;
        var buf: [32]u8 = undefined;
        if (try self.lookup(try nameAt(i, &buf)) != null) return error.Unstable;
    }
}

fn sample(self: *Self, i: usize, full: bool, slots: []const ?Stamp) !?Entry {
    var buf: [32]u8 = undefined;
    const name = try nameAt(i, &buf);
    const current = if (self.mode == .bulk) slots[i] else try self.lookup(name);
    const before = current orelse {
        if (self.fds[i] >= 0) {
            tree.close(self.fds[i]);
            self.retained -= 1;
            self.fds[i] = -1;
        }
        return null;
    };
    const old = self.baseline[i];
    // Directory events alone cannot identify an in-place edit. Compare
    // stamps including ctime on every pass, even after an empty drain.
    if (!full and !self.dirty[i] and old != null and std.meta.eql(before, old.?.stamp))
        return old;
    if (self.mode != .retained) {
        const fd = try self.openChecked(name, before);
        defer tree.close(fd);
        return try self.hashFile(fd, before);
    }
    if (self.fds[i] < 0 or old == null or
        before.inode != old.?.stamp.inode or before.dev != old.?.stamp.dev)
    {
        const fd = try self.openChecked(name, before);
        errdefer tree.close(fd);
        try tree.watchFd(self.queue, fd, i);
        if (self.fds[i] < 0) self.retained += 1;
        tree.close(self.fds[i]);
        self.fds[i] = fd;
    }
    return try self.hashFile(self.fds[i], before);
}

fn hashFile(self: *Self, fd: c_int, before: Stamp) !Entry {
    var bytes: [8193]u8 = undefined;
    const n = c.pread(fd, &bytes, bytes.len, 0);
    var st: c.Stat = undefined;
    self.metrics.metadata += 1;
    self.metrics.stats += 1;
    if (c.fstat(fd, &st) != 0 or n != before.size or
        !std.meta.eql(before, try Stamp.from(st))) return error.Unstable;
    var hash: Hash = undefined;
    const size: usize = @intCast(n);
    std.crypto.hash.sha2.Sha256.hash(bytes[0..size], &hash, .{});
    self.metrics.hashed += 1;
    self.metrics.bytes += size;
    return .{ .stamp = before, .hash = hash };
}

fn checkRoot(self: *Self) !void {
    self.metrics.metadata += 2;
    self.metrics.stats += 2;
    try tree.checkRootAt(self.root, self.path);
}

fn pass(self: *Self, barrier: bool) !u8 {
    try self.checkRoot();
    const full = self.queue < 0;
    if (full) {
        self.queue = c.kqueue();
        self.peak_fds = @max(self.peak_fds, 2);
        if (self.queue < 0) return error.Queue;
        try tree.watchFd(self.queue, self.root, self.count);
    }
    var stamps: [maximum]?Stamp = undefined;
    const slots = stamps[0..self.count];
    try self.snapshot(slots);
    var candidate: [maximum]?Entry = undefined;
    var mask: u8 = 0;
    self.changed = 0;
    for (0..self.count) |i| {
        candidate[i] = try self.sample(i, full, slots);
        const old = self.baseline[i];
        const new = candidate[i];
        if ((old == null) != (new == null) or
            (old != null and !std.mem.eql(u8, &old.?.hash, &new.?.hash)))
        {
            // Only the 96 additional graph units have individual notice bits.
            if (i >= names.len and i < names.len + 96)
                self.changed |= @as(u96, 1) << @intCast(i - names.len);
            mask |= switch (i) {
                0 => 1,
                1, 2 => 2,
                4 => 8,
                else => 4,
            };
        }
        if (barrier and i == 2) {
            try tree.send("race\n");
            if (try tree.next() != 'a') return error.Barrier;
        }
    }
    try self.snapshot(slots);
    for (candidate[0..self.count], 0..) |entry, i| {
        var buf: [32]u8 = undefined;
        const current = if (self.mode == .bulk) slots[i] else try self.lookup(try nameAt(i, &buf));
        const saved: ?Stamp = if (entry) |item| item.stamp else null;
        if (!std.meta.eql(current, saved)) return error.Unstable;
    }
    try self.checkRoot();
    if (try self.drain(true)) return error.Unstable;
    @memcpy(self.baseline[0..self.count], candidate[0..self.count]);
    return mask;
}

pub fn run(io: std.Io, path: [:0]const u8, count: usize, mode: Mode) !void {
    if (count < names.len or count > maximum) return error.InvalidCount;
    const root = c.openat(c.AT.FDCWD, path.ptr, .{ .DIRECTORY = true, .NOFOLLOW = true });
    if (root < 0) return error.Root;
    defer tree.close(root);
    var self = Self{ .root = root, .path = path, .count = count, .mode = mode };
    defer self.drop();
    for (0..512) |_| {
        const cmd = try tree.next();
        if (cmd == 'q') return;
        if (cmd != 's' and cmd != 'l' and cmd != 'r') return error.Command;
        const start = std.Io.Clock.cpu_process.now(io);
        self.metrics = .{};
        self.dirty = @splat(false);
        if (cmd == 'l' or (self.queue >= 0 and try self.drain(false))) self.drop();
        for (0..3) |attempt| {
            const full = self.queue < 0;
            const mask = self.pass(cmd == 'r' and attempt == 0) catch |err| {
                if (err != error.Unstable) return err;
                self.drop();
                continue;
            };
            if (mode != .retained) std.debug.assert(self.peak_fds <= 3);
            const watches = 1 + self.retained;
            const cpu = start.durationTo(std.Io.Clock.cpu_process.now(io)).toNanoseconds();
            const m = self.metrics;
            const metadata_bytes = m.stats * @sizeOf(c.Stat) + m.packed_bytes;
            var buf: [256]u8 = undefined;
            try tree.send(try std.fmt.bufPrint(&buf, "{d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
                mask,           @intFromBool(full), attempt,  watches, m.opens,
                m.metadata,     m.bytes,            m.hashed, cpu,     self.peak_fds,
                metadata_bytes, self.changed,
            }));
            break;
        } else return error.Unstable;
    }
    return error.CommandLimit;
}

test "unchanged assembly paths stay open and loss revalidates the baseline" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tree");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/a.s", .data = "old" });
    const path = try tmp.dir.realPathFileAlloc(io, "tree", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const root = c.openat(c.AT.FDCWD, path.ptr, .{ .DIRECTORY = true });
    try std.testing.expect(root >= 0);
    defer tree.close(root);
    var observer = Self{ .path = path, .root = root, .count = names.len };
    defer observer.drop();
    try std.testing.expectEqual(1, try observer.pass(false));
    const original = observer.fds[0];
    observer.metrics = .{};
    try std.testing.expectEqual(0, try observer.pass(false));
    try std.testing.expectEqual(original, observer.fds[0]);
    try std.testing.expectEqual(0, observer.metrics.opens);
    try std.testing.expectEqual(0, observer.metrics.bytes);

    try tmp.dir.writeFile(io, .{ .sub_path = "tree/temp", .data = "new" });
    try tmp.dir.rename("tree/temp", tmp.dir, "tree/a.s", io);
    try std.testing.expect(!try observer.drain(false));
    try std.testing.expectEqual(1, try observer.pass(false));
    try std.testing.expect(observer.fds[0] != original);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/value.h", .data = "header" });
    try std.testing.expect(try observer.drain(true));
    observer.drop();
    observer.metrics = .{};
    try std.testing.expectEqual(8, try observer.pass(false));
    try std.testing.expectEqual(9, observer.metrics.bytes);

    try tmp.dir.rename("tree", tmp.dir, "old", io);
    try tmp.dir.createDirPath(io, "tree");
    try std.testing.expectError(error.RootChanged, observer.pass(false));
}

test "assembly input cannot escape the anchored directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tree");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "hidden" });
    try tmp.dir.symLink(io, "../secret", "tree/a.s", .{});
    const path = try tmp.dir.realPathFileAlloc(io, "tree", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const root = c.openat(c.AT.FDCWD, path.ptr, .{ .DIRECTORY = true });
    try std.testing.expect(root >= 0);
    defer tree.close(root);
    var observer = Self{ .path = path, .root = root, .count = names.len };
    defer observer.drop();
    try std.testing.expectError(error.InvalidFile, observer.pass(false));
    try std.testing.expectEqual(0, observer.metrics.bytes);
}

test "directory modes bound live descriptors and rehash unchanged paths after loss" {
    try checkDirectory(false);
    try checkDirectory(true);
}

fn checkDirectory(bulk: bool) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tree");
    const path = try tmp.dir.realPathFileAlloc(io, "tree", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const root = c.openat(c.AT.FDCWD, path.ptr, .{ .DIRECTORY = true });
    try std.testing.expect(root >= 0);
    defer tree.close(root);
    var observer = Self{ .path = path, .root = root, .count = maximum, .mode = if (bulk) .bulk else .directory };
    defer observer.drop();
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/a.s", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/extra1019.s", .data = "far" });
    try std.testing.expectEqual(5, try observer.pass(false));
    try std.testing.expectEqual(0, observer.retained);
    try std.testing.expectEqual(3, observer.peak_fds);
    observer.metrics = .{};
    try std.testing.expectEqual(0, try observer.pass(false));
    try std.testing.expectEqual(0, observer.metrics.opens);
    observer.drop();
    try std.testing.expectEqual(0, try observer.pass(false));
    try std.testing.expectEqual(6, observer.metrics.bytes);
    try tmp.dir.deleteFile(io, "tree/extra1019.s");
    try std.testing.expect(!try observer.drain(false));
    try std.testing.expectEqual(4, try observer.pass(false));
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/extra1019.s", .data = "new" });
    try std.testing.expect(try observer.drain(true));
    observer.drop();
    try std.testing.expectEqual(4, try observer.pass(false));
    try std.testing.expectEqual(3, observer.peak_fds);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/extra95.s", .data = "last" });
    try std.testing.expect(!try observer.drain(false));
    try std.testing.expectEqual(4, try observer.pass(false));
    try std.testing.expectEqual(@as(u96, 1) << 95, observer.changed);
    try std.testing.expectEqual(0, try observer.pass(false));
    try std.testing.expectEqual(0, observer.changed);
    try tmp.dir.rename("tree", tmp.dir, "old", io);
    try tmp.dir.createDirPath(io, "tree");
    try std.testing.expectError(error.RootChanged, observer.pass(false));
}
