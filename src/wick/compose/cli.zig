const std = @import("std");
const c = @import("c");
const wire = @import("wire.zig");
const plan = @import("plan.zig");
const model = @import("model.zig");
const Str = []const u8;
const eq = std.mem.eql;

// Compose v5.8.1 cmd/compose/compose.go resolveMaxConcurrency and
// pkg/compose/compose.go WithMaxConcurrency. Wick bounds outstanding work.
fn parallelLimit(value: Str) !u8 {
    const digits = if (value.len > 0 and (value[0] == '-' or value[0] == '+'))
        value[1..]
    else
        value;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.Usage;
    const n = std.fmt.parseInt(i64, value, 10) catch return error.Usage;
    if (n <= 0) return wire.parallel_max;
    return @intCast(@min(n, wire.parallel_max));
}

test "parallel flag clamps to the preparation budget" {
    const t = std.testing;
    try t.expectEqual(1, try parallelLimit("1"));
    try t.expectEqual(1, try parallelLimit("+1"));
    try t.expectEqual(wire.parallel_max, try parallelLimit("-1"));
    try t.expectEqual(wire.parallel_max, try parallelLimit("-2"));
    try t.expectEqual(wire.parallel_max, try parallelLimit("0"));
    try t.expectEqual(wire.parallel_max, try parallelLimit("1024"));
    for ([_]Str{ "", "-", "1_0", "x" }) |bad| {
        try t.expectError(error.Usage, parallelLimit(bad));
    }
}

const Diagnostic = @import("../compat/Diagnostic.zig");
const Scanner = @import("../compat/parser.zig").Compose;
const ComposeFlag = @import("../compat/compose/flags.zig").Flag;
const Args = []const [:0]const u8;
const Allocator = std.mem.Allocator;
const report = @import("../progress/report.zig");
fn composeBool(value: Str) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return eq(u8, trimmed, "1") or std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "t") or std.ascii.eqlIgnoreCase(trimmed, "y");
}

const Output = enum {
    json,
    profiles,
    services,
    images,
    volumes,
    networks,
    quiet,
    environment,
    hash,
    variables,
};

