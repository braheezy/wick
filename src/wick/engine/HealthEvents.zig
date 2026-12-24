// Docker Engine API v1.52 SystemEvents. Container events with bounded replay.
// The pool worker owns all subscriptions and never waits for a slow reader.
const Events = @This();
const std = @import("std");
const Server = @import("../server.zig");
const c = @import("c");
const Str = []const u8;

const labels = @import("../container/labels.zig");
const storage = std.heap.smp_allocator;
const Action = enum { create, start, die, destroy, health_status };

// Snapshot labels before slot reuse. History contains only serialized data
// and fixed metadata. No request, guest or container pointers survive.
const Event = struct {
    ns: u64,
    kind: Action,
    id: [64]u8,
    name: [64]u8,
    name_len: usize,
    json: Str,
    metadata: Str,

    fn deinit(self: Event) void {
        storage.free(self.json);
        storage.free(self.metadata);
    }

    fn init(server: *const Server, kind: Action, action: Str) !Event {
        const d = &server.detached;
        const name = d.name[0..d.name_len];
        const image = d.image[0..d.image_len];
        const ns = c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
        const metadata = try std.json.Stringify.valueAlloc(storage, d.labels.view(d.identity), .{});
        errdefer storage.free(metadata);
        var arena = std.heap.ArenaAllocator.init(storage);
        defer arena.deinit();
        const a = arena.allocator();
        var attrs = try std.json.parseFromSliceLeaky(std.json.Value, a, metadata, .{});
        try attrs.object.put(a, "name", .{ .string = name });
        try attrs.object.put(a, "image", .{ .string = image });
        var code: [3]u8 = @splat(0);
        if (kind == .die) {
            const value = try std.fmt.bufPrint(&code, "{d}", .{server.exit_code});
            try attrs.object.put(a, "exitCode", .{ .string = value });
        }
        var buffer: [8192]u8 = @splat(0);
        var out = std.Io.Writer.fixed(&buffer);
        try std.json.Stringify.value(.{
            .Type = "container",
            .Action = action,
            .scope = "local",
            .Actor = .{ .ID = &server.identity, .Attributes = attrs },
            .time = ns / std.time.ns_per_s,
            .timeNano = ns,
            .status = action,
            .id = &server.identity,
            .from = image,
        }, .{}, &out);
        try out.writeByte('\n');
        return .{
            .ns = ns,
            .kind = kind,
            .id = server.identity,
            .name = d.name,
            .name_len = name.len,
            .metadata = metadata,
            .json = try storage.dupe(u8, out.buffered()),
        };
    }
};

const Subscriber = struct {
    fd: i32 = -1,
    arena: std.heap.ArenaAllocator = .init(storage),
    key: Str = "",
    kind: ?Action = null,
    since: ?u64 = null,
    query: labels.Query = .{},

    fn matches(self: *const Subscriber, event: Event) !bool {
        if (self.kind) |kind| if (kind != event.kind) return false;
        if (self.since) |ns| if (event.ns < ns) return false;
        if (self.key.len > 0 and !std.mem.eql(u8, self.key, event.name[0..event.name_len]) and
            !std.mem.startsWith(u8, &event.id, self.key)) return false;
        return self.query.matches(.{ .json = event.metadata }, .{});
    }

    fn send(self: *Subscriber, event: Event) void {
        if (self.fd < 0) return;
        const selected = self.matches(event) catch return self.close();
        if (selected) Server.send(self.fd, event.json) catch self.close();
    }

    fn close(self: *Subscriber) void {
        Server.close(self.fd);
        self.arena.deinit();
        self.* = .{};
    }
};

clients: [4]Subscriber = @splat(.{}),
history: [256]?Event = @splat(null),
next: usize = 0,

pub fn retains(self: *const Events, fd: i32) bool {
    for (self.clients) |client| if (client.fd == fd) return true;
    return false;
}

pub fn deinit(self: *Events) void {
    for (&self.clients) |*client| client.close();
    for (self.history) |item| if (item) |event| event.deinit();
}

pub fn disconnected(fd: i32) bool {
    var byte: u8 = 0;
    const n = c.recv(fd, &byte, 1, c.MSG_PEEK | c.MSG_DONTWAIT);
    return n == 0 or (n < 0 and std.c._errno().* != c.EAGAIN and std.c._errno().* != c.EINTR);
}

fn single(value: std.json.Value) !Str {
    if (value == .array and value.array.items.len == 1 and value.array.items[0] == .string)
        return value.array.items[0].string;
    if (value == .object and value.object.count() == 1) {
        const enabled = value.object.values()[0];
        if (enabled == .bool and enabled.bool) return value.object.keys()[0];
    }
    return error.InvalidEventFilter;
}

