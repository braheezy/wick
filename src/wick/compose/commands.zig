// Docker Compose 5.8.1 ps, logs, exec and run. Arguments after the service
// in exec/run belong to the guest and never pass through lifecycle parsing.
const std = @import("std");
const wire = @import("wire.zig");
const plan = @import("plan.zig");
const stream = @import("stream.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub const Options = struct {
    all: bool = false,
    format: enum { table, quiet, services, json } = .table,
    status: ?Str = null,
    follow: bool = false,
    prefix: bool = true,
    timestamps: bool = false,
    tail: Str = "all",
    index: ?u16 = null,
    argv: []const Str = &.{},
    directory: Str = "",
    user: Str = "",
    no_tty: bool = false,
    env: std.ArrayList(Str) = .empty,
    target: ?Str = null,

    pub fn parse(self: *Options, arena: Allocator, op: plan.Command, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection) !void {
        const process = op == .exec or op == .run;
        selection.mode = if (op == .run) .startup else .lifecycle;
        var remove = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!std.mem.startsWith(u8, arg, "-")) {
                try selection.targets.put(arena, arg, .null);
                if (!process) continue;
                self.target = arg;
                const cmd = try arena.alloc(Str, args.len - i - 1);
                for (cmd, args[i + 1 ..]) |*dst, src| dst.* = src;
                self.argv = cmd;
                break;
            }
            if (op == .ps) {
                try self.psFlag(args, &i);
            } else if (op != .run and (eq(arg, "--index") or std.mem.startsWith(u8, arg, "--index="))) {
                self.index = try decimal(u16, if (eq(arg, "--index")) try next(args, &i) else arg[8..]);
                if (self.index.? == 0 or self.index.? > wire.slots) return error.Usage;
            } else if (op == .logs) {
                try self.logFlag(args, &i);
            } else if (op == .run and eq(arg, "--rm")) {
                remove = true;
            } else if (op == .run and eq(arg, "--no-deps")) {
                selection.dependencies = false;
            } else if (eq(arg, "-T") or eq(arg, "--no-TTY")) {
                self.no_tty = true;
            } else if (op == .exec and try self.userFlag(args, &i)) {
                continue;
            } else if (eq(arg, "-w") or eq(arg, "--workdir")) {
                self.directory = try next(args, &i);
                if (!std.fs.path.isAbsolute(self.directory)) return error.InvalidDirectory;
            } else if (eq(arg, "-e") or eq(arg, "--env")) {
                const pair = try next(args, &i);
                if ((std.mem.findScalar(u8, pair, '=') orelse 0) == 0) return error.InvalidEnvironment;
                try self.env.append(arena, pair);
            } else return error.Usage;
        }
        if (process and self.target == null) return error.Usage;
        if (op == .run and !remove) return error.Usage;
        if (op == .exec and self.argv.len == 0) return error.Usage;
    }

    fn userFlag(self: *Options, args: []const [:0]const u8, i: *usize) !bool {
        const arg = args[i.*];
        const user = if (eq(arg, "-u") or eq(arg, "--user"))
            try next(args, i)
        else if (std.mem.cutPrefix(u8, arg, "--user=")) |value|
            value
        else if (std.mem.cutPrefix(u8, arg, "-u")) |value|
            std.mem.cutPrefix(u8, value, "=") orelse value
        else
            return false;
        _ = try @import("../container/identity.zig").execSpec(user);
        self.user = user;
        return true;
    }

    fn psFlag(self: *Options, args: []const [:0]const u8, i: *usize) !void {
        const arg = args[i.*];
        if (eq(arg, "-a") or eq(arg, "--all")) {
            self.all = true;
        } else if (eq(arg, "-q") or eq(arg, "--quiet")) {
            self.format = .quiet;
        } else if (eq(arg, "--services")) {
            self.format = .services;
        } else if (eq(arg, "-aq") or eq(arg, "-qa")) {
            self.format = .quiet;
            self.all = true;
        } else if (eq(arg, "--format=json") or (eq(arg, "--format") and eq(try next(args, i), "json"))) {
            self.format = .json;
        } else if (eq(arg, "--status") or std.mem.startsWith(u8, arg, "--status=")) {
            const value = if (eq(arg, "--status")) try next(args, i) else arg[9..];
            if (!eq(value, "running") and !eq(value, "created") and !eq(value, "restarting") and !eq(value, "exited")) return error.Usage;
            self.status = value;
        } else return error.Usage;
    }

    fn logFlag(self: *Options, args: []const [:0]const u8, i: *usize) !void {
        const arg = args[i.*];
        if (eq(arg, "-f") or eq(arg, "--follow")) {
            self.follow = true;
        } else if (eq(arg, "--no-log-prefix")) {
            self.prefix = false;
        } else if (eq(arg, "--no-color")) {
            return;
        } else if (eq(arg, "-t") or eq(arg, "--timestamps")) {
            self.timestamps = true;
        } else if (eq(arg, "--tail") or std.mem.startsWith(u8, arg, "--tail=")) {
            self.tail = if (eq(arg, "--tail")) try next(args, i) else arg[7..];
            if (!eq(self.tail, "all")) _ = try decimal(u32, self.tail);
        } else return error.Usage;
    }

    fn next(args: []const [:0]const u8, i: *usize) !Str {
        i.* += 1;
        if (i.* == args.len) return error.Usage;
        return args[i.*];
    }

    fn decimal(comptime T: type, raw: Str) !T {
        for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.Usage;
        return std.fmt.parseInt(T, raw, 10) catch error.Usage;
    }

    pub fn override(self: Options, arena: Allocator, services: Map) !void {
        const service = &services.getPtr(self.target.?).?.object;
        _ = service.orderedRemove("ports");
        _ = service.orderedRemove("deploy");
        _ = service.orderedRemove("healthcheck");
        _ = service.orderedRemove("restart");
        try service.put(arena, "scale", .{ .integer = 1 });
        if (self.directory.len != 0) try service.put(arena, "working_dir", .{ .string = self.directory });
        if (self.argv.len != 0) {
            var cmd = std.json.Array.init(arena);
            for (self.argv) |arg| try cmd.append(.{ .string = arg });
            try service.put(arena, "command", .{ .array = cmd });
        }
        if (self.env.items.len != 0) {
            var env: Map = if (service.get("environment")) |v| v.object else .empty;
            for (self.env.items) |pair| {
                const n = std.mem.findScalar(u8, pair, '=').?;
                try env.put(arena, pair[0..n], .{ .string = pair[n + 1 ..] });
            }
            try service.put(arena, "environment", .{ .object = env });
        }
    }

    pub fn inspect(self: Options, arena: Allocator, op: plan.Command, project: Map, snapshot: wire.Snapshot, path: Str, response: *@import("../client.zig").Response, out: *std.Io.Writer) !u8 {
        const services = project.get("services").?.object;
        const name = project.get("name").?.string;
        var seen: Map = .empty;
        var matches: std.ArrayList(wire.Container) = .empty;
        if (op == .ps and self.format == .table) try out.writeAll("NAME\tSERVICE\tSTATE\tPORTS\n");
        for (snapshot.containers) |record| {
            const owner = record.owner orelse (if (op == .ps) record.external else null) orelse continue;
            if (!eq(owner.project, name) or !services.contains(owner.service)) continue;
            if (self.index) |index| if (owner.number != index) continue;
            if (op == .exec and owner.number != (self.index orelse 1)) continue;
            if (op != .ps) {
                try matches.append(arena, record);
                continue;
            }
            const state = if (record.restarting) "restarting" else @tagName(record.state);
            if (self.status) |status| {
                if (!eq(status, state)) continue;
            } else if (!self.all and record.state != .running) continue;
            switch (self.format) {
                .quiet => try out.print("{s}\n", .{record.id}),
                .services => {
                    const slot = try seen.getOrPut(arena, owner.service);
                    if (slot.found_existing) continue;
                    slot.value_ptr.* = .null;
                    try out.print("{s}\n", .{owner.service});
                },
                .json => {
                    try std.json.Stringify.value(.{ .ID = record.id, .Name = record.name, .Project = name, .Service = owner.service, .State = state }, .{}, out);
                    try out.writeByte('\n');
                },
                .table => {
                    try out.print("{s}\t{s}\t{s}\t", .{ record.name, owner.service, state });
                    if (record.state == .running) for (record.bindings, 0..) |b, i| {
                        if (i != 0) try out.writeAll(", ");
                        try out.print("127.0.0.1:{d}->{d}/tcp", .{ b.host, b.guest });
                    };
                    try out.writeByte('\n');
                },
            }
        }
        if (op == .exec) {
            if (matches.items.len != 1 or matches.items[0].state != .running or matches.items[0].restarting) return error.ServiceNotRunning;
            return stream.exec(arena, path, response, matches.items[0].id, self);
        }
        if (op == .logs) try stream.logs(arena, path, response, matches.items, self);
        return 0;
    }
};

