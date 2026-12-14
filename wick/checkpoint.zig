// Wick WB01. Magic, SHA-256 of the remaining bytes, then records sorted
// by ASCII-folded path. u8 name size, name, u32 LE file size (all ones
// for a directory), file bytes. End of input terminates the generation.
const std = @import("std");
const Io = std.Io;
const wire = @import("replica.zig");
pub const allocator = std.heap.page_allocator;
pub const limit = 36 + wire.total_max + wire.max_entries * (256 + 4);
pub const Buffer = [limit + 1]u8;
pub const options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
pub const incoming = "wick-checkpoint";
pub const outgoing = "guest";
pub const identity = "wick-owner";

// macOS 27.2 SDK sys/fcntl.h. Reopen from the pinned root so a
// directory moved out of the grant cannot authorize a source read.
pub fn confined(root: Io.Dir, path: []const u8, directory: bool) !c_int {
    var buf: [256]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0);
    var flags = @import("Workspace.zig").confined;
    if (directory) flags |= @import("c").O_DIRECTORY;
    const fd = std.c.openat(root.handle, name.ptr, @bitCast(flags));
    if (fd < 0) return error.HostChanged;
    return fd;
}

pub fn openHost(root: Io.Dir, path: []const u8) !Io.File {
    return .{
        .handle = try confined(root, path, false),
        .flags = .{ .nonblocking = true },
    };
}

pub const Item = struct {
    path: []const u8,
    bytes: ?[]const u8,

    fn less(_: void, a: Item, b: Item) bool {
        return std.ascii.orderIgnoreCase(a.path, b.path) == .lt;
    }
};

