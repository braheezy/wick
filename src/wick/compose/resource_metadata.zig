// Compose spec 2109aa20, 08-configs.md and 09-secrets.md.
// Compose 5.8.1 retains driver metadata without executing local plugins.
const std = @import("std");
const Map = std.json.ObjectMap;
const Str = []const u8;
const A = std.mem.Allocator;

fn scalar(value: std.json.Value) !Str {
    if (value != .string or std.mem.findScalar(u8, value.string, 0) != null) return error.InvalidResourceMetadata;
    return value.string;
}

// compose-go v2.17.0 transform/external.go transformMaybeExternal.
// An empty legacy mapping still declares an external resource.
pub fn legacyName(input: Map, external: Map) !?Str {
    const nested = external.get("name") orelse return null;
    const name = try scalar(nested);
    if (input.get("name")) |direct| {
        if (!std.mem.eql(u8, try scalar(direct), name)) return error.InvalidExternalName;
    }
    return name;
}

fn externalName(input: Map, name: *?Str) !bool {
    const external = input.get("external") orelse return false;
    if (external == .object) {
        if (try legacyName(input, external.object)) |id| name.* = id;
        return true;
    }
    return @import("yaml_scalar.zig").boolean(external) orelse error.InvalidExternalResource;
}

// Compose spec 2109aa20, 11-extension.md. Only the typed model
// discards extension metadata. Raw config keeps the original values.
pub fn removeExtensions(resource: *Map) void {
    var i = resource.count();
    while (i > 0) {
        i -= 1;
        if (std.mem.startsWith(u8, resource.keys()[i], "x-")) resource.orderedRemoveAt(i);
    }
}

pub fn normalize(a: A, project: Str, key: Str, result: *Map, defaults: bool) !bool {
    var name: ?Str = if (result.get("name")) |v| try scalar(v) else null;
    const external = try externalName(result.*, &name);
    if (name == null and defaults) {
        if (project.len > 256) return error.InvalidProjectName;
        name = if (external) key else try std.fmt.allocPrint(a, "{s}_{s}", .{ project, key });
    }
    if (name) |id| {
        if (id.len == 0) {
            _ = result.orderedRemove("name");
        } else try result.put(a, "name", .{ .string = id });
    }
    _ = result.orderedRemove("external");
    if (external) try result.put(a, "external", .{ .bool = true });
    for ([_]Str{ "driver", "template_driver" }) |field| {
        const value = result.get(field) orelse continue;
        if ((try scalar(value)).len == 0) _ = result.orderedRemove(field);
    }
    if (result.get("driver_opts")) |opts| {
        if (opts != .object) return error.InvalidResourceMetadata;
        for (opts.object.values()) |value| _ = try scalar(value);
        if (opts.object.count() == 0) _ = result.orderedRemove("driver_opts");
    }
    return external;
}
