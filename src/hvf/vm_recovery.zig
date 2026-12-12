// Signed integration check using only the public Wisp module. No guest
// code runs in these two VMs. The normal Linux boot follows in-process.
const std = @import("std");
const wisp = @import("wisp");
const Vm = wisp.Vm;

pub fn verify(io: std.Io, images: Vm.Images) !void {
    for ([_]bool{ true, false }) |fail| {
        var disk: [512]u8 = @splat(0);
        const vm = try Vm.init(std.heap.page_allocator, images);
        var block = wisp.block.Device.init(.{
            .ram = vm.ram,
            .base = Vm.ram_base,
            .disk = &disk,
        });
        var fs = wisp.fs.Device.init(vm.ram, if (fail) Vm.ram_base + 4096 else Vm.ram_base);
        const result = exercise(vm, io, .{ .block = &block, .fs = &fs }, fail);
        try vm.deinit();
        try result;
        if (disk[0] != (if (fail) @as(u8, 0) else 43)) return error.WriteNotDrained;
    }
    std.log.info("VM startup rollback, device reset and pending write shutdown verified", .{});
}

fn exercise(vm: *Vm, io: std.Io, devices: Vm.Devices, fail: bool) !void {
    if (fail) {
        // FS attachment is checked after creating the vCPU and block worker.
        if (vm.start(io, devices)) |_| return error.ExpectedStartFailure else |err| {
            if (err != error.DeviceRamMismatch) return err;
        }
        if (vm.block != null or vm.fs != null or vm.created) return error.PartialRollback;
        return;
    }
    try vm.start(io, devices);
    if (vm.start(io, devices)) |_| return error.DoubleStart else |err| {
        if (err != error.InvalidVmState) return err;
    }
    const worker = vm.block.?;
    try submit(vm.ram, worker, 42);
    try worker.write(.status, 0);
    if (worker.busy or vm.ram[768] != 0 or worker.device.disk[0] != 42 or
        worker.device.transport.queues[0].active != null) return error.ResetNotDrained;
    try submit(vm.ram, worker, 43);
    const stopper = try std.Thread.spawn(.{}, Vm.requestStop, .{vm});
    stopper.join();
    if (vm.next()) |_| return error.MissedStop else |err| {
        if (err != error.ShutdownRequested) return err;
    }
    try vm.stop();
    if (vm.ram[768] != 0 or vm.ram[82] != 1) return error.WriteNotPublished;
    try vm.stop();
}

// Virtio 1.3 §§2.7, 4.2 and 5.2. One sector write, three direct descriptors.
fn submit(ram: []u8, worker: *wisp.BlockWorker, byte: u8) !void {
    @memset(ram[0..1024], 0);
    for ([_]u64{ 128, 256, 768 }, [_]u32{ 16, 512, 1 }, 0..) |offset, len, i| {
        const desc = ram[i * 16 ..][0..16];
        std.mem.writeInt(u64, desc[0..8], Vm.ram_base + offset, .little);
        std.mem.writeInt(u32, desc[8..12], len, .little);
        desc[12] = if (i == 2) 2 else 1;
        desc[14] = @intCast(i + 1);
    }
    ram[66] = 1;
    ram[128] = 1;
    ram[256] = byte;
    ram[768] = 0xff;
    try worker.write(.status, 3);
    try worker.write(.driver_features_select, 1);
    try worker.write(.driver_features, 1);
    try worker.write(.status, 11);
    try worker.write(.queue_size, 4);
    try worker.write(.descriptor_low, Vm.ram_base);
    try worker.write(.available_low, Vm.ram_base + 64);
    try worker.write(.used_low, Vm.ram_base + 80);
    try worker.write(.queue_ready, 1);
    try worker.write(.status, 15);
    try worker.write(.queue_notify, 0);
    ram[256] = 99;
    if (!worker.busy or ram[768] != 0xff) return error.NoPendingWrite;
}
