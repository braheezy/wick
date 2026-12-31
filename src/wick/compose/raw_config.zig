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
    defaults: bool,
    scalars: Scalars,
    diagnostic: *@import("model.zig").Diagnostic,
) !Value {
    var project = input;
    _ = project.orderedRemove("version");
    if (defaults) try project.put(arena, "name", .{ .string = name });
    for (project.keys()) |key| {
        diagnostic.field = key;
        if (std.mem.startsWith(u8, key, "x-")) continue;
        _ = std.meta.stringToEnum(fields.Project, key) orelse return error.UnknownProjectField;
    }
    if (!project.contains("services") and !project.contains("jobs")) return error.MissingServices;
    const services = project.get("services") orelse Value{ .object = .empty };
    if (services != .object) return error.ExpectedServices;
    if (services.object.count() > @import("model.zig").services_max) return error.TooManyServices;
    var default_network = false;
    if (project.get("jobs")) |jobs| {
        for (jobs.object.values()) |job| {
            const networks = job.object.get("networks") orelse continue;
            if (networks.object.contains("default")) default_network = true;
        }
    }
    var budget = @import("parse.zig").Budget{};
    for (services.object.keys(), services.object.values()) |key, *service| {
        diagnostic.* = .{ .service = key };
        if (service.* != .object) return error.ExpectedService;
        try selection.register(arena, &service.object);
        try canonicalService(arena, &service.object, directory, home, scalars, diagnostic);
        try normalizeContainer(arena, &service.object, name, defaults);
        const memberships_value = service.object.get("networks") orelse Value.null;
        const empty_networks = memberships_value == .object and
            memberships_value.object.count() == 0;
        const needs_default = memberships_value == .null or empty_networks;
        if (defaults and needs_default and !service.object.contains("provider") and !service.object.contains("network_mode")) {
            var networks: Map = .empty;
            try networks.put(arena, "default", .null);
            try service.object.put(arena, "networks", .{ .object = networks });
        }
        if (service.object.contains("pre_start")) try initHooks(arena, service.object, directory, home, scalars, diagnostic, defaults, &budget);
        if (service.object.get("networks")) |networks| {
            if (networks == .object and networks.object.contains("default")) default_network = true;
        }
    }
    diagnostic.* = .{};
    if (defaults and default_network) {
        if (!project.contains("networks"))
            try project.put(arena, "networks", .{ .object = .empty });
        const value = project.getPtr("networks").?;
        if (value.* != .object) return error.ExpectedMapping;
        const networks = &value.object;
        if (!networks.contains("default")) try networks.put(arena, "default", .null);
    }
    inline for (.{ "networks", "volumes", "secrets", "configs" }, .{ fields.Network, fields.Volume, fields.Secret, fields.Config }) |key, Field| {
        if (project.getPtr(key)) |value| {
            try validateResources(arena, Field, value.*, scalars);
            try definitions(arena, value, name, .{ .directory = directory, .home = home }, defaults);
        }
    }
    var result: Value = .{ .object = project };
    restoreScalars(&result, scalars);
    try @import("local_volume.zig").rebase(arena, result.object, .{ .directory = directory, .home = home });
    return result;
}

// compose-go v2.17.0 loader/normalize.go resolvePreStartHooks operates
// on canonical mappings. Keep scalar identities until restoreScalars.
fn initHooks(a: Allocator, service: Map, directory: ?Str, home: ?Str, scalars: Scalars, diagnostic: *@import("model.zig").Diagnostic, defaults: bool, budget: *@import("parse.zig").Budget) !void {
    const hooks = service.get("pre_start").?;
    diagnostic.field = "pre_start";
    if (hooks != .array or hooks.array.items.len > 16) return error.InvalidPreStart;
    const base = try @import("model.zig").initBase(a, service, defaults);
    for (hooks.array.items) |*hook| {
        if (hook.* != .object) return error.InvalidPreStart;
        const per_replica = hook.object.get("per_replica");
        _ = hook.object.orderedRemove("per_replica");
        for (hook.object.keys()) |key| {
            if (!std.mem.startsWith(u8, key, "x-") and std.meta.stringToEnum(fields.ContainerSpec, key) == null) return error.InvalidPreStart;
        }
        try canonicalService(a, &hook.object, directory, home, scalars, diagnostic);
        if (defaults) {
            var merged = try @import("parse.zig").duplicate(a, budget, .{ .object = base });
            var tags: @import("parse.zig").Tags = .empty;
            try @import("merge.zig").inherit(a, &merged.object, hook.object, &tags, diagnostic, .raw_config);
            hook.* = merged;
        }
        if (per_replica) |value| try hook.object.put(a, "per_replica", value);
    }
}

