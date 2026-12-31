// Linux 6.12.121 fs/namespace.c, include/uapi/linux/mount.h and mm/shmem.c.
// PID 1 stages one bounded tmpfs per shareable IPC owner before cloning.
// The child's private mount namespace snapshots the selected tree, then
// detaches the entire staging area before opening any image-controlled path.
const std = @import("std");
const linux = std.os.linux;
const base = "/wick-ipc";
const flags = linux.MS.NOSUID | linux.MS.NOEXEC | linux.MS.NODEV;
var initialized = false;

fn path(buf: *[32]u8, slot: u16) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, base ++ "/{d}", .{slot}, 0);
}

pub fn create(slot: u16, bytes: u32) !void {
    _ = try @import("../container/MountLimits.zig").bounded(bytes, 64 << 20);
    if (!initialized) {
        if (linux.mkdir(base, 0o700) != 0) return error.SharedMemoryDirectory;
        errdefer remove(base);
        if (linux.mount("tmpfs", base, "tmpfs", flags, @intFromPtr("size=1m,mode=0700")) != 0) return error.SharedMemoryMount;
        initialized = true;
    }
    var buf: [32]u8 = undefined;
    const name = try path(&buf, slot);
    if (linux.mkdir(name.ptr, 0o700) != 0) return error.SharedMemoryDirectory;
    errdefer remove(name);
    try mount(name.ptr, bytes);
}

pub fn mount(name: [*:0]const u8, bytes: u32) !void {
    var options: [48]u8 = undefined;
    const shm = try std.fmt.bufPrintSentinel(&options, "size={d},mode=1777", .{bytes}, 0);
    if (linux.mount("tmpfs", name, "tmpfs", flags, @intFromPtr(shm.ptr)) != 0) return error.SharedMemoryMount;
}

fn remove(name: [:0]const u8) void {
    if (linux.unlinkat(linux.AT.FDCWD, name.ptr, linux.AT.REMOVEDIR) != 0) std.process.exit(53);
}

pub fn destroy(slot: u16) void {
    var buf: [32]u8 = undefined;
    const name = path(&buf, slot) catch std.process.exit(53);
    if (linux.umount2(name.ptr, linux.MNT.DETACH) != 0) std.process.exit(53);
    remove(name);
}

pub fn prepare(slot: ?u16) !?i32 {
    defer if (initialized and linux.umount2(base, linux.MNT.DETACH) != 0) std.process.exit(53);
    const index = slot orelse return null;
    if (!initialized) return error.SharedMemoryUnavailable;
    var buf: [32]u8 = undefined;
    const name = try path(&buf, index);
    const open_tree_clone = 1;
    const cloexec: u32 = @bitCast(linux.O{ .CLOEXEC = true });
    const raw = linux.syscall3(.open_tree, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(name.ptr), open_tree_clone | cloexec);
    if (raw > std.math.maxInt(i32)) return error.SharedMemoryClone;
    return @intCast(raw);
}

pub fn attach(fd: i32) !void {
    const move_mount_f_empty_path = 4;
    if (linux.syscall5(.move_mount, @intCast(fd), @intFromPtr(""), @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr("/dev/shm"), move_mount_f_empty_path) != 0) return error.SharedMemoryMount;
}
