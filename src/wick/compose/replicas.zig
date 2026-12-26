// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md scale and deploy.md mode, replicas and endpoint_mode.
// Docker Compose 5.8.1 config includes empty resources and placement maps.
const std = @import("std");
const wire = @import("wire.zig");
const Deployment = @import("compose_fields").Deployment;
const Map = std.json.ObjectMap;
const Str = []const u8;

fn parse(raw: Str) !u16 {
    if (raw.len == 0) return error.InvalidReplicaCount;
    for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidReplicaCount;
    const n = std.fmt.parseInt(u16, raw, 10) catch return error.InvalidReplicaCount;
    if (n > wire.slots) return error.InvalidReplicaCount;
    return n;
}

pub fn normalize(arena: std.mem.Allocator, service: *Map) !void {
    if (service.getPtr("scale")) |value| {
        if (value.* != .string) return error.InvalidReplicaCount;
        const n = try parse(value.string);
        value.* = .{ .integer = n };
    }
    const deploy = service.getPtr("deploy") orelse return;
    if (deploy.* != .object) return error.ExpectedDeployment;
    for (deploy.object.keys(), deploy.object.values()) |key, *v| {
        const field = std.meta.stringToEnum(Deployment, key) orelse return error.UnknownDeployField;
        switch (field) {
            .resources => {},
            .mode => {
                if (v.* != .string or !std.mem.eql(u8, v.string, "replicated"))
                    return error.UnsupportedDeployMode;
            },
            .endpoint_mode => {
                if (v.* != .string or (!std.mem.eql(u8, v.string, "dnsrr") and
                    !std.mem.eql(u8, v.string, "vip")))
                    return error.UnsupportedEndpointMode;
            },
            .replicas => {
                if (v.* != .string) return error.InvalidReplicaCount;
                const n = try parse(v.string);
                v.* = .{ .integer = n };
                if (service.get("scale")) |scale| {
                    if (scale.integer != v.integer) return error.ConflictingReplicaCount;
                }
            },
            else => return error.UnsupportedDeployField,
        }
    }
    if (!deploy.object.contains("resources")) try deploy.object.put(arena, "resources", .{ .object = .empty });
    try deploy.object.put(arena, "placement", .{ .object = .empty });
}

pub fn count(service: Map) u16 {
    if (service.get("scale")) |n| return @intCast(n.integer);
    if (service.get("deploy")) |deploy| {
        if (deploy.object.get("replicas")) |n| return @intCast(n.integer);
    }
    return 1;
}

// CLI overrides belong to this invocation. Neither count nor replica
// number enters the hash of the effective container settings.
pub const Overrides = struct {
    values: Map = .empty,

    pub fn add(self: *Overrides, arena: std.mem.Allocator, arg: Str) !void {
        const split = std.mem.findScalar(u8, arg, '=') orelse return error.Usage;
        const name = arg[0..split];
        if (name.len == 0 or self.values.contains(name)) return error.Usage;
        try self.values.put(arena, name, .{ .integer = try parse(arg[split + 1 ..]) });
    }

    pub fn apply(self: Overrides, arena: std.mem.Allocator, services: Map) !void {
        for (self.values.keys(), self.values.values()) |key, n| {
            const item = services.getPtr(key) orelse return error.UnknownService;
            try item.object.put(arena, "scale", n);
        }
    }
};
