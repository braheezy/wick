// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187 build.md,
// attributes and additional_contexts. Local inputs resolve at the project,
// while the Dockerfile stays relative to its own context.
const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const eq = std.mem.eql;

fn text(v: Value) !Str {
    if (v != .string or v.string.len == 0) return error.ExpectedBuildString;
    return v.string;
}

pub fn platform(v: Value) !void {
    if (!eq(u8, try text(v), "linux/arm64")) return error.UnsupportedPlatform;
}

pub fn local(arena: Allocator, directory: ?Str, value: Value) !Value {
    const path = try text(value);
    if (path[0] == '~' or eq(u8, path, "-") or std.mem.findAny(u8, path, ":\r\n") != null) {
        return error.ExpectedLocalContext;
    }
    return .{ .string = try @import("paths.zig").resolve(arena, directory, path) };
}

fn validateDockerfiles(fields: Map) !void {
    if (fields.contains("dockerfile") and fields.contains("dockerfile_inline")) {
        return error.ConflictingDockerfiles;
    }
}

fn defaults(arena: Allocator, fields: *Map, normalize_defaults: bool) !void {
    if (!fields.contains("context")) try fields.put(arena, "context", .{ .string = "." });
    if (normalize_defaults and !fields.contains("dockerfile") and !fields.contains("dockerfile_inline")) {
        try fields.put(arena, "dockerfile", .{ .string = "Dockerfile" });
    }
}

pub fn normalize(arena: Allocator, directory: ?Str, value: Value, vars: *@import("Variables.zig"), behavior: model.LoadBehavior) !Value {
    var fields: Map = switch (value) {
        .string => .empty,
        .object => value.object,
        else => return error.ExpectedBuild,
    };
    if (value == .string) try fields.put(arena, "context", value);
    if (behavior.check_consistency) try validateDockerfiles(fields);
    try defaults(arena, &fields, behavior.normalize_defaults);
    for (fields.keys(), fields.values()) |key, *v| {
        const field = std.meta.stringToEnum(@import("compose_fields").Build, key) orelse
            return error.UnknownBuildField;
        switch (field) {
            .ssh => v.* = try @import("ssh.zig").normalize(
                arena,
                directory,
                v.*,
                vars.lookup("HOME"),
            ),
            .secrets => try @import("secrets.zig").grants(arena, v.*),
            .context => v.* = try local(arena, directory, v.*),
            .dockerfile => {
                const file = try text(v.*);
                if (eq(u8, file, "-") or std.mem.findScalar(u8, file, ':') != null) {
                    return error.ExpectedLocalDockerfile;
                }
            },
            .target, .dockerfile_inline => _ = try text(v.*),
            .sbom, .provenance => try attestString(v.*),
            .args => {
                var empty = @import("Variables.zig"){ .arena = arena };
                const args = try @import("dotenv.zig").mapping(
                    if (behavior.normalize_defaults) vars else &empty,
                    v.*,
                    behavior.normalize_defaults,
                );
                v.* = .{ .object = args };
            },
            .labels => v.* = try model.environment(arena, v.*),
            .additional_contexts => {
                v.* = try model.environment(arena, v.*);
                for (v.object.values()) |*ctx| {
                    if (!std.mem.startsWith(u8, ctx.string, "service:")) {
                        ctx.* = try local(arena, directory, ctx.*);
                    }
                }
            },
            .tags => {
                if (v.* != .array or v.array.items.len == 0 or v.array.items.len >= 32) {
                    return error.InvalidBuildTags;
                }
                for (v.array.items) |tag| _ = try text(tag);
            },
            .platforms => {
                if (v.* != .array or v.array.items.len != 1) return error.UnsupportedPlatform;
                try platform(v.array.items[0]);
            },
            .network => if (!eq(u8, try text(v.*), "none")) return error.UnsupportedBuildNetwork,
            .no_cache, .pull => v.* = try buildBoolean(v.*),
            else => return error.UnsupportedBuildField,
        }
    }
    pruneDefaults(&fields);
    return .{ .object = fields };
}

fn pruneDefaults(fields: *Map) void {
    for ([_]Str{ "no_cache", "pull" }) |key| {
        if (fields.get(key)) |flag| {
            if (!flag.bool) std.debug.assert(fields.orderedRemove(key));
        }
    }
    removeEmptyAttest(fields);
    if (fields.get("ssh")) |ssh| {
        if (ssh.array.items.len == 0) _ = fields.orderedRemove("ssh");
    }
    if (fields.get("args")) |args| {
        if (args.object.count() == 0) _ = fields.orderedRemove("args");
    }
}

fn buildBoolean(value: Value) !Value {
    const flag = try text(value);
    if (eq(u8, flag, "true")) return .{ .bool = true };
    if (eq(u8, flag, "false")) return .{ .bool = false };
    return error.InvalidBuildBoolean;
}

fn attestString(value: Value) !void {
    if (value != .string) return error.ExpectedBuildString;
}

fn removeEmptyAttest(fields: *Map) void {
    for ([_]Str{ "sbom", "provenance" }) |key| {
        if (fields.get(key)) |value| {
            if (value.string.len == 0) std.debug.assert(fields.orderedRemove(key));
        }
    }
}

pub fn contexts(service: Map) Map {
    const build = service.get("build") orelse return .empty;
    const result = build.object.get("additional_contexts") orelse return .empty;
    return result.object;
}

pub fn dependency(value: Value) ?Str {
    if (std.mem.startsWith(u8, value.string, "service:")) return value.string["service:".len..];
    return null;
}

// BuildKit target edges are independent of runtime startup order.
pub fn validateGraph(services: Map) !void {
    var done: [model.services_max]bool = @splat(false);
    for (0..services.count()) |_| {
        var progress = false;
        for (services.values(), 0..) |service, i| {
            if (done[i]) continue;
            for (contexts(service.object).values()) |ctx| {
                const key = dependency(ctx) orelse continue;
                const index = services.getIndex(key) orelse return error.UnknownBuildService;
                if (!services.values()[index].object.contains("build")) return error.MissingBuild;
                if (!done[index]) break;
            } else {
                done[i] = true;
                progress = true;
            }
        }
        if (!progress) break;
    }
    for (done[0..services.count()]) |ready| if (!ready) return error.BuildCycle;
}

test "invalid build paths, graph edges and unsupported options fail offline" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const cases = [_]struct { Str, anyerror }{
        .{ "{context: 'https://example.com'}", error.ExpectedLocalContext },
        .{ "{additional_contexts: [foo=service:api]}", error.BuildCycle },
        .{ "{additional_contexts: [foo=service:missing]}", error.UnknownBuildService },
        .{ "{additional_contexts: [foo=service:db]}", error.MissingBuild },
        .{ "{platforms: [linux/amd64]}", error.UnsupportedPlatform },
        .{ "{no_cache: sometimes}", error.InvalidBuildBoolean },
        .{ "{args: ['=bad']}", error.InvalidEnvKey },
        .{ "{dockerfile: test, dockerfile_inline: text}", error.ConflictingDockerfiles },
    };
    for (cases) |case| {
        const template = "services:\n  api:\n    build: {s}\n  db: {{image: alpine}}";
        const raw = try std.fmt.allocPrint(arena, template, .{case[0]});
        try std.testing.expectError(case[1], model.normalize(arena, raw, .{ .fallback = "demo" }));
    }
}
