// Virtio 1.3 §5.5, traditional balloon, inflate and deflate only.
// Zig 0.17.0 Linux UAPI linux/virtio_balloon.h and virtio_ids.h.
const std = @import("std");
const abi = @import("virtio_abi");
const mmio = @import("mmio.zig");
const split = @import("split_queue.zig");

pub const group_bytes = 4 * page_bytes;
pub const page_bytes = 1 << abi.VIRTIO_BALLOON_PFN_SHIFT;
const config = abi.virtio_balloon_config;
const target_offset = 0x100 + @offsetOf(config, "num_pages");
const actual_offset = 0x100 + @offsetOf(config, "actual");
// Linux v6.8 drivers/virtio/virtio_balloon.c, VIRTIO_BALLOON_ARRAY_PFNS_MAX.
const batch = 256;
comptime {
    std.debug.assert(abi.VIRTIO_ID_BALLOON == 5);
    std.debug.assert(page_bytes == 4096);
    std.debug.assert(@sizeOf(config) == 16 and @alignOf(config) == 4);
    std.debug.assert(target_offset == 0x100 and actual_offset == 0x104);
}

// One byte per four PFNs. The caller owns this storage for the device
// lifetime. Only the stopped vCPU owner may change or inspect membership.
pub const Device = struct {
    transport: mmio.Transport,
    masks: []u8,
    target: u32 = 0,
    actual: u32 = 0,
    held: u32 = 0,
    generation: u8 = 0,

    pub fn init(ram: []u8, base: u64, masks: []u8) Device {
        std.debug.assert(base % page_bytes == 0);
        std.debug.assert(ram.len == masks.len * group_bytes);
        std.debug.assert(masks.len <= std.math.maxInt(u32) / 4);
        @memset(masks, 0);
        return .{ .masks = masks, .transport = mmio.Transport.init(.{
            .device_id = abi.VIRTIO_ID_BALLOON,
            .device_features = 1 << abi.VIRTIO_BALLOON_F_MUST_TELL_HOST,
            .vendor_id = 0x575350,
            .queue_count = 2,
            .ram = ram,
            .ram_base = base,
        }) };
    }

    pub fn setTarget(self: *Device, pages: u32) !void {
        if (pages > self.masks.len * 4) return error.TargetTooLarge;
        if (self.target == pages) return;
        self.target = pages;
        self.generation +%= 1;
        self.transport.configChanged();
    }

    pub fn reached(self: *const Device) bool {
        return self.held == self.target and self.actual == self.target;
    }

    pub fn read(self: *const Device, offset: u32) u32 {
        return switch (offset) {
            target_offset => self.target,
            actual_offset => self.actual,
            @backingInt(mmio.Register.config_generation) => self.generation,
            else => self.transport.read(@fromBackingInt(offset)),
        };
    }

    pub fn write(self: *Device, register: mmio.Register, value: u32) !void {
        if (@backingInt(register) == actual_offset) {
            if (value > self.masks.len * 4) return error.InvalidActual;
            self.actual = value;
            return;
        }
        const notified = try self.transport.write(register, value);
        if (register == .status and value == 0) {
            @memset(self.masks, 0);
            self.held = 0;
            self.target = 0;
            self.actual = 0;
            self.generation = 0;
        }
        const queue = notified orelse return;
        var scratch: [split.size_max]split.Buffer = undefined;
        for (0..split.size_max) |_| {
            const chain = try self.transport.take(queue, &scratch) orelse break;
            const result = self.apply(chain, queue == 0);
            try self.transport.complete(.{ .index = queue, .written_bytes = 0 });
            try result;
        }
    }

    // A partial group must retain all its bytes, even the surrendered
    // ones. Only the host backend may decide when to replace backing.
    pub fn nextRun(self: *const Device, cursor: *usize) ?[]u8 {
        const first = std.mem.findScalarPos(u8, self.masks, cursor.*, 0xf) orelse return null;
        const end = for (first..self.masks.len) |i| {
            if (self.masks[i] != 0xf) break i;
        } else self.masks.len;
        cursor.* = end;
        return self.transport.ram[first * group_bytes .. end * group_bytes];
    }

    fn toggle(self: *Device, index: usize) void {
        self.masks[index / 4] ^= @as(u8, 1) << @intCast(index % 4);
    }

    // Roll back the entire chain if a later PFN is invalid or duplicated.
    fn apply(self: *Device, chain: []const split.Buffer, inflate: bool) !void {
        var bytes: [batch * 4]u8 = undefined;
        var size: usize = 0;
        for (chain) |part| {
            if (part.writable or part.bytes.len > bytes.len - size) return error.InvalidBalloonChain;
            @memcpy(bytes[size..][0..part.bytes.len], part.bytes);
            size += part.bytes.len;
        }
        if (size == 0 or size % 4 != 0) return error.InvalidBalloonChain;
        var changed: [batch]u32 = undefined;
        var count: usize = 0;
        errdefer for (changed[0..count]) |index| self.toggle(index);
        for (0..size / 4) |i| {
            const pfn = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
            const base = self.transport.ram_base / page_bytes;
            if (pfn < base or pfn - base >= self.masks.len * 4) return error.InvalidPfn;
            const index: u32 = @intCast(pfn - base);
            const mask = @as(u8, 1) << @intCast(index % 4);
            const owned = self.masks[index / 4] & mask != 0;
            if (owned == inflate) return error.InvalidOwnership;
            self.toggle(index);
            changed[count] = index;
            count += 1;
        }
        const pages: u32 = @intCast(count);
        if (inflate) self.held += pages else self.held -= pages;
    }
};

