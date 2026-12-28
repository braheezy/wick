// Single-owner ARM64 Linux VM. macOS 27.2 SDK Hypervisor/{hv_vm,hv_vcpu,
// hv_gic,hv_gic_config}.h. The in-kernel GIC requires macOS 15 or newer.
// Boot protocol: Linux v6.8 Documentation/arch/arm64/booting.rst.
// Addresses and IRQ assignments match guest/platform.dts.
const Vm = @This();
const vcpu = @import("cpu.zig");
const Trap = vcpu.Trap;
const check = vcpu.check;
const wake = vcpu.wake;
pub const Access = vcpu.Access;
const Secondary = @import("Secondary.zig");
const std = @import("std");
const hvf = @import("hvf");
const linux = @import("../linux_image.zig");
const BlockWorker = @import("../virtio/BlockWorker.zig");
const FsWorker = @import("../virtio/FsWorker.zig");

pub const boot = @import("../boot_layout.zig");
pub const ram_base = boot.base;
// Compatibility constants for the default board.
pub const ram_size_bytes = boot.default.ram_bytes;
pub const dtb_offset = boot.default.dtb_offset;
pub const initrd_offset = boot.default.initrd_offset;
const host_page_bytes = 16384;
const permissions = hvf.HV_MEMORY_READ | hvf.HV_MEMORY_WRITE | hvf.HV_MEMORY_EXEC;

/// Supply an uncompressed ARM64 Image, a DTB matching this board and
/// an initramfs. Wisp checks placement. The caller owns DTB contents.
pub const Images = struct {
    cpu_count: u8 = 1,
    ram_mib: usize = boot.default_mib,
    kernel: []const u8,
    dtb: []const u8,
    initramfs: []const u8,
    initrd_capacity: usize = boot.region_bytes,
};

pub const Devices = struct {
    // Borrowed through stop. See LocalRead for concurrency constraints.
    local_read: ?vcpu.LocalRead = null,
    block: ?*@import("../virtio/block.zig").Device = null,
    second_block: ?*@import("../virtio/block.zig").Device = null,
    fs: ?*@import("../virtio/fs.zig").Device = null,
    handoff: ?*FsWorker.Handoff = null,
    spin_limit: u12 = 0,
    lookup_bursts: bool = false,
    // Caller must guard all peer transports with &vm.reserved and exclude
    // raw RAM access while busy. Ordinary embedders retain the exit barrier.
    guarded_placement: bool = false,
};

pub const Exit = union(enum) { progress, power_off, mmio: Access };

allocator: std.mem.Allocator,
ram: []u8,
reserved: []const std.posix.iovec = &.{},
local_read: ?vcpu.LocalRead = null,
entry: u64,
dtb_address: u64,
block: ?*BlockWorker = null,
second_block: ?*BlockWorker = null,
fs: ?*FsWorker = null,
state: enum { prepared, running, mmio, halted, stopped } = .prepared,
created: bool = false,
mapped: bool = false,
stop_requested: std.atomic.Value(bool) = .init(false),
cpu: ?hvf.hv_vcpu_t = null,
info: [*c]hvf.hv_vcpu_exit_t = null,
secondaries: [boot.max_cpus - 1]Secondary = undefined,
secondary_count: u8 = 0,
cpu_count: u8,
mmio_cpu: ?*Secondary = null,
mmio_trap: Trap = undefined,
owner: std.Thread.Id,

