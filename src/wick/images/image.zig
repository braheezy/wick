// OCI Image Spec v1.1.1 descriptor.md, image-index.md, manifest.md and config.md.
// Also accept Docker distribution v2.8.3 manifest-v2-2.md media types.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
pub const metadata_max = 512 * 1024;
const scratch_max = 8 * 1024 * 1024;
const small_manifest_max = 16 * 1024;
const small_scratch_bytes = 64 * 1024;
// OCI v1.1.1 descriptor.md defines size as int64. File offsets use off_t.
pub const layer_max = std.math.maxInt(i64);
pub const layers_max = 32;
pub const Digest = @import("reference.zig").Digest;

// Stream layers independently. No allocation depends on their combined size.
fn checkLayers(layers: []const Descriptor) !void {
    if (layers.len > layers_max) return error.TooManyLayers;
    for (layers) |layer| {
        if (layer.size == 0) return error.InvalidSize;
        if (layer.size > layer_max) return error.StoredLayerTooLarge;
    }
}

pub const Prepared = struct {
    index: u8 = 0,
    digest: ?Digest = null,
    overlay: bool = true,

    pub fn matches(self: *const Prepared, digest: Digest) bool {
        return if (self.digest) |current| eq(&current, &digest) else false;
    }

    pub fn clear(self: *Prepared, io: Io, dir: Io.Dir) void {
        if (self.digest == null) return;
        dir.deleteFile(io, launch.archives[self.index]) catch |err| {
            std.log.warn("base cleanup failed: {s}", .{@errorName(err)});
        };
        self.digest = null;
    }
};

pub const Ref = @import("reference.zig").Ref;
pub const key = @import("reference.zig").key;

const Platform = struct {
    os: Str,
    architecture: Str,
    variant: ?Str = null,
    fn supported(self: Platform) bool {
        if (!eq(self.os, "linux") or !eq(self.architecture, "arm64")) return false;
        return self.variant == null or eq(self.variant.?, "v8");
    }
};
// Docker Engine API v1.52 ImageCreate. All accepted selectors use the
// same Linux ARM64 manifest and config validation as an implicit pull.
pub fn validatePullPlatform(value: Str) !void {
    if (value.len == 0 or eq(value, "linux/arm64") or eq(value, "linux/arm64/v8")) return;
    return error.UnsupportedPullPlatform;
}

