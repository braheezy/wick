// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 12-interpolation.md and 13-merge.md. Docker Compose 5.8.1 config.
// Merge raw values before inserting defaults, resolving service files or
// pruning resources. Each parsed tree belongs to this invocation's arena.
const std = @import("std");
const Location = @import("model.zig").Diagnostic;
const parser = @import("parse.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
pub const files_max = 16;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const Scope = enum {
    project,
    services,
    service,
    build,
    health,
    pairs,
    other,

    fn child(scope: Scope, key: Str) Scope {
        switch (scope) {
            .project => if (eq(key, "services")) return .services,
            .services => return .service,
            .service => {
                if (eq(key, "build")) return .build;
                if (eq(key, "healthcheck")) return .health;
                if (eq(key, "environment") or eq(key, "labels")) return .pairs;
            },
            .build => {
                if (eq(key, "args") or eq(key, "labels") or eq(key, "additional_contexts")) {
                    return .pairs;
                }
            },
            else => {},
        }
        return .other;
    }
};

pub const Mode = enum { normal, raw_config, variables };

pub fn apply(arena: Allocator, base: *Map, layer: Map, tags: *parser.Tags, location: *Location, mode: Mode) !void {
    try mappings(arena, base, layer, .project, tags, 0, location, mode);
    if (tags.count() != 0) return error.UnsupportedTag;
}

// An explicit empty command clears the image command. Empty resource
// overrides instead remove the inherited declarations entirely.
fn clearsList(scope: Scope, key: Str, value: Value) bool {
    const empty = switch (value) {
        .array => value.array.items.len == 0,
        .object => value.object.count() == 0,
        else => false,
    };
    if (!empty) return false;
    if (scope == .build) return eq(key, "secrets") or eq(key, "tags") or eq(key, "platforms");
    if (scope != .service) return false;
    return eq(key, "volumes") or eq(key, "ports") or eq(key, "expose") or
        eq(key, "secrets") or eq(key, "depends_on") or eq(key, "env_file") or
        eq(key, "label_file");
}

pub fn inherit(arena: Allocator, inherited: *Map, child: Map, tags: *parser.Tags, location: *Location, mode: Mode) !void {
    try mappings(arena, inherited, child, .service, tags, 2, location, mode);
}

fn mappings(
    arena: Allocator,
    base: *Map,
    layer: Map,
    scope: Scope,
    tags: *parser.Tags,
    depth: u8,
    location: *Location,
    mode: Mode,
) anyerror!void {
    if (depth >= 16) return error.TooDeep;
    for (layer.keys(), layer.values()) |key, value| {
        // Report only structural keys, never environment or label entries.
        errdefer switch (scope) {
            .services => location.service = key,
            .service => location.field = key,
            else => {},
        };
        if (tags.fetchRemove(key.ptr)) |tag| {
            if (scope == .project and eq(key, "name")) return error.UnsupportedTag;
            if (tag.value == .reset or clearsList(scope, key, value)) {
                _ = base.orderedRemove(key);
            } else {
                try base.put(arena, key, value);
            }
            continue;
        }
        if ((scope == .service and (eq(key, "command") or eq(key, "entrypoint"))) or
            (scope == .health and eq(key, "test")))
        {
            try base.put(arena, key, value);
            continue;
        }
        const previous = base.get(key);
        if (previous != null and value == .null and scope != .pairs) continue;
        const child = scope.child(key);
        var left = previous orelse Value.null;
        var right = value;
        if (left != .null and right != .null) {
            if (mode == .raw_config and child == .pairs) {
                try base.put(arena, key, try rawPairs(arena, scope, key, left, right));
                continue;
            }
            if (mode == .variables and child == .pairs and (left == .array or right == .array)) {
                try base.put(arena, key, try inventoryPairs(arena, left, right));
                continue;
            }
            left = try canonical(arena, scope, key, left);
            right = try canonical(arena, scope, key, right);
        }
        if (right == .object) {
            var merged: Map = if (left == .object) left.object else .empty;
            try mappings(arena, &merged, right.object, child, tags, depth + 1, location, mode);
            right = .{ .object = merged };
        } else if (left == .array and right == .array) {
            right = try sequence(arena, scope, key, left.array, right.array, location, mode == .raw_config);
        }
        try base.put(arena, key, right);
    }
}

// compose-go v2.17.0 override/merge.go mergeKeyValueSequence emits list
// entries for the untyped model, retaining nulls as bare keys.
fn rawPairs(arena: Allocator, scope: Scope, key: Str, left: Value, right: Value) !Value {
    var merged: Map = .empty;
    for ([_]Value{ left, right }) |value| {
        const pairs = try canonical(arena, scope, key, value);
        if (pairs != .object) return error.InvalidEnvironment;
        const keys = try arena.dupe(Str, pairs.object.keys());
        if (value == .object) std.mem.sort(Str, keys, {}, struct {
            fn less(_: void, a: Str, b: Str) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (keys) |name| try merged.put(arena, name, pairs.object.get(name).?);
    }
    var list = std.json.Array.init(arena);
    for (merged.keys(), merged.values()) |name, entry| {
        const text = switch (entry) {
            .null => name,
            .string => try std.fmt.allocPrint(arena, "{s}={s}", .{ name, entry.string }),
            else => return error.InvalidEnvironment,
        };
        try list.append(.{ .string = text });
    }
    return .{ .array = list };
}

// Preserve list-form keys as strings for inventory.  Mapping-form keys remain
// literal, even when merged with list-form entries for the same field.
fn inventoryPairs(arena: Allocator, left: Value, right: Value) !Value {
    var indexed: Map = .empty;
    try indexRawPairs(arena, &indexed, left);
    try indexRawPairs(arena, &indexed, right);
    var result = std.json.Array.init(arena);
    try result.appendSlice(indexed.values());
    return .{ .array = result };
}

fn indexRawPairs(arena: Allocator, indexed: *Map, value: Value) !void {
    switch (value) {
        .object => |object| for (object.keys(), object.values()) |key, item| {
            var pair: Map = .empty;
            try pair.put(arena, key, item);
            try indexed.put(arena, key, .{ .object = pair });
        },
        .array => |array| for (array.items) |item| {
            switch (item) {
                .string => |text| try indexed.put(arena, std.mem.sliceTo(text, '='), item),
                .object => |object| {
                    if (object.count() != 1) return error.InvalidEnvironment;
                    try indexed.put(arena, object.keys()[0], item);
                },
                else => return error.InvalidEnvironment,
            }
        },
        else => return error.InvalidEnvironment,
    }
}

// Convert shorthand only at a merge boundary. In particular a bare
// environment key stays null until the final project environment is known.
fn canonical(arena: Allocator, scope: Scope, key: Str, value: Value) !Value {
    if (scope == .service and eq(key, "extra_hosts"))
        return @import("network.zig").normalize(arena, value);
    if (scope == .build and eq(key, "ssh")) return @import("ssh.zig").mapping(arena, value);
    if (value == .object) return value;
    var map: Map = .empty;
    if (scope == .service and eq(key, "networks") and value == .array) {
        return @import("network.zig").membership(arena, value);
    } else if (scope == .service and eq(key, "build") and value == .string) {
        try map.put(arena, "context", value);
    } else if (scope == .service and (eq(key, "env_file") or eq(key, "label_file") or eq(key, "tmpfs")) and
        value == .string)
    {
        var items = std.json.Array.init(arena);
        try items.append(value);
        return .{ .array = items };
    } else if (scope == .service and eq(key, "depends_on") and value == .array) {
        for (value.array.items) |item| {
            if (item != .string) return error.ExpectedString;
            if (map.contains(item.string)) return error.DuplicateDependency;
            var options: Map = .empty;
            try options.put(arena, "condition", .{ .string = "service_started" });
            try map.put(arena, item.string, .{ .object = options });
        }
    } else if (scope.child(key) == .pairs and value == .array) {
        for (value.array.items) |item| {
            if (item != .string) return error.InvalidEnvironment;
            const name = std.mem.sliceTo(item.string, '=');
            const entry: Value = if (name.len == item.string.len)
                .null
            else
                .{ .string = item.string[name.len + 1 ..] };
            try map.put(arena, name, entry);
        }
    } else return value;
    return .{ .object = map };
}

fn sequence(
    arena: Allocator,
    scope: Scope,
    key: Str,
    base: std.json.Array,
    layer: std.json.Array,
    location: *Location,
    raw: bool,
) !Value {
    var items = base;
    const unique = (scope == .service and (eq(key, "ports") or eq(key, "volumes") or
        eq(key, "cap_add") or eq(key, "cap_drop") or eq(key, "extra_hosts") or eq(key, "expose") or eq(key, "secrets"))) or
        (scope == .build and (eq(key, "secrets") or eq(key, "tags") or eq(key, "platforms")));
    if (!unique) {
        try items.appendSlice(layer.items);
        return .{ .array = items };
    }
    // The first occurrence owns its position. Later files replace the entry.
    var indexed: Map = .empty;
    for ([_]std.json.Array{ base, layer }) |list| {
        for (list.items, 0..) |item, i| {
            errdefer location.index = i;
            const id = try identity(arena, scope, key, item, raw);
            try indexed.put(arena, id, item);
        }
    }
    items.clearRetainingCapacity();
    try items.appendSlice(indexed.values());
    return .{ .array = items };
}

fn identity(arena: Allocator, scope: Scope, key: Str, item: Value, raw: bool) !Str {
    if (eq(key, "volumes")) {
        const resources = @import("resources.zig");
        if (raw) return resources.rawMountTarget(item);
        return resources.mountTarget(arena, item);
    }
    if (eq(key, "secrets")) {
        var source = item;
        if (item == .object) {
            if (item.object.get("target")) |target| {
                if (target != .string) return error.InvalidSecret;
                return target.string;
            }
            source = item.object.get("source") orelse return error.MissingSecretSource;
        }
        if (source != .string) return error.InvalidSecret;
        if (scope == .build) return source.string;
        return std.fmt.allocPrint(arena, "/run/secrets/{s}", .{source.string});
    }
    if (raw and eq(key, "ports") and item == .object) {
        const target = item.object.get("target") orelse return error.MissingPublishedPort;
        if (target != .string) return error.ExpectedString;
        return std.json.Stringify.valueAlloc(arena, item, .{});
    }
    if (item != .string) return error.ExpectedString;
    if (eq(key, "ports")) {
        return std.mem.cutSuffix(u8, item.string, "/tcp") orelse item.string;
    }
    return item.string;
}