/// Copies the guest images. The allocator owns runtime and worker metadata
/// and staging buffers. Anonymous RAM stays sparse and page aligned.
/// Keep lifecycle calls on this thread until deinit. Other threads may
/// borrow interrupt and requestStop only while the vCPU is alive.
pub fn init(allocator: std.mem.Allocator, images: Images) !*Vm {
    if (images.cpu_count == 0 or images.cpu_count > boot.max_cpus) return error.InvalidCpuCount;
    const memory = try boot.calculateWithInitrd(images.ram_mib, images.initrd_capacity);
    const layout = try linux.layout(images.kernel, memory.dtb_offset);
    if (images.dtb.len == 0 or images.dtb.len > boot.region_bytes)
        return error.InvalidDeviceTreeSize;
    if (images.initramfs.len > images.initrd_capacity) return error.InitramfsTooLarge;
    const self = try allocator.create(Vm);
    errdefer allocator.destroy(self);
    if (hvf.getpagesize() != host_page_bytes) return error.HostPageSize;
    const flags = hvf.MAP_PRIVATE | hvf.MAP_ANON;
    const mapping = hvf.mmap(null, memory.ram_bytes, hvf.PROT_READ | hvf.PROT_WRITE, flags, -1, 0);
    if (mapping == hvf.MAP_FAILED) return error.HostRamAllocationFailed;
    const ptr: [*]u8 = @ptrCast(mapping orelse return error.NullHostMapping);
    self.* = .{
        .ram = ptr[0..memory.ram_bytes],
        .cpu_count = images.cpu_count,
        .dtb_address = ram_base + memory.dtb_offset,
        .allocator = allocator,
        .entry = ram_base + layout.offset,
        .owner = std.Thread.getCurrentId(),
    };
    @memcpy(self.ram[layout.offset..][0..images.kernel.len], images.kernel);
    @memcpy(self.ram[memory.dtb_offset..][0..images.dtb.len], images.dtb);
    @memcpy(self.ram[memory.initrd_offset..][0..images.initramfs.len], images.initramfs);
    return self;
}

/// Borrow the supplied devices and their backings until stop. A failed
/// start unwinds acquired resources. Each VM can be started only once.
pub fn start(self: *Vm, io: std.Io, devices: Devices) !void {
    self.assertOwner();
    if (self.state != .prepared) return error.InvalidVmState;
    self.setup(io, devices) catch |failure| {
        try self.stop();
        return failure;
    };
    self.state = .running;
}

fn setup(self: *Vm, io: std.Io, devices: Devices) !void {
    if (devices.local_read) |reg| {
        if (reg.address % 4 != 0) return error.InvalidLocalRead;
    }
    if (hvf.dlsym(hvf.RTLD_DEFAULT, "hv_gic_create") == null) return error.GicUnavailable;
    try check("hv_vm_create", hvf.hv_vm_create(null));
    self.created = true;
    try check("hv_vm_map", hvf.hv_vm_map(self.ram.ptr, ram_base, self.ram.len, permissions));
    self.mapped = true;
    try createGic(self.cpu_count);
    var id: hvf.hv_vcpu_t = 0;
    try check("hv_vcpu_create", hvf.hv_vcpu_create(&id, &self.info, null));
    self.cpu = id;
    try vcpu.configureCpu(id, self.info, 0);
    try vcpu.bootCpu(id, self.entry, self.dtb_address);
    self.local_read = devices.local_read;
    for (1..self.cpu_count) |index| {
        const cpu = &self.secondaries[index - 1];
        cpu.* = .{ .io = io, .primary = id, .index = @intCast(index) };
        cpu.local_read = devices.local_read;
        self.secondary_count += 1;
        try cpu.create();
    }
    if (devices.block != null and devices.block == devices.second_block) return error.DuplicateBlockDevice;
    for ([_]?*@import("../virtio/block.zig").Device{ devices.block, devices.second_block }, [_]*?*BlockWorker{ &self.block, &self.second_block }) |maybe, slot| {
        const device = maybe orelse continue;
        try self.validateRam(device.transport.ram, device.transport.ram_base);
        const worker = try self.allocator.create(BlockWorker);
        errdefer self.allocator.destroy(worker);
        // File capacity is independent of the bounded worker staging area.
        const size = if (device.backing != null) @import("../virtio/block.zig").file_staging_bytes else try std.math.add(usize, device.disk.len, 17);
        const staging = try self.allocator.alloc(u8, size);
        errdefer self.allocator.free(staging);
        worker.* = .{ .io = io, .device = device, .staging = staging, .wake = wake, .wake_id = id };
        try worker.start();
        slot.* = worker;
    }
    if (devices.fs) |device| {
        try self.validateRam(device.transport.ram, device.transport.ram_base);
        const worker = try self.allocator.create(FsWorker);
        errdefer self.allocator.destroy(worker);
        worker.* = .{
            .io = io,
            .device = device,
            .wake = wake,
            .wake_id = id,
            .spin_limit = devices.spin_limit,
            .lookup_bursts = devices.lookup_bursts,
            .reservation = if (devices.guarded_placement) &self.reserved else null,
            .handoff = devices.handoff,
        };
        try worker.start();
        self.fs = worker;
    }
}