// Arguments and parsed strings borrow argv or the invocation arena.
// Complete validation before project discovery, environment reads or I/O.
const Invocation = struct {
    diagnostic: ?*Diagnostic = null,
    cat: ?@import("cat.zig").Paging = null,
    files: Files = .{},
    env_files: std.ArrayList(Str) = .empty,
    generation: ?@import("generate_project.zig").Options = null,
    publication: ?@import("publish.zig") = null,
    insecure: std.ArrayList(Str) = .empty,
    convert: ?@import("convert.zig") = null,
    bridge: ?@import("bridge.zig").Options = null,
    plugin_hooks: bool = false,
    verbose: bool = false,
    alpha: bool = false,
    viz: ?@import("viz.zig").Options = null,
    listing: ?@import("listing.zig").Options = null,
    project: ?Str = null,
    all_resources: bool = false,
    compatibility: bool = false,
    ansi: ?@import("../cli/help.zig").Color = null,
    no_ansi: bool = false,
    project_directory: ?Str = null,
    legacy_workdir: ?Str = null,
    selection: @import("profiles.zig").Selection = .{},
    version: ?@import("version.zig").Format = null,
    pull: ?@import("pull.zig").Options = null,
    command: ?plan.Command = null,
    commands: @import("commands.zig").Options = .{},
    builds: @import("bake.zig").Options = .{},
    scales: @import("replicas.zig").Overrides = .{},
    parallel: ?u8 = null,
    timeout_s: ?u8 = null,
    dry: bool = false,
    force: bool = false,
    force_dependencies: bool = false,
    preserve: bool = false,
    remove_orphans: ?bool = null,
    warn_orphans: bool = false,
    remove_volumes: bool = false,
    remove_images: @import("remove_images.zig").Mode = .none,
    wait_ready: bool = false,
    wait_timeout_s: i64 = 0,
    foreground: bool = false,
    create_only: bool = false,
    no_start: bool = false,
    menu: ?bool = null,
    attach: std.json.ObjectMap = .empty,
    no_attach: std.json.ObjectMap = .empty,
    attach_dependencies: bool = false,
    abort_on_exit: bool = false,
    abort_on_failure: bool = false,
    exit_code_from: Str = "",
    progress: ?report.Mode = null,
    progress_arg: ?Str = null,
    plain_auto: bool = false,
    watch: @import("watch.zig").Options = .{},
    resolve_files: bool = true,
    check_consistency: bool = true,
    resolve_paths: bool = true,
    interpolate: bool = true,
    normalize_defaults: bool = true,
    output: Output = .json,
    output_path: Str = "",
    lock_digests: bool = false,
    resolve_digests: bool = false,
    config_yaml: bool = false,
    config_json: bool = false,
    variable_format: @import("variable_report.zig").Format = .table,
    config_quiet: bool = false,
    hash_services: Str = "",
    preview: @import("preview.zig").Options = .{},

    fn parse(self: *Invocation, arena: Allocator, args: Args) !void {
        try self.parseArgs(arena, args);
        try self.setProgress(self.progress_arg);
    }

    fn parseArgs(self: *Invocation, arena: Allocator, args: Args) !void {
        var scanner = Scanner.init(.global, args).reportTo(self.diagnostic);
        const name = try self.global(arena, &scanner) orelse return;
        try self.normalizeGlobals();
        if (eq(u8, name, "cat")) {
            if (self.diagnostic) |d| d.path = "cat";
            return self.parseCat(scanner.rest);
        }
        if (eq(u8, name, "plan")) {
            if (self.diagnostic) |d| d.path = "plan";
            return self.operation(arena, .plan, scanner.rest);
        }
        const initial = try Scanner.resolve(.global, args[args.len - scanner.rest.len - 1 ..], self.diagnostic);
        const matched = try @import("bridge.zig").resolve(initial, &self.dry, self.diagnostic);
        const flags = matched.rest;
        switch (matched.handler) {
            .global => return error.Usage,
            .@"docker-cli-plugin-hooks" => {
                // Compose v5.8.1 advertises no CLI hooks. Accept the Docker
                // CLI plugin manager's opaque JSON argument without logging it.
                var hook = Scanner.init(.@"docker-cli-plugin-hooks", flags).reportTo(self.diagnostic);
                while (try hook.next()) |token| {
                    if (token.id != null and token.id != .@"dry-run") return error.Usage;
                }
                self.plugin_hooks = true;
            },
            .version => self.version = try @import("version.zig").parse(arena, flags, self.diagnostic),
            .pull, .push => {
                self.resolve_files = false;
                self.pull = .{ .dry = self.dry, .push = if (matched.handler == .push) .{} else null };
                try self.pull.?.parse(arena, flags, &self.selection, self.diagnostic);
                if (self.pull.?.progress_mode) |mode| self.progress_arg = mode;
            },
            .publish => {
                self.resolve_files = false;
                self.publication = try @import("publish.zig").parse(flags, self.diagnostic);
                try self.selection.enabled.put(arena, "*", .null);
            },
            .@"bridge convert" => self.convert = try @import("convert.zig").parse(arena, flags, self.diagnostic),
            .bridge, .@"bridge transformations", .@"bridge transformations create", .@"bridge transformations list" => self.bridge = try @import("bridge.zig").Options.parse(matched.command, flags, self.diagnostic),
            .alpha => {
                var group = Scanner.init(.alpha, flags).reportTo(self.diagnostic);
                while (try group.next()) |token| if (token.id != .@"dry-run") return error.Usage;
                self.alpha = true;
            },
            .@"alpha generate" => self.generation = try @import("generate_project.zig").parse(arena, flags, self.diagnostic),
            .@"alpha viz" => self.viz = try @import("viz.zig").parse(arena, flags, &self.selection, self.diagnostic),
            .config => try self.config(arena, flags),
            .ls, .volumes, .stats => {
                self.resolve_files = false;
                self.listing = try @import("listing.zig").parse(arena, matched.handler, flags, self.diagnostic);
            },
            .create => {
                self.create_only = true;
                self.no_start = true;
                try self.operation(arena, .up, flags);
            },
            .scale => try self.scaleServices(arena, flags),
            .watch => {
                self.watch.standalone = true;
                self.watch.enabled = true;
                try self.operation(arena, .up, flags);
            },
            inline else => |handler| try self.operation(arena, @field(plan.Command, @tagName(handler)), flags),
        }
    }

    fn normalizeGlobals(self: *Invocation) !void {
        if (self.no_ansi) {
            if ((self.ansi orelse .auto) != .auto) return error.Usage;
            if (self.ansi != null) self.ansi = .never;
        }
        if (self.legacy_workdir) |dir| {
            if (self.project_directory != null) return error.Usage;
            self.project_directory = dir;
        }
    }

    fn parseCat(self: *Invocation, args: Args) !void {
        var page: @import("cat.zig").Paging = .auto;
        var positional = false;
        var rest = args;
        while (rest.len != 0) {
            const arg = rest[0];
            rest = rest[1..];
            if (!positional and eq(u8, arg, "--")) {
                positional = true;
            } else if (!positional and (eq(u8, arg, "-p") or eq(u8, arg, "--page"))) {
                page = .always;
            } else if (!positional and eq(u8, arg, "--no-page")) {
                page = .never;
            } else if (!positional and (eq(u8, arg, "-f") or eq(u8, arg, "--file"))) {
                if (rest.len == 0) return error.Usage;
                try self.files.add(rest[0]);
                rest = rest[1..];
            } else {
                if (!positional and arg.len > 1 and arg[0] == '-') return error.Usage;
                try self.files.add(arg);
            }
        }
        if (self.files.count > 1) return error.Usage;
        self.cat = page;
    }

    // Compose v5.8.1 cmd/compose/compose.go removeOrphansFromEnv and
    // resolveIgnoreOrphans. Resolve destructive defaults before model loading
    // so nested include environments cannot authorize removals.
    fn resolveOrphans(self: *Invocation, vars: *const @import("Variables.zig")) !void {
        const op = self.command orelse return;
        if (op == .kill) {
            const control = &self.commands.control;
            control.orphans = control.orphans orelse composeBool(vars.lookup("COMPOSE_REMOVE_ORPHANS") orelse "");
            return;
        }
        if (op != .up and op != .run and op != .down and op != .plan) return;
        const remove = self.remove_orphans orelse composeBool(
            vars.lookup("COMPOSE_REMOVE_ORPHANS") orelse "",
        );
        self.remove_orphans = remove;
        if (op == .down) return;
        const ignore = composeBool(vars.lookup("COMPOSE_IGNORE_ORPHANS") orelse "");
        if (remove and ignore) return error.ConflictingOrphanOptions;
        self.warn_orphans = !remove and !ignore and op != .plan;
    }

    fn recreatePolicy(self: *const Invocation) plan.Recreate {
        return .{
            .force = if (self.force) self.selection.targets else null,
            .force_dependencies = if (self.force_dependencies) self.selection.targets else null,
            .preserve = self.preserve,
            .wait_existing = self.wait_ready,
            .declared = if (self.remove_orphans orelse false) self.selection.all_services else null,
            .warn_orphans = if (self.warn_orphans) self.selection.all_services else null,
            .remove_one_off = self.commands.remove,
            .use_aliases = self.commands.use_aliases,
        };
    }

    fn discover(self: *Invocation, vars: *@import("Variables.zig")) !void {
        // Compose v5.8.1 cmd/compose/compose.go defaultStringArrayVar
        // reads the process environment before loading any project file.
        if (self.env_files.items.len == 0) {
            var paths = std.mem.tokenizeScalar(u8, vars.lookup("COMPOSE_ENV_FILES") orelse "", ',');
            while (paths.next()) |path| {
                if (self.env_files.items.len >= vars.files_left) return error.TooManyEnvFiles;
                try self.env_files.append(vars.arena, path);
            }
        }
        if (self.files.count != 0) return;
        const arena = vars.arena;
        try @import("dotenv.zig").project(vars, self.project_directory orelse ".", self.env_files.items);
        // Compose 5.8.1 cmd/compose/compose.go toProjectName gives stats
        // the environment name directly. Volumes uses projectOrName.
        if (self.listing) |listing| {
            if (listing.stats and vars.lookup("COMPOSE_PROJECT_NAME") != null) return;
        }
        try self.files.environment(vars);
        if (self.listing != null and self.project != null) return;
        if (self.files.count != 0) return;
        self.files.discover(arena, self.project_directory, self.cat == null) catch |err| {
            if (err != error.ProjectNotFound or (self.command == null and self.listing == null)) return err;
            switch (self.scope()) {
                .inspect, .lifecycle, .remove_images, .remove_volumes, .remove_images_volumes => {},
                else => return err,
            }
        };
    }

    fn offline(self: *const Invocation) bool {
        return self.preview.offline or self.watch.enabled or
            (self.command == .build and (self.dry or self.builds.print));
    }

    fn resolveRunVolumes(self: *Invocation, arena: Allocator, environ: std.process.Environ) !?@import("resources.zig").RunVolumes {
        if (self.commands.volume_args.items.len == 0) return null;
        const cwd = c.realpath(".", null) orelse return error.ProjectDirectory;
        defer c.free(cwd);
        try self.commands.resolveVolumes(arena, std.mem.span(cwd), environ);
        return .{ .target = self.commands.target.?, .mounts = self.commands.run_volumes.items };
    }

    fn resolveEnvironment(self: *Invocation, vars: *@import("Variables.zig"), op: plan.Command) !void {
        try self.commands.resolveEnvironment(vars, op);
        self.builds.arguments = try @import("dotenv.zig").mapping(
            vars,
            .{ .object = self.builds.arguments },
            false, // Keep unresolved CLI keys until they override YAML args.
        );
    }

    fn scope(self: *const Invocation) @import("scope.zig").Scope {
        if (self.listing != null) return .inspect;
        if (self.pull != null) return .pull;
        if (self.command) |op| return switch (op) {
            .ps, .events, .top, .cp, .commit, .@"export", .port, .images, .logs, .exec, .attach => .inspect,
            .start, .stop, .restart, .kill, .pause, .unpause, .rm, .wait => .lifecycle,
            .down => self.downScope(),
            .build => .build,
            .up, .run, .plan => .launch,
        };
        if (!self.interpolate and !self.rawConfig()) return .config;
        // Compose v5.8.1 cmd/compose/config.go loads and validates the
        // active model before rendering even a single resource selector.
        if (self.check_consistency) return .config;
        return switch (self.output) {
            .services => .service_names,
            .profiles => if (self.selection.mode == .config_target) .service_names else .inspect,
            .images => .images,
            .volumes => .volumes,
            .networks => .networks,
            .json, .quiet, .environment, .hash, .variables => .config,
        };
    }

    fn downScope(self: *const Invocation) @import("scope.zig").Scope {
        if (self.remove_images != .none) {
            return if (self.remove_volumes) .remove_images_volumes else .remove_images;
        }
        return if (self.remove_volumes) .remove_volumes else .lifecycle;
    }

    fn operation(self: *Invocation, arena: Allocator, op: plan.Command, flags: Args) !void {
        self.command = op;
        self.selection.patterns = switch (op) {
            .up, .plan, .start, .restart => .expand,
            .stop, .kill, .pause, .unpause, .rm, .ps, .logs => .filter,
            .top, .images => .literal,
            else => .exact,
        };
        self.resolve_files = switch (op) {
            .up, .plan, .run => true,
            else => false,
        };
        switch (op) {
            .kill, .pause, .unpause, .rm, .wait => {
                self.selection.mode = .lifecycle;
                self.commands.control.dry = self.dry;
                try self.commands.control.parse(arena, op, flags, &self.selection, self.diagnostic);
                self.dry = self.commands.control.dry;
            },
            .logs, .ps, .events, .top, .cp, .commit, .@"export", .port, .images, .exec, .attach, .run => {
                self.commands.dry = self.dry;
                try self.commands.parse(arena, op, flags, &self.selection, self.diagnostic);
                self.dry = self.commands.dry;
                if (self.commands.build) self.builds.mode = .force;
                self.builds.quiet = self.commands.quiet_build;
                // Compose v5.8.1 pkg/compose/run.go startDependencies:
                // only dependencies participate in recreation. The planner
                // always excludes the temporary service from reuse.
                if (self.commands.preserve_dependencies) self.preserve = true;
                self.remove_orphans = self.commands.remove_orphans;
            },
            .build => {
                self.builds.dry = self.dry;
                try self.builds.parseReporting(arena, flags, self.diagnostic);
                if (self.builds.progress_mode) |mode| self.progress_arg = mode;
                self.selection.mode = .build;
                self.selection.targets = self.builds.names;
                self.selection.dependencies = self.builds.dependencies;
                self.dry = self.builds.dry;
            },
            .up, .plan, .start, .stop, .restart, .down => try self.lifecycle(arena, op, flags),
        }
    }

    fn progressMode(self: *const Invocation) report.Mode {
        const request = self.progress orelse .auto;
        return if (request == .auto and self.plain_auto) .plain else request;
    }

    fn setProgress(self: *Invocation, value: ?Str) !void {
        const mode = value orelse return;
        self.progress = if (mode.len == 0) .auto else if (eq(u8, mode, "none")) .quiet else std.meta.stringToEnum(report.Mode, mode) orelse return error.Usage;
    }

    // Compose v5.8.1 cmd/compose/compose.go registers progress from
    // the process environment before loading project defaults. ANSI is
    // resolved later and supports both process and project variables.
    fn displayOptions(self: *Invocation, env: std.process.Environ, ansi: ?Str, inherited: @import("../cli/help.zig").Color) !@import("../cli/help.zig").Color {
        const Color = @import("../cli/help.zig").Color;
        if (self.progress == null) try self.setProgress(env.getPosix("COMPOSE_PROGRESS"));
        // The v5.8.1 subcommand checks Changed("ansi") on its local
        // flags. In practice COMPOSE_ANSI overrides the root option.
        const requested: ?Color = if (ansi) |value|
            std.meta.stringToEnum(Color, value) orelse .auto
        else
            self.ansi orelse if (self.no_ansi) Color.never else null;
        self.plain_auto = requested == .never;
        if (self.progress == .tty and requested == .never) return error.TtyRequiresAnsi;
        if (self.progress == .plain and requested == .always) return error.PlainWithAnsi;
        if (env.getPosix("NO_COLOR")) |value| if (value.len != 0) return .never;
        return requested orelse inherited;
    }

    fn global(self: *Invocation, arena: Allocator, scanner: *Scanner) !?Str {
        while (try scanner.next()) |token| {
            const value = token.value;
            switch (token.id orelse {
                self.version = null;
                return value;
            }) {
                .progress => self.progress_arg = token.value,
                .@"dry-run" => self.dry = eq(u8, value, "true"),
                .compatibility => self.compatibility = eq(u8, value, "true"),
                .@"all-resources" => self.all_resources = eq(u8, value, "true"),
                .ansi => self.ansi = std.meta.stringToEnum(@import("../cli/help.zig").Color, value) orelse .auto,
                .@"no-ansi" => self.no_ansi = eq(u8, value, "true"),
                .profile => try self.selection.enabled.put(arena, value, .null),
                .@"env-file" => try self.env_files.append(arena, value),
                .parallel => {
                    self.parallel = try parallelLimit(value);
                },
                .file => try self.files.add(value),
                .@"project-name" => self.project = value,
                .@"project-directory" => self.project_directory = if (value.len == 0) null else value,
                .workdir => self.legacy_workdir = if (value.len == 0) null else value,
                .@"insecure-registry" => try self.insecure.append(arena, value),
                .verbose => self.verbose = eq(u8, value, "true"),
                .version => self.version = if (eq(u8, value, "true")) .pretty else null,
                else => return error.NotYetSupported,
            }
        }
        if (self.version != null) return null;
        return error.Usage;
    }

    const ConfigFlags = struct {
        services: bool = false,
        volumes: bool = false,
        networks: bool = false,
        profiles: bool = false,
        images: bool = false,
        quiet: bool = false,
        environment: bool = false,
        format: Str = "",
        variables: bool = false,
    };

    fn config(self: *Invocation, arena: Allocator, flags: Args) !void {
        var config_flags = ConfigFlags{};
        var scanner = Scanner.init(.config, flags).reportTo(self.diagnostic);
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                try self.selection.targets.put(arena, token.value, .null);
                continue;
            };
            const enabled = eq(u8, token.value, "true");
            switch (flag) {
                .@"lock-image-digests" => self.lock_digests = enabled,
                .environment => config_flags.environment = enabled,
                .variables => config_flags.variables = enabled,
                .@"no-normalize" => self.normalize_defaults = !enabled,
                .@"no-path-resolution" => self.resolve_paths = !enabled,
                .@"no-interpolate" => self.interpolate = !enabled,
                .@"resolve-image-digests" => self.resolve_digests = enabled,
                // Compose v5.8.1 renders config in dry-run mode.
                .@"dry-run" => {},
                .@"no-consistency" => self.check_consistency = !enabled,
                .@"no-env-resolution" => self.resolve_files = !enabled,
                .hash => self.hash_services = token.value,
                .quiet => config_flags.quiet = enabled,
                .output => self.output_path = token.value,
                .format => {
                    config_flags.format = token.value;
                    self.config_json = eq(u8, config_flags.format, "json");
                },
                .services => config_flags.services = enabled,
                .volumes => config_flags.volumes = enabled,
                .networks => config_flags.networks = enabled,
                .profiles => config_flags.profiles = enabled,
                .images => config_flags.images = enabled,
                else => return error.NotYetSupported,
            }
        }
        // Compose v5.8.1 cmd/compose/config.go dispatches selectors in
        // fixed priority order after parsing all their final boolean values.
        inline for (.{ "services", "volumes", "networks", "profiles", "images" }) |key| {
            if (self.output == .json and @field(config_flags, key)) self.output = @field(Output, key);
        }
        try self.finishConfig(config_flags);
    }

    fn finishConfig(self: *Invocation, flags: ConfigFlags) !void {
        if (flags.variables and self.output == .json and self.hash_services.len == 0) {
            self.variable_format = if (flags.format.len == 0) .table else std.meta.stringToEnum(@import("variable_report.zig").Format, flags.format) orelse
                return error.Usage;
            if (self.selection.targets.count() != 0) {
                std.log.warn("service filtering is not applied with --variables", .{});
            }
            self.selection.targets = .empty;
            self.output = .variables;
            return;
        }
        if (flags.variables) {
            switch (self.output) {
                .services, .networks, .volumes => self.selection.targets = .empty,
                else => {},
            }
        }
        self.config_quiet = flags.quiet;
        self.resolve_digests = self.resolve_digests or self.lock_digests;
        if (!flags.variables and flags.format.len != 0) {
            self.config_yaml = eq(u8, flags.format, "yaml");
            if (!self.config_json and !self.config_yaml) return error.Usage;
        }
        if (self.hash_services.len != 0) {
            switch (self.output) {
                .services, .networks, .volumes => {},
                else => self.output = .hash,
            }
            self.selection.targets = .empty;
        }
        try self.selectConfigTargets(flags.environment);
        if (flags.quiet and self.output == .json) self.output = .quiet;
        // Compose v5.8.1 cmd/compose/config.go loads resource lists without
        // resolving service env files.
        switch (self.output) {
            .services, .networks, .volumes => self.resolve_files = false,
            else => {},
        }
    }

    fn selectConfigTargets(self: *Invocation, environment: bool) !void {
        // Compose v5.8.1 config lists these resources before service selection.
        switch (self.output) {
            .services, .networks, .volumes => self.selection.targets = .empty,
            else => {},
        }
        // Selectors bypass digest resolution even in quiet mode.
        if (environment and self.output == .json) self.output = .environment;
        if (self.selection.targets.count() != 0 and self.rawConfig()) {
            if (self.output != .services) std.log.warn(
                "service filtering is not applied with --no-interpolate",
                .{},
            );
            self.selection.targets = .empty;
        }
        if (self.selection.targets.count() != 0) self.selection.mode = .config_target;
    }

    fn rawConfig(self: *const Invocation) bool {
        if (self.interpolate) return false;
        return switch (self.output) {
            .json, .quiet, .services => true,
            else => false,
        };
    }

    // Compose v5.8.1 cmd/compose/scale.go and pkg/compose/scale.go.
    // Select only named services and their dependencies. Never build or attach.
    fn scaleServices(self: *Invocation, arena: Allocator, flags: Args) !void {
        self.command = .up;
        self.resolve_files = true;
        self.selection.mode = .startup;
        self.builds.mode = .never;
        var scanner = Scanner.init(.scale, flags).reportTo(self.diagnostic);
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                try self.scales.set(arena, token.value);
                continue;
            };
            switch (flag) {
                .@"no-deps" => self.selection.dependencies = eq(u8, token.value, "false"),
                .@"dry-run" => self.dry = eq(u8, token.value, "true"),
                else => return error.NotYetSupported,
            }
        }
        if (self.scales.values.count() == 0) return error.Usage;
        for (self.scales.values.keys()) |name| try self.selection.targets.put(arena, name, .null);
    }

    fn lifecycleScanner(self: *const Invocation, op: plan.Command, flags: Args) Scanner {
        return Scanner.init(switch (op) {
            .plan => .plan,
            .up => if (self.watch.standalone) .watch else if (self.create_only) .create else .up,
            .down => .down,
            .start => .start,
            .stop => .stop,
            .restart => .restart,
            else => unreachable,
        }, flags);
    }

    fn lifecycle(self: *Invocation, arena: Allocator, op: plan.Command, flags: Args) !void {
        const startup = op == .up or op == .plan;
        self.selection.restart_dependents = op == .restart;
        self.selection.down_dependents = op == .down;
        self.selection.start_dependencies = op == .start;
        self.selection.mode = if (startup) .startup else .lifecycle;
        var detached = op == .plan;
        var build = false;
        var skip_build = false;
        var scanner = self.lifecycleScanner(op, flags).reportTo(self.diagnostic);
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                try self.selection.targets.put(arena, token.value, .null);
                continue;
            };
            switch (flag) {
                .progress => self.progress_arg = token.value,
                .@"dry-run" => self.dry = eq(u8, token.value, "true"),
                .format => try self.preview.setFormat(token.value),
                .offline => self.preview.offline = eq(u8, token.value, "true"),
                .@"no-color" => self.commands.no_color = eq(u8, token.value, "true"),
                .@"log-filter" => self.commands.log_filter = eq(u8, token.value, "true"),
                .@"no-log-prefix" => self.commands.prefix = eq(u8, token.value, "false"),
                .timestamps => self.commands.timestamps = eq(u8, token.value, "true"),
                .@"no-up" => self.watch.no_up = eq(u8, token.value, "true"),
                .@"no-start" => self.no_start = eq(u8, token.value, "true"),
                // Compose v5.8.1 cmd/compose/up.go installs AlwaysOkPrompt.
                // Wick's local up path has no confirmation prompts.
                .yes => {},
                .quiet, .@"quiet-build", .@"quiet-pull" => self.setQuiet(flag, token.value),
                .prune => try self.setWatchPrune(token.value),
                .timeout => try self.setStopTimeout(op, token.value),
                .volumes => self.remove_volumes = eq(u8, token.value, "true"),
                .rmi => self.remove_images = try @import("remove_images.zig").Mode.parse(token.value),
                .@"remove-orphans" => {
                    if (!startup and op != .down) return error.Usage;
                    self.remove_orphans = eq(u8, token.value, "true");
                },
                .@"abort-on-container-exit", .@"abort-on-container-failure", .@"exit-code-from", .menu => self.setForegroundOption(flag, token.value),
                .attach, .@"no-attach", .@"attach-dependencies" => try self.setAttachment(arena, flag, token.value),
                .detach => detached = eq(u8, token.value, "true"),
                .build => build = eq(u8, token.value, "true"),
                .@"no-build" => skip_build = eq(u8, token.value, "true"),
                else => try self.startupFlag(arena, op, flag, token.value),
            }
        }
        if (build and skip_build) return error.Usage;
        if (build) self.builds.mode = .force;
        if (skip_build) self.builds.mode = .never;
        try self.finishLifecycle(op, detached);
    }

    fn startupFlag(self: *Invocation, arena: Allocator, op: plan.Command, flag: ComposeFlag, value: Str) !void {
        switch (flag) {
            .scale => try self.scales.add(arena, value),
            .pull => self.commands.pull_policy = try @import("startup_pull.zig").Policy.parse(value),
            .@"renew-anon-volumes" => self.commands.renew_anonymous = eq(u8, value, "true"),
            .@"force-recreate", .@"no-recreate", .@"always-recreate-deps" => {
                self.setRecreate(flag, value);
            },
            .wait, .watch => try self.setWaitWatch(op, flag == .wait, value),
            .@"wait-timeout" => self.wait_timeout_s =
                std.fmt.parseInt(i64, value, 10) catch return error.Usage,
            .@"no-deps" => self.selection.dependencies = eq(u8, value, "false"),
            else => return error.NotYetSupported,
        }
    }

    fn setQuiet(self: *Invocation, flag: ComposeFlag, value: Str) void {
        const enabled = eq(u8, value, "true");
        switch (flag) {
            .quiet => self.watch.quiet = enabled,
            .@"quiet-build" => self.builds.quiet = enabled,
            .@"quiet-pull" => self.commands.quiet_pull = enabled,
            else => unreachable,
        }
    }

    fn setWatchPrune(self: *Invocation, value: Str) !void {
        if (eq(u8, value, "true")) {
            self.watch.prune = true;
        } else if (eq(u8, value, "false")) {
            self.watch.prune = false;
        } else return error.Usage;
    }

    fn setForegroundOption(self: *Invocation, flag: ComposeFlag, value: Str) void {
        const enabled = eq(u8, value, "true");
        switch (flag) {
            .@"abort-on-container-exit" => self.abort_on_exit = enabled,
            .@"abort-on-container-failure" => self.abort_on_failure = enabled,
            .@"exit-code-from" => self.exit_code_from = value,
            .menu => self.menu = enabled,
            else => unreachable,
        }
    }

    fn setRecreate(self: *Invocation, flag: ComposeFlag, value: Str) void {
        const enabled = eq(u8, value, "true");
        switch (flag) {
            .@"always-recreate-deps" => self.force_dependencies = enabled,
            .@"force-recreate" => self.force = enabled,
            .@"no-recreate" => self.preserve = enabled,
            else => unreachable,
        }
    }

    fn setStopTimeout(self: *Invocation, op: plan.Command, value: Str) !void {
        if (op == .start or self.timeout_s != null) return error.Usage;
        self.timeout_s = try @import("lifecycle.zig").seconds(value);
    }

    fn setWaitWatch(self: *Invocation, op: plan.Command, wait: bool, value: Str) !void {
        if (op == .start and wait) {
            self.wait_ready = eq(u8, value, "true");
            return;
        }
        if (op != .up or self.watch.standalone) return error.Usage;
        if (wait) self.wait_ready = eq(u8, value, "true") else self.watch.enabled = eq(u8, value, "true");
    }

    fn setAttachment(self: *Invocation, arena: Allocator, flag: @import("../compat/compose/flags.zig").Flag, value: Str) !void {
        switch (flag) {
            .attach => try self.attach.put(arena, value, .null),
            .@"no-attach" => try self.no_attach.put(arena, value, .null),
            .@"attach-dependencies" => self.attach_dependencies = eq(u8, value, "true"),
            else => unreachable,
        }
    }

    fn finishLifecycle(self: *Invocation, op: plan.Command, detached: bool) !void {
        if (self.attach.count() != 0 and self.attach_dependencies) return error.Usage;
        if (self.attach.count() != 0 or self.attach_dependencies) {
            if (detached or self.wait_ready) return error.Usage;
        }
        if ((self.force or self.force_dependencies) and self.preserve) return error.Usage;
        if (self.exit_code_from.len != 0 and !self.abort_on_failure) self.abort_on_exit = true;
        if (self.abort_on_exit and self.abort_on_failure) return error.Usage;
        if (self.abort_on_exit or self.abort_on_failure) {
            if (detached or self.wait_ready) return error.Usage;
        }
        if (self.watch.enabled) {
            if (detached or self.wait_ready) return error.Usage;
            if (self.watch.standalone and self.builds.mode == .auto) self.builds.mode = .force;
        }
        // Compose v5.8.1 cmd/compose/up.go returns backend.Create before
        // starting the watch, readiness or attachment loops.
        if (self.no_start) {
            self.watch.enabled = false;
            self.wait_ready = false;
            return;
        }
        self.foreground = op == .up and !self.watch.standalone and !detached and !self.wait_ready and !self.dry;
    }
};

