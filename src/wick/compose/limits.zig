// Compose spec 2109aa20513b6aa60c40c994b7b1496911734187
// 05-services.md cgroup_parent, cpus, mem_limit and pids_limit.
const std = @import("std");
const Limits = @import("../container/Limits.zig");
const Map = std.json.ObjectMap;
const Value = std.json.Value;

const Field = enum { mem_limit, cpus, pids_limit, cgroup_parent };

fn normalizeValue(arena: std.mem.Allocator, field: Field, value: *Value) !void {
    if (value.* != .string) return error.InvalidLimits;
    const raw = value.string;
    value.* = switch (field) {
        .cgroup_parent => blk: {
            _ = try @import("../container/CgroupParent.zig").parse(raw);
            break :blk value.*;
        },
        .mem_limit => .{ .string = try std.fmt.allocPrint(arena, "{d}", .{try Limits.memory(raw)}) },
        .pids_limit => .{ .integer = try Limits.pidLimit(raw) },
        .cpus => .{ .float = @as(f64, @floatFromInt(try Limits.cpus(raw))) / 1e9 },
    };
}

pub fn normalize(arena: std.mem.Allocator, service: *Map, diagnostic: *@import("model.zig").Diagnostic) !void {
    inline for (std.meta.tags(Field)) |field| {
        if (service.getPtr(@tagName(field))) |value| {
            diagnostic.field = @tagName(field);
            try normalizeValue(arena, field, value);
            if (field == .cgroup_parent and value.string.len == 0) {
                std.debug.assert(service.orderedRemove(@tagName(field)));
            }
        }
    }
}

pub fn resolve(service: Map) !Limits {
    var host = @import("../container/mount.zig").HostConfig{ .NetworkMode = "default" };
    if (service.get("cgroup_parent")) |v| host.CgroupParent = v.string;
    if (service.get("mem_limit")) |v| host.Memory = try std.fmt.parseInt(i64, v.string, 10);
    if (service.get("pids_limit")) |v| host.PidsLimit = v.integer;
    if (service.get("cpus")) |v| {
        if (v.float > 1) return error.InvalidLimits;
        host.NanoCpus = @intFromFloat(@round(v.float * 1e9));
    }
    return Limits.parse(host);
}
