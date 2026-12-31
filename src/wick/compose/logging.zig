// Compose spec 2109aa20 05-services.md logging. Compose-go v2.17.0
// override/merge.go mergeLogging replaces options when drivers change.
const std = @import("std");
const Config = @import("../container/LogConfig.zig");
const Map = std.json.ObjectMap;
const Value = std.json.Value;

pub fn replaces(base: Value, layer: Value) bool {
    if (base != .object or layer != .object) return false;
    const old = base.object.get("driver") orelse return false;
    const new = layer.object.get("driver") orelse return false;
    return old == .string and new == .string and !std.mem.eql(u8, old.string, new.string);
}

pub fn normalize(value: *Value, config_only: bool) !void {
    if (value.* != .object) return error.InvalidLogConfig;
    const map = &value.object;
    for (map.keys()) |key| {
        if (!std.mem.eql(u8, key, "driver") and !std.mem.eql(u8, key, "options") and
            !std.mem.startsWith(u8, key, "x-")) return error.InvalidLogConfig;
    }
    if (map.get("driver")) |driver| {
        if (driver != .string) return error.InvalidLogConfig;
        if (driver.string.len == 0) _ = map.orderedRemove("driver");
    }
    if (map.getPtr("options")) |options| {
        try @import("yaml_scalar.zig").driverOptions(options);
        if (options.object.count() == 0) _ = map.orderedRemove("options");
    }
    if (!config_only) _ = try parse(map.*);
}

fn parse(map: Map) !Config {
    return Config.parse(.{
        .Type = if (map.get("driver")) |driver| driver.string else "",
        .Config = map.get("options"),
    });
}

pub fn disabled(service: Map) bool {
    const logging = service.get("logging") orelse return false;
    const driver = logging.object.get("driver") orelse return false;
    return std.mem.eql(u8, driver.string, "none");
}

pub fn plan(service: Map, available: bool) !?Config {
    const logging = service.get("logging") orelse return null;
    if (logging.object.count() == 0) return null;
    if (!available) return error.LogConfigUnavailable;
    return try parse(logging.object);
}
