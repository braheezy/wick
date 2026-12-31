// Buildx v0.39.1 bake/bake.go. Expand local targets before starting solves.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Str = u.Str;
const V = u.V;
const A = u.A;
const Plan = @This();
const Options = @import("options.zig");
const empty = V{ .object = .empty };
const Array = std.json.Array;
const eq = u.eq;
const max_targets = 1024;
a: A,
source: V,
groups: V,
targets: V = empty,
scope: V = empty,
resolved: V = empty,
attest_overrides: V = empty,
ssh_replacements: std.StringHashMapUnmanaged(void) = .empty,

fn merge(a: A, out: *V, input: V) !void {
    const fields = try u.map(input);
    for (fields.keys(), fields.values()) |k, v| try u.put(a, out, k, v);
}
// Inherited maps are independent. A child's overrides must never mutate
// its parent or a sibling sharing the same cached resolution.
fn inherit(a: A, target: *V, item: V) !void {
    const fields = try u.map(item);
    for (fields.keys(), fields.values()) |key, value| {
        if (u.is(key, "args", "labels") or eq(u8, key, "contexts")) {
            var map = u.get(target.*, key) orelse empty;
            try merge(a, &map, value);
            try u.put(a, target, key, map);
        } else if (eq(u8, key, "attest")) {
            var values = std.json.Array.init(a);
            const attest = @import("attest.zig");
            for (try u.list(target.*, key)) |item_value| try attest.merge(a, &values, item_value);
            for (try u.items(value)) |item_value| try attest.merge(a, &values, item_value);
            try u.put(a, target, key, .{ .array = values });
        } else if (eq(u8, key, "ssh")) {
            var values = Array.init(a);
            try values.appendSlice(try u.list(target.*, key));
            try values.appendSlice(try u.items(value));
            try u.put(a, target, key, .{ .array = values });
        } else try u.put(a, target, key, value);
    }
}
fn resolve(p: *Plan, key: Str, depth: u8) anyerror!V {
    if (depth > 32) return error.InvalidInheritance;
    if (u.get(p.resolved, key)) |target| return target;
    const item = u.get(p.targets, key) orelse return error.UnknownTarget;
    var target = empty;
    for (try u.list(item, "inherits")) |parent| {
        try inherit(p.a, &target, try p.resolve(try u.str(parent), depth + 1));
    }
    if (p.ssh_replacements.contains(key)) _ = target.object.orderedRemove("ssh");
    try inherit(p.a, &target, item);
    _ = target.object.orderedRemove("inherits");
    try p.applyAttestOverrides(key, &target);
    try u.put(p.a, &p.resolved, key, target);
    return target;
}
fn expand(a: A, scope: V, input: V, depth: u8) anyerror!V {
    if (depth > 32) return error.NestingTooDeep;
    switch (input) {
        .string => |s| {
            var out: std.Io.Writer.Allocating = .init(a);
            var rest = s;
            while (std.mem.indexOf(u8, rest, "${")) |i| {
                try out.writer.writeAll(rest[0..i]);
                // HCL native syntax, template interpolation escape. The
                // first dollar has already been copied. Never rescan it.
                const escaped = i != 0 and rest[i - 1] == '$';
                rest = rest[i + 2 ..];
                if (escaped) {
                    try out.writer.writeByte('{');
                    continue;
                }
                const end = std.mem.findScalar(u8, rest, '}') orelse return error.UnterminatedExpression;
                const v = u.get(scope, rest[0..end]) orelse return error.UnknownVariable;
                if (i == 0 and end + 1 == rest.len and out.written().len == 0) return v;
                try out.writer.writeAll(if (v == .string) v.string else try u.json(a, v));
                rest = rest[end + 1 ..];
            }
            if (rest.len == s.len) return input;
            try out.writer.writeAll(rest);
            return .{ .string = out.written() };
        },
        .array => |arr| {
            var list = Array.init(a);
            for (arr.items) |v| try list.append(try expand(a, scope, v, depth + 1));
            return .{ .array = list };
        },
        .object => |obj| {
            var copy = empty;
            for (obj.keys(), obj.values()) |k, v| try u.put(a, &copy, k, try expand(a, scope, v, depth + 1));
            return copy;
        },
        else => return input,
    }
}
fn generate(p: *Plan, key: Str) !void {
    var item = empty;
    try merge(p.a, &item, u.get(p.source, key).?);
    const axes = u.get(item, "matrix") orelse empty;
    const matrix = try u.map(try expand(p.a, p.scope, axes, 0));
    _ = item.object.orderedRemove("matrix");
    var count: usize = 1;
    for (matrix.values()) |axis| {
        const n = (try u.items(axis)).len;
        if (n == 0 or n > max_targets / count) return error.InvalidMatrix;
        count *= n;
    }
    if (p.targets.object.count() + count > max_targets) return error.TooManyTargets;
    var names = Array.init(p.a);
    for (0..count) |index| {
        var scope = empty;
        try merge(p.a, &scope, p.scope);
        var pos = index;
        var j: usize = matrix.count();
        while (j > 0) {
            j -= 1;
            const axis = try u.items(matrix.values()[j]);
            try u.put(p.a, &scope, matrix.keys()[j], axis[pos % axis.len]);
            pos /= axis.len;
        }
        var target = try expand(p.a, scope, item, 0);
        const name = if (u.get(target, "name")) |v| try u.str(v) else key;
        _ = target.object.orderedRemove("name");
        if (p.targets.object.contains(name)) return error.DuplicateTarget;
        try u.put(p.a, &p.targets, name, target);
        try names.append(.{ .string = name });
    }
    if (matrix.count() != 0) {
        var group = empty;
        try u.put(p.a, &group, "targets", .{ .array = names });
        try u.put(p.a, &p.groups, key, group);
    }
}
fn override(p: *Plan, option: Str) !void {
    const path = u.key(option);
    if (path.len == option.len) return error.InvalidOverride;
    const pattern = std.mem.sliceTo(path, '.');
    if (pattern.len == path.len) return error.InvalidOverride;
    const field = path[pattern.len + 1 ..];
    const value = option[path.len + 1 ..];
    var found = false;
    for (p.targets.object.keys(), p.targets.object.values()) |name, *target| {
        if (!u.is(pattern, "*", name)) continue;
        found = true;
        if (u.is(field, "ssh", "ssh+")) {
            try p.overrideSsh(name, target, field, value);
        } else if (std.mem.cutPrefix(u8, field, "args.")) |k| {
            if (k.len == 0) return error.InvalidOverride;
            var args = empty;
            try merge(p.a, &args, u.get(target.*, "args") orelse empty);
            try u.put(p.a, &args, k, .{ .string = value });
            try u.put(p.a, target, "args", args);
        } else if (u.is(field, "attest", "attest+")) {
            try p.addAttestOverride(name, value);
        } else {
            const platform = eq(u8, field, "platform");
            if (!platform and !u.is(field, "tags", "output") and !u.is(field, "cache-from", "cache-to")) return error.InvalidOverride;
            var values = Array.init(p.a);
            var parts = std.mem.splitScalar(u8, value, ',');
            if (platform) {
                while (parts.next()) |v| try values.append(.{ .string = v });
            } else try values.append(.{ .string = value });
            try u.put(p.a, target, if (platform) "platforms" else field, .{ .array = values });
        }
    }
    if (!found) return error.UnknownTarget;
}
// Apply these after inheritance, including the empty override which clears
// all inherited attestations. Parent overrides still flow to their children.
fn addAttestOverride(p: *Plan, name: Str, value: Str) !void {
    var values = if (u.get(p.attest_overrides, name)) |existing|
        existing.array
    else
        std.json.Array.init(p.a);
    try values.append(.{ .string = value });
    try u.put(p.a, &p.attest_overrides, name, .{ .array = values });
}

