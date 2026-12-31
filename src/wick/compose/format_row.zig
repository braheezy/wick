// Compose v5.8.1 cmd/formatter/container.go and Docker CLI v29.10.1
// templates/templates.go, cli/command/formatter/custom.go. Evaluate only
// known operations on a serialized row. Field data never becomes code.
const std = @import("std");
const A = std.mem.Allocator;
const Writer = std.Io.Writer;
const Str = []const u8;
const Value = std.json.Value;
const eq = std.mem.eql;
const space = " \t\r\n";
const limit = 4096;

pub fn pattern(a: A, value: Str) !Str {
    if (value.len > limit) return error.UnsupportedFormat;
    const tabs = try std.mem.replaceOwned(u8, a, value, "\\t", "\t");
    return try std.mem.replaceOwned(u8, a, tabs, "\\n", "\n");
}

pub fn render(a: A, out: *Writer, format: Str, row: anytype) !void {
    return write(a, out, format, row, .{});
}

pub const Context = struct {
    header: bool = false,
    labels: ?std.json.ObjectMap = null,
};

pub fn write(_: A, out: *Writer, format: Str, row: anytype, ctx: Context) !void {
    if (eq(u8, format, "json")) {
        try std.json.Stringify.value(row, .{}, out);
    } else {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const data = try std.json.Stringify.valueAlloc(arena, row, .{});
        const value = try std.json.parseFromSliceLeaky(Value, arena, data, .{});
        var renderer = Renderer{ .out = out, .ctx = ctx, .root = value };
        try renderer.block(std.mem.cutPrefix(u8, format, "table ") orelse format, value, 0);
    }
    try out.writeByte('\n');
}

// Go text/template control actions over Compose rows. Charge expanded
// iterations as well as actions so nested ranges cannot amplify work.
const Action = struct {
    prefix: Str,
    text: Str,
    tail: Str,

    fn next(source: Str) !?Action {
        const start = std.mem.find(u8, source, "{{") orelse return null;
        const body = source[start + 2 ..];
        const end = std.mem.find(u8, body, "}}") orelse return error.UnsupportedFormat;
        return .{ .prefix = source[0..start], .text = std.mem.trim(u8, body[0..end], space), .tail = body[end + 2 ..] };
    }

    fn control(self: Action) ?Str {
        for ([_]Str{ "if ", "range ", "with " }) |key| {
            if (std.mem.cutPrefix(u8, self.text, key)) |condition| return condition;
        }
        return null;
    }
};

const Branch = struct {
    yes: Str,
    no: Str,
    tail: Str,

    fn parse(source: Str) !Branch {
        var rest = source;
        var level: usize = 0;
        var alternate: ?Str = null;
        var yes: ?Str = null;
        while (try Action.next(rest)) |action| {
            const offset = source.len - rest.len + action.prefix.len;
            if (action.control() != null) {
                level += 1;
            } else if (eq(u8, action.text, "end")) {
                if (level == 0) return .{
                    .yes = yes orelse source[0..offset],
                    .no = if (alternate) |other| source[source.len - other.len .. offset] else "",
                    .tail = action.tail,
                };
                level -= 1;
            } else if (level == 0 and eq(u8, action.text, "else")) {
                if (alternate != null) return error.UnsupportedFormat;
                yes = source[0..offset];
                alternate = action.tail;
            }
            rest = action.tail;
        }
        return error.UnsupportedFormat;
    }
};

fn truth(value: Value) bool {
    return switch (value) {
        .null => false,
        .bool => value.bool,
        .integer => value.integer != 0,
        .float => value.float != 0,
        .string => value.string.len != 0,
        .array => value.array.items.len != 0,
        .object => value.object.count() != 0,
        .number_string => true,
    };
}

const Renderer = struct {
    out: *Writer,
    ctx: Context,
    root: Value,
    remaining: usize = 512,

    fn charge(self: *Renderer) !void {
        if (self.remaining == 0) return error.UnsupportedFormat;
        self.remaining -= 1;
    }

    fn block(self: *Renderer, source: Str, row: Value, depth: usize) anyerror!void {
        if (depth >= 12) return error.UnsupportedFormat;
        try self.charge();
        var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer work.deinit();
        var rest = source;
        while (try Action.next(rest)) |action| {
            try self.charge();
            try self.out.writeAll(action.prefix);
            _ = work.reset(.retain_capacity);
            const condition = action.control();
            var expr = Expression{ .a = work.allocator(), .row = row, .root = self.root, .ctx = self.ctx, .rest = condition orelse action.text };
            const result = try expr.pipeline(0);
            if (expr.rest.len != 0) return error.UnsupportedFormat;
            rest = action.tail;
            if (condition == null) {
                if (result == .string) try self.out.writeAll(result.string) else try std.json.Stringify.value(result, .{}, self.out);
                continue;
            }
            const branch = try Branch.parse(rest);
            rest = branch.tail;
            if (!truth(result)) {
                try self.block(branch.no, row, depth + 1);
            } else if (std.mem.startsWith(u8, action.text, "range ")) {
                if (result != .array) return error.InvalidField;
                for (result.array.items) |item| try self.block(branch.yes, item, depth + 1);
            } else {
                const selected = if (std.mem.startsWith(u8, action.text, "with ")) result else row;
                try self.block(branch.yes, selected, depth + 1);
            }
        }
        try self.out.writeAll(rest);
    }
};

