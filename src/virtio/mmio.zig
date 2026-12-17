const std = @import("std");
const split = @import("split_queue.zig");

// OASIS Virtio 1.3 §§2.1, 2.7, 3.1 and 4.2.2.
const version_1: u64 = 1 << 32;
const status_acknowledge = 1;
const status_driver = 2;
const status_driver_ok = 4;
const status_features_ok = 8;
const status_needs_reset = 64;
const status_failed = 128;
const interrupt_used_buffer = 1;
const interrupt_config_change = 2;
const available_no_interrupt = 1;

pub const Register = enum(u32) {
    magic = 0x000,
    version = 0x004,
    device_id = 0x008,
    vendor_id = 0x00c,
    device_features = 0x010,
    device_features_select = 0x014,
    driver_features = 0x020,
    driver_features_select = 0x024,
    queue_select = 0x030,
    queue_size_max = 0x034,
    queue_size = 0x038,
    queue_ready = 0x044,
    queue_notify = 0x050,
    interrupt_status = 0x060,
    interrupt_ack = 0x064,
    status = 0x070,
    descriptor_low = 0x080,
    descriptor_high = 0x084,
    available_low = 0x090,
    available_high = 0x094,
    used_low = 0x0a0,
    used_high = 0x0a4,
    shared_memory_length_low = 0x0b0,
    shared_memory_length_high = 0x0b4,
    config_generation = 0x0fc,
    _,
};

const QueueState = struct {
    layout: split.Queue.Layout = .{
        .size = 0,
        .descriptors = 0,
        .available = 0,
        .used = 0,
    },
    active: ?split.Queue = null,
};

