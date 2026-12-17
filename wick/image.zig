// OCI Image Spec v1.1.1 descriptor.md, image-index.md, manifest.md and config.md.
// Also accept Docker distribution v2.8.3 manifest-v2-2.md media types.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const metadata_max = 512 * 1024;
const scratch_max = 8 * 1024 * 1024;
const small_manifest_max = 16 * 1024;
const small_scratch_bytes = 64 * 1024;
const layer_max = 16 * 1024 * 1024;
const layers_max = 32;
const image_max = 128 * 1024 * 1024;
pub const Digest = [64]u8;

pub const Prepared = struct {
    digest: ?Digest = null,
    overlay: bool = true,

    pub fn matches(self: *const Prepared, digest: Digest) bool {
        return if (self.digest) |current| eq(&current, &digest) else false;
    }

    pub fn clear(self: *Prepared, io: Io, dir: Io.Dir, second: bool) void {
        if (self.digest == null) return;
        dir.deleteFile(io, if (second) launch.second_archive else launch.archive) catch |err| {
            std.log.warn("base cleanup failed: {s}", .{@errorName(err)});
        };
        self.digest = null;
    }
};

pub const Ref = struct {
    name: Str,
    tag: Str,

    pub fn parseName(name: Str) !Ref {
        var parts = std.mem.splitScalar(u8, name, ':');
        const ref = Ref{ .name = parts.first(), .tag = parts.next() orelse "latest" };
        if (parts.next() != null) return error.InvalidReference;
        try ref.validate();
        return ref;
    }

    pub fn validate(self: Ref) !void {
        // Single-component Docker Hub official images only. Never accept a path.
        for ([_]Str{ self.name, self.tag }) |part| {
            if (part.len == 0 or part.len > 96) return error.InvalidReference;
            if (!std.ascii.isAlphanumeric(part[0])) return error.InvalidReference;
            for (part) |c| {
                if (std.ascii.isAlphanumeric(c)) continue;
                if (c != '-' and c != '_' and c != '.') return error.InvalidReference;
            }
        }
        for (self.name) |c| if (std.ascii.isUpper(c)) return error.InvalidReference;
    }
};

const Platform = struct {
    os: Str,
    architecture: Str,
    variant: ?Str = null,
    fn supported(self: Platform) bool {
        if (!eq(self.os, "linux") or !eq(self.architecture, "arm64")) return false;
        return self.variant == null or eq(self.variant.?, "v8");
    }
};
const Descriptor = struct {
    mediaType: Str,
    digest: Str,
    size: usize,
    platform: ?Platform = null,
};
const Index = struct { schemaVersion: u32, manifests: []const Descriptor };
const Manifest = struct {
    schemaVersion: u32,
    config: Descriptor,
    layers: []const Descriptor,
};
const launch = @import("launch.zig");
const Config = struct {
    config: ?launch.Defaults = null,
    architecture: Str,
    os: Str,
    rootfs: struct { type: Str, diff_ids: []const Str },
};

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn hash(data: Str) Digest {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &result, .{});
    return std.fmt.bytesToHex(result, .lower);
}

fn key(raw: Str) !Digest {
    if (raw.len != 71 or !std.mem.startsWith(u8, raw, "sha256:")) return error.InvalidDigest;
    for (raw[7..]) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidDigest;
    }
    return raw[7..71].*;
}

fn select(index: Index) !Descriptor {
    if (index.schemaVersion != 2 or index.manifests.len > 256) return error.InvalidIndex;
    for (index.manifests) |item| {
        const platform = item.platform orelse continue;
        if (!platform.supported()) continue;
        if (eq(item.mediaType, "application/vnd.oci.image.manifest.v1+json") or
            eq(item.mediaType, "application/vnd.docker.distribution.manifest.v2+json")) return item;
    }
    return error.NoArm64Image;
}

