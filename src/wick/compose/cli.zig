const std = @import("std");
const c = @import("c");
const wire = @import("wire.zig");
const plan = @import("plan.zig");
const model = @import("model.zig");
const Str = []const u8;
const eq = std.mem.eql;

// Docker Compose 5.8.1 --help. -1 removes the client limit. The engine
// always imposes its own bound on the number of outstanding preparations.
fn parallelLimit(value: Str) !u8 {
    if (eq(u8, value, "-1")) return wire.parallel_max;
    for (value) |byte| if (!std.ascii.isDigit(byte)) return error.Usage;
    const n = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
    if (n == 0) return error.Usage;
    return @intCast(@min(n, wire.parallel_max));
}

test "parallel flag clamps to the preparation budget" {
    const t = std.testing;
    try t.expectEqual(1, try parallelLimit("1"));
    try t.expectEqual(wire.parallel_max, try parallelLimit("-1"));
    try t.expectEqual(wire.parallel_max, try parallelLimit("1024"));
    for ([_]Str{ "", "0", "1_0", "-2", "x" }) |bad| {
        try t.expectError(error.Usage, parallelLimit(bad));
    }
}

const Args = []const [:0]const u8;
const Allocator = std.mem.Allocator;
const Output = enum { json, profiles, services, images, quiet };

