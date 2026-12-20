// BuildKit v0.26.2 cmd/buildctl/build.go. Each solve owns its staging
// directory until every dependent target has consumed its OCI layout.
const std = @import("std");
const u = @import("../runtime/util.zig");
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
    var targets = empty;
    // Matrix expansion can multiply even small input files. Keep a separate
    // virtual allocation alive while jobs borrow the evaluated targets.
    const storage: []u8 = if (cmd == .bake) try std.heap.page_allocator.alloc(u8, 64 << 20) else &.{};
    defer std.heap.page_allocator.free(storage);
    var scratch = std.heap.FixedBufferAllocator.init(storage);
    if (cmd == .bake) {
        const text = input orelse try u.read(a, io, opts.file orelse "docker-bake.hcl", 1 << 20);
        const plan = try @import("plan.zig").evaluate(scratch.allocator(), config.environ, text, opts.set.items, opts.names.items);
        if (opts.print) return u.line(a, try u.json(a, plan));
        targets = u.get(plan, "target") orelse return error.NoTargets;
        opts.file = null;
    } else if (cmd == .build) {
        if (opts.names.items.len != 1) return error.ExpectedBuildContext;
        var target = empty;
        try u.put(a, &target, "context", .{ .string = opts.names.items[0] });
        try u.put(a, &targets, "build", target);
    }
    const worker = try Worker.init(a, io, config.environ, cmd);
    defer worker.deinit();
    const preferred = opts.builder orelse config.builder orelse config.environ.getPosix("BUILDX_BUILDER");
    const builder = try worker.select(cmd, preferred, argv);
    if (!building) return;
    const engine = std.mem.cutPrefix(u8, config.host, "unix://") orelse return error.ExpectedWickSocket;
    var s = Solve{ .a = a, .worker = worker, .opts = opts, .builder = builder, .engine = engine, .env = config.environ, .dir = config.directory };
    try s.execute(targets);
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
    for (0..entries.count()) |_| {
        const before = s.results.object.count();
        for (entries.keys(), entries.values()) |name, item| {
            if (s.results.object.contains(name)) continue;
            const contexts = try u.map(u.get(item, "contexts") orelse empty);
            var ready = true;
            for (contexts.values()) |v| {
                const dep = std.mem.cutPrefix(u8, try u.str(v), "target:") orelse continue;
                if (!s.layouts.object.contains(dep)) ready = false;
            }
            if (!ready) continue;
            const stage = try fmt(s.a, "{s}/{d}", .{ tmp, s.results.object.count() });
            try u.cwd.createDir(io, stage, .default_dir);
            const layout = try fmt(s.a, "{s}/layout", .{stage});
            var job = Job{ .s = s, .target = item, .stage = stage };
            const data = try job.build(if (needed.object.contains(name)) layout else null);
            try u.put(s.a, &s.results, name, data);
            try u.put(s.a, &s.layouts, name, .{ .string = layout });
        }
        if (s.results.object.count() == entries.count()) return;
        if (before == s.results.object.count()) return error.UnresolvedContext;
    }
    return error.NoTargets;
}