// compose-go v2.17.0 loader/normalize.go resolve and normalizeBuild.
// The raw project has COMPOSE_PROJECT_NAME but no shell or dotenv
// values. Keep unresolved service keys and omit unresolved build args.
fn resolvePairs(a: Allocator, value: *Value, name: Str, keep_empty: bool) !void {
    const vars = @import("Variables.zig"){ .arena = a, .project_name = name };
    switch (value.*) {
        .array => |*list| {
            var count: usize = 0;
            for (list.items) |item| {
                if (item != .string) return error.InvalidEnvironment;
                var entry = item;
                if (std.mem.findScalar(u8, item.string, '=') == null) {
                    if (vars.lookup(item.string)) |text| {
                        entry.string = try std.fmt.allocPrint(a, "{s}={s}", .{ item.string, text });
                    } else if (!keep_empty) continue;
                }
                list.items[count] = entry;
                count += 1;
            }
            if (count == 0) {
                value.* = .null;
            } else list.shrinkRetainingCapacity(count);
        },
        .object => |map| {
            var explicit: Map = .empty;
            for (map.keys(), map.values()) |key, item| {
                var entry = item;
                if (entry == .null) {
                    if (vars.lookup(key)) |text| {
                        entry = .{ .string = text };
                    } else if (!keep_empty) continue;
                }
                try explicit.put(a, key, entry);
            }
            value.* = .{ .object = explicit };
        },
        else => return error.InvalidEnvironment,
    }
}

// compose-go v2.17.0 override/uncity.go keyValueIndexer applies even
// when --no-normalize suppresses the defaults and resolution pass.
fn uniqueFields(a: Allocator, object: Map, keys: []const Str) !void {
    for (keys) |key| {
        const field = object.getPtr(key) orelse continue;
        if (field.* == .array) try @import("merge.zig").uniqueList(a, &field.array, key);
    }
}

// compose-go v2.17.0 loader/normalize.go normalizeContainer. Explicit
// dependency edges win. Namespace and link edges precede volumes_from.
pub fn normalizeContainer(a: Allocator, container: *Map, name: Str, defaults: bool) !void {
    // loader/environment.go ResolveEnvironment also runs when normalization
    // is disabled, but resolves list-form environment names only.
    if (container.getPtr("environment")) |env| {
        if (defaults or (env.* == .array and env.array.items.len != 0)) try resolvePairs(a, env, name, true);
    }
    if (!defaults) return;
    if (container.getPtr("pull_policy")) |policy| {
        if (eq(u8, policy.string, "if_not_present")) policy.string = "missing";
    }
    if (container.getPtr("build")) |spec| {
        if (spec.object.getPtr("args")) |args| try resolvePairs(a, args, name, false);
        if (!spec.object.contains("dockerfile") and !spec.object.contains("dockerfile_inline"))
            try spec.object.put(a, "dockerfile", .{ .string = "Dockerfile" });
    }
    if (container.get("links")) |links| try listEdges(a, container, links, true);
    for ([_]Str{ "network_mode", "ipc", "pid", "uts", "cgroup" }) |field| {
        const value = container.get(field) orelse continue;
        const peer = std.mem.cutPrefix(u8, value.string, "service:") orelse continue;
        try @import("model.zig").implicitDependency(a, container, peer, true);
    }
    if (container.get("volumes_from")) |list| try listEdges(a, container, list, false);
    const volumes = container.get("volumes") orelse return;
    for (volumes.array.items) |volume| {
        if (volume != .object) continue;
        const target = volume.object.getPtr("target") orelse return error.InvalidMountTarget;
        if (target.* != .string) return error.InvalidMountTarget;
        target.string = try std.fs.path.resolveAllocPosix(a, &.{target.string});
    }
}

