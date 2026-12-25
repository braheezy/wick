// Docker Engine API v1.52 command routing.
const std = @import("std");
const Str = []const u8;
pub const Command = enum {
    attach,
    container,
    cp,
    create,
    diff,
    events,
    exec,
    @"export",
    history,
    image,
    images,
    import,
    info,
    inspect,
    kill,
    load,
    logs,
    network,
    pause,
    port,
    ps,
    pull,
    push,
    rename,
    restart,
    rm,
    rmi,
    run,
    save,
    start,
    stats,
    stop,
    system,
    tag,
    top,
    unpause,
    version,
    volume,
    wait,
};

pub fn supports(name: Str) bool {
    return std.meta.stringToEnum(Command, name) != null;
}

// The fixed-buffer fast path handles disposable foreground runs and secrets.
// Other launches use process.zig for attachment and terminal handling.
pub fn fastRun(args: []const [:0]const u8) bool {
    var remove = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--rm")) {
            remove = true;
        } else if (std.mem.eql(u8, arg, "--secret")) {
            return true;
        } else if (std.mem.eql(u8, arg, "--network") and i + 1 < args.len and std.mem.eql(u8, args[i + 1], "none")) {
            i += 1;
        } else if (std.mem.eql(u8, arg, "--network=none")) {
            continue;
        } else return remove and !std.mem.startsWith(u8, arg, "-");
    }
    return true;
}

pub fn offline(name: Str) bool {
    return std.meta.stringToEnum(enum { context, login, logout }, name) != null;
}

test "native foreground run preserves option-like command arguments" {
    try std.testing.expect(fastRun(&.{ "--rm", "alpine", "echo", "-d" }));
    try std.testing.expect(!fastRun(&.{ "--rm", "-d", "alpine" }));
    try std.testing.expect(!fastRun(&.{"alpine"}));
    try std.testing.expect(!supports("context"));
}

pub fn helpRequest(args: []const [:0]const u8) bool {
    if (!supports(args[0])) return false;
    if (args.len == 2) return @import("../cli/help.zig").flag(args[1]);
    if (args.len != 3 or !@import("../cli/help.zig").flag(args[2])) return false;
    return std.meta.stringToEnum(enum { container, image, network, system, volume }, args[0]) != null;
}

test "container arguments are not client help" {
    try std.testing.expect(!helpRequest(&.{ "run", "alpine", "--help" }));
    try std.testing.expect(helpRequest(&.{ "image", "inspect", "--help" }));
}

const registry = @import("registry.zig");
const client = @import("../client.zig");
const fmt = std.fmt.allocPrint;
const eq = std.mem.eql;
const A = std.mem.Allocator;
const c = @import("c");
fn convert(a: A, args: []const [:0]const u8) ![]const Str {
    const list = try a.alloc(Str, args.len);
    for (list, args) |*d, s| d.* = s;
    return list;
}
pub fn config(a: A, env: std.process.Environ, args: []const [:0]const u8) !void {
    return registry.run(a, env, "", try convert(a, args));
}
pub fn help(a: A, args: []const [:0]const u8) !void {
    const path = if (eq(u8, args[0], "help")) args[1..] else args[0 .. args.len - 1];
    if (path.len == 0 or (!supports(path[0]) and !offline(path[0]))) return error.UnknownCommand;
    try client.writeAll(1, try fmt(a, "Usage:\n  wick {s} [OPTIONS] [ARG...]\n", .{try std.mem.join(a, " ", try convert(a, path))}));
}
pub fn pull(path: Str, image: Str, env: std.process.Environ) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    return registry.run(arena.allocator(), env, path, &.{ "pull", image });
}
pub fn validateName(name: Str) !void {
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return error.InvalidName;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return error.InvalidName;
}
pub fn run(a: A, env: std.process.Environ, args: []const [:0]const u8) !void {
    const host = env.getPosix("DOCKER_HOST") orelse try @import("local.zig").manage(a, env, .start);
    if (!std.mem.startsWith(u8, host, "unix:///")) return error.ExpectedWickSocket;
    const path = host[7..];
    var list = try convert(a, args);
    const r = try a.create(client.Response);
    r.* = .{};
    if (list.len >= 2 and eq(u8, list[1], "inspect") and std.meta.stringToEnum(enum { container, image, volume, network }, list[0]) != null) {
        return @import("inspect.zig").run(a, path, r, list);
    }
    if (eq(u8, list[0], "image") and list.len > 1) {
        if (std.meta.stringToEnum(enum { pull, push, save, load, tag, history, import }, list[1]) != null) list = list[1..];
    }
    if (eq(u8, list[0], "container") and list.len > 1 and !eq(u8, list[1], "prune")) {
        list = list[1..];
        if (eq(u8, list[0], "ls")) return status(a, path, list);
    }
    const cmd = std.meta.stringToEnum(Command, list[0]) orelse return error.InvalidCommand;
    switch (cmd) {
        .inspect, .info, .version => try @import("inspect.zig").run(a, path, r, list),
        .attach => std.process.exit(try @import("process.zig").attach(a, path, list[1..], r)),
        .run, .create, .exec => std.process.exit(try @import("process.zig").run(a, env, path, list, r)),
        .pull => {
            var count: usize = 0;
            for (list[1..]) |image| {
                if (eq(u8, image, "--progress=layers")) continue;
                if (eq(u8, image, "-q") or eq(u8, image, "--quiet")) continue;
                if (std.mem.startsWith(u8, image, "-")) return error.InvalidPullOption;
                const progress = @import("../progress/report.zig");
                const task = if (progress.rich()) progress.start("image", image, 1) else null;
                errdefer if (task) |t| t.fail(error.PullFailed);
                try client.pull(path, image, r, env);
                if (task) |t| t.done() else try client.writeAll(1, try fmt(a, "{s}\n", .{image}));
                count += 1;
            }
            if (count == 0) return error.MissingImage;
        },
        .ps, .images => try status(a, path, list),
        .logs => try logs(a, path, list[1..], r),
        .start, .stop, .restart, .pause, .unpause, .kill, .rm => try lifecycle(a, path, list, r),
        else => try @import("resources.zig").run(a, env, path, list, r),
    }
}