pub const Store = struct {
    io: Io,
    dir: Io.Dir,
    allocator: Allocator,

    fn publish(self: Store, name: Str, data: Str) !void {
        var file = try self.dir.createFileAtomic(self.io, name, .{
            .replace = true,
            .permissions = .fromMode(0o600),
        });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, data);
        try file.replace(self.io);
    }

    fn cached(self: Store, digest: Digest, buf: []u8) !?Str {
        const file = self.dir.openFile(self.io, &digest, .{
            .follow_symlinks = false,
        }) catch |err| {
            if (err == error.FileNotFound) return null;
            return err;
        };
        defer file.close(self.io);
        const n = try file.readPositionalAll(self.io, buf, 0);
        if (n != buf.len - 1 or !eq(&hash(buf[0..n]), &digest)) return error.CorruptCache;
        return buf[0..n];
    }

    // One payload buffer per descriptor, released before fetching the next layer.
    fn obtain(self: Store, source: anytype, item: Descriptor, kind: Kind) ![]u8 {
        const limit: usize = if (kind == .layer) layer_max else metadata_max;
        if (item.size == 0 or item.size > limit) return error.InvalidSize;
        const digest = try key(item.digest);
        const buf = try self.allocator.alloc(u8, item.size + 1);
        errdefer self.allocator.free(buf);
        if (try self.cached(digest, buf) != null) return buf;
        const route: Route = if (kind == .manifest) .manifests else .blobs;
        const n = try source.get(route, item.digest, buf);
        if (n != item.size) return error.SizeMismatch;
        if (!eq(&hash(buf[0..n]), &digest)) return error.DigestMismatch;
        try self.publish(&digest, buf[0..n]);
        return buf;
    }

    fn verify(self: Store, source: anytype, manifest: Manifest, arena: Allocator, builder: ?*launch.Builder) !void {
        if (manifest.schemaVersion != 2 or manifest.layers.len > layers_max)
            return error.InvalidManifest;
        const media = manifest.config.mediaType;
        if (!eq(media, "application/vnd.oci.image.config.v1+json") and
            !eq(media, "application/vnd.docker.container.image.v1+json"))
            return error.InvalidConfig;
        const bytes = try self.obtain(source, manifest.config, .config);
        defer self.allocator.free(bytes);
        const config = parse(Config, arena, bytes[0..manifest.config.size]) catch |err| {
            if (builder != null and err == error.OutOfMemory) return error.MetadataSpace;
            return err;
        };
        if (!eq(config.os, "linux") or !eq(config.architecture, "arm64"))
            return error.InvalidConfig;
        if (!eq(config.rootfs.type, "layers") or config.rootfs.diff_ids.len != manifest.layers.len)
            return error.InvalidConfig;
        if (builder) |b| {
            if (b.base) |*base| base.diff_ids = config.rootfs.diff_ids;
            if (!b.archive_only) try b.start(config.config orelse .{}, manifest.layers.len);
            // A hit uses the same verified manifest and config. No compressed
            // blob is read on this path. The guest checks archive diff IDs.
            if (b.base != null) return;
        }
        var remaining: usize = image_max;
        for (manifest.layers, config.rootfs.diff_ids) |layer, diff_id| {
            _ = try key(diff_id);
            if (!eq(layer.mediaType, "application/vnd.oci.image.layer.v1.tar+gzip") and
                !eq(layer.mediaType, "application/vnd.docker.image.rootfs.diff.tar.gzip"))
                return error.UnsupportedLayer;
            if (layer.size > remaining) return error.ImageTooLarge;
            remaining -= layer.size;
            const payload = try self.obtain(source, layer, .layer);
            defer self.allocator.free(payload);
            if (builder) |b| try b.append(payload[0..layer.size], diff_id[7..]);
        }
    }

    const Offline = struct {
        fn get(_: Offline, _: Route, _: Str, _: []u8) error{MissingBlob}!usize {
            return error.MissingBlob;
        }
    };

    pub fn resolve(self: Store, name: Str) !Digest {
        const ref = try Ref.parseName(name);
        var buf: [210]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "ref-{s}@{s}", .{ ref.name, ref.tag });
        const file = try self.dir.openFile(self.io, path, .{ .follow_symlinks = false });
        defer file.close(self.io);
        var raw: [72]u8 = undefined;
        const digest = try key(raw[0..try file.readPositionalAll(self.io, &raw, 0)]);
        return digest;
    }

    fn build(self: Store, digest: Digest, builder: *launch.Builder) !void {
        const manifest_file = try self.dir.openFile(self.io, &digest, .{ .follow_symlinks = false });
        defer manifest_file.close(self.io);
        // Only retry metadata parsing. No launch bytes or layers have been
        // written when the small buffer fills. Both reads use the same fd.
        var small: [small_scratch_bytes]u8 = undefined;
        self.buildWithScratch(manifest_file, digest, builder, &small, small_manifest_max) catch |err| {
            if (err != error.MetadataSpace) return err;
            const scratch = try self.allocator.alloc(u8, scratch_max);
            defer self.allocator.free(scratch);
            return self.buildWithScratch(manifest_file, digest, builder, scratch, metadata_max) catch |retry_err| {
                if (retry_err == error.MetadataSpace) return error.OutOfMemory;
                return retry_err;
            };
        };
    }

    fn buildWithScratch(
        self: Store,
        manifest_file: Io.File,
        digest: Digest,
        builder: *launch.Builder,
        scratch: []u8,
        limit: usize,
    ) !void {
        std.debug.assert(limit <= metadata_max and limit < scratch.len);
        var fixed = std.heap.FixedBufferAllocator.init(scratch);
        const arena = fixed.allocator();
        const bytes = try arena.alloc(u8, limit + 1);
        const n = try manifest_file.readPositionalAll(self.io, bytes, 0);
        if (n > limit and limit < metadata_max) return error.MetadataSpace;
        if (n > metadata_max or !eq(&hash(bytes[0..n]), &digest)) return error.CorruptCache;
        const manifest = parse(Manifest, arena, bytes[0..n]) catch |err| {
            if (err == error.OutOfMemory) return error.MetadataSpace;
            return err;
        };
        try self.verify(Offline{}, manifest, arena, builder);
    }

    // One owner per idle slot. Only publish after every diff ID passes.
    pub fn prepare(self: Store, dir: Io.Dir, second: bool, digest: Digest, cache: *Prepared) !void {
        if (cache.matches(digest)) return;
        const path = if (second) launch.second_archive else launch.archive;
        var output = try dir.createFileAtomic(self.io, path, .{
            .replace = cache.digest != null,
            .permissions = .fromMode(0o400),
        });
        defer output.deinit(self.io);
        var builder = launch.Builder{ .io = self.io, .file = output.file, .archive_only = true };
        const start = Io.Clock.awake.now(self.io);
        try self.build(digest, &builder);
        if (cache.digest != null) try output.replace(self.io) else try output.link(self.io);
        cache.digest = digest;
        const elapsed = start.durationTo(Io.Clock.awake.now(self.io));
        std.log.info("prepared base slot={d} tar_bytes={d} ns={d}", .{
            @as(u8, @intFromBool(second)) + 1, 64 * 1024 * 1024 - builder.remaining, elapsed.toNanoseconds(),
        });
    }

    pub fn stage(self: Store, dir: Io.Dir, name: Str, cmd: []const Str) !void {
        return self.stageMounted(dir, name, .{ .cmd = cmd }, null, .{}, "", "", false, null);
    }

    pub fn stageMounted(
        self: Store,
        dir: Io.Dir,
        name: Str,
        process: launch.Overrides,
        volume: ?@import("mount.zig").Named,
        limits: launch.Limits,
        cwd: Str,
        service_name: Str,
        second: bool,
        prepared: ?*Prepared,
    ) !void {
        const digest = try self.resolve(name);
        if (prepared) |cache| {
            if (!cache.matches(digest)) return error.UnpreparedImage;
        }
        var output = try dir.createFileAtomic(self.io, if (second) launch.second_path else launch.path, .{
            .replace = false,
            .permissions = .fromMode(0o600),
        });
        defer output.deinit(self.io);
        var builder = launch.Builder{
            .io = self.io,
            .file = output.file,
            .overrides = process,
            .base = if (prepared != null) .{ .manifest = &digest, .diff_ids = &.{}, .overlay = prepared.?.overlay } else null,
            .volume = volume,
            .limits = limits,
            .cwd = cwd,
            .service_name = service_name,
        };
        try self.build(digest, &builder);
        try output.link(self.io);
    }

    pub fn pull(self: Store, ref: Ref, source: anytype) !Digest {
        try ref.validate();
        const scratch = try self.allocator.alloc(u8, scratch_max);
        defer self.allocator.free(scratch);
        var fixed = std.heap.FixedBufferAllocator.init(scratch);
        const arena = fixed.allocator();
        const root = try arena.alloc(u8, metadata_max);
        const n = try source.get(.manifests, ref.tag, root);
        const descriptor = try select(try parse(Index, arena, root[0..n]));
        const bytes = try self.obtain(source, descriptor, .manifest);
        defer self.allocator.free(bytes);
        const manifest = try parse(Manifest, arena, bytes[0..descriptor.size]);
        try self.verify(source, manifest, arena, null);
        // The reference is the only commit point. Failed refreshes leave it untouched.
        var path: [210]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "ref-{s}@{s}", .{ ref.name, ref.tag });
        try self.publish(name, descriptor.digest);
        return key(descriptor.digest);
    }
};

