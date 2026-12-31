// compose-go v2.17.0 template/variables.go and Compose v5.8.1 cmd/compose/config.go.
const std = @import("std");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Variable = struct {
    Name: Str,
    DefaultValue: Str = "",
    PresenceValue: Str = "",
    Required: bool = false,
};
const Map = std.StringArrayHashMapUnmanaged(Variable);
pub const Format = enum { table, json, yaml };

pub fn render(arena: Allocator, tree: std.json.Value, format: Format, out: *std.Io.Writer) !void {
    var variables: Map = .empty;
    var scan_left: usize = 64 * 1024 * 1024;
    try collect(arena, &variables, tree, 0, &scan_left);
    const keys = try arena.dupe(Str, variables.keys());
    std.mem.sort(Str, keys, {}, less);
    switch (format) {
        .table => try table(out, variables, keys),
        .json => try json(out, variables, keys),
        .yaml => try yaml(out, variables, keys),
    }
}

fn less(_: void, left: Str, right: Str) bool {
    return std.mem.lessThan(u8, left, right);
}

fn collect(
    arena: Allocator,
    map: *Map,
    value: std.json.Value,
    depth: u8,
    scan_left: *usize,
) !void {
    if (depth >= 32) return error.TooDeep;
    switch (value) {
        .string => |text| try extract(arena, map, text, 0, scan_left),
        .array => |array| for (array.items) |child| try collect(arena, map, child, depth + 1, scan_left),
        .object => |object| for (object.values()) |child| try collect(arena, map, child, depth + 1, scan_left),
        else => {},
    }
}

fn nameStart(byte: u8) bool {
    return byte == '_' or std.ascii.isAlphabetic(byte);
}

fn combine(arena: Allocator, map: *Map, variable: Variable) !void {
    const entry = try map.getOrPut(arena, variable.Name);
    if (!entry.found_existing) {
        entry.value_ptr.* = variable;
        return;
    }
    const previous = entry.value_ptr;
    previous.Required = previous.Required or variable.Required;
    if (previous.DefaultValue.len == 0) previous.DefaultValue = variable.DefaultValue;
    if (previous.PresenceValue.len == 0) previous.PresenceValue = variable.PresenceValue;
}

// Inventory traverses every substitution arm, including unused required messages.
fn extract(arena: Allocator, map: *Map, input: Str, depth: u8, scan_left: *usize) !void {
    if (depth >= 16) return error.InterpolationTooDeep;
    var rest = input;
    while (std.mem.findScalar(u8, rest, '$')) |pos| {
        rest = rest[pos + 1 ..];
        if (rest.len == 0) break;
        if (rest[0] == '$') {
            rest = rest[1..];
            continue;
        }
        const braced = rest[0] == '{';
        if (braced) rest = rest[1..];
        if (rest.len == 0 or !nameStart(rest[0])) {
            if (braced) try combine(arena, map, .{ .Name = "" });
            continue;
        }
        var count: usize = 1;
        while (count < rest.len and (nameStart(rest[count]) or std.ascii.isDigit(rest[count]))) {
            count += 1;
        }
        var variable = Variable{ .Name = rest[0..count] };
        rest = rest[count..];
        if (braced) {
            const end = try closingBrace(rest, scan_left) orelse {
                try combine(arena, map, .{ .Name = "" });
                continue;
            };
            const suffix = rest[0..end];
            rest = rest[end + 1 ..];
            const operator = if (std.mem.startsWith(u8, suffix, ":")) suffix[1..] else suffix;
            if (suffix.len != 0 and operator.len == 0) {
                try combine(arena, map, .{ .Name = "" });
                continue;
            }
            if (operator.len != 0) {
                const word = operator[1..];
                switch (operator[0]) {
                    '-' => variable.DefaultValue = word,
                    '+' => variable.PresenceValue = word,
                    '?' => variable.Required = true,
                    else => {
                        try combine(arena, map, .{ .Name = "" });
                        continue;
                    },
                }
                try combine(arena, map, variable);
                try extract(arena, map, word, depth + 1, scan_left);
                continue;
            }
        }
        try combine(arena, map, variable);
    }
}

fn closingBrace(text: Str, scan_left: *usize) !?usize {
    var nesting: usize = 0;
    for (text, 0..) |byte, index| {
        if (scan_left.* == 0) return error.ExpansionTooLarge;
        scan_left.* -= 1;
        switch (byte) {
            '{' => nesting += 1,
            '}' => {
                if (nesting == 0) return index;
                nesting -= 1;
            },
            else => {},
        }
    }
    return null;
}

fn cell(out: *std.Io.Writer, value: Str, width: usize) !void {
    std.debug.assert(width >= value.len);
    try out.writeAll(value);
    try out.splatByteAll(' ', width - value.len);
}

fn table(out: *std.Io.Writer, variables: Map, keys: []const Str) !void {
    var name_width: usize = 20;
    var default_width: usize = 20;
    for (keys) |key| {
        const variable = variables.get(key).?;
        name_width = @max(name_width, key.len + 3);
        default_width = @max(default_width, variable.DefaultValue.len + 3);
    }
    // A single long default must not amplify every other row without bound.
    const max_table_bytes = 16 * 1024 * 1024;
    if (keys.len > max_table_bytes / (name_width + default_width + 20)) {
        return error.ExpansionTooLarge;
    }
    try cell(out, "NAME", name_width);
    try cell(out, "REQUIRED", 20);
    try cell(out, "DEFAULT VALUE", default_width);
    try out.writeAll("ALTERNATE VALUE\n");
    for (keys) |key| {
        const variable = variables.get(key).?;
        try cell(out, key, name_width);
        try cell(out, if (variable.Required) "true" else "false", 20);
        try cell(out, variable.DefaultValue, default_width);
        try out.print("{s}\n", .{variable.PresenceValue});
    }
}

fn json(out: *std.Io.Writer, variables: Map, keys: []const Str) !void {
    var writer: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_4 } };
    try writer.beginObject();
    for (keys) |key| {
        try writer.objectField(key);
        try writer.write(variables.get(key).?);
    }
    try writer.endObject();
    try out.writeAll("\n\n");
}

fn yaml(out: *std.Io.Writer, variables: Map, keys: []const Str) !void {
    if (keys.len == 0) try out.writeAll("{}\n");
    for (keys) |key| {
        const variable = variables.get(key).?;
        try std.json.Stringify.value(key, .{}, out);
        try out.writeAll(":\n    name: ");
        try std.json.Stringify.value(key, .{}, out);
        try out.writeAll("\n    defaultvalue: ");
        try std.json.Stringify.value(variable.DefaultValue, .{}, out);
        try out.writeAll("\n    presencevalue: ");
        try std.json.Stringify.value(variable.PresenceValue, .{}, out);
        try out.print("\n    required: {}\n", .{variable.Required});
    }
}
