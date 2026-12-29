pub fn main() void {
    // Require a virtual timer wakeup before reporting readiness.
    const delay: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
    if (linux.nanosleep(&delay, null) != 0) std.process.exit(1);
    if (@import("options").fs) checkFs();
    if (@import("options").wick and @import("options").fill_guest)
        @import("agent").pressure(1536) catch std.process.exit(41);
    // Linux 7.4 drivers/tty/n_tty.c:process_output_block splits the LF
    // from the marker under ONLCR. A printk can land between those writes.
    // Keep the full line in one 16-byte UART FIFO load on /dev/console.
    // SAFETY: TCGETS initializes the terminal settings before use.
    var console: linux.termios = undefined;
    if (linux.ioctl(1, linux.T.CGETS, @intFromPtr(&console)) != 0) std.process.exit(5);
    console.oflag.ONLCR = false;
    if (linux.ioctl(1, linux.T.CSETS, @intFromPtr(&console)) != 0) std.process.exit(6);
    const ready = "WISP_PID1_READY\n";
    const disk_ok = "WISP_DISK_OK\n";
    comptime std.debug.assert(@max(ready.len, disk_ok.len) <= 16);
    const marker: []const u8 = if (@import("options").block and !@import("options").wick and checkDisk())
        disk_ok
    else
        ready;
    if (linux.write(1, marker.ptr, marker.len) != marker.len) std.process.exit(2);
    if (@import("options").idle_sample) {
        if (linux.nanosleep(&.{ .sec = 0, .nsec = 250 * std.time.ns_per_ms }, null) != 0)
            std.process.exit(42);
        const done = "WISP_IDLE_DONE\n";
        if (linux.write(1, done, done.len) != done.len) std.process.exit(43);
    }
    if (@import("options").wick) {
        if (linux.mount("devtmpfs", "/dev", "devtmpfs", 0, 0) != 0) std.process.exit(4);
        const volume_disk = @import("options").volumes;
        const disk_path = if (volume_disk) "/image/cache" else "/mnt";
        if (@import("options").cache or volume_disk) {
            const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
            const device = if (volume_disk) @import("agent").mountRoots() catch |err| {
                std.debug.print("image disk: {s}\n", .{@errorName(err)});
                std.process.exit(65);
            } else "/dev/vda";
            if (linux.mount(device, disk_path, "ext4", flags, if (volume_disk and @import("options").managed) @intFromPtr("discard") else 0) != 0) std.process.exit(60);
            if (volume_disk) @import("agent").initVolumes() catch std.process.exit(63);
        }
        if (@import("options").uio_modules) {
            loadModule(@embedFile("uio_ko"), "");
            loadModule(@embedFile("uio_platform_ko"), "of_id=wick,bulk-v1");
        }
        checkControl();
        if (@import("options").cache or volume_disk) {
            if (volume_disk) @import("agent").unmountRoots() catch std.process.exit(66);
            if (linux.umount2(disk_path, 0) != 0) std.process.exit(61);
            if (linux.write(1, disk_ok.ptr, disk_ok.len) != disk_ok.len) std.process.exit(62);
        }
    }
    const result = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    if (result != 0) std.process.exit(3);
}

const std = @import("std");
const linux = std.os.linux;

