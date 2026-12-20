// BuildKit release download only. Verification and extraction live in provision.zig.
const std = @import("std");
pub fn fetch(io: std.Io, dest: []const u8) !void {
    try @import("../runtime/util.zig").run(io, &.{ "curl", "-fLsS", "--proto", "=https", "--max-filesize", "134217728", "--max-time", "300", "-o", dest, "https://github.com/moby/buildkit/releases/download/v0.26.2/buildkit-v0.26.2.linux-arm64.tar.gz" }, null);
}
