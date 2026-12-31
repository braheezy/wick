// Docker Compose 5.8.1 ps, logs, exec and run. Arguments after the service
// in exec/run belong to the guest and never pass through lifecycle parsing.
const std = @import("std");
const wire = @import("wire.zig");
const plan = @import("plan.zig");
const stream = @import("stream.zig");
const Capabilities = @import("../container/capabilities.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub const Options = struct {
    control: @import("control.zig").Options = .{},
    commit: @import("commit.zig") = .{},
    copy: @import("copy.zig") = .{},
    port: @import("inspection.zig").Port = .{},
    all: bool = false,
    no_trunc: bool = false,
    include_orphans: bool = true,
    fileless: bool = false,
    ps_template: ?Str = null,
    format: enum { table, quiet, services, json } = .table,
    statuses: std.ArrayList(Str) = .empty,
    follow: bool = false,
    prefix: bool = true,
    no_color: bool = false,
    log_filter: bool = false,
    renew_anonymous: bool = false,
    log_styles: [2]@import("../progress/report.zig").LogStyle = @splat(.plain),
    timestamps: bool = false,
    tail: Str = "all",
    since_ns: ?u64 = null,
    until_ns: ?u64 = null,
    index: ?u16 = null,
    log_index: i64 = 0,
    log_service_count: usize = 0,
    argv: []const Str = &.{},
    entrypoint: ?std.json.Value = null,
    name: ?Str = null,
    labels: Map = .empty,
    directory: Str = "",
    user: Str = "",
    no_tty: bool = false,
    no_tty_set: bool = false,
    tty_override: ?bool = null,
    interactive_set: bool = false,
    interactive: bool = true,
    detach: bool = false,
    privileged: bool = false,
    quiet: bool = false,
    quiet_build: bool = false,
    quiet_pull: bool = false,
    detach_keys: Str = "",
    sig_proxy: bool = true,
    dry: bool = false,
    remove: bool = false,
    remove_orphans: ?bool = null,
    build: bool = false,
    preserve_dependencies: bool = false,
    pull_policy: ?@import("startup_pull.zig").Policy = null,
    service_ports: bool = false,
    use_aliases: bool = false,
    published_ports: ?std.json.Array = null,
    volume_args: std.ArrayList(Str) = .empty,
    run_volumes: std.ArrayList(std.json.Value) = .empty,
    cap_add: Capabilities = .{},
    cap_drop: Capabilities.Drops = .{},
    env: std.ArrayList(Str) = .empty,
    env_files: std.ArrayList(Str) = .empty,
    target: ?Str = null,

    pub fn parse(self: *Options, arena: Allocator, op: plan.Command, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        if (op == .attach) return self.parseAttach(arena, args, selection, diagnostic);
        if (op == .exec or op == .run) return self.process(arena, op, args, selection, diagnostic);
        selection.mode = .lifecycle;
        if (op == .commit) {
            self.commit.dry = self.dry;
            try self.commit.parse(arena, args, selection, diagnostic);
            self.dry = self.commit.dry;
            if (self.commit.index != 0) self.index = self.commit.index;
            return;
        }
        if (op == .cp or op == .@"export") {
            self.copy.dry = self.dry;
            if (op == .cp)
                try self.copy.parse(arena, args, selection, diagnostic)
            else
                try self.copy.parseExport(arena, args, selection, diagnostic);
            self.dry = self.copy.dry;
            return;
        }
        if (op == .port or op == .images) return self.parseInspection(arena, op, args, selection, diagnostic);
        return self.parseReports(arena, op, args, selection, diagnostic);
    }

    fn parseReports(self: *Options, arena: Allocator, op: plan.Command, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        var scanner = @import("../compat/parser.zig").Compose.init(switch (op) {
            .top => .top,
            .ps => .ps,
            .events => .events,
            .logs => .logs,
            else => unreachable,
        }, args).reportTo(diagnostic);
        var filter: Str = "";
        var services = false;
        var quiet = false;
        while (try scanner.next()) |token| {
            const value = token.value;
            const flag = token.id orelse {
                if (op == .logs) self.log_service_count += 1;
                try selection.targets.put(arena, value, .null);
                continue;
            };
            switch (flag) {
                .all => self.all = eq(value, "true"),
                .@"no-trunc" => self.no_trunc = eq(value, "true"),
                .orphans => self.include_orphans = eq(value, "true"),
                .quiet => quiet = eq(value, "true"),
                .services => services = eq(value, "true"),
                .format => {
                    self.format = if (eq(value, "json")) .json else .table;
                    self.ps_template = try @import("ps.zig").pattern(arena, value);
                },
                .status => try self.statuses.append(arena, value),
                .filter => filter = value,
                // Compose v5.8.1 cmd/compose/logs.go only filters positive indices.
                .index => self.log_index = std.fmt.parseInt(i64, value, 0) catch return error.Usage,
                // Compose v5.8.1 cmd/compose/ps.go and pkg/compose/logs.go:
                // dry-run still queries existing containers and reads logs.
                .@"dry-run" => {},
                .json => self.format = if (eq(value, "true")) .json else .table,
                .follow => self.follow = eq(value, "true"),
                .@"log-filter" => self.log_filter = eq(value, "true"),
                .@"no-log-prefix" => self.prefix = !eq(value, "true"),
                .@"no-color" => self.no_color = eq(value, "true"),
                .timestamps => self.timestamps = eq(value, "true"),
                .since => self.since_ns = try @import("log_since.zig").parse(value),
                .until => self.until_ns = try @import("log_since.zig").parse(value),
                .tail => {
                    if (!eq(value, "all")) _ = try decimal(u32, value);
                    self.tail = value;
                },
                else => return error.NotYetSupported,
            }
        }
        // Compose v5.8.1 cmd/compose/ps.go runPs: explicit services always limit ps.
        if (selection.targets.count() != 0) self.include_orphans = false;
        if (services) self.format = .services;
        if (quiet) self.format = .quiet;
        try self.addStatusFilter(arena, filter);
    }

    // Compose v5.8.1 cmd/compose/ps.go parseFilter appends the final scalar
    // filter to the status array. Unknown status values match no container.
    fn addStatusFilter(self: *Options, arena: Allocator, filter: Str) !void {
        if (filter.len == 0) return;
        const split = std.mem.findScalar(u8, filter, '=') orelse return error.Usage;
        if (!eq(filter[0..split], "status")) return error.UnsupportedFilter;
        try self.statuses.append(arena, filter[split + 1 ..]);
    }

    fn matchesStatus(self: Options, record: wire.Container, state: Str) bool {
        if (self.statuses.items.len == 0) return self.all or record.state == .running;
        for (self.statuses.items) |status| {
            if (eq(status, state)) return true;
        }
        return false;
    }

    fn parseInspection(self: *Options, arena: Allocator, op: plan.Command, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        const Scanner = @import("../compat/parser.zig").Compose;
        var scanner = Scanner.init(if (op == .port) .port else .images, args).reportTo(diagnostic);
        var quiet = false;
        while (try scanner.next()) |token| {
            const value = token.value;
            const flag = token.id orelse {
                if (op == .images or selection.targets.count() == 0) {
                    try selection.targets.put(arena, value, .null);
                } else {
                    if (self.port.target != null) return error.Usage;
                    self.port.target = try decimal(u16, value);
                }
                continue;
            };
            switch (flag) {
                .@"dry-run" => {},
                .index => if (eq(value, "0")) {
                    self.index = null;
                } else try self.setIndex(value),
                .protocol => try self.port.setProtocol(value),
                .format => self.format = if (eq(value, "json")) .json else if (eq(value, "table")) .table else return error.Usage,
                .quiet => quiet = eq(value, "true"),
                else => return error.NotYetSupported,
            }
        }
        if (op == .port and selection.targets.count() != 1) return error.Usage;
        if (quiet) self.format = .quiet;
    }

    fn parseAttach(self: *Options, arena: Allocator, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        selection.mode = .lifecycle;
        var scanner = @import("../compat/parser.zig").Compose.init(.attach, args).reportTo(diagnostic);
        var keys: Str = "";
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                if (self.target != null) return error.Usage;
                self.target = token.value;
                try selection.targets.put(arena, token.value, .null);
                continue;
            };
            switch (flag) {
                .index => {
                    if (eq(token.value, "0")) {
                        self.index = null;
                    } else try self.setIndex(token.value);
                },
                .@"no-stdin" => self.interactive = !eq(token.value, "true"),
                .@"dry-run" => self.dry = eq(token.value, "true"),
                .@"sig-proxy" => self.sig_proxy = eq(token.value, "true"),
                .@"detach-keys" => keys = token.value,
                else => return error.NotYetSupported,
            }
        }
        if (self.target == null) return error.Usage;
        self.detach_keys = try @import("../runtime/detach_keys.zig").parse(arena, keys);
    }

    fn setIndex(self: *Options, raw: Str) !void {
        self.index = try decimal(u16, raw);
        if (self.index.? == 0 or self.index.? > wire.slots) return error.Usage;
    }

    pub fn setQuiet(self: *Options, flag: @import("../compat/compose/flags.zig").Flag, value: Str) void {
        const enabled = eq(value, "true");
        switch (flag) {
            .quiet => self.quiet = enabled,
            .@"quiet-build" => self.quiet_build = enabled,
            .@"quiet-pull" => self.quiet_pull = enabled,
            else => unreachable,
        }
    }

    fn setUser(self: *Options, op: plan.Command, value: Str) !void {
        const identity = @import("../container/identity.zig");
        if (op == .exec) {
            _ = try identity.execSpec(value);
        } else {
            _ = try identity.Spec.parse(value);
        }
        self.user = value;
    }

    fn setRunName(self: *Options, value: Str) !void {
        if (value.len == 0) {
            self.name = null;
            return;
        }
        try wire.validateContainerName(value);
        self.name = value;
    }

    fn process(self: *Options, arena: Allocator, op: plan.Command, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        selection.mode = if (op == .run) .startup else .lifecycle;
        var scanner = @import("../compat/parser.zig").Compose.init(if (op == .run) .run else .exec, args).reportTo(diagnostic);
        while (try scanner.next()) |token| {
            const value = token.value;
            const flag = token.id orelse {
                return self.finishProcess(arena, op, selection, value, scanner.rest);
            };
            switch (flag) {
                .index => try self.setIndex(value),
                .rm => self.remove = eq(value, "true"),
                .@"remove-orphans" => self.remove_orphans = eq(value, "true"),
                .build => self.build = eq(value, "true"),
                .pull => self.pull_policy = try @import("startup_pull.zig").Policy.parse(value),
                .name => try self.setRunName(value),
                .label => {
                    // Compose v5.8.1 cmd/compose/run.go runRun requires KEY=VALUE.
                    const split = std.mem.findScalar(u8, value, '=') orelse return error.InvalidLabel;
                    try self.labels.put(arena, value[0..split], .{ .string = value[split + 1 ..] });
                },
                .@"service-ports" => self.service_ports = eq(value, "true"),
                .@"use-aliases" => self.use_aliases = eq(value, "true"),
                .publish => try self.appendPublishedPort(arena, value),
                .volume => try self.appendVolume(arena, value),
                .@"cap-add" => try self.cap_add.add(value),
                .@"cap-drop" => try self.cap_drop.add(value),
                .@"no-deps" => selection.dependencies = !eq(value, "true"),
                .@"no-recreate" => self.preserve_dependencies = eq(value, "true"),
                .detach => self.detach = eq(value, "true"),
                // Compose v5.8.1 cmd/compose/exec.go: ExecOptions.Privileged.
                .privileged => self.privileged = eq(value, "true"),
                .quiet, .@"quiet-build", .@"quiet-pull" => self.setQuiet(flag, value),
                .@"dry-run" => self.dry = eq(value, "true"),
                .@"no-tty" => {
                    self.no_tty = eq(value, "true");
                    self.no_tty_set = true;
                },
                // Compose v5.8.1 cmd/compose/exec.go registers hidden tty
                // independently of noTty and never reads its value.
                .tty => if (op == .run) {
                    self.tty_override = eq(value, "true");
                },
                .interactive => {
                    self.interactive = eq(value, "true");
                    self.interactive_set = true;
                },
                .user => try self.setUser(op, value),
                .entrypoint => {
                    self.entrypoint = try @import("command.zig").normalize(arena, .{ .string = value });
                },
                .workdir => {
                    if (!std.fs.path.isAbsolute(value)) return error.InvalidDirectory;
                    self.directory = value;
                },
                .env => {
                    if (std.mem.sliceTo(value, '=').len == 0) return error.InvalidEnvironment;
                    try self.env.append(arena, value);
                },
                .@"env-from-file" => try self.env_files.append(arena, value),
                else => return error.NotYetSupported,
            }
        }
        return error.Usage;
    }

    fn finishProcess(
        self: *Options,
        arena: Allocator,
        op: plan.Command,
        selection: *@import("profiles.zig").Selection,
        target: Str,
        args: []const [:0]const u8,
    ) !void {
        if (op == .run and self.no_tty_set and self.tty_override != null)
            return error.ConflictingTerminalFlags;
        if (op == .exec and args.len == 0) return error.Usage;
        if (self.labels.count() != 0) try @import("../container/labels.zig").validate(self.labels);
        try self.normalizePublishedPorts(arena);
        try selection.targets.put(arena, target, .null);
        self.target = target;
        const cmd = try arena.alloc(Str, args.len);
        for (cmd, args) |*dst, src| dst.* = src;
        self.argv = cmd;
    }

    fn appendVolume(self: *Options, arena: Allocator, value: Str) !void {
        if (self.volume_args.items.len == @import("../container/mount.zig").limit)
            return error.TooManyMounts;
        try self.volume_args.append(arena, value);
    }

    pub fn resolveVolumes(self: *Options, arena: Allocator, directory: Str, host: ?std.process.Environ) !void {
        for (self.volume_args.items) |raw| {
            try self.run_volumes.append(arena, try @import("resources.zig").runVolume(
                arena,
                raw,
                directory,
                host,
            ));
        }
    }

    fn appendPublishedPort(self: *Options, arena: Allocator, value: Str) !void {
        if (self.published_ports == null) self.published_ports = std.json.Array.init(arena);
        const ports = &self.published_ports.?;
        if (ports.items.len == @import("../network/publish.zig").per_service) return error.TooManyPorts;
        try ports.append(.{ .string = value });
    }

    fn normalizePublishedPorts(self: *Options, arena: Allocator) !void {
        const ports = self.published_ports orelse return;
        if (self.service_ports) return error.ConflictingPublishOptions;
        // Compose v5.8.1 cmd/compose/run.go: --publish and --service-ports
        // are exclusive. Use the same port specifications as services.
        self.published_ports = try @import("resources.zig").ports(arena, .{ .array = ports }, .launch);
    }

    fn decimal(comptime T: type, raw: Str) !T {
        for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.Usage;
        return std.fmt.parseInt(T, raw, 10) catch error.Usage;
    }

    // The normalized project gives command overrides the same shell and
    // project lookup as Compose interpolation. Resolve before engine access.
    pub fn resolveEnvironment(self: *Options, vars: *@import("Variables.zig"), op: plan.Command) !void {
        if (op != .run and op != .exec) return;
        if (self.env.items.len == 0 and self.env_files.items.len == 0) return;
        const resolved = try @import("dotenv.zig").command(
            vars,
            self.env.items,
            self.env_files.items,
            op == .exec,
        );
        const pairs = try plan.environmentPairs(vars.arena, .{ .object = resolved });
        self.env.clearRetainingCapacity();
        try self.env.appendSlice(vars.arena, pairs);
    }

    // Compose v5.8.1 pkg/compose/run.go applyRunOptions applies CLI
    // additions first, then named drops. ALL only removes the default set.
    fn overrideCapabilities(self: Options, arena: Allocator, service: *Map) !void {
        if (self.cap_add.mask == 0 and self.cap_drop.empty()) return;
        var added = self.cap_add;
        var dropped: Capabilities.Drops = .{};
        if (service.get("cap_add")) |caps| {
            for (caps.array.items) |item| try added.add(item.string);
        }
        if (service.get("cap_drop")) |caps| {
            for (caps.array.items) |item| try dropped.add(item.string);
        }
        dropped.named &= ~@as(u64, self.cap_add.mask);
        dropped.named |= self.cap_drop.named;
        dropped.all = dropped.all or self.cap_drop.all;
        added.mask &= ~self.cap_drop.low();
        var additions: [Capabilities.supported_count]Str = undefined;
        var drops: Capabilities.Drops.Buffer = @splat("");
        try setCapabilities(arena, service, "cap_add", added.values(&additions));
        try setCapabilities(arena, service, "cap_drop", dropped.values(&drops));
    }

    fn setCapabilities(arena: Allocator, service: *Map, key: Str, names: []const Str) !void {
        if (names.len == 0) {
            _ = service.orderedRemove(key);
            return;
        }
        var list = std.json.Array.init(arena);
        for (names) |name| try list.append(.{ .string = name });
        try service.put(arena, key, .{ .array = list });
    }

    // Compose v5.8.1 cmd/compose/{run,exec}.go. Run has a stdin fallback
    // only when neither terminal nor interactive flags were explicit.
    pub fn terminal(self: Options, op: plan.Command) bool {
        if (self.tty_override) |enabled| return enabled;
        if (self.no_tty_set) return !self.no_tty;
        if (op == .run and !self.interactive_set and std.c.isatty(0) != 1) return false;
        return std.c.isatty(1) == 1;
    }

    pub fn override(self: Options, arena: Allocator, services: Map) !void {
        const service = &services.getPtr(self.target.?).?.object;
        try self.overrideCapabilities(arena, service);
        // Compose v5.8.1 run overrides the service stdin_open setting.
        try service.put(arena, "stdin_open", .{ .bool = self.interactive });
        const tty = self.terminal(.run);
        try service.put(arena, "tty", .{ .bool = tty });
        // Compose v5.8.1 cmd/compose/run.go replaces service ports with
        // explicit --publish mappings. -P retains the service bindings.
        if (self.published_ports) |ports| {
            try service.put(arena, "ports", .{ .array = ports });
        } else if (!self.service_ports) {
            _ = service.orderedRemove("ports");
        }
        _ = service.orderedRemove("container_name");
        if (self.name) |name| try service.put(arena, "container_name", .{ .string = name });
        if (self.labels.count() != 0) {
            try @import("labels.zig").mergeOverrides(arena, service, self.labels);
        }
        // Compose v5.8.1 pkg/compose/run.go doPrepareRun retains the
        // service probe and clears automatic restarts for every one-off.
        _ = service.orderedRemove("restart");
        try service.put(arena, "scale", .{ .integer = 1 });
        if (self.directory.len != 0) try service.put(arena, "working_dir", .{ .string = self.directory });
        if (self.user.len != 0) try service.put(arena, "user", .{ .string = self.user });
        // Compose v5.8.1 pkg/compose/run.go applyRunOptions clears the
        // service command when an entrypoint override has no trailing arguments.
        if (self.entrypoint) |entrypoint| try service.put(arena, "entrypoint", entrypoint);
        if (self.argv.len != 0 or self.entrypoint != null) {
            var cmd = std.json.Array.init(arena);
            for (self.argv) |arg| try cmd.append(.{ .string = arg });
            try service.put(arena, "command", .{ .array = cmd });
        }
        if (self.env.items.len != 0) {
            var env: Map = if (service.get("environment")) |v| v.object else .empty;
            for (self.env.items) |pair| {
                const n = std.mem.findScalar(u8, pair, '=') orelse return error.InvalidEnvironment;
                try env.put(arena, pair[0..n], .{ .string = pair[n + 1 ..] });
            }
            try service.put(arena, "environment", .{ .object = env });
        }
    }

    fn inspectionOwner(self: Options, op: plan.Command, name: Str, services: Map, record: wire.Container) ?wire.Owner {
        const allow_external = op == .top or op == .ps or op == .port or op == .images;
        const owner = record.owner orelse (if (allow_external) record.external else null) orelse return null;
        if ((op == .port or op == .images or op == .commit) and owner.one_off_service != null) return null;
        if (!eq(owner.project, name)) return null;
        const key = if (op == .ps) owner.one_off_service orelse owner.service else owner.service;
        if ((op != .ps or !self.include_orphans) and !services.contains(key)) return null;
        if (self.log_index > 0 and owner.number != self.log_index) return null;
        if (self.index) |index| if (owner.number != index) return null;
        if (op == .exec and owner.number != (self.index orelse 1)) return null;
        return owner;
    }

    pub fn inspect(self: Options, arena: Allocator, op: plan.Command, project: Map, snapshot: wire.Snapshot, path: Str, response: *@import("../client.zig").Response, out: *std.Io.Writer) !u8 {
        const services = project.get("services").?.object;
        const name = project.get("name").?.string;
        var matches: std.ArrayList(wire.Container) = .empty;
        for (snapshot.containers) |record| {
            if (op == .cp or op == .@"export") {
                if (self.copy.matches(name, record)) try matches.append(arena, record);
                continue;
            }
            _ = self.inspectionOwner(op, name, services, record) orelse continue;
            if (op == .ps and !self.matchesStatus(record, @import("ps.zig").state(record))) continue;
            try matches.append(arena, record);
        }
        if (op == .ps) return @import("ps.zig").show(arena, matches.items, snapshot.container_list, path, response, self, out);
        if (op == .cp or op == .@"export") return self.copy.run(arena, matches.items, path, response, self.dry);
        if (op == .commit) return self.commit.run(arena, matches.items, path, response, self.dry);
        if (op == .top) return @import("top.zig").show(arena, matches.items, path, response, out);
        if (op == .port) return self.port.write(matches.items, out);
        if (op == .images) return @import("inspection.zig").images(arena, matches.items, path, response, self.format, out);
        if (op == .attach) return self.attachService(arena, path, response, matches.items);
        if (op == .exec) {
            if (matches.items.len != 1 or matches.items[0].state != .running or matches.items[0].restarting) return error.ServiceNotRunning;
            // Compose v5.8.1 pkg/compose/exec.go and dry-run API client:
            // resolve the running container, then skip both exec requests.
            if (self.dry) {
                if (!self.detach) return error.InteractiveExecInDryRun;
                return 0;
            }
            return stream.exec(arena, path, response, matches.items[0].id, self);
        }
        if (op == .logs) try stream.logs(arena, path, response, matches.items, self);
        return 0;
    }
    fn attachService(self: Options, arena: Allocator, path: Str, response: *@import("../client.zig").Response, matches: []const wire.Container) !u8 {
        var chosen: ?wire.Container = null;
        for (matches) |record| {
            if (record.state != .running or record.restarting) continue;
            if (chosen) |previous| {
                if (previous.owner.?.number <= record.owner.?.number) continue;
            }
            chosen = record;
        }
        const record = chosen orelse return error.ServiceNotRunning;
        // Compose v5.8.1 attach resolves the replica before rejecting dry-run,
        // even with --no-stdin. Never open an attachment or forward signals.
        if (self.dry) return error.InteractiveAttachInDryRun;
        return @import("../runtime/process.zig").attach(arena, path, .{
            .target = record.id,
            .interactive = self.interactive,
            .keys = self.detach_keys,
            .sig_proxy = self.sig_proxy,
        }, response);
    }
};

