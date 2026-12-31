// compose-spec/compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 04-version-and-name.md, 05-services.md and 06-networks.md (default network).
const std = @import("std");
const fields = @import("compose_fields");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const services_max = 128;
const Variables = @import("Variables.zig");
const Selection = @import("profiles.zig").Selection;
const Scope = @import("scope.zig").Scope;
pub const LoadBehavior = struct {
    check_consistency: bool,
    normalize_defaults: bool,
};

const Options = struct {
    scope: Scope = .launch,
    selection: ?*Selection = null,
    variables: ?*Variables = null,
    resolve_files: bool = true,
    resolve_paths: bool = true,
    list_variables: bool = false,
    variable_names: bool = false,
    // Compose v5.8.1 config --no-consistency; compose-go v2.17.0 loader/validate.go.
    check_consistency: bool = true,
    raw_config: bool = false,
    // Compose 5.8.1: loader.Normalize injects defaults after canonical transforms.
    normalize_defaults: bool = true,
    resolve_labels: bool = true,
    fallback: Str,
    directory: Str = "/",
    override: ?Str = null,
    diagnostic: ?*Diagnostic = null,
    run_volumes: ?@import("resources.zig").RunVolumes = null,

    fn pathDirectory(self: Options) ?Str {
        return if (self.resolve_paths) self.directory else null;
    }

    fn behavior(self: Options) LoadBehavior {
        return .{
            .check_consistency = self.check_consistency,
            .normalize_defaults = self.normalize_defaults,
        };
    }
};

pub const Diagnostic = @import("../compat/Diagnostic.zig").Location;

pub fn normalize(arena: Allocator, input: Str, options: Options) !Value {
    return normalizeFiles(arena, &.{input}, options);
}

pub fn normalizeFiles(arena: Allocator, inputs: []const Str, options: Options) !Value {
    assertConsistencyScope(options);
    var scratch: Diagnostic = .{};
    const diagnostic = options.diagnostic orelse &scratch;
    diagnostic.* = .{};
    var empty = Variables{ .arena = arena };
    const vars = options.variables orelse &empty;
    var scalars: @import("parse.zig").Scalars = .empty;
    var project = try loadProject(arena, inputs, options, vars, &scalars, diagnostic);
    if (options.list_variables) {
        if (!options.variable_names) _ = project.orderedRemove("name");
        return .{ .object = project };
    }
    const name = vars.project_name.?;
    var defaults: Selection = .{};
    const selection = options.selection orelse &defaults;
    if (options.raw_config) return @import("raw_config.zig").normalize(
        arena,
        project,
        name,
        options.pathDirectory(),
        vars.lookup("HOME"),
        selection,
        scalars,
        diagnostic,
    );
    try options.scope.project(&project, if (options.selection) |sel| sel.dependencies else false, diagnostic);
    const declarations = try projectFields(arena, project, diagnostic);
    _ = project.orderedRemove("version");
    _ = project.orderedRemove("networks");
    try project.put(arena, "name", .{ .string = name });
    const services = project.get("services") orelse return error.MissingServices;
    if (services != .object or services.object.count() == 0) return error.ExpectedServices;
    if (services.object.count() > services_max) return error.TooManyServices;
    const path_directory = options.pathDirectory();
    for (services.object.keys(), services.object.values()) |key, *service| {
        if (key.len == 0) return error.InvalidServiceName;
        for (key) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') {
                return error.InvalidServiceName;
            }
        }
        diagnostic.service = key;
        if (service.* != .object) return error.ExpectedService;
        diagnostic.field = "profiles";
        try selection.register(arena, key, &service.object);
        if (options.scope != .inspect) try normalizeService(arena, &service.object, diagnostic, path_directory, vars, options);
        diagnostic.* = .{};
    }
    const selected = try selection.select(arena, services.object);
    project.getPtr("services").?.* = .{ .object = selected };
    switch (options.scope) {
        .service_names => {
            try validateServiceNames(selected);
            return .{ .object = project };
        },
        .inspect, .images, .pull => return .{ .object = project },
        else => {},
    }
    var networks: Map = .empty;
    for (selected.keys(), selected.values()) |key, *service| {
        if (!selection.runtime.contains(key)) continue;
        diagnostic.service = key;
        if (service.object.contains("labels") or service.object.contains("label_file")) {
            diagnostic.field = "labels";
            try @import("labels.zig").normalize(
                vars,
                &service.object,
                path_directory,
                options.resolve_labels,
            );
        }
        if (service.object.contains("environment") or service.object.contains("env_file")) {
            diagnostic.field = if (service.object.contains("env_file")) "env_file" else "environment";
            try @import("dotenv.zig").service(vars, &service.object, path_directory, options.resolve_files);
        }
        diagnostic.field = "networks";
        try @import("network.zig").collect(arena, &networks, declarations, name, service.object, options.behavior());
        diagnostic.* = .{};
    }
    try validateGraphs(selected, selection, options.check_consistency);
    try @import("secrets.zig").normalize(arena, &project, path_directory, options.behavior());
    try @import("resources.zig").normalize(
        arena,
        &project,
        path_directory,
        vars.host,
        diagnostic,
        options.run_volumes,
        options.behavior(),
    );
    if (networks.count() != 0) try project.put(arena, "networks", .{ .object = networks });
    return .{ .object = project };
}

