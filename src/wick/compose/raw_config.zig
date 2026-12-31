// Compose v5.8.1 config --no-interpolate uses the untyped Compose model.
// compose-go v2.17.0 loader/loader.go and transform/canonical.go perform
// canonicalization without requiring unresolved values to decode as runtime types.
const std = @import("std");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const fields = @import("compose_fields");
const Scalars = @import("parse.zig").Scalars;
const eq = std.mem.eql;

pub fn normalize(
    arena: Allocator,
    input: Map,
    name: Str,
    directory: ?Str,
    home: ?Str,
    selection: *@import("profiles.zig").Selection,
    scalars: Scalars,
    diagnostic: *@import("model.zig").Diagnostic,
) !Value {
    var project = input;
    _ = project.orderedRemove("version");
    try project.put(arena, "name", .{ .string = name });
    for (project.keys()) |key| {
        diagnostic.field = key;
        if (std.mem.startsWith(u8, key, "x-")) continue;
        _ = std.meta.stringToEnum(fields.Project, key) orelse return error.UnknownProjectField;
    }
    const services = project.get("services") orelse return error.MissingServices;
    if (services != .object) return error.ExpectedServices;
    if (services.object.count() > @import("model.zig").services_max) return error.TooManyServices;
    var default_network = false;
    for (services.object.keys(), services.object.values()) |key, *service| {
        diagnostic.* = .{ .service = key };
        if (service.* != .object) return error.ExpectedService;
        try selection.register(arena, key, &service.object);
        try canonicalService(arena, &service.object, directory, home, scalars, diagnostic);
        const memberships_value = service.object.get("networks") orelse Value.null;
        const empty_networks = memberships_value == .object and
            memberships_value.object.count() == 0;
        const needs_default = memberships_value == .null or empty_networks;
        if (needs_default and !service.object.contains("network_mode")) {
            var networks: Map = .empty;
            try networks.put(arena, "default", .null);
            try service.object.put(arena, "networks", .{ .object = networks });
        }
        if (service.object.get("networks")) |networks| {
            if (networks == .object and networks.object.contains("default")) default_network = true;
        }
    }
    diagnostic.* = .{};
    if (default_network) {
        if (!project.contains("networks"))
            try project.put(arena, "networks", .{ .object = .empty });
        const value = project.getPtr("networks").?;
        if (value.* != .object) return error.ExpectedMapping;
        const networks = &value.object;
        if (!networks.contains("default")) try networks.put(arena, "default", .null);
    }
    for ([_]Str{ "networks", "volumes", "secrets", "configs" }) |key| {
        if (project.getPtr(key)) |value| try definitions(arena, value, name, directory);
    }
    var result: Value = .{ .object = project };
    restoreScalars(&result, scalars);
    return result;
}

fn canonicalService(
    arena: Allocator,
    service: *Map,
    directory: ?Str,
    home: ?Str,
    scalars: Scalars,
    diagnostic: *@import("model.zig").Diagnostic,
) !void {
    for (service.keys(), service.values()) |key, *value| {
        diagnostic.field = key;
        if (std.mem.startsWith(u8, key, "x-")) continue;
        const field = std.meta.stringToEnum(fields.Service, key) orelse
            return error.UnknownServiceField;
        try validateShape(field, value.*, scalars);
        switch (field) {
            .networks => value.* = try memberships(arena, value.*),
            .depends_on => try dependencies(arena, value),
            .ports => try ports(arena, value),
            .volumes => try @import("resources.zig").rawMounts(arena, value.*, directory),
            .env_file => try envFiles(arena, value, directory),
            .label_file => try pathList(arena, value, directory),
            .build => {
                try build(arena, value, directory);
                if (value.object.getPtr("ssh")) |ssh| {
                    ssh.* = try @import("ssh.zig").resolvedMapping(arena, directory, ssh.*, home);
                }
            },
            .secrets => try grants(arena, value.*),
            else => {},
        }
    }
}

// Included and inherited paths are relative to their source file, even in
// the untyped model. Preserve unresolved values while rebasing those paths.
pub fn rebase(arena: Allocator, directory: ?Str, service: Map) !void {
    if (service.getPtr("build")) |value| {
        try build(arena, value, directory);
        if (value.object.getPtr("ssh")) |ssh| {
            ssh.* = try @import("ssh.zig").rebase(arena, directory, ssh.*);
        }
    }
    if (service.getPtr("env_file")) |value| try envFiles(arena, value, directory);
    if (service.getPtr("label_file")) |value| try pathList(arena, value, directory);
    if (service.get("volumes")) |value| {
        try @import("resources.zig").rawMounts(arena, value, directory);
    }
}

fn validateShape(field: fields.Service, value: Value, scalars: Scalars) !void {
    const actual = if (value == .string) scalars.get(value.string.ptr) orelse value else value;
    switch (field) {
        .image,
        .hostname,
        .container_name,
        .working_dir,
        .platform,
        .restart,
        .stop_signal,
        .pid,
        .network_mode,
        .pull_policy,
        .user,
        => if (actual != .string) return error.ExpectedString,
        .attach, .read_only, .stdin_open, .tty => if (actual != .string and actual != .bool)
            return error.ExpectedBoolean,
        .command, .entrypoint => if (actual != .string and actual != .array and actual != .null)
            return error.ExpectedCommand,
        .environment, .labels => if (actual != .object and actual != .array)
            return error.InvalidEnvironment,
        .healthcheck, .develop => if (actual != .object) return error.ExpectedMapping,
        else => {},
    }
}

