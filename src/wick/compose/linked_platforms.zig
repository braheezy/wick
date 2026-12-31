// Compose v5.8.1 pkg/compose/build_bake.go emits target: links. Wick
// materializes those links as BuildKit v0.26.2 OCI layouts. A native-only
// layout cannot supply an unpinned FROM for another architecture.
const std = @import("std");
const A = std.mem.Allocator;
const Map = std.json.ObjectMap;
const Str = []const u8;
const native = @import("build_config.zig").nativePlatform;

const Variant = enum { amd64, both };

fn variant(target: Map) ?Variant {
    const platforms = target.get("platforms") orelse return null;
    var arm = false;
    var amd = false;
    for (platforms.array.items) |item| {
        if (native(item.string)) arm = true;
        if (std.mem.eql(u8, item.string, "linux/amd64")) amd = true;
    }
    if (!amd) return null;
    return if (arm) .both else .amd64;
}

fn linkedInput(a: A, targets: *Map, id: Str, kind: Variant) !Str {
    const key = try std.fmt.allocPrint(a, "input-{s}-{s}", .{ @tagName(kind), id });
    if (!targets.contains(key)) {
        const base = targets.get(id) orelse return error.UnknownBuildService;
        var input = try base.object.clone(a);
        // Only requested targets may publish, load or update cache tags.
        for ([_]Str{ "tags", "output", "cache-to", "attest" }) |field| _ = input.orderedRemove(field);
        var platforms = std.json.Array.init(a);
        try platforms.append(.{ .string = "linux/amd64" });
        if (kind == .both) try platforms.append(.{ .string = "linux/arm64" });
        try input.put(a, "platforms", .{ .array = platforms });
        try targets.putNoClobber(a, key, .{ .object = input });
    }
    return std.fmt.allocPrint(a, "target:{s}", .{key});
}

// Visit appended inputs too, so a chain or diamond reuses the same variant.
// Each unpinned service contributes at most two additional targets.
pub fn expand(a: A, services: Map, ids: []const Str, targets: *Map) !void {
    var implicit: Map = .empty;
    for (services.values(), ids[0..services.count()]) |service, id| {
        if (id.len == 0 or service.object.contains("platform")) continue;
        const build = service.object.get("build") orelse continue;
        if (!build.object.contains("platforms")) try implicit.put(a, id, .null);
    }
    const bound = targets.count() + 2 * implicit.count();
    var i: usize = 0;
    while (i < targets.count()) : (i += 1) {
        std.debug.assert(i < bound);
        const target = targets.values()[i].object;
        const kind = variant(target) orelse continue;
        const values = target.get("contexts") orelse continue;
        var contexts = try values.object.clone(a);
        for (contexts.values()) |*value| {
            const id = std.mem.cutPrefix(u8, value.string, "target:") orelse continue;
            if (!implicit.contains(id)) continue;
            const source = targets.get(id) orelse return error.UnknownBuildService;
            if (variant(source.object) != kind) value.string = try linkedInput(a, targets, id, kind);
        }
        // Inserting a linked input may have moved the target array.
        targets.values()[i].object.getPtr("contexts").?.* = .{ .object = contexts };
    }
}
