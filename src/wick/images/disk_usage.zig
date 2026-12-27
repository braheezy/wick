// Docker CLI v29.10.2 vendor/github.com/moby/moby/api/types/{system,
// image,container,volume,build}/disk_usage.go, Engine v1.52 GET /system/df.
const std = @import("std");
const Server = @import("../server.zig");
const catalog = @import("catalog.zig");
const image = @import("image.zig");
const Digest = image.Digest;
const Str = []const u8;
const pages = @import("pages.zig");
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

const Row = struct {
    Id: Str,
    Created: i64,
    Containers: usize = 0,
    Size: u64 = 0,
    SharedSize: u64 = 0,
    tags: std.ArrayList(Str) = .empty,
    digests: std.ArrayList(Str) = .empty,

    pub fn jsonStringify(self: Row, out: *std.json.Stringify) !void {
        try out.write(.{
            .Id = self.Id,
            .Created = self.Created,
            .Containers = self.Containers,
            .Size = self.Size,
            .SharedSize = self.SharedSize,
            .RepoTags = self.tags.items,
            .RepoDigests = self.digests.items,
        });
    }
};

const Blob = struct { size: usize, first: usize, shared: bool = false, pinned: bool = false };
const Edge = struct { owner: usize, digest: Digest };

// One row per Docker ID, even across different encodings of the same
// image. Each (ID, blob) contributes once, including repeated layers.
const Graph = struct {
    rows: []Row,
    roots: std.AutoHashMapUnmanaged(Digest, usize) = .empty,
    configs: std.AutoHashMapUnmanaged(Digest, usize) = .empty,
    blobs: std.AutoHashMapUnmanaged(Digest, Blob) = .empty,
    edges: std.AutoHashMapUnmanaged(Edge, void) = .empty,
    arena: Allocator,
    scratch: []u8,
    store: image.Store,

    fn add(self: *Graph, owner: usize, desc: image.Descriptor) !void {
        const digest = try image.key(desc.digest);
        const entry = try self.blobs.getOrPut(self.arena, digest);
        const blob = entry.value_ptr;
        if (!entry.found_existing) blob.* = .{ .size = desc.size, .first = owner };
        if (blob.size != desc.size) return error.InvalidSize;
        const edge = try self.edges.getOrPut(self.arena, .{ .owner = owner, .digest = digest });
        if (edge.found_existing) return;
        const row = &self.rows[owner];
        row.Size = try std.math.add(u64, row.Size, blob.size);
        if (entry.found_existing) {
            if (!blob.shared) self.rows[blob.first].SharedSize += blob.size;
            blob.shared = true;
            row.SharedSize += blob.size;
        }
    }

    fn visit(self: *Graph, digest: Digest) !*Row {
        if (self.roots.get(digest)) |owner| return &self.rows[owner];
        var fixed = std.heap.FixedBufferAllocator.init(self.scratch);
        const scratch = fixed.allocator();
        const m = try catalog.manifest(self.store, scratch, digest);
        const config = try image.key(m.config.digest);
        const owner = self.configs.get(config) orelse blk: {
            const index = self.configs.count();
            const bytes = try catalog.metadata(self.store, scratch, config);
            if (bytes.len != m.config.size) return error.InvalidSize;
            const info = try std.json.parseFromSliceLeaky(struct { created: ?Str = null }, scratch, bytes, .{
                .ignore_unknown_fields = true,
            });
            self.rows[index] = .{
                .Id = try self.arena.dupe(u8, m.config.digest),
                .Created = catalog.created(info.created),
            };
            try self.configs.put(self.arena, config, index);
            break :blk index;
        };
        try self.roots.put(self.arena, digest, owner);
        try self.add(owner, m.config);
        for (m.layers) |layer| try self.add(owner, layer);
        return &self.rows[owner];
    }

    const Usage = struct {
        TotalCount: usize,
        ActiveCount: usize,
        TotalSize: u64,
        Reclaimable: u64,
        Items: []const Row,
    };

    fn usage(self: *Graph) !Usage {
        const rows = self.rows[0..self.configs.count()];
        var active: usize = 0;
        for (rows) |row| {
            if (row.Containers > 0) active += 1;
        }
        var edges = self.edges.keyIterator();
        while (edges.next()) |edge| {
            if (rows[edge.owner].Containers > 0) self.blobs.getPtr(edge.digest).?.pinned = true;
        }
        var total: u64 = 0;
        var unused: u64 = 0;
        var blobs = self.blobs.valueIterator();
        while (blobs.next()) |blob| {
            total = try std.math.add(u64, total, blob.size);
            if (!blob.pinned) unused += blob.size;
        }
        return .{
            .TotalCount = rows.len,
            .ActiveCount = active,
            .TotalSize = total,
            .Reclaimable = unused,
            .Items = rows,
        };
    }
};

