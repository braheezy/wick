// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187 build.md
// (secrets), 09-secrets.md. Only source descriptors enter the model.
// Buildx resolves build grants. Only the create client resolves runtime grants.
const runtime = @import("../container/runtime_secrets.zig");
const sources = @import("../container/secret_source.zig");
const std = @import("std");
const fields = @import("compose_fields");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;

fn text(value: Value) !Str {
    if (value != .string or value.string.len == 0) return error.InvalidSecret;
    return value.string;
}

fn identifier(name: Str) !void {
    if (name.len == 0 or name.len > 256 or std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, "..")) return error.InvalidSecretId;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') {
            return error.InvalidSecretId;
        }
    }
}

fn secretId(grant: Map) Str {
    return (grant.get("target") orelse grant.get("source").?).string;
}

pub fn grants(arena: Allocator, value: Value) !void {
    return normalizeGrants(arena, value, false);
}

// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187
// 05-services.md, secrets. Compose 5.8.1 expands omitted targets.
pub fn serviceGrants(arena: Allocator, value: Value) !void {
    return normalizeGrants(arena, value, true);
}

fn normalizeGrants(arena: Allocator, value: Value, service: bool) !void {
    if (value != .array or value.array.items.len == 0 or value.array.items.len > 64) {
        return error.InvalidSecretGrants;
    }
    var seen: Map = .empty;
    for (value.array.items) |*item| {
        if (item.* == .string) {
            var grant: Map = .empty;
            try grant.put(arena, "source", item.*);
            item.* = .{ .object = grant };
        }
        if (item.* != .object or !item.object.contains("source")) return error.MissingSecretSource;
        for (item.object.keys(), item.object.values()) |key, *v| {
            const field = std.meta.stringToEnum(fields.Grant, key) orelse
                return error.UnknownGrantField;
            const raw = try text(v.*);
            switch (field) {
                .source => try identifier(raw),
                .target => try identifier(if (service) sources.filename(raw) else raw),
                .uid, .gid => {
                    _ = std.fmt.parseInt(u32, raw, 10) catch return error.InvalidSecretOwner;
                },
                .mode => {
                    const base: u8 = if (raw[0] == '0') 8 else 10;
                    const mode = std.fmt.parseInt(u9, raw, base) catch
                        return error.InvalidSecretMode;
                    v.* = .{ .string = try std.fmt.allocPrint(arena, "0{o:0>3}", .{mode}) };
                },
            }
        }
        if (service and !item.object.contains("target")) {
            const path = try std.fmt.allocPrint(arena, "/run/secrets/{s}", .{secretId(item.object)});
            try item.object.put(arena, "target", .{ .string = path });
        }
        const id = if (service) sources.filename(secretId(item.object)) else secretId(item.object);
        if (seen.contains(id)) return error.DuplicateSecretId;
        try seen.putNoClobber(arena, id, .null);
    }
}

pub fn normalize(arena: Allocator, project: *Map, directory: ?Str, behavior: @import("model.zig").LoadBehavior) !void {
    const definitions = project.get("secrets") orelse Value{ .object = .empty };
    if (definitions != .object) return error.ExpectedSecrets;
    for (definitions.object.keys(), definitions.object.values()) |key, *definition| {
        try identifier(key);
        if (definition.* != .object) return error.InvalidSecret;
        const config = &definition.object;
        for (config.keys(), config.values()) |name, *v| {
            const field = std.meta.stringToEnum(fields.Secret, name) orelse
                return error.UnknownSecretField;
            switch (field) {
                .file => {
                    const file = try text(v.*);
                    if (std.mem.eql(u8, file, "-") or std.mem.findAny(u8, file, "\r\n") != null) {
                        return error.InvalidSecretFile;
                    }
                    v.* = .{ .string = try @import("paths.zig").resolve(arena, directory, file) };
                },
                .environment => {
                    const variable = try text(v.*);
                    if (std.ascii.isDigit(variable[0])) return error.InvalidSecretVariable;
                    for (variable) |byte| {
                        if (!std.ascii.isAlphanumeric(byte) and byte != '_') {
                            return error.InvalidSecretVariable;
                        }
                    }
                },
                .name => _ = try text(v.*),
                else => return error.UnsupportedSecretSource,
            }
        }
        if (config.contains("file") == config.contains("environment")) {
            return error.InvalidSecretSource;
        }
        if (behavior.normalize_defaults and !config.contains("name")) {
            const project_name = project.get("name").?.string;
            if (project_name.len > 256) return error.InvalidProjectName;
            const name = try std.fmt.allocPrint(arena, "{s}_{s}", .{ project_name, key });
            try config.put(arena, "name", .{ .string = name });
        }
    }
    const used = try usedSecrets(arena, project.*, definitions.object, behavior.check_consistency);
    if (used.count() != 0) {
        try project.put(arena, "secrets", .{ .object = used });
    } else {
        _ = project.orderedRemove("secrets");
    }
}

