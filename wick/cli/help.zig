const std = @import("std");
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = std.mem.eql;
const Row = struct { name: Str, summary: Str, syntax: Str = "" };

const root = [_]Row{
    .{ .name = "Common commands", .summary = "" },
    .{ .name = "run", .summary = "Run a command in a new container", .syntax = "[OPTIONS] IMAGE [COMMAND...]" },
    .{ .name = "ps", .summary = "List containers" },
    .{ .name = "exec", .summary = "Run a command in a running container" },
    .{ .name = "logs", .summary = "Read container output" },
    .{ .name = "compose", .summary = "Manage a multi-service project", .syntax = "[OPTIONS] COMMAND" },
    .{ .name = "build", .summary = "Build and load a local image", .syntax = "[OPTIONS] PATH" },
    .{ .name = "Images and builds", .summary = "" },
    .{ .name = "images", .summary = "List local images" },
    .{ .name = "pull", .summary = "Download an image" },
    .{ .name = "login", .summary = "Sign in to a registry" },
    .{ .name = "logout", .summary = "Remove registry credentials" },
    .{ .name = "buildx", .summary = "Build images and evaluate Bake files", .syntax = "COMMAND" },
    .{ .name = "Local environment", .summary = "" },
    .{ .name = "engine", .summary = "Manage the local virtual machine", .syntax = "COMMAND" },
    .{ .name = "docker", .summary = "Connect Docker tools to Wick", .syntax = "setup" },
    .{ .name = "context", .summary = "Manage Docker contexts" },
    .{ .name = "info", .summary = "Show engine information" },
    .{ .name = "version", .summary = "Show client and engine versions" },
};
const engine = [_]Row{
    .{ .name = "Commands", .summary = "" },
    .{ .name = "start", .summary = "Start the local engine", .syntax = "[--project-ro DIR | --project-rw DIR]" },
    .{ .name = "restart", .summary = "Restart the engine", .syntax = "[--project-ro DIR | --project-rw DIR]" },
    .{ .name = "stop", .summary = "Shut down the engine" },
    .{ .name = "status", .summary = "Check whether the engine is running" },
    .{ .name = "logs", .summary = "Read engine logs" },
    .{ .name = "doctor", .summary = "Check the installation" },
    .{ .name = "socket", .summary = "Print the Docker socket address" },
    .{ .name = "config", .summary = "View or change VM defaults", .syntax = "[--cpus 1..4] [--memory 2G|4G|8G] [--idle-seconds N]" },
    .{ .name = "login", .summary = "Control startup at macOS login", .syntax = "on|off" },
};
const compose = [_]Row{
    .{ .name = "Project", .summary = "" },
    .{ .name = "config", .summary = "Validate or render the project", .syntax = "[--no-env-resolution] [--format json | --services | --images | --profiles | -q]" },
    .{ .name = "plan", .summary = "Preview startup", .syntax = "[SERVICE...]" },
    .{ .name = "build", .summary = "Build service images", .syntax = "[--builder NAME] [--with-dependencies] [--print] [--pull] [--no-cache] [--build-arg KEY=VALUE] [SERVICE...]" },
    .{ .name = "Lifecycle", .summary = "" },
    .{ .name = "up", .summary = "Create and start services", .syntax = "-d [--scale SERVICE=N] [-t SECONDS] [--build | --no-build] [--force-recreate] [--no-deps] [SERVICE...]" },
    .{ .name = "start", .summary = "Start existing containers", .syntax = "[SERVICE...]" },
    .{ .name = "stop", .summary = "Stop services", .syntax = "[-t SECONDS] [SERVICE...]" },
    .{ .name = "restart", .summary = "Restart services", .syntax = "[-t SECONDS] [SERVICE...]" },
    .{ .name = "down", .summary = "Stop and remove services", .syntax = "[-t SECONDS] [SERVICE...]" },
    .{ .name = "Inspect and run", .summary = "" },
    .{ .name = "ps", .summary = "List service containers", .syntax = "[-a] [-q | --services | --format json] [--status STATE] [SERVICE...]" },
    .{ .name = "logs", .summary = "Read service output", .syntax = "[-f] [-t] [--tail N] [--index N] [--no-log-prefix] [SERVICE...]" },
    .{ .name = "exec", .summary = "Run a command in a service", .syntax = "[-T] [--index N] [-e KEY=VALUE] [-w DIR] SERVICE COMMAND..." },
    .{ .name = "run", .summary = "Run a one-off container", .syntax = "--rm [-T] [--no-deps] [-e KEY=VALUE] [-w DIR] SERVICE [COMMAND...]" },
};
const buildx = [_]Row{
    .{ .name = "Commands", .summary = "" },
    .{ .name = "build", .summary = "Build with explicit output options", .syntax = "[OPTIONS] PATH" },
    .{ .name = "bake", .summary = "Build targets from HCL, JSON or Compose", .syntax = "[-f FILE] [--set KEY=VALUE] [--print] [TARGET...]" },
    .{ .name = "version", .summary = "Show the Buildx version" },
    .{ .name = "imagetools", .summary = "Inspect or create registry manifests", .syntax = "inspect|create [OPTIONS] IMAGE..." },
};
const docker = [_]Row{ .{ .name = "Commands", .summary = "" }, .{ .name = "setup", .summary = "Create the Wick Docker context" } };

