// Docker Engine v1.52 ImagePrune. Snapshot pins on the lifecycle owner.
// The worker builds the complete deletion plan before unlinking any name.
// Only the owner invalidates prepared slots, after joining the worker.
const Prune = @This();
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

bases: [slots.base_max]Base = undefined,
count: usize = 0,
reply: ?[]u8 = null,
status: Str = "500 Internal Server Error",
message: Str = "{\"message\":\"image reclamation failed, check the store and retry\"}",
stage: ?std.Io.Dir = null,
cancelled: std.atomic.Value(bool) = .init(false),

pub fn matches(req: Server.Request) bool {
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

fn mode(req: Server.Request, arena: Allocator) !Mode {
    if (req.body.len != 0) return error.UnsupportedFilter;
    if (std.mem.eql(u8, req.path, usage_path)) return .usage;
    if (std.mem.eql(u8, req.path, "/images/prune")) return .dangling;
    const prefix = "/images/prune?filters=";
    if (!std.mem.startsWith(u8, req.path, prefix)) return error.UnsupportedFilter;
    var buffer: [1024]u8 = undefined;
    const data = try @import("../pull.zig").decode(req.path[prefix.len..], &buffer);
    // Reject unknown, repeated and contradictory filters before scanning.
    const Filters = struct {
        dangling: ?struct { true: ?bool = null, false: ?bool = null } = null,
    };
    const filters = try std.json.parseFromSliceLeaky(Filters, arena, data, .{});
    const d = filters.dangling orelse return .dangling;
    if (d.true == true and d.false == null) return .dangling;
    if (d.false == true and d.true == null) return .all;
    return error.UnsupportedFilter;
}

const Usage = struct {
    StoreBytes: u64 = 0,
    ArchiveBytes: u64 = 0,
    DanglingBytes: u64 = 0,
    UnusedBytes: u64 = 0,
    References: usize = 0,
    UnusedReferences: usize = 0,

    fn add(self: *Usage, size: u64, reach: Reach) void {
        if (reach == .orphan) self.DanglingBytes += size;
        if (reach != .pinned) self.UnusedBytes += size;
    }
};
const Reach = enum(u8) { orphan, named, pinned };
const Marks = std.AutoHashMapUnmanaged(Digest, Reach);
const Removed = struct { Untagged: Str };
const Plan = struct {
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
fn visit(store: Store, scratch: []u8, marks: *Marks, root: Digest, reach: Reach) !void {
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const m = try catalog.manifest(store, fixed.allocator(), root);
    const config = try image.key(m.config.digest);
    // Docker IDs are config digests. A different encoding of an active
    // image (for example a raw Docker load) must retain its aliases too.
    const keep: Reach = if (marks.get(config) == .pinned) .pinned else reach;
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
        try visit(store, scratch, &marks, base.digest, .pinned);
        seen.putAssumeCapacity(base.digest, {});
    }
    var tags: usize = 0;
    for (refs) |ref| {
        try self.check();
        if (!seen.contains(ref.digest)) {
            try visit(store, scratch, &marks, ref.digest, .named);
            seen.putAssumeCapacity(ref.digest, {});
        }
        if (marks.get(ref.digest) == .pinned) continue;
        result.usage.UnusedReferences += 1;
        if (action == .all) {
            result.tags[tags] = .{ .Untagged = ref.label };
            tags += 1;
        }
    }
    result.tags = result.tags[0..tags];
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
        if (stat.kind != .file or stat.nlink != 1 or stat.size == 0 or stat.size > image.image_max)
            continue;
        const reach = marks.get(digest) orelse .orphan;
        const candidate = reach == .orphan or (reach == .named and action == .all);
        if (candidate and !try self.owned(store, digest, stat.size)) continue;
        result.usage.StoreBytes += stat.size;
        result.usage.add(stat.size, reach);
        if (candidate and action != .usage) {
            if (blobs == result.blobs.len) return error.OutOfMemory;
            result.blobs[blobs] = digest;
            blobs += 1;
        }
    } else return error.TooManyImages;
    result.blobs = result.blobs[0..blobs];
    if (self.stage) |stage| for (self.bases[0..self.count], 0..) |base, i| {
        const path = @import("../container/launch.zig").archives[base.index];
        const stat = try stage.statFile(store.io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.nlink != 1) return error.InvalidArchive;
        const reach = marks.get(base.digest) orelse .orphan;
        result.usage.ArchiveBytes += stat.size;
        result.usage.add(stat.size, reach);
        result.archive[i] = reach == .orphan or (reach == .named and action == .all);
    };
    return result;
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
    self.execute(store, req) catch |err| {
        std.log.warn("image reclamation: {s}", .{@errorName(err)});
    };
}

fn execute(self: *Prune, store: Store, req: Server.Request) !void {
    // Retry only the read-only planning phase. A partial sweep never retries.
    var memory = try store.allocator.alloc(u8, Budget.small.bytes);
    defer store.allocator.free(memory);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    const arena = fixed.allocator();
    const action = mode(req, arena) catch {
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
    } else {
        const bytes = if (action == .all) work.usage.UnusedBytes else work.usage.DanglingBytes;
        try std.json.Stringify.value(.{
            .ImagesDeleted = work.tags,
            .SpaceReclaimed = bytes,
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
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(Mode.dangling, try mode(req, arena.allocator()));
    const prefix = "/images/prune?filters=";
    req.path = prefix ++ "{\"dangling\":{\"false\":true}}";
    try t.expectEqual(Mode.all, try mode(req, arena.allocator()));
    req.path = prefix ++ "{\"dangling\":{\"false\":true},\"until\":{}}";
    try t.expectError(error.UnknownField, mode(req, arena.allocator()));
    req.path = prefix ++ "{\"dangling\":{\"true\":true,\"false\":true}}";
    try t.expectError(error.UnsupportedFilter, mode(req, arena.allocator()));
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
