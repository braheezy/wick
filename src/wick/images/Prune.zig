// Docker Engine v1.52 ImagePrune and ImageDelete. Snapshot pins on the lifecycle owner.
// The worker builds the complete deletion plan before unlinking any name.
// Only the owner invalidates prepared slots, after joining the worker.
const Prune = @This();
const Scope = @import("../compose/image_scope.zig");
const std = @import("std");
const Server = @import("../server.zig");
const image = @import("image.zig");
const catalog = @import("catalog.zig");
const slots = @import("../transport/slots.zig");
const Str = []const u8;
const Digest = image.Digest;
const Allocator = std.mem.Allocator;
const Store = image.Store;
const max_files = 32768;
pub const usage_path = "/wick/images/usage";
const Mode = enum { usage, dangling, all };
const Budget = struct {
    bytes: usize,
    scratch_bytes: usize,
    candidates: usize,

    const small: Budget = .{
        .bytes = 512 * 1024,
        .scratch_bytes = 128 * 1024,
        .candidates = 1024,
    };
    const full: Budget = .{
        .bytes = 20 * 1024 * 1024,
        .scratch_bytes = 8 * 1024 * 1024,
        .candidates = max_files,
    };
};

const Base = struct {
    owner: *image.Prepared,
    digest: Digest,
    index: u8,
    pinned: bool,
    removed: bool = false,
};

scope: ?Scope = null,
remove_name: ?Str = null,
expected_config: ?Digest = null,
filter: @import("../engine/prune.zig").Filter = .{},
bases: [slots.base_max]Base = undefined,
count: usize = 0,
reply: ?[]u8 = null,
status: Str = "500 Internal Server Error",
message: Str = "{\"message\":\"image reclamation failed, check the store and retry\"}",
stage: ?std.Io.Dir = null,
cancelled: std.atomic.Value(bool) = .init(false),

pub fn matches(req: Server.Request) bool {
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, Scope.route)) return true;
    if (std.mem.eql(u8, req.method, "DELETE")) return std.mem.startsWith(u8, req.path, "/images/");
    return (std.mem.eql(u8, req.method, "POST") and
        std.mem.eql(u8, std.mem.sliceTo(req.path, '?'), "/images/prune")) or
        (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, usage_path));
}

pub fn capture(self: *Prune, server: *Server) !void {
    self.* = .{ .stage = server.image_stage };
    const records = if (server.pool) |pool| pool.all() else &[_]*Server{server};
    const bases = if (server.pool) |pool| pool.bases[0..@min(records.len, slots.base_max)] else (&server.prepared)[0..1];
    var pinned: [slots.base_max]bool = @splat(false);
    for (records) |record| {
        if (record.preparation != null) return error.PreparationBusy;
        if (record.state == .empty) continue;
        if (record.imageBase().digest == null) return error.MissingBase;
        pinned[record.base_index] = true;
    }
    for (bases, 0..) |*base, i| {
        const digest = base.digest orelse continue;
        self.bases[self.count] = .{
            .owner = base,
            .digest = digest,
            .index = base.index,
            .pinned = pinned[i],
        };
        self.count += 1;
    }
}

pub fn finish(self: *Prune) void {
    for (self.bases[0..self.count]) |base| {
        if (!base.removed) continue;
        std.debug.assert(!base.pinned);
        std.debug.assert(base.owner.matches(base.digest));
        base.owner.digest = null;
    }
}

fn mode(self: *Prune, req: Server.Request, now: i96) !Mode {
    if (std.mem.eql(u8, req.path, Scope.route)) {
        if (self.scope == null or !std.mem.eql(u8, req.method, "POST")) return error.UnsupportedFilter;
        return .dangling;
    }
    if (req.body.len != 0) return error.UnsupportedFilter;
    if (std.mem.eql(u8, req.method, "DELETE")) {
        const name = std.mem.sliceTo(req.path["/images/".len..], '?');
        if (name.len == 0) return error.InvalidReference;
        const suffix = req.path["/images/".len + name.len ..];
        if (std.mem.cutPrefix(u8, suffix, Scope.guard)) |id| self.expected_config = try image.key(id);
        self.remove_name = name;
        return .dangling;
    }
    if (std.mem.eql(u8, req.path, usage_path)) return .usage;
    self.filter = try @import("../engine/prune.zig").parse(req, .images, now);
    return if (self.filter.all) .all else .dangling;
}

fn recent(self: *const Prune, store: Store, arena: Allocator, config: Digest) !bool {
    if (self.filter.until_ns == null) return false;
    const raw = try catalog.metadata(store, arena, config);
    const info = try std.json.parseFromSliceLeaky(struct { created: ?Str = null }, arena, raw, .{ .ignore_unknown_fields = true });
    const seconds: i96 = catalog.created(info.created);
    return seconds == 0 or seconds >= @divFloor(self.filter.until_ns.?, std.time.ns_per_s);
}

