// Fixed addresses from session setup until the lifecycle worker has joined.
// Slot zero owns the shared listener and catalog. Extra records borrow those
// resources and release their own staged files and descriptors before zero.
const std = @import("std");
const Server = @import("server.zig");
const slots = @import("slots.zig");
const Pool = @This();

records: [slots.max]*Server = undefined,
extra: []Server,

pub fn init(self: *Pool, allocator: std.mem.Allocator, root: *Server, count: u8) !void {
    std.debug.assert(root.pool == null);
    if (count == 0 or count > slots.max) return error.InvalidSlotCount;
    self.* = .{ .extra = try allocator.alloc(Server, count - 1) };
    self.records[0] = root;
    root.pool = self;
    for (self.extra, 1..) |*record, index| {
        record.* = .{
            .pool = self,
            .index = @intCast(index),
            .listener = root.listener,
            .shutdown_fd = root.shutdown_fd,
            .prepared = .{ .overlay = root.prepared.overlay },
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
    self.records[0].pool = null;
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