pub const Descriptor = struct {
    mediaType: Str,
    digest: Str,
    size: usize,
    platform: ?Platform = null,
};
const Index = struct { schemaVersion: u32, manifests: []const Descriptor };
pub const Manifest = struct {
    schemaVersion: u32,
    config: Descriptor,
    layers: []const Descriptor,
};
const launch = @import("../container/launch.zig");
pub const Config = struct {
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

// Darwin open(2), O_EXLOCK | O_NONBLOCK. Every writer holds the directory
// for the session so prune cannot race a second Wick or standalone pull.
pub fn lockStore(io: Io, dir: Io.Dir) !Io.File {
    return dir.openFile(io, ".", .{ .lock = .exclusive, .lock_nonblocking = true });
}

pub const Store = struct {
    io: Io,
    dir: Io.Dir,
    allocator: Allocator,
    budget: launch.Budget = .forGuest(false),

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

    fn downloadLayer(self: Store, source: anytype, item: Descriptor, digest: Digest) !void {
        var temp = try self.dir.createFileAtomic(self.io, &digest, .{
            .replace = true,
            .permissions = .fromMode(0o600),
        });
        defer temp.deinit(self.io);
        var buffer: [64 * 1024]u8 = undefined;
        var file = temp.file.writer(self.io, &buffer);
        var hashed = file.interface.hashed(std.crypto.hash.sha2.Sha256.init(.{}), &.{});
        try source.streamLayer(item.digest, item.size, &hashed.writer);
        try hashed.writer.flush();
        try file.interface.flush();
        const actual = std.fmt.bytesToHex(hashed.hasher.finalResult(), .lower);
        if (!eq(&actual, &digest)) return error.DigestMismatch;
        try temp.replace(self.io);
    }

    fn ensureLayer(self: Store, source: anytype, item: Descriptor) !void {
        const digest = try key(item.digest);
        var fresh = false;
        const file = self.dir.openFile(self.io, &digest, .{
            .follow_symlinks = false,
        }) catch |err| blk: {
            if (err != error.FileNotFound) return err;
            try self.downloadLayer(source, item, digest);
            fresh = true;
            break :blk try self.dir.openFile(self.io, &digest, .{ .follow_symlinks = false });
        };
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.kind != .file or stat.size != item.size) return error.CorruptCache;
        if (source.verified.hit(digest, stat)) return source.layerDone(item.digest, false);
        if (!fresh) {
            var map = try file.createMemoryMap(self.io, .{
                .len = item.size,
                .protection = .{ .read = true },
            });
            defer map.destroy(self.io);
            if (!eq(&hash(map.memory), &digest)) return error.CorruptCache;
        }
        source.verified.remember(digest, stat);
        try source.layerDone(item.digest, fresh);
    }

    fn verify(self: Store, source: anytype, manifest: Manifest, arena: Allocator, builder: ?*launch.Builder) !void {
        if (manifest.schemaVersion != 2) return error.InvalidManifest;
        try checkLayers(manifest.layers);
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
        if (comptime @hasDecl(std.meta.Child(@TypeOf(source)), "planLayers"))
            try source.planLayers(self, manifest.layers);
        for (manifest.layers, config.rootfs.diff_ids) |layer, diff_id| {
            _ = try key(diff_id);
            const raw = eq(layer.mediaType, "application/vnd.oci.image.layer.v1.tar");
            if (!raw and !eq(layer.mediaType, "application/vnd.oci.image.layer.v1.tar+gzip") and
                !eq(layer.mediaType, "application/vnd.docker.image.rootfs.diff.tar.gzip"))
                return error.UnsupportedLayer;
            if (comptime @hasDecl(std.meta.Child(@TypeOf(source)), "streamLayer")) {
                try self.ensureLayer(source, layer);
                continue;
            }
            if (builder) |b| {
                var data = try self.mapLayer(layer);
                defer data.destroy(self.io);
                if (raw) {
                    try b.appendVerifiedRaw(data.memory, layer.digest, diff_id);
                } else try b.append(data.memory, diff_id[7..]);
            } else {
                const payload = try self.obtain(source, layer, .layer);
                self.allocator.free(payload);
            }
        }
    }

    // Immutable blobs are atomically published. Never truncate a mapped inode.
    pub fn mapLayer(self: Store, layer: Descriptor) !Io.File.MemoryMap {
        if (layer.size == 0 or layer.size > layer_max) return error.InvalidSize;
        const digest = try key(layer.digest);
        const file = try self.dir.openFile(self.io, &digest, .{ .follow_symlinks = false });
        defer file.close(self.io);
        if (try file.length(self.io) != layer.size) return error.CorruptCache;
        var map = try file.createMemoryMap(self.io, .{
            .len = layer.size,
            .protection = .{ .read = true },
        });
        errdefer map.destroy(self.io);
        if (!eq(&hash(map.memory), &digest)) return error.CorruptCache;
        return map;
    }

    const Offline = struct {
        fn get(_: *const Offline, _: Route, _: Str, _: []u8) error{MissingBlob}!usize {
            return error.MissingBlob;
        }
    };

    // Earlier main stores encoded the namespace separator as a second @.
    // Preserve that key on refresh or removal instead of creating a second tag.
    pub fn refPath(self: Store, ref: Ref, buf: *[224]u8) !Str {
        const path = try ref.path(buf);
        const slash = std.mem.findScalar(u8, path, '+') orelse return path;
        if (ref.pinned() or std.mem.findScalar(u8, path, '~') != null) return path;
        buf[slash] = '@';
        self.dir.access(self.io, path, .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            buf[slash] = '+';
        };
        return path;
    }

    pub fn resolve(self: Store, name: Str) !Digest {
        return self.resolveWithAge(name, null);
    }

    // The reference is replaced atomically. Read its digest and tag age
    // from one descriptor so a simultaneous refresh cannot mix generations.
    pub fn resolveWithAge(self: Store, name: Str, age: ?*?u64) !Digest {
        if (age) |out| out.* = null;
        if (std.mem.startsWith(u8, name, "sha256:")) return @import("catalog.zig").byId(self, name);
        const ref = try Ref.parseName(name);
        var buf: [224]u8 = undefined;
        const path = try self.refPath(ref, &buf);
        return self.readRefWithAge(path, age) catch |err| {
            if (err == error.FileNotFound and ref.pinned())
                return @import("catalog.zig").byManifest(self, ref);
            if (err == error.FileNotFound and name.len >= 12 and name.len <= 64)
                return @import("catalog.zig").byId(self, name);
            return err;
        };
    }

    pub fn readRef(self: Store, path: Str) !Digest {
        return self.readRefWithAge(path, null);
    }

    fn readRefWithAge(self: Store, path: Str, age: ?*?u64) !Digest {
        const file = try self.dir.openFile(self.io, path, .{ .follow_symlinks = false });
        defer file.close(self.io);
        var raw: [72]u8 = undefined;
        const digest = try key(raw[0..try file.readPositionalAll(self.io, &raw, 0)]);
        if (age) |out| {
            const tagged = (try file.stat(self.io)).mtime.nanoseconds;
            const now = Io.Clock.real.now(self.io).nanoseconds;
            out.* = if (now < tagged) null else std.math.cast(u64, now -| tagged);
        }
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
        try self.verify(&Offline{}, manifest, arena, builder);
    }

    // One owner per unpinned base. Only publish after every diff ID passes.
    pub fn prepare(
        self: Store,
        dir: Io.Dir,
        digest: Digest,
        cache: *Prepared,
    ) !void {
        if (cache.matches(digest)) return;
        const path = launch.archives[cache.index];
        var output = try dir.createFileAtomic(self.io, path, .{
            .replace = cache.digest != null,
            .permissions = .fromMode(0o400),
        });
        defer output.deinit(self.io);
        var builder = launch.Builder{
            .io = self.io,
            .output = .{ .file = output.file },
            .archive_only = true,
            .remaining = self.budget.archive,
            .layer_max = self.budget.layer,
        };
        const start = Io.Clock.awake.now(self.io);
        try self.build(digest, &builder);
        if (cache.digest != null) try output.replace(self.io) else try output.link(self.io);
        cache.digest = digest;
        const elapsed = start.durationTo(Io.Clock.awake.now(self.io));
        std.log.info("prepared base slot={d} tar_bytes={d} ns={d}", .{
            cache.index + 1, self.budget.archive - builder.remaining, elapsed.toNanoseconds(),
        });
    }

    pub fn stage(self: Store, dir: Io.Dir, name: Str, cmd: []const Str) !void {
        return self.stageMounted(dir, name, .{ .cmd = cmd }, &.{}, .{}, "", "", 0, null);
    }

    pub fn stageMounted(
        self: Store,
        dir: Io.Dir,
        name: Str,
        process: launch.Overrides,
        mounts: []const @import("../container/mount.zig").Named,
        limits: launch.Limits,
        cwd: Str,
        service_name: Str,
        slot_index: u16,
        prepared: ?*Prepared,
    ) !void {
        const digest = try self.resolve(name);
        if (process.expected_manifest) |expected| {
            if (!eq(&digest, &expected)) return error.ImageChanged;
        }
        if (prepared) |cache| {
            if (!cache.matches(digest)) return error.UnpreparedImage;
        }
        const path = launch.paths[slot_index];
        const options: Io.Dir.CreateFileAtomicOptions = .{ .replace = false, .permissions = .fromMode(0o600) };
        const capture = prepared != null and process.startup != null;
        // SAFETY: Builder.start fills the complete record before publishing len.
        var record = launch.Serialized{ .bytes = undefined };
        var output: ?Io.File.Atomic = if (capture) null else try dir.createFileAtomic(self.io, path, options);
        defer if (output) |*file| file.deinit(self.io);
        var builder = launch.Builder{
            .io = self.io,
            .output = if (output) |file| .{ .file = file.file } else .{ .prepared = &record },
            .overrides = process,
            .remaining = self.budget.archive,
            .layer_max = self.budget.layer,
            .base = if (prepared) |base| .{
                .index = base.index,
                .manifest = &digest,
                .diff_ids = &.{},
                .overlay = base.overlay,
            } else null,
            .mounts = mounts,
            .limits = limits,
            .cwd = cwd,
            .service_name = service_name,
        };
        try self.build(digest, &builder);
        if (capture) {
            const runtime = @import("../container/runtime_secrets.zig");
            const settings = record.bytes[launch.settings_offset..record.len];
            if (settings.len <= runtime.maximum) {
                std.debug.assert(process.startup.?.* == null);
                const packet = try std.heap.page_allocator.create(runtime.Packet);
                @memcpy(packet.bytes[0..settings.len], settings);
                packet.len = settings.len;
                process.startup.?.* = packet;
                return;
            }
            // Larger settings keep the exact WICKIMG2 record, without a
            // second pass through image validation or override resolution.
            output = try dir.createFileAtomic(self.io, path, options);
            try output.?.file.writeStreamingAll(self.io, record.bytes[0..record.len]);
        }
        try output.?.link(self.io);
    }

    pub fn pull(self: Store, ref: Ref, source: anytype) !Digest {
        try ref.validate();
        const scratch = try self.allocator.alloc(u8, scratch_max);
        defer self.allocator.free(scratch);
        var fixed = std.heap.FixedBufferAllocator.init(scratch);
        const arena = fixed.allocator();
        const root = try arena.alloc(u8, metadata_max);
        const n = try source.get(.manifests, ref.tag, root);
        const root_hash = hash(root[0..n]);
        if (ref.pinned() and !eq(&root_hash, ref.tag[7..])) return error.DigestMismatch;
        const info = try parse(
            struct { manifests: ?[]const Descriptor = null, schemaVersion: u32 },
            arena,
            root[0..n],
        );
        var selected = root_hash;
        var data: Str = root[0..n];
        var owned: ?[]u8 = null;
        defer if (owned) |bytes| self.allocator.free(bytes);
        if (info.manifests) |entries| {
            const descriptor = try select(.{
                .schemaVersion = info.schemaVersion,
                .manifests = entries,
            });
            selected = try key(descriptor.digest);
            owned = try self.obtain(source, descriptor, .manifest);
            data = owned.?[0..descriptor.size];
        } else try self.put(root[0..n]);
        const manifest = try parse(Manifest, arena, data);
        try self.verify(source, manifest, arena, null);
        // The reference is the only commit point. Failed refreshes leave it untouched.
        // Successful registry validation resets the refresh window even
        // when the manifest is unchanged. Failed pulls never reach this point.
        try self.bindRef(ref, selected, true);
        return selected;
    }

    pub fn bind(self: Store, ref: Ref, digest: Digest) !void {
        try self.bindRef(ref, digest, false);
    }

    fn bindRef(self: Store, ref: Ref, digest: Digest, refresh: bool) !void {
        var path: [224]u8 = undefined;
        const name = try self.refPath(ref, &path);
        const previous = self.readRef(name) catch |err| switch (err) {
            error.FileNotFound, error.InvalidDigest => null,
            else => return err,
        };
        if (previous) |old| {
            if (!refresh and eq(&old, &digest)) return;
        } else try @import("catalog.zig").checkCapacity(self, 1);
        try self.publish(name, &("sha256:".* ++ digest));
    }

    pub const Binding = struct { ref: Ref, digest: Digest };

    // Stage all names before the first rename. Only one writer holds the
    // store. A failed rename restores already changed names in reverse order.
    pub fn bindTags(self: Store, arena: Allocator, bindings: []const Binding) !void {
        if (bindings.len == 0 or bindings.len > 32) return error.InvalidTagCount;
        if (bindings.len == 1) return self.bind(bindings[0].ref, bindings[0].digest);
        const Change = struct {
            path: Str,
            old: ?Digest,
            digest: Digest,
            file: Io.File.Atomic = undefined,
        };
        const changes = try arena.alloc(Change, bindings.len);
        var count: usize = 0;
        var added: usize = 0;
        for (bindings) |binding| {
            var buf: [224]u8 = undefined;
            const path = try self.refPath(binding.ref, &buf);
            const old = self.readRef(path) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (old) |previous| {
                if (eq(&previous, &binding.digest)) continue;
            } else added += 1;
            changes[count] = .{ .path = try arena.dupe(u8, path), .old = old, .digest = binding.digest };
            count += 1;
        }
        try @import("catalog.zig").checkCapacity(self, added);
        var staged: usize = 0;
        defer for (changes[0..staged]) |*change| change.file.deinit(self.io);
        for (changes[0..count]) |*change| {
            change.file = try self.dir.createFileAtomic(self.io, change.path, .{
                .replace = true,
                .permissions = .fromMode(0o600),
            });
            staged += 1;
            try change.file.file.writeStreamingAll(self.io, &("sha256:".* ++ change.digest));
        }
        var committed: usize = 0;
        errdefer while (committed > 0) {
            committed -= 1;
            const change = changes[committed];
            const restore = if (change.old) |old|
                self.publish(change.path, &("sha256:".* ++ old))
            else
                self.dir.deleteFile(self.io, change.path);
            restore catch |err| std.log.err("tag rollback failed: {s}", .{@errorName(err)});
        };
        for (changes[0..count]) |*change| {
            try change.file.replace(self.io);
            committed += 1;
        }
    }

    pub fn put(self: Store, data: Str) !void {
        try self.putVerified(hash(data), data);
    }

    pub fn putVerified(self: Store, digest: Digest, data: Str) !void {
        if (data.len == 0) return error.InvalidSize;
        for (digest) |ch| if (!std.ascii.isHex(ch)) return error.InvalidDigest;
        const file = self.dir.openFile(self.io, &digest, .{
            .follow_symlinks = false,
        }) catch |err| {
            if (err != error.FileNotFound) return err;
            return self.publish(&digest, data);
        };
        defer file.close(self.io);
        if (try file.length(self.io) != data.len) return error.CorruptCache;
        var map = try file.createMemoryMap(self.io, .{
            .len = data.len,
            .protection = .{ .read = true },
        });
        defer map.destroy(self.io);
        if (!eq(data, map.memory)) return error.CorruptCache;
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
    for ([_]Str{ "../etc", "a/b/c", "a//b", "/b", "a/", "a/..", "ghcr.io/x", "localhost/x", "a?x", "a@b", "" }) |name| {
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
    var builder = launch.Builder{ .io = t.io, .output = .{ .file = output.file }, .overrides = .{ .cmd = cmd } };
    try t.expectError(error.DiffMismatch, builder.append(Sample.layer, Sample.expected));
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, launch.path, &header));
}