fn validateForegroundServices(options: *const Invocation, selection: *const @import("profiles.zig").Selection) !void {
    // Compose v5.8.1 cmd/compose/up.go attachedServices validates against
    // the selected project, including runtime dependencies, before startup.
    for (options.attach.keys()) |service| {
        if (!selection.runtime.contains(service)) return error.UnknownService;
    }
    if (options.exit_code_from.len != 0) {
        if (!selection.runtime.contains(options.exit_code_from)) return error.UnknownService;
    }
}

// Compose v5.8.1 cmd/compose/up.go resolves the menu only for interactive up.
fn menuEnabled(options: *const Invocation, vars: *const @import("Variables.zig"), environ: std.process.Environ) bool {
    if (options.command != .up or options.watch.standalone or options.dry) return false;
    if (!options.foreground and !options.watch.enabled) return false;
    if (options.commands.log_filter) return false;
    if (options.progressMode() == .plain or options.progress == .json) return false;
    const terminal = @import("../cli/help.zig").isTerminal;
    if (!terminal(environ, 0) or !terminal(environ, 1)) return false;
    if (options.progress != .quiet and !terminal(environ, 2)) return false;
    return options.menu orelse if (vars.lookup("COMPOSE_MENU")) |value|
        menuEnvironment(value)
    else
        true;
}

// Compose v5.8.1 pkg/utils/stringutils.go accepts Go ParseBool true
// spellings and y, after trimming whitespace and folding case.
fn menuEnvironment(value: Str) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\x0b\x0c");
    for ([_]Str{ "1", "t", "true", "y" }) |enabled| {
        if (std.ascii.eqlIgnoreCase(trimmed, enabled)) return true;
    }
    return false;
}

fn validateExecutionMode(options: *const Invocation) !void {
    if (options.command == .wait and options.dry) return error.WaitInDryRun;
    if (options.command == .logs and options.commands.log_index > 0 and options.commands.log_service_count != 1)
        return error.Usage;
    if (!options.commands.log_filter) return;
    if (!options.foreground and !options.commands.follow) return error.LiveLogStreamRequired;
    if (options.progress == .json or options.progress == .plain or options.progress == .quiet)
        return error.InteractiveProgressRequired;
    if (!@import("LogFilter.zig").available()) return error.InteractiveTerminalRequired;
}

fn runWithoutProject(arena: std.mem.Allocator, host: Str, options: *const Invocation, environ: std.process.Environ, colors: @import("../cli/help.zig").Color, out: *std.Io.Writer) !bool {
    if (options.plugin_hooks) return true;
    if (options.convert) |convert| if (convert.dry orelse options.dry) return error.UnsupportedDryRun;
    if (options.bridge) |bridge| {
        try bridge.run(arena, environ, host, options.dry, out);
        return true;
    }
    if (options.generation) |generation| {
        try generation.run(arena, environ, host, out);
        return true;
    }
    if (options.listing) |listing| {
        if (listing.all_projects and options.project != null) return error.AllProjectsWithProjectName;
        const name = options.project orelse environ.getPosix("COMPOSE_PROJECT_NAME") orelse "";
        if (listing.projects or listing.all_projects or (listing.stats and name.len != 0)) {
            try listing.run(arena, environ, host, name, out);
            return true;
        }
    }
    if (options.alpha) {
        try out.writeAll("Usage: wick compose alpha COMMAND [OPTIONS]\n  generate   Generate Compose from containers\n  viz        Draw a dependency graph\n");
        return true;
    }
    if (options.version) |format| {
        try @import("version.zig").write(out, format);
        return true;
    }
    const pull = options.pull orelse return false;
    pull.warnDeprecated();
    if (!pull.preview) return false;
    const mode = if (pull.quiet) report.Mode.quiet else options.progressMode();
    try @import("../progress/preview.zig").run(mode, environ, colors);
    return true;
}

fn applyNaming(arena: std.mem.Allocator, options: *const Invocation, vars: *const @import("Variables.zig"), project: *std.json.ObjectMap) !void {
    // Compose v5.8.1 cmd/compose/compose.go. Keep execution metadata out of rendered config.
    if (options.command != null or options.viz != null or options.output == .images) {
        if (options.compatibility or menuEnvironment(vars.lookup("COMPOSE_COMPATIBILITY") orelse ""))
            try project.put(arena, model.compatibility_key, .{ .bool = true });
    }
}

fn projectEnvironment(options: *Invocation, vars: *@import("Variables.zig"), explicit: bool, dir: Str, absolute: Str, environ: std.process.Environ, inherited_color: @import("../cli/help.zig").Color) !@import("../cli/help.zig").Color {
    if (explicit) {
        try @import("dotenv.zig").project(vars, absolute, options.env_files.items);
    } else if (options.project_directory == null and !eq(u8, dir, ".") and options.env_files.items.len == 0) {
        try @import("dotenv.zig").secondary(vars, absolute);
    }
    return options.displayOptions(environ, vars.lookup("COMPOSE_ANSI"), inherited_color);
}

pub fn run(
    arena: std.mem.Allocator,
    args: []const [:0]const u8,
    host: Str,
    environ: std.process.Environ,
    out: *std.Io.Writer,
    code: *u8,
    inherited_color: @import("../cli/help.zig").Color,
    diagnostic: *Diagnostic,
) !void {
    var options = Invocation{ .diagnostic = diagnostic };
    try options.parse(arena, args);
    var colors = try options.displayOptions(environ, environ.getPosix("COMPOSE_ANSI"), inherited_color);
    try validateExecutionMode(&options);
    if (try runWithoutProject(arena, host, &options, environ, colors, out)) return;
    const run_volumes = try options.resolveRunVolumes(arena, environ);
    const selection = &options.selection;
    const builds = &options.builds;
    var vars = @import("Variables.zig"){ .arena = arena, .host = environ };
    vars.interpolate = options.interpolate;
    try vars.resolveWorkingDirectory();
    const explicit = options.files.count != 0;
    try options.discover(&vars);
    const inputs = try options.files.read(arena, diagnostic);
    if (options.cat) |page| {
        return @import("cat.zig").show(arena, environ, colors, page, inputs[0], out);
    }
    const dir = options.project_directory orelse options.files.baseDirectory();
    const absolute = c.realpath((try arena.dupeSentinel(u8, dir, 0)).ptr, null) orelse
        return error.ProjectDirectory;
    defer c.free(absolute);
    colors = try projectEnvironment(&options, &vars, explicit, dir, std.mem.span(absolute), environ, inherited_color);
    const parallel = options.parallel orelse if (vars.lookup("COMPOSE_PARALLEL_LIMIT")) |value|
        try parallelLimit(value)
    else
        wire.parallel_default;
    try selection.environment(arena, vars.lookup("COMPOSE_PROFILES") orelse "");
    try options.resolveOrphans(&vars);
    var existing = @import("existing.zig"){ .host = host };
    var result = try loadModel(&options, &vars, &existing, inputs, std.mem.span(absolute), run_volumes);
    if (options.listing) |listing| return listing.run(arena, environ, host, result.object.get("name").?.string, out);
    try applyNaming(arena, &options, &vars, &result.object);
    if (options.publication) |pub_opts| return pub_opts.run(arena, result, environ, inputs, options.files.paths[0..options.files.count], options.insecure.items, options.dry);
    if (options.convert) |convert| return convert.run(arena, result, std.mem.span(absolute), environ, host, out);
    if (options.viz) |viz| return viz.write(arena, result.object, out);
    if (options.output == .variables) return renderConfig(arena, &options, &vars, &result, out);
    try validateForegroundServices(&options, selection);
    try describeProject(arena, &options, parallel);
    const progress_name = if (options.rawConfig()) vars.project_name.? else result.object.get("name").?.string;
    const live = beginProgress(&options, progress_name, environ, colors);
    defer if (live) report.finish();
    if (options.pull) |pull| {
        const width = @import("pulls.zig").limit(parallel, selection.targets.count() != 0);
        return pull.run(arena, result.object.get("services").?.object, environ, width, out);
    }
    if (options.command) |op| {
        try options.resolveEnvironment(&vars, op);
        builds.directory = std.mem.span(absolute);
        builds.default_platform = vars.lookup("DOCKER_DEFAULT_PLATFORM") orelse "";
        // builder/buildx.zig starts the bundled NAT worker only without an endpoint override.
        builds.managed_gateway = environ.getPosix("BUILDKIT_HOST") == null;
        const execute = @import("execute.zig");
        options.preview.color = !options.commands.no_color and @import("../cli/help.zig").useColor(colors, environ, 1);
        options.preview.terminal = options.preview.color or @import("../cli/help.zig").isTerminal(environ, 1);
        const execution = execute.Options{
            .preview = options.preview,
            .diagnostic = diagnostic,
            .commands = options.commands,
            .remove_volumes = options.remove_volumes,
            .remove_images = options.remove_images,
            .code = code,
            .existing_snapshot = existing.snapshot,
            .host = if (inputs.len == 0) existing.host else if (environ.getPosix("DOCKER_HOST") == null and !options.offline())
                try @import("../runtime/local.zig").manage(arena, environ, .start)
            else
                host,
            .environ = environ,
            .builds = builds.*,
            .policy = options.recreatePolicy(),
            .source_paths = options.files.paths[0..options.files.count],
            .wait_ready = options.wait_ready,
            .wait_timeout_s = @intCast(@max(0, options.wait_timeout_s)),
            .foreground = options.foreground,
            .no_start = options.no_start,
            .menu = menuEnabled(&options, &vars, environ),
            .attach = options.attach,
            .no_attach = options.no_attach,
            .attach_dependencies = options.attach_dependencies,
            .abort = if (options.abort_on_exit) .exit else if (options.abort_on_failure)
                .failure
            else
                .none,
            .exit_code_from = options.exit_code_from,
            .timeout_s = options.timeout_s,
            .selection = selection,
            .scales = options.scales,
            .parallel = parallel,
            .command = op,
            .dry = options.dry or op == .plan,
        };
        if (options.watch.enabled) {
            return @import("watch.zig").run(arena, result.object, execution, options.watch);
        }
        return execute.run(arena, result.object, execution, out);
    }
    return outputConfig(arena, &options, &vars, &result, environ, out);
}