const Usage = struct {
    StoreBytes: u64 = 0,
    ArchiveBytes: u64 = 0,
    DanglingBytes: u64 = 0,
    UnusedBytes: u64 = 0,
    References: usize = 0,
    UnusedReferences: usize = 0,

    fn add(self: *Usage, size: u64, reach: Reach) !void {
        if (reach == .orphan) self.DanglingBytes = try std.math.add(u64, self.DanglingBytes, size);
        if (reach != .pinned) self.UnusedBytes = try std.math.add(u64, self.UnusedBytes, size);
    }
};
const Reach = enum(u8) { orphan, named, pinned };
const Marks = std.AutoHashMapUnmanaged(Digest, Reach);
const Removed = struct { Untagged: Str };
const Plan = struct {
    deleted: ?Digest = null,
    reclaimed: u64 = 0,
    usage: Usage = .{},
    tags: []Removed,
    blobs: []Digest,
    archive: [slots.base_max]bool = @splat(false),
};

fn mark(marks: *Marks, digest: Digest, reach: Reach) void {
    const entry = marks.getOrPutAssumeCapacity(digest);
    if (!entry.found_existing or reach == .pinned) entry.value_ptr.* = reach;
}

// Visit pinned manifests first. Deduplicate aliases independently of content
// marks because a blob in one image can itself be another image's manifest.
fn visit(self: *const Prune, store: Store, scratch: []u8, marks: *Marks, root: Digest, reach: Reach) !void {
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const m = try catalog.manifest(store, fixed.allocator(), root);
    const config = try image.key(m.config.digest);
    // Docker IDs are config digests. A different encoding of an active
    // image (for example a raw Docker load) must retain its aliases too.
    const keep: Reach = if (reach == .pinned or marks.get(config) == .pinned or try self.recent(store, fixed.allocator(), config)) .pinned else reach;
    mark(marks, root, keep);
    mark(marks, config, keep);
    for (m.layers) |layer| mark(marks, try image.key(layer.digest), keep);
}

fn check(self: *Prune) !void {
    if (self.cancelled.load(.monotonic)) return error.Cancelled;
}

fn blobName(name: Str) ?Digest {
    if (name.len != 64) return null;
    for (name) |ch| if (!std.ascii.isDigit(ch) and (ch < 'a' or ch > 'f')) return null;
    return name[0..64].*;
}

// An unreachable file has no trusted descriptor. Confirm ownership by
// hashing only deletion candidates, using fixed space and no mapped writes.
fn owned(self: *Prune, store: Store, digest: Digest, size: u64) !bool {
    const file = try store.dir.openFile(store.io, &digest, .{ .follow_symlinks = false });
    defer file.close(store.io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < size) {
        try self.check();
        const chunk = buffer[0..@min(size - offset, buffer.len)];
        if (try file.readPositionalAll(store.io, chunk, offset) != chunk.len)
            return error.StoreChanged;
        hash.update(chunk);
        offset += chunk.len;
    }
    return std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), &digest);
}

const Removal = struct {
    index: usize,
    by_id: bool,

    fn select(store: Store, refs: []const catalog.Entry, name: Str) !Removal {
        // An exact tag wins over a hexadecimal image ID prefix.
        if (!std.mem.startsWith(u8, name, "sha256:")) {
            var buf: [224]u8 = undefined;
            const label = try (try image.Ref.parseName(name)).label(&buf);
            for (refs, 0..) |ref, i| {
                if (std.mem.eql(u8, label, ref.label)) return .{ .index = i, .by_id = false };
            }
        }
        const digest = catalog.byId(store, name) catch |err| {
            if (err == error.FileNotFound) return error.NoSuchImage;
            return err;
        };
        for (refs, 0..) |ref, i| {
            if (std.mem.eql(u8, &ref.digest, &digest)) return .{ .index = i, .by_id = true };
        }
        return error.NoSuchImage;
    }
};

// Only consider the removed manifest's closure. Previously dangling data
// belongs to a separate prune, even when it shares the same store.
fn removalPlan(self: *Prune, store: Store, scratch: []u8, marks: *const Marks, target: Digest, by_id: bool, result: *Plan) !void {
    if (marks.get(target)) |reach| {
        if (reach == .pinned) {
            for (self.bases[0..self.count]) |base| {
                if (base.pinned and std.mem.eql(u8, &base.digest, &target)) return error.ImageInUse;
            }
        }
        result.blobs = result.blobs[0..0];
        return;
    }
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const manifest = try catalog.manifest(store, fixed.allocator(), target);
    const config = try image.key(manifest.config.digest);
    if (by_id and marks.contains(config)) return error.MultipleTags;
    var candidates: [image.layers_max + 2]Digest = undefined;
    candidates[0] = target;
    candidates[1] = config;
    for (manifest.layers, 2..) |layer, i| candidates[i] = try image.key(layer.digest);
    var count: usize = 0;
    for (candidates[0 .. manifest.layers.len + 2]) |digest| {
        if (marks.contains(digest)) continue;
        for (result.blobs[0..count]) |prior| {
            if (std.mem.eql(u8, &prior, &digest)) break;
        } else {
            if (try self.collectBlob(store, digest, result)) {
                result.blobs[count] = digest;
                count += 1;
            }
        }
    }
    result.blobs = result.blobs[0..count];
    if (!marks.contains(config)) result.deleted = config;
    try self.planArchives(store, marks, .dangling, result, target);
}

