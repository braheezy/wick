const std = @import("std");
const linux = std.os.linux;

pub fn main(init: std.process.Init.Minimal) u8 {
    if (linux.getpid() != 1 or linux.getuid() != 65534) return 125;
    var hold = false;
    var output: []const u8 = "wick stdout\n";
    if (@import("options").tree) {
        const io = std.Io.Threaded.global_single_threaded.io();
        var args = std.process.Args.Iterator.init(init.args);
        _ = args.next();
        const argument = args.next();
        if (argument) |arg| {
            if (@import("options").scale and (std.mem.eql(u8, arg, "STREAM_BUILD") or
                std.mem.eql(u8, arg, "STALL_SMALL") or std.mem.eql(u8, arg, "STALL_LARGE")))
            {
                const stall: ?usize = if (std.mem.eql(u8, arg, "STREAM_BUILD")) null else if (std.mem.eql(u8, arg, "STALL_SMALL")) 4 else 16;
                streamBuild(io, stall) catch return 121;
                return 122; // The agent must cancel before publication.
            }
            if (@import("options").scale and std.mem.startsWith(u8, arg, "INDEX")) {
                @import("tree").buildChild(io, arg) catch return 121;
                return 0;
            }
            if (@import("options").cache and std.mem.eql(u8, arg, "EDITS")) {
                @import("replay/edits.zig").run(io) catch |err| {
                    var buf: [96]u8 = undefined;
                    const line = std.fmt.bufPrint(&buf, "edit error {s}\n", .{@errorName(err)}) catch return 123;
                    _ = linux.write(1, line.ptr, line.len);
                    return 123;
                };
                return 0;
            }
            if (std.mem.eql(u8, arg, "INSPECT")) {
                const message = "inspecting /src\n";
                if (linux.write(2, message, message.len) != message.len) return 126;
                checkSource(io) catch return 124;
                return 0;
            }
            if (@import("options").cache and std.mem.eql(u8, arg, "BUILD")) {
                trySource(io) catch return 124;
                const result = @import("cache.zig").run(io, .BLD) catch return 122;
                if (linux.write(1, result.ptr, result.len) != result.len) return 126;
                return 0;
            }
            if (@import("options").network and (std.mem.eql(u8, arg, "MIX") or
                std.mem.eql(u8, arg, "MIXTAIL"))) return mixed(io, arg.len == 7) catch 115;
            if (std.mem.eql(u8, arg, "SILENT")) {
                if (linux.nanosleep(&.{ .sec = 2, .nsec = 0 }, null) != 0) return 118;
                return 117;
            }
            if (std.mem.eql(u8, arg, "PAUSE_OUT")) return pauseRecord(false);
            if (std.mem.eql(u8, arg, "PAUSE_ERR")) return pauseRecord(true);
            if (std.mem.eql(u8, arg, "DELAYED")) return produce(true, null, true);
            if (std.mem.eql(u8, arg, "BINARY")) return produce(false, null, false);
            const writer = std.mem.eql(u8, arg, "CACHE");
            if (writer or std.mem.eql(u8, arg, "TAIL")) {
                if (@import("options").network) @import("network/network.zig").isolated() catch return 118;
                if (!writer) return produce(true, null, false);
                var progress = CacheProgress{ .io = io, .stage_partial = true };
                return produce(true, &progress, false);
            }
        }
        if (argument) |arg| hold = std.mem.eql(u8, arg, "HOLD");
        if (argument != null and !hold) {
            const arg = argument.?;
            const mode = std.meta.stringToEnum(@import("transport/protocol.zig").Mode, arg) orelse return 120;
            trySource(io) catch return 124;
            if (@import("options").cache) {
                const result = if (mode.connected())
                    @import("network/network.zig").concurrent(io, mode)
                else
                    @import("cache.zig").run(io, mode);
                output = result catch |err| {
                    var buf: [96]u8 = undefined;
                    const message = std.fmt.bufPrint(&buf, "tree cache error {s}\n", .{@errorName(err)}) catch return 122;
                    _ = linux.write(1, message.ptr, message.len);
                    return 122;
                };
            } else checkSource(io) catch return 124;
        } else {
            if (hold) trySource(io) catch return 124;
            if (@import("options").network) @import("network/network.zig").isolated() catch return 118;
            for ([_][]const u8{ "/src", "/cache" }) |path| {
                if (hold and std.mem.eql(u8, path, "/src")) continue;
                const dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 123;
                defer dir.close(io);
                var it = dir.iterateAssumeFirstIteration();
                if ((it.next(io) catch return 123) != null) return 123;
            }
        }
    }
    const diagnostic = "wick stderr\n";
    if (linux.write(1, output.ptr, output.len) != output.len) return 126;
    if (hold) {
        if (linux.nanosleep(&.{ .sec = 10, .nsec = 0 }, null) != 0) return 127;
        return 128;
    }
    if (linux.write(2, diagnostic, diagnostic.len) != diagnostic.len) return 126;
    return 7;
}