fn usedSecrets(arena: Allocator, project: Map, definitions: Map, check_consistency: bool) !Map {
    var used: Map = .empty;
    for (project.get("services").?.object.values()) |service| {
        if (check_consistency or service.object.contains("x-wick-secret-env")) {
            var inputs: [runtime.limit]sources.Source = undefined;
            const selected = try runtimeSources(service.object, definitions, &inputs);
            for (selected) |input| try input.entry.validate();
        }
        if (service.object.get("secrets")) |list| {
            for (list.array.items) |grant| {
                const key = grant.object.get("source").?.string;
                if (definitions.get(key)) |definition| try used.put(arena, key, definition);
            }
        }
        if (service.object.get("x-wick-secret-env")) |mapping| {
            for (mapping.object.values()) |key| try used.put(arena, key.string, definitions.get(key.string).?);
        }
        const build = service.object.get("build") orelse continue;
        const list = build.object.get("secrets") orelse continue;
        for (list.array.items) |grant| {
            const key = grant.object.get("source").?.string;
            const definition = definitions.get(key) orelse {
                if (check_consistency) return error.UndefinedBuildSecret;
                continue;
            };
            try used.put(arena, key, definition);
        }
    }
    return used;
}

// Buildx v0.39.1 util/buildflags/secrets.go, Secret JSON. Compose 5.8.1
// build --print maps target to the BuildKit ID. Dockerfile RUN controls
// the actual mount path, mode and ownership.
pub fn descriptors(arena: Allocator, project: Map, list: Value) !Value {
    const definitions = project.get("secrets").?.object;
    var result = std.json.Array.init(arena);
    for (list.array.items) |grant| {
        const source = grant.object.get("source").?.string;
        const definition = definitions.get(source).?.object;
        var descriptor: Map = .empty;
        try descriptor.put(arena, "id", .{ .string = secretId(grant.object) });
        if (definition.get("file")) |file| {
            try descriptor.put(arena, "src", file);
        } else {
            try descriptor.put(arena, "env", definition.get("environment").?);
        }
        try result.append(.{ .object = descriptor });
    }
    return .{ .array = result };
}

// Check every selected grant before the first batch exports anything.
// Buildx can treat an unset environment variable as an empty secret.
// Do not materialize a copy of the environment or read file contents.
pub fn preflight(project: Map, selected: []const bool, environ: std.process.Environ) !void {
    const definitions = project.get("secrets") orelse return;
    const services = project.get("services").?.object;
    const io = std.Io.Threaded.global_single_threaded.io();
    for (services.values(), 0..) |service, i| {
        if (!selected[i]) continue;
        const build = service.object.get("build").?.object;
        const list = build.get("secrets") orelse continue;
        for (list.array.items) |grant| {
            const key = grant.object.get("source").?.string;
            errdefer std.debug.print("services.{s}.build.secrets: {s}: ", .{
                services.keys()[i], key,
            });
            const definition = definitions.object.get(key).?.object;
            if (definition.get("environment")) |variable| {
                if (environ.getPosix(variable.string) == null) {
                    return error.MissingSecretEnvironment;
                }
            } else {
                const path = definition.get("file").?.string;
                const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
                if (stat.kind != .file) return error.InvalidSecretFile;
            }
        }
    }
}

test "reject ambiguous or unsupported secret grants before session creation" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const cases = [_]struct { Str, Str, anyerror }{
        .{ "[bad]", "{file: key}", error.UndefinedBuildSecret },
        .{ "[a, {source: a, target: a}]", "{file: key}", error.DuplicateSecretId },
        .{ "[{target: key}]", "{file: key}", error.MissingSecretSource },
        .{ "[{source: a, target: '../a'}]", "{file: key}", error.InvalidSecretId },
        .{ "[a]", "{external: true}", error.UnsupportedSecretSource },
        .{ "[a]", "{environment: 'KEY=value'}", error.InvalidSecretVariable },
        .{ "[a]", "{file: key, environment: KEY}", error.InvalidSecretSource },
    };
    for (cases) |case| {
        const template = "services: {{app: {{build: {{secrets: {s}}}}}}}\nsecrets: {{a: {s}}}";
        const raw = try std.fmt.allocPrint(arena, template, .{ case[0], case[1] });
        try std.testing.expectError(case[2], @import("model.zig").normalize(arena, raw, .{
            .fallback = "demo",
        }));
    }
}

