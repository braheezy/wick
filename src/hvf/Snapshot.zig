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
    try self.walk(self.source, dest, "", 0);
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

fn walk(self: *Snapshot, dir: Io.Dir, dest: Io.Dir, prefix: []const u8, depth: usize) !void {
    if (depth > max_depth) return error.SnapshotDepth;
    var iter = dir.iterate();
    while (try iter.next(self.io)) |entry| {
        if (self.entries == max_entries) return error.SnapshotFull;
        if (entry.kind != .file and entry.kind != .directory) return error.UnsupportedEntry;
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
            try dest.createDir(self.io, path, .fromMode(0o755));
            try self.walk(.{ .handle = fd }, dest, path, depth + 1);
            continue;
        }
        if (entry.kind != .file or !c.S.ISREG(stat.mode) or stat.nlink != 1)
            return error.UnsupportedEntry;
        const size = std.math.cast(u64, stat.size) orelse return error.InvalidSize;
        self.bytes = try std.math.add(u64, self.bytes, size);
        if (sdk.fclonefileat(fd, dest.handle, path.ptr, sdk.CLONE_NOOWNERCOPY) != 0)
            return error.CloneFailed;
    }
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
