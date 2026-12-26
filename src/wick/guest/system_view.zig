// Linux v6.12.121 fs/proc/{root,generic}.c, fs/namespace.c and
// Documentation/ABI/stable/sysfs-devices-system-cpu. The image has a
// private PID and mount namespace. No workload can run during setup.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const restricted = linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC;
const ro = restricted | linux.MS.RDONLY;

pub fn mount(io: Io, root: Io.Dir) !void {
    for ([_][]const u8{ "proc", "sys" }) |name| {
        root.createDir(io, name, .default_dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        const target = try root.openDir(io, name, .{ .follow_symlinks = false });
        target.close(io);
    }
    if (linux.mount("proc", "/proc", "proc", ro, 0) != 0) return error.ProcessMount;
    if (linux.mount("tmpfs", "/sys", "tmpfs", restricted, @intFromPtr("size=64k,nr_inodes=16,mode=0755")) != 0)
        return error.SystemMount;
    try cpu(io, root);
    try filter(io, root);
    if (linux.mount(null, "/sys", null, ro | linux.MS.BIND | linux.MS.REMOUNT, 0) != 0) return error.SystemReadOnly;
}

fn cpu(io: Io, root: Io.Dir) !void {
    try root.createDirPath(io, "sys/devices/system/cpu");
    try root.createDir(io, "sys/stage", .default_dir);
    if (linux.mount("sysfs", "/sys/stage", "sysfs", ro, 0) != 0) return error.CpuSource;
    if (linux.mount("/sys/stage/devices/system/cpu", "/sys/devices/system/cpu", null, linux.MS.BIND, 0) != 0)
        return error.CpuMount;
    if (linux.umount2("/sys/stage", 0) != 0) return error.CpuUnmount;
    try root.deleteDir(io, "sys/stage");
}

fn visible(name: []const u8) bool {
    if (name.len != 0 and std.mem.indexOfNone(u8, name, "0123456789") == null) return true;
    for ([_][]const u8{ "self", "thread-self", "mounts", "stat", "cpuinfo", "meminfo", "uptime", "loadavg" }) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

// subset=pid also removes /proc/mounts and the VM counters. Mask the
// remaining global entries with empty, read-only mounts. Never bind over
// a symlink (proc/net points into the caller's network namespace).
fn filter(io: Io, root: Io.Dir) !void {
    const proc = try root.openDir(io, "proc", .{ .iterate = true });
    defer proc.close(io);
    try root.createDir(io, "sys/empty", .default_dir);
    const blank = try root.createFile(io, "sys/blank", .{ .exclusive = true });
    blank.close(io);
    var it = proc.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        if (visible(entry.name)) continue;
        if (count >= 128) return error.TooManyProcEntries;
        count += 1;
        const source: [*:0]const u8 = switch (entry.kind) {
            .directory => "/sys/empty",
            .file => "/sys/blank",
            .sym_link => continue,
            else => return error.UnknownProcEntry,
        };
        // SAFETY: bufPrintSentinel writes and terminates the entire returned path.
        var buf: [272]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "/proc/{s}", .{entry.name}, 0);
        if (linux.mount(source, path.ptr, null, linux.MS.BIND, 0) != 0) return error.ProcMask;
        if (linux.mount(null, path.ptr, null, ro | linux.MS.BIND | linux.MS.REMOUNT, 0) != 0) return error.ProcReadOnly;
    }
    try root.deleteFile(io, "sys/blank");
    try root.deleteDir(io, "sys/empty");
}
