// Virtio 1.3 §§5.1.2–5.1.6. Modern split queues, no offloads or merged RX.
// Zig 0.17.0 bundled Linux UAPI linux/virtio_net.h and virtio_ids.h.
const std = @import("std");
const abi = @import("virtio_abi");
const mmio = @import("mmio.zig");
const split = @import("split_queue.zig");
const header = @sizeOf(abi.virtio_net_hdr_v1);
const max_frame = 14 + 1500;
const rx = 0;
const tx = 1;

comptime {
    std.debug.assert(header == 12);
    std.debug.assert(@offsetOf(abi.virtio_net_hdr_v1, "num_buffers") == 10);
    std.debug.assert(@offsetOf(abi.virtio_net_config, "mac") == 0);
    std.debug.assert(abi.VIRTIO_ID_NET == 1 and abi.VIRTIO_NET_F_MAC == 5);
}

// Called synchronously on the ring owner. The backend may transform the
// borrowed Ethernet frame in place. No blocking, retaining slices or host I/O.
pub const Backend = struct {
    context: *anyopaque,
    reset: ?*const fn (*anyopaque) void = null,
    exchange: *const fn (*anyopaque, []u8) bool,
};

pub const Device = struct {
    transport: mmio.Transport,
    mac: [6]u8,
    backend: ?Backend,
    packet: [header + max_frame]u8 = undefined,
    pending: usize = 0,
    sent: u64 = 0,
    received: u64 = 0,
    dropped: u64 = 0,
    copied: u64 = 0,
    kicks: u64 = 0,
    assertions: u64 = 0,

    pub fn init(ram: []u8, base: u64, mac: [6]u8, backend: Backend) Device {
        return .{
            .transport = mmio.Transport.init(.{
                .ram = ram,
                .ram_base = base,
                .device_id = abi.VIRTIO_ID_NET,
                .device_features = 1 << abi.VIRTIO_NET_F_MAC,
                .vendor_id = 0x575350,
                .queue_count = 2,
            }),
            .mac = mac,
            .backend = backend,
        };
    }

    pub fn disconnect(self: *Device) void {
        self.resetBackend();
        self.backend = null;
    }

    fn resetBackend(self: *Device) void {
        if (self.backend) |backend| {
            if (backend.reset) |reset| reset(backend.context);
        }
        self.pending = 0;
    }

    pub fn read(self: *const Device, offset: u32) u32 {
        if (offset < 0x100) return self.transport.read(@fromBackingInt(offset));
        const index = offset - 0x100;
        return if (index < self.mac.len) self.mac[index] else 0;
    }

    pub fn write(self: *Device, register: mmio.Register, value: u32) !void {
        const previous = self.transport.interruptAsserted();
        defer if (!previous and self.transport.interruptAsserted()) {
            self.assertions +|= 1;
        };
        const queue = try self.transport.write(register, value);
        if (value == 0 and (register == .status or register == .queue_ready)) self.resetBackend();
        if (queue == null) return;
        self.kicks +|= 1;
        var scratch: [split.size_max]split.Buffer = undefined;
        try self.deliver(&scratch);
        if (queue.? != tx) return;
        for (0..split.size_max) |_| {
            const chain = try self.transport.take(tx, &scratch) orelse break;
            self.sent +|= 1;
            if (!self.transmit(chain)) self.dropped +|= 1;
            try self.transport.complete(.{ .index = tx, .written_bytes = 0 });
            try self.deliver(&scratch);
        }
    }

    // Retain at most one response when the guest has no RX buffers. Later
    // transmissions are consumed and dropped until a receive buffer arrives.
    fn transmit(self: *Device, chain: []const split.Buffer) bool {
        const backend = self.backend orelse return false;
        if (self.pending != 0) return false;
        var size: usize = 0;
        for (chain) |part| {
            if (part.writable or part.bytes.len > self.packet.len - size) return false;
            @memcpy(self.packet[size..][0..part.bytes.len], part.bytes);
            size += part.bytes.len;
            self.copied +|= part.bytes.len;
        }
        if (size < header + 14 or self.packet[0] != 0 or self.packet[1] != 0) return false;
        if (!backend.exchange(backend.context, self.packet[header..size])) return false;
        @memset(self.packet[0..header], 0);
        self.pending = size;
        return true;
    }

    fn deliver(self: *Device, scratch: []split.Buffer) !void {
        if (self.pending == 0) return;
        const chain = try self.transport.take(rx, scratch) orelse return;
        const written = self.scatter(chain);
        if (written == 0) self.dropped +|= 1 else self.received +|= 1;
        self.pending = 0;
        try self.transport.complete(.{ .index = rx, .written_bytes = written });
    }

    fn scatter(self: *Device, chain: []const split.Buffer) u32 {
        var remaining = self.pending;
        for (chain) |part| {
            if (!part.writable) return 0;
            remaining -|= part.bytes.len;
        }
        if (remaining != 0) return 0;
        var offset: usize = 0;
        for (chain) |part| {
            const n = @min(part.bytes.len, self.pending - offset);
            @memcpy(part.bytes[0..n], self.packet[offset..][0..n]);
            offset += n;
            if (offset == self.pending) break;
        }
        self.copied +|= offset;
        return @intCast(offset);
    }
};

