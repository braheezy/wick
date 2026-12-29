// macOS 27.2 SDK sys/fcntl.h, sys/stat.h and dirent.h. Resolve every child
// from the original root in one kernel path walk, never from a moved parent fd.
const Export = @This();
const Compare = @import("Compare.zig");
const ParallelRead = @import("ParallelRead.zig");
const Generation = @import("Generation.zig");
const std = @import("std");
const c = std.c;
const sdk = @import("hvf");
const fs = @import("wisp").fs;
const abi = fs.abi;
const Reply = fs.Reply;
const PathPool = @import("PathPool.zig");
const max_nodes = 4096;
// Pinned bind roots have separate path pools, descriptor tables and node
// ID ranges. They never contain the launch or exec records.
const project_id = 1 << 62;
const max_fds = 128; // Excludes the root, temporary path probes and directory streams.
const bucket_count = 2 * max_nodes;
const Slot = u16; // Zero is the root and the end of a hash chain.
const FreeSlots = std.bit_set.Static(max_nodes);
const FreeFds = std.bit_set.Static(max_fds);
const max_dirs = 8;
// Leave two full sets of directory handles worth of slots for demand lookups.
const reserve = 2 * max_dirs;
const cache_limit = max_nodes - reserve;
const reuse_limit = cache_limit + 4;
const reuse_ns = 100 * std.time.ns_per_us;
const storage_bytes = @sizeOf(Export) + @sizeOf(Node) * max_nodes + PathPool.storage_bytes;
const confined: u32 = sdk.O_RESOLVE_BENEATH | sdk.O_NOFOLLOW_ANY |
    sdk.O_NONBLOCK | sdk.O_CLOEXEC | sdk.O_NOCTTY;

comptime {
    std.debug.assert(storage_bytes <= 1024 * 1024);
    std.debug.assert(reuse_limit + max_dirs <= max_nodes);
    std.debug.assert(max_fds <= 256);
    std.debug.assert(bucket_count <= std.math.maxInt(Slot));
    std.debug.assert(std.math.isPowerOfTwo(max_nodes));
    std.debug.assert(max_nodes <= std.math.maxInt(Slot));
    std.debug.assert(@sizeOf(abi.fuse_dirent) == 24);
    std.debug.assert(@offsetOf(abi.fuse_direntplus, "dirent") == 128);
    std.debug.assert(@sizeOf(abi.fuse_direntplus) == 152);
    std.debug.assert(@offsetOf(abi.fuse_dirent, "namelen") == 16);
    std.debug.assert(@sizeOf(abi.fuse_forget_one) == 16);
}
const Node = struct {
    fd: c_int = -1,
    id: u64 = 0,
    lookups: u64 = 0,
    opens: u16 = 0,
    writers: u16 = 0,
    directory: bool = false,
    admitted: bool = false,
    path: PathPool.Path = .{},
    bucket_index: Slot = 0,
    next: Slot = 0,
    fd_slot: u8 = 0,
    identity: Identity = undefined,
};

// Validate a reopened path against the original macOS stat identity. Content
// edits may change size and modification time without replacing the inode.
const Identity = struct {
    dev: i32,
    ino: c.ino_t,
    generation: u32,
    birth: c.timespec,

    fn from(stat: *const c.Stat) Identity {
        return .{
            .dev = stat.dev,
            .ino = stat.ino,
            .generation = stat.gen,
            .birth = stat.birthtimespec,
        };
    }

    fn matches(self: Identity, fd: c_int) bool {
        var stat: c.Stat = undefined;
        return c.fstat(fd, &stat) == 0 and std.meta.eql(self, from(&stat));
    }
};

const Scan = struct {
    stream: ?*c.DIR = null,
    node: u64 = 0,
    offset: u64 = 0,
    pending: ?*c.dirent = null,
    // Linux v6.8 fs/fuse/readdir.c parse_dirfile advances ctx->pos only
    // for entries accepted by dir_emit. Retain one plain page so a short
    // getdents64 can resume without rewinding the host directory.
    page: [4096]u8 = undefined,
    ends: [128]u16 = undefined,
    entries: usize = 0,

    fn resumePage(self: *const Scan, offset: u64, bytes: []u8, reply: *Reply) void {
        std.debug.assert(self.offset >= self.entries);
        const base = self.offset - self.entries;
        if (offset < base or offset >= self.offset) return reply.fail(.INVAL);
        const index: usize = @intCast(offset - base);
        const start = if (index == 0) 0 else self.ends[index - 1];
        var last = start;
        for (self.ends[index..self.entries]) |next| {
            if (next - start > bytes.len) break;
            last = next;
        }
        if (last == start) return reply.fail(.INVAL);
        @memcpy(bytes[0 .. last - start], self.page[start..last]);
        reply.len += last - start;
    }

    fn finish(self: *Scan) void {
        if (self.stream) |stream| {
            if (c.closedir(stream) != 0) std.log.err("closedir failed", .{});
        }
        self.* = .{};
    }
};

pub const Profile = @import("FsProfile.zig");
const scale_fixture = !@import("builtin").is_test and @import("options").scale;
const profiling = @import("builtin").is_test or @import("options").tree_profile;
profile: if (profiling) ?*Profile else void = if (profiling) null else {},
project: ?*Export = null,
// The lifecycle worker installs and retires trees between FUSE requests.
table: ?*Table = null,
single: [256]u8 = @splat(0),
single_len: usize = 0,
id_limit: u64 = write_bit,
gate: c.pthread_mutex_t = .{},

access: std.atomic.Value(u8) = .init(0),
nodes: []Node = &.{},
paths: PathPool = .{},
buckets: [bucket_count]Slot = @splat(0),
free: FreeSlots = .full,
owners: [max_fds]Slot = @splat(0),
free_fds: FreeFds = .full,
cursor: usize = 0,
peak_fds: usize = 0,
read_bytes: u64 = 0,
placed_bytes: u64 = 0,
placed_calls: u64 = 0,
parallel: bool = false,
parallel_calls: u64 = 0,
tail_bytes: u64 = 0,
placed_spans: u64 = 0,
placement_delay: ?std.Io = null,
evictions: u64 = 0,
reopens: u64 = 0,
scans: [max_dirs]Scan = @splat(.{}),
generation: u64 = 1,
live: usize = 1,
peak: usize = 1,
counts: [64]u64 = @splat(0),
marker_fd: ?c_int = null,
marker_generation: u8 = 0,
attr_ns: u32 = 0,
entry_ns: u32 = 0,
reuse: bool = false,
refresh: bool = false,
plus: bool = false,
prefetched: u64 = 0,
cache: ?*ReadCache = null,
advise: bool = false,
advised: u64 = 0,
changes: ?*Generation = null,

// Diagnostic for read-only inputs that are stable for the lifetime of
// each open file. One worker owns all watches. Closing an evicted host fd
// drops its vnode watch. Never carry a cache decision across slot reuse.
const ReadCache = struct {
    const Stream = struct {
        end: u64 = 0,
        limit: u64 = 0,

        fn nextHint(self: *Stream, offset: u64) ?sdk.struct_radvisory {
            const chunk = Reply.payload_max;
            std.debug.assert(offset <= std.math.maxInt(i64));
            std.debug.assert(self.limit <= std.math.maxInt(i64));
            const previous = self.end;
            self.end = offset + chunk;
            if (previous == 0 or previous != offset) return null;
            // One hint per full request, four chunks ahead. Even an
            // adversarial offset cannot expand the hinted range past EOF.
            const next = offset + 4 * chunk;
            if (next + chunk > self.limit) return null;
            return .{ .ra_offset = @intCast(next), .ra_count = chunk };
        }
    };
    const Stamp = struct { id: u64, size: i64, changed: c.timespec, modified: c.timespec };
    queue: ?c_int, // A private snapshot needs no vnode watches.
    streams: [max_fds]Stream = @splat(.{}),
    stamps: [max_fds]?Stamp = @splat(null),
    kept: u64 = 0,
    fills: u64 = 0,
    changes: u64 = 0,

    fn drain(self: *ReadCache) bool {
        var events: [max_fds]c.Kevent = undefined;
        const zero = c.timespec{ .sec = 0, .nsec = 0 };
        const n = c.kevent(self.queue.?, &events, 0, &events, events.len, &zero);
        if (n < 0 or n == events.len) {
            self.stamps = @splat(null);
            return false;
        }
        for (events[0..@intCast(n)]) |event| {
            if (event.udata >= max_fds or event.flags & c.EV.ERROR != 0) {
                self.stamps = @splat(null);
                return false;
            }
            self.stamps[event.udata] = null;
            self.changes +|= 1;
        }
        return true;
    }

    // Linux v6.12 fs/fuse/file.c fuse_finish_open invalidates guest
    // pages unless the server explicitly returns FOPEN_KEEP_CACHE.
    fn flags(self: *ReadCache, node: *const Node, stat: c.Stat) u32 {
        const slot = node.fd_slot;
        if (!self.drain()) return abi.FOPEN_DIRECT_IO;
        const next = Stamp{
            .id = node.id,
            .size = stat.size,
            .changed = stat.ctimespec,
            .modified = stat.mtimespec,
        };
        if (self.stamps[slot]) |previous| {
            if (std.meta.eql(previous, next)) {
                self.kept +|= 1;
                return abi.FOPEN_KEEP_CACHE;
            }
        }
        self.stamps[slot] = null;
        @import("watch_fd.zig").watchFd(self.queue.?, node.fd, slot) catch
            return abi.FOPEN_DIRECT_IO;
        self.stamps[slot] = next;
        self.fills +|= 1;
        return 0;
    }
};

pub fn enableCacheProbe(self: *Export, watchless: bool) !void {
    std.debug.assert(self.nodes[0].id == project_id and self.cache == null);
    const cache = try std.heap.page_allocator.create(ReadCache);
    errdefer std.heap.page_allocator.destroy(cache);
    const queue = if (watchless) null else c.kqueue();
    if (queue) |fd| if (fd < 0) return error.CacheWatch;
    cache.* = .{ .queue = queue };
    self.cache = cache;
}

pub fn reportVisibility(self: *const Export) void {
    if (self.advise) std.log.info("snapshot advised={d}", .{self.advised});
    if (self.parallel) {
        std.log.info("parallel calls={d} tail_bytes={d}", .{
            self.parallel_calls, self.tail_bytes,
        });
    }
    if (self.placed_calls != 0) {
        std.log.info("placement calls={d} spans={d} chunk={d}", .{
            self.placed_calls, self.placed_spans, Reply.payload_max,
        });
    }
    std.log.info("project placed_bytes={d}", .{self.placed_bytes});
    if (self.cache) |cache| {
        std.log.info("project cache fills={d} kept={d} changes={d} read_bytes={d}", .{
            cache.fills, cache.kept, cache.changes, self.read_bytes,
        });
    } else {
        std.log.info("project live_bytes={d}", .{self.read_bytes});
    }
    const ops = self.counts;
    std.log.info("visibility lookup={d} getattr={d} open={d} read={d} list={d}", .{
        ops[abi.FUSE_LOOKUP], ops[abi.FUSE_GETATTR],                             ops[abi.FUSE_OPEN],
        ops[abi.FUSE_READ],   ops[abi.FUSE_READDIR] + ops[abi.FUSE_READDIRPLUS],
    });
}

pub fn report(self: *const Export, visits: u64) void {
    if (profiling) if (self.profile) |profile| profile.report();
    std.log.info("tree peak_fds={d}/{d} evictions={d} reopens={d}", .{
        self.peak_fds, max_fds, self.evictions, self.reopens,
    });
    std.log.info("tree node_bytes={d} export_bytes={d} peak_path_blocks={d}/{d}", .{
        @sizeOf(Node), storage_bytes, self.paths.peak, PathPool.capacity,
    });
    const ops = self.counts;
    std.log.info("tree entry_ns={d} readdirplus={d} prefetched={d}", .{
        self.entry_ns, ops[abi.FUSE_READDIRPLUS], self.prefetched,
    });
    var total: u64 = 0;
    for (ops) |count| total += count;
    std.log.info("tree backend_ops={d} ops_per_file={d}.{d:0>2} peak_nodes={d}/{d} attr_ns={d}", .{
        total, total / visits, total * 100 / visits % 100, self.peak, max_nodes, self.attr_ns,
    });
    std.log.info("tree lookup={d} getattr={d} open={d} read={d} release={d} " ++
        "readdir={d} forget={d} batch_forget={d}", .{
        ops[abi.FUSE_LOOKUP],
        ops[abi.FUSE_GETATTR],
        ops[abi.FUSE_OPEN],
        ops[abi.FUSE_READ],
        ops[abi.FUSE_RELEASE],
        ops[abi.FUSE_READDIR],
        ops[abi.FUSE_FORGET],
        ops[abi.FUSE_BATCH_FORGET],
    });
}

pub fn open(self: *Export, path: [:0]const u8) !void {
    const dir = try pin(path);
    errdefer close(dir.handle);
    try self.adopt(dir.handle);
}

fn pin(path: [:0]const u8) !std.Io.Dir {
    if (!std.fs.path.isAbsolute(path)) return error.ExpectedAbsoluteExport;
    const fd = c.openat(c.AT.FDCWD, path.ptr, .{
        .DIRECTORY = true,
        .CLOEXEC = true,
        .NOFOLLOW = true,
    });
    if (fd < 0) return error.OpenExport;
    return .{ .handle = fd };
}

fn adopt(self: *Export, fd: c_int) !void {
    self.paths = try PathPool.init();
    errdefer self.paths.deinit();
    self.nodes = try std.heap.page_allocator.alloc(Node, max_nodes);
    self.free.unset(0);
    self.nodes[0] = .{ .id = 1, .fd = fd, .directory = true };
}

pub fn contains(parent: []const u8, child: []const u8) bool {
    return std.mem.startsWith(u8, child, parent) and
        (parent.len == 1 or child.len == parent.len or child[parent.len] == '/');
}

pub fn openProject(
    self: *Export,
    io: std.Io,
    path: [:0]const u8,
    stage: *Export,
    store: std.Io.Dir,
    disk: ?[]const u8,
) !void {
    const dir = try pinProject(io, path, stage, store, disk);
    errdefer dir.close(io);
    try self.adoptProject(dir);
}

pub fn pinProject(
    io: std.Io,
    path: [:0]const u8,
    stage: *Export,
    store: std.Io.Dir,
    disk: ?[]const u8,
) !std.Io.Dir {
    const dir = try pin(path);
    errdefer dir.close(io);
    var first: PathPool.Buffer = undefined;
    var second: PathPool.Buffer = undefined;
    const actual = first[0..try dir.realPath(io, &first)];
    if (actual.len <= 1) return error.InvalidProject;
    const staging = std.Io.Dir{ .handle = stage.nodes[0].fd };
    for ([_]std.Io.Dir{ staging, store }) |other| {
        const private = second[0..try other.realPath(io, &second)];
        if (contains(actual, private) or contains(private, actual)) return error.ProjectOverlap;
    }
    if (disk) |file| {
        const size = try std.Io.Dir.realPathFileAbsolute(io, file, &second);
        if (contains(actual, second[0..size])) return error.ProjectOverlap;
    }
    return dir;
}

