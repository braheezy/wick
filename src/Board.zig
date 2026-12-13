// Default ARM64 board from guest/platform.dts. Linux v6.8
// include/uapi/linux/serial_reg.h and Virtio 1.3 §§4.2.2, 5.1–5.3, 5.5 and 5.11.
const Board = @This();
const std = @import("std");
const Vm = @import("hvf/Vm.zig");

const Control = @import("virtio/control.zig").Device;

// Synchronous devices borrow the same RAM as the VM and stay on its owner
// thread. Block and filesystem workers are attached separately by Vm.start.
control: ?*Control = null,
expansion: union(enum) {
    empty,
    network: *@import("virtio/net.zig").Device,
    console: *Control,
} = .empty,
balloon: ?*@import("virtio/balloon.zig").Device = null,
registers: [8]u8 = @splat(0),

pub const Result = struct {
    value: u64 = 0,
    tx: ?u8 = null,
};

/// Call once per MMIO exit and pass value to Vm.complete. The caller owns
/// serial output. Unattached Virtio slots advertise device ID zero.
pub fn access(self: *Board, vm: *Vm, op: Vm.Access) !Result {
    const base = 0x0a00_0000;
    if (op.address < base or op.address >= base + 0x5000) return self.serial(op);
    const offset: u32 = @truncate(op.address & 0xfff);
    const spi: u32 = @intCast(34 + (op.address - base) / 0x1000);
    const config_bytes = spi == 36 or (spi == 37 and self.expansion != .console);
    const byte = config_bytes and offset >= 0x100 and op.width_bytes == 1 and op.write == null;
    if (offset >= 0x200 or (!byte and (op.width_bytes != 4 or offset % 4 != 0)))
        return error.InvalidDeviceAccess;
    switch (spi) {
        34 => if (vm.block) |w| return deviceAccess(vm, w, w.device, op, offset, spi),
        35 => if (self.control) |d| return deviceAccess(vm, d, d, op, offset, spi),
        36 => if (vm.fs) |w| return deviceAccess(vm, w, w.device, op, offset, spi),
        37 => switch (self.expansion) {
            .empty => {},
            inline else => |d| return deviceAccess(vm, d, d, op, offset, spi),
        },
        38 => if (self.balloon) |d| return deviceAccess(vm, d, d, op, offset, spi),
        else => unreachable,
    }
    return .{ .value = switch (offset) {
        0 => 0x74726976,
        4 => 2,
        else => 0,
    } };
}

fn deviceAccess(vm: *Vm, writer: anytype, device: anytype, op: Vm.Access, offset: u32, spi: u32) !Result {
    if (op.write) |value| {
        const previous = device.transport.interruptAsserted();
        try writer.write(@fromBackingInt(offset), @truncate(value));
        const level = device.transport.interruptAsserted();
        if (level != previous) try vm.setInterrupt(spi, level);
        return .{};
    }
    const value = device.read(offset);
    return .{ .value = if (op.width_bytes == 1) value & 255 else value };
}

fn serial(self: *Board, op: Vm.Access) !Result {
    const base = 0x0900_0000;
    if (op.address < base or op.address >= base + self.registers.len)
        return error.UnhandledGuestAddress;
    if (op.width_bytes != 1) return error.UnsupportedUartAccessSize;
    const index = op.address - base;
    if (op.write) |raw| {
        const value: u8 = @truncate(raw);
        if (index == 0 and self.registers[3] & 0x80 == 0) return .{ .tx = value };
        self.registers[index] = value;
        return .{};
    }
    return .{
        .value = switch (index) {
            2 => 0xc1, // FIFO present, no pending interrupt.
            5 => 0x60, // Transmitter and holding register empty.
            6 => 0xb0, // CTS, DSR and carrier detect.
            else => self.registers[index],
        },
    };
}

test "UART divisor writes do not transmit" {
    var board = Board{};
    var op = Vm.Access{ .address = 0x0900_0003, .width_bytes = 1, .write = 0x80 };
    _ = try board.serial(op);
    op.address -= 3;
    op.write = 42;
    try std.testing.expect((try board.serial(op)).tx == null);
    op.write = null;
    try std.testing.expectEqual(42, (try board.serial(op)).value);
    op.width_bytes = 4;
    try std.testing.expectError(error.UnsupportedUartAccessSize, board.serial(op));
}

test "empty slots identify modern virtio and reject malformed accesses" {
    var board = Board{};
    var vm: Vm = undefined;
    vm.block = null;
    vm.fs = null;
    var op = Vm.Access{ .address = 0x0a000000, .width_bytes = 4, .write = null };
    for (0..5) |i| {
        op.address = 0x0a000000 + 0x1000 * i;
        try std.testing.expectEqual(0x74726976, (try board.access(&vm, op)).value);
        op.address += 4;
        try std.testing.expectEqual(2, (try board.access(&vm, op)).value);
        op.address += 4;
        try std.testing.expectEqual(0, (try board.access(&vm, op)).value);
        op.address += 1;
        try std.testing.expectError(error.InvalidDeviceAccess, board.access(&vm, op));
    }
    op.address = 0x0a000200;
    try std.testing.expectError(error.InvalidDeviceAccess, board.access(&vm, op));
    op.address = 0x0a005000;
    try std.testing.expectError(error.UnhandledGuestAddress, board.access(&vm, op));
}
