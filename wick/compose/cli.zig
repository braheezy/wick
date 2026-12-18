const std = @import("std");
const c = @import("c");
const wire = @import("wire.zig");
const plan = @import("plan.zig");
const model = @import("model.zig");
const Str = []const u8;
const eq = std.mem.eql;

pub const usage =
    \\wick compose [-f FILE] [-p PROJECT] [--dry-run] [--parallel N] plan | up -d | ps | down
    \\wick compose [-f FILE] [-p PROJECT] config [--format json | --services | --images | -q]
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

pub fn run(
    arena: std.mem.Allocator,
    args: []const [:0]const u8,
    host: Str,
    out: *std.Io.Writer,
) !void {
    if (args.len == 1 and eq(u8, args[0], "--help")) return out.writeAll(usage);
    var file: ?[:0]const u8 = null;
    var project: ?Str = null;
    var i: usize = 0;
    var dry = false;
    var parallel: ?u8 = null;
    while (i < args.len and std.mem.startsWith(u8, args[i], "-")) {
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
        if (eq(u8, flag, "--parallel")) {
            if (parallel != null) return error.Usage;
            parallel = try parallelLimit(args[i + 1]);
        } else if (eq(u8, flag, "-f") or eq(u8, flag, "--file")) {
            if (file != null) return error.MultipleFiles;
            file = args[i + 1];
        } else if (eq(u8, flag, "-p") or eq(u8, flag, "--project-name")) {
            project = args[i + 1];
        } else return error.Usage;
        i += 2;
    }
    if (i == args.len) return error.Usage;
    const flags = args[i + 1 ..];
    const flag = if (flags.len == 0) "" else flags[0];
    const json = flags.len == 2 and eq(u8, flag, "--format") and eq(u8, flags[1], "json");
    const command = std.meta.stringToEnum(plan.Command, args[i]);
    if (command) |op| {
        if (op == .up) {
            if (flags.len != 1) return error.Usage;
            if (!eq(u8, flag, "-d") and !eq(u8, flag, "--detach")) return error.Usage;
        } else if (flags.len != 0) return error.Usage;
    } else if (!eq(u8, args[i], "config") or (flags.len > 1 and !json)) return error.Usage;

    const path = file orelse try discover();
    const stdin = eq(u8, path, "-");
    const fd = if (stdin) 0 else c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.OpenProject;
    defer if (!stdin) {
        _ = c.close(fd);
    };
    const bytes = try arena.alloc(u8, @import("parse.zig").bytes_max + 1);
    var len: usize = 0;
    while (len < bytes.len) {
        const n = c.read(fd, bytes[len..].ptr, bytes.len - len);
        if (n < 0) return error.ReadProject;
        if (n == 0) break;
        len += @intCast(n);
    }
    const dir = std.fs.path.dirname(path) orelse ".";
    const absolute = c.realpath((try arena.dupeSentinel(u8, dir, 0)).ptr, null) orelse
        return error.ProjectDirectory;
    defer c.free(absolute);
    const fallback = std.fs.path.basename(std.mem.span(absolute));
    var diagnostic: model.Diagnostic = .{};
    const result = model.normalize(arena, bytes[0..len], .{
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
        return @import("execute.zig").run(arena, result.object, .{
            .host = host,
            .parallel = parallel orelse wire.parallel_default,
            .command = op,
            .dry = dry or op == .plan,
        }, out);
    }
    if (json or flags.len == 0 or eq(u8, flag, "--format=json")) {
        try std.json.Stringify.value(result, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else if (eq(u8, flag, "--services") or eq(u8, flag, "--images")) {
        const services = result.object.get("services").?.object;
        for (services.keys(), services.values()) |key, service| {
            const image = service.object.get("image").?.string;
            try out.print("{s}\n", .{if (eq(u8, flag, "--images")) image else key});
        }
    } else if (!eq(u8, flag, "-q") and !eq(u8, flag, "--quiet")) return error.Usage;
}

fn discover() ![:0]const u8 {
    const names = [_][:0]const u8{
        "compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml",
    };
    for (names) |name| {
        if (c.access(name.ptr, c.F_OK) == 0) return name;
    }
    return error.ProjectNotFound;
}