// Transfer descriptor ownership only on success.
pub fn adoptProject(self: *Export, dir: std.Io.Dir) !void {
    try self.adopt(dir.handle);
    self.nodes[0].id = project_id;
    self.generation = project_id / max_nodes + 1;
}

pub fn lockProject(self: *Export) void {
    if (self.table != null and c.pthread_mutex_lock(&self.gate) != .SUCCESS) unreachable;
}

pub fn unlockProject(self: *Export) void {
    if (self.table != null and c.pthread_mutex_unlock(&self.gate) != .SUCCESS) unreachable;
}

pub fn backend(self: *Export) fs.Device.Backend {
    return .{
        .context = self,
        .plus = self.plus,
        .compare_pages = true,
        .buffered_reads = self.changes != null or (self.project != null and self.project.?.cache != null),
        .request = if (self.table != null) guardedRequest else request,
        .reset = reset,
    };
}

pub fn deinit(self: *Export) void {
    if (self.project) |tree| tree.deinit();
    self.project = null;
    reset(self);
    if (self.cache) |cache| {
        if (cache.queue) |fd| close(fd);
        std.heap.page_allocator.destroy(cache);
        self.cache = null;
    }
    close(self.nodes[0].fd);
    std.heap.page_allocator.free(self.nodes);
    self.paths.deinit();
    self.nodes = &.{};
}

fn begin(self: *Export) ?std.Io.Timestamp {
    if (!profiling) return null;
    const profile = self.profile orelse return null;
    return std.Io.Clock.awake.now(profile.io);
}

fn end(self: *Export, op: Profile.Op, start: ?std.Io.Timestamp) void {
    if (profiling) if (start) |time| self.profile.?.record(op, time);
}

fn drop(self: *Export, fd: c_int, op: Profile.Op) void {
    const start = self.begin();
    close(fd);
    self.end(op, start);
}

fn matches(self: *Export, node: *Node, fd: c_int) bool {
    const start = self.begin();
    defer self.end(.verify, start);
    return node.identity.matches(fd);
}

fn close(fd: c_int) void {
    if (c.close(fd) != 0) std.log.err("export close failed", .{});
}

fn reset(context: *anyopaque) void {
    const self: *Export = @ptrCast(@alignCast(context));
    self.lockProject();
    defer self.unlockProject();
    if (self.cache) |cache| cache.stamps = @splat(null);
    if (self.project) |tree| reset(tree);
    if (self.table) |table| {
        if (table.idle) |tree| reset(tree);
        for (table.active) |item| {
            if (item) |tree| reset(tree);
        }
    }
    for (&self.scans) |*scan| scan.finish();
    if (self.nodes.len == 0) return;
    for (self.owners) |slot| {
        if (slot != 0) close(self.nodes[slot].fd);
    }
    self.nodes[0].opens = 0;
    self.paths.reset();
    self.live = 1;
    self.buckets = @splat(0);
    self.free = .full;
    self.free.unset(0);
    self.owners = @splat(0);
    self.free_fds = .full;
}

fn find(self: *Export, id: u64) ?*Node {
    if (self.nodes.len == 0) return null;
    // The low bits select a slot. Comparing the full ID rejects an old generation.
    const slot = if (id == 1) 0 else id % max_nodes;
    if (self.free.isSet(slot)) return null;
    const node = &self.nodes[slot];
    return if (node.id == id) node else null;
}

fn bucket(path: []const u8) usize {
    return std.hash.Wyhash.hash(0, path) % bucket_count;
}

fn retire(self: *Export, node: *Node) void {
    if (node == &self.nodes[0] or node.lookups != 0 or node.opens != 0) return;
    const slot = node.id % max_nodes;
    var link = &self.buckets[node.bucket_index];
    for (0..max_nodes) |_| {
        if (link.* == slot) break;
        std.debug.assert(link.* != 0);
        link = &self.nodes[link.*].next;
    } else unreachable;
    link.* = node.next;
    if (node.fd >= 0) {
        self.drop(node.fd, .retire);
        self.owners[node.fd_slot] = 0;
        self.free_fds.set(node.fd_slot);
    }
    self.paths.release(node.path);
    self.free.set(slot);
    self.live -= 1;
}

// Round-robin replacement only when full. The worker is the sole owner.
// Open guest handles stay pinned until their last RELEASE, even across FORGET.
fn reserveFd(self: *Export) ?usize {
    if (self.free_fds.toggleFirstSet()) |index| {
        self.peak_fds = @max(self.peak_fds, max_fds - self.free_fds.count());
        return index;
    }
    for (0..max_fds) |_| {
        const index = self.cursor;
        self.cursor = (index + 1) % max_fds;
        const victim = &self.nodes[self.owners[index]];
        if (victim.opens != 0) continue;
        self.drop(victim.fd, .evict);
        victim.fd = -1;
        self.evictions +|= 1;
        return index;
    }
    return null;
}

fn attach(self: *Export, node: *Node, fd: c_int) bool {
    const index = self.reserveFd() orelse return false;
    self.owners[index] = @intCast(node.id % max_nodes);
    node.fd_slot = @intCast(index);
    if (self.cache) |cache| cache.stamps[index] = null;
    node.fd = fd;
    return true;
}

fn ensureFd(self: *Export, node: *Node) error{ Stale, Full }!void {
    if (node.fd >= 0) return;
    std.debug.assert(node.directory or node.opens == 0);
    var buffer: PathPool.Buffer = undefined;
    const path = self.paths.load(node.path, &buffer);
    const started = self.begin();
    const fd = c.openat(self.nodes[0].fd, path.ptr, @bitCast(confined));
    self.end(.reopen, started);
    if (fd < 0) return error.Stale;
    errdefer self.drop(fd, .discard);
    if (!self.matches(node, fd)) return error.Stale;
    if (!self.attach(node, fd)) return error.Full;
    self.reopens +|= 1;
}

fn requireFd(self: *Export, node: *Node, reply: *Reply) bool {
    self.ensureFd(node) catch |err| {
        reply.fail(switch (err) {
            error.Stale => .STALE,
            error.Full => .MFILE,
        });
        return false;
    };
    return true;
}

fn forget(self: *Export, id: u64, count: u64) void {
    const node = self.find(id) orelse return;
    if (profiling and node.lookups != 0 and count >= node.lookups) {
        if (self.profile) |profile| {
            var buffer: PathPool.Buffer = undefined;
            profile.forget(self.paths.load(node.path, &buffer), id);
        }
    }
    node.lookups -|= count;
    self.retire(node);
}

// A file entry lease may outlive a host rename. Rewalk beneath the pinned
// root before granting reuse. ESTALE lets Linux retry with a fresh lookup.
fn cachedStat(self: *Export, node: *const Node) ?c.Stat {
    std.debug.assert(self.cache != null and !node.directory);
    var path: PathPool.Buffer = undefined;
    const name = self.paths.load(node.path, &path);
    const fd = c.openat(self.nodes[0].fd, name.ptr, @bitCast(confined));
    if (fd < 0) return null;
    defer close(fd);
    var stat: c.Stat = undefined;
    if (c.fstat(fd, &stat) != 0 or stat.nlink != 1 or
        !std.meta.eql(node.identity, Identity.from(&stat))) return null;
    return stat;
}

// macOS 27.2 SDK sys/fcntl.h F_RDADVISE. Only a sequential run of
// full snapshot reads can request a hint. No guest buffers are borrowed.
fn readAhead(self: *Export, node: *const Node, offset: u64) void {
    const cache = self.cache.?;
    std.debug.assert(cache.queue == null);
    const stream = &cache.streams[node.fd_slot];
    var hint = stream.nextHint(offset) orelse return;
    if (sdk.fcntl(node.fd, sdk.F_RDADVISE, &hint) != 0) {
        // A hint failure must never suppress the actual read. Avoid
        // repeating a failed system call for the rest of this open.
        stream.limit = 0;
        return;
    }
    self.advised +|= 1;
}

// FUSE node IDs reserve bit 63 for writable handles and bit 62 for
// projects. The next eight bits select a managed mount. Never reuse a
// generation when an exited container's slot is assigned to another tree.
pub const tree_count = Generation.mount_count;
const stride = project_id / tree_count;
comptime {
    // guest/kernel/generation.h extracts the slot from the read handle.
    std.debug.assert(stride == 1 << 54);
}
pub const Table = struct {
    index: *const fn ([]const u8) ?usize,
    active: [tree_count]?*Export = @splat(null),
    next: [tree_count]u64 = @splat(0),
    idle: ?*Export = null,
    lease: u64 = 1,
    resumed: u64 = 0,

    fn activate(self: *Table, key: usize, tree: *Export) !void {
        if (tree.changes) |changes| {
            if (self.lease == std.math.maxInt(u64)) return error.OVERFLOW;
            changes.page.mount_leases[key].store(self.lease, .release);
            self.lease += 2;
        }
        self.active[key] = tree;
    }

    // Reuse only an identical grant after a fresh confined open. The caller
    // destroys the unused tree after dropping the filesystem lock.
    pub fn attachManaged(self: *Table, key: usize, fresh: *Export) !?*Export {
        if (self.active[key] != null) return error.ProjectInUse;
        const old = self.idle;
        if (old) |tree| {
            if (tree.id_limit == project_id + (key + 1) * stride and tree.sameGrant(fresh)) {
                try self.activate(key, tree);
                self.resumed += 1;
                self.idle = null;
                return fresh;
            }
        }
        try self.install(key, fresh);
        self.idle = null;
        return old;
    }

    pub fn detachManaged(self: *Table, key: usize) ?*Export {
        const tree = self.remove(key) orelse return null;
        if (!tree.canRetain()) return tree;
        const old = self.idle;
        self.idle = tree;
        return old;
    }

    pub fn install(self: *Table, key: usize, tree: *Export) !void {
        if (self.active[key] != null) return error.ProjectInUse;
        const base = project_id + key * stride;
        const generation = @max(base / max_nodes, self.next[key]);
        if (generation >= (base + stride) / max_nodes - 1) return error.OVERFLOW;
        tree.nodes[0].id = generation * max_nodes;
        tree.generation = generation + 1;
        tree.id_limit = base + stride;
        try self.activate(key, tree);
    }

    pub fn remove(self: *Table, key: usize) ?*Export {
        const tree = self.active[key] orelse return null;
        if (tree.changes) |changes| {
            changes.page.mount_leases[key].store(0, .release);
        }
        self.next[key] = tree.generation;
        self.active[key] = null;
        return tree;
    }

    fn findTree(self: *Table, id: u64) ?*Export {
        if (id < project_id or id >= write_bit) return null;
        return self.active[(id - project_id) / stride];
    }
};

// Keep at most one inactive export. All descriptors must be closed by
// the guest and only regular files may retain lookup references.
fn canRetain(self: *Export) bool {
    if (self.changes == null or self.live <= 1 or self.nodes[0].opens != 0) return false;
    for (self.nodes[1..], 1..) |*node, slot| {
        if (self.free.isSet(slot)) continue;
        if (node.directory or node.opens != 0) return false;
    }
    return true;
}

fn sameGrant(self: *Export, fresh: *Export) bool {
    if (fresh.changes != self.changes) return false;
    if (self.access.load(.acquire) != fresh.access.load(.acquire)) return false;
    if (!std.mem.eql(u8, self.single[0..self.single_len], fresh.single[0..fresh.single_len])) return false;
    // SAFETY: fstat initializes stat on success. Both directory fds stay pinned.
    var stat: c.Stat = undefined;
    if (c.fstat(fresh.nodes[0].fd, &stat) != 0) return false;
    return Identity.from(&stat).matches(self.nodes[0].fd);
}

pub fn openManaged(self: *Export, directory: []const u8) !void {
    var buf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}", .{directory}, 0);
    const flags: u32 = sdk.O_DIRECTORY | sdk.O_CLOEXEC | sdk.O_NOFOLLOW_ANY;
    const fd = c.openat(c.AT.FDCWD, path.ptr, @bitCast(flags));
    if (fd < 0) return error.OpenExport;
    errdefer close(fd);
    try self.adoptProject(.{ .handle = fd });
}

fn guardedRequest(context: *anyopaque, header: fs.Input, body: []const u8, reply: *Reply) void {
    const owner: *Export = @ptrCast(@alignCast(context));
    owner.lockProject();
    defer owner.unlockProject();
    const table = owner.table.?;
    if (header.nodeid == 1 and header.opcode == abi.FUSE_LOOKUP and body.len > 0 and body[body.len - 1] == 0) {
        if (table.index(body[0 .. body.len - 1])) |key| {
            const tree = table.active[key] orelse return reply.fail(.NOENT);
            const root = tree.nodes[0];
            // SAFETY: fstat initializes the metadata on success.
            var stat: c.Stat = undefined;
            if (c.fstat(root.fd, &stat) != 0) return reply.fail(.IO);
            return reply.put(abi.fuse_entry_out{ .nodeid = root.id, .attr = tree.attr(root.id, stat) });
        }
    }
    if (header.opcode == abi.FUSE_BATCH_FORGET or header.nodeid < project_id)
        return request(owner, header, body, reply);
    if (header.opcode == abi.FUSE_FORGET)
        return request(owner.forgetTree(header.nodeid), header, body, reply);
    const tree = table.findTree(header.nodeid) orelse {
        return reply.fail(.NOENT);
    };
    if (tree.single_len != 0 and header.nodeid == tree.nodes[0].id) {
        switch (header.opcode) {
            abi.FUSE_LOOKUP => if (body.len != tree.single_len + 1 or body[tree.single_len] != 0 or
                !std.mem.eql(u8, body[0..tree.single_len], tree.single[0..tree.single_len])) return reply.fail(.NOENT),
            abi.FUSE_GETATTR, abi.FUSE_FORGET, abi.FUSE_STATFS => {},
            else => return reply.fail(.ACCES),
        }
    }
    request(tree, header, body, reply);
}

fn forgetTree(self: *Export, id: u64) *Export {
    if (id < project_id) return self;
    if (self.table) |table| return table.findTree(id) orelse table.idle orelse self;
    return self.project orelse self;
}

