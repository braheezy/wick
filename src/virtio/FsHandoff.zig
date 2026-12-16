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
    const total = &self.totals[@backingInt(classify(input))];
    total.calls +|= 1;
    total.input_bytes +|= input.len;
    total.reply_bytes +|= written;
    total.queue_ns +|= @intCast(self.submitted.durationTo(self.started).toNanoseconds());
    total.service_ns +|= @intCast(self.started.durationTo(self.finished).toNanoseconds());
    total.delivery_ns +|= @intCast(self.finished.durationTo(published).toNanoseconds());
    total.publish_ns +|= @intCast(self.publishing.durationTo(published).toNanoseconds());
    total.park_ns +|= self.park_ns;
    total.parks +|= self.parks;
    self.park_ns = 0;
    self.parks = 0;
}

// Read only after the worker has joined.
pub fn report(self: *const Handoff) void {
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