test "layer inflation enforces the exact output budget and validates the gzip trailer" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "archive", .{});
    defer file.close(t.io);
    var builder = launch.Builder{ .io = t.io, .output = .{ .file = file }, .remaining = 1023 };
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
    try t.expectEqual(1032, (try file.stat(t.io)).size);
}

test "gzip input can consume a full window without output and must end at the last byte" {
    const t = std.testing;
    const digest = "5f70bf18a086007016e948b04aed3b82103a36bea41755b6cddfaf10ace3c6ef";
    const window = 128 * 1024;
    var data: [window + Sample.layer.len]u8 = @splat('x');
    // RFC 1952 §2.3.1 FCOMMENT. Keep the deflate payload and trailer intact.
    @memcpy(data[0..10], Sample.layer[0..10]);
    data[3] = 0x10;
    const body = Sample.layer[10..];
    for ([_]usize{ data.len, window }) |end| {
        const start = end - body.len;
        data[start - 1] = 0;
        @memcpy(data[start..end], body);
        try t.expectEqual(1024, try launch.inflateLayer(data[0..end], digest, 1024, null));
        try t.expectError(error.InvalidGzip, launch.inflateLayer(data[0 .. end - 1], digest, 1024, null));
    }
    try t.expectError(error.InvalidGzip, launch.inflateLayer(data[0 .. window + 1], digest, 1024, null));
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
    var buf: [launch.settings_max + 16]u8 = undefined;
    const data = try tmp.dir.readFile(t.io, launch.path, &buf);
    try t.expectEqualStrings(launch.magic, data[0..8]);
    try t.expectEqual(data.len - 16, std.mem.readInt(u64, data[8..16], .little));
}

