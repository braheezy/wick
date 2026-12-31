// Inline ECMA-48 CSI CUU, EL and SGR. Always leave the cursor visible on
// the blank line after the region. All dynamic labels are printable ASCII.
const std = @import("std");
const Str = []const u8;
const Terminal = @This();
const Build = @import("build.zig").Sample;
const Transfer = @import("transfer.zig");
const Writer = std.Io.Writer;
pub const Phase = enum { started, completed, failed, progress };
pub const Event = struct {
    action: Str,
    build: ?Build = null,
    probe: ?@import("../transport/probe.zig") = null,
    transfer: ?Transfer = null,
    estimate: ?Transfer.Estimate = null,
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

    pub fn resource(self: Event) bool {
        return eq(u8, self.action, "volume") or eq(u8, self.action, "network");
    }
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

const Resource = struct {
    label: [128]u8 = @splat(0),
    kind: [7]u8 = @splat(0),
    status: [10]u8 = @splat(0),
};

const Step = struct {
    sample: ?Build = null,
    tail: [3][112]u8 = @splat(@splat(0)),
    count: usize = 0,

    fn append(self: *Step, payload: Str) void {
        const body = std.mem.trimEnd(u8, payload, "\r");
        const line = if (std.mem.lastIndexOfScalar(u8, body, '\r')) |i| body[i + 1 ..] else body;
        if (line.len == 0) return;
        if (self.count == self.tail.len) {
            self.tail[0] = self.tail[1];
            self.tail[1] = self.tail[2];
            self.count -= 1;
        }
        copy(&self.tail[self.count], line);
        self.count += 1;
    }
};

const LayerState = union(enum) {
    waiting,
    active: u8,
    pulled,
    cached,

    fn progress(current: u64, total: u64) LayerState {
        // Reserve the solid block for a verified Pull complete event.
        const level = (@as(u128, current) * 8 + (total -| 1)) / @max(total, 1);
        return .{ .active = @intCast(@min(level -| 1, 6)) };
    }
};

const Row = struct {
    layers: [255]LayerState = @splat(.waiting),
    steps: [4]Step = @splat(.{}),

    group: Group = .Services,
    build: ?Build = null,
    building: bool = false,
    waiting: bool = false,
    recreated: bool = false,
    label: [200]u8 = @splat(0),
    status: [96]u8 = @splat(0),
    diagnostic: [72]u8 = @splat(0),
    layer: [12]u8 = @splat(0),
    ordinal: usize = 0,
    layer_ms: u64 = 0,
    transfer: ?Transfer = null,
    first_ms: ?u64 = null,
    start: u64 = 0,
    end: u64 = 0,
    phase: Phase = .started,
    current: u64 = 0,
    total: u64 = 0,
    fn observe(self: *Row, sample: Build) void {
        self.build = sample;
        var free: ?*Step = null;
        for (&self.steps) |*step| {
            if (step.sample) |old| {
                if (old.step != sample.step) continue;
                if (sample.state == .done or sample.state == .cached) {
                    step.* = .{};
                } else step.sample = sample;
                return;
            }
            if (free == null) free = step;
        }
        if (sample.state == .running or sample.state == .failed) {
            if (free) |step| step.sample = sample;
        }
    }

    fn name(self: *const Row) Str {
        return std.mem.sliceTo(&self.label, 0);
    }
};
pub const palette = [_]Str{ "\x1b[96m", "\x1b[95m", "\x1b[94m", "\x1b[93m", "\x1b[92m", "\x1b[36m" };
pub fn tint(name: Str) Str {
    return palette[std.hash.Wyhash.hash(0, name) % palette.len];
}
// Reserve the service color for runtime logs. Build targets and their
// numbered steps use the remaining colors even for a single-service build.
pub fn buildTint(name: Str, step: ?u32) Str {
    const base = std.hash.Wyhash.hash(0, name) % palette.len;
    const offset = if (step) |number| 2 + (number - 1) % (palette.len - 2) else 1;
    return palette[(base + offset) % palette.len];
}
project: Str,
palette256: bool = false,
build_steps: u64 = 0,
build_cached: u64 = 0,
build_partial: bool = false,
pulled: usize = 0,
cached: usize = 0,
received: u128 = 0,
extracted: u128 = 0,
color: bool,
start: u64,
lines: usize = 0,
count: usize = 0,
// Eight concurrent launches, plus room for earlier transitions.
rows: [16]Row = @splat(.{}),
completed: usize = 0,
running: ?usize = null,
restarting: usize = 0,
exited: usize = 0,
kept: usize = 0,
resumed: usize = 0,
resources: [4]Resource = @splat(.{}),
resource_count: usize = 0,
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
        if (eq(u8, e.detail, "RegistryManifestUnavailable")) return "Registry unavailable";
        if (eq(u8, e.detail, "RequestTimeout")) return "Timed out";
        if (e.detail.len > 0) return e.detail;
    }
    if (e.detail.len > 0 and e.phase == .progress) return e.detail;
    const done = e.phase == .completed;
    if (done and eq(u8, e.detail, "Skipped")) return e.detail;
    const words = [_][3]Str{
        .{ "prepare", "Extracting", "Image ready" },
        .{ "engine", "Starting VM", "Ready" },
        .{ "build", "Building", "Built" },
        .{ "create", "Preparing container", "Created" },
        .{ "start", "Starting", "Started" },
        .{ "pull", "Pulling image", "Pulled" },
        .{ "image", "Pulling image", "Pulled" },
        .{ "healthy", "Waiting for health", "Healthy" },
        .{ "ready", "Waiting for readiness", "Ready" },
        .{ "wait", "Waiting for exit", "Finished" },
        .{ "keep", "Checking", "Already running" },
        .{ "stop", "Stopping", "Stopped" },
        .{ "remove", "Removing", "Removed" },
        .{ "restart", "Restarting", "Restarted" },
        .{ "cache", "Checking", "Cached" },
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
    if (eq(u8, e.reason, "network_peer")) return "Network service replaced";
    if (eq(u8, e.reason, "ipc_peer")) return "IPC service replaced";
    if (eq(u8, e.reason, "pid_peer")) return "PID service replaced";
    if (eq(u8, e.reason, "forced")) return "forced";
    return "previous filesystem unavailable";
}

