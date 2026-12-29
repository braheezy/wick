// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187, 05-services.md
// labels and label_file. Docker Compose 5.8.1 config retains absolute paths.
const std = @import("std");
const Variables = @import("Variables.zig");
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const Str = []const u8;

pub fn normalize(
    vars: *Variables,
    service: *Map,
    directory: Str,
    resolve: bool,
) !void {
    const arena = vars.arena;
    var labels: Map = .empty;
    if (service.getPtr("label_file")) |files| {
        const items: []const Value = switch (files.*) {
            .string => &.{files.*},
            .array => files.array.items,
            else => return error.InvalidLabelFile,
        };
        var paths = std.json.Array.init(arena);
        for (items) |item| {
            if (item != .string or item.string.len == 0 or std.mem.eql(u8, item.string, "-"))
                return error.InvalidLabelFile;
            const path = try std.fs.path.resolveAlloc(arena, &.{ directory, item.string });
            try paths.append(.{ .string = path });
            if (resolve) {
                errdefer std.debug.print("label_file {f}: ", .{std.zig.fmtString(path)});
                try @import("dotenv.zig").labels(vars, &labels, path);
            }
        }
        files.* = .{ .array = paths };
    }
    if (service.get("labels")) |inline_labels| {
        switch (inline_labels) {
            .object => |map| {
                for (map.keys(), map.values()) |key, value| {
                    const label: Value = if (value == .null) .{ .string = "" } else value;
                    try labels.put(arena, key, label);
                }
            },
            .array => |list| {
                for (list.items) |item| {
                    if (item != .string) return error.InvalidLabel;
                    const key = std.mem.sliceTo(item.string, '=');
                    const text = if (key.len == item.string.len) "" else item.string[key.len + 1 ..];
                    try labels.put(arena, key, .{ .string = text });
                }
            },
            else => return error.InvalidLabels,
        }
    }
    try store(arena, service, labels);
}

// One-off CLI labels override the normalized service labels, including
// label_file values, and use the same engine validation and canonical order.
pub fn mergeOverrides(arena: std.mem.Allocator, service: *Map, overrides: Map) !void {
    var merged: Map = .empty;
    if (service.get("labels")) |value| {
        for (value.object.keys(), value.object.values()) |key, label| {
            try merged.put(arena, key, label);
        }
    }
    for (overrides.keys(), overrides.values()) |key, label| try merged.put(arena, key, label);
    try store(arena, service, merged);
}

fn store(arena: std.mem.Allocator, service: *Map, labels: Map) !void {
    if (labels.count() == 0) {
        _ = service.orderedRemove("labels");
        return;
    }
    try @import("../container/labels.zig").validate(labels);
    // Reconciliation hashes only this canonical map, never paths or file order.
    const keys = try arena.dupe(Str, labels.keys());
    std.mem.sort(Str, keys, {}, less);
    var sorted: Map = .empty;
    for (keys) |key| try sorted.putNoClobber(arena, key, labels.get(key).?);
    try service.put(arena, "labels", .{ .object = sorted });
}

fn less(_: void, left: Str, right: Str) bool {
    return std.mem.lessThan(u8, left, right);
}
