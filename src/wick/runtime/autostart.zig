// macOS launchd.plist(5). Only write on explicit opt-in. Use Homebrew's
// stable symlink so an upgrade never leaves a versioned Cellar path here.
const std = @import("std");
const Str = []const u8;
const plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<plist version="1.0"><dict>
    \\  <key>Label</key><string>com.github.braheezy.wick</string>
    \\  <key>ProgramArguments</key>
    \\  <array><string>/opt/homebrew/bin/wick</string><string>engine</string><string>start</string></array>
    \\  <key>RunAtLoad</key><true/>
    \\</dict></plist>
    \\
;

pub fn configure(io: std.Io, a: std.mem.Allocator, home: Str, args: []const [:0]const u8) !void {
    if (args.len != 1) return error.ExpectedOnOrOff;
    const enable = std.mem.eql(u8, args[0], "on");
    if (!enable and !std.mem.eql(u8, args[0], "off")) return error.ExpectedOnOrOff;
    const folder = try std.fs.path.join(a, &.{ home, "Library", "LaunchAgents" });
    const name = "com.github.braheezy.wick.plist";
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ folder, name });
    var buf: [plist.len + 1]u8 = undefined;
    const existing = cwd.readFile(io, path, &buf) catch |err| switch (err) {
        error.FileNotFound => {
            if (!enable) return;
            try cwd.createDirPath(io, folder);
            const file = try cwd.createFile(io, path, .{ .exclusive = true });
            defer file.close(io);
            try file.writeStreamingAll(io, plist);
            return;
        },
        else => return err,
    };
    if (!std.mem.eql(u8, existing, plist)) return error.UnrecognizedLoginAgent;
    if (!enable) try cwd.deleteFile(io, path);
}
