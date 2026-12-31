// Engine API v1.52 SystemEvents and Compose v5.8.1 pkg/compose/up.go stopOnFirstExit.
// Replay from before startup to catch even jobs that exit before log attachment.
const std = @import("std");
const c = @import("c");
const client = @import("../client.zig");
const LogSource = @import("stream.zig").LogSource;
const Str = []const u8;
const ExitEvents = @This();

sources: []const LogSource,
mode: Mode = .exit,
succeeded: std.StaticBitSet(@import("wire.zig").slots) = .empty,
line: [8192]u8 = @splat(0),
used: usize = 0,
code: ?u8 = null,
exit_code_from: Str = "",
captured: bool = false,
result: u8 = 0,
fd: i32 = -1,

pub const Mode = enum { none, exit, failure };

// Log EOF alone can precede the die event. Only finish the failure-only
// subscription after the last selected exit is accounted for.
pub fn allSucceeded(self: *const ExitEvents) bool {
    if (self.mode != .failure or self.code != null or self.used != 0) return false;
    for (self.sources, 0..) |source, index| {
        if (!source.abort_selected or source.completed) continue;
        if (!self.succeeded.isSet(index)) return false;
    }
    return true;
}

pub fn open(self: *ExitEvents, path: Str, response: *client.Response, since_ns: u64) !i32 {
    std.debug.assert(self.mode != .none);
    std.debug.assert(self.sources.len <= @import("wire.zig").slots);
    var storage: [192]u8 = undefined;
    const route = try std.fmt.bufPrint(
        &storage,
        "/events?filters=%7B{s}%22type%22%3A%5B%22container%22%5D%7D&since={d}.{d:0>9}",
        .{
            if (self.mode == .failure) "" else "%22event%22%3A%5B%22die%22%5D%2C",
            since_ns / std.time.ns_per_s,
            since_ns % std.time.ns_per_s,
        },
    );
    const fd = try response.open(path, "GET", route, "", 200);
    errdefer _ = c.close(fd);
    try self.feed(response.data[0..response.len]);
    return fd;
}

pub fn read(self: *ExitEvents, fd: i32) !void {
    var buffer: [8192]u8 = undefined;
    const count = c.read(fd, &buffer, buffer.len);
    if (count < 0) return error.ReadFailed;
    if (count == 0) return error.EventStreamClosed;
    try self.feed(buffer[0..@intCast(count)]);
}

pub fn awaitingSource(self: *const ExitEvents) bool {
    if (self.exit_code_from.len == 0 or self.captured) return false;
    for (self.sources) |source| {
        if (!source.abort_selected or source.completed) continue;
        if (std.mem.eql(u8, source.service, self.exit_code_from)) return true;
    }
    return false;
}

pub fn close(self: *ExitEvents) void {
    if (self.fd >= 0) _ = c.close(self.fd);
    self.fd = -1;
}

// A peer can trigger the cascade before the requested service exits. Keep
// the same event subscription through the stop sweep to preserve event order.
pub fn finish(self: *ExitEvents) !void {
    if (self.fd < 0 or !self.awaitingSource()) return;
    var pollfds = [_]std.c.pollfd{.{ .fd = self.fd, .events = std.c.POLL.IN }};
    const deadline = c.clock_gettime_nsec_np(c.CLOCK_MONOTONIC_RAW) + 5 * std.time.ns_per_s;
    while (self.awaitingSource()) {
        const now = c.clock_gettime_nsec_np(c.CLOCK_MONOTONIC_RAW);
        if (now >= deadline) return error.MissingExitEvent;
        const timeout_ms: i32 = @intCast((deadline - now) / std.time.ns_per_ms + 1);
        const ready = std.c.poll(&pollfds, pollfds.len, timeout_ms);
        if (ready == 0) return error.MissingExitEvent;
        if (ready < 0) {
            if (std.c.errno(-1) == .INTR) continue;
            return error.PollFailed;
        }
        try self.read(self.fd);
    }
}

fn feed(self: *ExitEvents, bytes: Str) !void {
    if (self.code != null and !self.awaitingSource()) return;
    for (bytes) |byte| {
        if (byte == '\n') {
            try self.event(self.line[0..self.used]);
            self.used = 0;
            if (self.code != null and !self.awaitingSource()) return;
        } else {
            if (self.used == self.line.len) return error.EventTooLarge;
            self.line[self.used] = byte;
            self.used += 1;
        }
    }
}

