// libyaml 0.2.5 include/yaml.h, parser event API. Copy scalar bytes before
// deleting each event. Reject aliases so input size bounds expanded size.
const std = @import("std");
const yaml = @import("yaml");
const Value = std.json.Value;
const Parser = @This();

arena: std.mem.Allocator,
parser: yaml.yaml_parser_t = undefined,
event: yaml.yaml_event_t = .{},
remaining: u16 = 8192,

pub const bytes_max = 256 * 1024;

pub fn parse(arena: std.mem.Allocator, input: []const u8) !Value {
    if (input.len > bytes_max) return error.ProjectTooLarge;
    var self = Parser{ .arena = arena };
    if (yaml.yaml_parser_initialize(&self.parser) == 0) return error.OutOfMemory;
    defer yaml.yaml_parser_delete(&self.parser);
    defer yaml.yaml_event_delete(&self.event);
    yaml.yaml_parser_set_input_string(&self.parser, input.ptr, input.len);
    if (try self.next() != yaml.YAML_STREAM_START_EVENT) return error.InvalidYaml;
    if (try self.next() != yaml.YAML_DOCUMENT_START_EVENT) return error.MissingDocument;
    _ = try self.next();
    const result = try self.value(0);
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

fn value(self: *Parser, depth: u8) anyerror!Value {
    if (depth >= 16) return error.TooDeep;
    const arena = self.arena;
    switch (self.event.type) {
        yaml.YAML_MAPPING_START_EVENT => {
            if (self.event.data.mapping_start.tag != null) return error.UnsupportedTag;
            var map: std.json.ObjectMap = .empty;
            while (try self.next() != yaml.YAML_MAPPING_END_EVENT) {
                if (self.event.type != yaml.YAML_SCALAR_EVENT) return error.ExpectedKey;
                const key = try self.scalar();
                if (map.contains(key)) return error.DuplicateKey;
                _ = try self.next();
                try map.putNoClobber(arena, key, try self.value(depth + 1));
            }
            return .{ .object = map };
        },
        yaml.YAML_SEQUENCE_START_EVENT => {
            if (self.event.data.sequence_start.tag != null) return error.UnsupportedTag;
            var list = std.json.Array.init(arena);
            while (try self.next() != yaml.YAML_SEQUENCE_END_EVENT) {
                try list.append(try self.value(depth + 1));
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
    if (data.tag != null) return error.UnsupportedTag;
    const text = data.value[0..data.length];
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidScalar;
    if (std.mem.findScalar(u8, text, '$') != null) return error.UnsupportedInterpolation;
    return self.arena.dupe(u8, text);
}
