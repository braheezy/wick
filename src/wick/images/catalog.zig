// Docker Engine API v1.52 ImageList, ImageInspect, and ImageTag.
// The config digest is the Docker image ID. Prepared roots use manifest digests.
// Only reference files are mutable. No metadata request opens a layer.
const std = @import("std");
const image = @import("image.zig");
const Server = @import("../server.zig");
const pull = @import("../pull.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Store = image.Store;
const max_refs = 512;
pub const Entry = struct { label: Str, digest: image.Digest };

pub fn metadata(store: Store, arena: Allocator, digest: image.Digest) !Str {
    const file = try store.dir.openFile(store.io, &digest, .{ .follow_symlinks = false });
    defer file.close(store.io);
    const size = try file.length(store.io);
    if (size == 0 or size > image.metadata_max) return error.InvalidSize;
    const bytes = try arena.alloc(u8, size);
    if (try file.readPositionalAll(store.io, bytes, 0) != size or
        !std.mem.eql(u8, &image.hash(bytes), &digest)) return error.CorruptCache;
    return bytes;
}

pub fn manifest(store: Store, arena: Allocator, digest: image.Digest) !image.Manifest {
    return parseManifest(arena, try metadata(store, arena, digest));
}

pub fn parseManifest(arena: Allocator, bytes: Str) !image.Manifest {
    const m = try std.json.parseFromSliceLeaky(image.Manifest, arena, bytes, .{
        .ignore_unknown_fields = true,
    });
    if (m.schemaVersion != 2) return error.InvalidManifest;
    _ = try image.key(m.config.digest);
    if (m.layers.len > image.layers_max or m.config.size > image.metadata_max)
        return error.InvalidManifest;
    for (m.layers) |layer| {
        _ = try image.key(layer.digest);
        if (layer.size == 0 or layer.size > image.layer_max)
            return error.InvalidSize;
    }
    return m;
}

pub fn entries(store: Store, arena: Allocator) ![]Entry {
    const dir = try store.dir.openDir(store.io, ".", .{ .iterate = true });
    defer dir.close(store.io);
    var it = dir.iterate();
    const result = try arena.alloc(Entry, max_refs);
    var count: usize = 0;
    for (0..32768) |_| {
        const item = try it.next(store.io) orelse {
            std.mem.sort(Entry, result[0..count], {}, less);
            return result[0..count];
        };
        if (!std.mem.startsWith(u8, item.name, "ref-")) continue;
        if (item.kind != .file) return error.InvalidReference;
        if (count == result.len) return error.TooManyImages;
        const label = try arena.dupe(u8, std.mem.sliceTo(item.name[4..], '~'));
        const at = std.mem.lastIndexOfScalar(u8, label, '@') orelse return error.InvalidReference;
        if (std.mem.findScalar(u8, label[0..at], '@')) |slash| label[slash] = '/';
        for (label) |*c| switch (c.*) {
            '+' => c.* = '/',
            '=' => c.* = ':',
            else => {},
        };
        if (!std.mem.startsWith(u8, label[at + 1 ..], "sha256:")) label[at] = ':';
        const ref = try image.Ref.parseName(label);
        var path: [224]u8 = undefined;
        if (!std.mem.eql(u8, try store.refPath(ref, &path), item.name)) return error.InvalidReference;
        result[count] = .{ .label = label, .digest = try store.readRef(item.name) };
        count += 1;
    }
    return error.TooManyImages;
}

// Only new aliases pay admission cost. Keep a full catalog removable.
pub fn checkCapacity(store: Store, additional: usize) !void {
    if (additional == 0) return;
    if (additional > max_refs) return error.TooManyImages;
    const dir = try store.dir.openDir(store.io, ".", .{ .iterate = true });
    defer dir.close(store.io);
    var it = dir.iterate();
    var count: usize = 0;
    for (0..32768) |_| {
        const entry = try it.next(store.io) orelse return;
        if (!std.mem.startsWith(u8, entry.name, "ref-")) continue;
        count += 1;
        if (count > max_refs - additional) return error.TooManyImages;
    }
    return error.TooManyImages;
}

pub fn byManifest(store: Store, ref: image.Ref) !image.Digest {
    const digest = try image.key(ref.tag);
    const buf = try store.allocator.alloc(u8, 512 * 1024);
    defer store.allocator.free(buf);
    var fixed = std.heap.FixedBufferAllocator.init(buf);
    for (try entries(store, fixed.allocator())) |entry| {
        if (!std.mem.eql(u8, &digest, &entry.digest)) continue;
        const other = try image.Ref.parseName(entry.label);
        if (std.mem.eql(u8, other.name, ref.name)) return digest;
    }
    return error.FileNotFound;
}

fn less(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.label, b.label);
}

