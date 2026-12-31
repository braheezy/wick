// Compose spec 2109aa20, 05-services.md devices and device_cgroup_rules.
const std = @import("std");
const policy = @import("../container/devices.zig");
const V = std.json.Value;
const A = std.mem.Allocator;
const Str = []const u8;

pub fn target(item: V) !Str {
    if (item == .string) {
        var parts = std.mem.splitScalar(u8, item.string, ':');
        const source = parts.first();
        return parts.next() orelse source;
    }
    return policy.textField(item, "target") orelse error.InvalidDevice;
}

fn normalize(a: A, item: V, config_only: bool) !V {
    const dest = try target(item);
    var permissions: ?Str = null;
    const source = if (item == .string) short: {
        var parts = std.mem.splitScalar(u8, item.string, ':');
        const path = parts.first();
        _ = parts.next();
        permissions = parts.next() orelse "rwm";
        if (parts.next() != null) return error.InvalidDevice;
        break :short path;
    } else long: {
        if (item.object.contains("permissions")) permissions = policy.textField(item, "permissions") orelse return error.InvalidDevice;
        if (item.object.count() != @as(usize, 2) + @intFromBool(permissions != null)) return error.InvalidDevice;
        break :long policy.textField(item, "source") orelse return error.InvalidDevice;
    };
    if (!config_only and !policy.allowed(source, dest, permissions orelse "rwm")) return error.UnsupportedDevice;
    var result: V = .{ .object = .empty };
    try result.object.put(a, "source", .{ .string = source });
    try result.object.put(a, "target", .{ .string = dest });
    if (permissions) |value| try result.object.put(a, "permissions", .{ .string = value });
    return result;
}

pub fn validate(a: A, list: V, rules: bool, config_only: bool) !void {
    if (list != .array or (!config_only and list.array.items.len > policy.nodes.len)) return error.InvalidDevice;
    for (list.array.items) |*item| {
        if (rules) {
            if (item.* != .string or (!config_only and !policy.rule(item.string))) return error.UnsupportedDevice;
        } else item.* = try normalize(a, item.*, config_only);
    }
}

pub fn write(writer: *std.json.Stringify, list: V) !void {
    try writer.objectField("Devices");
    try writer.beginArray();
    for (list.array.items) |item| {
        try writer.write(.{
            .PathOnHost = policy.textField(item, "source").?,
            .PathInContainer = policy.textField(item, "target").?,
            .CgroupPermissions = policy.textField(item, "permissions") orelse "rwm",
        });
    }
    try writer.endArray();
}
