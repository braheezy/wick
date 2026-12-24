// Disposable workspace fixture v1. The coordinator exclusively owns the replica
// between commands. Validate the whole batch before replacing any file. A failed
// write leaves the replica unavailable until replay of the same immutable batch.
const std = @import("std");
const Io = std.Io;
const Digest = [32]u8;
const file_max = 16 * 1024;
const batch_max = 512 * 1024;
const scratch = ".wick-pending";
const absent = std.math.maxInt(u32);

fn digest(bytes: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

const Change = struct {
    path: []const u8,
    base: ?Digest,
    data: ?[]const u8,

    // Both ends use sorted paths. A missing file and a zero-length file differ.
    fn parse(input: *[]const u8) !Change {
        const bytes = input.*;
        if (bytes.len < 38) return error.Truncated;
        const name_len = bytes[0];
        const size = std.mem.readInt(u32, bytes[2..6], .little);
        if (size != absent and size > file_max) return error.FileTooLarge;
        const length: usize = if (size == absent) 0 else size;
        const start = 38 + @as(usize, name_len);
        if (start + length > bytes.len) return error.Truncated;
        const path = bytes[38..start];
        var parts = std.mem.splitScalar(u8, path, '/');
        for (0..3) |_| {
            const part = parts.next() orelse break;
            if (std.mem.eql(u8, part, scratch)) return error.BadPath;
            if (part.len == 0 or part.len > 64) return error.BadPath;
            if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.BadPath;
            if (std.mem.indexOfScalar(u8, part, 0) != null) return error.BadPath;
        }
        if (parts.next() != null) return error.BadPath;
        input.* = bytes[start + length ..];
        return .{
            .path = path,
            .base = switch (bytes[1]) {
                0 => null,
                1 => bytes[6..38].*,
                else => return error.BadBase,
            },
            .data = if (size == absent) null else bytes[start..][0..length],
        };
    }

    fn parent(self: Change, io: Io, root: Io.Dir) !Io.Dir {
        var parts = std.mem.splitScalar(u8, self.path, '/');
        var dir = root;
        errdefer if (dir.handle != root.handle) dir.close(io);
        while (parts.next()) |part| {
            if (parts.rest().len == 0) break;
            const next = try dir.openDir(io, part, .{
                .follow_symlinks = false,
            });
            if (dir.handle != root.handle) dir.close(io);
            dir = next;
        }
        return dir;
    }

    fn current(io: Io, dir: Io.Dir, name: []const u8) !?Digest {
        const file = dir.openFile(io, name, .{ .follow_symlinks = false }) catch |err| {
            if (err == error.FileNotFound) return null;
            return err;
        };
        defer file.close(io);
        var buf: [file_max + 1]u8 = undefined;
        const size = try file.readPositionalAll(io, &buf, 0);
        if (size > file_max) return error.FileTooLarge;
        return digest(buf[0..size]);
    }

    fn check(self: Change, io: Io, root: Io.Dir) !bool {
        const dir = try self.parent(io, root);
        defer if (dir.handle != root.handle) dir.close(io);
        const actual = try current(io, dir, std.fs.path.basename(self.path));
        const wanted: ?Digest = if (self.data) |bytes| digest(bytes) else null;
        if (std.meta.eql(actual, wanted)) return false;
        if (!std.meta.eql(actual, self.base)) return error.Conflict;
        return true;
    }

    fn commit(self: Change, io: Io, root: Io.Dir) !void {
        const dir = try self.parent(io, root);
        defer if (dir.handle != root.handle) dir.close(io);
        const name = std.fs.path.basename(self.path);
        const data = self.data orelse return dir.deleteFile(io, name);
        // Only this worker owns the reserved temporary name. A failed write
        // can leave scratch data behind, never a partial destination.
        const temp = try root.createFile(io, scratch, .{ .exclusive = true });
        defer temp.close(io);
        try temp.writeStreamingAll(io, data);
        try root.rename(scratch, dir, name, io);
    }
};

fn apply(io: Io, root: Io.Dir, bytes: []const u8, expected: Digest) !void {
    if (bytes.len > batch_max or !std.mem.eql(u8, &digest(bytes), &expected)) {
        return error.BadDigest;
    }
    if (!std.mem.startsWith(u8, bytes, "WM01")) return error.InvalidMagic;
    var changes: [512]Change = undefined;
    var count: usize = 0;
    var rest = bytes[4..];
    var last: []const u8 = "";
    for (0..changes.len) |_| {
        if (rest.len == 0) break;
        const change = try Change.parse(&rest);
        if (std.mem.order(u8, last, change.path) != .lt) return error.Unsorted;
        last = change.path;
        if (try change.check(io, root)) {
            changes[count] = change;
            count += 1;
        }
    }
    if (rest.len != 0) return error.TooManyChanges;
    root.deleteFile(io, scratch) catch |err| if (err != error.FileNotFound) return err;
    for (changes[0..count]) |change| try change.commit(io, root);
}

pub fn run(io: Io, hex: []const u8) !void {
    var expected: Digest = undefined;
    if (hex.len != expected.len * 2) return error.BadDigest;
    _ = try std.fmt.hexToBytes(&expected, hex);
    const root = try Io.Dir.openDirAbsolute(io, "/tmp/replica", .{ .follow_symlinks = false });
    defer root.close(io);
    const buf = try std.heap.page_allocator.alloc(u8, batch_max + 1);
    defer std.heap.page_allocator.free(buf);
    const bytes = try Io.Dir.cwd().readFile(io, "/workspace/batch", buf);
    try apply(io, root, bytes, expected);
}

test "replica validates before publication and tolerates lost acknowledgements" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const create = "\x01\x00\x01\x00\x00\x00" ++ @as([32]u8, @splat(0));
    const batch = "WM01" ++ create ++ "ax" ++ create ++ "by";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b", .data = "guest" });
    try t.expectError(error.Conflict, apply(t.io, tmp.dir, batch, digest(batch)));
    var buf: [16]u8 = undefined;
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, "a", &buf));
    try tmp.dir.deleteFile(t.io, "b");
    const duplicate = batch ++ create ++ "bz";
    try t.expectError(error.Unsorted, apply(t.io, tmp.dir, duplicate, digest(duplicate)));
    try tmp.dir.writeFile(t.io, .{ .sub_path = scratch, .data = "interrupted" });
    try t.expectError(error.BadDigest, apply(t.io, tmp.dir, batch, digest("bad")));
    const short = batch[0 .. batch.len - 1];
    try t.expectError(error.Truncated, apply(t.io, tmp.dir, short, digest(short)));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "x" });
    for (0..2) |_| try apply(t.io, tmp.dir, batch, digest(batch));
    try t.expectEqualStrings("y", try tmp.dir.readFile(t.io, "b", &buf));
    for ([_][]const u8{ scratch, "../b", "a/..", "/b", "a//b", "a/b/c/d", "a\x00" }) |name| {
        var record: [64]u8 = @splat(0);
        record[0] = @intCast(name.len);
        @memcpy(record[38..][0..name.len], name);
        var input: []const u8 = &record;
        try t.expectError(error.BadPath, Change.parse(&input));
    }
}
