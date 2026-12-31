// Compose v5.8.1 cmd/compose/ps.go and cmd/formatter/container.go.
// Selection and authorization always come from the validated pool snapshot.
// Join display-only Engine v1.52 ContainerList metadata by full immutable ID.
const std = @import("std");
const c = @import("c");
const wire = @import("wire.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Writer = std.Io.Writer;
const Detail = struct {
    Id: Str,
    Ports: ?[]const @import("../network/publish.zig").ListPort = null,
    Command: Str,
    Created: i64,
    Status: Str,
    State: Str,
    Labels: ?std.json.Value = null,
    SizeRw: u64 = 0,
    SizeRootFs: u64 = 0,
    NetworkSettings: ?struct { Networks: std.json.Value } = null,
    Mounts: []const struct { Name: Str = "" } = &.{},
};
const Details = std.StringHashMapUnmanaged(Detail);

pub fn read(a: A, path: Str, response: *@import("../client.zig").Response, template: ?Str) !Details {
    const sizes = std.mem.find(u8, template orelse "", ".Size") != null;
    const route = if (sizes) "/containers/json?all=1&size=true" else "/containers/json?all=1";
    const data = try response.request(path, "GET", route, 200);
    const list = try std.json.parseFromSliceLeaky([]const Detail, a, data, .{ .ignore_unknown_fields = true });
    if (list.len > wire.slots) return error.InvalidResponse;
    var details: Details = .empty;
    for (list) |item| {
        const slot = try details.getOrPut(a, item.Id);
        if (slot.found_existing) return error.InvalidResponse;
        slot.value_ptr.* = item;
    }
    return details;
}

pub fn state(record: wire.Container) Str {
    return if (record.restarting) "restarting" else if (record.paused) "paused" else @tagName(record.state);
}

fn less(_: void, left: wire.Container, right: wire.Container) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

pub fn show(a: A, rows: []wire.Container, available: bool, path: Str, response: *@import("../client.zig").Response, options: @import("commands.zig").Options, out: *Writer) !u8 {
    std.mem.sort(wire.Container, rows, {}, less);
    const rich = options.format == .table or options.format == .json;
    const fetch = rich and available and rows.len != 0;
    const details: Details = if (fetch) try read(a, path, response, options.ps_template) else .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const now = c.clock_gettime_nsec_np(c.CLOCK_REALTIME) / std.time.ns_per_s;
    if (options.format == .table and options.ps_template != null) {
        if (std.mem.startsWith(u8, options.ps_template.?, "table "))
            try @import("format_row.zig").write(a, out, options.ps_template.?, headers, .{ .header = true });
    } else if (options.format == .table) try out.writeAll("NAME\tIMAGE\tCOMMAND\tSERVICE\tCREATED\tSTATUS\tPORTS\n");
    for (rows) |record| {
        const owner = record.owner orelse record.external.?;
        const service = owner.one_off_service orelse owner.service;
        switch (options.format) {
            .quiet => try out.print("{s}\n", .{record.id}),
            .services => {
                if (!(try seen.getOrPut(a, service)).found_existing) try out.print("{s}\n", .{service});
            },
            .table, .json => {
                const detail = details.get(record.id);
                // Removed or changed between snapshots. Never mix states.
                if (fetch and (detail == null or !std.mem.eql(u8, detail.?.State, state(record)))) continue;
                const row = try describe(a, record, service, detail, options.no_trunc, now);
                if (options.format == .json or options.ps_template != null) {
                    const labels = if (detail) |d| d.Labels else null;
                    try @import("format_row.zig").write(a, out, options.ps_template orelse "json", row, .{
                        .labels = if (labels) |v| v.object else .empty,
                    });
                } else try out.print("{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{
                    row.Name, row.Image, row.Command, row.Service, row.RunningFor, row.Status, row.Ports,
                });
            },
        }
    }
    return 0;
}

pub fn pattern(a: A, value: Str) !?Str {
    if (value.len == 0 or std.mem.eql(u8, value, "json") or std.mem.eql(u8, value, "table")) return null;
    if (value.len > 4096) return error.UnsupportedFormat;
    if (std.mem.eql(u8, value, "raw")) return "container_id: {{.ID}}\nimage: {{.Image}}\ncommand: {{.Command}}\ncreated_at: {{.CreatedAt}}\nstate: {{.State}}\nstatus: {{.Status}}\nnames: {{.Names}}\nlabels: {{.Labels}}\nports: {{.Ports}}\n";
    return try @import("format_row.zig").pattern(a, value);
}

const headers = .{
    .ID = "CONTAINER ID",
    .Name = "NAME",
    .Names = "NAMES",
    .Image = "IMAGE",
    .Service = "SERVICE",
    .Project = "PROJECT",
    .Command = "COMMAND",
    .CreatedAt = "CREATED AT",
    .RunningFor = "CREATED",
    .Status = "STATUS",
    .Ports = "PORTS",
    .State = "STATE",
    .Health = "HEALTH",
    .ExitCode = "EXIT CODE",
    .Labels = "LABELS",
    .Size = "SIZE",
    .Networks = "NETWORKS",
    .Mounts = "MOUNTS",
    .LocalVolumes = "LOCAL VOLUMES",
    .Engine = "ENGINE",
    .Publishers = "PUBLISHERS",
};

