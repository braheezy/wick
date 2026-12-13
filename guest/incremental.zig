// Eight packages build byte-frequency tables from twelve inputs each.
// A one-byte dependency manifest names an earlier package or 255 for a root.
const std = @import("std");
const Io = std.Io;
const journal = @import("journal.zig");
const Hash = std.crypto.hash.Blake3;
const packages = journal.packages;
const inputs = journal.parts;
const large = journal.large;
const Table = [256]u32;
const Entry = struct {
    parent_id: u8,
    key: [32]u8,
    output: Table,
};
const Cache = [packages]?Entry;
const Stats = struct {
    files: usize = 0,
    bytes: usize = 0,
    rebuilt: usize = 0,
};

fn filename(buf: []u8, group: usize, index: usize) ![]const u8 {
    return std.fmt.bufPrint(buf, "pkg{d}/part{d}", .{ group, index });
}

fn write(io: Io, dir: Io.Dir, group: usize, index: usize, revision: u8) !void {
    var path: [32]u8 = undefined;
    var bytes: [large]u8 = undefined;
    const data = bytes[0..journal.size(group, index)];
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
    return rebuild(io, dir, cache, 0xff);
}

fn bit(group: usize) u8 {
    std.debug.assert(group < packages);
    return @as(u8, 1) << @intCast(group);
}

fn rebuild(io: Io, dir: Io.Dir, cache: *Cache, dirty: u8) !Stats {
    var changed: u8 = 0;
    var stats = Stats{};
    var data: [large + inputs * 128 + 1]u8 = undefined;
    for (cache, 0..) |*slot, group| {
        // A changed manifest is itself dirty. Otherwise its previous edge
        // is still valid, and every possible parent was processed already.
        if (dirty & bit(group) == 0) {
            const id = (slot.* orelse return error.MissingPackage).parent_id;
            if (id == 255 or changed & bit(id) == 0) continue;
        }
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
            const next = used + journal.size(group, i);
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
        slot.* = .{ .parent_id = dep[0], .key = key, .output = output };
        changed |= bit(group);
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

fn timed(
    io: Io,
    log: Io.File,
    dir: Io.Dir,
    cache: *Cache,
    step: u8,
    label: []const u8,
    mirror: ?*journal.Mirror,
) !void {
    var peer = Peer{};
    try log.writeStreamingAll(io, "cycle begin\n");
    const start = Io.Clock.awake.now(io);
    const transfer = if (mirror) |m| try m.sync(io, .none) else journal.Transfer{};
    const thread = if (step % 4 == 3)
        try std.Thread.spawn(.{}, Peer.run, .{ &peer, dir })
    else
        null;
    const result = rebuild(io, dir, cache, if (mirror != null) transfer.dirty else 0xff);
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
        "cycle result {s} {d} ns={d} files={d} bytes={d} rebuilt={d} sync={d} records={d}\n",
        .{
            label,          step,             elapsed, stats.files, stats.bytes, stats.rebuilt,
            transfer.bytes, transfer.records,
        },
    );
    try log.writeStreamingAll(io, line);
}

fn stage(io: Io, log: Io.File, mirror: *journal.Mirror) !void {
    try log.writeStreamingAll(io, "cycle staging\n");
    const start = Io.Clock.awake.now(io);
    for (0..packages) |group| {
        var path: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "pkg{d}", .{group});
        try mirror.dir.createDir(io, name, .default_dir);
    }
    const stats = try mirror.sync(io, .none);
    const elapsed = start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
    if (stats.files != 104 or stats.bytes != 77704 or stats.records != 2) return error.BadStage;
    var msg: [64]u8 = undefined;
    try log.writeStreamingAll(io, try std.fmt.bufPrint(&msg, "cycle staged {d}\n", .{elapsed}));
}