test "compose command validation stops at the guest command" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var selection: @import("profiles.zig").Selection = .{};
    var opts: Options = .{};
    try opts.parse(arena, .run, &.{ "--rm", "api", "test", "-t", "--no-deps" }, &selection, null);
    try std.testing.expect(selection.dependencies);
    try std.testing.expectEqualStrings("--no-deps", opts.argv[2]);
    for ([_]struct { plan.Command, []const [:0]const u8 }{
        .{ .exec, &.{ "--index=0", "api", "sh" } },
        .{ .exec, &.{"api"} },
        .{ .logs, &.{"--tail=1&follow=true"} },
        .{ .logs, &.{"--since=1&follow=true"} },
        .{ .logs, &.{"--since="} },
        .{ .logs, &.{"--until=1&follow=true"} },
        .{ .logs, &.{"--until="} },
        .{ .logs, &.{"--until"} },
        .{ .logs, &.{"--until=1.1234567890"} },
    }) |case| {
        var invalid: Options = .{};
        try std.testing.expectError(error.Usage, invalid.parse(arena, case[0], case[1], &selection, null));
    }
}

test "compose exec detach accepts both spellings and explicit false" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    for ([_]struct { []const [:0]const u8, bool }{
        .{ &.{ "-d", "web", "echo", "--detach" }, true },
        .{ &.{ "--detach", "web", "echo", "--detach" }, true },
        .{ &.{ "--detach=true", "web", "echo", "--detach" }, true },
        .{ &.{ "-d=false", "web", "echo", "--detach" }, false },
        .{ &.{ "-dT", "web", "echo", "--detach" }, true },
        .{ &.{ "-d", "--detach=false", "web", "echo", "--detach" }, false },
        .{ &.{ "web", "echo", "--detach" }, false },
    }) |case| {
        var selection: @import("profiles.zig").Selection = .{};
        var opts: Options = .{};
        try opts.parse(storage.allocator(), .exec, case[0], &selection, null);
        try std.testing.expectEqual(case[1], opts.detach);
        try std.testing.expectEqualStrings("--detach", opts.argv[1]);
    }
}

