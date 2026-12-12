const std = @import("std");
const linux = std.os.linux;

pub fn main(init: std.process.Init.Minimal) u8 {
    if (linux.getpid() != 1 or linux.getuid() != 65534) return 125;
    if (@import("options").tree) {
        const io = std.Io.Threaded.global_single_threaded.io();
        var args = std.process.Args.Iterator.init(init.args);
        _ = args.next();
        if (args.next()) |_| {
            checkSource(io) catch return 124;
        } else {
            const dir = std.Io.Dir.cwd().openDir(io, "/src", .{ .iterate = true }) catch return 123;
            defer dir.close(io);
            var it = dir.iterateAssumeFirstIteration();
            if ((it.next(io) catch return 123) != null) return 123;
        }
    }
    const output = "wick stdout\n";
    const diagnostic = "wick stderr\n";
    if (linux.write(1, output, output.len) != output.len) return 126;
    if (linux.write(2, diagnostic, diagnostic.len) != diagnostic.len) return 126;
    return 7;
}

fn checkSource(io: std.Io) !void {
    const out = std.Io.File.stdout();
    const tree = @import("tree");
    try out.writeStreamingAll(io, "ready\n");
    const raw = linux.openat(linux.AT.FDCWD, "/src/pkg0/mod0.zig", .{ .ACCMODE = .WRONLY }, 0);
    if (raw <= std.math.maxInt(i32)) {
        _ = linux.close(@intCast(raw));
        return error.WritableSource;
    }
    if (linux.errno(raw) != .ROFS and linux.errno(raw) != .ACCES) return error.UnexpectedWriteError;
    if (@import("options").tree_watch) return tree.watch(io, "/src", out);
    try tree.measureSpaced(io, "/src", out, "wick", @import("options").intermittent);
}