pub fn byId(store: Store, id: Str) !image.Digest {
    const prefix = if (std.mem.startsWith(u8, id, "sha256:")) id[7..] else id;
    if (prefix.len < 12 or prefix.len > 64) return error.FileNotFound;
    for (prefix) |c| if (!std.ascii.isHex(c)) return error.FileNotFound;
    const buf = try store.allocator.alloc(u8, 8 * 1024 * 1024);
    defer store.allocator.free(buf);
    var fixed = std.heap.FixedBufferAllocator.init(buf);
    const arena = fixed.allocator();
    var found: ?image.Digest = null;
    var config_id: image.Digest = undefined;
    const records = try entries(store, arena);
    const start = fixed.end_index;
    for (records) |entry| {
        fixed.end_index = start;
        const m = try manifest(store, arena, entry.digest);
        if (!std.mem.startsWith(u8, m.config.digest[7..], prefix)) continue;
        const candidate = try image.key(m.config.digest);
        if (found != null) {
            if (!std.mem.eql(u8, &candidate, &config_id)) return error.AmbiguousId;
            continue;
        }
        config_id = candidate;
        found = entry.digest;
    }
    return found orelse error.FileNotFound;
}

// Only the lifecycle owner touches this cache. Transfers disable it until
// join. Directory timestamps also catch atomic replacements from offline tools.
pub const Cache = struct {
    const Item = struct { bytes: []u8, path_len: usize };
    items: [8]?Item = @splat(null),
    next: usize = 0,
    changed: ?i96 = null,
    suspended: bool = false,

    pub fn clear(self: *Cache) void {
        for (&self.items) |*slot| {
            if (slot.*) |item| std.heap.page_allocator.free(item.bytes);
            slot.* = null;
        }
        self.changed = null;
    }

    pub fn get(self: *Cache, store: Store, path: Str) !?Str {
        if (self.suspended) return null;
        const changed = (try store.dir.stat(store.io)).ctime.nanoseconds;
        if (self.changed != changed) {
            self.clear();
            self.changed = changed;
        }
        for (self.items) |slot| {
            const item = slot orelse continue;
            if (std.mem.eql(u8, item.bytes[0..item.path_len], path))
                return item.bytes[item.path_len..];
        }
        return null;
    }

    pub fn add(self: *Cache, path: Str, body: Str) void {
        // Disk usage may contain all 512 IDs and aliases in one response.
        const limit: usize = if (path.len > 0 and path[0] == 0) 256 * 1024 else 64 * 1024;
        if (self.suspended or path.len + body.len > limit) return;
        const allocator = std.heap.page_allocator;
        const bytes = allocator.alloc(u8, path.len + body.len) catch return;
        @memcpy(bytes[0..path.len], path);
        @memcpy(bytes[path.len..], body);
        if (self.items[self.next]) |old| allocator.free(old.bytes);
        self.items[self.next] = .{ .bytes = bytes, .path_len = path.len };
        self.next = (self.next + 1) % self.items.len;
    }
};

const Response = struct {
    fd: i32,
    path: Str,
    cache: ?*Cache = null,

    fn json(self: Response, value: anytype) !void {
        const bytes = try std.heap.page_allocator.alloc(u8, 1024 * 1024);
        defer std.heap.page_allocator.free(bytes);
        var writer = std.Io.Writer.fixed(bytes);
        try std.json.Stringify.value(value, .{}, &writer);
        if (self.cache) |cache| cache.add(self.path, writer.buffered());
        try Server.respond(self.fd, "200 OK", writer.buffered());
    }
};

