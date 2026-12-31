// compose-spec/compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 04-version-and-name.md, 05-services.md and 06-networks.md (default network).
const std = @import("std");
const fields = @import("compose_fields");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const services_max = @import("names.zig").services_max;
const Variables = @import("Variables.zig");
const Selection = @import("profiles.zig").Selection;
const Scope = @import("scope.zig").Scope;
pub const LoadBehavior = struct {
    inspect_volumes: bool = false,
    build: bool = false,
    launch: bool = false,
    all_resources: bool = false,
    check_consistency: bool,
    normalize_defaults: bool,
};

const Options = struct {
    publication_files: ?*std.json.ObjectMap = null,
    scope: Scope = .launch,
    init_hook: bool = false,
    run_job: bool = false,
    job_config: bool = false,
    starting_existing: bool = false,
    all_resources: bool = false,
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

    fn checkPlatform(self: Options, service: Map) !void {
        const native = self.scope == .launch or self.scope == .pull;
        try @import("build_config.zig").checkPlatform(service, native, self.check_consistency and self.scope != .pull);
    }

    fn behavior(self: Options) LoadBehavior {
        return .{
            .check_consistency = self.check_consistency,
            .normalize_defaults = self.normalize_defaults,
            .all_resources = self.all_resources,
            .launch = self.scope == .launch,
            .inspect_volumes = self.scope == .config or self.scope == .volumes or self.scope == .inspect,
            .build = self.scope == .build,
        };
    }
};

pub const Diagnostic = @import("../compat/Diagnostic.zig").Location;

pub fn normalize(arena: Allocator, input: Str, options: Options) !Value {
    return normalizeFiles(arena, &.{input}, options);
}

// Plain start only needs lifecycle fields. Init containers also need the
// resolved service inputs, even if the parent was created in an earlier call.
fn startScope(options: *Options, project: Map) void {
    if (!options.starting_existing) return;
    options.scope = .start_existing;
    const services = project.get("services") orelse return;
    if (services != .object) return;
    for (services.object.values()) |item| {
        if (item != .object or !item.object.contains("pre_start")) continue;
        options.scope = .launch;
        options.resolve_files = true;
        options.resolve_labels = true;
        return;
    }
}

pub fn normalizeFiles(arena: Allocator, inputs: []const Str, initial: Options) !Value {
    var options = initial;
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
    const has_jobs = project.contains("jobs");
    if (has_jobs) try normalizeJobs(arena, &project, options, vars, selection, diagnostic, scalars);
    if (options.raw_config) return @import("raw_config.zig").normalize(
        arena,
        project,
        name,
        options.pathDirectory(),
        vars.home(),
        selection,
        options.normalize_defaults,
        scalars,
        diagnostic,
    );
    startScope(&options, project);
    try options.scope.project(&project, if (options.selection) |sel| sel.dependencies else false, diagnostic);
    const declarations = try projectFields(arena, project, diagnostic, options.scope);
    _ = project.orderedRemove("version");
    _ = project.orderedRemove("networks");
    try project.put(arena, "name", .{ .string = name });
    const services = project.get("services") orelse return error.MissingServices;
    if (services != .object or (services.object.count() == 0 and !has_jobs)) return error.ExpectedServices;
    if (services.object.count() > services_max) return error.TooManyServices;
    const path_directory = options.pathDirectory();
    var hook_budget = @import("parse.zig").Budget{};
    for (services.object.keys(), services.object.values()) |key, *service| {
        try validateServiceName(key);
        diagnostic.service = key;
        if (service.* != .object) return error.ExpectedService;
        diagnostic.field = "profiles";
        try selection.register(arena, &service.object);
        if (service.object.contains("pre_start"))
            try normalizeInit(arena, &service.object, diagnostic, path_directory, vars, options, &hook_budget);
        if (options.scope != .inspect) {
            var service_options = options;
            if (options.scope == .config and !selection.active(service.object)) service_options.check_consistency = false;
            try normalizeService(arena, &service.object, diagnostic, path_directory, vars, service_options);
        }
        diagnostic.* = .{};
    }
    const active = try validateBeforeSelection(arena, selection, services.object, options.check_consistency);
    const selected = try selection.select(arena, services.object);
    project.getPtr("services").?.* = .{ .object = selected };
    switch (options.scope) {
        .service_names => {
            try validateServiceNames(selected, selection.all_services, options.check_consistency);
            return .{ .object = project };
        },
        .inspect, .images, .pull => return .{ .object = project },
        else => {},
    }
    try checkOmittedServices(arena, project, active, declarations, diagnostic, vars, options);
    var networks: Map = .empty;
    try collectInputs(arena, selected, selection.runtime, &networks, declarations, name, diagnostic, vars, options);
    if (options.all_resources)
        try @import("network.zig").collectAll(arena, &networks, declarations, name, options.normalize_defaults);
    try validateGraphs(selected, selection, options.check_consistency);
    try resolveResources(arena, &project, diagnostic, path_directory, vars, options);
    if (options.scope == .launch) {
        try @import("volumes_from.zig").expand(arena, selected, selection.runtime, diagnostic);
        try @import("network.zig").orderBridges(arena, &networks);
    }
    if (networks.count() != 0) try project.put(arena, "networks", .{ .object = networks });
    return .{ .object = project };
}

// Compose v5.8.1 cmd/compose/config.go loads the active project before
// pruning it. Validate omitted services on separate resource declarations
// so their mounts and grants never enter the selected output.
fn checkOmittedServices(arena: Allocator, project: Map, active: Map, declarations: @import("network.zig").Definitions, diagnostic: *Diagnostic, vars: *Variables, options: Options) !void {
    if (active.count() == 0) return;
    const selected = project.get("services").?.object;
    var omitted: Map = .empty;
    for (active.keys(), active.values()) |key, service| {
        if (!selected.contains(key)) try omitted.put(arena, key, service);
    }
    if (omitted.count() == 0) return;
    var networks: Map = .empty;
    const name = project.get("name").?;
    try collectInputs(arena, omitted, null, &networks, declarations, name.string, diagnostic, vars, options);
    const parser = @import("parse.zig");
    var budget = parser.Budget{};
    var check: Map = .empty;
    try check.put(arena, "name", name);
    try check.put(arena, "services", .{ .object = omitted });
    for ([_]Str{ "volumes", "configs", "secrets" }) |key| {
        const defs = project.get(key) orelse continue;
        try check.put(arena, key, try parser.duplicate(arena, &budget, defs));
    }
    try resolveResources(arena, &check, diagnostic, options.pathDirectory(), vars, options);
}

fn collectInputs(arena: Allocator, selected: Map, runtime: ?Map, networks: *Map, declarations: @import("network.zig").Definitions, name: Str, diagnostic: *Diagnostic, vars: *Variables, options: Options) !void {
    const path_directory = options.pathDirectory();
    for (selected.keys(), selected.values()) |key, *service| {
        if (runtime) |keys| if (!keys.contains(key)) continue;
        diagnostic.service = key;
        if (service.object.get("pre_start")) |hooks| {
            for (hooks.array.items) |*hook| {
                try resolveInputs(arena, &hook.object, diagnostic, path_directory, vars, options);
                try @import("network.zig").collect(arena, networks, declarations, name, hook.object, options.behavior());
            }
        }
        try resolveInputs(arena, &service.object, diagnostic, path_directory, vars, options);
        diagnostic.field = "networks";
        try @import("network.zig").collect(arena, networks, declarations, name, service.object, options.behavior());
        diagnostic.* = .{};
    }
}

