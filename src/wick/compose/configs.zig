// Compose spec 2109aa20, 08-configs.md and 05-services.md (configs).
// Lower file grants to read-only binds only for the launch model.
const std = @import("std");
const fields = @import("compose_fields");
const access = @import("grant.zig");
const secrets = @import("secrets.zig");
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const A = std.mem.Allocator;
const Str = []const u8;

fn text(value: Value) !Str {
    if (value != .string or value.string.len == 0 or std.mem.findAny(u8, value.string, "\r\n\x00") != null) return error.InvalidConfig;
    return value.string;
}

pub fn grants(a: A, list: Value, launch: bool) !void {
    if (list != .array or list.array.items.len > 64) return error.InvalidConfigGrants;
    for (list.array.items) |*entry| {
        if (entry.* == .string) {
            var grant: Map = .empty;
            try grant.put(a, "source", entry.*);
            entry.* = .{ .object = grant };
        }
        if (entry.* != .object or !entry.object.contains("source")) return error.MissingConfigSource;
        _ = access.prepare(&entry.object);
        for (entry.object.keys(), entry.object.values()) |key, *value| {
            const field = std.meta.stringToEnum(fields.Grant, key) orelse return error.UnknownGrantField;
            switch (field) {
                .source => try secrets.identifier(try text(value.*)),
                .target => if (!std.fs.path.isAbsolute(try text(value.*)) and launch) return error.InvalidConfigTarget,
                .uid, .gid => {
                    const raw = try text(value.*);
                    if (launch) _ = try access.owner(raw);
                },
                .mode => value.* = try access.normalized(a, try text(value.*), false, launch),
            }
        }
    }
}

fn definition(a: A, project: Str, key: Str, input: Value, base: @import("paths.zig").Base, defaults: bool) !Value {
    try secrets.identifier(key);
    if (input != .object) return error.InvalidConfig;
    var result = try input.object.clone(a);
    @import("resource_metadata.zig").removeExtensions(&result);
    for (result.keys()) |name| {
        const field = std.meta.stringToEnum(fields.Config, name) orelse return error.UnknownConfigField;
        switch (field) {
            .name, .file, .labels, .environment, .content, .external, .template_driver => {},
        }
    }
    var sources: usize = 0;
    for ([_]Str{ "file", "environment", "content" }) |field| {
        if (input.object.contains(field)) sources += 1;
    }
    const external = try @import("resource_metadata.zig").normalize(a, project, key, &result, defaults);
    if (!external and sources == 0) return error.MissingConfigFile;
    if (sources > 1) return error.InvalidConfigSource;
    try @import("labels.zig").resource(a, input.object, &result);
    if (input.object.get("file")) |file| {
        const raw = try text(file);
        if (std.mem.eql(u8, raw, "-")) return error.InvalidConfig;
        const path = try base.path(a, raw);
        if (@import("../container/mount.zig").Guest.parse(path) != null) return error.InvalidConfig;
        try result.put(a, "file", .{ .string = path });
    } else if (input.object.get("environment")) |env| {
        _ = try text(env);
        try result.put(a, "environment", env);
    } else if (input.object.get("content")) |content| {
        if (content != .string) return error.InvalidConfig;
        try result.put(a, "content", content);
    }
    return .{ .object = result };
}

fn attach(a: A, service: *Map, grant: Map, path: Str) !void {
    const target = if (grant.get("target")) |v| v.string else try std.fmt.allocPrint(a, "/{s}", .{grant.get("source").?.string});
    var bind: Map = .empty;
    try bind.put(a, "create_host_path", .{ .string = "false" });
    var mount: Map = .empty;
    try mount.put(a, "type", .{ .string = "bind" });
    try mount.put(a, "source", .{ .string = path });
    try mount.put(a, "target", .{ .string = std.mem.trimEnd(u8, target, "/") });
    try mount.put(a, "read_only", .{ .string = "true" });
    try mount.put(a, "bind", .{ .object = bind });
    const volumes = try service.getOrPut(a, "volumes");
    if (!volumes.found_existing) volumes.value_ptr.* = .{ .array = std.json.Array.init(a) };
    if (volumes.value_ptr.* != .array) return error.ExpectedMountList;
    try volumes.value_ptr.array.append(.{ .object = mount });
}