fn trySource(io: std.Io) !void {
    const out = std.Io.File.stdout();

    try out.writeStreamingAll(io, "ready\n");
    const raw = linux.openat(linux.AT.FDCWD, "/src/pkg0/mod0.zig", .{ .ACCMODE = .WRONLY }, 0);
    if (raw <= std.math.maxInt(i32)) {
        _ = linux.close(@intCast(raw));
        return error.WritableSource;
    }
    if (linux.errno(raw) != .ROFS and linux.errno(raw) != .ACCES) return error.UnexpectedWriteError;
}

fn checkSource(io: std.Io) !void {
    const tree = @import("tree");
    const out = std.Io.File.stdout();
    if (@import("options").tree_watch) return tree.watch(io, "/src", out);
    try tree.measureSpaced(io, "/src", out, "wick", @import("options").intermittent);
}

const CacheProgress = struct {
    io: std.Io,
    hits: u64 = 0,
    stage_partial: bool = false,
    elapsed: u64 = 0,
};

fn produce(tail: bool, progress: ?*CacheProgress, delayed: bool) u8 {
    const binary = @import("transport/binary.zig");
    var bytes: [binary.record]u8 = undefined;
    for (0..binary.batches * 4) |index| {
        if (progress) |cache| {
            if (index % 128 == 0) {
                const start = std.Io.Clock.awake.now(cache.io);
                const refresh = @import("cache.zig").refresh;
                const hit = refresh(cache.io, index % 512 == 0) catch return 114;
                if (index == 0 and cache.stage_partial) {
                    @import("cache.zig").interruptReplacement() catch return 114;
                }
                cache.hits += @intFromBool(hit);
                const end = std.Io.Clock.awake.now(cache.io);
                cache.elapsed += @intCast(start.durationTo(end).toNanoseconds());
            }
        }
        binary.fill(&bytes, @intCast(index));
        const fd: i32 = if (index % 2 == 0) 1 else 2;
        if (delayed and index == 1) {
            if (linux.write(fd, &bytes, binary.tail) != binary.tail) return 126;
            if (linux.nanosleep(&.{ .sec = 0, .nsec = 20_000_000 }, null) != 0) return 118;
            const rest = bytes[binary.tail..];
            if (linux.write(fd, rest, rest.len) != rest.len) return 126;
        } else if (linux.write(fd, &bytes, bytes.len) != bytes.len) return 126;
    }
    if (tail) {
        binary.fill(&bytes, binary.batches * 4);
        if (linux.write(1, &bytes, binary.tail) != binary.tail) return 127;
    }
    return 7;
}

fn mixed(io: std.Io, tail: bool) !u8 {
    var trial = @import("network/network.zig").Trial{
        .local = false,
        .windowed = false,
        .http_trial = false,
    };
    const thread = try std.Thread.spawn(.{}, @import("network/network.zig").Trial.worker, .{&trial});
    var progress = CacheProgress{ .io = io };
    const before = trial.completed.load(.monotonic);
    const code = produce(tail, &progress, false);
    const overlap = trial.completed.load(.monotonic) - before;
    thread.join();
    if (code != 7) return code;
    var buf: [32]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], try trial.elapsed, .little);
    std.mem.writeInt(u64, buf[8..16], overlap, .little);
    std.mem.writeInt(u64, buf[16..24], progress.hits, .little);
    std.mem.writeInt(u64, buf[24..32], progress.elapsed, .little);
    if (linux.write(1, &buf, buf.len) != buf.len) return 116;
    return 7;
}

// The probe must reap this job before the producer timeout, without
// publishing the incomplete record or waiting for another pipe write.
fn pauseRecord(stderr: bool) u8 {
    const binary = @import("transport/binary.zig");
    var bytes: [binary.record]u8 = undefined;
    binary.fill(&bytes, 0);
    if (stderr and linux.write(1, &bytes, bytes.len) != bytes.len) return 126;
    if (linux.write(if (stderr) 2 else 1, &bytes, binary.tail) != binary.tail) return 126;
    if (linux.nanosleep(&.{ .sec = 2, .nsec = 0 }, null) != 0) return 118;
    return 117;
}

// A disposable second job starts an index and emits ordered diagnostics.
// The agent revokes it after 64 records, while both pipes still hold data.
fn streamBuild(io: std.Io, stall: ?usize) !void {
    const wire = @import("transport/binary.zig");
    var token: [1]u8 = undefined;
    if (linux.read(0, &token, 1) != 1 or token[0] < 'A' or token[0] > 'T') return error.BadJob;
    const file = try std.Io.Dir.cwd().openFile(io, "/src/.batch", .{ .follow_symlinks = false });
    defer file.close(io);
    var step: [1]u8 = undefined;
    if (try file.readPositional(io, &.{&step}, 2) != 1 or step[0] != token[0] - '@') return error.StaleBatch;
    const digest = try @import("tree").firstPackage(io);
    var bytes: [wire.record]u8 = undefined;
    for (0..84) |index| {
        if (stall == index) {
            var release: [1]u8 = undefined;
            if (linux.read(0, &release, 1) != 1 or release[0] != token[0]) return error.BadCredit;
        }
        wire.fill(&bytes, (@as(u32, token[0]) << 16) | @as(u32, @intCast(index)));
        if (index == 0) bytes[4..36].* = digest;
        const fd: i32 = if (index % 2 == 0) 1 else 2;
        if (linux.write(fd, &bytes, bytes.len) != bytes.len) return error.StreamWrite;
    }
}