fn collectBlob(self: *Prune, store: Store, digest: Digest, result: *Plan) !bool {
    const stat = store.dir.statFile(store.io, &digest, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };
    if (stat.kind != .file or stat.nlink != 1 or stat.size == 0 or stat.size > image.layer_max) return false;
    if (!try self.owned(store, digest, stat.size)) return false;
    result.reclaimed = try std.math.add(u64, result.reclaimed, stat.size);
    return true;
}

fn plan(self: *Prune, store: Store, arena: Allocator, action: Mode, budget: Budget) !Plan {
    const refs = try catalog.entries(store, arena);
    var result = Plan{
        .tags = try arena.alloc(Removed, refs.len),
        .blobs = try arena.alloc(Digest, budget.candidates),
    };
    result.usage.References = refs.len;
    var marks: Marks = .empty;
    var seen: std.AutoHashMapUnmanaged(Digest, void) = .empty;
    const roots: u32 = @intCast(refs.len + self.count);
    try marks.ensureTotalCapacity(arena, roots * (image.layers_max + 2));
    try seen.ensureTotalCapacity(arena, roots);
    const scratch = try arena.alloc(u8, budget.scratch_bytes);
    for (self.bases[0..self.count]) |base| {
        if (!base.pinned or seen.contains(base.digest)) continue;
        try self.check();
        try self.visit(store, scratch, &marks, base.digest, .pinned);
        seen.putAssumeCapacity(base.digest, {});
    }
    const removal = if (self.remove_name) |name| try Removal.select(store, refs, name) else null;
    var tags: usize = 0;
    for (refs, 0..) |ref, i| {
        if (removal) |selected| {
            if (i == selected.index) continue;
        }
        try self.check();
        if (!seen.contains(ref.digest)) {
            try self.visit(store, scratch, &marks, ref.digest, .named);
            seen.putAssumeCapacity(ref.digest, {});
        }
        if (marks.get(ref.digest) == .pinned) continue;
        result.usage.UnusedReferences += 1;
        if (action == .all) {
            result.tags[tags] = .{ .Untagged = ref.label };
            tags += 1;
        }
    }
    if (removal) |selected| {
        const ref = refs[selected.index];
        // Label-discovered tags may have been replaced while containers
        // were stopping. Compare the config ID inside the serialized scan.
        if (self.expected_config) |expected| {
            var fixed = std.heap.FixedBufferAllocator.init(scratch);
            const m = try catalog.manifest(store, fixed.allocator(), ref.digest);
            const actual = try image.key(m.config.digest);
            if (!std.mem.eql(u8, &actual, &expected)) return error.TagChanged;
        }
        result.tags[0] = .{ .Untagged = ref.label };
        result.tags = result.tags[0..1];
        for (refs, 0..) |alias, i| {
            if (i == selected.index or !std.mem.eql(u8, &alias.digest, &ref.digest)) continue;
            if (selected.by_id) return error.MultipleTags;
            result.blobs = result.blobs[0..0];
            return result;
        }
        try self.removalPlan(store, scratch, &marks, ref.digest, selected.by_id, &result);
        return result;
    }
    result.tags = result.tags[0..tags];
    if (self.scope) |scope| {
        try self.projectBlobs(store, arena, scratch, &marks, scope, &result);
        return result;
    }
    try self.planBlobs(store, &marks, action, &result);
    try self.planArchives(store, &marks, action, &result, null);
    return result;
}

// A project prune only follows verified, unreferenced image manifests.
// Preserve shared content even for another project's untagged images.
const Candidates = std.AutoHashMapUnmanaged(Digest, bool);

fn consider(a: Allocator, entries: *Candidates, digest: Digest, selected: bool) !void {
    const entry = try entries.getOrPut(a, digest);
    if (!entry.found_existing or !selected) entry.value_ptr.* = selected;
}