fn request(context: *anyopaque, header: fs.Input, body: []const u8, reply: *Reply) void {
    const owner: *Export = @ptrCast(@alignCast(context));
    const self = if (owner.project != null and header.nodeid >= project_id)
        owner.project.?
    else
        owner;
    if (owner.project) |tree| {
        if (header.nodeid == 1 and header.opcode == abi.FUSE_LOOKUP and
            std.mem.eql(u8, body, "project\x00"))
        {
            if (tree.access.load(.acquire) == 0) return reply.fail(.ACCES);
            var stat: c.Stat = undefined;
            if (c.fstat(tree.nodes[0].fd, &stat) != 0) return reply.fail(.IO);
            return reply.put(abi.fuse_entry_out{
                .nodeid = project_id,
                .attr = tree.attr(project_id, stat),
            });
        }
        if (self == tree and tree.access.load(.acquire) == 0 and
            header.opcode != abi.FUSE_FORGET and header.opcode != abi.FUSE_BATCH_FORGET and
            header.opcode != abi.FUSE_RELEASE and header.opcode != abi.FUSE_RELEASEDIR)
        {
            return reply.fail(.ACCES);
        }
    }
    // The serial fixture opens the root once per traversal.
    if (profiling and header.opcode == abi.FUSE_OPENDIR and header.nodeid == 1) {
        if (self.profile) |profile| profile.nextWalk();
    }
    if (header.opcode < self.counts.len) self.counts[header.opcode] +|= 1;
    if (header.opcode == abi.FUSE_BATCH_FORGET) {
        const prefix = @sizeOf(abi.fuse_batch_forget_in);
        const size = @sizeOf(abi.fuse_forget_one);
        if (body.len < prefix) return;
        const count = fs.decode(abi.fuse_batch_forget_in, body[0..prefix]).count;
        if (body.len - prefix != @as(usize, count) * size) return;
        for (0..count) |i| {
            const item = fs.decode(abi.fuse_forget_one, body[prefix + i * size ..][0..size]);
            const target = owner.forgetTree(item.nodeid);
            target.forget(item.nodeid, item.nlookup);
        }
        return;
    }
    const node = self.find(header.nodeid) orelse return reply.fail(.NOENT);
    switch (header.opcode) {
        abi.FUSE_LOOKUP => self.lookup(node, body, reply),
        abi.FUSE_WRITE, abi.FUSE_SETATTR, abi.FUSE_CREATE, abi.FUSE_RENAME, abi.FUSE_RENAME2, abi.FUSE_UNLINK, abi.FUSE_MKDIR, abi.FUSE_RMDIR => self.mutate(node, header.opcode, body, reply),
        abi.FUSE_FSYNC => {
            if (body.len != @sizeOf(abi.fuse_fsync_in)) return reply.fail(.INVAL);
            if (!validHandle(node, fs.decode(abi.fuse_fsync_in, body).fh)) return reply.fail(.BADF);
            if (c.fsync(node.fd) != 0) return reply.fail(.IO);
        },
        abi.FUSE_FORGET => {
            if (body.len != @sizeOf(abi.fuse_forget_in)) return;
            self.forget(node.id, fs.decode(abi.fuse_forget_in, body).nlookup);
        },
        abi.FUSE_STATFS => self.statfs(node, body, reply),
        abi.FUSE_GETATTR => self.getattr(node, body, reply),
        abi.FUSE_OPEN, abi.FUSE_OPENDIR => self.openNode(node, header.opcode, body, reply),
        fs.Compare.opcode => self.compare(node, body, reply),
        abi.FUSE_READ, abi.FUSE_READDIR, abi.FUSE_READDIRPLUS => {
            if (body.len != @sizeOf(abi.fuse_read_in)) return reply.fail(.INVAL);
            const read = fs.decode(abi.fuse_read_in, body);
            if (header.opcode != abi.FUSE_READ) {
                return self.list(node, read, reply, header.opcode == abi.FUSE_READDIRPLUS);
            }
            if (!validHandle(node, read.fh)) return reply.fail(.BADF);
            if (read.offset > std.math.maxInt(i64)) return reply.fail(.INVAL);
            const size = @min(read.size, reply.capacity, Reply.payload_max);
            if (scale_fixture and self.marker_fd != null and size == 1 and read.offset == 0) {
                var path: PathPool.Buffer = undefined;
                if (std.mem.eql(u8, self.paths.load(node.path, &path), ".step")) {
                    self.marker_generation = awaitGeneration(self.marker_fd.?, self.marker_generation, 2000) catch |err| {
                        if (err == error.Cancelled) return; // EOF propagates to the guest.
                        return reply.fail(.IO);
                    };
                }
            }
            const started = self.begin();
            // macOS 27.2 SDK sys/uio.h preadv(2). Placement is independent
            // of guest caching. Only authorized project reads can use it.
            const vector = self != owner and reply.vectors.len != 0 and
                size == read.size and size == reply.capacity;
            if (vector) {
                if (self.placement_delay) |io| {
                    self.placement_delay = null;
                    std.log.info("placement delay begin", .{});
                    std.Io.sleep(io, .fromMilliseconds(750), .awake) catch return reply.fail(.IO);
                    std.log.info("placement delay end", .{});
                }
            }
            if (self.advise and vector) self.readAhead(node, read.offset);
            const parallel = vector and self.parallel and ParallelRead.eligible(reply, read.offset);
            const n = if (parallel)
                ParallelRead.read(node.fd, read.offset, reply)
            else if (vector)
                c.preadv(node.fd, reply.vectors.ptr, @intCast(reply.vectors.len), @intCast(read.offset))
            else
                c.pread(node.fd, reply.payload().ptr, size, @intCast(read.offset));
            self.end(.read, started);
            if (n < 0) return reply.fail(.IO);
            if (vector) {
                if (parallel) {
                    self.parallel_calls +|= 1;
                    self.tail_bytes +|= @as(u64, @intCast(n)) -| ParallelRead.head_bytes;
                }
                reply.placed = true;
                self.placed_bytes +|= @intCast(n);
                self.placed_calls +|= 1;
                self.placed_spans +|= reply.vectors.len;
            }
            self.read_bytes +|= @intCast(n);
            reply.len += @intCast(n);
        },
        abi.FUSE_RELEASE, abi.FUSE_RELEASEDIR => self.release(node, header.opcode, body, reply),
        else => reply.fail(.NOSYS),
    }
}

fn openNode(self: *Export, node: *Node, opcode: u32, body: []const u8, reply: *Reply) void {
    if (body.len != @sizeOf(abi.fuse_open_in)) return reply.fail(.INVAL);
    if (reply.capacity < @sizeOf(abi.fuse_open_out)) return reply.fail(.INVAL);
    const mode = fs.decode(abi.fuse_open_in, body).flags & 3;
    if (mode != 0) {
        if (!self.writable()) return reply.fail(.ROFS);
        if (mode == 3 or node.directory or opcode != abi.FUSE_OPEN) return reply.fail(.INVAL);
        if (node.opens == std.math.maxInt(u16)) return reply.fail(.MFILE);
        const fd = self.openWriter(node) orelse {
            // Retry a stale leased name through a fresh Linux lookup.
            if (self.cache != null and self.cachedStat(node) == null) return reply.fail(.STALE);
            return reply.fail(.ACCES);
        };
        return self.installWriter(node, fd, reply);
    }
    if (node.directory != (opcode == abi.FUSE_OPENDIR)) return reply.fail(.INVAL);
    if (node.directory) return self.openDir(node, reply);
    if (node.opens == std.math.maxInt(u16)) return reply.fail(.MFILE);
    if (!self.requireFd(node, reply)) return;
    var flags: u32 = abi.FOPEN_DIRECT_IO;
    if (self.cache) |cache| {
        const stat = self.cachedStat(node) orelse return reply.fail(.STALE);
        if (cache.queue == null) {
            if (self.advise and node.opens == 0)
                cache.streams[node.fd_slot] = .{ .limit = @intCast(@max(stat.size, 0)) };
            cache.kept +|= 1;
            flags = abi.FOPEN_KEEP_CACHE;
        } else flags = cache.flags(node, stat);
        if (self.changes) |changes| {
            if (changes.mode == .managed) {
                std.debug.assert(cache.queue == null and !self.writable());
                if (changes.page.generation.load(.acquire) == 0) return reply.fail(.STALE);
                flags |= Generation.tracked | Generation.managed;
            } else if (flags & abi.FOPEN_DIRECT_IO == 0 and
                changes.watch(node.fd, node.id))
            {
                flags |= Generation.tracked;
                if (Generation.isBalanced(changes.mode)) flags |= Generation.balanced | Generation.adaptive;
            } else if (Generation.isBalanced(changes.mode)) {
                flags = abi.FOPEN_DIRECT_IO;
            }
        }
    }
    node.opens += 1;
    if (profiling) {
        if (self.profile) |profile| {
            var buffer: PathPool.Buffer = undefined;
            profile.opened(self.paths.load(node.path, &buffer), node.id);
        }
    }
    reply.put(abi.fuse_open_out{ .fh = node.id, .open_flags = flags });
}

// The managed export gate stays locked through the synchronous join.
// Only a live reader may compare. Never accept a writer or a retired id.
fn compare(self: *Export, node: *Node, body: []const u8, reply: *Reply) void {
    const changes = self.changes orelse return reply.fail(.ACCES);
    if (self.nodes[0].id < project_id or !Generation.isBalanced(changes.mode))
        return reply.fail(.ACCES);
    if (body.len != @sizeOf(abi.fuse_read_in) or reply.capacity != @sizeOf(u64))
        return reply.fail(.INVAL);
    const read = fs.decode(abi.fuse_read_in, body);
    if (read.fh != node.id or !validHandle(node, read.fh)) return reply.fail(.BADF);
    if (!Compare.valid(read, reply.comparison)) return reply.fail(.INVAL);
    changes.comparisons +|= 1;
    if (!Compare.matches(node.fd, read.offset, reply)) return reply.fail(.STALE);
    changes.matches +|= 1;
    reply.put(fs.Compare.cookie);
}

fn getattr(self: *Export, node: *Node, body: []const u8, reply: *Reply) void {
    if (body.len != @sizeOf(abi.fuse_getattr_in)) return reply.fail(.INVAL);
    if (self.cache != null and !node.directory and node.opens == 0) {
        const stat = self.cachedStat(node) orelse return reply.fail(.STALE);
        return reply.put(abi.fuse_attr_out{ .attr = self.attr(node.id, stat) });
    }
    if (!self.requireFd(node, reply)) return;
    var stat: c.Stat = undefined;
    if (self.changes) |changes| {
        if (!node.directory and node.opens != 0) changes.requestPolls();
    }
    const started = self.begin();
    const result = c.fstat(node.fd, &stat);
    self.end(.getattr, started);
    if (result != 0) return reply.fail(.IO);
    reply.put(abi.fuse_attr_out{
        .attr_valid_nsec = self.attr_ns,
        .attr = self.attr(node.id, stat),
    });
}

// Linux v6.8 include/uapi/linux/fuse.h fuse_statfs_out and macOS
// sys/mount.h statfs. Expose counts only, never Mac paths or volume IDs.
fn statfs(self: *Export, node: *Node, body: []const u8, reply: *Reply) void {
    if (body.len != 0 or reply.capacity < @sizeOf(abi.fuse_statfs_out)) return reply.fail(.INVAL);
    if (!self.requireFd(node, reply)) return;
    var disk = sdk.struct_statfs{};
    if (sdk.fstatfs(node.fd, &disk) != 0) return reply.fail(.IO);
    reply.put(abi.fuse_statfs_out{ .st = .{
        .blocks = disk.f_blocks,
        .bfree = disk.f_bfree,
        .bavail = disk.f_bavail,
        .files = disk.f_files,
        .ffree = disk.f_ffree,
        .bsize = disk.f_bsize,
        .frsize = disk.f_bsize,
        .namelen = sdk.NAME_MAX,
    } });
}

fn attr(self: *const Export, id: u64, stat: c.Stat) abi.fuse_attr {
    const write: u32 = if (self.access.load(.acquire) == 2) 0o200 else 0;
    return .{
        .uid = if (id >= project_id) 65534 else 0,
        .gid = if (id >= project_id) 65534 else 0,
        // Linux v6.12 fs/fuse/inode.c fuse_change_attributes_common.
        // A FORGET retires a protocol node, not the project's stat identity.
        .ino = if (id >= project_id) stat.ino else id,
        .ctime = if (id >= project_id) @intCast(@max(0, stat.ctimespec.sec)) else 0,
        .ctimensec = if (id >= project_id) @intCast(stat.ctimespec.nsec) else 0,
        .mode = if (c.S.ISDIR(stat.mode)) 0o040555 | write else 0o100444 | write,
        .size = @intCast(@max(0, stat.size)),
        .mtime = @intCast(@max(0, stat.mtimespec.sec)),
        .mtimensec = @intCast(stat.mtimespec.nsec),
        .nlink = stat.nlink,
        .blksize = 4096,
    };
}

fn lookup(self: *Export, parent: *Node, body: []const u8, reply: *Reply) void {
    if (!parent.directory) return reply.fail(.NOTDIR);
    if (reply.capacity < @sizeOf(abi.fuse_entry_out)) return reply.fail(.INVAL);
    if (body.len < 2 or body[body.len - 1] != 0) return reply.fail(.INVAL);
    const name = body[0 .. body.len - 1];
    const entry = self.resolve(parent, name, false) catch |err| return reply.fail(switch (err) {
        error.INVAL => .INVAL,
        error.NAMETOOLONG => .NAMETOOLONG,
        error.NOENT => .NOENT,
        error.IO => .IO,
        error.ACCES => .ACCES,
        error.OVERFLOW => .OVERFLOW,
        error.MFILE => .MFILE,
    });
    reply.put(entry);
}

fn entryValidity(self: *const Export, node: *const Node, prefetch: bool) u32 {
    if (self.paths.pressured(reserve)) return 0;
    if (self.live <= cache_limit) return self.entry_ns;
    // Expiry does not guarantee a prompt FORGET. Stop extending demand
    // lifetimes before the remaining transient slots are needed.
    if (!self.reuse or prefetch or node.directory or self.live > reuse_limit) return 0;
    return @min(self.entry_ns, reuse_ns);
}

// Linux v6.12 fs/fuse/dir.c fuse_dentry_delete drops expired
// entries at last close. Only the immutable-input probe retains names.
fn cacheSeconds(self: *const Export, node: *const Node) u64 {
    if (self.cache == null or node.directory or self.live > cache_limit) return 0;
    if (self.paths.pressured(reserve)) return 0;
    return 2;
}

fn verify(self: *Export, fd: c_int, relative: []const u8, head: Slot, stat: *c.Stat) !?*Node {
    const started = self.begin();
    defer self.end(.verify, started);
    if (c.fstat(fd, stat) != 0) return error.IO;
    if (self.single_len != 0 and !c.S.ISREG(stat.mode)) return error.ACCES;
    if (!c.S.ISDIR(stat.mode) and !c.S.ISREG(stat.mode)) return error.ACCES;

    if (self.nodes[0].id >= project_id and c.S.ISREG(stat.mode) and stat.nlink != 1) {
        return error.ACCES;
    }
    const identity = Identity.from(stat);
    var slot = head;
    for (0..max_nodes) |_| {
        if (slot == 0) break;
        const node = &self.nodes[slot];
        slot = node.next;
        if (!std.meta.eql(identity, node.identity)) continue;
        if (!self.paths.eql(node.path, relative)) continue;
        return node;
    }
    return null;
}

// A path miss cannot obtain a new slot under pressure. A hit still needs
// confined open and identity verification, including after atomic replacement.
fn hasPath(self: *Export, head: Slot, relative: []const u8) bool {
    var slot = head;
    for (0..max_nodes) |_| {
        if (slot == 0) return false;
        const node = &self.nodes[slot];
        if (self.paths.eql(node.path, relative)) return true;
        slot = node.next;
    }
    return false;
}

fn resolve(self: *Export, parent: *Node, name: []const u8, prefetch: bool) !abi.fuse_entry_out {
    var path: PathPool.Buffer = undefined;
    const relative = try self.childPath(parent, name, &path);
    return self.resolvePath(relative, prefetch);
}