fn normalizeJobs(a: Allocator, project: *Map, options: Options, vars: *Variables, selection: *Selection, diagnostic: *Diagnostic, scalars: @import("parse.zig").Scalars) !void {
    const jobs = @import("jobs.zig");
    const entries = project.get("jobs").?;
    if (entries != .object or entries.object.count() > services_max) return error.InvalidJobs;
    var empty: Value = .{ .object = .empty };
    if (!options.raw_config and !project.contains("services")) try project.put(a, "services", empty);
    const services = project.getPtr("services") orelse &empty;
    if (services.* != .object) return error.ExpectedServices;
    var enabled: Map = .empty;
    var profiles = Selection{ .enabled = selection.enabled };
    var child = options;
    child.job_config = true;
    for (entries.object.keys(), entries.object.values()) |name, *entry| {
        diagnostic.* = .{ .job = true, .service = name, .field = "triggers" };
        try validateServiceName(name);
        if (services.object.contains(name)) return error.DuplicateJobName;
        if (entry.* != .object) return error.InvalidJob;
        const job = &entry.object;
        try jobs.fields(job.*);
        const triggers = try jobs.triggers(a, job, options.raw_config);
        if (options.run_job and selection.targets.contains(name)) {
            if (triggers.object.get("manual")) |manual| if (!manual.bool) return error.ManualJobDisabled;
            try services.object.put(a, name, entry.*);
            continue;
        }
        if (options.raw_config) {
            try @import("raw_config.zig").canonicalService(a, job, options.pathDirectory(), vars.home(), scalars, diagnostic);
            try @import("raw_config.zig").normalizeContainer(a, job, vars.project_name.?, options.normalize_defaults);
            if (options.normalize_defaults and !job.contains("network_mode") and !job.contains("networks")) try job.put(a, "networks", try defaultNetwork(a, .null));
        } else {
            try profiles.register(a, job);
            if (!profiles.active(job.*) or (options.scope != .config and options.scope != .images)) continue;
            try normalizeService(a, job, diagnostic, options.pathDirectory(), vars, child);
            if (options.scope == .config) try resolveInputs(a, job, diagnostic, options.pathDirectory(), vars, child);
        }
        try job.put(a, "triggers", triggers);
        try enabled.put(a, name, entry.*);
    }
    diagnostic.* = .{};
    if (enabled.count() == 0) {
        _ = project.orderedRemove("jobs");
    } else project.getPtr("jobs").?.* = .{ .object = enabled };
}

fn resolveResources(arena: Allocator, project: *Map, diagnostic: *Diagnostic, path_directory: ?Str, vars: *Variables, options: Options) !void {
    // Resolve resources declared only by an init container with the same
    // project declarations, without exposing it as a selectable service.
    const selected = project.get("services").?.object;
    var expanded = selected;
    var init_items: std.ArrayList(*Value) = .empty;
    for (selected.values()) |service| {
        const hooks = service.object.get("pre_start") orelse continue;
        if (init_items.items.len == 0) expanded = try selected.clone(arena);
        for (hooks.array.items) |*item| {
            const id = try std.fmt.allocPrint(arena, "@init-{d}", .{init_items.items.len});
            try expanded.put(arena, id, item.*);
            try init_items.append(arena, item);
        }
    }
    project.getPtr("services").?.object = expanded;
    try @import("secrets.zig").normalize(arena, project, vars.paths(path_directory), options.behavior());
    try @import("configs.zig").normalize(arena, project, path_directory, options.behavior(), vars);
    var volume_behavior = options.behavior();
    // Keep the resolved names of aliases consumed by unselected services.
    if (options.scope == .remove_volumes or options.scope == .remove_images_volumes)
        volume_behavior.all_resources = true;
    try @import("resources.zig").normalize(
        arena,
        project,
        path_directory,
        vars.host,
        diagnostic,
        options.run_volumes,
        volume_behavior,
    );
    if (init_items.items.len == 0) return;
    const resolved = project.get("services").?.object.values();
    @memcpy(selected.values(), resolved[0..selected.count()]);
    for (init_items.items, resolved[selected.count()..]) |item, value| item.* = value;
    project.getPtr("services").?.object = selected;
}

fn assertConsistencyScope(options: Options) void {
    if (options.check_consistency) return;
    std.debug.assert(switch (options.scope) {
        .config, .inspect, .service_names, .images, .volumes, .networks => true,
        else => false,
    });
}

// compose-go v2.17.0 loader/validate.go checkServiceDependsOn runs
// before explicit service names can activate additional profiles.
fn validateBeforeSelection(arena: Allocator, selection: *const Selection, all: Map, strict: bool) !Map {
    const targeted_config = selection.mode == .config_target;
    if (!targeted_config and (selection.mode == .config or !strict)) return .empty;
    var active: Map = .empty;
    for (all.keys(), all.values()) |name, service| {
        if (selection.active(service.object)) try active.put(arena, name, service);
    }
    if (!strict) return active;
    try validateServiceNames(active, all, true);
    _ = try order(active);
    if (!targeted_config) return .empty;
    try @import("build_config.zig").validateGraph(active);
    return active;
}

fn validateServiceNames(services: Map, declared: Map, strict: bool) !void {
    for (services.values()) |service| {
        const deps = service.object.get("depends_on") orelse continue;
        for (deps.object.keys(), deps.object.values()) |key, edge| {
            if (services.contains(key)) continue;
            if (edge.object.get("required").?.bool or (strict and !declared.contains(key))) return error.UndefinedDependency;
        }
    }
}

