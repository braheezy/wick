// Wick observer v1. Only validated full IDs from the local Compose pool
// select requests. Never forward a guest path or serialize a raw inspection.
const std = @import("std");
const wire = @import("../compose/wire.zig");

const Str = []const u8;
pub fn labels(a: std.mem.Allocator, owner: wire.Owner, input: std.json.Value) !std.json.Value {
    if (input != .object) return error.InvalidLabels;
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "com.docker.compose.project", .{ .string = owner.project });
    try map.put(a, "com.docker.compose.service", .{ .string = owner.service });
    for ([_]Str{ "com.datadoghq.tags.service", "com.datadoghq.tags.env", "com.datadoghq.tags.version" }) |key| {
        const value = input.object.get(key) orelse continue;
        if (value != .string or value.string.len > 200) return error.InvalidMonitorLabel;
        try map.put(a, key, value);
    }
    return .{ .object = map };
}

test "allowlist excludes arbitrary labels and preserves authoritative project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"secret":"hidden","com.docker.compose.project":"other","com.datadoghq.ad.logs":"private","com.datadoghq.tags.env":"dev"}
    , .{});
    const filtered = try labels(a, .{ .project = "mine", .service = "api", .hash = "" }, input);
    try std.testing.expectEqual(3, filtered.object.count());
    try std.testing.expectEqualStrings("mine", filtered.object.get("com.docker.compose.project").?.string);
    try std.testing.expectEqualStrings("dev", filtered.object.get("com.datadoghq.tags.env").?.string);
}