fn childPath(self: *Export, parent: *Node, name: []const u8, path: *PathPool.Buffer) ![:0]const u8 {
    if (!parent.directory or name.len == 0) return error.INVAL;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.INVAL;
    if (std.mem.indexOfAny(u8, name, "/\x00") != null) return error.INVAL;
    const prefix_len = self.paths.load(parent.path, path).len;
    const start = prefix_len + @as(usize, @intFromBool(prefix_len != 0));
    if (start >= path.len or name.len >= path.len - start) return error.NAMETOOLONG;
    if (prefix_len != 0) path[prefix_len] = '/';
    @memcpy(path[start..][0..name.len], name);
    path[start + name.len] = 0;
    return path[0 .. start + name.len :0];
}

fn resolvePath(self: *Export, relative: [:0]const u8, prefetch: bool) !abi.fuse_entry_out {
    const bucket_index = bucket(relative);
    const head = &self.buckets[bucket_index];
    const pressured = self.live >= cache_limit or self.paths.pressured(reserve);
    const arrival = self.begin();
    var resolved: ?*Node = null;
    var validity_ns: u32 = 0;
    var refreshed = false;
    var outcome: ?Profile.Outcome = if (prefetch) .skipped else null;
    defer if (profiling) {
        if (self.profile) |profile| profile.observe(relative, outcome, if (resolved) |node| .{
            .id = node.id,
            .directory = node.directory,
            .valid_ns = validity_ns,
            .short = !refreshed and self.live > cache_limit and validity_ns != 0,
        } else null, arrival.?);
    };
    if (prefetch and pressured) {
        if (head.* == 0) return error.MFILE;
        const filter = @import("builtin").is_test or @import("options").tree_filter;
        if (filter and !self.hasPath(head.*, relative)) return error.MFILE;
    }
    if (prefetch) outcome = .failed;
    const started = self.begin();
    const fd = c.openat(self.nodes[0].fd, relative.ptr, @bitCast(confined));
    self.end(if (prefetch) .plus_open else .lookup_open, started);
    if (fd < 0) return error.NOENT;
    var keep = false;
    defer if (!keep) self.drop(fd, .discard);
    var stat: c.Stat = undefined;
    if (try self.verify(fd, relative, head.*, &stat)) |node| {
        if (profiling) if (self.profile) |profile| profile.match(node.fd >= 0);
        if (node.fd < 0) keep = self.attach(node, fd);
        if (node.lookups == std.math.maxInt(u64)) return error.OVERFLOW;
        // Only refresh a verified, still-referenced cache admission. A
        // transient demand node must never acquire a long lease this way.
        refreshed = self.refresh and node.admitted and node.lookups != 0;
        node.lookups += 1;
        resolved = node;
        validity_ns = if (refreshed) self.entry_ns else self.entryValidity(node, prefetch);
        if (prefetch) outcome = .granted;
        return .{
            .nodeid = node.id,
            .entry_valid = self.cacheSeconds(node),
            .entry_valid_nsec = validity_ns,
            .attr_valid_nsec = self.attr_ns,
            .attr = self.attr(node.id, stat),
        };
    }
    if (prefetch and pressured) return error.MFILE;
    const limit: u64 = if (self.nodes[0].id >= project_id) self.id_limit else project_id;
    if (self.generation >= limit / max_nodes) return error.OVERFLOW;
    const index = self.free.toggleFirstSet() orelse return error.MFILE;
    errdefer self.free.set(index);
    const stored = self.paths.store(relative) catch return error.MFILE;
    const node = &self.nodes[index];
    node.* = .{
        .next = head.*,
        .identity = Identity.from(&stat),
        .path = stored,
        .bucket_index = @intCast(bucket_index),
        .id = self.generation * max_nodes + index,
        .directory = c.S.ISDIR(stat.mode),
        .lookups = 1,
    };
    head.* = @intCast(index);
    keep = self.attach(node, fd);
    if (prefetch) outcome = .granted;
    resolved = node;
    self.generation += 1;
    self.live += 1;
    self.peak = @max(self.peak, self.live);
    validity_ns = self.entryValidity(node, prefetch);
    node.admitted = self.live <= cache_limit and validity_ns != 0;
    return .{
        .nodeid = node.id,
        .entry_valid = self.cacheSeconds(node),
        .entry_valid_nsec = validity_ns,
        .attr_valid_nsec = self.attr_ns,
        .attr = self.attr(node.id, stat),
    };
}

fn openDir(self: *Export, node: *Node, reply: *Reply) void {
    for (&self.scans, 1..) |*scan, handle| {
        if (scan.stream != null) continue;
        // A lookup reference can outlive a host rename. Reopen under the export
        // root and verify identity before granting a new directory stream.
        var buffer: PathPool.Buffer = undefined;
        const path: [*:0]const u8 = if (node == &self.nodes[0])
            "."
        else
            self.paths.load(node.path, &buffer).ptr;
        const started = self.begin();
        const fd = c.openat(self.nodes[0].fd, path, @bitCast(confined | sdk.O_DIRECTORY));
        self.end(.dir_open, started);
        if (fd < 0) return reply.fail(.NOENT);
        if (node != &self.nodes[0] and !self.matches(node, fd)) {
            self.drop(fd, .discard);
            return reply.fail(.STALE);
        }
        const stream = c.fdopendir(fd) orelse {
            self.drop(fd, .discard);
            return reply.fail(.IO);
        };
        scan.* = .{ .stream = stream, .node = node.id };
        node.opens += 1;
        return reply.put(abi.fuse_open_out{ .fh = handle });
    }
    reply.fail(.MFILE);
}

fn getScan(self: *Export, node: *Node, handle: u64) ?*Scan {
    if (!node.directory or handle == 0 or handle > max_dirs) return null;
    const scan = &self.scans[handle - 1];
    if (scan.node != node.id) return null;
    return scan;
}

fn release(self: *Export, node: *Node, opcode: u32, body: []const u8, reply: *Reply) void {
    if (body.len != @sizeOf(abi.fuse_release_in)) return reply.fail(.INVAL);
    const handle = fs.decode(abi.fuse_release_in, body).fh;
    if (node.opens == 0) return reply.fail(.BADF);
    if (opcode == abi.FUSE_RELEASEDIR) {
        const scan = self.getScan(node, handle) orelse return reply.fail(.BADF);
        const started = self.begin();
        scan.finish();
        self.end(.closedir, started);
    } else {
        if (!validHandle(node, handle)) return reply.fail(.BADF);
        if (handle != node.id) node.writers -= 1;
    }
    node.opens -= 1;
    self.retire(node);
}

fn list(self: *Export, node: *Node, read: abi.fuse_read_in, reply: *Reply, plus: bool) void {
    const scan = self.getScan(node, read.fh) orelse return reply.fail(.BADF);
    const stream = scan.stream.?;
    if (read.offset == 0 and scan.offset != 0) {
        c.rewinddir(stream);
        scan.pending = null;
        scan.offset = 0;
    }
    const limit = if (plus) Reply.directory_max else scan.page.len;
    const bytes = reply.payload()[0..@min(read.size, reply.capacity, limit)];
    if (read.offset != scan.offset) {
        if (plus) return reply.fail(.INVAL);
        return scan.resumePage(read.offset, bytes, reply);
    }
    scan.entries = 0;
    var used: usize = 0;
    for (0..scan.ends.len) |_| {
        c._errno().* = 0;
        const item = scan.pending orelse c.readdir(stream) orelse {
            if (c._errno().* != 0 and used == 0) return reply.fail(.IO);
            break;
        };
        const name = item.name[0..item.namlen];
        const metadata: usize = if (plus) @sizeOf(abi.fuse_entry_out) else 0;
        const prefix = metadata + @sizeOf(abi.fuse_dirent);
        const size = std.mem.alignForward(usize, prefix + name.len, 8);
        if (size > bytes.len - used) {
            scan.pending = item;
            if (used == 0) return reply.fail(.INVAL);
            break;
        }
        scan.pending = null;
        scan.offset += 1;
        const dirent = abi.fuse_dirent{
            .ino = 0,
            .off = scan.offset,
            .namelen = item.namlen,
            .type = item.type,
        };
        const dest = bytes[used..][0..size];
        // Linux v6.8 fs/fuse/readdir.c fuse_direntplus_link ignores zero nodeid.
        // Check capacity before taking a reference. On pressure or a failed
        // lookup, still return the name without granting an inode reference.
        if (plus) {
            var entry = abi.fuse_entry_out{};
            if (item.type == c.DT.DIR or item.type == c.DT.REG) {
                entry = self.resolve(node, name, true) catch .{};
                if (entry.nodeid != 0) self.prefetched +|= 1;
            }
            @memcpy(dest[0..metadata], std.mem.asBytes(&entry));
        }
        @memcpy(dest[metadata..prefix], std.mem.asBytes(&dirent));
        @memcpy(dest[prefix..][0..name.len], name);
        @memset(dest[prefix + name.len ..], 0);
        used += size;
        if (!plus) {
            scan.ends[scan.entries] = @intCast(used);
            scan.entries += 1;
        }
    }
    if (!plus) @memcpy(scan.page[0..used], bytes[0..used]);
    reply.len += @intCast(used);
}

fn testLookup(self: *Export, parent: u64, name: [:0]const u8) !u64 {
    var reply = Reply{};
    const header = fs.Input{ .nodeid = parent, .opcode = abi.FUSE_LOOKUP };
    request(self, header, name[0 .. name.len + 1], &reply);
    if (reply.status != 0) return error.LookupFailed;
    return std.mem.readInt(u64, reply.payload()[0..8], .little);
}

test "pinned root rejects missing, traversal and replaced symlink components" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/child");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "outside" });
    try tmp.dir.symLink(io, "../secret", "root/link", .{});
    const path = try tmp.dir.realPathFileAlloc(io, "root", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{};
    try std.testing.expectError(error.ExpectedAbsoluteExport, share.open("relative"));
    try share.open(path);
    defer share.deinit();
    for ([_][:0]const u8{ "missing", "link", "..", "../secret", "a\x00b", "/secret" }) |bad| {
        try std.testing.expectError(error.LookupFailed, share.testLookup(1, bad));
    }
    const child = try share.testLookup(1, "child");
    try tmp.dir.rename("root/child", tmp.dir, "moved", io);
    try tmp.dir.symLink(io, "..", "root/child", .{});
    try std.testing.expectError(error.LookupFailed, share.testLookup(child, "secret"));
    var reply = Reply{};
    share.openDir(share.find(child).?, &reply);
    try std.testing.expect(reply.status < 0);
}

fn testRead(self: *Export, id: u64, expected: []const u8) !void {
    var reply = Reply{};
    const input = abi.fuse_read_in{ .fh = id, .size = 4096 };
    request(self, .{ .nodeid = id, .opcode = abi.FUSE_READ }, std.mem.asBytes(&input), &reply);
    try std.testing.expectEqual(@as(i32, 0), reply.status);
    try std.testing.expectEqualStrings(expected, reply.payload()[0 .. reply.len - 16]);
}

test "large direct reads respect reply capacity, request size and EOF" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var share = Export{};
    try share.open(path);
    defer share.deinit();
    const data = try t.allocator.alloc(u8, Reply.payload_max + 7);
    defer t.allocator.free(data);
    for (data, 0..) |*byte, index| byte.* = @truncate(index);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "large", .data = data });
    const id = try share.testLookup(1, "large");
    const reply = try t.allocator.create(Reply);
    defer t.allocator.destroy(reply);
    reply.* = .{};
    request(&share, .{ .nodeid = id, .opcode = abi.FUSE_OPEN }, std.mem.asBytes(&abi.fuse_open_in{}), reply);
    try t.expectEqual(0, reply.status);
    const Case = struct { offset: usize, size: u32, capacity: usize, expected: usize };
    const max = Reply.payload_max;
    for ([_]Case{
        .{ .offset = 0, .size = max + 7, .capacity = max + 7, .expected = max },
        .{ .offset = 1, .size = max, .capacity = 8191, .expected = 8191 },
        .{ .offset = 3, .size = 19, .capacity = max, .expected = 19 },
        .{ .offset = max, .size = max, .capacity = max, .expected = 7 },
        .{ .offset = data.len, .size = max, .capacity = max, .expected = 0 },
    }) |case| {
        reply.* = .{ .capacity = case.capacity };
        const input = abi.fuse_read_in{ .fh = id, .offset = case.offset, .size = case.size };
        request(&share, .{ .nodeid = id, .opcode = abi.FUSE_READ }, std.mem.asBytes(&input), reply);
        try t.expectEqual(0, reply.status);
        try t.expectEqual(case.expected + 16, reply.len);
        try t.expectEqualSlices(u8, data[case.offset..][0..case.expected], reply.payload()[0..case.expected]);
    }
}

test "edits are visible, replacement changes identity and forget respects open handles" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{};
    try share.open(path);
    defer share.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "hello", .data = "before" });
    const id = try share.testLookup(1, "hello");
    const input = abi.fuse_open_in{};
    var reply = Reply{};
    request(&share, .{ .nodeid = id, .opcode = abi.FUSE_OPEN }, std.mem.asBytes(&input), &reply);
    try share.testRead(id, "before");
    try tmp.dir.writeFile(io, .{ .sub_path = "hello", .data = "edited" });
    try share.testRead(id, "edited");
    try tmp.dir.writeFile(io, .{ .sub_path = "next", .data = "replacement" });
    try tmp.dir.rename("next", tmp.dir, "hello", io);
    const next = try share.testLookup(1, "hello");
    try std.testing.expect(next != id);
    share.forget(id, 1);
    try share.testRead(id, "edited");
    reply = .{};
    const release_in = abi.fuse_release_in{ .fh = id };
    share.release(share.find(id).?, abi.FUSE_RELEASE, std.mem.asBytes(&release_in), &reply);
    try std.testing.expect(share.find(id) == null);
    reply = .{};
    request(&share, .{ .nodeid = next, .opcode = abi.FUSE_OPEN }, std.mem.asBytes(&input), &reply);
    try share.testRead(next, "replacement");
    reset(&share);
    try std.testing.expect(share.find(next) == null);
    try std.testing.expect(share.find(1) != null);
}

test "bounded directory streams paginate without skipping entries and reject writable opens" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{};
    try share.open(path);
    defer share.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "first", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second", .data = "" });
    const id = try share.testLookup(1, "first");
    var reply = Reply{};
    const write = abi.fuse_open_in{ .flags = 1 };
    request(&share, .{ .nodeid = id, .opcode = abi.FUSE_OPEN }, std.mem.asBytes(&write), &reply);
    try std.testing.expectEqual(@as(i32, -30), reply.status);
    const root = &share.nodes[0];
    for (0..max_dirs) |_| {
        reply.len = 16;
        reply.status = 0;
        share.openDir(root, &reply);
        try std.testing.expectEqual(@as(i32, 0), reply.status);
    }
    share.openDir(root, &reply);
    try std.testing.expectEqual(@as(i32, -24), reply.status);
    var read = abi.fuse_read_in{ .fh = 1, .size = 32 };
    var first: usize = 0;
    var second: usize = 0;
    for (0..8) |_| {
        reply.len = 16;
        reply.status = 0;
        share.list(root, read, &reply, false);
        try std.testing.expectEqual(@as(i32, 0), reply.status);
        if (reply.len == 16) break;
        try std.testing.expectEqual(@as(u32, 48), reply.len);
        const bytes = reply.payload();
        const length = std.mem.readInt(u32, bytes[16..20], .little);
        const name = bytes[24..][0..length];
        if (std.mem.eql(u8, name, "first")) first += 1;
        if (std.mem.eql(u8, name, "second")) second += 1;
        read.offset = std.mem.readInt(u64, bytes[8..16], .little);
    } else return error.MissingEndOfDirectory;
    try std.testing.expectEqual(@as(usize, 1), first);
    try std.testing.expectEqual(@as(usize, 1), second);
    reset(&share);
    for (share.scans) |scan| try std.testing.expect(scan.stream == null);
    try std.testing.expectEqual(@as(u32, 0), root.opens);
}