fn belongs(store: Store, a: Allocator, scope: Scope, digest: Digest) !bool {
    const bytes = catalog.metadata(store, a, digest) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    const Info = struct { config: ?struct { Labels: std.json.Value = .null } = null };
    const info = std.json.parseFromSliceLeaky(Info, a, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    return scope.matches((info.config orelse return false).Labels);
}

fn projectBlobs(self: *Prune, store: Store, arena: Allocator, scratch: []u8, marks: *const Marks, scope: Scope, result: *Plan) !void {
    var candidates: Candidates = .empty;
    const dir = try store.dir.openDir(store.io, ".", .{ .iterate = true });
    defer dir.close(store.io);
    var it = dir.iterate();
    for (0..max_files) |_| {
        try self.check();
        const item = try it.next(store.io) orelse break;
        if (item.kind != .file) continue;
        const digest = blobName(item.name) orelse continue;
        if (marks.contains(digest)) continue;
        var fixed = std.heap.FixedBufferAllocator.init(scratch);
        const a = fixed.allocator();
        const bytes = catalog.metadata(store, a, digest) catch |err| switch (err) {
            error.InvalidSize, error.CorruptCache => continue,
            else => return err,
        };
        // The same directory holds config and layer blobs.
        const m = catalog.parseManifest(a, bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        const config = try image.key(m.config.digest);
        const selected = try belongs(store, a, scope, config);
        try consider(arena, &candidates, digest, selected);
        try consider(arena, &candidates, config, selected);
        for (m.layers) |layer| try consider(arena, &candidates, try image.key(layer.digest), selected);
    } else return error.TooManyFiles;
    var count: usize = 0;
    var entries = candidates.iterator();
    while (entries.next()) |entry| {
        try self.check();
        const digest = entry.key_ptr.*;
        if (!entry.value_ptr.* or marks.contains(digest)) continue;
        if (count == result.blobs.len) return error.OutOfMemory;
        if (!try self.collectBlob(store, digest, result)) continue;
        result.blobs[count] = digest;
        count += 1;
        for (self.bases[0..self.count]) |base| {
            if (std.mem.eql(u8, &base.digest, &digest)) try self.planArchives(store, marks, .dangling, result, digest);
        }
    }
    result.blobs = result.blobs[0..count];
}

fn planBlobs(self: *Prune, store: Store, marks: *const Marks, action: Mode, result: *Plan) !void {
    const dir = try store.dir.openDir(store.io, ".", .{ .iterate = true });
    defer dir.close(store.io);
    var it = dir.iterate();
    var blobs: usize = 0;
    for (0..max_files) |_| {
        try self.check();
        const item = try it.next(store.io) orelse break;
        if (item.kind != .file) continue;
        const digest = blobName(item.name) orelse continue;
        const stat = try dir.statFile(store.io, item.name, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.nlink != 1 or stat.size == 0 or stat.size > image.layer_max)
            continue;
        const reach = marks.get(digest) orelse .orphan;
        const candidate = (reach == .orphan and self.filter.accepts(stat.mtime.nanoseconds)) or (reach == .named and action == .all);
        if (candidate and !try self.owned(store, digest, stat.size)) continue;
        result.usage.StoreBytes = try std.math.add(u64, result.usage.StoreBytes, stat.size);
        try result.usage.add(stat.size, reach);
        if (candidate and action != .usage) {
            if (blobs == result.blobs.len) return error.OutOfMemory;
            result.blobs[blobs] = digest;
            result.reclaimed = try std.math.add(u64, result.reclaimed, stat.size);
            blobs += 1;
        }
    } else return error.TooManyImages;
    result.blobs = result.blobs[0..blobs];
}

fn planArchives(self: *Prune, store: Store, marks: *const Marks, action: Mode, result: *Plan, target: ?Digest) !void {
    if (self.stage) |stage| for (self.bases[0..self.count], 0..) |base, i| {
        if (target) |digest| {
            if (!std.mem.eql(u8, &digest, &base.digest)) continue;
        }
        const path = @import("../container/launch.zig").archives[base.index];
        const stat = try stage.statFile(store.io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.nlink != 1) return error.InvalidArchive;
        const reach = marks.get(base.digest) orelse .orphan;
        result.usage.ArchiveBytes = try std.math.add(u64, result.usage.ArchiveBytes, stat.size);
        try result.usage.add(stat.size, reach);
        result.archive[i] = (reach == .orphan and self.filter.accepts(stat.mtime.nanoseconds)) or (reach == .named and action == .all);
        if (result.archive[i]) result.reclaimed = try std.math.add(u64, result.reclaimed, stat.size);
    };
}

fn sweep(self: *Prune, store: Store, work: Plan) !void {
    // Remove names first. Any interrupted suffix is safe to reclaim on retry.
    for (work.tags) |tag| {
        try self.check();
        var buf: [224]u8 = undefined;
        const path = try store.refPath(try image.Ref.parseName(tag.Untagged), &buf);
        try store.dir.deleteFile(store.io, path);
    }
    for (self.bases[0..self.count], 0..) |*base, i| {
        if (!work.archive[i]) continue;
        try self.check();
        try self.stage.?.deleteFile(store.io, @import("../container/launch.zig").archives[base.index]);
        base.removed = true;
    }
    for (work.blobs) |digest| {
        try self.check();
        try store.dir.deleteFile(store.io, &digest);
    }
}

// Keep the response alive through join. A client receiving success can
// immediately issue another image request without racing the busy flag.
pub fn complete(self: *Prune, fd: i32) !void {
    self.finish();
    defer if (self.reply) |buffer| std.heap.page_allocator.free(buffer);
    if (fd >= 0) try Server.respond(fd, self.status, self.message);
}

pub fn run(self: *Prune, store: Store, req: Server.Request) void {
    self.execute(store, req) catch |err| switch (err) {
        error.TagChanged => self.fail("412 Precondition Failed", "tag changed"),
        error.NoSuchImage => self.fail("404 Not Found", "No such image"),
        error.ImageInUse => self.fail("409 Conflict", "image in use"),
        error.MultipleTags, error.AmbiguousId => self.fail("409 Conflict", "multiple tags or ambiguous image ID"),
        error.InvalidReference => self.fail("400 Bad Request", "invalid image reference"),
        else => std.log.warn("image reclamation: {s}", .{@errorName(err)}),
    };
}

fn fail(self: *Prune, status: Str, comptime message: Str) void {
    self.status = status;
    self.message = "{\"message\":\"" ++ message ++ "\"}";
}

fn removalReply(work: Plan, out: *std.Io.Writer) !void {
    // Docker's ImageDelete array plus Wick's logical byte count on the untag record.
    try out.writeByte('[');
    try std.json.Stringify.value(.{
        .Untagged = work.tags[0].Untagged,
        .SpaceReclaimed = work.reclaimed,
    }, .{}, out);
    if (work.deleted) |config| {
        try out.print(",{{\"Deleted\":\"sha256:{s}\"}}", .{&config});
    }
    try out.writeByte(']');
}

fn execute(self: *Prune, store: Store, req: Server.Request) !void {
    var parsed: ?std.json.Parsed(Scope) = null;
    defer if (parsed) |p| p.deinit();
    defer self.scope = null;
    if (std.mem.eql(u8, req.path, Scope.route)) {
        parsed = std.json.parseFromSlice(Scope, store.allocator, req.body, .{}) catch
            return self.fail("400 Bad Request", "invalid image scope");
        parsed.?.value.validate() catch return self.fail("400 Bad Request", "invalid image scope");
        self.scope = parsed.?.value;
    }
    // Retry only the read-only planning phase. A partial sweep never retries.
    var memory = try store.allocator.alloc(u8, Budget.small.bytes);
    defer store.allocator.free(memory);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    const arena = fixed.allocator();
    const action = self.mode(req, std.Io.Clock.real.now(store.io).nanoseconds) catch {
        self.status = "400 Bad Request";
        self.message = "{\"message\":\"unsupported prune filters\"}";
        return;
    };
    const work = self.plan(store, arena, action, Budget.small) catch |err| blk: {
        if (err != error.OutOfMemory) return err;
        const large = try store.allocator.alloc(u8, Budget.full.bytes);
        store.allocator.free(memory);
        memory = large;
        fixed = std.heap.FixedBufferAllocator.init(memory);
        break :blk try self.plan(store, fixed.allocator(), action, Budget.full);
    };
    const reply_bytes = 256 + work.tags.len * 224;
    const buffer = try std.heap.page_allocator.alloc(u8, reply_bytes);
    self.reply = buffer;
    var out = std.Io.Writer.fixed(buffer);
    if (action == .usage) {
        try std.json.Stringify.value(work.usage, .{}, &out);
    } else if (self.remove_name != null) {
        try removalReply(work, &out);
        try self.sweep(store, work);
    } else {
        try std.json.Stringify.value(.{
            .ImagesDeleted = work.tags,
            .SpaceReclaimed = work.reclaimed,
        }, .{}, &out);
        try self.sweep(store, work);
    }
    self.status = "200 OK";
    self.message = out.buffered();
}

// Two distinct configs share a layer. The names and manifests intentionally
// diverge when the running image's last reference moves to its replacement.
fn fixture(store: Store, config: Str) !Digest {
    const data = "shared layer";
    try store.put(data);
    try store.put(config);
    const m = image.Manifest{
        .schemaVersion = 2,
        .config = .{
            .mediaType = "application/vnd.oci.image.config.v1+json",
            .digest = &("sha256:".* ++ image.hash(config)),
            .size = config.len,
        },
        .layers = &.{.{
            .mediaType = "application/vnd.oci.image.layer.v1.tar",
            .digest = &("sha256:".* ++ image.hash(data)),
            .size = data.len,
        }},
    };
    const bytes = try std.json.Stringify.valueAlloc(store.allocator, m, .{});
    defer store.allocator.free(bytes);
    try store.put(bytes);
    return image.hash(bytes);
}

test "prune retains an untagged pinned base and shared blobs until final release" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    const store = Store{ .dir = dir.dir, .io = t.io, .allocator = t.allocator };
    const old = try fixture(store, "old");
    const new = try fixture(store, "new");
    const ref = try image.Ref.parseName("team/test:dev");
    try store.bind(ref, old);
    var server = Server{
        .listener = -1,
        .image_stage = stage.dir,
        .state = .exited,
        .prepared = .{ .digest = old },
    };
    try stage.dir.writeFile(t.io, .{ .sub_path = "wick-base", .data = "old base" });
    var job = Prune{};
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try job.capture(&server);
    const pinned = try job.plan(store, a, .all, Budget.small);
    try t.expectEqual(0, pinned.tags.len);
    try store.bind(ref, new);
    try store.bind(try image.Ref.parseName("alias"), new);
    const preview = try job.plan(store, a, .usage, Budget.small);
    try t.expectEqual(0, preview.usage.DanglingBytes);
    try t.expectEqual(2, preview.usage.UnusedReferences);
    const work = try job.plan(store, a, .all, Budget.small);
    try t.expectEqual(2, work.tags.len);
    try t.expectEqual(2, work.blobs.len);
    try job.sweep(store, work);
    job.finish();
    try t.expect(server.prepared.matches(old));
    try dir.dir.access(t.io, &old, .{});
    try dir.dir.access(t.io, &image.hash("shared layer"), .{});
    try t.expectError(error.FileNotFound, dir.dir.access(t.io, &new, .{}));
    server.state = .empty;
    try job.capture(&server);
    const cleanup = try job.plan(store, a, .dangling, Budget.small);
    try t.expectEqual(3, cleanup.blobs.len);
    try t.expectEqual(8, cleanup.usage.ArchiveBytes);
    try job.sweep(store, cleanup);
    job.finish();
    try t.expect(server.prepared.digest == null);
    try t.expectError(error.FileNotFound, stage.dir.access(t.io, "wick-base", .{}));
    try job.capture(&server);
    try t.expectEqual(0, (try job.plan(store, a, .all, Budget.small)).usage.StoreBytes);
}

test "corrupt roots abort before sweep, unknown files and links survive retry" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .dir = tmp.dir, .io = t.io, .allocator = t.allocator };
    try store.put("orphan");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ref-bad@latest", .data = "invalid" });
    const unknown = &@as(Digest, @splat('a'));
    const link = &@as(Digest, @splat('b'));
    try tmp.dir.writeFile(t.io, .{ .sub_path = unknown, .data = "different content" });
    try tmp.dir.symLink(t.io, unknown, link, .{});
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var job = Prune{};
    try t.expectError(error.InvalidDigest, job.plan(store, a, .all, Budget.small));
    try tmp.dir.access(t.io, &image.hash("orphan"), .{});
    try tmp.dir.deleteFile(t.io, "ref-bad@latest");
    const work = try job.plan(store, a, .dangling, Budget.small);
    try t.expectEqual(6, work.usage.DanglingBytes);
    job.cancelled.store(true, .monotonic);
    try t.expectError(error.Cancelled, job.sweep(store, work));
    job.cancelled.store(false, .monotonic);
    try job.sweep(store, work);
    try tmp.dir.access(t.io, unknown, .{});
    try tmp.dir.access(t.io, link, .{});
    try t.expectEqual(0, (try job.plan(store, a, .all, Budget.small)).usage.UnusedBytes);
}