fn validateGraphs(selected: Map, selection: *const Selection, check_consistency: bool) !void {
    // Targeted config already checked the active graph. A selected
    // build can still refer to an omitted service via additional_contexts.
    if (!check_consistency or selection.mode == .config_target) return;
    if (selection.mode == .config) try validateServiceNames(selected, selection.all_services, true);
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
    var documents: std.ArrayList(parser.Document) = .empty;
    var budget: parser.Budget = .{
        .scalars = if (options.raw_config) scalars else null,
        .list_variables = options.list_variables,
    };
    var bytes_left: usize = parser.bytes_max;
    var declared = options.fallback;
    for (inputs) |input| {
        if (input.len > bytes_left) return error.ProjectTooLarge;
        bytes_left -= input.len;
        try documents.appendSlice(arena, try parser.documents(arena, input, &budget));
    }
    for (documents.items) |doc| {
        if (doc.root != .object) return error.ExpectedProject;
        if (!options.list_variables) {
            if (doc.root.object.get("name")) |v| {
                declared = try string(v);
                if (vars.interpolate) declared = try vars.expand(declared, .{});
            }
        }
    }
    if (!options.list_variables) try resolveName(arena, vars, declared, options);
    var resolver = @import("extends.zig"){
        .publication_files = options.publication_files,
        .vars = vars,
        .budget = &budget,
        .remaining = bytes_left,
        .resolve_paths = options.resolve_paths,
        .display_paths = options.scope == .config and options.resolve_paths,
        .raw_config = options.raw_config,
        .list_variables = options.list_variables,
    };
    var loader = @import("include.zig"){ .diagnostic = diagnostic };
    var project: Map = .empty;
    for (documents.items) |*doc| {
        try loader.mergeDocument(&resolver, doc, options.directory, &project);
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
    try validateProjectName(name);
    vars.project_name = name;
}

pub const validateProjectName = @import("names.zig").validateProjectName;

fn projectFields(arena: Allocator, project: Map, diagnostic: *Diagnostic, scope: Scope) !@import("network.zig").Definitions {
    var declarations: @import("network.zig").Definitions = .empty;
    for (project.keys()) |key| {
        if (std.mem.startsWith(u8, key, "x-")) continue;
        diagnostic.field = key;
        const field = std.meta.stringToEnum(fields.Project, key) orelse
            return error.UnknownProjectField;
        switch (field) {
            .services, .jobs, .name, .volumes, .configs, .secrets => {},
            .networks => declarations = try @import("network.zig").declared(arena, project.get(key).?, diagnostic, scope),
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
    const startup = @import("startup_pull.zig");
    if (try startup.interval(raw) != null) return;
    const policy = startup.Policy.parse(raw) catch return error.UnsupportedPullPolicy;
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
        .working_dir => if (!std.fs.path.isAbsolute(raw)) return error.InvalidWorkingDirectory,
        .stop_signal => _ = try @import("../transport/protocol.zig").Lifecycle.parseSignal(raw),
        else => unreachable,
    }
}

fn resolveInputs(arena: Allocator, service: *Map, diagnostic: *Diagnostic, path_directory: ?Str, vars: *Variables, options: Options) !void {
    if (options.scope == .launch and service.contains("provider")) {
        diagnostic.field = "provider";
        return error.UnsupportedServiceProvider;
    }
    if (service.*.contains("annotations")) {
        diagnostic.field = "annotations";
        try @import("labels.zig").annotations(arena, service);
    }
    if (service.*.contains("labels") or service.*.contains("label_file")) {
        diagnostic.field = "labels";
        try @import("labels.zig").normalize(
            vars,
            service,
            path_directory,
            options.resolve_labels,
        );
    }
    if (service.*.contains("environment") or service.*.contains("env_file")) {
        diagnostic.field = if (service.*.contains("env_file")) "env_file" else "environment";
        try @import("dotenv.zig").service(vars, service, path_directory, options.resolve_files);
    }
}

pub fn initBase(a: Allocator, service: Map, defaults: bool) !Map {
    var base: Map = .empty;
    if (defaults) {
        for (service.keys(), service.values()) |key, value| {
            if (std.mem.eql(u8, key, "volumes")) continue;
            if (std.meta.stringToEnum(fields.ContainerSpec, key) != null) try base.put(a, key, value);
        }
    }
    return base;
}

// compose-go v2.17.0 loader/normalize.go resolvePreStartHooks. Volumes
// are inherited at launch, after anonymous volume names are available.
fn normalizeInit(a: Allocator, service: *Map, diagnostic: *Diagnostic, directory: ?Str, vars: *Variables, options: Options, budget: *@import("parse.zig").Budget) !void {
    diagnostic.field = "pre_start";
    const hooks = service.get("pre_start").?;
    if (hooks != .array or hooks.array.items.len > 16) return error.InvalidPreStart;
    if (hooks.array.items.len == 0) {
        _ = service.orderedRemove("pre_start");
        return;
    }
    const base = try initBase(a, service.*, options.normalize_defaults);
    var child = options;
    child.init_hook = true;
    for (hooks.array.items) |*item| {
        if (item.* != .object) return error.InvalidPreStart;
        const flag = item.object.get("per_replica");
        _ = item.object.orderedRemove("per_replica");
        for (item.object.keys()) |key| {
            if (std.meta.stringToEnum(fields.ContainerSpec, key) == null and !std.mem.startsWith(u8, key, "x-")) return error.InvalidPreStart;
        }
        var merged = try @import("parse.zig").duplicate(a, budget, .{ .object = base });
        var tags: @import("parse.zig").Tags = .empty;
        try @import("merge.zig").inherit(a, &merged.object, item.object, &tags, diagnostic, .normal);
        // compose-go resolves the parent's default network before
        // merging hooks. A namespace join uses only the peer at launch.
        if (options.normalize_defaults and merged.object.contains("network_mode") and
            !service.contains("network_mode") and !merged.object.contains("networks"))
            try merged.object.put(a, "networks", try defaultNetwork(a, .null));
        try normalizeService(a, &merged.object, diagnostic, directory, vars, child);
        // ContainerSpec has no dependency graph. Resolve hook references at launch.
        _ = merged.object.orderedRemove("depends_on");
        if (flag) |v| {
            if (@import("yaml_scalar.zig").boolean(v) orelse return error.InvalidPreStart)
                try merged.object.put(a, "per_replica", .{ .bool = true });
        }
        item.* = merged;
    }
}

fn normalizeBuild(arena: Allocator, directory: ?Str, value: *Value, vars: *Variables, options: Options) !void {
    if (options.scope == .pull or options.scope == .images) return;
    value.* = try @import("build_config.zig").normalize(arena, directory, value.*, vars, options.behavior());
}

fn normalizeService(
    arena: Allocator,
    service: *Map,
    diagnostic: *Diagnostic,
    directory: ?Str,
    vars: *Variables,
    options: Options,
) !void {
    removeServiceExtensions(service);
    try normalizeServiceLists(arena, service, options.behavior(), diagnostic);
    for (service.keys(), service.values()) |key, *v| {
        diagnostic.field = key;
        if (std.mem.eql(u8, key, "x-wick-secret-env")) continue;
        const field = std.meta.stringToEnum(fields.Service, key) orelse
            return error.UnknownServiceField;
        switch (field) {
            .provider => v.* = try @import("provider.zig").normalize(arena, v.*),
            .configs => try @import("configs.zig").grants(arena, v.*, options.scope == .launch),
            .secrets => try @import("secrets.zig").serviceGrants(arena, v.*, options.scope == .launch),
            .build => try normalizeBuild(arena, directory, v, vars, options),
            .container_name => try @import("wire.zig").validateContainerName(try string(v.*)),
            .platform => {},
            .pull_policy => try pullPolicy(service, v, options.normalize_defaults),
            .image => try validateImage(v.*, options.check_consistency),
            .command, .entrypoint => v.* = try @import("command.zig").normalize(arena, v.*),
            .hostname, .domainname, .dns, .dns_search, .dns_opt => {},
            .extra_hosts => v.* = try @import("network.zig").normalizeHosts(arena, v.*, if (options.scope == .config) .config else .service),
            .networks => {
                v.* = try normalizeMembership(arena, service.*, v.*, options);
            },
            .ports, .expose => try @import("resources.zig").normalizePorts(arena, v, field == .expose, options.scope == .config),
            .post_start, .pre_stop => try @import("develop.zig").lifecycle(arena, v.*, vars, options.scope == .config),
            .develop => try @import("develop.zig").normalize(arena, directory, v, vars, options.check_consistency, options.scope == .config),
            .healthcheck => try @import("healthcheck.zig").normalize(arena, v, options.check_consistency, options.scope == .config),
            .stop_grace_period => v.* = .{ .string = try @import("lifecycle.zig").normalize(arena, try string(v.*), options.scope == .config) },
            .depends_on => v.* = try dependencies(arena, v.*),
            .links, .external_links, .volumes, .volumes_from, .tmpfs, .annotations, .labels, .label_file, .profiles, .environment, .env_file => {},
            .cpuset, .memswap_limit, .mem_swappiness, .oom_score_adj, .oom_kill_disable, .scale, .ulimits, .umask, .mem_limit, .mem_reservation, .cpu_shares, .cpu_period, .cpu_quota, .cpu_rt_period, .cpu_rt_runtime, .cpus, .pids_limit, .cgroup_parent => {},
            else => try normalizeProcess(arena, field, v, options.scope == .config or options.scope == .networks),
        }
    }
    diagnostic.field = "platform";
    try options.checkPlatform(service.*);
    try finishService(arena, service, diagnostic, options);
}

fn validateSysctls(service: *Map, launch: bool) !void {
    if (service.get("sysctls")) |map| {
        if (map.object.count() == 0) {
            _ = service.orderedRemove("sysctls");
        } else if (service.get("network_mode")) |mode| {
            if (launch and !std.mem.eql(u8, try string(mode), "none")) return error.HostSysctls;
        }
    }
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

fn normalizeMembership(arena: Allocator, service: Map, value: Value, options: Options) !Value {
    if (options.check_consistency and !options.init_hook and service.contains("network_mode")) return error.ConflictingNetworks;
    return @import("network.zig").membership(arena, value, options.scope == .launch);
}

fn validateImage(value: Value, check_consistency: bool) !void {
    const image = try string(value);
    if (image.len == 0 and !check_consistency) return;
    if (image.len == 0 or std.mem.findAny(u8, image, " \r\n\t") != null) return error.InvalidImage;
}

// Compose v5.8.1 decodes service booleans after interpolation.
pub fn serviceBool(field: fields.Service, value: Value) !bool {
    const invalid = switch (field) {
        .attach => error.InvalidAttach,
        .privileged => error.InvalidPrivileged,
        .init => error.InvalidInit,
        .oom_kill_disable => error.InvalidOomKillDisable,
        .use_api_socket => error.InvalidApiSocket,
        .read_only => error.InvalidReadOnly,
        .stdin_open => error.InvalidStdinOpen,
        .tty => error.InvalidTTY,
        else => unreachable,
    };
    return @import("yaml_scalar.zig").boolean(value) orelse invalid;
}

// compose-go v2.17.0 types.ServiceConfig preserves platform-specific
// requests in config. Launch still checks each grant against guest policy.
fn securityConfig(field: fields.Service, value: Value) !bool {
    switch (field) {
        .user, .userns_mode, .isolation, .uts, .network_mode, .ipc => _ = try string(value),
        .cap_add, .cap_drop, .security_opt, .group_add => {
            if (value != .array) return error.ExpectedSequence;
            for (value.array.items) |item| _ = try string(item);
        },
        else => return false,
    }
    return true;
}

fn normalizeSysctls(arena: Allocator, value: *Value, config_only: bool) !void {
    value.* = try @import("merge.zig").canonical(arena, .service, "sysctls", value.*);
    if (value.* != .object) return error.InvalidSysctls;
    for (value.object.values()) |*item| switch (item.*) {
        .integer, .float, .bool => item.* = .{ .string = try @import("yaml_scalar.zig").render(arena, item.*) },
        .null => item.* = .{ .string = "" },
        .string => {},
        else => return error.InvalidSysctls,
    };
    if (!config_only) _ = try @import("../container/Sysctls.zig").parse(value.*);
}

fn normalizeProcess(arena: Allocator, field: fields.Service, value: *Value, config_only: bool) !void {
    if (config_only and try securityConfig(field, value.*)) return;
    switch (field) {
        .pre_start => {},
        .mac_address => _ = try @import("../network/interfaces.zig").parse(try string(value.*)),
        .logging => try @import("logging.zig").normalize(value, config_only),
        .sysctls => try normalizeSysctls(arena, value, config_only),
        .group_add => {
            if (value.* != .array) return error.InvalidGroups;
            var names: @import("../container/identity.zig").GroupNames = .{};
            for (value.array.items) |item| try names.add(try string(item));
        },
        .storage_opt => {
            try @import("yaml_scalar.zig").driverOptions(value);
            if (!config_only and value.object.count() != 0) _ = try @import("../container/MountLimits.zig").storage(value.*);
        },
        .shm_size => value.* = try @import("memory_mounts.zig").sharedSize(arena, value.*, !config_only),
        .network_mode, .cap_add, .cap_drop => try securityOption(field, value.*),
        .attach, .stdin_open, .read_only, .tty, .privileged, .init, .use_api_socket => {
            const enabled = try serviceBool(field, value.*);
            if (field == .privileged and enabled and !config_only) return error.UnsupportedServiceField;
            value.* = .{ .bool = enabled };
        },
        .pid, .pull_refresh_after, .restart => _ = try string(value.*),
        .user, .working_dir, .stop_signal => try validateProcessField(field, value.*),
        .isolation => if (!std.mem.eql(u8, try string(value.*), "default")) return error.UnsupportedServiceField,
        .devices, .device_cgroup_rules => try @import("devices.zig").validate(arena, value.*, field == .device_cgroup_rules, config_only),
        .cgroup, .userns_mode, .ipc, .uts => try validateNamespace(field, value.*),
        .security_opt => try validateSecurityOptions(value.*),
        else => return error.UnsupportedServiceField,
    }
}

// Compose spec 2109aa20 05-services.md. An explicit container
// reference never adds a service dependency.
fn containerReference(mode: Str) !bool {
    const target = std.mem.cutPrefix(u8, mode, "container:") orelse return false;
    const wire = @import("wire.zig");
    if (!wire.reservedName(target)) try wire.validateContainerName(target);
    return true;
}

fn validateNamespace(field: fields.Service, value: Value) !void {
    switch (field) {
        .cgroup => {
            const mode = try string(value);
            if (!std.mem.eql(u8, mode, "host") and !std.mem.eql(u8, mode, "private")) return error.UnsupportedNamespace;
        },
        .userns_mode => {
            if (!std.mem.eql(u8, try string(value), "host")) return error.UnsupportedNamespace;
        },
        .ipc => {
            const mode = try string(value);
            if (try containerReference(mode)) return;
            if (std.mem.cutPrefix(u8, mode, "service:")) |target| {
                if (target.len == 0) return error.InvalidIpcService;
            } else if (!std.mem.eql(u8, mode, "private") and !std.mem.eql(u8, mode, "shareable")) return error.UnsupportedNamespace;
        },
        .uts => {
            if (!std.mem.eql(u8, try string(value), "private")) return error.UnsupportedNamespace;
        },
        else => unreachable,
    }
}

fn normalizeServiceLists(arena: Allocator, service: *Map, behavior: LoadBehavior, diagnostic: *Diagnostic) !void {
    // Drop empty typed collections only after merging. Explicit empty
    // command and entrypoint arrays still clear image defaults.
    for ([_]Str{ "cap_add", "cap_drop", "security_opt", "group_add", "configs", "secrets", "volumes", "volumes_from", "device_cgroup_rules", "devices", "extra_hosts", "depends_on", "ports", "post_start", "pre_stop" }) |field| {
        const list = service.getPtr(field) orelse continue;
        if (list.* == .object and (std.mem.eql(u8, field, "extra_hosts") or std.mem.eql(u8, field, "depends_on"))) {
            if (list.object.count() == 0) _ = service.orderedRemove(field);
            continue;
        }
        if (list.* != .array) continue;
        if (list.array.items.len == 0) {
            _ = service.orderedRemove(field);
        } else if (std.mem.eql(u8, field, "configs") or std.mem.eql(u8, field, "secrets")) {
            diagnostic.field = field;
            try @import("merge.zig").uniqueGrants(arena, list, field);
        } else if (std.mem.eql(u8, field, "volumes")) {
            diagnostic.field = field;
            try @import("resources.zig").prepareMounts(arena, list, behavior, diagnostic);
        } else if (std.mem.eql(u8, field, "cap_add") or std.mem.eql(u8, field, "cap_drop")) {
            try @import("merge.zig").uniqueList(arena, &list.array, field);
        }
    }
}

// Compose 05-services.md security_opt. The guest enforces no_new_privs
// before exec. Never accept options that weaken the image launcher policy.
fn validateSecurityOptions(value: Value) !void {
    if (value != .array or value.array.items.len > 3) return error.UnsupportedSecurityOption;
    var seen: [3]bool = @splat(false);
    for (value.array.items) |item| {
        const index = try securityIndex(try string(item));
        if (seen[index]) return error.UnsupportedSecurityOption;
        seen[index] = true;
    }
}

fn securityIndex(option: Str) !usize {
    for ([_]Str{ "no-new-privileges", "no-new-privileges:true", "no-new-privileges=true" }, 0..) |allowed, i| {
        if (std.mem.eql(u8, option, allowed)) return i;
    }
    return error.UnsupportedSecurityOption;
}

fn securityOption(field: fields.Service, value: Value) !void {
    if (field == .network_mode) {
        const mode = try string(value);
        if (try containerReference(mode)) return;
        if (std.mem.cutPrefix(u8, mode, "service:")) |target| {
            if (target.len == 0) return error.InvalidNetworkService;
            return;
        }
        if (!std.mem.eql(u8, mode, "none") and !std.mem.eql(u8, mode, "host")) return error.UnsupportedNetworkMode;
        return;
    }
    if (value != .array or value.array.items.len > 64) return error.InvalidCapabilities;
    var added = @import("../container/capabilities.zig"){};
    var dropped: @import("../container/capabilities.zig").Drops = .{};
    for (value.array.items) |item| {
        const name = try string(item);
        if (field == .cap_add) try added.add(name) else try dropped.add(name);
    }
}

fn omitServiceDefaults(service: *Map) void {
    @import("memory_mounts.zig").omitDefaultShm(service);
    if (service.get("restart")) |policy| {
        if (policy.string.len == 0) _ = service.orderedRemove("restart");
    }
    if (service.get("storage_opt")) |opts| {
        if (opts.object.count() == 0) _ = service.orderedRemove("storage_opt");
    }
    // Compose v5.8.1 config omits the writable default after merging overrides.
    for ([_]Str{ "read_only", "stdin_open", "tty", "privileged", "use_api_socket" }) |key| {
        if (service.get(key)) |value| {
            if (!value.bool) _ = service.orderedRemove(key);
        }
    }
}

fn finishService(arena: Allocator, service: *Map, diagnostic: *Diagnostic, options: Options) !void {
    omitServiceDefaults(service);
    try validateSysctls(service, options.scope == .launch);
    try @import("resolver.zig").normalize(arena, service, diagnostic, options.scope == .launch);
    if (service.getPtr("tmpfs")) |value| {
        diagnostic.field = "tmpfs";
        try @import("resources.zig").tmpfs(arena, value);
        if (value.array.items.len == 0) _ = service.orderedRemove("tmpfs");
    }
    if (service.get("expose")) |list| {
        if (list.array.items.len == 0) _ = service.orderedRemove("expose");
    }
    try @import("links.zig").normalize(arena, service, diagnostic, options.behavior());
    // compose-go v2.17.0 loader/normalize.go normalizeContainer.
    // First edge wins. Namespace joins propagate restarts, so insert
    // them before weaker volumes_from edges to the same provider.
    if (service.get("pid")) |pid| {
        diagnostic.field = "pid";
        if (options.normalize_defaults) try normalizePid(arena, service, pid.string, options.scope == .launch);
    }
    if (options.normalize_defaults) {
        for ([_]Str{ "network_mode", "ipc", "uts" }) |field| {
            const mode = service.get(field) orelse continue;
            const peer = std.mem.cutPrefix(u8, mode.string, "service:") orelse continue;
            diagnostic.field = field;
            try implicitDependency(arena, service, peer, true);
        }
    }
    if (service.get("volumes_from")) |list| {
        diagnostic.field = "volumes_from";
        try @import("volumes_from.zig").dependencies(arena, service, list, options.behavior());
    }
    diagnostic.field = "scale";
    try @import("replicas.zig").normalize(service, options.check_consistency);
    try @import("limits.zig").normalizeRealtime(service, diagnostic, options.scope == .launch);
    try @import("limits.zig").normalize(arena, service, diagnostic, options.scope == .launch);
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
    if (!options.init_hook and !options.job_config and options.check_consistency and options.scope.needsImage() and !service.contains("provider") and !service.contains("image") and !service.contains("build")) return error.MissingImage;
    if (!service.contains("command")) try service.put(arena, "command", .null);
    if (!service.contains("entrypoint")) try service.put(arena, "entrypoint", .null);
    if (service.get("networks")) |networks| {
        if (networks.object.count() == 0) _ = service.orderedRemove("networks");
    }
    if (options.normalize_defaults and !service.contains("provider") and !service.contains("network_mode") and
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
fn normalizePid(arena: Allocator, service: *Map, mode: Str, launch: bool) !void {
    if (std.mem.eql(u8, mode, "private") or std.mem.eql(u8, mode, "host")) return;
    const peer = std.mem.cutPrefix(u8, mode, "service:") orelse {
        if (launch and !try containerReference(mode)) return error.UnsupportedPidMode;
        return;
    };
    if (peer.len == 0) return error.InvalidPidService;
    try implicitDependency(arena, service, peer, true);
}

pub fn implicitDependency(arena: Allocator, service: *Map, peer: Str, restart: bool) !void {
    if (!service.contains("depends_on")) try service.put(arena, "depends_on", .{ .object = .empty });
    const deps = &service.getPtr("depends_on").?.object;
    if (deps.contains(peer)) return;
    if (deps.count() >= services_max) return error.ExpectedDependencies;
    var edge: Map = .empty;
    try edge.put(arena, "condition", .{ .string = "service_started" });
    try edge.put(arena, "required", .{ .bool = true });
    if (restart) try edge.put(arena, "restart", .{ .bool = true });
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
        var options: Map = .empty;
        var condition: Str = "service_started";
        var required = true;
        var restart = false;
        if (value == .object) {
            const edge = value.object.values()[i];
            condition = try validateDependency(edge);
            if (edge.object.get("required")) |v| required = try dependencyBool(v);
            if (edge.object.get("restart")) |v| restart = try dependencyBool(v);
        }
        try options.put(arena, "condition", .{ .string = condition });
        if (restart) try options.put(arena, "restart", .{ .bool = true });
        try options.put(arena, "required", .{ .bool = required });
        try map.putNoClobber(arena, key, .{ .object = options });
    }
    return .{ .object = map };
}

// 05-services.md, depends_on long syntax. Only promise conditions the
// executor can enforce with the existing startup barrier.
fn dependencyBool(value: Value) !bool {
    return @import("yaml_scalar.zig").boolean(value) orelse error.InvalidDependencyBoolean;
}

pub fn validateDependency(value: Value) !Str {
    if (value != .object or !value.object.contains("condition")) return error.MissingDependencyCondition;
    for (value.object.keys(), value.object.values()) |key, field| {
        if (std.mem.startsWith(u8, key, "x-")) continue;
        const option = std.meta.stringToEnum(fields.Dependency, key) orelse return error.UnknownDependencyField;
        switch (option) {
            .condition => {
                const raw = try string(field);
                if (!std.mem.eql(u8, raw, "service_started") and
                    !std.mem.eql(u8, raw, "service_healthy") and
                    !std.mem.eql(u8, raw, "service_completed_successfully")) return error.UnsupportedDependencyCondition;
            },
            .required, .restart => {},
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
                for (deps.object.keys(), deps.object.values()) |key, edge| {
                    const index = services.getIndex(key) orelse {
                        if (!edge.object.get("required").?.bool) continue;
                        return error.UndefinedDependency;
                    };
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
        .{ "services: {}\n---\n[]", error.ExpectedProject },
        .{ "services: &s [*s]", error.RecursiveAlias },
        .{ "services: [[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]", error.TooDeep },
        .{ "services: {a: {image: x}}\nvolumes: {a: {external: true, name: shared}, b: {name: shared}}", error.ConflictingVolumeOwnership },
        .{ "services: {a: {image: x}}\nvolumes: {db: {name: '../escape'}}", error.InvalidVolumeName },
        .{ "services: {a: {image: x, cgroup: invalid}}", error.UnsupportedNamespace },
        .{ "services: {a: {image: x, userns_mode: private}}", error.UnsupportedNamespace },
        .{ "services: {a: {image: x, devices: [/dev/mem]}}", error.UnsupportedDevice },
        .{ "services: {a: {image: x, device_cgroup_rules: ['c 1:* rwm']}}", error.UnsupportedDevice },
        .{ "services: {a: {image: x, ipc: host}}", error.UnsupportedNamespace },
        .{ "services: {a: {image: x, uts: host}}", error.UnsupportedNamespace },
        .{ "services: {a: {image: x, security_opt: [no-new-privileges=false]}}", error.UnsupportedSecurityOption },
        .{ "services: {a: {image: x, security_opt: [no-new-privileges, seccomp=unconfined]}}", error.UnsupportedSecurityOption },
        .{ "services: {a: {image: x, ports: [{target: 65536, published: 80}]}}", error.InvalidPort },
        .{ "services: {a: {image: x, ports: ['[::1]:8080:80']}}", error.UnsupportedIP },
        .{ "services: {a: {image: x, ports: [{target: 80, host_ip: 192.0.2.1}]}}", error.UnsupportedIP },
        .{ "services: {a: {image: x, ports: ['80/sctp']}}", error.UnsupportedProtocol },
        .{ "services: {a: {image: x, expose: ['80/sctp']}}", error.UnsupportedProtocol },
        .{ "services: {a: {image: x, ports: [{target: 8080, published: 80, protocol: sctp}]}}", error.UnsupportedProtocol },
        .{ "services: {a: {image: x, build: {privileged: sometimes}}}", error.InvalidBuildBoolean },
        .{ "services: {a: {imgae: x}}", error.UnknownServiceField },
        .{ "services: {a: {image: x, volumes: [{type: bind, source: ./a, target: /app/}, './b:/app:ro']}}", error.ConflictingMounts },
        .{ "services: {a: {image: x, volumes: ['/safe:/../data:ro']}}", error.InvalidVolumeTarget },
        .{ "services: {a: {image: x, volumes: [{type: bind, target: /app}]}}", error.MissingMountField },
        .{ "services: {a: {image: x, volumes: [{type: bind, source: ./a, target: /app, read_only: maybe}]}}", error.InvalidMountFlag },
        .{ "services: {a: {image: x, volumes: [{type: bind, source: ./a, target: /app, volume: {}}]}}", error.UnsupportedMount },
        .{ "services: {a: {image: x, volumes: [{type: bind, source: ./a, target: /app, bind: {create_host_path: maybe}}]}}", error.InvalidMountFlag },
        .{ "services: {a: {image: '$VAR'}}", error.InvalidImage },
        .{ "services: {a: {image: x, command: 'echo ${VAR?missing}'}}", error.RequiredVariable },
        .{ "services: {a: {image: x, healthcheck: {test: [CMD]}}}", error.InvalidHealthTest },
        .{ "services: {a: {image: x, healthcheck: {start_interval: 1s}}}", error.HealthStartIntervalRequiresStartPeriod },
        .{ "services: {a: {image: x, healthcheck: {timeout: 25h}}}", error.InvalidHealthDuration },
        .{ "services: {a: {image: x, healthcheck: {interval: 50us}}}", error.InvalidHealthDuration },
        .{ "services: {a: {image: x, healthcheck: {retries: -1}}}", error.InvalidHealthNumber },
        .{ "services: {a: {image: x, deploy: {resources: {limits: {memory: 128M}}}}}", error.UnsupportedServiceField },
        .{ "services: {a: {image: x, scale: 1001}}", error.InvalidReplicaCount },
        .{ "services: {a: {image: x, volumes_from: [b]}, b: {image: x, volumes_from: [a]}}", error.DependencyCycle },
        .{ "services: {a: {image: x, links: [missing:db]}}", error.UndefinedDependency },
        .{ "services: {a: {image: x, links: [b]}, b: {image: x, links: [a]}}", error.DependencyCycle },
        .{ "services: {a: {image: x, external_links: [bad:alias:extra]}}", error.InvalidLink },
        .{ "services: {a: {image: x, links: [db:bad+alias]}, db: {image: x}}", error.InvalidLink },
        .{ "services: {a: {image: x, volumes_from: [db:bad]}, db: {image: x}}", error.InvalidVolumesFrom },
        .{ "services: {a: {image: x, volumes_from: [missing]}}", error.UndefinedDependency },
        .{ "services: {a: {image: x, pre_start: [{command: echo, volumes_from: [container:db:bad]}]}}", error.InvalidVolumesFrom },
        .{ "services: {a: {image: x, volumes_from: [container:db:bad]}}", error.InvalidVolumesFrom },
        .{ "services: {a: {image: x, volumes_from: [b:rw], tmpfs: /tmp}, b: {image: x, volumes: [/src:/tmp/sub]}}", error.ConflictingMounts },
        .{ "services: {a: {image: x, use_api_socket: 'true'}}", error.InvalidApiSocket },
        .{ "services: {a: {image: x, use_api_socket: 1}}", error.InvalidApiSocket },
        .{ "services: {a: {image: x, dns: [1.1.1.1, 2.2.2.2, 3.3.3.3, 4.4.4.4]}}", error.TooManyDnsServers },
        .{ "services: {a: {image: x, dns: invalid}}", error.InvalidDnsServer },
        .{ "services: {a: {image: x, dns_opt: rotate}}", error.InvalidDnsList },
        .{ "services: {a: {image: x, dns_search: a..b}}", error.InvalidHostName },
        .{ "services: {a: {image: x, domainname: -bad}}", error.InvalidHostName },
        .{ "services: {a: {image: x, sysctls: {kernel.hostname: 1}}}", error.UnsupportedSysctl },
        .{ "services: {a: {image: x, sysctls: [net.core.somaxconn=99999]}}", error.InvalidSysctlValue },
        .{ "services: {a: {image: x, sysctls: {net.ipv4.tcp_tw_reuse: 3}}}", error.InvalidSysctlValue },
        .{ "services: {a: {image: x, sysctls: [net.ipv4.ip_local_port_range=2000 3000, net.ipv4.ip_unprivileged_port_start=2001]}}", error.InvalidSysctlValue },
        .{ "services: {a: {image: x, network_mode: 'service:b', sysctls: {net.core.somaxconn: 512}}, b: {image: x}}", error.HostSysctls },
        .{ "services: {a: {image: x, network_mode: host, sysctls: {net.core.somaxconn: 512}}}", error.HostSysctls },
        .{ "services: {a: {image: x, group_add: [0]}}", error.RootIdentity },
        .{ "services: {a: {image: x, group_add: [staff, staff]}}", error.DuplicateGroup },
        .{ "services: {a: {image: x, group_add: [../bad]}}", error.InvalidUser },
        .{ "services: {a: {image: x, umask: 0888}}", error.InvalidUmask },
        .{ "services: {a: {image: x, umask: 512}}", error.InvalidUmask },
        .{ "services: {a: {image: x, ulimits: {nofile: -1}}}", error.InvalidUlimit },
        .{ "services: {a: {image: x, ulimits: {nofile: {soft: 200, hard: 100}}}}", error.InvalidUlimit },
        .{ "services: {a: {image: x, ulimits: {rtprio: 5}}}", error.InvalidUlimit },
        .{ "services: {a: {image: x, logging: {driver: syslog}}}", error.UnsupportedLogDriver },
        .{ "services: {a: {image: x, storage_opt: {size: 1G}}}", error.UnsupportedMemoryMountSize },
        .{ "services: {a: {image: x, storage_opt: {unknown: abc}}}", error.UnsupportedStorageOption },
        .{ "services: {a: {image: x, shm_size: 65m}}", error.UnsupportedMemoryMountSize },
        .{ "services: {a: {image: x, volumes: [{type: tmpfs, target: /tmp, tmpfs: {mode: 04755}}]}}", error.UnsupportedTmpfs },
        .{ "services: {a: {image: x, volumes: [{type: tmpfs, target: /tmp}, /tmp/nested]}}", error.ConflictingMounts },
        .{ "services: {a: {image: x, tmpfs: /tmp:exec}}", error.UnsupportedTmpfs },
        .{ "services: {a: {image: x, tmpfs: [/tmp, /run/secrets]}}", error.UnsupportedTmpfs },
        .{ "services: {a: {image: x, tmpfs: [{}]}}", error.UnsupportedTmpfs },
        .{ "services: {a: {image: x, tmpfs: /tmp, volumes: [/tmp/nested]}}", error.ConflictingMounts },
        .{ "services: {a: {image: x, scale: -1}}", error.InvalidReplicaCount },
        .{ "services: {a: {image: x, scale: 1, deploy: {replicas: 2}}}", error.UnsupportedServiceField },
        .{ "services: {a: {image: x, deploy: {endpoint_mode: vip}}}", error.UnsupportedServiceField },
        .{ "services: {a: {image: x, depends_on: {b: {condition: service_unknown}}}}", error.UnsupportedDependencyCondition },
        .{ "services: {a: {image: x, depends_on: {b: {condition: service_started, restart: bad}}}}", error.InvalidDependencyBoolean },
        .{ "services: {a: {image: x, depends_on: {b: {condition: service_started, required: bad}}}}", error.InvalidDependencyBoolean },
        .{ "services: {a: {image: x, depends_on: [b]}}", error.UndefinedDependency },
        .{ "services: {a: {image: x, depends_on: [a]}}", error.DependencyCycle },
    };
    for (cases) |case| {
        try std.testing.expectError(case[1], normalize(arena.allocator(), case[0], .{
            .fallback = "test",
        }));
    }
}

pub const compatibility_key = "\x00compatibility";

pub fn separator(project: Map) u8 {
    return if (project.contains(compatibility_key)) '_' else '-';
}

pub fn imageName(arena: Allocator, project: Map, key: Str) !Str {
    const service = project.get("services").?.object.get(key).?.object;
    return entryImageName(arena, project, key, service);
}

pub fn entryImageName(arena: Allocator, project: Map, key: Str, entry: Map) !Str {
    if (entry.get("image")) |image| return image.string;
    return std.fmt.allocPrint(arena, "{s}{c}{s}", .{ project.get("name").?.string, separator(project), key });
}

pub fn neverPull(service: Map) bool {
    const policy = service.get("pull_policy") orelse return false;
    return std.mem.eql(u8, policy.string, "never");
}

test "target activates its profiles but requires a separate dependency profile" {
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
    try std.testing.expectError(error.DisabledDependency, normalize(arena, input, .{ .fallback = "demo", .selection = &isolated }));
    isolated = .{ .mode = .startup, .targets = targets, .dependencies = false };
    try isolated.environment(arena, "data");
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
        "services: {app: {command: [!unknown null]}}",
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

pub const validateServiceName = @import("names.zig").validateServiceName;

test "resolver layers preserve first occurrence across scalar and list forms" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const project = try normalizeFiles(storage.allocator(), &.{
        "services: {app: {image: alpine, dns: 192.0.2.53, dns_search: a.test, dns_opt: [rotate]}}",
        "services: {app: {dns: [192.0.2.53, 192.0.2.54], dns_search: [b.test, a.test], dns_opt: ['ndots:2', rotate]}}",
    }, .{ .fallback = "demo" });
    const app = project.object.get("services").?.object.get("app").?.object;
    for ([_]Str{ "dns", "dns_search", "dns_opt" }, [_]Str{ "192.0.2.53", "a.test", "rotate" }) |key, first| {
        const items = app.get(key).?.array.items;
        try t.expectEqual(2, items.len);
        try t.expectEqualStrings(first, items[0].string);
    }
}

test "scalar overrides merge into existing collections only" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const base = "services: {app: {image: alpine, environment: [KEEP=yes, A=old], dns_opt: [rotate]}}";
    const layer = "services: {app: {environment: A=new=tail, dns_opt: 'timeout:2'}}";
    const project = try normalizeFiles(a, &.{ base, layer, layer }, .{ .fallback = "demo" });
    const app = project.object.get("services").?.object.get("app").?.object;
    const env = app.get("environment").?.object;
    try t.expectEqualStrings("yes", env.get("KEEP").?.string);
    try t.expectEqualStrings("new=tail", env.get("A").?.string);
    const options = app.get("dns_opt").?.array.items;
    try t.expectEqual(2, options.len);
    try t.expectEqualStrings("timeout:2", options[1].string);
    const invalid = "services: {app: {image: alpine, dns_opt: rotate}}";
    try t.expectError(error.InvalidDnsList, normalizeFiles(a, &.{ invalid, base }, .{ .fallback = "demo" }));
}

test "logging options merge only while the driver stays the same" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const base = "services: {app: {image: alpine, logging: {driver: json-file, options: {max-size: 4k, mode: blocking}}}}";
    const merged = try normalizeFiles(arena, &.{
        base, "services: {app: {logging: {options: {max-file: 3, compress: 'false'}}}}",
    }, .{ .fallback = "demo" });
    const logging = @import("logging.zig");
    const app = merged.object.get("services").?.object.get("app").?.object;
    try t.expectError(error.LogConfigUnavailable, logging.plan(app, false));
    const config = (try logging.plan(app, true)).?;
    try t.expectEqual(4096, config.size);
    try t.expectEqual(3, config.files);
    try t.expect(config.blocking);
    try t.expectEqualStrings("false", &config.compression_text);
    const changed = try normalizeFiles(arena, &.{
        base, "services: {app: {logging: {driver: none}}}",
    }, .{ .fallback = "demo" });
    const quiet = changed.object.get("services").?.object.get("app").?.object;
    try t.expect(logging.disabled(quiet));
    try t.expect(!quiet.get("logging").?.object.contains("options"));
}

test "Compose job triggers, profile selection and name collisions" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const doc =
        \\jobs:
        \\  hourly: {image: alpine, triggers: {schedule: ['0 * * * *']}}
        \\  inactive: {image: alpine, triggers: {manual: true}, profiles: [test]}
    ;
    const config = try normalize(a, doc, .{ .fallback = "demo", .scope = .config });
    try t.expectEqual(0, config.object.get("services").?.object.count());
    const jobs = config.object.get("jobs").?.object;
    try t.expectEqual(1, jobs.count());
    const triggers = jobs.get("hourly").?.object.get("triggers").?.object;
    try t.expect(!triggers.contains("manual"));
    try t.expectEqualStrings("0 * * * *", triggers.get("schedule").?.array.items[0].object.get("cron").?.string);
    for ([_]struct { Str, anyerror }{
        .{ "jobs: {a: {image: x}}", error.MissingJobTriggers },
        .{ "jobs: {a: {triggers: {}}}", error.InvalidJobTrigger },
        .{ "jobs: {a: {triggers: {manual: sometimes}}}", error.InvalidJobTrigger },
        .{ "jobs: {a: {triggers: {schedule: [{timezone: UTC}]}}}", error.InvalidJobSchedule },
        .{ "jobs: {a: {triggers: {schedule: [{cron: test, concurrency: allow}]}}}", error.InvalidJobSchedule },
        .{ "jobs: {a: {triggers: {schedule: [{cron: test, missed_fires: all}]}}}", error.InvalidJobSchedule },
        .{ "jobs: {a: {triggers: {manual: true}, restart: always}}", error.InvalidJobField },
        .{ "jobs: {a: {triggers: {manual: true}}}\nservices: {a: {image: x}}", error.DuplicateJobName },
    }) |case| try t.expectError(case[1], normalize(a, case[0], .{ .fallback = "demo", .scope = .config }));
}

test "legacy boolean spellings preserve launch restrictions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hook = "services: {app: {image: alpine, post_start: [{command: id, privileged: ON}]}}";
    _ = try normalize(a, hook, .{ .fallback = "trial", .scope = .config });
    try t.expectError(error.PrivilegedExecUnsupported, normalize(a, hook, .{ .fallback = "trial" }));
    const app = "services: {app: {image: alpine, privileged: yes}}";
    _ = try normalize(a, app, .{ .fallback = "trial", .scope = .config });
    try t.expectError(error.UnsupportedServiceField, normalize(a, app, .{ .fallback = "trial" }));
}

test "ordinary lists merge by structural equality and short dependencies restore required" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const project = try normalizeFiles(storage.allocator(), &.{
        \\services:
        \\  db: {image: alpine}
        \\  app:
        \\    image: alpine
        \\    depends_on: {db: {condition: service_healthy, restart: true, required: false}}
        \\    group_add: [1001, 1002]
        \\    post_start:
        \\      - {command: [echo, a, b], environment: {A: a, B: b}}
        \\      - {command: [echo, a, b], environment: {A: a, B: b}}
        ,
        \\services:
        \\  app:
        \\    depends_on: [db]
        \\    group_add: [1002, 1003]
        \\    post_start:
        \\      - {environment: {B: b, A: a}, command: [echo, a, b]}
        \\      - {environment: {B: b, A: a}, command: [echo, b, a]}
    }, .{ .fallback = "demo" });
    const app = project.object.get("services").?.object.get("app").?.object;
    const hooks = app.get("post_start").?.array.items;
    try t.expectEqual(3, hooks.len);
    try t.expectEqualStrings("b", hooks[2].object.get("command").?.array.items[1].string);
    try t.expectEqual(3, app.get("group_add").?.array.items.len);
    const edge = app.get("depends_on").?.object.get("db").?.object;
    try t.expect(edge.get("required").?.bool and edge.get("restart").?.bool);
    try t.expectEqualStrings("service_started", edge.get("condition").?.string);
}

test "empty service lists omit defaults without erasing an explicit empty command" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const project = try normalize(storage.allocator(),
        \\services:
        \\  app:
        \\    image: alpine
        \\    command: []
        \\    cap_add: []
        \\    cap_drop: []
        \\    security_opt: []
        \\    depends_on: {}
        \\    extra_hosts: []
        \\    group_add: []
        \\    volumes_from: []
    , .{ .fallback = "demo" });
    const app = project.object.get("services").?.object.get("app").?.object;
    try t.expectEqual(0, app.get("command").?.array.items.len);
    for ([_]Str{ "cap_add", "cap_drop", "security_opt", "depends_on", "extra_hosts", "group_add", "volumes_from" }) |key|
        try t.expect(!app.contains(key));
}

