// HashiCorp HCL v2 native syntax specification, bodies, attributes, collection
// constructors and comments. Keep literal parsing independent of Bake semantics.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Str = u.Str;
const V = u.V;
const Parser = @This();
a: u.A,
rest: Str,

fn skip(p: *Parser) !void {
    while (p.rest.len != 0) {
        if (std.ascii.isWhitespace(p.rest[0]) or p.rest[0] == ',') {
            p.rest = p.rest[1..];
        } else if (p.rest[0] == '#' or std.mem.startsWith(u8, p.rest, "//")) {
            p.rest = p.rest[std.mem.sliceTo(p.rest, '\n').len..];
        } else if (std.mem.cutPrefix(u8, p.rest, "/*")) |rest| {
            const end = std.mem.indexOf(u8, rest, "*/") orelse return error.UnclosedComment;
            p.rest = rest[end + 2 ..];
        } else break;
    }
}
fn take(p: *Parser, ch: u8) !bool {
    try p.skip();
    if (p.rest.len == 0 or p.rest[0] != ch) return false;
    p.rest = p.rest[1..];
    return true;
}
fn token(p: *Parser) !Str {
    try p.skip();
    if (p.rest.len == 0) return error.UnexpectedEnd;
    const text = p.rest;
    if (text[0] == '"') {
        var i: usize = 1;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\') {
                i += 1;
                continue;
            }
            if (text[i] == '"') {
                p.rest = text[i + 1 ..];
                return text[0 .. i + 1];
            }
        }
        return error.UnterminatedString;
    }
    var i: usize = 0;
    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or std.mem.findScalar(u8, "_.-", text[i]) != null)) i += 1;
    if (i == 0) return error.InvalidToken;
    p.rest = text[i..];
    return text[0..i];
}
fn value(p: *Parser, depth: u8) anyerror!V {
    if (depth > 32) return error.NestingTooDeep;
    if (try p.take('{')) {
        var obj = V{ .object = .empty };
        while (!try p.take('}')) {
            const raw = try p.token();
            const key = if (raw[0] == '"') try u.str(try u.parse(p.a, raw)) else raw;
            if (!try p.take('=') and !try p.take(':')) return error.ExpectedAssignment;
            if (obj.object.contains(key)) return error.DuplicateAttribute;
            try u.put(p.a, &obj, key, try p.value(depth + 1));
        }
        return obj;
    }
    if (try p.take('[')) {
        var list = std.json.Array.init(p.a);
        while (!try p.take(']')) try list.append(try p.value(depth + 1));
        return .{ .array = list };
    }
    const raw = try p.token();
    // A bare traversal and a single interpolation refer to the same value.
    if (std.ascii.isAlphabetic(raw[0]) or raw[0] == '_') {
        if (!u.is(raw, "true", "false") and !u.eq(u8, raw, "null")) {
            return .{ .string = try std.mem.concat(p.a, u8, &.{ "${", raw, "}" }) };
        }
    }
    return u.parse(p.a, raw);
}
pub fn parse(a: u.A, text: Str) !V {
    var p = Parser{ .a = a, .rest = text };
    var doc = V{ .object = .empty };
    while (true) {
        try p.skip();
        if (p.rest.len == 0) return doc;
        const kind = try p.token();
        const name = try u.str(try u.parse(a, try p.token()));
        const block = try p.value(0);
        if (block != .object) return error.ExpectedBlock;
        const slot = try doc.object.getOrPut(a, kind);
        if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
        if (slot.value_ptr.object.contains(name)) return error.DuplicateBlock;
        try u.put(a, slot.value_ptr, name, block);
    }
}

test "HCL collections and malformed declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parse(a, "/*x*/ target \"a\" { tags=[\"a:b\"] #comment\n args={ A=\"x\" } }");
    try std.testing.expect(u.get(doc, "target") != null);
    try std.testing.expectError(error.DuplicateAttribute, parse(a, "target \"x\" { a=1 a=2 }"));
    try std.testing.expectError(error.UnclosedComment, parse(a, "/*"));
}