fn validateRam(self: *Vm, bytes: []u8, base: u64) !void {
    if (bytes.ptr != self.ram.ptr or bytes.len != self.ram.len or base != ram_base)
        return error.DeviceRamMismatch;
}

fn createGic(count: u8) !void {
    var limit: u32 = 0;
    var bytes: usize = 0;
    try check("maximum CPUs", hvf.hv_vm_get_max_vcpu_count(&limit));
    try check("GIC capacity", hvf.hv_gic_get_redistributor_region_size(&bytes));
    if (count > limit or bytes < @as(usize, count) * boot.redistributor_bytes)
        return error.InsufficientCpuCapacity;
    const gic = hvf.hv_gic_config_create() orelse return error.GicConfigurationFailed;
    defer hvf.os_release(gic);
    try check("GIC distributor", hvf.hv_gic_config_set_distributor_base(gic, 0x0800_0000));
    try check("GIC redistributor", hvf.hv_gic_config_set_redistributor_base(gic, 0x080a_0000));
    try check("hv_gic_create", hvf.hv_gic_create(gic));
}

fn assertOwner(self: *const Vm) void {
    std.debug.assert(self.owner == std.Thread.getCurrentId());
}

/// Cross-thread operations borrow the stable vCPU between start and stop.
/// The owner must join all callers before stop destroys the vCPU.
pub fn interrupt(self: *Vm) void {
    wake(self.cpu.?);
}

pub fn requestStop(self: *Vm) void {
    self.stop_requested.store(true, .release);
    self.interrupt();
    // The owner may already be waiting for peers. IDs stay fixed between
    // start and stop. Do not inspect the owner-only online or pending state.
    for (self.secondaries[0..self.secondary_count]) |*cpu| wake(cpu.id);
}

/// Join every worker before destroying its wake target. Preserve the RAM
/// mapping on failure until HVF confirms VM destruction. Safe to retry.
pub fn stop(self: *Vm) !void {
    self.assertOwner();
    self.state = .stopped;
    var failure: ?anyerror = null;
    while (self.secondary_count > 0) {
        self.secondary_count -= 1;
        self.secondaries[self.secondary_count].destroy() catch |err| {
            failure = err;
        };
    }
    if (self.fs) |worker| {
        worker.shutdown() catch |err| {
            failure = err;
        };
        self.allocator.destroy(worker);
        self.fs = null;
    }
    for ([_]*?*BlockWorker{ &self.second_block, &self.block }) |slot| {
        const worker = slot.* orelse continue;
        worker.shutdown() catch |err| {
            failure = err;
        };
        self.allocator.free(worker.staging);
        self.allocator.destroy(worker);
        slot.* = null;
    }
    if (self.cpu) |id| {
        try check("hv_vcpu_destroy", hvf.hv_vcpu_destroy(id));
        self.cpu = null;
        self.info = null;
    }
    if (self.mapped) {
        check("hv_vm_unmap", hvf.hv_vm_unmap(ram_base, self.ram.len)) catch |err| {
            failure = err;
        };
        self.mapped = false;
    }
    if (self.created) {
        try check("hv_vm_destroy", hvf.hv_vm_destroy());
        self.created = false;
    }
    if (failure) |err| return err;
}

/// Stop if needed and release the VM. Do not use the pointer afterward.
/// If HVF cannot be destroyed, leave RAM reserved to avoid a dangling mapping.
pub fn deinit(self: *Vm) !void {
    const result = self.stop();
    if (self.created) return result;
    if (hvf.munmap(self.ram.ptr, self.ram.len) != 0) return error.HostRamReleaseFailed;
    self.allocator.destroy(self);
    return result;
}

pub fn setInterrupt(self: *Vm, spi: u32, level: bool) !void {
    self.assertOwner();
    if (self.state != .running and self.state != .mmio) return error.InvalidVmState;
    try check("hv_gic_set_spi", hvf.hv_gic_set_spi(spi, level));
}

/// CPUs released for execution by PSCI, including the primary.
pub fn onlineCpuCount(self: *const Vm) u8 {
    self.assertOwner();
    var count: u8 = @intFromBool(self.cpu != null);
    for (self.secondaries[0..self.secondary_count]) |*cpu| {
        if (cpu.online) count += 1;
    }
    return count;
}

pub fn busy(self: *const Vm) bool {
    if (self.block) |worker| if (worker.busy) return true;
    if (self.second_block) |worker| if (worker.busy) return true;
    if (self.fs) |worker| if (worker.busy) return true;
    return false;
}