test "a pending preparation blocks pruning and unknown filters cannot widen scope" {
    const t = std.testing;
    var server = Server{
        .listener = -1,
        .preparation = .{ .fd = -1, .digest = image.hash("busy") },
    };
    var job = Prune{};
    try t.expectError(error.PreparationBusy, job.capture(&server));
    var req = Server.Request{ .method = "POST", .path = "/images/prune", .body = "" };
    try t.expectEqual(Mode.dangling, try job.mode(req, 0));
    const prefix = "/images/prune?filters=";
    req.path = prefix ++ "{\"dangling\":{\"false\":true}}";
    try t.expectEqual(Mode.all, try job.mode(req, 0));
    req.path = prefix ++ "{\"dangling\":{\"false\":true},\"until\":{}}";
    try t.expectError(error.UnsupportedFilter, job.mode(req, 0));
    req.path = prefix ++ "{\"dangling\":{\"true\":true,\"false\":true}}";
    try t.expectError(error.UnsupportedFilter, job.mode(req, 0));
}

// Force a metadata retry, then prove the probe made no changes and a
// successful default sweep removes only the superseded manifest.
test "large manifest planning retries without touching referenced content" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .dir = tmp.dir, .io = t.io, .allocator = t.allocator };
    const original = try fixture(store, "config");
    const buf = try t.allocator.alloc(u8, Budget.small.scratch_bytes + 4096);
    defer t.allocator.free(buf);
    @memset(buf, ' ');
    const bytes = try tmp.dir.readFile(t.io, &original, buf);
    const digest = image.hash(buf);
    try store.put(buf);
    try store.bind(try image.Ref.parseName("large"), digest);
    var job = Prune{};
    try job.execute(store, .{ .method = "GET", .path = usage_path, .body = "" });
    defer job.complete(-1) catch unreachable;
    try t.expectEqualStrings("200 OK", job.status);
    try tmp.dir.access(t.io, &original, .{});
    var sweep_job = Prune{};
    try sweep_job.execute(store, .{ .method = "POST", .path = "/images/prune", .body = "" });
    defer sweep_job.complete(-1) catch unreachable;
    var report: [128]u8 = undefined;
    const format = "{{\"ImagesDeleted\":[],\"SpaceReclaimed\":{d}}}";
    const expected = try std.fmt.bufPrint(&report, format, .{bytes.len});
    try t.expectEqualStrings(expected, sweep_job.message);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, &original, .{}));
    try tmp.dir.access(t.io, &digest, .{});
    try tmp.dir.access(t.io, &image.hash("shared layer"), .{});
}

