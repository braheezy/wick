// Docker Engine API v1.52 ContainerLogs and ContainerAttach stream format.
// The session worker owns the history and all followers. No socket or
// borrowed guest slice escapes to a worker thread.
const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig");
const Logs = @This();
const Str = []const u8;
const capacity = 64 * 1024;
const fragment_max = 4096;
const second = std.time.ns_per_s;
const no_end = std.math.maxInt(u64);

config: @import("../container/LogConfig.zig") = .{},
segment_offset: u64 = 0,
history: ?*History = null,
unavailable: bool = false,
followers: [4]Follower = @splat(.{}),

// Darwin macOS 27.2 SDK time.h. Record host receipt time once per transfer.
fn now() u64 {
    return c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
}

const Options = struct {
    stdout: bool = false,
    stderr: bool = false,
    follow: bool = false,
    wick_retries: bool = false,
    timestamps: bool = false,
    // Wick has no configured logging attributes, so details preserves the log bytes.
    details: bool = false,
    wick_live: bool = false,
    tail: usize = capacity,
    since: u64 = 0,
    until: u64 = no_end,

    fn decimal(text: Str) !u64 {
        if (text.len == 0) return error.InvalidLogOption;
        for (text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidLogOption;
        return std.fmt.parseInt(u64, text, 10) catch error.InvalidLogOption;
    }

    // Docker CLI converts durations and RFC3339 dates to Unix seconds.
    fn instant(value: Str) !u64 {
        var parts = std.mem.splitScalar(u8, value, '.');
        const seconds = try decimal(parts.next().?);
        var ns = try std.math.mul(u64, seconds, second);
        if (parts.next()) |fraction| {
            if (fraction.len > 9 or parts.next() != null) return error.InvalidLogOption;
            var n = try decimal(fraction);
            for (fraction.len..9) |_| n *= 10;
            ns = try std.math.add(u64, ns, n);
        }
        return ns;
    }

    fn boolean(value: Str) !bool {
        if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true")) return true;
        if (std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "false")) return false;
        return error.InvalidLogOption;
    }

    fn parse(path: Str) !Options {
        var options = Options{};
        const at = std.mem.indexOfScalar(u8, path, '?') orelse return error.MissingStream;
        var fields = std.mem.splitScalar(u8, path[at + 1 ..], '&');
        var seen: u16 = 0;
        while (fields.next()) |field| {
            const eq = std.mem.indexOfScalar(u8, field, '=') orelse return error.InvalidLogOption;
            const key = field[0..eq];
            const value = field[eq + 1 ..];
            inline for (@typeInfo(Options).@"struct".field_names, 0..) |name, i| {
                if (std.mem.eql(u8, key, name)) {
                    const bit = @as(u16, 1) << i;
                    if (seen & bit != 0) return error.InvalidLogOption;
                    seen |= bit;
                    @field(options, name) = if (@FieldType(Options, name) == bool)
                        try boolean(value)
                    else if (comptime std.mem.eql(u8, name, "tail"))
                        (if (std.mem.eql(u8, value, "all")) capacity else @min(try decimal(value), capacity))
                    else
                        try instant(value);
                    break;
                }
            } else return error.UnsupportedLogOption;
        }
        if (!options.stdout and !options.stderr) return error.MissingStream;
        return options;
    }
};

const Fragment = struct {
    ns: u64,
    size: u32,
    kind: u8,
};

