//! Docker CLI v29.10.2 cli/command/container/hijack.go and moby/term v0.5.2 ascii.go ToBytes.
const std = @import("std");

pub const count_max = 256;
pub const default = "\x10\x11";

pub fn parse(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var buffer: [count_max]u8 = undefined;
    return arena.dupe(u8, try parseInto(text, &buffer));
}

pub fn parseInto(text: []const u8, buffer: *[count_max]u8) ![]const u8 {
    if (text.len == 0) return default;
    const count = std.mem.count(u8, text, ",") + 1;
    if (count > buffer.len) return error.InvalidDetachKeys;
    const keys = buffer[0..count];
    var tokens = std.mem.splitScalar(u8, text, ',');
    for (keys) |*key| key.* = try decode(tokens.next().?);
    return keys;
}

// The Engine API uses form-encoded query values.
pub fn parseQuery(value: []const u8, buffer: *[count_max]u8) ![]const u8 {
    var text: [count_max * 7 * 3]u8 = undefined;
    if (value.len > text.len) return error.InvalidDetachKeys;
    @memcpy(text[0..value.len], value);
    for (text[0..value.len]) |*byte| if (byte.* == '+') {
        byte.* = ' ';
    };
    return parseInto(std.Uri.percentDecodeInPlace(text[0..value.len]), buffer);
}

fn decode(token: []const u8) !u8 {
    if (token.len == 1) return token[0];
    if (std.mem.eql(u8, token, "DEL")) return 127;
    if (token.len != 6 or !std.mem.startsWith(u8, token, "ctrl-"))
        return error.InvalidDetachKeys;
    return switch (token[5]) {
        'a'...'z' => token[5] - 'a' + 1,
        '@', '['...'_' => token[5] - '@',
        else => error.InvalidDetachKeys,
    };
}

pub const Match = struct { send: usize, retain: usize = 0, detached: bool = false };

// Keep only a suffix which could become an escape sequence on the next read.
// Ordinary bytes before a complete match still belong to the container.
pub fn scan(keys: []const u8, bytes: []const u8) Match {
    if (keys.len == 0) return .{ .send = bytes.len };
    std.debug.assert(keys.len <= count_max);
    if (std.mem.indexOf(u8, bytes, keys)) |offset|
        return .{ .send = offset, .detached = true };
    var retain = @min(keys.len - 1, bytes.len);
    while (retain != 0) : (retain -= 1) {
        if (std.mem.endsWith(u8, bytes, keys[0..retain])) break;
    }
    return .{ .send = bytes.len - retain, .retain = retain };
}

test "detach key grammar and interrupted or overlapping prefixes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings(default, try parse(arena.allocator(), ""));
    try t.expectEqualStrings(
        "\x00\x01x\x1b\x1c\x1d\x1e\x1f\x7f",
        try parse(arena.allocator(), "ctrl-@,ctrl-a,x,ctrl-[,ctrl-\\,ctrl-],ctrl-^,ctrl-_,DEL"),
    );
    for ([_][]const u8{ "ctrl-A", "ctrl-1", "a,", ",a", "shift-a" }) |bad|
        try t.expectError(error.InvalidDetachKeys, parse(arena.allocator(), bad));
    var query: [count_max]u8 = undefined;
    try t.expectEqualStrings("\x01+ ", try parseQuery("ctrl-a%2C%2B%2C+", &query));
    try t.expectEqual(Match{ .send = 1, .retain = 2 }, scan("aab", "xaa"));
    try t.expectEqual(Match{ .send = 1, .detached = true }, scan("aab", "aaabtail"));
    try t.expectEqual(Match{ .send = 3 }, scan("aab", "aax"));
}
