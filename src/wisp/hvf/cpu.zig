// macOS 27.2 SDK Hypervisor/hv_vcpu.h. Register and exception handling
// runs on the owning thread, without touching guest memory or devices.
const std = @import("std");
const hvf = @import("hvf");

/// A null write denotes a load. The caller handles the selected width
/// and must call complete exactly once before resuming execution.
pub const Access = struct {
    address: u64,
    width_bytes: u8,
    write: ?u64,
};

pub fn wake(id: u64) void {
    var target: hvf.hv_vcpu_t = id;
    check("hv_vcpus_exit", hvf.hv_vcpus_exit(&target, 1)) catch |failure| {
        std.log.err("worker wake failed: {s}", .{@errorName(failure)});
    };
}

pub fn configureCpu(id: u64, info: [*c]hvf.hv_vcpu_exit_t, index: u8) !void {
    if (info == null) return error.MissingVcpuExitInfo;
    const mpidr = @as(u64, 1 << 31) | index;
    try check("MPIDR_EL1", hvf.hv_vcpu_set_sys_reg(id, hvf.HV_SYS_REG_MPIDR_EL1, mpidr));
}

pub fn bootCpu(id: u64, pc: u64, context: u64) !void {
    try set(id, hvf.HV_REG_CPSR, 0x3c5);
    try set(id, hvf.HV_REG_PC, pc);
    try set(id, hvf.HV_REG_X0, context);
    try set(id, hvf.HV_REG_X1, 0);
    try set(id, hvf.HV_REG_X2, 0);
    try set(id, hvf.HV_REG_X3, 0);
}

pub const Trap = union(enum) {
    canceled,
    progress,
    power_off,
    cpu_on: struct { target: u64, pc: u64, context: u64 },
    mmio: struct { access: Access, read_reg: ?u5 },
};

/// One naturally aligned read-only register. The callback may run on
/// multiple CPUs at once. It must be bounded, nonblocking and independent
/// of guest RAM and VM lifecycle operations. A borrowed device register
/// must remain immutable from peer release until every CPU parks again.
pub const LocalRead = struct {
    address: u64,
    context: *anyopaque,
    read: *const fn (*anyopaque) u32,

    fn matches(self: LocalRead, trap: Trap) bool {
        if (trap != .mmio) return false;
        const op = trap.mmio.access;
        return op.address == self.address and op.width_bytes == 4 and op.write == null;
    }
};

pub fn runCpu(
    id: u64,
    info: [*c]hvf.hv_vcpu_exit_t,
    local: ?LocalRead,
    pause: *const std.atomic.Value(bool),
) !Trap {
    const reg = local orelse return runOnce(id, info);
    // Return control to the owner even if the guest floods this register.
    for (0..16) |_| {
        const trap = try runOnce(id, info);
        if (!reg.matches(trap)) return trap;
        try replyCpu(id, trap, reg.read(reg.context));
        if (pause.load(.acquire)) return .progress;
    }
    return .progress;
}

fn runOnce(id: u64, info: [*c]hvf.hv_vcpu_exit_t) !Trap {
    try check("hv_vcpu_run", hvf.hv_vcpu_run(id));
    switch (info.*.reason) {
        hvf.HV_EXIT_REASON_EXCEPTION => {},
        hvf.HV_EXIT_REASON_CANCELED => return .canceled,
        else => return error.UnexpectedLinuxExit,
    }
    const exception = info.*.exception;
    const syndrome = exception.syndrome;
    const class: u6 = @truncate(syndrome >> 26);
    switch (class) {
        0x16 => return psci(id),
        0x18 => try systemRegister(id, syndrome),
        0x24 => {
            if (syndrome & (1 << 24) == 0) return error.MissingDataAbortSyndrome;
            const reg: u5 = @truncate(syndrome >> 16);
            const writing = syndrome & 64 != 0;
            return .{ .mmio = .{
                .read_reg = if (!writing and reg != 31) reg else null,
                .access = .{
                    .address = exception.physical_address,
                    .width_bytes = @as(u8, 1) << @as(u3, @intCast((syndrome >> 22) & 3)),
                    .write = if (!writing) null else if (reg == 31) 0 else try get(id, reg),
                },
            } };
        },
        else => return error.UnhandledLinuxException,
    }
    return .progress;
}

// Arm DEN0022D PSCI 0.2, PSCI_VERSION, CPU_ON (SMC64) and SYSTEM_OFF.
// Linux v6.8 include/uapi/linux/psci.h. HVC already advanced the PC.
fn psci(id: u64) !Trap {
    switch (try get(id, hvf.HV_REG_X0)) {
        0x8400_0000 => try set(id, hvf.HV_REG_X0, 2),
        0x8400_0008 => return .power_off,
        0xc400_0003 => return .{ .cpu_on = .{
            .target = try get(id, hvf.HV_REG_X1),
            .pc = try get(id, hvf.HV_REG_X2),
            .context = try get(id, hvf.HV_REG_X3),
        } },
        else => try set(id, hvf.HV_REG_X0, std.math.maxInt(u64)),
    }
    return .progress;
}

pub fn replyCpu(id: u64, trap: Trap, value: u64) !void {
    switch (trap) {
        .cpu_on => try set(id, hvf.HV_REG_X0, value),
        .mmio => |op| {
            if (op.read_reg) |reg| try set(id, reg, value);
            try advancePc(id);
        },
        else => unreachable,
    }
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

pub fn check(operation: []const u8, status: hvf.hv_return_t) error{HypervisorCallFailed}!void {
    if (status == hvf.HV_SUCCESS) return;
    std.log.err("{s} failed with status {d}", .{ operation, status });
    return error.HypervisorCallFailed;
}

test "local MMIO accepts only a word load at the registered address" {
    const Mock = struct {
        fn read(_: *anyopaque) u32 {
            unreachable;
        }
    };
    var context: u8 = 0;
    const reg = LocalRead{ .address = 4096, .context = &context, .read = Mock.read };
    var trap = Trap{ .mmio = .{
        .access = .{ .address = 4096, .width_bytes = 4, .write = null },
        .read_reg = 0,
    } };
    try std.testing.expect(reg.matches(trap));
    try std.testing.expect(!reg.matches(.canceled));
    trap.mmio.access.write = 0;
    try std.testing.expect(!reg.matches(trap));
    trap.mmio.access.write = null;
    trap.mmio.access.width_bytes = 8;
    try std.testing.expect(!reg.matches(trap));
    trap.mmio.access.width_bytes = 4;
    trap.mmio.access.address += 1;
    try std.testing.expect(!reg.matches(trap));
}
