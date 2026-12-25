// Wick ImageCreate extension v1, requested with X-Wick-Pull: aggregate.
// Only registry layer payload counts. Cache hits consume no transfer bytes.
const std = @import("std");
const Transfer = @This();
downloaded: u64,
total: u64,
layer: u8,
layers: u8,
cached: u8,

pub fn validate(self: Transfer) !void {
    if (self.layer == 0 or self.layer > self.layers or self.cached > self.layer or self.downloaded > self.total)
        return error.InvalidPullMessage;
}

pub const Estimate = struct {
    remaining: u64,
    bytes_per_second: ?u64 = null,
    eta_seconds: ?u64 = null,
};

// A time sample from the first transfer includes inter-layer stalls.
// Round ETA up and never show zero seconds for unfinished work.
pub fn estimate(self: Transfer, elapsed_ms: u64) Estimate {
    var result = Estimate{ .remaining = self.total - self.downloaded };
    if (elapsed_ms < 250 or self.downloaded == 0) return result;
    const speed = @as(u128, self.downloaded) * 1000 / elapsed_ms;
    if (speed == 0 or speed > std.math.maxInt(u64)) return result;
    result.bytes_per_second = @intCast(speed);
    result.eta_seconds = @intCast((result.remaining + speed - 1) / speed);
    return result;
}

test "transfer estimates use actual elapsed time and reject impossible counters" {
    const t = std.testing;
    var sample = Transfer{ .downloaded = 100, .total = 301, .layer = 2, .layers = 4, .cached = 1 };
    try t.expect(sample.estimate(20).eta_seconds == null);
    try t.expectEqual(3, sample.estimate(1000).eta_seconds.?);
    try t.expectEqual(50, sample.estimate(2000).bytes_per_second.?);
    sample.downloaded = 302;
    try t.expectError(error.InvalidPullMessage, sample.validate());
}
