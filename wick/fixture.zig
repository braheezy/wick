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
            if (std.mem.eql(u8, arg, "BINARY")) return produce(false);
            if (std.mem.eql(u8, arg, "TAIL")) return produce(true);
        }
        if (argument) |arg| hold = std.mem.eql(u8, arg, "HOLD");
        if (argument != null and !hold) {
            const arg = argument.?;
            const mode = std.meta.stringToEnum(@import("protocol.zig").Mode, arg) orelse return 120;
            trySource(io) catch return 124;
            if (@import("options").cache) {
                const result = if (mode.connected())
                    @import("network.zig").concurrent(io, mode)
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
            if (@import("options").network) @import("network.zig").isolated() catch return 118;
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

fn produce(tail: bool) u8 {
    const binary = @import("binary.zig");
    var bytes: [binary.record]u8 = undefined;
    for (0..binary.batches * 4) |index| {
        binary.fill(&bytes, @intCast(index));
        const fd: i32 = if (index % 2 == 0) 1 else 2;
        if (linux.write(fd, &bytes, bytes.len) != bytes.len) return 126;
    }
    if (tail) {
        binary.fill(&bytes, binary.batches * 4);
        if (linux.write(1, &bytes, binary.tail) != binary.tail) return 127;
    }
    return 7;
}
