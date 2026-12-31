// compose-go v2.17.0 uses go.yaml.in/yaml/v4 v4.0.0,
// internal/libyaml/resolver.go. Keep scalar types for raw config while
// rendering string-valued fields using Go's default numeric formatting.
const std = @import("std");
const Str = []const u8;
const Value = std.json.Value;
const A = std.mem.Allocator;

// compose-go v2.17.0 types/types.go string maps decode null as "".
pub fn driverOptions(value: *Value) !void {
    if (value.* != .object) return error.ExpectedMapping;
    for (value.object.values()) |*item| switch (item.*) {
        .null => item.* = .{ .string = "" },
        .string => {},
        else => return error.ExpectedString,
    };
}

pub fn tagName(tag: Str) Str {
    for ([_]Str{ "!!", "tag:yaml.org,2002:" }) |prefix| {
        if (std.mem.startsWith(u8, tag, prefix)) return tag[prefix.len..];
    }
    return "";
}

fn matches(text: Str, lower: Str, title: Str, upper: Str) bool {
    return std.mem.eql(u8, text, lower) or std.mem.eql(u8, text, title) or std.mem.eql(u8, text, upper);
}

fn integer(text: Str) ?i64 {
    const digits = std.mem.trimStart(u8, text, "+-");
    const legacy = digits.len > 1 and digits[0] == '0' and std.ascii.isDigit(digits[1]);
    return std.fmt.parseInt(i64, text, if (legacy) 8 else 0) catch null;
}

fn numeric(a: A, source: Str) !?Value {
    if (std.mem.findScalar(u8, "+-.0123456789", source[0]) == null) return null;
    const text = if (std.mem.findScalar(u8, source, '_') != null)
        try std.mem.replaceOwned(u8, a, source, "_", "")
    else
        source;
    if (integer(text)) |n| return .{ .integer = n };
    if (std.mem.findNone(u8, text, "+-.0123456789eE") != null) return null;
    // Never silently round a large integer to a different identifier.
    if (std.mem.findAny(u8, text, ".eE") == null) {
        _ = std.fmt.parseInt(i64, text, 10) catch return null;
    }
    const n = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(n)) return null;
    return .{ .float = n };
}

pub fn resolve(a: A, text: Str, explicit: ?Str) !Value {
    var value: Value = .{ .string = text };
    if (text.len == 0 or std.mem.eql(u8, text, "~") or matches(text, "null", "Null", "NULL")) {
        value = .null;
    } else if (matches(text, "true", "True", "TRUE")) {
        value = .{ .bool = true };
    } else if (matches(text, "false", "False", "FALSE")) {
        value = .{ .bool = false };
    } else if (try numeric(a, text)) |number| value = number;
    const tag = explicit orelse return value;
    if (std.mem.eql(u8, tag, "float") and value == .integer) return .{ .float = @floatFromInt(value.integer) };
    const kinds = [_]std.meta.Tag(Value){ .integer, .bool, .float, .null };
    for ([_]Str{ "int", "bool", "float", "null" }, kinds) |name, kind| {
        if (!std.mem.eql(u8, tag, name)) continue;
        if (std.meta.activeTag(value) != kind) return error.InvalidScalar;
        return value;
    }
    return error.UnsupportedTag;
}

pub fn render(a: A, value: Value) !Str {
    switch (value) {
        .integer => return std.fmt.allocPrint(a, "{d}", .{value.integer}),
        .bool => return a.dupe(u8, if (value.bool) "true" else "false"),
        .float => |n| {
            const abs = @abs(n);
            if (abs == 0 or (abs >= 1e-4 and abs < 1e6)) return std.fmt.allocPrint(a, "{d}", .{n});
            var buf: [48]u8 = undefined;
            const raw = try std.fmt.bufPrint(&buf, "{e}", .{n});
            const pos = std.mem.findScalar(u8, raw, 'e').?;
            const exponent = try std.fmt.parseInt(i16, raw[pos + 1 ..], 10);
            return std.fmt.allocPrint(a, "{s}e{c}{d:0>2}", .{ raw[0..pos], @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
        },
        else => unreachable,
    }
}

// compose-go v2.17.0 loader/interpolate.go toBoolean. Apply only to
// boolean fields after interpolation, never to arbitrary scalar text.
pub fn boolean(value: Value) ?bool {
    if (value == .bool) return value.bool;
    if (value != .string) return null;
    for ([_]Str{ "true", "yes", "on", "y" }) |word| {
        if (std.ascii.eqlIgnoreCase(value.string, word)) return true;
    }
    for ([_]Str{ "false", "no", "off", "n" }) |word| {
        if (std.ascii.eqlIgnoreCase(value.string, word)) return false;
    }
    return null;
}
