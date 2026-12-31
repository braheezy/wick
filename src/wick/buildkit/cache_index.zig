// BuildKit v0.26.2 client/solve.go parseCacheOptions and
// client/ociindex/ociindex.go StoreIndex.Get, Put and insertDesc.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Str = u.Str;
const V = u.V;
const ref_name = "org.opencontainers.image.ref.name";
const image_name = "io.containerd.image.name";
pub const max_bytes = 1 << 20;

fn annotation(entry: V, key: Str) !Str {
    const annotations = u.get(entry, "annotations") orelse return "";
    if (annotations == .null) return "";
    const fields = try u.map(annotations);
    return u.str(fields.get(key) orelse return "");
}

pub fn digest(index: V, tag: Str) !Str {
    if (tag.len == 0) return error.InvalidCacheTag;
    const entries = try u.list(index, "manifests");
    for ([_]Str{ image_name, ref_name }) |key| {
        for (entries) |entry| {
            if (u.eq(u8, try annotation(entry, key), tag)) return u.field(entry, "digest");
        }
    }
    // Older Wick exports had one descriptor without a tag.
    if (entries.len == 1 and u.eq(u8, tag, "latest") and
        (try annotation(entries[0], ref_name)).len == 0 and
        (try annotation(entries[0], image_name)).len == 0) return u.field(entries[0], "digest");
    return error.MissingCacheManifest;
}

fn update(a: u.A, index: *V, descriptor: V, tag: Str) !void {
    if (tag.len == 0) return error.InvalidCacheTag;
    _ = try u.field(descriptor, "digest");
    var manifests = std.json.Array.init(a);
    const entries = try u.list(index.*, "manifests");
    for (entries) |entry| {
        _ = try u.field(entry, "digest");
        const name = try annotation(entry, image_name);
        const ref = try annotation(entry, ref_name);
        const legacy = entries.len == 1 and ref.len == 0 and name.len == 0;
        const existing = if (legacy) "latest" else ref;
        if (name.len == 0 and u.eq(u8, existing, tag)) continue;
        try manifests.append(if (legacy) try tagged(a, entry, existing) else entry);
    }
    try manifests.append(try tagged(a, descriptor, tag));
    try u.put(a, index, "manifests", .{ .array = manifests });
}

fn tagged(a: u.A, entry: V, tag: Str) !V {
    var result = entry;
    var annotations = u.get(entry, "annotations") orelse V.null;
    if (annotations == .null) annotations = .{ .object = .empty };
    try u.put(a, &annotations, ref_name, .{ .string = tag });
    try u.put(a, &result, "annotations", annotations);
    return result;
}

pub fn save(a: u.A, io: std.Io, root: Str, descriptor: V, tag: Str) !void {
    // Serialize read-modify-write across parallel targets. Readers see
    // complete snapshots through the atomic replacement in u.write.
    const lock = try u.cwd.createFile(io, try u.fmt(a, "{s}/index.json.lock", .{root}), .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = .fromMode(0o600),
    });
    defer lock.close(io);
    const path = try u.fmt(a, "{s}/index.json", .{root});
    const data = u.read(a, io, path, max_bytes) catch |err| switch (err) {
        error.FileNotFound => "{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\"}",
        else => return err,
    };
    var index = try u.parse(a, data);
    try update(a, &index, descriptor, tag);
    const bytes = try u.json(a, index);
    if (bytes.len > max_bytes) return error.CacheIndexTooLarge;
    try u.write(io, try u.fmt(a, "{s}/oci-layout", .{root}), "{\"imageLayoutVersion\":\"1.0.0\"}", true);
    try u.write(io, path, bytes, true);
}

test "cache export preserves sibling tags, migrates untagged latest and replaces only the selected tag" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index = try u.parse(a, "{\"manifests\":[{\"digest\":\"legacy\"}]}");
    try t.expectEqualStrings("legacy", try digest(index, "latest"));
    try t.expectError(error.MissingCacheManifest, digest(index, "dev"));
    for ([_]Str{ "old", "new" }) |id| try update(a, &index, try u.parse(a, try u.json(a, .{ .digest = id })), "dev");
    try t.expectEqual(2, (try u.list(index, "manifests")).len);
    try t.expectEqualStrings("new", try digest(index, "dev"));
    try t.expectEqualStrings("legacy", try digest(index, "latest"));
    try t.expectError(error.MissingCacheManifest, digest(index, "other"));
}
