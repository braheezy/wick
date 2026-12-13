// Wick v3 ring extension. The two jobs each own four rotating 16 KiB slots.
// A console grant transfers ownership to PID 1. Its publication header
// returns the slots to the stopped vCPU owner, who snapshots before resume.
// No guest-supplied address, length or index is ever used to form a slice.
const std = @import("std");
const wire = @import("binary.zig");
pub const address = 0x4fddc000;
pub const size = 0x24000;
// Bind both peers to the same fixed layout, including descriptor revision.
pub const layout_id = std.hash.Crc32.hash(std.fmt.comptimePrint(
    "wick-v1:{x}:{d}:{d}:{d}:{d}:{d}:{d}",
    .{ address, size, metadata, descriptor, wire.depth, wire.batch, wire.tail },
));
pub const device_name = "wick-bulk-v1";

pub fn checkResource(name: []const u8, base: u64, length: u64, offset: u64) !void {
    if (!std.mem.eql(u8, name, device_name)) return error.UnknownDevice;
    if (base != address or length != size or offset != 0) return error.BadLayout;
}

pub const Region = [size]u8;
const metadata = 0x4000;
const descriptor = 16;

comptime {
    std.debug.assert(metadata + 2 * wire.depth * wire.batch == size);
    std.debug.assert(2 * wire.depth * descriptor <= metadata);
    std.debug.assert(address + size == 0x4fe00000);
}

fn index(id: u32, sequence: u32) usize {
    return (id % 2) * wire.depth + (sequence +% id) % wire.depth;
}

pub fn slot(region: *Region, id: u32, sequence: u32) *[wire.batch]u8 {
    const offset = metadata + index(id, sequence) * wire.batch;
    return region[offset..][0..wire.batch];
}

pub fn publish(region: *Region, id: u32, sequence: u32, length: u32) void {
    const i = index(id, sequence);
    const desc = region[i * descriptor ..][0..descriptor];
    std.mem.writeInt(u32, desc[0..4], id, .little);
    std.mem.writeInt(u32, desc[4..8], sequence, .little);
    std.mem.writeInt(u32, desc[8..12], @intCast(i), .little);
    std.mem.writeInt(u32, desc[12..16], length, .little);
}

pub const Frame = struct {
    length: u16 = 0,
    channel: u8 = 0,
};

pub const Frames = struct {
    slots: [wire.depth]Frame = @splat(.{}),
    count: usize = 0,
};

pub const stderr_bit: u32 = 1 << 31;

fn descriptorLength(region: *const Region, id: u32, seq: u32) !u32 {
    const i = index(id, seq);
    const desc = region[i * descriptor ..][0..descriptor];
    if (std.mem.readInt(u32, desc[0..4], .little) != id or
        std.mem.readInt(u32, desc[4..8], .little) != seq) return error.StaleSlot;
    if (std.mem.readInt(u32, desc[8..12], .little) != i) return error.InvalidIndex;
    return std.mem.readInt(u32, desc[12..16], .little);
}