fn assertConsistencyScope(options: Options) void {
    if (options.check_consistency) return;
    std.debug.assert(switch (options.scope) {
        .config, .inspect, .service_names, .images, .volumes, .networks => true,
        else => false,
    });
}

fn validateServiceNames(services: Map) !void {
    for (services.values()) |service| {
        const deps = service.object.get("depends_on") orelse continue;
        for (deps.object.keys()) |key| {
            if (!services.contains(key)) return error.UndefinedDependency;
        }
    }
}

fn validateGraphs(selected: Map, selection: *const Selection, check_consistency: bool) !void {
    if (!check_consistency) return;
    _ = try order(selected);
    if (selection.needsBuildGraph()) try @import("build_config.zig").validateGraph(selected);
}

fn loadProject(
    arena: Allocator,
    inputs: []const Str,
    options: Options,
    vars: *Variables,
    scalars: *@import("parse.zig").Scalars,
    diagnostic: *Diagnostic,
) !Map {
    const parser = @import("parse.zig");
    const merge = @import("merge.zig");
    if (inputs.len == 0 or inputs.len > merge.files_max) return error.InvalidFileCount;
    var documents: [merge.files_max]Map = undefined;
    var directives: [merge.files_max]parser.Tags = @splat(.empty);
    var budget: parser.Budget = .{
        .scalars = if (options.raw_config) scalars else null,
        .list_variables = options.list_variables,
    };
    var bytes_left: usize = parser.bytes_max;
    var declared = options.fallback;
    for (inputs, 0..) |input, i| {
        if (input.len > bytes_left) return error.ProjectTooLarge;
        bytes_left -= input.len;
        const tags = &directives[i];
        const raw = try parser.parse(arena, input, &budget, tags);
        if (raw != .object) return error.ExpectedProject;
        documents[i] = raw.object;
        if (!options.list_variables) {
            if (raw.object.get("name")) |v| {
                declared = try string(v);
                if (vars.interpolate) declared = try vars.expand(declared, .{});
            }
        }
    }
    if (!options.list_variables) try resolveName(arena, vars, declared, options);
    var resolver = @import("extends.zig"){
        .vars = vars,
        .budget = &budget,
        .remaining = bytes_left,
        .resolve_paths = options.resolve_paths,
        .raw_config = options.raw_config,
        .list_variables = options.list_variables,
    };
    var loader = @import("include.zig"){ .diagnostic = diagnostic };
    var project: Map = .empty;
    for (documents[0..inputs.len], 0..) |doc, i| {
        const layer = try loader.expand(&resolver, doc, options.directory, &directives[i]);
        if (i == 0) {
            if (directives[i].count() != 0) return error.UnsupportedTag;
            project = layer;
        } else try merge.apply(arena, &project, layer, &directives[i], diagnostic, resolver.mergeMode());
    }
    if (resolver.external_tags.count() != 0) return error.UnsupportedTag;
    return project;
}

