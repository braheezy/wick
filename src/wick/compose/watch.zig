// Docker Compose v5.8.1 internal/devwatch/watch.go. A single owner serializes
// build, copy, restart and exec. The dispatch callbacks only signal the pipe.
const std = @import("std");
const u = @import("../runtime/util.zig");
const client = @import("../client.zig");
const develop = @import("develop.zig");
const execute = @import("execute.zig");
const Tree = @import("watch_tree.zig");
const sync = @import("watch_sync.zig");
const wire = @import("wire.zig");
const Filter = Tree.Filter;
const A = u.A;
const Str = u.Str;
const V = u.V;
const Map = std.json.ObjectMap;
const Session = @This();

project: Map,
config: execute.Options,
options: Options,
rules: []Rule,
io: std.Io,
engine: *execute.Engine,
notify_fd: i32 = -1,

pub const Options = struct {
    standalone: bool = false,
    enabled: bool = false,
    no_up: bool = false,
    prune: bool = true,
    quiet: bool = false,
};

const Rule = struct {
    service: Str,
    action: develop.Action,
    target: Str,
    initial: bool,
    hook: @import("commands.zig").Options = .{},
    tree: Tree,
    scanned: bool = false,
    changed: bool = false,
    exec_pending: bool = false,

    fn init(a: A, io: std.Io, fd: i32, service: Str, model: V, spec: V) !Rule {
        const action = std.meta.stringToEnum(develop.Action, try u.field(spec, "action")).?;
        if (action == .rebuild and u.get(model, "build") == null) return error.WatchNeedsBuild;
        const path = try u.field(spec, "path");
        const target = u.field(spec, "target") catch "";
        var filter = try patterns(a, io, model, path);
        if (develop.syncs(action)) {
            for (try u.list(model, "volumes")) |mount| {
                const source = bindSource(mount) orelse continue;
                const base = std.mem.trimEnd(u8, path, "/");
                if (Tree.within(base, source)) try filter.binds.append(a, std.mem.trimStart(u8, source[base.len..], "/"));
            }
        }
        for (try u.list(spec, "include")) |v| try filter.rule.add(a, try u.str(v), false);
        for (try u.list(spec, "ignore")) |v| try filter.rule.add(a, try u.str(v), true);
        var item = Rule{
            .service = service,
            .action = action,
            .target = target,
            .initial = develop.syncs(action) and u.get(spec, "initial_sync") != null,
            .tree = try Tree.open(a, io, path, filter, fd),
        };
        errdefer item.tree.close(io);
        if (develop.syncs(action)) try sync.validate(target, item.tree.directory);
        if (action == .@"sync+exec") item.hook = try @import("hooks.zig").command(a, u.get(spec, "exec").?);
        return item;
    }

    fn start(rule: *Rule, a: A, io: std.Io) !void {
        try rule.tree.start(a);
        try rule.tree.diff(io);
        if (rule.initial) rule.tree.filterInitial();
        rule.scanned = true;
        rule.changed = rule.initial and rule.tree.writes.items.len > 0;
    }
};

fn patterns(a: A, io: std.Io, model: V, source: Str) !Filter {
    var filter = Filter{};
    const build = u.get(model, "build") orelse return filter;
    filter.dockerfile = std.fs.path.basename(u.field(build, "dockerfile") catch "");
    const context = try u.field(build, "context");
    const relative = std.mem.cutPrefix(u8, source, context) orelse return filter;
    if (relative.len > 0 and relative[0] != '/') return filter;
    filter.prefix = std.mem.trim(u8, relative, "/");
    const path = try std.fs.path.join(a, &.{ context, ".dockerignore" });
    const file = u.cwd.openFile(io, path, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return filter;
        return err;
    };
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidIgnoreFile;
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    const data = try reader.interface.allocRemaining(a, .limited(1 << 20));
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        try filter.context.add(a, line, true);
    }
    return filter;
}

fn bindSource(mount: V) ?Str {
    if (!u.eq(u8, u.field(mount, "type") catch return null, "bind")) return null;
    return u.field(mount, "source") catch null;
}

fn covered(model: V, spec: V) !bool {
    const action = std.meta.stringToEnum(develop.Action, try u.field(spec, "action")) orelse return error.InvalidWatchAction;
    if (!develop.syncs(action)) return false;
    const path = try u.field(spec, "path");
    for (try u.list(model, "volumes")) |mount| {
        if (Tree.within(bindSource(mount) orelse continue, path)) return true;
    }
    return false;
}