test "prepared launch packets match staged settings and fall back at the PIPE bound" {
    const t = std.testing;
    const runtime = @import("../container/runtime_secrets.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var sample = Sample{};
    const digest = try store.pull(.{ .name = "example", .tag = "latest" }, &sample);
    var cache = Prepared{};
    try store.prepare(tmp.dir, digest, &cache);
    var pending: ?*runtime.Packet = null;
    defer if (pending) |packet| packet.destroy();
    var process = launch.Overrides{ .cmd = &.{"true"} };
    try store.stageMounted(tmp.dir, "example", process, &.{}, .{}, "", "", 0, &cache);
    var buffer: launch.LaunchPrefix = undefined;
    const file = try tmp.dir.readFile(t.io, launch.path, &buffer);
    process.startup = &pending;
    try store.stageMounted(tmp.dir, "example", process, &.{}, .{}, "", "", 1, &cache);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, launch.paths[1], .{}));
    try t.expectEqualSlices(u8, file[launch.settings_offset..], pending.?.bytes[0..pending.?.len]);
    pending.?.destroy();
    pending = null;

    const padding: [runtime.maximum]u8 = @splat('x');
    const large = "X=" ++ padding;
    process.env = &.{large};
    try store.stageMounted(tmp.dir, "example", process, &.{}, .{}, "", "", 1, &cache);
    try t.expect(pending == null);
    const fallback = try tmp.dir.readFile(t.io, launch.paths[1], &buffer);
    try t.expectEqualStrings(launch.magic, fallback[0..launch.magic.len]);
    try t.expect(std.mem.indexOf(u8, fallback[launch.settings_offset..], large) != null);
}

