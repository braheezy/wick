// Wick workspace manifest v1. A SHA-256 of the body identifies a complete
// generation. The body is WR01 followed by bytewise sorted records:
// name length u8, kind u8 (0 directory, 1 file), relative name, file SHA-256.
const std = @import("std");
pub const name = "wick-workspace";
pub const magic = "WR01";
pub const max_entries = 512;
pub const depth_max = 16;
pub const file_max = 4 * 1024 * 1024;
pub const total_max = 16 * 1024 * 1024;
pub const Digest = [32]u8;
pub const manifest_max = magic.len + max_entries * (2 + 255 + 32);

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

pub const Index = struct {
    entries: [max_entries]Entry = undefined,
    count: usize = 0,

    pub fn items(self: *const Index) []const Entry {
        return self.entries[0..self.count];
    }

    pub fn find(self: *const Index, path: []const u8) ?Entry {
        var low: usize = 0;
        var high = self.count;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const item = self.entries[mid];
            switch (std.mem.order(u8, path, item.path)) {
                .eq => return item,
                .lt => high = mid,
                .gt => low = mid + 1,
            }
        }
        return null;
    }

    pub fn add(self: *Index, entry: Entry) !void {
        if (self.count == max_entries) return error.WorkspaceFull;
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

    pub fn decode(self: *Index, bytes: []const u8) !void {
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

pub fn encode(entries: []Entry, buf: *[manifest_max]u8) ![]const u8 {
    std.mem.sort(Entry, entries, {}, Entry.less);
    var index = Index{};
    @memcpy(buf[0..magic.len], magic);
    var pos: usize = magic.len;
    for (entries) |item| {
        try index.add(item);
        buf[pos] = @intCast(item.path.len);
        buf[pos + 1] = @intFromBool(item.digest != null);
        pos += 2;
        @memcpy(buf[pos..][0..item.path.len], item.path);
        pos += item.path.len;
        if (item.digest) |digest| {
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
    var buf: [manifest_max]u8 = undefined;
    try t.expectEqualSlices(u8, fixture, try encode(index.entries[0..index.count], &buf));
    try t.expectError(error.BadManifest, index.decode(fixture[0 .. fixture.len - 1]));
    try t.expectError(error.Unsorted, index.decode("WR01\x01\x00a\x01\x00a"));
    try t.expectError(error.MissingParent, index.decode("WR01\x03\x00a/b"));
    for ([_][]const u8{ "/a", "..", "a//b", "a/../b", "a/.", "a\x00" }) |path|
        try t.expectError(error.BadPath, validate(path));
}
