// Compose v5.8.1 cmd/compose/list.go match. Validated project names use
// lowercase ASCII, digits, '_' and '-' and fit in a 64-byte replica name.
// Each row records all possible end offsets for one start offset. Matching
// never backtracks, even for nested repetition with empty alternatives.
const std = @import("std");
const Str = []const u8;
const Parser = @This();
const Paths = [64]u64;
const none: Paths = @splat(0);
const Error = error{InvalidPattern};
const invalid = error.InvalidPattern;

rest: Str,
name: Str,
fold: bool = false,

pub fn matches(raw: Str, name: Str) bool {
    if (std.mem.eql(u8, raw, name)) return true;
    if (name.len >= 64 or raw.len > 4096) return false;
    var parser = Parser{ .rest = raw, .name = name };
    const paths = parser.expression(0) catch return false;
    if (parser.rest.len != 0) return false;
    for (paths) |ends| if (ends != 0) return true;
    return false;
}

fn bit(index: usize) u64 {
    return @as(u64, 1) << @intCast(index);
}

fn empty(self: *Parser) Paths {
    var paths = none;
    for (0..self.name.len + 1) |i| paths[i] = bit(i);
    return paths;
}

fn append(left: *Paths, right: *const Paths) void {
    for (left) |*row| {
        var starts = row.*;
        row.* = 0;
        while (starts != 0) : (starts &= starts - 1) row.* |= right[@ctz(starts)];
    }
}

fn repeat(self: *Parser, paths: *Paths, min: usize, max: ?usize) void {
    // Each advancing transition consumes at least one character. Any
    // longer successful path must revisit a position via an empty match.
    const cap = self.name.len + 1;
    var exact = self.empty();
    var result = none;
    for (0..@min(max orelse cap, cap) + 1) |n| {
        if (n >= @min(min, cap)) {
            for (&result, exact) |*row, ends| row.* |= ends;
        }
        const previous = exact;
        append(&exact, paths);
        if (std.mem.eql(u64, &previous, &exact)) {
            for (&result, exact) |*row, ends| row.* |= ends;
            break;
        }
    }
    paths.* = result;
}

fn eat(self: *Parser, prefix: Str) bool {
    self.rest = std.mem.cutPrefix(u8, self.rest, prefix) orelse return false;
    return true;
}

fn pop(self: *Parser) Error!u8 {
    if (self.rest.len == 0) return invalid;
    const c = self.rest[0];
    self.rest = self.rest[1..];
    return c;
}

fn number(digits: Str) Error!usize {
    if (digits.len > 1 and digits[0] == '0') return invalid;
    for (digits) |c| if (!std.ascii.isDigit(c)) return invalid;
    const n = std.fmt.parseInt(usize, digits, 10) catch return invalid;
    return if (n <= 1000) n else invalid;
}

fn quantify(self: *Parser, paths: *Paths) Error!void {
    if (self.eat("*")) {
        self.repeat(paths, 0, null);
    } else if (self.eat("+")) {
        self.repeat(paths, 1, null);
    } else if (self.eat("?")) {
        self.repeat(paths, 0, 1);
    } else if (self.eat("{")) {
        const end = std.mem.indexOfScalar(u8, self.rest, '}') orelse return invalid;
        var bounds = std.mem.splitScalar(u8, self.rest[0..end], ',');
        self.rest = self.rest[end + 1 ..];
        const min = try number(bounds.first());
        var max: ?usize = min;
        if (bounds.next()) |upper| max = if (upper.len == 0) null else try number(upper);
        if (bounds.next() != null or (max != null and max.? < min)) return invalid;
        self.repeat(paths, min, max);
    } else return;
    _ = self.eat("?");
}

fn expression(self: *Parser, depth: usize) Error!Paths {
    if (depth > 16) return invalid;
    var alternatives = none;
    while (true) {
        var chain = self.empty();
        while (self.rest.len != 0 and self.rest[0] != ')' and self.rest[0] != '|') {
            var paths = try self.atom(depth);
            try self.quantify(&paths);
            append(&chain, &paths);
        }
        for (&alternatives, chain) |*row, ends| row.* |= ends;
        if (!self.eat("|")) break;
    }
    return alternatives;
}

fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn assertion(self: *Parser, kind: u8) Paths {
    var paths = none;
    for (0..self.name.len + 1) |i| {
        const before = i > 0 and word(self.name[i - 1]);
        const after = i < self.name.len and word(self.name[i]);
        const keep = switch (kind) {
            '^' => i == 0,
            '$' => i == self.name.len,
            'b' => before != after,
            'B' => before == after,
            else => unreachable,
        };
        if (keep) paths[i] = bit(i);
    }
    return paths;
}