fn listEdges(a: Allocator, container: *Map, list: Value, restart: bool) !void {
    if (list != .array) return error.ExpectedDependencies;
    for (list.array.items) |item| {
        if (item != .string) return error.ExpectedString;
        const peer = if (restart)
            @import("links.zig").dependency(item.string)
        else
            @import("volumes_from.zig").dependency(item.string) orelse continue;
        if (container.get("depends_on")) |edges| if (edges.object.contains(peer)) continue;
        try @import("model.zig").implicitDependency(a, container, peer, restart);
        // Raw output retains the false value omitted by the typed encoder.
        if (!restart) {
            const edge = container.get("depends_on").?.object.getPtr(peer).?;
            try edge.object.put(a, "restart", .{ .bool = false });
        }
    }
}

pub fn canonicalService(
    arena: Allocator,
    service: *Map,
    directory: ?Str,
    home: ?Str,
    scalars: Scalars,
    diagnostic: *@import("model.zig").Diagnostic,
) !void {
    const base = @import("paths.zig").Base{ .directory = directory, .home = home };
    for (service.keys(), service.values()) |key, *value| {
        diagnostic.field = key;
        if (std.mem.startsWith(u8, key, "x-")) continue;
        const field = std.meta.stringToEnum(fields.Service, key) orelse
            return error.UnknownServiceField;
        try validateShape(field, value.*, scalars);
        switch (field) {
            .develop => try @import("develop.zig").rebase(arena, base, value.*, true),
            .networks => {
                value.* = try memberships(arena, value.*);
                for (value.object.values()) |attachment| {
                    if (attachment == .object) try uniqueFields(arena, attachment.object, &.{ "aliases", "link_local_ips" });
                }
            },
            .depends_on => try dependencies(arena, value),
            .cap_add, .cap_drop, .dns, .dns_search, .dns_opt, .links, .tmpfs, .environment, .labels, .sysctls, .annotations, .expose => {
                if (field == .dns) try listify(arena, value);
                if (value.* == .array) try @import("merge.zig").uniqueList(arena, &value.array, key);
            },
            .ports => try ports(arena, value),
            .volumes => try @import("resources.zig").rawMounts(arena, value, base),
            .env_file => try envFiles(arena, value, base),
            .label_file => try pathList(arena, value, base),
            .build => {
                try build(arena, value, base);
                try uniqueFields(arena, value.object, &.{ "args", "labels", "tags" });
                if (value.object.getPtr("ssh")) |ssh| {
                    ssh.* = try @import("ssh.zig").resolvedMapping(arena, directory, ssh.*, home);
                }
            },
            .configs, .secrets => {
                try @import("merge.zig").uniqueGrants(arena, value, key);
                try grants(arena, value.*, field == .secrets);
            },
            else => {},
        }
    }
}

// Included and inherited paths are relative to their source file, even in
// the untyped model. Preserve unresolved values while rebasing those paths.
pub fn rebase(arena: Allocator, directory: Str, service: Map) !void {
    const base = @import("paths.zig").Base{ .directory = directory };
    if (service.getPtr("build")) |value| {
        // Includes already supply a context. An extends template with no
        // context takes its default from the consuming project.
        const implicit = value.* == .object and !value.object.contains("context");
        try build(arena, value, base);
        if (implicit) _ = value.object.orderedRemove("context");
        if (value.object.getPtr("ssh")) |ssh| {
            ssh.* = try @import("ssh.zig").rebase(arena, directory, ssh.*);
        }
    }
    try @import("extends.zig").rebaseHooks(arena, directory, service, true);
    try containerPaths(arena, directory, service);
}