test "failed base replacements preserve a verified archive" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var sample = Sample{};
    const digest = try store.pull(.{ .name = "example", .tag = "latest" }, &sample);
    var cache = Prepared{};
    try store.prepare(tmp.dir, digest, &cache);
    try t.expect(cache.matches(digest));
    var header: [8]u8 = undefined;
    _ = try tmp.dir.readFile(t.io, launch.archive, &header);
    try t.expectEqual(1024, std.mem.readInt(u64, &header, .little));
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, launch.archives[1], &header));

    const other = Sample.manifest ++ " ";
    try store.publish(&hash(other), other);
    try store.publish(&hash(Sample.layer), "damaged");
    try t.expectError(error.CorruptCache, store.prepare(tmp.dir, hash(other), &cache));
    try t.expect(cache.matches(digest));
    try store.prepare(tmp.dir, digest, &cache);
    try store.publish(&hash(Sample.layer), Sample.layer);
    try store.prepare(tmp.dir, hash(other), &cache);
    try t.expect(!cache.matches(digest));
    try t.expectError(error.UnpreparedImage, store.stageMounted(
        tmp.dir,
        "example",
        .{ .cmd = &.{"true"} },
        &.{},
        .{},
        "",
        "",
        0,
        &cache,
    ));
    cache.clear(t.io, tmp.dir);
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, launch.archive, &header));
}