fn atom(self: *Parser, depth: usize) Error!Paths {
    if (self.eat("^") or self.eat("\\A")) return self.assertion('^');
    if (self.eat("$") or self.eat("\\z")) return self.assertion('$');
    if (self.eat("\\b")) return self.assertion('b');
    if (self.eat("\\B")) return self.assertion('B');
    if (self.eat("(")) {
        const saved = self.fold;
        if (self.eat("?")) {
            if (self.eat("i")) {
                self.fold = true;
            } else if (self.eat("-i")) {
                self.fold = false;
            }
            if (self.eat(")")) return self.empty();
            if (!self.eat(":")) return invalid;
        }
        const paths = try self.expression(depth + 1);
        if (!self.eat(")")) return invalid;
        self.fold = saved;
        return paths;
    }
    if (std.mem.indexOfScalar(u8, "*+?", self.rest[0]) != null) return invalid;
    const chars = if (self.eat(".")) ~@as(u128, 0) else if (self.eat("[")) try self.class() else try self.unit();
    var paths = none;
    for (self.name, 0..) |c, i| {
        if (c < 128 and chars & symbol(c) != 0) paths[i] = bit(i + 1);
    }
    return paths;
}

fn symbol(c: u8) u128 {
    return @as(u128, 1) << @intCast(c);
}

fn literal(self: *Parser, c: u8) u128 {
    return if (self.fold) symbol(std.ascii.toLower(c)) | symbol(std.ascii.toUpper(c)) else symbol(c);
}

fn predefined(label: Str) Error!u128 {
    var chars: u128 = 0;
    for ("abcdefghijklmnopqrstuvwxyz0123456789_-") |c| {
        const keep = if (std.mem.eql(u8, label, "digit")) std.ascii.isDigit(c) else if (std.mem.eql(u8, label, "word")) word(c) else if (std.mem.eql(u8, label, "alnum")) std.ascii.isAlphanumeric(c) else if (std.mem.eql(u8, label, "alpha") or std.mem.eql(u8, label, "lower")) std.ascii.isLower(c) else if (std.mem.eql(u8, label, "xdigit")) std.ascii.isHex(c) else if (std.mem.eql(u8, label, "space")) false else return invalid;
        if (keep) chars |= symbol(c);
    }
    return chars;
}

fn unit(self: *Parser) Error!u128 {
    if (!self.eat("\\")) {
        const c = try self.pop();
        if (c >= 128) return invalid;
        return self.literal(c);
    }
    const c = try self.pop();
    return switch (c) {
        'w' => predefined("word"),
        'W' => ~try predefined("word"),
        'd' => predefined("digit"),
        'D' => ~try predefined("digit"),
        's' => 0,
        'S' => ~@as(u128, 0),
        else => if (c >= 128 or std.ascii.isAlphanumeric(c)) invalid else self.literal(c),
    };
}

fn class(self: *Parser) Error!u128 {
    const negate = self.eat("^");
    var chars: u128 = 0;
    // A leading ']' is literal, so [^] lacks its closing delimiter.
    if (self.eat("]")) chars |= symbol(']');
    while (!self.eat("]")) {
        if (self.eat("[:")) {
            const end = std.mem.indexOf(u8, self.rest, ":]") orelse return invalid;
            chars |= try predefined(self.rest[0..end]);
            self.rest = self.rest[end + 2 ..];
        } else if (self.rest.len >= 3 and self.rest[0] != '\\' and self.rest[1] == '-' and self.rest[2] != ']') {
            const a = self.rest[0];
            const b = self.rest[2];
            if (a > b or b >= 128) return invalid;
            for (a..b + 1) |c| chars |= self.literal(@intCast(c));
            self.rest = self.rest[3..];
        } else chars |= try self.unit();
    }
    return if (negate) ~chars else chars;
}

test "project filters match Go regexp alternatives and bounded repetitions" {
    for ([_]Str{ "^prod-(api|db)-[0-9]{2,3}$", "(?i)^PROD", "\\bapi\\b", "a[^x]+-\\d+$", "[[:digit:]]{3}", "(?:prod-)?api", "^(.*)*$" }) |raw| {
        try std.testing.expect(matches(raw, "prod-api-123"));
    }
    for ([_]Str{ "^api", "api$", "[^]", "a[9-0]", "(", "a{2,1}", "\\d{4}", "(a+)+$", "[abc", "api\\D+$" }) |raw|
        try std.testing.expect(!matches(raw, "prod-api-123"));
}