// Circular data and fragment arrays bound both large writes and tiny
// alternating streams. Only the most recent suffix survives eviction.
const History = struct {
    bytes: [capacity]u8,
    fragments: [fragment_max]Fragment,
    first: usize,
    count: usize,
    head: usize,
    used: usize,

    fn init(self: *History) void {
        self.first = 0;
        self.count = 0;
        self.head = 0;
        self.used = 0;
    }

    fn append(self: *History, kind: u8, bytes: Str, ns: u64) void {
        self.retain(kind, bytes, ns, capacity);
    }

    fn retain(self: *History, kind: u8, bytes: Str, ns: u64, window: usize) void {
        std.debug.assert(window != 0 and window <= capacity);
        const data = bytes[bytes.len -| window..];
        if (data.len == window) self.init();
        while (self.count == fragment_max or self.used + data.len > window) {
            const old = &self.fragments[self.first];
            const drop = if (self.count == fragment_max) old.size else @min(old.size, self.used + data.len - window);
            old.size -= @intCast(drop);
            self.head = (self.head + drop) % capacity;
            self.used -= drop;
            if (old.size == 0) {
                self.first = (self.first + 1) % fragment_max;
                self.count -= 1;
            }
        }
        const start = (self.head + self.used) % capacity;
        const n = @min(capacity - start, data.len);
        @memcpy(self.bytes[start..][0..n], data[0..n]);
        @memcpy(self.bytes[0 .. data.len - n], data[n..]);
        self.fragments[(self.first + self.count) % fragment_max] = .{ .ns = ns, .kind = kind, .size = @intCast(data.len) };
        self.count += 1;
        self.used += data.len;
    }

    fn walk(self: *const History, view: *View, output: ?*Output) !void {
        var offset = self.head;
        for (0..self.count) |i| {
            const f = self.fragments[(self.first + i) % fragment_max];
            const n = @min(capacity - offset, f.size);
            try view.consume(f.kind, self.bytes[offset..][0..n], f.ns, output);
            if (n < f.size) try view.consume(f.kind, self.bytes[0 .. f.size - n], f.ns, output);
            offset = (offset + f.size) % capacity;
        }
    }
};

pub const parseInstant = Options.instant;
pub const stamp = @import("timestamp.zig").stamp;

// Batch small lines. Never wait for a log reader on the lifecycle worker.
const Output = struct {
    fd: i32,
    tty: bool,
    buf: [16384]u8 = undefined,
    used: usize = 0,
    fn flush(self: *Output) !void {
        if (self.used != 0) try Server.send(self.fd, self.buf[0..self.used]);
        self.used = 0;
    }
    fn put(self: *Output, data: Str) !void {
        if (self.used + data.len > self.buf.len) try self.flush();
        if (data.len >= self.buf.len) return Server.send(self.fd, data);
        @memcpy(self.buf[self.used..][0..data.len], data);
        self.used += data.len;
    }
    fn emit(self: *Output, kind: u8, prefix: Str, data: Str) !void {
        if (!self.tty) {
            var header: [8]u8 = @splat(0);
            header[0] = if (kind == 'O') 1 else 2;
            std.mem.writeInt(u32, header[4..8], @intCast(prefix.len + data.len), .big);
            try self.put(&header);
        }
        try self.put(prefix);
        try self.put(data);
    }
};

// A console packet can end anywhere, including mid-UTF-8. Keep the two
// line cursors independent across packet boundaries and interleaving.
const View = struct {
    options: Options,
    partial: [2]bool = .{ false, false },
    include: [2]bool = .{ false, false },
    lines: usize = 0,
    skip: usize = 0,

    fn consume(self: *View, kind: u8, bytes: Str, ns: u64, output: ?*Output) !void {
        const opt = self.options;
        if (if (kind == 'O') !opt.stdout else !opt.stderr) return;
        // No line scanning or timestamp formatting on plain replay and
        // unfiltered followers. One wire frame per contiguous input span.
        if (output != null and self.skip == 0 and !opt.timestamps and opt.since == 0 and opt.until == no_end)
            return output.?.emit(kind, "", bytes);
        const index: usize = @intFromBool(kind == 'E');
        var rest = bytes;
        while (rest.len != 0) {
            const start = !self.partial[index];
            if (start) {
                self.lines += 1;
                self.include[index] = self.lines > self.skip and ns >= opt.since and ns < opt.until;
            }
            const newline = std.mem.indexOfScalar(u8, rest, '\n');
            const end = if (newline) |at| at + 1 else rest.len;
            self.partial[index] = newline == null;
            if (output) |out| {
                if (self.include[index]) {
                    var buf: [31]u8 = undefined;
                    const prefix = if (start and opt.timestamps) stamp(ns, &buf) else "";
                    try out.emit(kind, prefix, rest[0..end]);
                }
            }
            rest = rest[end..];
        }
    }
};

