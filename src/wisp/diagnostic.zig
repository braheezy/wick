pub fn main(init: std.process.Init) !void {
    if (!wisp.supportsHostTarget(builtin.target)) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "Wisp requires Apple Silicon macOS.\n");
        return error.UnsupportedHostTarget;
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "Wisp host target: aarch64-macos\n");
}

const builtin = @import("builtin");
const std = @import("std");
const wisp = @import("wisp");