fn poll(self: *Vm, worker: anytype, spi: u32) !void {
    if (!worker.busy) return;
    const previous = worker.device.transport.interruptAsserted();
    try worker.poll();
    const level = worker.device.transport.interruptAsserted();
    if (previous != level) try self.setInterrupt(spi, level);
}

/// Resident bytes of this anonymous guest RAM mapping, sampled with
/// mincore(2) from the macOS 27.2 SDK sys/mman.h.
pub fn residentBytes(self: *const Vm) !usize {
    self.assertOwner();
    var pages: [4096]u8 = undefined;
    var bytes: usize = 0;
    var offset: usize = 0;
    while (offset < self.ram.len) {
        const count: usize = @min(pages.len, (self.ram.len - offset) / host_page_bytes);
        std.debug.assert(count > 0);
        const length = count * host_page_bytes;
        if (hvf.mincore(self.ram.ptr + offset, length, @ptrCast(&pages)) != 0)
            return error.Residency;
        for (pages[0..count]) |bits| {
            if (bits & hvf.MINCORE_INCORE != 0) bytes += host_page_bytes;
        }
        offset += length;
    }
    return bytes;
}

/// Discard a page-aligned run already relinquished by the guest. Caller
/// checks ownership and excludes live rings. Failure prevents reentry.
pub fn discard(self: *Vm, bytes: []u8) !void {
    self.assertOwner();
    if (self.state != .running or self.busy()) return error.InvalidVmState;
    const base = @intFromPtr(self.ram.ptr);
    const offset = std.math.sub(usize, @intFromPtr(bytes.ptr), base) catch
        return error.InvalidDiscard;
    if (offset >= self.ram.len or bytes.len == 0 or bytes.len > self.ram.len - offset or
        offset % host_page_bytes != 0 or bytes.len % host_page_bytes != 0)
        return error.InvalidDiscard;
    const ipa = ram_base + offset;
    try check("discard unmap", hvf.hv_vm_unmap(ipa, bytes.len));
    errdefer self.state = .halted;
    const flags = hvf.MAP_ANON | hvf.MAP_PRIVATE | hvf.MAP_FIXED;
    const result = hvf.mmap(bytes.ptr, bytes.len, hvf.PROT_READ | hvf.PROT_WRITE, flags, -1, 0);
    if (result != @as(?*anyopaque, @ptrCast(bytes.ptr))) return error.ReclaimFailed;
    try check("discard map", hvf.hv_vm_map(bytes.ptr, ipa, bytes.len, permissions));
}

/// Run to one externally visible exit (up to 16 optional local loads).
/// The caller supplies the exit budget and handles
/// MMIO synchronously. Worker wakeups return control for idle decisions.
pub fn next(self: *Vm) !Exit {
    self.assertOwner();
    if (self.state != .running) return error.InvalidVmState;
    if (self.stop_requested.load(.acquire)) return error.ShutdownRequested;
    const pending = self.busy();
    if (self.fs) |worker| try self.poll(worker, 36);
    if (self.block) |worker| try self.poll(worker, 34);
    if (self.second_block) |worker| try self.poll(worker, 39);
    // Give the owner a chance to reclaim memory once the last borrow
    // retires, even when the driver suppresses completion interrupts.
    if (pending and !self.busy()) return .progress;
    errdefer self.state = .halted;
    const others = self.secondaries[0..self.secondary_count];
    // Drain simultaneous exits before allowing any CPU to resume.
    for (others) |*cpu| {
        if (cpu.pending) |trap| {
            cpu.pending = null;
            return self.dispatch(cpu, trap);
        }
    }
    const worker = self.fs;
    const trace = if (worker) |fs| fs.handoff else null;
    const gap = trace != null and trace.?.active and !worker.?.busy;
    const placing = if (worker) |fs| fs.beginPlacement() else false;
    for (others) |*cpu| if (cpu.online) cpu.releaseCpu();
    const start_run = if (gap) std.Io.Clock.awake.now(worker.?.io) else undefined;
    const primary = vcpu.runCpu(self.cpu.?, self.info, self.local_read, &self.stop_requested);
    // No guest can mutate a descriptor or payload while the host validates
    // it. Kick every peer before waiting for any one of them.
    const measure = gap or (others.len > 0 and trace != null and worker.?.busy);
    const start_park = if (measure) std.Io.Clock.awake.now(worker.?.io) else undefined;
    for (others) |*cpu| if (cpu.online) cpu.park();
    for (others) |*cpu| if (cpu.online) cpu.wait();
    if (measure) {
        const end = std.Io.Clock.awake.now(worker.?.io);
        if (gap) {
            trace.?.recordGap(start_run, start_park, if (others.len == 0) start_park else end);
        } else {
            trace.?.park_ns +|= @intCast(start_park.durationTo(end).toNanoseconds());
            trace.?.parks +|= 1;
        }
    }
    // Only guarded peers can run independently of the in-flight write.
    if (placing and worker.?.reservation == null) worker.?.endPlacement();
    for (others) |*cpu| if (cpu.failure) |err| return err;
    return self.dispatch(null, try primary);
}

