// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187 build.md,
// attributes and additional_contexts. Local inputs resolve at the project,
// while the Dockerfile stays relative to its own context.
const std = @import("std");
const options = @import("build_options.zig");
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

pub fn nativePlatform(name: Str) bool {
    return eq(u8, name, "linux/arm64") or eq(u8, name, "linux/arm64/v8");
}

// compose-go v2.17.0 loader/validate.go requires exact membership.
pub fn checkPlatform(service: Map, native: bool, consistency: bool) !void {
    const value = service.get("platform") orelse return;
    const name = try text(value);
    if (native and !nativePlatform(name)) return error.UnsupportedPlatform;
    if (!consistency) return;
    const build = service.get("build") orelse return;
    if (build != .object) return;
    const list = build.object.get("platforms") orelse return;
    for (list.array.items) |item| if (eq(u8, name, item.string)) return;
    return error.PlatformMismatch;
}

pub fn local(arena: Allocator, base: @import("paths.zig").Base, value: Value) !Value {
    const path = try text(value);
    if (eq(u8, path, "-") or std.mem.findAny(u8, path, ":\r\n") != null) {
        return error.ExpectedLocalContext;
    }
    return .{ .string = try base.path(arena, path) };
}

pub const remote = @import("../buildkit/context.zig").remote;

pub fn contextPath(arena: Allocator, base: @import("paths.zig").Base, value: Value, named: bool) !Value {
    const path = try text(value);
    if (std.mem.findAny(u8, path, "\x00\r\n") != null) return error.ExpectedLocalContext;
    if (remote(path) or (named and (std.mem.startsWith(u8, path, "docker-image://") or
        std.mem.startsWith(u8, path, "service:")))) return value;
    return local(arena, base, value);
}

// compose-go v2.17.0 transform/canonical.go, paths/resolve.go.
// A bare list entry prevents conversion to a mapping in the raw model.
pub fn contextMap(arena: Allocator, input: Value, raw: bool) !Value {
    if (input == .array) {
        if (input.array.items.len == 0) return .{ .object = .empty };
        if (raw) {
            var list = input.array;
            try @import("merge.zig").uniqueList(arena, &list, "additional_contexts");
            for (list.items) |item| {
                if (std.mem.findScalar(u8, item.string, '=') == null) return .{ .array = list };
            }
            return model.environment(arena, .{ .array = list });
        }
    }
    if (input == .object) {
        if (input.object.contains("")) return error.InvalidEnvironment;
        var map = input;
        for (map.object.values()) |*item| {
            if (item.* == .null) {
                if (!raw) item.* = .{ .string = "" };
            } else if (item.* != .string) return error.InvalidEnvironment;
        }
        return map;
    }
    return model.environment(arena, input);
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
    @import("resource_metadata.zig").removeExtensions(&fields);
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
                vars.home(),
            ),
            .secrets => try @import("secrets.zig").grants(arena, v.*, behavior.build or behavior.launch),
            .context => v.* = try contextPath(arena, vars.paths(directory), v.*, false),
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
            .labels => {
                var labels: Map = .empty;
                try @import("labels.zig").inlineLabels(arena, &fields, &labels);
                for (labels.values()) |label| if (label != .string) return error.InvalidLabel;
                v.* = .{ .object = labels };
            },
            .additional_contexts => {
                v.* = try contextMap(arena, v.*, false);
                for (v.object.values()) |*ctx| {
                    if (ctx.string.len == 0 and !behavior.build and !behavior.launch) continue;
                    ctx.* = try contextPath(arena, vars.paths(directory), ctx.*, true);
                }
            },
            else => try normalizeOptions(arena, field, v, behavior.launch or behavior.build),
        }
    }
    pruneDefaults(&fields);
    @import("memory_mounts.zig").omitDefaultShm(&fields);
    return .{ .object = fields };
}

fn normalizeOptions(arena: Allocator, field: @import("compose_fields").Build, v: *Value, launch: bool) !void {
    switch (field) {
        .cache_from, .cache_to => {
            if (v.* != .array) return error.InvalidBuildCache;
            for (v.array.items) |entry| if (entry != .string) return error.InvalidBuildCache;
        },
        .no_cache_filter => try options.stages(arena, v, launch),
        .extra_hosts => v.* = try @import("network.zig").normalizeHosts(arena, v.*, if (launch) .build else .config),
        .ulimits => try @import("limits.zig").normalizeRules(v.*, launch),
        .shm_size => v.* = try @import("memory_mounts.zig").sharedSize(arena, v.*, false),
        .tags => {
            if (v.* != .array) return error.InvalidBuildTags;
            try @import("merge.zig").uniqueList(arena, &v.array, "tags");
            if (launch and v.array.items.len >= 32) return error.InvalidBuildTags;
            for (v.array.items) |tag| _ = try text(tag);
        },
        .platforms => {
            if (v.* != .array) return error.UnsupportedPlatform;
            for (v.array.items) |item| _ = try text(item);
        },
        .network => {
            const mode = try text(v.*);
            if (launch and !eq(u8, mode, "none") and !eq(u8, mode, "default") and !eq(u8, mode, "host")) return error.UnsupportedBuildNetwork;
        },
        .isolation => {
            const isolation = try text(v.*);
            if (launch and !eq(u8, isolation, "default")) return error.UnsupportedBuildField;
        },
        .entitlements => {
            if (v.* != .array or v.array.items.len > 64) return error.InvalidBuildEntitlements;
            for (v.array.items) |item| {
                if (std.mem.findAny(u8, try text(item), "\r\n\x00") != null) return error.InvalidBuildEntitlements;
            }
        },
        .privileged, .no_cache, .pull => v.* = try buildBoolean(v.*),
        else => return error.UnsupportedBuildField,
    }
}