pub const Grant = struct {
    id: u32,
    first: u32,
    count: usize,
    length: usize,

    pub fn init(cmd: wire.Command, seq: u32) !Grant {
        if (cmd.id == 0) return error.BadGeneration;
        if (cmd.op == .stream or cmd.op == .streams) {
            if (seq > wire.stream_max) return error.BadSequence;
            const width: usize = if (cmd.op == .stream) 1 else wire.depth;
            return .{ .id = cmd.id, .first = seq, .count = width, .length = wire.batch };
        }
        const count: usize = switch (cmd.op) {
            .grant, .tail => 1,
            .burst, .probe, .resume_grant, .live => wire.depth,
            else => return error.NoCredit,
        };
        if (cmd.op == .tail) {
            if (seq != wire.batches) return error.BadSequence;
        } else if (seq > wire.batches - count) return error.BadSequence;
        return .{
            .id = cmd.id,
            .first = seq,
            .count = count,
            .length = if (cmd.op == .tail) wire.tail else wire.batch,
        };
    }

    // Validate the complete publication before copying even the first slot.
    // Host-owned lengths survive reuse of the guest descriptors.
    pub fn snapshotStream(
        self: Grant,
        region: *const Region,
        event: wire.Event,
        out: []u8,
    ) !Frames {
        var frames = Frames{ .count = try event.streamCount(self.id, self.first) };
        if (frames.count > self.count) return error.ExcessBytes;
        if (out.len < frames.count * wire.batch) return error.ShortBuffer;
        for (0..frames.count) |i| {
            const seq = self.first + @as(u32, @intCast(i));
            const raw = try descriptorLength(region, self.id, seq);
            const length = raw & ~stderr_bit;
            if (length == 0 or length > wire.batch) return error.InvalidLength;
            frames.slots[i] = .{
                .length = @intCast(length),
                .channel = if (raw & stderr_bit == 0) 1 else 2,
            };
        }
        for (0..frames.count) |i| {
            const seq = self.first + @as(u32, @intCast(i));
            const offset = metadata + index(self.id, seq) * wire.batch;
            const n = frames.slots[i].length;
            @memcpy(out[i * wire.batch ..][0..n], region[offset..][0..n]);
        }
        return frames;
    }

    pub fn snapshot(self: Grant, region: *const Region, event: wire.Event, out: []u8) !void {
        if (event.kind != .published or event.id != self.id or event.value != self.first)
            return error.StalePublication;
        if (out.len < self.length * self.count) return error.ShortBuffer;
        for (0..self.count) |n| {
            const seq = self.first + @as(u32, @intCast(n));
            const i = index(self.id, seq);
            if (try descriptorLength(region, self.id, seq) != self.length)
                return error.InvalidLength;
            const offset = metadata + i * wire.batch;
            @memcpy(out[n * self.length ..][0..self.length], region[offset..][0..self.length]);
        }
    }
};

test "ring validates every slot before handoff and bounds short tails" {
    var region: Region = @splat(0);
    var out: [wire.depth * wire.batch]u8 = undefined;
    const id = std.math.maxInt(u32);
    const grant = try Grant.init(.{ .op = .burst, .id = id }, 0);
    const event = wire.Event{ .kind = .published, .id = id, .value = 0 };
    for (0..wire.depth) |n| {
        const seq: u32 = @intCast(n);
        @memset(slot(&region, id, seq), @intCast(n + 1));
        publish(&region, id, seq, wire.batch);
    }
    try grant.snapshot(&region, event, &out);
    for (0..wire.depth) |n| {
        const block = out[n * wire.batch ..][0..wire.batch];
        try std.testing.expect(std.mem.allEqual(u8, block, @intCast(n + 1)));
    }
    const offset = index(id, 3) * descriptor;
    @memset(region[offset + 8 ..][0..4], 0xff);
    try std.testing.expectError(error.InvalidIndex, grant.snapshot(&region, event, &out));
    publish(&region, id, 3, wire.batch + 1);
    try std.testing.expectError(error.InvalidLength, grant.snapshot(&region, event, &out));
    publish(&region, id, 7, wire.batch);
    try std.testing.expectError(error.StaleSlot, grant.snapshot(&region, event, &out));
    try std.testing.expectError(error.BadGeneration, Grant.init(.{ .op = .grant, .id = 0 }, 0));
    try std.testing.expectError(
        error.BadSequence,
        Grant.init(.{ .op = .burst, .id = 1 }, wire.batches - 1),
    );

    const tail = try Grant.init(.{ .op = .tail, .id = 2 }, wire.batches);
    const notice = wire.Event{ .kind = .published, .id = 2, .value = wire.batches };
    @memset(&out, 0xee);
    @memset(slot(&region, 2, wire.batches), 0x42);
    publish(&region, 2, wire.batches, wire.tail);
    try tail.snapshot(&region, notice, &out);
    try std.testing.expectEqual(0x42, out[wire.tail - 1]);
    try std.testing.expectEqual(0xee, out[wire.tail]);
    try std.testing.expectError(
        error.ShortBuffer,
        tail.snapshot(&region, notice, out[0 .. wire.tail - 1]),
    );
}

test "recycled slots reject old generations even after index rollover" {
    var region: Region = @splat(0);
    var out: [wire.batch]u8 = undefined;
    const grant = try Grant.init(.{ .op = .grant, .id = 5 }, 0);
    publish(&region, 1, 0, wire.batch);
    const old = wire.Event{ .kind = .published, .id = 1, .value = 0 };
    try std.testing.expectError(error.StalePublication, grant.snapshot(&region, old, &out));
    const current = wire.Event{ .kind = .published, .id = 5, .value = 0 };
    try std.testing.expectError(error.StaleSlot, grant.snapshot(&region, current, &out));
}