fn resource(self: *Terminal, e: Event) void {
    const i = self.resource_count;
    self.resource_count += 1;
    if (i >= self.resources.len) return;
    const item = &self.resources[i];
    copy(&item.label, e.name);
    copy(&item.kind, e.action);
    copy(&item.status, e.detail);
}

pub fn update(self: *Terminal, e: Event, now: u64) void {
    if (e.resource()) return self.resource(e);
    var buf: [224]u8 = @splat(0);
    const label = if (e.replica <= 1) e.name else std.fmt.bufPrint(&buf, "{s}[{d}]", .{ e.name, e.replica }) catch e.name;
    if (e.dependency.len != 0) return self.dependency(e, now);
    const group = Group.of(e.action);
    const r = self.slot(group, label);
    if (e.phase == .started or !std.mem.eql(u8, r.name(), label)) {
        r.* = .{ .start = now, .group = group };
        copy(&r.label, label);
    }
    r.building = eq(u8, e.action, "build");
    if (e.build) |sample| r.observe(sample);
    if (e.phase == .completed and eq(u8, e.action, "build")) {
        if (r.build) |sample| {
            self.build_steps += sample.observed;
            self.build_cached += sample.cached;
            self.build_partial = self.build_partial or sample.limited;
        }
    }
    if (e.layer.len == r.layer.len and !std.mem.eql(u8, &r.layer, e.layer)) {
        @memcpy(&r.layer, e.layer);
        r.ordinal += 1;
        r.layer_ms = now;
    }
    if (eq(u8, e.action, "extract")) {
        if (r.total == 0) r.layer_ms = now;
        if (e.current == e.total) self.extracted += e.current;
    }
    if (e.transfer) |sample| {
        r.transfer = sample;
        if (sample.layer > 0) r.layers[sample.layer - 1] = if (eq(u8, e.detail, "Already exists"))
            .cached
        else if (eq(u8, e.detail, "Pull complete")) .pulled else LayerState.progress(e.current, e.total);
        if (r.first_ms == null and sample.total > 0 and !eq(u8, e.detail, "Already exists")) r.first_ms = now;
    }
    if (e.reason.len != 0 and e.phase != .failed) {
        r.recreated = e.phase == .completed and eq(u8, e.action, "start");
        const status = std.fmt.bufPrint(&buf, "{s} - {s}", .{ if (r.recreated) @as(Str, "Recreated") else "Recreating", replacement(e) }) catch verb(e);
        copy(&r.status, status);
    } else if (e.probe) |sample| {
        if (e.phase == .failed) {
            copy(&r.status, if (sample.reason == .probe) verb(e) else "Readiness check failed");
            copy(&r.diagnostic, std.fmt.bufPrint(&buf, "{f}", .{sample}) catch "Probe failed");
        } else {
            copy(&r.status, std.fmt.bufPrint(&buf, "Retrying - {f}", .{sample}) catch verb(e));
        }
    } else copy(&r.status, verb(e));
    if (e.phase == .completed and (eq(u8, e.action, "pull") or eq(u8, e.action, "image") or eq(u8, e.action, "cache"))) self.finishImage(r, e);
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
    // The replica suffix is display-only. Logs use the service as the color key.
    const key = if (r.group == .Services) std.mem.sliceTo(r.name(), '[') else r.name();
    try out.print("  {s}{s} {s}{s}{s}", .{ self.paint(color), mark, self.paint(if (r.building) buildTint(key, null) else tint(key)), label, reset });
    try out.splatByteAll(' ', n - label.len + 2);
    const status = std.mem.sliceTo(&r.status, 0);
    const span = width - n - 8;
    if (r.phase == .progress and r.transfer != null and r.transfer.?.total > 0 and span >= 16) {
        try self.aggregate(out, r, span, now);
    } else if (r.total > 0 and span >= 28) {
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
    if (r.group == .Services) {
        try out.writeAll("Extracting ");
    } else try out.print("Layer {d:<3} ", .{@min(r.ordinal, 999)});
    try out.writeAll(self.paint("\x1b[96m"));
    for (0..10) |i| try out.writeAll(if (i < filled) "━" else "─");
    try out.print("{s} {d:>3}%", .{ self.paint("\x1b[0m"), percent });
    if (span < 36) return;
    const unit: u64 = if (r.total < 1048576) 1024 else 1048576;
    const suffix: Str = if (unit == 1024) "KiB" else "MiB";
    var buf: [80]u8 = @splat(0);
    const sizes = try std.fmt.bufPrint(&buf, "  {d}/{d} {s}", .{ r.current / unit, r.total / unit, suffix });
    const prefix: usize = if (r.group == .Services) 26 else 25;
    if (sizes.len + prefix > span) return;
    try out.writeAll(sizes);
    const ms = now -| r.layer_ms;
    if (ms < 100 or r.current == 0) return;
    const speed = @as(u128, r.current) * 1000 / ms / 1048576;
    const used = sizes.len + prefix;
    const rate = try std.fmt.bufPrint(&buf, "  {d} MiB/s", .{speed});
    if (speed > 0 and used + rate.len <= span) try out.writeAll(rate);
}

pub fn clear(self: *Terminal, out: *Writer, height: u16) !void {
    if (self.lines == 0) return;
    try out.print("\r\x1b[{d}A\x1b[J", .{@min(self.lines, height -| 1)});
    self.lines = 0;
}

fn imageSummary(self: *Terminal, out: *Writer, width: usize) !void {
    var buf: [192]u8 = @splat(0);
    var summary = Writer.fixed(&buf);
    if (self.pulled == 0 and self.cached > 0) {
        try summary.print("  {d} image{s} cached", .{ self.cached, if (self.cached == 1) @as(Str, "") else "s" });
    } else if (self.pulled > 0) {
        try summary.print("  {d} pulled · {d} cached", .{ self.pulled, self.cached });
        if (self.received > 0 or self.extracted == 0)
            try summary.print(" · {f} transferred", .{sizeOf(self.received)});
    }
    if (self.extracted > 0) {
        try summary.writeAll(if (summary.buffered().len == 0) "  " else " · ");
        try summary.print("{f} extracted", .{sizeOf(self.extracted)});
    }
    if (summary.buffered().len <= width) {
        try out.print("{s}\n", .{summary.buffered()});
    } else if (self.extracted > 0) {
        try out.print("  {f} extracted\n", .{sizeOf(self.extracted)});
    } else try out.print("  {d} pulled  {d} cached\n", .{ self.pulled, self.cached });
    self.lines += 1;
}

fn resourceSummary(self: *Terminal, out: *Writer, width: usize, height: usize) !void {
    const available = height -| self.lines;
    if (self.resource_count == 0 or available == 0) return;
    const limit = @min(self.resources.len, available);
    const visible = if (self.resource_count <= limit) self.resource_count else limit - 1;
    const compact = width < 42;
    var column: usize = 0;
    for (self.resources[0..visible]) |*item| {
        column = @max(column, std.mem.sliceTo(&item.label, 0).len);
    }
    column = @min(column, width - (if (compact) @as(usize, 14) else 23));
    for (self.resources[0..visible]) |*item| {
        const label = std.mem.sliceTo(&item.label, 0);
        const kind = std.mem.sliceTo(&item.kind, 0);
        const status = std.mem.sliceTo(&item.status, 0);
        if (compact) {
            try out.writeAll("  ");
        } else try out.print("  {s}{s:<7}{s}  ", .{ self.paint("\x1b[2m"), kind, self.paint("\x1b[0m") });
        if (label.len > column) {
            try out.print("…{s}", .{label[label.len - column + 1 ..]});
        } else {
            try out.writeAll(label);
            try out.splatByteAll(' ', column - label.len);
        }
        try out.print("  {s}\n", .{status});
        self.lines += 1;
    }
    if (self.resource_count > visible) {
        if (visible == 0) {
            try out.print("  {d} resource{s}\n", .{ self.resource_count, if (self.resource_count == 1) @as(Str, "") else "s" });
        } else try out.print("  +{d} more resources\n", .{self.resource_count - visible});
        self.lines += 1;
    }
}

fn finalSummary(self: *Terminal, out: *Writer, width: usize, height: usize, now: u64) !void {
    if ((self.pulled + self.cached > 0 or self.extracted > 0) and self.lines < height)
        try self.imageSummary(out, width);
    if (self.build_steps > 0 and self.lines < height) {
        var buf: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "  {d} build steps, {d} cached{s}", .{ self.build_steps, self.build_cached, if (self.build_partial) @as(Str, " (partial)") else "" });
        try out.print("{s}\n", .{text[0..@min(text.len, width - 1)]});
        self.lines += 1;
    }
    for (self.changes[0..@min(self.recreated, self.changes.len)]) |*r| {
        if (self.lines < height) try self.render(out, r, width, now);
    }
    try self.resourceSummary(out, width, height);
}

