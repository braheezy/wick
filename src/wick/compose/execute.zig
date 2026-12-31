// Only execute plans against Wick's pool endpoint. Container mutations use
// Engine v1.52 ContainerCreate/Start/Stop/Delete and full IDs from this session.
const std = @import("std");
const client = @import("../client.zig");
const model = @import("model.zig");
const bake = @import("bake.zig");
const preview = @import("preview.zig");
const plan = @import("plan.zig");
const wire = @import("wire.zig");
const anonymous = @import("anonymous.zig");
const remove_images = @import("remove_images.zig");
const report = @import("../progress/report.zig");
const Eager = @import("eager.zig");
const pulls = @import("pulls.zig");
const startup_pull = @import("startup_pull.zig");
const Limits = struct { startup: usize, images: usize };
const Str = []const u8;

pub const Options = struct {
    diagnostic: ?*@import("../compat/Diagnostic.zig") = null,
    commands: @import("commands.zig").Options,
    code: *u8,
    host: Str,
    environ: std.process.Environ,
    builds: bake.Options,
    parallel: u8,
    command: plan.Command,
    dry: bool,
    preview: preview.Options = .{},
    remove_volumes: bool = false,
    remove_images: remove_images.Mode = .none,
    policy: plan.Recreate = .{},
    wait_ready: bool = false,
    wait_timeout_s: u64 = 0,
    foreground: bool = false,
    no_start: bool = false,
    menu: bool = false,
    watch_entries: ?[]Entry = null,
    attach: std.json.ObjectMap = .empty,
    no_attach: std.json.ObjectMap = .empty,
    attach_dependencies: bool = false,
    abort: @import("ExitEvents.zig").Mode = .none,
    exit_code_from: Str = "",
    timeout_s: ?u8 = null,
    selection: *const @import("profiles.zig").Selection,
    scales: @import("replicas.zig").Overrides,

    fn waitTimeout(self: Options) ?u64 {
        return if (self.wait_ready and self.command != .start) self.wait_timeout_s else null;
    }

    fn limits(self: Options, parallelism: u8) Limits {
        return .{
            .startup = std.math.clamp(parallelism, 1, self.parallel),
            .images = pulls.limit(self.parallel, self.command != .up or self.selection.targets.count() != 0),
        };
    }
};

fn enablePreparation(options: Options, snapshot: wire.Snapshot, eager: *Eager, engine: *Engine, solve: *bake.Solve) void {
    if (options.command == .up and !options.no_start and snapshot.eager_images and options.parallel > 1 and !options.dry) {
        eager.width = @min(options.parallel, snapshot.parallelism, snapshot.capacity -| snapshot.containers.len, wire.parallel_max);
        engine.eager = eager;
        solve.eager = eager;
    }
}

fn buildOnly(
    arena: std.mem.Allocator,
    build_project: std.json.ObjectMap,
    options: Options,
    solve: *bake.Solve,
    out: *std.Io.Writer,
) !void {
    const build_services = build_project.get("services").?.object;
    const selection = try bake.Selection.explicit(build_services, options.builds);
    const bytes = try bake.document(arena, build_project, selection, options.builds);
    if (options.builds.print) return out.print("{s}\n", .{bytes});
    if (options.dry) try selection.describe(build_services, out);
    if (options.dry or !selection.any()) return;
    try verifyEngine(options.host);
    return solve.run(arena, build_project, selection, bytes);
}

pub fn run(
    arena: std.mem.Allocator,
    build_project: std.json.ObjectMap,
    options: Options,
    out: *std.Io.Writer,
) !void {
    var solve = bake.Solve{
        .host = options.host,
        .environ = options.environ,
        .opts = options.builds,
        .limit = options.parallel,
    };
    if (options.command == .build) return buildOnly(arena, build_project, options, &solve, out);
    const project = try options.selection.runtimeProject(arena, build_project);
    const services = project.get("services").?.object;
    try options.scales.apply(arena, services);
    try startup_pull.apply(arena, services, options.commands.pull_policy);
    const temporary = if (options.command == .run) options.commands.target else null;
    if (temporary != null) {
        if (!options.dry) {
            try @import("../runtime/terminal.zig").validateInput(
                options.commands.terminal(.run),
                options.commands.interactive,
            );
        }
        try options.commands.override(arena, services);
    }
    var storage: [wire.query_max]u8 = undefined;
    var query = std.Io.Writer.fixed(&storage);
    const startup = options.command == .up or options.command == .plan or options.command == .run;
    try prepareQuery(arena, project, &query, startup);
    if (options.command == .plan and options.preview.offline) {
        const empty = try preview.emptySnapshot(arena, project);
        return preview.run(arena, build_project, project, empty, options, out);
    }
    // A foreground menu can reconcile the project again while this engine
    // is live. Keep the pool-sized response off the nested call stacks.
    const engine = try arena.create(Engine);
    try engine.init(options.host, options.environ);
    engine.quiet_pull = options.commands.quiet_pull;
    var snapshot = try engine.read(arena, query.buffered());
    if (options.command == .ps or options.command == .logs or options.command == .exec or options.command == .attach) {
        options.code.* = try options.commands.inspect(arena, options.command, project, snapshot, engine.path, &engine.response, out);
        return;
    }
    try @import("sharing.zig").prepare(services, options, snapshot);
    if (options.command == .plan) return preview.run(arena, build_project, project, snapshot, options, out);
    // Preflight capacity, mounts and conflicts before touching any image.
    var steps = try plan.reconcile(arena, project, snapshot, options.command, options.policy, temporary);
    warnOrphans(project.get("name").?.string, snapshot, options.policy);
    var eager = Eager{ .path = engine.path, .steps = steps, .width = 0 };
    defer eager.finish();
    if (startup) {
        if (try prepareImages(arena, engine, &solve, &eager, .{
            .project = project,
            .build_project = build_project,
            .query = query.buffered(),
            .options = options,
            .temporary = temporary,
            .snapshot = &snapshot,
            .steps = &steps,
        }, out)) return;
    }
    if (options.no_start) steps = createSteps(steps);
    if (options.timeout_s) |seconds| {
        for (steps) |*step| step.grace_s = seconds;
    }
    if (options.command == .up) cached(snapshot);
    const cleanup = try Cleanup.collect(arena, engine, project, steps, options);
    if (options.dry) {
        try describe(steps, out);
    } else {
        try executePlan(arena, build_project, options, engine, snapshot, steps, out);
    }
    try cleanup.apply(engine, options.dry, out);
}

