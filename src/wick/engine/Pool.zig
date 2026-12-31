// Fixed addresses from session setup until the lifecycle worker has joined.
// Slot zero owns the shared listener and catalog. Extra records borrow those
// resources and release their own staged files and descriptors before zero.
const std = @import("std");
const Server = @import("../server.zig");
const image = @import("../images/image.zig");
const slots = @import("../transport/slots.zig");
const Pool = @This();

records: [slots.max]*Server = undefined,
extra: []Server,
bases: [slots.base_max]image.Prepared = undefined,
next_victim: usize = 0,
// Only the lifecycle worker mutates these. A coalesced completion may
// touch several records before the next publication.
dirty: std.StaticBitSet(slots.max) = .empty,
target: ?*Server = null,
bridge: @import("../network/ComposeNetwork.zig") = .{},
events: @import("HealthEvents.zig") = .{},
log_slots: std.StaticBitSet(slots.max) = .empty,

pub fn admission(count: usize, ram_mib: usize, descriptors: u64) !void {
    if (count == 0 or count > slots.max) return error.InvalidSlotCount;
    // Leave 128 MiB for boot and extraction. Budget one MiB per sleeper
    // against the measured shared-image cost. Applications need headroom.
    if (ram_mib < 128 + count) return error.GuestMemoryBudget;
    // One reader and two retained connections per slot, plus VM and store.
    if (descriptors < 128 + count * 3) return error.HostDescriptorBudget;
}

pub fn admit(self: *Pool, allocator: std.mem.Allocator, root: *Server, count: u16, ram_mib: usize) !void {
    // macOS 27.2 SDK sys/resource.h, RLIMIT_NOFILE.
    var files: std.c.rlimit = undefined;
    if (std.c.getrlimit(.NOFILE, &files) != 0) return error.HostDescriptorBudget;
    try admission(count, ram_mib, files.cur);
    try self.init(allocator, root, count);
}

