// Docker Engine API v1.52 SystemEvents. Container events with bounded replay.
// The pool worker owns all subscriptions and never waits for a slow reader.
const Events = @This();
const std = @import("std");
const Server = @import("../server.zig");
const c = @import("c");
const Str = []const u8;

const labels = @import("../container/labels.zig");
const storage = std.heap.smp_allocator;
const Action = enum { create, start, die, destroy, restart, health_status };

// Snapshot labels before slot reuse. History contains only serialized data
// and fixed metadata. No request, guest or container pointers survive.
const Event = struct {
    ns: u64,
    kind: Action,
    action: Str,
    image: [256]u8,
    image_len: usize,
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
        var buffer: [labels.event_max]u8 = @splat(0);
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
            .action = action,
            .image = d.image,
            .image_len = image.len,
            .id = server.identity,
            .name = d.name,
            .name_len = name.len,
            .metadata = metadata,
            .json = try storage.dupe(u8, out.buffered()),
        };
    }
};

// Docker Engine v1.52 SystemEvents. Alternatives within a filter group
// are ORed; independent groups and label predicates must all match.
const FilterKind = enum { event, type, container, image, scope };
const Rule = struct { kind: FilterKind, value: Str };
const Subscriber = struct {
    fd: i32 = -1,
    arena: std.heap.ArenaAllocator = .init(storage),
    rules: [32]Rule = @splat(.{ .kind = .event, .value = "" }),
    count: usize = 0,
    required: std.EnumSet(FilterKind) = .empty,
    since: ?u64 = null,
    until: ?u64 = null,
    query: labels.Query = .{},

    fn matches(self: *const Subscriber, event: Event) !bool {
        if (self.since) |ns| if (event.ns < ns) return false;
        if (self.until) |ns| if (event.ns > ns) return false;
        var missing = self.required;
        for (self.rules[0..self.count]) |rule| {
            if (ruleMatches(rule, event)) missing.remove(rule.kind);
        }
        if (missing.count() != 0) return false;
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

fn ruleMatches(rule: Rule, event: Event) bool {
    const value = rule.value;
    const eq = std.mem.eql;
    return switch (rule.kind) {
        .event => eq(u8, value, @tagName(event.kind)) or eq(u8, value, event.action),
        .type => eq(u8, value, "container"),
        .scope => eq(u8, value, "local"),
        .container => eq(u8, value, event.name[0..event.name_len]) or
            std.mem.startsWith(u8, &event.id, value),
        .image => eq(u8, value, event.image[0..event.image_len]),
    };
}

fn addRule(sub: *Subscriber, kind: FilterKind, value: Str) !void {
    if (sub.count == sub.rules.len or value.len == 0) return error.InvalidEventFilter;
    sub.rules[sub.count] = .{ .kind = kind, .value = value };
    sub.count += 1;
    sub.required.insert(kind);
}

fn collectRules(sub: *Subscriber, kind: FilterKind, values: std.json.Value) !void {
    switch (values) {
        .object => |set| {
            if (set.count() == 0) return error.InvalidEventFilter;
            for (set.keys(), set.values()) |key, enabled| {
                if (enabled != .bool or !enabled.bool) return error.InvalidEventFilter;
                try addRule(sub, kind, key);
            }
        },
        .array => |items| {
            if (items.items.len == 0) return error.InvalidEventFilter;
            for (items.items) |item| {
                if (item != .string) return error.InvalidEventFilter;
                try addRule(sub, kind, item.string);
            }
        },
        else => return error.InvalidEventFilter,
    }
}

fn filters(sub: *Subscriber, raw: Str) !void {
    const a = sub.arena.allocator();
    if (raw.len > labels.bytes_max) return error.InvalidEventFilter;
    const bytes = try a.dupe(u8, raw);
    std.mem.replaceScalar(u8, bytes, '+', ' ');
    const data = std.Uri.percentDecodeInPlace(bytes);
    const filter = try std.json.parseFromSliceLeaky(std.json.Value, a, data, .{});
    if (filter != .object) return error.InvalidEventFilter;
    for (filter.object.keys(), filter.object.values()) |key, values| {
        if (std.mem.eql(u8, key, "label")) {
            try sub.query.collect(values, .label);
        } else {
            const kind = std.meta.stringToEnum(FilterKind, key) orelse
                return error.InvalidEventFilter;
            try collectRules(sub, kind, values);
        }
    }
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
        } else if (std.mem.cutPrefix(u8, field, "until=")) |raw| {
            if (sub.until != null) return error.InvalidEventFilter;
            sub.until = try @import("Logs.zig").parseInstant(raw);
        } else return error.InvalidEventFilter;
    }
    if (sub.since) |since| {
        if (sub.until) |until| if (until < since) return error.InvalidEventFilter;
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
        if (sub.until) |until| {
            if (until <= c.clock_gettime_nsec_np(c.CLOCK_REALTIME)) {
                sub.close();
                return;
            }
        }
        sub.fd = fd;
        client.* = sub;
        return;
    }
    return Server.respond(fd, "409 Conflict", "{}");
}

