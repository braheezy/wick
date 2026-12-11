pub fn main() void {
    // Require a virtual timer wakeup before reporting readiness.
    const delay: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
    if (linux.nanosleep(&delay, null) != 0) std.process.exit(1);
    const marker = "WISP_PID1_READY\n";
    if (linux.write(1, marker, marker.len) != marker.len) std.process.exit(2);
    const result = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    if (result != 0) std.process.exit(3);
}

const std = @import("std");
const linux = std.os.linux;