fn string(v: Value) !Str {
    return if (v == .string) v.string else error.InvalidField;
}

fn number(v: Value) !usize {
    if (v != .integer or v.integer < 0 or v.integer > limit) return error.InvalidField;
    return @intCast(v.integer);
}

fn field(row: Value, path: Str) !Value {
    if (eq(u8, path, ".")) return row;
    var parts = std.mem.splitScalar(u8, std.mem.cutPrefix(u8, path, ".") orelse return error.UnsupportedFormat, '.');
    var v = row;
    while (parts.next()) |key| {
        if (v != .object) return error.InvalidField;
        v = v.object.get(key) orelse return error.InvalidField;
    }
    return v;
}

const Expression = struct {
    a: A,
    row: Value,
    root: Value,
    rest: Str,
    ctx: Context,

    fn trim(self: *Expression) void {
        self.rest = std.mem.trimStart(u8, self.rest, space);
    }

    fn word(self: *Expression) !Str {
        const end = std.mem.findAny(u8, self.rest, space ++ "|()") orelse self.rest.len;
        if (end == 0) return error.UnsupportedFormat;
        const token = self.rest[0..end];
        self.rest = self.rest[end..];
        return token;
    }

    fn quoted(self: *Expression) !Value {
        const quote = self.rest[0];
        var i: usize = 1;
        while (i < self.rest.len) : (i += 1) {
            if (quote == '"' and self.rest[i] == '\\') {
                i += 1;
                continue;
            }
            if (self.rest[i] != quote) continue;
            const literal = self.rest[0 .. i + 1];
            self.rest = self.rest[i + 1 ..];
            if (quote == '`') return .{ .string = literal[1..i] };
            return std.json.parseFromSliceLeaky(Value, self.a, literal, .{});
        }
        return error.UnsupportedFormat;
    }

    fn atom(self: *Expression, depth: usize) anyerror!Value {
        if (self.rest.len == 0) return error.UnsupportedFormat;
        switch (self.rest[0]) {
            '"', '`' => return self.quoted(),
            '(' => {
                self.rest = self.rest[1..];
                const v = try self.pipeline(depth + 1);
                self.rest = std.mem.cutPrefix(u8, self.rest, ")") orelse return error.UnsupportedFormat;
                if (std.mem.startsWith(u8, self.rest, ".")) return field(v, try self.word());
                return v;
            },
            '.' => return field(self.row, try self.word()),
            '$' => {
                const target = try self.word();
                return if (target.len == 1) self.root else field(self.root, target[1..]);
            },
            '0'...'9' => return .{ .integer = try std.fmt.parseUnsigned(u16, try self.word(), 10) },
            else => return error.UnsupportedFormat,
        }
    }

    fn pipeline(self: *Expression, depth: usize) anyerror!Value {
        if (depth >= 12) return error.UnsupportedFormat;
        var prior: ?Value = null;
        for (0..16) |_| {
            self.trim();
            const v = try self.command(depth, prior);
            if (v == .string and v.string.len > 65536) return error.UnsupportedFormat;
            self.trim();
            if (!std.mem.startsWith(u8, self.rest, "|")) return v;
            self.rest = self.rest[1..];
            prior = v;
        }
        return error.UnsupportedFormat;
    }

    fn command(self: *Expression, depth: usize, prior: ?Value) !Value {
        if (self.rest.len == 0) return error.UnsupportedFormat;
        const method = std.mem.startsWith(u8, self.rest, ".Label ") or std.mem.startsWith(u8, self.rest, ".Label\t");
        if (!method and !std.ascii.isAlphabetic(self.rest[0])) {
            if (prior != null) return error.UnsupportedFormat;
            return self.atom(depth);
        }
        const name = try self.word();
        var args: [3]Value = undefined;
        var n: usize = 0;
        self.trim();
        while (self.rest.len != 0 and self.rest[0] != ')' and self.rest[0] != '|') {
            if (n == args.len) return error.UnsupportedFormat;
            args[n] = try self.atom(depth);
            n += 1;
            self.trim();
        }
        if (prior) |input| {
            if (n == args.len) return error.UnsupportedFormat;
            args[n] = input;
            n += 1;
        }
        return self.apply(name, args[0..n]);
    }

    fn label(self: *const Expression, name: Str) !Value {
        if (self.ctx.header) {
            const i = if (std.mem.findScalarLast(u8, name, '.')) |pos| pos + 1 else 0;
            const text = try self.a.dupe(u8, name[i..]);
            for (text) |*c| {
                if (c.* == '-' or c.* == '_') c.* = ' ';
            }
            return .{ .string = text };
        }
        const labels = self.ctx.labels orelse return error.InvalidField;
        return labels.get(name) orelse .{ .string = "" };
    }

    fn apply(self: *const Expression, name: Str, args: []const Value) !Value {
        if (args.len == 0) return error.UnsupportedFormat;
        const v = args[0];
        if (args.len == 1) {
            if (eq(u8, name, ".Label")) return self.label(try string(v));
            if (eq(u8, name, "len")) return .{ .integer = @intCast(switch (v) {
                .array => v.array.items.len,
                .object => v.object.count(),
                .string => v.string.len,
                .null => 0,
                else => return error.InvalidField,
            }) };
            if (eq(u8, name, "json")) return if (self.ctx.header) v else .{ .string = try std.json.Stringify.valueAlloc(self.a, v, .{}) };
            if (eq(u8, name, "upper") or eq(u8, name, "lower") or eq(u8, name, "title")) {
                if (self.ctx.header) return v;
                const text = try self.a.dupe(u8, try string(v));
                var first = true;
                for (text) |*c| {
                    if (name[0] == 'l') c.* = std.ascii.toLower(c.*) else if (name[0] == 'u' or first) c.* = std.ascii.toUpper(c.*);
                    first = !std.ascii.isAlphanumeric(c.*) and c.* != '_';
                }
                return .{ .string = text };
            }
        }
        if (args.len == 2) return self.binary(name, v, args[1]);
        if (args.len == 3 and eq(u8, name, "pad")) {
            const text = try string(v);
            if (text.len == 0) return v;
            const left = try number(args[1]);
            const right = try number(args[2]);
            const padded = try self.a.alloc(u8, left + text.len + right);
            @memset(padded, ' ');
            @memcpy(padded[left..][0..text.len], text);
            return .{ .string = padded };
        }
        return error.UnsupportedFormat;
    }

    fn binary(self: *const Expression, name: Str, v: Value, arg: Value) !Value {
        if (eq(u8, name, "eq") or eq(u8, name, "ne")) {
            const same = switch (v) {
                .string => eq(u8, v.string, try string(arg)),
                .integer => if (arg == .integer) v.integer == arg.integer else return error.InvalidField,
                else => return error.InvalidField,
            };
            return .{ .bool = if (name[0] == 'e') same else !same };
        }
        if (eq(u8, name, "index")) {
            const i = try number(arg);
            if (v == .array and i < v.array.items.len) return v.array.items[i];
            if (v == .string and i < v.string.len) return .{ .integer = v.string[i] };
            return error.InvalidField;
        }
        if (eq(u8, name, "truncate")) {
            if (self.ctx.header) return v;
            const text = try string(v);
            return .{ .string = text[0..@min(text.len, try number(arg))] };
        }
        if (eq(u8, name, "split")) {
            if (self.ctx.header) return v;
            const sep = try string(arg);
            if (sep.len == 0) return error.UnsupportedFormat;
            var parts = std.mem.splitSequence(u8, try string(v), sep);
            var result = std.json.Array.init(self.a);
            while (parts.next()) |part| {
                if (result.items.len == limit) return error.UnsupportedFormat;
                try result.append(.{ .string = part });
            }
            return .{ .array = result };
        }
        if (eq(u8, name, "join")) {
            if (self.ctx.header) return v;
            if (v == .null) return .{ .string = "" };
            if (v != .array) return error.InvalidField;
            const sep = try string(arg);
            var text: Writer.Allocating = .init(self.a);
            for (v.array.items, 0..) |part, i| {
                if (i != 0) try text.writer.writeAll(sep);
                try text.writer.writeAll(try string(part));
                if (text.written().len > 65536) return error.UnsupportedFormat;
            }
            return .{ .string = text.written() };
        }
        return error.UnsupportedFormat;
    }
};

test "Compose row actions constrain expansion and treat field contents as data" {
    const t = std.testing;
    var out = Writer.Allocating.init(t.allocator);
    defer out.deinit();
    const row = .{ .Name = "{{.Secret}}", .Secret = "hidden", .Ports = [_]u16{ 80, 81 } };
    try render(t.allocator, &out.writer, "{{.Name}}", row);
    try t.expectEqualStrings("{{.Secret}}\n", out.written());
    try t.expectError(error.InvalidField, render(t.allocator, &out.writer, "{{pad .Name 65535 1}}", row));
    for ([_]Str{
        "{{if .Name}}",
        "{{else}}",
        "{{.Name | unknown}}",
        "{{range $.Ports}}{{range $.Ports}}{{range $.Ports}}{{range $.Ports}}{{range $.Ports}}{{range $.Ports}}{{range $.Ports}}{{range $.Ports}}{{range $.Ports}}x{{end}}{{end}}{{end}}{{end}}{{end}}{{end}}{{end}}{{end}}{{end}}",
        "{{(((((((((((((.Name)))))))))))))}}",
    }) |template| {
        try t.expectError(error.UnsupportedFormat, render(t.allocator, &out.writer, template, row));
    }
}