fn parse(comptime T: type, arena: Allocator, data: Str) !T {
    return std.json.parseFromSliceLeaky(T, arena, data, .{ .ignore_unknown_fields = true });
}

const Kind = enum { manifest, config, layer };
pub const Route = enum { manifests, blobs };

// Independent digest fixtures for an OCI image containing an empty gzip tar layer.
const Sample = struct {
    const layer =
        "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x63\x60\x18\x05\xa3\x60" ++
        "\x14\x8c\x54\x00\x00\x2e\xaf\xb5\xef\x00\x04\x00\x00";
    const config =
        "{\"architecture\":\"arm64\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"di" ++
        "ff_ids\":[\"sha256:5f70bf18a086007016e948b04aed3b82103a36bea41755b6c" ++
        "ddfaf10ace3c6ef\"]}}";
    const manifest =
        "{\"schemaVersion\":2,\"config\":{\"mediaType\":\"application/vnd.oci.imag" ++
        "e.config.v1+json\",\"digest\":\"sha256:4c7ac54147d72582ed2ed07e970e646" ++
        "61a5b90ef4184076228a2fc34286a2846\",\"size\":151},\"layers\":[{\"mediaTy" ++
        "pe\":\"application/vnd.oci.image.layer.v1.tar+gzip\",\"digest\":\"sha256" ++
        ":a1b1b81d3d1afdb8fe119b002318c12c20934713b9754a40f702adb18a2540b9\"" ++
        ",\"size\":29}]}";
    const index =
        "{\"schemaVersion\":2,\"manifests\":[{\"mediaType\":\"application/vnd.oci." ++
        "image.manifest.v1+json\",\"digest\":\"sha256:8810ad581e59f2bc3928b2617" ++
        "07a71308f7e139eb04820366dc4d5c18d980225\",\"size\":343,\"platform\":{\"o" ++
        "s\":\"linux\",\"architecture\":\"amd64\"}},{\"mediaType\":\"application/vnd." ++
        "oci.image.manifest.v1+json\",\"digest\":\"sha256:d4875c6d1c518ad069de1" ++
        "88c027186a25a04fda3c1102aa6359e77c43bd5f52f\",\"size\":343,\"platform\"" ++
        ":{\"os\":\"linux\",\"architecture\":\"arm64\",\"variant\":\"v8\"}}]}";
    const expected = "d4875c6d1c518ad069de188c027186a25a04fda3c1102aa6359e77c43bd5f52f";
    calls: usize = 0,
    fault: enum { none, short, corrupt, interrupted } = .none,

    fn get(self: *Sample, route: Route, selector: Str, buf: []u8) !usize {
        self.calls += 1;
        const data: Str = switch (route) {
            .manifests => if (eq(selector, "latest"))
                index
            else if (eq(selector, "sha256:" ++ expected))
                manifest
            else
                return error.BadRequest,
            .blobs => if (eq(&try key(selector), &hash(config)))
                config
            else if (eq(&try key(selector), &hash(layer)))
                layer
            else
                return error.BadRequest,
        };
        @memcpy(buf[0..data.len], data);
        if (eq(data, layer)) switch (self.fault) {
            .short => return data.len - 1,
            .corrupt => buf[0] ^= 1,
            .interrupted => return error.Interrupted,
            .none => {},
        };
        return data.len;
    }
};