test "platform security declarations render offline but still fail launch" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    for ([_]Str{
        "user: '0:0'",
        "group_add: ['0']",
        "security_opt: [seccomp=unconfined]",
        "cap_add: [SYS_ADMIN]",
        "cap_drop: [UNKNOWN_CAP]",
        "userns_mode: private",
        "uts: host",
        "ipc: host",
        "pid: container:../db",
        "isolation: process",
        "network_mode: bridge",
        "sysctls: {kernel.shmmax: 1234}",
        "devices: ['/dev/dri:/dev/gpu:rw']",
        "device_cgroup_rules: ['c 226:* rmw']",
    }) |setting| {
        const doc = try std.fmt.allocPrint(a, "services: {{web: {{image: alpine, {s}}}}}", .{setting});
        _ = try normalize(a, doc, .{ .fallback = "demo", .scope = .config });
        if (normalize(a, doc, .{ .fallback = "demo", .scope = .launch })) |_| {
            return error.UnsupportedGrantAccepted;
        } else |err| if (err == error.OutOfMemory) return err;
    }
}

test "targeted config keeps a build context reference after pruning its source" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const input =
        \\services:
        \\  web: {build: {context: ., additional_contexts: [base=service:base]}}
        \\  base: {build: .}
    ;
    var selection = Selection{ .mode = .config_target };
    try selection.targets.put(a, "web", .null);
    const doc = try normalize(a, input, .{ .scope = .config, .selection = &selection, .fallback = "demo" });
    const services = doc.object.get("services").?.object;
    try t.expectEqual(1, services.count());
    const contexts = @import("build_config.zig").contexts(services.get("web").?.object);
    try t.expectEqualStrings("service:base", contexts.get("base").?.string);
}