test "pruning captures pins from slots beyond the prepared base table" {
    const t = std.testing;
    var root = Server{ .listener = -1 };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &root, slots.base_max + 1);
    defer pool.deinit(t.allocator);
    const last = pool.records[slots.base_max];
    last.state = .running;
    last.base_index = slots.base_max - 1;
    last.imageBase().digest = @splat('a');
    var snapshot: Prune = .{};
    try snapshot.capture(&root);
    try t.expectEqual(1, snapshot.count);
    try t.expect(snapshot.bases[0].pinned);
}

test "filtered prune preserves shared layers and unknown or recent image dates" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const store = Store{ .dir = dir.dir, .io = t.io, .allocator = t.allocator };
    try store.bind(try image.Ref.parseName("team/test:old"), try fixture(store, "{\"created\":\"2000-01-01T00:00:00Z\"}"));
    try store.bind(try image.Ref.parseName("team/test:new"), try fixture(store, "{\"created\":\"2025-01-01T00:00:00Z\"}"));
    try store.bind(try image.Ref.parseName("team/test:unknown"), try fixture(store, "{}"));
    try store.bind(try image.Ref.parseName("team/test:bad"), try fixture(store, "{\"created\":\"2001-02-29T00:00:00Z\"}"));
    try store.put("recent orphan");
    var job = Prune{ .filter = .{ .until_ns = 1700000000 * std.time.ns_per_s } };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const work = try job.plan(store, arena.allocator(), .all, Budget.small);
    try t.expectEqual(1, work.tags.len);
    try t.expect(std.mem.endsWith(u8, work.tags[0].Untagged, ":old"));
    try t.expectEqual(2, work.blobs.len);
    try t.expectEqual(work.reclaimed + "recent orphan".len, work.usage.UnusedBytes);
}

