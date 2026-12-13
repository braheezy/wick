// Linux v6.8 include/uapi/linux/reboot.h and asm-generic/unistd.h.
const std = @import("std");
const linux = std.os.linux;

pub fn main() void {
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
