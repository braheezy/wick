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

pub const Scope = enum {
    project,
    services,
    resources,
    resource,
    service,
    build,
    health,
    logging,
    ulimits,
    ipam,
    pairs,
    other,

    fn sequenceField(scope: Scope, key: Str) bool {
        if (scope.child(key) == .pairs) return true;
        if ((scope == .build or scope == .service) and eq(key, "extra_hosts")) return true;
        return scope.listField(key);
    }

    fn listField(scope: Scope, key: Str) bool {
        if (scope != .service) return false;
        for ([_]Str{ "dns", "dns_search", "dns_opt", "tmpfs", "env_file", "label_file" }) |field| {
            if (eq(key, field)) return true;
        }
        return false;
    }

    pub fn collection(scope: Scope, key: Str) bool {
        return (scope == .service and eq(key, "build")) or scope.sequenceField(key);
    }

    fn child(scope: Scope, key: Str) Scope {
        switch (scope) {
            .project => {
                if (eq(key, "services") or eq(key, "jobs")) return .services;
                if (eq(key, "volumes") or eq(key, "networks") or eq(key, "configs") or eq(key, "secrets"))
                    return .resources;
            },
            .resources => return .resource,
            .resource => {
                if (eq(key, "labels")) return .pairs;
                if (eq(key, "ipam")) return .ipam;
            },
            .services => return .service,
            .service => {
                if (eq(key, "build")) return .build;
                if (eq(key, "healthcheck")) return .health;
                if (eq(key, "logging")) return .logging;
                if (eq(key, "ulimits")) return .ulimits;
                if (eq(key, "sysctls") or eq(key, "annotations") or eq(key, "environment") or eq(key, "labels")) return .pairs;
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

// compose-go v2.17.0 loader/aliases.go. Promote before validation,
// interpolation, extends and per-file merge. Tags use key pointer identity.
pub fn promoteWatchAliases(a: Allocator, doc: *parser.Document) !void {
    if (doc.root != .object) return;
    const services = doc.root.object.get("services") orelse return;
    if (services != .object) return;
    for (services.object.values()) |*service| {
        if (service.* != .object) continue;
        try promote(a, &service.object, &doc.tags, "x-develop", "develop");
        const dev = service.object.get("develop") orelse continue;
        if (dev != .object) continue;
        const rules = dev.object.get("watch") orelse continue;
        if (rules != .array) continue;
        for (rules.array.items) |*rule| {
            if (rule.* == .object) try promote(a, &rule.object, &doc.tags, "x-initialSync", "initial_sync");
        }
    }
}

fn promote(a: Allocator, map: *Map, tags: *parser.Tags, alias: Str, name: Str) !void {
    const ext = map.fetchOrderedRemove(alias) orelse return;
    const field = try map.getOrPut(a, name);
    if (!field.found_existing) field.key_ptr.* = try a.dupe(u8, name);
    if (tags.fetchRemove(ext.key.ptr)) |tag| try tags.put(a, field.key_ptr.ptr, tag.value);
    if (!field.found_existing or field.value_ptr.* == .null) {
        field.value_ptr.* = ext.value;
    } else if (ext.value == .object and field.value_ptr.* == .object) {
        var base = ext.value.object;
        var location: Location = .{};
        var empty: parser.Tags = .empty;
        try mappings(a, &base, field.value_ptr.object, .other, &empty, 3, &location, .normal);
        field.value_ptr.* = .{ .object = base };
    }
}

pub const Mode = enum { normal, raw_config, variables };

pub fn apply(arena: Allocator, base: *Map, layer: Map, tags: *parser.Tags, location: *Location, mode: Mode) !void {
    try mappings(arena, base, layer, .project, tags, 0, location, mode);
    if (tags.count() != 0) return error.UnsupportedTag;
}

// An explicit empty command clears the image command. Empty resource
// overrides instead remove the inherited declarations entirely.
fn buildList(key: Str) bool {
    for ([_]Str{ "secrets", "tags", "platforms", "cache_from", "cache_to", "extra_hosts" }) |field| {
        if (eq(key, field)) return true;
    }
    return false;
}

fn clearsList(scope: Scope, key: Str, value: Value) bool {
    const empty = switch (value) {
        .array => value.array.items.len == 0,
        .object => value.object.count() == 0,
        else => false,
    };
    if (!empty) return false;
    if (scope == .build) return buildList(key);
    if (scope != .service) return false;
    return eq(key, "devices") or eq(key, "volumes") or eq(key, "ports") or eq(key, "expose") or
        eq(key, "configs") or eq(key, "secrets") or eq(key, "depends_on") or eq(key, "env_file") or
        eq(key, "label_file");
}

pub fn inherit(arena: Allocator, inherited: *Map, child: Map, tags: *parser.Tags, location: *Location, mode: Mode) !void {
    try mappings(arena, inherited, child, .service, tags, 2, location, mode);
}

fn replaceCommand(scope: Scope, key: Str) bool {
    return switch (scope) {
        .service => eq(key, "command") or eq(key, "entrypoint"),
        .health => eq(key, "test"),
        else => false,
    };
}

// Reset paths are applied before key/value lists become maps. A named
// reset has no matching index in an inherited sequence (loader/reset.go).
fn resetPairs(base: Value, layer: *Value, tags: *parser.Tags) void {
    if (layer.* != .object or tags.count() == 0) return;
    var i: usize = 0;
    while (i < layer.object.count()) {
        const field = layer.object.keys()[i];
        const directive = tags.get(field.ptr) orelse {
            i += 1;
            continue;
        };
        if (directive == .reset and base == .array) {
            _ = tags.remove(field.ptr);
            _ = layer.object.orderedRemove(field);
        } else i += 1;
    }
}

// compose-go v2.17.0 override/merge.go convertIntoSequence sorts the
// complete entries, including repeated values, before key deduplication.
fn mappingEntries(arena: Allocator, map: Map) !Value {
    var result = std.json.Array.init(arena);
    var remaining: usize = parser.bytes_max;
    for (map.keys(), map.values()) |name, item| {
        if (item == .null) {
            try result.append(.{ .string = name });
            continue;
        }
        const values: []const Value = if (item == .array) item.array.items else &.{item};
        for (values) |entry| {
            const text = switch (entry) {
                .string => entry.string,
                .integer, .bool, .float => try @import("yaml_scalar.zig").render(arena, entry),
                .null => "<nil>",
                else => return error.InvalidEnvironment,
            };
            // Bound key repetition when one mapping entry expands to many.
            const size = name.len + 1 + text.len;
            if (size > remaining) return error.ProjectTooLarge;
            remaining -= size;
            try result.append(.{ .string = try std.mem.concat(arena, u8, &.{ name, "=", text }) });
        }
    }
    std.mem.sort(Value, result.items, {}, struct {
        fn less(_: void, a: Value, b: Value) bool {
            return std.mem.lessThan(u8, a.string, b.string);
        }
    }.less);
    return .{ .array = result };
}

fn numericOrBool(value: Value) bool {
    return value == .integer or value == .float or value == .bool;
}

fn mappingOverride(arena: Allocator, scope: Scope, key: Str, right: Value, tags: *parser.Tags, mode: Mode) !Value {
    // compose-go v2.17.0 override/merge.go mergeBuild and
    // convertIntoSequence ignore non-string scalars in the override.
    if (scope == .service and eq(key, "build") and (right == .array or numericOrBool(right))) return .{ .object = .empty };
    if (numericOrBool(right) and scope.sequenceField(key)) return .{ .array = std.json.Array.init(arena) };
    if (right != .object) return right;
    if (scope.listField(key)) return mappingEntries(arena, right.object);
    if (scope.child(key) != .pairs or mode == .variables) return right;
    // Preserve key pointers for per-entry !reset and !override directives.
    for (right.object.keys()) |name| if (tags.contains(name.ptr)) return right;
    for (right.object.keys(), right.object.values()) |name, value| {
        if (value == .array or std.mem.findScalar(u8, name, '=') != null)
            return mappingEntries(arena, right.object);
    }
    return right;
}

// compose-go v2.17.0 override/merge.go convertIntoSequence. Only
// an override of an existing collection gets scalar shorthand. A scalar
// in the base must still fail validation before a later file can hide it.
fn sequenceOverride(arena: Allocator, scope: Scope, key: Str, left: Value, incoming: Value, tags: *parser.Tags, mode: Mode) !Value {
    if (numericOrBool(left) and scope.collection(key)) return error.ExpectedMapping;
    const right = try mappingOverride(arena, scope, key, incoming, tags, mode);
    if (left != .string and right != .string) return right;
    if (scope == .service and eq(key, "dns_opt")) {
        if (left == .string) return error.InvalidDnsList;
    } else if ((scope == .service or scope == .build) and eq(key, "extra_hosts")) {
        if (left == .string) return error.InvalidExtraHost;
    } else if (scope.child(key) == .pairs) {
        if (left == .string) return error.InvalidEnvironment;
    } else return right;
    var items = std.json.Array.init(arena);
    try items.append(right);
    return .{ .array = items };
}

// compose-go v2.17.0 override/merge.go mergeLogging and mergeUlimit
// run before the generic null fallback. Reset tags are handled first.
fn retainNullBase(scope: Scope, key: Str) !bool {
    switch (scope) {
        .service => if (eq(key, "logging")) return error.InvalidLogConfig,
        .logging => if (eq(key, "driver")) return error.InvalidLogConfig,
        .ulimits => return error.InvalidUlimit,
        .pairs => return false,
        else => {},
    }
    return true;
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
        if (replaceCommand(scope, key)) {
            try base.put(arena, key, value);
            continue;
        }
        const previous = base.get(key);
        if (previous != null and value == .null and try retainNullBase(scope, key)) continue;
        const child = scope.child(key);
        var left = previous orelse Value.null;
        var right = value;
        if (child == .pairs) resetPairs(left, &right, tags);
        if (scope == .service and eq(key, "logging") and @import("logging.zig").replaces(left, right))
            left = .null;
        if (left != .null and right != .null) {
            right = try sequenceOverride(arena, scope, key, left, right, tags, mode);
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
        } else if (scope == .ipam and eq(key, "config") and left == .array and right == .array) {
            right = try mergePools(arena, left.array, right.array, tags, depth, location, mode);
        } else if (left == .array and right == .array) {
            right = try sequence(arena, scope, key, left.array, right.array, location, mode == .raw_config);
        }
        try base.put(arena, key, right);
    }
}

// Validate the merged layer before another file can reset an invalid
// collection. Nested members (for example environment.DEBUG) may be typed.
fn validateCollections(scope: Scope, map: Map, location: *Location) !void {
    for (map.keys(), map.values()) |key, value| {
        if (numericOrBool(value) and scope.collection(key)) {
            location.field = key;
            return error.ExpectedMapping;
        }
    }
}

// compose-spec.json uniqueItems for simple lists without a replacing
// index in compose-go override/uncity.go. Check each merged document.
pub fn validateLayer(project: Map, location: *Location) !void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for ([_]Str{ "networks", "volumes", "configs", "secrets" }) |section| {
        const resources = project.get(section) orelse continue;
        if (resources != .object) continue;
        for (resources.object.values()) |item| {
            if (item == .object) try validateCollections(.resource, item.object, location);
        }
    }
    for ([_]Str{ "services", "jobs" }) |section| {
        const group = project.get(section) orelse continue;
        if (group != .object) continue;
        for (group.object.keys(), group.object.values()) |name, service| {
            if (service != .object) continue;
            errdefer location.service = name;
            try validateCollections(.service, service.object, location);
            if (service.object.get("build")) |build| {
                if (build == .object) {
                    try validateCollections(.build, build.object, location);
                    errdefer location.field = "build";
                    try validateUnique(scratch.allocator(), &seen, build.object, location);
                }
            }
            if (service.object.get("logging")) |logging| {
                errdefer location.field = "logging";
                if (logging != .object) return error.InvalidLogConfig;
                if (logging.object.get("driver")) |driver| {
                    if (driver != .string) return error.InvalidLogConfig;
                }
                if (logging.object.get("options")) |options| {
                    if (options != .object) return error.ExpectedMapping;
                }
            }
            if (service.object.get("ulimits")) |limits| {
                errdefer location.field = "ulimits";
                if (limits != .object) return error.InvalidUlimit;
                for (limits.object.values()) |limit| {
                    if (limit == .null) return error.InvalidUlimit;
                }
            }
            try validateUnique(scratch.allocator(), &seen, service.object, location);
        }
    }
}

fn validateUnique(arena: Allocator, seen: *std.StringHashMapUnmanaged(void), service: Map, location: *Location) !void {
    const checks = [_]struct { Str, anyerror }{
        .{ "extra_hosts", error.InvalidExtraHost },
        .{ "no_cache_filter", error.InvalidBuildStages },
        .{ "volumes_from", error.InvalidVolumesFrom },
        .{ "group_add", error.DuplicateGroup },
        .{ "external_links", error.InvalidLink },
        .{ "security_opt", error.UnsupportedSecurityOption },
    };
    for (checks) |check| {
        const list = service.get(check[0]) orelse continue;
        if (list != .array or list.array.items.len < 2) continue;
        errdefer location.field = check[0];
        seen.clearRetainingCapacity();
        for (list.array.items) |item| {
            if (item != .string) continue;
            if ((try seen.getOrPut(arena, item.string)).found_existing) return check[1];
        }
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
pub fn canonical(arena: Allocator, scope: Scope, key: Str, value: Value) !Value {
    if ((scope == .service or scope == .build) and eq(key, "extra_hosts"))
        return @import("network.zig").mergeHosts(arena, value);
    if (scope == .build and eq(key, "ssh")) return @import("ssh.zig").mapping(arena, value);
    if (value == .object) return value;
    var map: Map = .empty;
    if (scope == .service and eq(key, "networks") and value == .array) {
        return @import("network.zig").membership(arena, value, false);
    } else if (scope == .service and eq(key, "build") and value == .string) {
        try map.put(arena, "context", value);
    } else if (scope == .service and (eq(key, "env_file") or eq(key, "label_file") or eq(key, "dns") or eq(key, "dns_search") or eq(key, "tmpfs")) and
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
            try options.put(arena, "required", .{ .bool = true });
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

// compose-go v2.17.0 override/merge.go mergeIPAMConfig. The overlay
// selects the subnets. Inherit gateway, range and auxiliary reservations
// only from a matching subnet. Final pool validation remains mandatory.
fn mergePools(arena: Allocator, base: std.json.Array, layer: std.json.Array, tags: *parser.Tags, depth: u8, location: *Location, mode: Mode) !Value {
    var previous_by_subnet: Map = .empty;
    for (base.items) |previous| try previous_by_subnet.put(arena, try poolKey(previous), previous);
    var selected: Map = .empty;
    for (layer.items) |item| try selected.put(arena, try poolKey(item), item);
    for (selected.keys(), selected.values()) |subnet, *item| {
        if (previous_by_subnet.get(subnet)) |previous| {
            var result = previous.object;
            try mappings(arena, &result, item.object, .other, tags, depth + 1, location, mode);
            item.* = .{ .object = result };
        }
    }
    var result = layer;
    result.shrinkRetainingCapacity(selected.count());
    @memcpy(result.items, selected.values());
    return .{ .array = result };
}

fn poolKey(item: Value) !Str {
    if (item != .object) return error.InvalidSubnet;
    const subnet = item.object.get("subnet") orelse return "";
    if (subnet != .string) return error.InvalidSubnet;
    return subnet.string;
}

// compose-go v2.17.0 override/uncity.go EnforceUnicity also applies
// within a single file. Keep the first position and last specification.
pub fn uniqueList(arena: Allocator, list: *std.json.Array, field: Str) !void {
    var indexed: Map = .empty;
    for (list.items) |item| {
        const key = if (eq(field, "env_file") and item == .object)
            item.object.get("path") orelse return error.InvalidEnvFile
        else
            item;
        if (key != .string) return if (eq(field, "env_file")) error.InvalidEnvFile else error.ExpectedString;
        // compose-go v2.17.0 override/uncity.go keyValueIndexer,
        // loader/omitEmpty.go. File paths use a separate identity.
        if (eq(field, "dns") and key.string.len == 0) continue;
        const id = if (eq(field, "env_file")) key.string else std.mem.sliceTo(key.string, '=');
        try indexed.put(arena, id, item);
    }
    list.clearRetainingCapacity();
    try list.appendSlice(indexed.values());
}

// compose-go v2.17.0 override/merge.go appendWithoutDuplicates.
// Keep repetitions already present in the base. Compare mappings by content
// regardless of key order, without changing the order used for rendering.
fn appendDistinct(items: *std.json.Array, layer: []const Value, env_files: bool) !void {
    if (layer.len == 0) return;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    if (env_files) try uniqueList(arena, items, "env_file");
    for (items.items) |item| {
        const base = if (env_files) try envFileBase(arena, item) else item;
        try seen.put(arena, try sequenceKey(arena, base), {});
    }
    for (layer) |item| {
        const key = try sequenceKey(arena, item);
        if (!(try seen.getOrPut(arena, key)).found_existing) try items.append(item);
    }
}

// compose-go v2.17.0 loader/loader.go applies Canonical after each
// file. Compare the normalized base against the incoming raw entries.
// Use a scratch copy so implicit defaults never leak into raw output.
fn envFileBase(arena: Allocator, entry: Value) !Value {
    var map: Map = .empty;
    if (entry == .string) {
        try map.put(arena, "path", entry);
    } else if (entry == .object) {
        if (entry.object.contains("required")) return entry;
        for (entry.object.keys(), entry.object.values()) |key, value| try map.put(arena, key, value);
    } else return error.InvalidEnvFile;
    try map.put(arena, "required", .{ .string = "true" });
    return .{ .object = map };
}

fn sequenceKey(arena: Allocator, item: Value) !Str {
    var data = std.Io.Writer.Allocating.init(arena);
    try writeKey(arena, &data.writer, item, 0);
    return data.written();
}

fn writeKey(arena: Allocator, out: *std.Io.Writer, item: Value, depth: u8) !void {
    if (depth > 16) return error.TooDeep;
    switch (item) {
        .object => |map| {
            try out.writeByte('{');
            for (try @import("config_hash.zig").sortedKeys(arena, map)) |key| {
                try std.json.Stringify.value(key, .{}, out);
                try out.writeByte(':');
                try writeKey(arena, out, map.get(key).?, depth + 1);
                try out.writeByte(',');
            }
            try out.writeByte('}');
        },
        .array => |list| {
            try out.writeByte('[');
            for (list.items) |value| {
                try writeKey(arena, out, value, depth + 1);
                try out.writeByte(',');
            }
            try out.writeByte(']');
        },
        else => try std.json.Stringify.value(item, .{}, out),
    }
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
    const unique = (scope == .service and (eq(key, "devices") or eq(key, "ports") or eq(key, "volumes") or
        eq(key, "cap_add") or eq(key, "cap_drop") or eq(key, "extra_hosts") or eq(key, "expose") or eq(key, "configs") or eq(key, "secrets"))) or
        (scope == .build and buildList(key) and !eq(key, "secrets"));
    if (!unique) {
        try appendDistinct(&items, layer.items, scope == .service and eq(key, "env_file"));
        return .{ .array = items };
    }
    // The first occurrence owns its position. Later files replace the entry.
    var indexed: Map = .empty;
    for ([_]std.json.Array{ base, layer }) |list| {
        for (list.items, 0..) |item, i| {
            errdefer location.index = i;
            const id = try identity(arena, key, item, raw);
            try indexed.put(arena, id, item);
        }
    }
    items.clearRetainingCapacity();
    try items.appendSlice(indexed.values());
    return .{ .array = items };
}

// compose-go v2.17.0 override/uncity.go mountIndexer applies to
// service grants even without an override file. Build grants use IDs.
pub fn uniqueGrants(a: Allocator, value: *Value, key: Str) !void {
    if (value.* != .array or value.array.items.len < 2) return;
    var indexed: Map = .empty;
    for (value.array.items) |item| {
        const target = try identity(a, key, item, false);
        try indexed.put(a, target, item);
    }
    value.array.shrinkRetainingCapacity(indexed.count());
    @memcpy(value.array.items, indexed.values());
}

fn identity(arena: Allocator, key: Str, item: Value, raw: bool) !Str {
    if (eq(key, "devices")) return @import("devices.zig").target(item);
    if (eq(key, "volumes")) {
        const resources = @import("resources.zig");
        if (raw) return resources.rawMountTarget(arena, item);
        return resources.mountTarget(arena, item);
    }
    if (eq(key, "configs") or eq(key, "secrets")) {
        const config = eq(key, "configs");
        const invalid = if (config) error.InvalidConfig else error.InvalidSecret;
        var source = item;
        if (item == .object) {
            if (item.object.get("target")) |target| {
                if (target != .string) return invalid;
                return target.string;
            }
            source = item.object.get("source") orelse return if (config) error.MissingConfigSource else error.MissingSecretSource;
        }
        if (source != .string) return invalid;
        if (config) return std.fmt.allocPrint(arena, "/{s}", .{source.string});
        return std.fmt.allocPrint(arena, "/run/secrets/{s}", .{source.string});
    }
    if (eq(key, "ports") and item == .object)
        return @import("resources.zig").portIdentity(arena, item.object);
    if (item != .string) return error.ExpectedString;
    if (eq(key, "ports")) {
        const binding = std.mem.cutPrefix(u8, item.string, "0.0.0.0:") orelse item.string;
        return std.mem.cutSuffix(u8, binding, "/tcp") orelse binding;
    }
    return item.string;
}

test "file list overrides append sorted paths without reordering the base" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const base = "services: {app: {env_file: start.env, label_file: [start.env]}}";
    const next = "services: {app: {env_file: &files {z.env: null, a.env: null}, label_file: *files}}";
    var budget: parser.Budget = .{};
    var project: Map = .empty;
    var diagnostic: Location = .{};
    for ([_]Str{ base, next }) |text| {
        var tags: parser.Tags = .empty;
        const doc = try parser.parse(a, text, &budget, &tags);
        try apply(a, &project, doc.object, &tags, &diagnostic, .normal);
    }
    const app = project.get("services").?.object.get("app").?.object;
    for ([_]Str{ "env_file", "label_file" }) |key| {
        const files = app.get(key).?.array.items;
        try t.expectEqual(3, files.len);
        for (files, [_]Str{ "start.env", "a.env", "z.env" }) |item, name|
            try t.expectEqualStrings(name, item.string);
    }
}

test "a reset cannot hide a typed collection in an invalid base layer" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const model = @import("model.zig");
    const reset = "services: {app: {environment: !reset null}}";
    const bad = "services: {app: {image: alpine, environment: false}}";
    try t.expectError(error.ExpectedMapping, model.normalizeFiles(storage.allocator(), &.{ bad, reset }, .{ .fallback = "demo" }));
    const base = "services: {app: {image: alpine, environment: {KEEP: 42}}}";
    const result = try model.normalizeFiles(storage.allocator(), &.{ base, bad }, .{ .fallback = "demo" });
    const env = result.object.get("services").?.object.get("app").?.object.get("environment").?.object;
    try t.expectEqual(1, env.count());
    try t.expectEqualStrings("42", env.get("KEEP").?.string);
}
