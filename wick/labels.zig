// Docker Engine v1.52 ContainerCreate.Labels, ContainerList.Labels and
// ContainerInspect.Config.Labels. The engine owns the Compose namespace.
const std = @import("std");
const wire = @import("compose/wire.zig");
const Map = std.json.ObjectMap;
const Str = []const u8;

pub const bytes_max = 4096;
const count_max = 128;
// A single Darwin page per small label map would dominate dense pools.
const storage = std.heap.smp_allocator;

pub fn validate(map: Map) !void {
    if (map.count() > count_max) return error.TooManyLabels;
    for (map.keys(), map.values()) |key, value| {
        if (key.len == 0 or std.mem.findAny(u8, key, "=\x00\r\n") != null)
            return error.InvalidLabelKey;
        if (std.mem.startsWith(u8, key, "com.docker.compose.")) return error.ReservedLabel;
        if (value != .string or std.mem.findScalar(u8, value.string, 0) != null)
            return error.InvalidLabelValue;
    }
    var bytes: [bytes_max]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    const labels = std.json.Value{ .object = map };
    std.json.Stringify.value(labels, .{}, &out) catch return error.LabelsTooLarge;
}

// Encode once at create. Never retain a borrowed request slice or allocate
// for an unlabeled slot. The complete object includes the verified owner.
pub const Stored = struct {
    json: Str = "",

    pub fn init(identity: wire.Identity, input: ?std.json.Value) !Stored {
        const value = input orelse return .{};
        if (value != .object) return error.InvalidLabels;
        if (value.object.count() == 0) return .{};
        try validate(value.object);
        var bytes: [bytes_max + 512]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        var writer = std.json.Stringify{ .writer = &out };
        try writer.beginObject();
        if (identity.get()) |owner| try owner.writeLabelFields(&writer);
        for (value.object.keys(), value.object.values()) |key, entry| {
            try writer.objectField(key);
            try writer.write(entry.string);
        }
        try writer.endObject();
        return .{ .json = try storage.dupe(u8, out.buffered()) };
    }

    pub fn clear(self: *Stored) void {
        if (self.json.len != 0) storage.free(self.json);
        self.* = .{};
    }

    pub fn view(self: Stored, identity: wire.Identity) View {
        return .{ .json = self.json, .identity = identity };
    }
};

const View = struct {
    json: Str,
    identity: wire.Identity,

    pub fn jsonStringify(self: View, writer: *std.json.Stringify) !void {
        if (self.json.len == 0) return self.identity.jsonStringify(writer);
        try writer.beginWriteRaw();
        try writer.writer.writeAll(self.json);
        writer.endWriteRaw();
    }
};

test "raw create labels cannot replace Compose identity or exceed response budgets" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const identity: wire.Identity = .{};
    var map: Map = .empty;
    try map.put(allocator, "com.docker.compose.service", .{ .string = "fake" });
    try t.expectError(error.ReservedLabel, Stored.init(identity, .{ .object = map }));
    map.clearRetainingCapacity();
    try map.put(allocator, "nested", .{ .object = .empty });
    try t.expectError(error.InvalidLabelValue, Stored.init(identity, .{ .object = map }));
    const large: [bytes_max]u8 = @splat('x');
    try map.put(allocator, "nested", .{ .string = &large });
    try t.expectError(error.LabelsTooLarge, Stored.init(identity, .{ .object = map }));
    map.clearRetainingCapacity();
    for (0..count_max + 1) |i| {
        const key = try std.fmt.allocPrint(allocator, "l{d}", .{i});
        try map.put(allocator, key, .{ .string = "" });
    }
    try t.expectError(error.TooManyLabels, Stored.init(identity, .{ .object = map }));
}

test "serialized labels outlive create input and clear on repeated teardown" {
    const t = std.testing;
    var labels = blk: {
        var input = std.heap.ArenaAllocator.init(t.allocator);
        defer input.deinit();
        var map: Map = .empty;
        const value = try input.allocator().dupe(u8, "api");
        try map.put(input.allocator(), "tier", .{ .string = value });
        break :blk try Stored.init(.{}, .{ .object = map });
    };
    defer labels.clear();
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, labels.view(.{}), .{});
    defer t.allocator.free(encoded);
    try t.expectEqualStrings("{\"tier\":\"api\"}", encoded);
    labels.clear();
    try t.expectEqual(0, labels.json.len);
}