const Publisher = struct { URL: Str, TargetPort: u16, PublishedPort: u16, Protocol: Str };
const Row = struct {
    ID: Str,
    Name: Str,
    Names: Str,
    Project: Str,
    Service: Str,
    State: Str,
    Image: Str,
    Command: Str = "",
    CreatedAt: Str = "",
    RunningFor: Str = "",
    Status: Str,
    Health: Str = "",
    ExitCode: u8 = 0,
    Ports: Str,
    Publishers: ?[]const Publisher,
    Labels: Str = "",
    Size: Str = "0B",
    Networks: Str = "",
    Mounts: Str = "",
    LocalVolumes: Str = "0",
    Engine: Str = "",
};

fn portLess(_: void, a: Publisher, b: Publisher) bool {
    if (a.TargetPort != b.TargetPort) return a.TargetPort < b.TargetPort;
    if (!std.mem.eql(u8, a.URL, b.URL)) return std.mem.lessThan(u8, a.URL, b.URL);
    if (a.PublishedPort != b.PublishedPort) return a.PublishedPort < b.PublishedPort;
    return std.mem.lessThan(u8, a.Protocol, b.Protocol);
}

// The validated snapshot supplies host mappings. ContainerList adds
// private targets for this same ID without granting a host endpoint.
fn collectPorts(a: A, record: wire.Container, detail: ?Detail) ![]Publisher {
    if (record.state != .running) return &.{};
    const list = if (detail) |row| row.Ports orelse &.{} else &.{};
    if (list.len > @import("../network/Exposed.zig").limit + @import("../network/publish.zig").per_service)
        return error.InvalidResponse;
    var result: std.ArrayList(Publisher) = .empty;
    for (record.bindings) |b| try result.append(a, .{
        .URL = b.address.text(),
        .TargetPort = b.guest,
        .PublishedPort = b.host,
        .Protocol = @tagName(b.protocol),
    });
    for (list) |port| {
        if (port.PublicPort != 0) continue;
        if (port.PrivatePort == 0 or (!std.mem.eql(u8, port.Type, "tcp") and !std.mem.eql(u8, port.Type, "udp")))
            return error.InvalidResponse;
        for (result.items) |known| {
            if (port.PrivatePort == known.TargetPort and std.mem.eql(u8, port.Type, known.Protocol)) break;
        } else try result.append(a, .{ .URL = "", .TargetPort = port.PrivatePort, .PublishedPort = 0, .Protocol = port.Type });
    }
    std.mem.sort(Publisher, result.items, {}, portLess);
    return result.items;
}

// Compose 5.8.1 cmd/formatter/container.go Ports uses Docker CLI
// v29.10.1 cli/command/formatter/container.go DisplayablePorts.
const PortGroup = struct {
    first: Publisher,
    last: u16,

    fn write(group: PortGroup, out: *Writer) !void {
        const p = group.first;
        if (out.end != 0) try out.writeAll(", ");
        if (p.URL.len != 0) {
            try out.print("{s}:{d}", .{ p.URL, p.PublishedPort });
            if (group.last != p.TargetPort) try out.print("-{d}", .{group.last});
            try out.writeAll("->");
        }
        try out.print("{d}", .{p.TargetPort});
        if (group.last != p.TargetPort) try out.print("-{d}", .{group.last});
        try out.print("/{s}", .{p.Protocol});
    }
};

fn displayPorts(a: A, publishers: []const Publisher) !Str {
    var ports: Writer.Allocating = .init(a);
    var groups: std.ArrayList(PortGroup) = .empty;
    for (publishers) |p| {
        if (p.URL.len != 0 and p.PublishedPort != p.TargetPort) continue;
        const next = PortGroup{ .first = p, .last = p.TargetPort };
        for (groups.items) |*g| {
            if (!std.mem.eql(u8, p.Protocol, g.first.Protocol) or !std.mem.eql(u8, p.URL, g.first.URL)) continue;
            if (@as(u32, g.last) + 1 == p.TargetPort) {
                g.last = p.TargetPort;
            } else {
                try g.write(&ports.writer);
                g.* = next;
            }
            break;
        } else try groups.append(a, next);
    }
    for (groups.items) |group| try group.write(&ports.writer);
    for (publishers) |p| {
        if (p.URL.len == 0 or p.PublishedPort == p.TargetPort) continue;
        try (PortGroup{ .first = p, .last = p.TargetPort }).write(&ports.writer);
    }
    return ports.written();
}

