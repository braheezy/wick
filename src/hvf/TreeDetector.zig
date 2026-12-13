// macOS 27.2 SDK sys/event.h, sys/attr.h, sys/fcntl.h. A single owner
// drains the queue at edit boundaries. No watcher thread borrows the tree.
const Self = @This();
const std = @import("std");
const c = std.c;
const sdk = @import("hvf");
const max_groups = 384;
const parts = 12;
const max_files = max_groups * parts;
const Mode = enum { scan, vnode, directory };
const confined: u32 = sdk.O_NOFOLLOW_ANY | sdk.O_RESOLVE_BENEATH |
    sdk.O_NONBLOCK | sdk.O_CLOEXEC | sdk.O_NOCTTY;
const attributes: u32 = sdk.ATTR_CMN_RETURNED_ATTRS | sdk.ATTR_CMN_NAME |
    sdk.ATTR_CMN_CHGTIME | sdk.ATTR_CMN_FILEID;
const Stamp = struct { inode: u64, seconds: i64, nanos: i64 };
const Slot = struct {
    stamp: ?Stamp = null,
    digest: ?[32]u8 = null,
    fd: c_int = -1,
};
const Result = struct {
    ids: [8]usize = undefined,
    count: usize = 0,
    hashed: usize = 0,
    metadata: usize = 0,
    dirty: usize = 0,
    full: bool = false,

    fn change(self: *Result, id: usize) void {
        if (self.count == self.ids.len) {
            self.full = true;
            return;
        }
        self.ids[self.count] = id;
        self.count += 1;
    }
};

path: [:0]const u8,
groups: usize,
mode: Mode,
root: c_int = -1,
queue: c_int = -1,
directories: [max_groups]c_int = @splat(-1),
slots: [max_files]Slot = @splat(.{}),
retained: usize = 0,
ready: bool = false,

comptime {
    std.debug.assert(@sizeOf(sdk.attribute_set_t) == 20);
    std.debug.assert(@sizeOf(sdk.attrreference_t) == 8);
    std.debug.assert(@sizeOf(c.timespec) == 16);
}

fn integer(comptime T: type, data: []const u8) T {
    return std.mem.readInt(T, data[0..@sizeOf(T)], .little);
}

// getattrlistbulk(2) returns four-byte packed attributes in bit order,
// except the returned attribute set always precedes the name reference.
fn decode(data: []const u8, stamps: *[parts]?Stamp) !usize {
    if (data.len < 56) return error.ShortRecord;
    const len = integer(u32, data);
    if (len < 56 or len > data.len or integer(u32, data[4..]) != attributes)
        return error.InvalidRecord;
    const offset = integer(i32, data[24..]);
    const size = integer(u32, data[28..]);
    if (offset < 32 or size < 6) return error.InvalidName;
    const start = 24 + @as(usize, @intCast(offset));
    if (start > len or size > len - start) return error.InvalidName;
    const name = data[start..][0..size];
    if (name[size - 1] != 0 or !std.mem.startsWith(u8, name, "part"))
        return error.InvalidName;
    const digits = name[4 .. size - 1];
    if (digits.len > 2 or (digits.len == 2 and digits[0] == '0')) return error.InvalidName;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidName;
    const index = try std.fmt.parseInt(u8, digits, 10);
    if (index >= parts or stamps[index] != null) return error.InvalidName;
    stamps[index] = .{
        .seconds = integer(i64, data[32..]),
        .nanos = integer(i64, data[40..]),
        .inode = integer(u64, data[48..]),
    };
    return len;
}