const Filter = struct {
    reference: ?Str = null,
    label: ?Str = null,

    fn matches(self: Filter, labels: std.json.Value) bool {
        const raw = self.label orelse return true;
        if (labels != .object) return false;
        const key = std.mem.sliceTo(raw, '=');
        const value = labels.object.get(key) orelse return false;
        if (key.len == raw.len) return true;
        return value == .string and std.mem.eql(u8, value.string, raw[key.len + 1 ..]);
    }
};

fn filter(query: Str, arena: Allocator) !Filter {
    var result: Filter = .{};
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |param| {
        if (param.len == 0 or std.mem.eql(u8, param, "manifests=1") or
            std.mem.eql(u8, param, "all=1")) continue;
        if (!std.mem.startsWith(u8, param, "filters=")) return error.UnsupportedFilter;
        var buf: [1024]u8 = undefined;
        const decoded = try pull.decode(param[8..], &buf);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, decoded, .{
            .allocate = .alloc_always,
        });
        if (v != .object or v.object.count() != 1) return error.UnsupportedFilter;
        if (result.label != null or result.reference != null) return error.UnsupportedFilter;
        const refs = v.object.values()[0];
        if (refs != .object or refs.object.count() != 1) return error.UnsupportedFilter;
        const value = refs.object.keys()[0];
        if (v.object.contains("reference")) result.reference = value else if (v.object.contains("label")) {
            if (refs.object.values()[0] != .bool or !refs.object.values()[0].bool or std.mem.sliceTo(value, '=').len == 0) return error.UnsupportedFilter;
            result.label = value;
        } else return error.UnsupportedFilter;
    }
    return result;
}

// OCI config.md created, RFC 3339 UTC as emitted by BuildKit.
pub fn created(raw: ?Str) i64 {
    const date = raw orelse return 0;
    return @import("../engine/timestamp.zig").utcSeconds(date) orelse 0;
}

// ImageList and ImageInspect expose one manifest digest per repository,
// even when several tags and an explicit pin resolve to the same manifest.
fn appendRepoDigest(
    arena: Allocator,
    digests: *std.ArrayList(Str),
    name: Str,
    digest: image.Digest,
) !void {
    const repo = try std.fmt.allocPrint(arena, "{s}@sha256:{s}", .{ name, &digest });
    for (digests.items) |prior| {
        if (std.mem.eql(u8, prior, repo)) break;
    } else try digests.append(arena, repo);
}

fn list(store: Store, arena: Allocator, response: Response, query: Str) !void {
    const wanted = try filter(query, arena);
    const Summary = struct {
        Id: Str,
        RepoTags: []const Str,
        RepoDigests: []const Str,
        Size: u64,
        Created: i64 = 0,
        Labels: std.json.Value,
        Containers: i64 = -1,
        SharedSize: i64 = -1,
    };
    const refs = try entries(store, arena);
    const rows = try arena.alloc(Summary, refs.len);
    var count: usize = 0;
    var seen: [max_refs]bool = @splat(false);
    for (refs, 0..) |entry, i| {
        if (seen[i]) continue;
        const m = try manifest(store, arena, entry.digest);
        var size: u64 = m.config.size;
        for (m.layers) |layer| size = try std.math.add(u64, size, layer.size);
        var tags: std.ArrayList(Str) = .empty;
        var digests: std.ArrayList(Str) = .empty;
        for (refs[i..], i..) |other, j| {
            if (!std.mem.eql(u8, &entry.digest, &other.digest)) continue;
            seen[j] = true;
            const ref = try image.Ref.parseName(other.label);
            if (wanted.reference) |name| {
                if (!std.mem.eql(u8, name, other.label) and
                    !std.mem.eql(u8, name, ref.name)) continue;
            }
            if (!ref.pinned()) try tags.append(arena, other.label);
            try appendRepoDigest(arena, &digests, ref.name, entry.digest);
        }
        if (tags.items.len + digests.items.len == 0) continue;
        const bytes = try metadata(store, arena, try image.key(m.config.digest));
        const Info = struct { created: ?Str = null, config: ?struct { Labels: std.json.Value = .null } = null };
        const info = try std.json.parseFromSliceLeaky(Info, arena, bytes, .{
            .ignore_unknown_fields = true,
        });
        const labels = if (info.config) |config| config.Labels else std.json.Value.null;
        if (!wanted.matches(labels)) continue;
        rows[count] = .{
            .Labels = labels,
            .Id = m.config.digest,
            .RepoTags = tags.items,
            .RepoDigests = digests.items,
            .Size = size,
            .Created = created(info.created),
        };
        count += 1;
    }
    try response.json(rows[0..count]);
}

