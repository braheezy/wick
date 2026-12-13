// Same bounded workload for native, guest-local, and shared directories.
const std = @import("std");
const Io = std.Io;
const groups = @import("tree_options").groups;
const pins = @import("tree_options").pins;
comptime {
    if (pins > 120 or pins > groups * files) @compileError("tree-pins exceeds 120 or the fixture size");
    if (groups == 0 or groups > 384) @compileError("tree-groups must be in 1..384");
}
const files = 12;
const rounds = 10;
pub const visits = groups * files * (rounds + 1);

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedCreateOrRunAndPath;
    if (std.mem.eql(u8, args[1], "create")) return create(init.io, args[2]);
    if (std.mem.eql(u8, args[1], "watch")) return watch(init.io, args[2], Io.File.stdout());
    if (!std.mem.eql(u8, args[1], "run")) return error.ExpectedCreateOrRunAndPath;
    try measure(init.io, args[2], Io.File.stdout(), @tagName(@import("builtin").os.tag));
}

fn source(buf: []u8, group: usize, index: usize) ![]const u8 {
    return std.fmt.bufPrint(buf, "pub const value: u32 = {d};\n", .{group * files + index});
}

pub fn create(io: Io, path: []const u8) !void {
    const cwd = Io.Dir.cwd();
    // Never populate a pre-existing directory.
    try cwd.createDir(io, path, .default_dir);
    const root = try cwd.openDir(io, path, .{ .follow_symlinks = false });
    defer root.close(io);
    for (0..groups) |group| {
        var name: [48]u8 = undefined;
        const dir = try std.fmt.bufPrint(&name, "pkg{d}", .{group});
        try root.createDir(io, dir, .default_dir);
        for (0..files) |index| {
            var buf: [64]u8 = undefined;
            const file = try std.fmt.bufPrint(&name, "pkg{d}/mod{d}.zig", .{ group, index });
            try root.writeFile(io, .{ .sub_path = file, .data = try source(&buf, group, index) });
        }
    }
}

fn parse(name: []const u8, prefix: []const u8, suffix: []const u8, limit: usize) !usize {
    if (!std.mem.startsWith(u8, name, prefix)) return error.UnexpectedEntry;
    if (!std.mem.endsWith(u8, name, suffix)) return error.UnexpectedEntry;
    if (name.len <= prefix.len + suffix.len) return error.UnexpectedEntry;
    const digits = name[prefix.len .. name.len - suffix.len];
    if (digits.len > 1 and digits[0] == '0') return error.UnexpectedEntry;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.UnexpectedEntry;
    const index = try std.fmt.parseInt(usize, digits, 10);
    if (index >= limit) return error.UnexpectedEntry;
    return index;
}

const profiling = @import("tree_options").profile;
const Timing = struct {
    stat_ns: u64 = 0,
    open_ns: u64 = 0,
    read_ns: u64 = 0,

    fn lap(io: Io, start: *Io.Timestamp, total: *u64) void {
        const now = Io.Clock.awake.now(io);
        total.* +|= @intCast(start.durationTo(now).toNanoseconds());
        start.* = now;
    }
};

fn walk(io: Io, path: []const u8) !void {
    var timing = Timing{};
    try walkTimed(io, path, &timing);
}

fn walkTimed(io: Io, path: []const u8, timing: *Timing) !void {
    const root = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer root.close(io);
    var dirs = root.iterateAssumeFirstIteration();
    var seen: [groups]bool = @splat(false);
    for (0..groups) |_| {
        const entry = try dirs.next(io) orelse return error.MissingDirectory;
        const group = try parse(entry.name, "pkg", "", groups);
        if (seen[group]) return error.DuplicateDirectory;
        seen[group] = true;
        const dir = try root.openDir(io, entry.name, .{
            .iterate = true,
            .follow_symlinks = false,
        });
        defer dir.close(io);
        try walkPackage(io, dir, group, timing);
    }
    if (try dirs.next(io) != null) return error.ExtraDirectory;
}

fn walkPackage(io: Io, dir: Io.Dir, group: usize, timing: *Timing) !void {
    var it = dir.iterateAssumeFirstIteration();
    var seen: [files]bool = @splat(false);
    for (0..files) |_| {
        const entry = try it.next(io) orelse return error.MissingFile;
        const index = try parse(entry.name, "mod", ".zig", files);
        if (seen[index]) return error.DuplicateFile;
        seen[index] = true;
        var buf: [64]u8 = undefined;
        const expected = try source(&buf, group, index);
        var start = if (profiling) Io.Clock.awake.now(io) else {};
        const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (profiling) Timing.lap(io, &start, &timing.stat_ns);
        if (stat.kind != .file or stat.size != expected.len) return error.BadMetadata;
        const file = try dir.openFile(io, entry.name, .{ .follow_symlinks = false });
        defer file.close(io);
        if (profiling) Timing.lap(io, &start, &timing.open_ns);
        var bytes: [64]u8 = undefined;
        const size = try file.readPositional(io, &.{&bytes}, 0);
        if (profiling) Timing.lap(io, &start, &timing.read_ns);
        if (!std.mem.eql(u8, bytes[0..size], expected)) return error.BadContents;
    }
    if (try it.next(io) != null) return error.ExtraFile;
}

