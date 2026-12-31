// BuildKit v0.26.2 client/solve.go. Each solve owns its staging
// directory until every dependent target has consumed its OCI layout.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Request = @import("../buildkit/request.zig");
const Worker = @import("worker.zig");
const Options = @import("options.zig");
const profiles = @import("profiles.zig");
const Buildx = @import("buildx.zig");
const Str = u.Str;
const V = u.V;
const A = u.A;
const fmt = u.fmt;
const eq = u.eq;
const empty = V{ .object = .empty };
const Solve = @This();
check: bool = false,
eager: ?*@import("../compose/eager.zig") = null,
a: A,
worker: Worker,
opts: Options,
builder: Str,
engine: Str,
env: std.process.Environ,
dir: ?Str,
layouts: V = empty,
results: V = empty,

pub fn run(a: A, config: Buildx, cmd: profiles.Command, argv: []const Str, input: ?Str) !void {
    var threaded = std.Io.Threaded.init(a, .{ .environ = config.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const building = cmd == .build or cmd == .bake;
    var opts = if (building) try Options.parse(a, argv) else Options{};
    if (opts.@"cgroup-parent") |parent| {
        if (cmd != .build) return error.InvalidBuildOption;
        _ = try @import("../container/CgroupParent.zig").parse(parent);
    }
    var targets = empty;
    // Matrix expansion can multiply even small input files. Keep a separate
    // virtual allocation alive while jobs borrow the evaluated targets.
    const storage: []u8 = if (cmd == .bake) try std.heap.page_allocator.alloc(u8, 64 << 20) else &.{};
    defer std.heap.page_allocator.free(storage);
    var scratch = std.heap.FixedBufferAllocator.init(storage);
    if (cmd == .bake) {
        if (opts.attest.items.len != 0) return error.InvalidBuildOption;
        const text = input orelse try u.read(a, io, opts.file orelse "docker-bake.hcl", 1 << 20);
        const plan = try @import("plan.zig").evaluate(scratch.allocator(), config.environ, text, opts);
        if (opts.print) return u.line(a, try u.json(a, plan));
        targets = u.get(plan, "target") orelse return error.NoTargets;
        // Each Bake target now owns its resolved exporters, including linked inputs.
        opts.file = null;
        opts.push = false;
        opts.load = false;
        opts.output = .empty;
        opts.sbom = null;
        opts.provenance = null;
        opts.attest = .empty;
    } else if (cmd == .build) {
        if (opts.names.items.len != 1) return error.ExpectedBuildContext;
        var target = empty;
        try u.put(a, &target, "context", .{ .string = opts.names.items[0] });
        const attest = try @import("attest.zig").options(a, &.{}, opts);
        try u.put(a, &target, "attest", attest);
        try u.put(a, &targets, "build", target);
    }
    const report = @import("../progress/report.zig");
    const previous = report.suppress_progress;
    report.suppress_progress = previous or opts.quiet or eq(u8, opts.progress orelse "", "quiet");
    defer report.suppress_progress = previous;
    try config.start(a, cmd);
    const worker = try Worker.init(a, io, config.environ, cmd);
    defer worker.deinit();
    const preferred = opts.builder orelse config.builder orelse config.environ.getPosix("BUILDX_BUILDER");
    const builder = try worker.select(cmd, preferred, argv);
    if (!building) return;
    const engine = std.mem.cutPrefix(u8, config.host, "unix://") orelse return error.ExpectedWickSocket;
    var s = Solve{ .check = config.check, .eager = config.eager, .a = a, .worker = worker, .opts = opts, .builder = builder, .engine = engine, .env = config.environ, .dir = config.directory };
    try s.execute(targets);
    if (cmd == .build and opts.quiet and !config.check) {
        const result = u.get(s.results, "build") orelse return error.MissingResult;
        const id = u.field(result, "containerimage.config.digest") catch
            try u.field(result, "containerimage.digest");
        try u.line(a, id);
    }
    if (opts.@"metadata-file") |path| {
        const result = if (cmd == .build) u.get(s.results, "build") orelse return error.MissingResult else s.results;
        try u.write(io, path, try u.json(a, result), true);
    }
}
fn execute(s: *Solve, targets: V) !void {
    const io = s.worker.io;
    const tmp = try u.dir(s.a, "/private/tmp");
    defer u.removeTemp(io, tmp);
    var needed = empty;
    const entries = try u.map(targets);
    for (entries.values()) |item| {
        const contexts = try u.map(u.get(item, "contexts") orelse empty);
        for (contexts.values()) |v| if (std.mem.cutPrefix(u8, try u.str(v), "target:")) |dep| try u.put(s.a, &needed, dep, .null);
    }
    var failed = false;
    // The planner visits linked inputs first and rejects cycles before any solve.
    for (entries.keys(), entries.values(), 0..) |name, item, i| {
        const stage = try fmt(s.a, "{s}/{d}", .{ tmp, i });
        try u.cwd.createDir(io, stage, .default_dir);
        const layout = if (!s.check and needed.object.contains(name))
            try fmt(s.a, "{s}/layout", .{stage})
        else
            null;
        var job = Job{
            .req = Request.init(s.a, io, s.env, s.dir),
            .s = s,
            .target = item,
            .stage = stage,
        };
        const progress = @import("../progress/report.zig");
        job.req.progress_name = targetLabel(name);
        const task = if (progress.rich() or s.dir != null) progress.start("build", job.req.progress_name, 1) else null;
        const data = job.build(layout) catch |err| {
            if (task) |t| t.fail(err);
            return err;
        };
        if (s.check) {
            if (try @import("../buildkit/lint.zig").report(s.a, data)) {
                if (task) |t| t.fail(error.BuildCheckFailed);
                failed = true;
                continue;
            }
        }
        if (task) |t| t.done();
        if (s.eager) |eager| eager.built(job.req.progress_name);
        try u.put(s.a, &s.results, name, data);
        if (layout) |path| try u.put(s.a, &s.layouts, name, .{ .string = path });
    }
    if (failed) return error.BuildCheckFailed;
}

// Compose bake targets have a synthetic svc-<index>- prefix.
fn targetLabel(name: Str) Str {
    const tail = std.mem.cutPrefix(u8, name, "svc-") orelse return name;
    const i = std.mem.indexOfScalar(u8, tail, '-') orelse return name;
    _ = std.fmt.parseInt(usize, tail[0..i], 10) catch return name;
    return tail[i + 1 ..];
}

const remoteContext = @import("../buildkit/context.zig").remote;

const Job = struct {
    s: *Solve,
    target: V,
    stage: Str,
    req: Request,
    fn opt(j: *Job, key: Str, value: Str) !void {
        if (value.len != 0) try j.req.opt(key, value);
    }
    fn recipe(j: *Job) !void {
        const s = j.s;
        const a = s.a;
        const io = s.worker.io;
        const context = u.field(j.target, "context") catch ".";
        var file = s.opts.file orelse (u.field(j.target, "dockerfile") catch "Dockerfile");
        const inline_text = u.get(j.target, "dockerfile-inline");
        // BuildKit v0.26.2 frontend/dockerui/context.go and config.go.
        // A remote Dockerfile is relative to the worker's source. Only
        // explicitly supplied Dockerfile data needs a local session key.
        const remote = remoteContext(context);
        if (remote) {
            try j.opt("context", context);
            if (inline_text == null and !eq(u8, file, "-")) return j.opt("filename", file);
            try j.opt("dockerfilekey", "dockerfile");
        }
        if (inline_text != null or eq(u8, file, "-")) {
            file = try fmt(a, "{s}/Dockerfile", .{j.stage});
            try u.write(io, file, if (inline_text) |v| try u.str(v) else try u.read(a, io, "-", 1 << 20), false);
        } else if (!std.fs.path.isAbsolute(file) and s.opts.file == null) {
            file = try std.fs.path.join(a, &.{ context, file });
        }
        if (!remote) try j.req.local("context", context);
        try j.req.local("dockerfile", std.fs.path.dirname(file) orelse ".");
        try j.opt("filename", std.fs.path.basename(file));
    }
    fn contextArg(j: *Job, key: Str, raw: Str) !void {
        const a = j.s.a;
        var path = raw;
        if (std.mem.cutPrefix(u8, raw, "target:")) |dep| {
            // BuildKit v0.26.2 frontend/subrequests/lint/lint.go ToResult
            // returns diagnostics without a filesystem ref. The planner
            // checks the linked Dockerfile separately. Bind its alias to
            // llb.Scratch (frontend/dockerui/namedcontext.go) so FROM and
            // COPY --from never fall through to an unrelated registry tag.
            if (j.s.check) return j.opt(try fmt(a, "context:{s}", .{key}), "docker-image://scratch");
            const layout = try u.field(j.s.layouts, dep);
            const data = try u.read(a, j.s.worker.io, try fmt(a, "{s}/index.json", .{layout}), 1 << 20);
            const entries = try u.list(try u.parse(a, data), "manifests");
            if (entries.len == 0) return error.MissingManifest;
            try j.req.layout(key, layout);
            path = try fmt(a, "oci-layout://{s}@{s}", .{ key, try u.field(entries[0], "digest") });
        } else if (!remoteContext(raw) and !std.mem.startsWith(u8, raw, "docker-image://") and !std.mem.startsWith(u8, raw, "oci-layout://")) {
            try j.req.local(key, raw);
            path = try fmt(a, "local:{s}", .{key});
        }
        try j.opt(try fmt(a, "context:{s}", .{key}), path);
    }
    fn frontend(j: *Job) !void {
        const s = j.s;
        const opts = s.opts;
        const a = s.a;
        j.req.quiet = opts.quiet or eq(u8, opts.progress orelse "", "quiet");
        try buildOptions(&j.req, a, j.target, opts.@"no-cache");
        if (opts.pull or enabled(j.target, "pull")) try j.opt("image-resolve-mode", "pull");
        try j.opt("platform", opts.platform orelse try joined(a, try u.list(j.target, "platforms")));
        try j.opt("target", opts.target orelse (u.field(j.target, "target") catch ""));
        try j.opt("force-network-mode", opts.network orelse (u.field(j.target, "network") catch ""));
        // BuildKit v0.26.2 frontend/dockerui/config.go and executor/oci/spec.go.
        try j.opt("cgroup-parent", opts.@"cgroup-parent" orelse "");
        for ([_]Str{ "build-arg", "label" }, [_]Str{ "args", "labels" }, [_][]const Str{ opts.@"build-arg".items, opts.label.items }) |flag, key, extra| {
            const fields = try u.map(u.get(j.target, key) orelse empty);
            // BuildKit v0.26.2 frontend/dockerui/config.go reads these
            // maps by key presence. An explicit empty build arg clears
            // the Dockerfile default and an empty label still exists.
            for (fields.keys(), fields.values()) |name, v| {
                const text = if (v == .string) v.string else try u.json(a, v);
                try j.req.opt(try fmt(a, "{s}:{s}", .{ flag, name }), text);
            }
            for (extra) |pair| {
                const value = if (u.key(pair).len == pair.len) try fmt(a, "{s}={s}", .{ pair, s.env.getPosix(pair) orelse return error.MissingEnvironment }) else pair;
                const k = u.key(value);
                try j.req.opt(try fmt(a, "{s}:{s}", .{ flag, k }), value[k.len + 1 ..]);
            }
        }
        const contexts = try u.map(u.get(j.target, "contexts") orelse empty);
        for (contexts.keys(), contexts.values()) |key, v| try j.contextArg(key, try u.str(v));
        for (opts.@"build-context".items) |pair| {
            const key = u.key(pair);
            if (key.len >= pair.len) return error.InvalidContext;
            try j.contextArg(key, pair[key.len + 1 ..]);
        }
    }
    fn outputs(j: *Job, tar: Str, attested: bool) !bool {
        const a = j.s.a;
        const opts = j.s.opts;
        const names = if (opts.tag.items.len != 0) try std.mem.join(a, ",", opts.tag.items) else try joined(a, try u.list(j.target, "tags"));
        var outputs_list: std.ArrayList(Str) = .empty;
        if (opts.push) {
            try outputs_list.append(a, "type=registry");
        } else if (opts.output.items.len != 0) {
            try outputs_list.appendSlice(a, opts.output.items);
        } else {
            for (try u.list(j.target, "output")) |v| try outputs_list.append(a, try spec(a, v));
        }
        const platform = opts.platform orelse try joined(a, try u.list(j.target, "platforms"));
        const local = platform.len == 0 or u.is(platform, "linux/arm64", "linux/arm64/v8");
        const auto = eq(u8, j.s.builder, profiles.native) and names.len != 0 and local;
        if (outputs_list.items.len == 0 and (opts.load or auto)) {
            try outputs_list.append(a, "type=docker");
        }
        var load = false;
        for (outputs_list.items) |output| {
            if (try j.req.imageOutput(output, names, tar, attested)) load = true;
        }
        return load;
    }
    fn build(j: *Job, layout: ?Str) !V {
        const s = j.s;
        const a = s.a;
        const io = s.worker.io;
        const opts = s.opts;
        try j.recipe();
        try j.frontend();
        if (s.check) {
            // Lint still loads the Dockerfile from its Git source.
            const context = u.field(j.target, "context") catch ".";
            if (@import("../buildkit/context.zig").ssh(context)) try j.sshProviders();
            try j.req.enableLint();
            return @import("../buildkit/control.zig").solve(&j.req, s.worker.endpoint, s.builder);
        }
        inline for (std.enums.values(Provider)) |provider_kind| {
            const key = @tagName(provider_kind);
            const extra = @field(opts, key).items;
            for (try u.list(j.target, key)) |v| try j.provider(provider_kind, try spec(a, v));
            for (extra) |v| try j.provider(provider_kind, v);
        }
        try j.sshProviders();
        const attested = try @import("attest.zig").apply(&j.req, try u.list(j.target, "attest"));
        const tar = try fmt(a, "{s}/image.tar", .{j.stage});
        const load = try j.outputs(tar, attested);
        if (layout) |path| try j.req.output(try fmt(a, "type=oci,tar=false,dest={s}", .{path}));
        const data = try @import("../buildkit/control.zig").solve(&j.req, s.worker.endpoint, s.builder);
        if (load) try @import("../runtime/archive.zig").load(io, s.engine, tar, .{ .quiet = true, .show_result = false });
        return data;
    }
    // Buildx v0.39.1 util/buildflags/ssh.go normalizes repeated IDs before
    // creating the BuildKit provider. Never open a superseded source.
    fn sshProviders(j: *Job) !void {
        const values = try u.list(j.target, "ssh");
        const grants = try @import("../buildkit/ssh.zig").grants(j.s.a, values, j.s.opts.ssh.items);
        for (grants) |grant| {
            if (j.s.check and !eq(u8, grant.id, "default")) continue;
            try j.req.ssh(grant);
        }
    }
    const Provider = enum { secret, @"cache-from", @"cache-to" };
    fn provider(j: *Job, kind: Provider, value: Str) !void {
        switch (kind) {
            .secret => try j.req.secret(value),
            .@"cache-from", .@"cache-to" => try j.req.cacheOption(kind == .@"cache-from", value),
        }
    }
};
fn enabled(target: V, key: Str) bool {
    const v = u.get(target, key) orelse return false;
    return v == .bool and v.bool;
}
fn joined(a: A, values: []const V) !Str {
    var parts: std.ArrayList(Str) = .empty;
    for (values) |v| try parts.append(a, try u.str(v));
    return std.mem.join(a, ",", parts.items);
}
fn spec(a: A, value: V) !Str {
    if (value == .string) return value.string;
    const fields = try u.map(value);
    var parts: std.ArrayList(Str) = .empty;
    for (fields.keys(), fields.values()) |k, v| {
        const raw = if (v == .string) v.string else try u.json(a, v);
        if (std.mem.findAny(u8, k, "=,\"") != null) return error.InvalidBuildAttribute;
        if (std.mem.findScalar(u8, raw, '"') != null) return error.InvalidBuildAttribute;
        try parts.append(a, try fmt(a, "\"{s}={s}\"", .{ k, raw }));
    }
    return std.mem.join(a, ",", parts.items);
}

test "build parent reaches Dockerfile frontend without changing default placement" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const Str, ?Str }{
        .{ &.{"."}, null },
        .{ &.{ "--cgroup-parent", "ci", "--cgroup-parent=/ci/build", "." }, "/ci/build" },
        .{ &.{ "--cgroup-parent=ci", "--cgroup-parent=", "." }, null },
    };
    for (cases) |case| {
        var solve = Solve{
            .a = a,
            .worker = .{
                .a = a,
                .io = t.io,
                .dir = "",
                .current = "",
                .environ = .empty,
                .endpoint = "",
                .lock = -1,
            },
            .opts = try Options.parse(a, case[0]),
            .builder = "",
            .engine = "",
            .env = .empty,
            .dir = null,
        };
        var job = Job{
            .s = &solve,
            .target = empty,
            .stage = "",
            .req = Request.init(a, t.io, .empty, null),
        };
        try job.frontend();
        if (case[1]) |parent| {
            try t.expectEqualStrings(parent, job.req.attrs.get("cgroup-parent").?);
            const proto = @import("../buildkit/proto.zig");
            const encoded = try job.req.encode("ref", "session");
            const attr = try proto.get(encoded, proto.tags.SolveRequest.FrontendAttrs);
            try t.expectEqualStrings("cgroup-parent", try proto.get(attr, 10));
            try t.expectEqualStrings(parent, try proto.get(attr, 18));
        } else {
            try t.expect(job.req.attrs.get("cgroup-parent") == null);
        }
    }
}