fn images(server: *Server, store: image.Store, records: []const *Server, verbose: bool, out: *Writer) !void {
    // Cache only image data. The ordered vector includes every occupied
    // slot, including duplicate pins and images whose last tag moved.
    var key: [2 + Server.slots.max * @sizeOf(Digest)]u8 = undefined;
    key[0] = 0;
    key[1] = @intFromBool(verbose);
    var len: usize = 2;
    for (records) |record| {
        if (record.state == .empty) continue;
        const digest = record.imageBase().digest orelse return error.MissingBase;
        key[len..][0..digest.len].* = digest;
        len += digest.len;
    }
    if (try server.catalog.get(store, key[0..len])) |body| return out.writeAll(body);

    // Reserve virtual space once. Recycle parser storage for each manifest.
    const memory = try pages.allocPages(20 * 1024 * 1024);
    defer pages.freePages(memory);
    var fixed = std.heap.FixedBufferAllocator.init(memory[8 * 1024 * 1024 ..]);
    const arena = fixed.allocator();
    const refs = try catalog.entries(store, arena);
    var graph = Graph{
        .rows = try arena.alloc(Row, refs.len + records.len),
        .arena = arena,
        .scratch = memory[0 .. 8 * 1024 * 1024],
        .store = store,
    };
    for (refs) |ref| {
        const row = try graph.visit(ref.digest);
        const name = try image.Ref.parseName(ref.label);
        const list = if (name.pinned()) &row.digests else &row.tags;
        try list.append(arena, ref.label);
    }
    for (records) |record| {
        if (record.state == .empty) continue;
        const row = try graph.visit(record.imageBase().digest.?);
        row.Containers += 1;
    }
    const start = out.end;
    // Prime both formats on the same metadata walk. Use the response
    // buffer as scratch for the other format before writing this one.
    var result = try graph.usage();
    const rows = result.Items;
    for ([_]bool{ !verbose, verbose }) |details| {
        if (details != verbose and server.catalog.suspended) continue;
        key[1] = @intFromBool(details);
        result.Items = if (details) rows else &.{};
        out.end = start;
        try std.json.Stringify.value(result, .{}, out);
        server.catalog.add(key[0..len], out.buffered()[start..]);
    }
}

pub const Disk = struct {
    Capacity: u64,
    Available: u64,
    FreeInodes: u32,
    HostAllocated: ?u64 = null,

    fn withAllocation(self: Disk, fd: ?i32) Disk {
        var result = self;
        // macOS 26 SDK sys/stat.h, st_blocks counts allocated 512-byte units.
        // SAFETY: only a successful fstat exposes initialized fields.
        var stat: std.c.Stat = undefined;
        if (std.c.fstat(fd orelse return self, &stat) == 0 and stat.blocks >= 0)
            result.HostAllocated = std.math.mul(u64, @intCast(stat.blocks), 512) catch null;
        return result;
    }
    pub fn parse(data: Str) !Disk {
        const payload = std.mem.cutPrefix(u8, data, "S ") orelse return error.BadDiskStats;
        var fields = std.mem.splitScalar(u8, payload, ' ');
        const total = try std.fmt.parseInt(u32, fields.next() orelse return error.BadDiskStats, 16);
        const free = try std.fmt.parseInt(u32, fields.next() orelse return error.BadDiskStats, 16);
        const inodes = try std.fmt.parseInt(u32, fields.next() orelse return error.BadDiskStats, 16);
        if (fields.next() != null or free > total or total == 0 or total > 128 * 1024 * 256) return error.BadDiskStats;
        return .{ .Capacity = @as(u64, total) * 4096, .Available = @as(u64, free) * 4096, .FreeInodes = inodes };
    }
};

pub fn request(server: *Server, store: image.Store, fd: i32, path: Str) !void {
    const verbose = std.mem.eql(u8, path, "/system/df?verbose=1");
    if (server.pool == null or !server.volumes or (!verbose and !std.mem.eql(u8, path, "/system/df") and !std.mem.eql(u8, path, "/system/df?verbose=0")))
        return handle(server, store, fd, path, null);
    const catalog_state = &server.volume_store;
    if (catalog_state.op != .idle) return Server.respond(fd, "409 Conflict", "{\"message\":\"volume operation in progress\"}");
    catalog_state.verbose = verbose;
    catalog_state.fd = fd;
    catalog_state.op = .usage;
}