fn executePlan(
    arena: std.mem.Allocator,
    build_project: std.json.ObjectMap,
    options: Options,
    engine: *Engine,
    snapshot: wire.Snapshot,
    steps: []plan.Step,
    out: *std.Io.Writer,
) !void {
    const temporary = if (options.command == .run) options.commands.target else null;
    const limits = options.limits(snapshot.parallelism);
    // Resolve every selected create before pulling, stopping or removing
    // containers. A missing input must leave the running project intact.
    defer for (steps) |step| {
        if (step.request) |req| {
            if (req.sensitive_body) |bytes| @import("../container/runtime_secrets.zig").wipe(bytes);
        }
    };
    try resolveCreates(arena, engine, steps, options);
    if (options.command == .up or temporary != null) {
        if (!options.no_start) try checkPorts(snapshot, steps, options.diagnostic);
        try checkResources(arena, snapshot, steps, options.diagnostic);
    }
    var entries: [wire.slots]Entry = undefined;
    if (temporary) |key| {
        options.code.* = try runOneOff(arena, engine, steps, &entries, limits, .{
            .key = key,
            .detach = options.commands.detach,
            .interactive = options.commands.interactive,
            .tty = options.commands.terminal(.run),
        }, out);
    } else if (options.no_start) {
        try createOnly(engine, steps, limits.images);
    } else if (options.foreground) {
        try foreground(arena, build_project, steps, engine, limits, &entries, options);
    } else {
        try detached(arena, steps, engine, limits, options, &entries);
    }
}

// Compose v5.8.1 cmd/compose/up.go calls Create without Start. Reduce the
// final plan after any image refresh so dry-run and execution agree.
fn createSteps(steps: []plan.Step) []plan.Step {
    var count: usize = 0;
    for (steps) |step| {
        switch (step.action) {
            .start, .wait, .healthy => continue,
            .restart => unreachable,
            .pull, .keep, .stop, .remove, .create => {},
        }
        steps[count] = step;
        count += 1;
    }
    return steps[0..count];
}

test "create-only preserves replacement order without starts or dependency gates" {
    var steps = [_]plan.Step{
        .{ .action = .pull, .service = "db" },
        .{ .action = .stop, .service = "db" },
        .{ .action = .remove, .service = "db" },
        .{ .action = .create, .service = "db" },
        .{ .action = .start, .service = "db" },
        .{ .action = .healthy, .service = "db" },
        .{ .action = .start, .service = "job", .id = "existing" },
        .{ .action = .wait, .service = "job" },
        .{ .action = .create, .service = "web" },
        .{ .action = .start, .service = "web" },
    };
    const result = createSteps(&steps);
    const expected = [_]plan.Action{ .pull, .stop, .remove, .create, .create };
    try std.testing.expectEqual(expected.len, result.len);
    for (expected, result) |action, step| try std.testing.expectEqual(action, step.action);
    try std.testing.expectEqualStrings("web", result[4].service);
}

fn createOnly(engine: *Engine, steps: []const plan.Step, width: usize) !void {
    const first = try pulls.prefix(steps, engine, width);
    var created: [wire.slots][64]u8 = undefined;
    var count: usize = 0;
    errdefer while (count != 0) {
        count -= 1;
        engine.mutate(.remove, &created[count], 0) catch |err| {
            std.log.warn("rollback remove {s}: {t}", .{ &created[count], err });
        };
    };
    for (steps[first..]) |step| switch (step.action) {
        .keep => {},
        .stop, .remove => try mutateStep(engine, step),
        .create => {
            std.debug.assert(count < created.len);
            var job = Launch{ .request = step.request.?, .replacement = step.replacement };
            job.reserve(engine.path);
            if (job.failure) |err| return err;
            created[count] = job.id.?;
            count += 1;
        },
        .pull, .start, .restart, .wait, .healthy => unreachable,
    };
}

// The snapshot has passed reconciliation validation. Warnings never
// influence which validated owners the planner is allowed to remove.
fn warnOrphans(project: Str, snapshot: wire.Snapshot, policy: plan.Recreate) void {
    const declared = policy.warn_orphans orelse return;
    for (snapshot.containers) |container| {
        const owner = container.owner orelse continue;
        if (!std.mem.eql(u8, owner.project, project)) continue;
        if (plan.isOrphan(container, declared)) {
            std.log.warn("Found orphan container {s}; use --remove-orphans to clean it up", .{
                container.name,
            });
        }
    }
}

fn detached(
    arena: std.mem.Allocator,
    steps: []const plan.Step,
    engine: *Engine,
    limits: Limits,
    options: Options,
    entries: *[wire.slots]Entry,
) !void {
    const active = try apply(steps, engine, limits, options.waitTimeout(), entries);
    if (options.command == .start and options.wait_ready) {
        // Readiness failure leaves existing services available for inspection.
        try waitReady(engine, active, options.wait_timeout_s);
    }
    if (options.watch_entries) |entries_to_update| updateWatchEntries(entries_to_update, active);
    if (options.command == .up) try endpoints(arena, engine, active);
}

// Only replace IDs returned by this invocation's watch reconciliation. An
// unrelated external replacement must never become this client's stop target.
fn updateWatchEntries(entries: []Entry, applied: []const Entry) void {
    for (entries) |*entry| {
        for (applied) |replacement| {
            if (replacement.origin != .created) continue;
            if (entry.number != replacement.number) continue;
            if (!std.mem.eql(u8, entry.service, replacement.service)) continue;
            entry.id = replacement.id;
            entry.completed = replacement.completed;
            break;
        }
    }
}