fn resolveName(arena: Allocator, vars: *Variables, declared: Str, options: Options) !void {
    const override = options.override orelse vars.lookup("COMPOSE_PROJECT_NAME");
    const normalized = try projectName(arena, declared);
    const name = override orelse if (normalized.len == 0 and !vars.interpolate)
        try projectName(arena, options.fallback)
    else
        normalized;
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return error.InvalidProjectName;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and
            byte != '-' and byte != '_') return error.InvalidProjectName;
    }
    vars.project_name = name;
}

fn projectFields(arena: Allocator, project: Map, diagnostic: *Diagnostic) !@import("network.zig").Definitions {
    var declarations: @import("network.zig").Definitions = .empty;
    for (project.keys()) |key| {
        if (std.mem.startsWith(u8, key, "x-")) continue;
        diagnostic.field = key;
        const field = std.meta.stringToEnum(fields.Project, key) orelse
            return error.UnknownProjectField;
        switch (field) {
            .services, .name, .volumes, .secrets => {},
            .networks => declarations = try @import("network.zig").declared(arena, project.get(key).?, diagnostic),
            .version => if (project.get(key).? != .string) return error.InvalidVersion,
            else => return error.UnsupportedProjectField,
        }
    }
    diagnostic.field = null;
    return declarations;
}

fn defaultNetwork(arena: Allocator, value: Value) !Value {
    var map: Map = .empty;
    try map.put(arena, "default", value);
    return .{ .object = map };
}

fn string(v: Value) !Str {
    if (v != .string) return error.ExpectedString;
    return v.string;
}

fn pullPolicy(service: *const Map, value: *Value, normalize_defaults: bool) !void {
    const raw = try string(value.*);
    const policy = @import("startup_pull.zig").Policy.parse(raw) catch return error.UnsupportedPullPolicy;
    if (policy == .build and !service.contains("build")) {
        return error.MissingBuild;
    }
    if (normalize_defaults) value.* = .{ .string = @tagName(policy) };
}

fn validateProcessField(field: fields.Service, value: Value) !void {
    const raw = try string(value);
    switch (field) {
        .user => if (raw.len != 0) {
            _ = try @import("../container/identity.zig").Spec.parse(raw);
        },
        .hostname => try @import("../network/extra_hosts.zig").validateHostname(raw),
        .working_dir => if (!std.fs.path.isAbsolute(raw)) return error.InvalidWorkingDirectory,
        .stop_signal => _ = try @import("../transport/protocol.zig").Lifecycle.parseSignal(raw),
        else => unreachable,
    }
}

fn normalizeService(
    arena: Allocator,
    service: *Map,
    diagnostic: *Diagnostic,
    directory: ?Str,
    vars: *Variables,
    options: Options,
) !void {
    const scope = options.scope;
    removeServiceExtensions(service);
    for (service.keys(), service.values()) |key, *v| {
        diagnostic.field = key;
        if (std.mem.eql(u8, key, "x-wick-secret-env")) continue;
        const field = std.meta.stringToEnum(fields.Service, key) orelse
            return error.UnknownServiceField;
        switch (field) {
            .secrets => try @import("secrets.zig").serviceGrants(arena, v.*),
            .build => {
                if (scope != .pull and scope != .images)
                    v.* = try @import("build_config.zig").normalize(arena, directory, v.*, vars, options.behavior());
            },
            .container_name => try @import("wire.zig").validateContainerName(try string(v.*)),
            .platform => try @import("build_config.zig").platform(v.*),
            .pull_policy => try pullPolicy(service, v, options.normalize_defaults),
            .image => try validateImage(v.*, options.check_consistency),
            .command, .entrypoint => v.* = try @import("command.zig").normalize(arena, v.*),
            .extra_hosts => v.* = try @import("network.zig").normalize(arena, v.*),
            .networks => {
                v.* = try normalizeMembership(arena, service.*, v.*, options.check_consistency);
            },
            .network_mode, .cap_add, .cap_drop => try securityOption(field, v.*),
            .attach, .stdin_open, .read_only, .tty => {
                const enabled = try serviceBool(field, v.*);
                v.* = .{ .bool = enabled };
            },
            .pid => _ = try string(v.*),
            .restart => _ = try @import("../container/restart.zig").parse(try string(v.*)),
            .hostname, .user, .working_dir, .stop_signal => try validateProcessField(field, v.*),
            .expose => try @import("resources.zig").expose(arena, v),
            .ports => try @import("resources.zig").ports(arena, v.*),
            .develop => try @import("develop.zig").normalize(arena, directory, v, vars, options.check_consistency),
            .healthcheck => try @import("healthcheck.zig").normalize(arena, v.*, options.check_consistency),
            .stop_grace_period => v.* = .{ .string = try @import("lifecycle.zig").normalize(arena, try string(v.*)) },
            .depends_on => v.* = try dependencies(arena, v.*),
            .volumes, .tmpfs, .labels, .label_file, .profiles, .environment, .env_file => {},
            .scale, .mem_limit, .cpus, .pids_limit, .cgroup_parent => {},
            else => return error.UnsupportedServiceField,
        }
    }
    try finishService(arena, service, diagnostic, options);
}