fn bulk(fd: c_int, result: *Result) ![parts]?Stamp {
    if (c.lseek(fd, 0, c.SEEK.SET) != 0) return error.Rewind;
    var attrs = sdk.struct_attrlist{
        .bitmapcount = sdk.ATTR_BIT_MAP_COUNT,
        .commonattr = attributes,
    };
    var stamps: [parts]?Stamp = @splat(null);
    var buffer: [4096]u8 align(8) = undefined;
    for (0..parts + 1) |_| {
        result.metadata += 1;
        const count = sdk.getattrlistbulk(fd, &attrs, &buffer, buffer.len, 0);
        if (count < 0 or count > parts) return error.InvalidDirectory;
        if (count == 0) return stamps;
        var used: usize = 0;
        for (0..@intCast(count)) |_| used += try decode(buffer[used..], &stamps);
        // The fixture has exactly twelve possible names. Once all twelve
        // distinct slots are present, an EOF query cannot change the index.
        if (count == parts) return stamps;
    }
    return error.DirectoryOverflow;
}

fn close(fd: c_int) void {
    if (fd >= 0 and c.close(fd) != 0) std.log.err("watch close failed", .{});
}

fn clear(self: *Self) void {
    close(self.queue);
    self.queue = -1;
    for (self.directories[0..self.groups]) |*fd| {
        close(fd.*);
        fd.* = -1;
    }
    for (self.slots[0 .. self.groups * parts]) |*slot| {
        close(slot.fd);
        slot.fd = -1;
    }
    self.retained = 0;
    self.ready = false;
}

fn watch(self: *Self, fd: c_int, id: usize) !void {
    const change = [_]c.Kevent{.{
        .ident = @intCast(fd),
        .filter = c.EVFILT.VNODE,
        .flags = c.EV.ADD | c.EV.CLEAR,
        .fflags = c.NOTE.WRITE | c.NOTE.ATTRIB | c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.REVOKE,
        .data = 0,
        .udata = id,
    }};
    var unused: [1]c.Kevent = undefined;
    if (c.kevent(self.queue, &change, 1, &unused, 0, null) != 0) return error.Watch;
}

const Dirty = std.bit_set.Static(max_groups);
fn drain(self: *Self, dirty: *Dirty) !bool {
    if (self.queue < 0) return false;
    var events: [64]c.Kevent = undefined;
    const zero = c.timespec{ .sec = 0, .nsec = 0 };
    const n = c.kevent(self.queue, &events, 0, &events, events.len, &zero);
    if (n < 0) return error.Queue;
    if (n == events.len) return true;
    for (events[0..@intCast(n)]) |event| {
        if (event.flags & c.EV.ERROR != 0 or event.fflags & c.NOTE.REVOKE != 0) return true;
        if (event.udata >= max_files) {
            if (event.fflags & (c.NOTE.RENAME | c.NOTE.DELETE) != 0) return true;
            if (event.udata - max_files >= self.groups) return true;
            dirty.set(event.udata - max_files);
        } else {
            if (event.udata / parts >= self.groups) return true;
            dirty.set(event.udata / parts);
        }
    }
    return false;
}

fn initialize(self: *Self) !void {
    if (self.mode == .scan) return;
    self.queue = c.kqueue();
    if (self.queue < 0) return error.Queue;
    for (0..self.groups) |group| {
        var path: [32]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&path, "pkg{d}", .{group}, 0);
        const fd = c.openat(self.root, name.ptr, @bitCast(confined | sdk.O_DIRECTORY));
        if (fd < 0) return error.Directory;
        self.directories[group] = fd;
        try self.watch(fd, max_files + group);
        self.retained += 1;
    }
}

fn inspect(self: *Self, id: usize, result: *Result) !void {
    const slot = &self.slots[id];
    var path: [48]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(
        &path,
        "pkg{d}/part{d}",
        .{ id / parts, id % parts },
        0,
    );
    const fd = c.openat(self.root, name.ptr, @bitCast(confined));
    var keep = false;
    defer if (!keep) close(fd);
    var digest: ?[32]u8 = null;
    if (fd < 0) {
        if (c.errno(fd) != .NOENT) return error.Open;
    } else {
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0 or !c.S.ISREG(stat.mode)) return error.InvalidFile;
        var bytes: [129]u8 = undefined;
        if (c.pread(fd, &bytes, bytes.len, 0) != 128) return error.InvalidLength;
        result.hashed += 1;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[0..128], &hash, .{});
        digest = hash;
        slot.stamp = stamp(stat);
        if (self.mode == .vnode) {
            try self.watch(fd, id);
            keep = true;
            self.retained += 1;
        }
    }
    if (slot.fd >= 0) {
        close(slot.fd);
        self.retained -= 1;
    }
    slot.fd = if (keep) fd else -1;
    if (digest == null) slot.stamp = null;
    if (!std.meta.eql(digest, slot.digest)) result.change(id);
    slot.digest = digest;
}