test "ImageDelete protects occupied bases, unlinks aliases and reclaims only the selected closure" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var stage = t.tmpDir(.{});
    defer stage.cleanup();
    const store = Store{ .dir = dir.dir, .io = t.io, .allocator = t.allocator };
    const first = try fixture(store, "first");
    const other = try fixture(store, "other");
    try store.put("unrelated");
    try store.bind(try image.Ref.parseName("demo"), first);
    try store.bind(try image.Ref.parseName("alias"), first);
    try store.bind(try image.Ref.parseName("other"), other);
    var server = Server{
        .listener = -1,
        .image_stage = stage.dir,
        .state = .exited,
        .prepared = .{ .digest = first },
    };
    try stage.dir.writeFile(t.io, .{ .sub_path = "wick-base", .data = "archive" });
    const request = Server.Request{ .method = "DELETE", .path = "/images/demo", .body = "" };
    try t.expect(matches(request));
    var job = Prune{};
    try job.capture(&server);
    job.run(store, request);
    try t.expectEqualStrings("200 OK", job.status);
    try t.expectEqualStrings("[{\"Untagged\":\"demo:latest\",\"SpaceReclaimed\":0}]", job.message);
    try job.complete(-1);
    try t.expectError(error.FileNotFound, store.resolve("demo"));
    try t.expectEqual(first, try store.resolve("alias"));
    try t.expect(server.prepared.matches(first));

    const last = Server.Request{ .method = "DELETE", .path = "/images/alias?force=1", .body = "" };
    try job.capture(&server);
    job.run(store, last);
    try t.expectEqualStrings("409 Conflict", job.status);
    try job.complete(-1);
    try t.expectEqual(first, try store.resolve("alias"));
    server.state = .empty;
    try job.capture(&server);
    job.run(store, last);
    try t.expectEqualStrings("200 OK", job.status);
    try t.expect(std.mem.find(u8, job.message, "\"Deleted\":\"sha256:") != null);
    try job.complete(-1);
    try t.expect(server.prepared.digest == null);
    try t.expectError(error.FileNotFound, stage.dir.access(t.io, "wick-base", .{}));
    try t.expectError(error.FileNotFound, dir.dir.access(t.io, &first, .{}));
    try t.expectError(error.FileNotFound, dir.dir.access(t.io, &image.hash("first"), .{}));
    try dir.dir.access(t.io, &image.hash("shared layer"), .{});
    try dir.dir.access(t.io, &image.hash("unrelated"), .{});
    try t.expectEqual(other, try store.resolve("other"));

    try job.capture(&server);
    job.run(store, last);
    try t.expectEqualStrings("404 Not Found", job.status);
    try job.complete(-1);
    const id = image.hash("other");
    var path: [80]u8 = undefined;
    try job.capture(&server);
    job.run(store, .{ .method = "DELETE", .path = try std.fmt.bufPrint(&path, "/images/{s}", .{id[0..12]}), .body = "" });
    try t.expectEqualStrings("200 OK", job.status);
    try job.complete(-1);
    try t.expectError(error.FileNotFound, dir.dir.access(t.io, &image.hash("shared layer"), .{}));
    try dir.dir.access(t.io, &image.hash("unrelated"), .{});
}

