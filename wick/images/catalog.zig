// Docker Engine API v1.52 ImageList, ImageInspect, ImageTag and ImageDelete.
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
const Entry = struct { label: Str, digest: image.Digest };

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
    const bytes = try metadata(store, arena, digest);
    const m = try std.json.parseFromSliceLeaky(image.Manifest, arena, bytes, .{
        .ignore_unknown_fields = true,
    });
    if (m.schemaVersion != 2) return error.InvalidManifest;
    _ = try image.key(m.config.digest);
    if (m.layers.len > image.layers_max or m.config.size > image.metadata_max)
        return error.InvalidManifest;
    var remaining: usize = image.image_max;
    for (m.layers) |layer| {
        _ = try image.key(layer.digest);
        if (layer.size == 0 or layer.size > @min(remaining, image.layer_max))
            return error.InvalidSize;
        remaining -= layer.size;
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

fn filter(query: Str, arena: Allocator) !?Str {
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
        const refs = v.object.get("reference") orelse return error.UnsupportedFilter;
        if (refs != .object or refs.object.count() != 1) return error.UnsupportedFilter;
        return refs.object.keys()[0];
    }
    return null;
}

// OCI config.md created, RFC 3339 UTC as emitted by BuildKit.
pub fn created(raw: ?Str) i64 {
    const date = raw orelse return 0;
    if (date.len < 20 or date[date.len - 1] != 'Z') return 0;
    if (date.len > 30 or (date.len != 20 and (date.len < 22 or date[19] != '.'))) return 0;
    for (date[0 .. date.len - 1], 0..) |ch, i| {
        const valid = switch (i) {
            4, 7 => ch == '-',
            10 => ch == 'T',
            13, 16 => ch == ':',
            19 => ch == '.',
            else => std.ascii.isDigit(ch),
        };
        if (!valid) return 0;
    }
    const year = std.fmt.parseInt(u16, date[0..4], 10) catch return 0;
    const month = std.fmt.parseInt(u8, date[5..7], 10) catch return 0;
    const day = std.fmt.parseInt(u8, date[8..10], 10) catch return 0;
    const hour = std.fmt.parseInt(u8, date[11..13], 10) catch return 0;
    const minute = std.fmt.parseInt(u8, date[14..16], 10) catch return 0;
    const second = std.fmt.parseInt(u8, date[17..19], 10) catch return 0;
    if (year < 1970 or year > 9999 or month < 1 or month > 12 or day < 1 or day > 31 or
        hour > 23 or minute > 59 or second > 59) return 0;
    if (day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return 0;
    const prior: i64 = year - 1;
    const leaps = @divFloor(prior, 4) - @divFloor(prior, 100) + @divFloor(prior, 400);
    var days: i64 = (prior - 1969) * 365 + leaps - 477;
    for (1..month) |i| days += std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(i)));
    return (((days + day - 1) * 24 + hour) * 60 + minute) * 60 + second;
}

fn list(store: Store, arena: Allocator, response: Response, query: Str) !void {
    const wanted = try filter(query, arena);
    const Summary = struct {
        Id: Str,
        RepoTags: []const Str,
        RepoDigests: []const Str,
        Size: u64,
        Created: i64 = 0,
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
        for (m.layers) |layer| size += layer.size;
        var tags: std.ArrayList(Str) = .empty;
        var digests: std.ArrayList(Str) = .empty;
        for (refs[i..], i..) |other, j| {
            if (!std.mem.eql(u8, &entry.digest, &other.digest)) continue;
            seen[j] = true;
            const ref = try image.Ref.parseName(other.label);
            if (wanted) |name| {
                if (!std.mem.eql(u8, name, other.label) and
                    !std.mem.eql(u8, name, ref.name)) continue;
            }
            if (ref.pinned()) {
                try digests.append(arena, other.label);
            } else try tags.append(arena, other.label);
        }
        if (tags.items.len + digests.items.len == 0) continue;
        const bytes = try metadata(store, arena, try image.key(m.config.digest));
        const Info = struct { created: ?Str = null };
        const info = try std.json.parseFromSliceLeaky(Info, arena, bytes, .{
            .ignore_unknown_fields = true,
        });
        rows[count] = .{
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
        const repo = try std.fmt.allocPrint(arena, "{s}@sha256:{s}", .{ ref.name, &digest });
        for (digests.items) |prior| {
            if (std.mem.eql(u8, prior, repo)) break;
        } else try digests.append(arena, repo);
    }
    var size: u64 = m.config.size;
    for (m.layers) |layer| size += layer.size;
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
    const read = get and std.mem.endsWith(u8, path, "/json");
    const tag = std.mem.eql(u8, req.method, "POST") and std.mem.endsWith(u8, path, "/tag");
    const remove = std.mem.eql(u8, req.method, "DELETE");
    if (!read and !tag and !remove) return error.UnknownImageOperation;
    const name = path[0 .. path.len - @as(usize, if (read) 5 else if (tag) 4 else 0)];
    const digest = try store.resolve(name);
    if (read) return inspect(store, arena, response, digest);
    if (server.pool) |pool| if (pool.preparing() != null)
        return Server.respond(fd, "409 Conflict", "{\"message\":\"image preparation busy\"}");
    if (tag) {
        if (!std.mem.startsWith(u8, query, "repo=")) return error.InvalidReference;
        var decoded: [512]u8 = undefined;
        const dest = try pull.queryRef(query[5..], &decoded);
        if (dest.pinned()) return error.InvalidReference;
        try store.bind(dest, digest);
        return Server.respond(fd, "201 Created", "");
    }
    const refs = try entries(store, arena);
    var aliases: usize = 0;
    var only: Str = "";
    for (refs) |entry| {
        if (!std.mem.eql(u8, &digest, &entry.digest)) continue;
        aliases += 1;
        only = entry.label;
    }
    var label: [224]u8 = undefined;
    const target = if (std.mem.startsWith(u8, name, "sha256:") or
        (std.mem.findScalar(u8, name, ':') == null and name.len >= 12 and
            std.mem.startsWith(u8, (try manifest(store, arena, digest)).config.digest[7..], name)))
    blk: {
        if (aliases != 1)
            return Server.respond(fd, "409 Conflict", "{\"message\":\"multiple tags\"}");
        break :blk only;
    } else try (try image.Ref.parseName(name)).label(&label);
    if (aliases == 1) {
        const slots = if (server.pool) |pool| pool.all() else &[_]*Server{server};
        for (slots) |slot| {
            if (slot.state != .empty and slot.imageBase().matches(digest))
                return Server.respond(fd, "409 Conflict", "{\"message\":\"image in use\"}");
        }
    }
    var file: [224]u8 = undefined;
    try store.dir.deleteFile(store.io, try store.refPath(try image.Ref.parseName(target), &file));
    try response.json(&[_]struct { Untagged: Str }{.{ .Untagged = target }});
}

test "Docker creation time retains UTC seconds through leap days" {
    try std.testing.expectEqual(0, created("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(1709164801, created("2024-02-29T00:00:01.123Z"));
}