fn pruneDefaults(fields: *Map) void {
    for ([_]Str{ "entitlements", "cache_from", "cache_to", "platforms", "tags", "secrets", "extra_hosts", "no_cache_filter" }) |key| {
        if (fields.get(key)) |items| {
            if (items.array.items.len == 0) _ = fields.orderedRemove(key);
        }
    }
    for ([_]Str{ "no_cache", "pull", "privileged" }) |key| {
        if (fields.get(key)) |flag| {
            if (!flag.bool) std.debug.assert(fields.orderedRemove(key));
        }
    }
    removeEmptyAttest(fields);
    if (fields.get("ssh")) |ssh| {
        if (ssh.array.items.len == 0) _ = fields.orderedRemove("ssh");
    }
    for ([_]Str{ "args", "ulimits", "labels", "additional_contexts" }) |key| {
        if (fields.get(key)) |entries| {
            if (entries.object.count() == 0) _ = fields.orderedRemove(key);
        }
    }
}

fn buildBoolean(value: Value) !Value {
    return .{ .bool = @import("yaml_scalar.zig").boolean(value) orelse return error.InvalidBuildBoolean };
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
        .{ "{context: 'file:///outside'}", error.ExpectedLocalContext },
        .{ "{additional_contexts: [foo=service:api]}", error.BuildCycle },
        .{ "{additional_contexts: [foo=service:missing]}", error.UnknownBuildService },
        .{ "{additional_contexts: [foo=service:db]}", error.MissingBuild },
        .{ "{platforms: linux/amd64}", error.UnsupportedPlatform },
        .{ "{entitlements: security.insecure}", error.InvalidBuildEntitlements },
        .{ "{isolation: hyperv}", error.UnsupportedBuildField },
        .{ "{additional_contexts: {src: null}}", error.ExpectedBuildString },
        .{ "{network: invalid}", error.UnsupportedBuildNetwork },
        .{ "{no_cache: sometimes}", error.InvalidBuildBoolean },
        .{ "{cache_from: type=local}", error.InvalidBuildCache },
        .{ "{cache_to: [{type: unsupported}]}", error.InvalidBuildCache },
        .{ "{ulimits: {nofile: {soft: 10, hard: 5}}}", error.InvalidUlimit },
        .{ "{no_cache_filter: ['foo,bar']}", error.InvalidBuildStages },
        .{ "{args: ['=bad']}", error.InvalidEnvKey },
        .{ "{dockerfile: test, dockerfile_inline: text}", error.ConflictingDockerfiles },
    };
    for (cases) |case| {
        const template = "services:\n  api:\n    build: {s}\n  db: {{image: alpine}}";
        const raw = try std.fmt.allocPrint(arena, template, .{case[0]});
        try std.testing.expectError(case[1], model.normalize(arena, raw, .{ .fallback = "demo" }));
    }
}

test "remote build context recognition does not extend to watched files or env files" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    for ([_]Str{ "https://example.invalid/src.tar.gz", "git@host:team/repo", "ssh://git@host/team/repo", "git://host/repo.git" }) |url| {
        const value = Value{ .string = url };
        try t.expectEqualStrings(url, (try contextPath(a, .{ .directory = "/project" }, value, false)).string);
        try t.expectEqualStrings(url, (try contextPath(a, .{ .directory = "/project" }, value, true)).string);
        try t.expectError(error.ExpectedLocalContext, local(a, .{ .directory = "/project" }, value));
    }
    const image = Value{ .string = "docker-image://alpine:3" };
    try t.expectError(error.ExpectedLocalContext, contextPath(a, .{ .directory = "/project" }, image, false));
    try t.expectEqualStrings(image.string, (try contextPath(a, .{ .directory = "/project" }, image, true)).string);
    const path = Value{ .string = "./github.com/org/repo" };
    try t.expectEqualStrings("/project/github.com/org/repo", (try contextPath(a, .{ .directory = "/project" }, path, false)).string);
}
