const std = @import("std");
const hvf = @import("hvf");
const guest_memory = @import("wisp").guest_memory;

const Mode = enum { execute, invalid_entry };
const guest_base: u64 = 0x4000_0000;
const ram_size_bytes = 16 * 1024;
const fixture = @embedFile("guest_exit");

comptime {
    std.debug.assert(fixture.len > 0);
    std.debug.assert(fixture.len <= ram_size_bytes);
    std.debug.assert(fixture.len % @sizeOf(u32) == 0);
    std.debug.assert(guest_base % ram_size_bytes == 0);
}

pub fn run(mode: Mode) !void {
    const ram = try std.heap.page_allocator.alignedAlloc(
        u8,
        .fromByteUnits(ram_size_bytes),
        ram_size_bytes,
    );
    check("hv_vm_create", hvf.hv_vm_create(null)) catch |failure| {
        std.heap.page_allocator.free(ram);
        return failure;
    };
    @memset(ram, 0);
    @memcpy(ram[0..fixture.len], fixture);

    const result = runMapped(ram, mode);
    // Keep the backing memory alive if VM destruction fails and the process must exit.
    try check("hv_vm_destroy", hvf.hv_vm_destroy());
    std.heap.page_allocator.free(ram);
    try result;
}

fn runMapped(ram: []u8, mode: Mode) !void {
    const permissions = hvf.HV_MEMORY_READ | hvf.HV_MEMORY_EXEC;
    try check("hv_vm_map", hvf.hv_vm_map(ram.ptr, guest_base, ram.len, permissions));
    const result = runVcpu(ram, mode);
    try check("hv_vm_unmap", hvf.hv_vm_unmap(guest_base, ram.len));
    try result;
}

fn runVcpu(ram: []u8, mode: Mode) !void {
    var vcpu: hvf.hv_vcpu_t = 0;
    var exit_info: [*c]hvf.hv_vcpu_exit_t = null;
    try check("hv_vcpu_create", hvf.hv_vcpu_create(&vcpu, &exit_info, null));
    const result = execute(vcpu, exit_info, ram, mode);
    try check("hv_vcpu_destroy", hvf.hv_vcpu_destroy(vcpu));
    try result;
}

fn execute(vcpu: hvf.hv_vcpu_t, exit_info: [*c]hvf.hv_vcpu_exit_t, ram: []u8, mode: Mode) !void {
    if (exit_info == null) return error.MissingVcpuExitInfo;
    const entry = switch (mode) {
        .execute => guest_base,
        .invalid_entry => guest_base + ram_size_bytes,
    };
    const instructions = try guest_memory.translate(ram, .{
        .base = guest_base,
        .address = entry,
        .size_bytes = fixture.len,
    });
    std.debug.assert(instructions.len == fixture.len);

    // Start at AArch64 EL1h with debug, SError, IRQ, and FIQ masked (Arm PSTATE.DAIF and M).
    const pstate_el1h_masked = 0x3c5;
    try check("set CPSR", hvf.hv_vcpu_set_reg(vcpu, hvf.HV_REG_CPSR, pstate_el1h_masked));
    try check("set PC", hvf.hv_vcpu_set_reg(vcpu, hvf.HV_REG_PC, entry));
    try check("hv_vcpu_run", hvf.hv_vcpu_run(vcpu));

    if (exit_info.*.reason != hvf.HV_EXIT_REASON_EXCEPTION) {
        std.log.err("unexpected vCPU exit reason {d}", .{exit_info.*.reason});
        return error.UnexpectedExit;
    }
    // Arm ESR_ELx.EC is bits [31:26]; AArch64 HVC uses EC 0x16 and ISS[15:0] for imm16.
    const syndrome = exit_info.*.exception.syndrome;
    const exception_class: u6 = @truncate(syndrome >> 26);
    const immediate: u16 = @truncate(syndrome);
    if (exception_class != 0x16 or immediate != 0x57) {
        std.log.err("unexpected guest exception syndrome 0x{x}", .{syndrome});
        return error.UnexpectedGuestException;
    }
    var marker: u64 = 0;
    try check("get X0", hvf.hv_vcpu_get_reg(vcpu, hvf.HV_REG_X0, &marker));
    if (marker != 0x5750) return error.UnexpectedGuestMarker;
}

fn check(operation: []const u8, status: hvf.hv_return_t) error{HypervisorCallFailed}!void {
    if (status == hvf.HV_SUCCESS) return;
    std.log.err("{s} failed with status {d}", .{ operation, status });
    return error.HypervisorCallFailed;
}
