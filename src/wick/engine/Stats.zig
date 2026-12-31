// Docker Engine API v1.52 ContainerStats, stream=false. The session worker
// owns one retained client per slot until the final sample or service exit.
const std = @import("std");
const Server = @import("../server.zig");
const Sample = @import("../transport/protocol.zig").Sample;
const Stats = @This();
const Meter = @import("../transport/protocol.zig").Meter;
const Operation = struct { op: []const u8, value: u64 };
const Block = struct { io_service_bytes_recursive: [2]Operation };
const Network = struct { aggregate: struct { rx_bytes: u64, tx_bytes: u64 } };
const Cache = struct { inactive_file: u64 };

const Cpu = struct {
    cpu_usage: struct { total_usage: u64 = 0 } = .{},
    system_cpu_usage: u64 = 0,
    online_cpus: u32 = 0,
};

fd: i32 = -1,
pending: u8 = 0,
remaining: u8 = 0,
previous: Cpu = .{},
block: ?Block = null,
network: ?Network = null,
cache: ?Cache = null,

fn count(path: []const u8) !u8 {
    const query = std.mem.indexOfScalar(u8, path, '?') orelse return error.UnsupportedQuery;
    var fields = std.mem.splitScalar(u8, path[query + 1 ..], '&');
    var stream = false;
    var once: ?bool = null;
    while (fields.next()) |field| {
        if (!stream and (std.mem.eql(u8, field, "stream=false") or std.mem.eql(u8, field, "stream=0"))) {
            stream = true;
        } else if (once == null and (std.mem.eql(u8, field, "one-shot=true") or std.mem.eql(u8, field, "one-shot=1"))) {
            once = true;
        } else if (once == null and (std.mem.eql(u8, field, "one-shot=false") or std.mem.eql(u8, field, "one-shot=0"))) {
            once = false;
        } else return error.UnsupportedQuery;
    }
    if (!stream) return error.UnsupportedQuery;
    return if (once orelse false) 1 else 2;
}

pub fn request(self: *Stats, server: *Server, fd: i32, path: []const u8) !void {
    const n = try count(path);
    // Engine v1.52 ContainerStats returns identity and zero counters for
    // stopped containers. No guest request or retained socket is needed.
    if (server.state == .created or server.state == .exited) {
        var buffer: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try writeStopped(server, &writer);
        return Server.respond(fd, "200 OK", writer.buffered());
    }
    if (server.pool == null) return error.UnsupportedQuery;
    if (server.state != .running or server.detached.restarting or server.detached.control >= @import("../transport/protocol.zig").Lifecycle.restart or self.fd >= 0)
        return Server.respond(fd, "409 Conflict", "{\"message\":\"stats unavailable\"}");
    self.* = .{ .fd = fd, .pending = n, .remaining = n };
}

fn writeStopped(server: *const Server, writer: *std.Io.Writer) !void {
    const d = &server.detached;
    try std.json.Stringify.value(.{
        .id = &server.identity,
        .name = d.name[0..d.name_len],
        .cpu_stats = Cpu{},
        .precpu_stats = Cpu{},
        .memory_stats = .{ .usage = @as(u64, 0), .limit = @as(u64, 0) },
        .pids_stats = .{ .current = @as(u64, 0), .limit = @as(u64, 0) },
    }, .{}, writer);
}

fn complete(self: *Stats, status: []const u8, body: []const u8) void {
    Server.respond(self.fd, status, body) catch |err| {
        std.log.debug("stats client closed: {s}", .{@errorName(err)});
    };
    Server.close(self.fd);
    self.* = .{};
}

pub fn cancel(self: *Stats) void {
    if (self.fd >= 0) self.complete("409 Conflict", "{\"message\":\"container exited\"}");
}

fn meter(self: *Stats, value: Meter) !void {
    if (self.remaining != 1) return error.BadGuestFrame;
    switch (value.kind) {
        .cache => {
            if (self.cache != null) return error.BadGuestFrame;
            self.cache = .{ .inactive_file = value.input };
        },
        .network => {
            if (self.network != null) return error.BadGuestFrame;
            self.network = .{ .aggregate = .{ .rx_bytes = value.input, .tx_bytes = value.output } };
        },
        .block => {
            if (self.block != null) return error.BadGuestFrame;
            self.block = .{ .io_service_bytes_recursive = .{
                .{ .op = "Read", .value = value.input },
                .{ .op = "Write", .value = value.output },
            } };
        },
    }
}