// The lifecycle worker closes expired subscriptions even when no events arrive.
pub fn timeout(self: *Events) i32 {
    const now = c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
    var delay: i32 = -1;
    for (&self.clients) |*subscriber| {
        if (subscriber.fd < 0) continue;
        const until = subscriber.until orelse continue;
        if (until <= now or disconnected(subscriber.fd)) {
            subscriber.close();
            continue;
        }
        const ms: i32 = @intCast(@min(std.math.maxInt(i32), (until - now - 1) / std.time.ns_per_ms + 1));
        if (delay < 0 or ms < delay) delay = ms;
    }
    return delay;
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
    var replay = try subscription("/events?since=1&until=2");
    defer replay.close();
    try t.expect(!try replay.matches(event));
    event.ns -= 1;
    try t.expect(try replay.matches(event));
    try t.expectError(error.InvalidEventFilter, subscription("/events?until=1&until=2"));
    try t.expect(!try sub.matches(event));
    var health_sub = try subscription("/events?filters={\"event\":[\"health_status\"]}");
    defer health_sub.close();
    try t.expect(!try health_sub.matches(event));
    try t.expectError(error.InvalidEventFilter, subscription("/events?since=1&since=2"));
}

// Exercise alternatives, intersections and snapshots for both live and replay matching.
test "event filter groups select only matching container snapshots" {
    const t = std.testing;
    var server = Server{ .listener = -1, .identity = @splat('a') };
    @memcpy(server.detached.name[0..3], "app");
    server.detached.name_len = 3;
    @memcpy(server.detached.image[0..6], "alpine");
    server.detached.image_len = 6;
    server.detached.labels.json = "{\"tier\":\"a+b & c=d\",\"ready\":\"yes\"}";
    const event = try Event.init(&server, .start, "start");
    defer event.deinit();
    server.detached.name_len = 0;
    server.detached.image_len = 0;
    server.detached.labels.json = "";

    const path = "/events?filters={\"event\":{\"start\":true,\"die\":true}," ++
        "\"type\":[\"image\",\"container\"],\"container\":[\"other\",\"aaa\"]," ++
        "\"image\":[\"alpine\"],\"scope\":[\"local\"]," ++
        "\"label\":[\"tier=a%2Bb+%26+c=d\",\"ready\"]}";
    var sub = try subscription(path);
    defer sub.close();
    try t.expect(try sub.matches(event));
    for ([_]Str{
        "{\"event\":[\"destroy\",\"die\"]}",
        "{\"type\":[\"image\"]}",
        "{\"container\":[\"other\",\"ap\"]}",
        "{\"image\":[\"busybox\"]}",
        "{\"scope\":[\"swarm\"]}",
        "{\"label\":[\"ready\",\"missing\"]}",
    }) |raw| {
        var buffer: [256]u8 = undefined;
        var rejected = try subscription(try std.fmt.bufPrint(&buffer, "/events?filters={s}", .{raw}));
        defer rejected.close();
        try t.expect(!try rejected.matches(event));
    }
    for ([_]Str{
        "/events?filters={\"event\":[]}",
        "/events?filters={\"container\":{\"app\":false}}",
        "/events?filters={\"type\":[1]}",
        "/events?filters={\"event\":[\"\"]}",
        "/events?filters={\"unsupported\":[\"x\"]}",
    }) |invalid| try t.expectError(error.InvalidEventFilter, subscription(invalid));
    for (0..sub.rules.len - sub.count) |_| try addRule(&sub, .event, "create");
    try t.expectError(error.InvalidEventFilter, addRule(&sub, .event, "destroy"));
}