const Job = struct {
    s: *Solve,
    target: V,
    stage: Str,
    args: std.ArrayList(Str) = .empty,
    fn add(j: *Job, key: Str, value: Str) !void {
        if (j.args.items.len >= 8192) return error.TooManyArguments;
        try j.args.appendSlice(j.s.a, &.{ key, value });
    }
    fn opt(j: *Job, key: Str, value: Str) !void {
        if (value.len != 0) try j.add("--opt", try fmt(j.s.a, "{s}={s}", .{ key, value }));
    }
    fn recipe(j: *Job) !void {
        const s = j.s;
        const a = s.a;
        const io = s.worker.io;
        const context = u.field(j.target, "context") catch ".";
        var file = s.opts.file orelse (u.field(j.target, "dockerfile") catch "Dockerfile");
        const inline_text = u.get(j.target, "dockerfile-inline");
        if (inline_text != null or eq(u8, file, "-")) {
            file = try fmt(a, "{s}/Dockerfile", .{j.stage});
            try u.write(io, file, if (inline_text) |v| try u.str(v) else try u.read(a, io, "-", 1 << 20), false);
        } else if (!std.fs.path.isAbsolute(file) and s.opts.file == null) {
            file = try std.fs.path.join(a, &.{ context, file });
        }
        try j.add("--local", try fmt(a, "context={s}", .{context}));
        try j.add("--local", try fmt(a, "dockerfile={s}", .{std.fs.path.dirname(file) orelse "."}));
        try j.opt("filename", std.fs.path.basename(file));
    }
    fn contextArg(j: *Job, key: Str, raw: Str) !void {
        const a = j.s.a;
        var path = raw;
        if (std.mem.cutPrefix(u8, raw, "target:")) |dep| {
            const layout = try u.field(j.s.layouts, dep);
            const data = try u.read(a, j.s.worker.io, try fmt(a, "{s}/index.json", .{layout}), 1 << 20);
            const entries = try u.list(try u.parse(a, data), "manifests");
            if (entries.len == 0) return error.MissingManifest;
            try j.add("--oci-layout", try fmt(a, "{s}={s}", .{ key, layout }));
            path = try fmt(a, "oci-layout://{s}@{s}", .{ key, try u.field(entries[0], "digest") });
        } else if (!std.mem.startsWith(u8, raw, "docker-image://") and !std.mem.startsWith(u8, raw, "oci-layout://")) {
            try j.add("--local", try fmt(a, "{s}={s}", .{ key, raw }));
            path = try fmt(a, "local:{s}", .{key});
        }
        try j.opt(try fmt(a, "context:{s}", .{key}), path);
    }
    fn frontend(j: *Job) !void {
        const s = j.s;
        const opts = s.opts;
        const a = s.a;
        if (opts.progress) |value| try j.add("--progress", value);
        if (opts.@"no-cache" or enabled(j.target, "no-cache")) try j.args.append(a, "--no-cache");
        if (opts.pull or enabled(j.target, "pull")) try j.opt("image-resolve-mode", "pull");
        try j.opt("platform", opts.platform orelse try joined(a, try u.list(j.target, "platforms")));
        try j.opt("target", opts.target orelse (u.field(j.target, "target") catch ""));
        try j.opt("force-network-mode", opts.network orelse (u.field(j.target, "network") catch ""));
        for ([_]Str{ "build-arg", "label" }, [_]Str{ "args", "labels" }, [_][]const Str{ opts.@"build-arg".items, opts.label.items }) |flag, key, extra| {
            const fields = try u.map(u.get(j.target, key) orelse empty);
            for (fields.keys(), fields.values()) |name, v| try j.opt(try fmt(a, "{s}:{s}", .{ flag, name }), if (v == .string) v.string else try u.json(a, v));
            for (extra) |pair| {
                const value = if (u.key(pair).len == pair.len) try fmt(a, "{s}={s}", .{ pair, s.env.getPosix(pair) orelse return error.MissingEnvironment }) else pair;
                try j.add("--opt", try fmt(a, "{s}:{s}", .{ flag, value }));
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
    fn outputs(j: *Job, tar: Str) !bool {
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
        if (outputs_list.items.len == 0 and (opts.load or (eq(u8, j.s.builder, profiles.native) and names.len != 0))) try outputs_list.append(a, "type=docker");
        var load = false;
        for (outputs_list.items) |output| {
            var value = output;
            if (eq(u8, value, "type=cacheonly")) continue;
            if (std.mem.cutPrefix(u8, value, "type=registry")) |suffix| value = try fmt(a, "type=image,push=true{s}", .{suffix});
            const docker = std.mem.startsWith(u8, value, "type=docker");
            if ((docker or std.mem.startsWith(u8, value, "type=image")) and names.len != 0) value = try fmt(a, "{s},\"name={s}\"", .{ value, names });
            if (docker and std.mem.indexOf(u8, value, "dest=") == null) {
                value = try fmt(a, "{s},dest={s}", .{ value, tar });
                load = true;
            }
            try j.add("--output", value);
        }
        return load;
    }
    fn build(j: *Job, layout: ?Str) !V {
        const s = j.s;
        const a = s.a;
        const io = s.worker.io;
        const opts = s.opts;
        try j.args.appendSlice(a, &.{ s.worker.ctl, "--addr", s.worker.endpoint, "build", "--frontend", "dockerfile.v0" });
        try j.recipe();
        const meta = try fmt(a, "{s}/meta", .{j.stage});
        const ref = try fmt(a, "{s}/ref", .{j.stage});
        try j.add("--metadata-file", meta);
        try j.add("--ref-file", ref);
        try j.frontend();
        for ([_]Str{ "--secret", "--import-cache", "--export-cache", "--ssh" }, [_]Str{ "secret", "cache-from", "cache-to", "ssh" }, [_][]const Str{ opts.secret.items, opts.@"cache-from".items, opts.@"cache-to".items, opts.ssh.items }) |flag, key, extra| {
            for (try u.list(j.target, key)) |v| try j.add(flag, try spec(a, v));
            for (extra) |v| try j.add(flag, v);
        }
        const tar = try fmt(a, "{s}/image.tar", .{j.stage});
        const load = try j.outputs(tar);
        if (layout) |path| try j.add("--output", try fmt(a, "type=oci,tar=false,dest={s}", .{path}));
        try u.run(io, j.args.items, s.dir);
        if (load) try @import("../runtime/archive.zig").load(io, s.engine, tar);
        const bytes = u.read(a, io, meta, 4 << 20) catch |err| switch (err) {
            error.FileNotFound => "{}",
            else => return err,
        };
        var data = try u.parse(a, bytes);
        const id = u.read(a, io, ref, 4096) catch |err| switch (err) {
            error.FileNotFound => return data,
            else => return err,
        };
        try u.put(a, &data, "buildx.build.ref", .{ .string = try fmt(a, "{s}/{s}", .{ s.builder, std.mem.trim(u8, id, " \r\n") }) });
        return data;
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
    for (fields.keys(), fields.values()) |k, v| try parts.append(a, try fmt(a, "{s}={s}", .{ k, if (v == .string) v.string else try u.json(a, v) }));
    return std.mem.join(a, ",", parts.items);
}
