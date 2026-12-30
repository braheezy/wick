// Docker Engine API v1.52 DistributionInspect. Resolve the registry root digest.
const std = @import("std");
const server = @import("../server.zig");
const pull = @import("../pull.zig");
const image = @import("image.zig");
const auth = @import("auth.zig");
const Str = []const u8;

pub fn handle(store: image.Store, fd: i32, request: server.Request, path: Str) !void {
    const suffix = "/json";
    const prefix = "/distribution/";
    if (!std.mem.endsWith(u8, path, suffix) or path.len <= prefix.len + suffix.len)
        return error.InvalidReference;
    var decoded: [256]u8 = undefined;
    const name = try pull.decode(path[prefix.len .. path.len - suffix.len], &decoded);
    const ref = try image.Ref.parseName(name);
    var secret: [auth.basic_max]u8 = undefined;
    defer @import("../container/runtime_secrets.zig").wipe(&secret);
    var registry = pull.Registry{ .basic = try auth.basic(ref, request.registry_auth, &secret) };
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const buffer = try a.alloc(u8, image.metadata_max);
    const count = registry.inspect(store, ref, buffer) catch |err| {
        const status: Str = switch (err) {
            error.ImageNotFound => "404 Not Found",
            error.Unauthorized => "401 Unauthorized",
            error.PullTimeout => "504 Gateway Timeout",
            else => "502 Bad Gateway",
        };
        return server.respond(fd, status, "{\"message\":\"Registry digest lookup failed\"}");
    };
    const body = try describe(a, ref, buffer[0..count]);
    try server.respond(fd, "200 OK", body);
}

fn describe(a: std.mem.Allocator, ref: image.Ref, data: Str) !Str {
    const manifest = try std.json.parseFromSliceLeaky(struct {
        schemaVersion: u32,
        mediaType: Str,
    }, a, data, .{ .ignore_unknown_fields = true });
    if (manifest.schemaVersion != 2) return error.InvalidManifest;
    const digest = try std.fmt.allocPrint(a, "sha256:{s}", .{&image.hash(data)});
    if (ref.pinned() and !std.mem.eql(u8, digest, ref.tag)) return error.DigestMismatch;
    return std.json.Stringify.valueAlloc(a, .{
        .Descriptor = .{ .digest = digest, .mediaType = manifest.mediaType, .size = data.len },
        .Platforms = [_]std.json.Value{},
    }, .{});
}

test "distribution descriptor hashes the index itself and verifies digest pins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data =
        \\{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}
    ;
    const result = try describe(a, try image.Ref.parseName("alpine:3"), data);
    const parsed = try std.json.parseFromSliceLeaky(struct {
        Descriptor: image.Descriptor,
        Platforms: []const std.json.Value,
    }, a, result, .{});
    try std.testing.expectEqualStrings(&image.hash(data), parsed.Descriptor.digest[7..]);
    try std.testing.expectEqual(data.len, parsed.Descriptor.size);
    try std.testing.expectEqual(0, parsed.Platforms.len);
    const pinned = try image.Ref.parseName("alpine:3@sha256:" ++
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    try std.testing.expectError(error.DigestMismatch, describe(a, pinned, data));
}
