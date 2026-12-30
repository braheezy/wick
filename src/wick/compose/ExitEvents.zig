// Engine API v1.52 SystemEvents and Compose v5.8.1 pkg/compose/up.go stopOnFirstExit.
// Replay from before startup to catch even jobs that exit before log attachment.
const std = @import("std");
const c = @import("c");
const client = @import("../client.zig");
const LogSource = @import("stream.zig").LogSource;
const Str = []const u8;
const ExitEvents = @This();

sources: []const LogSource,
line: [8192]u8 = @splat(0),
used: usize = 0,
code: ?u8 = null,

pub fn open(self: *ExitEvents, path: Str, response: *client.Response, since_ns: u64) !i32 {
    var storage: [192]u8 = undefined;
    const route = try std.fmt.bufPrint(
        &storage,
        "/events?filters=%7B%22event%22%3A%5B%22die%22%5D%2C" ++
            "%22type%22%3A%5B%22container%22%5D%7D&since={d}.{d:0>9}",
        .{ since_ns / std.time.ns_per_s, since_ns % std.time.ns_per_s },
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

fn feed(self: *ExitEvents, bytes: Str) !void {
    for (bytes) |byte| {
        if (self.code != null) return;
        if (byte == '\n') {
            try self.event(self.line[0..self.used]);
            self.used = 0;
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
    if (!std.mem.eql(u8, value.Action, "die")) return;
    for (self.sources) |source| {
        if (!source.abort_selected) continue;
        if (std.mem.eql(u8, source.id, value.Actor.ID)) {
            const status = value.Actor.Attributes.exitCode orelse return error.MissingExitCode;
            self.code = try std.fmt.parseInt(u8, status, 10);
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
