// Inline ECMA-48 CSI CUU, EL and SGR. Always leave the cursor visible on
// the blank line after the region. All dynamic labels are printable ASCII.
const std = @import("std");
const Str = []const u8;
const Terminal = @This();
const Writer = std.Io.Writer;
pub const Phase = enum { started, completed, failed, progress };
pub const Event = struct {
    action: Str,
    dependency: Str = "",
    retained: bool = false,
    reason: Str = "",
    name: Str,
    replica: u16 = 1,
    phase: Phase = .started,
    detail: Str = "",
    layer: Str = "",
    current: u64 = 0,
    total: u64 = 0,
};

const eq = std.mem.eql;
const Group = enum {
    Runtime,
    Images,
    Services,

    fn of(action: Str) Group {
        if (eq(u8, action, "engine")) return .Runtime;
        for ([_]Str{ "image", "pull", "layer", "cache", "build" }) |a| {
            if (eq(u8, action, a)) return .Images;
        }
        return .Services;
    }
};

const Row = struct {
    group: Group = .Services,
    waiting: bool = false,
    recreated: bool = false,
    label: [200]u8 = @splat(0),
    status: [96]u8 = @splat(0),
    layer: [12]u8 = @splat(0),
    ordinal: usize = 0,
    layer_ms: u64 = 0,
    start: u64 = 0,
    end: u64 = 0,
    phase: Phase = .started,
    current: u64 = 0,
    total: u64 = 0,
    fn name(self: *const Row) Str {
        return std.mem.sliceTo(&self.label, 0);
    }
};
pub const palette = [_]Str{ "\x1b[96m", "\x1b[95m", "\x1b[94m", "\x1b[93m", "\x1b[92m", "\x1b[36m" };
pub fn tint(name: Str) Str {
    return palette[std.hash.Wyhash.hash(0, name) % palette.len];
}
project: Str,
color: bool,
start: u64,
lines: usize = 0,
count: usize = 0,
// Eight concurrent launches, plus room for earlier transitions.
rows: [16]Row = @splat(.{}),
completed: usize = 0,
running: ?usize = null,
outcome: Str = "done",
failed: bool = false,
recreated: usize = 0,
// Later health checks can replace a service row before the final frame.
changes: [3]Row = @splat(.{}),
inspect: [64]u8 = @splat(0),
// The executor waits on one gate at a time. Keep a bounded preview
// separate from operation slots so fan-out cannot evict the blocker.
waiting: [3]Row = @splat(.{}),
consumers: usize = 0,

fn copy(dest: []u8, src: Str) void {
    @memset(dest, 0);
    const n = @min(src.len, dest.len);
    for (src[0..n], dest[0..n]) |ch, *out| out.* = if (std.ascii.isPrint(ch)) ch else '?';
}

fn verb(e: Event) Str {
    if (e.phase == .failed) {
        if (eq(u8, e.detail, "DependencyNotHealthy")) return "Health check failed";
        if (eq(u8, e.detail, "DependencyFailed")) return "Exited unsuccessfully";
        if (eq(u8, e.detail, "RequestTimeout")) return "Timed out";
        if (e.detail.len > 0) return e.detail;
    }
    if (e.detail.len > 0 and e.phase == .progress) return e.detail;
    const done = e.phase == .completed;
    const words = [_][3]Str{
        .{ "engine", "Starting VM", "Ready" },           .{ "build", "Building", "Built" },
        .{ "create", "Preparing container", "Created" }, .{ "start", "Starting", "Started" },
        .{ "pull", "Pulling image", "Pulled" },          .{ "image", "Pulling image", "Pulled" },
        .{ "healthy", "Waiting for health", "Healthy" }, .{ "ready", "Waiting for readiness", "Ready" },
        .{ "wait", "Waiting for exit", "Finished" },     .{ "keep", "Checking", "Already running" },
        .{ "stop", "Stopping", "Stopped" },              .{ "remove", "Removing", "Removed" },
        .{ "restart", "Restarting", "Restarted" },       .{ "cache", "Checking", "Cached" },
    };
    for (words) |word| if (std.mem.eql(u8, e.action, word[0])) return word[if (done) @as(usize, 2) else 1];
    return e.action;
}