fn reflect(_: *anyopaque, frame: []u8) bool {
    frame[0] ^= 1;
    return true;
}

test "RX starvation holds one independent reply and reset or disconnect discards it" {
    var ram: [512]u8 = @splat(0);
    var context: u8 = 0;
    var device = Device.init(&ram, 0, @splat(0), .{ .context = &context, .exchange = reflect });
    device.transport.status = 15;
    device.transport.queues[tx].active = try split.Queue.init(&ram, 0, .{ .size = 2, .descriptors = 0, .available = 32, .used = 48 });
    device.transport.queues[rx].active = try split.Queue.init(&ram, 0, .{ .size = 2, .descriptors = 80, .available = 112, .used = 128 });
    // Head zero in each ring, TX at 192 and RX at 256.
    ram[0] = 192;
    ram[8] = 26;
    ram[81] = 1;
    ram[88] = 26;
    ram[92] = 2;
    ram[34] = 1;
    try device.write(.queue_notify, tx);
    try std.testing.expectEqual(26, device.pending);
    ram[204] = 99;
    ram[34] = 2;
    try device.write(.queue_notify, tx);
    try std.testing.expectEqual(1, device.dropped);
    ram[114] = 1;
    try device.write(.queue_notify, rx);
    try std.testing.expectEqual(1, ram[268]);
    try std.testing.expectEqual(26, ram[136]);
    try std.testing.expectEqual(1, ram[130]);
    ram[34] = 3;
    try device.write(.queue_notify, tx);
    try std.testing.expectEqual(26, device.pending);
    device.disconnect();
    try std.testing.expectEqual(0, device.pending);
    ram[34] = 4;
    try device.write(.queue_notify, tx);
    try std.testing.expectEqual(2, device.dropped);
    device.backend = .{ .context = &context, .exchange = reflect };
    ram[34] = 5;
    try device.write(.queue_notify, tx);
    try std.testing.expectEqual(26, device.pending);
    ram[12] = 1;
    ram[34] = 6;
    try std.testing.expectError(error.DescriptorCycle, device.write(.queue_notify, tx));
    try device.write(.status, 0);
    try std.testing.expectEqual(0, device.pending);
    try std.testing.expect(device.transport.queues[rx].active == null);
}

test "reject invalid TX and preflight all RX buffers before scattering" {
    var data: [header + max_frame + 1]u8 = @splat(0);
    var context: u8 = 0;
    var device = Device.init(&data, 0, @splat(0), .{ .context = &context, .exchange = reflect });
    try std.testing.expect(!device.transmit(&.{.{ .bytes = &data, .writable = false }}));
    try std.testing.expect(!device.transmit(&.{.{ .bytes = data[0..25], .writable = false }}));
    var chain = [_]split.Buffer{ .{ .bytes = data[0..4], .writable = false }, .{ .bytes = data[4..26], .writable = true } };
    try std.testing.expect(!device.transmit(&chain));
    chain[1].writable = false;
    data[0] = 1;
    try std.testing.expect(!device.transmit(&chain));
    data[0] = 0;
    try std.testing.expect(device.transmit(&chain));
    @memset(&data, 42);
    chain[0].writable = true;
    try std.testing.expectEqual(0, device.scatter(&chain));
    try std.testing.expectEqual(0, device.scatter(chain[0..1]));
    try std.testing.expectEqual(42, data[0]);
    chain[1].writable = true;
    try std.testing.expectEqual(26, device.scatter(&chain));
    try std.testing.expectEqual(1, data[header]);
    try std.testing.expectEqual(42, data[26]);
}
