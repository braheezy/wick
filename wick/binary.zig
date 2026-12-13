// Wick v3. Each credit authorizes one generation and a bounded batch count.
// Commands stay canonical ASCII on hvc0. Replies are binary with a 16-byte
// little-endian header. Payload alternates fixed stdout and stderr records.
const std = @import("std");
pub const record = 4096;
pub const batch = 4 * record;
pub const batches = 512;
// Stream events reserve the high half of value for a per-job sequence.
// Reserve the final sequence for EOF without allowing wraparound.
pub const stream_max = std.math.maxInt(u16);
pub const scheduled_jobs_max = 16;
pub const header = 16;
pub const depth = 4;
pub const tail = 137;
pub const maximum = header + depth * batch;
// 6v data/burst events reserve bit 31 of the record index to declare
// a producer paused after the first 137 payload bytes of the last credit.
pub const pause_flag: u32 = 1 << 31;

// 6v fixture. One small first credit while the index result is pending.
// Use full bursts after it retires, except for a short tail at 64 records.
pub const Credits = enum {
    small,
    large,
    adaptive,
    fragmented,

    pub fn records(self: Credits, first: usize) usize {
        std.debug.assert(first <= 64 and first % 4 == 0);
        if (self == .small) return 4;
        if ((self == .adaptive or self == .fragmented) and (first == 0 or (first > 48 and first < 64))) return 4;
        return 16;
    }
};

pub const Port = enum { shared, separate, coalesced, ring };

comptime {
    std.debug.assert(depth * batch <= 1 << 16);
    std.debug.assert(batches < 1 << 16);
    std.debug.assert(maximum <= std.math.maxInt(u32));
    std.debug.assert(batch % record == 0);
    std.debug.assert(header == 4 * @sizeOf(u32));
}

pub const Command = struct {
    op: enum(u8) {
        shared = 'M',
        ring = 'R',
        offer = 'N',
        cooperative = 'Q',
        pause_out = 'O',
        pause_err = 'E',
        delayed = 'Y',
        inspect = 'I',
        build = 'J',
        relay = 'u',
        edits = 'j',
        stream = 'd',
        streams = 'b',
        coalesced = 'C',
        separate = 'S',
        start = 'H',
        mixed = 'X',
        cache = 'W',
        grant = 'G',
        burst = 'B',
        live = 'L',
        silent = 'Z',
        probe = 'P',
        resume_grant = 'V',
        paused = 'A',
        tail = 'T',
        kill = 'K',
        finish = 'F',
        stop = 'U',
        done = 'D',
    },
    id: u32,

    pub fn encode(self: Command, out: []u8) !usize {
        if ((self.id == 0) != (self.op == .done)) return error.BadGeneration;
        const text = try std.fmt.bufPrint(out, "3 {c} {x:0>8}\n", .{
            @backingInt(self.op),
            self.id,
        });
        return text.len;
    }

    pub fn decode(bytes: []const u8) !Command {
        if (bytes.len != 13 or !std.mem.eql(u8, bytes[0..2], "3 ") or
            bytes[3] != ' ' or bytes[12] != '\n') return error.BadCommand;
        const op = std.enums.fromInt(@FieldType(Command, "op"), bytes[2]) orelse
            return error.BadCommand;
        for (bytes[4..12]) |c| if (!std.ascii.isHex(c)) return error.BadCommand;
        const id = try std.fmt.parseInt(u32, bytes[4..12], 16);
        if ((id == 0) != (op == .done)) return error.BadGeneration;
        return .{ .op = op, .id = id };
    }
};

pub const Event = struct {
    kind: enum(u8) {
        started = 1,
        data = 2,
        exited = 3,
        drained = 4,
        burst = 5,
        published = 6,
        capability = 7,
        progress = 8,
        // High byte is wait status, low 24 bits count unpublished bytes.
        preempted = 9,
        // No publication. Upper 16 bits identify the first sequence,
        // lower 16 count bytes held privately by PID 1.
        parked = 10,
        // First sequence in the high half, number of slots in the low
        // half. Bit 31 of each stream descriptor length selects stderr.
        frames = 11,
        eof = 12,
        draining = 13,
    },
    id: u32,
    value: u32,

    pub fn streamCount(self: Event, id: u32, sequence: u32) !usize {
        if (self.id != id or self.value >> 16 != sequence) return error.StalePublication;
        const n = self.value & 0xffff;
        switch (self.kind) {
            .frames => {
                if (n == 0 or n > depth or n > stream_max - sequence)
                    return error.InvalidLength;
                return n;
            },
            .parked => if (n != 0) return error.BadCheckpoint,
            .eof => if (n > 255) return error.BadExit,
            else => return error.UnexpectedEvent,
        }
        return 0;
    }

    pub fn payload(self: Event) usize {
        return switch (self.kind) {
            .data => batch,
            .burst => depth * batch,
            else => 0,
        };
    }

    pub fn encode(self: Event, bytes: *[header]u8) void {
        bytes[0..4].* = .{ 'W', 'K', 3, @backingInt(self.kind) };
        std.mem.writeInt(u32, bytes[4..8], self.id, .little);
        std.mem.writeInt(u32, bytes[8..12], self.value, .little);
        std.mem.writeInt(u32, bytes[12..16], @intCast(self.payload()), .little);
    }

    pub fn decode(bytes: *const [header]u8) !Event {
        if (!std.mem.eql(u8, bytes[0..3], "WK\x03")) return error.BadVersion;
        const kind = std.enums.fromInt(@FieldType(Event, "kind"), bytes[3]) orelse
            return error.BadKind;
        const size = std.mem.readInt(u32, bytes[12..16], .little);
        const id = std.mem.readInt(u32, bytes[4..8], .little);
        if (id == 0) return error.BadGeneration;
        const event = Event{
            .kind = kind,
            .id = id,
            .value = std.mem.readInt(u32, bytes[8..12], .little),
        };
        if (size != event.payload()) return error.BadSize;
        return event;
    }
};