fn cpuOn(self: *Vm, target: u64, pc: u64, context: u64) i64 {
    if (target >= self.cpu_count) return -2;
    if (target == 0) return -4;
    const cpu = &self.secondaries[target - 1];
    if (cpu.online) return -4;
    if (pc % 4 != 0 or pc < ram_base or pc - ram_base >= self.ram.len) return -2;
    cpu.launch = .{ .pc = pc, .context = context };
    cpu.online = true;
    return 0;
}

fn dispatch(self: *Vm, cpu: ?*Secondary, trap: Trap) !Exit {
    switch (trap) {
        .canceled, .progress => return .progress,
        .power_off => {
            self.state = .halted;
            return .power_off;
        },
        .cpu_on => |call| {
            const status = self.cpuOn(call.target, call.pc, call.context);
            try self.reply(cpu, trap, @bitCast(status));
            return .progress;
        },
        .mmio => |op| {
            self.mmio_cpu = cpu;
            self.mmio_trap = trap;
            self.state = .mmio;
            return .{ .mmio = op.access };
        },
    }
}

fn reply(self: *Vm, cpu: ?*Secondary, trap: Trap, value: u64) !void {
    if (cpu) |other| {
        std.debug.assert(other.reply == null);
        other.reply = .{ .trap = trap, .value = value };
    } else try vcpu.replyCpu(self.cpu.?, trap, value);
}

/// Supply the load result or zero for a store and advance the guest PC.
pub fn complete(self: *Vm, value: u64) !void {
    self.assertOwner();
    if (self.state != .mmio) return error.InvalidVmState;
    errdefer self.state = .halted;
    try self.reply(self.mmio_cpu, self.mmio_trap, value);
    self.state = .running;
}

test "prepare copies images, rejects invalid transitions and releases unstarted RAM" {
    var image: [64]u8 = @splat(0);
    image[56..60].* = "ARM\x64".*;
    std.mem.writeInt(u64, image[8..16], 0x80000, .little);
    std.mem.writeInt(u64, image[16..24], image.len, .little);
    const images = Images{ .kernel = &image, .dtb = "dtb", .initramfs = "init" };
    try std.testing.expectError(error.OutOfMemory, init(std.testing.failing_allocator, images));
    var invalid = images;
    invalid.dtb = "";
    try std.testing.expectError(error.InvalidDeviceTreeSize, init(std.testing.allocator, invalid));
    const vm = try init(std.testing.allocator, images);
    defer vm.deinit() catch @panic("guest memory release failed");
    image[56] = 0;
    try std.testing.expectEqual(@as(u8, 'A'), vm.ram[0x80000 + 56]);
    try std.testing.expectEqualStrings("dtb", vm.ram[dtb_offset..][0..3]);
    try std.testing.expectEqualStrings("init", vm.ram[initrd_offset..][0..4]);
    try std.testing.expectError(error.InvalidVmState, vm.next());
    try std.testing.expectError(error.InvalidVmState, vm.complete(0));
    try std.testing.expectError(error.InvalidVmState, vm.setInterrupt(34, true));
    try std.testing.expectError(error.InvalidVmState, vm.discard(vm.ram));
    try vm.stop();
    try vm.stop();
    try std.testing.expectError(error.InvalidVmState, vm.start(std.testing.io, .{}));
}