fn slot(self: *Terminal, group: Group, name: Str) *Row {
    var oldest: ?*Row = null;
    for (self.rows[0..self.count]) |*r| {
        if (r.group == group and eq(u8, r.name(), name)) return r;
        if (r.phase == .completed and (oldest == null or r.end < oldest.?.end)) oldest = r;
    }
    if (self.count == self.rows.len) return oldest orelse &self.rows[self.count - 1];
    self.count += 1;
    return &self.rows[self.count - 1];
}

fn dependency(self: *Terminal, e: Event, now: u64) void {
    if (e.phase == .completed) {
        self.consumers = 0;
        return;
    }
    if (e.phase == .failed) {
        for (self.waiting[0..@min(self.consumers, self.waiting.len)]) |*item| {
            if (eq(u8, item.name(), e.name)) setDependency(item, e, now);
        }
        return;
    }
    std.debug.assert(e.phase == .started);
    const i = self.consumers;
    self.consumers += 1;
    if (i >= self.waiting.len) return;
    self.waiting[i] = .{ .start = now, .waiting = true };
    setDependency(&self.waiting[i], e, now);
}

fn setDependency(item: *Row, e: Event, now: u64) void {
    item.phase = e.phase;
    item.end = now;
    copy(&item.label, e.name);
    var buf: [128]u8 = @splat(0);
    const text = std.fmt.bufPrint(&buf, "{s} {s}", .{ if (e.phase == .failed) @as(Str, "Blocked by") else "Waiting for", e.dependency }) catch "Dependency";
    copy(&item.status, text);
}

fn replacement(e: Event) Str {
    if (eq(u8, e.reason, "configuration")) return "configuration changed";
    if (eq(u8, e.reason, "image")) return "image changed";
    if (eq(u8, e.reason, "pid_peer")) return "PID service replaced";
    if (eq(u8, e.reason, "forced")) return "forced";
    return "cannot resume";
}

pub fn update(self: *Terminal, e: Event, now: u64) void {
    var buf: [224]u8 = @splat(0);
    const label = if (e.replica <= 1) e.name else std.fmt.bufPrint(&buf, "{s}[{d}]", .{ e.name, e.replica }) catch e.name;
    if (e.dependency.len != 0) return self.dependency(e, now);
    const group = Group.of(e.action);
    const r = self.slot(group, label);
    if (e.phase == .started or !std.mem.eql(u8, r.name(), label)) {
        r.* = .{ .start = now, .group = group };
        copy(&r.label, label);
    }
    if (e.layer.len == r.layer.len and !std.mem.eql(u8, &r.layer, e.layer)) {
        @memcpy(&r.layer, e.layer);
        r.ordinal += 1;
        r.layer_ms = now;
    }
    if (e.reason.len != 0 and e.phase != .failed) {
        r.recreated = e.phase == .completed and eq(u8, e.action, "start");
        const status = std.fmt.bufPrint(&buf, "{s} - {s}", .{ if (r.recreated) @as(Str, "Recreated") else "Recreating", replacement(e) }) catch verb(e);
        copy(&r.status, status);
    } else copy(&r.status, verb(e));
    r.phase = e.phase;
    r.current = e.current;
    r.total = e.total;
    r.end = now;
    if (e.phase == .failed) {
        self.failed = true;
        if (e.retained) copy(&self.inspect, e.name);
    }
    if (r.recreated) {
        if (self.recreated < self.changes.len) self.changes[self.recreated] = r.*;
        self.recreated += 1;
    }
    if (e.phase == .completed) {
        self.completed += 1;
        self.outcome = if (self.completed == 1) verb(e) else if (std.mem.eql(u8, self.outcome, verb(e))) self.outcome else "done";
    }
}

fn paint(self: *const Terminal, code: Str) Str {
    return if (self.color) code else "";
}
fn duration(out: *Writer, ms: u64) !void {
    try out.print("{d}.{d}s", .{ ms / 1000, ms / 100 % 10 });
}

