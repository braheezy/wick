// Docker Engine v1.52 ImageLoad/ImageGetAll, Moby v28.5.1
// image/tarexport/{load,save}.go manifest.json. OCI Image Spec v1.1.1
// config.md and layer.md. BuildKit v0.26.2
// exporter/oci/export.go Docker variant. ARM64 images with up to 32 total tags.
const std = @import("std");
const c = @import("c");
const pages = @import("pages.zig");
const Server = @import("../server.zig");
const image = @import("image.zig");
const launch = @import("../container/launch.zig");
const catalog = @import("catalog.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;
pub const tags_max = 32;
const files_max = 255;
const Record = struct { Config: Str, RepoTags: []const Str, Layers: []const Str };
// Only Docker save still uses a fixed output buffer.
const payload_max = 128 * 1024 * 1024;
pub const max_bytes = payload_max + 4 * 1024 * 1024;
const blob_prefix = "blobs/sha256/";
const media = "application/vnd.oci.image.";
const Store = image.Store;

pub fn descriptor(arena: Allocator, data: Str, digest: image.Digest, kind: Str) !image.Descriptor {
    return .{
        .size = data.len,
        .digest = try std.fmt.allocPrint(arena, "sha256:{s}", .{&digest}),
        .mediaType = kind,
    };
}

const Files = std.StringHashMapUnmanaged(Str);

fn lookup(files: Files, name: Str, limit: usize) !Str {
    const data = files.get(name) orelse return error.MissingBlob;
    if (data.len == 0 or data.len > limit) return error.InvalidSize;
    return data;
}

fn blobKey(name: Str, data: Str) !image.Digest {
    const digest = image.hash(data);
    if (std.mem.startsWith(u8, name, blob_prefix) and
        !std.mem.eql(u8, name[blob_prefix.len..], &digest)) return error.DigestMismatch;
    return digest;
}

// Never extract client paths. Retain views into the upload until publication.
pub fn indexTar(arena: Allocator, bytes: Str) !Files {
    if (bytes.len < 1024 or bytes.len % 512 != 0 or
        !std.mem.allEqual(u8, bytes[bytes.len - 1024 ..], 0)) return error.InvalidArchive;
    var reader = std.Io.Reader.fixed(bytes);
    var name: [256]u8 = undefined;
    var link: [256]u8 = undefined;
    var it = std.tar.Iterator.init(&reader, .{
        .file_name_buffer = &name,
        .link_name_buffer = &link,
    });
    var files: Files = .empty;
    for (0..files_max + 1) |_| {
        const entry = try it.next() orelse {
            if (!std.mem.allEqual(u8, reader.buffered(), 0)) return error.InvalidArchive;
            return files;
        };
        if (entry.kind == .directory and entry.size == 0) continue;
        if (entry.kind != .file or entry.size > reader.bufferedLen() or
            entry.name.len == 0 or entry.name[0] == '/' or
            std.mem.find(u8, entry.name, "..") != null) return error.InvalidArchive;
        const item = try files.getOrPut(arena, try arena.dupe(u8, entry.name));
        if (item.found_existing) return error.DuplicatePath;
        item.value_ptr.* = reader.buffered()[0..entry.size];
    }
    return error.TooManyFiles;
}

// BuildKit's Docker exporter also includes an OCI v1.1.1 index.json
// (image-layout.md, image-index.md). Aliases repeat a single manifest.
// Keep its exact bytes only when every descriptor agrees with the
// independently verified Docker save record, including layer order.
fn originalManifest(files: Files, arena: Allocator, verified: image.Manifest) !?Str {
    if (!files.contains("index.json")) return null;
    const bytes = try lookup(files, "index.json", image.metadata_max);
    const Index = struct { schemaVersion: u32, manifests: []const image.Descriptor };
    const options = std.json.ParseOptions{ .ignore_unknown_fields = true };
    const index = try std.json.parseFromSliceLeaky(Index, arena, bytes, options);
    if (index.schemaVersion != 2 or index.manifests.len == 0 or index.manifests.len > 32)
        return error.InvalidIndex;
    const root = index.manifests[0];
    // Other Docker archive layouts may reference an index or include
    // attestations. Their Docker save record remains authoritative.
    const docker = "application/vnd.docker.distribution.manifest.v2+json";
    if (!std.mem.eql(u8, root.mediaType, docker) and
        !std.mem.eql(u8, root.mediaType, media ++ "manifest.v1+json")) return null;
    for (index.manifests) |item| {
        if (!std.mem.eql(u8, item.digest, root.digest)) return null;
        if (item.size != root.size or !std.mem.eql(u8, item.mediaType, root.mediaType))
            return error.InvalidIndex;
    }
    const digest = try image.key(root.digest);
    const path = try std.fmt.allocPrint(arena, blob_prefix ++ "{s}", .{&digest});
    const raw = try lookup(files, path, image.metadata_max);
    if (raw.len != root.size or !std.mem.eql(u8, &image.hash(raw), &digest))
        return error.DigestMismatch;
    const m = try std.json.parseFromSliceLeaky(image.Manifest, arena, raw, options);
    if (m.schemaVersion != 2 or m.layers.len != verified.layers.len) return error.InvalidManifest;
    try matchDescriptor(m.config, verified.config, "application/vnd.docker.container.image.v1+json");
    for (m.layers, verified.layers) |layer, expected| {
        try matchDescriptor(layer, expected, "application/vnd.docker.image.rootfs.diff.tar.gzip");
    }
    return raw;
}

fn matchDescriptor(desc: image.Descriptor, expected: image.Descriptor, docker: Str) !void {
    if (desc.size != expected.size or !std.mem.eql(u8, desc.digest, expected.digest))
        return error.DigestMismatch;
    if (std.mem.eql(u8, desc.mediaType, expected.mediaType)) return;
    if (std.mem.eql(u8, expected.mediaType, media ++ "layer.v1.tar") or
        !std.mem.eql(u8, desc.mediaType, docker)) return error.InvalidManifest;
}

// The pool's single transfer worker owns this bounded memo between loads.
// Each upload hashes the compressed bytes again. A digest hit proves the
// same gzip member already passed trailer, size and diff ID verification.
// No disk path, pointer or claim that a blob still exists is cached.
pub const DiffCache = struct {
    const Entry = struct { compressed: image.Digest, diff: image.Digest, bytes: usize };
    entries: [64]?Entry = @splat(null),
    next: usize = 0,

    fn expanded(self: *DiffCache, data: Str, digest: image.Digest, expected: image.Digest, limit: usize) !usize {
        for (&self.entries) |*slot| {
            const entry = slot.* orelse continue;
            if (!std.mem.eql(u8, &entry.compressed, &digest)) continue;
            if (entry.bytes > limit) return error.InvalidSize;
            if (!std.mem.eql(u8, &entry.diff, &expected)) return error.DiffMismatch;
            return entry.bytes;
        }
        const size = try launch.inflateLayer(data, &expected, limit, null);
        if (size % 512 != 0) return error.InvalidSize;
        self.entries[self.next] = .{ .compressed = digest, .diff = expected, .bytes = size };
        self.next = (self.next + 1) % self.entries.len;
        return size;
    }
};

pub fn load(store: Store, arena: Allocator, bytes: Str) ![]const Str {
    var cache = DiffCache{};
    return loadCached(store, arena, bytes, &cache);
}

fn loadCached(store: Store, arena: Allocator, bytes: Str, cache: *DiffCache) ![]const Str {
    const files = try indexTar(arena, bytes);
    const manifest_bytes = try lookup(files, "manifest.json", image.metadata_max);
    const records = try std.json.parseFromSliceLeaky([]const Record, arena, manifest_bytes, .{
        .ignore_unknown_fields = true,
    });
    if (records.len == 0 or records.len > tags_max) return error.InvalidTagCount;
    var bindings: std.ArrayList(Store.Binding) = .empty;
    var names: std.ArrayList(Str) = .empty;
    for (records) |record| {
        if (record.RepoTags.len == 0 or record.RepoTags.len > tags_max - bindings.items.len)
            return error.InvalidTagCount;
        const digest = try importRecord(store, arena, files, record, cache, records.len == 1);
        for (record.RepoTags) |label| {
            const ref = try image.Ref.parseName(label);
            if (ref.pinned()) return error.InvalidReference;
            for (bindings.items) |prior| {
                if (std.mem.eql(u8, prior.ref.name, ref.name) and
                    std.mem.eql(u8, prior.ref.tag, ref.tag)) return error.DuplicateTag;
            }
            try bindings.append(arena, .{ .ref = ref, .digest = digest });
            try names.append(arena, label);
        }
    }
    // All records and layers must pass verification before changing any tag.
    try store.bindTags(arena, bindings.items);
    return names.items;
}

fn importRecord(
    store: Store,
    arena: Allocator,
    files: Files,
    record: Record,
    cache: *DiffCache,
    single: bool,
) !image.Digest {
    const config = try lookup(files, record.Config, image.metadata_max);
    const config_key = try blobKey(record.Config, config);
    const cfg = try std.json.parseFromSliceLeaky(image.Config, arena, config, .{
        .ignore_unknown_fields = true,
    });
    if (!std.mem.eql(u8, cfg.architecture, "arm64") or !std.mem.eql(u8, cfg.os, "linux") or
        !std.mem.eql(u8, cfg.rootfs.type, "layers") or record.Layers.len > image.layers_max or
        cfg.rootfs.diff_ids.len != record.Layers.len) return error.InvalidConfig;
    const layers = try arena.alloc(image.Descriptor, record.Layers.len);
    var remaining: usize = store.budget.archive;
    for (record.Layers, cfg.rootfs.diff_ids, layers) |path, diff, *layer| {
        const expected = try image.key(diff);
        const data = try lookup(files, path, image.layer_max);
        const digest = try blobKey(path, data);
        const gzip = std.mem.startsWith(u8, data, "\x1f\x8b");
        const limit = @min(remaining, store.budget.layer);
        if (gzip) {
            remaining -= try cache.expanded(data, digest, expected, limit);
        } else {
            if (data.len == 0 or data.len > limit or data.len % 512 != 0) return error.InvalidSize;
            if (!std.mem.eql(u8, &expected, &digest)) return error.DiffMismatch;
            remaining -= data.len;
        }
        const kind = if (gzip) media ++ "layer.v1.tar+gzip" else media ++ "layer.v1.tar";
        layer.* = try descriptor(arena, data, digest, kind);
        try store.putVerified(digest, data);
    }
    const m = image.Manifest{
        .schemaVersion = 2,
        .config = try descriptor(arena, config, config_key, media ++ "config.v1+json"),
        .layers = layers,
    };
    try store.putVerified(config_key, config);
    const original = if (single) try originalManifest(files, arena, m) else null;
    const manifest = original orelse
        try std.json.Stringify.valueAlloc(arena, m, .{ .emit_null_optional_fields = false });
    const digest = image.hash(manifest);
    try store.putVerified(digest, manifest);
    return digest;
}

fn selectTag(
    arena: Allocator,
    selected: *std.ArrayList(Store.Binding),
    ref: image.Ref,
    digest: image.Digest,
) !void {
    if (ref.pinned()) return error.ExpectedSingleTag;
    for (selected.items) |prior| {
        if (std.mem.eql(u8, prior.ref.name, ref.name) and
            std.mem.eql(u8, prior.ref.tag, ref.tag)) return;
    }
    if (selected.items.len == tags_max) return error.InvalidTagCount;
    try selected.append(arena, .{ .ref = ref, .digest = digest });
}

fn selectTags(store: Store, arena: Allocator, names: []const Str) ![]Store.Binding {
    if (names.len == 0 or names.len > tags_max) return error.InvalidTagCount;
    var selected: std.ArrayList(Store.Binding) = .empty;
    var entries: ?[]catalog.Entry = null;
    for (names) |name| {
        const ref = try image.Ref.parseName(name);
        if (std.mem.indexOfScalar(u8, name, ':') != null) {
            try selectTag(arena, &selected, ref, try store.resolve(name));
            continue;
        }
        if (entries == null) entries = try catalog.entries(store, arena);
        var matched = false;
        for (entries.?) |entry| {
            const candidate = try image.Ref.parseName(entry.label);
            if (candidate.pinned() or !std.mem.eql(u8, candidate.name, ref.name)) continue;
            try selectTag(arena, &selected, candidate, entry.digest);
            matched = true;
        }
        if (!matched) return error.FileNotFound;
    }
    return selected.items;
}

pub fn save(store: Store, arena: Allocator, names: []const Str, out: *std.Io.Writer) !void {
    const selected = try selectTags(store, arena, names);
    var tar = std.tar.Writer{ .underlying_writer = out };
    var written: std.StringHashMapUnmanaged(void) = .empty;
    var records: std.ArrayList(Record) = .empty;
    var grouped: std.AutoHashMapUnmanaged(image.Digest, void) = .empty;
    for (selected) |binding| {
        const group = try grouped.getOrPut(arena, binding.digest);
        if (group.found_existing) continue;
        var tags: std.ArrayList(Str) = .empty;
        for (selected) |candidate| {
            if (!std.mem.eql(u8, &candidate.digest, &binding.digest)) continue;
            var label: [210]u8 = undefined;
            try tags.append(arena, try arena.dupe(u8, try candidate.ref.label(&label)));
        }
        try records.append(arena, try saveRecord(store, arena, binding.digest, tags.items, &tar, &written));
    }
    const manifest = try std.json.Stringify.valueAlloc(arena, records.items, .{});
    try tar.writeFileBytes("manifest.json", manifest, .{});
    try tar.finishPedantically();
}

fn newBlob(arena: Allocator, written: *std.StringHashMapUnmanaged(void), path: Str) !bool {
    if (written.contains(path)) return false;
    // Reserve one tar entry for manifest.json so the loader accepts the result.
    if (written.count() >= files_max - 1) return error.TooManyFiles;
    try written.put(arena, path, {});
    return true;
}

fn saveRecord(
    store: Store,
    arena: Allocator,
    digest: image.Digest,
    tags: []const Str,
    tar: *std.tar.Writer,
    written: *std.StringHashMapUnmanaged(void),
) !Record {
    const m = try catalog.manifest(store, arena, digest);
    const path = try std.fmt.allocPrint(arena, blob_prefix ++ "{s}", .{m.config.digest[7..]});
    if (try newBlob(arena, written, path)) {
        const config = try catalog.metadata(store, arena, try image.key(m.config.digest));
        try tar.writeFileBytes(path, config, .{});
    }
    const layers = try arena.alloc(Str, m.layers.len);
    for (m.layers, layers) |layer, *layer_path| {
        const key = try image.key(layer.digest);
        layer_path.* = try std.fmt.allocPrint(arena, blob_prefix ++ "{s}", .{&key});
        if (try newBlob(arena, written, layer_path.*)) {
            var map = try store.mapLayer(layer);
            defer map.destroy(store.io);
            try tar.writeFileBytes(layer_path.*, map.memory, .{});
        }
    }
    return .{ .Config = path, .Layers = layers, .RepoTags = tags };
}

// RFC 9112 §§6–7. A single absolute deadline covers all socket progress.
pub const Transfer = struct {
    fd: i32,
    io: std.Io,
    deadline: i96,
    pending: Str,
    buffer: [32768]u8 = undefined,

    fn ready(self: *Transfer, events: i16) !void {
        const left = self.deadline - std.Io.Clock.awake.now(self.io).nanoseconds;
        if (left <= 0) return error.TransferTimeout;
        var poll = std.c.pollfd{ .fd = self.fd, .events = events };
        if (std.c.poll((&poll)[0..1], 1, @intCast(@divFloor(left, std.time.ns_per_ms))) <= 0)
            return error.TransferTimeout;
    }

    fn read(self: *Transfer, bytes: []u8) !void {
        var rest = bytes;
        while (rest.len != 0) {
            if (self.pending.len != 0) {
                const n = @min(rest.len, self.pending.len);
                @memcpy(rest[0..n], self.pending[0..n]);
                self.pending = self.pending[n..];
                rest = rest[n..];
                continue;
            }
            try self.ready(std.c.POLL.IN);
            const dest = if (rest.len >= self.buffer.len) rest else &self.buffer;
            const n = c.recv(self.fd, dest.ptr, dest.len, c.MSG_DONTWAIT);
            if (n <= 0) return error.ClientDisconnected;
            if (rest.len >= self.buffer.len) {
                rest = rest[@intCast(n)..];
            } else self.pending = self.buffer[0..@intCast(n)];
        }
    }

    fn crlf(self: *Transfer) !void {
        var pair: [2]u8 = undefined;
        try self.read(&pair);
        if (!std.mem.eql(u8, &pair, "\r\n")) return error.InvalidChunk;
    }

    pub fn upload(self: *Transfer, bytes: []u8, length: ?usize) !Str {
        var out = std.Io.Writer.fixed(bytes);
        _ = try self.receive(&out, length, bytes.len);
        return out.buffered();
    }

    fn copyBody(self: *Transfer, out: *std.Io.Writer, size: usize) !void {
        var buffer: [65536]u8 = undefined;
        var left = size;
        while (left != 0) {
            const part = buffer[0..@min(left, buffer.len)];
            try self.read(part);
            try out.writeAll(part);
            left -= part.len;
        }
    }

    fn chunkSize(self: *Transfer) !usize {
        var line: [17]u8 = undefined;
        for (&line, 0..) |*ch, i| {
            try self.read(ch[0..1]);
            if (ch.* == '\r' and i != 0) {
                try self.read(ch[0..1]);
                if (ch.* != '\n') return error.InvalidChunk;
                return std.fmt.parseInt(usize, line[0..i], 16);
            }
            if (!std.ascii.isHex(ch.*)) return error.InvalidChunk;
        }
        return error.InvalidChunk;
    }

    pub fn receive(self: *Transfer, out: *std.Io.Writer, length: ?usize, limit: usize) !usize {
        if (length) |n| {
            if (n > limit) return error.InvalidSize;
            try self.copyBody(out, n);
            return n;
        }
        var used: usize = 0;
        while (used <= limit) {
            const n = try self.chunkSize();
            if (n > limit - used) return error.InvalidSize;
            try self.copyBody(out, n);
            try self.crlf();
            if (n == 0) return used;
            used += n;
        }
        unreachable;
    }

    pub fn send(self: *Transfer, bytes: Str) !void {
        var rest = bytes;
        while (rest.len != 0) {
            try self.ready(std.c.POLL.OUT);
            const n = c.send(self.fd, rest.ptr, @min(rest.len, 65536), c.MSG_DONTWAIT);
            if (n <= 0) return error.ClientDisconnected;
            rest = rest[@intCast(n)..];
        }
    }
};

extern "c" fn mkstemp(path: [*:0]u8) c_int;

// The tar index borrows read-only slices. Unlink before writing and map
// only completed bytes so a full disk fails during write, never on page fault.
fn importTar(store: Store, arena: Allocator, stream: *Transfer, length: ?usize, cache: *DiffCache) ![]const Str {
    var path = "/private/tmp/wick-load.XXXXXX".*;
    const fd = mkstemp(&path);
    if (fd < 0) return error.CreateTemporaryFile;
    defer _ = c.close(fd);
    if (c.unlink(&path) != 0) return error.Unlink;
    const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
    var buffer: [32768]u8 = undefined;
    var writer = file.writerStreaming(store.io, &buffer);
    const size = try stream.receive(&writer.interface, length, image.layer_max);
    try writer.interface.flush();
    if (size < 1024) return error.InvalidArchive;
    const bytes = try std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    defer std.posix.munmap(bytes);
    const names = try loadCached(store, arena, bytes, cache);
    const result = try arena.alloc(Str, names.len);
    for (names, result) |name, *dest| dest.* = try arena.dupe(u8, name);
    return result;
}

fn saveNames(arena: Allocator, path: Str) ![]const Str {
    const prefix = "/images/get?";
    if (!std.mem.startsWith(u8, path, prefix)) return error.InvalidReference;
    var params = std.mem.splitScalar(u8, path[prefix.len..], '&');
    var names: std.ArrayList(Str) = .empty;
    while (params.next()) |param| {
        const encoded = std.mem.cutPrefix(u8, param, "names=") orelse
            return error.InvalidReference;
        if (names.items.len == tags_max) return error.InvalidTagCount;
        var decoded: [512]u8 = undefined;
        const name = try @import("../pull.zig").decode(encoded, &decoded);
        try names.append(arena, try arena.dupe(u8, name));
    }
    return names.items;
}

pub fn handle(store: Store, fd: i32, req: Server.Request, cache: *DiffCache) !void {
    const scratch = try store.allocator.alloc(u8, 8 * 1024 * 1024);
    defer store.allocator.free(scratch);
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const arena = fixed.allocator();
    var stream = Transfer{
        .io = store.io,
        .fd = fd,
        .pending = req.body,
        .deadline = std.Io.Clock.awake.now(store.io).nanoseconds + 30 * std.time.ns_per_s,
    };
    if (req.upload) {
        const names = try importTar(store, arena, &stream, req.length, cache);
        const format = "{{\"stream\":\"Loaded image: {s}\\n\"}}\n";
        var buffer: [8192]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        for (names) |name| try out.print(format, .{name});
        return Server.respond(fd, "200 OK", out.buffered());
    }
    // One virtual allocation per active transfer. Only written pages are touched.
    const bytes = try pages.allocPages(max_bytes);
    defer pages.freePages(bytes);
    const names = try saveNames(arena, req.path);
    var out = std.Io.Writer.fixed(bytes);
    try save(store, arena, names, &out);
    const response = "HTTP/1.1 200 OK\r\nContent-Type: application/x-tar\r\n" ++
        "Content-Length: {d}\r\nConnection: close\r\n\r\n";
    const header = try std.fmt.allocPrint(arena, response, .{out.buffered().len});
    try stream.send(header);
    try stream.send(out.buffered());
}

test "chunk framing is limited to image load and refuses conflicting lengths" {
    const t = std.testing;
    const head = "POST /v1.52/images/load?quiet=1 HTTP/1.1\r\nTransfer-Encoding: chunked\r\n";
    const large = "POST /v1.52/images/load HTTP/1.1\r\nContent-Length: 5368709120\r\n\r\n";
    try t.expectEqual(@as(?usize, 5368709120), (try Server.Request.parse(large, large.len)).?.length);
    const conflict = head ++ "Content-Length: 9\r\n\r\n";
    try t.expectError(error.BadRequest, Server.Request.parse(conflict, conflict.len));
    const valid = head ++ "\r\n3\r\nabc\r\n0\r\n\r\n";
    const req = (try Server.Request.parse(valid, valid.len)).?;
    var stream = Transfer{ .io = t.io, .fd = -1, .deadline = 0, .pending = req.body };
    var buf: [3]u8 = undefined;
    try t.expectEqualStrings("abc", try stream.upload(&buf, null));
    stream.pending = "1\r\na\r\n2\r\nbc\r\n0\r\n\r\n";
    try t.expectEqualStrings("abc", try stream.upload(&buf, null));
    stream.pending = "4\r\n";
    try t.expectError(error.InvalidSize, stream.upload(&buf, null));
    stream.pending = "Z\r\n";
    try t.expectError(error.InvalidChunk, stream.upload(&buf, null));
}

test "multi-tag loads validate every alias and preserve previous references on error" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    const previous = image.hash("prior");
    try store.bind(try image.Ref.parseName("test:v1"), previous);
    const fixture = struct {
        fn make(a: Allocator, tags: []const Str) !Str {
            const config =
                \\{"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":[]}}
            ;
            const record = Record{ .Config = "config.json", .Layers = &.{}, .RepoTags = tags };
            const json = try std.json.Stringify.valueAlloc(a, &[_]Record{record}, .{});
            var out = std.Io.Writer.fixed(try a.alloc(u8, 16384));
            var tar = std.tar.Writer{ .underlying_writer = &out };
            try tar.writeFileBytes("config.json", config, .{});
            try tar.writeFileBytes("manifest.json", json, .{});
            try tar.finishPedantically();
            return out.buffered();
        }
    };
    const invalid = try fixture.make(arena, &.{ "test:v1", "test:v2", "bad:!" });
    try t.expectError(error.InvalidReference, load(store, arena, invalid));
    const duplicate = try fixture.make(arena, &.{ "test:v1", "docker.io/library/test:v1" });
    try t.expectError(error.DuplicateTag, load(store, arena, duplicate));
    const excess: [33]Str = @splat("test:v1");
    try t.expectError(error.InvalidTagCount, load(store, arena, try fixture.make(arena, &excess)));
    try t.expectEqual(previous, try store.resolve("test:v1"));
    try t.expectError(error.FileNotFound, store.resolve("test:v2"));
    const valid = try fixture.make(arena, &.{ "test:v1", "test:v2" });
    for (0..2) |_| {
        try t.expectEqual(2, (try load(store, arena, valid)).len);
        try t.expectEqual(try store.resolve("test:v1"), try store.resolve("test:v2"));
    }
}