pub fn buildLog(self: *Terminal, target: Str, number: u32, payload: Str) bool {
    for (self.rows[0..self.count]) |*r| {
        if (!r.building or !eq(u8, r.name(), target)) continue;
        for (&r.steps) |*step| {
            const sample = step.sample orelse continue;
            if (sample.step != number) continue;
            step.append(payload);
            return true;
        }
        // Late chunks from a completed vertex must not reopen its tail.
        return number <= (if (r.build) |b| b.observed else 0);
    }
    return false;
}

fn stepDetail(self: *Terminal, out: *Writer, r: *const Row, width: usize, budget: *usize) !void {
    for (&r.steps) |*step| {
        const sample = step.sample orelse continue;
        if (budget.* == 0) return;
        var buf: [128]u8 = @splat(0);
        var line = Writer.fixed(&buf);
        var header = sample;
        if (header.command.len != 0) header.task = header.command;
        try header.writeStep(&line);
        const text = line.buffered();
        const shown = text[0..@min(text.len, width - 5)];
        const tint_step = self.paint(buildTint(r.name(), sample.step));
        const reset = self.paint("\x1b[0m");
        try out.print("    {s}{s}{s}\n", .{ tint_step, shown, reset });
        self.lines += 1;
        budget.* -= 1;
        const count = @min(budget.*, step.count);
        for (step.tail[step.count - count .. step.count]) |*raw| {
            const payload = std.mem.sliceTo(raw, 0);
            const visible = payload[0..@min(payload.len, width - 9)];
            var styled: [512]u8 = @splat(0);
            const content = if (self.color) @import("highlight.zig").render(&styled, visible) else visible;
            try out.print("      {s}│{s} {s}\n", .{ tint_step, reset, content });
            self.lines += 1;
            budget.* -= 1;
        }
    }
}

