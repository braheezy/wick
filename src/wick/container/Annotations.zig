// Docker Engine API v1.52 HostConfig.Annotations and ContainerSummary.HostConfig.Annotations.
// Wick retains these as opaque runtime metadata in the container slot.
const Annotations = @This();
const std = @import("std");
const Map = std.json.ObjectMap;
const storage = std.heap.smp_allocator;

pub const count_max = 128;
pub const bytes_max = 4096;

json: []u8 = &.{},

// Docker CLI v29.10.2 opts.MapOpts.Set splits at the first equals sign.
// A bare key has an empty value and the last occurrence wins.
pub fn append(arena: std.mem.Allocator, map: *Map, pair: []const u8) !void {
    const key = std.mem.sliceTo(pair, '=');
    const value = if (key.len == pair.len) "" else pair[key.len + 1 ..];
    if (map.count() == count_max and !map.contains(key)) return error.TooManyAnnotations;
    if (pair.len > bytes_max) return error.AnnotationsTooLarge;
    try map.put(arena, key, .{ .string = value });
}

pub fn validate(map: Map) !void {
    if (map.count() == 0) return;
    if (map.count() > count_max) return error.TooManyAnnotations;
    for (map.keys(), map.values()) |key, value| {
        if (value != .string) return error.InvalidAnnotations;
        if (!std.unicode.utf8ValidateSlice(key)) return error.InvalidAnnotations;
        if (!std.unicode.utf8ValidateSlice(value.string)) return error.InvalidAnnotations;
    }
    var bytes: [bytes_max]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    std.json.Stringify.value(std.json.Value{ .object = map }, .{}, &writer) catch
        return error.AnnotationsTooLarge;
}

pub fn save(self: *Annotations, input: ?std.json.Value) !void {
    std.debug.assert(self.json.len == 0);
    const value = input orelse return;
    if (value != .object) return error.InvalidAnnotations;
    try validate(value.object);
    if (value.object.count() == 0) return;
    var bytes: [bytes_max]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(value, .{}, &writer);
    self.json = try storage.dupe(u8, writer.buffered());
}

pub fn clear(self: *Annotations) void {
    if (self.json.len != 0) storage.free(self.json);
    self.* = .{};
}

pub fn jsonStringify(self: Annotations, writer: *std.json.Stringify) !void {
    if (self.json.len == 0) return writer.write(std.json.Value{ .object = .empty });
    try writer.beginWriteRaw();
    try writer.writer.writeAll(self.json);
    writer.endWriteRaw();
}

test "annotation storage owns request data and bounds encoded maps" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stored: Annotations = .{};
    defer stored.clear();
    for ([_][]const u8{ "[]", "{\"bad\":1}", "{\"bad\":null}" }) |json| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        try t.expectError(error.InvalidAnnotations, stored.save(value));
        try t.expectEqual(0, stored.json.len);
    }
    var pair = "org.example=quoted \" value".*;
    var map: Map = .empty;
    try append(a, &map, &pair);
    try stored.save(.{ .object = map });
    @memset(&pair, 'x');
    try t.expectEqualStrings("{\"org.example\":\"quoted \\\" value\"}", stored.json);

    stored.clear();
    const empty = try std.json.Stringify.valueAlloc(a, stored, .{});
    try t.expectEqualStrings("{}", empty);
    map = .empty;
    for (0..count_max) |index| {
        const text = try std.fmt.allocPrint(a, "key{d}=v", .{index});
        try append(a, &map, text);
    }
    try t.expectError(error.TooManyAnnotations, append(a, &map, "extra=v"));
    try append(a, &map, "key0=changed");
    try validate(map);
    const large: [bytes_max]u8 = @splat('x');
    try map.put(a, "key0", .{ .string = &large });
    try t.expectError(error.AnnotationsTooLarge, stored.save(.{ .object = map }));
    try t.expectEqual(0, stored.json.len);
}
