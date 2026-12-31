// zig-yaml c0c8822975b709f2eb1193c6206d8787b6a37ffd, src/Scanner.zig and
// src/event.zig (YAML 1.2.2 §3.1.2). Compose spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 10-fragments.md. Resolve YAML merges before interpolation and file overrides.
const std = @import("std");
const yaml = @import("yaml");
const pages = @import("../images/pages.zig");
const Value = std.json.Value;
const Parser = @This();

arena: std.mem.Allocator,
scanner: yaml.Scanner,
event: yaml.Event = .stream_start,
budget: *Budget,
plain_ids: std.AutoHashMapUnmanaged([*]const u8, void) = .empty,
anchors: std.StringHashMapUnmanaged(?Value) = .empty,
tags: ?*Tags,

// Each mapping key owns a distinct arena copy. Its address survives map
// growth and interpolation, so directives cannot collide with user fields.
pub const Tags = std.AutoHashMapUnmanaged([*]const u8, enum { reset, override });
// Shared across files. Aliases copy mutable nodes and borrow immutable scalar
// bytes, but every use still counts toward serialized work and tree depth.
pub const Scalars = std.AutoHashMapUnmanaged([*]const u8, Value);
pub const Budget = struct {
    scalars: ?*Scalars = null,
    list_variables: bool = false,
    events: u16 = 8192,
    copies: u16 = 32768,
    bytes: usize = 4 * 1024 * 1024,

    fn charge(self: *Budget, len: usize) !void {
        if (len > self.bytes) return error.AliasExpansionLimit;
        self.bytes -= len;
    }
};

pub const bytes_max = 256 * 1024;
const depth_max = 16;
// The scanner parses the entire document before yielding the first event.
// Cap its temporary grammar tables independently of the model and alias budgets.
const scanner_bytes_max = 32 * 1024 * 1024;

pub fn parse(
    arena: std.mem.Allocator,
    input: []const u8,
    budget: *Budget,
    tags: ?*Tags,
) !Value {
    if (input.len > bytes_max) return error.ProjectTooLarge;
    const scratch = try pages.allocPages(scanner_bytes_max);
    defer pages.freePages(scratch);
    var workspace = std.heap.FixedBufferAllocator.init(scratch);
    var self = Parser{
        .arena = arena,
        .budget = budget,
        .tags = tags,
        .scanner = yaml.Scanner.initCompleteInput(workspace.allocator(), input),
    };
    defer self.scanner.deinit();
    // Keep aliases as references until Wick charges their expanded nodes and bytes.
    self.scanner.resolve_aliases = false;
    self.scanner.max_depth = depth_max;
    if (try self.next() != .stream_start) return error.InvalidYaml;
    if (try self.next() != .document_start) return error.MissingDocument;
    _ = try self.next();
    const result = try self.value(0, null);
    if (try self.next() != .document_end) return error.InvalidYaml;
    if (try self.next() != .stream_end) return error.MultipleDocuments;
    // Docker Compose 5.8.1 requires a string for service.user. Preserve
    // scalar provenance across YAML aliases without changing numeric
    // environment entries or treating interpolated strings as numbers.
    if (!budget.list_variables and result == .object) {
        if (result.object.get("services")) |services| {
            if (services == .object) for (services.object.values()) |service| {
                if (service != .object) continue;
                if (service.object.get("user")) |user| {
                    if (user == .string and self.plain_ids.contains(user.string.ptr))
                        return error.ExpectedString;
                }
                const build = service.object.get("build") orelse continue;
                if (build != .object) continue;
                for ([_][]const u8{ "sbom", "provenance" }) |key| {
                    if (build.object.get(key)) |field| {
                        if (field == .string and self.plain_ids.contains(field.string.ptr))
                            return error.ExpectedString;
                    }
                }
            };
        }
    }
    return result;
}

fn plainNumber(text: []const u8) bool {
    if (std.fmt.parseInt(i64, text, 0)) |_| return true else |_| {}
    if (std.fmt.parseFloat(f64, text)) |_| return true else |_| {}
    return false;
}