test "hub aliases share immutable content and digest lookup is repository scoped" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var sample = Sample{};
    const ref = try Ref.parseName("docker.io/library/alpine");
    const digest = try store.pull(ref, &sample);
    const alias = try Ref.parseName("docker.io/team/app:dev");
    try store.bind(alias, digest);
    try t.expectEqual(digest, try store.resolve("team/app:dev"));
    try t.expectError(error.FileNotFound, store.resolve("team/app:Dev"));
    try store.bind(try Ref.parseName("team/app:Dev"), digest);
    try t.expectEqual(digest, try store.resolve("team/app:Dev"));
    try t.expectEqual(digest, try store.resolve("alpine@sha256:" ++ Sample.expected));
    try t.expectError(error.FileNotFound, store.resolve("other@sha256:" ++ Sample.expected));
    try t.expectEqual(digest, try store.resolve("4c7ac54147d7"));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "ref-team", .{}));
    for ([_]Str{
        "../escape",
        "a//b",
        "example.com/foo",
        "localhost/foo",
        "x:y:z",
        "a/../b",
        "docker.io/library/foo/bar",
        "a@sha256:123",
    }) |bad| {
        try t.expectError(error.InvalidReference, Ref.parseName(bad));
    }
}

test "load verifies a saved archive before replacing an existing tag" {
    const t = std.testing;
    var src = t.tmpDir(.{});
    defer src.cleanup();
    var dst = t.tmpDir(.{});
    defer dst.cleanup();
    const from = Store{ .io = t.io, .allocator = t.allocator, .dir = src.dir };
    const to = Store{ .io = t.io, .allocator = t.allocator, .dir = dst.dir };
    var sample = Sample{};
    const ref = try Ref.parseName("team/demo:latest");
    _ = try from.pull(ref, &sample);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: [16384]u8 = undefined;
    var writer = Io.Writer.fixed(&bytes);
    const archive = @import("archive.zig");
    try archive.save(from, a, &.{"team/demo:latest"}, &writer);
    const data = writer.buffered();
    try t.expectEqualStrings("team/demo:latest", (try archive.load(to, a, data))[0]);
    try to.stage(dst.dir, "team/demo", &.{"true"});
    const before = try to.resolve("team/demo");
    const pos = std.mem.find(u8, data, Sample.layer).?;
    bytes[pos] ^= 1;
    try t.expectError(error.DigestMismatch, archive.load(to, a, data));
    try t.expectError(error.InvalidArchive, archive.load(to, a, data[0 .. data.len - 1]));
    try t.expectEqual(before, try to.resolve("team/demo"));
}

