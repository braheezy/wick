pub fn main(init: std.process.Init) !void {
    // Repeat in the same process to check that teardown allows a new VM.
    const cycle_count = 2;
    for (0..cycle_count) |_| {
        const create_status = hvf.hv_vm_create(null);
        if (create_status != hvf.HV_SUCCESS) {
            std.log.err("hv_vm_create failed with status {d}", .{create_status});
            return error.VmCreateFailed;
        }

        const destroy_status = hvf.hv_vm_destroy();
        if (destroy_status != hvf.HV_SUCCESS) {
            std.log.err("hv_vm_destroy failed with status {d}", .{destroy_status});
            return error.VmDestroyFailed;
        }
    }

    try std.Io.File.stdout().writeStreamingAll(init.io, "Hypervisor VM lifecycle passed twice.\n");

    // Look up the optional entry point so older systems can still run the lifecycle probe.
    const symbol = hvf.dlsym(hvf.RTLD_DEFAULT, "hv_gic_get_distributor_size");
    if (symbol) |address| {
        const get_distributor_size: *const @TypeOf(hvf.hv_gic_get_distributor_size) = @ptrCast(
            @alignCast(address),
        );
        var distributor_size_bytes: usize = 0;
        const status = get_distributor_size(&distributor_size_bytes);
        if (status != hvf.HV_SUCCESS) {
            std.log.warn("GIC distributor query returned status {d}", .{status});
            return;
        }
        const message = try init.arena.allocator().print(
            "GIC distributor region: {d} bytes\n",
            .{distributor_size_bytes},
        );
        try std.Io.File.stdout().writeStreamingAll(init.io, message);
    } else {
        try std.Io.File.stdout().writeStreamingAll(init.io, "GIC entry point unavailable.\n");
    }
}

const std = @import("std");
const hvf = @import("hvf");
