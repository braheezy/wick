// One command per CLI process. The main thread starts the session before
// spawning workers and joins all producers before closing it. Only the
// renderer retains event data, copied into fixed-size rows under the lock.
const std = @import("std");
const c = @import("c");
const terminal = @import("terminal.zig");
const write = @import("../client.zig").writeAll;
const Str = []const u8;
pub const Event = terminal.Event;
pub const Phase = terminal.Phase;
pub const Mode = enum { auto, plain, quiet, json, layers };
const Color = @import("../cli/help.zig").Color;
extern "c" fn isatty(fd: c_int) c_int;
var mode: Mode = .auto;
var title: Str = "";
var display: ?terminal = null;
var thread: ?std.Thread = null;
var mutex: std.c.pthread_mutex_t = .{};
var stopping = false;
var last_ms: u64 = 0;
var broken = false;
var color = false;
var links = false;

fn lock() void {
    if (std.c.pthread_mutex_lock(&mutex) != .SUCCESS) unreachable;
}
fn unlock() void {
    if (std.c.pthread_mutex_unlock(&mutex) != .SUCCESS) unreachable;
}
// Darwin SDK time.h. Use the monotonic clock for durations.
pub fn now() u64 {
    return c.clock_gettime_nsec_np(c.CLOCK_MONOTONIC) / std.time.ns_per_ms;
}
pub fn begin(request: Mode, project: Str, env: std.process.Environ, colors: Color) void {
    std.debug.assert(thread == null);
    mode = request;
    title = project;
    broken = false;
    stopping = false;
    color = false;
    links = false;
    if (request != .auto and request != .layers) return;
    mode = .auto;
    if (isatty(1) != 1 or std.mem.eql(u8, env.getPosix("TERM") orelse "", "dumb")) {
        mode = if (request == .layers) .layers else .plain;
        return;
    }
    color = colors == .always or (colors == .auto and env.getPosix("NO_COLOR") == null);
    links = color and supportsLinks(env);
    last_ms = 0;
    display = .{ .expanded = request == .layers, .project = project, .color = color, .start = now() };
    thread = std.Thread.spawn(.{}, tick, .{}) catch null;
}

fn tick() void {
    while (true) {
        var empty: [0]std.c.pollfd = .{};
        _ = std.c.poll(&empty, 0, 100);
        lock();
        defer unlock();
        if (stopping) return;
        draw(now(), false);
    }
}

fn draw(ms: u64, final: bool) void {
    if (broken) return;
    if (display) |*view| {
        if (!final and ms -| last_ms < 90) return;
        last_ms = ms;
        // SAFETY: Only the prefix produced by the fixed writer reaches stdout.
        var buf: [65536]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        view.frame(&out, @import("../runtime/terminal.zig").size(), ms, final) catch {
            broken = true;
            return;
        };
        write(1, out.buffered()) catch {
            broken = true;
        };
    }
}

pub fn finish() void {
    if (thread) |worker| {
        lock();
        stopping = true;
        unlock();
        worker.join();
        thread = null;
    }
    draw(now(), true);
    display = null;
}
pub fn check() !void {
    if (broken) return error.WriteFailed;
}
pub fn rich() bool {
    return display != null or mode == .json or mode == .layers;
}
pub fn json() bool {
    return mode == .json;
}

pub const LogStyle = enum { plain, aligned, colored };

// A log follower can outlive the progress renderer or run without one.
// Select once per destination so a redirected stream stays script-friendly.
pub fn logStyles(request: Mode, env: std.process.Environ, colors: Color) [2]LogStyle {
    var styles: [2]LogStyle = @splat(.plain);
    if (request != .auto and request != .layers) return styles;
    if (std.mem.eql(u8, env.getPosix("TERM") orelse "", "dumb")) return styles;
    for (&styles, 1..) |*style, fd| {
        if (isatty(@intCast(fd)) != 1) continue;
        style.* = if (colors == .never or (colors == .auto and env.getPosix("NO_COLOR") != null)) .aligned else .colored;
    }
    return styles;
}

pub fn prefix(a: std.mem.Allocator, service: Str, replica: u16, width: usize, style: LogStyle) !Str {
    if (style == .plain) return std.fmt.allocPrint(a, "{s}-{d} | ", .{ service, replica });
    var buf: [64]u8 = undefined;
    const label = try std.fmt.bufPrint(&buf, "{s}-{d}", .{ service, replica });
    const pad: [64]u8 = @splat(32);
    const colored = style == .colored;
    return std.fmt.allocPrint(a, "{s}{s}{s} │ {s}", .{ if (colored) terminal.tint(service) else "", label, pad[0..@min(pad.len, width -| label.len)], if (colored) "\x1b[0m" else "" });
}