fn removeServiceExtensions(service: *Map) void {
    // Compose spec 2109aa20513b6aa60c40c994b7b1496911734187, 11-extension.md.
    // Keep Wick's explicit secret grant extension for runtime validation.
    var index = service.count();
    while (index != 0) {
        index -= 1;
        const key = service.keys()[index];
        if (std.mem.startsWith(u8, key, "x-") and !std.mem.eql(u8, key, "x-wick-secret-env")) {
            service.orderedRemoveAt(index);
        }
    }
}

fn normalizeMembership(arena: Allocator, service: Map, value: Value, check_consistency: bool) !Value {
    if (check_consistency and service.contains("network_mode")) return error.ConflictingNetworks;
    return @import("network.zig").membership(arena, value);
}

fn validateImage(value: Value, check_consistency: bool) !void {
    const image = try string(value);
    if (image.len == 0 and !check_consistency) return;
    if (image.len == 0 or std.mem.findAny(u8, image, " \r\n\t") != null) return error.InvalidImage;
}

// Compose v5.8.1 config decodes the optional attach boolean after interpolation.
// Numeric strings are invalid here, and explicit false survives normalization.
fn attachValue(value: Value) !bool {
    if (value == .bool) return value.bool;
    if (value != .string) return error.InvalidAttach;
    for ([_]Str{ "true", "yes", "on", "y" }) |word| {
        if (std.ascii.eqlIgnoreCase(value.string, word)) return true;
    }
    for ([_]Str{ "false", "no", "off", "n" }) |word| {
        if (std.ascii.eqlIgnoreCase(value.string, word)) return false;
    }
    return error.InvalidAttach;
}

fn serviceBool(field: fields.Service, value: Value) !bool {
    const invalid = switch (field) {
        .attach => return attachValue(value),
        .read_only => error.InvalidReadOnly,
        .stdin_open => error.InvalidStdinOpen,
        .tty => error.InvalidTTY,
        else => unreachable,
    };
    if (value == .bool) return value.bool;
    if (value != .string) return invalid;
    const raw = value.string;
    if (std.ascii.eqlIgnoreCase(raw, "true") or std.mem.eql(u8, raw, "1")) return true;
    if (std.ascii.eqlIgnoreCase(raw, "false") or std.mem.eql(u8, raw, "0")) return false;
    return invalid;
}

fn securityOption(field: fields.Service, value: Value) !void {
    if (field == .network_mode) {
        const mode = try string(value);
        if (!std.mem.eql(u8, mode, "none") and !std.mem.eql(u8, mode, "host")) return error.UnsupportedNetworkMode;
        return;
    }
    if (value != .array or value.array.items.len > 64) return error.InvalidCapabilities;
    var added = @import("../container/capabilities.zig"){};
    for (value.array.items) |item| {
        const name = try string(item);
        if (field == .cap_add) try added.add(name) else if (!std.ascii.eqlIgnoreCase(name, "ALL")) return error.UnsupportedCapabilityDrop;
    }
}