fn describe(a: A, record: wire.Container, service: Str, detail: ?Detail, full: bool, now: u64) !Row {
    for (record.image) |ch| if (std.ascii.isControl(ch)) return error.InvalidResponse;
    const publishers = try collectPorts(a, record, detail);
    var row: Row = .{
        .ID = if (full) record.id else record.id[0..@min(12, record.id.len)],
        .Name = record.name,
        .Names = record.name,
        .Project = (record.owner orelse record.external.?).project,
        .Service = service,
        .State = state(record),
        .Status = state(record),
        .Image = record.image,
        .Ports = try displayPorts(a, publishers),
        .Publishers = if (publishers.len == 0) null else publishers,
    };
    if (detail) |item| try enrich(a, &row, item, full, now);
    return row;
}

fn enrich(a: A, row: *Row, item: Detail, full: bool, now: u64) !void {
    const human = @import("stats.zig").human;
    row.Size = if (item.SizeRootFs == 0) try human(a, item.SizeRw) else try std.fmt.allocPrint(a, "{s} (virtual {s})", .{
        try human(a, item.SizeRw), try human(a, item.SizeRootFs),
    });
    const command = if (full) item.Command else try shorten(a, item.Command, 20);
    row.Command = try std.json.Stringify.valueAlloc(a, command, .{});
    if (item.Created < 0 or item.Created > 253402300799) return error.InvalidResponse;
    row.CreatedAt = try created(a, item.Created);
    row.RunningFor = try age(a, now -| @as(u64, @intCast(item.Created)));
    for (item.Status) |ch| if (std.ascii.isControl(ch)) return error.InvalidResponse;
    row.Status = item.Status;
    if (std.mem.startsWith(u8, item.Status, "Exited (")) {
        const code = std.mem.sliceTo(item.Status[8..], ')');
        row.ExitCode = try std.fmt.parseInt(u8, code, 10);
    }
    if (std.mem.eql(u8, item.Status, "Up (healthy)")) row.Health = "healthy";
    if (std.mem.eql(u8, item.Status, "Up (unhealthy)")) row.Health = "unhealthy";
    if (std.mem.eql(u8, item.Status, "Up (health: starting)")) row.Health = "starting";
    if (item.Labels) |labels| {
        if (labels != .object) return error.InvalidResponse;
        var text: Writer.Allocating = .init(a);
        for (labels.object.keys(), labels.object.values(), 0..) |key, value, i| {
            if (value != .string) return error.InvalidResponse;
            if (i != 0) try text.writer.writeByte(',');
            try text.writer.print("{s}={s}", .{ key, value.string });
            if (std.mem.eql(u8, key, "com.docker.compose.engine")) row.Engine = value.string;
        }
        row.Labels = text.written();
    }
    if (item.NetworkSettings) |network| {
        if (network.Networks != .object) return error.InvalidResponse;
        row.Networks = try std.mem.join(a, ",", network.Networks.object.keys());
    }
    var mounts: std.ArrayList(Str) = .empty;
    for (item.Mounts) |mount| {
        if (mount.Name.len == 0) continue;
        try mounts.append(a, if (full) mount.Name else try shorten(a, mount.Name, 15));
    }
    row.Mounts = try std.mem.join(a, ",", mounts.items);
    row.LocalVolumes = try std.fmt.allocPrint(a, "{d}", .{mounts.items.len});
}

fn shorten(a: A, text: Str, limit: usize) !Str {
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    for (0..limit - 1) |_| _ = it.nextCodepoint() orelse return text;
    const end = it.i;
    _ = it.nextCodepoint() orelse return text;
    if (it.i == text.len) return text;
    return std.mem.concat(a, u8, &.{ text[0..end], "…" });
}

// Darwin macOS 27.2 SDK time.h. Compose displays time.Unix in local time.
fn created(a: A, seconds: i64) !Str {
    var tm = std.mem.zeroes(c.struct_tm);
    if (c.localtime_r(&seconds, &tm) == null) return error.InvalidResponse;
    var buf: [128]u8 = @splat(0);
    const n = c.strftime(&buf, buf.len, "%Y-%m-%d %H:%M:%S %z %Z", &tm);
    if (n == 0) return error.InvalidResponse;
    return a.dupe(u8, buf[0..n]);
}

// docker/go-units HumanDuration, as used by ContainerContext.RunningFor.
fn age(a: A, seconds: u64) !Str {
    if (seconds == 0) return "Less than a second ago";
    if (seconds == 1) return "1 second ago";
    if (seconds < 60) return std.fmt.allocPrint(a, "{d} seconds ago", .{seconds});
    if (seconds < 120) return "About a minute ago";
    if (seconds < 3600) return std.fmt.allocPrint(a, "{d} minutes ago", .{seconds / 60});
    const hours = (seconds + 1800) / 3600;
    if (hours == 1) return "About an hour ago";
    if (hours < 48) return std.fmt.allocPrint(a, "{d} hours ago", .{hours});
    if (hours < 336) return std.fmt.allocPrint(a, "{d} days ago", .{hours / 24});
    if (hours < 1440) return std.fmt.allocPrint(a, "{d} weeks ago", .{hours / 168});
    if (hours < 17520) return std.fmt.allocPrint(a, "{d} months ago", .{hours / 720});
    return std.fmt.allocPrint(a, "{d} years ago", .{seconds / 31536000});
}
