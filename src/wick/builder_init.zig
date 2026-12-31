// Linux 6.12.121 ARM64, include/uapi/linux/{mount,sched,wait,reboot}.h.
// PID 1 owns the disk. Only the daemon child enters the private mount tree.
const std = @import("std");
const linux = std.os.linux;

pub fn main() void {
    serve() catch |err| std.log.err("builder init: {s}", .{@errorName(err)});
    linux.sync();
    if (linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null) != 0) std.process.exit(1);
}

fn mount(source: [*:0]const u8, path: [*:0]const u8, kind: [*:0]const u8) !void {
    if (linux.mount(source, path, kind, 0, 0) != 0) return error.MountFailed;
}

fn daemon() !noreturn {
    // Keep the verified emulator on the initramfs, outside the mutable cache.
    try mount("tmpfs", "/mnt/run", "tmpfs");
    if (linux.mkdirat(linux.AT.FDCWD, "/mnt/run/tools", 0o755) != 0) return error.ToolDirectory;
    if (linux.mount("/tools", "/mnt/run/tools", null, linux.MS.BIND, 0) != 0) return error.ToolMount;
    if (linux.chdir("/mnt") != 0 or linux.chroot(".") != 0) return error.Root;
    try mount("devtmpfs", "/dev", "devtmpfs");
    try mount("proc", "/proc", "proc");
    try mount("sysfs", "/sys", "sysfs");
    try mount("cgroup2", "/sys/fs/cgroup", "cgroup2");
    try mount("tmpfs", "/tmp", "tmpfs");
    for ([_][:0]const u8{ "/dev/pts", "/dev/shm" }) |path| {
        const rc = linux.mkdirat(linux.AT.FDCWD, path, 0o755);
        if (rc != 0 and linux.errno(rc) != .EXIST) return error.DeviceDirectory;
    }
    try mount("devpts", "/dev/pts", "devpts");
    try mount("tmpfs", "/dev/shm", "tmpfs");
    // moby/buildkit v0.26.2 cmd/buildkitd/{main,main_oci_worker}.go.
    const path = "/bin/buildkitd";
    const argv = [_:null]?[*:0]const u8{
        path,                                     "--addr=tcp://10.73.0.2:1234",       "--root=/var/lib/buildkit",
        "--oci-worker-platform=linux/arm64",      "--oci-worker-platform=linux/amd64", "--containerd-worker=false",
        "--oci-worker=true",                      "--oci-worker-net=host",             "--oci-worker-snapshotter=overlayfs",
        "--oci-worker-binary=/bin/buildkit-runc",
    };
    const env = [_:null]?[*:0]const u8{ "PATH=/bin:/usr/bin:/run/tools", "HOME=/root", "GODEBUG=netdns=go" };
    _ = linux.execve(path, &argv, &env);
    return error.ExecFailed;
}

fn exchange(fd: i32, request: []const u8) !i64 {
    if (linux.write(fd, request.ptr, request.len) != request.len) return error.ControlWrite;
    var buf: [32]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (n < 2 or n > buf.len or buf[n - 1] != '\n') return error.ControlRead;
    return std.fmt.parseInt(i64, buf[0 .. n - 1], 10);
}

fn listening() !bool {
    const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    const fd: i32 = @intCast(raw);
    defer _ = linux.close(fd);
    const addr = @import("network/network.zig").address(@import("network/link.zig").guest, 1234);
    return linux.connect(fd, &addr, @sizeOf(@TypeOf(addr))) == 0;
}

fn serve() !void {
    try mount("devtmpfs", "/dev", "devtmpfs");
    const raw = linux.openat(linux.AT.FDCWD, "/dev/hvc0", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (raw > std.math.maxInt(i32)) return error.NoControl;
    const fd: i32 = @intCast(raw);
    var term: linux.termios = undefined;
    if (linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&term)) != 0) return error.Terminal;
    term.lflag.ECHO = false;
    term.lflag.ICANON = true;
    if (linux.ioctl(fd, linux.T.CSETS, @intFromPtr(&term)) != 0) return error.Terminal;
    run(fd) catch |err| {
        var msg: [32]u8 = undefined;
        const line = std.fmt.bufPrint(&msg, "ERR {s}\n", .{@errorName(err)}) catch "ERR init\n";
        _ = try exchange(fd, line);
        return err;
    };
}

fn run(fd: i32) !void {
    const now = try exchange(fd, "TIME\n");
    if (linux.clock_settime(.REALTIME, &.{ .sec = now, .nsec = 0 }) != 0) return error.Clock;
    try @import("network/network.zig").configureNat();
    try mount("/dev/vda", "/mnt", "ext4");
    const flags = linux.CLONE.NEWNS | @as(u32, @backingInt(linux.SIG.CHLD));
    const pid = linux.syscall5(.clone, flags, 0, 0, 0, 0);
    if (pid > std.math.maxInt(i32)) return error.Clone;
    if (pid == 0) daemon() catch |err| {
        std.log.err("builder child: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
    for (0..1000) |_| {
        if (try listening()) break;
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms }, null);
    } else return error.StartTimeout;
    _ = try exchange(fd, "READY\n");
    var stopping: usize = 0;
    while (true) {
        var status: i32 = 0;
        const exited = linux.wait4(-1, &status, linux.W.NOHANG, null);
        if (exited == pid) {
            // BuildKit v0.26.2 util/appcontext/appcontext.go cancels on TERM.
            // cmd/buildkitd/main.go calls GracefulStop and returns this cause
            // as exit 1. Only accept it after our own shutdown request.
            if (stopping == 0 or (status != 0 and status != 1 << 8))
                return error.DaemonExited;
            break;
        }
        if (exited > std.math.maxInt(i32)) return error.WaitFailed;
        if (exited != 0) continue;
        if (stopping == 0 and try exchange(fd, "POLL\n") == 0) {
            if (linux.kill(@intCast(pid), .TERM) != 0) return error.Signal;
            stopping = 1;
        }
        if (stopping != 0) {
            if (stopping == 40) return error.StopTimeout;
            stopping += 1;
        }
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 250 * std.time.ns_per_ms }, null);
    }
    if (linux.umount2("/mnt", 0) != 0) return error.DiskBusy;
    _ = try exchange(fd, "DONE\n");
}