test "READDIRPLUS requires both driver and backend support and a complete INIT" {
    var share = Export{ .plus = true };
    var ram: [104]u8 = @splat(0);
    var device = fs.Device.init(&ram, 0);
    device.backend = share.backend();
    ram[0] = 104;
    ram[4] = 26;
    ram[40] = 7;
    ram[44] = 39;
    var reply = Reply{};
    try std.testing.expectEqual(@as(u32, 80), device.process(1, &ram, 80, &reply));
    try std.testing.expect(!device.plus);
    var request_bytes: [40]u8 = @splat(0);
    request_bytes[0] = 40;
    request_bytes[4] = 44;
    try std.testing.expectEqual(@as(u32, 16), device.process(1, &request_bytes, 16, &reply));
    try std.testing.expectEqual(@as(i32, -38), reply.status);
    request_bytes[4] = 38;
    try std.testing.expectEqual(@as(u32, 16), device.process(1, &request_bytes, 16, &reply));
    ram[53] = 0x60;
    try std.testing.expectEqual(@as(u32, 0), device.process(1, &ram, 79, &reply));
    try std.testing.expect(!device.plus);
    try std.testing.expectEqual(@as(u32, 80), device.process(1, &ram, 80, &reply));
    try std.testing.expect(device.plus);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0x20, 0, 0 }, reply.bytes[28..32]);
}

test "plus pagination acquires only emitted references and skips symlink metadata" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "abc" });
    try tmp.dir.symLink(io, "file", "link", .{});
    var share = Export{ .plus = true };
    try share.open(path);
    defer share.deinit();
    const root = &share.nodes[0];
    var reply = Reply{};
    share.openDir(root, &reply);
    var read = abi.fuse_read_in{ .fh = 1, .size = 160 };
    var file_id: u64 = 0;
    var link_seen = false;
    for (0..8) |_| {
        const before = share.prefetched;
        reply.len = 16;
        reply.capacity = 159;
        share.list(root, read, &reply, true);
        try std.testing.expectEqual(before, share.prefetched);
        if (reply.status == 0) break;
        try std.testing.expectEqual(@as(i32, -22), reply.status);
        reply.capacity = 160;
        reply.status = 0;
        share.list(root, read, &reply, true);
        try std.testing.expectEqual(@as(u32, 176), reply.len);
        const bytes = reply.payload();
        const id = std.mem.readInt(u64, bytes[0..8], .little);
        read.offset = std.mem.readInt(u64, bytes[136..144], .little);
        const len = std.mem.readInt(u32, bytes[144..148], .little);
        const name = bytes[152..][0..len];
        if (std.mem.eql(u8, name, "file")) {
            file_id = id;
            try std.testing.expectEqual(@as(u64, 3), std.mem.readInt(u64, bytes[48..56], .little));
        } else {
            try std.testing.expectEqual(@as(u64, 0), id);
            if (std.mem.eql(u8, name, "link")) link_seen = true;
        }
    } else return error.MissingEndOfDirectory;
    try std.testing.expect(link_seen);
    try std.testing.expect(file_id > 1);
    try std.testing.expectEqual(@as(u64, 1), share.prefetched);
    try std.testing.expectEqual(@as(usize, 2), share.live);
    share.forget(file_id, 1);
    try std.testing.expectEqual(@as(usize, 1), share.live);
}

test "speculative lookups stop at the reserve and refresh existing references" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{ .plus = true, .entry_ns = std.time.ns_per_ms };
    try share.open(path);
    defer share.deinit();
    const root = &share.nodes[0];
    for (1..cache_limit) |i| {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
        const entry = try share.resolve(root, name, true);
        try std.testing.expectEqual(@as(u32, std.time.ns_per_ms), entry.entry_valid_nsec);
    }
    const profile = try std.testing.allocator.create(Profile);
    defer std.testing.allocator.destroy(profile);
    profile.* = .{ .io = io };
    share.profile = profile;
    defer share.profile = null;
    profile.nextWalk();
    // Find a new name sharing a bucket with an unrelated cached path.
    for (0..256) |i| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "collision-{d}", .{i});
        if (share.buckets[bucket(name)] == 0) continue;
        try std.testing.expectError(error.MFILE, share.resolve(root, name, true));
        try std.testing.expectEqual(0, profile.first.totals[@backingInt(Profile.Op.plus_open)].calls);
        break;
    } else return error.NoCollision;
    const refresh = try share.resolve(root, "1", true);
    try std.testing.expectEqual(@as(u64, 2), share.find(refresh.nodeid).?.lookups);
    try tmp.dir.writeFile(io, .{ .sub_path = "extra", .data = "" });
    try std.testing.expectError(error.MFILE, share.resolve(root, "extra", true));
    try std.testing.expectEqual(cache_limit, share.live);
    const demand = try share.resolve(root, "extra", false);
    try std.testing.expectEqual(@as(u32, 0), demand.entry_valid_nsec);
    try std.testing.expectEqual(cache_limit + 1, share.live);
    try std.testing.expectEqual(0, (try share.resolve(root, "1", true)).entry_valid_nsec);
    share.refresh = true;
    const cached = try share.resolve(root, "1", true);
    try std.testing.expectEqual(refresh.nodeid, cached.nodeid);
    try std.testing.expectEqual(share.entry_ns, cached.entry_valid_nsec);
    try std.testing.expectEqual(0, (try share.resolve(root, "extra", true)).entry_valid_nsec);
    share.forget(demand.nodeid, 1);
    share.reuse = true;
    const short = try share.resolve(root, "extra", false);
    try std.testing.expectEqual(reuse_ns, short.entry_valid_nsec);
    profile.opened("extra", short.nodeid);
    profile.opened("extra", short.nodeid);
    try std.testing.expectEqual(1, profile.first.short_opens);
    share.forget(short.nodeid, 1);
    try std.testing.expectEqual(0, profile.first.short_forgets.calls);
    share.forget(short.nodeid, 1);
    try std.testing.expectEqual(1, profile.first.short_forgets.calls);
    _ = try share.resolve(root, "extra", false);
    try std.testing.expectEqual(1, profile.first.short_repeats);
    try std.testing.expectEqual(0, share.entryValidity(root, false));
    try std.testing.expectEqual(0, (try share.resolve(root, "extra", true)).entry_valid_nsec);
    try std.testing.expectEqual(1, profile.first.demanded[@backingInt(Profile.Outcome.skipped)]);
    try tmp.dir.writeFile(io, .{ .sub_path = "replacement", .data = "" });
    try tmp.dir.rename("replacement", tmp.dir, "1", io);
    try std.testing.expectError(error.MFILE, share.resolve(root, "1", true));
    const replacement = try share.resolve(root, "1", false);
    try std.testing.expect(replacement.nodeid != refresh.nodeid);
    try std.testing.expectEqual(reuse_ns, replacement.entry_valid_nsec);
    try std.testing.expectEqual(0, (try share.resolve(root, "1", true)).entry_valid_nsec);
    try std.testing.expectEqual(1, profile.first.demanded[@backingInt(Profile.Outcome.failed)]);
    profile.nextWalk();
    _ = try share.resolve(root, "1", false);
    try std.testing.expectEqual(0, profile.warm.demanded[@backingInt(Profile.Outcome.failed)]);
    reset(&share);
    try std.testing.expectEqual(@as(usize, 1), share.live);
}

test "lookup IDs survive descriptor eviction but never alias a replacement or reused slot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{};
    const profile = try std.testing.allocator.create(Profile);
    defer std.testing.allocator.destroy(profile);
    profile.* = .{ .io = io };
    share.profile = profile;
    try share.open(path);
    defer share.deinit();
    const root = &share.nodes[0];
    for (0..max_fds + 3) |i| {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "original" });
        const entry = try share.resolve(root, name, false);
        if (i == 0) {
            var reply = Reply{};
            const input = abi.fuse_open_in{};
            const header = fs.Input{ .nodeid = entry.nodeid, .opcode = abi.FUSE_OPEN };
            request(&share, header, std.mem.asBytes(&input), &reply);
            try std.testing.expectEqual(@as(i32, 0), reply.status);
        }
    }
    try std.testing.expectEqual(max_fds, share.peak_fds);
    try std.testing.expectEqual(@as(u64, 3), share.evictions);
    const pinned = share.nodes[1].id;
    share.forget(pinned, 1);
    try share.testRead(pinned, "original");
    const old = share.nodes[2].id;
    try tmp.dir.writeFile(io, .{ .sub_path = "new", .data = "replacement" });
    try tmp.dir.rename("new", tmp.dir, "1", io);
    try std.testing.expectError(error.Stale, share.ensureFd(share.find(old).?));
    const fresh = try share.testLookup(1, "1");
    try std.testing.expect(fresh != old);
    share.forget(old, 1);
    try std.testing.expectEqual(fresh, try share.testLookup(1, "1"));
    try tmp.dir.deleteFile(io, "2");
    try std.testing.expectError(error.Stale, share.ensureFd(&share.nodes[3]));
    try share.ensureFd(&share.nodes[4]);
    try std.testing.expectEqual(@as(u64, 1), share.reopens);
    try std.testing.expectEqual(3, profile.first.totals[@backingInt(Profile.Op.reopen)].calls);
    try std.testing.expectEqual(1, profile.first.resident);
    try std.testing.expectEqual(share.evictions, profile.first.totals[@backingInt(Profile.Op.evict)].calls);
    try tmp.dir.writeFile(io, .{ .sub_path = "again", .data = "" });
    const reused = try share.testLookup(1, "again");
    try std.testing.expectEqual(old % max_nodes, reused % max_nodes);
    try std.testing.expect(share.find(old) == null);
    share.forget(old, 1);
    try std.testing.expect(share.find(reused) != null);
    reset(&share);
    try std.testing.expectEqual(max_fds, share.free_fds.count());
    try std.testing.expect(share.find(pinned) == null);
    try std.testing.expect(pinned != try share.testLookup(1, "0"));
}

test "pinned descriptors return MFILE and recover after release" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{};
    try share.open(path);
    defer share.deinit();
    var reply = Reply{};
    const input = abi.fuse_open_in{};
    var header = fs.Input{ .opcode = abi.FUSE_OPEN };
    for (0..max_fds + 1) |i| {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "test" });
        const entry = try share.resolve(&share.nodes[0], name, false);
        header.nodeid = entry.nodeid;
        reply.len = 16;
        request(&share, header, std.mem.asBytes(&input), &reply);
        if (i < max_fds) try std.testing.expectEqual(@as(i32, 0), reply.status);
    }
    try std.testing.expectEqual(@as(i32, -24), reply.status);
    try std.testing.expectEqual(@as(u64, 0), share.evictions);
    const first = &share.nodes[1];
    try share.testRead(first.id, "test");
    const release_in = abi.fuse_release_in{ .fh = first.id };
    reply.status = 0;
    share.release(first, abi.FUSE_RELEASE, std.mem.asBytes(&release_in), &reply);
    request(&share, header, std.mem.asBytes(&input), &reply);
    try std.testing.expectEqual(@as(i32, 0), reply.status);
    try std.testing.expectEqual(@as(u64, 1), share.evictions);
    try share.testRead(header.nodeid, "test");
}

test "long nested paths survive parent retirement and confined reopen" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{};
    try share.open(path);
    defer share.deinit();

    const parent: [96:0]u8 = @splat('p');
    const file: [100:0]u8 = @splat('m');
    try tmp.dir.createDir(io, &parent, .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = &(parent ++ "/".* ++ file), .data = "value" });
    const parent_id = try share.testLookup(1, &parent);
    const node = share.find(parent_id).?;
    const oversized: [927]u8 = @splat('x');
    try std.testing.expectError(error.NAMETOOLONG, share.resolve(node, &oversized, false));
    const file_id = try share.testLookup(parent_id, &file);
    share.forget(parent_id, 1);
    try std.testing.expect(share.find(parent_id) == null);
    try std.testing.expectEqual(@as(usize, 4), share.paths.live);

    // Cycle past the descriptor budget so the worker must reconstruct the path.
    for (0..max_fds + 1) |i| {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "file{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
        _ = try share.resolve(&share.nodes[0], name, false);
    }
    const child = share.find(file_id).?;
    try std.testing.expect(child.fd < 0);
    try share.ensureFd(child);
    const next_parent = try share.testLookup(1, &parent);
    try std.testing.expectEqual(file_id, try share.testLookup(next_parent, &file));
    share.forget(file_id, 2);
    try std.testing.expect(share.find(file_id) == null);
    reset(&share);
    try std.testing.expectEqual(@as(usize, 0), share.paths.live);
}

test "path pressure reserves demand space and a failed insertion returns its node slot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{ .entry_ns = std.time.ns_per_ms, .reuse = true };
    try share.open(path);
    defer share.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "test", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "next", .data = "" });
    const root = &share.nodes[0];
    for (0..PathPool.capacity - 1) |_| _ = try share.paths.store("x");
    try std.testing.expectError(error.MFILE, share.resolve(root, "test", true));
    const entry = try share.resolve(root, "test", false);
    try std.testing.expectEqual(@as(u32, 0), entry.entry_valid_nsec);
    const free_before = share.free.count();
    try std.testing.expectError(error.MFILE, share.resolve(root, "next", false));
    try std.testing.expectEqual(free_before, share.free.count());
    try std.testing.expectEqual(entry.nodeid, try share.testLookup(1, "test"));
    share.forget(entry.nodeid, 2);
    const next = try share.testLookup(1, "next");
    try std.testing.expect(next != entry.nodeid);
    try std.testing.expect(share.find(entry.nodeid) == null);
}

test "short demand validity stops before transient slots and respects disabled caching" {
    var share = Export{ .reuse = true, .live = reuse_limit };
    const file = Node{};
    try std.testing.expectEqual(0, share.entryValidity(&file, false));
    share.entry_ns = std.time.ns_per_ms;
    try std.testing.expectEqual(reuse_ns, share.entryValidity(&file, false));
    share.live += 1;
    try std.testing.expectEqual(0, share.entryValidity(&file, false));
}