fn layerStyle(self: *const Terminal, state: LayerState) Str {
    if (!self.color) return "";
    return switch (state) {
        .waiting => if (self.palette256) "\x1b[38;5;244m" else "\x1b[2m",
        .active => if (self.palette256) "\x1b[38;5;214m" else "\x1b[93m",
        .pulled => if (self.palette256) "\x1b[38;5;36m" else "\x1b[32m",
        .cached => if (self.palette256) "\x1b[38;5;67m" else "\x1b[34m",
    };
}

fn layerMap(self: *const Terminal, out: *Writer, r: *const Row, cells: usize) !void {
    const sample = r.transfer.?;
    const layers = r.layers[0..sample.layers];
    const first: usize = @min(sample.layer -| (cells / 2 + 1), layers.len - cells);
    try out.writeAll(if (first > 0) "‹" else "[");
    var previous: Str = "";
    for (layers[first..][0..cells]) |state| {
        const blocks = [_]Str{ "▁", "▂", "▃", "▄", "▅", "▆", "▇" };
        const glyph: Str = switch (state) {
            .waiting => "·",
            .active => |level| blocks[level],
            .pulled => "█",
            .cached => "▒",
        };
        const style = self.layerStyle(state);
        if (!eq(u8, previous, style)) {
            if (previous.len != 0) try out.writeAll(self.paint("\x1b[0m"));
            try out.writeAll(style);
            previous = style;
        }
        try out.writeAll(glyph);
    }
    try out.writeAll(self.paint("\x1b[0m"));
    try out.writeAll(if (first + cells < layers.len) "›" else "]");
}