fn finishService(arena: Allocator, service: *Map, diagnostic: *Diagnostic, options: Options) !void {
    // Compose v5.8.1 config omits the writable default after merging overrides.
    for ([_]Str{ "read_only", "tty" }) |key| {
        if (service.get(key)) |value| {
            if (!value.bool) _ = service.orderedRemove(key);
        }
    }
    if (service.getPtr("tmpfs")) |value| {
        diagnostic.field = "tmpfs";
        try @import("resources.zig").tmpfs(arena, value);
        if (value.array.items.len == 0) _ = service.orderedRemove("tmpfs");
    }
    if (service.get("expose")) |list| {
        if (list.array.items.len == 0) _ = service.orderedRemove("expose");
    }
    if (service.get("pid")) |pid| {
        diagnostic.field = "pid";
        if (options.normalize_defaults) try normalizePid(arena, service, pid.string);
    }
    diagnostic.field = "scale";
    try @import("replicas.zig").normalize(service, options.check_consistency);
    try @import("limits.zig").normalize(arena, service, diagnostic);
    if (options.check_consistency and service.contains("container_name") and @import("replicas.zig").count(service.*) > 1) {
        diagnostic.field = "container_name";
        return error.NamedServiceScale;
    }
    diagnostic.field = null;
    if (!options.check_consistency) {
        if (service.get("image")) |image| {
            if (image.string.len == 0) _ = service.orderedRemove("image");
        }
    }
    if (options.check_consistency and options.scope.needsImage() and !service.contains("image") and !service.contains("build")) return error.MissingImage;
    if (!service.contains("command")) try service.put(arena, "command", .null);
    if (!service.contains("entrypoint")) try service.put(arena, "entrypoint", .null);
    if (service.get("networks")) |networks| {
        if (networks.object.count() == 0) _ = service.orderedRemove("networks");
    }
    if (options.normalize_defaults and !service.contains("network_mode") and
        !service.contains("networks"))
    {
        try service.put(arena, "networks", try defaultNetwork(arena, .null));
    }
}

pub fn environment(arena: Allocator, value: Value) !Value {
    var map: Map = .empty;
    switch (value) {
        .object => |object| {
            for (object.values()) |v| _ = try string(v);
            map = object;
        },
        .array => |list| {
            for (list.items) |v| {
                const item = try string(v);
                const i = std.mem.findScalar(u8, item, '=') orelse return error.UnresolvedVariable;
                try map.put(arena, item[0..i], .{ .string = item[i + 1 ..] });
            }
        },
        else => return error.InvalidEnvironment,
    }
    if (map.count() == 0 or map.contains("")) return error.InvalidEnvironment;
    return .{ .object = map };
}

// compose-go loader.NormalizeProjectName behavior is exercised by compare.py.
fn projectName(arena: Allocator, raw: Str) !Str {
    const buffer = try arena.alloc(u8, raw.len);
    var len: usize = 0;
    for (raw) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) {
            if (len == 0 or (byte != '-' and byte != '_')) continue;
        }
        buffer[len] = std.ascii.toLower(byte);
        len += 1;
    }
    return buffer[0..len];
}

// Compose spec 2109aa20, 05-services.md, pid and depends_on.
// Compose 5.8.1 adds a startup edge unless the service already specified one.
fn normalizePid(arena: Allocator, service: *Map, mode: Str) !void {
    if (std.mem.eql(u8, mode, "private") or std.mem.eql(u8, mode, "host")) return;
    const peer = std.mem.cutPrefix(u8, mode, "service:") orelse return error.UnsupportedPidMode;
    if (peer.len == 0) return error.InvalidPidService;
    if (!service.contains("depends_on")) try service.put(arena, "depends_on", .{ .object = .empty });
    const deps = &service.getPtr("depends_on").?.object;
    if (deps.contains(peer)) return;
    if (deps.count() >= services_max) return error.ExpectedDependencies;
    var edge: Map = .empty;
    try edge.put(arena, "condition", .{ .string = "service_started" });
    try edge.put(arena, "required", .{ .bool = true });
    try edge.put(arena, "restart", .{ .bool = true });
    try deps.putNoClobber(arena, peer, .{ .object = edge });
}

