// compose-go v2.17.0 types/types.go FileMode.DecodeMapstructure and String.
// YAML integers are already numeric. Quoted and interpolated strings default
// to octal. Config preserves uint32 modes. Launch permits only rwx bits.
const std = @import("std");
const Value = std.json.Value;
const Str = []const u8;

// Compose 5.8.1 config omits empty optional string fields. An explicit
// empty secret target suppresses the default path in the rendered model.
pub fn prepare(grant: *std.json.ObjectMap) bool {
    @import("resource_metadata.zig").removeExtensions(grant);
    const had_target = grant.contains("target");
    for ([_]Str{ "target", "uid", "gid" }) |key| {
        const field = grant.get(key) orelse continue;
        if (field == .string and field.string.len == 0) _ = grant.orderedRemove(key);
    }
    return had_target;
}

fn modeBits(raw: Str, number: bool) !u32 {
    if (raw.len == 0) return error.InvalidGrantMode;
    const base: u8 = if (raw.len > 1 and raw[0] == '0' and std.mem.findScalar(u8, "xXbBoO", raw[1]) != null)
        0
    else if (number and raw[0] != '0')
        10
    else
        8;
    return std.fmt.parseUnsigned(u32, raw, base) catch return error.InvalidGrantMode;
}

pub fn permissions(raw: Str, number: bool) !u9 {
    return std.math.cast(u9, try modeBits(raw, number)) orelse error.InvalidGrantMode;
}

pub fn normalized(a: std.mem.Allocator, raw: Str, number: bool, launch: bool) !Value {
    const mode = if (launch) try permissions(raw, number) else try modeBits(raw, number);
    return .{ .string = try std.fmt.allocPrint(a, "0{o}", .{mode}) };
}

pub fn owner(raw: Str) !u32 {
    if (raw.len == 0 or std.mem.indexOfNone(u8, raw, "0123456789") != null) return error.InvalidConfigOwner;
    const id = std.fmt.parseUnsigned(u32, raw, 10) catch return error.InvalidConfigOwner;
    if (id == std.math.maxInt(u32)) return error.InvalidConfigOwner;
    return id;
}

test "grant modes distinguish YAML numbers and octal strings" {
    const t = std.testing;
    try t.expectEqual(0o644, try permissions("420", true));
    try t.expectEqual(0o420, try permissions("420", false));
    for ([_]Str{ "0644", "0o644", "0x1a4" }) |raw| try t.expectEqual(0o644, try permissions(raw, false));
    try t.expectError(error.InvalidGrantMode, permissions("04755", false));
    try t.expectError(error.InvalidConfigOwner, owner("4294967295"));
}