pub fn normalize(a: A, project: *Map, dir: ?Str, behavior: @import("model.zig").LoadBehavior, vars: *const @import("Variables.zig")) !void {
    const configs = project.get("configs") orelse Value{ .object = .empty };
    if (configs != .object) return error.InvalidConfigs;
    var declarations: Map = .empty;
    for (configs.object.keys(), configs.object.values()) |key, entry| {
        const value = try definition(a, project.get("name").?.string, key, entry, vars.paths(dir), behavior.normalize_defaults);
        try declarations.put(a, key, value);
    }
    var used: Map = if (behavior.all_resources) declarations else .empty;
    for (project.get("services").?.object.values()) |*service| {
        const list = service.object.get("configs") orelse continue;
        for (list.array.items) |grant| {
            const source = grant.object.get("source").?.string;
            const spec = declarations.get(source) orelse {
                if (!behavior.check_consistency) continue;
                return error.UndefinedConfig;
            };
            if (!behavior.all_resources) try used.put(a, source, spec);
            if (behavior.launch) {
                if (spec.object.contains("external")) return error.UnsupportedExternalConfig;
                if (spec.object.get("file")) |file| {
                    try attach(a, &service.object, grant.object, file.string);
                } else if (spec.object.get("environment")) |env| {
                    const value = vars.lookup(env.string) orelse return error.MissingConfigEnvironment;
                    var resolved = try spec.object.clone(a);
                    try resolved.put(a, "content", .{ .string = value });
                    try used.put(a, source, .{ .object = resolved });
                }
            }
        }
    }
    if (used.count() == 0) {
        _ = project.orderedRemove("configs");
    } else try project.put(a, "configs", .{ .object = used });
}

pub fn preflight(project: Map) !void {
    const defs = project.get("configs") orelse return;
    const io = std.Io.Threaded.global_single_threaded.io();
    for (project.get("services").?.object.values()) |service| {
        const list = service.object.get("configs") orelse continue;
        for (list.array.items) |grant| {
            const spec = defs.object.get(grant.object.get("source").?.string) orelse return error.UndefinedConfig;
            const path = (spec.object.get("file") orelse continue).string;
            const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.InvalidConfigFile;
        }
    }
}

const ConfigFile = @import("../container/ConfigFile.zig");

pub fn files(a: A, project: Map, service: Map, mounts: []const @import("../container/mount.zig").Mount, supported: bool) ![]const ConfigFile {
    const grants_list = service.get("configs") orelse return &.{};
    const defs = project.get("configs") orelse return error.UndefinedConfig;
    var result: std.ArrayList(ConfigFile) = .empty;
    for (grants_list.array.items) |grant| {
        const source = grant.object.get("source").?.string;
        const spec = defs.object.get(source) orelse return error.UndefinedConfig;
        if (spec.object.contains("file")) continue;
        if (!supported) return error.InlineConfigsUnavailable;
        const content = spec.object.get("content") orelse return error.MissingConfigEnvironment;
        const target = if (grant.object.get("target")) |v| v.string else try std.fmt.allocPrint(a, "/{s}", .{source});
        try result.append(a, .{
            .target = target,
            .content = content.string,
            .uid = if (grant.object.get("uid")) |v| try access.owner(v.string) else 0,
            .gid = if (grant.object.get("gid")) |v| try access.owner(v.string) else 0,
            .mode = if (grant.object.get("mode")) |v| try access.permissions(v.string, false) else 0o444,
        });
    }
    try ConfigFile.validate(result.items, &.{}, false);
    for (result.items) |file| if (@import("memory_mounts.zig").conflicts(service, file.target)) return error.ConflictingMounts;
    for (result.items) |file| {
        for (mounts) |mount| if (ConfigFile.overlap(file.target, mount.Target)) return error.ConflictingMounts;
    }
    return result.items;
}