fn loadModel(options: *Invocation, vars: *@import("Variables.zig"), existing: *@import("existing.zig"), inputs: []const Str, directory: Str, run_volumes: ?@import("resources.zig").RunVolumes) !std.json.Value {
    const arena = vars.arena;
    const selection = &options.selection;
    if (inputs.len == 0) {
        const name = options.project orelse vars.lookup("COMPOSE_PROJECT_NAME") orelse return error.ProjectNotFound;
        vars.project_name = name;
        if (options.listing != null) {
            try model.validateProjectName(name);
            var project: std.json.ObjectMap = .empty;
            try project.put(arena, "name", .{ .string = name });
            return .{ .object = project };
        }
        options.commands.fileless = true;
        // rm -s needs the same stored dependency edges as stop.
        const op = if (options.command == .rm and options.commands.control.stop) .stop else options.command.?;
        return existing.load(arena, vars.host.?, op, name, selection);
    }
    if (options.listing) |listing| {
        // cmd/compose/volumes.go accepts stale service names in label mode.
        if (!listing.stats and (options.project != null or vars.lookup("COMPOSE_PROJECT_NAME") == null)) {
            selection.targets = listing.services;
            selection.patterns = .filter;
        }
    }
    return model.normalizeFiles(arena, inputs, .{
        .scope = options.scope(),
        .starting_existing = options.command == .start,
        .run_job = options.command == .run,
        .publication_files = if (options.publication) |*pub_opts| &pub_opts.files else null,
        .selection = selection,
        .variables = vars,
        .list_variables = options.output == .variables,
        .variable_names = !options.normalize_defaults,
        .resolve_labels = (options.command == null and options.pull == null) or selection.mode == .startup,
        .resolve_files = options.resolve_files,
        .check_consistency = options.check_consistency,
        .resolve_paths = options.resolve_paths,
        .raw_config = options.rawConfig(),
        .normalize_defaults = options.normalize_defaults,
        .all_resources = options.all_resources and options.command == null and options.pull == null,
        .fallback = std.fs.path.basename(directory),
        .directory = directory,
        .override = options.project,
        .diagnostic = &options.diagnostic.?.location,
        .run_volumes = run_volumes,
    });
}

fn outputConfig(
    arena: Allocator,
    options: *const Invocation,
    vars: *@import("Variables.zig"),
    result: *std.json.Value,
    environ: std.process.Environ,
    out: *std.Io.Writer,
) !void {
    if (options.resolve_digests and (options.output == .json or options.output == .quiet)) {
        const digests = @import("lock_images.zig");
        try digests.resolveProject(arena, result.*, environ, options.rawConfig());
        if (options.lock_digests) {
            digests.warnHooks(result.*);
            return digests.renderLock(arena, result.*, .{
                .json = options.config_json,
                .interpolate = options.interpolate,
                .quiet = options.config_quiet,
                .path = options.output_path,
            }, out);
        }
    }
    return renderConfig(arena, options, vars, result, out);
}

fn renderConfig(
    arena: Allocator,
    options: *const Invocation,
    vars: *@import("Variables.zig"),
    result: *std.json.Value,
    out: *std.Io.Writer,
) !void {
    // Compose v5.8.1 cmd/compose/config.go prints selectors in quiet mode.
    if (options.config_quiet and options.output == .environment) return;
    const selection = &options.selection;
    switch (options.output) {
        .profiles => for (selection.declared.keys()) |key| try out.print("{s}\n", .{key}),
        .json => {
            try vars.transform(result, true);
            // Raw models retain JSON rendering to preserve explicit values.
            const yaml = options.interpolate and
                (options.config_yaml or (options.resolve_digests and !options.config_json));
            try writeConfig(arena, result.*, options.output_path, yaml, out);
        },
        .volumes, .networks => {
            const resources = result.object.get(@tagName(options.output)) orelse return;
            for (resources.object.keys()) |key| try out.print("{s}\n", .{key});
        },
        .services, .images => {
            const services = (result.object.get("services") orelse return).object;
            for (services.keys()) |key| {
                const service = services.get(key).?.object;
                if (options.output == .images and service.contains("provider") and !service.contains("image") and !service.contains("build")) continue;
                const text = if (options.output == .images)
                    try model.imageName(arena, result.object, key)
                else
                    key;
                try out.print("{s}\n", .{text});
                if (options.output != .images) continue;
                const hooks = services.get(key).?.object.get("pre_start") orelse continue;
                for (hooks.array.items) |hook| {
                    const image = hook.object.get("image") orelse continue;
                    if (!eq(u8, image.string, text)) try out.print("{s}\n", .{image.string});
                }
            }
            if (options.output == .images) {
                if (result.object.get("jobs")) |jobs| {
                    for (jobs.object.keys(), jobs.object.values()) |key, job| {
                        const image = try model.entryImageName(arena, result.object, key, job.object);
                        try out.print("{s}\n", .{image});
                    }
                }
            }
        },
        .hash => try @import("config_hash.zig").render(
            arena,
            result.object.get("services").?.object,
            options.hash_services,
            out,
        ),
        .environment => try vars.writeEnvironment(out),
        .quiet => {},
        .variables => try @import("variable_report.zig").render(
            arena,
            result.*,
            options.variable_format,
            out,
        ),
    }
}

// Compose v5.8.1 cmd/compose/config.go writes only rendered projects to
// the output path. Selectors and validation bypass this destination.
pub fn writeConfig(arena: Allocator, result: std.json.Value, path: Str, yaml: bool, out: *std.Io.Writer) !void {
    var file_output: std.Io.Writer.Allocating = .init(arena);
    const writer = if (path.len == 0) out else &file_output.writer;
    if (yaml) {
        try @import("config_yaml.zig").write(result, writer);
    } else {
        try std.json.Stringify.value(result, .{ .whitespace = .indent_2 }, writer);
        try writer.writeByte('\n');
    }
    if (path.len == 0) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = file_output.written(),
        .flags = .{ .permissions = .fromMode(0o644) },
    });
}

// Docker Compose 5.8.1 default file order. Explicit paths suppress discovery.
const Files = struct {
    paths: [@import("merge.zig").files_max][:0]const u8 = undefined,
    count: usize = 0,
    stdin: bool = false,

    fn add(self: *Files, path: [:0]const u8) !void {
        if (self.count == self.paths.len) return error.TooManyFiles;
        if (path.len == 0) return error.Usage;
        if (eq(u8, path, "-")) {
            if (self.stdin) return error.DuplicateStdin;
            self.stdin = true;
        }
        self.paths[self.count] = path;
        self.count += 1;
    }

    // Compose v5.8.1 cmd/compose/compose.go ProjectOptions. Explicit -f and
    // --env-file paths remain relative to the caller, even with --workdir.
    fn candidate(arena: Allocator, directory: ?Str, name: [:0]const u8) ![:0]const u8 {
        const base = directory orelse return name;
        return arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ base, name }), 0);
    }

    // compose-go v2.17.0 cli/options.go WithConfigFileEnv.
    fn environment(self: *Files, vars: *const @import("Variables.zig")) !void {
        const paths = vars.lookup("COMPOSE_FILE") orelse return;
        const separator = vars.lookup("COMPOSE_PATH_SEPARATOR") orelse ":";
        var items = std.mem.splitSequence(u8, paths, if (separator.len == 0) ":" else separator);
        while (items.next()) |path| {
            if (std.mem.findScalar(u8, path, 0) != null) return error.Usage;
            try self.add(try vars.arena.dupeSentinel(u8, path, 0));
        }
    }

    // A dangling symlink or inaccessible file must not enable fileless actions.
    fn present(path: [:0]const u8) !bool {
        var st: std.c.Stat = std.mem.zeroes(std.c.Stat);
        if (std.c.fstatat(std.c.AT.FDCWD, path.ptr, &st, std.c.AT.SYMLINK_NOFOLLOW) == 0) {
            if (std.c.fstatat(std.c.AT.FDCWD, path.ptr, &st, 0) != 0 or !std.c.S.ISREG(st.mode))
                return error.OpenProject;
            return true;
        }
        if (std.c.errno(-1) == .NOENT) return false;
        return error.ProjectDirectory;
    }

    fn discover(self: *Files, arena: Allocator, directory: ?Str, include_override: bool) !void {
        // compose-go v2.17.0 cli/options.go WithDefaultConfigPath. Stop at
        // the nearest base, even if an override exists closer to the caller.
        if (try self.discoverAt(arena, directory, include_override)) return;
        const start = try arena.dupeSentinel(u8, directory orelse ".", 0);
        const absolute = c.realpath(start.ptr, null) orelse return error.ProjectDirectory;
        defer c.free(absolute);
        var current: Str = std.mem.span(absolute);
        while (std.fs.path.dirname(current)) |parent| {
            if (parent.len >= current.len) break;
            if (try self.discoverAt(arena, parent, include_override)) return;
            current = parent;
        }
        return error.ProjectNotFound;
    }

    fn discoverAt(self: *Files, arena: Allocator, directory: ?Str, include_override: bool) !bool {
        const bases = [_][:0]const u8{
            "compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml",
        };
        const overrides = [_][:0]const u8{
            "compose.override.yml",        "compose.override.yaml",
            "docker-compose.override.yml", "docker-compose.override.yaml",
        };
        for (bases) |name| {
            const path = try candidate(arena, directory, name);
            if (!try present(path)) continue;
            try self.add(path);
            break;
        } else return false;
        if (!include_override) return true;
        for (overrides) |name| {
            const path = try candidate(arena, directory, name);
            if (!try present(path)) continue;
            try self.add(path);
            break;
        }
        return true;
    }

    fn baseDirectory(self: *const Files) Str {
        if (self.count == 0) return ".";
        return std.fs.path.dirname(self.paths[0]) orelse ".";
    }

    fn read(self: *const Files, arena: std.mem.Allocator, diagnostic: *Diagnostic) ![]const Str {
        const bytes = try arena.alloc(u8, @import("parse.zig").bytes_max + 1);
        const inputs = try arena.alloc(Str, self.count);
        var len: usize = 0;
        for (self.paths[0..self.count], inputs) |path, *input| {
            errdefer diagnostic.file = path;
            const stdin = eq(u8, path, "-");
            const fd = if (stdin) 0 else c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
            if (fd < 0) return error.OpenProject;
            defer if (!stdin) {
                _ = c.close(fd);
            };
            const start = len;
            while (len < bytes.len) {
                const n = c.read(fd, bytes[len..].ptr, bytes.len - len);
                if (n < 0) return error.ReadProject;
                if (n == 0) break;
                len += @intCast(n);
            }
            if (len == bytes.len) return error.ProjectTooLarge;
            input.* = bytes[start..len];
        }
        return inputs;
    }
};

test "file count and stdin ownership are bounded before reading" {
    const t = std.testing;
    var files = Files{};
    try files.add("-");
    try t.expectError(error.DuplicateStdin, files.add("-"));
    try t.expectError(error.Usage, files.add(""));
    for (1..files.paths.len) |_| try files.add("extra.yaml");
    try t.expectError(error.TooManyFiles, files.add("overflow.yaml"));
}

test "compose preserves file order and parses startup flags around service names" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var cmd: Invocation = .{};
    try cmd.parse(storage.allocator(), &.{
        "--file=a.yml", "-f",        "b.yml",            "--project-name=demo", "--env-file=.env",
        "--profile",    "dev",       "--parallel=3",     "up",                  "api",
        "--dry-run",    "-t",        "2",                "--scale",             "api=2",
        "-d",           "--no-deps", "--force-recreate", "--no-build",
    });
    try t.expect(cmd.command == .up and cmd.dry and cmd.force);
    try t.expectEqual(2, cmd.files.count);
    try t.expectEqualStrings("a.yml", cmd.files.paths[0]);
    try t.expectEqualStrings("b.yml", cmd.files.paths[1]);
    try t.expectEqualStrings("demo", cmd.project.?);
    try t.expectEqualStrings(".env", cmd.env_files.items[0]);
    try t.expect(cmd.selection.enabled.contains("dev"));
    try t.expect(cmd.selection.targets.contains("api"));
    try t.expect(!cmd.selection.dependencies and cmd.builds.mode == .never);
    try t.expectEqual(3, cmd.parallel.?);
    try t.expectEqual(2, cmd.timeout_s.?);
    try t.expectEqual(2, cmd.scales.values.get("api").?.integer);
}

test "compose exec leaves option-like guest arguments untouched" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var cmd: Invocation = .{};
    const argv: Args = &.{ "exec", "-T", "api", "echo", "--dry-run", "--timeout=30", "--profile" };
    try cmd.parse(storage.allocator(), argv);
    try t.expect(!cmd.dry and cmd.timeout_s == null);
    try t.expectEqual(argv.len - 3, cmd.commands.argv.len);
    for (argv[3..], cmd.commands.argv) |expected, actual| try t.expectEqualStrings(expected, actual);
}

