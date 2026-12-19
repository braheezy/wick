const std = @import("std");
const c = @import("c");
const wire = @import("wire.zig");
const plan = @import("plan.zig");
const model = @import("model.zig");
const Str = []const u8;
const eq = std.mem.eql;

pub const usage =
    \\wick compose [-f FILE...] [-p PROJECT] [--env-file FILE...] [--profile NAME...] [--dry-run] [--parallel N] plan | ps | down [-t SECONDS] [SERVICE...]
    \\wick compose [OPTIONS] start [SERVICE...]
    \\wick compose [OPTIONS] stop | restart [-t SECONDS] [SERVICE...]
    \\wick compose [OPTIONS] up -d [--scale SERVICE=N...] [-t SECONDS] [--build | --no-build] [--force-recreate] [--no-deps] [SERVICE...]
    \\wick compose [OPTIONS] ps [-a] [-q | --services | --format json] [--status STATE] [SERVICE...]
    \\wick compose [OPTIONS] logs [-f] [-t] [--tail N] [--index N] [--no-log-prefix] [SERVICE...]
    \\wick compose [OPTIONS] exec [-T] [--index N] [-e KEY=VALUE] [-w DIR] SERVICE COMMAND...
    \\wick compose [OPTIONS] run --rm [-T] [--no-deps] [-e KEY=VALUE] [-w DIR] SERVICE [COMMAND...]
    \\wick compose [OPTIONS] build [--builder NAME] [--with-dependencies] [--print]
    \\                   [--pull] [--no-cache] [--build-arg KEY=VALUE] [SERVICE...]
    \\wick compose [-f FILE...] [-p PROJECT] config [--no-env-resolution] [--format json | --services | --images | --profiles | -q]
    \\
;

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

fn lifecycleFlags(arena: std.mem.Allocator, flags: []const [:0]const u8, dry: *bool, timeout_s: *?u8) ![]const [:0]const u8 {
    const filtered = try arena.alloc([:0]const u8, flags.len);
    var n: usize = 0;
    var j: usize = 0;
    while (j < flags.len) : (j += 1) {
        const arg = flags[j];
        if (eq(u8, arg, "--dry-run")) {
            dry.* = true;
            continue;
        }
        const prefix = "--timeout=";
        const raw = if (eq(u8, arg, "-t") or eq(u8, arg, "--timeout")) blk: {
            j += 1;
            if (j == flags.len) return error.Usage;
            break :blk flags[j];
        } else if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else {
            filtered[n] = arg;
            n += 1;
            continue;
        };
        if (timeout_s.* != null) return error.Usage;
        timeout_s.* = try @import("lifecycle.zig").seconds(raw);
    }
    return filtered[0..n];
}

