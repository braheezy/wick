// Compose v5.8.1 pkg/compose/create.go prepareNetworks. Wick compose v1
// indexes metadata by the same bridge lanes used for IPAM and aliases.
// These labels are display data. They never grant ownership or access.
const std = @import("std");
const labels = @import("../container/labels.zig");
const wire = @import("../compose/wire.zig");
const Self = @This();
const Str = []const u8;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const storage = std.heap.smp_allocator;
const prefix = "com.docker.compose.";
pub const project_key = prefix ++ "project";
pub const network_key = prefix ++ "network";
pub const version_key = prefix ++ "version";
pub const Wire = [8]?Value;
pub const bytes_max = 8 * labels.bytes_max;

lanes: [8]Str = @splat(""),

pub fn clear(self: *Self) void {
    for (self.lanes) |data| if (data.len != 0) storage.free(data);
    self.* = .{};
}

pub fn inherit(self: *Self, lane: u3, data: Str) !void {
    std.debug.assert(self.lanes[lane].len == 0);
    if (data.len > labels.bytes_max) return error.LabelsTooLarge;
    if (data.len != 0) self.lanes[lane] = try storage.dupe(u8, data);
}

pub fn validate(map: Map, project: Str) !Str {
    try labels.validateInput(map);
    const source = map.get(project_key) orelse return error.InvalidNetworkLabel;
    if (!std.mem.eql(u8, source.string, project)) return error.InvalidNetworkLabel;
    const name = map.get(network_key) orelse return error.InvalidNetworkLabel;
    try wire.validateNetwork(name.string);
    for (map.keys()) |key| {
        if (!std.mem.startsWith(u8, key, prefix)) continue;
        if (std.mem.eql(u8, key, project_key) or std.mem.eql(u8, key, network_key) or std.mem.eql(u8, key, version_key)) continue;
        return error.ReservedLabel;
    }
    return name.string;
}

pub fn save(self: *Self, owner: wire.Owner, input: Wire) !void {
    errdefer self.clear();
    for (input, 0..) |entry, i| {
        const value = entry orelse continue;
        if (owner.membership & (@as(u8, 1) << @intCast(i)) == 0 or value != .object) return error.InvalidNetworkLabel;
        _ = try validate(value.object, owner.project);
        self.lanes[i] = try std.json.Stringify.valueAlloc(storage, value, .{});
    }
}

pub fn view(self: *const Self, lane: u8) ?labels.View {
    if (self.lanes[lane].len == 0) return null;
    return .{ .json = self.lanes[lane], .identity = .{} };
}

test "native network labels reject foreign project, identity keys and detached lanes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const owner = wire.Owner{ .project = "demo", .service = "api", .hash = "" };
    var entries: Wire = @splat(null);
    var stored: Self = .{};
    defer stored.clear();
    var map: Map = .empty;
    try map.put(a, project_key, .{ .string = "other" });
    try map.put(a, network_key, .{ .string = "front" });
    try t.expectError(error.InvalidNetworkLabel, validate(map, owner.project));
    try map.put(a, project_key, .{ .string = "demo" });
    entries[0] = .{ .object = map };
    entries[1] = entries[0];
    try t.expectError(error.InvalidNetworkLabel, stored.save(owner, entries));
    try t.expectEqual(0, stored.lanes[0].len);
    try map.put(a, prefix ++ "service", .{ .string = "other" });
    try t.expectError(error.ReservedLabel, validate(map, owner.project));
}
