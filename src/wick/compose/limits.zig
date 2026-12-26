// Compose spec 2109aa20513b6aa60c40c994b7b1496911734187 deploy.md
// resources.limits and 05-services.md cpus, mem_limit and pids_limit.
const std = @import("std");
const fields = @import("compose_fields");
const Limits = @import("../container/Limits.zig");
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const Str = []const u8;

const keys = [_]struct { service: Str, field: fields.DeployLimits }{
    .{ .service = "mem_limit", .field = .memory },
    .{ .service = "cpus", .field = .cpus },
    .{ .service = "pids_limit", .field = .pids },
};

fn nested(service: Map) !Map {
    const deploy = service.get("deploy") orelse return .empty;
    const resources = deploy.object.get("resources") orelse return .empty;
    if (resources != .object) return error.InvalidLimits;
    for (resources.object.keys()) |key| {
        const field = std.meta.stringToEnum(fields.DeployResources, key) orelse return error.UnknownDeployField;
        if (field != .limits) return error.UnsupportedDeployResource;
    }
    const limits = resources.object.get("limits") orelse return .empty;
    if (limits != .object) return error.InvalidLimits;
    for (limits.object.keys()) |key| {
        _ = std.meta.stringToEnum(fields.DeployLimits, key) orelse return error.UnknownDeployField;
    }
    return limits.object;
}

fn normalizeValue(arena: std.mem.Allocator, field: fields.DeployLimits, value: *Value) !void {
    if (value.* != .string) return error.InvalidLimits;
    const raw = value.string;
    value.* = switch (field) {
        .memory => .{ .string = try std.fmt.allocPrint(arena, "{d}", .{try Limits.memory(raw)}) },
        .pids => .{ .integer = try Limits.pidLimit(raw) },
        .cpus => .{ .float = @as(f64, @floatFromInt(try Limits.cpus(raw))) / 1e9 },
    };
}

pub fn normalize(arena: std.mem.Allocator, service: *Map, diagnostic: *@import("model.zig").Diagnostic) !void {
    diagnostic.field = "deploy.resources";
    const limits = try nested(service.*);
    inline for (keys) |key| {
        const local = service.getPtr(key.service);
        const deployed = limits.getPtr(@tagName(key.field));
        diagnostic.field = key.service;
        if (local) |value| try normalizeValue(arena, key.field, value);
        diagnostic.field = "deploy.resources.limits." ++ @tagName(key.field);
        if (deployed) |value| try normalizeValue(arena, key.field, value);
        if (local != null and deployed != null) {
            if (!same(key.field, local.?.*, deployed.?.*)) return error.ConflictingResourceLimits;
        }
    }
}

fn same(field: fields.DeployLimits, a: Value, b: Value) bool {
    return switch (field) {
        .memory => std.mem.eql(u8, a.string, b.string),
        .cpus => a.float == b.float,
        .pids => a.integer == b.integer,
    };
}

pub fn resolve(service: Map) !Limits {
    const limits = try nested(service);
    var host = @import("../container/mount.zig").HostConfig{ .NetworkMode = "default" };
    if (limits.get("memory") orelse service.get("mem_limit")) |v| host.Memory = try std.fmt.parseInt(i64, v.string, 10);
    if (limits.get("pids") orelse service.get("pids_limit")) |v| host.PidsLimit = v.integer;
    if (limits.get("cpus") orelse service.get("cpus")) |v| {
        if (v.float > 1) return error.InvalidLimits;
        host.NanoCpus = @intFromFloat(@round(v.float * 1e9));
    }
    return Limits.parse(host);
}
