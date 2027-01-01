// Docker Engine API v1.52 resource, image and container operations.
const std = @import("std");
const c = @import("c");
const u = @import("util.zig");
const Str = u.Str;
const A = u.A;
const V = u.V;
const eq = u.eq;
const fmt = u.fmt;
const client = @import("../client.zig");
const archive = @import("archive.zig");
const Options = @This();
const cleanup = @import("cleanup.zig");
verbose: bool = false,
volumes: bool = false,
a: A,
path: Str,
r: *client.Response,
group: Str = "",
cmd: Str,
names: std.ArrayList(Str) = .empty,
driver: ?Str = null,
network: Network = .{},
file: Str = "-",
template: ?Str = null,
since: ?Str = null,
until: ?Str = null,
all: bool = false,
force: bool = false,
quiet: bool = false,
no_trunc: bool = false,
filters: V = .{ .object = .empty },
labels: V = .{ .object = .empty },

pub fn run(a: A, env: std.process.Environ, path: Str, argv: []const Str, r: *client.Response) !void {
    var threaded = std.Io.Threaded.init(a, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    var args = u.Args{ .list = argv };
    var o = Options{ .a = a, .path = path, .r = r, .cmd = try args.next() };
    if (std.meta.stringToEnum(enum { network, volume, container, image, system }, o.cmd) != null) {
        o.group = o.cmd;
        o.cmd = try args.next();
    }
    try o.parse(&args);
    o.normalizeTemplate();
    r.receive_timeout_s = 300;
    const names = o.names.items;
    const base = try fmt(a, "/{s}s", .{if (o.group.len == 0) "image" else o.group});
    if (eq(u8, o.cmd, "prune")) return o.prune(base);
    if (eq(u8, o.cmd, "ls")) return o.list(base);
    if (eq(u8, o.cmd, "df")) {
        const data = try o.call("GET", if (o.verbose) "/system/df?verbose=1" else "/system/df", "");
        if (o.template != null) return o.render(data);
        return cleanup.disk(a, data, o.verbose);
    }
    if (eq(u8, o.cmd, "events")) {
        if (names.len != 0) return error.InvalidArguments;
        return o.events();
    }
    if (eq(u8, o.cmd, "load")) return archive.load(io, path, o.file, .{ .quiet = o.quiet, .show_result = true });
    if (eq(u8, o.cmd, "stats")) return o.stats(names);
    if (names.len == 0) return error.MissingTarget;
    if (u.is(o.cmd, "rm", "rmi")) {
        for (names) |name| {
            const result = try o.call("DELETE", try fmt(a, "{s}/{s}{s}", .{ base, name, if (o.force) "?force=1" else "" }), "");
            if (eq(u8, base, "/images")) try cleanup.imageRemoval(a, result) else try u.line(a, name);
        }
        return;
    }
    if (eq(u8, o.cmd, "tag")) {
        if (names.len != 2) return error.ExpectedTag;
        const dest = try @import("../images/reference.zig").Ref.parseName(names[1]);
        _ = try o.call("POST", try fmt(a, "/images/{s}/tag?repo={s}&tag={s}", .{ names[0], try u.encode(a, dest.name), dest.tag }), "");
        return;
    }
    if (eq(u8, o.cmd, "save")) {
        const route = try archive.saveRoute(a, names);
        return archive.stream(io, path, route, o.file, r);
    }
    if (eq(u8, o.cmd, "export")) {
        if (names.len != 1) return error.InvalidArguments;
        const route = try fmt(a, "/containers/{s}/export", .{names[0]});
        return archive.stream(io, path, route, o.file, r);
    }
    if (eq(u8, o.cmd, "create")) {
        if (names.len != 1) return error.InvalidArguments;
        const driver = o.driver orelse if (eq(u8, o.group, "network")) @as(Str, "bridge") else "local";
        const data = try o.call("POST", try fmt(a, "{s}/create", .{base}), try o.createBody(names[0], driver));
        return u.line(a, u.field(data, "Id") catch names[0]);
    }
    if (eq(u8, o.cmd, "history")) return o.history(names);
    try o.container(names);
}
// Docker CLI v29.10.2 cli/command/image/formatter_history.go.
fn normalizeTemplate(o: *Options) void {
    if (!o.quiet) return;
    const pattern = o.template orelse return;
    if (u.is(pattern, "", "table")) o.template = null;
}

fn history(o: Options, names: []const Str) !void {
    if (names.len != 1) return error.InvalidArguments;
    const data = try o.call("GET", try fmt(o.a, "/images/{s}/history", .{names[0]}), "");
    if (!o.quiet and o.template == null) return o.render(data);
    for (try u.items(data)) |row| {
        const id = try u.field(row, "Id");
        const raw = std.mem.cutPrefix(u8, id, "sha256:") orelse id;
        const formatted_id = if (o.no_trunc) id else raw[0..@min(raw.len, 12)];
        if (o.template) |pattern| {
            if (!eq(u8, pattern, "table")) {
                var formatted = row;
                try u.put(o.a, &formatted, "ID", .{ .string = formatted_id });
                try o.render(formatted);
                continue;
            }
        }
        try u.line(o.a, formatted_id);
    }
}

// Docker CLI v29.10.2 cli/command/network/create.go createIPAMConfig.
// Wick has one local IPv4 bridge, so every range must fit the same pool.
const Network = struct {
    subnet: ?Str = null,
    gateway: ?Str = null,
    dynamic: ?Str = null,
    aux: V = .{ .object = .empty },
    options: V = .{ .object = .empty },
    scope: Str = "",
    ipam_driver: Str = "default",
    attachable: bool = false,
    ipv4: ?bool = null,

    fn option(n: *Network, a: A, args: *u.Args, arg: Str) !void {
        const key = u.key(arg);
        if (eq(u8, key, "--attachable")) {
            n.attachable = !eq(u8, arg, "--attachable=false");
        } else if (eq(u8, key, "--ipv4")) {
            n.ipv4 = !eq(u8, arg, "--ipv4=false");
        } else if (eq(u8, key, "--scope")) {
            n.scope = try args.value(arg);
        } else if (eq(u8, key, "--ipam-driver")) {
            n.ipam_driver = try args.value(arg);
        } else if (u.is(key, "--aux-address", "--opt")) {
            const pair = std.mem.cutScalar(u8, try args.value(arg), '=') orelse return error.InvalidOption;
            const target = if (eq(u8, key, "--opt")) &n.options else &n.aux;
            try u.put(a, target, pair[0], .{ .string = pair[1] });
        } else {
            const dest = if (eq(u8, key, "--subnet")) &n.subnet else if (eq(u8, key, "--gateway")) &n.gateway else if (eq(u8, key, "--ip-range")) &n.dynamic else return error.InvalidOption;
            if (dest.* != null) return error.UnsupportedIPAM;
            dest.* = try args.value(arg);
        }
    }

    fn body(n: *const Network, a: A, name: Str, driver: Str, labels: V) !Str {
        if (!(n.ipv4 orelse true) or !u.is(n.scope, "", "local") or !u.is(n.ipam_driver, "", "default")) return error.UnsupportedNetwork;
        _ = try @import("../network/publish.zig").bindingDefault(n.options);
        const ipam = @import("../network/ipam.zig");
        var rows = std.json.Array.init(a);
        if (n.subnet) |subnet| {
            const pool = try ipam.Pool.init(subnet, n.gateway);
            const dynamic: ?V = if (n.dynamic) |cidr| .{ .string = cidr } else null;
            _ = try ipam.parseConstraints(pool, dynamic, n.aux);
            var row: V = .{ .object = .empty };
            try u.put(a, &row, "Subnet", .{ .string = subnet });
            if (n.gateway) |gateway| try u.put(a, &row, "Gateway", .{ .string = gateway });
            if (dynamic) |cidr| try u.put(a, &row, "IPRange", cidr);
            if (n.aux.object.count() != 0) try u.put(a, &row, "AuxiliaryAddresses", n.aux);
            try rows.append(row);
        } else if (n.gateway != null or n.dynamic != null or n.aux.object.count() != 0) return error.InvalidSubnet;
        return std.json.Stringify.valueAlloc(a, .{
            .Name = name,
            .Driver = driver,
            .Labels = labels,
            .Scope = n.scope,
            .Attachable = n.attachable,
            .EnableIPv4 = n.ipv4,
            .Options = n.options,
            .IPAM = .{ .Driver = n.ipam_driver, .Config = rows.items },
        }, .{ .emit_null_optional_fields = false });
    }
};

fn createBody(o: *Options, name: Str, driver: Str) !Str {
    if (eq(u8, o.group, "network")) return o.network.body(o.a, name, driver, o.labels);
    return u.json(o.a, .{ .Name = name, .Driver = driver, .Labels = o.labels });
}
fn parse(o: *Options, args: *u.Args) !void {
    const a = o.a;
    while (args.list.len > 0) {
        const arg = try args.next();
        const k = u.key(arg);
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (std.mem.indexOfAny(u8, arg, "?#&%") != null) return error.InvalidName;
            try o.names.append(a, arg);
        } else if (eq(u8, k, "--format")) {
            o.template = try args.value(arg);
        } else if (u.is(k, "--since", "--until")) {
            const target = if (eq(u8, k, "--since")) &o.since else &o.until;
            target.* = try @import("docker.zig").instant(a, try args.value(arg));
        } else if (u.is(k, "-d", "--driver")) {
            o.driver = try args.value(arg);
        } else if (eq(u8, o.group, "network") and eq(u8, o.cmd, "create") and !eq(u8, k, "--label")) {
            try o.network.option(a, args, arg);
        } else if (u.is(k, "-o", "--output") or u.is(k, "-i", "--input")) {
            o.file = try args.value(arg);
        } else if (eq(u8, k, "--filter") or (eq(u8, k, "-f") and u.is(o.cmd, "ls", "events"))) {
            const pair = try args.value(arg);
            const key = u.key(pair);
            if (pair.len <= key.len or key.len == 0) return error.InvalidFilter;
            const slot = try o.filters.object.getOrPut(a, key);
            if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
            try u.put(a, slot.value_ptr, pair[key.len + 1 ..], .{ .bool = true });
        } else if (eq(u8, k, "--label")) {
            const pair = try args.value(arg);
            const key = u.key(pair);
            try u.put(a, &o.labels, key, .{ .string = if (key.len == pair.len) "" else pair[key.len + 1 ..] });
        } else if (u.is(arg, "-v", "--verbose")) {
            o.verbose = true;
        } else if (eq(u8, arg, "--volumes")) {
            o.volumes = true;
        } else if (u.is(arg, "-af", "-fa")) {
            o.force = true;
            o.all = true;
        } else if (u.is(arg, "-f", "--force")) {
            o.force = true;
        } else if (u.is(arg, "-a", "--all")) {
            o.all = true;
        } else if (eq(u8, arg, "--all=false") and eq(u8, o.cmd, "stats")) {
            o.all = false;
        } else if (u.is(k, "-q", "--quiet")) {
            o.quiet = !eq(u8, arg, "--quiet=false");
        } else if (eq(u8, k, "--no-trunc")) {
            o.no_trunc = !eq(u8, arg, "--no-trunc=false");
        } else if (!eq(u8, arg, "--no-stream")) return error.InvalidOption;
    }
}
fn call(o: Options, method: Str, route: Str, body: Str) !V {
    const fd = try o.r.open(o.path, method, route, body, 0);
    defer _ = c.close(fd);
    try o.r.finish(fd);
    if (o.r.len == 0) return .null;
    return u.parse(o.a, o.r.data[0..o.r.len]);
}
fn render(o: Options, v: V) !void {
    var out: std.Io.Writer.Allocating = .init(o.a);
    try @import("inspect.zig").render(&out.writer, v, o.template orelse "json");
    try u.line(o.a, out.written());
}
fn query(o: Options, route: Str, filters: V) !Str {
    if (filters.object.count() == 0) return route;
    return fmt(o.a, "{s}?filters={s}", .{ route, try u.encode(o.a, try u.json(o.a, filters)) });
}
// Docker CLI v29.10.2 cli/command/system/events.go.
fn events(o: Options) !void {
    var route = try o.query("/events", o.filters);
    for ([_]?Str{ o.since, o.until }, [_]Str{ "since", "until" }) |value, key| {
        if (value) |instant| {
            route = try fmt(o.a, "{s}{s}{s}={s}", .{
                route, if (std.mem.indexOfScalar(u8, route, '?') == null) "?" else "&",
                key,   try u.encode(o.a, instant),
            });
        }
    }
    return @import("events.zig").stream(o.path, route, o.r, o.template);
}