test "ARM64 pull verifies cached content and commits only after complete download" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    const ref = Ref{ .name = "alpine", .tag = "latest" };
    const path = "ref-alpine@latest";
    var buf: [72]u8 = undefined;
    var sample = Sample{ .fault = .short };
    try t.expectError(error.SizeMismatch, store.pull(ref, &sample));
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, path, &buf));
    try store.publish(path, "previous");
    sample.fault = .corrupt;
    try t.expectError(error.DigestMismatch, store.pull(ref, &sample));
    sample.fault = .interrupted;
    try t.expectError(error.Interrupted, store.pull(ref, &sample));
    try t.expectEqualStrings("previous", try tmp.dir.readFile(t.io, path, &buf));
    sample = .{};
    try t.expectEqualStrings(Sample.expected, &try store.pull(ref, &sample));
    try t.expectEqual(2, sample.calls); // Index and missing layer only.
    try t.expectEqualStrings("sha256:" ++ Sample.expected, try tmp.dir.readFile(t.io, path, &buf));
    sample = .{};
    _ = try store.pull(ref, &sample);
    try t.expectEqual(1, sample.calls); // Revalidate the mutable tag.
    try store.publish(&hash(Sample.layer), "damaged");
    try t.expectError(error.CorruptCache, store.pull(ref, &sample));
}