const Follower = struct {
    fd: i32 = -1,
    tty: bool = false,
    view: View = .{ .options = .{} },

    fn close(self: *Follower) void {
        Server.close(self.fd);
        self.fd = -1;
    }

    fn push(self: *Follower, kind: u8, data: Str, ns: u64) !void {
        if (ns >= self.view.options.until) return self.close();
        var out = Output{ .fd = self.fd, .tty = self.tty };
        try self.view.consume(kind, data, ns, &out);
        try out.flush();
    }
};

pub fn retains(self: *const Logs, fd: i32) bool {
    for (&self.followers) |*f| if (f.fd == fd) return true;
    return false;
}

// Wick pool v1 native foreground clients subscribe once per container.
// Docker Compose re-subscribes on each start instead.
pub fn retry(self: *Logs) void {
    for (&self.followers) |*f| {
        if (f.fd >= 0 and !f.view.options.wick_retries) f.close();
    }
}

pub fn finish(self: *Logs) void {
    for (&self.followers) |*f| if (f.fd >= 0) f.close();
}

pub fn clear(self: *Logs) void {
    self.finish();
    if (self.history) |history| std.heap.page_allocator.destroy(history);
    self.history = null;
    self.segment_offset = 0;
    self.unavailable = false;
}

pub fn append(self: *Logs, kind: u8, data: Str) void {
    std.debug.assert(data.len > 0 and (kind == 'O' or kind == 'E'));
    const ns = now();
    if (self.config.driver != .none and self.history == null and !self.unavailable) {
        if (std.heap.page_allocator.create(History)) |h| {
            h.init();
            self.history = h;
        } else |_| {
            // An allocation failure must not abort guest acknowledgement
            // or return a misleading empty snapshot.
            self.unavailable = true;
        }
    }
    if (self.history) |h| {
        const window = self.config.window(&self.segment_offset, data.len, capacity);
        h.retain(kind, data, ns, window);
    }
    for (&self.followers) |*f| {
        if (f.fd < 0) continue;
        f.push(kind, data, ns) catch f.close();
    }
}

pub fn request(self: *Logs, server: *Server, fd: i32, path: Str) !void {
    var opt = try Options.parse(path);
    // Compose up uses a live-only subscription for driver none. Direct
    // attach is independent of this history API and still receives output.
    if (self.config.driver == .none and !(opt.wick_live and opt.follow))
        return Server.respond(fd, "501 Not Implemented", "{\"message\":\"configured logging driver does not support reading\"}");
    if (self.unavailable and opt.tail != 0)
        return Server.respond(fd, "503 Service Unavailable", "{\"message\":\"log history unavailable\"}");
    const tty = server.detached.tty;
    if (tty) opt.stdout = true;
    const live = opt.follow and server.state == .running and opt.until > now();
    if (live and !admit(server)) return Server.respond(fd, "503 Service Unavailable", "{\"message\":\"log follower capacity reached\"}");
    const follower = if (live) for (&self.followers) |*f| {
        if (f.fd < 0) break f;
    } else return Server.respond(fd, "409 Conflict", "{\"message\":\"too many log followers\"}") else null;
    var view = View{ .options = opt };
    var out = Output{ .fd = fd, .tty = tty };
    if (self.history) |h| {
        if (opt.tail < h.used and opt.tail != 0) {
            var count = View{ .options = opt };
            try h.walk(&count, null);
            view.skip = count.lines -| opt.tail;
        }
    }
    // Darwin macOS 27.2 sys/socket.h. Include framing and timestamp
    // expansion in the maximum snapshot queued to a local reader.
    const history_bytes = if (self.history) |h| h.used else 0;
    const overhead: usize = if (opt.timestamps) 40 else 9;
    const replay_size = if (opt.tail == 0) 0 else history_bytes * overhead;
    const reserve: usize = if (live) 2 * @import("../transport/stream_wire.zig").capacity else 0;
    const size: c_int = @intCast(replay_size + reserve + 512);
    if (size > 8192 and c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDBUF, &size, @sizeOf(c_int)) != 0) return error.SocketOptionFailed;
    try Server.send(fd, if (tty) "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/vnd.docker.raw-stream\r\n\r\n" else "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/vnd.docker.multiplexed-stream\r\n\r\n");
    if (self.history) |h| {
        if (opt.tail != 0) try h.walk(&view, &out);
        try out.flush();
    }
    if (follower) |f| {
        f.* = .{ .fd = fd, .tty = tty, .view = view };
        if (server.pool) |pool| pool.log_slots.set(server.index);
    }
}