const Cleanup = struct {
    volumes: []const Str = &.{},
    images: []const Str = &.{},

    fn collect(
        arena: std.mem.Allocator,
        engine: *Engine,
        project: std.json.ObjectMap,
        steps: []const plan.Step,
        options: Options,
    ) !Cleanup {
        if (options.command != .down) return .{};
        return .{
            .images = try remove_images.collect(arena, project, options.remove_images),
            .volumes = if (options.remove_volumes)
                try anonymous.collect(arena, engine, project, steps)
            else
                &.{},
        };
    }

    fn apply(self: Cleanup, engine: *Engine, dry: bool, out: *std.Io.Writer) !void {
        const volumes = anonymous.removeVolumes(engine, self.volumes, dry, out);
        const images = remove_images.apply(engine, self.images, dry, out);
        try volumes;
        try images;
    }
};

const OneOff = struct { key: Str, detach: bool, interactive: bool, tty: bool };

fn runOneOff(
    arena: std.mem.Allocator,
    engine: *Engine,
    steps: []plan.Step,
    entries: *[wire.slots]Entry,
    limits: Limits,
    options: OneOff,
    out: *std.Io.Writer,
) !u8 {
    // The target is the sole root of this dependency closure. Keep its
    // create/start pair out of detached parallel batches.
    if (steps.len < 2) return error.InvalidRunPlan;
    const last = steps.len - 2;
    const target = steps[last];
    if (target.action != .create or !std.mem.eql(u8, options.key, target.service) or
        steps[last + 1].action != .start) return error.InvalidRunPlan;
    _ = try apply(steps[0..last], engine, limits, null, entries);
    const request = target.request.?;
    report.finish();
    if (options.detach) {
        try runDetached(engine, request, out);
        return 0;
    }
    defer anonymous.cleanup(engine, request.mounts_list);
    return @import("stream.zig").run(arena, engine.path, &engine.response, request, .{ .stdin = options.interactive, .tty = options.tty });
}

// A detached run returns the full Engine ID after startup succeeds. On a
// failed start, delete only the container created by this invocation.
fn runDetached(engine: *Engine, request: plan.Request, out: *std.Io.Writer) !void {
    const id = client.createLocal(engine.path, request.route, request.body, &engine.response) catch |err| {
        anonymous.cleanup(engine, request.mounts_list);
        return err;
    };
    engine.startContainer(&id, request.owner.service, request.owner.number) catch |err| {
        var buffer: [128]u8 = undefined;
        const route = try std.fmt.bufPrint(&buffer, "/containers/{s}?force=1", .{&id});
        _ = engine.response.request(engine.path, "DELETE", route, 204) catch |failure| {
            if (failure != error.RequestRejected or engine.response.status != 404)
                std.log.warn("one-off cleanup {s} failed with {t}", .{ &id, failure });
        };
        anonymous.cleanup(engine, request.mounts_list);
        return err;
    };
    try out.print("{s}\n", .{&id});
}

const Startup = struct {
    project: std.json.ObjectMap,
    build_project: std.json.ObjectMap,
    query: Str,
    options: Options,
    temporary: ?Str,
    snapshot: *wire.Snapshot,
    steps: *[]plan.Step,

    fn replan(self: Startup, arena: std.mem.Allocator, engine: *Engine) !void {
        self.snapshot.* = try engine.read(arena, self.query);
        self.steps.* = try plan.reconcile(
            arena,
            self.project,
            self.snapshot.*,
            self.options.command,
            self.options.policy,
            self.temporary,
        );
    }
};

// A refresh can change the image digest and the build selection. Defer
// speculative extraction until the refreshed plan is available.
fn prepareImages(
    arena: std.mem.Allocator,
    engine: *Engine,
    solve: *bake.Solve,
    eager: *Eager,
    startup: Startup,
    out: *std.Io.Writer,
) !bool {
    const options = startup.options;
    const services = startup.project.get("services").?.object;
    const build_services = startup.build_project.get("services").?.object;
    const refresh = try startup_pull.jobs(
        arena,
        services,
        startup.snapshot.images,
        options.builds,
        options.commands.pull_policy,
    );
    if (refresh.len != 0) {
        if (options.dry) {
            try startup_pull.describe(refresh, out);
            return true;
        }
        try pulls.run(engine, refresh, options.limits(startup.snapshot.parallelism).images, false);
        try startup.replan(arena, engine);
    }
    eager.steps = startup.steps.*;
    enablePreparation(options, startup.snapshot.*, eager, engine, solve);
    const selection = try bake.Selection.startupFor(
        build_services,
        services,
        startup.snapshot.images,
        options.builds,
    );
    if (!selection.any()) return false;
    const bytes = try bake.document(arena, startup.build_project, selection, options.builds);
    if (options.dry) {
        try selection.describe(build_services, out);
        try out.writeAll("replan after build\n");
        return true;
    }
    try solve.run(arena, startup.build_project, selection, bytes);
    try startup.replan(arena, engine);
    try verifyBuiltImages(services, startup.snapshot.*);
    return false;
}

fn verifyBuiltImages(services: std.json.ObjectMap, snapshot: wire.Snapshot) !void {
    for (services.values(), snapshot.images) |service, image| {
        if (@import("replicas.zig").count(service.object) == 0) continue;
        if ((service.object.contains("build") or model.neverPull(service.object)) and
            image.digest == null)
        {
            return error.BuildImageMissing;
        }
    }
}