// Replay and live events pass through the same filter over a disposable socket.
test "filtered subscription streams matching replay and live events" {
    const t = std.testing;
    var events = Events{};
    defer events.deinit();
    var server = Server{ .listener = -1 };
    events.lifecycle(&server, .create);
    events.lifecycle(&server, .start);
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer Server.close(pair[1]);
    try events.subscribe(pair[0], "/events?since=0&filters={\"event\":[\"start\",\"die\"]}");
    try t.expect(events.retains(pair[0]));
    events.lifecycle(&server, .destroy);
    events.lifecycle(&server, .die);
    var bytes: [8192]u8 = undefined;
    events.clients[0].close();
    var used: usize = 0;
    while (used < bytes.len) {
        const count = c.recv(pair[1], bytes[used..].ptr, bytes.len - used, 0);
        if (count == 0) break;
        try t.expect(count > 0);
        used += @intCast(count);
    }
    const body = std.mem.indexOf(u8, bytes[0..used], "\r\n\r\n") orelse
        return error.MissingHeader;
    var lines = std.mem.tokenizeScalar(u8, bytes[body + 4 .. used], '\n');
    for ([_]Str{ "start", "die" }) |action| {
        const line = lines.next() orelse return error.MissingEvent;
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, line, .{});
        defer parsed.deinit();
        try t.expectEqualStrings(action, parsed.value.object.get("Action").?.string);
    }
    try t.expect(lines.next() == null);
}

test "events retain large image labels together with native project metadata" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    defer server.detached.clearMetadata();
    const d = &server.detached;
    const name = "trial-api-1";
    @memcpy(d.name[0..name.len], name);
    d.name_len = name.len;
    d.identity = try @import("../compose/wire.zig").Identity.init(.{
        .project = "trial",
        .service = "api",
        .hash = &@as([64]u8, @splat('a')),
    }, name);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version: [3970]u8 = @splat('v');
    const files: [3970]u8 = @splat('a');
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "version", .{ .string = &version });
    try map.put(a, "com.docker.compose.service", .{ .string = "forged" });
    const request = labels.Create{ .destination = &d.labels, .identity = &d.identity, .source = .{ .directory = "/project", .files = &files } };
    try request.inherit(.{ .object = map });
    const event = try Event.init(&server, .create, "create");
    defer event.deinit();
    d.labels.clear();
    try t.expect(event.json.len > 8192 and event.json.len <= labels.event_max);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, a, event.json, .{});
    const attrs = body.object.get("Actor").?.object.get("Attributes").?.object;
    try t.expectEqualStrings(&version, attrs.get("version").?.string);
    try t.expectEqualStrings("api", attrs.get("com.docker.compose.service").?.string);
    var sub = try subscription("/events?filters={\"label\":[\"version\",\"com.docker.compose.service=api\"]}");
    defer sub.close();
    try t.expect(try sub.matches(event));
}

// An expired replay returns only events in the requested range. A future
// deadline releases the retained socket even if no additional events arrive.
test "event time windows bound replay and expire silent subscribers" {
    const t = std.testing;
    var events = Events{};
    defer events.deinit();
    var server = Server{ .listener = -1 };
    events.lifecycle(&server, .create);
    events.lifecycle(&server, .start);
    events.history[0].?.ns = 1;
    events.history[1].?.ns = 2;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer Server.close(pair[0]);
    defer Server.close(pair[1]);
    try events.subscribe(pair[0], "/events?since=0.000000002&until=0.000000002");
    try t.expect(!events.retains(pair[0]));
    // The request handler releases the socket after replay.
    var bytes: [8192]u8 = undefined;
    const count = c.recv(pair[1], &bytes, bytes.len, c.MSG_DONTWAIT);
    try t.expect(count > 0);
    const body = bytes[0..@intCast(count)];
    try t.expect(std.mem.indexOf(u8, body, "\"Action\":\"start\"") != null);
    try t.expect(std.mem.indexOf(u8, body, "\"Action\":\"create\"") == null);

    var live: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &live));
    defer Server.close(live[1]);
    var route: [128]u8 = undefined;
    const future = c.clock_gettime_nsec_np(c.CLOCK_REALTIME) / std.time.ns_per_s + 60;
    try events.subscribe(live[0], try std.fmt.bufPrint(&route, "/events?until={d}", .{future}));
    try t.expect(events.retains(live[0]));
    try t.expect(events.timeout() > 0);
    events.clients[0].until = 0;
    try t.expectEqual(-1, events.timeout());
    try t.expect(!events.retains(live[0]));
    try t.expectError(error.InvalidEventFilter, subscription("/events?until=1&until=2"));
    try t.expectError(error.InvalidEventFilter, subscription("/events?since=2&until=1"));
}