fn applyAttestOverrides(p: *Plan, name: Str, target: *V) !void {
    const overrides = try u.list(p.attest_overrides, name);
    if (overrides.len == 0) return;
    var values = std.json.Array.init(p.a);
    const attest = @import("attest.zig");
    for (try u.list(target.*, "attest")) |item| try attest.merge(p.a, &values, item);
    for (overrides) |item| {
        if (item.string.len == 0) {
            values.clearRetainingCapacity();
        } else try attest.merge(p.a, &values, item);
    }
    if (values.items.len == 0) {
        _ = target.object.orderedRemove("attest");
    } else try u.put(p.a, target, "attest", .{ .array = values });
}

// Bake's first replacement discards the inherited and file-declared SSH list.
// Subsequent overrides append entries, and += preserves the original list.
fn overrideSsh(p: *Plan, name: Str, target: *V, field: Str, value: Str) !void {
    var values = Array.init(p.a);
    const replace = eq(u8, field, "ssh") and !p.ssh_replacements.contains(name);
    if (replace) {
        try p.ssh_replacements.put(p.a, name, {});
    } else {
        try values.appendSlice(try u.list(target.*, "ssh"));
    }
    if (value.len != 0) try values.append(.{ .string = value });
    try u.put(p.a, target, "ssh", .{ .array = values });
}