fn inspect(store: Store, arena: Allocator, response: Response, digest: image.Digest) !void {
    const m = try manifest(store, arena, digest);
    const bytes = try metadata(store, arena, try image.key(m.config.digest));
    const cfg = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    if (cfg != .object) return error.InvalidConfig;
    const root = cfg.object.get("rootfs") orelse return error.InvalidConfig;
    if (root != .object) return error.InvalidConfig;
    var tags: std.ArrayList(Str) = .empty;
    var digests: std.ArrayList(Str) = .empty;
    for (try entries(store, arena)) |entry| {
        if (!std.mem.eql(u8, &entry.digest, &digest)) continue;
        const ref = try image.Ref.parseName(entry.label);
        if (!ref.pinned()) try tags.append(arena, entry.label);
        try appendRepoDigest(arena, &digests, ref.name, digest);
    }
    var size: u64 = m.config.size;
    for (m.layers) |layer| size = try std.math.add(u64, size, layer.size);
    try response.json(.{
        .Id = m.config.digest,
        .RepoTags = tags.items,
        .RepoDigests = digests.items,
        .Size = size,
        .Os = "linux",
        .Architecture = "arm64",
        .Config = cfg.object.get("config"),
        .Created = cfg.object.get("created"),
        .RootFS = .{ .Type = "layers", .Layers = root.object.get("diff_ids") },
    });
}

// Engine API v1.52 ImageHistoryResponseItem and OCI Image Spec v1.1.1
// config.md History. Only the final image configuration has an identified
// image ID; earlier history entries may lack independently stored configs.
const HistoryEntry = struct {
    created: ?Str = null,
    created_by: Str = "",
    comment: Str = "",
    empty_layer: bool = false,
};

const HistoryRow = struct {
    Id: Str = "<missing>",
    Created: i64,
    CreatedBy: Str,
    Comment: Str,
    Tags: []const Str = &.{},
    Size: u64,
};

fn historyRows(
    arena: Allocator,
    m: image.Manifest,
    bytes: Str,
    tags: []const Str,
) ![]HistoryRow {
    const Info = struct { history: ?[]const HistoryEntry = null };
    const info = try std.json.parseFromSliceLeaky(Info, arena, bytes, .{
        .ignore_unknown_fields = true,
    });
    const entries_list = info.history orelse return &.{};
    if (entries_list.len > 1024) return error.InvalidConfig;
    const rows = try arena.alloc(HistoryRow, entries_list.len);
    var layer: usize = 0;
    for (entries_list, 0..) |entry, index| {
        // As with ImageList, the size is the stored layer blob size. Metadata
        // inspection never opens or decompresses the layer.
        var size: u64 = 0;
        if (!entry.empty_layer) {
            if (layer == m.layers.len) return error.InvalidConfig;
            size = m.layers[layer].size;
            layer += 1;
        }
        rows[entries_list.len - index - 1] = .{
            .Created = created(entry.created),
            .CreatedBy = entry.created_by,
            .Comment = entry.comment,
            .Size = size,
        };
    }
    if (layer != m.layers.len) return error.InvalidConfig;
    if (rows.len != 0) {
        rows[0].Id = m.config.digest;
        rows[0].Tags = tags;
    }
    return rows;
}

fn history(store: Store, arena: Allocator, response: Response, digest: image.Digest) !void {
    const m = try manifest(store, arena, digest);
    const bytes = try metadata(store, arena, try image.key(m.config.digest));
    var tags: std.ArrayList(Str) = .empty;
    for (try entries(store, arena)) |entry| {
        if (!std.mem.eql(u8, &entry.digest, &digest)) continue;
        const ref = try image.Ref.parseName(entry.label);
        if (!ref.pinned()) try tags.append(arena, entry.label);
    }
    try response.json(try historyRows(arena, m, bytes, tags.items));
}

