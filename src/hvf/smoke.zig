pub fn main(init: std.process.Init) !void {
    try guest.run(.execute);
    if (guest.run(.invalid_entry)) |_| {
        return error.ExpectedGuestAddressOutOfBounds;
    } else |failure| {
        if (failure != error.GuestAddressOutOfBounds) return failure;
    }
    try guest.run(.execute);
    try std.Io.File.stdout().writeStreamingAll(
        init.io,
        "ARM64 guest reached the expected HVC twice and recovered from a failed setup.\n",
    );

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
const guest = @import("guest.zig");