pub fn active(self: *const Logs) bool {
    for (&self.followers) |*f| if (f.fd >= 0) return true;
    return false;
}

pub fn timeout(self: *Logs) i32 {
    var end: u64 = no_end;
    for (&self.followers) |*f| {
        if (f.fd < 0 or f.view.options.until == no_end) continue;
        if (f.view.options.until <= now()) f.close() else end = @min(end, f.view.options.until);
    }
    if (end == no_end) return -1;
    return @intCast(@min(std.math.maxInt(i32), std.math.divCeil(u64, end -| now(), std.time.ns_per_ms) catch unreachable));
}

// A cancelled follower on a silent service must not exhaust admission.
// Reclaim disconnected clients on demand without polling idle containers.
fn reclaim(self: *Logs) usize {
    var count: usize = 0;
    for (&self.followers) |*f| {
        if (f.fd < 0) continue;
        var byte: u8 = undefined;
        const n = c.recv(f.fd, &byte, 1, c.MSG_PEEK | c.MSG_DONTWAIT);
        if (n == 0 or (n < 0 and std.c._errno().* != c.EAGAIN and std.c._errno().* != c.EINTR)) {
            f.close();
        } else count += 1;
    }
    return count;
}

fn admit(server: *Server) bool {
    const pool = server.pool orelse {
        _ = server.detached.logs.reclaim();
        return true;
    };
    var count: usize = 0;
    var it = pool.log_slots.iterator(.{});
    while (it.next()) |i| count += pool.records[i].detached.logs.reclaim();
    return count < 32;
}

test "log query accepts Docker timestamps and rejects malformed or repeated selections" {
    const t = std.testing;
    const q = try Options.parse("/logs?stdout=true&stderr=0&timestamps=1&follow=true&since=1.123&until=3.000000001&tail=0");
    try t.expect(q.stdout and !q.stderr and q.timestamps and q.follow);
    try t.expectEqual(1123000000, q.since);
    try t.expectEqual(3000000001, q.until);
    try t.expectEqual(0, q.tail);
    try t.expect((try Options.parse("/logs?stdout=1&details=1")).details);
    try t.expect(!(try Options.parse("/logs?stdout=1&details=false")).details);
    try t.expectError(error.MissingStream, Options.parse("/logs?stderr=false"));
    inline for (.{ "tail=-1", "tail=1_0", "since=1.", "until=.2", "until=2.1234567890", "until=1.1.1", "follow=2", "stdout=1", "details=" }) |bad| {
        try t.expectError(error.InvalidLogOption, Options.parse("/logs?stdout=1&" ++ bad));
    }
    try t.expectError(error.Overflow, Options.parse("/logs?stdout=1&until=18446744073709551615"));
    try t.expectError(error.UnsupportedLogOption, Options.parse("/logs?stderr=1&other=true"));
}

test "fragmented lines preserve stream boundaries and original times" {
    const t = std.testing;
    var h: History = undefined;
    h.init();
    h.append('O', "a", 1);
    h.append('E', "err\n", 2);
    h.append('O', "b\n\nlast", 3);
    h.append('O', "!", 4);
    var count = View{ .options = .{ .stdout = true, .stderr = true } };
    try h.walk(&count, null);
    try t.expectEqual(4, count.lines);
    var view = View{ .options = .{ .stdout = true, .timestamps = true, .until = 4 } };
    var output = Output{ .fd = -1, .tty = true };
    try h.walk(&view, &output);
    try t.expectEqualStrings("1970-01-01T00:00:00.000000001Z ab\n1970-01-01T00:00:00.000000003Z \n1970-01-01T00:00:00.000000003Z last!", output.buf[0..output.used]);
    output.used = 0;
    view = .{ .options = .{ .stdout = true, .stderr = true, .since = 2 }, .skip = 1 };
    try h.walk(&view, &output);
    try t.expectEqualStrings("err\n\nlast!", output.buf[0..output.used]);
    output.tty = false;
    for ([_]bool{ false, true }) |details| {
        output.used = 0;
        view = .{ .options = .{ .stderr = true, .details = details } };
        try h.walk(&view, &output);
        try t.expectEqualStrings(
            "\x02\x00\x00\x00\x00\x00\x00\x04err\n",
            output.buf[0..output.used],
        );
    }
}

