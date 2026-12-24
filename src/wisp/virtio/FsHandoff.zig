// One request in flight. The submission and completion events transfer
// ownership of these timestamps along with the staging buffers.
const Handoff = @This();
const std = @import("std");
const fs = @import("fs.zig");
const abi = fs.abi;
const Time = std.Io.Timestamp;
const Op = enum { lookup, getattr, open, read, release, forget, readdirplus, other };
const Total = struct {
    calls: u64 = 0,
    input_bytes: u64 = 0,
    reply_bytes: u64 = 0,
    queue_ns: u64 = 0,
    service_ns: u64 = 0,
    delivery_ns: u64 = 0,
    publish_ns: u64 = 0,
    park_ns: u64 = 0,
    parks: u64 = 0,
};

const Gap = struct {
    exits: u64 = 0,
    run_ns: u64 = 0,
    park_ns: u64 = 0,
};

const Run = struct {
    node: u64,
    start: Time,
    end: Time,
    total: Total = .{},
    gap: Gap = .{},
};

submitted: Time = .zero,
started: Time = .zero,
finished: Time = .zero,
totals: [std.enums.values(Op).len]Total = @splat(.{}),
spin_hits: u64 = 0,
spin_attempts: u64 = 0,
// Owner-only fields. Parking can overlap service as well as delivery.
park_ns: u64 = 0,
parks: u64 = 0,
publishing: Time = .zero,
active: bool = false,
runs: [8]Run = undefined,
run_count: usize = 0,
pending_gap: Gap = .{},

// Owner only, while the FS worker has no request. Commit these intervals
// only when another full read continues this pass, excluding the idle tail.
pub fn recordGap(self: *Handoff, start: Time, exited: Time, parked: Time) void {
    std.debug.assert(self.active);
    self.pending_gap.exits +|= 1;
    self.pending_gap.run_ns +|= @intCast(start.durationTo(exited).toNanoseconds());
    self.pending_gap.park_ns +|= @intCast(exited.durationTo(parked).toNanoseconds());
}

fn classify(input: []const u8) Op {
    if (input.len < @sizeOf(fs.Input)) return .other;
    return switch (fs.decode(fs.Input, input[0..@sizeOf(fs.Input)]).opcode) {
        abi.FUSE_LOOKUP => .lookup,
        abi.FUSE_GETATTR => .getattr,
        abi.FUSE_OPEN => .open,
        abi.FUSE_READ => .read,
        abi.FUSE_RELEASE => .release,
        abi.FUSE_FORGET, abi.FUSE_BATCH_FORGET => .forget,
        abi.FUSE_READDIRPLUS => .readdirplus,
        else => .other,
    };
}

// Count staged FUSE bytes including headers, excluding virtqueue descriptors.
pub fn record(self: *Handoff, input: []const u8, written: u32, published: Time) void {
    const op = classify(input);
    self.add(&self.totals[@backingInt(op)], input.len, written, published);
    if (op == .open or op == .release) self.active = false;
    if (op == .read and written == fs.Reply.size_max)
        self.recordRun(input, written, published);
    self.park_ns = 0;
    self.parks = 0;
}

// A serial file pass starts at offset zero. Linux can submit readahead
// out of order. Count full replies on that node until another open,
// release or restart. Only compare runs with the expected byte count.
fn recordRun(self: *Handoff, input: []const u8, written: u32, published: Time) void {
    const prefix = @sizeOf(fs.Input);
    if (input.len != prefix + @sizeOf(abi.fuse_read_in)) return;
    const header = fs.decode(fs.Input, input[0..prefix]);
    if (header.len != input.len or header.total_extlen != 0) return;
    const read = fs.decode(abi.fuse_read_in, input[prefix..]);
    if (read.size != fs.Reply.payload_max) return;
    if (read.offset > std.math.maxInt(u64) - fs.Reply.payload_max) return;
    if (read.offset == 0) {
        self.active = false;
        self.pending_gap = .{};
        if (self.run_count == self.runs.len) return;
        self.runs[self.run_count] = .{
            .node = header.nodeid,
            .start = self.submitted,
            .end = published,
        };
        self.run_count += 1;
        self.active = true;
    }
    if (!self.active) return;
    const run = &self.runs[self.run_count - 1];
    if (run.node != header.nodeid) return;
    run.gap.exits +|= self.pending_gap.exits;
    run.gap.run_ns +|= self.pending_gap.run_ns;
    run.gap.park_ns +|= self.pending_gap.park_ns;
    self.pending_gap = .{};
    run.end = published;
    self.add(&run.total, input.len, written, published);
}

fn add(self: *const Handoff, total: *Total, length: usize, written: u32, published: Time) void {
    total.calls +|= 1;
    total.input_bytes +|= length;
    total.reply_bytes +|= written;
    total.queue_ns +|= @intCast(self.submitted.durationTo(self.started).toNanoseconds());
    total.service_ns +|= @intCast(self.started.durationTo(self.finished).toNanoseconds());
    total.delivery_ns +|= @intCast(self.finished.durationTo(published).toNanoseconds());
    total.publish_ns +|= @intCast(self.publishing.durationTo(published).toNanoseconds());
    total.park_ns +|= self.park_ns;
    total.parks +|= self.parks;
}