fn resolveCreates(arena: std.mem.Allocator, engine: *Engine, steps: []plan.Step, options: Options) !void {
    for (steps) |*step| {
        if (step.action != .create) continue;
        try anonymous.resolve(arena, engine, &step.request.?, if (options.commands.renew_anonymous) null else step.previous_id);
        if (step.request.?.secrets.len == 0) continue;
        errdefer std.debug.print("services.{s}.secrets: ", .{step.service});
        try resolveSecrets(arena, &step.request.?, options.environ);
    }
}

pub fn describe(steps: []const plan.Step, writer: *std.Io.Writer) !void {
    for (steps) |step| {
        try writer.print("{s} {s}", .{ @tagName(step.action), step.service });
        if (step.number != 1) try writer.print("[{d}]", .{step.number});
        try writer.writeByte('\n');
    }
}

const Entry = struct {
    id: [64]u8,
    service: Str,
    number: u16,
    grace_s: u8,
    origin: enum { kept, resumed, created } = .created,
    completed: bool = false,
    preserve: bool = false,
};

// Retain the exact IDs from apply, including kept replicas. A replacement
// created by another invocation must never receive this client's stop.
fn foreground(
    arena: std.mem.Allocator,
    project: std.json.ObjectMap,
    steps: []const plan.Step,
    engine: *Engine,
    limits: Limits,
    entries: *[wire.slots]Entry,
    options: Options,
) !void {
    const logs = options.commands;
    const Signals = @import("Signals.zig");
    const pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (pipe) |fd| {
        _ = std.c.close(fd);
    };
    const signals = Signals.install(pipe[1]);
    defer signals.restore();
    // Match engine/Logs.zig receipt timestamps on the same Darwin host.
    const c = @import("c");
    const since = c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
    const active = try apply(steps, engine, limits, null, entries);
    try endpoints(arena, engine, active);
    report.finish();
    var abort_code: ?u8 = null;
    var events = @import("ExitEvents.zig"){
        .sources = &.{},
        .mode = options.abort,
        .exit_code_from = options.exit_code_from,
    };
    defer events.close();
    const targets = &options.selection.targets;
    if (!Signals.stopping.load(.acquire)) {
        const stream = @import("stream.zig");
        const sources = try logSources(arena, active, options, project.get("services").?.object);
        events.sources = sources;
        var watch = @import("watch.zig").Interactive{ .project = project, .config = options, .engine = engine };
        watch.config.watch_entries = active;
        defer watch.stop();
        abort_code = stream.follow(arena, engine.path, &engine.response, sources, .{
            .follow = true,
            .timestamps = logs.timestamps,
            .prefix = logs.prefix,
            .log_styles = logs.log_styles,
            .log_filter = logs.log_filter,
        }, .{
            .since = since,
            .cancel = pipe[0],
            .events = &events,
            .watch = if (options.menu) &watch else null,
        }) catch |err| switch (err) {
            error.Cancelled => null,
            error.MenuDetached => if (Signals.stopping.load(.acquire)) null else return,
            else => return err,
        };
    }
    const interrupted = Signals.stopping.load(.acquire);
    if (abort_code == null and !interrupted) return;
    options.code.* = events.result;
    // A closed terminal must not prevent service shutdown.
    report.restart();
    var i = active.len;
    var failed = false;
    while (i > 0) {
        i -= 1;
        const entry = &active[i];
        if (entry.completed) continue;
        // Compose v5.8.1 up.go stopApplication passes the explicit service
        // targets to stop.go. Dependencies outside those targets stay running.
        if (!interrupted and targets.count() != 0 and !targets.contains(entry.service)) continue;
        const task = report.start("stop", entry.service, entry.number);
        engine.mutate(.stop, &entry.id, entry.grace_s) catch |err| {
            if (err == error.RequestRejected and engine.response.status == 304) {
                task.done();
                continue;
            }
            task.fail(err);
            std.log.err("stop {s}-{d} failed with {t}", .{ entry.service, entry.number, err });
            failed = true;
            continue;
        };
        task.done();
    }
    if (failed) return error.StopFailed;
    try events.finish();
    options.code.* = events.result;
}

// Compose v5.8.1 pkg/compose/up.go monitors explicit service targets when
// present, otherwise the attached services. Keep hidden target followers
// for lifecycle observation without printing their output.
fn logSources(
    arena: std.mem.Allocator,
    active: []const Entry,
    options: Options,
    services: std.json.ObjectMap,
) ![]const @import("stream.zig").LogSource {
    const sources = try arena.alloc(@import("stream.zig").LogSource, active.len);
    const targets = options.selection.targets;
    var count: usize = 0;
    for (active) |*entry| {
        const selected = targets.count() == 0 or targets.contains(entry.service);
        // Compose v5.8.1 cmd/compose/up.go attachedServices: explicit
        // --attach overrides the YAML default, then --no-attach wins.
        const setting = services.get(entry.service).?.object.get("attach");
        const included = if (options.attach.count() == 0)
            (selected or options.attach_dependencies) and (setting == null or setting.?.bool)
        else
            options.attach.contains(entry.service);
        const visible = included and !options.no_attach.contains(entry.service);
        if (!visible and (targets.count() == 0 or !selected)) continue;
        sources[count] = .{
            .id = &entry.id,
            .service = entry.service,
            .number = entry.number,
            .abort_selected = selected,
            .completed = entry.completed,
            .visible = visible,
        };
        count += 1;
    }
    return sources[0..count];
}

