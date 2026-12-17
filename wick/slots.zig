// Wick control v1 assigns one ASCII digit per detached service. Internal
// indices are zero-based. Only the session's configured prefix is addressable.
const std = @import("std");

pub const max = 2;
pub const legacy = 2;

comptime {
    std.debug.assert(legacy <= max);
    std.debug.assert(max <= 9);
}

pub fn capacity(text: []const u8) !u8 {
    if (text.len != 1 or text[0] < '1' or text[0] > '0' + max) {
        return error.InvalidSlotCount;
    }
    return text[0] - '0';
}

pub fn id(index: usize) u8 {
    std.debug.assert(index < max);
    return '1' + @as(u8, @intCast(index));
}

pub fn decode(digit: u8, count: usize) !u8 {
    std.debug.assert(count > 0 and count <= max);
    if (digit < '1' or digit - '1' >= count) return error.UnknownService;
    return digit - '1';
}

// Precompute all filesystem paths once. Preserve the unsuffixed first
// launch, archive and cgroup names used by serial sessions.
pub fn paths(
    comptime prefix: []const u8,
    comptime numbered: bool,
    comptime suffix: []const u8,
) [max][:0]const u8 {
    var result: [max][:0]const u8 = undefined;
    inline for (0..max) |i| {
        const tag = if (numbered) std.fmt.comptimePrint("{d}", .{i + 1}) else if (i == 0)
            ""
        else
            std.fmt.comptimePrint("-{d}", .{i + 1});
        result[i] = prefix ++ tag ++ suffix;
    }
    return result;
}

test "capacity bounds external service digits and preserves v1 paths" {
    const t = std.testing;
    for ([_][]const u8{ "", "0", "01", "-1", "10", "x" }) |bad| {
        try t.expectError(error.InvalidSlotCount, capacity(bad));
    }
    for (1..max + 1) |count| {
        for (0..count) |i| try t.expectEqual(i, try decode(id(i), count));
        try t.expectError(error.UnknownService, decode('0', count));
        try t.expectError(error.UnknownService, decode('1' + @as(u8, @intCast(count)), count));
    }
    const names = paths("launch", false, "");
    try t.expectEqualStrings("launch", names[0]);
    try t.expectEqualStrings("launch-2", names[1]);
}