test "Compose image scope protects other dangling projects, disabled services, pinned and tagged content" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .dir = tmp.dir, .io = t.io, .allocator = t.allocator };
    const input =
        \\{"config":{"Labels":{"com.docker.compose.project":"demo","com.docker.compose.service":"api"}}}
    ;
    const selected = try fixture(store, input);
    const pinned = try fixture(store, input ++ " ");
    const tagged = try fixture(store, input ++ "  ");
    try store.bind(try image.Ref.parseName("demo:current"), tagged);
    const foreign = try fixture(store,
        \\{"config":{"Labels":{"com.docker.compose.project":"other","com.docker.compose.service":"api"}}}
    );
    const disabled = try fixture(store,
        \\{"config":{"Labels":{"com.docker.compose.project":"demo","com.docker.compose.service":"db"}}}
    );
    const orphan = try fixture(store,
        \\{"config":{"Labels":{"com.docker.compose.project":"demo","com.docker.compose.service":"gone"}}}
    );
    var prepared = image.Prepared{ .digest = pinned };
    var job = Prune{ .count = 1 };
    job.bases[0] = .{ .owner = &prepared, .digest = pinned, .index = 0, .pinned = true };
    defer job.complete(-1) catch unreachable;
    const req = Server.Request{ .method = "POST", .path = Scope.route, .body =
        \\{"project":"demo","selected":["api"],"declared":["api","db"]}
    };
    try t.expect(Prune.matches(req));
    try job.execute(store, req);
    try t.expectEqualStrings("200 OK", job.status);
    for ([_]Digest{ selected, image.hash(input), orphan }) |digest|
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, &digest, .{}));
    for ([_]Digest{ tagged, pinned, foreign, disabled, image.hash("shared layer") }) |digest|
        try tmp.dir.access(t.io, &digest, .{});
}

test "Compose label removal retains a reassigned tag even with another alias" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .dir = tmp.dir, .io = t.io, .allocator = t.allocator };
    const current = try fixture(store, "replacement");
    const ref = try image.Ref.parseName("trial:latest");
    try store.bind(ref, current);
    try store.bind(try image.Ref.parseName("alias:latest"), current);
    const prefix = "/images/trial:latest" ++ Scope.guard ++ "sha256:";
    var job = Prune{};
    defer job.complete(-1) catch unreachable;
    const path = prefix.* ++ image.hash("old");
    job.run(store, .{ .method = "DELETE", .path = &path, .body = "" });
    try t.expectEqualStrings("412 Precondition Failed", job.status);
    var buf: [224]u8 = undefined;
    const file = try store.refPath(ref, &buf);
    try t.expectEqual(current, try store.readRef(file));
    var retry = Prune{};
    defer retry.complete(-1) catch unreachable;
    const updated = prefix.* ++ image.hash("replacement");
    try retry.execute(store, .{ .method = "DELETE", .path = &updated, .body = "" });
    try t.expectEqualStrings("200 OK", retry.status);
    try t.expectError(error.FileNotFound, store.readRef(file));
}