/// Modern split-ring transport. The caller serializes register accesses and buffer
/// ring updates with guest execution. Async backends must snapshot request data before
/// resuming and publish results only when the guest is stopped.
pub const Transport = struct {
    // Owner-only snapshot shared by devices in a VM with vectored FS
    // reads. Never inspect a ring or payload while a DMA write owns it.
    reserved: ?*const []const std.posix.iovec = null,
    device_id: u32,
    vendor_id: u32,
    device_features: u24,
    ram: []u8,
    ram_base: u64,
    queues: [2]QueueState = @splat(.{}),
    queue_count: u8,
    queue_limit: u16 = split.size_default,
    device_features_select: u32 = 0,
    driver_features_select: u32 = 0,
    driver_features: u64 = 0,
    queue_select: u32 = 0,
    status: u32 = 0,
    interrupt_status: u32 = 0,

    pub fn init(config: struct {
        device_id: u32,
        vendor_id: u32,
        device_features: u24 = 0,
        queue_count: u8 = 1,
        ram: []u8,
        ram_base: u64,
    }) Transport {
        std.debug.assert(config.device_id != 0);
        std.debug.assert(config.queue_count > 0);
        std.debug.assert(config.queue_count <= 2);
        return .{
            .device_id = config.device_id,
            .queue_count = config.queue_count,
            .vendor_id = config.vendor_id,
            .device_features = config.device_features,
            .ram = config.ram,
            .ram_base = config.ram_base,
        };
    }

    pub fn read(transport: *const Transport, register: Register) u32 {
        return switch (register) {
            .magic => 0x7472_6976,
            .version => 2,
            .device_id => transport.device_id,
            .vendor_id => transport.vendor_id,
            .device_features => switch (transport.device_features_select) {
                0 => transport.device_features,
                1 => 1,
                else => 0,
            },
            .queue_size_max => if (transport.queue_select < transport.queue_count)
                transport.queue_limit
            else
                0,
            .queue_ready => if (transport.queue_select < transport.queue_count)
                @intFromBool(transport.queues[transport.queue_select].active != null)
            else
                0,
            .interrupt_status => transport.interrupt_status,
            .status => transport.status,
            .shared_memory_length_low, .shared_memory_length_high => std.math.maxInt(u32),
            else => 0,
        };
    }

    /// Returns the queue index if the register write requests processing.
    pub fn write(transport: *Transport, register: Register, value: u32) !?u8 {
        switch (register) {
            .device_features_select => transport.device_features_select = value,
            .driver_features_select => transport.driver_features_select = value,
            .driver_features => {
                if (transport.status & status_features_ok == 0) {
                    transport.driver_features = switch (transport.driver_features_select) {
                        0 => addressWord(transport.driver_features, value, 0),
                        1 => addressWord(transport.driver_features, value, 32),
                        else => transport.driver_features,
                    };
                }
            },
            .queue_select => transport.queue_select = value,
            .queue_notify => {
                if (transport.activeQueue(value) != null) return @intCast(value);
            },
            .interrupt_ack => transport.interrupt_status &= ~value,
            .status => try transport.writeStatus(value),
            .queue_size,
            .queue_ready,
            .descriptor_low,
            .descriptor_high,
            .available_low,
            .available_high,
            .used_low,
            .used_high,
            => try transport.writeQueue(register, value),
            else => {},
        }
        return null;
    }

    pub fn checkAccess(transport: *const Transport, bytes: []const u8) !void {
        const reserved = transport.reserved orelse return;
        if (bytes.len == 0) return;
        const start = @intFromPtr(bytes.ptr);
        for (reserved.*) |v| {
            const page = @intFromPtr(v.base);
            if (start < page + v.len and page < start + bytes.len)
                return error.PlacementConflict;
        }
    }

    pub fn take(transport: *Transport, index: u8, scratch: []split.Buffer) !?[]split.Buffer {
        const queue = transport.activeQueue(index) orelse return null;
        try transport.checkAccess(queue.available);
        try transport.checkAccess(queue.descriptors);
        try transport.checkAccess(queue.used);
        const chain = queue.take(scratch) catch |failure| {
            transport.status |= status_needs_reset;
            transport.interrupt_status |= interrupt_config_change;
            return failure;
        } orelse return null;
        if (transport.reserved == null or transport.reserved.?.len == 0) return chain;
        errdefer queue.untake();
        for (chain) |buffer| try transport.checkAccess(buffer.bytes);
        return chain;
    }

    pub fn complete(transport: *Transport, options: struct {
        index: u8,
        written_bytes: u32,
    }) !void {
        const queue = transport.activeQueue(options.index) orelse return error.QueueInactive;
        try transport.checkAccess(queue.available);
        try transport.checkAccess(queue.used);
        try queue.complete(options.written_bytes);
        const flags = std.mem.readInt(u16, queue.available[0..2], .little);
        if (flags & available_no_interrupt == 0) {
            transport.interrupt_status |= interrupt_used_buffer;
        }
    }

    pub fn configChanged(transport: *Transport) void {
        transport.interrupt_status |= interrupt_config_change;
    }

    pub fn interruptAsserted(transport: *const Transport) bool {
        return transport.interrupt_status != 0;
    }

    fn activeQueue(transport: *Transport, index: u32) ?*split.Queue {
        if (index >= transport.queue_count) return null;
        if (transport.status & status_driver_ok == 0) return null;
        if (transport.status & (status_needs_reset | status_failed) != 0) return null;
        if (transport.queues[index].active) |*queue| return queue;
        return null;
    }

    fn writeStatus(transport: *Transport, value: u32) !void {
        if (value == 0) {
            for (&transport.queues) |*slot| {
                if (slot.active) |*queue| {
                    if (queue.inFlight() != 0) return error.RequestInFlight;
                }
            }
            transport.queues = @splat(.{});
            transport.device_features_select = 0;
            transport.driver_features_select = 0;
            transport.driver_features = 0;
            transport.queue_select = 0;
            transport.status = 0;
            transport.interrupt_status = 0;
            return;
        }

        const driver_bits = status_acknowledge | status_driver | status_driver_ok |
            status_features_ok | status_failed;
        var status = transport.status | (value & driver_bits);
        const offered = version_1 | transport.device_features;
        if (transport.driver_features & version_1 == 0 or
            transport.driver_features & ~offered != 0)
        {
            status &= ~@as(u32, status_features_ok);
        }
        const requirements = status_acknowledge | status_driver | status_features_ok;
        if (status & requirements != requirements) status &= ~@as(u32, status_driver_ok);
        transport.status = status;
    }

    fn writeQueue(transport: *Transport, register: Register, value: u32) !void {
        if (transport.queue_select >= transport.queue_count) return;
        const slot = &transport.queues[transport.queue_select];
        if (slot.active) |queue| {
            if (register == .queue_ready and value == 0) {
                if (queue.inFlight() != 0) return error.RequestInFlight;
                slot.active = null;
            }
            return;
        }
        switch (register) {
            .queue_size => slot.layout.size = std.math.cast(u16, value) orelse 0,
            .descriptor_low => {
                slot.layout.descriptors = addressWord(slot.layout.descriptors, value, 0);
            },
            .descriptor_high => {
                slot.layout.descriptors = addressWord(slot.layout.descriptors, value, 32);
            },
            .available_low => slot.layout.available = addressWord(slot.layout.available, value, 0),
            .available_high => {
                slot.layout.available = addressWord(slot.layout.available, value, 32);
            },
            .used_low => slot.layout.used = addressWord(slot.layout.used, value, 0),
            .used_high => slot.layout.used = addressWord(slot.layout.used, value, 32),
            .queue_ready => if (value == 1 and transport.status & status_features_ok != 0) {
                if (slot.layout.size > transport.queue_limit) {
                    transport.status |= status_needs_reset;
                    return error.InvalidQueueSize;
                }
                slot.active = split.Queue.init(
                    transport.ram,
                    transport.ram_base,
                    slot.layout,
                ) catch |failure| {
                    transport.status |= status_needs_reset;
                    return failure;
                };
            },
            else => unreachable,
        }
    }
};