test "verified refresh survives path pressure without admitting replacement generations" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var share = Export{ .entry_ns = std.time.ns_per_ms, .refresh = true };
    try share.open(path);
    defer share.deinit();
    const root = &share.nodes[0];
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "a" });
    const original = try share.resolve(root, "file", true);
    for (share.paths.live..PathPool.capacity - reserve) |_| {
        _ = try share.paths.store("x");
    }
    const blocks = share.paths.live;
    const cached = try share.resolve(root, "file", false);
    try std.testing.expectEqual(original.nodeid, cached.nodeid);
    try std.testing.expectEqual(share.entry_ns, cached.entry_valid_nsec);
    try std.testing.expectEqual(blocks, share.paths.live);

    // Keep the old generation referenced across more changes than fit in
    // the reserve, releasing each transient replacement before the next.
    for (0..2 * reserve) |_| {
        try tmp.dir.writeFile(io, .{ .sub_path = "new", .data = "b" });
        try tmp.dir.rename("new", tmp.dir, "file", io);
        try std.testing.expectError(error.MFILE, share.resolve(root, "file", true));
        const next = try share.resolve(root, "file", false);
        try std.testing.expect(next.nodeid != original.nodeid);
        try std.testing.expectEqual(0, next.entry_valid_nsec);
        try std.testing.expectEqual(0, (try share.resolve(root, "file", true)).entry_valid_nsec);
        share.forget(next.nodeid, 2);
        try std.testing.expect(share.find(next.nodeid) == null);
        try std.testing.expectEqual(blocks, share.paths.live);
    }
    share.forget(original.nodeid, 2);
    try std.testing.expectEqual(1, share.live);
}

test "a short directory consumer resumes on whole names without moving the host cursor" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    for ([_][]const u8{ "aa", "bb", "cc", "dd" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var share = Export{};
    try share.open(path);
    defer share.deinit();
    const root = &share.nodes[0];
    var reply = Reply{};
    share.openDir(root, &reply);
    try std.testing.expectEqual(0, reply.status);
    reply = .{};
    var read = abi.fuse_read_in{ .fh = 1, .size = 128 };
    share.list(root, read, &reply, false);
    try std.testing.expectEqual(144, reply.len);
    const original = reply.payload()[0..128].*;
    read.offset = 1;
    read.size = 31;
    reply = .{};
    share.list(root, read, &reply, false);
    try std.testing.expect(reply.status < 0);
    read.size = 64;
    reply = .{};
    share.list(root, read, &reply, false);
    try std.testing.expectEqual(80, reply.len);
    try std.testing.expectEqualSlices(u8, original[32..96], reply.payload()[0..64]);
    try std.testing.expectEqual(4, share.scans[0].offset);
    read.offset = 3;
    reply = .{};
    share.list(root, read, &reply, false);
    try std.testing.expectEqual(48, reply.len);
    try std.testing.expectEqualSlices(u8, original[96..], reply.payload()[0..32]);
    read.offset = std.math.maxInt(u64);
    reply = .{};
    share.list(root, read, &reply, false);
    try std.testing.expect(reply.status < 0);
}

test "fresh directory lookup after replacement cannot reopen the displaced directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/file", .data = "old" });
    var share = Export{ .attr_ns = std.time.ns_per_ms };
    try share.open(path);
    defer share.deinit();
    const old = try share.testLookup(1, "pkg");
    const original = try share.testLookup(old, "file");
    try tmp.dir.rename("pkg", tmp.dir, "moved", io);
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/file", .data = "new" });
    var reply = Reply{};
    share.openDir(share.find(old).?, &reply);
    try std.testing.expect(reply.status < 0);
    const current = try share.testLookup(1, "pkg");
    try std.testing.expect(old != current);
    const updated = try share.testLookup(current, "file");
    try std.testing.expect(original != updated);
    reply = .{};
    const input = abi.fuse_open_in{};
    request(&share, .{ .nodeid = updated, .opcode = abi.FUSE_OPEN }, std.mem.asBytes(&input), &reply);
    try std.testing.expectEqual(0, reply.status);
    try share.testRead(updated, "new");
}

// Scale-only build pipe. One subscription, scoped to the active build
// generation. ID = (generation - 1) * 3 + zero-based attempt.
pub const Publication = struct {
    pub const arm = 64;
    pub const complete = 160;
    pub const count = 60;
    pub const cancel = 252;
    pub const timeout = 253;

    pub fn isCompletion(byte: u8) bool {
        return byte >= complete and byte < complete + count;
    }

    fn isArm(byte: u8) bool {
        return byte >= arm and byte < arm + count;
    }

    armed: ?u8 = null,
    retired: ?u8 = null,
    deadline: u64 = 0,
    ignored: u8 = 0,

    // Owned solely by the pipe reader. The vCPU sees only the winning
    // completion or timeout via the existing one-slot mailbox.
    pub fn signal(self: *Publication, byte: u8, step: u8, now: u64) !?u8 {
        if (byte == cancel) {
            // The sole pipe writer cancels its currently armed wait. A
            // cancellation crossing the timeout must not enqueue a second reply.
            self.retired = self.armed orelse return null;
            self.armed = null;
            return cancel;
        }
        if (isArm(byte)) {
            const id = byte - arm;
            if (step != id / 3 + 1 or self.armed != null) return error.BadArm;
            if (self.retired) |last| {
                if (id <= last) return error.BadArm;
            }
            self.armed = id;
            self.deadline = now +| 100 * std.time.ns_per_ms;
            return null;
        }
        if (isCompletion(byte)) {
            const id = byte - complete;
            if (self.armed != id) {
                if (self.ignored == 32) return error.TooManySignals;
                self.ignored += 1;
                return self.expire(now);
            }
            self.armed = null;
            self.retired = id;
            return if (now >= self.deadline) timeout else byte;
        }
        if (self.armed != null) return error.PendingPublication;
        return byte;
    }

    pub fn expire(self: *Publication, now: u64) ?u8 {
        if (self.armed == null or now < self.deadline) return null;
        self.retired = self.armed;
        self.armed = null;
        return timeout;
    }
};

// Scale fixture only. macOS 27.2 SDK poll.h and unistd.h. The worker
// borrows a single-reader pipe until joined. EOF cancels outstanding reads.
pub fn awaitGeneration(fd: c_int, previous: u8, timeout_ms: c_int) !u8 {
    return awaitSignal(fd, previous, timeout_ms, false);
}

pub fn awaitSignal(fd: c_int, previous: u8, timeout_ms: c_int, allow_cancel: bool) !u8 {
    return awaitFixtureSignal(fd, previous, timeout_ms, allow_cancel, false);
}

pub fn awaitFixtureSignal(
    fd: c_int,
    previous: u8,
    timeout_ms: c_int,
    allow_cancel: bool,
    build: bool,
) !u8 {
    if (previous >= 23) return error.End;
    var event = sdk.struct_pollfd{ .fd = fd, .events = sdk.POLLIN };
    for (0..4) |_| {
        const n = sdk.poll(&event, 1, timeout_ms);
        if (n == 0) return error.Timeout;
        if (n != 1) return error.Poll;
        var bytes: [1]u8 = undefined;
        const count = c.read(fd, &bytes, 1);
        if (count == 0) return error.Cancelled;
        if (count != 1) return error.Read;
        const byte = bytes[0];
        // Scale build pipe only: arm and completion for 20 edits x 3 attempts.
        if (build and (Publication.isArm(byte) or Publication.isCompletion(byte) or
            byte == Publication.cancel))
            return byte;
        if (allow_cancel and previous >= 1 and previous <= 20 and byte == previous + 128) return byte;
        if (byte == previous and previous != 0) continue;
        if (byte != previous + 1) return error.OutOfOrder;
        return byte;
    }
    return error.TooManySignals;
}

test "scale notification survives early delivery, bounds duplicates and cancels on EOF" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(0, c.pipe(&fds));
    defer _ = c.close(fds[0]);
    {
        defer _ = c.close(fds[1]);
        try std.testing.expectError(error.Timeout, awaitGeneration(fds[0], 0, 0));
        const signals = [_]u8{ 1, 1, 2, 4, 2, 2, 2, 2 };
        try std.testing.expectEqual(@as(isize, signals.len), c.write(fds[1], &signals, signals.len));
        try std.testing.expectEqual(1, try awaitGeneration(fds[0], 0, 0));
        try std.testing.expectEqual(2, try awaitGeneration(fds[0], 1, 0));
        try std.testing.expectError(error.OutOfOrder, awaitGeneration(fds[0], 2, 0));
        try std.testing.expectError(error.TooManySignals, awaitGeneration(fds[0], 2, 0));
    }
    try std.testing.expectError(error.Cancelled, awaitGeneration(fds[0], 2, 0));
}

test "cancellation tags require the active edit and explicit stream mode" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(0, c.pipe(&fds));
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    const tags = [_]u8{ 129, 129, 130, 131, 149 };
    try std.testing.expectEqual(@as(isize, tags.len), c.write(fds[1], &tags, tags.len));
    try std.testing.expectError(error.OutOfOrder, awaitGeneration(fds[0], 1, 0));
    try std.testing.expectError(error.OutOfOrder, awaitSignal(fds[0], 2, 0, true));
    try std.testing.expectEqual(130, try awaitSignal(fds[0], 2, 0, true));
    try std.testing.expectError(error.OutOfOrder, awaitSignal(fds[0], 2, 0, true));
    try std.testing.expectError(error.OutOfOrder, awaitSignal(fds[0], 21, 0, true));
}

test "publication tags bind to a single generation and attempt" {
    var pub_state = Publication{};
    try std.testing.expectError(error.BadArm, pub_state.signal(67, 1, 0));
    try std.testing.expectEqual(null, try pub_state.signal(67, 2, 0));
    try std.testing.expectError(error.BadArm, pub_state.signal(68, 2, 1));
    try std.testing.expectEqual(null, try pub_state.signal(162, 2, 2));
    try std.testing.expectEqual(163, (try pub_state.signal(163, 2, 3)).?);
    try std.testing.expectEqual(null, try pub_state.signal(163, 2, 4));
    try std.testing.expectError(error.BadArm, pub_state.signal(67, 2, 5));
    try std.testing.expectEqual(null, try pub_state.signal(68, 2, 6));
    try std.testing.expectEqual(null, try pub_state.signal(163, 2, 7));
    try std.testing.expectEqual(164, (try pub_state.signal(164, 2, 8)).?);
}

test "timeout retires the publication and late delivery cannot wake a retry" {
    var state = Publication{};
    _ = try state.signal(64, 1, 0);
    try std.testing.expectError(error.PendingPublication, state.signal(2, 1, 1));
    try std.testing.expectEqual(null, state.expire(state.deadline - 1));
    try std.testing.expectEqual(253, state.expire(state.deadline).?);
    try std.testing.expectEqual(null, state.expire(state.deadline));
    _ = try state.signal(65, 1, state.deadline);
    try std.testing.expectEqual(null, try state.signal(160, 1, state.deadline - 1));
    try std.testing.expectEqual(253, (try state.signal(161, 1, state.deadline)).?);
    for (1..32) |_| try std.testing.expectEqual(null, try state.signal(161, 1, state.deadline));
    try std.testing.expectError(error.TooManySignals, state.signal(161, 1, state.deadline));
}

test "cancelling a publication retires its ID before the next wait" {
    var state = Publication{};
    _ = try state.signal(67, 2, 0);
    try std.testing.expectEqual(Publication.cancel, (try state.signal(Publication.cancel, 2, 1)).?);
    try std.testing.expectEqual(null, state.expire(state.deadline));
    _ = try state.signal(68, 2, 2);
    try std.testing.expectEqual(null, try state.signal(163, 2, 3));
    try std.testing.expectEqual(164, (try state.signal(164, 2, 4)).?);
    try std.testing.expectEqual(null, try state.signal(Publication.cancel, 2, 5));
}

// Linux v6.8 include/uapi/linux/fuse.h, protocol 7.31. Like read handles,
// writers share the pinned inode until the last matching RELEASE.
const write_bit: u64 = 1 << 63;
const Created = extern struct { entry: abi.fuse_entry_out, opened: abi.fuse_open_out };
comptime {
    std.debug.assert(@sizeOf(Created) == 144);
    std.debug.assert(@sizeOf(abi.fuse_write_in) == 40);
    std.debug.assert(@offsetOf(abi.fuse_write_in, "size") == 16);
}

fn writable(self: *Export) bool {
    if (self.nodes[0].id < project_id or self.access.load(.acquire) != 2) return false;
    if (self.cache == null) return true;
    const changes = self.changes orelse return false;
    return Generation.isBalanced(changes.mode);
}

fn validHandle(node: *Node, handle: u64) bool {
    if (node.directory) return false;
    if (handle == node.id) return node.opens > node.writers;
    return handle == node.id | write_bit and node.writers != 0;
}

fn openWriter(self: *Export, node: *Node) ?c_int {
    var buffer: PathPool.Buffer = undefined;
    const relative = self.paths.load(node.path, &buffer);
    const fd = c.openat(self.nodes[0].fd, relative.ptr, @bitCast(confined | sdk.O_RDWR));
    if (fd < 0) return null;
    var stat: c.Stat = undefined;
    if (c.fstat(fd, &stat) == 0 and c.S.ISREG(stat.mode) and stat.nlink == 1 and
        std.meta.eql(node.identity, Identity.from(&stat))) return fd;
    close(fd);
    return null;
}

fn invalidateReaders(self: *Export, node: *Node) void {
    const cache = self.cache orelse return;
    if (node.fd >= 0) cache.stamps[node.fd_slot] = null;
    self.changes.?.invalidate(node.id);
}

fn installWriter(self: *Export, node: *Node, fd: c_int, reply: *Reply) void {
    if (node.fd >= 0) {
        // Closing the old descriptor drops its watches and queued edits.
        // Arm the replacement first. A failed registration poisons reuse.
        if (self.cache != null and node.opens > node.writers) {
            if (!self.changes.?.watch(fd, node.id)) {
                std.debug.assert(self.changes.?.page.generation.load(.acquire) == 0);
            }
        }
        close(node.fd);
        node.fd = fd;
        self.invalidateReaders(node);
    } else if (!self.attach(node, fd)) {
        close(fd);
        return reply.fail(.MFILE);
    }
    node.opens += 1;
    node.writers += 1;
    reply.put(writerHandle(node));
}

fn writerHandle(node: *Node) abi.fuse_open_out {
    return .{ .fh = node.id | write_bit, .open_flags = abi.FOPEN_DIRECT_IO };
}

fn writeData(self: *Export, node: *Node, body: []const u8, reply: *Reply) void {
    const prefix = @sizeOf(abi.fuse_write_in);
    if (body.len < prefix or reply.capacity < @sizeOf(abi.fuse_write_out)) return reply.fail(.INVAL);
    const input = fs.decode(abi.fuse_write_in, body[0..prefix]);
    const data = body[prefix..];
    if (input.size != data.len or data.len > fs.max_write or
        input.offset > std.math.maxInt(i64) - data.len) return reply.fail(.INVAL);
    if (input.fh == node.id or !validHandle(node, input.fh)) return reply.fail(.BADF);
    const count = c.pwrite(node.fd, data.ptr, data.len, @intCast(input.offset));
    if (count < 0) return reply.fail(.IO);
    self.invalidateReaders(node);
    reply.put(abi.fuse_write_out{ .size = @intCast(count) });
}

