// Linux v6.8 include/uapi/linux/reboot.h and asm-generic/unistd.h.
const std = @import("std");
const linux = std.os.linux;

pub fn main() void {
    // Linux v6.8 kernel/sched/core.c. Migrate PID 1 to each CPU and
    // leave disk I/O and poweroff on the last one to exercise peer exits.
    const cpus = @import("config").cpus;
    var mask: linux.cpu_set_t = @splat(0);
    if (linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &mask) != 0) std.process.exit(4);
    if (linux.CPU_COUNT(mask) != cpus) std.process.exit(5);
    for (0..cpus) |index| {
        mask[0] = @as(usize, 1) << @intCast(index);
        linux.sched_setaffinity(0, &mask) catch std.process.exit(6);
        var actual: usize = 0;
        if (linux.getcpu(&actual, null) != 0 or actual != index) std.process.exit(7);
    }
    const marker: []const u8 = if (!@import("config").disk)
        "WISP_READY\n"
    else if (@import("disk").checkDisk())
        "WISP_RESTORED\n"
    else
        "WISP_WROTE\n";
    if (linux.write(1, marker.ptr, marker.len) != marker.len) std.process.exit(2);
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    std.process.exit(3);
}
