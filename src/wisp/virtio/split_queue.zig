const std = @import("std");
const guest_memory = @import("../guest_memory.zig");

// OASIS Virtio 1.3 §2.7. This slice handles direct descriptors with event-index disabled.
pub const batch_max = 8;
pub const size_default = 256;
const transfer = @import("transfer");
const single = if (transfer.wide) 512 else size_default;
pub const size_max = if (transfer.deep) 2 * single else single;
comptime {
    // Pending slots must wrap at the same boundary as the 16-bit ring indices.
    std.debug.assert(std.math.isPowerOfTwo(batch_max));
    std.debug.assert(batch_max <= size_max);
}
const descriptor_size = 16;
const used_entry_size = 8;
const ring_header_size = 4;
const flag_next = 1;
const flag_write = 2;

pub const Buffer = struct {
    bytes: []u8,
    writable: bool,
};

pub const Queue = struct {
    ram: []u8,
    base: u64,
    descriptors: []const u8,
    available: []const u8,
    used: []u8,
    size: u16,
    next_available: u16 = 0,
    next_used: u16 = 0,
    pending: [batch_max]Pending = undefined,
    borrowed: DescriptorSet = .empty,

    const DescriptorSet = std.bit_set.Static(size_max);

    const Pending = struct { head: u16, writable_bytes: u32, descriptors: DescriptorSet };

    pub const Layout = struct {
        size: u16,
        descriptors: u64,
        available: u64,
        used: u64,
    };

    /// The caller must serialize access with guest execution and keep RAM mapped.
    pub fn init(ram: []u8, base: u64, layout: Layout) !Queue {
        const size: usize = layout.size;
        if (size == 0 or size > size_max or !std.math.isPowerOfTwo(size)) {
            return error.InvalidQueueSize;
        }
        if (layout.descriptors % 16 != 0 or layout.available % 2 != 0 or layout.used % 4 != 0) {
            return error.MisalignedQueue;
        }
        const descriptors = try region(ram, base, layout.descriptors, size * descriptor_size);
        const available = try region(ram, base, layout.available, ring_header_size + size * 2 + 2);
        const used_bytes = ring_header_size + size * used_entry_size + 2;
        const used = try region(ram, base, layout.used, used_bytes);
        if (overlaps(descriptors, available) or overlaps(descriptors, used) or
            overlaps(available, used)) return error.OverlappingQueueRegions;
        return .{
            .ram = ram,
            .base = base,
            .descriptors = descriptors,
            .available = available,
            .used = used,
            .size = layout.size,
        };
    }

    /// Borrow a chain into caller-owned scratch. A failed parse leaves queue indices unchanged.
    pub fn take(queue: *Queue, scratch: []Buffer) !?[]Buffer {
        const outstanding = queue.inFlight();
        const available_index = std.mem.readInt(u16, queue.available[2..4], .little);
        const count = available_index -% queue.next_available;
        if (count == 0) return null;
        if (count > queue.size - outstanding) return error.AvailableRingOverrun;

        if (outstanding == batch_max) return error.BatchFull;
        const slot = ring_header_size + @as(usize, queue.next_available % queue.size) * 2;
        const head = std.mem.readInt(u16, queue.available[slot..][0..2], .little);
        var index = head;
        var seen: std.bit_set.Static(size_max) = .empty;
        var writable_bytes: u32 = 0;
        var writing = false;
        for (0..queue.size) |buffer_index| {
            if (index >= queue.size) return error.InvalidDescriptorIndex;
            if (seen.isSet(index)) return error.DescriptorCycle;
            if (queue.borrowed.isSet(index)) return error.DescriptorInFlight;
            seen.set(index);
            if (buffer_index >= scratch.len) return error.InsufficientScratch;

            const offset = @as(usize, index) * descriptor_size;
            const descriptor = queue.descriptors[offset..][0..descriptor_size];
            const address = std.mem.readInt(u64, descriptor[0..8], .little);
            const length = std.mem.readInt(u32, descriptor[8..12], .little);
            const flags = std.mem.readInt(u16, descriptor[12..14], .little);
            if (flags & ~@as(u16, flag_next | flag_write) != 0) return error.UnsupportedDescriptor;

            const writable = flags & flag_write != 0;
            if (writing and !writable) return error.InvalidDescriptorOrder;
            const bytes = try region(queue.ram, queue.base, address, length);
            if (writable) {
                if (overlaps(bytes, queue.descriptors) or overlaps(bytes, queue.available) or
                    overlaps(bytes, queue.used)) return error.BufferOverlapsQueue;
                writable_bytes = std.math.add(u32, writable_bytes, length) catch
                    return error.WritableLengthOverflow;
                writing = true;
            }
            scratch[buffer_index] = .{ .bytes = bytes, .writable = writable };
            if (flags & flag_next == 0) {
                queue.pending[queue.next_available % batch_max] = .{
                    .head = head,
                    .writable_bytes = writable_bytes,
                    .descriptors = seen,
                };
                queue.borrowed.setUnion(seen);
                queue.next_available +%= 1;
                return scratch[0 .. buffer_index + 1];
            }
            index = std.mem.readInt(u16, descriptor[14..16], .little);
        }
        return error.InvalidDescriptorChain;
    }

    pub fn inFlight(queue: *const Queue) u16 {
        return queue.next_available -% queue.next_used;
    }

    /// Undo only the newest borrow, before handing it to a worker.
    pub fn untake(queue: *Queue) void {
        std.debug.assert(queue.inFlight() > 0);
        queue.next_available -%= 1;
        queue.borrowed.toggleSet(queue.pending[queue.next_available % batch_max].descriptors);
    }

    /// Publish the written length and retire the borrowed chain.
    pub fn complete(queue: *Queue, written_bytes: u32) !void {
        if (queue.inFlight() == 0) return error.NoRequestInFlight;
        const pending = queue.pending[queue.next_used % batch_max];
        if (written_bytes > pending.writable_bytes) return error.InvalidUsedLength;
        const slot = ring_header_size + @as(usize, queue.next_used % queue.size) * used_entry_size;
        std.mem.writeInt(u32, queue.used[slot..][0..4], pending.head, .little);
        std.mem.writeInt(u32, queue.used[slot + 4 ..][0..4], written_bytes, .little);
        queue.next_used +%= 1;
        std.mem.writeInt(u16, queue.used[2..4], queue.next_used, .little);
        queue.borrowed.toggleSet(pending.descriptors);
    }
};