// Detect missing descendants before replacement. The engine repeats
// the check against its pinned directory, independently of client input.
fn checkResources(arena: std.mem.Allocator, snapshot: wire.Snapshot, steps: []const plan.Step, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
    const root = snapshot.export_path orelse return;
    const sdk = @import("c");
    const mounts = @import("../container/mount.zig");
    var fd: i32 = -1;
    defer if (fd >= 0 and sdk.close(fd) != 0) std.process.exit(125);
    for (steps) |step| {
        if (step.action != .create and step.action != .start) continue;
        if (step.request == null) continue;
        for (step.request.?.mounts_list, 0..) |item, index| {
            if (!std.mem.eql(u8, item.Type, "bind")) continue;
            if (mounts.Guest.parse(item.Source) != null) continue;
            errdefer @import("sharing.zig").report(diagnostic, step.service, index, item.Source);
            if (snapshot.bind_home != null) continue;
            const relative = try mounts.relativeSource(root, item.Source);
            if (relative.len == 0) continue;
            if (fd < 0) {
                const path = try arena.dupeSentinel(u8, root, 0);
                fd = sdk.open(path.ptr, sdk.O_DIRECTORY | sdk.O_CLOEXEC | sdk.O_NOFOLLOW);
                if (fd < 0) return error.NoExport;
            }
            _ = mounts.isFile(fd, relative) catch return error.InvalidBindSource;
        }
    }
}

// The client and engine share a Mac. Probe new host addresses before
// teardown. The engine still owns the authoritative bind and rollback if
// another process races this check. macOS sys/socket.h and netinet/in.h.
fn checkPorts(snapshot: wire.Snapshot, steps: []const plan.Step, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
    const c = @import("c");
    var owned = std.StaticBitSet(2 * 65536).empty;
    for (snapshot.containers) |container| {
        if (container.state != .running) continue;
        for (container.bindings) |b| owned.set(b.key());
    }
    for (steps) |step| {
        if (step.action != .create and step.action != .start) continue;
        if (step.request == null) continue;
        for (step.request.?.bindings) |b| {
            if (owned.isSet(b.key())) continue;
            const fd = c.socket(c.AF_INET, if (b.protocol == .udp) c.SOCK_DGRAM else c.SOCK_STREAM, 0);
            if (fd < 0) return error.PortProbe;
            defer if (c.close(fd) != 0) std.process.exit(125);
            var addr = std.mem.zeroes(c.struct_sockaddr_in);
            addr.sin_family = c.AF_INET;
            addr.sin_len = @sizeOf(@TypeOf(addr));
            addr.sin_addr.s_addr = @bitCast(b.address.bytes());
            addr.sin_port = std.mem.nativeToBig(u16, b.host);
            const one: c_int = 1;
            if (b.protocol == .tcp and c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int)) != 0)
                return error.PortProbe;
            if (c.bind(fd, @ptrCast(&addr), addr.sin_len) != 0) {
                const reason = std.c.errno(-1);
                if (diagnostic) |d| {
                    d.location = .{ .service = step.service, .field = "ports" };
                    d.host_port = b.host;
                    d.host_ip = b.address.text();
                }
                return switch (reason) {
                    .ACCES, .PERM => error.PortPermissionDenied,
                    .ADDRINUSE => error.PortAlreadyInUse,
                    else => error.PortUnavailable,
                };
            }
            owned.set(b.key());
        }
    }
}

// Verify the Wick endpoint before starting a client-side BuildKit session.
pub fn verifyEngine(host: Str) !void {
    _ = try supportsSecrets(host);
}

pub fn supportsSecrets(host: Str) !bool {
    var storage = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer storage.deinit();
    const engine = try storage.allocator().create(Engine);
    try engine.init(host, null);
    return (try engine.read(storage.allocator(), wire.route)).runtime_secrets;
}

pub const Engine = struct {
    quiet_pull: bool = false,
    path: Str,
    response: client.Response = .{},
    eager: ?*Eager = null,

    env: ?std.process.Environ = null,
    pub fn init(self: *Engine, host: Str, env: ?std.process.Environ) !void {
        if (!std.mem.startsWith(u8, host, "unix:///")) return error.ExpectedWickSocket;
        self.* = .{ .env = env, .path = host["unix://".len..] };
    }

    pub fn read(self: *Engine, arena: std.mem.Allocator, route: Str) !wire.Snapshot {
        const data = try self.response.request(self.path, "GET", route, 200);
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, data, .{
            .allocate = .alloc_always,
        });
        if (std.mem.eql(u8, route, wire.route)) try plan.validate(arena, snapshot);
        if (std.mem.startsWith(u8, route, wire.images_query)) {
            var names = std.mem.splitScalar(u8, route[wire.images_query.len..], ',');
            for (snapshot.images) |image| {
                const expected = names.next() orelse return error.InvalidSnapshot;
                if (!std.mem.eql(u8, expected, image.name)) return error.InvalidSnapshot;
            }
            if (names.next() != null) return error.MissingImageStatus;
        }
        return snapshot;
    }

    pub fn pull(self: *Engine, image: Str) !void {
        try client.pull(self.path, image, &self.response, self.env orelse return error.MissingPullEnvironment);
    }

    fn create(self: *Engine, req: plan.Request) ![64]u8 {
        // Pulls are explicit plan steps. A disappearing local build must
        // never trigger a fallback registry request during container creation.
        return client.createLocal(self.path, req.route, req.body, &self.response);
    }

    // Engine API v1.52 ContainerWait. The server retains the connection
    // until exit, or replies immediately if the job already finished.
    fn wait(self: *Engine, id: Str, service: Str) !void {
        var buffer: [128]u8 = undefined;
        const route = try std.fmt.bufPrint(&buffer, "/containers/{s}/wait?condition=not-running", .{id});
        const previous = self.response.receive_timeout_s;
        defer self.response.receive_timeout_s = previous;
        self.response.receive_timeout_s = 300;
        const bytes = try self.response.request(self.path, "POST", route, 200);
        const result = try std.json.parseFromSlice(struct { StatusCode: u8 }, std.heap.page_allocator, bytes, .{});
        defer result.deinit();
        if (result.value.StatusCode != 0) {
            std.debug.print("{s} exited with status {d}\n", .{ service, result.value.StatusCode });
            return error.DependencyFailed;
        }
    }

    fn healthy(self: *Engine, id: Str, allow_unprobed: bool, task: report.Task) !void {
        self.response.health = task.event;
        defer self.response.health = null;
        var buffer: [128]u8 = undefined;
        const route = try std.fmt.bufPrint(&buffer, "/containers/{s}/{s}", .{ id, if (allow_unprobed) "wick-ready" else "wick-health" });
        const previous = self.response.receive_timeout_s;
        defer self.response.receive_timeout_s = previous;
        self.response.receive_timeout_s = 300;
        _ = self.response.request(self.path, "POST", route, 204) catch |err| {
            const failure = switch (err) {
                error.RequestRejected => error.DependencyNotHealthy,
                error.RequestTimeout => error.ReadinessTimeout,
                else => err,
            };
            const failed = report.Task{ .event = self.response.health.? };
            failed.fail(failure);
            return failure;
        };
    }

    fn startContainer(self: *Engine, id: Str, service: Str, number: u16) !void {
        // The final response follows guest setup. Plain and quiet modes
        // need the same dependency barrier even when they hide progress.
        self.response.extraction = .{
            .action = "extract",
            .name = service,
            .replica = number,
            .phase = .progress,
            .detail = "Extracting",
        };
        defer self.response.extraction = null;
        try self.mutate(.start, id, 0);
    }

    pub fn mutate(self: *Engine, action: plan.Action, id: Str, grace_s: u8) !void {
        const previous = self.response.receive_timeout_s;
        defer self.response.receive_timeout_s = previous;
        self.response.receive_timeout_s += grace_s;
        var timed: [32]u8 = undefined;
        var buffer: [128]u8 = undefined;
        const suffix: Str = switch (action) {
            .start => "/start",
            .stop, .restart => try std.fmt.bufPrint(&timed, "/{s}?t={d}", .{ @tagName(action), grace_s }),
            .remove => "",
            else => unreachable,
        };
        const method: Str = if (action == .remove) "DELETE" else "POST";
        const path = try std.fmt.bufPrint(&buffer, "/containers/{s}{s}", .{ id, suffix });
        _ = try self.response.request(self.path, method, path, 204);
    }
};