test "invalid build parent and unsupported Bake flag fail before worker startup" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const config = Buildx{ .host = "", .environ = .empty };
    try t.expectError(error.InvalidCgroupParent, run(
        arena.allocator(),
        config,
        .build,
        &.{ "--cgroup-parent=../escape", "." },
        null,
    ));
    try t.expectError(error.InvalidBuildOption, run(
        arena.allocator(),
        config,
        .bake,
        &.{ "--cgroup-parent=ci", "--print" },
        null,
    ));
}

// BuildKit v0.26.2 frontend/dockerui/config.go and attr.go. An empty
// no-cache attribute disables all stages. An absent attribute allows reuse.
fn buildOptions(req: *Request, a: A, target: V, no_cache: bool) !void {
    const filters = try u.list(target, "no-cache-filter");
    if (no_cache or enabled(target, "no-cache")) {
        try req.opt("no-cache", "");
    } else if (filters.len > 0) try req.opt("no-cache", try joined(a, filters));
    if (u.get(target, "shm-size")) |size| try req.opt("shm-size", try u.str(size));
    const limits = try u.list(target, "ulimits");
    if (limits.len > 0) try req.opt("ulimit", try joined(a, limits));
    if (u.get(target, "extra-hosts")) |hosts| {
        const fields = try u.map(hosts);
        var pairs: std.ArrayList(Str) = .empty;
        for (fields.keys(), fields.values()) |key, v| {
            // BuildKit v0.26.2 frontend/dockerui/attr.go parseExtraHosts
            // expects one name=IP per CSV field, including repeated names.
            var addresses = std.mem.splitScalar(u8, try u.str(v), ',');
            while (addresses.next()) |address| {
                if (pairs.items.len >= @import("../network/extra_hosts.zig").count_max) return error.TooManyExtraHosts;
                const entry = try @import("../network/extra_hosts.zig").Entry.init(key, address);
                if (eq(u8, entry.address, "host-gateway")) return error.UnsupportedBuildHost;
                try pairs.append(a, try fmt(a, "{s}={s}", .{ key, entry.address }));
            }
        }
        if (pairs.items.len > 0) try req.opt("add-hosts", try std.mem.join(a, ",", pairs.items));
    }
}