fn next(self: *Parser) !yaml.EventType {
    if (self.budget.events == 0) return error.TooManyEvents;
    self.budget.events -= 1;
    self.event = self.scanner.next() catch |err| return switch (err) {
        error.OutOfMemory => error.YamlWorkspaceLimit,
        error.NestingTooDeep => error.TooDeep,
        error.UndefinedAlias => error.UnknownAlias,
        error.RecursiveAlias => error.RecursiveAlias,
        else => error.InvalidYaml,
    };
    return std.meta.activeTag(self.event);
}

fn value(self: *Parser, depth: u8, key: ?[]const u8) anyerror!Value {
    if (depth >= depth_max) return error.TooDeep;
    const arena = self.arena;
    const anchor = switch (self.event) {
        .mapping_start, .sequence_start => |collection| collection.anchor,
        .scalar => |data| data.anchor,
        .alias => |alias| {
            const target = self.anchors.get(alias.name) orelse return error.UnknownAlias;
            const source = target orelse return error.RecursiveAlias;
            return copy(arena, self.budget, self.tags, source, depth);
        },
        else => return error.InvalidYaml,
    };
    // Anchors are local to this scanner. Only model strings outlive it.
    const name = anchor orelse return self.node(depth, key);
    if (self.anchors.contains(name)) return error.DuplicateAnchor;
    try self.anchors.putNoClobber(arena, name, null);
    const result = try self.node(depth, key);
    // Child anchors can reallocate the table while parsing this node.
    self.anchors.getPtr(name).?.* = result;
    return result;
}

fn node(self: *Parser, depth: u8, key: ?[]const u8) anyerror!Value {
    const arena = self.arena;
    const tag = switch (self.event) {
        .mapping_start, .sequence_start => |collection| collection.tag,
        .scalar => |data| data.tag,
        else => unreachable,
    };
    if (tag) |text| {
        const tags = self.tags orelse return error.UnsupportedTag;
        const field = key orelse return error.UnsupportedTag;
        if (field.len == 0) return error.EmptyKey;
        if (std.mem.eql(u8, text, "!reset")) {
            try tags.put(arena, field.ptr, .reset);
        } else if (std.mem.eql(u8, text, "!override")) {
            try tags.put(arena, field.ptr, .override);
        } else return error.UnsupportedTag;
    }
    switch (self.event) {
        .mapping_start => return self.mapping(depth),
        .sequence_start => {
            var list = std.json.Array.init(arena);
            while (try self.next() != .sequence_end) {
                try list.append(try self.value(depth + 1, null));
            }
            return .{ .array = list };
        },
        .scalar => {
            const text = try self.scalar();
            if (self.event.scalar.style == .plain) {
                if (text.len == 0 or std.mem.eql(u8, text, "~") or
                    std.ascii.eqlIgnoreCase(text, "null")) return .null;
                if (self.budget.scalars) |values| {
                    if (plainValue(text)) |entry| try values.put(arena, text.ptr, entry);
                }
                if (self.event.scalar.anchor != null or
                    std.mem.eql(u8, key orelse "", "user") or
                    std.mem.eql(u8, key orelse "", "sbom") or
                    std.mem.eql(u8, key orelse "", "provenance"))
                {
                    if (plainNumber(text)) try self.plain_ids.put(arena, text.ptr, {});
                }
            }
            return .{ .string = text };
        },
        else => return error.InvalidYaml,
    }
}

fn plainValue(text: []const u8) ?Value {
    if (std.ascii.eqlIgnoreCase(text, "true")) return .{ .bool = true };
    if (std.ascii.eqlIgnoreCase(text, "false")) return .{ .bool = false };
    if (std.fmt.parseInt(i64, text, 10)) |number| {
        return .{ .integer = number };
    } else |_| {}
    if (std.mem.findAny(u8, text, ".eE") != null) {
        const number = std.fmt.parseFloat(f64, text) catch return null;
        if (std.math.isFinite(number)) return .{ .float = number };
    }
    return null;
}