test "reject paths, unsupported platforms and excessive descriptor sizes" {
    const t = std.testing;
    for ([_]Str{ "../etc", "a/b", "a?x", "a@b", "" }) |name| {
        const ref = Ref{ .name = name, .tag = "latest" };
        try t.expectError(error.InvalidReference, ref.validate());
    }
    try t.expectError(error.InvalidDigest, key("sha256:../bad"));
    var item = Descriptor{
        .mediaType = "application/vnd.oci.image.manifest.v1+json",
        .digest = "sha256:" ++ Sample.expected,
        .size = layer_max + 1,
        .platform = .{ .os = "linux", .architecture = "amd64" },
    };
    const index = Index{ .schemaVersion = 2, .manifests = (&item)[0..1] };
    try t.expectError(error.NoArm64Image, select(index));
    item.platform = .{ .os = "linux", .architecture = "arm64", .variant = "v9" };
    try t.expectError(error.NoArm64Image, select(index));
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = .cwd() };
    var sample = Sample{};
    try t.expectError(error.InvalidSize, store.obtain(&sample, item, .layer));
    try t.expectEqual(0, sample.calls);
}

test "staging verifies the diff ID and never replaces an occupied launch slot" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var sample = Sample{};
    const ref = Ref{ .name = "example", .tag = "latest" };
    _ = try store.pull(ref, &sample);
    const cmd = &[_]Str{"/bin/test"};
    try store.stage(tmp.dir, "example", cmd);
    try t.expectError(error.PathAlreadyExists, store.stage(tmp.dir, "example:latest", cmd));
    var header: [8]u8 = undefined;
    try t.expectEqualStrings(launch.magic, try tmp.dir.readFile(t.io, launch.path, &header));
    try tmp.dir.deleteFile(t.io, launch.path);
    var output = try tmp.dir.createFileAtomic(t.io, launch.path, .{});
    defer output.deinit(t.io);
    var builder = launch.Builder{ .io = t.io, .file = output.file, .overrides = .{ .cmd = cmd } };
    try t.expectError(error.DiffMismatch, builder.append(Sample.layer, Sample.expected));
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, launch.path, &header));
}

test "layer inflation enforces the exact output budget and validates the gzip trailer" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "archive", .{});
    defer file.close(t.io);
    var builder = launch.Builder{ .io = t.io, .file = file, .remaining = 1023 };
    const digest = "5f70bf18a086007016e948b04aed3b82103a36bea41755b6cddfaf10ace3c6ef";
    try t.expectError(error.LayerTooLarge, builder.append(Sample.layer, digest));
    builder.remaining = 1024;
    var corrupt = Sample.layer.*;
    corrupt[corrupt.len - 8] ^= 1;
    try t.expectError(error.InvalidGzip, builder.append(&corrupt, digest));
    try t.expectError(error.InvalidGzip, builder.append(Sample.layer[0..28], digest));
    try t.expectError(error.InvalidGzip, builder.append(Sample.layer ++ "x", digest));
    try t.expectEqual(1024, builder.remaining);
    try t.expectEqual(0, (try file.stat(t.io)).size);
    try builder.append(Sample.layer, digest);
    try t.expectEqual(0, builder.remaining);
    try t.expectEqual(1028, (try file.stat(t.io)).size);
}

