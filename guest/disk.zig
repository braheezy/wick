// Linux v6.8 include/uapi/asm-generic/unistd.h. Disposable test disks only.
const std = @import("std");
const linux = std.os.linux;

pub fn checkDisk() bool {
    if (linux.mount("devtmpfs", "/dev", "devtmpfs", 0, 0) != 0) std.process.exit(4);
    const raw = linux.openat(linux.AT.FDCWD, "/dev/vda", .{ .ACCMODE = .RDWR }, 0);
    if (raw > std.math.maxInt(i32)) std.process.exit(5);
    const fd: i32 = @intCast(raw);
    var sector: [512]u8 = undefined;
    if (linux.pread(fd, &sector, sector.len, 4096) != sector.len) std.process.exit(6);
    const expected: [512]u8 = @splat(0x57);
    const verified = std.mem.eql(u8, &sector, &expected);
    if (!verified) {
        if (!std.mem.allEqual(u8, &sector, 0)) std.process.exit(8);
        if (linux.pwrite(fd, &expected, expected.len, 4096) != expected.len) std.process.exit(9);
        if (linux.fsync(fd) != 0) std.process.exit(10);
    }
    if (linux.close(fd) != 0) std.process.exit(11);
    return verified;
}