fn filters(sub: *Subscriber, raw: Str) !void {
    const a = sub.arena.allocator();
    if (raw.len > labels.bytes_max) return error.InvalidEventFilter;
    const bytes = try a.dupe(u8, raw);
    std.mem.replaceScalar(u8, bytes, '+', ' ');
    const data = std.Uri.percentDecodeInPlace(bytes);
    const Filters = struct {
        event: ?std.json.Value = null,
        type: ?std.json.Value = null,
        container: ?std.json.Value = null,
        label: ?std.json.Value = null,
    };
    const filter = try std.json.parseFromSliceLeaky(Filters, a, data, .{});
    if (filter.event) |v| {
        sub.kind = std.meta.stringToEnum(Action, try single(v)) orelse return error.InvalidEventFilter;
    }
    if (filter.type) |v| {
        if (!std.mem.eql(u8, try single(v), "container")) return error.InvalidEventFilter;
    }
    if (filter.container) |v| {
        sub.key = try single(v);
        if (sub.key.len == 0 or sub.key.len > 64) return error.InvalidEventFilter;
    }
    if (filter.label) |v| try sub.query.collect(v, .label);
}

// Compose 5.8.1 reads /info before starting services. A process can exit
// between SystemTime and this request, so replay before accepting live events.
fn subscription(path: Str) !Subscriber {
    var sub = Subscriber{};
    errdefer sub.close();
    const at = std.mem.indexOfScalar(u8, path, '?') orelse return sub;
    var fields = std.mem.splitScalar(u8, path[at + 1 ..], '&');
    var seen = false;
    while (fields.next()) |field| {
        if (std.mem.cutPrefix(u8, field, "filters=")) |raw| {
            if (seen) return error.InvalidEventFilter;
            seen = true;
            try filters(&sub, raw);
        } else if (std.mem.cutPrefix(u8, field, "since=")) |raw| {
            if (sub.since != null) return error.InvalidEventFilter;
            sub.since = try @import("Logs.zig").parseInstant(raw);
        } else return error.InvalidEventFilter;
    }
    return sub;
}

pub fn subscribe(self: *Events, fd: i32, path: Str) !void {
    for (&self.clients) |*client| {
        if (client.fd >= 0 and disconnected(client.fd)) client.close();
        if (client.fd >= 0) continue;
        var sub = try subscription(path);
        errdefer sub.close();
        try Server.send(fd, "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: application/json\r\nConnection: close\r\n\r\n");
        if (sub.since != null) {
            for (0..self.history.len) |i| {
                const event = self.history[(self.next + i) % self.history.len] orelse continue;
                // The HTTP header has already been sent. A replay failure
                // ends the stream and leaves close to the request handler.
                const selected = sub.matches(event) catch return error.ClientDisconnected;
                if (selected) try Server.send(fd, event.json);
            }
        }
        sub.fd = fd;
        client.* = sub;
        return;
    }
    return Server.respond(fd, "409 Conflict", "{}");
}

fn emit(self: *Events, server: *const Server, kind: Action, action: Str) void {
    const event = Event.init(server, kind, action) catch |err| {
        std.log.warn("container event: {s}", .{@errorName(err)});
        return;
    };
    if (self.history[self.next]) |old| old.deinit();
    self.history[self.next] = event;
    self.next = (self.next + 1) % self.history.len;
    for (&self.clients) |*client| client.send(event);
}

pub fn lifecycle(self: *Events, server: *const Server, kind: Action) void {
    self.emit(server, kind, @tagName(kind));
}

// A restart policy keeps the slot running while replacing its process.
pub fn policy(self: *Events, server: *const Server) void {
    self.lifecycle(server, if (server.detached.restarting) .die else .start);
}

pub fn health(self: *Events, server: *const Server) void {
    self.emit(server, .health_status, switch (server.detached.health_state.Status) {
        .healthy => "health_status: healthy",
        .unhealthy => "health_status: unhealthy",
        .starting => return,
    });
}

test "Compose label and timestamp filters survive the request and slot" {
    const t = std.testing;
    var request = "/events?filters={\"type\":{\"container\":true},\"label\":{\"project=db\":true}}&since=2.000000001".*;
    var sub = try subscription(&request);
    defer sub.close();
    @memset(&request, 0);
    var server = Server{ .listener = -1, .exit_code = 17 };
    @memcpy(server.detached.name[0..2], "db");
    server.detached.name_len = 2;
    server.detached.labels.json = "{\"project\":\"db\"}";
    var event = try Event.init(&server, .die, "die");
    defer event.deinit();
    server.detached.labels.json = "";
    try t.expect(std.mem.indexOf(u8, event.json, "\"exitCode\":\"17\"") != null);
    event.ns = 2_000_000_001;
    try t.expect(try sub.matches(event));
    var named = try subscription("/events?filters={\"container\":[\"db\"]}");
    defer named.close();
    try t.expect(try named.matches(event));
    var other = try subscription("/events?filters={\"label\":[\"project=other\"]}");
    defer other.close();
    try t.expect(!try other.matches(event));
    event.ns -= 1;
    try t.expect(!try sub.matches(event));
    var health_sub = try subscription("/events?filters={\"event\":[\"health_status\"]}");
    defer health_sub.close();
    try t.expect(!try health_sub.matches(event));
    try t.expectError(error.InvalidEventFilter, subscription("/events?since=1&since=2"));
}
