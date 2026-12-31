// compose-go v2.17.0 types/project.go getServicesByNames uses Go
// path/filepath.Match. Service names are ASCII and contain no separators.
const std = @import("std");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Budget = @This();

// Bound retries across the whole argument list, including repeated stars.
remaining: usize = 8 * 1024 * 1024,

pub fn add(self: *Budget, arena: std.mem.Allocator, selected: *Map, available: Map, pattern: Str) !void {
    if (available.contains(pattern)) return selected.put(arena, pattern, .null);
    if (std.mem.findAny(u8, pattern, "*?[\\") == null) return error.UnknownService;
    var found = false;
    for (available.keys()) |name| {
        if (!try self.matches(pattern, name)) continue;
        try selected.put(arena, name, .null);
        found = true;
    }
    if (!found) return error.UnknownService;
}

fn consume(self: *Budget) !void {
    if (self.remaining == 0) return error.ServicePatternTooComplex;
    self.remaining -= 1;
}

fn matches(self: *Budget, pattern: Str, name: Str) !bool {
    var rest = pattern;
    var pos: usize = 0;
    var retry: ?Str = null;
    var start: usize = 0;
    while (pos < name.len) {
        try self.consume();
        if (std.mem.cutPrefix(u8, rest, "*")) |tail| {
            rest = tail;
            retry = tail;
            start = pos;
            continue;
        }
        if (try self.atom(&rest, name[pos])) {
            pos += 1;
            continue;
        }
        rest = retry orelse return false;
        start += 1;
        pos = start;
    }
    return std.mem.trimStart(u8, rest, "*").len == 0;
}

fn atom(self: *Budget, rest: *Str, ch: u8) !bool {
    if (rest.len == 0) return false;
    const head = rest.*[0];
    rest.* = rest.*[1..];
    switch (head) {
        '?' => return true,
        '\\' => return try literal(rest) == ch,
        '[' => {},
        else => return head == ch,
    }
    const negate = std.mem.startsWith(u8, rest.*, "^");
    if (negate) rest.* = rest.*[1..];
    var hit = false;
    while (true) {
        try self.consume();
        const low = try endpoint(rest);
        var high = low;
        if (std.mem.cutPrefix(u8, rest.*, "-")) |tail| {
            rest.* = tail;
            high = try endpoint(rest);
        }
        hit = hit or (low <= ch and ch <= high);
        if (std.mem.cutPrefix(u8, rest.*, "]")) |tail| {
            rest.* = tail;
            return hit != negate;
        }
    }
}

fn endpoint(rest: *Str) !u8 {
    if (rest.len == 0 or rest.*[0] == '-' or rest.*[0] == ']') return error.UnknownService;
    if (rest.*[0] == '\\') rest.* = rest.*[1..];
    return literal(rest);
}

fn literal(rest: *Str) !u8 {
    if (rest.len == 0) return error.UnknownService;
    const value = rest.*[0];
    rest.* = rest.*[1..];
    return value;
}

test "service patterns retry stars and bound adversarial input" {
    var budget = Budget{};
    try std.testing.expect(try budget.matches("a*b?*[0-9]", "aabcbc4"));
    try std.testing.expect(!try budget.matches("a*b?*[^0-9]", "aabcbc4"));
    try std.testing.expectError(error.UnknownService, budget.matches("[a-]", "a"));
    budget.remaining = 4;
    try std.testing.expectError(error.ServicePatternTooComplex, budget.matches("*aaaab", "aaaaaaaa"));
}