// Arguments and parsed strings borrow argv or the invocation arena.
// Complete validation before project discovery, environment reads or I/O.
const Invocation = struct {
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
    preserve: bool = false,
    remove_orphans: bool = false,
    wait_ready: bool = false,
    foreground: bool = false,
    watch: @import("watch.zig").Options = .{},
    resolve_files: bool = true,
    output: Output = .json,

    fn parse(self: *Invocation, arena: Allocator, args: Args) !void {
        var index: usize = 0;
        while (index < args.len and std.mem.startsWith(u8, args[index], "-")) : (index += 1) {
            try self.global(arena, args, &index);
        }
        if (index == args.len) return error.Usage;
        const name = args[index];
        const flags = args[index + 1 ..];
        if (eq(u8, name, "version")) {
            self.version = try @import("version.zig").parse(flags);
            return;
        }
        if (eq(u8, name, "pull")) {
            self.resolve_files = false;
            self.pull = .{ .dry = self.dry };
            return self.pull.?.parse(arena, flags, &self.selection);
        }
        if (eq(u8, name, "config")) return self.config(flags);
        self.watch.standalone = eq(u8, name, "watch");
        self.watch.enabled = self.watch.standalone;
        const op = if (self.watch.standalone)
            plan.Command.up
        else
            std.meta.stringToEnum(plan.Command, name) orelse return @import("flags.zig").unknown(name);
        self.command = op;
        self.resolve_files = switch (op) {
            .up, .plan, .run => true,
            else => false,
        };
        switch (op) {
            .logs, .ps, .exec, .run => {
                if (self.dry) return error.Usage;
                try self.commands.parse(arena, op, flags, &self.selection);
            },
            .build => {
                const values = try arena.alloc(Str, flags.len);
                for (flags, values) |arg, *v| v.* = arg;
                try self.builds.parse(arena, values);
                self.selection.mode = .build;
                self.selection.targets = self.builds.names;
                self.selection.dependencies = self.builds.dependencies;
                self.dry = self.dry or self.builds.dry;
            },
            .up, .plan, .start, .stop, .restart, .down => try self.lifecycle(arena, op, flags),
        }
    }

    fn global(self: *Invocation, arena: Allocator, args: Args, index: *usize) !void {
        const arg = args[index.*];
        if (eq(u8, arg, "--dry-run")) {
            self.dry = true;
            return;
        }
        const key = std.mem.sliceTo(arg, '=');
        const value = if (key.len == arg.len)
            try next(args, index)
        else if (std.mem.startsWith(u8, key, "--"))
            arg[key.len + 1 ..]
        else
            return error.Usage;

        if (eq(u8, key, "--profile")) {
            try self.selection.enabled.put(arena, value, .null);
        } else if (eq(u8, key, "--env-file")) {
            try self.env_files.append(arena, value);
        } else if (eq(u8, key, "--parallel")) {
            if (self.parallel != null) return error.Usage;
            self.parallel = try parallelLimit(value);
        } else if (eq(u8, key, "-f") or eq(u8, key, "--file")) {
            try self.files.add(value);
        } else if (eq(u8, key, "-p") or eq(u8, key, "--project-name")) {
            self.project = value;
        } else return error.Usage;
    }

    fn config(self: *Invocation, flags: Args) !void {
        var selected = false;
        var format = false;
        for (flags) |arg| {
            if (eq(u8, arg, "--no-env-resolution")) {
                self.resolve_files = false;
                continue;
            }
            if (format) {
                if (!eq(u8, arg, "json")) return error.Usage;
                format = false;
                continue;
            }
            if (selected) return error.Usage;
            selected = true;
            if (eq(u8, arg, "--format")) {
                format = true;
            } else if (eq(u8, arg, "--format=json")) {
                self.output = .json;
            } else if (eq(u8, arg, "--services")) {
                self.output = .services;
            } else if (eq(u8, arg, "--profiles")) {
                self.output = .profiles;
            } else if (eq(u8, arg, "--images")) {
                self.output = .images;
            } else if (eq(u8, arg, "-q") or eq(u8, arg, "--quiet")) {
                self.output = .quiet;
            } else return error.Usage;
        }
        if (format) return error.Usage;
        if (self.output == .services or self.output == .profiles) self.resolve_files = false;
    }

    fn lifecycle(self: *Invocation, arena: Allocator, op: plan.Command, flags: Args) !void {
        const startup = op == .up or op == .plan;
        self.selection.mode = if (startup) .startup else .lifecycle;
        var detached = op == .plan;
        // Plan shares startup options. Stop and restart use the timeout subset.
        var scanner = @import("flags.zig").init(if (startup) .up else .down, flags);
        while (scanner.rest.len != 0 or scanner.short.len != 0) {
            if (self.watch.standalone and !scanner.positional and scanner.short.len == 0) {
                if (self.watch.parse(scanner.rest[0])) {
                    scanner.rest = scanner.rest[1..];
                    continue;
                }
            }
            const token = try scanner.next() orelse break;
            const flag = token.id orelse {
                try self.selection.targets.put(arena, token.value, .null);
                continue;
            };
            switch (flag) {
                .@"dry-run" => self.dry = true,
                .timeout => {
                    if (op == .start or self.timeout_s != null) return error.Usage;
                    self.timeout_s = try @import("lifecycle.zig").seconds(token.value);
                },
                .@"remove-orphans" => {
                    if (!startup and op != .down) return error.Usage;
                    self.remove_orphans = true;
                },
                .detach => {
                    if (detached) return error.Usage;
                    detached = true;
                },
                .scale => try self.scales.add(arena, token.value),
                .@"force-recreate" => {
                    if (self.preserve) return error.Usage;
                    self.force = true;
                },
                .@"no-recreate" => {
                    if (self.force) return error.Usage;
                    self.preserve = true;
                },
                .wait, .watch => {
                    if (op != .up or self.watch.standalone) return error.Usage;
                    if (flag == .wait) self.wait_ready = true else self.watch.enabled = true;
                },
                .@"no-deps" => self.selection.dependencies = false,
                .build, .@"no-build" => {
                    if (self.builds.mode != .auto) return error.Usage;
                    self.builds.mode = if (flag == .build) .force else .never;
                },
                else => return error.NotYetSupported,
            }
        }
        if (self.watch.enabled) {
            if (detached or self.wait_ready or self.preserve) return error.Usage;
            if (self.watch.standalone and self.builds.mode == .auto) self.builds.mode = .force;
        } else self.foreground = op == .up and !detached and !self.wait_ready and !self.dry;
    }

    fn next(args: Args, index: *usize) ![:0]const u8 {
        index.* += 1;
        if (index.* == args.len) return error.Usage;
        return args[index.*];
    }
};

