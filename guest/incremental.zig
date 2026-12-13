// Eight packages build byte-frequency tables from twelve inputs each.
// A one-byte dependency manifest names an earlier package or 255 for a root.
const std = @import("std");
const Io = std.Io;
const Hash = std.crypto.hash.Blake3;
const packages = 8;
const inputs = 12;
const large = 64 * 1024;
const Table = [256]u32;
const Entry = struct {
    key: [32]u8,
    output: Table,
};
const Cache = [packages]?Entry;
const Stats = struct {
    files: usize = 0,
    bytes: usize = 0,
    rebuilt: usize = 0,
};

fn size(group: usize, index: usize) usize {
    return if (group == 7 and index == 11) large else 128;
}

fn filename(buf: []u8, group: usize, index: usize) ![]const u8 {
    return std.fmt.bufPrint(buf, "pkg{d}/part{d}", .{ group, index });
}

fn write(io: Io, dir: Io.Dir, group: usize, index: usize, revision: u8) !void {
    var path: [32]u8 = undefined;
    var bytes: [large]u8 = undefined;
    const data = bytes[0..size(group, index)];
    @memset(data, @intCast(group * inputs + index));
    if (data.len == large) @memset(data, revision) else data[0] = revision;
    try dir.writeFile(io, .{ .sub_path = try filename(&path, group, index), .data = data });
}

fn populate(io: Io, dir: Io.Dir) !void {
    for (0..packages) |group| {
        var buf: [32]u8 = undefined;
        try dir.createDir(io, try std.fmt.bufPrint(&buf, "pkg{d}", .{group}), .default_dir);
        const dep: u8 = if (group == 0) 255 else @intCast((group - 1) / 2);
        try dir.writeFile(io, .{
            .sub_path = try std.fmt.bufPrint(&buf, "pkg{d}/dep", .{group}),
            .data = &.{dep},
        });
        for (0..inputs) |i| try write(io, dir, group, i, 0);
    }
}

fn read(io: Io, dir: Io.Dir, path: []const u8, bytes: []u8, stats: *Stats) !void {
    const file = try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const count = try file.readPositionalAll(io, bytes, 0);
    if (count != bytes.len - 1) return error.BadInputSize;
    stats.files += 1;
    stats.bytes += count;
}

fn build(io: Io, dir: Io.Dir, cache: *Cache) !Stats {
    var stats = Stats{};
    var data: [large + inputs * 128 + 1]u8 = undefined;
    for (cache, 0..) |*slot, group| {
        var path: [32]u8 = undefined;
        var dep: [2]u8 = undefined;
        const manifest = try std.fmt.bufPrint(&path, "pkg{d}/dep", .{group});
        try read(io, dir, manifest, &dep, &stats);
        if (dep[0] != 255 and dep[0] >= group) return error.InvalidDependency;
        const parent = if (dep[0] == 255) null else &cache[dep[0]].?;
        var hash = Hash.init(.{});
        hash.update(dep[0..1]);
        if (parent) |entry| hash.update(&entry.key);
        var used: usize = 0;
        for (0..inputs) |i| {
            const next = used + size(group, i);
            const name = try filename(&path, group, i);
            try read(io, dir, name, data[used .. next + 1], &stats);
            used = next;
        }
        hash.update(data[0..used]);
        var key: [32]u8 = undefined;
        hash.final(&key);
        if (slot.*) |*entry| {
            if (std.mem.eql(u8, &key, &entry.key)) continue;
        }
        var output: Table = if (parent) |entry| entry.output else @splat(0);
        for (data[0..used]) |byte| output[byte] += 1;
        slot.* = .{ .key = key, .output = output };
        stats.rebuilt += 1;
    }
    return stats;
}

fn verify(actual: *const Cache, expected: *const Cache) !void {
    for (actual, expected) |*a, *b| {
        if (a.* == null or b.* == null) return error.MissingPackage;
        if (!std.mem.eql(u8, &a.*.?.key, &b.*.?.key)) return error.WrongKey;
        if (!std.mem.eql(u32, &a.*.?.output, &b.*.?.output)) return error.WrongOutput;
    }
}

const Peer = struct {
    cache: Cache = @splat(null),
    result: anyerror!Stats = undefined,

    fn run(self: *Peer, dir: Io.Dir) void {
        var threaded: Io.Threaded = .init_single_threaded;
        self.result = build(threaded.io(), dir, &self.cache);
    }
};