fn resize(self: *Export, node: *Node, body: []const u8, reply: *Reply) void {
    if (node.directory or body.len != @sizeOf(abi.fuse_setattr_in) or
        reply.capacity < @sizeOf(abi.fuse_attr_out)) return reply.fail(.INVAL);
    const input = fs.decode(abi.fuse_setattr_in, body);
    const supported: u32 = abi.FATTR_SIZE | abi.FATTR_FH | abi.FATTR_LOCKOWNER | abi.FATTR_KILL_SUIDGID;
    if (input.valid & abi.FATTR_SIZE == 0 or input.valid & ~supported != 0) return reply.fail(.PERM);
    if (input.size > std.math.maxInt(i64)) return reply.fail(.INVAL);
    const handle = input.valid & abi.FATTR_FH != 0;
    if (handle and (input.fh == node.id or !validHandle(node, input.fh))) return reply.fail(.BADF);
    const fd = if (handle) node.fd else self.openWriter(node) orelse return reply.fail(.ACCES);
    defer if (!handle) close(fd);
    var stat: c.Stat = undefined;
    if (c.ftruncate(fd, @intCast(input.size)) != 0) return reply.fail(.IO);
    self.invalidateReaders(node);
    if (c.fstat(fd, &stat) != 0) return reply.fail(.IO);
    reply.put(abi.fuse_attr_out{ .attr = self.attr(node.id, stat) });
}

fn mutate(self: *Export, node: *Node, opcode: u32, body: []const u8, reply: *Reply) void {
    if (!self.writable()) return reply.fail(.ROFS);
    switch (opcode) {
        abi.FUSE_WRITE => self.writeData(node, body, reply),
        abi.FUSE_SETATTR => self.resize(node, body, reply),
        abi.FUSE_CREATE => self.create(node, body, reply),
        abi.FUSE_MKDIR, abi.FUSE_RMDIR => self.directoryChange(node, opcode, body, reply),
        else => self.changeName(node, opcode, body, reply),
    }
}

// Linux v6.8 include/uapi/linux/fuse.h, FUSE_MKDIR and FUSE_RMDIR.
// As for CREATE, guest mode bits do not grant access to other Mac users.
fn directoryChange(self: *Export, parent: *Node, opcode: u32, body: []const u8, reply: *Reply) void {
    const create_dir = opcode == abi.FUSE_MKDIR;
    const prefix: usize = if (create_dir) @sizeOf(abi.fuse_mkdir_in) else 0;
    if (body.len <= prefix or body[body.len - 1] != 0) return reply.fail(.INVAL);
    var buffer: PathPool.Buffer = undefined;
    const path = self.childPath(parent, body[prefix .. body.len - 1], &buffer) catch return reply.fail(.INVAL);
    const root = self.nodes[0].fd;
    if (parent != &self.nodes[0]) {
        var parent_buffer: PathPool.Buffer = undefined;
        const relative = self.paths.load(parent.path, &parent_buffer);
        const fd = sdk.openat(root, relative.ptr, confined | sdk.O_DIRECTORY);
        if (fd < 0) return reply.fail(.STALE);
        defer close(fd);
        if (!parent.identity.matches(fd)) return reply.fail(.STALE);
    }
    if (!create_dir) {
        if (sdk.unlinkat(root, path.ptr, sdk.AT_RESOLVE_BENEATH | sdk.AT_SYMLINK_NOFOLLOW_ANY | sdk.AT_REMOVEDIR) != 0)
            return reply.fail(directoryError());
        return;
    }
    if (reply.capacity < @sizeOf(abi.fuse_entry_out)) return reply.fail(.INVAL);
    if (self.live >= cache_limit or self.paths.pressured(reserve)) return reply.fail(.MFILE);
    if (makeDirectory(root, path)) |err| return reply.fail(err);
    const entry = self.resolvePath(path, false) catch return reply.fail(.IO);
    if (!self.find(entry.nodeid).?.directory) {
        self.forget(entry.nodeid, 1);
        return reply.fail(.STALE);
    }
    reply.put(entry);
}

// macOS SDK sys/stat.h mkdirat has no RESOLVE_BENEATH. Create a single
// component at the pinned root, then install nested directories with the
// same atomic, symlink-free path walk as rename. Never use a moved parent.
fn makeDirectory(root: c_int, path: [:0]const u8) ?std.os.linux.E {
    if (std.mem.indexOfScalar(u8, path, '/') == null) {
        if (sdk.mkdirat(root, path.ptr, 0o700) != 0) return directoryError();
        return null;
    }
    var nonce: [16]u8 = undefined;
    sdk.arc4random_buf(&nonce, nonce.len);
    const temp = ".wick-mkdir-" ++ std.fmt.bytesToHex(nonce, .lower) ++ "\x00";
    if (sdk.mkdirat(root, temp, 0o700) != 0) return directoryError();
    const flags = sdk.RENAME_RESOLVE_BENEATH | sdk.RENAME_NOFOLLOW_ANY | sdk.RENAME_EXCL;
    if (sdk.renameatx_np(root, temp, root, path.ptr, flags) == 0) return null;
    const err = directoryError();
    _ = sdk.unlinkat(root, temp, sdk.AT_REMOVEDIR);
    return err;
}

fn directoryError() std.os.linux.E {
    return switch (c._errno().*) {
        sdk.EEXIST => .EXIST,
        sdk.ENOENT => .NOENT,
        sdk.ENOTDIR => .NOTDIR,
        sdk.ENOTEMPTY => .NOTEMPTY,
        sdk.ENOSPC => .NOSPC,
        sdk.EROFS => .ROFS,
        sdk.ENAMETOOLONG => .NAMETOOLONG,
        else => .ACCES,
    };
}

fn create(self: *Export, parent: *Node, body: []const u8, reply: *Reply) void {
    const prefix = @sizeOf(abi.fuse_create_in);
    if (reply.capacity < @sizeOf(Created) or body.len <= prefix or body[body.len - 1] != 0)
        return reply.fail(.INVAL);
    const input = fs.decode(abi.fuse_create_in, body[0..prefix]);
    if (input.flags & 3 == 3) return reply.fail(.INVAL);
    var buffer: PathPool.Buffer = undefined;
    const path = self.childPath(parent, body[prefix .. body.len - 1], &buffer) catch return reply.fail(.INVAL);
    if (self.live >= cache_limit or self.paths.pressured(reserve)) return reply.fail(.MFILE);
    const flags = confined | sdk.O_CREAT | sdk.O_EXCL | sdk.O_RDWR;
    const fd = sdk.openat(self.nodes[0].fd, path.ptr, flags, @as(c_uint, 0o600));
    if (fd < 0) return reply.fail(if (c._errno().* == sdk.EEXIST) .EXIST else .ACCES);
    var installed = false;
    defer if (!installed) close(fd);
    const entry = self.resolvePath(path, false) catch return reply.fail(.IO);
    const node = self.find(entry.nodeid).?;
    if (!node.identity.matches(fd) or node.fd < 0 or node.opens == std.math.maxInt(u16)) {
        self.forget(entry.nodeid, 1);
        return reply.fail(.STALE);
    }
    const writer = input.flags & 3 != 0;
    if (writer) {
        close(node.fd);
        node.fd = fd;
        installed = true;
        node.writers += 1;
    }
    node.opens += 1;
    const opened: abi.fuse_open_out = if (writer) writerHandle(node) else .{ .fh = node.id, .open_flags = abi.FOPEN_DIRECT_IO };
    reply.put(Created{ .entry = entry, .opened = opened });
}

// macOS 27.2 SDK sys/stdio.h and sys/fcntl.h. Both operands must be
// resolved by the kernel beneath the pinned root, including intermediate names.
fn changeName(self: *Export, parent: *Node, opcode: u32, body: []const u8, reply: *Reply) void {
    if (body.len == 0 or body[body.len - 1] != 0) return reply.fail(.INVAL);
    var first: PathPool.Buffer = undefined;
    const root = self.nodes[0].fd;
    if (opcode == abi.FUSE_UNLINK) {
        const path = self.childPath(parent, body[0 .. body.len - 1], &first) catch return reply.fail(.INVAL);
        if (sdk.unlinkat(root, path.ptr, sdk.AT_RESOLVE_BENEATH | sdk.AT_SYMLINK_NOFOLLOW_ANY) != 0)
            return reply.fail(.ACCES);
        return;
    }
    const modern = opcode == abi.FUSE_RENAME2;
    const prefix: usize = if (modern) @sizeOf(abi.fuse_rename2_in) else @sizeOf(abi.fuse_rename_in);
    if (body.len <= prefix) return reply.fail(.INVAL);
    const dest = fs.decode(abi.fuse_rename_in, body[0..@sizeOf(abi.fuse_rename_in)]);
    const target = self.find(dest.newdir) orelse return reply.fail(.NOENT);
    var flags: c_uint = sdk.RENAME_RESOLVE_BENEATH | sdk.RENAME_NOFOLLOW_ANY;
    if (modern) switch (fs.decode(abi.fuse_rename2_in, body[0..prefix]).flags) {
        0 => {},
        1 => flags |= sdk.RENAME_EXCL, // Linux v6.8 include/uapi/linux/fs.h RENAME_NOREPLACE
        else => return reply.fail(.INVAL),
    };
    const names = body[prefix .. body.len - 1];
    const separator = std.mem.indexOfScalar(u8, names, 0) orelse return reply.fail(.INVAL);
    var second: PathPool.Buffer = undefined;
    const from = self.childPath(parent, names[0..separator], &first) catch return reply.fail(.INVAL);
    const to = self.childPath(target, names[separator + 1 ..], &second) catch return reply.fail(.INVAL);
    if (sdk.renameatx_np(root, from.ptr, root, to.ptr, flags) != 0)
        return reply.fail(if (c._errno().* == sdk.EEXIST) .EXIST else .ACCES);
}

test "cache watches expire on edits, replacement, revocation and reset" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var root = Export{};
    try root.open(path);
    defer root.deinit();
    var tree = Export{};
    try tree.adoptProject(try pin(path));
    root.project = &tree;
    try tree.enableCacheProbe(false);
    try t.expect(root.backend().buffered_reads);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "old" });
    tree.access.store(1, .release);
    const id = try root.testLookup(project_id, "file");
    const open_request = fs.Input{ .nodeid = id, .opcode = abi.FUSE_OPEN };
    const input = std.mem.asBytes(&abi.fuse_open_in{});
    var reply = Reply{};
    for ([_]u32{ 0, abi.FOPEN_KEEP_CACHE, 0 }, 0..) |flags, index| {
        if (index == 2) try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "new" });
        reply = .{};
        request(&root, open_request, input, &reply);
        try t.expectEqual(0, reply.status);
        try t.expectEqual(flags, std.mem.readInt(u32, reply.payload()[8..12], .little));
        tree.access.store(0, .release);
        reply = .{};
        request(&root, open_request, input, &reply);
        try t.expect(reply.status < 0);
        reply = .{};
        const release_in = abi.fuse_release_in{ .fh = id };
        request(&root, .{ .nodeid = id, .opcode = abi.FUSE_RELEASE }, std.mem.asBytes(&release_in), &reply);
        try t.expectEqual(0, reply.status);
        tree.access.store(1, .release);
    }
    try tmp.dir.rename("file", tmp.dir, "old", t.io);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "alt" });
    reply = .{};
    request(&root, open_request, input, &reply);
    try t.expectEqual(-@as(i32, @backingInt(std.os.linux.E.STALE)), reply.status);
    try t.expect(try root.testLookup(project_id, "file") != id);
    reset(&root);
    for (tree.cache.?.stamps) |stamp| try t.expect(stamp == null);
}

test "writer upgrade preserves held reader watches and direct writer grants" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var page: Generation.Page align(16384) = .{};
    var changes: Generation = undefined;
    try changes.start(t.io, &page, .balanced);
    defer changes.stop();
    var root = Export{};
    try root.open(path);
    defer root.deinit();
    var tree = Export{};
    try tree.adoptProject(try pin(path));
    root.project = &tree;
    try tree.enableCacheProbe(false);
    tree.access.store(2, .release);
    try t.expect(!tree.writable());
    tree.changes = &changes;

    const file = try tmp.dir.createFile(t.io, "file", .{});
    defer file.close(t.io);
    const id = try root.testLookup(project_id, "file");
    const stamp = &page.buckets[id % page.buckets.len];
    const header = fs.Input{ .nodeid = id, .opcode = abi.FUSE_OPEN };
    var reply = Reply{};
    request(&root, header, std.mem.asBytes(&abi.fuse_open_in{}), &reply);
    try t.expectEqual(0, reply.status);
    const reader_flags = std.mem.readInt(u32, reply.payload()[8..12], .little);
    try t.expectEqual(Generation.tracked | Generation.balanced | Generation.adaptive, reader_flags);

    reply = .{};
    const writer = abi.fuse_open_in{ .flags = 2 };
    request(&root, header, std.mem.asBytes(&writer), &reply);
    try t.expectEqual(0, reply.status);
    const writer_flags = std.mem.readInt(u32, reply.payload()[8..12], .little);
    try t.expectEqual(@as(u32, abi.FOPEN_DIRECT_IO), writer_flags);
    try t.expectEqual(2, stamp.load(.acquire));
    try file.writePositionalAll(t.io, "host", 0);
    try t.expectEqual(1, Generation.validate(&changes));
    try t.expectEqual(3, stamp.load(.acquire));
    tree.access.store(1, .release);
    try t.expect(!tree.writable());
}

test "project mutations require a live grant, complete input and a writer handle" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "work", .default_dir);
    try tmp.dir.createDir(t.io, "stage", .default_dir);
    const path = try tmp.dir.realPathFileAlloc(t.io, "work", t.allocator);
    defer t.allocator.free(path);
    const stage = try tmp.dir.realPathFileAlloc(t.io, "stage", t.allocator);
    defer t.allocator.free(stage);
    var root = Export{};
    try root.open(stage);
    defer root.deinit();
    const store = std.Io.Dir{ .handle = root.nodes[0].fd };
    var tree = Export{};
    try t.expectError(error.ProjectOverlap, tree.openProject(t.io, stage, &root, store, null));
    tree = .{};
    try tree.openProject(t.io, path, &root, store, null);
    root.project = &tree;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "work/file", .data = "safe" });
    try t.expectError(error.LookupFailed, root.testLookup(1, "project"));
    tree.access.store(1, .release);
    const parent = try root.testLookup(1, "project");
    try t.expectEqual(project_id, parent);
    const first = try tree.resolve(&tree.nodes[0], "file", false);
    tree.forget(first.nodeid, 1);
    const second = try tree.resolve(&tree.nodes[0], "file", false);
    try t.expect(first.nodeid != second.nodeid);
    try t.expectEqual(first.attr.ino, second.attr.ino);
    try t.expect(second.attr.ctime > 0);
    const id = second.nodeid;
    const open_header = fs.Input{ .nodeid = id, .opcode = abi.FUSE_OPEN };
    const input = abi.fuse_open_in{ .flags = 2 };
    var reply = Reply{};
    request(&root, open_header, std.mem.asBytes(&input), &reply);
    try t.expect(reply.status < 0);
    tree.access.store(2, .release);
    reply = .{};
    request(&root, open_header, std.mem.asBytes(&input), &reply);
    try t.expectEqual(0, reply.status);
    const handle = std.mem.readInt(u64, reply.payload()[0..8], .little);
    const header = fs.Input{ .nodeid = id, .opcode = abi.FUSE_WRITE };
    var data: [41]u8 = @splat(0);
    std.mem.writeInt(u64, data[0..8], handle, .little);
    data[16] = 1;
    data[40] = 'X';
    for (0..5) |i| {
        var bad = data;
        reply = .{};
        switch (i) {
            0 => bad[16] = 2,
            1 => reply.capacity = 7,
            2 => std.mem.writeInt(u64, bad[0..8], id, .little),
            3 => @memset(bad[8..16], 255),
            4 => tree.access.store(1, .release),
            else => unreachable,
        }
        request(&root, header, &bad, &reply);
        try t.expect(reply.status < 0);
    }
    const contents = try tmp.dir.readFileAlloc(t.io, "work/file", t.allocator, .limited(5));
    defer t.allocator.free(contents);
    try t.expectEqualStrings("safe", contents);
    tree.access.store(2, .release);
    const prefix = @sizeOf(abi.fuse_write_in);
    const batch = try t.allocator.alloc(u8, prefix + fs.max_write + 1);
    defer t.allocator.free(batch);
    @memset(batch[prefix..], 'X');
    for ([_]u32{ fs.max_write + 1, fs.max_write }) |size| {
        const write = abi.fuse_write_in{ .fh = handle, .size = size };
        @memcpy(batch[0..prefix], std.mem.asBytes(&write));
        reply = .{};
        request(&root, header, batch[0 .. prefix + size], &reply);
        if (size > fs.max_write) {
            try t.expect(reply.status < 0);
        } else {
            try t.expectEqual(0, reply.status);
            try t.expectEqual(size, std.mem.readInt(u32, reply.payload()[0..4], .little));
        }
    }
    reset(&root);
    try t.expect(tree.find(id) == null);
    try t.expectEqual(max_fds, tree.free_fds.count());
}

