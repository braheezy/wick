// BuildKit v0.26.2 session/filesync/filesync.go encodeOpts and fsutil
// 586307ad452f filter.go. The daemon sends the Dockerfile's ignore rules.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Str = u.Str;
const Filter = @This();
const Pattern = struct { value: Str, negated: bool };
include: std.ArrayList(Pattern) = .empty,
exclude: std.ArrayList(Pattern) = .empty,
reincluded: bool = false,

pub fn init(a: u.A, h: @import("hpack.zig").Headers) !Filter {
    var result = Filter{};
    for (h.fields.items) |entry| {
        const exclude = u.eq(u8, entry.name, "exclude-patterns");
        if (!exclude and !u.is(entry.name, "include-patterns", "followpaths")) continue;
        var value = entry.value;
        if (h.get(try u.fmt(a, "{s}-encoded", .{entry.name})) != null) {
            const bytes = try a.dupe(u8, value);
            std.mem.replaceScalar(u8, bytes, '+', ' ');
            value = std.Uri.percentDecodeInPlace(bytes);
        }
        try result.add(a, value, exclude);
    }
    return result;
}
pub fn add(self: *Filter, a: u.A, raw: Str, exclude: bool) !void {
    var value = raw;
    const negative = std.mem.startsWith(u8, value, "!");
    if (negative) value = value[1..];
    value = std.mem.trim(u8, value, "/");
    if (u.is(value, ".", "")) {
        if (exclude) return;
        value = "**";
    }
    if (value.len > 1024 or std.mem.findScalar(u8, value, 0) != null) return error.InvalidPattern;
    const list = if (exclude) &self.exclude else &self.include;
    if (list.items.len >= 1024) return error.TooManyPatterns;
    try list.append(a, .{ .value = value, .negated = negative });
    if (exclude and negative) self.reincluded = true;
}

pub fn allowed(f: Filter, path: Str, dir: bool) !bool {
    return f.allowedFrom(path, dir, false);
}

pub fn allowedFrom(f: Filter, path: Str, dir: bool, inherited_exclusion: bool) !bool {
    var included = f.include.items.len == 0;
    for (f.include.items) |rule| {
        if (try matches(rule.value, path)) included = !rule.negated else if (dir and !rule.negated and (std.mem.startsWith(u8, rule.value, path) or std.mem.indexOfAny(u8, rule.value, "*?[") != null)) included = true;
    }
    if (!included) return false;
    var excluded = inherited_exclusion;
    for (f.exclude.items) |rule| if (try matches(rule.value, path)) {
        excluded = !rule.negated;
    };
    return !excluded or (dir and f.reincluded);
}

// macOS SDK fnmatch.h. Match a single component at a time. Two rows of
// reachable path positions implement ** without recursive backtracking.
extern "c" fn fnmatch(pattern: [*:0]const u8, string: [*:0]const u8, flags: c_int) c_int;
fn matches(pattern: Str, path: Str) !bool {
    if (std.mem.indexOfAny(u8, pattern, "*?[\\") == null) return std.mem.startsWith(u8, path, pattern) and (path.len == pattern.len or path[pattern.len] == '/');
    var parts = std.mem.splitScalar(u8, pattern, '/');
    var states: [50]bool = @splat(false);
    states[0] = true;
    while (parts.next()) |part| {
        var next: [50]bool = @splat(false);
        var paths = std.mem.splitScalar(u8, path, '/');
        var i: usize = 0;
        var pat: [1025]u8 = undefined;
        const glob = try std.fmt.bufPrintSentinel(&pat, "{s}", .{part}, 0);
        if (u.eq(u8, part, "**")) next[0] = states[0];
        while (paths.next()) |name| {
            if (i >= 48) return error.PathTooDeep;
            if (u.eq(u8, part, "**")) {
                next[i + 1] = states[i + 1] or next[i];
            } else if (states[i]) {
                var buf: [256]u8 = undefined;
                const z = try std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0);
                next[i + 1] = fnmatch(glob.ptr, z.ptr, 0) == 0;
            }
            i += 1;
        }
        states = next;
    }
    return std.mem.findScalar(bool, &states, true) != null;
}
test "ignore recursive paths and follow literal parents" {
    try std.testing.expect(try matches("**/*.pem", "nested/sub/key.pem"));
    try std.testing.expect(try matches("**/*.pem", "key.pem"));
    try std.testing.expect(try matches("src/**/bin", "src/bin/x"));
    try std.testing.expect(!try matches("src", "src-other/a"));
}