test "compose command validation stops at the guest command" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var selection: @import("profiles.zig").Selection = .{};
    var opts: Options = .{};
    try opts.parse(arena, .run, &.{ "--rm", "api", "test", "-t", "--no-deps" }, &selection);
    try std.testing.expect(selection.dependencies);
    try std.testing.expectEqualStrings("--no-deps", opts.argv[2]);
    for ([_]struct { plan.Command, []const [:0]const u8 }{
        .{ .exec, &.{ "--index=0", "api", "sh" } },
        .{ .exec, &.{"api"} },
        .{ .run, &.{ "app", "--rm" } },
        .{ .logs, &.{"--tail=1&follow=true"} },
        .{ .ps, &.{"--status=bad"} },
    }) |case| {
        var invalid: Options = .{};
        try std.testing.expectError(error.Usage, invalid.parse(arena, case[0], case[1], &selection));
    }
}

test "compose exec user flags stop at the service name" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    for ([_][]const [:0]const u8{
        &.{ "-T", "-u", "root", "web", "sh", "-u" },
        &.{ "--user", "root", "web", "sh", "-u" },
        &.{ "--user=root", "web", "sh", "-u" },
        &.{ "-uroot", "web", "sh", "-u" },
    }) |args| {
        var selection: @import("profiles.zig").Selection = .{};
        var opts: Options = .{};
        try opts.parse(storage.allocator(), .exec, args, &selection);
        try std.testing.expectEqualStrings("root", opts.user);
        try std.testing.expectEqualStrings("-u", opts.argv[1]);
    }
}