pub fn containerPaths(arena: Allocator, directory: Str, service: Map) !void {
    const base = @import("paths.zig").Base{ .directory = directory };
    if (service.getPtr("env_file")) |value| try envFiles(arena, value, base);
    if (service.getPtr("label_file")) |value| try pathList(arena, value, base);
    if (service.getPtr("volumes")) |value| {
        try @import("resources.zig").rawMounts(arena, value, base);
    }
}

fn accepts(kinds: []const fields.Kind, value: Value, scalars: Scalars) bool {
    if (kinds.len == 0) return true;
    const actual = switch (value) {
        .string, .number_string => |text| scalars.get(text.ptr) orelse value,
        else => value,
    };
    for (kinds) |kind| {
        const matches = switch (kind) {
            .string => actual == .string,
            .boolean => actual == .bool,
            .object => actual == .object,
            .array => actual == .array,
            .null => actual == .null,
            .number => actual == .integer or actual == .float or actual == .number_string,
            .integer => actual == .integer or (actual == .float and @trunc(actual.float) == actual.float),
        };
        if (matches) return true;
    }
    return false;
}

fn checkTypes(shape: fields.Shape, value: Value, scalars: Scalars) !void {
    if (!accepts(shape.allowed, value, scalars)) return error.InvalidServiceFieldType;
    if (value == .array) for (value.array.items) |item| {
        if (!accepts(shape.items, item, scalars)) return error.InvalidServiceItemType;
    };
}

fn checkNested(comptime Field: type, comptime shape: fn (Field) fields.Shape, value: Value, scalars: Scalars) !void {
    if (value != .object) return error.ExpectedMapping;
    for (value.object.keys(), value.object.values()) |key, item| {
        if (std.mem.startsWith(u8, key, "x-")) continue;
        const option = std.meta.stringToEnum(Field, key) orelse return error.UnknownServiceOption;
        try checkTypes(shape(option), item, scalars);
    }
}

fn validateMount(entry: Value, scalars: Scalars) !void {
    if (entry == .string) return;
    try checkNested(fields.ServiceMount, fields.shapeServiceMount, entry, scalars);
    const kind = entry.object.get("type") orelse return error.MissingMountField;
    if (std.meta.stringToEnum(enum { bind, volume, tmpfs, cluster, npipe, image }, kind.string) == null) return error.UnsupportedMount;
    inline for (.{ "bind", "volume", "tmpfs", "image" }, .{ "MountBind", "MountVolume", "MountTmpfs", "MountImage" }) |key, name| {
        if (entry.object.get(key)) |options| try checkNested(@field(fields, name), @field(fields, "shape" ++ name), options, scalars);
    }
    try @import("resources.zig").validateBindModes(entry.object);
}

fn validateGrants(list: Value, scalars: Scalars) !void {
    if (list != .array) return error.InvalidSecretGrants;
    for (list.array.items) |entry| {
        if (entry == .string) continue;
        try checkNested(fields.Grant, fields.shapeGrant, entry, scalars);
    }
}

