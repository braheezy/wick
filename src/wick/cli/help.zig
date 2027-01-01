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

fn subgroup(group: Str, name: Str) ?[]const Row {
    if (eq(u8, group, "buildx") and eq(u8, name, "imagetools")) return &catalog.imagetools;
    if (eq(u8, group, "compose") and eq(u8, name, "bridge")) return &catalog.bridge;
    if (eq(u8, group, "bridge") and eq(u8, name, "transformations")) return &catalog.transformations;
    if (eq(u8, group, "compose") and eq(u8, name, "alpha")) return &catalog.alpha;
    return null;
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
            if (eq(u8, row.name, "docker-cli-plugin-hooks")) continue;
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
            rows = if (i == 0) children(part) else subgroup(path[i - 1], part);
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
        if (path.len == 2 and eq(u8, path[0], "network") and eq(u8, path[1], "create")) {
            try self.heading("Bridge options");
            try createOptions(self.out, .@"network create");
        }
    }

    fn imageToolOptions(self: Page, item: Row) !void {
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

    fn alphaOptions(self: Page, item: Row) !void {
        if (eq(u8, item.name, "generate")) {
            try self.option("    --format yaml|json", "Select output format");
            try self.option("    --name NAME", "Set project name");
            try self.option("    --project-dir PATH", "Relativize bind mounts against PATH");
        } else {
            try self.option("    --image", "Include image names");
            try self.option("    --networks", "Include service networks");
            try self.option("    --ports", "Include published ports");
            try self.option("    --spaces", "Indent with spaces");
            try self.option("    --indentation-size N", "Indentation width (0 to 64)");
        }
        try self.option("    --dry-run", "Do not change containers");
        try self.composeProjectOptions();
    }

    fn bridgeOptions(self: Page, path: Args) !void {
        if (path.len == 3 and eq(u8, path[2], "convert")) {
            try self.option("-o, --output DIR", "Write resources under DIR (default out)");
            try self.option("-t, --transformation IMAGE", "Select a transformer image, repeatable");
            try self.option("    --templates DIR", "Supply local templates");
            try self.option("-y, --yes", "Replace matching output files");
        } else if (path.len == 4 and eq(u8, path[3], "create")) {
            try self.option("-f, --from IMAGE", "Read templates from a local image");
        } else if (path.len == 4) {
            try self.option("-q, --quiet", "Only display transformer names");
            try self.option("    --format table|json", "Select output format");
        }
    }

    fn options(self: Page, path: Args, item: Row) !void {
        try self.heading("Options");
        try self.option("-h, --help", "Show help for this command");
        if (eq(u8, item.name, "docker-cli-plugin-hooks")) return self.option("    --dry-run", "Execute command in dry run mode");
        if (path.len >= 2 and eq(u8, path[1], "bridge")) {
            return self.bridgeOptions(path);
        }
        if (path.len == 3 and eq(u8, path[1], "alpha")) return self.alphaOptions(item);
        if (eq(u8, item.name, "build")) {
            try self.option("    --ssh default|ID=PATH", "Forward an SSH agent during build");
        }
        if (path.len == 2 and eq(u8, path[0], "engine") and eq(u8, item.name, "provision")) {
            try self.option("    --archive FILE", "Read BuildKit from a local archive");
            try self.option("    --with-git", "Install pinned Git tools on a new builder disk");
            try self.option("    --git-packages DIR", "Install Git from local pinned Alpine packages");
            try self.option("    --gib N", "Create a disk of 1 to 128 GiB (default 16)");
            try self.option("    --add-amd64-emulator", "Install QEMU beside an existing disk without changing it");
        }
        if (path.len == 1 and eq(u8, item.name, "exec")) {
            try self.option("-i, --interactive", "Keep standard input open");
            try self.option("-t, --tty", "Allocate a pseudo-terminal");
        }
        if (path.len == 3 and eq(u8, path[1], "imagetools")) try self.imageToolOptions(item);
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
        if (path.len == 1 and eq(u8, path[0], "run")) try createOptions(self.out, .run);
        try self.heading("Global options");
        try self.option("    --color WHEN", "Color terminal output (auto, always, never)");
    }

    fn catOptions(self: Page) !void {
        try self.option("-f, --file FILE", "Read one file or - for stdin (default is the base file)");
        try self.option("-p, --page", "Always page in a terminal via $PAGER or less -R");
        try self.option("    --no-page", "Disable automatic paging for files taller than the terminal");
    }

    fn planOptions(self: Page) !void {
        try self.option("    --offline", "Assume an empty engine without connecting to Wick");
        try self.option("    --format text|json", "Show actions or a structured startup plan");
        try self.option("    --no-color", "Disable terminal colors");
        try self.option("    --scale SERVICE=N", "Preview a different replica count");
        try self.option("    --build", "Preview rebuilding selected images");
        try self.option("    --no-deps", "Skip dependencies of selected services");
        try self.option("    --force-recreate", "Preview replacing selected containers");
        try self.option("    --always-recreate-deps", "Preview replacing implicit dependencies");
        try self.option("    --no-recreate", "Preview keeping existing containers");
        try self.option("    --no-build", "Skip image builds");
    }

    fn composeStartupOptions(self: Page, command: []const u8) !void {
        if (eq(u8, command, "start"))
            try self.option("    --wait", "Wait for running or healthy services");
        const create = eq(u8, command, "create");
        const up = eq(u8, command, "up");
        if (create or eq(u8, command, "scale"))
            try self.option("    --dry-run", "Preview changes without applying them");
        if (create) try self.option("    --quiet-pull", "Suppress pull progress");
        if (up or eq(u8, command, "scale"))
            try self.option("    --no-deps", "Skip dependencies");
        if (up or create) {
            try self.option("-y, --yes", "Assume yes for confirmation prompts");
            try self.option("    --force-recreate", "Replace selected containers");
            try self.option("    --no-recreate", "Keep existing containers despite changes");
            try self.option("    --build", "Build images before starting");
            try self.option("    --no-build", "Skip image builds");
            try self.option("    --scale SERVICE=N", "Set the replica count");
            try self.option("    --pull POLICY", "Set the image pull policy");
        }
        if (up) {
            try self.option("-w, --watch", "Watch files using each service’s develop rules");
            try self.option("-d, --detach", "Run in the background");
            try self.option("    --no-start", "Create service containers without starting them");
            try self.option("    --wait", "Wait for running or healthy services (implies -d)");
            try self.option("    --abort-on-container-exit", "Stop services when a container exits");
            try self.option("    --abort-on-container-failure", "Stop services when a container fails");
            try self.option("    --exit-code-from SERVICE", "Return the selected service exit status");
            try self.option("-V, --renew-anon-volumes", "Use fresh anonymous volumes when recreating containers");
            try self.option("    --always-recreate-deps", "Replace implicit dependencies");
            try self.option("-t, --timeout SECONDS", "Override the stop grace period");
        }
    }

    fn composeContainerOptions(self: Page, name: Str) !void {
        try self.dryRunOption(name);
        if (eq(u8, name, "ls") or eq(u8, name, "volumes")) {
            try self.option("-q, --quiet", "Print names only");
            try self.option("    --format FORMAT", "Select table or json output");
        }
        if (eq(u8, name, "ls")) {
            try self.option("-a, --all", "Include stopped projects");
            try self.option("    --filter name=PATTERN", "Match project names");
        }
        if (eq(u8, name, "kill")) {
            try self.option("-s, --signal SIGNAL", "Send a signal (default SIGKILL)");
            try self.option("    --remove-orphans", "Include orphaned service containers");
        } else if (eq(u8, name, "rm")) {
            try self.option("-f, --force", "Skip confirmation");
            try self.option("-s, --stop", "Stop running services before removal");
            try self.option("-v, --volumes", "Remove attached anonymous volumes");
        } else if (eq(u8, name, "wait")) {
            try self.option("    --down-project", "Remove the project after waiting");
        } else if (eq(u8, name, "stats")) {
            try self.option("-a, --all", "Include stopped containers");
            try self.option("    --aggregate", "Sum resource usage by project");
            try self.option("    --all-projects", "Show every Compose project");
            try self.option("    --format FORMAT", "Select table, json or a field template");
            try self.option("    --no-stream", "Read one sample");
            try self.option("    --no-trunc", "Show full container IDs");
        } else if (eq(u8, name, "events")) {
            try self.option("    --json", "Print one JSON object per event");
            try self.option("    --since TIME", "Replay events since a timestamp or duration ago");
            try self.option("    --until TIME", "Stop at a timestamp or duration ago");
        } else if (eq(u8, name, "commit")) {
            try self.option("-a, --author NAME", "Set the image author");
            try self.option("-c, --change INSTRUCTION", "Apply an image configuration change");
            try self.option("    --index N", "Select a service replica");
            try self.option("-m, --message TEXT", "Set the commit message");
            try self.option("-p, --pause", "Pause while snapshotting (default true)");
        } else if (eq(u8, name, "export")) {
            try self.option("    --index N", "Select a service replica");
            try self.option("-o, --output FILE", "Write a new tar file instead of stdout");
        } else if (eq(u8, name, "cp")) {
            try self.option("    --all", "Include one-off containers");
            try self.option("-a, --archive", "Preserve ownership");
            try self.option("-L, --follow-link", "Follow source links");
            try self.option("    --index N", "Select a service replica");
        } else if (eq(u8, name, "port")) {
            try self.option("    --index N", "Select a service replica");
            try self.option("    --protocol PROTOCOL", "Select TCP or UDP");
        } else if (eq(u8, name, "images")) {
            try self.option("-q, --quiet", "Print distinct image IDs");
            try self.option("    --format FORMAT", "Select table or json output");
        }
    }

    fn dryRunOption(self: Page, name: Str) !void {
        if (eq(u8, name, "publish")) return self.publishOptions();
        for ([_]Str{ "images", "ls", "volumes", "stats", "events", "top", "cp", "commit", "export", "port", "kill", "pause", "unpause", "rm", "wait" }) |command| {
            if (!eq(u8, name, command)) continue;
            try self.option("    --dry-run", "Read current state without making changes");
            break;
        }
    }

    fn publishOptions(self: Page) !void {
        try self.option("-y, --yes", "Confirm publishing the source files");
        try self.option("    --oci-version VERSION", "Use OCI 1.0 or 1.1 (default)");
        try self.option("    --insecure-registry", "Allow anonymous HTTP on 127.0.0.1");
        try self.option("    --resolve-image-digests", "Include a locked image override");
        try self.option("    --with-env", "Include referenced service env files");
        try self.option("    --dry-run", "Validate without uploading");
    }

    fn composeOptions(self: Page, item: Row) !void {
        if (eq(u8, item.name, "run")) {
            try self.option("-d, --detach", "Start in the background and print the container ID");
            try self.option("    --rm", "Remove the container on exit (required for attached runs)");
        }
        try self.composeCommandOptions(item);
    }

    fn composeCommandOptions(self: Page, item: Row) !void {
        try self.composeContainerOptions(item.name);
        if (eq(u8, item.name, "cat")) return self.catOptions();
        if (eq(u8, item.name, "exec"))
            try self.option("-T, --no-TTY", "Disable automatic terminal allocation");
        if (eq(u8, item.name, "down")) try self.downOptions();
        if (eq(u8, item.name, "build"))
            try self.option("    --push", "Publish builds with an explicit service image");
        if (eq(u8, item.name, "plan")) try self.planOptions();
        for ([_]Str{ "up", "create", "down", "plan", "run", "watch" }) |command| {
            if (eq(u8, item.name, command)) {
                try self.option("    --remove-orphans", "Remove orphaned project containers");
                break;
            }
        }
        if (eq(u8, item.name, "up") or eq(u8, item.name, "logs"))
            try self.option("    --log-filter", "Focus live logs with /SERVICE, / for all, /? for help (logs requires -f)");
        if (eq(u8, item.name, "watch")) {
            try self.option("    --no-up", "Watch an already running project");
            try self.option("    --quiet", "Hide build progress");
            try self.option("    --prune", "Prune dangling images after rebuilding");
            try self.option("    --dry-run", "Print active rules without starting the engine");
        }
        try self.composeStartupOptions(item.name);
        if (eq(u8, item.name, "up") or eq(u8, item.name, "run")) {
            try self.option("    --quiet-build", "Suppress build progress");
            try self.option("    --quiet-pull", "Suppress pull progress");
        }
        if (eq(u8, item.name, "run"))
            try self.option("-q, --quiet", "Suppress progress output");
        if (eq(u8, item.name, "build"))
            try self.option("-q, --quiet", "Suppress build progress");
        if (eq(u8, item.name, "config"))
            try self.option("-q, --quiet", "Validate configuration without printing it");
        if (eq(u8, item.name, "ps"))
            try self.option("-q, --quiet", "Only show container IDs");
        if (eq(u8, item.name, "version")) {
            try self.option("    --short", "Print only the version number");
            try self.option("-f, --format FORMAT", "Select pretty or json output");
        } else if (eq(u8, item.name, "push")) {
            try self.option("    --include-deps", "Include service dependencies");
            try self.option("    --ignore-missing", "Skip missing local images");
            try self.option("-q, --quiet", "Suppress successful push messages");
        } else if (eq(u8, item.name, "pull")) {
            try self.option("    --include-deps", "Pull dependencies of selected services");
            try self.option("    --ignore-buildable", "Skip services with build definitions");
            try self.option("    --ignore-pull-failures", "Report failed pulls and continue");
            try self.option("    --policy POLICY", "Override service policy with missing or always");
            try self.option("-q, --quiet", "Suppress successful pull messages");
        }
        try self.composeProjectOptions();
    }

    fn composeProjectOptions(self: Page) !void {
        try self.heading("Project options before the command");
        try self.option("-f, --file FILE", "Read a Compose file (repeatable)");
        try self.option("    --compatibility", "Use underscores in generated container and image names");
        try self.option("    --all-resources", "Include unreferenced resources in config");
        try self.option("    --ansi MODE", "Set color mode to auto, always or never (legacy --no-ansi)");
        try self.option("    --project-directory DIR", "Set the project base directory (legacy --workdir)");
        try self.option("-v, --version", "Show the Compose version");
        try self.option("-p, --project-name NAME", "Set the project name");
        try self.option("    --env-file FILE", "Load variables from a file");
        try self.option("    --profile NAME", "Enable a service profile");
        try self.option("    --progress MODE", "Progress output (auto, tty, plain, json, quiet or none)");
        try self.option("    --parallel N", "Limit concurrent pulls, builds and container preparations");
        try self.option("    --dry-run", "Preview the plan");
    }

    fn downOptions(self: Page) !void {
        try self.option("    --rmi local|all", "Remove selected service images");
        try self.option("-v, --volumes", "Remove selected named volumes and attached anonymous volumes");
        try self.option("-t, --timeout SECONDS", "Set the shutdown timeout");
    }

    fn heading(self: Page, title: Str) !void {
        try self.out.print("\n{s}{s}:{s}\n", .{ self.bold, title, self.reset });
    }

    fn option(self: Page, key: Str, description: Str) !void {
        try self.out.print("  {s:<27} {s}\n", .{ key, description });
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
            try self.out.writeAll(
                "\n\nTry wick run --rm alpine uname -m or wick COMMAND --help.\n",
            );
        } else if (eq(u8, item.name, "bake")) {
            try self.out.writeAll("\n  wick buildx bake -f docker-bake.hcl --print web\n");
        } else if (eq(u8, item.name, "run")) {
            if (path.len == 2 and eq(u8, path[0], "compose")) {
                try self.out.writeAll("\n  wick compose run --rm app ./test\n" ++
                    "  wick compose run -d app ./worker\n");
            } else {
                try self.out.writeAll("\n  wick run --rm alpine uname -m\n" ++
                    "  wick run --rm --secret id=NAME,env=VAR IMAGE\n");
            }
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
        if (flag(args.*[0])) return .auto;
        break :blk args.*[0];
    } else std.mem.cutPrefix(u8, key, "--color=") orelse return .auto;
    args.* = args.*[1..];
    if (std.meta.stringToEnum(Color, raw)) |mode| return mode;
    if (requested(args.*)) return .auto;
    return error.InvalidColor;
}

