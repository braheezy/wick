// Scale extension of Wick v3. Each event carries one or four 16 KiB
// batches. The first event yields the console to the verified index job.
const std = @import("std");
const wire = @import("../transport/binary.zig");
const Stream = @This();
const c = @import("c");

burst: bool,
framing: ?*Framing = null,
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
    if (self.framing) |f| {
        f.records = 0;
        f.partial = false;
        f.ended = false;
        f.stale = false;
        f.interrupted = false;
    }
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
    if (self.framing) |f| return if (f.retire) (f.retired_records + 2) * wire.record else 3 * wire.record;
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
    if (self.framing) |f| {
        if (f.retire) {
            f.revoked_at = f.wire_bytes;
        } else f.cancel();
        self.receiver.used = 0;
        self.phase = .killed;
        return true;
    }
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

// Owner-only decoder. A retired tail is never fed to the line parser.
// At most one stale record from the preceding generation can be skipped.
pub const Framing = struct {
    retire: bool = false,
    stop: bool = false,
    records: usize = 0,
    partial: bool = false,
    ended: bool = false,
    revoked_at: usize = 0,
    late_bytes: usize = 0,
    retired_records: usize = 0,
    wire_bytes: usize = 0,
    chunks: usize = 0,
    decoder: wire.Fragment = .{},
    draining: bool = false,
    remaining: usize = 0,
    stale: bool = false,
    interrupted: bool = false,
    skipped: usize = 0,
    stalls: usize = 0,

    fn cancel(self: *Framing) void {
        self.decoder = .{};
        self.draining = true;
        self.remaining = wire.Fragment.maximum_bytes + 1;
    }
};

// A grant owns the decoder until an empty frame separates its discarded
// suffix from exit. Even after revoke, validate each remaining tag in order.
fn retiringRecord(self: *Stream, f: *Framing, input: []const u8, pos: *usize) !void {
    const decoded = try f.decoder.consume(input, pos);
    // Schedule the last three continuing requests after the full grant
    // to sample buffered arrival for each cut even on a fast listener.
    const buffered = self.generation >= 'P' and self.generation % 2 == 0;
    if (!buffered and self.phase == .sending and !self.window and
        f.records == wire.Fragment.cutRecord(self.generation))
    {
        self.window = true;
        std.log.info("cancel_window={c}", .{self.generation});
    }
    const frame = decoded orelse {
        if (f.records == 16 or f.partial) return error.ExcessBytes;
        return;
    };
    if (frame.len == 0) {
        // An early boundary is legal only after the cut and a whole group.
        const early = f.stop and f.records > wire.Fragment.cutRecord(self.generation) and
            f.records % 4 == 0;
        if (self.phase != .killed or (!early and !f.partial and f.records != 16))
            return error.BadControl;
        f.ended = true;
        f.retired_records = f.records;
        // The separator and optional partial-frame terminator are control.
        const through_separator = f.wire_bytes - (input.len - pos.*);
        const delimiters: usize = if (f.partial) 2 else 1;
        f.late_bytes = through_separator - f.revoked_at - delimiters;
        return;
    }
    if (f.records == 16 or f.partial) return error.ExcessBytes;
    const tag = wire.Fragment.tag(self.generation, @intCast(64 + f.records));
    const prefix = @min(frame.len, tag.len);
    if (!std.mem.eql(u8, frame[0..prefix], tag[0..prefix])) return error.StaleStream;
    if (frame.len != wire.Fragment.prefix + wire.record) {
        if (self.phase != .killed or f.records != wire.Fragment.cutRecord(self.generation))
            return error.BadFragment;
        f.partial = true;
    }
    f.records += 1;
    if (f.records == 16 and !f.partial) {
        self.full_at = c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW);
        if (buffered) {
            self.window = true;
            std.log.info("cancel_window={c}", .{self.generation});
        }
    }
}

