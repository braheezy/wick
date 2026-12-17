// Wick control v1 uses a single byte per service. Lowercase IDs keep
// uppercase volume ACKs distinct and preserve all decimal run IDs.
const std = @import("std");

const ids = "123456789abcdefghijklmnopqrstuvw";
pub const max = ids.len;
pub const legacy = 2;

comptime {
    std.debug.assert(max == 32);
    std.debug.assert(legacy <= max);
}

pub fn capacity(text: []const u8) !u8 {
    if (text.len == 0 or text.len > 2 or text[0] == '0') return error.InvalidSlotCount;
    var count: u8 = 0;
    for (text) |digit| {
        if (!std.ascii.isDigit(digit)) return error.InvalidSlotCount;
        count = count * 10 + (digit - '0');
    }
    if (count > max) return error.InvalidSlotCount;
    return count;
}

pub fn id(index: usize) u8 {
    std.debug.assert(index < max);
    return ids[index];
}

pub fn decode(byte: u8, count: usize) !u8 {
    std.debug.assert(count > 0 and count <= max);
    const index = std.mem.indexOfScalar(u8, ids[0..count], byte) orelse
        return error.UnknownService;
    return @intCast(index);
}

// Precompute all filesystem paths once. Preserve the unsuffixed first
// launch, archive and cgroup names used by serial sessions.
pub fn paths(
    comptime prefix: []const u8,
    comptime numbered: bool,
    comptime suffix: []const u8,
) [max][:0]const u8 {
    @setEvalBranchQuota(1000 * max);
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

test "capacity bounds external service IDs and preserves v1 paths" {
    const t = std.testing;
    for ([_][]const u8{ "", "0", "01", "-1", "33", "99", "100", "+1", "x" }) |bad| {
        try t.expectError(error.InvalidSlotCount, capacity(bad));
    }
    for (1..max + 1) |count| {
        for (0..count) |i| try t.expectEqual(i, try decode(id(i), count));
        try t.expectError(error.UnknownService, decode('0', count));
        try t.expectError(error.UnknownService, decode(if (count < max) id(count) else 'x', count));
    }
    try t.expectError(error.UnknownService, decode('V', max));
    const names = paths("launch", false, "");
    try t.expectEqualStrings("launch", names[0]);
    try t.expectEqualStrings("launch-2", names[1]);
    try t.expectEqualStrings("launch-32", names[max - 1]);
}