// The plan is topologically sorted. Stop before the first dependency on
// this batch, shared volume or repeated image (one preparation suffices).
fn batchLen(steps: []const plan.Step, limit: usize) usize {
    std.debug.assert(limit > 0 and limit <= wire.parallel_max);
    var n: usize = 0;
    while (n < limit and 2 * n < steps.len) : (n += 1) {
        const step = steps[2 * n];
        if (step.action != .create) break;
        std.debug.assert(steps[2 * n + 1].action == .start);
        const req = step.request.?;

        for (0..n) |i| {
            const earlier = steps[2 * i];
            if (std.mem.eql(u8, req.image, earlier.request.?.image)) return n;
            if (sharesVolume(req, earlier.request.?)) return n;
            for (req.dependencies) |dep| {
                if (std.mem.eql(u8, dep, earlier.service)) return n;
            }
        }
    }
    std.debug.assert(n > 0);
    return n;
}

// First use can seed a volume from the image. Preserve plan order for
// shared volumes even when their container paths differ.
fn sharesVolume(a: plan.Request, b: plan.Request) bool {
    for (a.mounts_list) |left| {
        if (!std.mem.eql(u8, left.Type, "volume")) continue;
        for (b.mounts_list) |right| {
            if (std.mem.eql(u8, right.Type, "volume") and std.mem.eql(u8, left.Source, right.Source)) return true;
        }
    }
    return false;
}

// Each thread borrows immutable plan bytes until join and uses a private
// HTTP response buffer. Keep the ID even when start fails.
const Launch = struct {
    replacement: ?plan.Replacement = null,
    request: plan.Request,
    thread: ?std.Thread = null,
    id: ?[64]u8 = null,
    failure: ?anyerror = null,

    fn allocateEngine(self: *Launch, path: Str, task: report.Task) ?*Engine {
        const engine = std.heap.page_allocator.create(Engine) catch |err| {
            task.fail(err);
            self.failure = err;
            return null;
        };
        engine.* = .{ .path = path };
        return engine;
    }

    fn reserve(self: *Launch, path: Str) void {
        const owner = self.request.owner;
        const create = report.beginTask(.{ .action = "create", .name = owner.service, .replica = owner.number, .reason = if (self.replacement) |why| @tagName(why) else "" });
        const engine = self.allocateEngine(path, create) orelse return;
        defer std.heap.page_allocator.destroy(engine);
        self.id = engine.create(self.request) catch |err| {
            create.fail(err);
            self.failure = err;
            return;
        };
        create.done();
    }

    fn run(self: *Launch, path: Str) void {
        if (self.id == null) self.reserve(path);
        if (self.failure != null) return;
        const owner = self.request.owner;
        const starting = report.beginTask(.{ .action = "start", .name = owner.service, .replica = owner.number, .reason = if (self.replacement) |why| @tagName(why) else "" });
        const engine = self.allocateEngine(path, starting) orelse return;
        defer std.heap.page_allocator.destroy(engine);
        engine.startContainer(&self.id.?, owner.service, owner.number) catch |err| {
            starting.fail(err);
            self.failure = err;
            return;
        };
        starting.done();
    }
};

// A new volume or export requires exclusive create admission. Release it
// before the next create, while the guest extracts the previous image.
fn launchBatch(jobs: []Launch, engine: *Engine, later: []const plan.Step) void {
    const path = engine.path;
    for (jobs) |*job| {
        if (job.request.mounts_list.len == 0) continue;
        job.reserve(path);
        if (job.failure != null) return;
        job.thread = std.Thread.spawn(.{}, Launch.run, .{ job, path }) catch {
            job.run(path);
            continue;
        };
    }
    if (engine.eager) |eager| eager.fill(later, jobs.len);
    var local: ?*Launch = null;
    for (jobs) |*job| {
        if (job.request.mounts_list.len != 0) continue;
        if (local == null) {
            local = job;
            continue;
        }
        job.thread = std.Thread.spawn(.{}, Launch.run, .{ job, path }) catch {
            job.run(path);
            continue;
        };
    }
    if (local) |job| job.run(path);
}

