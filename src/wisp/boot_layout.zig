// ARM64 Linux v6.8 Documentation/arch/arm64/booting.rst. Keep the DTB
// and initramfs in separate aligned regions at the top of guest memory.
pub const base = 0x4000_0000;
pub const mib = 1024 * 1024;
pub const default_mib = 256;
pub const max_mib = 8192;
pub const region_bytes = 2 * mib;

pub const Layout = struct {
    ram_bytes: usize,
    dtb_offset: usize,
    initrd_offset: usize,
};

pub fn calculate(ram_mib: usize) !Layout {
    return calculateWithInitrd(ram_mib, region_bytes);
}

pub fn calculateWithInitrd(ram_mib: usize, capacity: usize) !Layout {
    if (ram_mib < 128 or ram_mib > max_mib or ram_mib % 2 != 0)
        return error.InvalidRamSize;
    const bytes = ram_mib * mib;
    if (capacity == 0 or capacity % region_bytes != 0 or capacity > bytes - 2 * region_bytes)
        return error.InvalidInitrdCapacity;
    return .{
        .ram_bytes = bytes,
        .dtb_offset = bytes - capacity - region_bytes,
        .initrd_offset = bytes - capacity,
    };
}

pub const default = calculate(default_mib) catch unreachable;

// Flat Aff0 topology. macOS 27.2 SDK hv_gic_parameters.h specifies two
// contiguous 64 KiB redistributor frames per vCPU.
pub const max_cpus = 4;
pub const redistributor_bytes = 0x20000;
