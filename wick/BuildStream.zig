// Scale extension of Wick v3. Each event carries one or four 16 KiB
// batches. The first event yields the console to the verified index job.
const std = @import("std");
const wire = @import("binary.zig");
const Stream = @This();
const c = @import("c");

burst: bool,
preempt: bool = false,
adaptive: bool = false,
window: bool = false,
full_at: u64 = 0,
paused: bool = false,
receiver: wire.Receiver = .{},
phase: enum { idle, sending, result, killed } = .idle,
generation: u8 = '@',
sequence: u32 = 0,
peak: usize = 0,
package: [32]u8 = undefined,

pub fn begin(self: *Stream, generation: u8) void {
    std.debug.assert(self.phase == .idle and generation == self.generation + 1);
    self.generation = generation;
    self.sequence = 0;
    self.window = false;
    self.full_at = 0;
    self.paused = false;
    self.phase = .sending;
}

pub fn accept(self: *Stream, reply: []u8) !usize {
    if (self.phase != .sending or self.receiver.used < wire.header) return error.NoStreamCredit;
    const event = try wire.Event.decode(self.receiver.bytes[0..wire.header]);
    const size = self.creditBytes();
    if (self.sequence >= 64) return error.NoStreamCredit;
    if (event.id != self.generation or event.value != self.sequence) return error.StaleStream;
    if (event.payload() != size or self.receiver.used != wire.header + size) return error.BadBatch;
    var expected: [wire.record]u8 = undefined;
    for (0..size / wire.record) |index| {
        const offset = wire.header + index * wire.record;
        wire.fill(&expected, (@as(u32, self.generation) << 16) | (self.sequence + @as(u32, @intCast(index))));
        if (self.sequence == 0 and index == 0) {
            self.package = self.receiver.bytes[offset + 4 ..][0..32].*;
            expected[4..36].* = self.package;
        }
        if (!std.mem.eql(u8, &expected, self.receiver.bytes[offset..][0..wire.record])) return error.BadRecord;
    }
    self.peak = @max(self.peak, self.receiver.used);
    if (self.sequence == 0) self.phase = .result;
    self.sequence += @intCast(size / wire.record);
    if (self.sequence == 64 and !self.preempt) self.phase = .killed;
    const op: u8 = if (self.phase == .killed) 'K' else 'B';
    return (try std.fmt.bufPrint(reply, "1 {c} {c} {d}\n", .{ op, self.generation, self.sequence })).len;
}

test "stream rejects wrong run, wrong sequence, corruption and revoked credit" {
    var stream = Stream{ .burst = false };
    stream.begin('A');
    var reply: [32]u8 = undefined;
    var event = wire.Event{ .kind = .data, .id = 'B', .value = 0 };
    stream.receiver.used = wire.header + wire.batch;
    const header = stream.receiver.bytes[0..wire.header];
    event.encode(header);
    try std.testing.expectError(error.StaleStream, stream.accept(&reply));
    event.id = 'A';
    event.value = 4;
    event.encode(header);
    try std.testing.expectError(error.StaleStream, stream.accept(&reply));
    event.value = 0;
    event.encode(header);
    @memset(stream.receiver.bytes[wire.header..], 0);
    try std.testing.expectError(error.BadRecord, stream.accept(&reply));
    for (0..4) |i| wire.fill(stream.receiver.bytes[wire.header + i * wire.record ..][0..wire.record], ('A' << 16) + @as(u32, @intCast(i)));
    _ = try stream.accept(&reply);
    try std.testing.expectError(error.NoStreamCredit, stream.accept(&reply));
}

// One uncommitted payload (including its unsent suffix) and two full
// producer pipes. Do not double-count the host copy of the same payload.
pub fn discardedBytes(self: *const Stream) usize {
    return self.creditBytes() + 2 * wire.record;
}

pub fn creditBytes(self: *const Stream) usize {
    const credits: wire.Credits = if (self.adaptive) .adaptive else if (self.burst) .large else .small;
    return credits.records(self.sequence) * wire.record;
}

// The owner never publishes this last event to the worker. An incomplete
// record is stopped at a known byte count. A running sender must finish
// its one granted frame before the line parser can own TX again.
pub fn append(self: *Stream, bytes: []const u8) !bool {
    if (self.phase != .sending) return error.NoStreamCredit;
    const complete = try self.receiver.append(bytes);
    if (!self.preempt or self.sequence != 64) return complete;
    if (complete) self.full_at = c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW);
    if (self.receiver.used >= wire.header + wire.tail and !self.window) {
        const event = try wire.Event.decode(self.receiver.bytes[0..wire.header]);
        if (event.id != self.generation or event.value & ~wire.pause_flag != 64 or event.payload() != self.creditBytes())
            return error.StaleStream;
        self.paused = event.value & wire.pause_flag != 0;
        self.window = true;
        std.log.info("cancel_window={c}", .{self.generation});
    }
    return false;
}

pub fn revoke(self: *Stream, id: u8) !bool {
    if (!self.preempt or !self.window or self.phase != .sending or self.generation != id or self.sequence != 64)
        return error.StaleStream;
    const target = wire.header + (if (self.paused) @as(usize, wire.tail) else self.creditBytes());
    if (self.receiver.used < target) return false;
    if (self.receiver.used != target) return error.ExcessBytes;
    self.peak = @max(self.peak, target);
    self.receiver.used = 0;
    self.phase = .killed;
    return true;
}

test "revoke drains one granted frame and rejects stale or late fragments" {
    var s = Stream{ .burst = true, .preempt = true, .adaptive = true };
    s.begin('A');
    try std.testing.expectEqual(wire.batch, s.creditBytes());
    s.sequence = 64;
    var data: [wire.maximum]u8 = @splat(0);
    var event = wire.Event{ .kind = .burst, .id = 'A', .value = 64 | wire.pause_flag };
    event.encode(data[0..wire.header]);
    const cut = wire.header + wire.tail;
    try std.testing.expect(!try s.append(data[0..cut]));
    try std.testing.expectError(error.StaleStream, s.revoke('B'));
    try std.testing.expect(try s.revoke('A'));
    try std.testing.expectError(error.NoStreamCredit, s.append(data[cut..]));
    s.phase = .idle;
    s.begin('B');
    s.sequence = 64;
    try std.testing.expectError(error.StaleStream, s.append(data[0..cut]));
    s.receiver.used = 0;
    event.id = 'B';
    event.value = 64;
    event.encode(data[0..wire.header]);
    try std.testing.expect(!try s.append(data[0..cut]));
    try std.testing.expect(!try s.revoke('B'));
    try std.testing.expect(!try s.append(data[cut..]));
    try std.testing.expect(try s.revoke('B'));
    try std.testing.expectEqual(0, s.receiver.used);
}