fn stamp(stat: c.Stat) Stamp {
    return .{ .inode = stat.ino, .seconds = stat.ctimespec.sec, .nanos = stat.ctimespec.nsec };
}

fn checkRoot(self: *Self) !void {
    var pinned: c.Stat = undefined;
    var current: c.Stat = undefined;
    if (c.fstat(self.root, &pinned) != 0) return error.RootChanged;
    if (c.fstatat(c.AT.FDCWD, self.path.ptr, &current, c.AT.SYMLINK_NOFOLLOW) != 0)
        return error.RootChanged;
    if (current.dev != pinned.dev or current.ino != pinned.ino) return error.RootChanged;
}

fn pass(self: *Self, dirty: Dirty, result: *Result, race: bool) !void {
    for (0..self.groups) |group| {
        const invalid = !self.ready or dirty.isSet(group) or self.mode == .scan;
        if (invalid) result.dirty += 1;
        const stamps = if (!invalid and self.mode == .directory)
            try bulk(self.directories[group], result)
        else
            undefined;
        for (0..parts) |part| {
            const id = group * parts + part;
            const slot = &self.slots[id];
            if (!invalid) {
                if (self.mode == .directory) {
                    if (std.meta.eql(slot.stamp, stamps[part])) continue;
                } else {
                    if (slot.fd < 0) continue;
                    var stat: c.Stat = undefined;
                    result.metadata += 1;
                    if (c.fstat(slot.fd, &stat) != 0) return error.Stat;
                    if (std.meta.eql(slot.stamp, stamp(stat))) continue;
                }
            }
            try self.inspect(id, result);
        }
        if (race and group == 0) {
            try send("race\n");
            if (try next() != 'a') return error.Cancelled;
        }
    }
}

fn reconcile(self: *Self, command: u8) !Result {
    errdefer self.clear();
    try self.checkRoot();
    var dirty = Dirty.empty;
    if (command == 'l' or try self.drain(&dirty)) self.clear();
    var result = Result{};
    for (0..3) |attempt| {
        if (!self.ready) {
            result.full = true;
            try self.initialize();
        }
        try self.pass(dirty, &result, command == 'r' and attempt == 0);
        try self.checkRoot();
        var late = Dirty.empty;
        // An unwatched scan needs the writer's explicit invalidation.
        // Watch modes must independently observe the late atomic save.
        const invalidated = self.mode == .scan and command == 'r' and attempt == 0;
        if (try self.drain(&late) or late.count() != 0 or invalidated) {
            self.clear();
            continue;
        }
        self.ready = true;
        return result;
    }
    return error.Unstable;
}

fn next() !u8 {
    var byte: [1]u8 = undefined;
    const n = c.read(0, &byte, 1);
    if (n == 0) return 'q';
    if (n != 1) return error.Input;
    return byte[0];
}

fn send(text: []const u8) !void {
    if (c.write(1, text.ptr, text.len) != text.len) return error.Output;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Arguments;
    const groups = try std.fmt.parseInt(usize, args[2], 10);
    if (groups == 0 or groups > max_groups) return error.InvalidGroups;
    const self = try init.arena.allocator().create(Self);
    self.* = .{
        .groups = groups,
        .path = args[1],
        .mode = std.meta.stringToEnum(Mode, args[3]) orelse return error.Mode,
    };
    self.root = c.openat(c.AT.FDCWD, self.path.ptr, .{ .DIRECTORY = true, .NOFOLLOW = true });
    if (self.root < 0) return error.Root;
    defer close(self.root);
    defer self.clear();
    for (0..512) |_| {
        const cmd = try next();
        if (cmd == 'q') return;
        if (cmd != 's' and cmd != 'l' and cmd != 'r') return error.Command;
        const start = std.Io.Clock.cpu_process.now(init.io);
        const result = try self.reconcile(cmd);
        const cpu = start.durationTo(std.Io.Clock.cpu_process.now(init.io)).toNanoseconds();
        var usage: c.rusage = undefined;
        if (c.getrusage(0, &usage) != 0) return error.Rusage;
        var buf: [512]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{d} {d} {d} {d} {d} {d} {d}", .{
            cpu,          usage.maxrss,              self.retained, result.metadata, result.hashed,
            result.dirty, @intFromBool(result.full),
        });
        try send(line);
        if (!result.full) for (result.ids[0..result.count]) |id| {
            try send(try std.fmt.bufPrint(&buf, " {d}", .{id}));
        };
        try send("\n");
    }
    return error.CommandLimit;
}