fn dependencies(arena: Allocator, value: Value) !Value {
    const count = switch (value) {
        .array => value.array.items.len,
        .object => value.object.count(),
        else => return error.ExpectedDependencies,
    };
    if (count == 0 or count > services_max) return error.ExpectedDependencies;
    var map: Map = .empty;
    for (0..count) |i| {
        const key = if (value == .array) try string(value.array.items[i]) else value.object.keys()[i];
        if (map.contains(key)) return error.DuplicateDependency;
        const condition = if (value == .object) try validateDependency(value.object.values()[i]) else "service_started";
        var options: Map = .empty;
        try options.put(arena, "condition", .{ .string = condition });
        try options.put(arena, "required", .{ .bool = true });
        try map.putNoClobber(arena, key, .{ .object = options });
    }
    return .{ .object = map };
}

// 05-services.md, depends_on long syntax. Only promise conditions the
// executor can enforce with the existing startup barrier.
fn validateDependency(value: Value) !Str {
    if (value != .object or !value.object.contains("condition")) return error.MissingDependencyCondition;
    for (value.object.keys(), value.object.values()) |key, field| {
        const option = std.meta.stringToEnum(fields.Dependency, key) orelse return error.UnknownDependencyField;
        const raw = try string(field);
        switch (option) {
            .condition => {
                if (!std.mem.eql(u8, raw, "service_started") and
                    !std.mem.eql(u8, raw, "service_healthy") and
                    !std.mem.eql(u8, raw, "service_completed_successfully")) return error.UnsupportedDependencyCondition;
            },
            .required => if (!std.ascii.eqlIgnoreCase(raw, "true")) return error.UnsupportedDependencyRequired,
            .restart => if (!std.ascii.eqlIgnoreCase(raw, "false")) return error.UnsupportedDependencyRestart,
        }
    }
    return value.object.get("condition").?.string;
}

// Each successful pass resolves at least one service, even in reverse order.
pub fn order(services: Map) ![services_max]u8 {
    var indices: [services_max]u8 = undefined;
    if (services.count() == 0) return indices;
    var ready: [services_max]bool = @splat(false);
    std.debug.assert(services.count() <= ready.len);
    var count: usize = 0;
    for (0..services.count()) |_| {
        const before = count;
        for (services.values(), 0..) |service, i| {
            if (ready[i]) continue;
            if (service.object.get("depends_on")) |deps| {
                var blocked = false;
                for (deps.object.keys()) |key| {
                    const index = services.getIndex(key) orelse return error.UndefinedDependency;
                    if (!ready[index]) blocked = true;
                }
                if (blocked) continue;
            }
            indices[count] = @intCast(i);
            ready[i] = true;
            count += 1;
        }
        if (count == services.count()) return indices;
        if (before == count) return error.DependencyCycle;
    }
    unreachable;
}

test "normalize a two-service project without Docker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try normalize(arena.allocator(),
        \\name: Demo_Project
        \\services:
        \\  web:
        \\    image: alpine
        \\    depends_on: [db]
        \\    environment: ["KEY=a=b"]
        \\  db: {image: redis}
    , .{ .fallback = "unused" });
    try std.testing.expectEqualStrings("demo_project", result.object.get("name").?.string);
    const services = result.object.get("services").?.object;
    const web = services.get("web").?.object;
    const db = web.get("depends_on").?.object.get("db").?.object;
    try std.testing.expect(db.get("required").?.bool);
    const env = web.get("environment").?.object;
    try std.testing.expectEqualStrings("a=b", env.get("KEY").?.string);
}

test "attach defaults stay absent and explicit booleans survive overrides" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try normalizeFiles(arena, &.{
        "services: {app: {image: alpine, attach: true}, db: {image: redis}}",
        "services: {app: {attach: 'OFF'}}",
    }, .{ .fallback = "demo" });
    const services = project.object.get("services").?.object;
    try t.expect(!services.get("app").?.object.get("attach").?.bool);
    try t.expect(!services.get("db").?.object.contains("attach"));
    const enabled = try normalize(arena, "services: {web: {image: alpine, attach: 'yes'}}", .{ .fallback = "demo" });
    try t.expect(enabled.object.get("services").?.object.get("web").?.object.get("attach").?.bool);
    for ([_]Str{ "null", "1", "'0'", "invalid", "[]", "{}" }) |bad| {
        const yaml = try std.fmt.allocPrint(arena, "services: {{app: {{image: alpine, attach: {s}}}}}", .{bad});
        try t.expectError(error.InvalidAttach, normalize(arena, yaml, .{ .fallback = "demo" }));
    }
}

