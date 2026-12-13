// Scale extension of Wick v3. Each event carries one or four 16 KiB
// batches. The first event yields the console to the verified index job.
const std = @import("std");
const wire = @import("binary.zig");
const Stream = @This();

burst: bool,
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
    self.phase = .sending;
}

pub fn accept(self: *Stream, reply: []u8) !usize {
    if (self.phase != .sending or self.receiver.used < wire.header) return error.NoStreamCredit;
    const event = try wire.Event.decode(self.receiver.bytes[0..wire.header]);
    const size: usize = if (self.burst) wire.batch * wire.depth else wire.batch;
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
    if (self.sequence == 64) self.phase = .killed;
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
