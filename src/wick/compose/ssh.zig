// Docker Compose v5.8.1 cmd/compose/build.go and build_bake.go.
// Keep SSH descriptions offline until the selected BuildKit session opens them.
const std = @import("std");
const A = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;
const Map = std.json.ObjectMap;

pub fn mapping(arena: A, value: Value) !Value {
    var fields: Map = .empty;
    switch (value) {
        .object => fields = value.object,
        .array => |list| for (list.items) |item| {
            if (item != .string) return error.InvalidSsh;
            const id = std.mem.sliceTo(item.string, '=');
            if (id.len == item.string.len and !std.mem.eql(u8, id, "default"))
                return error.InvalidSsh;
            const source: Value = if (id.len == item.string.len)
                .null
            else
                .{ .string = item.string[id.len + 1 ..] };
            try fields.put(arena, id, source);
        },
        else => return error.InvalidSsh,
    }
    return .{ .object = fields };
}

pub fn normalize(arena: A, directory: ?Str, value: Value, home: ?Str) !Value {
    const fields = (try resolvedMapping(arena, directory, value, home)).object;
    const keys = try arena.dupe(Str, fields.keys());
    std.mem.sort(Str, keys, {}, struct {
        fn less(_: void, left: Str, right: Str) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.less);
    var entries = std.json.Array.init(arena);
    for (keys) |id| {
        const source = fields.get(id).?;
        const path = switch (source) {
            .null => "",
            .string => source.string,
            else => return error.InvalidSsh,
        };
        if (std.mem.eql(u8, id, "default") and path.len == 0) {
            try entries.append(.{ .string = id });
            continue;
        }
        try entries.append(.{ .string = try std.mem.concat(arena, u8, &.{ id, "=", path }) });
    }
    return .{ .array = entries };
}

pub fn resolvedMapping(arena: A, directory: ?Str, value: Value, home: ?Str) !Value {
    var fields = try rebase(arena, directory, value);
    if (directory == null) return fields;
    for (fields.object.values()) |*source| {
        if (source.* == .null) continue;
        if (!std.mem.startsWith(u8, source.string, "~/")) continue;
        source.string = try std.fs.path.resolveAlloc(arena, &.{
            home orelse return error.InvalidSsh,
            source.string[2..],
        });
    }
    return fields;
}

// Includes and cross-file extends inherit paths from their source project.
pub fn rebase(arena: A, directory: ?Str, value: Value) !Value {
    var fields = try mapping(arena, value);
    for (fields.object.values()) |*source| {
        if (source.* == .null) continue;
        if (source.* != .string) return error.InvalidSsh;
        const path = source.string;
        if (path.len == 0 or std.mem.startsWith(u8, path, "~/")) continue;
        source.string = try @import("paths.zig").resolve(arena, directory, path);
    }
    return fields;
}

// Only the final CLI value is interpreted, as Compose registers a string flag.
pub fn cli(raw: Str) !Str {
    if (raw.len == 0 or std.mem.eql(u8, raw, "default")) return "default";
    if (std.mem.indexOfScalar(u8, raw, '=') == null) return error.InvalidSsh;
    return descriptor(raw);
}

fn descriptor(raw: Str) Str {
    const id = std.mem.sliceTo(raw, '=');
    if (raw.len == id.len + 1) return id;
    return raw;
}

pub fn target(arena: A, configured: ?Value, override: ?Str) !Value {
    var entries = std.json.Array.init(arena);
    if (configured) |value| {
        for (value.array.items) |item| try entries.append(.{ .string = descriptor(item.string) });
    }
    if (override) |raw| try entries.append(.{ .string = try cli(raw) });
    return .{ .array = entries };
}

pub fn addTarget(arena: A, output: *Map, configured: ?Value, override: ?Str) !void {
    const entries = try target(arena, configured, override);
    if (entries.array.items.len != 0) try output.put(arena, "ssh", entries);
}