test "reject malformed, ambiguous and unsupported Compose inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { Str, anyerror }{
        .{ "services: [", error.InvalidYaml },
        .{ "services: {}\nservices: {}", error.DuplicateKey },
        .{ "services: {}\n---\nservices: {}", error.MultipleDocuments },
        .{ "services: &s [*s]", error.RecursiveAlias },
        .{ "services: [[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]", error.TooDeep },
        .{ "services: {a: {image: x, build: {privileged: true}}}", error.UnsupportedBuildField },
        .{ "services: {a: {imgae: x}}", error.UnknownServiceField },
        .{ "services: {a: {image: x, volumes: ['./a:/app', './b:/app/:ro']}}", error.ConflictingMounts },
        .{ "services: {a: {image: x, volumes: [{type: bind, target: /app}]}}", error.MissingMountField },
        .{ "services: {a: {image: x, volumes: [{type: bind, source: ./a, target: /app, read_only: maybe}]}}", error.InvalidMountFlag },
        .{ "services: {a: {image: x, volumes: [{type: bind, source: ./a, target: /app, volume: {}}]}}", error.UnsupportedMount },
        .{ "services: {a: {image: x, volumes: [{type: bind, source: ./a, target: /app, bind: {create_host_path: maybe}}]}}", error.InvalidMountFlag },
        .{ "services: {a: {image: '$VAR'}}", error.InvalidImage },
        .{ "services: {a: {image: x, command: 'echo ${VAR?missing}'}}", error.RequiredVariable },
        .{ "services: {a: {image: x, healthcheck: {test: [CMD]}}}", error.InvalidHealthTest },
        .{ "services: {a: {image: x, healthcheck: {test: test, disable: true}}}", error.InvalidHealthTest },
        .{ "services: {a: {image: x, healthcheck: {timeout: 25h}}}", error.InvalidHealthDuration },
        .{ "services: {a: {image: x, healthcheck: {interval: 0s}}}", error.InvalidHealthDuration },
        .{ "services: {a: {image: x, healthcheck: {retries: -1}}}", error.InvalidHealthNumber },
        .{ "services: {a: {image: x, deploy: {resources: {limits: {memory: 128M}}}}}", error.UnsupportedServiceField },
        .{ "services: {a: {image: x, scale: 1001}}", error.InvalidReplicaCount },
        .{ "services: {a: {image: x, tmpfs: /tmp:exec}}", error.UnsupportedTmpfs },
        .{ "services: {a: {image: x, tmpfs: [/tmp, /run]}}", error.UnsupportedTmpfs },
        .{ "services: {a: {image: x, tmpfs: [{}]}}", error.UnsupportedTmpfs },
        .{ "services: {a: {image: x, tmpfs: /tmp, volumes: [/tmp/nested]}}", error.ConflictingMounts },
        .{ "services: {a: {image: x, scale: -1}}", error.InvalidReplicaCount },
        .{ "services: {a: {image: x, scale: 1, deploy: {replicas: 2}}}", error.UnsupportedServiceField },
        .{ "services: {a: {image: x, deploy: {endpoint_mode: vip}}}", error.UnsupportedServiceField },
        .{ "services: {a: {image: x, depends_on: {b: {condition: service_unknown}}}}", error.UnsupportedDependencyCondition },
        .{ "services: {a: {image: x, depends_on: {b: {condition: service_started, restart: true}}}}", error.UnsupportedDependencyRestart },
        .{ "services: {a: {image: x, depends_on: {b: {condition: service_started, required: false}}}}", error.UnsupportedDependencyRequired },
        .{ "services: {a: {image: x, depends_on: [b]}}", error.UndefinedDependency },
        .{ "services: {a: {image: x, depends_on: [a]}}", error.DependencyCycle },
    };
    for (cases) |case| {
        try std.testing.expectError(case[1], normalize(arena.allocator(), case[0], .{
            .fallback = "test",
        }));
    }
}

pub fn imageName(arena: Allocator, project: Map, key: Str) !Str {
    const service = project.get("services").?.object.get(key).?.object;
    if (service.get("image")) |image| return image.string;
    return std.fmt.allocPrint(arena, "{s}-{s}", .{ project.get("name").?.string, key });
}

