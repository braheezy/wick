// Buildx v0.39.1 bake/bake.go, ResolveGroup and loadLinks. Gather the
// requested set before following links so export policy never depends on order.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Fields = @import("../buildkit/request.zig").Fields;
const Options = @import("options.zig");
const Str = u.Str;
const V = u.V;
const empty = V{ .object = .empty };
const Selection = @This();

a: u.A,
groups: V,
targets: V,
options: Options,
requested: V = empty,
selected_groups: V = empty,
selected_targets: V = empty,
visiting: V = empty,
edges_left: u32 = 16384,

pub fn collect(s: *Selection, selection: []const Str) !V {
    const names = if (selection.len == 0) &[_]Str{"default"} else selection;
    var roots = std.json.Array.init(s.a);
    for (names) |name| {
        try s.request(name, 0);
        try roots.append(.{ .string = name });
    }
    if (s.requested.object.count() == 0) return error.NoTargets;
    if (!s.selected_groups.object.contains("default")) {
        var group = empty;
        try u.put(s.a, &group, "targets", .{ .array = roots });
        try u.put(s.a, &s.selected_groups, "default", group);
    }
    for (s.requested.object.keys()) |name| try s.link(name, 0);
    var plan = empty;
    try u.put(s.a, &plan, "group", s.selected_groups);
    try u.put(s.a, &plan, "target", s.selected_targets);
    return plan;
}

fn visit(s: *Selection, depth: u8) !void {
    if (depth > 32 or s.edges_left == 0) return error.TooManyDependencies;
    s.edges_left -= 1;
}

fn request(s: *Selection, name: Str, depth: u8) anyerror!void {
    try s.visit(depth);
    const group = u.get(s.groups, name) orelse return u.put(s.a, &s.requested, name, .null);
    if (u.get(s.selected_groups, name)) |previous| {
        if (previous == .null) return error.CircularGroup;
        return;
    }
    try u.put(s.a, &s.selected_groups, name, .null);
    for (try u.list(group, "targets")) |member| try s.request(try u.str(member), depth + 1);
    try u.put(s.a, &s.selected_groups, name, group);
}

fn link(s: *Selection, name: Str, depth: u8) anyerror!void {
    try s.visit(depth);
    if (s.selected_targets.object.contains(name)) return;
    if (s.visiting.object.contains(name)) return error.UnresolvedContext;
    var target = u.get(s.targets, name) orelse return error.UnknownTarget;
    try u.put(s.a, &s.visiting, name, .null);
    defer _ = s.visiting.object.swapRemove(name);
    const contexts = try u.map(u.get(target, "contexts") orelse empty);
    for (contexts.values()) |value| {
        const dep = std.mem.cutPrefix(u8, try u.str(value), "target:") orelse continue;
        try s.link(dep, depth + 1);
    }
    if (!target.object.contains("context")) try u.put(s.a, &target, "context", .{ .string = "." });
    if (!target.object.contains("dockerfile") and !target.object.contains("dockerfile-inline")) {
        try u.put(s.a, &target, "dockerfile", .{ .string = "Dockerfile" });
    }
    for ([_]Str{ "secret", "cache-from", "cache-to" }) |key| {
        if (u.get(target, key)) |values| {
            try u.put(s.a, &target, key, try s.descriptors(try u.items(values), !std.mem.eql(u8, key, "secret")));
        }
    }
    const attest = try @import("attest.zig").options(s.a, try u.list(target, "attest"), s.options);
    if (attest.array.items.len != 0) try u.put(s.a, &target, "attest", attest);
    try s.outputs(&target, s.requested.object.contains(name));
    // Postorder is the execution order. Each layout is ready before its consumers.
    try u.put(s.a, &s.selected_targets, name, target);
}

fn outputs(s: Selection, target: *V, requested: bool) !void {
    var values = std.json.Array.init(s.a);
    if (!requested) {
        try values.append(.{ .string = "type=cacheonly" });
    } else if (s.options.output.items.len > 0) {
        for (s.options.output.items) |spec| try values.append(.{ .string = spec });
    } else {
        try values.appendSlice(try u.list(target.*, "output"));
    }
    if (values.items.len == 0) {
        if (s.options.push) {
            try values.append(.{ .string = "type=image,push=true" });
        } else if (s.options.load) {
            try values.append(.{ .string = "type=docker" });
        } else return;
    }
    const exports = try s.descriptors(values.items, false);
    if (s.options.push) {
        for (exports.array.items) |*item| {
            if (u.eq(u8, try u.field(item.*, "type"), "image")) {
                try u.put(s.a, item, "push", .{ .string = "true" });
            }
        }
    }
    try u.put(s.a, target, "output", exports);
}

fn descriptors(s: Selection, values: []const V, cache: bool) !V {
    var result = std.json.Array.init(s.a);
    for (values) |value| {
        var descriptor = empty;
        if (value == .object) {
            const obj = value.object;
            for (obj.keys(), obj.values()) |key, v| try u.put(s.a, &descriptor, key, v);
        } else {
            const raw = try u.str(value);
            if (cache and std.mem.findScalar(u8, raw, '=') == null) {
                try u.put(s.a, &descriptor, "type", .{ .string = "registry" });
                try u.put(s.a, &descriptor, "ref", value);
                try result.append(descriptor);
                continue;
            }
            const fields = try Fields.parse(s.a, raw);
            var it = fields.values.iterator();
            while (it.next()) |entry| {
                try u.put(s.a, &descriptor, entry.key_ptr.*, .{ .string = entry.value_ptr.* });
            }
        }
        try result.append(descriptor);
    }
    return .{ .array = result };
}

test "Bake cache descriptors turn image shorthand into registry providers" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const selection = Selection{ .a = a, .groups = empty, .targets = empty, .options = .{} };
    const entries = try selection.descriptors(&.{ .{ .string = "demo:cache" }, .{ .string = "type=local,src=./cache" } }, true);
    const items = try u.items(entries);
    try t.expectEqualStrings("registry", try u.field(items[0], "type"));
    try t.expectEqualStrings("demo:cache", try u.field(items[0], "ref"));
    try t.expectEqualStrings("./cache", try u.field(items[1], "src"));
}