pub fn frame(self: *Stats, server: *Server, data: []const u8) !void {
    if (self.fd < 0 or self.pending != 0 or self.remaining == 0) return error.BadGuestFrame;
    if (std.mem.eql(u8, data, "!"))
        return self.complete("500 Internal Server Error", "{\"message\":\"cgroup read failed\"}");
    if (data.len == 23) return self.meter(try Meter.decode(data));
    const sample = try Sample.decode(data);
    const primary = server.primary();
    const ns = std.Io.Clock.awake.now(server.image_store.?.io).nanoseconds;
    const cpu = Cpu{
        .cpu_usage = .{ .total_usage = @as(u64, sample.cpu_us) * 1000 },
        // Estimate aggregate capacity from elapsed time and fixed guest vCPUs.
        .system_cpu_usage = @intCast(ns * primary.guest_cpus),
        .online_cpus = primary.guest_cpus,
    };
    self.remaining -= 1;
    if (self.remaining != 0) {
        self.previous = cpu;
        return;
    }
    const d = &server.detached;
    const limit = d.limits.memory_bytes;
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(.{
        .id = &server.identity,
        .name = d.name[0..d.name_len],
        .cpu_stats = cpu,
        .precpu_stats = self.previous,
        .networks = self.network,
        .blkio_stats = self.block,
        .memory_stats = .{
            .stats = self.cache,
            .usage = @as(u64, sample.memory_kib) * 1024,
            .limit = if (limit == 0) primary.guest_bytes else @min(limit, primary.guest_bytes),
        },
        .pids_stats = .{ .current = sample.pids, .limit = d.limits.pids orelse 0 },
    }, .{ .emit_null_optional_fields = false }, &writer);
    self.complete("200 OK", writer.buffered());
}

test "stats requires explicit non-streaming mode" {
    try std.testing.expectEqual(2, try count("/stats?stream=false"));
    try std.testing.expectEqual(1, try count("/stats?one-shot=true&stream=0"));
    for ([_][]const u8{ "/stats", "/stats?stream=true", "/stats?one-shot=true", "/stats?stream=false&stream=0" }) |path|
        try std.testing.expectError(error.UnsupportedQuery, count(path));
}

test "created and exited stats respond without retaining the client" {
    const t = std.testing;
    const c = @import("c");
    var server = Server{ .listener = -1, .state = .created };
    server.identity = @splat('a');
    server.detached.name[0..4].* = "idle".*;
    server.detached.name_len = 4;
    for ([_]@TypeOf(server.state){ .created, .exited }) |state| {
        server.state = state;
        var pair: [2]i32 = .{ -1, -1 };
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer Server.close(pair[1]);
        defer Server.close(pair[0]);
        const stats = &server.detached.stats;
        try stats.request(&server, pair[0], "/stats?stream=false");
        try t.expectEqual(-1, stats.fd);
        try t.expectEqual(0, stats.pending);
        try t.expectEqual(0, stats.remaining);
        Server.close(pair[0]);
        pair[0] = -1;

        var buffer: [1024]u8 = undefined;
        var len: usize = 0;
        while (len < buffer.len) {
            const bytes = c.read(pair[1], buffer[len..].ptr, buffer.len - len);
            try t.expect(bytes >= 0);
            if (bytes == 0) break;
            len += @intCast(bytes);
        }
        const response = buffer[0..len];
        try t.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK"));
        const body = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.BadResponse;
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            t.allocator,
            response[body + 4 ..],
            .{},
        );
        defer parsed.deinit();
        const fields = parsed.value.object;
        try t.expectEqualStrings(&server.identity, fields.get("id").?.string);
        try t.expectEqualStrings("idle", fields.get("name").?.string);
        try t.expectEqual(0, fields.get("memory_stats").?.object.get("usage").?.integer);
        try t.expectEqual(0, fields.get("pids_stats").?.object.get("current").?.integer);
        try t.expectEqual(0, fields.get("cpu_stats").?.object.get("system_cpu_usage").?.integer);
        try t.expectError(error.UnsupportedQuery, stats.request(&server, -1, "/stats"));
    }
}

test "optional meters only extend a final stats sample once" {
    _ = @import("../guest/meters.zig");
    var server = Server{ .listener = -1 };
    var stats = Stats{ .fd = 1, .remaining = 2 };
    const wire = (Meter{ .kind = .network, .input = 3, .output = 9 }).encode();
    try std.testing.expectError(error.BadGuestFrame, stats.frame(&server, &wire));
    stats.remaining = 1;
    try stats.frame(&server, &wire);
    try std.testing.expectError(error.BadGuestFrame, stats.frame(&server, &wire));
    try std.testing.expectEqual(9, stats.network.?.aggregate.tx_bytes);
    try stats.meter(.{ .kind = .block, .input = 12 });
    try std.testing.expectEqual(12, stats.block.?.io_service_bytes_recursive[0].value);
    try stats.meter(.{ .kind = .cache, .input = 4096 });
    try std.testing.expectEqual(4096, stats.cache.?.inactive_file);
    try std.testing.expectEqual(1, stats.remaining);
}
