const std = @import("std");
pub fn main(init: std.process.Init.Minimal) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    var buf: [32]u8 = undefined;
    if (!std.mem.eql(u8, try cwd.readFile(io, "data", &buf), "upper")) return error.BadData;
    if (!std.mem.eql(u8, try cwd.readFile(io, "opaque/upper", &buf), "keep")) return error.Opaque;
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const arg = args.next() orelse return error.NoArg;
    if (std.mem.eql(u8, arg, "volume-write")) {
        try cwd.writeFile(io, .{ .sub_path = "/data/value", .data = "from-wick\n" });
        return;
    }
    if (std.mem.eql(u8, arg, "volume-read")) {
        if (cwd.writeFile(io, .{ .sub_path = "/data/denied", .data = "bad" })) {
            return error.WritableVolume;
        } else |err| if (err != error.ReadOnlyFileSystem) return err;
        const data = try cwd.readFile(io, "/data/value", &buf);
        try std.Io.File.stdout().writeStreamingAll(io, data);
        return;
    }
    const guard = std.mem.eql(u8, arg, "volume-guard");
    if (guard or std.mem.eql(u8, arg, "volume-empty")) {
        if (cwd.access(io, "/data/value", .{})) return error.Leak else |err| {
            if (err != error.FileNotFound) return err;
        }
        if (guard) try cwd.writeFile(io, .{ .sub_path = "/data/value", .data = "guard\n" });
        return;
    }
    if (std.mem.eql(u8, arg, "exec")) {
        const marker = try cwd.readFile(io, "marker", &buf);
        if (!std.mem.eql(u8, marker, "written")) return error.NoMarker;
        try std.Io.File.stdout().writeStreamingAll(io, "written\x00\n");
        try std.Io.File.stderr().writeStreamingAll(io, "diagnostic");
        std.process.exit(9);
    }
    for ([_][]const u8{ "removed", "marker", "opaque/lower", "/fixture" }) |name| {
        if (cwd.access(io, name, .{})) return error.Leak else |err| if (err != error.FileNotFound) return err;
    }
    try cwd.writeFile(io, .{ .sub_path = "marker", .data = "written" });
    if (std.mem.eql(u8, arg, "service")) {
        try std.Io.File.stdout().writeStreamingAll(io, "service started\nsecond line\n");
        try std.Io.File.stderr().writeStreamingAll(io, "diagnostic\n");
        try std.Io.sleep(io, .fromSeconds(60), .awake);
        return;
    }
    if (std.mem.eql(u8, arg, "timeout")) {
        try std.Io.sleep(io, .fromSeconds(15), .awake);
        return error.MissedTimeout;
    }
    if (std.mem.eql(u8, arg, "overflow") or std.mem.eql(u8, arg, "noisy")) {
        const block: [4096]u8 = @splat('x');
        for (0..64) |_| try std.Io.File.stdout().writeStreamingAll(io, &block);
        if (std.mem.eql(u8, arg, "noisy")) return;
        return error.MissedOutputLimit;
    }
    if (std.mem.eql(u8, arg, "fail")) {
        try std.Io.File.stderr().writeStreamingAll(io, "diagnostic\n");
        std.process.exit(9);
    }
    try std.Io.File.stdout().writeStreamingAll(io, arg);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");
}
