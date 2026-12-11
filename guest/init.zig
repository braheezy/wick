pub fn main() void {
    // Require a virtual timer wakeup before reporting readiness.
    const delay: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
    if (linux.nanosleep(&delay, null) != 0) std.process.exit(1);
    if (@import("options").fs) checkFs();
    // Keep the complete line within the polling UART's 16-byte transmit FIFO.
    const marker: []const u8 = if (@import("options").block and checkDisk())
        "WISP_DISK_OK\n"
    else
        "WISP_PID1_READY\n";
    if (linux.write(1, marker.ptr, marker.len) != marker.len) std.process.exit(2);
    if (@import("options").wick) {
        if (linux.mount("devtmpfs", "/dev", "devtmpfs", 0, 0) != 0) std.process.exit(4);
        checkControl();
    }
    const result = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    if (result != 0) std.process.exit(3);
}

const std = @import("std");
const linux = std.os.linux;

fn checkDisk() bool {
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
    checkControl();
    return verified;
}

fn checkControl() void {
    const raw = linux.openat(linux.AT.FDCWD, "/dev/hvc0", .{ .ACCMODE = .RDWR }, 0);
    if (raw > std.math.maxInt(i32)) std.process.exit(12);
    const fd: i32 = @intCast(raw);
    var settings: linux.termios = undefined;
    if (linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&settings)) != 0) std.process.exit(13);
    settings.lflag.ECHO = false;
    settings.lflag.ICANON = true;
    if (linux.ioctl(fd, linux.T.CSETS, @intFromPtr(&settings)) != 0) std.process.exit(14);
    const hello = "1 HELLO\n";
    if (linux.write(fd, hello, hello.len) != hello.len) std.process.exit(15);
    if (@import("options").wick) {
        @import("agent").serve(fd) catch std.process.exit(20);
        if (linux.close(fd) != 0) std.process.exit(19);
        return;
    }
    var frame: [32]u8 = undefined;
    if (linux.read(fd, &frame, frame.len) != 9) std.process.exit(16);
    if (!std.mem.eql(u8, frame[0..7], "1 PING ") or frame[8] != '\n') std.process.exit(17);
    frame[3] = 'O';
    if (linux.write(fd, &frame, 9) != 9) std.process.exit(18);
    if (linux.close(fd) != 0) std.process.exit(19);
}

fn checkFs() void {
    if (@import("options").fs_module) {
        // Linux v6.8 kernel/module/main.c, SYSCALL_DEFINE3(init_module).
        const module = @embedFile("virtiofs_ko");
        const rc = linux.syscall3(.init_module, @intFromPtr(module), module.len, @intFromPtr(""));
        if (rc != 0) std.process.exit(29);
    }
    for (0..2) |_| checkMount();
}

fn checkMount() void {
    if (linux.mount("wisp", "/mnt", "virtiofs", 1, 0) != 0) std.process.exit(30);
    const raw = linux.openat(linux.AT.FDCWD, "/mnt/hello", .{}, 0);
    if (raw > std.math.maxInt(i32)) std.process.exit(31);
    const fd: i32 = @intCast(raw);
    var bytes: [32]u8 = undefined;
    const expected = "hello from wisp\n";
    if (linux.read(fd, &bytes, bytes.len) != expected.len) std.process.exit(32);
    if (!std.mem.eql(u8, bytes[0..expected.len], expected)) std.process.exit(33);
    if (linux.close(fd) != 0) std.process.exit(34);
    if (linux.umount2("/mnt", 0) != 0) std.process.exit(35);
}