pub fn neverPull(service: Map) bool {
    const policy = service.get("pull_policy") orelse return false;
    return std.mem.eql(u8, policy.string, "never");
}

test "target activates its own profiles but requires a separate dependency profile" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const input =
        \\services:
        \\  api: {profiles: [dev], image: alpine, depends_on: [db]}
        \\  db: {profiles: [data], image: alpine}
        \\  side: {profiles: [dev], image: alpine, env_file: missing.env}
        \\  unrelated: {image: alpine, env_file: missing.env}
    ;
    var targets: Map = .empty;
    try targets.put(arena, "api", .null);
    var disabled: Selection = .{ .mode = .startup, .targets = targets };
    try std.testing.expectError(error.DisabledDependency, normalize(arena, input, .{
        .fallback = "demo",
        .selection = &disabled,
    }));
    var isolated: Selection = .{ .mode = .startup, .targets = targets, .dependencies = false };
    const single = try normalize(arena, input, .{ .fallback = "demo", .selection = &isolated });
    const services = single.object.get("services").?.object;
    try std.testing.expectEqual(1, services.count());
    try std.testing.expect(!services.get("api").?.object.contains("depends_on"));

    var active: Selection = .{ .mode = .startup, .targets = targets };
    try active.environment(arena, "data");
    const both = try normalize(arena, input, .{ .fallback = "demo", .selection = &active });
    const selected = both.object.get("services").?.object;
    try std.testing.expectEqual(2, selected.count());
    const indices = try order(selected);
    try std.testing.expectEqualStrings("db", selected.keys()[indices[0]]);
}

test "empty startup, unknown targets and reachable dependency cycles fail before execution" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const input =
        \\services:
        \\  one: {profiles: [dev], image: alpine, depends_on: [two]}
        \\  two: {profiles: [dev], image: alpine, depends_on: [one]}
    ;
    for ([_]struct { ?Str, anyerror }{
        .{ null, error.NoServiceSelected },
        .{ "missing", error.UnknownService },
        .{ "one", error.DependencyCycle },
    }) |case| {
        var selection: Selection = .{ .mode = .startup };
        if (case[0]) |key| try selection.targets.put(arena, key, .null);
        try std.testing.expectError(case[1], normalize(arena, input, .{
            .fallback = "demo",
            .selection = &selection,
        }));
    }
}

test "override files share resource limits and reject misplaced YAML directives" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const base = "services: {app: {image: alpine}}";
    const options: Options = .{ .fallback = "demo" };
    for ([_]Str{
        "services: {app: {image: !unknown other}}",
        "services: {app: {command: [!reset null]}}",
        "services: {app: {command: !override [!unknown a]}}",
        "!override {services: {}}",
    }) |invalid| {
        try t.expectError(error.UnsupportedTag, normalizeFiles(arena, &.{ base, invalid }, options));
    }
    const padded = try arena.alloc(u8, @import("parse.zig").bytes_max);
    @memset(padded, ' ');
    try t.expectError(error.ProjectTooLarge, normalizeFiles(arena, &.{ base, padded }, options));
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(arena, "services: {app: {command: [");
    for (0..2050) |_| try list.appendSlice(arena, "a,");
    try list.appendSlice(arena, "a]}}");
    const crowded = list.items;
    const layers = [_]Str{ base, crowded, crowded, crowded, crowded };
    try t.expectError(error.TooManyEvents, normalizeFiles(arena, &layers, options));
}

test "override tags remain local to their mapping and preserve literal dollars" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const result = try normalizeFiles(storage.allocator(), &.{
        "services: {a: {image: alpine, environment: {X: old}}, b: {image: alpine, environment: {X: keep}}}",
        "services: {a: {environment: {X: !reset null}}, b: {environment: [Y=$$LITERAL]}}",
        "services: {b: {environment: {Z: next}}}",
    }, .{ .fallback = "demo" });
    const services = result.object.get("services").?.object;
    try t.expect(!services.get("a").?.object.contains("environment"));
    const env = services.get("b").?.object.get("environment").?.object;
    try t.expectEqualStrings("keep", env.get("X").?.string);
    try t.expectEqualStrings("$LITERAL", env.get("Y").?.string);
}