pub fn frame(self: *Terminal, out: *Writer, size: [2]u16, now: u64, final: bool) !void {
    try self.clear(out, size[0]);
    if (self.count == 0) return;
    const width: usize = @min(size[1], 120);
    if (width < 24 or size[0] < 3) {
        if (final) try out.writeAll(if (self.failed) "Failed\n" else "Done\n");
        return;
    }
    try self.heading(out, width, now, final);
    const height = size[0] - 1;
    if (final and !self.failed) return self.finalSummary(out, width, height, now);
    if (self.failed or height < self.count + @min(self.consumers, self.waiting.len) + 4) {
        // Under pressure, failures and live operations take priority over
        // headings and completed work.
        for ([_]Phase{ .failed, .started, .progress, .completed }) |phase| {
            for (self.rows[0..self.count]) |*r| {
                if (r.phase != phase or self.lines >= height) continue;
                try self.render(out, r, width, now);
                if (phase == .failed and r.building) {
                    var budget = height -| self.lines;
                    try self.stepDetail(out, r, width, &budget);
                }
                if (phase == .failed and self.lines < height and r.diagnostic[0] != 0) {
                    const reason = std.mem.sliceTo(&r.diagnostic, 0);
                    try out.print("    └─ {s}\n", .{reason[0..@min(width - 8, reason.len)]});
                    self.lines += 1;
                }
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
    var detail_lines = height -| (self.count + self.consumers + 4);
    for ([_]Group{ .Runtime, .Images, .Services }) |group| {
        var labeled = false;
        for (self.rows[0..self.count]) |*r| {
            if (r.group != group) continue;
            if (!labeled) {
                try out.print("  {s}{s}{s}\n", .{ self.paint("\x1b[1m"), @tagName(group), self.paint("\x1b[0m") });
                self.lines += 1;
                labeled = true;
            }
            try self.render(out, r, width, now);
            if (r.phase == .progress and r.building) try self.stepDetail(out, r, width, &detail_lines);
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

test "resources stay separate from service rows and collapse on short displays" {
    const t = std.testing;
    var view = Terminal{ .project = "demo", .color = false, .start = 0, .running = 2, .kept = 1, .resumed = 1 };
    view.update(.{ .action = "keep", .phase = .completed, .name = "data" }, 100);
    view.update(.{ .action = "network", .phase = .completed, .name = "demo_default", .detail = "Connected" }, 100);
    for ([_]Str{ "data", "logs", "extra", "other" }) |name| {
        view.update(.{ .action = "volume", .phase = .completed, .name = name, .detail = "Reused" }, 100);
    }
    try t.expectEqual(1, view.count);
    var bytes: [1024]u8 = @splat(0);
    var out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 16, 90 }, 200, true);
    for ([_]Str{ "1 kept", "1 resumed", "demo_default", "Connected", "volume", "Reused", "+2 more resources" }) |part|
        try t.expect(std.mem.indexOf(u8, out.buffered(), part) != null);
    out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 4, 24 }, 300, true);
    try t.expectEqual(3, view.lines);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "…o_default") != null);
}