fn addressWord(address: u64, word: u32, shift: u6) u64 {
    const mask = @as(u64, std.math.maxInt(u32)) << shift;
    return (address & ~mask) | (@as(u64, word) << shift);
}

test "modern MMIO driver negotiates, activates a queue, acknowledges and resets" {
    // Use a RAM base above 4 GiB to exercise the high address registers.
    var ram: [128]u8 = @splat(0);
    ram[4] = 1;
    ram[0] = 96;
    ram[8] = 1;
    ram[12] = 2;
    ram[34] = 1;
    var transport = Transport.init(.{
        .device_id = 2,
        .vendor_id = 0x575350,
        .ram = &ram,
        .ram_base = 1 << 32,
    });
    try std.testing.expectEqual(@as(u32, 0x7472_6976), transport.read(.magic));
    try std.testing.expectEqual(@as(u32, 2), transport.read(.version));
    try std.testing.expectEqual(@as(u32, 0), transport.read(.device_features));
    _ = try transport.write(.device_features_select, 1);
    try std.testing.expectEqual(@as(u32, 1), transport.read(.device_features));
    _ = try transport.write(.status, 3);
    _ = try transport.write(.status, 11);
    try std.testing.expectEqual(@as(u32, 3), transport.read(.status));

    _ = try transport.write(.driver_features_select, 1);
    _ = try transport.write(.driver_features, 1);
    _ = try transport.write(.status, 11);
    _ = try transport.write(.queue_select, 1);
    try std.testing.expectEqual(@as(u32, 0), transport.read(.queue_size_max));
    _ = try transport.write(.queue_select, 0);
    _ = try transport.write(.queue_size, 2);
    _ = try transport.write(.descriptor_high, 1);
    _ = try transport.write(.available_low, 32);
    _ = try transport.write(.available_high, 1);
    _ = try transport.write(.used_low, 48);
    _ = try transport.write(.used_high, 1);
    _ = try transport.write(.queue_ready, 1);
    try std.testing.expectEqual(@as(u32, 1), transport.read(.queue_ready));
    try std.testing.expectEqual(@as(?u8, null), try transport.write(.queue_notify, 0));

    _ = try transport.write(.status, 15);
    try std.testing.expectEqual(@as(?u8, 0), try transport.write(.queue_notify, 0));
    var scratch: [2]split.Buffer = undefined;
    const buffers = (try transport.take(0, &scratch)).?;
    buffers[0].bytes[0] = 42;
    try std.testing.expectError(error.RequestInFlight, transport.write(.status, 0));
    try transport.complete(.{ .index = 0, .written_bytes = 1 });
    try std.testing.expect(transport.interruptAsserted());
    try std.testing.expectEqual(@as(u32, 1), transport.read(.interrupt_status));
    _ = try transport.write(.interrupt_ack, 1);
    try std.testing.expect(!transport.interruptAsserted());
    try std.testing.expectEqual(@as(u8, 42), ram[96]);
    try std.testing.expectEqual(@as(u8, 1), ram[50]);

    _ = try transport.write(.status, 0);
    try std.testing.expectEqual(@as(u32, 0), transport.read(.status));
    try std.testing.expectEqual(@as(u32, 0), transport.read(.queue_ready));
    try std.testing.expect(!transport.interruptAsserted());
}