fn line(e: Event, out: *std.Io.Writer) !void {
    if (mode == .json) {
        try std.json.Stringify.value(e, .{}, out);
        return out.writeByte('\n');
    }
    if (mode == .layers and e.build != null) {
        const b = e.build.?;
        try out.print("build {s} ", .{e.name});
        try b.writeStep(out);
        return out.print("  {f}\n", .{b});
    }
    if (mode == .layers and e.resource())
        return out.print("{s} {s} {s}\n", .{ e.action, e.name, e.detail });
    if (mode == .layers and e.phase == .progress and e.probe != null)
        return out.print("{s}-{d} Retrying - {f}\n", .{ e.name, e.replica, e.probe.? });
    if (mode == .layers and std.mem.eql(u8, e.action, "extract"))
        return out.print("{s}-{d} Extracting {d}/{d} B\n", .{ e.name, e.replica, e.current, e.total });
    if (mode == .layers and e.layer.len != 0) {
        try out.print("{s} {s} {s}", .{ e.name, e.layer, e.detail });
        if (e.total > 0) try out.print(" {d}/{d} B", .{ e.current, e.total });
        if (e.transfer) |sample| {
            try out.print("  layer {d}/{d}", .{ sample.layer, sample.layers });
            if (sample.total > 0) try out.print("  image {d}/{d} B", .{ sample.downloaded, sample.total });
        }
        return out.writeByte('\n');
    }
    if (std.mem.eql(u8, e.action, "engine") or std.mem.eql(u8, e.action, "ready") or std.mem.eql(u8, e.action, "cache")) return;
    if (std.mem.eql(u8, e.action, "image")) {
        if (e.phase == .completed) try out.print("Pulled {s}\n", .{e.name});
        return;
    }
    if (e.phase != .started) return;
    try out.print("{s} {s}", .{ e.action, e.name });
    if (e.replica != 1) try out.print("[{d}]", .{e.replica});
    try out.writeByte('\n');
}

pub fn emit(e: Event) void {
    if (mode == .quiet or (mode == .auto and display == null)) return;
    lock();
    defer unlock();
    if (broken) return;
    if (display) |*view| {
        const ms = now();
        view.update(e, ms);
        draw(ms, false);
    } else {
        var buf: [4096]u8 = @splat(0);
        var out = std.Io.Writer.fixed(&buf);
        line(e, &out) catch {
            broken = true;
            return;
        };
        write(1, out.buffered()) catch {
            broken = true;
        };
    }
}

pub const Task = struct {
    event: Event,
    pub fn done(self: Task) void {
        var e = self.event;
        e.phase = .completed;
        emit(e);
    }
    pub fn fail(self: Task, err: anyerror) void {
        var e = self.event;
        e.phase = .failed;
        e.detail = @errorName(err);
        if (!json() and display == null and (std.mem.eql(u8, e.action, "healthy") or std.mem.eql(u8, e.action, "ready"))) {
            if (e.probe) |sample| {
                std.log.err("{s}[{d}] not ready - {f}", .{ e.name, e.replica, sample });
            } else std.log.err("{s}[{d}] not ready", .{ e.name, e.replica });
            if (e.retained) std.debug.print("See wick compose logs {s}\n", .{e.name});
        }
        emit(e);
    }
};
pub fn start(action: Str, name: Str, replica: u16) Task {
    return beginTask(.{ .action = action, .name = name, .replica = replica });
}
pub fn beginTask(e: Event) Task {
    emit(e);
    return .{ .event = e };
}

pub fn restart() void {
    if (mode != .auto or title.len == 0) return;
    display = .{ .project = title, .color = color, .start = now() };
    last_ms = 0;
    stopping = false;
    thread = std.Thread.spawn(.{}, tick, .{}) catch null;
}

// OSC 8, xterm.js 5.5.0 src/common/InputHandler.ts setHyperlink.
// Terminate both OSC sequences with ECMA-48 ST (ESC backslash).
// Only opt in for recognized terminals. Multiplexers may strip OSC sequences.
fn supportsLinks(env: std.process.Environ) bool {
    if (env.getPosix("TMUX") != null or env.getPosix("STY") != null) return false;
    const program = env.getPosix("TERM_PROGRAM") orelse "";
    for ([_]Str{ "iTerm.app", "WezTerm", "ghostty", "vscode", "WarpTerminal" }) |name| {
        if (std.mem.eql(u8, program, name)) return true;
    }
    return env.getPosix("KITTY_WINDOW_ID") != null or env.getPosix("WT_SESSION") != null;
}