test "inline layers leave space for active services on a short display" {
    var view = Terminal{ .project = "demo", .color = false, .start = 0 };
    var buf: [4096]u8 = @splat(0);
    var out = Writer.fixed(&buf);
    view.update(.{ .name = "wick", .action = "engine" }, 0);
    for ([_]Str{ "first", "second", "third" }) |name| {
        view.update(.{
            .name = name,
            .action = "layer",
            .layer = "0123456789ab",
            .phase = .progress,
            .transfer = .{ .downloaded = 1, .total = 4, .layer = 1, .layers = 2, .cached = 0 },
        }, 0);
    }
    view.update(.{ .name = "web", .action = "start" }, 0);
    try view.frame(&out, .{ 11, 90 }, 500, false);
    try std.testing.expect(view.lines <= 10);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "web") != null);
    try std.testing.expectEqual(3, std.mem.count(u8, out.buffered(), "[▁·]"));
}

test "guest extraction reuses the service row and clears its bar at start" {
    var view = Terminal{ .project = "demo", .color = false, .start = 0 };
    var buf: [2048]u8 = @splat(0);
    var out = Writer.fixed(&buf);
    view.update(.{ .name = "db", .action = "start" }, 0);
    view.update(.{ .name = "db", .action = "extract", .phase = .progress, .detail = "Extracting", .current = 1 << 32, .total = 1 << 33 }, 100);
    try view.frame(&out, .{ 12, 96 }, 1100, false);
    try std.testing.expectEqual(1, view.count);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Extracting") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "50%  4096/8192 MiB") != null);
    try std.testing.expectEqual(0, view.extracted);
    view.update(.{ .name = "db", .action = "extract", .phase = .progress, .current = 1 << 33, .total = 1 << 33 }, 1900);
    view.update(.{ .name = "db", .action = "start", .phase = .completed }, 2000);
    try std.testing.expectEqual(0, view.rows[0].total);
    try std.testing.expectEqual(0, view.received);
    try view.frame(&out, .{ 12, 96 }, 2100, true);
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "8 GiB extracted\n"));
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
    view.update(.{ .action = "healthy", .name = "db", .phase = .progress, .probe = .{ .failures = 1, .retries = 2, .exit_code = 7 } }, 350);
    out = Writer.fixed(&buf);
    try view.frame(&out, .{ 18, 80 }, 350, false);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "Retrying - Exit code 7 (1/2 failed)") != null);
    view.update(.{ .action = "healthy", .name = "db", .phase = .failed, .detail = "DependencyNotHealthy", .retained = true, .probe = .{ .failures = 2, .retries = 2, .timeout_ms = 500 } }, 400);
    view.update(.{ .action = "dependency", .name = "web", .phase = .failed, .dependency = "db" }, 400);
    out = Writer.fixed(&buf);
    try view.frame(&out, .{ 9, 80 }, 400, true);
    for ([_]Str{ "Health check failed", "Timed out after 500 ms (2/2 failed)", "Blocked by db", "wick compose logs db" }) |expected| try t.expect(std.mem.indexOf(u8, out.buffered(), expected) != null);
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