pub fn evaluate(a: A, env: std.process.Environ, text: Str, options: Options) !V {
    if (text.len > 1 << 20) return error.FileTooLarge;
    const json = std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \r\n\t"), "{");
    const doc = if (json) try u.parse(a, text) else try @import("hcl.zig").parse(a, text);
    var p = Plan{
        .a = a,
        .source = u.get(doc, "target") orelse return error.NoTargets,
        .groups = empty,
    };
    const vars = try u.map(u.get(doc, "variable") orelse empty);
    for (vars.keys(), vars.values()) |k, v| {
        const value = if (env.getPosix(k)) |raw|
            V{ .string = raw }
        else
            u.get(v, "default") orelse V{ .string = "" };
        try u.put(a, &p.scope, k, value);
    }
    p.groups = try expand(a, p.scope, u.get(doc, "group") orelse empty, 0);
    _ = try u.map(p.groups);
    for ((try u.map(p.source)).keys()) |key| try p.generate(key);
    for (options.set.items) |option| try p.override(option);
    for (p.targets.object.keys()) |key| _ = try p.resolve(key, 0);
    var selected = @import("selection.zig"){
        .a = a,
        .groups = p.groups,
        .targets = p.resolved,
        .options = options,
    };
    return selected.collect(options.names.items);
}

test "Bake rejects inheritance loops, duplicate matrix names and missing targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidInheritance, evaluate(a, .empty,
        \\target "default" { inherits = ["other"] }
        \\target "other" { inherits = ["default"] }
    , .{}));
    try std.testing.expectError(error.DuplicateTarget, evaluate(a, .empty,
        \\target "default" { matrix = { arch = ["amd64", "arm64"] } }
    , .{}));
    try std.testing.expectError(error.UnknownTarget, evaluate(a, .empty,
        \\target "default" { contexts = { base = "target:missing" } }
    , .{}));
}

test "Bake validates groups and linked inputs before starting independent builds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.CircularGroup, evaluate(a, .empty,
        \\group "default" { targets = ["web", "nested"] }
        \\group "nested" { targets = ["default"] }
        \\target "web" {}
    , .{}));
    try std.testing.expectError(error.UnresolvedContext, evaluate(a, .empty,
        \\group "default" { targets = ["good", "web"] }
        \\target "good" {}
        \\target "web" { contexts = { base = "target:base" } }
        \\target "base" { contexts = { web = "target:web" } }
    , .{}));
}

