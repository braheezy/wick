// Docker Compose v5.8.1 internal/publish/publish.go pushApplicationIndex,
// internal/oci/resolver.go Copy. OCI image-spec v1.1.1 index and manifest.
// Resolve tags once. Only verified descendants are pushed, by digest.
const std = @import("std");
const image = @import("image.zig");
const pull = @import("../pull.zig");
const auth = @import("auth.zig");
const pages = @import("pages.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const eq = std.mem.eql;
pub const index_type = "application/vnd.oci.image.index.v1+json";
pub const manifest_type = "application/vnd.oci.image.manifest.v1+json";
const project_type = "application/vnd.docker.compose.project";
const version = .{ .@"com.docker.compose.version" = "5.8.1" };
const Source = @This();
ref: image.Ref,
base: Str,
host: Str,
repository: Str,
header: Str = "",
loopback: bool,
digest: image.Digest = @splat(0),
size: usize = 0,
kind: Kind = .manifest,

const Kind = enum {
    index,
    manifest,
    docker_index,
    docker_manifest,
    fn mime(self: Kind) Str {
        return switch (self) {
            .index => index_type,
            .manifest => manifest_type,
            .docker_index => "application/vnd.docker.distribution.manifest.list.v2+json",
            .docker_manifest => "application/vnd.docker.distribution.manifest.v2+json",
        };
    }
    fn parse(value: Str) !Kind {
        inline for (std.meta.tags(Kind)) |kind| if (eq(u8, value, kind.mime())) return kind;
        return error.InvalidManifest;
    }
};

const Desc = struct { digest: Str, size: usize, mediaType: Str };
const Document = struct {
    schemaVersion: u32,
    mediaType: Str,
    manifests: ?[]const Desc = null,
    config: ?Desc = null,
    layers: ?[]const Desc = null,
};
const Budget = struct {
    bytes: usize = 4 * 1024 * 1024 * 1024,
    objects: usize = 2048,
    manifests: std.StringHashMapUnmanaged(void) = .empty,
    blobs: std.StringHashMapUnmanaged(usize) = .empty,

    fn charge(self: *Budget, n: usize) !void {
        if (self.objects == 0 or n > self.bytes) return error.ApplicationTooLarge;
        self.objects -= 1;
        self.bytes -= n;
    }
};

pub fn copy(a: A, sources: []Source, tx: anytype) !void {
    var budget: Budget = .{};
    for (sources, 0..) |*src, i| {
        for (sources[0..i]) |prev| {
            if (eq(u8, prev.base, src.base) and eq(u8, prev.ref.tag, src.ref.tag)) {
                src.* = prev;
                break;
            }
        } else try src.transfer(a, &budget, tx);
    }
}

fn transfer(self: *Source, a: A, budget: *Budget, tx: anytype) !void {
    var secret: [auth.basic_max]u8 = undefined;
    defer @import("../container/runtime_secrets.zig").wipe(&secret);
    var reg = pull.Registry{
        .client = .{ .io = tx.store.io, .allocator = tx.store.allocator, .write_buffer_size = 32768 },
        .basic = if (self.loopback) "" else try auth.basic(self.ref, self.header, &secret),
    };
    defer reg.deinit();
    try self.tree(a, budget, tx, &reg, null, 0);
}

fn read(self: Source, tx: anytype, reg: *pull.Registry, selector: Str, buf: []u8, blob: bool) !Str {
    const now = std.Io.Clock.boot.now(tx.store.io).nanoseconds;
    if (!self.loopback and (reg.auth_len == 0 or now >= reg.expires_ns)) try reg.authorize(tx.store, self.ref, now, false);
    var path: [640]u8 = undefined;
    const url = try std.fmt.bufPrint(&path, "{s}/{s}/{s}", .{ self.base, if (blob) "blobs" else "manifests", selector });
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = reg.auth[0..reg.auth_len] },
        .{ .name = "Accept", .value = if (blob) "application/octet-stream" else pull.accept },
    };
    const n = try pull.fetch(&reg.client.?, url, if (self.loopback) headers[1..] else &headers, buf, blob and !self.loopback);
    tx.progress.mark(tx.store.io);
    return buf[0..n];
}