pub fn handle(server: *Server, store: image.Store, fd: i32, path: Str, disk: ?Disk) !void {
    const verbose = std.mem.eql(u8, path, "/system/df?verbose=1");
    if (!verbose and !std.mem.eql(u8, path, "/system/df") and !std.mem.eql(u8, path, "/system/df?verbose=0"))
        return Server.respond(fd, "400 Bad Request", "{\"message\":\"unsupported disk usage query\"}");
    const records = if (server.pool) |pool| pool.all() else &[_]*Server{server};
    var size: usize = 1024 * 1024;
    if (verbose) {
        for (records) |record| size += record.detached.entryExtra();
    }
    const bytes = try pages.allocPages(size);
    defer pages.freePages(bytes);
    var out = Writer.fixed(bytes);
    try out.writeByte('{');
    if (disk) |stats| {
        try out.writeAll("\"VolumeDisk\":");
        try std.json.Stringify.value(stats.withAllocation(server.volume_fd), .{}, &out);
        try out.writeByte(',');
    }
    try out.writeAll("\"ImageUsage\":");
    try images(server, store, records, verbose, &out);
    try out.writeAll(",\"ContainerUsage\":{\"Items\":[");
    var count: usize = 0;
    var active: usize = 0;
    for (records) |record| {
        if (record.state == .empty) continue;
        if (verbose) {
            if (count != 0) try out.writeByte(',');
            try record.detached.writeEntry(record, &out);
        }
        count += 1;
        if (record.state == .running) active += 1;
    }
    try out.print("],\"TotalCount\":{d},\"ActiveCount\":{d}}}", .{ count, active });
    try out.writeAll(",\"VolumeUsage\":{\"Items\":[");
    const volumes = &server.volume_store;
    active = 0;
    for (volumes.names[0..volumes.count], 0..) |*volume, i| {
        var links: usize = 0;
        for (records) |record| {
            if (record.state != .empty and record.detached.usesVolume(volume.slice())) links += 1;
        }
        if (links > 0) active += 1;
        if (!verbose) continue;
        if (i != 0) try out.writeByte(',');
        try std.json.Stringify.value(.{
            .Name = volume.slice(),
            .Driver = "local",
            .UsageData = .{ .RefCount = links, .Size = -1 },
        }, .{}, &out);
    }
    try out.print("],\"TotalCount\":{d},\"ActiveCount\":{d}}},\"BuildCacheUsage\":{{}}}}", .{ volumes.count, active });
    try Server.respond(fd, "200 OK", out.buffered());
}

test "disk usage counts repeated and shared layers once and protects active content" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var rows = [_]Row{ .{ .Id = "one", .Created = 0 }, .{ .Id = "two", .Created = 0, .Containers = 1 } };
    var graph = Graph{
        .rows = &rows,
        .arena = arena.allocator(),
        .scratch = &.{},
        .store = .{ .dir = .cwd(), .io = t.io, .allocator = t.allocator },
    };
    for (rows, 0..) |row, i| try graph.configs.put(graph.arena, image.hash(row.Id), i);
    const shared = image.Descriptor{ .mediaType = "", .digest = &("sha256:".* ++ image.hash("shared")), .size = 42 };
    var unique = shared;
    unique.digest = &("sha256:".* ++ image.hash("unique"));
    unique.size = 7;
    try graph.add(0, shared);
    try graph.add(0, shared);
    try graph.add(0, unique);
    try graph.add(1, shared);
    const report = try graph.usage();
    try t.expectEqual(49, report.TotalSize);
    try t.expectEqual(7, report.Reclaimable);
    try t.expectEqual(1, report.ActiveCount);
    try t.expectEqual(49, rows[0].Size);
    for (rows) |row| try t.expectEqual(42, row.SharedSize);
    unique.size += 1;
    try t.expectError(error.InvalidSize, graph.add(1, unique));
}

test "volume disk status distinguishes low capacity from malformed counters" {
    const t = std.testing;
    const disk = try Disk.parse("S 40000 2 8888");
    try t.expectEqual(1024 * 1024 * 1024, disk.Capacity);
    try t.expectEqual(8192, disk.Available);
    for ([_][]const u8{ "!", "S 0 0 0", "S 1 2 3", "S 2000001 0 0", "S 1 0", "S 1 0 1 1" }) |bad|
        try t.expectError(error.BadDiskStats, Disk.parse(bad));
}
