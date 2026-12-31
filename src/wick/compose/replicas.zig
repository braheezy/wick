// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md scale.
const std = @import("std");
const wire = @import("wire.zig");
const Map = std.json.ObjectMap;
const Str = []const u8;

fn parse(raw: Str) !u16 {
    if (raw.len == 0) return error.InvalidReplicaCount;
    for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidReplicaCount;
    const n = std.fmt.parseInt(u16, raw, 10) catch return error.InvalidReplicaCount;
    if (n > wire.slots) return error.InvalidReplicaCount;
    return n;
}

pub fn normalize(service: *Map, check_consistency: bool) !void {
    if (service.getPtr("scale")) |value| {
        if (value.* != .string) return error.InvalidReplicaCount;
        const n = if (check_consistency)
            try parse(value.string)
        else
            std.fmt.parseInt(i32, value.string, 10) catch return error.InvalidReplicaCount;
        value.* = .{ .integer = n };
    }
}

pub fn count(service: Map) u16 {
    if (service.get("scale")) |n| return @intCast(n.integer);
    return 1;
}

// CLI overrides belong to this invocation. Neither count nor replica
// number enters the hash of the effective container settings.
pub const Overrides = struct {
    values: Map = .empty,

    pub fn add(self: *Overrides, arena: std.mem.Allocator, arg: Str) !void {
        if (self.values.contains(std.mem.sliceTo(arg, '='))) return error.Usage;
        try self.set(arena, arg);
    }

    pub fn set(self: *Overrides, arena: std.mem.Allocator, arg: Str) !void {
        const split = std.mem.findScalar(u8, arg, '=') orelse return error.Usage;
        const name = arg[0..split];
        if (name.len == 0) return error.Usage;
        try self.values.put(arena, name, .{ .integer = try parse(arg[split + 1 ..]) });
    }

    pub fn apply(self: Overrides, arena: std.mem.Allocator, services: Map) !void {
        for (self.values.keys(), self.values.values()) |key, n| {
            const item = services.getPtr(key) orelse return error.UnknownService;
            try item.object.put(arena, "scale", n);
        }
    }
};