test "compose rejects incomplete or conflicting flags before project discovery" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    for ([_]Args{
        &.{"--file"},
        &.{ "up", "--progress=invalid" },
        &.{ "build", "--progress" },
        &.{ "config", "--format" },
        &.{ "config", "--dry-run=invalid" },
        &.{ "start", "-t", "1" },
        &.{ "stop", "--remove-orphans" },
        &.{ "up", "-d", "--build", "--no-build" },
        &.{ "up", "-d", "--scale" },
        &.{ "stop", "-t", "1", "--timeout=2" },
    }) |args| {
        var cmd: Invocation = .{};
        try t.expectError(error.Usage, cmd.parse(storage.allocator(), args));
    }
}

test "plain compose up follows selected services while wait and detach return" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    for ([_]Args{ &.{"up"}, &.{ "up", "api" }, &.{ "up", "-d" }, &.{ "up", "--wait" }, &.{ "up", "--dry-run" }, &.{ "up", "--watch" } }, 0..) |args, i| {
        var cmd: Invocation = .{};
        try cmd.parse(storage.allocator(), args);
        try std.testing.expectEqual(i < 2 or i == 5, cmd.foreground);
    }
}

fn beginProgress(options: *Invocation, project: Str, environ: std.process.Environ, requested_color: @import("../cli/help.zig").Color) bool {
    const builds = &options.builds;
    const command = options.command;
    const colors = if (options.commands.no_color) @import("../cli/help.zig").Color.never else requested_color;
    if (options.foreground or command == .logs)
        options.commands.log_styles = report.logStyles(options.progressMode(), environ, colors);
    if (options.watch.enabled and !options.dry) {
        report.begin(if (options.watch.quiet) .quiet else .plain, project, environ, colors);
        return true;
    }
    const live = if (options.pull) |p| !p.dry else if (command) |op| switch (op) {
        .up, .start, .stop, .down, .restart, .build => !options.dry and !builds.print,
        .logs => options.progress == .json,
        .run => !options.dry and (options.commands.quiet or options.progress != null),
        else => false,
    } else false;
    if (live) {
        // Compose v5.8.1 cmd/compose/run.go PreRunE selects quiet display.
        // Container stdout, stderr and detached IDs bypass the progress reporter.
        const quiet = if (options.pull) |p| p.quiet else options.commands.quiet or (command == .build and builds.quiet);
        const mode = if (quiet) report.Mode.quiet else options.progressMode();
        if (mode == .quiet) builds.quiet = true;
        report.begin(mode, project, environ, colors);
    }
    return live;
}

test "generated Compose flags preserve service and guest boundaries" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var cmd: Invocation = .{};
    try cmd.parse(storage.allocator(), &.{ "exec", "-TeA=1", "--env=B=2", "-w/tmp", "api", "echo", "-T", "--privileged" });
    try t.expect(cmd.commands.no_tty);
    try t.expectEqualStrings("/tmp", cmd.commands.directory);
    try t.expectEqualStrings("A=1", cmd.commands.env.items[0]);
    try t.expectEqualStrings("B=2", cmd.commands.env.items[1]);
    try t.expectEqualStrings("--privileged", cmd.commands.argv[2]);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "run", "--rm", "--no-tty", "--", "api", "--", "--no-deps" });
    try t.expect(cmd.commands.no_tty and cmd.selection.dependencies);
    try t.expectEqualStrings("--", cmd.commands.argv[0]);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "api", "-dt3" });
    try t.expect(!cmd.foreground and cmd.timeout_s == 3);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "down", "--timeout=4", "api", "--remove-orphans" });
    try t.expect(cmd.remove_orphans.? and cmd.timeout_s == 4);
    try t.expect(!cmd.remove_volumes);
    for ([_][:0]const u8{ "-v", "--volumes", "--volume" }) |flag| {
        cmd = .{};
        try cmd.parse(storage.allocator(), &.{ "down", flag });
        try t.expect(cmd.remove_volumes);
    }
}

test "Compose restart no-deps retains explicit lifecycle selection and ordering" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const yaml =
        \\services:
        \\  web: {depends_on: [app]}
        \\  app: {depends_on: [db]}
        \\  db: {}
    ;
    for ([_]Args{
        &.{ "restart", "--no-deps", "app", "-t0" },
        &.{ "restart", "app", "--no-deps=true", "--timeout=0" },
        &.{ "restart", "--no-deps", "--no-deps=false", "app", "-t0" },
    }, 0..) |args, index| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try t.expectEqual(index == 2, cmd.selection.dependencies);
        try t.expectEqual(@as(?u8, 0), cmd.timeout_s);
        const project = try model.normalize(arena, yaml, .{
            .fallback = "demo",
            .selection = &cmd.selection,
            .scope = cmd.scope(),
        });
        const services = project.object.get("services").?.object;
        try t.expectEqual(1, services.count());
        try t.expect(services.contains("app"));
        try t.expect(!services.get("app").?.object.contains("depends_on"));
    }
    for ([_]Args{
        &.{ "restart", "--no-deps", "app", "db", "web" },
        &.{ "restart", "--no-deps" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        const project = try model.normalize(arena, yaml, .{
            .fallback = "demo",
            .selection = &cmd.selection,
            .scope = cmd.scope(),
        });
        const services = project.object.get("services").?.object;
        try t.expectEqual(3, services.count());
        const order = try model.order(services);
        try t.expectEqualStrings("db", services.keys()[order[0]]);
        try t.expectEqualStrings("app", services.keys()[order[1]]);
        try t.expectEqualStrings("web", services.keys()[order[2]]);
    }
    var cmd: Invocation = .{};
    try t.expectError(error.Usage, cmd.parse(arena, &.{ "restart", "--no-deps=maybe" }));
}

test "Compose detached run accepts both spellings and preserves guest arguments" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_]Args{
        &.{ "run", "--detach", "api" },
        &.{ "run", "-d", "api" },
        &.{ "run", "--detach=true", "api" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try t.expect(cmd.commands.detach);
        try t.expect(!cmd.commands.remove);
    }
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "run", "-d", "--rm", "api", "echo", "--detach" });
    try t.expect(cmd.commands.detach and cmd.commands.remove);
    try t.expectEqualStrings("--detach", cmd.commands.argv[1]);
    cmd = .{};
    try cmd.parse(arena, &.{ "run", "-d", "--detach=false", "--rm", "api" });
    try t.expect(!cmd.commands.detach and cmd.commands.remove);
    cmd = .{};
    try cmd.parse(arena, &.{ "run", "--detach=false", "api" });
    try t.expect(!cmd.commands.detach and !cmd.commands.remove);
}

test "Compose run dry-run follows inherited and local flag values before the service" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_]Args{
        &.{ "--dry-run", "run", "api", "echo", "--dry-run=false" },
        &.{ "run", "--dry-run", "api", "echo", "--dry-run=false" },
        &.{ "--dry-run=false", "run", "--dry-run=true", "api", "echo", "--dry-run=false" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try t.expect(cmd.dry);
        try t.expectEqualStrings("--dry-run=false", cmd.commands.argv[1]);
    }
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "--dry-run", "run", "--dry-run=false", "--rm", "api" });
    try t.expect(!cmd.dry);
    cmd = .{};
    try cmd.parse(arena, &.{ "run", "--dry-run=false", "api" });
    try t.expect(!cmd.dry);
    cmd = .{};
    try t.expectError(error.Usage, cmd.parse(arena, &.{ "run", "--dry-run=invalid", "api" }));
    cmd = .{};
    try cmd.parse(arena, &.{ "run", "api", "--dry-run" });
    try t.expectEqualStrings("--dry-run", cmd.commands.argv[0]);
}

test "Compose up create-only and attach dry-run respect repeated booleans" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_]Args{
        &.{ "up", "-y", "--no-start", "--wait" },
        &.{ "up", "--yes=false", "--watch", "--no-start=true" },
        &.{ "up", "--no-start=false", "--no-start", "--yes" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try t.expect(cmd.no_start and !cmd.foreground and !cmd.wait_ready and !cmd.watch.enabled);
    }
    var normal: Invocation = .{};
    try normal.parse(arena, &.{ "up", "--no-start", "--no-start=false", "-y" });
    try t.expect(normal.foreground and !normal.no_start);
    var attach: Invocation = .{};
    try attach.parse(arena, &.{ "--dry-run", "attach", "web", "--dry-run=false" });
    try t.expect(!attach.dry and !attach.commands.dry);
    for ([_]Args{
        &.{ "up", "--no-start=bad" },
        &.{ "up", "--yes=bad" },
        &.{ "attach", "--dry-run=bad", "web" },
    }) |args| {
        var cmd: Invocation = .{};
        try t.expectError(error.Usage, cmd.parse(arena, args));
    }
}

test "Compose pflag boolean spellings stop at guest arguments" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cmd: Invocation = .{};
    try cmd.parse(a, &.{ "run", "-d=F", "--rm=1", "--no-deps=True", "--interactive=0", "api", "--rm=F" });
    try t.expect(!cmd.commands.detach and cmd.commands.remove and !cmd.selection.dependencies);
    try t.expect(!cmd.commands.interactive);
    try t.expectEqualStrings("--rm=F", cmd.commands.argv[0]);
    cmd = .{};
    try t.expectError(error.Usage, cmd.parse(a, &.{ "config", "--services=TrUE" }));
}

test "Compose command booleans override inherited and repeated values" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cmd: Invocation = .{};
    try cmd.parse(a, &.{
        "--dry-run",     "build",        "--dry-run=false",     "--no-cache",                "--no-cache=false",
        "--pull",        "--pull=false", "--with-dependencies", "--with-dependencies=false", "--print",
        "--print=false",
    });
    try t.expect(!cmd.dry and !cmd.builds.no_cache and !cmd.builds.print);
    try t.expect(!cmd.builds.pull and !cmd.selection.dependencies);
    cmd = .{};
    try cmd.parse(a, &.{
        "--dry-run",          "pull",                     "--dry-run=false",              "--include-deps", "--include-deps=false",
        "--ignore-buildable", "--ignore-buildable=false", "--ignore-pull-failures=false",
    });
    try t.expect(!cmd.pull.?.dry and !cmd.pull.?.skip_build and !cmd.pull.?.ignore_errors);
    try t.expect(!cmd.selection.dependencies);
    cmd = .{};
    try cmd.parse(a, &.{ "version", "--short", "--short=false", "--format=json" });
    try t.expect(cmd.version == .json);
    for ([_]Args{
        &.{ "pause", "web" },                &.{ "kill", "web" },       &.{ "rm", "web" },
        &.{ "commit", "web", "example:v1" }, &.{ "cp", "web:/a", "b" }, &.{ "export", "web" },
    }) |args| {
        cmd = .{};
        try cmd.parse(a, try std.mem.concat(a, [:0]const u8, &.{ &.{"--dry-run"}, args, &.{"--dry-run=false"} }));
        try t.expect(!cmd.dry);
    }
}

test "Compose lifecycle applies the last boolean before checking conflicts" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const t = std.testing;
    var cmd: Invocation = .{};
    try cmd.parse(a, &.{
        "up",              "-d",                         "-d",               "--detach=false",     "--wait",                 "--wait=false",
        "--watch",         "--watch=false",              "--timestamps",     "--timestamps=false", "--no-color=false",       "--no-log-prefix=false",
        "--no-deps=false", "--renew-anon-volumes=false", "--force-recreate", "--no-recreate",      "--force-recreate=false", "--build",
        "--no-build",      "--build=false",
    });
    try t.expect(cmd.foreground and !cmd.watch.enabled and !cmd.wait_ready);
    try t.expect(cmd.commands.prefix and !cmd.commands.no_color and !cmd.commands.timestamps);
    try t.expect(cmd.selection.dependencies and !cmd.commands.renew_anonymous);
    try t.expect(!cmd.force and cmd.preserve and cmd.builds.mode == .never);
    cmd = .{};
    try cmd.parse(a, &.{ "--dry-run", "down", "--dry-run=false", "-v", "--volumes=false" });
    try t.expect(!cmd.dry and !cmd.remove_volumes);
    cmd = .{};
    try cmd.parse(a, &.{ "watch", "--no-up", "--no-up=false" });
    try t.expect(!cmd.watch.no_up and !cmd.foreground);
}

test "Compose distinguishes unsupported operations from malformed invocations" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    for ([_]Args{
        &.{ "config", "--models" },
    }) |args| {
        var cmd: Invocation = .{};
        try t.expectError(error.NotYetSupported, cmd.parse(storage.allocator(), args));
    }
    for ([_]Args{
        &.{"publish"},
        &.{"bogus"},
        &.{ "--ansi=always", "--no-ansi", "config" },
        &.{ "--workdir", ".", "--project-directory=.", "config" },
        &.{"scale"},
        &.{ "scale", "web" },
        &.{ "create", "--no-start" },
        &.{ "down", "--scale=api=2" },
        &.{ "up", "--detach=maybe" },
        &.{ "exec", "-Te" },
        &.{ "run", "--rm", "--" },
    }) |args| {
        var cmd: Invocation = .{};
        try t.expectError(error.Usage, cmd.parse(storage.allocator(), args));
    }
}

test "Compose support matrix agrees with invocation parsing for every generated spelling" {
    const schema = @import("../compat/compose/flags.zig");
    for (schema.tables, 0..) |table, i| {
        const command: schema.Command = @fromBackingInt(@intCast(i));
        for (table.flags) |spec| {
            var buf: [128]u8 = undefined;
            const long = try std.fmt.bufPrintSentinel(&buf, "--{s}", .{@tagName(spec.id)}, 0);
            try checkFlag(command, spec, long);
            if (spec.short != 0) {
                const short = [_:0]u8{ '-', spec.short };
                try checkFlag(command, spec, &short);
            }
        }
    }
}