// An orphan may exit or auto-remove after the snapshot. Absence of this
// exact ID satisfies cleanup; other lifecycle failures still abort.
fn mutateStep(engine: *Engine, step: plan.Step) !void {
    engine.mutate(step.action, step.id.?, step.grace_s) catch |err| {
        if (!step.orphan_cleanup or err != error.RequestRejected) return err;
        if (engine.response.status == 404) return;
        if (step.action == .stop and engine.response.status == 304) return;
        return err;
    };
}

// Roll back only IDs returned by this invocation. A failed start can leave
// a running container. Stop it but preserve the failing ID and logs.
fn apply(steps: []const plan.Step, engine: *Engine, limits: Limits, wait_timeout_s: ?u64, started: *[wire.slots]Entry) ![]Entry {
    var count: usize = 0;
    var rollback = true;
    errdefer {
        while (rollback and count != 0) {
            count -= 1;
            if (started[count].origin == .kept) continue;
            const grace_s = started[count].grace_s;
            const id = &started[count].id;
            engine.mutate(.stop, id, grace_s) catch |err| {
                if (err != error.RequestRejected) std.log.warn("rollback stop: {t}", .{err});
            };
            // Roll back a resumed service to stopped without deleting its root.
            if (started[count].origin == .resumed or started[count].preserve) continue;
            engine.mutate(.remove, id, 0) catch |err| {
                std.log.warn("rollback remove {s}: {t}", .{ id, err });
            };
        }
    }
    defer if (engine.eager) |eager| eager.finish();
    var index = try pulls.prefix(steps, engine, limits.images);
    while (index < steps.len) {
        const step = steps[index];
        if (step.action == .wait or step.action == .healthy) {
            if (engine.eager) |eager| eager.fill(steps[index + 1 ..], 0);
            try gate(engine, step, started[0..count]);
            index += 1;
            continue;
        }
        if (step.action != .create) {
            const task = report.start(@tagName(step.action), step.service, step.number);
            errdefer task.fail(error.OperationFailed);
            errdefer std.debug.print("{s} {s} failed\n", .{ @tagName(step.action), step.service });
            switch (step.action) {
                .pull => unreachable,
                .keep, .start => {
                    if (step.action == .start) try engine.startContainer(step.id.?, step.service, step.number);
                    std.debug.assert(count < started.len);
                    started[count] = .{
                        .id = step.id.?[0..64].*,
                        .service = step.service,
                        .number = step.number,
                        .origin = if (step.action == .start) .resumed else .kept,
                        .grace_s = step.grace_s,
                    };
                    count += 1;
                },
                .wait, .healthy => unreachable,
                .stop, .restart, .remove => try mutateStep(engine, step),
                .create => unreachable,
            }
            task.done();
            index += 1;
            continue;
        }
        const n = batchLen(steps[index..], limits.startup);
        var storage: [wire.parallel_max]Launch = undefined;
        const jobs = storage[0..n];
        for (jobs, 0..) |*job, i| job.* = .{ .request = steps[index + i * 2].request.?, .replacement = steps[index + i * 2].replacement };
        if (engine.eager) |eager| eager.before(steps[index..], n);
        launchBatch(jobs, engine, steps[index + n * 2 ..]);
        // Join every sibling before propagating any error. Record successful
        // creates in plan order so rollback stays deterministic.
        for (jobs, 0..) |*job, i| {
            if (job.thread) |thread| thread.join();
            if (job.id) |id| {
                std.debug.assert(count < started.len);
                started[count] = .{
                    .id = id,
                    .service = job.request.owner.service,
                    .number = job.request.owner.number,
                    .preserve = job.failure != null,
                    .grace_s = steps[index + i * 2].grace_s,
                };
                count += 1;
            }
        }
        for (jobs) |*job| {
            if (job.failure) |err| {
                const action: Str = if (job.id == null) "create" else "start";
                const owner = job.request.owner;
                std.debug.print("{s} {s}[{d}] failed\n", .{ action, owner.service, owner.number });
                return err;
            }
        }
        index += n * 2;
    }
    if (wait_timeout_s) |seconds| {
        waitReady(engine, started[0..count], seconds) catch |err| {
            // Compose leaves the started project running when its wait deadline expires.
            if (seconds > 0 and err == error.ReadinessTimeout) rollback = false;
            return err;
        };
    }
    return started[0..count];
}

fn waitReady(engine: *Engine, active: []Entry, seconds: u64) !void {
    const c = @import("c");
    engine.response.deadline_ns = if (seconds > 0)
        c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW) +| (seconds *| std.time.ns_per_s)
    else
        null;
    defer engine.response.deadline_ns = null;

    for (active) |*entry| {
        if (entry.completed) continue;
        const ready = readiness(entry, "ready", true);
        engine.healthy(&entry.id, true, ready) catch |err| {
            entry.preserve = true;
            return err;
        };
        ready.done();
    }
}

test "startup batches respect dependencies, mount barriers, images and host capacity" {
    const t = std.testing;
    var storage: [8]plan.Step = undefined;
    for ([_]Str{ "db", "cache", "api", "web" }, 0..) |name, i| {
        storage[2 * i] = .{
            .action = .create,
            .service = name,
            .request = .{
                .owner = .{ .project = "demo", .service = name, .hash = "" },
                .image = name,
                .route = "",
                .body = "",
                .dependencies = &.{},
            },
        };
        storage[2 * i + 1] = .{ .action = .start, .service = name };
    }
    try t.expectEqual(4, batchLen(&storage, 4));
    try t.expectEqual(2, batchLen(&storage, 2));
    storage[4].request.?.dependencies = &.{"db"};
    try t.expectEqual(2, batchLen(&storage, 4));
    try t.expectEqual(2, batchLen(storage[4..], 4));
    storage[4].request.?.dependencies = &.{};
    storage[0].request.?.mounts_list = &.{.{ .Type = "volume", .Source = "data", .Target = "/data" }};
    storage[4].request.?.mounts_list = &.{.{ .Type = "volume", .Source = "other", .Target = "/data" }};
    try t.expectEqual(4, batchLen(&storage, 4));
    storage[4].request.?.mounts_list = &.{.{ .Type = "volume", .Source = "data", .Target = "/shared" }};
    try t.expectEqual(2, batchLen(&storage, 4));
    try t.expectEqual(2, batchLen(storage[4..], 4));
    storage[2].request.?.image = "db";
    try t.expectEqual(1, batchLen(&storage, 4));
}