pub fn init(self: *Pool, allocator: std.mem.Allocator, root: *Server, count: u16) !void {
    std.debug.assert(root.pool == null);
    if (count == 0 or count > slots.max) return error.InvalidSlotCount;
    self.* = .{ .extra = try allocator.alloc(Server, count - 1) };
    for (self.bases[0..@min(count, slots.base_max)], 0..) |*base, i| {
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
    self.events.deinit();
    for (self.extra) |*record| record.deinit();
    const root = self.records[0];
    if (root.image_stage) |dir| {
        if (root.image_store) |store| {
            for (self.bases[0..@min(self.all().len, slots.base_max)]) |*base| base.clear(store.io, dir);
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

// Workspace scans and mounts borrow session-wide state. Only independent
// image requests may overlap. One reservation also covers a coalesced client.
pub fn admits(self: *const Pool, exclusive: bool) bool {
    var count: usize = 0;
    for (self.all()) |record| {
        const job = record.preparation orelse continue;
        if (exclusive or job.exclusive) return false;
        count += 1;
    }
    return count < @import("../compose/wire.zig").parallel_max;
}

// The lifecycle worker owns all pins. A replacement hides its old digest
// until join, even though publication on disk can precede the completion.
// Bound mount fan-out independently of the number of shared-image services.
pub fn selectBase(self: *Pool, digest: image.Digest) !u8 {
    return self.selectUnpinned(digest, .empty);
}

pub fn selectUnpinned(self: *Pool, digest: image.Digest, reserved: std.StaticBitSet(slots.base_max)) !u8 {
    const count = @min(self.all().len, slots.base_max);
    var pinned = reserved;
    var replacing: [slots.base_max]bool = @splat(false);
    for (self.all()) |record| {
        if (record.state != .empty or record.preparation != null) pinned.setUnion(record.mount_pins);
        if (record.state != .empty) pinned.set(record.base_index);
        const job = record.preparation orelse continue;
        const pending = job.digest orelse continue;
        if (std.mem.eql(u8, &pending, &digest)) return record.base_index;
        replacing[record.base_index] = true;
        pinned.set(record.base_index);
    }
    for (self.bases[0..count]) |*base| {
        if (!replacing[base.index] and base.matches(digest)) return base.index;
    }
    // Fill unused entries before evicting idle archives in round-robin order.
    for (self.bases[0..count]) |*base| {
        if (base.digest == null and !pinned.isSet(base.index)) return base.index;
    }
    for (0..count) |_| {
        const index = self.next_victim;
        self.next_victim = (index + 1) % count;
        if (!pinned.isSet(index)) return @intCast(index);
    }
    return error.NoFreeBase;
}

// A null result means the name is free but all slots are occupied.
// A pending replacement only needs the name, not another slot.
pub fn freeSlotForName(self: *const Pool, name: []const u8) !?*Server {
    var first: ?*Server = null;
    for (self.all()) |record| {
        if (record.state == .empty and record.preparation == null) {
            if (first == null) first = record;
            continue;
        }
        const other = if (record.state == .empty)
            record.preparation.?.name[0..record.preparation.?.name_len]
        else
            record.detached.name[0..record.detached.name_len];
        if (name.len != 0 and std.ascii.eqlIgnoreCase(name, other)) return error.NameInUse;
    }
    return first;
}

pub fn available(self: *const Pool, name: []const u8) !*Server {
    return try self.freeSlotForName(name) orelse error.NoFreeSlot;
}

test "slot reservations, retained exits and duplicate names survive holes" {
    const t = std.testing;
    var root = Server{ .listener = -1 };
    var pool: Pool = undefined;
    try t.expectError(error.InvalidSlotCount, pool.init(t.allocator, &root, 0));
    try t.expectError(error.InvalidSlotCount, pool.init(t.allocator, &root, slots.max + 1));
    try t.expectError(error.OutOfMemory, pool.init(t.failing_allocator, &root, 2));
    try t.expect(root.pool == null);
    for ([_]usize{ 1, 2, 32, 128, 129, 500, slots.max }) |n| {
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

    root.base_index = try pool.selectBase(a);
    root.imageBase().digest = a;
    root.state = .created;
    peer.base_index = try pool.selectBase(a);
    peer.state = .running;
    try t.expect(root.imageBase() == peer.imageBase());
    third.base_index = try pool.selectBase(b);
    third.imageBase().digest = b;
    third.state = .exited;
    root.state = .empty;
    root.base_index = try pool.selectBase(c);
    try t.expectEqual(2, root.base_index);
    root.imageBase().digest = c;
    root.state = .created;
    try t.expect(peer.imageBase().matches(a));
    try t.expect(third.imageBase().matches(b));

    // The cursor starts at zero. Only the third service's base can go.
    third.state = .empty;
    peer.mount_pins.set(third.base_index);
    try t.expectError(error.NoFreeBase, pool.selectBase(d));
    try t.expectEqual(third.base_index, try pool.selectBase(b));
    peer.mount_pins = .empty;
    try t.expectEqual(1, try pool.selectBase(d));
    try t.expectEqual(1, try pool.selectBase(b));
    third.state = .exited;
    peer.state = .empty;
    try t.expectEqual(0, try pool.selectBase(d));
}

test "pending replacements reserve names and hide old digests until join" {
    const t = std.testing;
    var root = Server{ .listener = -1 };
    var pool: Pool = undefined;
    const limit = @import("../compose/wire.zig").parallel_max;
    try pool.init(t.allocator, &root, limit + 1);
    defer pool.deinit(t.allocator);
    const old: image.Digest = @splat('a');
    const next: image.Digest = @splat('b');
    pool.bases[0].digest = old;
    root.preparation = .{ .fd = -1, .digest = next, .exclusive = false, .name_len = 2 };
    @memcpy(root.preparation.?.name[0..2], "db");
    try t.expectError(error.NameInUse, pool.available("DB"));
    try t.expect(pool.admits(false));
    try t.expect(!pool.admits(true));
    try t.expectEqual(0, try pool.selectBase(next));
    try t.expectEqual(1, try pool.selectBase(old));
    for (pool.all()[1..limit], 1..) |record, i| {
        record.base_index = @intCast(i);
        record.preparation = .{ .fd = -1, .digest = old, .exclusive = false };
    }
    try t.expect(!pool.admits(false));
    for (pool.all()[1..limit]) |record| record.preparation = null;
    root.preparation.?.exclusive = true;
    try t.expect(!pool.admits(false));
    root.preparation = null;
    try t.expectEqual(0, try pool.selectBase(old));
    try t.expect(pool.admits(true));
}

test "pool admission checks host descriptors and guest memory independently" {
    const t = std.testing;
    try admission(128, 256, 512);
    try admission(1000, 8192, 4096);
    try t.expectError(error.HostDescriptorBudget, admission(1000, 8192, 1024));
    try t.expectError(error.GuestMemoryBudget, admission(500, 256, 4096));
    try t.expectError(error.InvalidSlotCount, admission(1001, 8192, 4096));
}

test "full base cache admits a shared digest and rejects a new one until unpinned" {
    const t = std.testing;
    var root = Server{ .listener = -1 };
    var pool: Pool = undefined;
    try pool.init(t.allocator, &root, slots.base_max + 1);
    defer pool.deinit(t.allocator);
    for (&pool.bases, 0..) |*base, i| {
        base.digest = @splat(@intCast(i));
        pool.records[i].base_index = @intCast(i);
        pool.records[i].state = .running;
    }
    try t.expectEqual(77, try pool.selectBase(@splat(77)));
    try t.expectError(error.NoFreeBase, pool.selectBase(@splat(255)));
    pool.records[99].state = .empty;
    try t.expectEqual(99, try pool.selectBase(@splat(255)));
}
