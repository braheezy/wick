// Fixed addresses from session setup until the lifecycle worker has joined.
// Slot zero owns the shared listener and catalog. Extra records borrow those
// resources and release their own staged files and descriptors before zero.
const std = @import("std");
const Server = @import("server.zig");
const image = @import("image.zig");
const slots = @import("slots.zig");
const Pool = @This();

records: [slots.max]*Server = undefined,
extra: []Server,
bases: [slots.max]image.Prepared = undefined,
next_victim: usize = 0,

pub fn init(self: *Pool, allocator: std.mem.Allocator, root: *Server, count: u8) !void {
    std.debug.assert(root.pool == null);
    if (count == 0 or count > slots.max) return error.InvalidSlotCount;
    self.* = .{ .extra = try allocator.alloc(Server, count - 1) };
    for (self.bases[0..count], 0..) |*base, i| {
        base.* = .{ .index = @intCast(i), .overlay = root.prepared.overlay };
    }
    self.records[0] = root;
    root.pool = self;
    for (self.extra, 1..) |*record, index| {
        record.* = .{
            .pool = self,
            .index = @intCast(index),
            .listener = root.listener,
            .shutdown_fd = root.shutdown_fd,
            .volumes = root.volumes,
            .image_stage = root.image_stage,
            .image_store = root.image_store,
            .nat = root.nat,
            .project = root.project,
            .workspace = root.workspace,
            .writeback = root.writeback,
        };
        self.records[index] = record;
    }
}

pub fn deinit(self: *Pool, allocator: std.mem.Allocator) void {
    for (self.extra) |*record| record.deinit();
    const root = self.records[0];
    if (root.image_stage) |dir| {
        if (root.image_store) |store| {
            for (self.bases[0..self.all().len]) |*base| base.clear(store.io, dir);
        }
    }
    root.pool = null;
    allocator.free(self.extra);
    self.* = undefined;
}

pub fn all(self: *const Pool) []const *Server {
    return self.records[0 .. self.extra.len + 1];
}

pub fn running(self: *const Pool) bool {
    for (self.all()) |record| if (record.state == .running) return true;
    return false;
}

pub fn preparing(self: *const Pool) ?*Server {
    for (self.all()) |record| if (record.preparation != null) return record;
    return null;
}

// The lifecycle worker serializes creates, including the single preparation
// reservation. Derive pins from slot state so rollback and removal release
// them together. An empty service slot guarantees at least one unpinned base.
pub fn selectBase(self: *Pool, digest: image.Digest) u8 {
    const count = self.all().len;
    for (self.bases[0..count]) |*base| {
        if (base.matches(digest)) return base.index;
    }
    std.debug.assert(self.preparing() == null);
    var pinned: [slots.max]bool = @splat(false);
    for (self.all()) |record| {
        if (record.state != .empty) pinned[record.base_index] = true;
    }
    // Fill unused entries before evicting idle archives in round-robin order.
    for (self.bases[0..count]) |*base| {
        if (base.digest == null and !pinned[base.index]) return base.index;
    }
    for (0..count) |_| {
        const index = self.next_victim;
        self.next_victim = (index + 1) % count;
        if (!pinned[index]) return @intCast(index);
    }
    unreachable;
}

pub fn available(self: *const Pool, name: []const u8) !*Server {
    var first: ?*Server = null;
    for (self.all()) |record| {
        if (record.state == .empty) {
            if (first == null and record.preparation == null) first = record;
            continue;
        }
        const other = record.detached.name[0..record.detached.name_len];
        if (name.len != 0 and std.ascii.eqlIgnoreCase(name, other)) return error.NameInUse;
    }
    return first orelse error.NoFreeSlot;
}

test "slot reservations, retained exits and duplicate names survive holes" {
    const t = std.testing;
    var root = Server{ .listener = -1 };
    var pool: Pool = undefined;
    try t.expectError(error.InvalidSlotCount, pool.init(t.allocator, &root, 0));
    try t.expectError(error.InvalidSlotCount, pool.init(t.allocator, &root, slots.max + 1));
    try t.expectError(error.OutOfMemory, pool.init(t.failing_allocator, &root, 2));
    try t.expect(root.pool == null);
    for (1..slots.max + 1) |n| {
        try pool.init(t.allocator, &root, @intCast(n));
        defer pool.deinit(t.allocator);
        try t.expectEqual(n, pool.all().len);
        for (pool.all(), 0..) |record, i| {
            try t.expect(record == try pool.available(""));
            try t.expectEqual(i, record.index);
            record.state = .exited;
        }
        try t.expectError(error.NoFreeSlot, pool.available(""));
        const last = pool.all()[n - 1];
        last.detached = try @import("Detached.zig").init("/containers/create?name=db", "");
        if (n > 1) root.state = .empty;
        try t.expectError(error.NameInUse, pool.available("DB"));
        root.state = .empty;
        root.preparation = .{ .fd = -1, .digest = null };
        try t.expect(pool.preparing() == &root);
        try t.expectError(error.NoFreeSlot, pool.available(""));
        root.preparation = null;
        try t.expect(try pool.available("") == &root);
    }
}

test "shared bases survive slot reuse until the last referencing container is removed" {
    const t = std.testing;
    var root = Server{ .listener = -1 };
    var pool: Pool = undefined;
    try pool.init(t.allocator, &root, 3);
    defer pool.deinit(t.allocator);
    const a: image.Digest = @splat('a');
    const b: image.Digest = @splat('b');
    const c: image.Digest = @splat('c');
    const d: image.Digest = @splat('d');
    const peer = pool.records[1];
    const third = pool.records[2];

    root.base_index = pool.selectBase(a);
    root.imageBase().digest = a;
    root.state = .created;
    peer.base_index = pool.selectBase(a);
    peer.state = .running;
    try t.expect(root.imageBase() == peer.imageBase());
    third.base_index = pool.selectBase(b);
    third.imageBase().digest = b;
    third.state = .exited;
    root.state = .empty;
    root.base_index = pool.selectBase(c);
    try t.expectEqual(2, root.base_index);
    root.imageBase().digest = c;
    root.state = .created;
    try t.expect(peer.imageBase().matches(a));
    try t.expect(third.imageBase().matches(b));

    // The cursor starts at zero. Only the third service's base can go.
    third.state = .empty;
    try t.expectEqual(1, pool.selectBase(d));
    try t.expectEqual(1, pool.selectBase(b));
    third.state = .exited;
    peer.state = .empty;
    try t.expectEqual(0, pool.selectBase(d));
}