pub fn handle(server: *Server, store: Store, fd: i32, req: Server.Request) !void {
    const rest = req.path["/images/".len..];
    const path = std.mem.sliceTo(rest, '?');
    const query = rest[@min(rest.len, path.len + 1)..];
    const get = std.mem.eql(u8, req.method, "GET");
    const response = Response{
        .fd = fd,
        .path = req.path,
        .cache = if (get) &server.catalog else null,
    };
    if (get) {
        if (try server.catalog.get(store, req.path)) |body|
            return Server.respond(fd, "200 OK", body);
    } else server.catalog.clear();
    const buf = try store.allocator.alloc(u8, 16 * 1024 * 1024);
    defer store.allocator.free(buf);
    var fixed = std.heap.FixedBufferAllocator.init(buf);
    const arena = fixed.allocator();
    if (get and std.mem.eql(u8, path, "json")) return list(store, arena, response, query);
    if (get and std.mem.endsWith(u8, path, "/history")) {
        if (query.len != 0) return error.UnsupportedFilter;
        const name = path[0 .. path.len - "/history".len];
        return history(store, arena, response, try store.resolve(name));
    }
    const read = get and std.mem.endsWith(u8, path, "/json");
    const tag = std.mem.eql(u8, req.method, "POST") and std.mem.endsWith(u8, path, "/tag");
    if (!read and !tag) return error.UnknownImageOperation;
    const name = path[0 .. path.len - @as(usize, if (read) 5 else 4)];
    const digest = try store.resolve(name);
    if (read) return inspect(store, arena, response, digest);
    if (server.pool) |pool| if (pool.preparing() != null)
        return Server.respond(fd, "409 Conflict", "{\"message\":\"image preparation busy\"}");
    if (!std.mem.startsWith(u8, query, "repo=")) return error.InvalidReference;
    var decoded: [512]u8 = undefined;
    const dest = try pull.queryRef(query[5..], &decoded);
    if (dest.pinned()) return error.InvalidReference;
    try store.bind(dest, digest);
    return Server.respond(fd, "201 Created", "");
}

test "Docker creation time retains UTC seconds through leap days" {
    try std.testing.expectEqual(0, created("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(1709164801, created("2024-02-29T00:00:01.123Z"));
}

test "OCI history returns latest ID, missing ancestors and empty-layer ordering" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const descriptor = image.Descriptor{
        .digest = "sha256:" ++ @as([64]u8, @splat('a')),
        .mediaType = "",
        .size = 12,
    };
    const m = image.Manifest{
        .schemaVersion = 2,
        .config = descriptor,
        .layers = &.{descriptor},
    };
    const bytes =
        \\{"history":[{"created_by":"COPY /base /base"},{"created_by":"CMD", "empty_layer":true}]}
    ;
    const rows = try historyRows(arena, m, bytes, &.{"test:latest"});
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings(m.config.digest, rows[0].Id);
    try std.testing.expectEqualStrings("CMD", rows[0].CreatedBy);
    try std.testing.expectEqual(@as(u64, 0), rows[0].Size);
    try std.testing.expectEqualStrings("<missing>", rows[1].Id);
    try std.testing.expectEqual(@as(u64, 12), rows[1].Size);
    try std.testing.expectError(error.InvalidConfig, historyRows(
        arena,
        m,
        "{\"history\":[{\"empty_layer\":true}]}",
        &.{},
    ));
}

test "ImageList matches exact Compose Bridge labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wanted = try filter("filters=%7B%22label%22%3A%7B%22com.docker.compose.bridge%3Dtransformation%22%3Atrue%7D%7D", a);
    const labels = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"com.docker.compose.bridge\":\"transformation\"}", .{});
    try std.testing.expect(wanted.matches(labels));
    try std.testing.expect(!wanted.matches(.null));
    try std.testing.expect(!(Filter{ .label = "com.docker.compose.bridge=transform" }).matches(labels));
    try std.testing.expectError(error.UnsupportedFilter, filter("filters={\"label\":{\"=bad\":true}}", a));
}