fn collectRules(a: A, io: std.Io, project: Map, config: execute.Options, notify: i32, rules: []Rule, count: *usize) !void {
    const services = project.get("services").?.object;
    for (services.keys(), services.values()) |name, model| {
        if (!config.selection.runtime.contains(name)) continue;
        const targets = config.selection.targets;
        if (targets.count() != 0 and !targets.contains(name)) continue;
        const dev = u.get(model, "develop") orelse continue;
        for (try u.list(dev, "watch")) |spec| {
            if (config.builds.mode == .never and u.eq(u8, try u.field(spec, "action"), "rebuild"))
                return error.WatchNeedsBuild;
            if (try covered(model, spec)) {
                std.log.warn("skipping watch sync for bind-mounted path in {s}", .{name});
                continue;
            }
            if (count.* == rules.len) return error.TooManyWatchRules;
            errdefer std.log.err("invalid watch rule for service {s}", .{name});
            rules[count.*] = try Rule.init(a, io, notify, name, model, spec);
            count.* += 1;
        }
    }
}

// The foreground session owns the watcher and services all callbacks through
// the same poll loop. Each enable starts a fresh bounded watch snapshot.
pub const Interactive = struct {
    project: Map,
    config: execute.Options,
    engine: *execute.Engine,
    active: ?*Active = null,
    // The outer watch invocation holds the rules and descriptors for the
    // whole foreground call. Menu-only sessions allocate Active on demand.
    prepared: ?*Session = null,
    paused: bool = false,

    pub fn activate(self: *Interactive, a: A, session: *Session) !void {
        try session.batch(a, true);
        self.prepared = session;
        try client.writeAll(1, "Watch enabled\n");
    }

    pub fn enabled(self: *const Interactive) bool {
        return self.active != null or (self.prepared != null and !self.paused);
    }

    const Active = struct {
        storage: std.heap.ArenaAllocator,
        threaded: std.Io.Threaded,
        pipe: [2]i32,
        session: Session,
        count: usize = 0,

        fn close(self: *Active) void {
            for (self.session.rules[0..self.count]) |*rule| rule.tree.close(self.session.io);
            for (self.pipe) |fd| _ = std.c.close(fd);
            self.threaded.deinit();
            self.storage.deinit();
            std.heap.page_allocator.destroy(self);
        }
    };

    pub fn stop(self: *Interactive) void {
        if (self.active) |active| active.close();
        self.active = null;
    }

    fn start(self: *Interactive) anyerror!void {
        const active = try std.heap.page_allocator.create(Active);
        errdefer std.heap.page_allocator.destroy(active);
        active.storage = .init(std.heap.page_allocator);
        errdefer active.storage.deinit();
        const a = active.storage.allocator();
        active.threaded = .init(a, .{ .environ = self.config.environ });
        errdefer active.threaded.deinit();
        active.pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        errdefer for (active.pipe) |fd| {
            _ = std.c.close(fd);
        };
        var config = self.config;
        config.foreground = false;
        config.menu = false;
        active.count = 0;
        active.session = .{
            .project = self.project,
            .config = config,
            .options = .{},
            .rules = try a.alloc(Rule, develop.rules_max),
            .engine = self.engine,
            .io = active.threaded.io(),
        };
        const session = &active.session;
        errdefer for (session.rules[0..active.count]) |*rule| rule.tree.close(session.io);
        try collectRules(a, session.io, self.project, config, active.pipe[1], session.rules, &active.count);
        if (active.count == 0) return error.NoWatchRules;
        session.rules = session.rules[0..active.count];
        for (session.rules) |*rule| try rule.start(a, session.io);
        try session.batch(a, true);
        self.active = active;
    }

    pub fn toggle(self: *Interactive) !void {
        if (self.prepared) |session| {
            self.paused = !try session.toggleWatch(!self.paused);
            return;
        }
        if (self.active != null) {
            self.stop();
            try client.writeAll(1, "Watch disabled\n");
            return;
        }
        self.start() catch |err| {
            std.log.warn("could not enable watch: {s}", .{@errorName(err)});
            return;
        };
        try client.writeAll(1, "Watch enabled\n");
    }

    pub fn pollFd(self: *const Interactive) i32 {
        if (self.prepared) |session| return if (self.paused) -1 else session.notify_fd;
        return if (self.active) |active| active.pipe[0] else -1;
    }

    pub fn process(self: *Interactive) anyerror!void {
        if (self.prepared) |session| return session.process(session.notify_fd);
        const active = self.active orelse unreachable;
        try active.session.process(active.pipe[0]);
    }
};