pub fn run(
    arena: std.mem.Allocator,
    args: []const [:0]const u8,
    host: Str,
    environ: std.process.Environ,
    out: *std.Io.Writer,
    code: *u8,
) !void {
    if (args.len == 1 and eq(u8, args[0], "--help")) return out.writeAll(usage);
    var selection: @import("profiles.zig").Selection = .{};
    var env_files: std.ArrayList(Str) = .empty;
    var files: Files = .{};
    var project: ?Str = null;
    var i: usize = 0;
    var dry = false;
    var parallel: ?u8 = null;
    while (i < args.len and std.mem.startsWith(u8, args[i], "-")) {
        if (std.mem.startsWith(u8, args[i], "--file=")) {
            try files.add(args[i]["--file=".len..]);
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, args[i], "--profile=")) {
            try selection.enabled.put(arena, args[i]["--profile=".len..], .null);
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, args[i], "--env-file=")) {
            try env_files.append(arena, args[i]["--env-file=".len..]);
            i += 1;
            continue;
        }
        if (eq(u8, args[i], "--dry-run")) {
            dry = true;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, args[i], "--parallel=")) {
            if (parallel != null) return error.Usage;
            parallel = try parallelLimit(args[i]["--parallel=".len..]);
            i += 1;
            continue;
        }
        if (i + 1 >= args.len) return error.Usage;
        const flag = args[i];
        if (eq(u8, flag, "--profile")) {
            try selection.enabled.put(arena, args[i + 1], .null);
        } else if (eq(u8, flag, "--env-file")) {
            try env_files.append(arena, args[i + 1]);
        } else if (eq(u8, flag, "--parallel")) {
            if (parallel != null) return error.Usage;
            parallel = try parallelLimit(args[i + 1]);
        } else if (eq(u8, flag, "-f") or eq(u8, flag, "--file")) {
            try files.add(args[i + 1]);
        } else if (eq(u8, flag, "-p") or eq(u8, flag, "--project-name")) {
            project = args[i + 1];
        } else return error.Usage;
        i += 2;
    }
    if (i == args.len) return error.Usage;
    var flags = args[i + 1 ..];
    var resolve_files = true;
    if (eq(u8, args[i], "config")) {
        const filtered = try arena.alloc([:0]const u8, flags.len);
        var n: usize = 0;
        for (flags) |arg| {
            if (eq(u8, arg, "--no-env-resolution")) {
                resolve_files = false;
                continue;
            }
            filtered[n] = arg;
            n += 1;
        }
        flags = filtered[0..n];
    }
    const command = std.meta.stringToEnum(plan.Command, args[i]);
    var timeout_s: ?u8 = null;
    var commands: @import("commands.zig").Options = .{};
    if (command) |op| {
        if (op == .logs or op == .ps or op == .exec or op == .run) {
            try commands.parse(arena, op, flags, &selection);
            if (dry) return error.Usage;
            flags = &.{};
        } else if (op != .build) {
            flags = try lifecycleFlags(arena, flags, &dry, &timeout_s);
        }
    }
    const flag = if (flags.len == 0) "" else flags[0];
    const json = flags.len == 2 and eq(u8, flag, "--format") and eq(u8, flags[1], "json");
    var scales: @import("replicas.zig").Overrides = .{};
    var force = false;
    var builds: @import("bake.zig").Options = .{};
    if (command) |op| {
        if (op == .build) {
            const values = try arena.alloc(Str, flags.len);
            for (flags, values) |arg, *v| v.* = arg;
            try builds.parse(arena, values);
            selection.mode = .build;
            selection.targets = builds.names;
            selection.dependencies = builds.dependencies;
            dry = dry or builds.dry;
        } else if (op == .up or op == .plan) {
            selection.mode = .startup;
            var detached = op == .plan;
            var j: usize = 0;
            while (j < flags.len) : (j += 1) {
                const arg = flags[j];
                if (eq(u8, arg, "--scale")) {
                    j += 1;
                    if (j == flags.len) return error.Usage;
                    try scales.add(arena, flags[j]);
                } else if (std.mem.startsWith(u8, arg, "--scale=")) {
                    try scales.add(arena, arg["--scale=".len..]);
                } else if (eq(u8, arg, "-d") or eq(u8, arg, "--detach")) {
                    if (detached) return error.Usage;
                    detached = true;
                } else if (eq(u8, arg, "--force-recreate")) {
                    force = true;
                } else if (eq(u8, arg, "--no-deps")) {
                    selection.dependencies = false;
                } else if (!std.mem.startsWith(u8, arg, "-")) {
                    try selection.targets.put(arena, arg, .null);
                } else if (builds.mode != .auto) {
                    return error.Usage;
                } else if (eq(u8, arg, "--build")) {
                    builds.mode = .force;
                } else if (eq(u8, arg, "--no-build")) {
                    builds.mode = .never;
                } else return error.Usage;
            }
            if (!detached) return error.Usage;
        } else if (op == .start or op == .stop or op == .restart or op == .down) {
            if (op == .start and timeout_s != null) return error.Usage;
            selection.mode = .lifecycle;
            for (flags) |arg| {
                if (std.mem.startsWith(u8, arg, "-")) return error.Usage;
                try selection.targets.put(arena, arg, .null);
            }
        }
    } else if (!eq(u8, args[i], "config") or (flags.len > 1 and !json)) return error.Usage;

    if (files.count == 0) try files.discover();
    const inputs = try files.read(arena);
    const dir = std.fs.path.dirname(files.paths[0]) orelse ".";
    const absolute = c.realpath((try arena.dupeSentinel(u8, dir, 0)).ptr, null) orelse
        return error.ProjectDirectory;
    defer c.free(absolute);
    const fallback = std.fs.path.basename(std.mem.span(absolute));
    var diagnostic: model.Diagnostic = .{};
    var vars = @import("Variables.zig"){ .arena = arena, .host = environ };
    try @import("dotenv.zig").project(&vars, std.mem.span(absolute), env_files.items);
    try selection.environment(arena, vars.lookup("COMPOSE_PROFILES") orelse "");
    var result = model.normalizeFiles(arena, inputs, .{
        .selection = &selection,
        .variables = &vars,
        .resolve_labels = command == null or selection.mode == .startup,
        .resolve_files = resolve_files and command != .build and command != .down and
            command != .start and command != .stop and command != .restart and command != .ps and command != .exec and command != .logs and !eq(u8, flag, "--services") and !eq(u8, flag, "--profiles"),
        .fallback = fallback,
        .directory = std.mem.span(absolute),
        .override = project,
        .diagnostic = &diagnostic,
    }) catch |err| {
        if (diagnostic.service) |key| std.debug.print("services.{f}: ", .{std.zig.fmtString(key)});
        if (diagnostic.field) |key| std.debug.print("{f}: ", .{std.zig.fmtString(key)});
        return err;
    };
    if (command) |op| {
        builds.arguments = try @import("dotenv.zig").mapping(&vars, .{ .object = builds.arguments }, true);
        builds.directory = std.mem.span(absolute);
        return @import("execute.zig").run(arena, result.object, .{
            .commands = commands,
            .code = code,
            .host = host,
            .environ = environ,
            .builds = builds,
            .force = if (force) selection.targets else null,
            .timeout_s = timeout_s,
            .selection = &selection,
            .scales = scales,
            .parallel = parallel orelse wire.parallel_default,
            .command = op,
            .dry = dry or op == .plan,
        }, out);
    }
    if (eq(u8, flag, "--profiles")) {
        for (selection.declared.keys()) |key| try out.print("{s}\n", .{key});
    } else if (json or flags.len == 0 or eq(u8, flag, "--format=json")) {
        try vars.transform(&result, true);
        try std.json.Stringify.value(result, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else if (eq(u8, flag, "--services") or eq(u8, flag, "--images")) {
        const services = result.object.get("services").?.object;
        for (services.keys()) |key| {
            const image = try model.imageName(arena, result.object, key);
            try out.print("{s}\n", .{if (eq(u8, flag, "--images")) image else key});
        }
    } else if (!eq(u8, flag, "-q") and !eq(u8, flag, "--quiet")) return error.Usage;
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
