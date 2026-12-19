// libyaml 0.2.5 include/yaml.h, parser event API. Copy scalar bytes before
// deleting each event. Compose spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 10-fragments.md. Resolve YAML merges before interpolation and file overrides.
const std = @import("std");
const yaml = @import("yaml");
const Value = std.json.Value;
const Parser = @This();

arena: std.mem.Allocator,
parser: yaml.yaml_parser_t = undefined,
event: yaml.yaml_event_t = .{},
budget: *Budget,
plain_ids: std.AutoHashMapUnmanaged([*]const u8, void) = .empty,
anchors: std.StringHashMapUnmanaged(?Value) = .empty,
tags: ?*Tags,

// Each mapping key owns a distinct arena copy. Its address survives map
// growth and interpolation, so directives cannot collide with user fields.
pub const Tags = std.AutoHashMapUnmanaged([*]const u8, enum { reset, override });
// Shared across files. Aliases copy mutable nodes and borrow immutable scalar
// bytes, but every use still counts toward serialized work and tree depth.
pub const Budget = struct {
    events: u16 = 8192,
    copies: u16 = 32768,
    bytes: usize = 4 * 1024 * 1024,

    fn charge(self: *Budget, len: usize) !void {
        if (len > self.bytes) return error.AliasExpansionLimit;
        self.bytes -= len;
    }
};

pub const bytes_max = 256 * 1024;

pub fn parse(
    arena: std.mem.Allocator,
    input: []const u8,
    budget: *Budget,
    tags: ?*Tags,
) !Value {
    if (input.len > bytes_max) return error.ProjectTooLarge;
    var self = Parser{ .arena = arena, .budget = budget, .tags = tags };
    if (yaml.yaml_parser_initialize(&self.parser) == 0) return error.OutOfMemory;
    defer yaml.yaml_parser_delete(&self.parser);
    defer yaml.yaml_event_delete(&self.event);
    yaml.yaml_parser_set_input_string(&self.parser, input.ptr, input.len);
    if (try self.next() != yaml.YAML_STREAM_START_EVENT) return error.InvalidYaml;
    if (try self.next() != yaml.YAML_DOCUMENT_START_EVENT) return error.MissingDocument;
    _ = try self.next();
    const result = try self.value(0, null);
    if (try self.next() != yaml.YAML_DOCUMENT_END_EVENT) return error.InvalidYaml;
    if (try self.next() != yaml.YAML_STREAM_END_EVENT) return error.MultipleDocuments;
    // Docker Compose 5.8.1 requires a string for service.user. Preserve
    // scalar provenance across YAML aliases without changing numeric
    // environment entries or treating interpolated strings as numbers.
    if (result == .object) {
        if (result.object.get("services")) |services| {
            if (services == .object) for (services.object.values()) |service| {
                if (service != .object) continue;
                const user = service.object.get("user") orelse continue;
                if (user == .string and self.plain_ids.contains(user.string.ptr))
                    return error.ExpectedString;
            };
        }
    }
    return result;
}

fn next(self: *Parser) !u32 {
    if (self.budget.events == 0) return error.TooManyEvents;
    self.budget.events -= 1;
    yaml.yaml_event_delete(&self.event);
    if (yaml.yaml_parser_parse(&self.parser, &self.event) == 0) return error.InvalidYaml;
    return self.event.type;
}

fn value(self: *Parser, depth: u8, key: ?[]const u8) anyerror!Value {
    if (depth >= 16) return error.TooDeep;
    const arena = self.arena;
    const anchor = switch (self.event.type) {
        yaml.YAML_MAPPING_START_EVENT => self.event.data.mapping_start.anchor,
        yaml.YAML_SEQUENCE_START_EVENT => self.event.data.sequence_start.anchor,
        yaml.YAML_SCALAR_EVENT => self.event.data.scalar.anchor,
        yaml.YAML_ALIAS_EVENT => {
            const name = std.mem.span(self.event.data.alias.anchor);
            const target = self.anchors.get(name) orelse return error.UnknownAlias;
            return self.copy(target orelse return error.RecursiveAlias, depth);
        },
        else => return error.InvalidYaml,
    };
    if (anchor == null) return self.node(depth, key);
    const name = try arena.dupe(u8, std.mem.span(anchor));
    if (self.anchors.contains(name)) return error.DuplicateAnchor;
    try self.anchors.putNoClobber(arena, name, null);
    const result = try self.node(depth, key);
    // Child anchors can reallocate the table while parsing this node.
    self.anchors.getPtr(name).?.* = result;
    return result;
}

fn node(self: *Parser, depth: u8, key: ?[]const u8) anyerror!Value {
    const arena = self.arena;
    const tag = switch (self.event.type) {
        yaml.YAML_MAPPING_START_EVENT => self.event.data.mapping_start.tag,
        yaml.YAML_SEQUENCE_START_EVENT => self.event.data.sequence_start.tag,
        yaml.YAML_SCALAR_EVENT => self.event.data.scalar.tag,
        else => null,
    };
    if (tag != null) {
        const tags = self.tags orelse return error.UnsupportedTag;
        const field = key orelse return error.UnsupportedTag;
        if (field.len == 0) return error.EmptyKey;
        const text = std.mem.span(tag);
        if (std.mem.eql(u8, text, "!reset")) {
            try tags.put(arena, field.ptr, .reset);
        } else if (std.mem.eql(u8, text, "!override")) {
            try tags.put(arena, field.ptr, .override);
        } else return error.UnsupportedTag;
    }
    switch (self.event.type) {
        yaml.YAML_MAPPING_START_EVENT => return self.mapping(depth),
        yaml.YAML_SEQUENCE_START_EVENT => {
            var list = std.json.Array.init(arena);
            while (try self.next() != yaml.YAML_SEQUENCE_END_EVENT) {
                try list.append(try self.value(depth + 1, null));
            }
            return .{ .array = list };
        },
        yaml.YAML_SCALAR_EVENT => {
            const text = try self.scalar();
            if (self.event.data.scalar.style == yaml.YAML_PLAIN_SCALAR_STYLE) {
                if (text.len == 0 or std.mem.eql(u8, text, "~") or
                    std.ascii.eqlIgnoreCase(text, "null")) return .null;
                if (self.event.data.scalar.anchor != null or std.mem.eql(u8, key orelse "", "user")) {
                    if (std.fmt.parseInt(i64, text, 0)) |_| {
                        try self.plain_ids.put(arena, text.ptr, {});
                    } else |_| {}
                }
            }
            return .{ .string = text };
        },
        else => return error.InvalidYaml,
    }
}