fn memberships(arena: Allocator, value: Value) !Value {
    if (value == .object) return value;
    if (value != .array) return error.ExpectedNetworkMembership;
    var map: Map = .empty;
    for (value.array.items) |item| {
        if (item != .string) return error.InvalidNetworkName;
        try map.put(arena, item.string, .null);
    }
    return .{ .object = map };
}

fn dependencies(arena: Allocator, value: *Value) !void {
    value.* = try memberships(arena, value.*);
    for (value.object.values()) |*item| {
        if (item.* == .null) item.* = .{ .object = .empty };
        if (item.* != .object) return error.ExpectedDependencies;
        if (!item.object.contains("condition"))
            try item.object.put(arena, "condition", .{ .string = "service_started" });
        if (!item.object.contains("required"))
            try item.object.put(arena, "required", .{ .bool = true });
    }
}

fn ports(arena: Allocator, value: *Value) !void {
    if (value.* != .array) return error.ExpectedPortList;
    // Compose's ports transformer preserves the entire list if decoding fails.
    var copy = std.json.Array.init(arena);
    try copy.appendSlice(value.array.items);
    for (copy.items) |*item| {
        if (item.* == .object) continue;
        @import("resources.zig").rawPort(arena, item) catch |err| {
            if (err == error.OutOfMemory) return err;
            return;
        };
    }
    value.* = .{ .array = copy };
}

fn listify(arena: Allocator, value: *Value) !void {
    if (value.* == .array) return;
    if (value.* != .string) return error.ExpectedString;
    var list = std.json.Array.init(arena);
    try list.append(value.*);
    value.* = .{ .array = list };
}

fn path(arena: Allocator, value: *Value, directory: ?Str) !void {
    if (value.* != .string) return error.ExpectedString;
    value.string = try @import("paths.zig").resolve(arena, directory, value.string);
}

fn envFiles(arena: Allocator, value: *Value, directory: ?Str) !void {
    try listify(arena, value);
    for (value.array.items) |*item| {
        if (item.* == .string) {
            const source = item.*;
            item.* = .{ .object = .empty };
            try item.object.put(arena, "path", source);
        }
        if (item.* != .object) return error.InvalidEnvFile;
        for (item.object.keys()) |key| {
            _ = std.meta.stringToEnum(fields.EnvFile, key) orelse return error.UnknownEnvFileField;
        }
        try path(arena, item.object.getPtr("path") orelse return error.InvalidEnvFile, directory);
        if (!item.object.contains("required"))
            try item.object.put(arena, "required", .{ .bool = true });
    }
}

fn pathList(arena: Allocator, value: *Value, directory: ?Str) !void {
    try listify(arena, value);
    for (value.array.items) |*item| try path(arena, item, directory);
}

fn build(arena: Allocator, value: *Value, directory: ?Str) !void {
    if (value.* == .string) {
        const context = value.*;
        value.* = .{ .object = .empty };
        try value.object.put(arena, "context", context);
    }
    if (value.* != .object) return error.ExpectedBuild;
    if (!value.object.contains("context"))
        try value.object.put(arena, "context", .{ .string = "." });
    const context = value.object.getPtr("context").?;
    if (context.* != .string) return error.ExpectedBuild;
    if (std.mem.find(u8, context.string, "://") == null) try path(arena, context, directory);
    if (!value.object.contains("dockerfile") and !value.object.contains("dockerfile_inline"))
        try value.object.put(arena, "dockerfile", .{ .string = "Dockerfile" });
    if (value.object.get("secrets")) |items| try grants(arena, items);
    if (value.object.getPtr("additional_contexts")) |more| {
        more.* = try @import("model.zig").environment(arena, more.*);
        for (more.object.values()) |*entry| {
            if (std.mem.find(u8, entry.string, "://") == null and
                !std.mem.startsWith(u8, entry.string, "service:"))
            {
                try path(arena, entry, directory);
            }
        }
    }
}

fn grants(arena: Allocator, value: Value) !void {
    if (value != .array) return error.InvalidSecretGrants;
    for (value.array.items) |*item| {
        if (item.* != .string) continue;
        const source = item.*;
        item.* = .{ .object = .empty };
        try item.object.put(arena, "source", source);
    }
}

fn definitions(arena: Allocator, value: *Value, name: Str, directory: ?Str) !void {
    if (value.* != .object) return error.ExpectedMapping;
    for (value.object.keys(), value.object.values()) |key, *item| {
        if (item.* == .null) item.* = .{ .object = .empty };
        if (item.* != .object) return error.ExpectedMapping;
        if (!item.object.contains("name")) {
            const external = item.object.get("external") orelse Value.null;
            const id = if (external == .string and eq(u8, external.string, "true"))
                key
            else
                try std.fmt.allocPrint(arena, "{s}_{s}", .{ name, key });
            try item.object.put(arena, "name", .{ .string = id });
        }
        if (item.object.getPtr("file")) |file| try path(arena, file, directory);
    }
}

// The YAML budget bounds depth. Keep quoted strings distinct from YAML numbers
// and booleans, even when a runtime decoder would normally coerce them.
fn restoreScalars(value: *Value, scalars: Scalars) void {
    switch (value.*) {
        .object => |map| for (map.values()) |*item| restoreScalars(item, scalars),
        .array => |list| for (list.items) |*item| restoreScalars(item, scalars),
        .string => |text| if (scalars.get(text.ptr)) |entry| {
            value.* = entry;
        },
        else => {},
    }
}