const Size = struct {
    value: u128,
    pub fn format(self: Size, out: *Writer) !void {
        const units = [_]Str{ "B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" };
        var unit: usize = 0;
        var scale: u128 = 1;
        while (unit + 1 < units.len and self.value / scale >= 1024) : (unit += 1) scale *= 1024;
        const amount = self.value / scale;
        try out.print("{d}", .{amount});
        if (unit > 0 and amount < 10 and self.value % scale != 0) try out.print(".{d}", .{self.value % scale * 10 / scale});
        try out.print(" {s}", .{units[unit]});
    }
};
fn sizeOf(n: u128) Size {
    return .{ .value = n };
}

fn finishImage(self: *Terminal, r: *Row, e: Event) void {
    if (eq(u8, e.action, "cache")) {
        self.cached += 1;
        return;
    }
    const sample = r.transfer orelse return;
    if (sample.downloaded == 0) {
        self.cached += 1;
        copy(&r.status, "Cached");
        return;
    }
    self.pulled += 1;
    self.received += sample.downloaded;
    var buf: [96]u8 = @splat(0);
    const text = std.fmt.bufPrint(&buf, "Pulled  {f}", .{sizeOf(sample.downloaded)}) catch "Pulled";
    copy(&r.status, text);
}

fn aggregate(self: *const Terminal, out: *Writer, r: *const Row, span: usize, now: u64) !void {
    const sample = r.transfer.?;
    const percent: usize = @intCast(@as(u128, sample.downloaded) * 100 / sample.total);
    const elapsed = now -| (r.first_ms orelse now);
    const estimate = sample.estimate(elapsed);
    // One cell per manifest entry. The percentage weights bytes, not layers.
    const cells = @min(sample.layers, span - 7, 40);
    const remaining = span - cells - 7;
    try out.print("{d:>3}% ", .{percent});
    try self.layerMap(out, r, cells);
    var buf: [128]u8 = @splat(0);
    var text = Writer.fixed(&buf);
    if (estimate.remaining == 0) {
        try text.print("  {f}", .{sizeOf(sample.total)});
    } else {
        try text.print("  {f} left", .{sizeOf(estimate.remaining)});
    }
    if (text.buffered().len > remaining) return;
    var used = text.buffered().len;
    if (estimate.bytes_per_second) |rate| {
        try text.print("  {f}/s", .{sizeOf(rate)});
        if (text.buffered().len <= remaining) used = text.buffered().len;
        if (estimate.eta_seconds) |seconds| {
            if (seconds != 0) try text.print("  ETA {d}s", .{seconds});
            if (text.buffered().len <= remaining) used = text.buffered().len;
        }
    }
    try out.writeAll(text.buffered()[0..used]);
    const stats = used;
    try text.print("  {d}/{d} layers", .{ sample.layer, sample.layers });
    if (text.buffered().len <= remaining) used = text.buffered().len;
    if (sample.cached != 0) {
        try text.print("  {d} cached", .{sample.cached});
        if (text.buffered().len <= remaining) used = text.buffered().len;
    }
    if (used > stats) {
        try out.print("{s}{s}{s}", .{ self.paint("\x1b[2m"), text.buffered()[stats..used], self.paint("\x1b[0m") });
    }
}

fn heading(self: *Terminal, out: *Writer, width: usize, now: u64, final: bool) !void {
    var title_buf: [32]u8 = @splat(0);
    copy(&title_buf, self.project);
    const title = title_buf[0..@min(self.project.len, if (width < 52) width / 2 else @min(width - 32, 32))];
    try out.print("{s}◆ {s}{s}", .{ self.paint("\x1b[1;96m"), title, self.paint("\x1b[0m") });
    if (width >= 52) {
        if (self.failed) {
            try out.writeAll("  Failed  ");
        } else if (self.running) |n| {
            try out.print("  {d} running", .{n});
            var space = width -| (title.len + 32);
            for ([_]usize{ self.restarting, self.exited, self.recreated, self.kept, self.resumed }, [_]Str{ "restarting", "exited", "recreated", "kept", "resumed" }) |count, label| {
                if (count == 0 or space < label.len + 9) continue;
                try out.print(" · {d} {s}", .{ count, label });
                space -= label.len + 9;
            }
            try out.writeAll("  ");
        } else if (final and self.pulled + self.cached > 0) {
            try out.writeAll("  ");
        } else if (final) {
            try out.print("  {d} {s}  ", .{ self.completed, self.outcome });
        } else try out.writeAll("  ");

        try duration(out, now -| self.start);
    }
    try out.writeByte('\n');
    self.lines = 1;
}