fn commandParts(arena: std.mem.Allocator, argv: *std.ArrayList([:0]const u8), command: @import("../compat/compose/flags.zig").Command) !void {
    if (command != .global) {
        var parts = std.mem.tokenizeScalar(u8, @tagName(command), ' ');
        while (parts.next()) |part| try argv.append(arena, try std.fmt.allocPrintSentinel(arena, "{s}", .{part}, 0));
    }
}

fn sampleArgs(arena: Allocator, argv: *std.ArrayList([:0]const u8), command: @import("../compat/compose/flags.zig").Command) !void {
    switch (command) {
        .publish => try argv.append(arena, "team/demo:v1"),
        .global => try argv.append(arena, "version"),
        .scale => try argv.append(arena, "api=2"),
        .run, .exec => try argv.appendSlice(arena, &.{ "api", "sh" }),
        .@"bridge transformations create" => try argv.append(arena, "out"),
        .@"alpha generate" => try argv.append(arena, "demo-web-1"),
        .cp => try argv.appendSlice(arena, &.{ "api:/file", "-" }),
        .attach, .port, .commit, .@"export" => try argv.append(arena, "api"),
        else => {},
    }
}

fn checkFlag(command: @import("../compat/compose/flags.zig").Command, spec: @import("../compat/compose/flags.zig").Spec, spelling: [:0]const u8) !void {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var argv: std.ArrayList([:0]const u8) = .empty;
    const arena = storage.allocator();
    try commandParts(arena, &argv, command);
    if (command == .run and spec.id != .rm) try argv.append(arena, "--rm");
    if (command == .config) switch (spec.id) {
        .@"no-normalize", .@"resolve-image-digests" => try argv.append(arena, "--variables"),
        else => {},
    };
    try argv.append(arena, spelling);
    if (spec.kind != .boolean) try argv.append(arena, switch (spec.id) {
        .format, .progress => "json",
        .@"build-arg", .env, .label => "A=B",
        .ssh => "default",
        .name => "job",
        .scale => "api=2",
        .ansi => "never",
        .protocol => "tcp",
        .signal => "TERM",
        .status => "running",
        .filter => if (command == .ls) "name=demo" else "status=running",
        .policy, .pull => "missing",
        .rmi => "all",
        .workdir => "/tmp",
        .@"env-from-file" => "vars.env",
        .@"oci-version" => "1.1",
        .publish => "18080:80",
        .volume => "data:/data",
        .@"cap-add" => "NET_BIND_SERVICE",
        .@"cap-drop" => "ALL",
        else => "1",
    });
    try sampleArgs(arena, &argv, command);
    errdefer std.log.warn("Failed parsing compose {s} {s}", .{ @tagName(command), spelling });
    var cmd: Invocation = .{};
    if (spec.handled) {
        try cmd.parse(arena, argv.items);
    } else {
        try t.expectError(error.NotYetSupported, cmd.parse(arena, argv.items));
    }
}

test "Compose global and command shorthands use separate scopes" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var cmd: Invocation = .{};
    try cmd.parse(storage.allocator(), &.{
        "-fapp.yml",            "-pdemo", "logs", "api", "-ftn3", "--since", "12.25",
        "--until=13.123456789",
    });
    try t.expectEqualStrings("app.yml", cmd.files.paths[0]);
    try t.expectEqualStrings("demo", cmd.project.?);
    try t.expect(cmd.commands.follow and cmd.commands.timestamps);
    try t.expectEqualStrings("3", cmd.commands.tail);
    try t.expectEqual(12_250_000_000, cmd.commands.since_ns.?);
    try t.expectEqual(13_123_456_789, cmd.commands.until_ns.?);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "watch", "--build", "--prune", "--prune=false", "--quiet" });
    try t.expect(cmd.watch.quiet and !cmd.watch.prune and cmd.builds.mode == .force);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "watch", "--quiet", "--quiet=false" });
    try t.expect(!cmd.watch.quiet);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "--watch", "--quiet-build", "--quiet-pull" });
    try t.expect(cmd.watch.enabled and !cmd.watch.quiet);
    try t.expect(cmd.builds.quiet and cmd.commands.quiet_pull);
}

test "Compose logs accepts inherited dry-run in either flag position" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    for ([_]Args{
        &.{ "--dry-run", "logs", "api", "-f" },
        &.{ "logs", "--dry-run", "api", "-f" },
        &.{ "logs", "api", "--dry-run=true", "-f" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(storage.allocator(), args);
        try std.testing.expectEqual(plan.Command.logs, cmd.command.?);
        try std.testing.expect(cmd.commands.follow);
        try std.testing.expect(cmd.selection.targets.contains("api"));
        try std.testing.expect(!cmd.offline());
    }
}

test "Compose run only rebuilds and publishes when requested before the service" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_]Args{
        &.{ "run", "--rm", "app", "echo", "--service-ports", "--build" },
        &.{ "run", "--rm", "-P", "--build", "app", "echo" },
    }, 0..) |args, i| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        const project = try model.normalize(arena, "services: {app: {image: alpine, build: ., ports: ['18080:80']}}", .{ .fallback = "probe" });
        const services = project.object.get("services").?.object;
        try cmd.commands.override(arena, services);
        const digest: [64]u8 = @splat('a');
        var snapshot = wire.Snapshot{
            .containers = &.{},
            .images = &.{.{ .name = "alpine", .digest = &digest }},
            .volumes = false,
            .publish = false,
            .export_path = null,
            .writable = false,
        };
        const selection = try @import("bake.zig").Selection.startup(services, snapshot.images, cmd.builds);
        try t.expectEqual(i == 1, selection.any());
        if (i == 1) {
            try t.expectError(error.NoPublisher, plan.reconcile(arena, project.object, snapshot, .run, .{}, "app"));
            snapshot.publish = true;
        }
        const steps = try plan.reconcile(arena, project.object, snapshot, .run, .{}, "app");
        const request = steps[0].request.?;
        try t.expectEqual(i, request.bindings.len);
        const body = try std.json.parseFromSliceLeaky(std.json.Value, arena, request.body, .{});
        const host = body.object.get("HostConfig").?.object;
        try t.expect(host.get("AutoRemove").?.bool);
        try t.expectEqual(i == 1, host.contains("PortBindings"));
        if (i == 1) {
            try t.expectEqual(18080, request.bindings[0].host);
            try t.expectEqual(80, request.bindings[0].guest);
            try t.expect(std.mem.indexOf(u8, request.body, "\"HostIp\":\"0.0.0.0\"") != null);
        }
    }
}

test "Compose run no-recreate uses the preservation policy only before the service" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var preserve: Invocation = .{};
    try preserve.parse(arena, &.{ "run", "--rm", "--no-recreate", "app", "echo", "--no-recreate" });
    try t.expect(preserve.preserve);
    try t.expect(preserve.selection.dependencies);
    try t.expectEqualStrings("--no-recreate", preserve.commands.argv[1]);

    var fresh: Invocation = .{};
    try fresh.parse(arena, &.{ "run", "--rm", "app", "echo", "--no-recreate" });
    try t.expect(!fresh.preserve);
    try t.expectEqualStrings("--no-recreate", fresh.commands.argv[1]);

    var isolated: Invocation = .{};
    try isolated.parse(arena, &.{ "run", "--rm", "--no-deps", "--no-recreate", "app" });
    try t.expect(isolated.preserve);
    try t.expect(!isolated.selection.dependencies);
}

test "Compose run explicit publish replaces only the temporary service bindings" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_]Args{
        &.{ "run", "--rm", "-P", "-p", "18081:80", "app" },
        &.{ "run", "--rm", "-p", "18081:80", "--service-ports", "app" },
    }) |args| {
        var invalid: Invocation = .{};
        try t.expectError(error.ConflictingPublishOptions, invalid.parse(arena, args));
    }
    var invalid: Invocation = .{};
    try t.expectError(error.UnsupportedIP, invalid.parse(arena, &.{ "run", "--rm", "-p", "192.0.2.1:18081:80", "app" }));
    const project = try model.normalize(arena,
        \\services:
        \\  app: {image: alpine, ports: ['18080:80']}
        \\  side: {image: alpine, ports: ['18083:80']}
    , .{ .fallback = "probe" });
    const services = project.object.get("services").?.object;
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "run", "--rm", "-p127.0.0.1:18081:80", "--publish=18082:80/udp", "app", "echo", "--publish", "guest" });
    try cmd.commands.override(arena, services);
    try t.expectEqualStrings("--publish", cmd.commands.argv[1]);
    const side = services.get("side").?.object.get("ports").?.array.items[0].object;
    try t.expectEqualStrings("18083", side.get("published").?.string);
    const digest: [64]u8 = @splat('a');
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = &digest }},
        .volumes = false,
        .publish = true,
        .multiple_ports = true,
        .export_path = null,
        .writable = false,
    };
    const steps = try plan.reconcile(arena, project.object, snapshot, .run, .{}, "app");
    const request = steps[0].request.?;
    try t.expectEqual(2, request.bindings.len);
    try t.expectEqual(18081, request.bindings[0].host);
    try t.expectEqual(.loopback, request.bindings[0].address);
    try t.expectEqual(18082, request.bindings[1].host);
    try t.expectEqual(.udp, request.bindings[1].protocol);
    try t.expectEqual(80, request.bindings[1].guest);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena, request.body, .{});
    try t.expect(body.object.get("HostConfig").?.object.get("AutoRemove").?.bool);
}

test "Compose run capability overrides merge only into the temporary service" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_]Args{
        &.{ "run", "--rm", "--cap-add=SYS_ADMIN", "app" },
        &.{ "run", "--rm", "--cap-add=ALL", "app" },
    }) |args| {
        var invalid: Invocation = .{};
        try t.expectError(error.UnsupportedCapability, invalid.parse(arena, args));
    }
    var invalid: Invocation = .{};
    try t.expectError(error.UnsupportedCapabilityDrop, invalid.parse(arena, &.{ "run", "--rm", "--cap-drop=INVALID", "app" }));
    const project = try model.normalize(arena,
        \\services:
        \\  app: {image: alpine, cap_add: [SYS_NICE]}
        \\  side: {image: alpine, cap_add: [NET_ADMIN]}
    , .{ .fallback = "probe" });
    const services = project.object.get("services").?.object;
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "run", "--rm", "--cap-add=cap_net_bind_service", "--cap-add", "SYS_NICE", "--cap-drop=all", "app", "echo", "--cap-add", "guest" });
    try cmd.commands.override(arena, services);
    try t.expectEqualStrings("--cap-add", cmd.commands.argv[1]);
    const side = services.get("side").?.object;
    try t.expectEqualStrings("NET_ADMIN", side.get("cap_add").?.array.items[0].string);
    try t.expect(!side.contains("cap_drop"));
    const digest: [64]u8 = @splat('a');
    var snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = &digest }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    try t.expectError(error.CapabilitiesUnavailable, plan.reconcile(arena, project.object, snapshot, .run, .{}, "app"));
    snapshot.capabilities = true;
    const steps = try plan.reconcile(arena, project.object, snapshot, .run, .{}, "app");
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena, steps[0].request.?.body, .{});
    const host = body.object.get("HostConfig").?.object;
    const added = host.get("CapAdd").?.array.items;
    try t.expectEqual(2, added.len);
    try t.expectEqualStrings("NET_BIND_SERVICE", added[0].string);
    try t.expectEqualStrings("SYS_NICE", added[1].string);
    const dropped = host.get("CapDrop").?.array.items;
    try t.expectEqual(1, dropped.len);
    try t.expectEqualStrings("ALL", dropped[0].string);

    var remove: Invocation = .{};
    try remove.parse(arena, &.{ "run", "--cap-add=sys_nice", "--cap-drop=CAP_SYS_NICE", "--cap-drop", "chown", "app" });
    try remove.commands.override(arena, services);
    try t.expectError(error.CapabilitiesUnavailable, plan.reconcile(arena, project.object, snapshot, .run, .{}, "app"));
    snapshot.named_capability_drops = true;
    const named = try plan.reconcile(arena, project.object, snapshot, .run, .{}, "app");
    const wire_body = named[0].request.?.body;
    try t.expect(std.mem.find(u8, wire_body, "\"CapDrop\":[\"ALL\",\"CHOWN\",\"SYS_NICE\"]") != null);
    try t.expect(std.mem.find(u8, wire_body, "\"CapAdd\":[\"NET_BIND_SERVICE\"]") != null);
}

test "Compose run identity overrides only the temporary service" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  app: {image: alpine, user: '123:456'}
        \\  side: {image: alpine, user: '124'}
    , .{ .fallback = "probe" });
    const services = project.object.get("services").?.object;
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "run", "--rm", "-u", "234:345", "app", "id", "--user" });
    try cmd.commands.override(arena, services);
    try t.expectEqualStrings("234:345", services.get("app").?.object.get("user").?.string);
    try t.expectEqualStrings("124", services.get("side").?.object.get("user").?.string);
    try t.expectEqualStrings("--user", cmd.commands.argv[1]);
    for ([_]struct { args: Args, expected: anyerror }{
        .{ .args = &.{ "run", "--rm", "--user=root", "app" }, .expected = error.RootIdentity },
        .{ .args = &.{ "run", "--rm", "--user=0", "app" }, .expected = error.RootIdentity },
        .{ .args = &.{ "run", "--rm", "--user=1:2:3", "app" }, .expected = error.InvalidUser },
    }) |case| {
        var invalid: Invocation = .{};
        try t.expectError(case.expected, invalid.parse(arena, case.args));
    }
}