pub fn useColor(mode: Color, env: std.process.Environ, fd: c_int) bool {
    return mode == .always or mode == .auto and isTerminal(env, fd) and env.getPosix("NO_COLOR") == null;
}

pub fn isTerminal(env: std.process.Environ, fd: c_int) bool {
    return isatty(fd) == 1 and !eq(u8, env.getPosix("TERM") orelse "", "dumb");
}

// Help is resolved before command validation or any command side effects.
fn requested(args: Args) bool {
    for (args, 0..) |arg, index| {
        if (eq(u8, arg, "--")) return false;
        if (eq(u8, arg, "--help")) return true;
        // Docker also uses -h for hostname, so retain the bare help form.
        if (eq(u8, arg, "-h") and index == args.len - 1 and index <= 4) {
            var path: [4][:0]const u8 = undefined;
            if (catalogPath(args[0..index], &path)) |topic| {
                if (topic.len == index) return true;
            } else if (index == 1 or index == 2) return true;
        }
    }
    return false;
}

fn composeCommandArgs(args: Args) Args {
    const Scanner = @import("../compat/parser.zig").Compose;
    var scanner = Scanner.init(.global, args);
    scanner.check_support = false;
    // The scanner consumes known option values, even when they resemble commands.
    // Invalid project options must not prevent help for the selected command.
    while (scanner.rest.len != 0 or scanner.short.len != 0) {
        if (scanner.rest.len != 0 and flag(scanner.rest[0])) return scanner.rest[0..0];
        const token = scanner.next() catch continue;
        if (token) |value| {
            if (value.id == null) return args[args.len - scanner.rest.len - 1 ..];
        }
    }
    return args[args.len..];
}