test "modern MMIO refuses a queue whose rings overlap" {
    var ram: [128]u8 = @splat(0);
    var transport = Transport.init(.{
        .device_id = 2,
        .vendor_id = 0x575350,
        .ram = &ram,
        .ram_base = 0,
    });
    _ = try transport.write(.status, 3);
    _ = try transport.write(.driver_features_select, 1);
    _ = try transport.write(.driver_features, 1);
    _ = try transport.write(.status, 11);
    _ = try transport.write(.queue_size, 2);
    try std.testing.expectError(error.OverlappingQueueRegions, transport.write(.queue_ready, 1));
    try std.testing.expectEqual(@as(u32, 0), transport.read(.queue_ready));
    try std.testing.expect(transport.read(.status) & status_needs_reset != 0);
}

test "placement excludes peer rings and payloads and permits unrelated progress" {
    const t = std.testing;
    var ram: [128]u8 = @splat(0);
    ram[0] = 96;
    ram[8] = 8;
    ram[12] = 2;
    ram[34] = 1;
    var peer = Transport.init(.{ .device_id = 2, .vendor_id = 1, .ram = &ram, .ram_base = 0 });
    peer.status = 15;
    peer.queues[0].active = try split.Queue.init(&ram, 0, .{
        .size = 2,
        .descriptors = 0,
        .available = 32,
        .used = 48,
    });
    var pages = [_]std.posix.iovec{.{ .base = ram[0..].ptr, .len = 2 }};
    const reserved: []const std.posix.iovec = &pages;
    peer.reserved = &reserved;
    var scratch: [2]split.Buffer = undefined;
    for ([_]usize{ 0, 32, 48, 95, 103 }) |offset| {
        pages[0].base = ram[offset..].ptr;
        try t.expectError(error.PlacementConflict, peer.take(0, &scratch));
        try t.expectEqual(0, peer.queues[0].active.?.inFlight());
    }
    pages[0].base = ram[104..].ptr;
    const chain = (try peer.take(0, &scratch)).?;
    try t.expectEqual(8, chain[0].bytes.len);
    pages[0].base = ram[50..].ptr;
    try t.expectError(error.PlacementConflict, peer.complete(.{ .index = 0, .written_bytes = 8 }));
    try t.expectEqual(0, ram[50]);
    pages[0].base = ram[104..].ptr;
    try peer.complete(.{ .index = 0, .written_bytes = 8 });
    try t.expectEqual(1, ram[50]);
}

test "larger FS rings do not expand the advertised limit on other devices" {
    var ram: [64]u8 = undefined;
    var device = Transport.init(.{
        .device_id = 2,
        .vendor_id = 0x575350,
        .ram = &ram,
        .ram_base = 0,
    });
    try std.testing.expectEqual(256, device.read(.queue_size_max));
    device.status = status_features_ok;
    _ = try device.write(.queue_size, 512);
    try std.testing.expectError(error.InvalidQueueSize, device.write(.queue_ready, 1));
    try std.testing.expect(device.queues[0].active == null);
}