test "large manifests retry before launch publication and still require a valid digest" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var sample = Sample{};
    _ = try store.pull(.{ .name = "example", .tag = "latest" }, &sample);
    var padded: [small_manifest_max + 1]u8 = @splat(' ');
    @memcpy(padded[0..Sample.manifest.len], Sample.manifest);
    const digest = hash(&padded);
    try store.publish(&digest, &padded);
    try store.publish("ref-example@latest", &("sha256:".* ++ digest));
    try store.stage(tmp.dir, "example", &.{"true"});
    try tmp.dir.deleteFile(t.io, launch.path);
    padded[small_manifest_max] = '\n';
    try store.publish(&digest, &padded);
    try t.expectError(error.CorruptCache, store.stage(tmp.dir, "example", &.{"true"}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, launch.path, .{}));
}

test "a small manifest with a large parsed config retries before writing settings" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    // The decoded slices alone exceed the small arena. A caller-supplied
    // command replaces these defaults without enlarging the launch record.
    const defaults: [4096]Str = @splat("x");
    const config = try std.json.Stringify.valueAlloc(t.allocator, Config{
        .architecture = "arm64",
        .os = "linux",
        .rootfs = .{ .type = "layers", .diff_ids = &.{} },
        .config = .{ .Cmd = &defaults },
    }, .{});
    defer t.allocator.free(config);
    const config_digest = hash(config);
    try store.publish(&config_digest, config);
    const manifest = try std.json.Stringify.valueAlloc(t.allocator, Manifest{
        .schemaVersion = 2,
        .config = .{
            .mediaType = "application/vnd.oci.image.config.v1+json",
            .digest = &("sha256:".* ++ config_digest),
            .size = config.len,
        },
        .layers = &.{},
    }, .{});
    defer t.allocator.free(manifest);
    const digest = hash(manifest);
    try store.publish(&digest, manifest);
    try store.publish("ref-example@latest", &("sha256:".* ++ digest));
    try store.stage(tmp.dir, "example", &.{"true"});
    var buf: [launch.settings_max + 12]u8 = undefined;
    const data = try tmp.dir.readFile(t.io, launch.path, &buf);
    try t.expectEqualStrings(launch.magic, data[0..8]);
    try t.expectEqual(data.len - 12, std.mem.readInt(u32, data[8..12], .little));
}

test "prepared layers are slot-local and failed replacements preserve a verified archive" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var sample = Sample{};
    const digest = try store.pull(.{ .name = "example", .tag = "latest" }, &sample);
    var cache = Prepared{};
    try store.prepare(tmp.dir, false, digest, &cache);
    try t.expect(cache.matches(digest));
    var header: [4]u8 = undefined;
    _ = try tmp.dir.readFile(t.io, launch.archive, &header);
    try t.expectEqual(1024, std.mem.readInt(u32, &header, .little));
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, launch.second_archive, &header));

    const other = Sample.manifest ++ " ";
    try store.publish(&hash(other), other);
    try store.publish(&hash(Sample.layer), "damaged");
    try t.expectError(error.CorruptCache, store.prepare(tmp.dir, false, hash(other), &cache));
    try t.expect(cache.matches(digest));
    try store.prepare(tmp.dir, false, digest, &cache);
    try store.publish(&hash(Sample.layer), Sample.layer);
    try store.prepare(tmp.dir, false, hash(other), &cache);
    try t.expect(!cache.matches(digest));
    try t.expectError(error.UnpreparedImage, store.stageMounted(
        tmp.dir,
        "example",
        .{ .cmd = &.{"true"} },
        null,
        .{},
        "",
        "",
        false,
        &cache,
    ));
    cache.clear(t.io, tmp.dir, false);
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, launch.archive, &header));
}