pub fn fragment(self: *Stream, input: []const u8) !?[]const u8 {
    const f = self.framing.?;
    f.wire_bytes +|= input.len;
    f.chunks +|= 1;
    var pos: usize = 0;
    while (pos < input.len) {
        if (f.retire and self.sequence == 64 and !f.ended) {
            try self.retiringRecord(f, input, &pos);
            continue;
        }
        if (self.phase == .killed and f.draining) {
            if (f.remaining == 0) return error.LongFragment;
            f.remaining -= 1;
            if (input[pos] == 0) f.draining = false;
            pos += 1;
            continue;
        }
        if (self.phase == .sending and self.sequence == 64 and !self.window) {
            self.window = true;
            std.log.info("cancel_window={c}", .{self.generation});
        }
        const frame = try f.decoder.consume(input, &pos) orelse return null;
        if (self.phase == .killed or self.phase == .result) {
            if (self.phase == .killed and frame.len == 0 and f.remaining != 0) {
                f.remaining = 0;
                continue;
            }
            if (self.phase == .result and !f.interrupted) {
                // Abort a prefix without borrowing any of the result bytes.
                const next = wire.Fragment.tag(self.generation, @intCast(self.sequence));
                if (frame.len == 0 or frame.len >= next.len or !std.mem.startsWith(u8, &next, frame))
                    return error.BadPrefix;
                f.interrupted = true;
                f.stalls += 1;
                continue;
            }
            if (pos != input.len or frame.len == 0 or frame.len > 32) return error.BadControl;
            return frame;
        }
        if (self.phase != .sending or frame.len != wire.Fragment.prefix + wire.record)
            return error.BadFragment;
        if (!f.stale and self.sequence == 0 and self.receiver.used == 0 and self.generation > 'A') {
            const stale = if (f.retire) wire.Fragment.stderrAfter(f.retired_records) else 65;
            if (std.mem.eql(u8, frame[0..4], &wire.Fragment.tag(self.generation - 1, stale))) {
                f.stale = true;
                f.skipped += 1;
                continue;
            }
        }
        if (self.full_at != 0) return error.ExcessBytes;
        if (self.receiver.used == 0) {
            const event = wire.Event{
                .kind = if (self.creditBytes() == wire.batch) .data else .burst,
                .id = self.generation,
                .value = self.sequence,
            };
            event.encode(self.receiver.bytes[0..wire.header]);
            self.receiver.used = wire.header;
        }
        const offset = self.receiver.used;
        const index = self.sequence + (offset - wire.header) / wire.record;
        if (index > 64 or !std.mem.eql(u8, frame[0..4], &wire.Fragment.tag(self.generation, @intCast(index))))
            return error.StaleStream;
        if (self.sequence == 64) {
            self.full_at = c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW);
            continue;
        }
        if (offset > wire.maximum - wire.record) return error.ExcessBytes;
        @memcpy(self.receiver.bytes[offset..][0..wire.record], frame[wire.Fragment.prefix..]);
        self.receiver.used += wire.record;
        if (self.receiver.used == wire.header + self.creditBytes()) {
            if (pos != input.len) return error.ExcessBytes;
            return "";
        }
    }
    return null;
}

test "retirement resynchronizes at every cut including an unfinished escape" {
    var framing = Framing{};
    var stream = Stream{ .burst = false, .adaptive = true, .preempt = true, .framing = &framing };
    var payload: [wire.record]u8 = undefined;
    wire.fill(&payload, ('A' << 16) | 64);
    var storage: [wire.Fragment.maximum_bytes]u8 = undefined;
    const bytes = wire.Fragment.encode(&storage, 'A', 64, &payload);
    for (1..bytes.len) |cut| {
        stream.generation = 'A';
        stream.phase = .sending;
        stream.sequence = 64;
        stream.window = true;
        stream.full_at = 0;
        try std.testing.expect(try stream.fragment(bytes[0..cut]) == null);
        try std.testing.expect(try stream.revoke('A'));
        if (cut % 2 == 0) try std.testing.expect(try stream.fragment(bytes[cut..]) == null);
        const exit = (try stream.fragment("\x001 X A 137\x00")).?;
        try std.testing.expectEqualStrings("1 X A 137", exit);
        try std.testing.expectEqual(0, stream.receiver.used);
    }
}

test "only one retired record can precede the new job and no bytes enter the grant" {
    var framing = Framing{};
    var stream = Stream{ .burst = false, .framing = &framing, .generation = 'A' };
    stream.begin('B');
    const payload: [wire.record]u8 = @splat(1);
    var storage: [wire.Fragment.maximum_bytes]u8 = undefined;
    const stale = wire.Fragment.encode(&storage, 'A', 65, &payload);
    try std.testing.expect(try stream.fragment(stale) == null);
    try std.testing.expectEqual(0, stream.receiver.used);
    try std.testing.expectError(error.StaleStream, stream.fragment(stale));
}

