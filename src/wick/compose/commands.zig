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
    all: bool = false,
    no_trunc: bool = false,
    include_orphans: bool = true,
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
    cap_drop_all: bool = false,
    env: std.ArrayList(Str) = .empty,
    env_files: std.ArrayList(Str) = .empty,
    target: ?Str = null,

    pub fn parse(self: *Options, arena: Allocator, op: plan.Command, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        if (op == .attach) return self.parseAttach(arena, args, selection, diagnostic);
        if (op == .exec or op == .run) return self.process(arena, op, args, selection, diagnostic);
        selection.mode = .lifecycle;
        var scanner = @import("../compat/parser.zig").Compose.init(if (op == .ps) .ps else .logs, args).reportTo(diagnostic);
        var filter: Str = "";
        var quiet = false;
        while (try scanner.next()) |token| {
            const value = token.value;
            const flag = token.id orelse {
                try selection.targets.put(arena, value, .null);
                continue;
            };
            switch (flag) {
                .all => self.all = true,
                .@"no-trunc" => self.no_trunc = eq(value, "true"),
                .orphans => self.include_orphans = eq(value, "true"),
                .quiet => quiet = eq(value, "true"),
                .services => self.format = .services,
                .format => self.format = if (eq(value, "json")) .json else return error.Usage,
                .status => {
                    if (!eq(value, "running") and !eq(value, "created") and
                        !eq(value, "restarting") and !eq(value, "exited")) return error.Usage;
                    try self.statuses.append(arena, value);
                },
                .filter => filter = value,
                .index => try self.setIndex(value),
                // Compose v5.8.1 cmd/compose/ps.go and pkg/compose/logs.go:
                // dry-run still queries existing containers and reads logs.
                .@"dry-run" => {},
                .follow => self.follow = true,
                .@"log-filter" => self.log_filter = true,
                .@"no-log-prefix" => self.prefix = false,
                .@"no-color" => self.no_color = true,
                .timestamps => self.timestamps = true,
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
                .rm => self.remove = true,
                .@"remove-orphans" => self.remove_orphans = eq(value, "true"),
                .build => self.build = true,
                .pull => self.pull_policy = try @import("startup_pull.zig").Policy.parse(value),
                .name => {
                    if (value.len != 0) try wire.validateContainerName(value);
                    self.name = if (value.len == 0) null else value;
                },
                .label => {
                    // Compose v5.8.1 cmd/compose/run.go runRun requires KEY=VALUE.
                    const split = std.mem.findScalar(u8, value, '=') orelse return error.InvalidLabel;
                    try self.labels.put(arena, value[0..split], .{ .string = value[split + 1 ..] });
                },
                .@"service-ports" => self.service_ports = true,
                .@"use-aliases" => self.use_aliases = eq(value, "true"),
                .publish => try self.appendPublishedPort(arena, value),
                .volume => try self.appendVolume(arena, value),
                .@"cap-add" => try self.cap_add.add(value),
                .@"cap-drop" => {
                    if (!std.ascii.eqlIgnoreCase(value, "ALL")) return error.UnsupportedCapabilityDrop;
                    self.cap_drop_all = true;
                },
                .@"no-deps" => selection.dependencies = false,
                .@"no-recreate" => self.preserve_dependencies = true,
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
        if (op == .run and !self.dry and !self.remove and !self.detach) return error.Usage;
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
        // are exclusive. Use the same fixed-port specifications as services.
        try @import("resources.zig").ports(arena, .{ .array = ports });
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

    // Compose v5.8.1 pkg/compose/run.go applyRunOptions merges CLI additions
    // and drops into the target service. Wick accepts only ALL as a drop and
    // explicit reviewed additions, so the two supported sets cannot overlap.
    fn overrideCapabilities(self: Options, arena: Allocator, service: *Map) !void {
        if (self.cap_add.mask != 0) {
            var merged = self.cap_add;
            if (service.get("cap_add")) |caps| {
                for (caps.array.items) |item| try merged.add(item.string);
            }
            var buffer: [Capabilities.supported_count]Str = undefined;
            var additions = std.json.Array.init(arena);
            for (merged.values(&buffer)) |name| try additions.append(.{ .string = name });
            try service.put(arena, "cap_add", .{ .array = additions });
        }
        if (self.cap_drop_all) {
            var drops = std.json.Array.init(arena);
            try drops.append(.{ .string = "ALL" });
            try service.put(arena, "cap_drop", .{ .array = drops });
        }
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
        _ = service.orderedRemove("healthcheck");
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

    pub fn inspect(self: Options, arena: Allocator, op: plan.Command, project: Map, snapshot: wire.Snapshot, path: Str, response: *@import("../client.zig").Response, out: *std.Io.Writer) !u8 {
        const services = project.get("services").?.object;
        const name = project.get("name").?.string;
        var seen: Map = .empty;
        var matches: std.ArrayList(wire.Container) = .empty;
        if (op == .ps and self.format == .table) try out.writeAll("NAME\tSERVICE\tSTATE\tPORTS\n");
        for (snapshot.containers) |record| {
            const owner = record.owner orelse (if (op == .ps) record.external else null) orelse continue;
            if (!eq(owner.project, name)) continue;
            if (op != .ps or !self.include_orphans) {
                if (!services.contains(owner.service)) continue;
            }
            if (self.index) |index| if (owner.number != index) continue;
            if (op == .exec and owner.number != (self.index orelse 1)) continue;
            if (op != .ps) {
                try matches.append(arena, record);
                continue;
            }
            const state = if (record.restarting) "restarting" else @tagName(record.state);
            if (!self.matchesStatus(record, state)) continue;
            switch (self.format) {
                .quiet => try out.print("{s}\n", .{record.id}),
                .services => {
                    const slot = try seen.getOrPut(arena, owner.service);
                    if (slot.found_existing) continue;
                    slot.value_ptr.* = .null;
                    try out.print("{s}\n", .{owner.service});
                },
                .json => {
                    // Compose v5.8.1 cmd/formatter/container.go ID:
                    // JSON uses the formatter's truncation setting; quiet always uses full IDs.
                    const id = if (self.no_trunc) record.id else record.id[0..@min(12, record.id.len)];
                    try std.json.Stringify.value(.{
                        .ID = id,
                        .Name = record.name,
                        .Project = name,
                        .Service = owner.service,
                        .State = state,
                    }, .{}, out);
                    try out.writeByte('\n');
                },
                .table => {
                    try out.print("{s}\t{s}\t{s}\t", .{ record.name, owner.service, state });
                    if (record.state == .running) for (record.bindings, 0..) |b, i| {
                        if (i != 0) try out.writeAll(", ");
                        try out.print("{s}:{d}->{d}/{s}", .{ b.address.text(), b.host, b.guest, @tagName(b.protocol) });
                    };
                    try out.writeByte('\n');
                },
            }
        }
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
        .{ .run, &.{ "app", "--rm" } },
        .{ .logs, &.{"--tail=1&follow=true"} },
        .{ .logs, &.{"--since=1&follow=true"} },
        .{ .logs, &.{"--since="} },
        .{ .logs, &.{"--until=1&follow=true"} },
        .{ .logs, &.{"--until="} },
        .{ .logs, &.{"--until"} },
        .{ .logs, &.{"--until=1.1234567890"} },
        .{ .ps, &.{"--status=bad"} },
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
            .expected = "app\ndb\npending\nother\n",
        },
        .{
            .args = &.{ "-q", "--filter=status=running", "--filter=status=exited" },
            .expected = "db\n",
        },
        .{
            .args = &.{"--filter=status=exited"},
            .expected = "NAME\tSERVICE\tSTATE\tPORTS\ndb\tdb\texited\t\n",
        },
        .{
            .args = &.{ "--format=json", "--filter=status=exited" },
            .expected = "{\"ID\":\"db\",\"Name\":\"db\",\"Project\":\"trial\"," ++
                "\"Service\":\"db\",\"State\":\"exited\"}\n",
        },
        .{ .args = &.{ "-q", "--filter=" }, .expected = "app\nother\n" },
        .{
            .args = &.{ "-aq", "--orphans=false", "--filter=status=running" },
            .expected = "app\n",
        },
        .{ .args = &.{ "-aq", "--filter=status=" }, .expected = "" },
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