pub fn run(a: A, project: Map, config: execute.Options, options: Options) !void {
    var threaded = std.Io.Threaded.init(a, .{ .environ = config.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer {
        for (pipe) |fd| _ = std.c.close(fd);
    }
    const rules = try a.alloc(Rule, develop.rules_max);
    var count: usize = 0;
    defer for (rules[0..count]) |*rule| rule.tree.close(io);
    try collectRules(a, io, project, config, pipe[1], rules, &count);
    if (count == 0) return error.NoWatchRules;
    for (rules[0..count]) |*rule| {
        if (config.dry) {
            try u.line(a, try u.fmt(a, "{s} {s} {s} {s}", .{
                rule.service, @tagName(rule.action), rule.tree.path, rule.target,
            }));
            continue;
        }
        try rule.start(a, io);
    }
    if (config.dry) return;
    var opts = config;
    opts.builds.quiet = opts.builds.quiet or options.quiet;
    if (opts.host.len == 0) {
        opts.host = if (options.no_up)
            try u.fmt(a, "unix://{s}/.wick/docker.sock", .{
                config.environ.getPosix("HOME") orelse return error.MissingHome,
            })
        else
            try @import("../runtime/local.zig").manage(a, opts.environ, .start);
    }
    if (options.standalone and !options.no_up) try launch(a, project, opts, options.quiet);
    const engine = try a.create(execute.Engine);
    try engine.init(opts.host, opts.environ);
    var session = Session{
        .project = project,
        .config = opts,
        .options = options,
        .rules = rules[0..count],
        .engine = engine,
        .io = io,
        .notify_fd = pipe[0],
    };
    if (!options.standalone) {
        // Rebuild launches use the detached config, never a nested foreground
        // session. Preflight and baseline capture still precede startup.
        session.config.foreground = false;
        session.config.menu = false;
        opts.initial_watch = &session;
        return launch(a, project, opts, options.quiet);
    }
    const signals = Signals.install(pipe[1]);
    defer signals.restore();
    try session.batch(a, true);
    try client.writeAll(1, "Watch enabled\n");
    try session.loop(pipe[0]);
}

fn launch(a: A, project: Map, opts: execute.Options, quiet: bool) !void {
    var output: std.Io.Writer.Allocating = .init(a);
    try execute.run(a, project, opts, &output.writer);
    if (!quiet) try client.writeAll(1, output.written());
}

const Signals = @import("Signals.zig");

fn loop(s: *Session, fd: i32) !void {
    var events = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN }};
    while (!Signals.stopping.load(.acquire)) {
        if (std.c.poll(&events, events.len, -1) < 0) {
            if (std.c.errno(-1) == .INTR) continue;
            return error.WatchPollFailed;
        }
        if (Signals.stopping.load(.acquire)) return;
        if (events[0].revents != 0) try s.process(fd);
    }
}

fn toggleWatch(s: *Session, watching: bool) !bool {
    if (watching) {
        for (s.rules) |*rule| rule.tree.pause();
        try client.writeAll(1, "Watch disabled\n");
        return false;
    }
    var storage = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer storage.deinit();
    s.resumeWatch(storage.allocator()) catch |err| {
        for (s.rules) |*rule| rule.tree.pause();
        std.log.warn("could not enable watch: {s}", .{@errorName(err)});
        return false;
    };
    try client.writeAll(1, "Watch enabled\n");
    return true;
}

fn resumeWatch(s: *Session, a: A) !void {
    for (s.rules) |*rule| {
        rule.tree.resetBaseline();
        try rule.start(a, s.io);
    }
    try s.batch(a, true);
}

fn process(s: *Session, fd: i32) !void {
    // Coalesce rename/write bursts without periodically scanning an idle tree.
    try std.Io.sleep(s.io, .fromMilliseconds(75), .awake);
    if (Signals.stopping.load(.acquire)) return;
    var bytes: [develop.rules_max]u8 = undefined;
    if (std.c.read(fd, &bytes, bytes.len) <= 0) return error.WatchReadFailed;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    s.batch(arena.allocator(), false) catch |err| {
        std.log.err("wick compose watch: {s}", .{@errorName(err)});
    };
}