fn list(o: Options, base: Str) !void {
    const data = try o.call("GET", try o.query(if (eq(u8, o.group, "image")) "/images/json" else base, o.filters), "");
    const rows = u.get(data, "Volumes") orelse data;
    if (rows == .null) return;
    if (eq(u8, o.group, "network")) return o.listNetworks(try u.items(rows));
    if (eq(u8, o.group, "volume") and !o.quiet and o.template == null) {
        try u.line(o.a, "DRIVER    VOLUME NAME");
        for (try u.items(rows)) |row| try u.line(o.a, try fmt(o.a, "{s:<10}{s}", .{ try u.field(row, "Driver"), try u.field(row, "Name") }));
        return;
    }
    for (try u.items(rows)) |row| {
        if (o.quiet and o.template == null) try u.line(o.a, u.field(row, "Name") catch try u.field(row, "Id")) else try o.render(row);
    }
}
// Docker CLI v29.10.2 cli/command/network/list.go and formatter/network.go.
// Truncation is a presentation choice; the Engine returns complete IDs.
fn listNetworks(o: Options, rows: []const V) !void {
    if (o.quiet or o.template != null) {
        for (rows) |row| {
            const full_id = try u.field(row, "Id");
            const id = if (o.no_trunc) full_id else full_id[0..@min(full_id.len, 12)];
            if (o.quiet and o.template == null) {
                try u.line(o.a, id);
            } else {
                var formatted = row;
                try u.put(o.a, &formatted, "ID", .{ .string = id });
                try o.render(formatted);
            }
        }
        return;
    }
    const headers = [_]Str{ "NETWORK ID", "NAME", "DRIVER", "SCOPE" };
    var widths = [3]usize{ headers[0].len, headers[1].len, headers[2].len };
    for (rows) |row| {
        const id = try u.field(row, "Id");
        widths[0] = @max(widths[0], if (o.no_trunc) id.len else @min(id.len, 12));
        widths[1] = @max(widths[1], (try u.field(row, "Name")).len);
        widths[2] = @max(widths[2], (try u.field(row, "Driver")).len);
    }
    var out: std.Io.Writer.Allocating = .init(o.a);
    try networkRow(&out.writer, headers, widths);
    for (rows) |row| {
        const full_id = try u.field(row, "Id");
        const id = if (o.no_trunc) full_id else full_id[0..@min(full_id.len, 12)];
        try networkRow(&out.writer, .{
            id, try u.field(row, "Name"), try u.field(row, "Driver"), try u.field(row, "Scope"),
        }, widths);
    }
    try client.writeAll(1, out.written());
}

