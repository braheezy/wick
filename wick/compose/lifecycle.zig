// Compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md stop_grace_period. Engine v1.52 ContainerStop and
// ContainerRestart accept integral seconds. Never shorten a requested grace.
const std = @import("std");
const max_s = @import("../transport/protocol.zig").grace_max_s;
pub const default_s = 10;

pub fn seconds(raw: []const u8) !u8 {
    if (raw.len == 0) return error.InvalidTimeout;
    for (raw) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidTimeout;
    const value = std.fmt.parseInt(u16, raw, 10) catch return error.InvalidTimeout;
    if (value > max_s) return error.InvalidTimeout;
    return @intCast(value);
}

pub fn normalize(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const value = if (std.mem.endsWith(u8, raw, "ms")) blk: {
        const digits = raw[0 .. raw.len - 2];
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidTimeout;
        const ms = std.fmt.parseInt(u16, digits, 10) catch return error.InvalidTimeout;
        if (ms % 1000 != 0 or ms > max_s * 1000) return error.InvalidTimeout;
        break :blk ms / 1000;
    } else if (std.mem.endsWith(u8, raw, "s"))
        try seconds(raw[0 .. raw.len - 1])
    else
        return error.InvalidTimeout;
    return std.fmt.allocPrint(arena, "{d}s", .{value});
}

test "grace is exact and bounded by the guest protocol" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "0s", "30s", "2000ms" }, [_][]const u8{ "0s", "30s", "2s" }) |input, output|
        try t.expectEqualStrings(output, try normalize(arena.allocator(), input));
    for ([_][]const u8{ "1", "-1s", "31s", "30100ms", "1ms", "1_0s", "s" }) |bad|
        try t.expectError(error.InvalidTimeout, normalize(arena.allocator(), bad));
}
