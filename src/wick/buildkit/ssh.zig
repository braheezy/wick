// Buildx v0.39.1 util/buildflags/ssh.go and BuildKit v0.26.2
// session/sshforward/sshprovider/agentprovider.go. Only restricted socket
// providers are supported. Resolve duplicates before validating their paths.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Str = u.Str;
const V = u.V;
const A = u.A;

pub const Grant = struct {
    id: Str = "default",
    path: Str = "",

    pub fn parse(value: V) !?Grant {
        if (value == .string) {
            const raw = value.string;
            if (raw.len == 0) return null;
            const key = u.key(raw);
            const path = if (key.len == raw.len) "" else raw[key.len + 1 ..];
            if (std.mem.findScalar(u8, path, ',') != null) return error.UnsupportedSshKeys;
            return .{ .id = if (key.len == 0) "default" else key, .path = path };
        }
        const fields = try u.map(value);
        var grant = Grant{};
        for (fields.keys(), fields.values()) |key, item| {
            if (u.eq(u8, key, "id")) {
                const id = try u.str(item);
                if (id.len != 0) grant.id = id;
            } else if (u.eq(u8, key, "paths")) {
                const paths = try u.items(item);
                if (paths.len > 1) return error.UnsupportedSshKeys;
                if (paths.len == 1) grant.path = try u.str(paths[0]);
            } else if (u.eq(u8, key, "raw")) {
                if (item != .bool or item.bool) return error.UnsupportedRawSsh;
            } else return error.InvalidAgent;
        }
        return grant;
    }
};

pub fn grants(arena: A, configured: []const V, cli: []const Str) ![]Grant {
    var result: std.StringArrayHashMapUnmanaged(Grant) = .empty;
    for (configured) |value| {
        if (try Grant.parse(value)) |grant| try result.put(arena, grant.id, grant);
    }
    for (cli) |raw| {
        if (try Grant.parse(.{ .string = raw })) |grant| try result.put(arena, grant.id, grant);
    }
    return result.values();
}

test "SSH grants use the final source per ID and accept structured Bake descriptors" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const config = try u.parse(arena,
        \\["default=/old",{"id":"deploy","paths":["/agent"]}]
    );
    const result = try grants(arena, config.array.items, &.{ "=/new", "other=", "" });
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqualStrings("/new", result[0].path);
    try std.testing.expectEqualStrings("deploy", result[1].id);
    try std.testing.expectEqualStrings("/agent", result[1].path);
    try std.testing.expectEqualStrings("", result[2].path);
    try std.testing.expectError(error.UnsupportedSshKeys, Grant.parse(.{ .string = "key=a,b" }));
}
