// Wick workspace manifest v1. A SHA-256 of the body identifies a complete
// generation. The body is WR01 followed by bytewise sorted records:
// name length u8, kind u8 (0 directory, 1 file), relative name, file SHA-256.
const std = @import("std");
pub const name = "wick-workspace";
pub const magic = "WR01";
pub const max_entries = 96 * (48 + 1); // 96 directories with 48 files each.
pub const depth_max = 16;
pub const file_max = 4 * 1024 * 1024;
pub const total_max = 16 * 1024 * 1024;
pub const Digest = [32]u8;
pub const manifest_max = manifestMax(max_entries);

pub fn manifestMax(comptime capacity: usize) usize {
    return magic.len + capacity * (2 + 255 + @sizeOf(Digest));
}

pub fn hash(data: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &result, .{});
    return result;
}

pub fn validate(path: []const u8) !void {
    if (path.len > 255 or std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    for (0..depth_max) |_| {
        const part = parts.next() orelse return;
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return error.BadPath;
    }
    if (parts.next() != null) return error.BadPath;
}

pub const Entry = struct {
    path: []const u8,
    digest: ?Digest,

    pub fn less(_: void, a: Entry, b: Entry) bool {
        return std.mem.order(u8, a.path, b.path) == .lt;
    }
};

pub const Index = IndexFor(max_entries);

pub fn IndexFor(comptime capacity: usize) type {
    return struct {
        entries: [capacity]Entry = undefined,
        count: usize = 0,

        pub fn items(self: *const @This()) []const Entry {
            return self.entries[0..self.count];
        }

        pub fn find(self: *const @This(), path: []const u8) ?Entry {
            const slot = self.position(path) orelse return null;
            return self.entries[slot];
        }

        pub fn position(self: *const @This(), path: []const u8) ?usize {
            var low: usize = 0;
            var high = self.count;
            while (low < high) {
                const mid = low + (high - low) / 2;
                const item = self.entries[mid];
                switch (std.mem.order(u8, path, item.path)) {
                    .eq => return mid,
                    .lt => high = mid,
                    .gt => low = mid + 1,
                }
            }
            return null;
        }

        pub fn add(self: *@This(), entry: Entry) !void {
            if (self.count == capacity) return error.WorkspaceFull;
            try validate(entry.path);
            if (self.count != 0 and !Entry.less({}, self.entries[self.count - 1], entry))
                return error.Unsorted;
            if (std.fs.path.dirname(entry.path)) |parent| {
                const directory = self.find(parent) orelse return error.MissingParent;
                if (directory.digest != null) return error.MissingParent;
            }
            self.entries[self.count] = entry;
            self.count += 1;
        }

        pub fn decode(self: *@This(), bytes: []const u8) !void {
            self.count = 0;
            if (!std.mem.startsWith(u8, bytes, magic)) return error.BadManifest;
            var rest = bytes[magic.len..];
            while (rest.len != 0) {
                if (rest.len < 2 or rest[1] > 1) return error.BadManifest;
                const end = 2 + @as(usize, rest[0]);
                const file = rest[1] == 1;
                const next = end + @as(usize, if (file) 32 else 0);
                if (rest.len < next) return error.BadManifest;
                try self.add(.{
                    .path = rest[2..end],
                    .digest = if (file) rest[end..][0..32].* else null,
                });
                rest = rest[next..];
            }
        }
    };
}

pub const Offsets = [max_entries]usize;

pub fn encode(index: *Index, buf: *[manifest_max]u8, offsets: *Offsets) ![]const u8 {
    return encodeFor(max_entries, index, buf, offsets);
}

pub fn encodeFor(
    comptime capacity: usize,
    index: *IndexFor(capacity),
    buf: []u8,
    offsets: *[capacity]usize,
) ![]const u8 {
    // Validate against the already sorted prefix in place. Avoid a second
    // large index on the preparation worker's stack.
    const entries = index.entries[0..index.count];
    std.mem.sort(Entry, entries, {}, Entry.less);
    index.count = 0;
    if (buf.len < magic.len) return error.WorkspaceFull;
    @memcpy(buf[0..magic.len], magic);
    var pos: usize = magic.len;
    for (entries) |item| {
        try index.add(item);
        const record_len = 2 + item.path.len + @as(usize, if (item.digest == null) 0 else 32);
        if (record_len > buf.len - pos) return error.WorkspaceFull;
        buf[pos] = @intCast(item.path.len);
        buf[pos + 1] = @intFromBool(item.digest != null);
        pos += 2;
        @memcpy(buf[pos..][0..item.path.len], item.path);
        pos += item.path.len;
        if (item.digest) |digest| {
            offsets[index.count - 1] = pos;
            @memcpy(buf[pos..][0..32], &digest);
            pos += 32;
        }
    }
    return buf[0..pos];
}

test "workspace v1 fixture requires sorted confined paths with explicit parents" {
    const t = std.testing;
    var index = Index{};
    const fixture = "WR01\x01\x00a\x03\x01a/b" ++ @as(Digest, @splat(7));
    try index.decode(fixture);
    try t.expectEqual(2, index.count);
    const buf = try t.allocator.create([manifest_max]u8);
    defer t.allocator.destroy(buf);
    var offsets: Offsets = undefined;
    try t.expectEqualSlices(u8, fixture, try encode(&index, buf, &offsets));
    try t.expectEqual(fixture.len - 32, offsets[1]);
    try t.expectError(error.BadManifest, index.decode(fixture[0 .. fixture.len - 1]));
    try t.expectError(error.Unsorted, index.decode("WR01\x01\x00a\x01\x00a"));
    try t.expectError(error.MissingParent, index.decode("WR01\x03\x00a/b"));
    for ([_][]const u8{ "/a", "..", "a//b", "a/../b", "a/.", "a\x00" }) |path|
        try t.expectError(error.BadPath, validate(path));
}

// Bit positions in remove refer to the prior index. Keep refers to the
// incoming index. Replacements of regular files use atomic rename.
pub const Delta = DeltaFor(max_entries);

pub fn DeltaFor(comptime capacity: usize) type {
    return struct {
        remove: std.StaticBitSet(capacity) = .empty,
        keep: std.StaticBitSet(capacity) = .empty,
    };
}

pub fn diff(old: []const Entry, next: []const Entry) Delta {
    return diffFor(max_entries, old, next);
}

pub fn diffFor(comptime capacity: usize, old: []const Entry, next: []const Entry) DeltaFor(capacity) {
    std.debug.assert(old.len <= capacity and next.len <= capacity);
    var delta = DeltaFor(capacity){};
    var j: usize = 0;
    for (old, 0..) |prior, i| {
        while (j < next.len and Entry.less({}, next[j], prior)) j += 1;
        if (j == next.len or !std.mem.eql(u8, prior.path, next[j].path) or
            (prior.digest == null) != (next[j].digest == null))
        {
            delta.remove.set(i);
        } else if (std.meta.eql(prior.digest, next[j].digest)) {
            delta.keep.set(j);
        }
    }
    return delta;
}

test "sorted diff preserves unchanged files and distinguishes replacements from removals" {
    const t = std.testing;
    const old = [_]Entry{
        .{ .path = "a", .digest = hash("old") },
        .{ .path = "b", .digest = null },
        .{ .path = "b/c", .digest = hash("gone") },
        .{ .path = "d", .digest = hash("same") },
        .{ .path = "e", .digest = hash("gone") },
    };
    const next = [_]Entry{
        .{ .path = "a", .digest = hash("new") },
        .{ .path = "b", .digest = hash("file") },
        .{ .path = "c", .digest = null },
        .{ .path = "c/new", .digest = hash("added") },
        .{ .path = "d", .digest = hash("same") },
    };
    const result = diff(&old, &next);
    try t.expectEqual(3, result.remove.count());
    for ([_]usize{ 1, 2, 4 }) |i| try t.expect(result.remove.isSet(i));
    try t.expectEqual(1, result.keep.count());
    try t.expect(result.keep.isSet(4));
    try t.expectEqual(old.len, diff(&old, &.{}).remove.count());
    try t.expectEqual(0, diff(&.{}, &next).keep.count());
}

test "capacity-specific WR01 codec enforces the receiving index limit" {
    const t = std.testing;
    var sender = IndexFor(2){};
    try sender.add(.{ .path = "a", .digest = null });
    try sender.add(.{ .path = "a/f", .digest = hash("file") });
    var offsets: [2]usize = undefined;
    var bytes: [manifestMax(2)]u8 = undefined;
    const message = try encodeFor(2, &sender, &bytes, &offsets);
    var small = IndexFor(1){};
    try t.expectError(error.WorkspaceFull, small.decode(message));
    var receiver = IndexFor(2){};
    try receiver.decode(message);
    const delta = diffFor(2, sender.items(), receiver.items());
    try t.expectEqual(2, delta.keep.count());
    try t.expectEqual(0, delta.remove.count());
}
