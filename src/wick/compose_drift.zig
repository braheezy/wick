// Read-only check against compose-spec/compose-spec, schema/compose-spec.json.
// GitHub REST API 2022-11-28, Commits / List commits defaults to the default
// branch. Fetch the schema by commit so HEAD cannot move between requests.
const std = @import("std");
const https = @import("transport/https.zig");
const pinned = @embedFile("compose/compose-spec.json");
const Str = []const u8;
const Value = std.json.Value;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const buffer = try arena.alloc(u8, 1024 * 1024);
    const commits = "https://api.github.com/repos/compose-spec/compose-spec/commits?per_page=1";
    const revision = try head(arena, try https.get(init.io, commits, buffer, 30));
    const url = try arena.print(
        "https://raw.githubusercontent.com/compose-spec/compose-spec/{s}/schema/compose-spec.json",
        .{revision},
    );
    const latest = try https.get(init.io, url, buffer, 30);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(latest, &digest, .{});
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});
    const out = &stdout.interface;
    try out.print("{s} {s}\n", .{ url, std.fmt.bytesToHex(digest, .lower) });
    if (std.mem.eql(u8, pinned, latest)) return;
    try diff(arena, out, .{
        .before = try schema(arena, pinned),
        .after = try schema(arena, latest),
    }, "$");
    return error.ComposeSchemaChanged;
}

fn head(arena: std.mem.Allocator, response: Str) !Str {
    const Commit = struct { sha: Str };
    const list = try std.json.parseFromSliceLeaky([]Commit, arena, response, .{
        .ignore_unknown_fields = true,
    });
    if (list.len != 1 or list[0].sha.len != 40) return error.InvalidRevision;
    for (list[0].sha) |c| if (!std.ascii.isHex(c)) return error.InvalidRevision;
    return list[0].sha;
}

fn schema(arena: std.mem.Allocator, input: Str) !Value {
    // Bound nested comparisons and JSON rendering before descending.
    var scanner = std.json.Scanner.initCompleteInput(arena, input);
    defer scanner.deinit();
    while (try scanner.next() != .end_of_document) {
        if (scanner.stackHeight() > 64) return error.SchemaTooDeep;
    }
    return std.json.parseFromSliceLeaky(Value, arena, input, .{});
}

const Change = struct { before: Value, after: Value };

// Compare by property name so changes in key order do not hide actual edits.
// A formatting-only change still fails the byte comparison above.
fn diff(arena: std.mem.Allocator, out: *std.Io.Writer, change: Change, path: Str) !void {
    const old = change.before;
    const new = change.after;
    if (old == .object and new == .object) {
        for (old.object.keys(), old.object.values()) |key, value| {
            const child = try arena.print("{s}[{f}]", .{ path, std.json.fmt(key, .{}) });
            if (new.object.get(key)) |next| {
                try diff(arena, out, .{ .before = value, .after = next }, child);
            } else {
                try out.print("- {s} = {f}\n", .{ child, std.json.fmt(value, .{}) });
            }
        }
        for (new.object.keys(), new.object.values()) |key, value| {
            if (old.object.contains(key)) continue;
            try out.print("+ {s}[{f}] = {f}\n", .{
                path, std.json.fmt(key, .{}), std.json.fmt(value, .{}),
            });
        }
        return;
    }
    const before = try std.json.Stringify.valueAlloc(arena, old, .{});
    const after = try std.json.Stringify.valueAlloc(arena, new, .{});
    if (!std.mem.eql(u8, before, after)) {
        try out.print("- {s} = {s}\n+ {s} = {s}\n", .{ path, before, path, after });
    }
}

test "report added, removed and changed properties independently of key order" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var out = std.Io.Writer.Allocating.init(arena);
    try diff(arena, &out.writer, .{
        .before = try schema(arena, "{\"a\":1,\"b\":false,\"c\":[]}"),
        .after = try schema(arena, "{\"c\":[],\"a\":2,\"d\":null}"),
    }, "$");
    try std.testing.expectEqualStrings(
        "- $[\"a\"] = 1\n+ $[\"a\"] = 2\n- $[\"b\"] = false\n+ $[\"d\"] = null\n",
        out.written(),
    );
    try std.testing.expectError(error.InvalidRevision, head(arena, "[{\"sha\":\"../\"}]"));
}