pub const Receiver = struct {
    bytes: [maximum]u8 = undefined,
    used: usize = 0,

    pub fn append(self: *Receiver, input: []const u8) !bool {
        if (input.len > maximum - self.used) return error.ExcessBytes;
        @memcpy(self.bytes[self.used..][0..input.len], input);
        self.used += input.len;
        if (self.used < header) return false;
        const event = try Event.decode(self.bytes[0..header]);
        const want = header + event.payload();
        if (self.used > want) return error.ExcessBytes;
        return self.used == want;
    }
};

// Every record includes all byte values and a sequence tag.
pub fn fill(out: *[record]u8, index: u32) void {
    for (out, 0..) |*byte, i| byte.* = @truncate(i);
    std.mem.writeInt(u32, out[0..4], index, .little);
}

test "v3 split header, embedded zeros and invalid lengths" {
    var receiver = Receiver{};
    var wire: [header + batch]u8 = @splat(0);
    const event = Event{ .id = 0x12345678, .kind = .data, .value = 42 };
    event.encode(wire[0..header]);
    try std.testing.expectEqualSlices(
        u8,
        "WK\x03\x02\x78\x56\x34\x12\x2a\x00\x00\x00\x00\x40\x00\x00",
        wire[0..header],
    );
    try std.testing.expect(!try receiver.append(wire[0..3]));
    try std.testing.expect(!try receiver.append(wire[3 .. wire.len - 1]));
    try std.testing.expect(try receiver.append(wire[wire.len - 1 ..]));
    try std.testing.expectError(error.ExcessBytes, receiver.append("x"));
    receiver.used = 0;
    wire[2] = 4;
    try std.testing.expectError(error.BadVersion, receiver.append(wire[0..header]));
    receiver.used = 0;
    wire[2] = 3;
    wire[15] = 255;
    try std.testing.expectError(error.BadSize, receiver.append(wire[0..header]));
}

test "v3 rejects unknown commands, invalid generations and truncated credits" {
    const command = Command{ .op = .grant, .id = 0xffffffff };
    var bytes: [32]u8 = undefined;
    const n = try command.encode(&bytes);
    try std.testing.expectEqualStrings("3 G ffffffff\n", bytes[0..n]);
    try std.testing.expectEqual(command, try Command.decode(bytes[0..n]));
    try std.testing.expectError(error.BadCommand, Command.decode(bytes[0 .. n - 1]));
    try std.testing.expectError(error.BadCommand, Command.decode("3 ? 00000001\n"));
    try std.testing.expectError(error.BadGeneration, Command.decode("3 G 00000000\n"));
    try std.testing.expectError(error.BadGeneration, Command.decode("3 D 00000001\n"));
}

// Replay-only Wick v3 checkpoints within a four-slot grant. The first
// and last records exercise both streams without exposing a guest offset.
pub fn checkpoint(id: u32) !u32 {
    return switch (id) {
        1, 2 => tail,
        3 => depth * batch - record + tail,
        4 => record + tail,
        else => error.BadGeneration,
    };
}

test "interrupt offsets stay inside both stdout and stderr records" {
    for (1..5) |i| {
        const offset = try checkpoint(@intCast(i));
        try std.testing.expect(offset < depth * batch and offset % record == tail);
    }
    try std.testing.expectError(error.BadGeneration, checkpoint(5));
}

test "adaptive credits yield after one batch and exactly fill the remaining budget" {
    var first: usize = 0;
    for ([_]usize{ 4, 16, 16, 16, 4, 4, 4 }) |records| {
        try std.testing.expectEqual(records, Credits.adaptive.records(first));
        first += records;
    }
    try std.testing.expectEqual(64, first);
}