fn resolveSecrets(arena: std.mem.Allocator, req: *plan.Request, environ: std.process.Environ) !void {
    const runtime = @import("../container/runtime_secrets.zig");
    var packet = runtime.Packet{};
    defer runtime.wipe(&packet.bytes);
    for (req.secrets) |source| try source.append(&packet, environ);
    var buffer: [runtime.encoded_max]u8 = undefined;
    defer runtime.wipe(&buffer);
    const encoded = try packet.encode(&buffer);
    std.debug.assert(req.body[req.body.len - 1] == '}');
    const body = try std.fmt.allocPrint(arena, "{s},\"WickSecrets\":\"{s}\"}}", .{ req.body[0 .. req.body.len - 1], encoded });
    req.sensitive_body = body;
    req.body = body;
}

const Resources = @import("startup_resources.zig");

fn startupView(arena: std.mem.Allocator, engine: *Engine) !Resources.View {
    const bytes = engine.response.request(engine.path, "GET", wire.resources_query, 200) catch |err| {
        // Engines predating the resource view still have port assignments.
        if (err != error.RequestRejected) return err;
        const snapshot = try engine.read(arena, wire.route);
        var legacy = Resources.View.empty;
        for (snapshot.containers) |container| {
            try legacy.put(arena, container.id, .{
                .id = container.id,
                .bindings = container.bindings,
                .state = if (container.restarting) .restarting else switch (container.state) {
                    .running => .running,
                    .created => .created,
                    .exited => .exited,
                },
            });
        }
        return legacy;
    };
    return Resources.decode(arena, bytes);
}

// An unavailable summary must never block foreground log attachment.
fn endpoints(arena: std.mem.Allocator, engine: *Engine, active: []const Entry) !void {
    if (!report.rich()) return;
    const view = startupView(arena, engine) catch return;
    var resources = Resources{};
    var running: usize = 0;
    var restarting: usize = 0;
    var exited: usize = 0;
    var kept: usize = 0;
    var resumed: usize = 0;
    for (active) |*entry| {
        const row = view.get(&entry.id) orelse continue;
        resources.add(row, entry.origin == .created) catch return;
        switch (row.state) {
            .restarting => restarting += 1,
            .exited => exited += 1,
            .created => {},
            .running => running += 1,
        }
        if (row.state != .running) continue;
        if (entry.origin == .kept) kept += 1;
        if (entry.origin == .resumed) resumed += 1;
    }
    resources.emit();
    report.running(running, kept, resumed, restarting, exited);
    report.finish();
    for (active) |*entry| {
        const row = view.get(&entry.id) orelse continue;
        if (row.state != .running) {
            try report.inactive(entry.service, entry.number, @tagName(row.state));
            continue;
        }
        for (row.bindings) |binding| try report.endpoint(entry.service, entry.number, binding.host, binding.guest, binding.protocol);
    }
}

fn prepareQuery(arena: std.mem.Allocator, project: std.json.ObjectMap, query: *std.Io.Writer, startup: bool) !void {
    const services = project.get("services").?.object;
    if (startup) {
        if (services.count() > wire.slots) return error.InsufficientServiceSlots;
        try query.writeAll(wire.images_query);
        for (services.keys(), 0..) |key, i| {
            const image = try model.imageName(arena, project, key);
            _ = try @import("../images/reference.zig").Ref.parseName(image);
            if (i != 0) try query.writeByte(',');
            try query.writeAll(image);
        }
    } else try query.writeAll(wire.route);
}

fn cached(snapshot: wire.Snapshot) void {
    if (!report.rich()) return;
    for (snapshot.images, 0..) |image, i| {
        if (image.digest == null) continue;
        for (snapshot.images[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, image.name)) break;
        } else report.start("cache", image.name, 1).done();
    }
}
fn dependencies(step: plan.Step, phase: report.Phase) void {
    if (!report.rich()) return;
    for (step.consumers.items) |name| {
        report.emit(.{ .action = "dependency", .name = name, .dependency = step.service, .phase = phase });
    }
}

// Rollback deletes newly created containers. Only suggest inspecting
// services whose logs remain accessible after a failed readiness check.
fn readiness(entry: *const Entry, action: Str, announce: bool) report.Task {
    const event = report.Event{ .action = action, .name = entry.service, .replica = entry.number, .retained = true };
    if (announce) report.emit(event);
    return .{ .event = event };
}

fn gate(engine: *Engine, step: plan.Step, active: []Entry) !void {
    var matched = false;
    for (active) |*entry| {
        if (!std.mem.eql(u8, step.service, entry.service)) continue;
        // Preserve the single action line used by plain-output scripts.
        const task = readiness(entry, @tagName(step.action), !matched or report.rich());
        if (!matched) dependencies(step, .started);
        matched = true;
        const result = if (step.action == .healthy) engine.healthy(&entry.id, false, task) else engine.wait(&entry.id, step.service);
        result catch |err| {
            entry.preserve = true;
            if (step.action == .wait) task.fail(err);
            dependencies(step, .failed);
            if (step.action == .wait and !report.rich()) std.log.err("{t} {s}[{d}] failed", .{ step.action, step.service, entry.number });
            return err;
        };
        if (step.action == .wait) entry.completed = true;
        task.done();
    }
    std.debug.assert(matched);
    dependencies(step, .completed);
}
