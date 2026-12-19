// libyaml 0.2.5 include/yaml.h, parser event API. Copy scalar bytes before
// deleting each event. Reject aliases so input size bounds expanded size.
const std = @import("std");
const yaml = @import("yaml");
const Value = std.json.Value;
const Parser = @This();

arena: std.mem.Allocator,
parser: yaml.yaml_parser_t = undefined,
event: yaml.yaml_event_t = .{},
remaining: u16,
tags: ?*Tags,

// Each mapping key owns a distinct arena copy. Its address survives map
// growth and interpolation, so directives cannot collide with user fields.
pub const Tags = std.AutoHashMapUnmanaged([*]const u8, enum { reset, override });
pub const events_max = 8192;

pub const bytes_max = 256 * 1024;

pub fn parse(
    arena: std.mem.Allocator,
    input: []const u8,
    remaining: *u16,
    tags: ?*Tags,
) !Value {
    if (input.len > bytes_max) return error.ProjectTooLarge;
    var self = Parser{ .arena = arena, .remaining = remaining.*, .tags = tags };
    defer remaining.* = self.remaining;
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
    return result;
}

fn next(self: *Parser) !u32 {
    if (self.remaining == 0) return error.TooManyEvents;
    self.remaining -= 1;
    yaml.yaml_event_delete(&self.event);
    if (yaml.yaml_parser_parse(&self.parser, &self.event) == 0) return error.InvalidYaml;
    return self.event.type;
}

fn value(self: *Parser, depth: u8, key: ?[]const u8) anyerror!Value {
    if (depth >= 16) return error.TooDeep;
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
        yaml.YAML_MAPPING_START_EVENT => {
            var map: std.json.ObjectMap = .empty;
            while (try self.next() != yaml.YAML_MAPPING_END_EVENT) {
                if (self.event.type != yaml.YAML_SCALAR_EVENT) return error.ExpectedKey;
                if (self.event.data.scalar.tag != null) return error.UnsupportedTag;
                const field = try self.scalar();
                if (map.contains(field)) return error.DuplicateKey;
                _ = try self.next();
                try map.putNoClobber(arena, field, try self.value(depth + 1, field));
            }
            return .{ .object = map };
        },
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
            }
            return .{ .string = text };
        },
        yaml.YAML_ALIAS_EVENT => return error.UnsupportedAlias,
        else => return error.InvalidYaml,
    }
}

fn scalar(self: *Parser) ![]const u8 {
    const data = self.event.data.scalar;
    const text = data.value[0..data.length];
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidScalar;
    return self.arena.dupe(u8, text);
}