fn timed(io: Io, log: Io.File, dir: Io.Dir, cache: *Cache, step: u8, label: []const u8) !void {
    var peer = Peer{};
    try log.writeStreamingAll(io, "cycle begin\n");
    const start = Io.Clock.awake.now(io);
    const thread = if (step % 4 == 3)
        try std.Thread.spawn(.{}, Peer.run, .{ &peer, dir })
    else
        null;
    const result = build(io, dir, cache);
    const elapsed = start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
    if (thread) |worker| worker.join();
    const stats = try result;
    if (thread != null) {
        _ = try peer.result;
        try verify(cache, &peer.cache);
    }
    try log.writeStreamingAll(io, "cycle idle\n");
    try Io.sleep(io, .fromMilliseconds(50), .awake);
    try log.writeStreamingAll(io, "cycle end\n");
    var buf: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(
        &buf,
        "cycle result {s} {d} ns={d} files={d} bytes={d} rebuilt={d}\n",
        .{ label, step, elapsed, stats.files, stats.bytes, stats.rebuilt },
    );
    try log.writeStreamingAll(io, line);
}

fn wait(io: Io, marker: Io.File, step: u8) !void {
    for (0..32768) |_| {
        var byte: [1]u8 = undefined;
        if (try marker.readPositional(io, &.{&byte}, 0) != 1) return error.BadMarker;
        if (byte[0] == step) return;
        if (byte[0] != step - 1) return error.BadMarker;
    }
    return error.EditTimeout;
}

pub fn run(io: Io, log: Io.File) !void {
    try Io.Dir.cwd().createDir(io, "/local", .default_dir);
    const local = try Io.Dir.openDirAbsolute(io, "/local", .{});
    defer local.close(io);
    const shared = try Io.Dir.openDirAbsolute(io, "/mnt", .{});
    defer shared.close(io);
    const marker = try shared.openFile(io, ".step", .{ .follow_symlinks = false });
    defer marker.close(io);
    try populate(io, local);
    var a: Cache = @splat(null);
    var b: Cache = @splat(null);
    _ = try build(io, local, &a);
    _ = try build(io, shared, &b);
    try verify(&a, &b);
    for (1..17) |number| {
        const step: u8 = @intCast(number);
        const group: usize = switch (step % 4) {
            1 => 6,
            2, 3 => 0,
            else => 7,
        };
        try write(io, local, group, if (group == 7) 11 else 0, step);
        try log.writeStreamingAll(io, "cycle edit\n");
        try wait(io, marker, step);
        // Alternate mount order for every case across successive passes.
        const local_first = ((step - 1) / 4) % 2 == 1;
        if (local_first) try timed(io, log, local, &a, step, "local");
        try timed(io, log, shared, &b, step, "shared");
        if (!local_first) try timed(io, log, local, &a, step, "local");
        var clean: Cache = @splat(null);
        _ = try build(io, local, &clean);
        try verify(&a, &clean);
        try verify(&b, &clean);
    }
    try log.writeStreamingAll(io, "cycle verified\n");
}

test "content keys invalidate only a changed package and its dependents" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try populate(io, tmp.dir);
    var cache: Cache = @splat(null);
    const cold = try build(io, tmp.dir, &cache);
    try std.testing.expectEqual(packages, cold.rebuilt);
    try std.testing.expectEqual(104, cold.files);
    try std.testing.expectEqual(77704, cold.bytes);
    try std.testing.expectEqual(0, (try build(io, tmp.dir, &cache)).rebuilt);

    // Package 1 feeds packages 3, 4 and 7. A clean build must agree
    // even when the new byte count leaves the input length unchanged.
    const old = cache;
    try write(io, tmp.dir, 1, 0, 200);
    try std.testing.expectEqual(4, (try build(io, tmp.dir, &cache)).rebuilt);
    try std.testing.expectEqual(old[7].?.output[200] + 1, cache[7].?.output[200]);
    try std.testing.expectEqualDeep(old[6], cache[6]);
    var clean: Cache = @splat(null);
    _ = try build(io, tmp.dir, &clean);
    try verify(&cache, &clean);
    cache[7].?.output[0] ^= 1;
    try std.testing.expectError(error.WrongOutput, verify(&cache, &clean));
    cache[7].?.key[0] ^= 1;
    try std.testing.expectError(error.WrongKey, verify(&cache, &clean));
}

test "dependency discovery rejects cycles and noncanonical file lengths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try populate(io, tmp.dir);
    var cache: Cache = @splat(null);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg1/dep", .data = &.{1} });
    try std.testing.expectError(error.InvalidDependency, build(io, tmp.dir, &cache));
    for ([_][]const u8{ "", "ab" }) |bytes| {
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg1/dep", .data = bytes });
        try std.testing.expectError(error.BadInputSize, build(io, tmp.dir, &cache));
    }
}