fn networkRow(out: *std.Io.Writer, fields: [4]Str, widths: [3]usize) !void {
    for (fields[0..3], widths) |field, width| {
        try out.writeAll(field);
        try out.splatByteAll(' ', width - field.len + 3);
    }
    try out.print("{s}\n", .{fields[3]});
}

fn prune(o: Options, base: Str) !void {
    if (o.names.items.len != 0) return error.InvalidArguments;
    if (eq(u8, o.group, "volume") and o.filters.object.contains("all")) return error.UnsupportedFilter;
    if (o.volumes and o.filters.object.count() != 0) return error.UnsupportedFilter;
    if (!o.force and !try cleanup.confirm(o.group, o.all, o.volumes)) return u.line(o.a, "Cancelled. Nothing removed.");
    var summary = cleanup.Summary{};
    const system = [_]Str{ "/containers", "/networks", "/images", "/build", "/volumes" };
    const groups: []const Str = if (eq(u8, o.group, "system")) system[0..if (o.volumes) @as(usize, 5) else 4] else &.{base};
    for (groups) |group| {
        var filters = o.filters;
        if (eq(u8, group, "/images")) {
            filters = try u.parse(o.a, try u.json(o.a, filters));
            try u.put(o.a, &filters, "dangling", try u.parse(o.a, if (o.all) "{\"false\":true}" else "{\"true\":true}"));
        }
        if (eq(u8, o.group, "volume") and o.all) {
            filters = try u.parse(o.a, try u.json(o.a, filters));
            try u.put(o.a, &filters, "all", try u.parse(o.a, "{\"true\":true}"));
        }
        const route = try fmt(o.a, "{s}/prune", .{group});
        try summary.add(o.a, try o.call("POST", try o.query(route, filters), ""));
    }
    try summary.finish(o.a, o.group);
    if (eq(u8, o.group, "volume") and !o.all)
        try u.line(o.a, "Named volumes kept. Use wick volume prune -a to include unreferenced named volumes.");
}
// Docker CLI v29.10.2 cli/command/container/stats.go lists containers only
// when no explicit targets were supplied.
fn stats(o: Options, names: []const Str) !void {
    if (names.len != 0) {
        for (names) |name| try o.statsOne(name);
        return;
    }
    const route = if (o.all) "/containers/json?all=1" else "/containers/json";
    const rows = try o.call("GET", route, "");
    for (try u.items(rows)) |row| try o.statsOne(try u.field(row, "Id"));
}

