const std = @import("std");
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = std.mem.eql;
const catalog = @import("catalog.zig");
const Row = catalog.Row;
const root = catalog.root;

pub fn flag(arg: Str) bool {
    return eq(u8, arg, "-h") or eq(u8, arg, "--help");
}

fn children(name: Str) ?[]const Row {
    if (eq(u8, name, "network")) return &catalog.network;
    if (eq(u8, name, "engine")) return &catalog.engine;
    if (eq(u8, name, "compose")) return &catalog.compose;
    if (eq(u8, name, "buildx")) return &catalog.buildx;
    if (eq(u8, name, "docker")) return &catalog.docker;
    return null;
}

fn lookup(rows: []const Row, name: Str) ?Row {
    for (rows) |row| if (row.summary.len != 0 and eq(u8, row.name, name)) return row;
    return null;
}

const Page = struct {
    out: *std.Io.Writer,
    purple: Str,
    bold: Str,
    reset: Str,

    fn list(self: Page, rows: []const Row) !void {
        for (rows) |row| {
            if (row.summary.len == 0) {
                try self.out.print("\n{s}{s}:{s}\n", .{ self.bold, row.name, self.reset });
            } else try self.out.print("  {s}{s:<14}{s}{s}\n", .{ self.purple, row.name, self.reset, row.summary });
        }
    }

    fn render(self: Page, path: Args) !void {
        var rows: ?[]const Row = &root;
        var item: Row = .{ .name = "wick", .summary = "Run Linux containers on Apple Silicon.", .syntax = "COMMAND [OPTIONS]" };
        for (path, 0..) |part, i| {
            item = lookup(rows orelse return error.UnknownCommand, part) orelse return error.UnknownCommand;
            rows = if (i == 0) children(part) else if (i == 1 and eq(u8, path[0], "buildx") and eq(u8, part, "imagetools")) &catalog.imagetools else null;
        }
        try self.out.print("{s}\n\n{s}Usage:{s}\n  {s}wick", .{ item.summary, self.bold, self.reset, self.purple });
        for (path) |part| try self.out.print(" {s}", .{part});
        try self.out.writeAll(self.reset);
        var width_used: usize = 6;
        for (path) |part| width_used += part.len + 1;
        var words = std.mem.tokenizeScalar(u8, item.syntax, ' ');
        while (words.next()) |word| {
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
        try self.options(path, item);
    }

    fn options(self: Page, path: Args, item: Row) !void {
        try self.heading("Options");
        try self.option("-h, --help", "Show help for this command");
        if (path.len == 1 and eq(u8, item.name, "exec")) {
            try self.option("-i, --interactive", "Keep standard input open");
            try self.option("-t, --tty", "Allocate a pseudo-terminal");
        }
        if (path.len == 3 and eq(u8, path[1], "imagetools")) {
            if (eq(u8, item.name, "inspect")) {
                try self.option("    --raw", "Print the original registry JSON");
                try self.option("    --format TEMPLATE", "Format the result with a Go template");
            } else {
                try self.option("-t, --tag IMAGE", "Publish under this name (repeatable)");
                try self.option("    --annotation KEY=VALUE", "Set metadata such as index:io.example.revision=abc");
                try self.option("    --dry-run", "Print the index without publishing");
                try self.option("    --append", "Append to an existing index");
                try self.option("-p, --platform PLATFORM", "Include only selected platforms");
                try self.option("-f, --file FILE", "Read a source descriptor from a file");
            }
        }
        if (path.len == 2 and eq(u8, path[0], "buildx") and eq(u8, item.name, "bake")) {
            try self.option("-f, --file FILE", "Read HCL or JSON (default docker-bake.hcl)");
            try self.option("    --builder NAME", "Use a builder profile or a Wick context");
            try self.option("    --set TARGET.KEY=VALUE", "Override a target field (repeatable)");
            try self.option("    --print", "Show the resolved plan without starting a VM");
            try self.option("    --load", "Load tagged ARM64 results into Wick");
            try self.option("    --push", "Publish image results to their registry");
        }
        if (path.len == 2 and eq(u8, path[0], "buildx") and eq(u8, item.name, "create")) {
            try self.option("    --name NAME", "Name this builder (or supply NAME directly)");
            try self.option("    --driver DRIVER", "remote and docker-container share Wick’s VM and cache");
            try self.option("    --use", "Select this builder for future builds");
            try self.option("    --bootstrap", "Start BuildKit and check the worker");
        }
        if (path.len > 0 and eq(u8, path[0], "compose")) try self.composeOptions(item);
        try self.heading("Global options");
        try self.option("    --color WHEN", "Color help and progress (auto, always, never)");
    }

    fn composeOptions(self: Page, item: Row) !void {
        if (eq(u8, item.name, "exec"))
            try self.option("-T, --no-TTY", "Disable automatic terminal allocation");
        if (eq(u8, item.name, "up") or eq(u8, item.name, "down") or eq(u8, item.name, "plan"))
            try self.option("    --remove-orphans", "Remove project containers for services absent from all files");
        if (eq(u8, item.name, "up") or eq(u8, item.name, "logs"))
            try self.option("    --log-filter", "Focus live logs with /SERVICE, / for all, /? for help (logs requires -f)");
        if (eq(u8, item.name, "watch")) {
            try self.option("    --no-up", "Watch an already running project");
            try self.option("    --quiet", "Hide build progress");
            try self.option("    --prune", "Prune dangling images after rebuilding");
            try self.option("    --dry-run", "Print active rules without starting the engine");
        }
        if (eq(u8, item.name, "up")) {
            try self.option("-w, --watch", "Watch files using each service’s develop rules");
            try self.option("-d, --detach", "Run in the background");
            try self.option("    --wait", "Wait for running or healthy services (implies -d)");
            try self.option("-V, --renew-anon-volumes", "Use fresh anonymous volumes when recreating containers");
            try self.option("    --force-recreate", "Replace selected containers");
            try self.option("    --no-recreate", "Keep existing containers despite changes");
            try self.option("    --build", "Build images before starting");
            try self.option("    --no-build", "Skip image builds");
            try self.option("    --no-deps", "Skip dependencies");
            try self.option("    --scale SERVICE=N", "Set the replica count");
            try self.option("-t, --timeout SECONDS", "Override the stop grace period");
        }
        if (eq(u8, item.name, "version")) {
            try self.option("    --short", "Print only the version number");
            try self.option("-f, --format FORMAT", "Select pretty or json output");
        } else if (eq(u8, item.name, "pull")) {
            try self.option("    --include-deps", "Pull dependencies of selected services");
            try self.option("    --ignore-buildable", "Skip services with build definitions");
            try self.option("    --ignore-pull-failures", "Report failed pulls and continue");
            try self.option("    --policy POLICY", "Override service policy with missing or always");
            try self.option("-q, --quiet", "Suppress successful pull messages");
        }
        try self.heading("Project options before the command");
        try self.option("-f, --file FILE", "Read a Compose file (repeatable)");
        try self.option("-p, --project-name NAME", "Set the project name");
        try self.option("    --env-file FILE", "Load variables from a file");
        try self.option("    --profile NAME", "Enable a service profile");
        try self.option("    --progress MODE", "Progress output (auto, layers, plain, json, quiet)");
        try self.option("    --parallel N", "Limit concurrent preparations");
        try self.option("    --dry-run", "Preview the plan");
    }

    fn heading(self: Page, title: Str) !void {
        try self.out.print("\n{s}{s}:{s}\n", .{ self.bold, title, self.reset });
    }

    fn option(self: Page, key: Str, description: Str) !void {
        try self.out.print("  {s:<28}{s}\n", .{ key, description });
    }

    fn footer(self: Page, path: Args, item: Row) !void {
        if (path.len == 0) {
            try self.out.print("\n{s}More Docker commands:{s}\n ", .{ self.bold, self.reset });
            var width: usize = 1;
            for (std.meta.fieldNames(@import("../runtime/docker.zig").Command)) |name| {
                if (lookup(&root, name) != null) continue;
                if (width + name.len > 74) {
                    try self.out.writeAll("\n ");
                    width = 1;
                }
                try self.out.print(" {s}{s}{s}", .{ self.purple, name, self.reset });
                width += name.len + 1;
            }
            try self.out.writeAll("\n\nTry wick run --rm alpine uname -m or wick help COMMAND.\n");
        } else if (eq(u8, item.name, "bake")) {
            try self.out.writeAll("\n  wick buildx bake -f docker-bake.hcl --print web\n");
        } else if (eq(u8, item.name, "run")) {
            try self.out.writeAll("\n  wick run --rm alpine uname -m\n  wick run --rm --secret id=NAME,env=VAR IMAGE\n");
        }
    }
};

pub const Color = enum { auto, always, never };

pub fn parseColor(args: *Args) !Color {
    if (args.len == 0) return .auto;
    const key = args.*[0];
    const raw = if (eq(u8, key, "--color")) blk: {
        if (args.len < 2) return error.MissingColor;
        args.* = args.*[1..];
        break :blk args.*[0];
    } else std.mem.cutPrefix(u8, key, "--color=") orelse return .auto;
    args.* = args.*[1..];
    return std.meta.stringToEnum(Color, raw) orelse error.InvalidColor;
}

pub fn useColor(mode: Color, env: std.process.Environ, fd: c_int) bool {
    return mode == .always or mode == .auto and isatty(fd) == 1 and
        env.getPosix("NO_COLOR") == null and !eq(u8, env.getPosix("TERM") orelse "", "dumb");
}

pub fn show(mode: Color, a: std.mem.Allocator, env: std.process.Environ, args: Args) !?Str {
    const explicit = args.len != 0 and eq(u8, args[0], "help");
    const path = if (explicit) args[1..] else if (args.len == 0 or (args.len == 1 and children(args[0]) != null)) args else blk: {
        if (args.len > 4 or !flag(args[args.len - 1])) return null;
        if (args.len == 4 and !(eq(u8, args[0], "buildx") and eq(u8, args[1], "imagetools"))) return null;
        if (args.len == 3 and children(args[0]) == null) return null;
        break :blk args[0 .. args.len - 1];
    };
    if (path.len > 0) {
        if (lookup(&root, path[0]) == null) return null;
        if (path.len > 1) {
            const group = children(path[0]) orelse return null;
            if (lookup(group, path[1]) == null) return null;
        }
    }
    var output: std.Io.Writer.Allocating = .init(a);
    const color = useColor(mode, env, 1);
    const page = Page{ .out = &output.writer, .bold = if (color) "\x1b[1m" else "", .purple = if (color) "\x1b[38;5;141m" else "", .reset = if (color) "\x1b[0m" else "" };
    try page.render(path);
    return output.written();
}
extern "c" fn isatty(fd: c_int) c_int;