test "mapping is exactly one named Wick region at offset zero" {
    try checkResource(device_name, address, size, 0);
    try std.testing.expectError(
        error.UnknownDevice,
        checkResource("wick-bulk-v2", address, size, 0),
    );
    try std.testing.expectError(
        error.BadLayout,
        checkResource(device_name, address + 4096, size, 0),
    );
    try std.testing.expectError(
        error.BadLayout,
        checkResource(device_name, address, size + 4096, 0),
    );
    try std.testing.expectError(error.BadLayout, checkResource(device_name, address, size, 1));
}

test "resumption only accepts the original generation and first sequence" {
    const original = try Grant.init(.{ .op = .probe, .id = 3 }, 60);
    const resumed = try Grant.init(.{ .op = .resume_grant, .id = 3 }, 60);
    try std.testing.expectEqual(original, resumed);
    var region: Region = @splat(0);
    var out: [wire.depth * wire.batch]u8 = undefined;
    var event = wire.Event{ .kind = .published, .id = 1, .value = 60 };
    try std.testing.expectError(error.StalePublication, resumed.snapshot(&region, event, &out));
    event.id = 3;
    event.value = 56;
    try std.testing.expectError(error.StalePublication, resumed.snapshot(&region, event, &out));
    event.value = 60;
    event.kind = .progress;
    try std.testing.expectError(error.StalePublication, resumed.snapshot(&region, event, &out));
}

test "stream grants validate all lengths and generations before copying" {
    var pages: Region = @splat(0);
    var out: [wire.depth * wire.batch]u8 = @splat(0xaa);
    const grant = try Grant.init(.{ .op = .streams, .id = 6 }, 3);
    const event = wire.Event{ .kind = .frames, .id = 6, .value = (3 << 16) | 2 };
    const single = try Grant.init(.{ .op = .stream, .id = 6 }, 3);
    try std.testing.expectError(error.ExcessBytes, single.snapshotStream(&pages, event, &out));
    try std.testing.expectError(error.ShortBuffer, grant.snapshotStream(&pages, event, out[0..4]));
    publish(&pages, 6, 3, stderr_bit | 3);
    slot(&pages, 6, 3)[0..3].* = .{ 'a', 0, 'b' };
    // Four generations earlier maps to the same slot.
    publish(&pages, 2, 4, 1);
    try std.testing.expectError(error.StaleSlot, grant.snapshotStream(&pages, event, &out));
    for ([_]u32{ 0, stderr_bit, wire.batch + 1, 0xffffffff }) |bad| {
        publish(&pages, 6, 4, bad);
        try std.testing.expectError(error.InvalidLength, grant.snapshotStream(&pages, event, &out));
        try std.testing.expectEqual(0xaa, out[0]);
    }
    publish(&pages, 6, 4, wire.batch);
    const frames = try grant.snapshotStream(&pages, event, &out);
    @memset(&pages, 0);
    try std.testing.expectEqual(2, frames.count);
    try std.testing.expectEqual(2, frames.slots[0].channel);
    try std.testing.expectEqual(3, frames.slots[0].length);
    try std.testing.expectEqual(1, frames.slots[1].channel);
    try std.testing.expectEqual(wire.batch, frames.slots[1].length);
    try std.testing.expectEqualSlices(u8, &.{ 'a', 0, 'b', 0xaa }, out[0..4]);
}

test "stream EOF and retries cannot advance or wrap the sequence" {
    var event = wire.Event{ .kind = .eof, .id = 7, .value = 0xffff00ff };
    try std.testing.expectEqual(0, try event.streamCount(7, wire.stream_max));
    try std.testing.expectError(error.StalePublication, event.streamCount(5, wire.stream_max));
    try std.testing.expectError(error.StalePublication, event.streamCount(7, 0));
    event.value += 1;
    try std.testing.expectError(error.BadExit, event.streamCount(7, wire.stream_max));
    event.kind = .parked;
    try std.testing.expectError(error.BadCheckpoint, event.streamCount(7, wire.stream_max));
    event.kind = .frames;
    event.value = 0xffff0001;
    try std.testing.expectError(error.InvalidLength, event.streamCount(7, wire.stream_max));
    event.value = 0;
    try std.testing.expectError(error.InvalidLength, event.streamCount(7, 0));
}
