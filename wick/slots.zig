// Wick control v1 uses one opaque byte per service. Keep the first 32
// IDs byte-for-byte and reserve 0x80..0xdf for larger pools. The console
// carries raw bytes. No slot aliases an ASCII delimiter or a volume ACK.
const std = @import("std");

const ids = "123456789abcdefghijklmnopqrstuvw";
const extended = 0x80;
pub const max = 128;
pub const legacy = 2;

comptime {
    std.debug.assert(ids.len == 32);
    std.debug.assert(extended + max - ids.len <= 256);
    std.debug.assert(max + 1 < 255); // 10.74.0.0/24 gateway and broadcast.
    std.debug.assert(legacy <= max);
}

pub fn capacity(text: []const u8) !u8 {
    if (text.len == 0 or text.len > 3 or text[0] == '0') return error.InvalidSlotCount;
    var count: u16 = 0;
    for (text) |digit| {
        if (!std.ascii.isDigit(digit)) return error.InvalidSlotCount;
        count = count * 10 + (digit - '0');
    }
    if (count > max) return error.InvalidSlotCount;
    return @intCast(count);
}

pub fn id(index: usize) u8 {
    std.debug.assert(index < max);
    if (index < ids.len) return ids[index];
    return @intCast(extended + index - ids.len);
}

pub fn decode(byte: u8, count: usize) !u8 {
    std.debug.assert(count > 0 and count <= max);
    const index: usize = switch (byte) {
        '1'...'9' => byte - '1',
        'a'...'w' => 9 + (byte - 'a'),
        extended...255 => ids.len + (byte - extended),
        else => return error.UnknownService,
    };
    if (index >= count) return error.UnknownService;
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
    for ([_][]const u8{ "", "0", "01", "-1", "129", "256", "999", "1000", "+1", "x" }) |bad| {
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
    try t.expectEqualStrings("launch-32", names[31]);
    try t.expectEqualStrings("launch-128", names[max - 1]);
}