// Read only after the worker has joined.
pub fn report(self: *const Handoff) void {
    for (self.runs[0..self.run_count], 0..) |run, i| {
        const t = run.total;
        const span_ns = run.start.durationTo(run.end).toNanoseconds();
        const gaps_ns = span_ns - t.queue_ns - t.service_ns - t.delivery_ns;
        std.log.info("tree read_run={d} calls={d} span_ns={d} queue_ns={d} service_ns={d}" ++
            " delivery_ns={d} publish_ns={d} gaps_ns={d}" ++
            " gap_exits={d} gap_run_ns={d} gap_park_ns={d}", .{
            i,             t.calls,        span_ns,         t.queue_ns, t.service_ns, t.delivery_ns, t.publish_ns, gaps_ns,
            run.gap.exits, run.gap.run_ns, run.gap.park_ns,
        });
    }
    std.debug.assert(self.spin_hits <= self.spin_attempts);
    std.log.info("tree handoff spin_hits={d} spin_attempts={d}", .{
        self.spin_hits, self.spin_attempts,
    });
    for (std.enums.values(Op), self.totals) |op, total| {
        if (total.calls == 0) continue;
        std.log.info("tree handoff {s} calls={d} queue_ns={d} service_ns={d} delivery_ns={d}" ++
            " input_bytes={d} reply_bytes={d} publish_ns={d} park_ns={d} parks={d}", .{
            @tagName(op),      total.calls,       total.queue_ns,   total.service_ns, total.delivery_ns,
            total.input_bytes, total.reply_bytes, total.publish_ns, total.park_ns,    total.parks,
        });
    }
}

test "handoff times partition each submission and tolerate truncated headers" {
    var trace = Handoff{
        .submitted = .{ .nanoseconds = 1 },
        .started = .{ .nanoseconds = 4 },
        .finished = .{ .nanoseconds = 9 },
        .publishing = .{ .nanoseconds = 11 },
        .park_ns = 6,
        .parks = 2,
    };
    const input = fs.Input{ .opcode = abi.FUSE_READ };
    var request: [@sizeOf(fs.Input) + 16]u8 = @splat(0);
    @memcpy(request[0..@sizeOf(fs.Input)], std.mem.asBytes(&input));
    trace.record(&request, 123, .{ .nanoseconds = 16 });
    trace.record("x", 0, .{ .nanoseconds = 16 });
    const read = trace.totals[@backingInt(Op.read)];
    try std.testing.expectEqual(request.len, read.input_bytes);
    try std.testing.expectEqual(123, read.reply_bytes);
    try std.testing.expectEqual(0, trace.totals[@backingInt(Op.other)].reply_bytes);
    try std.testing.expectEqual(3, read.queue_ns);
    try std.testing.expectEqual(5, read.service_ns);
    try std.testing.expectEqual(7, read.delivery_ns);
    try std.testing.expectEqual(5, read.publish_ns);
    try std.testing.expectEqual(6, read.park_ns);
    try std.testing.expectEqual(2, read.parks);
    try std.testing.expectEqual(0, trace.totals[@backingInt(Op.other)].parks);
    try std.testing.expectEqual(1, trace.totals[@backingInt(Op.other)].calls);
}

test "sequential read traces bound runs and separate refills" {
    const t = std.testing;
    const prefix = @sizeOf(fs.Input);
    var packet: [prefix + @sizeOf(abi.fuse_read_in)]u8 = undefined;
    const header = fs.Input{ .opcode = abi.FUSE_READ, .nodeid = 2, .len = packet.len };
    @memcpy(packet[0..prefix], std.mem.asBytes(&header));
    var read = abi.fuse_read_in{ .size = fs.Reply.payload_max };
    var trace = Handoff{};
    const full = fs.Reply.size_max;
    trace.record(packet[0..prefix], full, .zero);
    try t.expectEqual(0, trace.run_count);
    const size = fs.Reply.payload_max;
    for ([_]u64{ 0, std.math.maxInt(u64), size * 2, size, 0 }) |offset| {
        read.offset = offset;
        @memcpy(packet[prefix..], std.mem.asBytes(&read));
        trace.record(&packet, full, .zero);
        trace.recordGap(.{ .nanoseconds = 1 }, .{ .nanoseconds = 4 }, .{ .nanoseconds = 6 });
    }
    try t.expectEqual(2, trace.run_count);
    try t.expectEqual(3, trace.runs[0].total.calls);
    // The malformed offset does not end a run. Exclude the interval
    // preceding the next offset-zero request and the final idle tail.
    try t.expectEqual(3, trace.runs[0].gap.exits);
    try t.expectEqual(9, trace.runs[0].gap.run_ns);
    try t.expectEqual(6, trace.runs[0].gap.park_ns);
    try t.expectEqual(0, trace.runs[1].gap.exits);
    try t.expectEqual(1, trace.runs[1].total.calls);
    for (0..10) |_| trace.record(&packet, full, .zero);
    try t.expectEqual(trace.runs.len, trace.run_count);
}