test "Bake schedules a shared dependency once and isolates sibling overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options = try Options.parse(a, &.{ "--push", "--set", "web.args.X=updated" });
    const plan = try evaluate(a, .empty,
        \\variable "ARGS" { default = { X = "original" } }
        \\group "default" { targets = ["web", "test"] }
        \\target "web" { args = ARGS contexts = { base = "target:base" } }
        \\target "test" { args = ARGS contexts = { base = "target:base" } }
        \\target "base" { output = ["type=registry"] }
    , options);
    const targets = u.get(plan, "target").?;
    try std.testing.expectEqual(3, targets.object.count());
    try std.testing.expectEqualStrings("base", targets.object.keys()[0]);
    const base_output = try u.list(u.get(targets, "base").?, "output");
    try std.testing.expectEqualStrings("cacheonly", try u.field(base_output[0], "type"));
    const test_args = u.get(u.get(targets, "test").?, "args").?;
    try std.testing.expectEqualStrings("original", try u.field(test_args, "X"));
}

test "Bake attestation overrides retain inherited companion and disable by type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\target "base" {
        \\  attest = ["type=sbom,generator=fixture/scanner", "type=provenance,mode=max"]
        \\}
        \\target "default" { inherits = ["base"] }
    ;
    const opts = try Options.parse(a, &.{ "--sbom=false", "--print" });
    const result = try evaluate(a, .empty, source, opts);
    const target = u.get(u.get(result, "target").?, "default").?;
    const values = try u.list(target, "attest");
    try std.testing.expectEqual(@as(usize, 2), values.len);
    try std.testing.expect(u.get(values[0], "disabled").?.bool);
    try std.testing.expectEqualStrings("max", try u.field(values[1], "mode"));
}

test "Bake set clears inherited attestations and appends a fresh override" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\target "base" { attest = ["type=sbom,generator=old"] }
        \\target "default" { inherits = ["base"] }
    ;
    const opts = try Options.parse(a, &.{
        "--set=default.attest=", "--set=default.attest+=type=provenance,disabled=true",
    });
    const result = try evaluate(a, .empty, source, opts);
    const target = u.get(u.get(result, "target").?, "default").?;
    const values = try u.list(target, "attest");
    try std.testing.expectEqual(@as(usize, 1), values.len);
    try std.testing.expectEqualStrings("provenance", try u.field(values[0], "type"));
    try std.testing.expect(u.get(values[0], "disabled").?.bool);
}

test "Bake SSH overrides replace or append to inherited target grants" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const doc =
        \\target "parent" { ssh = ["default=/old"] }
        \\target "default" { inherits = ["parent"] ssh = ["named=/first"] }
    ;
    const options = try Options.parse(arena, &.{
        "--set", "default.ssh=default=/new", "--set", "default.ssh=named=/second",
    });
    const result = try evaluate(arena, .empty, doc, options);
    const target = u.get(u.get(result, "target").?, "default").?;
    const entries = try u.list(target, "ssh");
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("default=/new", entries[0].string);
    try std.testing.expectEqualStrings("named=/second", entries[1].string);
    const append = try Options.parse(arena, &.{ "--set", "default.ssh+=extra=/socket" });
    const appended = try evaluate(arena, .empty, doc, append);
    const appended_target = u.get(u.get(appended, "target").?, "default").?;
    try std.testing.expectEqual(@as(usize, 3), (try u.list(appended_target, "ssh")).len);
}

test "Bake expands variables once and preserves escaped Dockerfile expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scope = empty;
    try u.put(a, &scope, "MODE", .{ .string = "release" });
    const v = try expand(a, scope, .{ .string = "$${MODE}:${MODE}:$$${OTHER}:$${" }, 0);
    try std.testing.expectEqualStrings("${MODE}:release:$${OTHER}:${", v.string);
    try std.testing.expectError(error.UnknownVariable, expand(a, scope, .{ .string = "$${SAFE}:${UNKNOWN}" }, 0));
}
