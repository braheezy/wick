const std = @import("std");
const split = @import("split_queue.zig");
const mmio = @import("mmio.zig");

// Virtio 1.3 §5.2.4 and §5.2.6. The caller owns the disk backing.
pub const sector_bytes = 512;
const feature_flush = 1 << 9;

pub const Device = struct {
    transport: mmio.Transport,
    disk: []u8,
    sync: ?*const fn ([]u8) anyerror!void = null,
    flush_count: u64 = 0,

    pub fn init(options: struct { ram: []u8, base: u64, disk: []u8 }) Device {
        std.debug.assert(options.disk.len % sector_bytes == 0);
        return .{
            .transport = mmio.Transport.init(.{
                .device_id = 2,
                .vendor_id = 0x575350,
                .device_features = feature_flush,
                .ram = options.ram,
                .ram_base = options.base,
            }),
            .disk = options.disk,
        };
    }

    pub fn read(self: *const Device, offset: u32) u32 {
        const capacity = self.disk.len / sector_bytes;
        return switch (offset) {
            0x100 => @truncate(capacity),
            0x104 => @truncate(capacity >> 32),
            else => self.transport.read(@fromBackingInt(offset)),
        };
    }

    pub fn write(self: *Device, register: mmio.Register, value: u32) !void {
        const index = try self.transport.write(register, value) orelse return;
        var scratch: [split.size_max]split.Buffer = undefined;
        for (0..split.size_max) |_| {
            const chain = try self.transport.take(index, &scratch) orelse break;
            const written = try self.process(chain);
            try self.transport.complete(.{ .index = index, .written_bytes = written });
        }
    }

    fn process(self: *Device, chain: []const split.Buffer) !u32 {
        if (chain.len < 2) return error.MissingBlockStatus;
        const status = chain[chain.len - 1];
        if (!status.writable or status.bytes.len != 1) return error.InvalidBlockStatus;
        const written = self.transfer(chain[0], chain[1 .. chain.len - 1]) catch |failure| {
            status.bytes[0] = if (failure == error.UnsupportedRequest) 2 else 1;
            return 1;
        };
        status.bytes[0] = 0;
        return written + 1;
    }

    fn transfer(self: *Device, header: split.Buffer, buffers: []const split.Buffer) !u32 {
        if (header.writable or header.bytes.len != 16) return error.InvalidHeader;
        const operation = std.mem.readInt(u32, header.bytes[0..4], .little);
        const sector = std.mem.readInt(u64, header.bytes[8..16], .little);
        if (operation == 4) {
            if (self.transport.driver_features & feature_flush == 0) {
                return error.UnsupportedRequest;
            }
            if (buffers.len != 0 or sector != 0) return error.InvalidFlush;
            if (self.sync) |sync| try sync(self.disk);
            self.flush_count += 1;
            return 0;
        }
        if (operation > 1) return error.UnsupportedRequest;
        const reading = operation == 0;
        if (sector >= self.disk.len / sector_bytes) return error.InvalidSector;
        const start = sector * sector_bytes;
        var size: usize = 0;
        // Validate the entire scatter/gather request before mutating disk or guest buffers.
        for (buffers) |buffer| {
            if (buffer.writable != reading) return error.InvalidDirection;
            if (buffer.bytes.len > self.disk.len - start - size) return error.InvalidSector;
            size += buffer.bytes.len;
        }
        if (size % sector_bytes != 0 or size >= std.math.maxInt(u32)) return error.InvalidLength;
        var offset = start;
        for (buffers) |buffer| {
            const data = self.disk[offset..][0..buffer.bytes.len];
            if (reading) {
                @memcpy(buffer.bytes, data);
            } else {
                @memcpy(data, buffer.bytes);
            }
            offset += buffer.bytes.len;
        }
        if (!reading and self.transport.driver_features & feature_flush == 0) {
            if (self.sync) |sync| try sync(self.disk);
        }
        return if (reading) @intCast(size) else 0;
    }
};

test "a write crossing the last sector leaves the entire disk intact" {
    var disk: [512]u8 = @splat(0);
    var ram: [1041]u8 = @splat(0);
    ram[0] = 1;
    ram[16] = 42;
    var device = Device.init(.{ .ram = &ram, .base = 0, .disk = &disk });
    const chain = [_]split.Buffer{
        .{ .bytes = ram[0..16], .writable = false },
        .{ .bytes = ram[16..528], .writable = false },
        .{ .bytes = ram[528..1040], .writable = false },
        .{ .bytes = ram[1040..], .writable = true },
    };
    try std.testing.expectEqual(@as(u32, 1), try device.process(&chain));
    try std.testing.expectEqual(@as(u8, 1), ram[1040]);
    try std.testing.expectEqual(@as(u8, 0), disk[0]);
}