fn catalogPath(args: Args, path: *[4][:0]const u8) ?Args {
    if (args.len == 0) return path[0..0];
    path[0] = args[0];
    if (lookup(&root, path[0]) == null) return null;
    if (eq(u8, path[0], "context") and args.len > 1 and !flag(args[1])) return null;
    const group = children(path[0]) orelse return path[0..1];
    const rest = if (eq(u8, path[0], "compose")) composeCommandArgs(args[1..]) else args[1..];
    if (rest.len == 0 or flag(rest[0])) return path[0..1];
    path[1] = if (eq(u8, path[0], "buildx"))
        @import("../builder/profiles.zig").canonicalCommand(rest[0])
    else
        rest[0];
    if (lookup(group, path[1]) == null) return null;
    if (subgroup(path[0], path[1])) |commands| {
        if (rest.len > 1 and !flag(rest[1])) {
            if (lookup(commands, rest[1]) == null) return null;
            path[2] = rest[1];
            if (subgroup(path[1], path[2])) |nested| {
                if (rest.len > 2 and !flag(rest[2])) {
                    if (lookup(nested, rest[2]) == null) return null;
                    path[3] = rest[2];
                    return path[0..4];
                }
            }
            return path[0..3];
        }
    }
    return path[0..2];
}

fn genericHelp(a: std.mem.Allocator, args: Args) !?Str {
    const parser = @import("../compat/parser.zig");
    const compose = eq(u8, args[0], "compose");
    const rest = if (compose) composeCommandArgs(args[1..]) else args;
    const path = if (compose) blk: {
        const match = parser.Compose.resolve(.global, rest, null) catch return error.UnknownCommand;
        break :blk @tagName(match.command);
    } else blk: {
        const match = parser.Docker.resolve(.global, rest, null) catch return error.UnknownCommand;
        const target = @import("../compat/flags.zig").tables[@backingInt(match.command)].target;
        if (target == .run or target == .create) {
            var output: std.Io.Writer.Allocating = .init(a);
            try output.writer.print("Usage:\n  wick {s} [OPTIONS] IMAGE [COMMAND...]\n\nOptions:\n      --help\n", .{@tagName(match.command)});
            try createOptions(&output.writer, target);
            return output.written();
        }
        break :blk @tagName(match.command);
    };
    if (eq(u8, path, "global")) return error.UnknownCommand;
    return try std.fmt.allocPrint(a, "Usage:\n  wick {s}{s} [OPTIONS] [ARG...]\n", .{
        if (compose) @as(Str, "compose ") else "", path,
    });
}