test "compose exec user flags stop at the service name" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    for ([_][]const [:0]const u8{
        &.{ "-T", "-u", "root", "web", "sh", "-u" },
        &.{ "--user", "root", "web", "sh", "-u" },
        &.{ "--user=root", "web", "sh", "-u" },
        &.{ "-uroot", "web", "sh", "-u" },
    }) |args| {
        var selection: @import("profiles.zig").Selection = .{};
        var opts: Options = .{};
        try opts.parse(storage.allocator(), .exec, args, &selection, null);
        try std.testing.expectEqualStrings("root", opts.user);
        try std.testing.expectEqualStrings("-u", opts.argv[1]);
    }
}

test "compose ps status filter selects snapshot rows before formatting" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"trial","services":{"app":{},"db":{},"pending":{},"loop":{}}}
    , .{});
    var records: [5]wire.Container = undefined;
    const names = [_]Str{ "app", "db", "pending", "loop", "other" };
    for (&records, names, 0..) |*record, name, i| {
        record.* = .{
            .id = name,
            .name = name,
            .owner = .{ .project = "trial", .service = name, .hash = "" },
            .state = switch (i) {
                1, 3 => .exited,
                2 => .created,
                else => .running,
            },
            .restarting = i == 3,
            .digest = null,
            .private = true,
            .published = false,
            .bound = false,
        };
    }
    const snapshot: wire.Snapshot = .{
        .containers = &records,
        .images = &.{},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const response = try arena.create(@import("../client.zig").Response);
    response.* = .{};
    for ([_]struct { args: []const [:0]const u8, expected: Str }{
        .{ .args = &.{ "-q", "--filter", "status=exited" }, .expected = "db\n" },
        .{ .args = &.{ "-aq", "--filter=status=running" }, .expected = "app\nother\n" },
        .{ .args = &.{ "--services", "--filter=status=created" }, .expected = "pending\n" },
        .{ .args = &.{ "-q", "--filter=status=restarting" }, .expected = "loop\n" },
        .{
            .args = &.{ "-q", "--status=running", "--filter=status=exited" },
            .expected = "app\ndb\nother\n",
        },
        .{
            .args = &.{ "-q", "--status=running", "--status=created", "--filter=status=exited" },
            .expected = "app\ndb\nother\npending\n",
        },
        .{
            .args = &.{ "-q", "--filter=status=running", "--filter=status=exited" },
            .expected = "db\n",
        },
        .{
            .args = &.{"--filter=status=exited"},
            .expected = "NAME\tIMAGE\tCOMMAND\tSERVICE\tCREATED\tSTATUS\tPORTS\ndb\t\t\tdb\t\texited\t\n",
        },
        .{ .args = &.{ "-q", "--filter=" }, .expected = "app\nother\n" },
        .{
            .args = &.{ "-aq", "--orphans=false", "--filter=status=running" },
            .expected = "app\n",
        },
        .{ .args = &.{ "-aq", "--filter=status=" }, .expected = "" },
        .{ .args = &.{ "-aq", "--status=unknown" }, .expected = "" },
        .{ .args = &.{ "-aq", "--filter=status=unknown" }, .expected = "" },
    }) |case| {
        var selection: @import("profiles.zig").Selection = .{};
        var opts: Options = .{};
        try opts.parse(arena, .ps, case.args, &selection, null);
        var output: std.Io.Writer.Allocating = .init(arena);
        try std.testing.expectEqual(0, try opts.inspect(
            arena,
            .ps,
            project.object,
            snapshot,
            "",
            response,
            &output.writer,
        ));
        try std.testing.expectEqualStrings(case.expected, output.written());
    }
    for ([_][:0]const u8{ "status", "name=app", "source=local" }) |filter| {
        var selection: @import("profiles.zig").Selection = .{};
        var opts: Options = .{};
        const expected = if (eq(filter, "status")) error.Usage else error.UnsupportedFilter;
        try std.testing.expectError(expected, opts.parse(
            arena,
            .ps,
            &.{ "--filter", filter },
            &selection,
            null,
        ));
    }
}