fn row(self: *const Terminal, out: *Writer, r: *const Row, width: usize, now: u64) !void {
    const spinner = [_]Str{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    const mark: Str = if (r.waiting) "○" else if (r.recreated) "↻" else switch (r.phase) {
        .failed => "✗",
        .completed => "✓",
        else => spinner[now / 100 % spinner.len],
    };
    const color = switch (r.phase) {
        .failed => "\x1b[91m",
        .completed => "\x1b[92m",
        else => "\x1b[96m",
    };
    const n = @min(width / 3, 22);
    const label = r.name()[0..@min(n, r.name().len)];
    const reset = self.paint("\x1b[0m");
    try out.print("  {s}{s} {s}{s}{s}", .{ self.paint(color), mark, self.paint(tint(r.name())), label, reset });
    try out.splatByteAll(' ', n - label.len + 2);
    const status = std.mem.sliceTo(&r.status, 0);
    const span = width - n - 8;
    if (r.total > 0 and span >= 28) {
        try self.bar(out, r, span, now);
    } else {
        const timed = span > 28 and status.len + 11 <= span;
        const limit = if (timed) span - 11 else span;
        try out.writeAll(status[0..@min(status.len, limit)]);
        if (timed) {
            try out.splatByteAll(' ', limit -| status.len);
            try out.writeAll(self.paint("\x1b[2m"));
            try duration(out, (if (r.phase == .completed or r.phase == .failed) r.end else now) -| r.start);
            try out.writeAll(reset);
        }
    }
    try out.writeByte('\n');
}

fn bar(self: *const Terminal, out: *Writer, r: *const Row, span: usize, now: u64) !void {
    const percent: usize = @intCast(@min(100, @as(u128, r.current) * 100 / r.total));
    const filled = percent / 10;
    try out.print("Layer {d:<3} ", .{@min(r.ordinal, 999)});
    try out.writeAll(self.paint("\x1b[96m"));
    for (0..10) |i| try out.writeAll(if (i < filled) "━" else "─");
    try out.print("{s} {d:>3}%", .{ self.paint("\x1b[0m"), percent });
    if (span < 36) return;
    const unit: u64 = if (r.total < 1048576) 1024 else 1048576;
    const suffix: Str = if (unit == 1024) "KiB" else "MiB";
    var buf: [80]u8 = @splat(0);
    const sizes = try std.fmt.bufPrint(&buf, "  {d}/{d} {s}", .{ r.current / unit, r.total / unit, suffix });
    if (sizes.len + 25 > span) return;
    try out.writeAll(sizes);
    const ms = now -| r.layer_ms;
    if (ms < 100 or r.current == 0) return;
    const speed = @as(u128, r.current) * 1000 / ms / 1048576;
    const used = sizes.len + 25;
    const rate = try std.fmt.bufPrint(&buf, "  {d} MiB/s", .{speed});
    if (speed > 0 and used + rate.len <= span) try out.writeAll(rate);
}

pub fn clear(self: *Terminal, out: *Writer, height: u16) !void {
    if (self.lines == 0) return;
    try out.print("\r\x1b[{d}A\x1b[J", .{@min(self.lines, height -| 1)});
    self.lines = 0;
}

pub fn frame(self: *Terminal, out: *Writer, size: [2]u16, now: u64, final: bool) !void {
    try self.clear(out, size[0]);
    if (self.count == 0) return;
    const width: usize = @min(size[1], 120);
    if (width < 24 or size[0] < 3) {
        if (final) try out.writeAll(if (self.failed) "Failed\n" else "Done\n");
        return;
    }
    var title_buf: [32]u8 = @splat(0);
    copy(&title_buf, self.project);
    const title = title_buf[0..@min(self.project.len, if (width < 52) width / 2 else @min(width - 32, 32))];
    try out.print("{s}◆ {s}{s}", .{ self.paint("\x1b[1;96m"), title, self.paint("\x1b[0m") });
    if (width >= 52) {
        if (self.failed) {
            try out.writeAll("  Failed  ");
        } else if (self.running) |n| {
            try out.print("  {d} running  ", .{n});
            if (self.recreated != 0 and width >= 80) try out.print("· {d} recreated  ", .{self.recreated});
        } else if (final) {
            try out.print("  {d} {s}  ", .{ self.completed, self.outcome });
        } else try out.writeAll("  ");

        try duration(out, now -| self.start);
    }
    try out.writeByte('\n');
    self.lines = 1;
    const height = size[0] - 1;
    if (final and !self.failed) {
        for (self.changes[0..@min(self.recreated, self.changes.len)]) |*r| {
            if (self.lines < height) try self.render(out, r, width, now);
        }
        return;
    }
    if (self.failed or height < self.count + @min(self.consumers, self.waiting.len) + 4) {
        // Under pressure, failures and live operations take priority over
        // headings and completed work.
        for ([_]Phase{ .failed, .started, .progress, .completed }) |phase| {
            for (self.rows[0..self.count]) |*r| {
                if (r.phase == phase and self.lines < height) try self.render(out, r, width, now);
            }
            if (phase == .progress) {
                try self.dependents(out, width, height, now);
                const service = std.mem.sliceTo(&self.inspect, 0);
                const hint = "  → wick compose logs ";
                if (final and service.len > 0 and hint.len + service.len < width and self.lines < height) {
                    try out.print(hint ++ "{s}\n", .{service});
                    self.lines += 1;
                }
            }
        }
        return;
    }
    for ([_]Group{ .Runtime, .Images, .Services }) |group| {
        var heading = false;
        for (self.rows[0..self.count]) |*r| {
            if (r.group != group) continue;
            if (!heading) {
                try out.print("  {s}{s}{s}\n", .{ self.paint("\x1b[1m"), @tagName(group), self.paint("\x1b[0m") });
                self.lines += 1;
                heading = true;
            }
            try self.render(out, r, width, now);
        }
    }
    try self.dependents(out, width, height, now);
}

fn render(self: *Terminal, out: *Writer, r: *const Row, width: usize, now: u64) !void {
    try self.row(out, r, width, now);
    self.lines += 1;
}

fn dependents(self: *Terminal, out: *Writer, width: usize, height: usize, now: u64) !void {
    for (self.waiting[0..@min(self.consumers, self.waiting.len)]) |*item| {
        if (self.lines >= height) return;
        try self.render(out, item, width, now);
    }
    if (self.consumers > self.waiting.len and self.lines < height) {
        try out.print("    +{d} more services\n", .{self.consumers - self.waiting.len});
        self.lines += 1;
    }
}

test "terminal redraws, clips narrow rows and collapses successful work" {
    var t = Terminal{ .project = "demo", .color = false, .start = 0 };
    var buf: [2048]u8 = @splat(0);
    var out = Writer.fixed(&buf);
    t.update(.{ .name = "db", .action = "pull", .current = 50, .total = 100 }, 0);
    try t.frame(&out, .{ 24, 80 }, 150, false);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "50%") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.buffered(), 27) == null);
    try t.frame(&out, .{ 4, 25 }, 250, false);
    t.update(.{ .name = "db", .action = "pull", .phase = .completed }, 300);
    try t.frame(&out, .{ 24, 80 }, 300, true);
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "◆ demo  1 Pulled  0.3s\n"));
}