fn scalar(self: *Parser) ![]const u8 {
    const text = self.event.scalar.value;
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidScalar;
    return self.arena.dupe(u8, text);
}

// Explicit entries win regardless of their position. Among merged mappings,
// the first one wins. A merge replaces whole values, never nested fields.
fn mapping(self: *Parser, depth: u8) !Value {
    var map: std.json.ObjectMap = .empty;
    var merge: ?Value = null;
    while (try self.next() != .mapping_end) {
        if (self.event != .scalar) return error.ExpectedKey;
        const data = self.event.scalar;
        if (data.tag != null or data.anchor != null) return error.UnsupportedKey;
        const field = try self.scalar();
        const inherit = data.style == .plain and std.mem.eql(u8, field, "<<");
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
    return copy(arena, budget, null, source, 2);
}

fn copy(
    arena: std.mem.Allocator,
    budget: *Budget,
    directives: ?*Tags,
    source: Value,
    depth: u8,
) anyerror!Value {
    if (depth >= depth_max) return error.TooDeep;
    if (budget.copies == 0) return error.AliasExpansionLimit;
    budget.copies -= 1;
    switch (source) {
        .object => |object| {
            var result: std.json.ObjectMap = .empty;
            for (object.keys(), object.values()) |field, entry| {
                try budget.charge(field.len);
                var key = field;
                if (directives) |tags| {
                    if (tags.get(field.ptr)) |tag| {
                        key = try arena.dupe(u8, field);
                        try tags.put(arena, key.ptr, tag);
                    }
                }
                const item = try copy(arena, budget, directives, entry, depth + 1);
                try result.putNoClobber(arena, key, item);
            }
            return .{ .object = result };
        },
        .array => |array| {
            var result = std.json.Array.init(arena);
            for (array.items) |entry| try result.append(try copy(arena, budget, directives, entry, depth + 1));
            return .{ .array = result };
        },
        .string => |text| try budget.charge(text.len),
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

test "Compose owns decoded scalars and retains plain style through aliases" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var budget = Budget{};
    const input = try arena.dupe(u8, "\xef\xbb\xbf---\r\nuid: &id '1001'\r\n" ++
        "services: {app: {user: *id}}\r\n" ++
        "literal: |-\r\n  a\r\n  b\r\nfolded: >-\r\n  a\r\n  b\r\n" ++
        "quoted: 'null'\r\nempty: ~\r\nunicode: \"\\u2603\"\r\n");
    const doc = (try parse(arena, input, &budget, null)).object;
    @memset(input, 0);
    const app = doc.get("services").?.object.get("app").?.object;
    try t.expectEqualStrings("1001", app.get("user").?.string);
    try t.expectEqualStrings("a\nb", doc.get("literal").?.string);
    try t.expectEqualStrings("a b", doc.get("folded").?.string);
    try t.expectEqualStrings("null", doc.get("quoted").?.string);
    try t.expect(doc.get("empty").? == .null);
    try t.expectEqualStrings("☃", doc.get("unicode").?.string);
    const numeric = "uid: &id 1001\nservices: {app: {user: *id}}";
    try t.expectError(error.ExpectedString, parse(arena, numeric, &budget, null));
}

test "invalid streams and excessive nesting fail before model expansion" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var budget = Budget{};
    try t.expectError(error.MissingDocument, parse(arena, "# empty\n", &budget, null));
    try t.expectError(error.InvalidYaml, parse(arena, "key: \xff", &budget, null));
    try t.expectError(error.InvalidScalar, parse(arena, "key: \"\\0\"", &budget, null));
    const deep = try arena.alloc(u8, bytes_max);
    @memset(deep, '[');
    try t.expectError(error.TooDeep, parse(arena, deep, &budget, null));
    try t.expectEqual((Budget{}).copies, budget.copies);
}
