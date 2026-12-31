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
    project: ?Str = null,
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
    no_start: bool = false,
    menu: ?bool = null,
    attach: std.json.ObjectMap = .empty,
    no_attach: std.json.ObjectMap = .empty,
    attach_dependencies: bool = false,
    abort_on_exit: bool = false,
    abort_on_failure: bool = false,
    exit_code_from: Str = "",
    progress: ?report.Mode = null,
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
        var scanner = Scanner.init(.global, args).reportTo(self.diagnostic);
        const name = try self.global(arena, &scanner);
        if (eq(u8, name, "cat")) {
            if (self.diagnostic) |d| d.path = "cat";
            return self.parseCat(scanner.rest);
        }
        if (eq(u8, name, "plan")) {
            if (self.diagnostic) |d| d.path = "plan";
            return self.operation(arena, .plan, scanner.rest);
        }
        const matched = try Scanner.resolve(.global, args[args.len - scanner.rest.len - 1 ..], self.diagnostic);
        const flags = matched.rest;
        switch (matched.handler) {
            .unsupported => try Scanner.reject(matched, self.diagnostic),
            .global => return error.Usage,
            .version => self.version = try @import("version.zig").parse(arena, flags, self.diagnostic),
            .pull => {
                self.resolve_files = false;
                self.pull = .{ .dry = self.dry };
                try self.pull.?.parse(arena, flags, &self.selection, self.diagnostic);
                try self.setProgress(self.pull.?.progress_mode);
            },
            .config => try self.config(arena, flags),
            .watch => {
                self.watch.standalone = true;
                self.watch.enabled = true;
                try self.operation(arena, .up, flags);
            },
            inline else => |handler| try self.operation(arena, @field(plan.Command, @tagName(handler)), flags),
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
            true,
        );
    }

    fn scope(self: *const Invocation) @import("scope.zig").Scope {
        if (self.pull != null) return .pull;
        if (self.command) |op| return switch (op) {
            .ps, .logs, .exec, .attach => .inspect,
            .start, .stop, .restart => .lifecycle,
            .down => self.downScope(),
            .build => .build,
            .up, .run, .plan => .launch,
        };
        if (!self.interpolate and !self.rawConfig()) return .config;
        if (!self.normalize_defaults and self.check_consistency) return .config;
        return switch (self.output) {
            .services => if (self.check_consistency) .inspect else .service_names,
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
        self.resolve_files = switch (op) {
            .up, .plan, .run => true,
            else => false,
        };
        switch (op) {
            .logs, .ps, .exec, .attach, .run => {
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
                try self.builds.parseReporting(arena, flags, self.diagnostic);
                try self.setProgress(self.builds.progress_mode);
                self.selection.mode = .build;
                self.selection.targets = self.builds.names;
                self.selection.dependencies = self.builds.dependencies;
                self.dry = self.dry or self.builds.dry;
            },
            .up, .plan, .start, .stop, .restart, .down => try self.lifecycle(arena, op, flags),
        }
    }

    fn setProgress(self: *Invocation, value: ?Str) !void {
        const mode = value orelse return;
        if (self.progress != null) return error.Usage;
        self.progress = std.meta.stringToEnum(report.Mode, mode) orelse return error.Usage;
    }

    fn global(self: *Invocation, arena: Allocator, scanner: *Scanner) !Str {
        while (try scanner.next()) |token| {
            const value = token.value;
            switch (token.id orelse return value) {
                .progress => try self.setProgress(token.value),
                .@"dry-run" => self.dry = eq(u8, value, "true"),
                .profile => try self.selection.enabled.put(arena, value, .null),
                .@"env-file" => try self.env_files.append(arena, value),
                .parallel => {
                    self.parallel = try parallelLimit(value);
                },
                .file => try self.files.add(value),
                .@"project-name" => self.project = value,
                else => return error.NotYetSupported,
            }
        }
        return error.Usage;
    }

    const ConfigFlags = struct {
        selected: bool = false,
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
                else => {
                    if (config_flags.selected) return error.Usage;
                    config_flags.selected = true;
                    self.output = switch (flag) {
                        .services => .services,
                        .profiles => .profiles,
                        .images => .images,
                        .volumes => .volumes,
                        .networks => .networks,
                        else => return error.NotYetSupported,
                    };
                },
            }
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
        try self.selectConfigTargets(flags.environment, flags.variables);
        if (flags.quiet and self.output == .json) self.output = .quiet;
        // Compose v5.8.1 cmd/compose/config.go loads resource lists without
        // resolving service env files.
        switch (self.output) {
            .services, .networks, .volumes => self.resolve_files = false,
            .profiles => if (self.interpolate and self.normalize_defaults) {
                self.resolve_files = false;
            },
            else => {},
        }
    }

    fn selectConfigTargets(self: *Invocation, environment: bool, variables: bool) !void {
        if (!self.check_consistency) {
            // Compose v5.8.1 config lists these resources before service selection.
            switch (self.output) {
                .services, .networks, .volumes => self.selection.targets = .empty,
                else => {},
            }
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
        if (self.selection.targets.count() != 0) {
            if (self.interpolate and !variables and !environment and !self.resolve_digests and
                self.check_consistency) return error.Usage;
            self.selection.mode = if (self.check_consistency) .startup else .config_target;
        }
    }

    fn rawConfig(self: *const Invocation) bool {
        if (self.interpolate) return false;
        return switch (self.output) {
            .json, .quiet, .services => true,
            else => false,
        };
    }

    fn lifecycleScanner(self: *const Invocation, op: plan.Command, flags: Args) Scanner {
        return Scanner.init(switch (op) {
            .plan => .plan,
            .up => if (self.watch.standalone) .watch else .up,
            .down => .down,
            .start => .start,
            .stop => .stop,
            .restart => .restart,
            else => unreachable,
        }, flags);
    }

    fn lifecycle(self: *Invocation, arena: Allocator, op: plan.Command, flags: Args) !void {
        const startup = op == .up or op == .plan;
        self.selection.mode = if (startup) .startup else .lifecycle;
        var detached = op == .plan;
        var scanner = self.lifecycleScanner(op, flags).reportTo(self.diagnostic);
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                try self.selection.targets.put(arena, token.value, .null);
                continue;
            };
            switch (flag) {
                .progress => try self.setProgress(token.value),
                .@"dry-run" => self.dry = true,
                .format => try self.preview.setFormat(token.value),
                .offline => self.preview.offline = true,
                .@"no-color" => self.commands.no_color = true,
                .@"log-filter" => self.commands.log_filter = true,
                .@"no-log-prefix" => self.commands.prefix = false,
                .timestamps => self.commands.timestamps = true,
                .@"no-up" => self.watch.no_up = true,
                .@"no-start" => self.no_start = eq(u8, token.value, "true"),
                // Compose v5.8.1 cmd/compose/up.go installs AlwaysOkPrompt.
                // Wick's local up path has no confirmation prompts.
                .yes => {},
                .quiet, .@"quiet-build", .@"quiet-pull" => self.setQuiet(flag, token.value),
                .prune => try self.setWatchPrune(token.value),
                .timeout => try self.setStopTimeout(op, token.value),
                .volumes => self.remove_volumes = true,
                .rmi => self.remove_images = try @import("remove_images.zig").Mode.parse(token.value),
                .@"remove-orphans" => {
                    if (!startup and op != .down) return error.Usage;
                    self.remove_orphans = eq(u8, token.value, "true");
                },
                .@"abort-on-container-exit", .@"abort-on-container-failure", .@"exit-code-from", .menu => self.setForegroundOption(flag, token.value),
                .attach, .@"no-attach", .@"attach-dependencies" => try self.setAttachment(arena, flag, token.value),
                .detach => {
                    if (detached) return error.Usage;
                    detached = true;
                },
                else => try self.startupFlag(arena, op, flag, token.value),
            }
        }
        try self.finishLifecycle(op, detached);
    }

    fn startupFlag(self: *Invocation, arena: Allocator, op: plan.Command, flag: ComposeFlag, value: Str) !void {
        switch (flag) {
            .scale => try self.scales.add(arena, value),
            .pull => self.commands.pull_policy = try @import("startup_pull.zig").Policy.parse(value),
            .@"renew-anon-volumes" => self.commands.renew_anonymous = true,
            .@"force-recreate", .@"no-recreate", .@"always-recreate-deps" => {
                try self.setRecreate(flag, value);
            },
            .wait, .watch => try self.setWaitWatch(op, flag == .wait, value),
            .@"wait-timeout" => self.wait_timeout_s =
                std.fmt.parseInt(i64, value, 10) catch return error.Usage,
            .@"no-deps" => self.selection.dependencies = eq(u8, value, "false"),
            .build, .@"no-build" => try self.setBuildMode(flag),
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

    fn setBuildMode(self: *Invocation, flag: ComposeFlag) !void {
        if (self.builds.mode != .auto) return error.Usage;
        self.builds.mode = if (flag == .build) .force else .never;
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

    fn setRecreate(self: *Invocation, flag: ComposeFlag, value: Str) !void {
        if (flag == .@"always-recreate-deps") {
            self.force_dependencies = eq(u8, value, "true");
        } else if (flag == .@"force-recreate") {
            if (self.preserve) return error.Usage;
            self.force = true;
        } else {
            std.debug.assert(flag == .@"no-recreate");
            if (self.force) return error.Usage;
            self.preserve = true;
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
        if (wait) self.wait_ready = true else self.watch.enabled = true;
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
            if (self.watch.enabled) return error.NotYetSupported;
        }
        if (self.watch.enabled and self.no_attach.count() != 0) return error.NotYetSupported;
        if (self.force_dependencies and self.preserve) return error.Usage;
        if (self.exit_code_from.len != 0 and !self.abort_on_failure) self.abort_on_exit = true;
        if (self.abort_on_exit and self.abort_on_failure) return error.Usage;
        if (self.abort_on_exit or self.abort_on_failure) {
            if (detached or self.wait_ready) return error.Usage;
            if (self.watch.enabled) return error.NotYetSupported;
        }
        if (self.watch.enabled) {
            if (detached or self.wait_ready or self.preserve) return error.Usage;
            if (self.watch.standalone and self.builds.mode == .auto) self.builds.mode = .force;
        }
        // Compose v5.8.1 cmd/compose/up.go returns backend.Create before
        // starting the watch, readiness or attachment loops.
        if (self.no_start) {
            self.watch.enabled = false;
            self.wait_ready = false;
            return;
        }
        self.foreground = op == .up and !self.watch.enabled and !detached and !self.wait_ready and !self.dry;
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
    if (options.progress == .plain or options.progress == .json) return false;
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

fn validateFilter(options: *const Invocation) !void {
    if (!options.commands.log_filter) return;
    if (!options.foreground and !options.commands.follow) return error.LiveLogStreamRequired;
    if (options.progress == .json or options.progress == .plain or options.progress == .quiet)
        return error.InteractiveProgressRequired;
    if (!@import("LogFilter.zig").available()) return error.InteractiveTerminalRequired;
}

fn runWithoutProject(options: *const Invocation, environ: std.process.Environ, colors: @import("../cli/help.zig").Color, out: *std.Io.Writer) !bool {
    if (options.version) |format| {
        try @import("version.zig").write(out, format);
        return true;
    }
    const pull = options.pull orelse return false;
    pull.warnDeprecated();
    if (!pull.preview) return false;
    const mode = if (pull.quiet) report.Mode.quiet else options.progress orelse .auto;
    try @import("../progress/preview.zig").run(mode, environ, colors);
    return true;
}

pub fn run(
    arena: std.mem.Allocator,
    args: []const [:0]const u8,
    host: Str,
    environ: std.process.Environ,
    out: *std.Io.Writer,
    code: *u8,
    colors: @import("../cli/help.zig").Color,
    diagnostic: *Diagnostic,
) !void {
    var options = Invocation{ .diagnostic = diagnostic };
    try options.parse(arena, args);
    try validateFilter(&options);
    if (try runWithoutProject(&options, environ, colors, out)) return;
    const run_volumes = try options.resolveRunVolumes(arena, environ);
    const files = &options.files;
    const selection = &options.selection;
    const builds = &options.builds;
    if (files.count == 0) try files.discover(options.cat == null);
    const inputs = try files.read(arena, diagnostic);
    if (options.cat) |page| {
        return @import("cat.zig").show(arena, environ, colors, page, inputs[0], out);
    }
    const dir = std.fs.path.dirname(files.paths[0]) orelse ".";
    const absolute = c.realpath((try arena.dupeSentinel(u8, dir, 0)).ptr, null) orelse
        return error.ProjectDirectory;
    defer c.free(absolute);
    const fallback = std.fs.path.basename(std.mem.span(absolute));
    var vars = @import("Variables.zig"){ .arena = arena, .host = environ };
    vars.interpolate = options.interpolate;
    try vars.resolveWorkingDirectory();
    try @import("dotenv.zig").project(&vars, std.mem.span(absolute), options.env_files.items);
    const parallel = options.parallel orelse if (vars.lookup("COMPOSE_PARALLEL_LIMIT")) |value|
        try parallelLimit(value)
    else
        wire.parallel_default;
    try selection.environment(arena, vars.lookup("COMPOSE_PROFILES") orelse "");
    try options.resolveOrphans(&vars);
    var result = try model.normalizeFiles(arena, inputs, .{
        .scope = options.scope(),
        .selection = selection,
        .variables = &vars,
        .list_variables = options.output == .variables,
        .variable_names = !options.normalize_defaults,
        .resolve_labels = (options.command == null and options.pull == null) or selection.mode == .startup,
        .resolve_files = options.resolve_files,
        .check_consistency = options.check_consistency,
        .resolve_paths = options.resolve_paths,
        .raw_config = options.rawConfig(),
        .normalize_defaults = options.normalize_defaults,
        .fallback = fallback,
        .directory = std.mem.span(absolute),
        .override = options.project,
        .diagnostic = &diagnostic.location,
        .run_volumes = run_volumes,
    });
    if (options.output == .variables) return renderConfig(arena, &options, &vars, &result, out);
    try validateForegroundServices(&options, selection);
    const live = beginProgress(&options, result.object.get("name").?.string, environ, colors);
    defer if (live) report.finish();
    if (options.pull) |pull| {
        const width = @import("pulls.zig").limit(parallel, selection.targets.count() != 0);
        return pull.run(arena, result.object.get("services").?.object, environ, width, out);
    }
    if (options.command) |op| {
        try options.resolveEnvironment(&vars, op);
        builds.directory = std.mem.span(absolute);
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
            .host = if (environ.getPosix("DOCKER_HOST") == null and !options.offline())
                try @import("../runtime/local.zig").manage(arena, environ, .start)
            else
                host,
            .environ = environ,
            .builds = builds.*,
            .policy = options.recreatePolicy(),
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
        try digests.resolveProject(arena, result.*, environ);
        if (options.lock_digests) {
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
    if (options.config_quiet) return;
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
            const services = result.object.get("services").?.object;
            for (services.keys()) |key| {
                const text = if (options.output == .images)
                    try model.imageName(arena, result.object, key)
                else
                    key;
                try out.print("{s}\n", .{text});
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
fn writeConfig(arena: Allocator, result: std.json.Value, path: Str, yaml: bool, out: *std.Io.Writer) !void {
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

    fn discover(self: *Files, include_override: bool) !void {
        const bases = [_][:0]const u8{
            "compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml",
        };
        const overrides = [_][:0]const u8{
            "compose.override.yml",        "compose.override.yaml",
            "docker-compose.override.yml", "docker-compose.override.yaml",
        };
        for (bases) |path| {
            if (c.access(path.ptr, c.F_OK) != 0) continue;
            try self.add(path);
            break;
        } else return error.ProjectNotFound;
        if (!include_override) return;
        for (overrides) |path| {
            if (c.access(path.ptr, c.F_OK) != 0) continue;
            try self.add(path);
            break;
        }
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
        &.{ "--progress=json", "pull", "--progress", "quiet" },
        &.{ "build", "--progress" },
        &.{ "config", "--format" },
        &.{ "config", "--dry-run=invalid" },
        &.{ "config", "--services", "--images" },
        &.{ "start", "-t", "1" },
        &.{ "stop", "--remove-orphans" },
        &.{ "up", "-d", "-d" },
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
        try std.testing.expectEqual(i < 2, cmd.foreground);
    }
}

fn beginProgress(options: *Invocation, project: Str, environ: std.process.Environ, requested_color: @import("../cli/help.zig").Color) bool {
    const builds = &options.builds;
    const command = options.command;
    const colors = if (options.commands.no_color) @import("../cli/help.zig").Color.never else requested_color;
    if (options.foreground or command == .logs)
        options.commands.log_styles = report.logStyles(options.progress orelse .auto, environ, colors);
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
        const mode = if (quiet) report.Mode.quiet else options.progress orelse .auto;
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
    for ([_][:0]const u8{ "-v", "--volumes" }) |flag| {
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
    try t.expectError(error.Usage, cmd.parse(arena, &.{ "run", "--detach=false", "api" }));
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
    try t.expectError(error.Usage, cmd.parse(arena, &.{ "run", "--dry-run=false", "api" }));
    cmd = .{};
    try t.expectError(error.Usage, cmd.parse(arena, &.{ "run", "--dry-run=invalid", "api" }));
    cmd = .{};
    try t.expectError(error.Usage, cmd.parse(arena, &.{ "run", "api", "--dry-run" }));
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

test "Compose distinguishes unsupported operations from malformed invocations" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    for ([_]Args{
        &.{"scale"},
        &.{ "down", "--volumes=false" },
        &.{ "config", "--models" },
        &.{ "up", "--detach=false" },
    }) |args| {
        var cmd: Invocation = .{};
        try t.expectError(error.NotYetSupported, cmd.parse(storage.allocator(), args));
    }
    for ([_]Args{
        &.{"bogus"},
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
        if (table.handler == .unsupported) continue;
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

fn checkFlag(command: @import("../compat/compose/flags.zig").Command, spec: @import("../compat/compose/flags.zig").Spec, spelling: [:0]const u8) !void {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var argv: std.ArrayList([:0]const u8) = .empty;
    const arena = storage.allocator();
    if (command != .global) try argv.append(arena, @tagName(command));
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
        .status => "running",
        .filter => "status=running",
        .policy, .pull => "missing",
        .rmi => "all",
        .workdir => "/tmp",
        .@"env-from-file" => "vars.env",
        .publish => "18080:80",
        .volume => "data:/data",
        .@"cap-add" => "NET_BIND_SERVICE",
        .@"cap-drop" => "ALL",
        else => "1",
    });
    switch (command) {
        .global => try argv.append(arena, "version"),
        .run, .exec => try argv.appendSlice(arena, &.{ "api", "sh" }),
        .attach => try argv.append(arena, "api"),
        else => {},
    }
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
    try t.expectError(error.UnsupportedCapabilityDrop, invalid.parse(arena, &.{ "run", "--rm", "--cap-drop=NET_ADMIN", "app" }));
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
    try std.testing.expectError(error.Usage, cmd.parse(arena, &.{ "pull", "--progress=quiet", "--progress=json" }));
}

test "Compose reports the rejected flag and a usable help path without values" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const Case = struct { args: Args, err: anyerror, message: Str, help: Str };
    for ([_]Case{
        .{ .args = &.{ "config", "--models" }, .err = error.NotYetSupported, .message = "does not yet support --models.", .help = "compose config" },
        .{ .args = &.{ "up", "--detach=false" }, .err = error.NotYetSupported, .message = "--detach set to false", .help = "compose up" },
        .{ .args = &.{ "scale", "--help" }, .err = error.NotYetSupported, .message = "compose scale is not supported yet", .help = "compose" },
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
        "run", "--rm",          "-vdata:/replace", "--volume=external:/replace:ro",
        "-v",  "./src:/src:ro", "--volume",        "/scratch",
        "-v",  "unused:/other", "app",             "echo",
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
    const local_images = try removal.collect(arena, project.object, local.remove_images);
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
    const all_images = try removal.collect(arena, selected.object, all.remove_images);
    try t.expectEqual(3, all_images.len);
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
    const images = try removal.collect(arena, subset.object, targeted.remove_images);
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
    try t.expectError(error.NotYetSupported, cmd.parse(arena, &.{
        "up", "--abort-on-container-failure", "--watch",
    }));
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