test "bulk records require a bounded name and a unique fixture index" {
    // Independent packed fixture from the attribute order in sys/attr.h.
    var row: [64]u8 = @splat(0);
    row[0] = 64;
    row[4..8].* = .{ 1, 8, 0, 130 };
    row[24] = 32;
    row[28] = 7;
    row[32] = 12;
    row[40] = 34;
    row[48] = 56;
    row[56..63].* = "part11\x00".*;
    var stamps: [parts]?Stamp = @splat(null);
    try std.testing.expectEqual(64, try decode(&row, &stamps));
    const expected = Stamp{ .inode = 56, .seconds = 12, .nanos = 34 };
    try std.testing.expectEqualDeep(expected, stamps[11].?);
    try std.testing.expectError(error.InvalidName, decode(&row, &stamps));
    try std.testing.expectError(error.InvalidRecord, decode(row[0..60], &stamps));
    row[27] = 255;
    try std.testing.expectError(error.InvalidName, decode(&row, &stamps));
    row[27] = 0;
    row[28] = 255;
    try std.testing.expectError(error.InvalidName, decode(&row, &stamps));
}

test "directory metadata catches same-length writes and loss rebuilds subscriptions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tree/pkg0");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/pkg0/part0", .data = &@as([128]u8, @splat(1)) });
    const path = try tmp.dir.realPathFileAlloc(io, "tree", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const tree = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(tree);
    tree.* = .{ .path = path, .groups = 1, .mode = .directory };
    tree.root = c.openat(c.AT.FDCWD, path.ptr, .{ .DIRECTORY = true });
    try std.testing.expect(tree.root >= 0);
    defer close(tree.root);
    defer tree.clear();
    try std.testing.expect((try tree.reconcile('s')).full);
    try std.testing.expectEqual(1, tree.retained);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/pkg0/part0", .data = &@as([128]u8, @splat(2)) });
    const changed = try tree.reconcile('s');
    try std.testing.expectEqual(1, changed.count);
    try std.testing.expectEqual(0, changed.ids[0]);
    try std.testing.expect((try tree.reconcile('l')).full);
    try tmp.dir.rename("tree", tmp.dir, "old", io);
    try tmp.dir.createDirPath(io, "tree");
    try std.testing.expectError(error.RootChanged, tree.reconcile('s'));
}

test "failed watch setup and symlink escape cannot publish a baseline" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tree/pkg0");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = &@as([128]u8, @splat(0)) });
    try tmp.dir.symLink(io, "../../secret", "tree/pkg0/part0", .{});
    const path = try tmp.dir.realPathFileAlloc(io, "tree", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const tree = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(tree);
    tree.* = .{ .path = path, .groups = 2, .mode = .directory };
    tree.root = c.openat(c.AT.FDCWD, path.ptr, .{ .DIRECTORY = true });
    try std.testing.expect(tree.root >= 0);
    defer close(tree.root);
    defer tree.clear();
    try std.testing.expectError(error.Directory, tree.reconcile('s'));
    tree.clear();
    try std.testing.expectEqual(0, tree.retained);
    tree.groups = 1;
    try std.testing.expectError(error.Open, tree.reconcile('s'));
    try std.testing.expect(!tree.ready);
}