test "replica labels use the same service color as log prefixes" {
    var view = Terminal{ .project = "demo", .color = true, .start = 0 };
    view.update(.{ .action = "start", .name = "api", .replica = 12, .phase = .started }, 0);
    var bytes: [1024]u8 = undefined;
    var out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 12, 90 }, 100, false);
    var needle: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&needle, "{s}api[12]", .{tint("api")});
    try std.testing.expect(std.mem.find(u8, out.buffered(), expected) != null);
}

test "build frame shows observed activity and preserves a cache summary" {
    var view = Terminal{ .project = "demo", .color = false, .start = 0 };
    var event = Event{ .action = "build", .name = "api" };
    view.update(event, 0);
    var sample = Build{
        .step = 3,
        .state = .running,
        .operation = "COPY",
        .task = "Copy files into image",
        .position = .{ .index = 2, .total = 5 },
        .observed = 4,
        .running = 1,
        .completed = 2,
        .cached = 1,
        .failed = 0,
        .limited = false,
        .discovered = true,
    };
    event.phase = .progress;
    event.build = sample;
    var detail: [96]u8 = undefined;
    event.detail = try std.fmt.bufPrint(&detail, "{f}", .{sample});
    view.update(event, 30);
    var bytes: [1024]u8 = undefined;
    var out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 12, 90 }, 100, false);
    for ([_]Str{ "2 done, 1 active, 1 cached", "#3 Running  [2/5] Copy files into image" }) |text|
        try std.testing.expect(std.mem.find(u8, out.buffered(), text) != null);
    for ([_]Str{ "oldest", "first", "second", "third" }) |line| try std.testing.expect(view.buildLog("api", 3, line));
    sample.step = 4;
    sample.command = "RUN npm ci";
    event.build = sample;
    view.update(event, 110);
    try std.testing.expect(view.buildLog("api", 4, "10%\r20%\r"));
    out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 20, 90 }, 120, false);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "oldest") == null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "│ first\n      │ second\n      │ third\n    #4 Running  [2/5] RUN npm ci\n      │ 20%") != null);
    sample.state = .done;
    event.build = sample;
    view.update(event, 130);
    out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 20, 90 }, 140, false);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "20%") == null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "third") != null);
    view.update(.{ .action = "build", .name = "api", .phase = .completed }, 200);
    out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 12, 90 }, 220, true);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "4 build steps, 1 cached") != null);
}

test "startup summary distinguishes restart backoff and exits from running services" {
    var view = Terminal{ .project = "demo", .color = false, .start = 0, .running = 0, .restarting = 2, .exited = 1 };
    view.update(.{ .name = "db", .action = "start", .phase = .completed }, 0);
    var bytes: [1024]u8 = undefined;
    var out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 12, 100 }, 100, true);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "0 running · 2 restarting · 1 exited") != null);
}

test "layer strip distinguishes cache hits, pulled, active and queued layers" {
    var view = Terminal{ .project = "demo", .color = false, .start = 0 };
    for ([_]Str{ "Already exists", "Pull complete", "Downloading" }, 1..) |status, i| {
        view.update(.{
            .name = "db",
            .action = "layer",
            .phase = .progress,
            .detail = status,
            .transfer = .{ .downloaded = 5, .total = 10, .layer = @intCast(i), .layers = 4, .cached = 1 },
        }, 10);
    }
    var bytes: [1024]u8 = @splat(0);
    var out = Writer.fixed(&bytes);
    try view.frame(&out, .{ 12, 90 }, 100, false);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "50% [▒█▁·]") != null);
    out = Writer.fixed(&bytes);
    view.update(.{
        .name = "db",
        .action = "layer",
        .phase = .progress,
        .detail = "Downloading",
        .current = 5,
        .total = 10,
        .transfer = .{ .downloaded = 8, .total = 10, .layer = 3, .layers = 4, .cached = 1 },
    }, 300);
    try view.frame(&out, .{ 12, 90 }, 300, false);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "80% [▒█▄·]") != null);
}