pub const Tree = struct {
    entries: [wire.max_entries]Item = undefined,
    count: usize = 0,
    total: usize = 0,

    pub fn items(self: *const Tree) []const Item {
        return self.entries[0..self.count];
    }

    pub fn find(self: *const Tree, path: []const u8) ?Item {
        var low: usize = 0;
        var high = self.count;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const item = self.entries[mid];
            switch (std.ascii.orderIgnoreCase(item.path, path)) {
                .lt => low = mid + 1,
                .gt => high = mid,
                .eq => return item,
            }
        }
        return null;
    }

    pub fn add(self: *Tree, item: Item) !void {
        try wire.validate(item.path);
        for (item.path) |ch| {
            if (ch < 32 or ch > 126 or ch == ':') return error.UnsupportedPath;
        }
        if (self.count == self.entries.len) return error.WorkspaceFull;
        if (item.bytes) |bytes| {
            if (bytes.len > wire.file_max or bytes.len > wire.total_max - self.total)
                return error.WorkspaceFull;
            self.total += bytes.len;
        }
        self.entries[self.count] = item;
        self.count += 1;
    }

    pub fn validate(self: *const Tree) !void {
        for (self.items(), 0..) |item, i| {
            if (i > 0 and !Item.less({}, self.entries[i - 1], item)) return error.CaseCollision;
            if (std.fs.path.dirnamePosix(item.path)) |path| {
                const parent = self.find(path) orelse return error.MissingParent;
                if (parent.bytes != null or !std.mem.eql(u8, path, parent.path))
                    return error.InvalidParent;
            }
        }
    }

    pub fn encode(self: *const Tree, buf: *Buffer) ![]const u8 {
        try self.validate();
        buf[0..4].* = "WB01".*;
        var pos: usize = 36;
        for (self.items()) |item| {
            buf[pos] = @intCast(item.path.len);
            pos += 1;
            @memcpy(buf[pos..][0..item.path.len], item.path);
            pos += item.path.len;
            const size: u32 = if (item.bytes) |b| @intCast(b.len) else 0xffffffff;
            std.mem.writeInt(u32, buf[pos..][0..4], size, .little);
            pos += 4;
            if (item.bytes) |b| {
                @memcpy(buf[pos..][0..b.len], b);
                pos += b.len;
            }
        }
        std.debug.assert(pos <= limit);
        buf[4..36].* = wire.hash(buf[36..pos]);
        return buf[0..pos];
    }

    pub fn decode(self: *Tree, bytes: []const u8) !void {
        self.* = .{};
        if (bytes.len < 36 or bytes.len > limit or !std.mem.eql(u8, bytes[0..4], "WB01"))
            return error.BadCheckpoint;
        var rest = bytes[36..];
        if (!std.mem.eql(u8, bytes[4..36], &wire.hash(rest))) return error.BadChecksum;
        while (rest.len > 0) {
            const end = 1 + @as(usize, rest[0]);
            if (rest.len < end + 4) return error.BadCheckpoint;
            const path = rest[1..end];
            const size = std.mem.readInt(u32, rest[end..][0..4], .little);
            rest = rest[end + 4 ..];
            const dir = size == 0xffffffff;
            if (!dir and size > rest.len) return error.BadCheckpoint;
            try self.add(.{ .path = path, .bytes = if (dir) null else rest[0..size] });
            if (!dir) rest = rest[size..];
        }
        try self.validate();
    }

    pub fn scan(self: *Tree, io: Io, root: Io.Dir, storage: *Buffer) !void {
        self.* = .{};
        const dir = try root.openDir(io, ".", options);
        defer dir.close(io);
        var remaining: []u8 = storage;
        try self.walk(io, root, dir, "", &remaining);
        std.mem.sort(Item, self.entries[0..self.count], {}, Item.less);
        try self.validate();
    }

    // Recursion is bounded by wire.validate before opening a child.
    fn walk(
        self: *Tree,
        io: Io,
        root: Io.Dir,
        dir: Io.Dir,
        prefix: []const u8,
        storage: *[]u8,
    ) !void {
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (self.count == wire.max_entries) return error.WorkspaceFull;
            const path = try std.fmt.bufPrint(storage.*[0..255], "{s}{s}{s}", .{
                prefix, if (prefix.len == 0) "" else "/", entry.name,
            });
            storage.* = storage.*[path.len..];
            try wire.validate(path);
            switch (entry.kind) {
                .directory => {
                    try self.add(.{ .path = path, .bytes = null });
                    const child = if (@import("builtin").os.tag == .macos)
                        Io.Dir{ .handle = try confined(root, path, true) }
                    else
                        try dir.openDir(io, entry.name, options);
                    defer child.close(io);
                    try self.walk(io, root, child, path, storage);
                },
                .file => {
                    const file = if (@import("builtin").os.tag == .macos)
                        try openHost(root, path)
                    else
                        try dir.openFile(io, entry.name, .{ .follow_symlinks = false });
                    defer file.close(io);
                    const stat = try file.stat(io);
                    if (stat.kind != .file or stat.nlink != 1) return error.UnsupportedEntry;
                    const cap = @min(wire.file_max, wire.total_max - self.total);
                    const n = try file.readPositionalAll(io, storage.*[0 .. cap + 1], 0);
                    if (n != stat.size) return error.WorkspaceChanging;
                    try self.add(.{ .path = path, .bytes = storage.*[0..n] });
                    storage.* = storage.*[n..];
                },
                else => return error.UnsupportedEntry,
            }
        }
    }
};

pub fn same(a: ?Item, b: ?Item) bool {
    if (a == null or b == null) return a == null and b == null;
    if (a.?.bytes == null or b.?.bytes == null)
        return a.?.bytes == null and b.?.bytes == null;
    return std.mem.eql(u8, a.?.bytes.?, b.?.bytes.?);
}

pub const Conflict = struct {
    path: [255]u8 = undefined,
    len: usize = 0,

    pub fn record(self: *Conflict, path: []const u8) void {
        @memcpy(self.path[0..path.len], path);
        self.len = path.len;
    }
};

