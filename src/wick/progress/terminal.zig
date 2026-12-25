// Inline ECMA-48 CSI CUU, EL and SGR. Always leave the cursor visible on
// the blank line after the region. All dynamic labels are printable ASCII.
const std = @import("std");
const Str = []const u8;
const Terminal = @This();
const Writer = std.Io.Writer;
pub const Phase = enum { started, completed, failed, progress };
pub const Event = struct {
    action: Str,
    name: Str,
    replica: u16 = 1,
    phase: Phase = .started,
    detail: Str = "",
    layer: Str = "",
    current: u64 = 0,
    total: u64 = 0,
};

const Row = struct {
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

fn copy(dest: []u8, src: Str) void {
    @memset(dest, 0);
    const n = @min(src.len, dest.len);
    for (src[0..n], dest[0..n]) |ch, *out| out.* = if (std.ascii.isPrint(ch)) ch else '?';
}

fn verb(e: Event) Str {
    if (e.detail.len > 0 and e.phase != .completed) return e.detail;
    const done = e.phase == .completed;
    const words = [_][3]Str{
        .{ "engine", "Starting VM", "Ready" },           .{ "build", "Building", "Built" },
        .{ "create", "Preparing container", "Created" }, .{ "start", "Starting", "Started" },
        .{ "pull", "Pulling image", "Pulled" },          .{ "image", "Pulling image", "Pulled" },
        .{ "healthy", "Waiting for health", "Healthy" }, .{ "ready", "Waiting for readiness", "Ready" },
        .{ "wait", "Waiting for exit", "Finished" },     .{ "keep", "Checking", "Unchanged" },
        .{ "stop", "Stopping", "Stopped" },              .{ "remove", "Removing", "Removed" },
        .{ "restart", "Restarting", "Restarted" },       .{ "cache", "Checking", "Cached" },
    };
    for (words) |word| if (std.mem.eql(u8, e.action, word[0])) return word[if (done) @as(usize, 2) else 1];
    return e.action;
}

fn slot(self: *Terminal, name: Str) *Row {
    var oldest: ?*Row = null;
    for (self.rows[0..self.count]) |*r| {
        if (std.mem.eql(u8, r.name(), name)) return r;
        if (r.phase == .completed and (oldest == null or r.end < oldest.?.end)) oldest = r;
    }
    if (self.count == self.rows.len) return oldest orelse &self.rows[self.count - 1];
    self.count += 1;
    return &self.rows[self.count - 1];
}

pub fn update(self: *Terminal, e: Event, now: u64) void {
    var buf: [224]u8 = @splat(0);
    const label = if (e.replica <= 1) e.name else std.fmt.bufPrint(&buf, "{s}[{d}]", .{ e.name, e.replica }) catch e.name;
    const r = self.slot(label);
    if (e.phase == .started or !std.mem.eql(u8, r.name(), label)) {
        r.* = .{ .start = now };
        copy(&r.label, label);
    }
    if (e.layer.len == r.layer.len and !std.mem.eql(u8, &r.layer, e.layer)) {
        @memcpy(&r.layer, e.layer);
        r.ordinal += 1;
        r.layer_ms = now;
    }
    copy(&r.status, verb(e));
    r.phase = e.phase;
    r.current = e.current;
    r.total = e.total;
    r.end = now;
    if (e.phase == .failed) self.failed = true;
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
    const mark: Str = switch (r.phase) {
        .failed => "✗",
        .completed => "✓",
        else => spinner[now / 100 % spinner.len],
    };
    const color = switch (r.phase) {
        .failed => "\x1b[91m",
        .completed => "\x1b[92m",
        else => "\x1b[96m",
    };
    const n = @min(width / 3, 24);
    const label = r.name()[0..@min(n, r.name().len)];
    const reset = self.paint("\x1b[0m");
    try out.print("  {s}{s} {s}{s}{s}", .{ self.paint(color), mark, self.paint(tint(r.name())), label, reset });
    try out.splatByteAll(' ', n - label.len + 2);
    const status = std.mem.sliceTo(&r.status, 0);
    const span = width - n - 8;
    if (r.total > 0 and span >= 28) {
        try self.bar(out, r, span, now);
    } else {
        const limit = if (span > 28) span - 14 else span;
        try out.writeAll(status[0..@min(status.len, limit)]);
        if (span > 28) {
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
        } else if (final) {
            try out.print("  {d} {s}  ", .{ self.completed, self.outcome });
        } else try out.writeAll("  ");

        try duration(out, now -| self.start);
    }
    try out.writeByte('\n');
    self.lines = 1;
    if (final and !self.failed) return;
    const limit = @min(self.count, size[0] - 2);
    for ([_]bool{ false, true }) |done| {
        for (self.rows[0..self.count]) |*r| {
            if (self.lines > limit) return;
            if ((r.phase == .completed) != done) continue;
            try self.row(out, r, width, now);
            self.lines += 1;
        }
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