test "offline Bake output only names sources granted to the selected target" {
    const t = std.testing;
    const bake = @import("bake.zig");
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = (try @import("model.zig").normalize(arena,
        \\services:
        \\  api:
        \\    build:
        \\      dockerfile_inline: |
        \\        FROM alpine
        \\        RUN --mount=type=secret,id=access,env=TOKEN test -n "$$TOKEN"
        \\      secrets: [key, {source: token, target: access}]
        \\  db: {build: {secrets: [private]}}
        \\secrets:
        \\  key: {file: ../key}
        \\  token: {environment: API_TOKEN}
        \\  private: {environment: DB_PASSWORD}
        \\  unused: {file: ../unused}
    , .{ .fallback = "trial", .directory = "/work/src" })).object;
    try t.expect(!project.get("secrets").?.object.contains("unused"));
    var opts = bake.Options{};
    try opts.parse(arena, &.{"api"});
    const selection = try bake.Selection.explicit(project.get("services").?.object, opts);
    const bytes = try bake.document(arena, project, selection, opts);
    try t.expect(std.mem.find(u8, bytes, "DB_PASSWORD") == null);
    try t.expect(std.mem.find(u8, bytes, "$$TOKEN") == null);
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, bytes, .{});
    const target = parsed.object.get("target").?.object.values()[0].object;
    const list = target.get("secret").?.array.items;
    try t.expectEqual(2, list.len);
    try t.expectEqualStrings("/work/key", list[0].object.get("src").?.string);
    try t.expectEqualStrings("access", list[1].object.get("id").?.string);
    try t.expectEqualStrings("API_TOKEN", list[1].object.get("env").?.string);
}

fn runtimeSource(definitions: Map, key: Str, entry: runtime.Entry) !sources.Source {
    const definition = definitions.get(key) orelse return error.UndefinedRuntimeSecret;
    return .{
        .entry = entry,
        .file = if (definition.object.get("file")) |v| v.string else null,
        .environment = if (definition.object.get("environment")) |v| v.string else null,
    };
}

pub fn runtimeSources(service: Map, definitions: Map, out: *[runtime.limit]sources.Source) ![]const sources.Source {
    var count: usize = 0;
    if (service.get("secrets")) |list| {
        for (list.array.items) |grant| {
            if (count == out.len) return error.TooManySecrets;
            const g = grant.object;
            out[count] = try runtimeSource(definitions, g.get("source").?.string, .{
                .target = sources.filename(secretId(g)),
                .uid = if (g.get("uid")) |v| try std.fmt.parseInt(u32, v.string, 10) else 0,
                .gid = if (g.get("gid")) |v| try std.fmt.parseInt(u32, v.string, 10) else 0,
                .mode = if (g.get("mode")) |v| try std.fmt.parseInt(u9, v.string, 8) else 0o444,
            });
            count += 1;
        }
    }
    if (service.get("x-wick-secret-env")) |env| {
        if (env != .object or env.object.count() == 0) return error.InvalidSecretEnvironment;
        for (env.object.keys(), env.object.values()) |target, key| {
            if (count == out.len) return error.TooManySecrets;
            if (service.get("environment")) |vars| {
                if (vars.object.contains(target)) return error.DuplicateSecretTarget;
            }
            out[count] = try runtimeSource(definitions, try text(key), .{ .target = target, .env = true });
            count += 1;
        }
    }
    return out[0..count];
}

test "reject invalid service grants before opening sources" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const cases = [_]struct { Str, anyerror }{
        .{ "secrets: [missing]", error.UndefinedRuntimeSecret },
        .{ "secrets: [a, {source: a, target: a}]", error.DuplicateSecretId },
        .{ "secrets: [{source: a, target: /etc/passwd}]", error.InvalidSecretId },
        .{ "secrets: [{source: a, uid: '4294967295'}]", error.InvalidSecretPermissions },
        .{ "x-wick-secret-env: {A: missing}", error.UndefinedRuntimeSecret },
        .{ "x-wick-secret-env: {bad-key: a}", error.InvalidSecretVariable },
        .{ "x-wick-secret-env: {A: a}, environment: {A: other}", error.DuplicateSecretTarget },
    };
    for (cases) |case| {
        const template = "services: {{app: {{image: alpine, {s}}}}}\nsecrets: {{a: {{file: missing}}}}";
        const raw = try std.fmt.allocPrint(arena, template, .{case[0]});
        try std.testing.expectError(case[1], @import("model.zig").normalize(arena, raw, .{ .fallback = "demo" }));
    }
}