pub fn measure(io: Io, path: []const u8, out: Io.File, label: []const u8) !void {
    return measureSpaced(io, path, out, label, false);
}

pub fn measureSpaced(io: Io, path: []const u8, out: Io.File, label: []const u8, intermittent: bool) !void {
    // Pin real guest handles before timing. Keep them across every walk.
    var held: [pins]Io.File = undefined;
    var opened: usize = 0;
    defer for (held[0..opened]) |file| file.close(io);
    if (pins != 0) {
        const root = try Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
        defer root.close(io);
        for (&held, 0..) |*file, i| {
            var buf: [48]u8 = undefined;
            const name = try std.fmt.bufPrint(&buf, "pkg{d}/mod{d}.zig", .{ i / files, i % files });
            file.* = try root.openFile(io, name, .{ .follow_symlinks = false });
            opened += 1;
        }
    }
    var samples: [rounds]u64 = undefined;
    var first: u64 = 0;
    var timing = Timing{};
    for (0..rounds + 1) |i| {
        if (i != 0 and intermittent) try Io.sleep(io, .fromMilliseconds(50), .awake);
        const start = Io.Clock.awake.now(io);
        try walkTimed(io, path, &timing);
        const ns: u64 = @intCast(start.durationTo(Io.Clock.awake.now(io)).toNanoseconds());
        if (i == 0) first = ns else samples[i - 1] = ns;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    var msg: [160]u8 = undefined;
    const median = (samples[rounds / 2 - 1] + samples[rounds / 2]) / 2;
    const line = try std.fmt.bufPrint(
        &msg,
        "tree {s} files={d} first_ns={d} warm_median_ns={d} warm_max_ns={d}\n",
        .{ label, groups * files, first, median, samples[rounds - 1] },
    );
    try out.writeStreamingAll(io, line);
    if (profiling) {
        const report = try std.fmt.bufPrint(&msg, "tree guest {s} calls={d} stat_ns={d} open_ns={d} read_ns={d}\n", .{
            label, visits, timing.stat_ns, timing.open_ns, timing.read_ns,
        });
        try out.writeStreamingAll(io, report);
    }
}

test "walk verifies the full fixture and detects same-length edits" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const root = try std.fs.path.join(std.testing.allocator, &.{ path, "tree" });
    defer std.testing.allocator.free(root);
    try create(io, root);
    try std.testing.expectError(error.PathAlreadyExists, create(io, root));
    try walk(io, root);
    try tmp.dir.writeFile(io, .{
        .sub_path = "tree/pkg0/mod0.zig",
        .data = "pub const value: u32 = 9;\n",
    });
    try std.testing.expectError(error.BadContents, walk(io, root));
}

// A separate host writer owns the disposable fixture. The guest only observes.
pub fn watch(io: Io, path: []const u8, out: Io.File) !void {
    const root = try Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer root.close(io);
    // Exercise negotiated directory metadata before observing host changes.
    try walk(io, path);
    const name = "pkg0/mod0.zig";
    const pinned = try root.openFile(io, name, .{ .follow_symlinks = false });
    defer pinned.close(io);
    var buf: [64]u8 = undefined;
    if (!try matches(io, pinned, try source(&buf, 0, 0))) return error.BadFixture;
    try out.writeStreamingAll(io, "tree waiting for edit\n");
    for (0..5000) |_| {
        if (try matches(io, pinned, "edited\n")) break;
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.EditTimeout;
    try out.writeStreamingAll(io, "tree waiting for replacement\n");
    for (0..5000) |_| {
        const file = try root.openFile(io, name, .{ .follow_symlinks = false });
        defer file.close(io);
        const stat = try root.statFile(io, name, .{ .follow_symlinks = false });
        if (stat.size == "replacement\n".len and try matches(io, file, "replacement\n")) {
            if (!try matches(io, pinned, "edited\n")) return error.StaleHandle;
            return;
        }
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.ReplacementTimeout;
}

fn matches(io: Io, file: Io.File, expected: []const u8) !bool {
    var bytes: [64]u8 = undefined;
    const size = try file.readPositional(io, &.{&bytes}, 0);
    return std.mem.eql(u8, bytes[0..size], expected);
}

// Two independent traversals share one guest mount and vCPU. Only the parent
// reports results, after joining the second thread even on a failed walk.
pub fn parallel(io: Io, path: []const u8, out: Io.File) !void {
    const start = Io.Clock.awake.now(io);
    var other: anyerror!void = undefined;
    const worker = try std.Thread.spawn(.{}, parallelPeer, .{ path, &other });
    const result = repeated(io, path);
    worker.join();
    try result;
    try other;
    const elapsed = start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
    var msg: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&msg, "tree parallel visits={d} total_ns={d}\n", .{
        visits * 2, elapsed,
    });
    try out.writeStreamingAll(io, line);
}

fn parallelPeer(path: []const u8, result: *anyerror!void) void {
    var threaded: Io.Threaded = .init_single_threaded;
    result.* = repeated(threaded.io(), path);
}

fn repeated(io: Io, path: []const u8) !void {
    for (0..rounds + 1) |_| try walk(io, path);
}

test {
    _ = @import("incremental.zig");
    _ = @import("scale.zig");
}

pub const buildChild = @import("scale.zig").buildChild;
pub const firstPackage = @import("scale.zig").firstPackage;

test {
    _ = @import("assembly.zig");
}