// Use the parser's generated registrations for container and network creation.
fn createOptions(writer: *std.Io.Writer, command: @import("../compat/flags.zig").Command) !void {
    const schema = @import("../compat/flags.zig");
    for (schema.tables[@backingInt(command)].flags) |spec| {
        if (!spec.handled) continue;
        if (spec.short != 0) try writer.print("  -{c}, ", .{spec.short}) else try writer.writeAll("      ");
        try writer.print("--{s}", .{@tagName(spec.id)});
        if (spec.kind != .boolean) try writer.writeAll(" VALUE");
        try writer.writeByte('\n');
    }
}

pub fn show(mode: Color, a: std.mem.Allocator, env: std.process.Environ, args: Args) !?Str {
    const implicit = args.len == 0 or (args.len == 1 and children(args[0]) != null);
    if (!implicit and !requested(args)) return null;
    var storage: [4][:0]const u8 = undefined;
    const path = if (args.len != 0 and std.mem.startsWith(u8, args[0], "-"))
        storage[0..0]
    else
        catalogPath(args, &storage) orelse return genericHelp(a, args);
    var output: std.Io.Writer.Allocating = .init(a);
    const color = useColor(mode, env, 1);
    const page = Page{ .out = &output.writer, .bold = if (color) "\x1b[1m" else "", .purple = if (color) "\x1b[38;5;141m" else "", .reset = if (color) "\x1b[0m" else "" };
    try page.render(path);
    return output.written();
}
test "long help takes precedence until the explicit argument separator" {
    const t = std.testing;
    try t.expect(requested(&.{ "run", "alpine", "echo", "--help" }));
    try t.expect(requested(&.{ "compose", "down", "--bad", "--help", "service" }));
    try t.expect(!requested(&.{ "run", "-h", "hostname", "alpine" }));
    try t.expect(!requested(&.{ "run", "alpine", "--", "--help" }));
    try t.expect(!requested(&.{ "run", "alpine", "--name=--help" }));
    try t.expect(requested(&.{ "compose", "down", "-h" }));
}
extern "c" fn isatty(fd: c_int) c_int;