fn validateShape(field: fields.Service, value: Value, scalars: Scalars) !void {
    try checkTypes(fields.serviceShape(field), value, scalars);
    switch (field) {
        .configs, .secrets => try validateGrants(value, scalars),
        .build => if (value == .object) {
            try checkNested(fields.Build, fields.shapeBuild, value, scalars);
            if (value.object.get("secrets")) |list| try validateGrants(list, scalars);
        },
        .volumes => for (value.array.items) |entry| try validateMount(entry, scalars),
        .ports => for (value.array.items) |entry| {
            if (entry != .object) continue;
            try checkNested(fields.ServicePort, fields.shapeServicePort, entry, scalars);
            if (!entry.object.contains("target")) return error.InvalidPort;
            if (entry.object.get("host_ip")) |ip| try @import("resources.zig").validateBindIp(ip.string, false);
        },
        .healthcheck => try checkNested(fields.Healthcheck, fields.shapeHealthcheck, value, scalars),
        .post_start, .pre_stop => for (value.array.items) |hook| {
            try checkNested(fields.Hook, fields.shapeHook, hook, scalars);
            if (!hook.object.contains("command")) return error.InvalidServiceHooks;
        },
        .depends_on => if (value == .object) {
            for (value.object.values()) |edge| {
                try checkNested(fields.Dependency, fields.shapeDependency, edge, scalars);
                _ = try @import("model.zig").validateDependency(edge);
            }
        },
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
    // Only list shorthand supplies a default condition. The long form
    // requires an explicit condition even when interpolation is skipped.
    value.* = try @import("merge.zig").canonical(arena, .service, "depends_on", value.*);
    for (value.object.values()) |*item| {
        if (!item.object.contains("required"))
            try item.object.put(arena, "required", .{ .bool = true });
    }
}

fn ports(arena: Allocator, value: *Value) !void {
    if (value.* != .array) return error.ExpectedPortList;
    // Compose-go v2.17.0 applies schema defaults to long entries even
    // when an unresolved short entry prevents transforming the list.
    for (value.array.items) |*entry| {
        if (entry.* != .object) continue;
        if (!entry.object.contains("mode")) try entry.object.put(arena, "mode", .{ .string = "ingress" });
        if (!entry.object.contains("protocol")) try entry.object.put(arena, "protocol", .{ .string = "tcp" });
    }
    // Compose's ports transformer preserves the entire list if decoding fails.
    const copy = @import("resources.zig").ports(arena, value.*, .raw) catch |err| {
        if (err == error.OutOfMemory or err == error.ZeroTargetPort) return err;
        return;
    };
    value.* = .{ .array = copy };
}

fn listify(arena: Allocator, value: *Value) !void {
    if (value.* == .array) return;
    if (value.* != .string) return error.ExpectedString;
    var list = std.json.Array.init(arena);
    try list.append(value.*);
    value.* = .{ .array = list };
}

fn path(arena: Allocator, value: *Value, base: @import("paths.zig").Base) !void {
    if (value.* != .string) return error.ExpectedString;
    value.string = try base.path(arena, value.string);
}

fn envFiles(arena: Allocator, value: *Value, base: @import("paths.zig").Base) !void {
    try listify(arena, value);
    try @import("merge.zig").uniqueList(arena, &value.array, "env_file");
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
        const source = item.object.getPtr("path") orelse return error.InvalidEnvFile;
        if (source.* != .string) return error.InvalidEnvFile;
        if (source.string.len != 0) try path(arena, source, base);
        if (!item.object.contains("required"))
            try item.object.put(arena, "required", .{ .bool = true });
    }
}

fn pathList(arena: Allocator, value: *Value, base: @import("paths.zig").Base) !void {
    try listify(arena, value);
    for (value.array.items) |*item| try path(arena, item, base);
}

fn build(arena: Allocator, value: *Value, base: @import("paths.zig").Base) !void {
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
    if (!@import("build_config.zig").remote(context.string) and std.mem.find(u8, context.string, "://") == null) try path(arena, context, base);
    if (value.object.get("secrets")) |items| try grants(arena, items, false);
    if (value.object.getPtr("additional_contexts")) |more| {
        more.* = try @import("build_config.zig").contextMap(arena, more.*, true);
        const entries = if (more.* == .array) more.array.items else more.object.values();
        for (entries) |*entry| {
            if (entry.* == .null) continue;
            if (entry.* != .string) return error.InvalidEnvironment;
            if (entry.string.len == 0) continue;
            if (!@import("build_config.zig").remote(entry.string) and std.mem.find(u8, entry.string, "://") == null and
                !std.mem.startsWith(u8, entry.string, "service:"))
            {
                try path(arena, entry, base);
            }
        }
    }
}

fn grants(arena: Allocator, value: Value, service_secret: bool) !void {
    if (value != .array) return error.InvalidSecretGrants;
    for (value.array.items) |*item| {
        if (item.* == .string) {
            const source = item.*;
            item.* = .{ .object = .empty };
            try item.object.put(arena, "source", source);
        }
        if (!service_secret or item.* != .object or item.object.contains("target")) continue;
        const source = item.object.get("source") orelse return error.MissingSecretSource;
        if (source != .string) return error.InvalidSecretId;
        const target = try std.mem.concat(arena, u8, &.{ "/run/secrets/", source.string });
        try item.object.put(arena, "target", .{ .string = target });
    }
}