fn tree(self: *Source, a: A, budget: *Budget, tx: anytype, reg: *pull.Registry, expected: ?Desc, depth: u8) anyerror!void {
    if (depth > 4) return error.InvalidManifest;
    const selector = if (expected) |d| d.digest else self.ref.tag;
    if (expected != null or self.ref.pinned()) _ = try @import("reference.zig").key(selector);
    try budget.charge(image.metadata_max);
    var scratch = std.heap.ArenaAllocator.init(tx.store.allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const raw = try self.read(tx, reg, selector, try temp.alloc(u8, image.metadata_max), false);
    const digest = image.hash(raw);
    if ((expected != null or self.ref.pinned()) and !eq(u8, &digest, selector[7..])) return error.DigestMismatch;
    const doc = try std.json.parseFromSliceLeaky(Document, temp, raw, .{ .ignore_unknown_fields = true });
    if (doc.schemaVersion != 2) return error.InvalidManifest;
    const kind = try Kind.parse(doc.mediaType);
    if (expected) |d| {
        if (d.size != raw.len or !eq(u8, d.mediaType, doc.mediaType)) return error.InvalidManifest;
    } else {
        self.digest = digest;
        self.size = raw.len;
        self.kind = kind;
    }
    const key = try fmt(a, "sha256:{s}", .{digest});
    if (budget.manifests.contains(key)) return;
    if (kind == .index or kind == .docker_index) {
        const children = doc.manifests orelse return error.InvalidManifest;
        if (children.len == 0 or children.len > 64 or doc.config != null or doc.layers != null) return error.InvalidManifest;
        for (children) |child| try self.tree(a, budget, tx, reg, child, depth + 1);
    } else {
        const layers = doc.layers orelse return error.InvalidManifest;
        if (layers.len > image.layers_max or doc.manifests != null) return error.InvalidManifest;
        try self.copyBlob(a, budget, tx, reg, doc.config orelse return error.InvalidManifest);
        for (layers) |layer| try self.copyBlob(a, budget, tx, reg, layer);
    }
    try tx.putManifest(a, key, kind.mime(), raw);
    try budget.manifests.put(a, key, {});
}

fn copyBlob(self: Source, a: A, budget: *Budget, tx: anytype, reg: *pull.Registry, desc: Desc) !void {
    const expected = try @import("reference.zig").key(desc.digest);
    if (budget.blobs.get(desc.digest)) |n| {
        if (n != desc.size) return error.InvalidSize;
        return;
    }
    if (desc.size > 128 * 1024 * 1024) return error.ApplicationTooLarge;
    try budget.charge(desc.size);
    const memory = try pages.allocPages(@max(1, desc.size));
    defer pages.freePages(memory);
    const data = try self.read(tx, reg, desc.digest, memory, true);
    if (data.len != desc.size or !eq(u8, &image.hash(data), &expected)) return error.DigestMismatch;
    try tx.putBlob(a, desc.digest, data);
    try budget.blobs.put(a, try a.dupe(u8, desc.digest), data.len);
}

pub fn index(a: A, sources: []const Source, project: Str, legacy: bool) !Str {
    const Entry = struct { mediaType: Str, digest: Str, size: usize, annotations: std.json.Value };
    const entries = try a.alloc(Entry, sources.len);
    for (entries, sources) |*entry, src| {
        var tags: std.json.ObjectMap = .empty;
        try tags.put(a, try fmt(a, "containerd.io/distribution.source.{s}", .{src.host}), .{ .string = src.repository });
        entry.* = .{ .mediaType = src.kind.mime(), .size = src.size, .digest = try fmt(a, "sha256:{s}", .{src.digest}), .annotations = .{ .object = tags } };
    }
    return std.json.Stringify.valueAlloc(a, .{
        .schemaVersion = 2,
        .mediaType = index_type,
        .manifests = entries,
        .subject = .{ .mediaType = manifest_type, .artifactType = if (legacy) @as(?Str, null) else project_type, .digest = try fmt(a, "sha256:{s}", .{image.hash(project)}), .size = project.len, .annotations = version },
        .annotations = version,
    }, .{ .emit_null_optional_fields = false });
}