pub fn run(
    arena: std.mem.Allocator,
    args: []const [:0]const u8,
    host: Str,
    environ: std.process.Environ,
    out: *std.Io.Writer,
    code: *u8,
) !void {
    var options: Invocation = .{};
    try options.parse(arena, args);
    if (options.version) |format| return @import("version.zig").write(out, format);
    const files = &options.files;
    const selection = &options.selection;
    const builds = &options.builds;
    const command = options.command;
    if (files.count == 0) try files.discover();
    const inputs = try files.read(arena);
    const dir = std.fs.path.dirname(files.paths[0]) orelse ".";
    const absolute = c.realpath((try arena.dupeSentinel(u8, dir, 0)).ptr, null) orelse
        return error.ProjectDirectory;
    defer c.free(absolute);
    const fallback = std.fs.path.basename(std.mem.span(absolute));
    var diagnostic: model.Diagnostic = .{};
    var vars = @import("Variables.zig"){ .arena = arena, .host = environ };
    try @import("dotenv.zig").project(&vars, std.mem.span(absolute), options.env_files.items);
    try selection.environment(arena, vars.lookup("COMPOSE_PROFILES") orelse "");
    var result = model.normalizeFiles(arena, inputs, .{
        .selection = selection,
        .variables = &vars,
        .resolve_labels = (command == null and options.pull == null) or selection.mode == .startup,
        .resolve_files = options.resolve_files,
        .fallback = fallback,
        .directory = std.mem.span(absolute),
        .override = options.project,
        .diagnostic = &diagnostic,
    }) catch |err| {
        if (diagnostic.service) |key| std.debug.print("services.{f}: ", .{std.zig.fmtString(key)});
        if (diagnostic.field) |key| std.debug.print("{f}: ", .{std.zig.fmtString(key)});
        return err;
    };
    if (options.pull) |pull| return pull.run(arena, result.object.get("services").?.object, environ, out);
    if (command) |op| {
        builds.arguments = try @import("dotenv.zig").mapping(&vars, .{ .object = builds.arguments }, true);
        builds.directory = std.mem.span(absolute);
        const execute = @import("execute.zig");
        const offline = options.watch.enabled or (op == .build and (options.dry or builds.print));
        const execution = execute.Options{
            .commands = options.commands,
            .code = code,
            .host = if (environ.getPosix("DOCKER_HOST") == null and !offline)
                try @import("../runtime/local.zig").manage(arena, environ, .start)
            else
                host,
            .environ = environ,
            .builds = builds.*,
            .policy = .{
                .force = if (options.force) selection.targets else null,
                .preserve = options.preserve,
                .declared = if (options.remove_orphans) selection.all_services else null,
            },
            .wait_ready = options.wait_ready,
            .foreground = options.foreground,
            .timeout_s = options.timeout_s,
            .selection = selection,
            .scales = options.scales,
            .parallel = options.parallel orelse wire.parallel_default,
            .command = op,
            .dry = options.dry or op == .plan,
        };
        if (options.watch.enabled) {
            return @import("watch.zig").run(arena, result.object, execution, options.watch);
        }
        return execute.run(arena, result.object, execution, out);
    }
    switch (options.output) {
        .profiles => for (selection.declared.keys()) |key| try out.print("{s}\n", .{key}),
        .json => {
            try vars.transform(&result, true);
            try std.json.Stringify.value(result, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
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
        .quiet => {},
    }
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

    fn discover(self: *Files) !void {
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
        for (overrides) |path| {
            if (c.access(path.ptr, c.F_OK) != 0) continue;
            try self.add(path);
            break;
        }
    }

    fn read(self: *const Files, arena: std.mem.Allocator) ![]const Str {
        const bytes = try arena.alloc(u8, @import("parse.zig").bytes_max + 1);
        const inputs = try arena.alloc(Str, self.count);
        var len: usize = 0;
        for (self.paths[0..self.count], inputs) |path, *input| {
            errdefer std.debug.print("{f}: ", .{std.zig.fmtString(path)});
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
        &.{ "--parallel=2", "--parallel", "3", "plan" },
        &.{ "config", "--format" },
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
    try t.expect(cmd.remove_orphans and cmd.timeout_s == 4);
}

test "Compose distinguishes unsupported operations from malformed invocations" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    for ([_]Args{
        &.{"scale"},
        &.{ "down", "-v" },
        &.{ "up", "--pull=always" },
        &.{ "exec", "--privileged", "api", "sh" },
        &.{ "run", "--rm", "--user=0", "api" },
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