// compose-spec 2109aa20 $defs/network, volume, secret and config.
// Validate the merged raw model without decoding unresolved templates.
fn validateResources(arena: Allocator, comptime Field: type, resources: Value, scalars: Scalars) !void {
    if (resources != .object) return error.ExpectedMapping;
    for (resources.object.values()) |resource| {
        if (resource == .null and (Field == fields.Network or Field == fields.Volume)) continue;
        if (resource != .object) return error.ExpectedMapping;
        for (resource.object.keys(), resource.object.values()) |key, *v| {
            if (std.mem.startsWith(u8, key, "x-")) continue;
            if (std.meta.stringToEnum(Field, key) == null) return error.UnknownResourceField;
            if (eq(u8, key, "external") or eq(u8, key, "ipam")) continue;
            if (eq(u8, key, "labels")) {
                try resourceLabels(arena, v, scalars, Field == fields.Network);
            } else if (eq(u8, key, "driver_opts")) {
                if (v.* != .object) return error.ExpectedMapping;
                for (v.object.values()) |opt| {
                    if (opt != .string and opt != .number_string) return error.InvalidResourceMetadata;
                }
            } else {
                if (v.* != .string) return error.ExpectedString;
                if (scalars.get(v.string.ptr)) |scalar| {
                    if (scalar != .bool) return error.InvalidResourceMetadata;
                }
            }
        }
    }
}

// compose-go v2.17.0 override/uncity.go indexes only network labels
// by key. Other resource lists retain duplicate entries in raw config.
fn resourceLabels(arena: Allocator, labels: *Value, scalars: Scalars, network: bool) !void {
    switch (labels.*) {
        .array => |*list| {
            for (list.items) |item| {
                if (item != .string or scalars.contains(item.string.ptr)) return error.InvalidLabel;
            }
            if (network) try @import("merge.zig").uniqueList(arena, list, "labels");
        },
        .object => |map| {
            for (map.keys(), map.values()) |key, item| {
                if (key.len == 0 or item == .array or item == .object) return error.InvalidLabel;
            }
        },
        else => return error.InvalidLabels,
    }
}

fn definitions(arena: Allocator, value: *Value, name: Str, base: @import("paths.zig").Base, defaults: bool) !void {
    if (value.* != .object) return error.ExpectedMapping;
    for (value.object.keys(), value.object.values()) |key, *item| {
        if (!defaults and item.* == .null) continue;
        if (item.* == .null) item.* = .{ .object = .empty };
        if (item.* != .object) return error.ExpectedMapping;
        if (item.object.getPtr("file")) |file| try path(arena, file, base);
        if (item.object.get("external")) |external| {
            if (external == .object) {
                if (try @import("resource_metadata.zig").legacyName(item.object, external.object)) |legacy|
                    try item.object.put(arena, "name", .{ .string = legacy });
                try item.object.put(arena, "external", .{ .bool = true });
            }
        }
        if (defaults and !item.object.contains("name")) {
            const external = item.object.get("external") orelse Value.null;
            // compose-go loader/normalize.go isTrue also accepts strconv.ParseBool.
            const enabled = @import("yaml_scalar.zig").boolean(external) orelse
                (external == .string and (@import("../compat/parser.zig").parseComposeBool(external.string) orelse false));
            const id = if (enabled)
                key
            else
                try std.fmt.allocPrint(arena, "{s}_{s}", .{ name, key });
            try item.object.put(arena, "name", .{ .string = id });
        }
    }
}

// The YAML budget bounds depth. Keep quoted strings distinct from YAML numbers
// and booleans, even when a runtime decoder would normally coerce them.
fn restoreScalars(value: *Value, scalars: Scalars) void {
    switch (value.*) {
        .object => |map| for (map.values()) |*item| restoreScalars(item, scalars),
        .array => |list| for (list.items) |*item| restoreScalars(item, scalars),
        .string, .number_string => |text| if (scalars.get(text.ptr)) |entry| {
            value.* = entry;
        },
        else => {},
    }
}
