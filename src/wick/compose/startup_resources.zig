// The post-start view is advisory. Match the exact IDs returned to this
// invocation before attributing any resources to the selected project.
const std = @import("std");
const wire = @import("wire.zig");
const mounts = @import("../container/mount.zig");
const publish = @import("../network/publish.zig");
const report = @import("../progress/report.zig");
const Resources = @This();
const Str = []const u8;
pub const View = std.StringHashMapUnmanaged(wire.Active);

networks: [8]Str = @splat(""),
used: u8 = 0,
connected: bool = false,
volumes: [mounts.volumes_max]wire.Volume = @splat(.{ .name = "", .created = false }),
count: usize = 0,

pub fn decode(arena: std.mem.Allocator, bytes: Str) !View {
    const rows = try std.json.parseFromSliceLeaky([]const wire.Active, arena, bytes, .{ .allocate = .alloc_always });
    if (rows.len > wire.slots) return error.InvalidSnapshot;
    var view = View.empty;
    try view.ensureTotalCapacity(arena, @intCast(rows.len));
    for (rows) |row| {
        if (row.id.len != 64 or row.volumes.len > mounts.limit or row.bindings.len > publish.per_service)
            return error.InvalidSnapshot;
        for (row.id) |byte| if (!std.ascii.isHex(byte)) return error.InvalidId;
        for (row.bindings) |binding| if (binding.host == 0 or binding.guest == 0 or binding.range != null) return error.InvalidSnapshot;
        if (row.network.len != 0) try wire.validateNetwork(row.network);
        const owner = wire.Owner{ .project = "", .service = "", .hash = "", .layout = row.layout, .membership = row.membership, .network = row.network };
        try owner.validateLayout();
        if (row.first_member and row.network.len == 0) return error.InvalidSnapshot;
        for (row.volumes) |volume| if (!mounts.validName(volume.name)) return error.InvalidVolumeName;
        const item = view.getOrPutAssumeCapacity(row.id);
        if (item.found_existing) return error.DuplicateId;
        item.value_ptr.* = row;
    }
    return view;
}

pub fn add(self: *Resources, row: wire.Active, fresh: bool) !void {
    if (row.network.len != 0) {
        var names = std.mem.splitScalar(u8, if (row.layout.len == 0) row.network else row.layout, ',');
        var i: usize = 0;
        while (names.next()) |name| : (i += 1) {
            if (i >= self.networks.len) return error.InvalidSnapshot;
            if (self.networks[i].len != 0 and !std.mem.eql(u8, self.networks[i], name)) return error.InvalidSnapshot;
            self.networks[i] = name;
        }
        self.used |= row.membership;
        self.connected = self.connected or (fresh and (row.first_member or row.layout.len != 0));
    }
    for (row.volumes) |volume| {
        const created = fresh and volume.created;
        for (self.volumes[0..self.count]) |*existing| {
            if (!std.mem.eql(u8, volume.name, existing.name)) continue;
            existing.created = existing.created or created;
            break;
        } else {
            if (self.count == self.volumes.len) return error.InvalidSnapshot;
            self.volumes[self.count] = .{ .name = volume.name, .created = created };
            self.count += 1;
        }
    }
}

pub fn emit(self: *const Resources) void {
    for (self.networks, 0..) |name, i| {
        if (self.used & (@as(u8, 1) << @intCast(i)) == 0) continue;
        report.emit(.{
            .action = "network",
            .name = name,
            .phase = .completed,
            .detail = if (self.connected) "Connected" else "Reused",
        });
    }
    for (self.volumes[0..self.count]) |volume| report.emit(.{
        .action = "volume",
        .name = volume.name,
        .phase = .completed,
        .detail = if (volume.created) "Created" else "Reused",
    });
}

test "creation belongs to one invocation even when replicas share a volume" {
    var resources = Resources{};
    const row = wire.Active{
        .id = "",
        .bindings = &.{},
        .network = "demo_default",
        .first_member = true,
        .volumes = &.{.{ .name = "data", .created = true }},
    };
    try resources.add(row, false);
    try std.testing.expect(!resources.connected and !resources.volumes[0].created);
    try resources.add(row, true);
    try resources.add(row, false);
    try std.testing.expectEqual(1, resources.count);
    try std.testing.expect(resources.connected and resources.volumes[0].created);
}

test "startup view rejects bad names, duplicate IDs and oversized mount lists" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id: [64]u8 = @splat('a');
    var row = wire.Active{ .id = &id, .bindings = &.{} };
    const pair = [_]wire.Active{ row, row };
    try t.expectError(error.DuplicateId, decode(a, try std.json.Stringify.valueAlloc(a, pair, .{})));
    const many: [mounts.limit + 1]wire.Volume = @splat(.{ .name = "logs", .created = false });
    row.volumes = &many;
    try t.expectError(error.InvalidSnapshot, decode(a, try std.json.Stringify.valueAlloc(a, .{row}, .{})));
    row.volumes = &.{.{ .name = "/private/path", .created = false }};
    try t.expectError(error.InvalidVolumeName, decode(a, try std.json.Stringify.valueAlloc(a, .{row}, .{})));
    row.volumes = &.{};
    row.network = "bad\x1b[2J";
    try t.expectError(error.InvalidNetworkName, decode(a, try std.json.Stringify.valueAlloc(a, .{row}, .{})));
}
