// Docker CLI v29.10.2 cli/command/system/events.go. Stream one bounded event at a time.
const std = @import("std");
const c = @import("c");
const u = @import("util.zig");
const client = @import("../client.zig");
const Str = u.Str;

const Decoder = struct {
    line: [8192]u8 = @splat(0),
    used: usize = 0,
    template: ?Str,

    fn feed(self: *Decoder, bytes: Str) !void {
        for (bytes) |byte| {
            if (byte == '\n') {
                try self.render(self.line[0..self.used]);
                self.used = 0;
            } else {
                if (self.used == self.line.len) return error.EventTooLarge;
                self.line[self.used] = byte;
                self.used += 1;
            }
        }
    }

    fn render(self: *Decoder, bytes: Str) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var event = try u.parse(a, bytes);
        if (event != .object) return error.InvalidEvent;
        // v1.52 Message omits the deprecated pre-Actor compatibility fields.
        for ([_]Str{ "status", "id", "from" }) |key| {
            _ = event.object.orderedRemove(key);
        }
        if (self.template) |pattern| {
            if (u.is(pattern, "json", "{{json .}}")) return u.line(a, try u.json(a, event));
            for ([_]Str{ "time", "timeNano", "scope" }, [_]Str{ "Time", "TimeNano", "Scope" }) |key, alias| {
                if (u.get(event, key)) |value| try u.put(a, &event, alias, value);
            }
            var out: std.Io.Writer.Allocating = .init(a);
            try @import("inspect.zig").render(&out.writer, event, pattern);
            return u.line(a, out.written());
        }
        const actor = u.get(event, "Actor") orelse return error.InvalidEvent;
        const id = try u.field(actor, "ID");
        const stamp = u.get(event, "timeNano") orelse return error.InvalidEvent;
        if (stamp != .integer or stamp.integer < 0) return error.InvalidEvent;
        const seconds: c.time_t = @divFloor(stamp.integer, std.time.ns_per_s);
        var tm: c.struct_tm = std.mem.zeroes(c.struct_tm);
        if (c.localtime_r(&seconds, &tm) == null) return error.InvalidEvent;
        var date: [32]u8 = @splat(0);
        const size = c.strftime(&date, date.len, "%Y-%m-%dT%H:%M:%S", &tm);
        if (size == 0) return error.InvalidEvent;
        var zone: [8]u8 = @splat(0);
        if (c.strftime(&zone, zone.len, "%z", &tm) != 5) return error.InvalidEvent;
        const offset: Str = if (u.eq(u8, zone[0..5], "+0000"))
            "Z"
        else
            try u.fmt(a, "{s}:{s}", .{ zone[0..3], zone[3..5] });
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.print("{s}.{d:0>9}{s} {s} {s} {s}", .{
            date[0..size],                @as(u64, @intCast(@mod(stamp.integer, std.time.ns_per_s))),
            offset,                       try u.field(event, "Type"),
            try u.field(event, "Action"), id,
        });
        if (u.get(actor, "Attributes")) |attrs| {
            const map = try u.map(attrs);
            const keys = try a.dupe(Str, map.keys());
            std.mem.sort(Str, keys, {}, lessThan);
            for (keys, 0..) |key, index| {
                try out.writer.print("{s}{s}={s}", .{
                    if (index == 0) " (" else ", ", key, try u.str(map.get(key).?),
                });
            }
            if (keys.len != 0) try out.writer.writeByte(')');
        }
        try u.line(a, out.written());
    }
};

fn lessThan(_: void, left: Str, right: Str) bool {
    return std.mem.order(u8, left, right) == .lt;
}

pub fn stream(path: Str, route: Str, response: *client.Response, template: ?Str) !void {
    response.receive_timeout_s = 0;
    const fd = try response.open(path, "GET", route, "", 200);
    defer _ = c.close(fd);
    var decoder = Decoder{ .template = if (template) |pattern|
        if (pattern.len == 0) null else pattern
    else
        null };
    try decoder.feed(response.data[0..response.len]);
    var buffer: [8192]u8 = @splat(0);
    while (true) {
        const size = c.read(fd, &buffer, buffer.len);
        if (size < 0) {
            if (std.c.errno(-1) == .INTR) continue;
            return error.ReadFailed;
        }
        if (size == 0) {
            if (decoder.used != 0) return error.TruncatedEvent;
            return;
        }
        try decoder.feed(buffer[0..@intCast(size)]);
    }
}
