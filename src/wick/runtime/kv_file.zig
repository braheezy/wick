// Docker CLI v29.10.2 opts/parse.go ReadKVEnvStrings, ReadKVStrings and pkg/kvfile/kvfile.go.
// Files contain literal line-delimited KEY[=VALUE] entries. Explicit flags
// are applied after every file, regardless of their position in argv.
const std = @import("std");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Map = std.StringArrayHashMapUnmanaged(Str);
const count_max = 64;
const files_max = 256;
const bytes_max = 2 * 1024 * 1024;
const expansion_max = 4 * 1024 * 1024;
const line_max = 64 * 1024;

pub const Input = struct {
    files: std.ArrayList(Str) = .empty,
    flags: std.ArrayList(Str) = .empty,
};

pub const Metadata = struct {
    environment: std.ArrayList(Str),
    labels: std.json.ObjectMap,
};

pub fn resolve(arena: Allocator, env: std.process.Environ, input: Input) !std.ArrayList(Str) {
    const map = try resolveMap(arena, env, input);
    var result: std.ArrayList(Str) = .empty;
    // Apply removals first so a full image environment can trade one key
    // for another. Duplicate keys have already been resolved last-wins.
    for (map.values()) |pair| {
        if (std.mem.findScalar(u8, pair, '=') == null) try result.append(arena, pair);
    }
    for (map.values()) |pair| {
        if (std.mem.findScalar(u8, pair, '=') != null) try result.append(arena, pair);
    }
    return result;
}

pub fn resolveLabels(arena: Allocator, input: Input) !std.json.ObjectMap {
    const map = try resolveMap(arena, null, input);
    var labels: std.json.ObjectMap = .empty;
    for (map.keys(), map.values()) |key, pair| {
        try labels.put(arena, key, .{ .string = if (key.len == pair.len) "" else pair[key.len + 1 ..] });
    }
    try @import("../container/labels.zig").validateInput(labels);
    return labels;
}

fn resolveMap(arena: Allocator, env: ?std.process.Environ, input: Input) !Map {
    if (input.files.items.len > files_max) return error.TooManyEnvFiles;
    var map: Map = .empty;
    var remaining: usize = bytes_max;
    var expansion_left: usize = expansion_max;
    for (input.files.items) |path| {
        const bytes = try @import("../compose/dotenv.zig").readText(arena, path, remaining);
        remaining -= bytes.len;
        try parse(arena, env, &map, bytes, &expansion_left);
    }
    for (input.flags.items) |flag| try collect(arena, env, &map, flag, false, &expansion_left);
    return map;
}

fn parse(arena: Allocator, env: ?std.process.Environ, map: *Map, bytes: Str, expansion_left: *usize) !void {
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.findScalar(u8, bytes, 0) != null)
        return error.InvalidEnvFile;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var first = true;
    while (lines.next()) |raw| {
        if (raw.len >= line_max) return error.EnvFileLineTooLong;
        const content = if (first) std.mem.cutPrefix(u8, raw, "\xef\xbb\xbf") orelse raw else raw;
        first = false;
        const line = trimLeading(std.mem.cutSuffix(u8, content, "\r") orelse content);
        if (line.len == 0 or line[0] == '#') continue;
        const key = std.mem.sliceTo(line, '=');
        if (std.mem.findAny(u8, key, " \t") != null) return error.InvalidEnvKey;
        try collect(arena, env, map, line, true, expansion_left);
    }
}

fn trimLeading(line: Str) Str {
    // The validated file uses Go unicode.IsSpace's Unicode White_Space set.
    var iterator = std.unicode.Utf8View.initUnchecked(line).iterator();
    while (iterator.i < line.len) {
        const offset = iterator.i;
        const codepoint = iterator.nextCodepoint().?;
        switch (codepoint) {
            0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => continue,
            else => return line[offset..],
        }
    }
    return "";
}

fn collect(
    arena: Allocator,
    env: ?std.process.Environ,
    map: *Map,
    raw: Str,
    from_file: bool,
    expansion_left: *usize,
) !void {
    const key = std.mem.sliceTo(raw, '=');
    if (key.len == 0 or std.mem.findScalar(u8, raw, 0) != null) return error.InvalidEnvKey;
    if (env == null and !from_file) {
        const trimmed = std.mem.trimStart(u8, key, " \t");
        if (trimmed.len == 0 or std.mem.findAny(u8, trimmed, " \t") != null) return error.InvalidLabelKey;
    }
    const inherited = if (key.len == raw.len and env != null) env.?.getPosix(key) else null;
    const pair = if (key.len < raw.len)
        raw
    else if (inherited) |value| blk: {
        // Charge every inherited value, including overridden duplicates.
        if (value.len > expansion_left.*) return error.ExpansionTooLarge;
        expansion_left.* -= value.len;
        break :blk try std.fmt.allocPrint(arena, "{s}={s}", .{ key, value });
    } else if (from_file)
        return
    else
        raw;
    const limit: usize = if (env == null) @import("../container/labels.zig").count_max else count_max;
    if (map.count() == limit and !map.contains(key)) {
        return if (env == null) error.TooManyLabels else error.TooManyVariables;
    }
    try map.put(arena, key, pair);
}

test "Docker env files preserve literal values, skip unresolved names and reject malformed lines" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: Map = .empty;
    var expansion_left: usize = expansion_max;
    try parse(a, std.process.Environ.empty, &map, "\xef\xbb\xbf  # comment\r\n\xc2\xa0A=  'x' # literal  \r\n" ++
        "B=$A\nEMPTY=\nMISSING\nA=last\nMORE=x=y\n", &expansion_left);
    try t.expectEqualStrings("A=last", map.get("A").?);
    try t.expectEqualStrings("B=$A", map.get("B").?);
    try t.expectEqualStrings("EMPTY=", map.get("EMPTY").?);
    try t.expectEqualStrings("MORE=x=y", map.get("MORE").?);
    try t.expect(!map.contains("MISSING"));
    try collect(a, std.process.Environ.empty, &map, "B", false, &expansion_left);
    try t.expectEqualStrings("B", map.get("B").?);
    try parse(a, std.process.Environ.empty, &map, "  A=  'x' # literal  \r\n", &expansion_left);
    try t.expectEqualStrings("A=  'x' # literal  ", map.get("A").?);
    try t.expectError(error.InvalidEnvKey, parse(a, std.process.Environ.empty, &map, "BAD KEY=x", &expansion_left));
    try t.expectError(error.InvalidEnvKey, parse(a, std.process.Environ.empty, &map, "=empty", &expansion_left));
    try t.expectError(error.InvalidEnvFile, parse(a, std.process.Environ.empty, &map, "BAD=\xff", &expansion_left));
    const padding: [line_max - 5]u8 = @splat('x');
    const overlong = "\xef\xbb\xbfA=" ++ padding;
    try t.expectError(error.EnvFileLineTooLong, parse(a, std.process.Environ.empty, &map, overlong, &expansion_left));
}

test "Docker label file ignores bare keys and explicit bare labels have empty values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: Map = .empty;
    var expansion_left: usize = expansion_max;
    try parse(a, null, &map, "HOST\nkey=first\nempty=\n", &expansion_left);
    try parse(a, null, &map, "key=second\n", &expansion_left);
    try t.expect(!map.contains("HOST"));
    try t.expectEqualStrings("key=second", map.get("key").?);
    try collect(a, null, &map, "key", false, &expansion_left);
    try t.expectEqualStrings("key", map.get("key").?);
    try t.expectError(error.InvalidLabelKey, collect(a, null, &map, "bad key=x", false, &expansion_left));
}