fn lifecycle(a: A, path: Str, args: []const Str, r: *client.Response) !void {
    var query: Str = "";
    var names: std.ArrayList(Str) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(u8, arg, "-f") or eq(u8, arg, "--force")) {
            if (!eq(u8, args[0], "rm")) return error.InvalidOption;
            query = "?force=1";
            continue;
        }
        if (eq(u8, arg, "-t") or eq(u8, arg, "--time") or eq(u8, arg, "--timeout")) {
            i += 1;
            if (i == args.len) return error.MissingValue;
            query = try fmt(a, "?t={d}", .{try std.fmt.parseInt(u32, args[i], 10)});
            continue;
        }
        try validateName(arg);
        try names.append(a, arg);
    }
    if (names.items.len == 0) return error.MissingTarget;
    const rm = eq(u8, args[0], "rm");
    for (names.items) |name| {
        const route = try fmt(a, "/containers/{s}{s}{s}{s}", .{ name, if (rm) "" else "/", if (rm) "" else args[0], query });
        _ = try r.request(path, if (rm) "DELETE" else "POST", route, 204);
        try client.writeAll(1, try fmt(a, "{s}\n", .{name}));
    }
}

fn status(a: A, path: Str, args: []const Str) !void {
    var all = false;
    var quiet = false;
    var full = false;
    var filters: std.json.ObjectMap = .empty;
    var template: ?Str = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const key = std.mem.sliceTo(arg, '=');
        if (eq(u8, key, "--format") or eq(u8, key, "--filter") or eq(u8, key, "-f")) {
            const v = if (arg.len > key.len) arg[key.len + 1 ..] else blk: {
                i += 1;
                if (i == args.len) return error.MissingValue;
                break :blk args[i];
            };
            if (eq(u8, key, "--format")) {
                template = v;
            } else {
                const k = std.mem.sliceTo(v, '=');
                if (k.len == 0 or k.len == v.len) return error.InvalidFilter;
                const item = try filters.getOrPut(a, k);
                if (!item.found_existing) item.value_ptr.* = .{ .object = .empty };
                try item.value_ptr.object.put(a, v[k.len + 1 ..], .{ .bool = true });
            }
            continue;
        }
        if (eq(u8, arg, "--all") or eq(u8, arg, "-a")) {
            all = true;
        } else if (eq(u8, arg, "--quiet") or eq(u8, arg, "-q")) {
            quiet = true;
        } else if (eq(u8, arg, "-aq") or eq(u8, arg, "-qa")) {
            all = true;
            quiet = true;
        } else if (eq(u8, arg, "--no-trunc")) full = true else return error.InvalidListOption;
    }
    const images = eq(u8, args[0], "images");
    const r = try a.create(client.Response);
    r.* = .{};
    var route: Str = if (images) "/images/json" else if (all) "/containers/json?all=1" else "/containers/json";
    if (filters.count() != 0) {
        const json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = filters }, .{});
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.print("{s}{s}filters=", .{ route, if (all and !images) "&" else "?" });
        for (json) |ch| try out.writer.print("%{X:0>2}", .{ch});
        route = out.written();
    }
    const data = try r.request(path, "GET", route, 200);
    return renderRows(a, data, images, quiet, full, template);
}

const ListPort = @import("../network/publish.zig").ListPort;

// Engine v1.52 ContainerList.Ports. Only published ports have a host endpoint.
fn formatPorts(out: *std.Io.Writer, ports: []const ListPort) !void {
    for (ports, 0..) |port, index| {
        if (index != 0) try out.writeAll(", ");
        if (port.PublicPort != 0) try out.print("{s}:{d}->", .{ port.IP, port.PublicPort });
        try out.print("{d}/{s}", .{ port.PrivatePort, port.Type });
    }
}

test "ps ports distinguish published and exposed ports" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try formatPorts(&out.writer, &.{});
    try std.testing.expectEqualStrings("", out.written());
    try formatPorts(&out.writer, &.{
        .{ .PublicPort = 51001, .PrivatePort = 8080 },
        .{ .PrivatePort = 53, .Type = "udp" },
    });
    try std.testing.expectEqualStrings("127.0.0.1:51001->8080/tcp, 53/udp", out.written());
}