fn statsOne(o: Options, name: Str) !void {
    const route = try fmt(o.a, "/containers/{s}/stats?stream=false", .{name});
    var sample = try o.call("GET", route, "");
    // Docker CLI v29.10.2 cli/command/container/formatter_stats.go.
    // Preserve the engine fields and expose the Docker presentation identity.
    const full_id = try u.field(sample, "id");
    const id = if (o.no_trunc) full_id else full_id[0..@min(full_id.len, 12)];
    const full_name = try u.field(sample, "name");
    const display_name = std.mem.cutPrefix(u8, full_name, "/") orelse full_name;
    try u.put(o.a, &sample, "ID", .{ .string = id });
    try u.put(o.a, &sample, "Container", .{ .string = name });
    try u.put(o.a, &sample, "Name", .{ .string = display_name });
    try o.render(sample);
}

fn container(o: Options, names: []const Str) !void {
    const cmd = std.meta.stringToEnum(enum { top, diff, port, rename }, o.cmd) orelse return error.UnsupportedOperation;
    const action: Str = switch (cmd) {
        .diff => "changes",
        .port => "json",
        .rename => if (names.len == 2) try fmt(o.a, "rename?name={s}", .{names[1]}) else return error.MissingName,
        else => o.cmd,
    };
    const route = try fmt(o.a, "/containers/{s}/{s}", .{ names[0], action });
    const value = try o.call(if (cmd == .rename) "POST" else "GET", route, "");
    if (cmd != .port) return o.render(value);
    // Docker CLI v29.10.2 cli/command/container/port.go defaults to TCP.
    if (names.len > 2) return error.InvalidArguments;
    const net = u.get(value, "NetworkSettings") orelse return error.MissingNetwork;
    const ports = try u.map(u.get(net, "Ports") orelse return error.MissingPorts);
    const selected: ?Str = if (names.len == 2)
        if (std.mem.findScalar(u8, names[1], '/') != null)
            names[1]
        else
            try fmt(o.a, "{s}/tcp", .{names[1]})
    else
        null;
    var found = false;
    for (ports.keys(), ports.values()) |port, bindings| {
        if (selected) |target| if (!eq(u8, target, port)) continue;
        if (bindings == .null) continue;
        for (try u.items(bindings)) |b| {
            const prefix = if (selected == null) try fmt(o.a, "{s} -> ", .{port}) else "";
            try u.line(o.a, try fmt(o.a, "{s}{s}:{s}", .{ prefix, try u.field(b, "HostIp"), try u.field(b, "HostPort") }));
            found = true;
        }
    }
    if (selected != null and !found) return error.NoPublishedPort;
}