test "Compose run entrypoint override clears inherited command and preserves guest arguments" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const cases = [_]struct { args: Args, entry: Str, cmd: Str }{
        .{ .args = &.{ "run", "--rm", "app" }, .entry = "[\"sh\",\"-c\"]", .cmd = "[\"sleep 300\"]" },
        .{ .args = &.{ "run", "--rm", "--entrypoint=echo 'two words'", "app" }, .entry = "[\"echo\",\"two words\"]", .cmd = "[]" },
        .{ .args = &.{ "run", "--rm", "--entrypoint=", "app", "echo", "--entrypoint" }, .entry = "[]", .cmd = "[\"echo\",\"--entrypoint\"]" },
    };
    for (cases) |case| {
        var invocation: Invocation = .{};
        try invocation.parse(arena, case.args);
        const project = try model.normalize(arena,
            \\services:
            \\  app: {image: alpine, entrypoint: [sh, -c], command: ['sleep 300']}
        , .{ .fallback = "probe" });
        const services = project.object.get("services").?.object;
        try invocation.commands.override(arena, services);
        const app = services.get("app").?.object;
        try t.expectEqualStrings(case.entry, try std.json.Stringify.valueAlloc(arena, app.get("entrypoint").?, .{}));
        try t.expectEqualStrings(case.cmd, try std.json.Stringify.valueAlloc(arena, app.get("command").?, .{}));
    }
    var invalid: Invocation = .{};
    try t.expectError(error.InvalidCommand, invalid.parse(arena, &.{ "run", "--rm", "--entrypoint=echo 'oops", "app" }));
}

test "Compose one-off name and labels enter the create request without changing dependencies" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  app: {image: alpine, container_name: regular, labels: {tier: app, keep: 'yes'}}
        \\  dep: {image: alpine, labels: {tier: dep}}
    , .{ .fallback = "probe" });
    const services = project.object.get("services").?.object;
    var invocation: Invocation = .{};
    try invocation.parse(arena, &.{ "run", "--rm", "--name=job", "-l", "tier=first", "--label=tier=job", "app", "echo", "--label" });
    try invocation.commands.override(arena, services);
    try t.expectEqualStrings("--label", invocation.commands.argv[1]);
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
        .container_labels = true,
        .container_annotations = true,
        .volume_labels = true,
    };
    const steps = try plan.reconcile(arena, project.object, snapshot, .run, .{}, "app");
    const request = for (steps) |step| {
        if (step.action == .create and eq(u8, step.service, "app")) break step.request.?;
    } else return error.MissingCreate;
    try t.expectEqualStrings("/create?name=job", request.route);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena, request.body, .{});
    const labels = body.object.get("Labels").?.object;
    try t.expectEqualStrings("job", labels.get("tier").?.string);
    try t.expectEqualStrings("yes", labels.get("keep").?.string);
    try t.expect(body.object.get("HostConfig").?.object.get("AutoRemove").?.bool);
    const dep = services.get("dep").?.object.get("labels").?.object;
    try t.expectEqualStrings("dep", dep.get("tier").?.string);
    invocation.commands.name = "PROBE-dep-1";
    try invocation.commands.override(arena, services);
    try t.expectError(error.NameInUse, plan.reconcile(arena, project.object, snapshot, .run, .{}, "app"));
}

test "Compose up log options preserve foreground defaults" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var cmd: Invocation = .{};
    try cmd.parse(storage.allocator(), &.{"up"});
    try std.testing.expect(cmd.foreground and cmd.commands.prefix and !cmd.commands.timestamps);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "--no-color", "--timestamps", "api", "--no-log-prefix" });
    try std.testing.expect(cmd.foreground and cmd.commands.no_color and !cmd.commands.prefix and cmd.commands.timestamps);
}

test "Compose progress respects option values and guest arguments" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "build", "--builder", "--progress=quiet", "--progress", "plain" });
    try std.testing.expectEqualStrings("--progress=quiet", cmd.builds.builder.?);
    try std.testing.expectEqual(report.Mode.plain, cmd.progress.?);
    cmd = .{};
    try cmd.parse(arena, &.{ "exec", "api", "tool", "--progress=json" });
    try std.testing.expect(cmd.progress == null);
    cmd = .{};
    try cmd.parse(arena, &.{ "--progress=invalid", "pull", "--progress=quiet", "--progress=json" });
    try std.testing.expectEqual(report.Mode.json, cmd.progress.?);
    cmd = .{};
    try cmd.parse(arena, &.{ "build", "--progress=plain", "--progress=none" });
    try std.testing.expectEqual(report.Mode.quiet, cmd.progress.?);
}

test "Compose reports the rejected flag and a usable help path without values" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const Case = struct { args: Args, err: anyerror, message: Str, help: Str };
    for ([_]Case{
        .{ .args = &.{ "config", "--models" }, .err = error.NotYetSupported, .message = "does not yet support --models.", .help = "compose config" },
        .{ .args = &.{ "down", "-t" }, .err = error.Usage, .message = "requires a value for -t (--timeout)", .help = "compose down" },
        .{ .args = &.{ "down", "--bad=private" }, .err = error.Usage, .message = "no flag named '--bad'", .help = "compose down" },
        .{ .args = &.{ "up", "-dZ" }, .err = error.Usage, .message = "no flag named '-Z'", .help = "compose up" },
        .{ .args = &.{"bogus\x1b[2J"}, .err = error.Usage, .message = "no command named '<invalid>'", .help = "compose" },
    }) |case| {
        var diagnostic = Diagnostic{ .compose = true };
        var cmd = Invocation{ .diagnostic = &diagnostic };
        try t.expectError(case.err, cmd.parse(storage.allocator(), case.args));
        var buffer: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        try diagnostic.render(&out, false, case.err == error.NotYetSupported);
        const message = out.buffered();
        try t.expect(std.mem.find(u8, message, case.message) != null);
        const hint = try std.fmt.allocPrint(
            storage.allocator(),
            "See wick {s} --help\n",
            .{case.help},
        );
        try t.expect(std.mem.endsWith(u8, message, hint));
        try t.expect(std.mem.find(u8, message, "private") == null);
        try t.expect(std.mem.findScalar(u8, message, 0x1b) == null);
    }
}

test "project errors keep the parsed command and locate unsupported features without values" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const Case = struct { files: []const Str, err: anyerror, reason: Str, path: Str };
    const base = "services: {web: {image: alpine, volumes: ['./data:/data']}}";
    for ([_]Case{
        .{ .files = &.{"services: {web: {image: alpine, volumes: ['./data:/data', 'private:/cache:bad']}}"}, .err = error.UnsupportedMountMode, .reason = "does not yet support mount mode.", .path = "services.web.volumes[1]" },
        .{ .files = &.{ base, "services: {web: {volumes: ['private:/cache:bad']}}" }, .err = error.UnsupportedMountMode, .reason = "does not yet support mount mode.", .path = "services.web.volumes[0]" },
        .{ .files = &.{"services: {web: {image: alpine, privileged: true}}"}, .err = error.UnsupportedServiceField, .reason = "does not yet support this service field.", .path = "services.web.privileged" },
        .{ .files = &.{"services: {web: {image: alpine, volumes: ['private:/data']}}"}, .err = error.UndefinedVolume, .reason = "failed (undefined volume).", .path = "services.web.volumes[0]" },
    }) |case| {
        var diagnostic = Diagnostic{ .compose = true };
        var cmd = Invocation{ .diagnostic = &diagnostic };
        try cmd.parse(arena, &.{ "up", "-d" });
        try t.expectError(case.err, model.normalizeFiles(arena, case.files, .{ .fallback = "demo", .diagnostic = &diagnostic.location }));
        diagnostic.reason = case.err;
        var buf: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        try diagnostic.render(&out, false, false);
        const expected = try std.fmt.allocPrint(arena, "error  wick compose up {s}\n       At {s}\n       See wick compose up --help\n", .{ case.reason, case.path });
        try t.expectEqualStrings(expected, out.buffered());
    }
}

test "Compose validates only fields needed by the requested operation" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const yaml = "services: {es: {image: alpine, container_name: es, privileged: true, ports: ['5000:5000/udp']}}";
    for ([_]Args{
        &.{"ps"},   &.{ "logs", "es" },           &.{ "exec", "es", "true" },
        &.{"stop"}, &.{"restart"},                &.{"start"},
        &.{"down"}, &.{ "down", "-v" },           &.{"build"},
        &.{"pull"}, &.{ "config", "--services" }, &.{ "config", "--images" },
    }) |args| {
        var cmd = Invocation{};
        try cmd.parse(arena, args);
        const result = try model.normalize(arena, yaml, .{ .fallback = "demo", .selection = &cmd.selection, .scope = cmd.scope() });
        try std.testing.expect(result.object.get("services").?.object.contains("es"));
    }
    for ([_]Args{ &.{"up"}, &.{"plan"}, &.{ "run", "--rm", "es" } }) |args| {
        var cmd = Invocation{};
        try cmd.parse(arena, args);
        try std.testing.expectError(error.UnsupportedServiceField, model.normalize(arena, yaml, .{ .fallback = "demo", .scope = cmd.scope() }));
    }
    try std.testing.expectError(error.UnsupportedProtocol, model.normalize(arena, "services: {es: {image: alpine, ports: ['5000:5000/sctp']}}", .{ .fallback = "demo", .scope = .launch }));
    const config = try model.normalize(arena, "services: {es: {image: alpine, container_name: es}}", .{ .fallback = "demo", .scope = .config });
    try std.testing.expectEqualStrings("es", config.object.get("services").?.object.get("es").?.object.get("container_name").?.string);
    try std.testing.expectError(error.UnknownServiceField, model.normalize(arena, "services: {es: {imag: x}}", .{ .fallback = "demo", .scope = .inspect }));
    try std.testing.expectError(error.UndefinedVolume, model.normalize(arena, "services: {es: {volumes: ['unknown:/data']}}", .{ .fallback = "demo", .scope = .remove_volumes }));
}

test "cat takes a single source before or after the command" {
    const t = std.testing;
    for ([_]Args{ &.{ "-f", "dev.yml", "cat", "--page" }, &.{ "cat", "-p", "dev.yml" } }) |args| {
        var options = Invocation{};
        try options.parse(t.allocator, args);
        try t.expectEqual(.always, options.cat.?);
        try t.expectEqualStrings("dev.yml", options.files.paths[0]);
    }
    for ([_]Args{ &.{ "cat", "-f" }, &.{ "cat", "a", "b" }, &.{ "cat", "--bad" } }) |args| {
        var options = Invocation{};
        try t.expectError(error.Usage, options.parse(t.allocator, args));
    }
}

test "up wait timeout uses signed seconds and does not imply wait" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var cmd: Invocation = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "--wait", "--wait-timeout", "12" });
    try t.expect(cmd.wait_ready);
    try t.expect(!cmd.foreground);
    try t.expectEqual(12, cmd.wait_timeout_s);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "--wait-timeout=0" });
    try t.expect(!cmd.wait_ready);
    try t.expect(cmd.foreground);
    try t.expectEqual(0, cmd.wait_timeout_s);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "--wait", "--wait-timeout=-1" });
    try t.expectEqual(-1, cmd.wait_timeout_s);
    for ([_]Args{
        &.{ "up", "--wait-timeout" },
        &.{ "up", "--wait-timeout=1s" },
        &.{ "up", "--wait-timeout=9223372036854775808" },
    }) |args| {
        cmd = .{};
        try t.expectError(error.Usage, cmd.parse(storage.allocator(), args));
    }
}

test "Compose run volumes replace destinations only in the target and resolve engine names" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{
        "run", "--rm",          "-vdata:/./replace", "--volume=external:/old/../replace:ro",
        "-v",  "./src:/src:ro", "--volume",          "/scratch",
        "-v",  "unused:/other", "app",               "echo",
        "-v",  "guest",
    });
    try cmd.commands.resolveVolumes(arena, "/safe/caller", null);
    try t.expectEqualStrings("-v", cmd.commands.argv[1]);
    const project = try model.normalize(arena,
        \\services:
        \\  app: {image: alpine, depends_on: [side], volumes: ['data:/replace', 'data:/keep']}
        \\  side: {image: alpine, volumes: ['data:/replace']}
        \\volumes: {data: {}, unused: {}}
    , .{
        .fallback = "probe",
        .directory = "/safe/project",
        .run_volumes = .{ .target = "app", .mounts = cmd.commands.run_volumes.items },
    });
    const services = project.object.get("services").?.object;
    try cmd.commands.override(arena, services);
    const digest: [64]u8 = @splat('a');
    var snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = &digest }},
        .volumes = true,
        .publish = false,
        .multiple_mounts = true,
        .live_paths = true,
        .export_path = "/safe",
        .writable = false,
    };
    const steps = try plan.reconcile(arena, project.object, snapshot, .run, .{}, "app");
    const dependency = steps[0].request.?.mounts_list;
    try t.expectEqualStrings("probe_data", dependency[0].Source);
    const mounts = steps[steps.len - 2].request.?.mounts_list;
    try t.expectEqual(5, mounts.len);
    try t.expectEqualStrings("external", mounts[0].Source);
    try t.expect(mounts[0].ReadOnly);
    try t.expectEqualStrings("probe_data", mounts[1].Source);
    try t.expectEqualStrings("/safe/caller/src", mounts[2].Source);
    try t.expect(mounts[2].ReadOnly);
    try t.expectEqualStrings("", mounts[3].Source);
    try t.expectEqualStrings("probe_unused", mounts[4].Source);
    try t.expect(steps[steps.len - 2].request.?.pending_mounts != null);
    snapshot.export_path = "/safe/project";
    try t.expectError(error.NoExport, plan.reconcile(arena, project.object, snapshot, .run, .{}, "app"));
}