test "partial host groups, malformed PFNs, duplicate rollback, deflation and reset" {
    var ram: [4 * page_bytes]u8 = undefined;
    var masks: [1]u8 = undefined;
    var device = Device.init(&ram, 0x40000000, &masks);
    try std.testing.expectError(error.TargetTooLarge, device.setTarget(5));
    try device.setTarget(4);
    try std.testing.expectEqual(4, device.read(0x100));
    try std.testing.expectEqual(2, device.read(0x60));
    var data = [_]u8{ 0, 0, 4, 0, 1, 0, 4, 0, 2, 0, 4, 0, 3, 0, 4, 0 };
    const partial = [_]split.Buffer{.{ .bytes = data[0..12], .writable = false }};
    try device.apply(&partial, true);
    try std.testing.expectEqual(7, masks[0]);
    try device.write(@fromBackingInt(0x104), 4);
    try std.testing.expect(!device.reached());
    var invalid = [_]u8{ 3, 0, 4, 0, 3, 0, 4, 0 };
    const chain = [_]split.Buffer{.{ .bytes = &invalid, .writable = false }};
    try std.testing.expectError(error.InvalidOwnership, device.apply(&chain, true));
    invalid[4] = 4;
    try std.testing.expectError(error.InvalidPfn, device.apply(&chain, true));
    invalid[6] = 3;
    try std.testing.expectError(error.InvalidPfn, device.apply(&chain, true));
    try std.testing.expectEqual(7, masks[0]);
    const last = [_]split.Buffer{.{ .bytes = data[12..], .writable = false }};
    try device.apply(&last, true);
    try std.testing.expect(device.reached());
    try device.apply(&last, false);
    try std.testing.expectError(error.InvalidOwnership, device.apply(&last, false));
    try device.write(.status, 0);
    try std.testing.expectEqual(0, masks[0]);
    try std.testing.expect(device.reached());
}

test "only full aligned groups coalesce, including the last host page" {
    var ram: [5 * group_bytes]u8 = undefined;
    var masks: [5]u8 = undefined;
    const device = Device.init(&ram, 0, &masks);
    masks = .{ 7, 15, 15, 14, 15 };
    var cursor: usize = 0;
    const middle = device.nextRun(&cursor).?;
    try std.testing.expect(middle.ptr == ram[group_bytes..].ptr);
    try std.testing.expectEqual(2 * group_bytes, middle.len);
    const last = device.nextRun(&cursor).?;
    try std.testing.expect(last.ptr == ram[4 * group_bytes ..].ptr);
    try std.testing.expectEqual(group_bytes, last.len);
    try std.testing.expect(device.nextRun(&cursor) == null);
}

test "invalid chain retires without borrowing pages across reset" {
    var ram: [group_bytes]u8 = @splat(0);
    var masks: [1]u8 = undefined;
    var device = Device.init(&ram, 0, &masks);
    device.transport.status = 15;
    device.transport.queues[0].active = try split.Queue.init(&ram, 0, .{
        .size = 2,
        .descriptors = 0,
        .available = 32,
        .used = 48,
    });
    ram[0] = 128;
    ram[8] = 3;
    ram[34] = 1;
    try std.testing.expectError(error.InvalidBalloonChain, device.write(.queue_notify, 0));
    ram[8] = 4;
    ram[12] = 2;
    ram[34] = 2;
    try std.testing.expectError(error.InvalidBalloonChain, device.write(.queue_notify, 0));
    try std.testing.expectEqual(2, ram[50]);
    try std.testing.expectEqual(0, device.held);
    try device.write(.status, 0);
    try std.testing.expect(device.transport.queues[0].active == null);
}
