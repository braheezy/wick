// macOS 27.2 SDK sys/mman.h. The caller owns the file and must keep its
// size stable and prevent concurrent writers until deinit.
const FileDisk = @This();
const std = @import("std");
const hvf = @import("hvf");
const Vm = @import("Vm.zig");
const block = @import("../virtio/block.zig");

device: block.Device,

/// Map a read/write raw disk without copying it. Call after Vm.init and
/// pass &disk.device to Vm.start. Keep the disk stable until Vm.stop.
pub fn init(io: std.Io, vm: *Vm, file: std.Io.File) !FileDisk {
    const size = std.math.cast(usize, try file.length(io)) orelse return error.InvalidDiskSize;
    if (size == 0 or size % block.sector_bytes != 0) return error.InvalidDiskSize;
    const ptr = hvf.mmap(null, size, hvf.PROT_READ | hvf.PROT_WRITE, hvf.MAP_SHARED, file.handle, 0);
    if (ptr == hvf.MAP_FAILED) return error.DiskMapFailed;
    const bytes: [*]u8 = @ptrCast(ptr orelse return error.NullDiskMapping);
    var device = block.Device.init(.{ .ram = vm.ram, .base = Vm.ram_base, .disk = bytes[0..size] });
    device.sync = flush;
    device.sync_granularity = std.heap.pageSize();
    return .{ .device = device };
}

fn flush(bytes: []u8) !void {
    if (hvf.msync(bytes.ptr, bytes.len, hvf.MS_SYNC) != 0) return error.DiskFlushFailed;
}

pub fn deinit(self: *FileDisk) !void {
    const disk = self.device.disk;
    if (hvf.munmap(disk.ptr, disk.len) != 0) return error.DiskUnmapFailed;
    self.* = undefined;
}

test "raw disks require complete sectors and survive unmap" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "disk", .{ .read = true });
    defer file.close(t.io);
    var ram: [4096]u8 = @splat(0);
    var vm: Vm = undefined;
    vm.ram = &ram;
    for ([_]u64{ 0, 511, 513 }) |size| {
        try file.setLength(t.io, size);
        try t.expectError(error.InvalidDiskSize, init(t.io, &vm, file));
    }
    try file.setLength(t.io, 512);
    var disk = try init(t.io, &vm, file);
    disk.device.disk[511] = 42;
    const synced = disk.device.sync.?(disk.device.disk);
    try disk.deinit();
    try synced;
    var reopened = try init(t.io, &vm, file);
    const last = reopened.device.disk[511];
    try reopened.deinit();
    try t.expectEqual(42, last);
}