test "a content-addressed exporter manifest cannot substitute another config" {
    const t = std.testing;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const config = try descriptor(arena, "a", image.hash("a"), media ++ "config.v1+json");
    var m = image.Manifest{ .schemaVersion = 2, .config = config, .layers = &.{} };
    const raw = try std.json.Stringify.valueAlloc(arena, m, .{});
    const root = try descriptor(arena, raw, image.hash(raw), media ++ "manifest.v1+json");
    var files: Files = .empty;
    try files.put(arena, try std.fmt.allocPrint(arena, blob_prefix ++ "{s}", .{root.digest[7..]}), raw);
    try files.put(arena, "index.json", try std.json.Stringify.valueAlloc(arena, .{
        .schemaVersion = 2,
        .manifests = &[_]image.Descriptor{ root, root },
    }, .{}));
    try t.expectEqualStrings(raw, (try originalManifest(files, arena, m)).?);
    m.config = try descriptor(arena, "b", image.hash("b"), media ++ "config.v1+json");
    try t.expectError(error.DigestMismatch, originalManifest(files, arena, m));
}

test "a cached gzip import rechecks the new diff ID and remaining budget" {
    const t = std.testing;
    // gzip -n of one KiB of zeros.
    const data = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x63\x60\x18\x05\xa3\x60" ++
        "\x14\x8c\x54\x00\x00\x2e\xaf\xb5\xef\x00\x04\x00\x00";
    var cache: DiffCache = .{};
    const digest = image.hash(data);
    const expected = image.hash(&@as([1024]u8, @splat(0)));
    try t.expectError(error.DiffMismatch, cache.expanded(data, digest, digest, 1024));
    try t.expectEqual(0, cache.next);
    try t.expectEqual(1024, try cache.expanded(data, digest, expected, 1024));
    try t.expectEqual(1024, try cache.expanded(data, digest, expected, 1024));
    try t.expectEqual(1, cache.next);
    try t.expectError(error.InvalidSize, cache.expanded(data, digest, expected, 1023));
    try t.expectError(error.DiffMismatch, cache.expanded(data, digest, digest, 1024));
}