test "Compose run volume rejects bad names, targets, modes and mount budgets" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const resources = @import("resources.zig");
    for ([_]struct { raw: Str, err: anyerror }{
        .{ .raw = ":/data", .err = error.InvalidVolumeSource },
        .{ .raw = "data:relative", .err = error.InvalidVolumeTarget },
        .{ .raw = "data:/../data", .err = error.InvalidVolumeTarget },
        .{ .raw = "data:/data:shared", .err = error.UnsupportedMountMode },
        .{ .raw = "bad/name:/data", .err = error.InvalidVolumeName },
    }) |bad| {
        try t.expectError(bad.err, resources.runVolume(arena, bad.raw, "/safe", null));
    }
    const reserved = try resources.runVolume(arena, "anon01234567890123456789:/data", "/safe", null);
    try t.expectError(error.InvalidVolumeName, model.normalize(arena, "services: {app: {image: alpine}}", .{
        .fallback = "probe",
        .run_volumes = .{ .target = "app", .mounts = &.{reserved} },
    }));
    const extra = try resources.runVolume(arena, "/extra", "/safe", null);
    const many = "services: {app: {image: alpine, volumes: [/a, /b, /c, /d, /e, /f, /g, /h]}}";
    try t.expectError(error.TooManyMounts, model.normalize(arena, many, .{
        .fallback = "probe",
        .run_volumes = .{ .target = "app", .mounts = &.{extra} },
    }));
    const tmp = try resources.runVolume(arena, "/tmp/sub", "/safe", null);
    try t.expectError(error.ConflictingMounts, model.normalize(arena, "services: {app: {image: alpine, tmpfs: /tmp}}", .{
        .fallback = "probe",
        .run_volumes = .{ .target = "app", .mounts = &.{tmp} },
    }));
}

test "compose start wait selects existing containers without foreground startup" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    for ([_]Args{
        &.{ "start", "--wait" },
        &.{ "start", "api", "--wait=true" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(storage.allocator(), args);
        try t.expect(cmd.wait_ready);
        try t.expect(!cmd.foreground);
        try t.expectEqual(.lifecycle, cmd.selection.mode);
    }
    var cmd: Invocation = .{};
    try cmd.parse(storage.allocator(), &.{ "start", "--wait", "--wait=false" });
    try t.expect(!cmd.wait_ready);
    cmd = .{};
    try t.expectError(error.Usage, cmd.parse(storage.allocator(), &.{ "start", "--wait=bad" }));
}

test "compose start wait timeout uses signed seconds and requires wait for readiness" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_]Args{
        &.{ "start", "api", "--wait", "--wait-timeout", "12" },
        &.{ "start", "--wait", "--wait-timeout=12", "api" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try t.expect(cmd.wait_ready);
        try t.expectEqual(12, cmd.wait_timeout_s);
        try t.expect(!cmd.foreground);
        try t.expect(cmd.selection.targets.contains("api"));
    }
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "start", "--wait-timeout=1" });
    try t.expect(!cmd.wait_ready);
    try t.expectEqual(1, cmd.wait_timeout_s);
    cmd = .{};
    try cmd.parse(arena, &.{ "start", "--wait", "--wait-timeout=-1" });
    try t.expectEqual(-1, cmd.wait_timeout_s);
    for ([_]Args{
        &.{ "start", "--wait-timeout" },
        &.{ "start", "--wait-timeout=1s" },
        &.{ "start", "--wait-timeout=9223372036854775808" },
    }) |args| {
        cmd = .{};
        try t.expectError(error.Usage, cmd.parse(arena, args));
    }
}

test "down image removal retains selected image metadata and composes with volumes" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const yaml =
        \\services:
        \\  built: {build: missing, volumes: ['data:/data']}
        \\  remote: {image: docker.io/library/alpine}
        \\  alias: {image: 'alpine:latest'}
        \\  tagged: {image: 'custom/app:dev', build: missing}
        \\  hidden: {image: busybox, profiles: [debug]}
        \\volumes: {data: {}}
    ;
    const removal = @import("remove_images.zig");
    var local = Invocation{};
    try local.parse(arena, &.{ "down", "--rmi", "local", "-v" });
    const project = try model.normalize(arena, yaml, .{
        .fallback = "test",
        .selection = &local.selection,
        .scope = local.scope(),
    });
    const local_images = try removal.collect(arena, project.object, local.remove_images, false);
    try t.expectEqual(1, local_images.len);
    try t.expectEqualStrings("test-built:latest", local_images[0]);
    try t.expect(project.object.get("volumes").?.object.contains("data"));

    var all = Invocation{};
    try all.parse(arena, &.{ "down", "--rmi=all", "--dry-run" });
    const selected = try model.normalize(arena, yaml, .{
        .fallback = "test",
        .selection = &all.selection,
        .scope = all.scope(),
    });
    const all_images = try removal.collect(arena, selected.object, all.remove_images, false);
    try t.expectEqual(3, all_images.len);
    const recorded = try removal.collect(arena, selected.object, .all, true);
    try t.expectEqual(2, recorded.len);
    try t.expectEqualStrings("alpine:latest", recorded[0]);
    try t.expectEqualStrings("custom/app:dev", recorded[1]);
    try t.expectEqual(0, (try removal.collect(arena, selected.object, .local, true)).len);
    try t.expectEqualStrings("test-built:latest", all_images[0]);
    try t.expectEqualStrings("alpine:latest", all_images[1]);
    try t.expectEqualStrings("custom/app:dev", all_images[2]);
    try t.expect(all.dry);

    var targeted = Invocation{};
    try targeted.parse(arena, &.{ "down", "hidden", "--rmi=all" });
    const subset = try model.normalize(arena, yaml, .{
        .fallback = "test",
        .selection = &targeted.selection,
        .scope = targeted.scope(),
    });
    const images = try removal.collect(arena, subset.object, targeted.remove_images, false);
    try t.expectEqual(1, images.len);
    try t.expectEqualStrings("busybox:latest", images[0]);

    var bad = Invocation{};
    try t.expectError(error.InvalidImageRemovalMode, bad.parse(arena, &.{ "down", "--rmi=bad" }));
    var missing = Invocation{};
    try t.expectError(error.Usage, missing.parse(arena, &.{ "down", "--rmi" }));
    var empty = Invocation{};
    try empty.parse(arena, &.{ "down", "--rmi=" });
    try t.expectEqual(removal.Mode.none, empty.remove_images);
}

test "up abort on exit accepts booleans and rejects detached readiness modes" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var cmd: Invocation = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "--abort-on-container-exit", "job" });
    try t.expect(cmd.foreground and cmd.abort_on_exit);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "--abort-on-container-exit=true", "--dry-run" });
    try t.expect(cmd.dry and cmd.abort_on_exit and !cmd.foreground);
    cmd = .{};
    try cmd.parse(storage.allocator(), &.{ "up", "--abort-on-container-exit=false", "-d" });
    try t.expect(!cmd.foreground and !cmd.abort_on_exit);
    for ([_]Args{
        &.{ "up", "--abort-on-container-exit", "-d" },
        &.{ "up", "--wait", "--abort-on-container-exit" },
        &.{ "up", "--abort-on-container-exit=bad" },
    }) |args| {
        cmd = .{};
        try t.expectError(error.Usage, cmd.parse(storage.allocator(), args));
    }
}

test "up abort on failure accepts booleans and rejects incompatible modes" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "up", "--abort-on-container-failure", "job" });
    try t.expect(cmd.foreground and cmd.abort_on_failure);
    cmd = .{};
    try cmd.parse(arena, &.{ "up", "--abort-on-container-failure=true", "--dry-run" });
    try t.expect(cmd.dry and cmd.abort_on_failure and !cmd.foreground);
    cmd = .{};
    try cmd.parse(arena, &.{ "up", "--abort-on-container-failure=false", "-d" });
    try t.expect(!cmd.foreground and !cmd.abort_on_failure);
    cmd = .{};
    try cmd.parse(arena, &.{
        "up", "--abort-on-container-exit=false", "--abort-on-container-failure",
    });
    try t.expect(cmd.abort_on_failure and !cmd.abort_on_exit);
    for ([_]Args{
        &.{ "up", "--abort-on-container-failure", "-d" },
        &.{ "up", "--wait", "--abort-on-container-failure" },
        &.{ "up", "--abort-on-container-failure=bad" },
        &.{ "up", "--abort-on-container-failure", "--abort-on-container-exit" },
    }) |args| {
        cmd = .{};
        try t.expectError(error.Usage, cmd.parse(arena, args));
    }
    cmd = .{};
    try cmd.parse(arena, &.{ "up", "--abort-on-container-failure", "--watch", "--attach", "api" });
    try t.expect(cmd.foreground and cmd.abort_on_failure and cmd.watch.enabled and cmd.attach.contains("api"));
}

test "Compose up always-recreate-deps accepts explicit booleans and rejects preservation" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "up", "-d", "app", "--always-recreate-deps", "--force-recreate" });
    try t.expect(cmd.force_dependencies and cmd.force);
    try t.expect(cmd.selection.targets.contains("app"));

    var disabled: Invocation = .{};
    try disabled.parse(arena, &.{
        "up", "--always-recreate-deps", "--always-recreate-deps=false", "--no-recreate",
    });
    try t.expect(!disabled.force_dependencies and disabled.preserve);
    for ([_]Args{
        &.{ "up", "--no-recreate", "--always-recreate-deps=true" },
        &.{ "up", "--always-recreate-deps", "--no-recreate" },
        &.{ "plan", "--always-recreate-deps", "--no-recreate" },
    }) |args| {
        var invalid: Invocation = .{};
        try t.expectError(error.Usage, invalid.parse(arena, args));
    }
    var preview: Invocation = .{};
    try preview.parse(arena, &.{ "plan", "--offline", "--always-recreate-deps=true", "app" });
    try t.expect(preview.force_dependencies and preview.preview.offline);
}

test "Compose up attach accepts repeated service names without selecting startup targets" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "up", "--attach", "web", "--attach=worker", "--attach=web" });
    try t.expect(cmd.foreground);
    try t.expectEqual(@as(usize, 2), cmd.attach.count());
    try t.expect(cmd.attach.contains("web"));
    try t.expect(cmd.attach.contains("worker"));
    try t.expectEqual(@as(usize, 0), cmd.selection.targets.count());
    for ([_]Args{
        &.{ "up", "--attach" },
        &.{ "up", "--attach=web", "-d" },
        &.{ "up", "--wait", "--attach=web" },
    }) |args| {
        cmd = .{};
        try t.expectError(error.Usage, cmd.parse(arena, args));
    }
}

test "up exit-code-from implies exit cascade unless failure-only is selected" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var cmd: Invocation = .{};
    try cmd.parse(arena, &.{ "up", "--exit-code-from", "job", "--abort-on-container-exit=false" });
    try t.expect(cmd.foreground and cmd.abort_on_exit);
    try t.expectEqualStrings("job", cmd.exit_code_from);
    cmd = .{};
    try cmd.parse(arena, &.{ "up", "--exit-code-from=job", "--abort-on-container-failure" });
    try t.expect(cmd.foreground and cmd.abort_on_failure and !cmd.abort_on_exit);
    cmd = .{};
    try cmd.parse(arena, &.{ "up", "--exit-code-from=", "-d" });
    try t.expect(!cmd.foreground and !cmd.abort_on_exit);
    for ([_]Args{
        &.{ "up", "--exit-code-from=job", "-d" },
        &.{ "up", "--exit-code-from=job", "--wait" },
        &.{ "up", "--exit-code-from" },
        &.{ "up", "--exit-code-from=job", "--abort-on-container-exit", "--abort-on-container-failure" },
    }) |args| {
        cmd = .{};
        try t.expectError(error.Usage, cmd.parse(arena, args));
    }
}

test "orphan removal precedence for lifecycle and one-off commands" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var vars = @import("Variables.zig"){ .arena = arena };
    for ([_]Args{
        &.{ "up", "-d" },
        &.{"create"},
        &.{"down"},
        &.{ "run", "--rm", "app" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try cmd.resolveOrphans(&vars);
        try t.expectEqual(false, cmd.remove_orphans.?);
    }
    try vars.project.put(arena, "COMPOSE_REMOVE_ORPHANS", .{ .string = " y " });
    for ([_]Args{
        &.{ "up", "-d" },
        &.{"create"},
        &.{"down"},
        &.{ "run", "--rm", "--no-deps", "app", "--remove-orphans=false" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try cmd.resolveOrphans(&vars);
        try t.expectEqual(true, cmd.remove_orphans.?);
    }
    for ([_]Args{
        &.{ "up", "-d", "--remove-orphans", "--remove-orphans=false" },
        &.{ "create", "--remove-orphans=false" },
        &.{ "down", "--remove-orphans=false" },
        &.{ "run", "--rm", "--remove-orphans=false", "app", "--remove-orphans" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try cmd.resolveOrphans(&vars);
        try t.expectEqual(false, cmd.remove_orphans.?);
    }
    try vars.project.put(arena, "COMPOSE_IGNORE_ORPHANS", .{ .string = "true" });
    for ([_]Args{
        &.{ "create", "--remove-orphans" },
        &.{ "up", "-d", "--remove-orphans" },
        &.{ "run", "--rm", "--remove-orphans", "app" },
    }) |args| {
        var cmd: Invocation = .{};
        try cmd.parse(arena, args);
        try t.expectError(error.ConflictingOrphanOptions, cmd.resolveOrphans(&vars));
    }
    var down: Invocation = .{};
    try down.parse(arena, &.{ "down", "--remove-orphans=false", "--remove-orphans=true" });
    try down.resolveOrphans(&vars);
    try t.expectEqual(true, down.remove_orphans.?);
}

test "Compose run alias option defaults off and accepts explicit false" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_]Args{
        &.{ "run", "--rm", "app", "true" },
        &.{ "run", "--rm", "--use-aliases=false", "app", "true" },
        &.{ "run", "--rm", "--use-aliases", "app", "true" },
    }, 0..) |args, index| {
        var invocation: Invocation = .{};
        try invocation.parse(arena, args);
        try t.expectEqual(index == 2, invocation.recreatePolicy().use_aliases);
    }
}

fn describeProject(arena: std.mem.Allocator, options: *const Invocation, parallel: u8) !void {
    if (options.verbose and options.command != null and options.progress != .quiet and options.progress != .json) {
        const summary = try std.fmt.allocPrint(arena, "compose {s}: {d} project files, {d} selected services, parallel limit {d}\n", .{
            @tagName(options.command.?), options.files.count, options.selection.runtime.count(), parallel,
        });
        try std.Io.File.stderr().writeStreamingAll(std.Io.Threaded.global_single_threaded.io(), summary);
    }
}