pub fn flag(arg: Str) bool {
    return eq(u8, arg, "-h") or eq(u8, arg, "--help");
}

fn children(name: Str) ?[]const Row {
    if (eq(u8, name, "engine")) return &engine;
    if (eq(u8, name, "compose")) return &compose;
    if (eq(u8, name, "buildx")) return &buildx;
    if (eq(u8, name, "docker")) return &docker;
    return null;
}

fn lookup(rows: []const Row, name: Str) ?Row {
    for (rows) |row| if (row.summary.len != 0 and eq(u8, row.name, name)) return row;
    return null;
}

const Page = struct {
    out: *std.Io.Writer,
    purple: Str,
    reset: Str,

    fn list(self: Page, rows: []const Row) !void {
        for (rows) |row| {
            if (row.summary.len == 0) {
                try self.out.print("\n{s}{s}{s}\n", .{ self.purple, row.name, self.reset });
            } else try self.out.print("  {s:<14}{s}\n", .{ row.name, row.summary });
        }
    }

    fn render(self: Page, path: Args) !void {
        var rows: ?[]const Row = &root;
        var item: Row = .{ .name = "wick", .summary = "Run Linux containers on Apple Silicon.", .syntax = "COMMAND [OPTIONS]" };
        for (path, 0..) |part, i| {
            item = lookup(rows orelse return error.UnknownCommand, part) orelse return error.UnknownCommand;
            rows = if (i == 0) children(part) else null;
        }
        try self.out.print("{s}\n\n{s}Usage{s}\n  wick", .{ item.summary, self.purple, self.reset });
        for (path) |part| try self.out.print(" {s}", .{part});
        var width_used: usize = 6;
        for (path) |part| width_used += part.len + 1;
        var options = std.mem.tokenizeScalar(u8, item.syntax, ' ');
        while (options.next()) |word| {
            if (width_used + word.len + 1 > 76) {
                try self.out.writeAll("\n     ");
                width_used = 5;
            }
            try self.out.print(" {s}", .{word});
            width_used += word.len + 1;
        }
        try self.out.writeByte('\n');
        if (rows) |commands| try self.list(commands);
        try self.footer(path, item);
    }

    fn footer(self: Page, path: Args, item: Row) !void {
        if (path.len == 0) {
            try self.out.print("\n{s}More Docker commands{s}\n ", .{ self.purple, self.reset });
            var width: usize = 1;
            for (std.meta.fieldNames(@import("../runtime/docker.zig").Command)) |name| {
                if (lookup(&root, name) != null) continue;
                if (width + name.len > 74) {
                    try self.out.writeAll("\n ");
                    width = 1;
                }
                try self.out.print(" {s}", .{name});
                width += name.len + 1;
            }
            try self.out.writeAll("\n\nTry wick run --rm alpine uname -m or wick help COMMAND.\n");
        } else if (eq(u8, path[0], "compose")) {
            try self.out.writeAll("\nProject options before COMMAND\n  -f FILE  -p PROJECT  --profile NAME  --env-file FILE\n  --dry-run  --parallel N\n");
        } else if (eq(u8, item.name, "bake")) {
            try self.out.writeAll("\n  wick buildx bake -f docker-bake.hcl --print web\n");
        } else if (eq(u8, item.name, "run")) {
            try self.out.writeAll("\n  wick run --rm alpine uname -m\n  wick run --rm --secret id=NAME,env=VAR IMAGE\n");
        }
    }
};

pub fn show(a: std.mem.Allocator, env: std.process.Environ, args: Args) !?Str {
    const explicit = args.len != 0 and eq(u8, args[0], "help");
    const path = if (explicit) args[1..] else if (args.len == 0 or (args.len == 1 and children(args[0]) != null)) args else blk: {
        if (args.len > 3 or !flag(args[args.len - 1])) return null;
        if (args.len == 3 and children(args[0]) == null) return null;
        break :blk args[0 .. args.len - 1];
    };
    const client = @import("../runtime/docker.zig");
    if (path.len > 0 and explicit and (client.supports(path[0]) or client.offline(path[0])) and !eq(u8, path[0], "run")) return null;
    if (path.len > 0 and lookup(&root, path[0]) == null and !explicit) return null;
    if (path.len == 1 and @import("../runtime/docker.zig").supports(path[0]) and !eq(u8, path[0], "run") and !explicit) return null;
    var output: std.Io.Writer.Allocating = .init(a);
    const color = isatty(1) == 1 and env.getPosix("NO_COLOR") == null and !eq(u8, env.getPosix("TERM") orelse "", "dumb");
    const page = Page{ .out = &output.writer, .purple = if (color) "\x1b[1;38;5;141m" else "", .reset = if (color) "\x1b[0m" else "" };
    try page.render(path);
    return output.written();
}
extern "c" fn isatty(fd: c_int) c_int;