fn recover(
    io: Io,
    log: Io.File,
    mirror: *journal.Mirror,
    marker: Io.File,
    cache: *Cache,
) !void {
    // Missing generation, reverse order, directory swap, overflow and
    // another write after the first copy. The writer owns the step marker.
    for (17..22) |step| {
        try log.writeStreamingAll(io, "cycle edit\n");
        try journal.wait(io, marker, @intCast(step));
        const hook: journal.Hook = if (step == 21)
            .{ .race = .{ .log = log, .marker = marker } }
        else
            .none;
        const stats = try mirror.sync(io, hook);
        if (stats.files != @as(usize, if (step == 21) 105 else 104)) return error.MissedRescan;
        _ = try rebuild(io, mirror.dir, cache, stats.dirty);
        var clean: Cache = @splat(null);
        _ = try build(io, mirror.source, &clean);
        try verify(cache, &clean);
    }
    try log.writeStreamingAll(io, "cycle edit\n");
    try journal.wait(io, marker, 23);
    if (mirror.sync(io, .interrupt)) |_| {
        return error.MissedCancellation;
    } else |err| if (err != error.Cancelled) return err;
    if (mirror.generation != null) return error.PartialPublication;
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
    try Io.Dir.cwd().createDir(io, "/mirror", .default_dir);
    const dir = try Io.Dir.openDirAbsolute(io, "/mirror", .{});
    defer dir.close(io);
    var mirror = journal.Mirror{ .source = shared, .dir = dir };
    try stage(io, log, &mirror);
    var replica: Cache = @splat(null);
    _ = try build(io, dir, &replica);
    try verify(&replica, &a);
    if (@import("options").discovery) {
        return discovery(io, log, local, marker, &mirror, &replica);
    }
    for (1..17) |number| {
        const step: u8 = @intCast(number);
        const group: usize = switch (step % 4) {
            1 => 6,
            2, 3 => 0,
            else => 7,
        };
        try write(io, local, group, if (group == 7) 11 else 0, step);
        try log.writeStreamingAll(io, "cycle edit\n");
        try journal.wait(io, marker, step);
        // Rotate all three arms while the writer waits for the next edit.
        for (0..3) |i| switch ((number + i) % 3) {
            0 => try timed(io, log, local, &a, step, "local", null),
            1 => try timed(io, log, shared, &b, step, "shared", null),
            2 => try timed(io, log, dir, &replica, step, "mirror", &mirror),
            else => unreachable,
        };
        var clean: Cache = @splat(null);
        _ = try build(io, local, &clean);
        try verify(&a, &clean);
        try verify(&b, &clean);
        try verify(&replica, &clean);
    }
    try recover(io, log, &mirror, marker, &replica);
    try log.writeStreamingAll(io, "cycle verified\n");
}