test "project placement preserves vector order, short EOF and access checks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var root = Export{};
    try root.open(path);
    defer root.deinit();
    var tree = Export{};
    try tree.adoptProject(try pin(path));
    root.project = &tree;
    tree.access.store(1, .release);
    const data = try t.allocator.alloc(u8, Reply.payload_max);
    defer t.allocator.free(data);
    for (data, 0..) |*byte, i| byte.* = @intCast(i % 251);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = data });
    const id = try root.testLookup(project_id, "file");
    const reply = try t.allocator.create(Reply);
    defer t.allocator.destroy(reply);
    reply.* = .{};
    request(&root, .{ .nodeid = id, .opcode = abi.FUSE_OPEN }, std.mem.asBytes(&abi.fuse_open_in{}), reply);
    try t.expectEqual(0, reply.status);

    const bytes = try t.allocator.alloc(u8, data.len);
    defer t.allocator.free(bytes);
    const half = data.len / 2;
    const vectors = [_]std.posix.iovec{
        .{ .base = bytes[half..].ptr, .len = half },
        .{ .base = bytes.ptr, .len = half },
    };
    const header = fs.Input{ .nodeid = id, .opcode = abi.FUSE_READ };
    var input = abi.fuse_read_in{ .fh = id, .size = Reply.payload_max };
    for ([_]usize{ 0, 7, data.len }) |offset| {
        @memset(bytes, 0xff);
        input.offset = offset;
        reply.* = .{ .vectors = &vectors };
        request(&root, header, std.mem.asBytes(&input), reply);
        try t.expect(reply.placed);
        try t.expectEqual(Reply.header_size + data.len - offset, reply.len);
        for (0..data.len) |i| {
            const expected = if (i + offset < data.len) data[i + offset] else 0xff;
            if (bytes[(i + half) % data.len] != expected) return error.WrongPayload;
        }
    }
    try t.expectEqual(data.len * 2 - 7, tree.placed_bytes);
    // A smaller placement must stop at EOF and leave the suffix untouched.
    const page = [_]std.posix.iovec{.{ .base = bytes.ptr, .len = 4096 }};
    input.size = 4096;
    input.offset = data.len - 37;
    reply.* = .{ .vectors = &page, .capacity = 4096 };
    request(&root, header, std.mem.asBytes(&input), reply);
    try t.expect(reply.placed);
    try t.expectEqual(Reply.header_size + 37, reply.len);
    try t.expectEqualSlices(u8, data[data.len - 37 ..], bytes[0..37]);
    try t.expect(std.mem.allEqual(u8, bytes[37..], 0xff));
    @memset(bytes, 0xff);
    input.size = Reply.payload_max;
    tree.access.store(0, .release);
    input.offset = 0;
    reply.* = .{ .vectors = &vectors };
    request(&root, header, std.mem.asBytes(&input), reply);
    try t.expect(reply.status < 0 and !reply.placed);
    try t.expect(std.mem.allEqual(u8, bytes, 0xff));
}

test "snapshot capture and cleanup" {
    _ = @import("Snapshot.zig");
}

test "snapshot hints require adjacent full reads and stay within the file" {
    const t = std.testing;
    const chunk = Reply.payload_max;
    var stream = ReadCache.Stream{ .limit = 8 * chunk };
    try t.expect(stream.nextHint(0) == null);
    try t.expect(stream.nextHint(2 * chunk) == null);
    const hint = stream.nextHint(3 * chunk).?;
    try t.expectEqual(7 * chunk, hint.ra_offset);
    try t.expectEqual(chunk, hint.ra_count);
    try t.expect(stream.nextHint(4 * chunk) == null);
    try t.expect(stream.nextHint(std.math.maxInt(i64) - chunk) == null);
    try t.expect(stream.nextHint(std.math.maxInt(i64)) == null);
}

test "failed snapshot advice disables hints for the current stream" {
    var cache = ReadCache{ .queue = null };
    var tree = Export{ .cache = &cache, .advise = true };
    const node = Node{ .fd = -1 };
    cache.streams[0].limit = 10 * Reply.payload_max;
    tree.readAhead(&node, 0);
    tree.readAhead(&node, Reply.payload_max);
    try std.testing.expectEqual(0, tree.advised);
    try std.testing.expectEqual(0, cache.streams[0].limit);
}

test "managed cache revokes idle grants and requires the same scope and access" {
    const t = std.testing;
    const Index = struct {
        fn parse(_: []const u8) ?usize {
            return null;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "warm" });
    var page: Generation.Page align(16384) = .{};
    var changes = Generation{ .page = &page, .queue = -1, .mode = .balanced };
    var table = Table{ .index = Index.parse };
    var first = Export{};
    try first.openManaged(path);
    defer first.deinit();
    var fresh = Export{};
    try fresh.openManaged(path);
    defer fresh.deinit();
    for ([_]*Export{ &first, &fresh }) |tree| {
        tree.access.store(1, .release);
        tree.changes = &changes;
        try tree.enableCacheProbe(false);
    }
    try t.expect(try table.attachManaged(3, &first) == null);
    const id = try first.testLookup(first.nodes[0].id, "a");
    const node = first.find(id).?;
    node.opens = 1;
    try t.expect(!first.canRetain());
    node.opens = 0;
    try t.expect(table.detachManaged(3) == null);
    try t.expect(table.findTree(id) == null);
    try t.expectEqual(0, page.mount_leases[3].load(.acquire));
    fresh.single[0] = 'a';
    fresh.single_len = 1;
    try t.expect(!first.sameGrant(&fresh));
    fresh.single_len = 0;
    try t.expect(try table.attachManaged(3, &fresh) == &fresh);
    try t.expect(table.findTree(id) == &first);
    try t.expectEqual(3, page.mount_leases[3].load(.acquire));
    try t.expect(table.detachManaged(3) == null);
    fresh.access.store(2, .release);
    try t.expect(try table.attachManaged(3, &fresh) == &first);
    try t.expect(fresh.find(id) == null);
}

test "managed tree IDs separate mounts and reject stale lookups after slot reuse" {
    const Index = struct {
        fn parse(_: []const u8) ?usize {
            return null;
        }
    };
    var page: Generation.Page align(16384) = .{};
    var changes = Generation{ .page = &page, .queue = -1, .mode = .balanced };
    var table = Table{ .index = Index.parse };
    var nodes = [_]Node{.{}};
    var tree = Export{ .nodes = &nodes };
    tree.free.unset(0);
    tree.changes = &changes;
    try table.install(255, &tree);
    const old = nodes[0].id;
    try std.testing.expectEqual(1, page.mount_leases[255].load(.acquire));
    try std.testing.expectEqual(0, page.mount_leases[254].load(.acquire));
    try std.testing.expect(table.findTree(old) == &tree);
    try std.testing.expect(table.findTree(old - stride) == null);
    try std.testing.expect(table.findTree(write_bit) == null);
    try std.testing.expectError(error.ProjectInUse, table.install(255, &tree));
    try std.testing.expect(table.remove(255) == &tree);
    try std.testing.expectEqual(0, page.mount_leases[255].load(.acquire));
    try std.testing.expect(table.remove(255) == null);
    try table.install(255, &tree);
    try std.testing.expectEqual(3, page.mount_leases[255].load(.acquire));
    try std.testing.expect(tree.find(old) == null);
    try std.testing.expect(tree.find(nodes[0].id) == &nodes[0]);
}

test "writable project directories reject traversal, stale parents and nonempty removal" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "root", .default_dir);
    const path = try tmp.dir.realPathFileAlloc(t.io, "root", t.allocator);
    defer t.allocator.free(path);
    var tree = Export{};
    try tree.adoptProject(try pin(path));
    defer tree.deinit();
    const make = fs.Input{ .nodeid = project_id, .opcode = abi.FUSE_MKDIR };
    const remove = fs.Input{ .nodeid = project_id, .opcode = abi.FUSE_RMDIR };
    const prefix = "\xED\x01\x00\x00\x12\x00\x00\x00";
    const body = prefix ++ "versions\x00";
    var reply = Reply{};
    tree.access.store(1, .release);
    request(&tree, make, body, &reply);
    try t.expectEqual(-@as(i32, @backingInt(std.os.linux.E.ROFS)), reply.status);
    tree.access.store(2, .release);
    for ([_][]const u8{ prefix, prefix ++ "../escape\x00", prefix ++ "a\x00b\x00", prefix ++ "bad" }) |bad| {
        reply = .{};
        request(&tree, make, bad, &reply);
        try t.expectEqual(-@as(i32, @backingInt(std.os.linux.E.INVAL)), reply.status);
    }
    reply = .{};
    request(&tree, make, body, &reply);
    try t.expectEqual(0, reply.status);
    const id = std.mem.readInt(u64, reply.payload()[0..8], .little);
    try t.expectEqual(id, try tree.testLookup(project_id, "versions"));
    const child = fs.Input{ .nodeid = id, .opcode = abi.FUSE_MKDIR };
    reply = .{};
    request(&tree, child, prefix ++ "nested\x00", &reply);
    try t.expectEqual(0, reply.status);
    reply = .{};
    request(&tree, child, prefix ++ "nested\x00", &reply);
    try t.expectEqual(-@as(i32, @backingInt(std.os.linux.E.EXIST)), reply.status);
    reply = .{};
    request(&tree, remove, "versions\x00", &reply);
    try t.expectEqual(-@as(i32, @backingInt(std.os.linux.E.NOTEMPTY)), reply.status);
    reply = .{};
    request(&tree, .{ .nodeid = id, .opcode = abi.FUSE_RMDIR }, "nested\x00", &reply);
    try t.expectEqual(0, reply.status);
    try tmp.dir.rename("root/versions", tmp.dir, "outside", t.io);
    try tmp.dir.symLink(t.io, "../outside", "root/versions", .{});
    reply = .{};
    request(&tree, child, prefix ++ "escape\x00", &reply);
    try t.expectEqual(-@as(i32, @backingInt(std.os.linux.E.STALE)), reply.status);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "outside/escape", .{}));
}

test "STATFS returns filesystem counts from the pinned bind and validates frames" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var tree = Export{};
    try tree.adoptProject(try pin(path));
    defer tree.deinit();
    tree.access.store(1, .release);
    const input = fs.Input{ .nodeid = project_id, .opcode = abi.FUSE_STATFS };
    var reply = Reply{};
    request(&tree, input, "", &reply);
    try t.expectEqual(0, reply.status);
    // Linux v6.8 include/uapi/linux/fuse.h fuse_kstatfs, FUSE 7.31.
    const data = reply.payload();
    try t.expectEqual(80, reply.len - Reply.header_size);
    var disk = sdk.struct_statfs{};
    try t.expectEqual(0, sdk.fstatfs(tmp.dir.handle, &disk));
    try t.expectEqual(disk.f_blocks, std.mem.readInt(u64, data[0..8], .little));
    try t.expectEqual(disk.f_bsize, std.mem.readInt(u32, data[40..44], .little));
    try t.expectEqual(disk.f_bsize, std.mem.readInt(u32, data[48..52], .little));
    reply = .{ .capacity = 79 };
    request(&tree, input, "", &reply);
    try t.expect(reply.status < 0);
    reply = .{};
    request(&tree, input, "x", &reply);
    try t.expect(reply.status < 0);
}

test "managed comparison holds the grant until join and rejects a retired reader" {
    const t = std.testing;
    const Revoke = struct {
        fn parse(_: []const u8) ?usize {
            return null;
        }

        fn run(root: *Export, ready: *std.Io.Event) void {
            ready.set(t.io);
            root.lockProject();
            defer root.unlockProject();
            const tree = root.table.?.remove(3) orelse unreachable;
            std.debug.assert(tree.changes.?.matches == 1);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var data: [4096]u8 = @splat(42);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = &data });
    var page: Generation.Page align(16384) = .{};
    var changes = Generation{ .page = &page, .queue = -1, .mode = .balanced };
    var table = Table{ .index = Revoke.parse };
    var root = Export{ .table = &table };
    var tree = Export{};
    try tree.openManaged(path);
    defer tree.deinit();
    tree.access.store(1, .release);
    tree.changes = &changes;
    try table.install(3, &tree);
    const id = try tree.testLookup(tree.nodes[0].id, "a");
    const node = tree.find(id).?;
    const header = fs.Input{ .nodeid = id, .opcode = fs.Compare.opcode };
    const read = abi.fuse_read_in{ .fh = id, .size = data.len };
    const body = std.mem.asBytes(&read);
    const spans = [_]fs.Compare.Span{&data};
    const reply = try t.allocator.create(Reply);
    defer t.allocator.destroy(reply);
    reply.* = .{ .comparison = &spans, .capacity = @sizeOf(u64) };
    guardedRequest(&root, header, body, reply);
    try t.expect(reply.status < 0);
    try t.expectEqual(0, changes.comparisons);

    // Exercise both sides of the same gate used by guardedRequest.
    // Start removal while the worker has the grant and verify the next
    // request cannot reach the descriptor even though it is still open.
    node.opens = 1;
    reply.* = .{ .comparison = &spans, .capacity = @sizeOf(u64) };
    var ready: std.Io.Event = .unset;
    root.lockProject();
    const thread = std.Thread.spawn(.{}, Revoke.run, .{ &root, &ready }) catch |err| {
        root.unlockProject();
        return err;
    };
    ready.waitUncancelable(t.io);
    request(&tree, header, body, reply);
    root.unlockProject();
    thread.join();
    try t.expectEqual(0, reply.status);
    try t.expectEqual(fs.Compare.cookie, std.mem.readInt(u64, reply.payload()[0..8], .little));
    try t.expectEqual(0, page.mount_leases[3].load(.acquire));
    reply.* = .{ .comparison = &spans, .capacity = @sizeOf(u64) };
    guardedRequest(&root, header, body, reply);
    try t.expect(reply.status < 0);
    try t.expectEqual(1, changes.comparisons);
}