fn event(self: *ExitEvents, bytes: Str) !void {
    const Event = struct {
        Type: Str,
        Action: Str,
        Actor: struct { ID: Str, Attributes: struct { exitCode: ?Str = null } = .{} },
    };
    const parsed = try std.json.parseFromSlice(Event, std.heap.page_allocator, bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const value = parsed.value;
    if (!std.mem.eql(u8, value.Type, "container")) return;
    const died = std.mem.eql(u8, value.Action, "die");
    const started = self.mode == .failure and std.mem.eql(u8, value.Action, "start");
    if (!died and !started) return;
    for (self.sources, 0..) |source, index| {
        if (!source.abort_selected) continue;
        if (std.mem.eql(u8, source.id, value.Actor.ID)) {
            // A policy restart makes an earlier successful exit nonterminal.
            if (started) {
                self.succeeded.unset(index);
                return;
            }
            const status = value.Actor.Attributes.exitCode orelse return error.MissingExitCode;
            const code = try std.fmt.parseInt(u8, status, 10);
            if (self.mode == .failure and code == 0) {
                self.succeeded.set(index);
            } else if (self.code == null) {
                self.code = code;
                self.result = code;
            }
            if (!self.captured and std.mem.eql(u8, source.service, self.exit_code_from)) {
                self.captured = true;
                self.result = code;
            }
            return;
        }
    }
}

test "exit events match selected container IDs across read boundaries" {
    const sources = [_]LogSource{.{ .id = "selected", .service = "job", .number = 1 }};
    var events = ExitEvents{ .sources = &sources };
    try events.feed("{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"other\",\"Attributes\":{\"exitCode\":\"99\"}}}\n");
    try events.feed("{\"Type\":\"container\",\"Action\":\"start\"," ++
        "\"Actor\":{\"ID\":\"selected\"}}\n");
    try std.testing.expect(events.code == null);
    try events.feed("{\"Type\":\"container\",\"Action\":\"die\",");
    try std.testing.expect(events.code == null);
    try events.feed("\"Actor\":{\"ID\":\"selected\",\"Attributes\":{\"exitCode\":\"7\"}}}\n");
    try std.testing.expectEqual(@as(?u8, 7), events.code);
    try events.feed("{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"selected\",\"Attributes\":{\"exitCode\":\"0\"}}}\n");
    try std.testing.expectEqual(@as(?u8, 7), events.code);
}

test "failure events ignore zero exits and observe a later failed restart" {
    const t = std.testing;
    const sources = [_]LogSource{
        .{ .id = "job", .service = "job", .number = 1 },
        .{ .id = "peer", .service = "peer", .number = 1 },
        .{ .id = "other", .service = "other", .number = 1, .abort_selected = false },
    };
    var events = ExitEvents{ .sources = &sources, .mode = .failure };
    const zero_job = "{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"job\",\"Attributes\":{\"exitCode\":\"0\"}}}\n";
    try events.feed(zero_job);
    try events.feed(zero_job);
    try t.expect(!events.allSucceeded());
    try events.feed("{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"other\",\"Attributes\":{\"exitCode\":\"99\"}}}\n");
    try t.expect(events.code == null);
    try events.feed("{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"peer\",\"Attributes\":{\"exitCode\":\"0\"}}}\n");
    try t.expect(events.allSucceeded());
    try events.feed("{\"Type\":\"container\",\"Action\":\"start\",\"Actor\":{\"ID\":\"job\"}}\n");
    try t.expect(!events.allSucceeded());
    try events.feed("{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"job\",\"Attributes\":{\"exitCode\":\"7\"}}}\n");
    try t.expectEqual(@as(?u8, 7), events.code);
}

test "named exit status survives peer cascade and first replica wins" {
    const t = std.testing;
    const sources = [_]LogSource{
        .{ .id = "peer", .service = "peer", .number = 1 },
        .{ .id = "job1", .service = "job", .number = 1 },
        .{ .id = "job2", .service = "job", .number = 2 },
    };
    var events = ExitEvents{ .sources = &sources, .exit_code_from = "job" };
    try events.feed("{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"peer\",\"Attributes\":{\"exitCode\":\"7\"}}}\n");
    try t.expectEqual(@as(?u8, 7), events.code);
    try t.expect(events.awaitingSource());
    try events.feed("{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"job2\",\"Attributes\":{\"exitCode\":\"143\"}}}\n" ++
        "{\"Type\":\"container\",\"Action\":\"die\"," ++
        "\"Actor\":{\"ID\":\"job1\",\"Attributes\":{\"exitCode\":\"0\"}}}\n");
    try t.expectEqual(@as(u8, 143), events.result);
    try t.expect(!events.awaitingSource());
}