// The oracle is built before the editor runs. Neither its paths nor its
// content keys are passed to the detector. A clean direct pass after each
// fault also checks the copy against the actual edited export.
fn discovery(
    io: Io,
    log: Io.File,
    local: Io.Dir,
    marker: Io.File,
    mirror: *journal.Mirror,
    replica: *Cache,
) !void {
    const groups = [_]usize{ 6, 0, 4, 7 };
    for (1..17) |number| {
        const step: u8 = @intCast(number);
        const group = groups[(number - 1) % groups.len];
        try write(io, local, group, if (group == 7) 11 else 0, step);
        var oracle: Cache = @splat(null);
        _ = try build(io, local, &oracle);
        try log.writeStreamingAll(io, "cycle edit\n");
        try journal.wait(io, marker, step);
        try log.writeStreamingAll(io, "cycle begin\n");
        const start = Io.Clock.awake.now(io);
        const copy = try mirror.sync(io, .none);
        const result = try rebuild(io, mirror.dir, replica, copy.dirty);
        try verify(replica, &oracle);
        if (result.rebuilt != @as(usize, if (group == 0) packages else 1)) {
            return error.WrongInvalidation;
        }
        const elapsed = start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
        try log.writeStreamingAll(io, "cycle idle\n");
        try Io.sleep(io, .fromMilliseconds(50), .awake);
        try log.writeStreamingAll(io, "cycle end\n");
        var buf: [96]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "cycle measured {d} {d} {d}\n", .{
            step, elapsed, copy.files,
        });
        try log.writeStreamingAll(io, line);
    }

    // Restart from an empty generation. Replace the very first input after
    // it was copied. A complete second pass must precede publication.
    mirror.generation = null;
    for (17..21) |number| {
        const step: u8 = @intCast(number);
        if (step != 17) {
            try log.writeStreamingAll(io, "cycle edit\n");
            try journal.wait(io, marker, step);
        }
        const hook: journal.Hook = if (step == 17)
            .{ .race = .{ .log = log, .marker = marker, .step = step } }
        else
            .none;
        const copy = try mirror.sync(io, hook);
        const expected: usize = if (step == 17) 208 else 104;
        if (copy.files != expected) return error.MissedRescan;
        _ = try rebuild(io, mirror.dir, replica, copy.dirty);
        var clean: Cache = @splat(null);
        _ = try build(io, mirror.source, &clean);
        try verify(replica, &clean);
    }
    // The host rejects a changed root. Only the original open marker can
    // signal teardown. No build may be issued against the replacement.
    try log.writeStreamingAll(io, "cycle edit\n");
    try journal.wait(io, marker, 21);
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

test "journal invalidation follows changed dependency edges and skips clean subtrees" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try populate(io, tmp.dir);
    var cache: Cache = @splat(null);
    _ = try build(io, tmp.dir, &cache);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg3/dep", .data = &.{2} });
    const edge = try rebuild(io, tmp.dir, &cache, bit(3));
    try std.testing.expectEqual(2, edge.rebuilt);
    try std.testing.expectEqual(26, edge.files);
    try write(io, tmp.dir, 2, 0, 201);
    const downstream = try rebuild(io, tmp.dir, &cache, bit(2));
    try std.testing.expectEqual(5, downstream.rebuilt);
    try std.testing.expectEqual(65, downstream.files);
    var clean: Cache = @splat(null);
    _ = try build(io, tmp.dir, &clean);
    try verify(&cache, &clean);
}

test "interrupted mirror must rescan even if next journal only names a different file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try populate(io, tmp.dir);
    try tmp.dir.createDir(io, "copy", .default_dir);
    const dir = try tmp.dir.openDir(io, "copy", .{});
    defer dir.close(io);
    try populate(io, dir);
    var mirror = journal.Mirror{ .dir = dir, .source = tmp.dir, .generation = 0 };
    var record: [26]u8 = @splat(0);
    record[0..16].* = .{ 2, 0, 0, 0, 0, 2, 1, 0, 0, 0, 0, 2, 0, 0, 0, 1 };
    try tmp.dir.writeFile(io, .{ .sub_path = ".journal", .data = &record });
    try write(io, tmp.dir, 0, 1, 90);
    try std.testing.expectError(error.Cancelled, mirror.sync(io, .interrupt));
    try std.testing.expect(mirror.generation == null);
    record[0..11].* = .{ 3, 0, 0, 0, 0, 1, 3, 0, 0, 0, 2 };
    try tmp.dir.writeFile(io, .{ .sub_path = ".journal", .data = &record });
    try std.testing.expectEqual(104, (try mirror.sync(io, .none)).files);
    var direct: Cache = @splat(null);
    var copy: Cache = @splat(null);
    _ = try build(io, tmp.dir, &direct);
    _ = try build(io, dir, &copy);
    try verify(&copy, &direct);
    record[4] = 1;
    try tmp.dir.writeFile(io, .{ .sub_path = ".journal", .data = &record });
    try std.testing.expectError(error.UnstableJournal, mirror.sync(io, .none));
    try std.testing.expect(mirror.generation == null);
}
