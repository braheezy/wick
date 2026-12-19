// Docker Engine API v1.52 SystemEvents. Live, health-filtered streams only.
// The pool worker owns all subscriptions and never waits for a slow reader.
const Events = @This();
const std = @import("std");
const Server = @import("../server.zig");
const c = @import("c");
const Str = []const u8;

const Subscriber = struct {
    fd: i32 = -1,
    key: [64]u8 = undefined,
    len: usize = 0,

    fn matches(self: *const Subscriber, id: Str, name: Str) bool {
        const key = self.key[0..self.len];
        return self.len == 0 or std.mem.eql(u8, key, name) or std.mem.startsWith(u8, id, key);
    }

    fn close(self: *Subscriber) void {
        Server.close(self.fd);
        self.fd = -1;
    }
};

clients: [4]Subscriber = @splat(.{}),

pub fn retains(self: *const Events, fd: i32) bool {
    for (self.clients) |client| if (client.fd == fd) return true;
    return false;
}

pub fn deinit(self: *Events) void {
    for (&self.clients) |*client| client.close();
}

pub fn disconnected(fd: i32) bool {
    var byte: u8 = undefined;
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

fn subscription(path: Str) !Subscriber {
    const prefix = "/events?filters=";
    if (!std.mem.startsWith(u8, path, prefix)) return error.InvalidEventFilter;
    var buffer: [1024]u8 = undefined;
    const data = try @import("../pull.zig").decode(path[prefix.len..], &buffer);
    const Filters = struct {
        event: std.json.Value,
        type: ?std.json.Value = null,
        container: ?std.json.Value = null,
    };
    var scratch: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const filter = try std.json.parseFromSliceLeaky(Filters, fixed.allocator(), data, .{});
    if (!std.mem.eql(u8, try single(filter.event), "health_status"))
        return error.InvalidEventFilter;
    if (filter.type) |v| {
        if (!std.mem.eql(u8, try single(v), "container")) return error.InvalidEventFilter;
    }
    var sub = Subscriber{};
    if (filter.container) |v| {
        const key = try single(v);
        if (key.len == 0 or key.len > sub.key.len) return error.InvalidEventFilter;
        @memcpy(sub.key[0..key.len], key);
        sub.len = key.len;
    }
    return sub;
}

pub fn subscribe(self: *Events, fd: i32, path: Str) !void {
    var sub = try subscription(path);
    for (&self.clients) |*client| {
        if (client.fd >= 0 and disconnected(client.fd)) client.close();
        if (client.fd >= 0) continue;
        try Server.send(fd, "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: application/json\r\nConnection: close\r\n\r\n");
        sub.fd = fd;
        client.* = sub;
        return;
    }
    return Server.respond(fd, "409 Conflict", "{}");
}

pub fn publish(self: *Events, server: *const Server) void {
    const d = &server.detached;
    const id: Str = &server.identity;
    const name = d.name[0..d.name_len];
    const image = d.image[0..d.image_len];
    const action: Str = switch (d.health_state.Status) {
        .healthy => "health_status: healthy",
        .unhealthy => "health_status: unhealthy",
        .starting => return,
    };
    var buffer: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    for (&self.clients) |*client| {
        if (client.fd < 0 or !client.matches(id, name)) continue;
        if (out.end == 0) {
            const ns = c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
            std.json.Stringify.value(.{
                .Type = "container",
                .Action = action,
                .scope = "local",
                .Actor = .{ .ID = id, .Attributes = .{ .name = name, .image = image } },
                .time = ns / std.time.ns_per_s,
                .timeNano = ns,
            }, .{}, &out) catch return;
            out.writeByte('\n') catch return;
        }
        Server.send(client.fd, out.buffered()) catch client.close();
    }
}

test "require a health event filter and scope by container" {
    const t = std.testing;
    const sub = try subscription("/events?filters={\"event\":[\"health_status\"],\"container\":[\"db\"]}");
    try t.expect(sub.matches("1234", "db"));
    try t.expect(!sub.matches("1234", "web"));
    try t.expectError(error.InvalidEventFilter, subscription("/events?filters={\"event\":[\"start\"]}"));
}
