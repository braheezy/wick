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
    queue_ns: u64 = 0,
    service_ns: u64 = 0,
    delivery_ns: u64 = 0,
};

submitted: Time = .zero,
started: Time = .zero,
finished: Time = .zero,
totals: [std.enums.values(Op).len]Total = @splat(.{}),
spin_hits: u64 = 0,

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

pub fn record(self: *Handoff, input: []const u8, published: Time) void {
    const total = &self.totals[@backingInt(classify(input))];
    total.calls +|= 1;
    total.queue_ns +|= @intCast(self.submitted.durationTo(self.started).toNanoseconds());
    total.service_ns +|= @intCast(self.started.durationTo(self.finished).toNanoseconds());
    total.delivery_ns +|= @intCast(self.finished.durationTo(published).toNanoseconds());
}

// Read only after the worker has joined.
pub fn report(self: *const Handoff) void {
    std.log.info("tree handoff spin_hits={d}", .{self.spin_hits});
    for (std.enums.values(Op), self.totals) |op, total| {
        if (total.calls == 0) continue;
        std.log.info("tree handoff {s} calls={d} queue_ns={d} service_ns={d} delivery_ns={d}", .{
            @tagName(op), total.calls, total.queue_ns, total.service_ns, total.delivery_ns,
        });
    }
}

test "handoff times partition each submission and tolerate truncated headers" {
    var trace = Handoff{
        .submitted = .{ .nanoseconds = 1 },
        .started = .{ .nanoseconds = 4 },
        .finished = .{ .nanoseconds = 9 },
    };
    const input = fs.Input{ .opcode = abi.FUSE_READ };
    var request: [@sizeOf(fs.Input) + 16]u8 = @splat(0);
    @memcpy(request[0..@sizeOf(fs.Input)], std.mem.asBytes(&input));
    trace.record(&request, .{ .nanoseconds = 16 });
    trace.record("x", .{ .nanoseconds = 16 });
    const read = trace.totals[@backingInt(Op.read)];
    try std.testing.expectEqual(3, read.queue_ns);
    try std.testing.expectEqual(5, read.service_ns);
    try std.testing.expectEqual(7, read.delivery_ns);
    try std.testing.expectEqual(1, trace.totals[@backingInt(Op.other)].calls);
}