fn region(ram: []u8, base: u64, address: u64, size_bytes: usize) ![]u8 {
    return guest_memory.translate(ram, .{
        .base = base,
        .address = address,
        .size_bytes = size_bytes,
    });
}

fn overlaps(first: []const u8, second: []const u8) bool {
    if (first.len == 0 or second.len == 0) return false;
    const left = @intFromPtr(first.ptr);
    const right = @intFromPtr(second.ptr);
    if (left <= right) return right - left < first.len;
    return left - right < second.len;
}

test "split queue validates a chain and publishes little-endian completion across wrap" {
    // Two descriptors describe one readable and one writable buffer, in that order.
    var ram: [128]u8 = @splat(0);
    ram[0..16].* = .{ 96, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0 };
    ram[16..32].* = .{ 97, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0 };
    var queue = try Queue.init(&ram, 0, .{
        .size = 2,
        .descriptors = 0,
        .available = 32,
        .used = 48,
    });
    queue.next_available = 0xffff;
    queue.next_used = 0xffff;
    var scratch: [2]Buffer = undefined;
    const buffers = (try queue.take(&scratch)).?;
    try std.testing.expectEqual(@as(usize, 2), buffers.len);
    try std.testing.expect(!buffers[0].writable);
    try std.testing.expect(buffers[1].writable);
    try std.testing.expectError(error.InvalidUsedLength, queue.complete(2));
    try queue.complete(1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 1, 0, 0, 0 }, ram[60..68]);
    try std.testing.expectEqual(@as(u16, 0), queue.next_available);
    try std.testing.expectEqual(@as(u16, 0), queue.next_used);
    try std.testing.expect((try queue.take(&scratch)) == null);
}

