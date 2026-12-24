// Wick control v1 uses a bank and an opaque local ID. Keep the first 32
// IDs byte-for-byte and reserve 0x80..0xdf for larger pools. The console
// carries raw bytes. No slot aliases an ASCII delimiter or a volume ACK.
const std = @import("std");

const ids = "123456789abcdefghijklmnopqrstuvw";
const extended = 0x80;
pub const bank_size = 128;
pub const base_max = 128;
pub const max = 1000;
pub const legacy = 2;

comptime {
    std.debug.assert(ids.len == 32);
    std.debug.assert(extended + bank_size - ids.len <= 256);
    std.debug.assert(max + 1 < 1023); // 10.74.0.0/22 gateway and broadcast.
    std.debug.assert(max <= 8 * bank_size);
    std.debug.assert(legacy <= max);
}

pub fn capacity(text: []const u8) !u16 {
    if (text.len == 0 or text.len > 4 or text[0] == '0') return error.InvalidSlotCount;
    var count: u16 = 0;
    for (text) |digit| {
        if (!std.ascii.isDigit(digit)) return error.InvalidSlotCount;
        count = count * 10 + (digit - '0');
    }
    if (count > max) return error.InvalidSlotCount;
    return @intCast(count);
}

// Wick control v1. In a pooled service frame, byte 1 carries the bank.
// Preserve the ASCII space for bank zero and all non-service messages.
pub fn bank(index: usize) u8 {
    std.debug.assert(index < max);
    return if (index < bank_size) ' ' else @intCast('0' + index / bank_size);
}

pub fn resolve(tag: u8, byte: u8, count: usize) !u16 {
    std.debug.assert(count > 0 and count <= max);
    const group: u16 = switch (tag) {
        ' ' => 0,
        '1'...'7' => tag - '0',
        else => return error.UnknownService,
    };
    const index = group * bank_size + try decode(byte, bank_size);
    if (index >= count) return error.UnknownService;
    return index;
}

pub fn id(slot: usize) u8 {
    std.debug.assert(slot < max);
    const index = slot % bank_size;
    if (index < ids.len) return ids[index];
    return @intCast(extended + index - ids.len);
}

pub fn decode(byte: u8, count: usize) !u8 {
    std.debug.assert(count > 0 and count <= bank_size);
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
    for ([_][]const u8{ "", "0", "01", "-1", "1001", "9999", "10000", "+1", "x" }) |bad| {
        try t.expectError(error.InvalidSlotCount, capacity(bad));
    }
    for (1..max + 1) |count| {
        for (0..count) |i| try t.expectEqual(i, try resolve(bank(i), id(i), count));
        try t.expectError(error.UnknownService, resolve(' ', '0', count));
        try t.expectError(error.UnknownService, resolve(if (count < max) bank(count) else '7', if (count < max) id(count) else 'x', count));
    }
    try t.expectError(error.UnknownService, resolve(' ', 'V', max));
    const names = paths("launch", false, "");
    try t.expectEqualStrings("launch", names[0]);
    try t.expectEqualStrings("launch-2", names[1]);
    try t.expectEqualStrings("launch-32", names[31]);
    try t.expectEqualStrings("launch-1000", names[max - 1]);
}

test "banked IDs reject unused and noncanonical wire values" {
    const t = std.testing;
    try t.expectEqual(128, try resolve('1', '1', max));
    try t.expectError(error.UnknownService, resolve('1', '1', 128));
    try t.expectError(error.UnknownService, resolve('7', 0xdf, max));
    try t.expectError(error.UnknownService, resolve('0', '1', max));
    try t.expectError(error.UnknownService, resolve('8', '1', max));
}
