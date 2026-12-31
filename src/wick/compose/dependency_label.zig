// Docker Compose v5.8.1 pkg/compose/{create,depends_on_label,compose}.go.
// Only native owners supply these records. No YAML or file paths are read.
const std = @import("std");
const names = @import("names.zig");
const Map = std.json.ObjectMap;
const A = std.mem.Allocator;
const Str = []const u8;
const eq = std.mem.eql;

pub const key = "com.docker.compose.depends_on";
pub const max_bytes = names.services_max * (64 + ":service_completed_successfully:false,".len);

fn before(_: void, lhs: Str, rhs: Str) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

pub fn encode(a: A, service: Map) !Str {
    const deps = service.get("depends_on") orelse return "";
    if (deps.object.count() > names.services_max) return error.TooManyServices;
    const entries = try a.alloc(Str, deps.object.count());
    for (deps.object.keys(), deps.object.values(), entries) |name, edge, *dest| {
        const condition = edge.object.get("condition").?.string;
        dest.* = try std.fmt.allocPrint(a, "{s}:{s}:{}", .{ name, condition, if (edge.object.get("restart")) |v| v.bool else false });
    }
    std.mem.sort(Str, entries, {}, before);
    const text = try std.mem.join(a, ",", entries);
    try validate(text);
    return text;
}

const Edge = struct { name: Str, condition: Str, restart: bool };

fn parse(item: Str) !Edge {
    var parts = std.mem.splitScalar(u8, item, ':');
    const name = parts.first();
    names.validateServiceName(name) catch return error.InvalidDependencyLabel;
    if (name.len > 64) return error.InvalidDependencyLabel;
    const condition = parts.next() orelse return error.InvalidDependencyLabel;
    if (!eq(u8, condition, "service_started") and !eq(u8, condition, "service_healthy") and
        !eq(u8, condition, "service_completed_successfully")) return error.InvalidDependencyLabel;
    const flag = parts.next() orelse return error.InvalidDependencyLabel;
    const restart = eq(u8, flag, "true");
    if ((!restart and !eq(u8, flag, "false")) or parts.next() != null) return error.InvalidDependencyLabel;
    return .{ .name = name, .condition = condition, .restart = restart };
}

pub fn validate(text: Str) !void {
    if (text.len == 0) return;
    if (text.len > max_bytes) return error.InvalidDependencyLabel;
    var items = std.mem.splitScalar(u8, text, ',');
    var count: usize = 0;
    var previous: Str = "";
    var last_name: Str = "";
    while (items.next()) |item| {
        const edge = try parse(item);
        if (count == names.services_max or !before({}, previous, item) or eq(u8, last_name, edge.name))
            return error.InvalidDependencyLabel;
        previous = item;
        last_name = edge.name;
        count += 1;
    }
}

// Wick compose v1 optional_dependencies. Bit i records required:false
// for entry i in the sorted Compose label, before selection filters it.
// Four JSON u32 words keep all 128 flags exact for JSON readers.
pub const Mask = [4]u32;

comptime {
    std.debug.assert(names.services_max <= @bitSizeOf(Mask));
}

fn bit(index: usize) u32 {
    return @as(u32, 1) << @intCast(index % 32);
}

pub fn optional(service: Map, encoded: Str) ?Mask {
    if (encoded.len == 0) return null;
    const edges = service.get("depends_on").?.object;
    var mask: Mask = @splat(0);
    var items = std.mem.splitScalar(u8, encoded, ',');
    var index: usize = 0;
    var found = false;
    while (items.next()) |item| : (index += 1) {
        const edge = edges.get(std.mem.sliceTo(item, ':')).?.object;
        const required = edge.get("required") orelse continue;
        if (required.bool) continue;
        mask[index / 32] |= bit(index);
        found = true;
    }
    return if (found) mask else null;
}

pub fn validateMask(text: Str, mask: Mask) !void {
    if (text.len == 0 or text.len > max_bytes) return error.InvalidDependencyLabel;
    const count = std.mem.countScalar(u8, text, ',') + 1;
    if (count > names.services_max) return error.InvalidDependencyLabel;
    for (count..@bitSizeOf(Mask)) |i| {
        if (mask[i / 32] & bit(i) != 0) return error.InvalidDependencyLabel;
    }
}

pub fn decode(a: A, text: Str, optional_mask: ?Mask) !Map {
    if (optional_mask) |mask| try validateMask(text, mask);
    try validate(text);
    var deps: Map = .empty;
    if (text.len == 0) return deps;
    var items = std.mem.splitScalar(u8, text, ',');
    while (items.next()) |item| {
        const edge = try parse(item);
        var options: Map = .empty;
        try options.put(a, "condition", .{ .string = edge.condition });
        if (edge.restart) try options.put(a, "restart", .{ .bool = true });
        const index = deps.count();
        const required = if (optional_mask) |mask| mask[index / 32] & bit(index) == 0 else true;
        try options.put(a, "required", .{ .bool = required });
        try deps.putNoClobber(a, edge.name, .{ .object = options });
    }
    return deps;
}

// Both fileless lifecycle commands and alpha generate operate on a subset
// of the original project. Never add services just because a label names them.
pub fn retainSelected(deps: *Map, selected: anytype) void {
    var i = deps.count();
    while (i > 0) {
        i -= 1;
        if (!selected.contains(deps.keys()[i])) deps.orderedRemoveAt(i);
    }
}

test "Compose dependency label preserves sorted edges and rejects malformed metadata" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "api.dev:service_started:false,api:service_healthy:true,seed:service_completed_successfully:false";
    const deps = try decode(a, text, null);
    try t.expect(deps.get("api").?.object.get("required").?.bool);
    try t.expectError(error.InvalidDependencyLabel, decode(a, text, .{ 8, 0, 0, 0 }));
    try t.expectError(error.InvalidDependencyLabel, decode(a, "", .{ 1, 0, 0, 0 }));
    try t.expect(deps.get("api").?.object.contains("restart"));
    try t.expect(!deps.get("seed").?.object.contains("restart"));
    var service: Map = .empty;
    try service.put(a, "depends_on", .{ .object = deps });
    try t.expectEqualStrings(text, try encode(a, service));
    const restored = try decode(a, text, .{ 5, 0, 0, 0 });
    try t.expect(!restored.get("api.dev").?.object.get("required").?.bool);
    try t.expect(restored.get("api").?.object.get("required").?.bool);
    try service.put(a, "depends_on", .{ .object = restored });
    try t.expectEqual(@as(Mask, .{ 5, 0, 0, 0 }), optional(service, text).?);
    for ([_]Str{ "api", "db:other:false", "api:service_started:1", "a:service_started:false,a:service_started:true", "db:service_started:true," }) |bad|
        try t.expectError(error.InvalidDependencyLabel, validate(bad));
}
