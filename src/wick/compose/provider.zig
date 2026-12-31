// Compose specification 2109aa20, 05-services.md provider.
// compose-go v2.17.0 types.ServiceProviderConfig and MultiOptions.
const std = @import("std");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const A = std.mem.Allocator;

fn options(a: A, input: Value) !Map {
    if (input != .object) return error.InvalidProviderOptions;
    var result: Map = .empty;
    for (input.object.keys(), input.object.values()) |key, item| {
        if (key.len == 0) return error.InvalidProviderOptions;
        var values = std.json.Array.init(a);
        switch (item) {
            .string => try values.append(item),
            .array => {
                for (item.array.items) |v| {
                    if (v != .string) return error.InvalidProviderOptions;
                    try values.append(v);
                }
            },
            else => return error.InvalidProviderOptions,
        }
        if (values.items.len != 0) try result.put(a, key, .{ .array = values });
    }
    return result;
}

pub fn normalize(a: A, input: Value) !Value {
    if (input != .object) return error.InvalidProvider;
    const kind = input.object.get("type") orelse return error.MissingProviderType;
    if (kind != .string or kind.string.len == 0) return error.InvalidProvider;
    var result: Map = .empty;
    try result.put(a, "type", kind);
    for (input.object.keys(), input.object.values()) |key, value| {
        if (std.mem.eql(u8, key, "type") or std.mem.startsWith(u8, key, "x-")) continue;
        if (!std.mem.eql(u8, key, "options")) return error.UnknownProviderField;
        const normalized = try options(a, value);
        if (normalized.count() != 0) try result.put(a, key, .{ .object = normalized });
    }
    return .{ .object = result };
}

test "selected providers never fall back to launching an image" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const model = @import("model.zig");
    const selected =
        \\services:
        \\  db: {image: alpine, provider: {type: example}}
        \\  app: {image: nginx, depends_on: [db]}
    ;
    try std.testing.expectError(error.UnsupportedServiceProvider, model.normalize(arena, selected, .{ .fallback = "demo" }));
    const inactive = try model.normalize(arena,
        \\services:
        \\  db: {profiles: [external], provider: {type: example}}
        \\  app: {image: nginx}
    , .{ .fallback = "demo" });
    try std.testing.expectEqual(1, inactive.object.get("services").?.object.count());
}

test "provider types must be strings even through YAML aliases" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const model = @import("model.zig");
    for ([_][]const u8{ "true", "42" }) |kind| {
        const input = try std.fmt.allocPrint(storage.allocator(), "x-kind: &kind {s}\nservices: {{db: {{provider: {{type: *kind}}}}}}", .{kind});
        try std.testing.expectError(error.InvalidProvider, model.normalize(storage.allocator(), input, .{ .fallback = "demo", .scope = .config }));
    }
}