fn scalar(self: *Parser) ![]const u8 {
    const data = self.event.data.scalar;
    const text = data.value[0..data.length];
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidScalar;
    return self.arena.dupe(u8, text);
}

// Explicit entries win regardless of their position. Among merged mappings,
// the first one wins. A merge replaces whole values, never nested fields.
fn mapping(self: *Parser, depth: u8) !Value {
    var map: std.json.ObjectMap = .empty;
    var merge: ?Value = null;
    while (try self.next() != yaml.YAML_MAPPING_END_EVENT) {
        if (self.event.type != yaml.YAML_SCALAR_EVENT) return error.ExpectedKey;
        const data = self.event.data.scalar;
        if (data.tag != null or data.anchor != null) return error.UnsupportedKey;
        const field = try self.scalar();
        const inherit = data.style == yaml.YAML_PLAIN_SCALAR_STYLE and
            std.mem.eql(u8, field, "<<");
        _ = try self.next();
        if (inherit) {
            if (merge != null) return error.DuplicateKey;
            merge = try self.value(depth + 1, null);
        } else {
            if (map.contains(field)) return error.DuplicateKey;
            const item = try self.value(depth + 1, field);
            try map.putNoClobber(self.arena, field, item);
        }
    }
    if (merge) |source| {
        const sources: []const Value = if (source == .array) source.array.items else &.{source};
        for (sources) |item| {
            if (item != .object) return error.ExpectedMergeMapping;
            for (item.object.keys(), item.object.values()) |field, entry| {
                if (!map.contains(field)) try map.putNoClobber(self.arena, field, entry);
            }
        }
    }
    return .{ .object = map };
}

// Normalization mutates maps and arrays in place. Sharing those objects
// would interpolate a literal dollar twice or leak overrides into siblings.
pub fn duplicate(arena: std.mem.Allocator, budget: *Budget, source: Value) !Value {
    var copier = Parser{ .arena = arena, .budget = budget, .tags = null };
    return copier.copy(source, 2);
}

fn copy(self: *Parser, source: Value, depth: u8) anyerror!Value {
    if (depth >= 16) return error.TooDeep;
    if (self.budget.copies == 0) return error.AliasExpansionLimit;
    self.budget.copies -= 1;
    switch (source) {
        .object => |object| {
            var result: std.json.ObjectMap = .empty;
            for (object.keys(), object.values()) |field, entry| {
                try self.budget.charge(field.len);
                var key = field;
                if (self.tags) |tags| {
                    if (tags.get(field.ptr)) |tag| {
                        key = try self.arena.dupe(u8, field);
                        try tags.put(self.arena, key.ptr, tag);
                    }
                }
                const item = try self.copy(entry, depth + 1);
                try result.putNoClobber(self.arena, key, item);
            }
            return .{ .object = result };
        },
        .array => |array| {
            var result = std.json.Array.init(self.arena);
            for (array.items) |entry| try result.append(try self.copy(entry, depth + 1));
            return .{ .array = result };
        },
        .string => |text| try self.budget.charge(text.len),
        .null => {},
        else => unreachable,
    }
    return source;
}

test "alias expansion charges nested nodes, keys and repeated scalar bytes" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var nodes = Budget{ .copies = 7 };
    const nested = "a: &a [x, y]\nb: &b [*a, *a]\nc: *b";
    try std.testing.expectError(error.AliasExpansionLimit, parse(arena, nested, &nodes, null));
    var bytes = Budget{ .bytes = 7 };
    const repeated = "a: &a {key: value}\nb: *a";
    try std.testing.expectError(error.AliasExpansionLimit, parse(arena, repeated, &bytes, null));
    var depth = Budget{};
    const deep = "a: &a [[[[[[[[x]]]]]]]]\nb: [[[[[[[[*a]]]]]]]]";
    try std.testing.expectError(error.TooDeep, parse(arena, deep, &depth, null));
}

test "anchors are local to a document and merge keys must be plain scalars" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var budget = Budget{};
    const first = try parse(arena, "value: &v {'<<': literal}", &budget, null);
    const fields = first.object.get("value").?.object;
    try std.testing.expectEqualStrings("literal", fields.get("<<").?.string);
    try std.testing.expectError(error.UnknownAlias, parse(arena, "copy: *v", &budget, null));
    for ([_]struct { []const u8, anyerror }{
        .{ "a: &v x\nb: &v y", error.DuplicateAnchor },
        .{ "a: &a {<<: *a}", error.RecursiveAlias },
        .{ "a: {<<: {}, <<: {}}", error.DuplicateKey },
        .{ "a: {<<: [x]}", error.ExpectedMergeMapping },
    }) |case| {
        try std.testing.expectError(case[1], parse(arena, case[0], &budget, null));
    }
}