test "Compose Bake settings reach the BuildKit frontend without dropping stage filters" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try u.parse(a,
        \\{"no-cache-filter":["test","runner"],"shm-size":"67108864",
        \\ "extra-hosts":{"mirror":"127.0.0.1,::1"},"ulimits":["nofile=128:256","nproc=100"]}
    );
    var req = Request.init(a, t.io, .empty, null);
    try buildOptions(&req, a, target, false);
    try t.expectEqualStrings("test,runner", req.attrs.get("no-cache").?);
    try t.expectEqualStrings("67108864", req.attrs.get("shm-size").?);
    try t.expectEqualStrings("mirror=127.0.0.1,mirror=::1", req.attrs.get("add-hosts").?);
    try t.expectEqualStrings("nofile=128:256,nproc=100", req.attrs.get("ulimit").?);
    var uncached = Request.init(a, t.io, .empty, null);
    try buildOptions(&uncached, a, target, true);
    try t.expectEqualStrings("", uncached.attrs.get("no-cache").?);
}

test "BuildKit extra hosts reject malformed address lists before emitting frontend attributes" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    for ([_]Str{ "127.0.0.1,", "127.0.0.1,bad=::1", "127.0.0.1,host-gateway" }) |addresses| {
        var hosts: std.json.ObjectMap = .empty;
        try hosts.put(a, "mirror", .{ .string = addresses });
        var target: std.json.ObjectMap = .empty;
        try target.put(a, "extra-hosts", .{ .object = hosts });
        var req = Request.init(a, t.io, .empty, null);
        const expected = if (std.mem.endsWith(u8, addresses, "host-gateway")) error.UnsupportedBuildHost else error.InvalidHostAddress;
        try t.expectError(expected, buildOptions(&req, a, .{ .object = target }, false));
        try t.expect(!req.attrs.contains("add-hosts"));
    }
}