fn endpointLine(buf: []u8, url: Str, service: Str, number: u16, link: bool) !Str {
    if (link) return std.fmt.bufPrint(buf, "  → \x1b]8;;{s}\x1b\\{s}\x1b]8;;\x1b\\  {s}-{d}\n", .{ url, url, service, number });
    return std.fmt.bufPrint(buf, "  → {s}  {s}-{d}\n", .{ url, service, number });
}

pub fn endpoint(service: Str, number: u16, host: u16, guest: u16, protocol: @import("../network/publish.zig").Protocol) !void {
    var buf: [256]u8 = @splat(0);
    const scheme: Str = if (protocol == .udp) "" else switch (guest) {
        80, 8080 => "http://",
        443 => "https://",
        else => "",
    };
    const url = try std.fmt.bufPrint(&buf, "{s}127.0.0.1:{d}{s}", .{ scheme, host, if (protocol == .udp) @as(Str, "/udp") else "" });
    if (json()) {
        emit(.{ .action = "endpoint", .name = service, .replica = number, .phase = .completed, .detail = url });
    } else {
        var line_buf: [384]u8 = @splat(0);
        try write(1, try endpointLine(&line_buf, url, service, number, links and scheme.len != 0));
    }
}

// Container stream frames can split UTF-8 or contain binary output.
// Keep chunks lossless and bounded even on arbitrarily long lines.
pub fn log(service: Str, replica: u16, fd: u8, data: Str) !void {
    var rest = data;
    while (rest.len > 0) {
        const n = @min(rest.len, 1536);
        var buf: [2048]u8 = @splat(0);
        emit(.{ .action = if (fd == 1) "stdout" else "stderr", .name = service, .replica = replica, .phase = .progress, .detail = std.base64.standard.Encoder.encode(&buf, rest[0..n]) });
        try check();
        rest = rest[n..];
    }
}

pub fn inactive(service: Str, number: u16, state: Str) !void {
    if (json()) return emit(.{ .action = "state", .name = service, .replica = number, .phase = .completed, .detail = state });
    var buf: [384]u8 = undefined;
    try write(1, try std.fmt.bufPrint(&buf, "  · {s}-{d}  {s}\n", .{ service, number, state }));
}

pub fn running(count: usize, kept: usize, resumed: usize, restarting: usize, exited: usize) void {
    lock();
    defer unlock();
    if (display) |*view| {
        view.running = count;
        view.restarting = restarting;
        view.exited = exited;
        view.kept = kept;
        view.resumed = resumed;
    }
}

// Keep durable BuildKit diagnostics above the ephemeral frame.
pub fn diagnostic(fd: i32, bytes: Str) !void {
    lock();
    defer unlock();
    if (display) |*view| {
        var buf: [64]u8 = @splat(0);
        var out = std.Io.Writer.fixed(&buf);
        try view.clear(&out, @import("../runtime/terminal.zig").size()[0]);
        try write(1, out.buffered());
    }
    try write(fd, bytes);
}

pub fn builderStatus(comptime text: Str) !void {
    if (mode == .quiet) return;
    if (!rich()) return write(2, text ++ "...\n");
    emit(.{ .action = "engine", .name = "BuildKit", .phase = .progress, .detail = text });
}

test "endpoint hyperlink closes before the service label and keeps plain text fallback" {
    var buf: [256]u8 = undefined;
    const url = "http://127.0.0.1:8080";
    const linked = try endpointLine(&buf, url, "api", 2, true);
    try std.testing.expectEqualStrings("  → \x1b]8;;" ++ url ++ "\x1b\\" ++ url ++ "\x1b]8;;\x1b\\  api-2\n", linked);
    try std.testing.expectEqualStrings("  → " ++ url ++ "  api-2\n", try endpointLine(&buf, url, "api", 2, false));
}

// A solve can interleave chunks from several vertices. Bound partial
// lines per solve and emit a fragment before recycling a busy slot.
pub const BuildLogs = struct {
    lines: [8]BuildLine = @splat(.{}),
    next: usize = 0,

    fn lineFor(self: *BuildLogs, target: Str, step: ?u32) !*BuildLine {
        for (&self.lines) |*row| {
            if (row.used != 0 and row.step == step) return row;
        }
        for (&self.lines) |*row| {
            if (row.used == 0) return row;
        }
        const row = &self.lines[self.next];
        self.next = (self.next + 1) % self.lines.len;
        try row.flush(target);
        return row;
    }

    pub fn push(self: *BuildLogs, target: Str, step: ?u32, bytes: Str) !void {
        if (display == null or isatty(2) != 1) return diagnostic(2, bytes);
        const row = try self.lineFor(target, step);
        row.step = step;
        try row.append(target, bytes);
    }

    pub fn finish(self: *BuildLogs, target: Str) !void {
        for (&self.lines) |*row| {
            if (row.used > 0) try row.flush(target);
        }
    }
};

