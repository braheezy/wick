// Wick health waits v1. RFC 9110 section 15.2 and RFC 2518 section 10.1.
// Only the opt-in subscriber receives 102s before the final 204 or 409.
// Never transport command arguments, environment or probe output.
const std = @import("std");
const health = @import("../container/health.zig");
const Sample = @This();
pub const request = "X-Wick-Health: 1";
pub const header = "HTTP/1.1 102 Processing\r\nX-Wick-Health: ";
pub const Reason = enum { probe, disabled, stopped, busy, restarting };
reason: Reason = .probe,
failures: u32 = 0,
retries: u16 = 0,
exit_code: ?u8 = null,
timeout_ms: ?u32 = null,

pub fn retrying(self: Sample) bool {
    return self.reason == .probe and self.failures < self.retries;
}

pub fn decode(bytes: []const u8) !Sample {
    if (bytes.len > 160) return error.BadHealthMessage;
    var scratch: [1024]u8 = @splat(0);
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const sample = std.json.parseFromSliceLeaky(Sample, fixed.allocator(), bytes, .{}) catch return error.BadHealthMessage;
    if (sample.reason == .restarting) {
        if (sample.retries == 0 or sample.failures < sample.retries or sample.exit_code == null or sample.timeout_ms != null) return error.BadHealthMessage;
    } else if (sample.reason != .probe) {
        if (!std.meta.eql(sample, Sample{ .reason = sample.reason })) return error.BadHealthMessage;
    } else {
        if (sample.failures == 0 or sample.retries == 0 or sample.exit_code == 0) return error.BadHealthMessage;
        if (sample.timeout_ms) |ms| {
            if (sample.exit_code != null or ms == 0 or ms > health.max_ms) return error.BadHealthMessage;
        }
    }
    return sample;
}

pub fn format(self: Sample, out: *std.Io.Writer) !void {
    switch (self.reason) {
        .restarting => return out.print("Exited {d} times before readiness (last exit {d})", .{ self.failures, self.exit_code.? }),
        .disabled => return out.writeAll("No health check configured"),
        .stopped => return out.writeAll("Container stopped before readiness"),
        .busy => return out.writeAll("Another client is waiting for health"),
        .probe => {},
    }
    if (self.timeout_ms) |ms| {
        try out.print("Timed out after {d} ms", .{ms});
    } else if (self.exit_code) |code| {
        try out.print("Exit code {d}", .{code});
    } else try out.writeAll("Probe failed");
    if (self.failures > self.retries) {
        try out.print(" ({d} consecutive failures)", .{self.failures});
    } else try out.print(" ({d}/{d} failed)", .{ self.failures, self.retries });
}

test "reject inconsistent and untrusted probe details" {
    for ([_][]const u8{
        "{}",
        "{\"reason\":\"busy\",\"failures\":1}",
        "{\"failures\":1,\"retries\":2,\"exit_code\":0}",
        "{\"failures\":1,\"retries\":2,\"exit_code\":124,\"timeout_ms\":500}",
        "{\"failures\":1,\"retries\":2,\"output\":\"arbitrary\"}",
    }) |bad| try std.testing.expectError(error.BadHealthMessage, decode(bad));
}