test "separate image and service rows survive a shared gate and a short terminal" {
    const t = std.testing;
    var view = Terminal{ .project = "demo", .color = false, .start = 0 };
    var buf: [4096]u8 = @splat(0);
    var out = Writer.fixed(&buf);
    view.update(.{ .action = "cache", .name = "db", .phase = .completed }, 0);
    view.update(.{ .action = "healthy", .name = "db" }, 100);
    for ([_]Str{ "api", "web", "worker", "admin" }) |name| view.update(.{ .action = "dependency", .name = name, .dependency = "db" }, 100);
    try view.frame(&out, .{ 18, 80 }, 300, false);
    for ([_]Str{ "Images", "Services", "Cached", "Waiting for db", "+1 more" }) |expected| try t.expect(std.mem.indexOf(u8, out.buffered(), expected) != null);
    view.update(.{ .action = "healthy", .name = "db", .phase = .failed, .detail = "DependencyNotHealthy", .retained = true }, 400);
    view.update(.{ .action = "dependency", .name = "web", .phase = .failed, .dependency = "db" }, 400);
    out = Writer.fixed(&buf);
    try view.frame(&out, .{ 9, 80 }, 400, true);
    for ([_]Str{ "Health check failed", "Blocked by db", "wick compose logs db" }) |expected| try t.expect(std.mem.indexOf(u8, out.buffered(), expected) != null);
    out = Writer.fixed(&buf);
    try view.frame(&out, .{ 3, 50 }, 400, true);
    try t.expectEqual(2, view.lines);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "Health check failed") != null);
}

test "successful readiness preserves recreation reasons in scrollback" {
    var view = Terminal{ .project = "demo", .color = false, .start = 0 };
    var buf: [1024]u8 = @splat(0);
    var out = Writer.fixed(&buf);
    view.update(.{ .action = "start", .name = "api", .reason = "configuration", .phase = .completed }, 100);
    view.update(.{ .action = "ready", .name = "api" }, 120);
    view.update(.{ .action = "ready", .name = "api", .phase = .completed }, 150);
    view.running = 1;
    try view.frame(&out, .{ 20, 80 }, 200, true);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "1 recreated") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "configuration changed") != null);
}
