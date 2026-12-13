// Virtio 1.3 §§5.1.2–5.1.6. Modern split queues, no offloads or merged RX.
// Zig 0.17.0 bundled Linux UAPI linux/virtio_net.h and virtio_ids.h.
const std = @import("std");
const abi = @import("virtio_abi");
const mmio = @import("mmio.zig");
const split = @import("split_queue.zig");
const header = @sizeOf(abi.virtio_net_hdr_v1);
pub const burst_max = 8;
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
    // Optional same-size continuation, reusing the previous frame in place.
    next: ?*const fn (*anyopaque, []u8) bool = null,
    exchange: *const fn (*anyopaque, []u8) bool,
    // A queued backend copies TX now and delivers independent RX via inject.
    queued: bool = false,
};

pub const Device = struct {
    transport: mmio.Transport,
    mac: [6]u8,
    backend: ?Backend,
    packet: [header + max_frame]u8 = undefined,
    pending: usize = 0,
    remaining: usize = 0,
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
        self.remaining = 0;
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
        if (backend.queued) return true;
        @memset(self.packet[0..header], 0);
        self.pending = size;
        self.remaining = burst_max - 1;
        return true;
    }

    /// Owner-only ingress. Never retain a host packet across queue starvation.
    /// The caller propagates interruptAsserted after each batch.
    pub fn inject(self: *Device, frame: []const u8) !void {
        if (frame.len < 14 or frame.len > max_frame) return error.InvalidEthernetFrame;
        const backend = self.backend orelse return error.Disconnected;
        if (!backend.queued) return error.SynchronousBackend;
        std.debug.assert(self.pending == 0);
        var scratch: [split.size_max]split.Buffer = undefined;
        const chain = try self.transport.take(rx, &scratch) orelse {
            self.dropped +|= 1;
            return;
        };
        @memset(self.packet[0..header], 0);
        @memcpy(self.packet[header..][0..frame.len], frame);
        self.pending = header + frame.len;
        const written = self.scatter(chain);
        self.pending = 0;
        if (written == 0) self.dropped +|= 1 else self.received +|= 1;
        const previous = self.transport.interruptAsserted();
        try self.transport.complete(.{ .index = rx, .written_bytes = written });
        if (!previous and self.transport.interruptAsserted()) self.assertions +|= 1;
    }

    fn deliver(self: *Device, scratch: []split.Buffer) !void {
        // Bound fan-out even for a backend that always has another packet.
        for (0..burst_max) |_| {
            if (self.pending == 0) return;
            const chain = try self.transport.take(rx, scratch) orelse return;
            const written = self.scatter(chain);
            if (written == 0) self.dropped +|= 1 else self.received +|= 1;
            try self.transport.complete(.{ .index = rx, .written_bytes = written });
            const size = self.pending;
            self.pending = 0;
            if (self.remaining == 0) return;
            self.remaining -= 1;
            const backend = self.backend orelse return;
            const next = backend.next orelse return;
            if (!next(backend.context, self.packet[header..size])) return;
            self.pending = size;
        }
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

test "short RX drops one frame and starvation preserves the burst budget" {
    var ram: [512]u8 = @splat(0);
    var context: u8 = 0;
    var device = Device.init(&ram, 0, @splat(0), .{
        .context = &context,
        .exchange = reflect,
        .next = reflect,
    });
    device.transport.status = 15;
    device.transport.queues[rx].active = try split.Queue.init(&ram, 0, .{
        .size = 2,
        .descriptors = 0,
        .available = 32,
        .used = 48,
    });
    var frame: [26]u8 = @splat(0);
    try std.testing.expect(device.transmit(&.{.{ .bytes = &frame, .writable = false }}));
    ram[0] = 192;
    ram[12] = 2;
    ram[192] = 99;
    for (0..burst_max) |i| {
        ram[8] = if (i == 0) 25 else 26;
        ram[34] += 1;
        try device.write(.queue_notify, rx);
        if (i == 0) try std.testing.expectEqual(99, ram[192]);
        if (i + 1 < burst_max) try std.testing.expectEqual(26, device.pending);
    }
    try std.testing.expectEqual(1, device.dropped);
    try std.testing.expectEqual(burst_max - 1, device.received);
    try std.testing.expectEqual(0, device.pending);
    try std.testing.expect(device.transmit(&.{.{ .bytes = &frame, .writable = false }}));
    try device.write(.status, 0);
    try std.testing.expectEqual(0, device.remaining);
    try std.testing.expectEqual(0, device.pending);
}

test "queued ingress requires a live RX descriptor and completes without a guest TX kick" {
    var ram: [512]u8 = @splat(0);
    var context: u8 = 0;
    var device = Device.init(&ram, 0, @splat(0), .{
        .context = &context,
        .exchange = reflect,
        .queued = true,
    });
    const frame: [14]u8 = @splat(17);
    try std.testing.expectError(error.InvalidEthernetFrame, device.inject(frame[0..13]));
    try device.inject(&frame);
    try std.testing.expectEqual(1, device.dropped);
    device.transport.status = 15;
    device.transport.queues[rx].active = try split.Queue.init(&ram, 0, .{
        .size = 2,
        .descriptors = 80,
        .available = 112,
        .used = 128,
    });
    ram[81] = 1;
    ram[88] = 26;
    ram[92] = 2;
    ram[114] = 1;
    try device.inject(&frame);
    try std.testing.expectEqualSlices(u8, &frame, ram[268..282]);
    try std.testing.expectEqual(26, ram[136]);
    try std.testing.expect(device.transport.interruptAsserted());
    try std.testing.expectEqual(1, device.received);
    try device.inject(&frame);
    try std.testing.expectEqual(2, device.dropped);
    try std.testing.expectEqual(0, device.pending);
    device.disconnect();
    try std.testing.expectError(error.Disconnected, device.inject(&frame));
}