test "log ring evicts by both bytes and fragment count" {
    const t = std.testing;
    var h: History = undefined;
    h.init();
    const block: [capacity + 1]u8 = @splat('a');
    h.append('O', &block, 1);
    h.append('E', "b\n", 2);
    try t.expectEqual(capacity, h.used);
    try t.expectEqual(2, h.head);
    try t.expectEqual(capacity - 2, h.fragments[h.first].size);
    var view = View{ .options = .{ .stderr = true } };
    var output = Output{ .fd = -1, .tty = true };
    try h.walk(&view, &output);
    try t.expectEqualStrings("b\n", output.buf[0..output.used]);
    for (0..fragment_max) |i| h.append('O', "x", i);
    try t.expectEqual(fragment_max, h.count);
    try t.expectEqual(fragment_max, h.used);
    h.append('O', "z", fragment_max);
    try t.expectEqual(1, h.fragments[h.first].ns);
}

test "disabled logging allocates nothing and rotation evicts complete segments" {
    const t = std.testing;
    var logs = Logs{ .config = .{ .driver = .none } };
    defer logs.clear();
    logs.append('O', "private");
    try t.expect(logs.history == null);
    const options = try std.json.parseFromSlice(std.json.Value, t.allocator,
        \\{"mode":"blocking","compress":"false","max-size":"3","max-file":"2"}
    , .{});
    defer options.deinit();
    logs.config = try @import("../container/LogConfig.zig").parse(.{ .Type = "local", .Config = options.value });
    logs.append('O', "abcdef");
    try t.expectEqual(6, logs.history.?.used);
    logs.append('E', "g");
    try t.expectEqual(4, logs.history.?.used);
    var view = View{ .options = .{ .stdout = true, .stderr = true } };
    var output = Output{ .fd = -1, .tty = true };
    try logs.history.?.walk(&view, &output);
    try t.expectEqualStrings("defg", output.buf[0..output.used]);
    logs.append('O', "1234567890");
    try t.expectEqual(5, logs.history.?.used);
    logs.clear();
    try t.expectEqual(0, logs.segment_offset);
}

test "disabled logging rejects history reads and permits live output without replay" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running };
    server.detached.tty = true;
    const logs = &server.detached.logs;
    defer logs.clear();
    logs.config.driver = .none;
    logs.append('O', "previous");
    for ([_]bool{ false, true }) |live| {
        var pair: [2]i32 = @splat(-1);
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer Server.close(pair[1]);
        defer if (!logs.retains(pair[0])) Server.close(pair[0]);
        const path = if (live) "/logs?stdout=1&follow=1&wick_live=1" else "/logs?stdout=1&follow=1";
        try logs.request(&server, pair[0], path);
        try t.expectEqual(live, logs.retains(pair[0]));
        logs.append('O', "current");
        var buf: [1024]u8 = @splat(0);
        var used: usize = 0;
        while (used < buf.len) {
            const n = c.recv(pair[1], buf[used..].ptr, buf.len - used, c.MSG_DONTWAIT);
            if (n <= 0) break;
            used += @intCast(n);
        }
        const response = buf[0..used];
        try t.expect(std.mem.startsWith(u8, response, if (live) "HTTP/1.1 200" else "HTTP/1.1 501"));
        try t.expectEqual(live, std.mem.endsWith(u8, response, "current"));
        try t.expect(std.mem.find(u8, response, "previous") == null);
        try t.expect(logs.history == null);
    }
}