test "coalesced records complete exactly one grant even across a split header" {
    var bytes: [4 * wire.Fragment.maximum_bytes + 1]u8 = undefined;
    var used: usize = 0;
    for (0..4) |i| {
        var payload: [wire.record]u8 = undefined;
        wire.fill(&payload, ('A' << 16) + @as(u32, @intCast(i)));
        used += wire.Fragment.encode(bytes[used..][0..wire.Fragment.maximum_bytes], 'A', @intCast(i), &payload).len;
    }
    bytes[used] = 'F';
    for ([_]bool{ false, true }) |excess| {
        var framing = Framing{};
        var stream = Stream{ .burst = false, .adaptive = true, .framing = &framing };
        stream.begin('A');
        try std.testing.expect(try stream.fragment(bytes[0..3]) == null);
        if (excess) {
            try std.testing.expectError(error.ExcessBytes, stream.fragment(bytes[3 .. used + 1]));
            continue;
        }
        try std.testing.expectEqualStrings("", (try stream.fragment(bytes[3..used])).?);
        try std.testing.expectEqual(used, framing.wire_bytes);
        try std.testing.expectEqual(2, framing.chunks);
        var reply: [32]u8 = undefined;
        const len = try stream.accept(&reply);
        try std.testing.expectEqualStrings("1 B A 4\n", reply[0..len]);
    }
}

test "revoked grant consumes a split escape and stops after sixteen records" {
    var f = Framing{ .retire = true };
    var s = Stream{ .burst = false, .adaptive = true, .preempt = true, .framing = &f };
    s.begin('A');
    s.sequence = 64;
    const data: [wire.record]u8 = @splat(0);
    var buf: [wire.Fragment.maximum_bytes]u8 = undefined;
    for (0..16) |i| {
        const frame = wire.Fragment.encode(&buf, 'A', @intCast(64 + i), &data);
        if (i == 0) {
            try std.testing.expect(try s.fragment(frame[0..5]) == null);
            try std.testing.expect(try s.revoke('A'));
            try std.testing.expect(try s.fragment(frame[5..]) == null);
        } else try std.testing.expect(try s.fragment(frame) == null);
    }
    try std.testing.expectEqual(0, s.receiver.used);
    try std.testing.expectEqualStrings("1 X A 137", (try s.fragment("\x001 X A 137\x00")).?);
    try std.testing.expectEqual(16 * wire.Fragment.maximum_bytes - 5, f.late_bytes);
    try std.testing.expectEqual(18 * wire.record, s.discardedBytes());
    s.phase = .idle;
    s.begin('B');
    try std.testing.expectError(error.StaleStream, s.fragment(&buf));
}

test "retired suffix rejects wrong generation, extra records and premature exit" {
    const payload: [wire.record]u8 = @splat(1);
    var storage: [wire.Fragment.maximum_bytes]u8 = undefined;
    const wrong = wire.Fragment.encode(&storage, 'B', 64, &payload);
    var f = Framing{ .retire = true };
    var s = Stream{ .burst = false, .framing = &f, .phase = .killed, .sequence = 64, .generation = 'A' };
    try std.testing.expectError(error.StaleStream, s.fragment(wrong));
    try std.testing.expectError(error.BadControl, s.fragment("\x00"));
    f.records = 16;
    try std.testing.expectError(error.ExcessBytes, s.fragment(wrong));
}

test "early stop requires a complete group and tracks the exact retired stderr" {
    var f = Framing{ .retire = true, .stop = true };
    var s = Stream{ .burst = false, .adaptive = true, .preempt = true, .framing = &f };
    s.begin('A');
    s.sequence = 64;
    const payload: [wire.record]u8 = @splat(1);
    var storage: [wire.Fragment.maximum_bytes]u8 = undefined;
    for (0..4) |i| {
        const frame = wire.Fragment.encode(&storage, 'A', @intCast(64 + i), &payload);
        try std.testing.expect(try s.fragment(frame) == null);
    }
    try std.testing.expect(try s.revoke('A'));
    try std.testing.expect(try s.fragment("\x00") == null);
    try std.testing.expectEqual(0, f.late_bytes);
    try std.testing.expectEqualStrings("1 X A 137", (try s.fragment("1 X A 137\x00")).?);
    try std.testing.expectEqual(6 * wire.record, s.discardedBytes());
    s.phase = .idle;
    s.begin('B');
    const stale = wire.Fragment.encode(&storage, 'A', 69, &payload);
    try std.testing.expect(try s.fragment(stale) == null);
    try std.testing.expectEqual(0, s.receiver.used);
    try std.testing.expectError(error.StaleStream, s.fragment(stale));
}

test "early stop cannot truncate before the cut or between group boundaries" {
    for ([_]usize{ 0, 4, 7, 9, 15 }) |records| {
        var f = Framing{ .retire = true, .stop = true, .records = records };
        var s = Stream{ .burst = false, .framing = &f, .phase = .killed, .sequence = 64, .generation = 'D' };
        try std.testing.expectError(error.BadControl, s.fragment("\x00"));
    }
}
