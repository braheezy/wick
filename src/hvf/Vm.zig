// Single-owner ARM64 Linux VM. macOS 27.2 SDK Hypervisor/{hv_vm,hv_vcpu,
// hv_gic,hv_gic_config}.h. The in-kernel GIC requires macOS 15 or newer.
// Boot protocol: Linux v6.8 Documentation/arch/arm64/booting.rst.
// Addresses and IRQ assignments match guest/platform.dts.
const Vm = @This();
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
    ram_mib: usize = boot.default_mib,
    kernel: []const u8,
    dtb: []const u8,
    initramfs: []const u8,
};

pub const Devices = struct {
    block: ?*@import("../virtio/block.zig").Device = null,
    fs: ?*@import("../virtio/fs.zig").Device = null,
    handoff: ?*FsWorker.Handoff = null,
    spin_limit: u12 = 0,
    lookup_bursts: bool = false,
};

/// A null write denotes a load. The caller handles the selected width
/// and must call complete exactly once before resuming execution.
pub const Access = struct {
    address: u64,
    width_bytes: u8,
    write: ?u64,
};

pub const Exit = union(enum) { progress, power_off, mmio: Access };

allocator: std.mem.Allocator,
ram: []u8,
entry: u64,
dtb_address: u64,
block: ?*BlockWorker = null,
fs: ?*FsWorker = null,
state: enum { prepared, running, mmio, halted, stopped } = .prepared,
created: bool = false,
mapped: bool = false,
stop_requested: std.atomic.Value(bool) = .init(false),
cpu: ?hvf.hv_vcpu_t = null,
info: [*c]hvf.hv_vcpu_exit_t = null,
read_reg: ?u5 = null,
owner: std.Thread.Id,