test "split queue rejects malformed descriptors without consuming the head" {
    var ram: [128]u8 = @splat(0);
    ram[34] = 1;
    ram[12] = flag_next;
    var queue = try Queue.init(&ram, 0, .{
        .size = 2,
        .descriptors = 0,
        .available = 32,
        .used = 48,
    });
    var scratch: [2]Buffer = undefined;
    try std.testing.expectError(error.DescriptorCycle, queue.take(&scratch));
    ram[12] = flag_write;
    ram[0] = 48;
    ram[8] = 1;
    try std.testing.expectError(error.BufferOverlapsQueue, queue.take(&scratch));
    ram[0] = 128;
    try std.testing.expectError(error.GuestAddressOutOfBounds, queue.take(&scratch));
    try std.testing.expectEqual(@as(u16, 0), queue.next_available);
    try std.testing.expect(queue.inFlight() == 0);
}

test "fuzz direct chains preserve queue state on rejection" {
    // Fit four compact descriptors into 16 input bytes so mutations reach deep chains.
    try std.testing.fuzz({}, fuzzDirectChain, .{ .corpus = &.{
        "\x80\x01\x01\x01\x81\x01\x02\x00",
        "\x80\x01\x01\x01\x81\x01\x01\x00",
        "\xff\x02\x02\x00",
    } });
}

fn fuzzDirectChain(_: void, smith: *std.testing.Smith) !void {
    var input: [16]u8 = undefined;
    smith.bytes(&input);
    var ram: [256]u8 = @splat(0);
    for (0..4) |i| {
        const descriptor = ram[i * descriptor_size ..][0..descriptor_size];
        descriptor[0] = input[i * 4];
        descriptor[8] = input[i * 4 + 1];
        descriptor[12] = input[i * 4 + 2];
        descriptor[14] = input[i * 4 + 3];
    }
    ram[66] = 1;
    var queue = try Queue.init(&ram, 0, .{
        .size = 4,
        .descriptors = 0,
        .available = 64,
        .used = 80,
    });
    var scratch: [4]Buffer = undefined;
    const before = ram;
    const result = queue.take(&scratch) catch {
        try std.testing.expect(queue.inFlight() == 0);
        try std.testing.expectEqual(@as(u16, 0), queue.next_available);
        try std.testing.expectEqualSlices(u8, &before, &ram);
        return;
    };
    const buffers = result orelse return error.MissingAvailableHead;
    try std.testing.expect(buffers.len > 0 and buffers.len <= scratch.len);
    var written: u32 = 0;
    var writing = false;
    for (buffers) |buffer| {
        if (buffer.writable) {
            writing = true;
            written += @intCast(buffer.bytes.len);
        } else {
            try std.testing.expect(!writing);
        }
    }
    try std.testing.expectError(error.InvalidUsedLength, queue.complete(written + 1));
    try queue.complete(written);
    try std.testing.expectEqual(written, std.mem.readInt(u32, ram[88..92], .little));
    try std.testing.expect((try queue.take(&scratch)) == null);
}

test "reject descriptor reuse until FIFO completion" {
    var ram: [128]u8 = @splat(0);
    ram[34] = 2;
    var queue = try Queue.init(&ram, 0, .{
        .size = 2,
        .descriptors = 0,
        .available = 32,
        .used = 48,
    });
    var scratch: [2]Buffer = undefined;
    try std.testing.expect((try queue.take(&scratch)) != null);
    try std.testing.expectError(error.DescriptorInFlight, queue.take(&scratch));
    try std.testing.expectEqual(@as(u16, 1), queue.inFlight());
    try queue.complete(0);
    try std.testing.expect((try queue.take(&scratch)) != null);
    queue.untake();
    try std.testing.expectEqual(@as(u16, 0), queue.inFlight());
}