// No endpoint changes until every path has a decision. A rename is a
// delete and a create, so an edit of the old name stops both operations.
pub fn merge(trees: [3]*const Tree, target: *Tree, conflict: *Conflict) !void {
    target.* = .{};
    var cursor: [3]usize = @splat(0);
    for (0..3 * wire.max_entries + 1) |_| {
        var first: ?Item = null;
        for (trees, cursor) |tree, pos| {
            if (pos == tree.count) continue;
            const next = tree.entries[pos];
            if (first == null or Item.less({}, next, first.?)) first = next;
        }
        const key = first orelse return target.validate();
        conflict.record(key.path);
        var entries: [3]?Item = @splat(null);
        for (trees, &cursor, &entries) |tree, *pos, *item| {
            if (pos.* == tree.count) continue;
            const next = tree.entries[pos.*];
            if (!std.ascii.eqlIgnoreCase(next.path, key.path)) continue;
            if (!std.mem.eql(u8, next.path, key.path)) return error.CaseCollision;
            item.* = next;
            pos.* += 1;
        }
        const base, const host, const guest = entries;
        const result = if (same(host, guest) or same(base, guest)) host else if (same(base, host))
            guest
        else
            return error.WorkspaceConflict;
        if (result) |item| try target.add(item);
    }
    unreachable;
}

test "WB01 verifies lengths, checksums, case, traversal and sorted parents" {
    const t = std.testing;
    const buf = try t.allocator.create(Buffer);
    defer t.allocator.destroy(buf);
    var tree = Tree{};
    try tree.add(.{ .path = "dir", .bytes = null });
    try tree.add(.{ .path = "dir/leaf", .bytes = "a\x00b" });
    const bytes = try tree.encode(buf);
    var decoded = Tree{};
    try decoded.decode(bytes);
    try t.expectEqualStrings("a\x00b", decoded.find("dir/leaf").?.bytes.?);
    for (0..bytes.len) |i| {
        if (decoded.decode(bytes[0..i])) |_| return error.AcceptedTruncation else |_| {}
    }
    buf[bytes.len - 1] ^= 1;
    try t.expectError(error.BadChecksum, decoded.decode(bytes));
    buf[36] = 255;
    buf[4..36].* = wire.hash(bytes[36..]);
    try t.expectError(error.BadCheckpoint, decoded.decode(bytes));
    try t.expectError(error.BadPath, tree.add(.{ .path = "../outside", .bytes = "" }));
    try tree.add(.{ .path = "DIR/Leaf", .bytes = "other" });
    try t.expectError(error.CaseCollision, tree.validate());
    tree = .{};
    try tree.add(.{ .path = "missing/child", .bytes = "data" });
    try t.expectError(error.MissingParent, tree.validate());
}

test "three way merge treats divergent deletes and edits as conflicts" {
    const t = std.testing;
    const trees = try t.allocator.create([4]Tree);
    defer t.allocator.destroy(trees);
    const values = [_]?[]const u8{ null, "", "one", "two" };
    var conflict = Conflict{};
    for (values, 0..) |a, i| {
        for (values, 0..) |b, j| {
            for (values, 0..) |c, k| {
                for (trees[0..3], [_]?[]const u8{ a, b, c }) |*tree, value| {
                    tree.* = .{};
                    if (value) |data| try tree.add(.{ .path = "file", .bytes = data });
                }
                const result = merge(.{ &trees[0], &trees[1], &trees[2] }, &trees[3], &conflict);
                if (i != j and i != k and j != k) {
                    try t.expectError(error.WorkspaceConflict, result);
                    try t.expectEqualStrings("file", conflict.path[0..conflict.len]);
                } else {
                    try result;
                    const expected = if (i == j) c else b;
                    if (expected) |data| {
                        try t.expectEqualStrings(data, trees[3].find("file").?.bytes.?);
                    } else try t.expectEqual(0, trees[3].count);
                }
            }
        }
    }
}