const rendered_limit = 16384;

fn highlight(buf: []u8, payload: Str, styled: bool) Str {
    if (!styled or payload.len == 0) return payload;
    return @import("highlight.zig").render(buf, payload);
}

const BuildLine = struct {
    step: ?u32 = null,
    pending: [8192]u8 = @splat(0),
    used: usize = 0,

    fn append(self: *BuildLine, target: Str, bytes: Str) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const part = rest[0..@min(rest.len, self.pending.len - self.used)];
            const end = std.mem.indexOfScalar(u8, part, '\n');
            const n = end orelse part.len;
            @memcpy(self.pending[self.used..][0..n], part[0..n]);
            self.used += n;
            rest = rest[n + @as(usize, @intFromBool(end != null)) ..];
            if (end != null or self.used == self.pending.len) try self.flush(target);
        }
    }

    fn flush(self: *BuildLine, target: Str) !void {
        if (self.step) |number| {
            lock();
            defer unlock();
            if (display) |*view| {
                if (!broken and view.buildLog(target, number, self.pending[0..self.used])) {
                    self.used = 0;
                    if (thread == null) draw(now(), false);
                    return;
                }
            }
        }
        var buf: [rendered_limit + 256]u8 = undefined;
        var scratch: [rendered_limit]u8 = undefined;
        const payload = highlight(&scratch, self.pending[0..self.used], color);
        const line_bytes = try buildLine(&buf, target, self.step, payload, color);
        self.used = 0;
        try diagnostic(2, line_bytes);
    }
};

fn buildLine(buf: []u8, target: Str, step: ?u32, payload: Str, styled: bool) !Str {
    const label = target[0..@min(target.len, 128)];
    var number: [12]u8 = undefined;
    const tag = if (step) |n| try std.fmt.bufPrint(&number, "#{d}", .{n}) else @as(Str, "#?");
    const reset: Str = if (styled) "\x1b[0m" else "";
    const bold: Str = if (styled) "\x1b[1m" else "";
    const name_color: Str = if (styled) terminal.buildTint(target, null) else "";
    const step_color: Str = if (styled) terminal.buildTint(target, step) else "";
    return std.fmt.bufPrint(buf, "  {s}{s}{s} {s}{s}{s}  {s}{s}\n", .{
        bold, name_color, label, step_color, tag, reset, payload, reset,
    });
}

test "build prefixes distinguish runtime, target and step without dimming output" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("  web #4    Downloading\n", try buildLine(&buf, "web", 4, "  Downloading", false));
    try t.expectEqualStrings("  web #?  ok\n", try buildLine(&buf, "web", null, "ok", false));
    const row = try buildLine(&buf, "web", 4, "ok", true);
    try t.expect(std.mem.find(u8, row, terminal.tint("web")) == null);
    try t.expect(std.mem.find(u8, row, terminal.buildTint("web", null)) != null);
    try t.expect(std.mem.find(u8, row, terminal.buildTint("web", 4)) != null);
    try t.expect(!std.mem.eql(u8, terminal.buildTint("web", 4), terminal.buildTint("web", 5)));
    try t.expect(std.mem.endsWith(u8, row, "#4\x1b[0m  ok\x1b[0m\n"));
}

test "interleaved build steps keep partial lines separate" {
    var logs = BuildLogs{};
    for ([_]u32{ 4, 5, 4 }, [_]Str{ "down", "other", "load" }) |step, part| {
        const row = try logs.lineFor("web", step);
        row.step = step;
        try row.append("web", part);
    }
    const row = try logs.lineFor("web", 4);
    try std.testing.expectEqualStrings("download", row.pending[0..row.used]);
}

test "build highlighting preserves opaque text and falls back on overflow" {
    var buf: [256]u8 = undefined;
    const sample = "Downloading wheel-1.2.3";
    try std.testing.expectEqualStrings(
        "\x1b[36mDownloading\x1b[0m \x1b[1mwheel\x1b[0m-\x1b[35m1.2.3\x1b[0m",
        highlight(&buf, sample, true),
    );
    try std.testing.expectEqualStrings(
        "\x1b[34mSetting up\x1b[0m \x1b[1mhello\x1b[0m\r",
        highlight(&buf, "Setting up hello\r", true),
    );
    try std.testing.expectEqualStrings(sample, highlight(&buf, sample, false));
    try std.testing.expectEqualStrings(sample, highlight(buf[0..4], sample, true));
    for ([_]Str{ "\x1b[33mERROR\x1b[0m", "ERROR\xff", "ERROR\x00", "ERROR\rretry" }) |raw| {
        try std.testing.expectEqualStrings(raw, highlight(&buf, raw, true));
    }
}