/// Copies the guest images. The allocator owns runtime and worker metadata
/// and staging buffers. Anonymous RAM stays sparse and page aligned.
/// Keep lifecycle calls on this thread until deinit. Other threads may
/// borrow interrupt and requestStop only while the vCPU is alive.
pub fn init(allocator: std.mem.Allocator, images: Images) !*Vm {
    const memory = try boot.calculate(images.ram_mib);
    const layout = try linux.layout(images.kernel, memory.dtb_offset);
    if (images.dtb.len == 0 or images.dtb.len > boot.region_bytes)
        return error.InvalidDeviceTreeSize;
    if (images.initramfs.len > boot.region_bytes) return error.InitramfsTooLarge;
    const self = try allocator.create(Vm);
    errdefer allocator.destroy(self);
    if (hvf.getpagesize() != host_page_bytes) return error.HostPageSize;
    const flags = hvf.MAP_PRIVATE | hvf.MAP_ANON;
    const mapping = hvf.mmap(null, memory.ram_bytes, hvf.PROT_READ | hvf.PROT_WRITE, flags, -1, 0);
    if (mapping == hvf.MAP_FAILED) return error.HostRamAllocationFailed;
    const ptr: [*]u8 = @ptrCast(mapping orelse return error.NullHostMapping);
    self.* = .{
        .ram = ptr[0..memory.ram_bytes],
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
    if (hvf.dlsym(hvf.RTLD_DEFAULT, "hv_gic_create") == null) return error.GicUnavailable;
    try check("hv_vm_create", hvf.hv_vm_create(null));
    self.created = true;
    try check("hv_vm_map", hvf.hv_vm_map(self.ram.ptr, ram_base, self.ram.len, permissions));
    self.mapped = true;
    try createGic();
    var id: hvf.hv_vcpu_t = 0;
    try check("hv_vcpu_create", hvf.hv_vcpu_create(&id, &self.info, null));
    self.cpu = id;
    if (self.info == null) return error.MissingVcpuExitInfo;
    try check("MPIDR_EL1", hvf.hv_vcpu_set_sys_reg(id, hvf.HV_SYS_REG_MPIDR_EL1, 1 << 31));
    try set(id, hvf.HV_REG_CPSR, 0x3c5);
    try set(id, hvf.HV_REG_PC, self.entry);
    try set(id, hvf.HV_REG_X0, self.dtb_address);
    try set(id, hvf.HV_REG_X1, 0);
    try set(id, hvf.HV_REG_X2, 0);
    try set(id, hvf.HV_REG_X3, 0);
    if (devices.block) |device| {
        try self.validateRam(device.transport.ram, device.transport.ram_base);
        const worker = try self.allocator.create(BlockWorker);
        errdefer self.allocator.destroy(worker);
        const size = try std.math.add(usize, device.disk.len, 17);
        const staging = try self.allocator.alloc(u8, size);
        errdefer self.allocator.free(staging);
        worker.* = .{ .io = io, .device = device, .staging = staging, .wake = wake, .wake_id = id };
        try worker.start();
        self.block = worker;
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

fn createGic() !void {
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
}

fn wake(id: u64) void {
    var target: hvf.hv_vcpu_t = id;
    check("hv_vcpus_exit", hvf.hv_vcpus_exit(&target, 1)) catch |failure| {
        std.log.err("worker wake failed: {s}", .{@errorName(failure)});
    };
}

/// Join every worker before destroying its wake target. Preserve the RAM
/// mapping on failure until HVF confirms VM destruction. Safe to retry.
pub fn stop(self: *Vm) !void {
    self.assertOwner();
    self.state = .stopped;
    var failure: ?anyerror = null;
    if (self.fs) |worker| {
        worker.shutdown() catch |err| {
            failure = err;
        };
        self.allocator.destroy(worker);
        self.fs = null;
    }
    if (self.block) |worker| {
        worker.shutdown() catch |err| {
            failure = err;
        };
        self.allocator.free(worker.staging);
        self.allocator.destroy(worker);
        self.block = null;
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

pub fn busy(self: *const Vm) bool {
    if (self.block) |worker| if (worker.busy) return true;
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
    var pages: [boot.max_mib * boot.mib / host_page_bytes]u8 = undefined;
    const status = pages[0 .. self.ram.len / host_page_bytes];
    std.debug.assert(self.ram.len == status.len * host_page_bytes);
    if (hvf.mincore(self.ram.ptr, self.ram.len, @ptrCast(status.ptr)) != 0) return error.Residency;
    var bytes: usize = 0;
    for (status) |bits| {
        if (bits & hvf.MINCORE_INCORE != 0) bytes += host_page_bytes;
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

/// Run to a single exit. The caller supplies the exit budget and handles
/// MMIO synchronously. Worker wakeups return control for idle decisions.
pub fn next(self: *Vm) !Exit {
    self.assertOwner();
    if (self.state != .running) return error.InvalidVmState;
    if (self.stop_requested.load(.acquire)) return error.ShutdownRequested;
    const pending = self.busy();
    if (self.fs) |worker| try self.poll(worker, 36);
    if (self.block) |worker| try self.poll(worker, 34);
    // Give the owner a chance to reclaim memory once the last borrow
    // retires, even when the driver suppresses completion interrupts.
    if (pending and !self.busy()) return .progress;
    const id = self.cpu.?;
    errdefer self.state = .halted;
    try check("hv_vcpu_run", hvf.hv_vcpu_run(id));
    switch (self.info.*.reason) {
        hvf.HV_EXIT_REASON_EXCEPTION => {},
        hvf.HV_EXIT_REASON_CANCELED => return .progress,
        else => return error.UnexpectedLinuxExit,
    }
    const exception = self.info.*.exception;
    const syndrome = exception.syndrome;
    const class: u6 = @truncate(syndrome >> 26);
    switch (class) {
        0x16 => if (try psci(id)) {
            self.state = .halted;
            return .power_off;
        },
        0x18 => try systemRegister(id, syndrome),
        0x24 => {
            if (syndrome & (1 << 24) == 0) return error.MissingDataAbortSyndrome;
            const reg: u5 = @truncate(syndrome >> 16);
            const writing = syndrome & 64 != 0;
            self.read_reg = if (!writing and reg != 31) reg else null;
            self.state = .mmio;
            return .{ .mmio = .{
                .address = exception.physical_address,
                .width_bytes = @as(u8, 1) << @as(u3, @intCast((syndrome >> 22) & 3)),
                .write = if (!writing) null else if (reg == 31) 0 else try get(id, reg),
            } };
        },
        else => return error.UnhandledLinuxException,
    }
    return .progress;
}

/// Supply the load result or zero for a store and advance the guest PC.
pub fn complete(self: *Vm, value: u64) !void {
    self.assertOwner();
    if (self.state != .mmio) return error.InvalidVmState;
    const id = self.cpu.?;
    errdefer self.state = .halted;
    if (self.read_reg) |reg| try set(id, reg, value);
    try advancePc(id);
    self.state = .running;
}

fn systemRegister(vcpu: hvf.hv_vcpu_t, syndrome: u64) !void {
    // Linux clears OSLAR_EL1 and OSDLR_EL1. This VM exposes no guest debug resources.
    const iss = syndrome & 0x1ff_ffff;
    const register_encoding = iss & ~@as(u64, 0x3e0);
    if (register_encoding != 0x28_0400 and register_encoding != 0x28_0406) {
        std.log.err("unhandled system register access ESR=0x{x}", .{syndrome});
        return error.UnhandledSystemRegister;
    }
    try advancePc(vcpu);
}

// PSCI 0.2 function IDs and return values are defined by Arm DEN0022.
fn psci(vcpu: hvf.hv_vcpu_t) !bool {
    const call = try get(vcpu, hvf.HV_REG_X0);
    switch (call) {
        0x8400_0000 => try set(vcpu, hvf.HV_REG_X0, 2),
        0x8400_0008 => return true,
        else => try set(vcpu, hvf.HV_REG_X0, std.math.maxInt(u64)),
    }
    return false;
}

fn advancePc(vcpu: hvf.hv_vcpu_t) !void {
    const pc = try get(vcpu, hvf.HV_REG_PC);
    try set(vcpu, hvf.HV_REG_PC, pc +% 4);
}

fn get(vcpu: hvf.hv_vcpu_t, register: hvf.hv_reg_t) !u64 {
    var value: u64 = 0;
    try check("hv_vcpu_get_reg", hvf.hv_vcpu_get_reg(vcpu, register, &value));
    return value;
}

fn set(vcpu: hvf.hv_vcpu_t, register: hvf.hv_reg_t, value: u64) !void {
    try check("hv_vcpu_set_reg", hvf.hv_vcpu_set_reg(vcpu, register, value));
}

fn check(operation: []const u8, status: hvf.hv_return_t) error{HypervisorCallFailed}!void {
    if (status == hvf.HV_SUCCESS) return;
    std.log.err("{s} failed with status {d}", .{ operation, status });
    return error.HypervisorCallFailed;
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
    for ([_]usize{ 0, 127, 129, 1025, std.math.maxInt(usize) }) |size| {
        try t.expectError(error.InvalidRamSize, boot.calculate(size));
    }
    var image: [64]u8 = @splat(0);
    image[56..60].* = "ARM\x64".*;
    std.mem.writeInt(u64, image[16..24], image.len, .little);
    for ([_]usize{ 128, 384, 1024 }) |size| {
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