test "multi-image save deduplicates blobs and load validates every record before binding" {
    const t = std.testing;
    var src = t.tmpDir(.{});
    defer src.cleanup();
    var dst = t.tmpDir(.{});
    defer dst.cleanup();
    const from = Store{ .io = t.io, .allocator = t.allocator, .dir = src.dir };
    const to = Store{ .io = t.io, .allocator = t.allocator, .dir = dst.dir };
    var sample = Sample{};
    const first = try from.pull(try Ref.parseName("base:latest"), &sample);
    try from.bind(try Ref.parseName("demo:one"), first);
    try from.bind(try Ref.parseName("demo:alias"), first);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const archive = @import("archive.zig");
    const catalog = @import("catalog.zig");
    const other_config = Sample.config[0 .. Sample.config.len - 1] ++
        ",\"config\":{\"Cmd\":[\"other\"]}}";
    try from.put(other_config);
    var manifest = try catalog.manifest(from, a, first);
    manifest.config = try archive.descriptor(
        a,
        other_config,
        hash(other_config),
        manifest.config.mediaType,
    );
    const raw = try std.json.Stringify.valueAlloc(a, manifest, .{ .emit_null_optional_fields = false });
    const second = hash(raw);
    try from.put(raw);
    try from.bind(try Ref.parseName("demo:two"), second);
    var bytes: [16384]u8 = undefined;
    var writer = Io.Writer.fixed(&bytes);
    try archive.save(from, a, &.{ "demo", "demo:one" }, &writer);
    const data = writer.buffered();
    const files = try archive.indexTar(a, data);
    try t.expectEqual(@as(usize, 4), files.count());
    const offset = std.mem.find(u8, data, other_config).?;
    bytes[offset] ^= 1;
    try to.bind(try Ref.parseName("demo:alias"), second);
    try t.expectError(error.DigestMismatch, archive.load(to, a, data));
    try t.expectEqual(second, try to.resolve("demo:alias"));
    try t.expectError(error.FileNotFound, to.resolve("demo:one"));
    bytes[offset] ^= 1;
    try t.expectEqual(@as(usize, 3), (try archive.load(to, a, data)).len);
    try t.expectEqual(first, try to.resolve("demo:one"));
    try t.expectEqual(first, try to.resolve("demo:alias"));
    try t.expectEqual(second, try to.resolve("demo:two"));
}