fn renderRows(a: A, data: Str, images: bool, quiet: bool, full: bool, template: ?Str) !void {
    const Row = struct {
        Id: Str,
        Names: []const Str = &.{},
        Image: Str = "",
        Status: Str = "",
        State: Str = "",
        RepoTags: ?[]const Str = null,
        Ports: ?[]const ListPort = null,
    };
    const rows = try std.json.parseFromSliceLeaky([]Row, a, data, .{ .ignore_unknown_fields = true });
    var out: std.Io.Writer.Allocating = .init(a);
    if (!quiet and template == null) try out.writer.writeAll(if (images) "IMAGE ID      REPOSITORY:TAG\n" else "CONTAINER ID  IMAGE  STATUS  NAMES\n");
    for (rows) |row| {
        const id = if (!full and std.mem.startsWith(u8, row.Id, "sha256:")) row.Id[7..] else row.Id;
        const short = if (full) id else id[0..@min(id.len, 12)];
        if (template) |pattern| {
            const name = if (row.Names.len == 0) "" else std.mem.trimStart(u8, row.Names[0], "/");
            const fields = [_]Str{ "{{.ID}}", "{{.Names}}", "{{.Image}}", "{{.State}}", "{{.Status}}" };
            var text = pattern;
            for (fields, [_]Str{ short, name, row.Image, row.State, row.Status }) |token, value| {
                text = try std.mem.replaceOwned(u8, a, text, token, value);
            }
            if (!images and std.mem.indexOf(u8, pattern, "{{.Ports}}") != null) {
                var ports: std.Io.Writer.Allocating = .init(a);
                defer ports.deinit();
                try formatPorts(&ports.writer, row.Ports orelse &.{});
                text = try std.mem.replaceOwned(u8, a, text, "{{.Ports}}", ports.written());
            }
            if (std.mem.indexOf(u8, text, "{{") != null) return error.UnsupportedFormat;
            try out.writer.print("{s}\n", .{text});
            continue;
        }
        try out.writer.writeAll(short);
        if (!quiet) {
            if (images) {
                for (row.RepoTags orelse &.{}) |tag| try out.writer.print("  {s}", .{tag});
            } else try out.writer.print("  {s}  {s}  {s}", .{ row.Image, row.Status, if (row.Names.len == 0) "" else std.mem.trimStart(u8, row.Names[0], "/") });
        }
        try out.writer.writeByte('\n');
    }
    try client.writeAll(1, out.written());
}
fn logs(a: A, path: Str, args: []const Str, r: *client.Response) !void {
    var name: Str = "";
    var query: Str = "stdout=1&stderr=1";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(u8, arg, "-f") or eq(u8, arg, "--follow")) {
            query = try fmt(a, "{s}&follow=1", .{query});
            continue;
        }
        if (eq(u8, arg, "-t") or eq(u8, arg, "--timestamps")) {
            query = try fmt(a, "{s}&timestamps=1", .{query});
            continue;
        }
        const k = std.mem.sliceTo(arg, '=');
        if (eq(u8, k, "--tail") or eq(u8, k, "--since") or eq(u8, k, "--until")) {
            const v = if (arg.len > k.len) arg[k.len + 1 ..] else blk: {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                break :blk args[i];
            };
            query = try fmt(a, "{s}&{s}={s}", .{ query, k[2..], if (eq(u8, k, "--tail")) v else try instant(a, v) });
            continue;
        }
        try validateName(arg);
        if (name.len != 0) return error.InvalidName;
        name = arg;
    }
    if (name.len == 0) return error.MissingTarget;
    const route = try fmt(a, "/containers/{s}/logs?{s}", .{ name, query });
    const fd = try r.open(path, "GET", route, "", 200);
    defer _ = c.close(fd);
    const stream = @import("../compose/stream.zig");
    var decoder = stream.Decoder{ .raw = r.raw };
    try decoder.feed(r.data[0..r.len]);
    try stream.duplex(fd, &decoder, null, false, r);
}

fn instant(a: A, v: Str) !Str {
    if (v.len == 0) return error.MissingValue;
    if (v.len == 20 and v[19] == 'Z') {
        var tm = std.mem.zeroes(c.struct_tm);
        const end = c.strptime((try std.fmt.allocPrintSentinel(a, "{s}", .{v}, 0)).ptr, "%Y-%m-%dT%H:%M:%SZ", &tm);
        if (end == null or end[0] != 0) return error.InvalidTime;
        return fmt(a, "{d}", .{c.timegm(&tm)});
    }
    const scale: u64 = switch (v[v.len - 1]) {
        'm' => 60,
        's' => 1,
        'h' => 3600,
        else => return v,
    };
    const seconds = try std.math.mul(u64, scale, try std.fmt.parseInt(u64, v[0 .. v.len - 1], 10));
    return fmt(a, "{d}", .{c.clock_gettime_nsec_np(c.CLOCK_REALTIME) / std.time.ns_per_s -| seconds});
}