// 6w fixture. A zero ends a frame. FF 01 and FF 02 encode zero and FF.
// The four nonzero header bytes are F, job, one-based record and stream.
// Short control lines share this framing and cannot contain binary bytes.
pub const Fragment = struct {
    pub const prefix = 4;
    pub const maximum_bytes = prefix + 2 * record + 1;
    bytes: [prefix + record]u8 = undefined,
    used: usize = 0,
    escaped: bool = false,

    // 6y pairs a stopped prefix with a continuing sender at each cut.
    pub fn cutRecord(job: u8) usize {
        std.debug.assert(job >= 'A' and job <= 'T');
        return switch (((job - 'A') / 2) % 3) {
            0 => 0,
            1 => 7,
            else => 15,
        };
    }

    pub fn retiredStderr(job: u8) u8 {
        const read = if (job % 2 == 0) 16 else cutRecord(job) + 1;
        return @intCast(65 + (read / 2) * 2);
    }

    pub fn tag(job: u8, index: u8) [prefix]u8 {
        std.debug.assert(index <= 81);
        return .{ 'F', job, index + 1, if (index % 2 == 0) @as(u8, 'O') else 'E' };
    }

    // Wrapping addition maps FF and 00 to the two lowest byte values.
    // Copy spans between exceptional bytes without per-byte branching.
    fn ordinary(input: []const u8) usize {
        var n: usize = 0;
        while (input.len - n >= 16) : (n += 16) {
            const lanes: @Vector(16, u8) = input[n..][0..16].*;
            if (@reduce(.Min, lanes +% @as(@Vector(16, u8), @splat(1))) < 2) break;
        }
        while (n < input.len and input[n] != 0 and input[n] != 255) n += 1;
        return n;
    }

    pub fn encode(out: *[maximum_bytes]u8, job: u8, index: u8, data: *const [record]u8) []const u8 {
        out[0..prefix].* = tag(job, index);
        var n: usize = prefix;
        var i: usize = 0;
        while (i < data.len) {
            const count = ordinary(data[i..]);
            @memcpy(out[n..][0..count], data[i..][0..count]);
            i += count;
            n += count;
            if (i == data.len) break;
            out[n] = 255;
            out[n + 1] = if (data[i] == 0) 1 else 2;
            n += 2;
            i += 1;
        }
        out[n] = 0;
        return out[0 .. n + 1];
    }

    pub fn consume(self: *Fragment, input: []const u8, pos: *usize) !?[]const u8 {
        while (pos.* < input.len) {
            if (!self.escaped) {
                const count = ordinary(input[pos.*..]);
                if (count > self.bytes.len - self.used) return error.LongFragment;
                @memcpy(self.bytes[self.used..][0..count], input[pos.*..][0..count]);
                self.used += count;
                pos.* += count;
                if (pos.* == input.len) break;
            }
            const byte = input[pos.*];
            pos.* += 1;
            if (try self.push(byte)) |frame| return frame;
        }
        return null;
    }

    // The returned view expires at the next byte. No guest pointer escapes.
    pub fn push(self: *Fragment, byte: u8) !?[]const u8 {
        if (self.escaped) {
            self.escaped = false;
            if (byte != 1 and byte != 2) return error.BadEscape;
        } else if (byte == 0) {
            const frame = self.bytes[0..self.used];
            self.used = 0;
            return frame;
        } else if (byte == 255) {
            self.escaped = true;
            return null;
        } else {
            if (self.used == self.bytes.len) return error.LongFragment;
            self.bytes[self.used] = byte;
            self.used += 1;
            return null;
        }
        if (self.used == self.bytes.len) return error.LongFragment;
        self.bytes[self.used] = if (byte == 1) 0 else 255;
        self.used += 1;
        return null;
    }
};

test "fragment boundaries survive splits and worst-case escaping" {
    var data: [record]u8 = @splat(0);
    for (&data, 0..) |*b, i| if (i % 2 == 1) {
        b.* = 255;
    };
    var storage: [Fragment.maximum_bytes]u8 = undefined;
    const encoded = Fragment.encode(&storage, 'A', 0, &data);
    try std.testing.expectEqual(storage.len, encoded.len);
    var decoder = Fragment{};
    for (encoded[0 .. encoded.len - 1]) |byte| try std.testing.expect(try decoder.push(byte) == null);
    const frame = (try decoder.push(0)).?;
    try std.testing.expectEqualStrings("FA\x01O", frame[0..4]);
    try std.testing.expectEqualSlices(u8, &data, frame[4..]);
    _ = try decoder.push(255);
    try std.testing.expectError(error.BadEscape, decoder.push(0));
    decoder.used = decoder.bytes.len;
    try std.testing.expectError(error.LongFragment, decoder.push('x'));
}
