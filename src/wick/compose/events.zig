// Docker Compose v5.8.1 cmd/compose/events.go, internal/inspect/events.go.
// Engine API v1.52 SystemEvents, bounded by HealthEvents.Event.init.
const std = @import("std");
const c = @import("c");
const Engine = @import("execute.zig").Engine;
const Options = @import("commands.zig").Options;
const Str = []const u8;
const Map = std.json.ObjectMap;
const Writer = std.Io.Writer;
const second = std.time.ns_per_s;
const prefix = "com.docker.compose.";

fn appendTime(out: *Writer, key: Str, ns: u64) !void {
    try out.print("&{s}={d}.{d:0>9}", .{ key, ns / second, ns % second });
}

pub fn stream(arena: std.mem.Allocator, engine: *Engine, project: Map, targets: Map, options: Options, out: *Writer) !void {
    const name = project.get("name").?.string;
    const predicate = try std.fmt.allocPrint(arena, prefix ++ "project={s}", .{name});
    const filter = try std.json.Stringify.valueAlloc(arena, .{ .label = &.{predicate} }, .{});
    var route: std.Io.Writer.Allocating = .init(arena);
    try route.writer.print("/events?filters={s}", .{try @import("../runtime/util.zig").encode(arena, filter)});
    if (options.since_ns) |ns| try appendTime(&route.writer, "since", ns);
    var deadline = options.until_ns;
    if (deadline) |ns| {
        if (ns <= c.clock_gettime_nsec_np(c.CLOCK_REALTIME)) {
            try appendTime(&route.writer, "until", ns);
            deadline = null;
        }
    }
    const response = &engine.response;
    const fd = try response.open(engine.path, "GET", route.written(), "", 200);
    defer _ = c.close(fd);
    var reader = Reader{
        .project = name,
        .services = targets,
        .json = options.format == .json,
        .since = options.since_ns,
        .until = options.until_ns,
        .out = out,
    };
    try reader.feed(response.data[0..response.len]);
    var pollfds = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN }};
    while (true) {
        var timeout: i32 = -1;
        if (deadline) |ns| {
            const now = c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
            if (now >= ns) return;
            timeout = @intCast(@min(60000, (ns - now) / std.time.ns_per_ms + 1));
        }
        const ready = std.c.poll(&pollfds, 1, timeout);
        if (ready == 0) continue;
        if (ready < 0) {
            if (std.c.errno(-1) == .INTR) continue;
            return error.PollFailed;
        }
        var buf: [8192]u8 = undefined;
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try reader.feed(buf[0..@intCast(n)]);
    }
    if (reader.used != 0) return error.TruncatedEvent;
}

const Reader = struct {
    project: Str,
    services: Map,
    json: bool,
    since: ?u64,
    until: ?u64,
    out: *Writer,
    line: [@import("../container/labels.zig").event_max]u8 = @splat(0),
    used: usize = 0,

    fn feed(self: *Reader, bytes: Str) !void {
        for (bytes) |b| {
            if (b == '\n') {
                try self.render(self.line[0..self.used]);
                self.used = 0;
                continue;
            }
            if (self.used == self.line.len) return error.EventTooLarge;
            self.line[self.used] = b;
            self.used += 1;
        }
    }

    fn render(self: *Reader, line: Str) !void {
        const Event = struct {
            Type: Str,
            Action: Str,
            Actor: struct { ID: Str, Attributes: std.json.Value },
            time: u64 = 0,
            timeNano: u64 = 0,
        };
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const event = try std.json.parseFromSliceLeaky(Event, a, line, .{ .ignore_unknown_fields = true });
        if (!std.mem.eql(u8, event.Type, "container")) return;
        const ns = if (event.timeNano != 0) event.timeNano else try std.math.mul(u64, event.time, second);
        if (self.since) |start| if (ns < start) return;
        if (self.until) |end| if (ns > end) return;
        if (event.Actor.Attributes != .object) return error.InvalidEvent;
        const labels = event.Actor.Attributes.object;
        const project = labels.get(prefix ++ "project") orelse return;
        if (project != .string or !std.mem.eql(u8, self.project, project.string)) return;
        if (labels.get(prefix ++ "oneoff")) |flag| {
            if (flag == .string and std.mem.eql(u8, flag.string, "True")) return;
        }
        const service = labels.get(prefix ++ "service") orelse return;
        if (service != .string or (self.services.count() != 0 and !self.services.contains(service.string))) return;
        @import("model.zig").validateServiceName(service.string) catch return;
        var attributes: Map = .empty;
        for (labels.keys(), labels.values()) |key, value| {
            if (std.mem.startsWith(u8, key, prefix)) continue;
            if (value != .string) return error.InvalidEvent;
            try attributes.put(a, key, value);
        }
        var buf: [31]u8 = undefined;
        const stamp = @import("../engine/timestamp.zig").stamp(ns, &buf);
        if (self.json) {
            var end = std.mem.trimEnd(u8, stamp[0..29], "0").len;
            if (end == 20) end -= 1;
            buf[end] = 'Z';
            try std.json.Stringify.value(.{
                .action = event.Action,
                .attributes = std.json.Value{ .object = attributes },
                .id = event.Actor.ID,
                .service = service.string,
                .time = buf[0 .. end + 1],
                .type = event.Type,
            }, .{}, self.out);
        } else {
            buf[10] = ' ';
            try self.out.print("{s} container {s} {s} (", .{ buf[0..26], event.Action, event.Actor.ID });
            for (attributes.keys(), attributes.values(), 0..) |key, value, i| {
                if (i != 0) try self.out.writeAll(", ");
                try self.out.print("{s}={s}", .{ key, value.string });
            }
            try self.out.writeByte(')');
        }
        try self.out.writeByte('\n');
        try self.out.flush();
    }
};
