// Docker Compose v5.8.1 bridge transformations list and Engine v1.52
// ImageList. Apply the label filter in the daemon before listing tags.
const std = @import("std");
const Str = []const u8;
const A = std.mem.Allocator;
const Scanner = @import("../compat/parser.zig").Compose;
const Command = @import("../compat/compose/flags.zig").Command;
const route = "/images/json?filters=%7B%22label%22%3A%7B%22com.docker.compose.bridge%3Dtransformation%22%3Atrue%7D%7D";

// Compose 5.8.1 inherits --dry-run throughout the Bridge command tree.
// Each iteration consumes a group flag, then resolves any following subcommands.
pub fn resolve(initial: Scanner.Match, dry: *bool, diagnostic: ?*@import("../compat/Diagnostic.zig")) !Scanner.Match {
    var match = initial;
    while (match.command == .bridge or match.command == .@"bridge transformations") {
        if (match.rest.len == 0) break;
        var scanner = Scanner.init(match.command, match.rest).reportTo(diagnostic);
        const flag = try scanner.next() orelse return error.Usage;
        if (flag.id != .@"dry-run") return error.Usage;
        dry.* = std.mem.eql(u8, flag.value, "true");
        match = try Scanner.resolve(match.command, scanner.rest, diagnostic);
    }
    return match;
}

pub const Options = struct {
    dry: ?bool = null,
    command: Command,
    source: Str = "docker/compose-bridge-kubernetes",
    dest: ?Str = null,
    quiet: bool = false,
    json: bool = false,

    pub fn parse(command: Command, args: []const [:0]const u8, diagnostic: ?*@import("../compat/Diagnostic.zig")) !Options {
        var scanner = Scanner.init(command, args).reportTo(diagnostic);
        var result = Options{ .command = command };
        while (try scanner.next()) |token| {
            const id = token.id orelse {
                if (command != .@"bridge transformations create" or result.dest != null) return error.Usage;
                result.dest = token.value;
                continue;
            };
            switch (id) {
                .from => result.source = token.value,
                .quiet => result.quiet = std.mem.eql(u8, token.value, "true"),
                .format => result.json = if (std.mem.eql(u8, token.value, "json")) true else if (std.mem.eql(u8, token.value, "table")) false else return error.UnsupportedFormat,
                .@"dry-run" => result.dry = std.mem.eql(u8, token.value, "true"),
                else => return error.NotYetSupported,
            }
        }
        if (command == .@"bridge transformations create") {
            if ((result.dest orelse return error.Usage).len == 0) return error.Usage;
            const ref = try @import("../images/image.zig").Ref.parseName(result.source);
            if (ref.pinned()) return error.ExpectedSingleTag;
        }
        return result;
    }

    pub fn run(self: Options, a: A, env: std.process.Environ, host: Str, dry: bool, out: *std.Io.Writer) !void {
        switch (self.command) {
            .bridge => return out.writeAll("Usage: wick compose bridge COMMAND\n  convert   Convert Compose to deployment resources\n  transformations   Manage transformation images\n"),
            .@"bridge transformations" => return out.writeAll("Usage: wick compose bridge transformations COMMAND\n  create   Create a transformation from local templates\n  list, ls   List transformation images\n"),
            .@"bridge transformations create", .@"bridge transformations list" => {},
            else => unreachable,
        }
        if (self.dry orelse dry) return error.UnsupportedDryRun;
        const engine = try a.create(@import("execute.zig").Engine);
        const socket = if (env.getPosix("DOCKER_HOST") == null) try @import("../runtime/local.zig").manage(a, env, .start) else host;
        try engine.init(socket, env);
        if (self.dest) |dest| return @import("templates.zig").create(a, engine, self.source, dest, out);
        const data = try engine.response.request(engine.path, "GET", route, 200);
        const images = try std.json.parseFromSliceLeaky([]const Summary, a, data, .{ .ignore_unknown_fields = true });
        if (self.json and !self.quiet) {
            try std.json.Stringify.value(images, .{}, out);
            return out.writeByte('\n');
        }
        if (!self.quiet) try out.writeAll("IMAGE ID            REPO                TAGS                SIZE\n");
        for (images) |image| {
            const tags = image.RepoTags orelse &.{};
            if (self.quiet) {
                try out.print("{s}\n", .{if (tags.len == 0) image.Id else tags[0]});
                continue;
            }
            const id = std.mem.cutPrefix(u8, image.Id, "sha256:") orelse image.Id;
            const ref: Str = if (tags.len == 0) "<none>:<none>" else tags[0];
            const split = std.mem.lastIndexOfScalar(u8, ref, ':') orelse return error.InvalidReference;
            const size = try @import("../runtime/docker.zig").decimalBytes(a, image.Size);
            try out.print("{s:<20}{s:<20}{s:<20}{s}\n", .{ id[0..@min(12, id.len)], ref[0..split], ref[split + 1 ..], size });
        }
    }
};

const Summary = struct {
    Containers: i64 = 0,
    Created: i64 = 0,
    Id: Str,
    Labels: std.json.Value = .null,
    ParentId: Str = "",
    RepoDigests: ?[]const Str = null,
    RepoTags: ?[]const Str = null,
    SharedSize: i64 = 0,
    Size: i64,
};