test "Docker Hub canonical names have distinct flat references" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var sample = Sample{};
    const ref = try Ref.parseName("docker.io/networkstatic/iperf3");
    try t.expectEqualStrings("", ref.prefix());
    const digest = try store.pull(ref, &sample);
    try t.expectEqual(digest, try store.resolve("networkstatic/iperf3:latest"));
    try t.expectEqual(digest, try store.resolve("docker.io/networkstatic/iperf3"));
    try t.expectError(error.FileNotFound, store.resolve("iperf3"));
    try t.expectError(error.FileNotFound, store.resolve("other/iperf3"));
    var path: [210]u8 = undefined;
    try t.expectEqualStrings("ref-networkstatic+iperf3@latest", try ref.path(&path));
    const official = try Ref.parseName("docker.io/library/alpine");
    try t.expectEqualStrings("library/", official.prefix());
    try t.expectEqualStrings("ref-alpine@latest", try official.path(&path));
    for ([_]Str{
        "a/b/c",           "a/...x",           "a/.b",                      "a/b.",                    "a/b:tag/part",                   "a/B",
        "a/b@sha256:1234", "localhost:5000/x", "docker.io/library/other/x", &@as([97]u8, @splat('a')), "a:" ++ @as([97]u8, @splat('t')),
    }) |invalid| try t.expectError(error.InvalidReference, Ref.parseName(invalid));
}

test "existing namespace keys survive catalog lookup and refresh" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    const legacy = "ref-team@app@dev";
    try store.publish(legacy, "sha256:" ++ Sample.expected);
    try t.expectEqualStrings(Sample.expected, &try store.resolve("team/app:dev"));
    const replacement = hash("replacement");
    try store.bind(try Ref.parseName("team/app:dev"), replacement);
    try t.expectEqual(replacement, try store.readRef(legacy));
    try t.expectEqual(replacement, try store.resolve(&("team/app@sha256:".* ++ replacement)));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "ref-team+app@dev", .{}));
}

test "stored layers can exceed four GiB" {
    const t = std.testing;
    var layers: [3]Descriptor = @splat(.{ .mediaType = "", .digest = "", .size = 0x1_0000_0200 });
    try checkLayers(&layers);
    layers[0].size = std.math.maxInt(usize);
    try t.expectError(error.StoredLayerTooLarge, checkLayers(&layers));
    layers[0].size = 0;
    try t.expectError(error.InvalidSize, checkLayers(&layers));
}

test "tag age resets on successful unchanged pull and survives failed revalidation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    const ref = try Ref.parseName("alpine");
    var sample = Sample{};
    const expected = try store.pull(ref, &sample);
    var path: [224]u8 = @splat(0);
    const file = try tmp.dir.openFile(t.io, try store.refPath(ref, &path), .{ .mode = .read_write });
    defer file.close(t.io);
    const past = Io.Clock.real.now(t.io).nanoseconds - 2 * std.time.ns_per_day;
    try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = past } } });
    var age: ?u64 = null;
    try t.expectError(error.MissingBlob, store.pull(ref, &Store.Offline{}));
    try t.expectEqual(expected, try store.resolveWithAge("alpine", &age));
    try t.expect(age.? > std.time.ns_per_day);
    sample = .{};
    _ = try store.pull(ref, &sample);
    try t.expectEqual(expected, try store.resolveWithAge("alpine", &age));
    try t.expect(age.? < std.time.ns_per_day);
}