fn batch(s: *Session, a: A, initial: bool) anyerror!void {
    var rebuilds: Map = .empty;
    if (!initial) {
        var changed = false;
        for (s.rules) |*rule| {
            rule.scanned = rule.tree.pending.swap(false, .acq_rel);
            rule.changed = false;
            rule.exec_pending = false;
            if (!rule.scanned) continue;
            try rule.tree.diff(s.io);
            rule.changed = rule.tree.writes.items.len + rule.tree.deletes.items.len > 0;
            if (!rule.changed) continue;
            changed = true;
            rule.exec_pending = rule.action == .@"sync+exec";
            if (rule.action == .rebuild) try rebuilds.put(a, rule.service, .null);
        }
        if (!changed) return;
    }
    if (rebuilds.count() > 0) {
        try s.rebuild(a, rebuilds);
        for (s.rules) |*rule| {
            if (!rule.initial or !rebuilds.contains(rule.service)) continue;
            try rule.tree.diff(s.io);
            try rule.tree.allFiles();
            rule.tree.filterInitial();
            rule.scanned = true;
            rule.changed = true;
        }
    }
    const snapshot = try s.engine.read(a, wire.route);
    if (s.options.prune and snapshot.project_images and rebuilds.count() > 0) {
        const scope = @import("image_scope.zig").init(s.project, rebuilds, null);
        try @import("remove_images.zig").dangling(a, s.engine, scope);
    }
    for (s.rules) |*rule| {
        if (!initial and !rule.changed) continue;
        const ids = try s.replicas(a, snapshot, rule.service);
        if (!rule.changed) continue;
        if (develop.syncs(rule.action)) {
            try sync.apply(a, s.io, s.engine, ids, &rule.tree, rule.target);
        }
    }
    if (!initial) try s.afterSync(a, snapshot, rebuilds);
    for (s.rules) |*rule| {
        if (rule.changed) {
            try u.line(a, try u.fmt(a, "{s} {s}", .{ @tagName(rule.action), rule.service }));
        }
        if (rule.scanned) rule.tree.commit();
    }
}

fn afterSync(s: *Session, a: A, snapshot: wire.Snapshot, rebuilds: Map) !void {
    var restarted: Map = .empty;
    for (s.rules) |*rule| {
        if (!rule.changed or rebuilds.contains(rule.service)) continue;
        if (rule.action != .restart and rule.action != .@"sync+restart") continue;
        if ((try restarted.getOrPut(a, rule.service)).found_existing) continue;
        const service = s.project.get("services").?.object.get(rule.service).?;
        const raw = u.field(service, "stop_grace_period") catch "10s";
        const grace = try @import("lifecycle.zig").grace(raw);
        for (try s.replicas(a, snapshot, rule.service)) |id| {
            try s.engine.mutate(.restart, id, grace);
        }
    }
    for (s.rules) |*rule| {
        if (!rule.exec_pending) continue;
        for (try s.replicas(a, snapshot, rule.service)) |id| {
            const code = try @import("stream.zig").execute(
                a,
                s.engine.path,
                &s.engine.response,
                id,
                rule.hook,
                false,
                false,
                false,
            );
            if (code != 0) return error.WatchCommandFailed;
        }
    }
}

fn replicas(s: *const Session, a: A, snapshot: wire.Snapshot, service: Str) ![]const Str {
    const project = s.project.get("name").?.string;
    var ids: std.ArrayList(Str) = .empty;
    for (snapshot.containers) |record| {
        const owner = record.owner orelse continue;
        if (owner.one_off_service != null) continue;
        if (!u.eq(u8, project, owner.project) or !u.eq(u8, service, owner.service)) continue;
        if (record.state != .running or record.restarting) return error.ServiceNotRunning;
        try ids.append(a, record.id);
    }
    if (ids.items.len == 0) return error.ServiceNotRunning;
    return ids.items;
}

fn rebuild(s: *Session, a: A, services: Map) !void {
    var opts = s.config;
    opts.command = .build;
    opts.builds.names = services;
    try launch(a, s.project, opts, s.options.quiet);
    opts.command = .up;
    opts.builds.mode = .never;
    opts.policy = .{ .force = services };
    if (opts.watch_entries == null) opts.scales = .{};
    try launch(a, s.project, opts, s.options.quiet);
}