fn checkDisk() bool {
    const verified = @import("disk.zig").checkDisk();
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
    const has_uio = @import("options").wick and
        linux.faccessat(linux.AT.FDCWD, "/dev/uio0", linux.F_OK, 0) == 0;
    const hello: []const u8 = if (has_uio) "1 HELLO IO S G L\n" else "1 HELLO\n";
    if (linux.write(fd, hello.ptr, hello.len) != hello.len) std.process.exit(15);
    if (@import("options").wick) {
        const options = @import("options");
        const network = options.network or options.nat;
        @import("agent").serve(fd, options.cache, network, options.balloon, options.volumes) catch
            std.process.exit(20);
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

// Linux v6.8 kernel/module/main.c, SYSCALL_DEFINE3(init_module).
fn loadModule(module: []const u8, params: [*:0]const u8) void {
    const rc = linux.syscall3(
        .init_module,
        @intFromPtr(module.ptr),
        module.len,
        @intFromPtr(params),
    );
    if (rc != 0) std.process.exit(29);
}

fn checkFs() void {
    if (@import("options").fs_module) {
        loadModule(@embedFile("virtiofs_ko"), "");
    }
    if (@import("options").wick) return;
    if (@import("options").host_fs) {
        if (linux.mount("devtmpfs", "/dev", "devtmpfs", 0, 0) != 0) std.process.exit(48);
    }
    if (@import("options").tree) {
        checkTree() catch |err| {
            std.debug.print("tree failed {s}\n", .{@errorName(err)});
            std.process.exit(51);
        };
        return;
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
    if (@import("options").host_fs) measureFs(fd);
    if (linux.close(fd) != 0) std.process.exit(34);
    if (linux.umount2("/mnt", 0) != 0) std.process.exit(35);
}

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    if (linux.clock_gettime(.MONOTONIC, &ts) != 0) std.process.exit(36);
    return @intCast(ts.sec * std.time.ns_per_s + ts.nsec);
}

// Linux v6.8 include/uapi/linux/stat.h and fs/readdir.c (linux_dirent64).
fn measureFs(fd: i32) void {
    var stat: linux.Statx = undefined;
    var bytes: [16]u8 = undefined;
    var lookup: [128]u64 = undefined;
    var scan: [128]u64 = undefined;
    var read: [128]u64 = undefined;
    for (0..lookup.len) |i| {
        const start = nowNs();
        if (linux.statx(linux.AT.FDCWD, "/mnt/hello", 0, .{ .SIZE = true }, &stat) != 0) {
            std.process.exit(37);
        }
        const found = nowNs();
        if (linux.pread(fd, &bytes, bytes.len, 0) != bytes.len) std.process.exit(38);
        const loaded = nowNs();
        scanRoot();
        scan[i] = nowNs() - loaded;
        lookup[i] = found - start;
        read[i] = loaded - found;
        if (stat.size != bytes.len or !std.mem.eql(u8, &bytes, "hello from wisp\n")) {
            std.process.exit(39);
        }
    }
    report("statx", &lookup);
    report("scan", &scan);
    report("pread", &read);
}

fn report(name: []const u8, samples: *[128]u64) void {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var buffer: [96]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "wisp fs {s} p50_ns={d} p99_ns={d}\n", .{
        name, samples[63], samples[126],
    }) catch std.process.exit(40);
    // printk uses the synchronous console path, avoiding the 16-byte UART FIFO limit.
    const raw = linux.openat(linux.AT.FDCWD, "/dev/kmsg", .{ .ACCMODE = .WRONLY }, 0);
    if (raw > std.math.maxInt(i32)) std.process.exit(41);
    const fd: i32 = @intCast(raw);
    if (linux.write(fd, line.ptr, line.len) != line.len) std.process.exit(49);
    if (linux.close(fd) != 0) std.process.exit(50);
}

fn scanRoot() void {
    const raw = linux.openat(linux.AT.FDCWD, "/mnt", .{ .DIRECTORY = true }, 0);
    if (raw > std.math.maxInt(i32)) std.process.exit(42);
    const fd: i32 = @intCast(raw);
    var buffer: [4096]u8 = undefined;
    var found = false;
    for (0..256) |_| {
        const size = linux.getdents64(fd, &buffer, buffer.len);
        if (size > buffer.len) std.process.exit(43);
        if (size == 0) break;
        var pos: usize = 0;
        while (pos < size) {
            const record = buffer[pos..size];
            if (record.len < 20) std.process.exit(44);
            const len = std.mem.readInt(u16, record[16..18], .little);
            if (len < 20 or len > record.len) std.process.exit(45);
            if (std.mem.startsWith(u8, record[19..len], "hello\x00")) found = true;
            pos += len;
        }
    } else std.process.exit(46);
    if (!found or linux.close(fd) != 0) std.process.exit(47);
}

fn checkTree() !void {
    const tree = @import("tree.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    const log = try std.Io.Dir.cwd().openFile(io, "/dev/kmsg", .{ .mode = .write_only });
    defer log.close(io);
    if (@import("options").incremental) {
        if (linux.mount("wisp", "/mnt", "virtiofs", 1, 0) != 0) return error.MountFailed;
        if (@import("options").scale) {
            try @import("scale.zig").run(io, log);
        } else {
            try @import("incremental.zig").run(io, log);
        }
        if (linux.umount2("/mnt", 0) != 0) return error.UnmountFailed;
        return;
    }
    const watch = @import("options").tree_watch;
    const parallel = @import("options").tree_parallel;
    if (!watch and !parallel) {
        try tree.create(io, "/local");
        try tree.measure(io, "/local", log, "initramfs");
    }
    if (linux.mount("wisp", "/mnt", "virtiofs", 1, 0) != 0) return error.MountFailed;
    if (watch) {
        try tree.watch(io, "/mnt", log);
    } else if (parallel) {
        try tree.parallel(io, "/mnt", log);
    } else {
        try tree.measure(io, "/mnt", log, "virtiofs");
    }
    if (linux.umount2("/mnt", 0) != 0) return error.UnmountFailed;
}