test "custom RAM moves both boot regions and bounds residency sampling" {
    const t = std.testing;
    for ([_]usize{ 0, 1, 3 * boot.mib, 128 * boot.mib, std.math.maxInt(usize) }) |capacity| {
        try t.expectError(error.InvalidInitrdCapacity, boot.calculateWithInitrd(128, capacity));
    }
    const expanded = try boot.calculateWithInitrd(128, 10 * boot.mib);
    try t.expectEqual(116 * boot.mib, expanded.dtb_offset);
    try t.expectEqual(118 * boot.mib, expanded.initrd_offset);
    for ([_]usize{ 0, 127, 129, 8194, std.math.maxInt(usize) }) |size| {
        try t.expectError(error.InvalidRamSize, boot.calculate(size));
    }
    var image: [64]u8 = @splat(0);
    image[56..60].* = "ARM\x64".*;
    std.mem.writeInt(u64, image[16..24], image.len, .little);
    for ([_]usize{ 128, 384, 1024, 8192 }) |size| {
        const vm = try init(t.allocator, .{
            .ram_mib = size,
            .kernel = &image,
            .dtb = "tree",
            .initramfs = "init",
        });
        defer vm.deinit() catch @panic("VM release failed");
        try t.expectEqual(size * boot.mib, vm.ram.len);
        const offset = (size - 4) * boot.mib;
        try t.expectEqual(ram_base + offset, vm.dtb_address);
        try t.expectEqualStrings("tree", vm.ram[offset..][0..4]);
        try t.expectEqualStrings("init", vm.ram[(size - 2) * boot.mib ..][0..4]);
        try t.expect(try vm.residentBytes() <= vm.ram.len);
    }
}

test "CPU topology and PSCI CPU_ON validate affinity and entry before launch" {
    const t = std.testing;
    for ([_]u8{ 0, boot.max_cpus + 1, 255 }) |count| {
        try t.expectError(error.InvalidCpuCount, init(t.failing_allocator, .{
            .cpu_count = count,
            .kernel = "",
            .dtb = "",
            .initramfs = "",
        }));
    }
    var ram: [4096]u8 = undefined;
    var vm: Vm = undefined;
    vm.ram = &ram;
    vm.cpu_count = 2;
    vm.secondaries[0] = .{ .io = t.io, .primary = 0, .index = 1 };
    try t.expectEqual(-4, vm.cpuOn(0, ram_base, 0));
    for ([_]u64{ 2, 0x101, std.math.maxInt(u64) }) |target| {
        try t.expectEqual(-2, vm.cpuOn(target, ram_base, 0));
    }
    for ([_]u64{ 0, ram_base - 4, ram_base + 1, ram_base + ram.len }) |pc| {
        try t.expectEqual(-2, vm.cpuOn(1, pc, 0));
    }
    const cpu = &vm.secondaries[0];
    try t.expect(!cpu.online and cpu.launch == null);
    try t.expectEqual(0, vm.cpuOn(1, ram_base + ram.len - 4, 42));
    try t.expectEqual(-4, vm.cpuOn(1, ram_base, 0));
    try t.expect(cpu.online);
    try t.expectEqual(42, cpu.launch.?.context);
    try t.expectEqual(ram_base + ram.len - 4, cpu.launch.?.pc);
}

test "simultaneous peer exits preserve the issuing CPU and drain before reentry" {
    const t = std.testing;
    var vm = Vm{
        .allocator = t.allocator,
        .ram = &.{},
        .entry = 0,
        .dtb_address = 0,
        .cpu_count = 3,
        .secondary_count = 2,
        .state = .running,
        .owner = std.Thread.getCurrentId(),
    };
    for (vm.secondaries[0..2], 1..) |*cpu, i| {
        cpu.* = .{
            .io = t.io,
            .primary = 0,
            .index = @intCast(i),
            .online = true,
            .pending = .{ .mmio = .{
                .access = .{ .address = i * 4, .width_bytes = 4, .write = null },
                .read_reg = @intCast(i),
            } },
        };
    }
    for (vm.secondaries[0..2], 1..) |*cpu, i| {
        try t.expectEqual(i * 4, (try vm.next()).mmio.address);
        try t.expectError(error.InvalidVmState, vm.next());
        try vm.complete(100 + i);
        try t.expectEqual(100 + i, cpu.reply.?.value);
        try t.expectEqual(i, cpu.reply.?.trap.mmio.read_reg.?);
        try t.expectError(error.InvalidVmState, vm.complete(0));
    }
}
