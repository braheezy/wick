// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst, "Organizing
// Processes", "Controlling Controllers", CPU, Memory and PID. PID 1 owns
// the mount. Each slot keeps its own directory until the service and its
// exec launcher have been reaped.
const std = @import("std");
const linux = std.os.linux;
const Limits = @import("../container/Limits.zig");
const root = "/wick-cgroup";
const slots = @import("../transport/slots.zig");
pub const groups = slots.paths(root ++ "/work", false, "");
const pids = slots.paths(root ++ "/work", false, "/pids.max");
const memory = slots.paths(root ++ "/work", false, "/memory.max");
const cpu = slots.paths(root ++ "/work", false, "/cpu.max");
const procs = slots.paths(root ++ "/work", false, "/cgroup.procs");
const control = root ++ "/cgroup.subtree_control";

pub fn init() !void {
    if (linux.mkdirat(linux.AT.FDCWD, root, 0o700) != 0) return error.CgroupRoot;
    const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
    // Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst, favordynmods.
    // Each launcher migrates after staging. Keep the thread-group lock in
    // its synchronized mode across launches so join needn't wait for RCU.
    if (linux.mount("none", root, "cgroup2", flags, @intFromPtr("favordynmods")) != 0) return error.CgroupMount;
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(66);
}

fn open(path: [*:0]const u8) !i32 {
    const flags = linux.O{ .ACCMODE = .WRONLY, .CLOEXEC = true, .NOFOLLOW = true };
    const fd = linux.openat(linux.AT.FDCWD, path, flags, 0);
    if (fd > std.math.maxInt(i32)) return error.CgroupOpen;
    return @intCast(fd);
}

fn set(path: [*:0]const u8, comptime fmt: []const u8, args: anytype) !void {
    const fd = try open(path);
    defer close(fd);
    var buffer: [32]u8 = undefined;
    const value = try std.fmt.bufPrint(&buffer, fmt, args);
    if (linux.write(fd, value.ptr, value.len) != value.len) return error.CgroupWrite;
}

// Open the membership file before chroot. Charge the workload after
// staging so that tar buffers do not consume the application budget.
pub fn prepare(limits: Limits, slot_index: u16, pooled: bool, supervised: bool) !?i32 {
    const group = groups[slot_index];
    try limits.validate();
    if (!supervised and !limits.enabled()) return null;
    if (!pooled and limits.pids != null) try set(control, "+pids", .{});
    if (!pooled and limits.memory_bytes != 0) try set(control, "+memory", .{});
    if (limits.nano_cpus != 0) try set(control, "+cpu", .{});
    if (linux.mkdirat(linux.AT.FDCWD, group.ptr, 0o700) != 0) return error.CgroupCreate;
    if (limits.pids) |count| try set(pids[slot_index].ptr, "{d}", .{count});
    if (limits.memory_bytes != 0) {
        try set(memory[slot_index].ptr, "{d}", .{limits.memory_bytes});
    }
    if (limits.nano_cpus != 0) {
        try set(cpu[slot_index].ptr, "{d} {d}", .{ limits.quotaUs(), Limits.period_us });
    }
    return try open(procs[slot_index].ptr);
}

pub fn join(fd: i32) !void {
    defer close(fd);
    if (linux.write(fd, "0", 1) != 1) return error.CgroupJoin;
}

pub fn cleanup(slot_index: u16) !void {
    const group = groups[slot_index];
    const result = linux.unlinkat(linux.AT.FDCWD, group.ptr, linux.AT.REMOVEDIR);
    if (result != 0 and linux.errno(result) != .NOENT) return error.CgroupBusy;
}

// Linux 6.12.121 include/uapi/linux/sched.h, struct clone_args version 2.
// Migration via cgroup.procs can exceed pids.max. Fork directly into the
// service group so the kernel accounts the child before it starts.
pub fn forkExec(slot_index: u16) !i32 {
    const group = groups[slot_index];
    const flags = linux.O{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true };
    const raw = linux.openat(linux.AT.FDCWD, group.ptr, flags, 0);
    if (linux.errno(raw) == .NOENT) {
        const pid = linux.syscall5(.clone, @backingInt(linux.SIG.CHLD), 0, 0, 0, 0);
        if (pid > std.math.maxInt(i32)) return error.ForkFailed;
        return @intCast(pid);
    }
    if (raw > std.math.maxInt(i32)) return error.CgroupOpen;
    defer close(@intCast(raw));
    const Args = extern struct {
        flags: u64 = linux.CLONE.INTO_CGROUP,
        pidfd: u64 = 0,
        child_tid: u64 = 0,
        parent_tid: u64 = 0,
        exit_signal: u64 = @backingInt(linux.SIG.CHLD),
        stack: u64 = 0,
        stack_size: u64 = 0,
        tls: u64 = 0,
        set_tid: u64 = 0,
        set_tid_size: u64 = 0,
        cgroup: u64,
    };
    comptime {
        std.debug.assert(@sizeOf(Args) == 88 and @offsetOf(Args, "cgroup") == 80);
    }
    const args = Args{ .cgroup = raw };
    const pid = linux.syscall2(.clone3, @intFromPtr(&args), @sizeOf(Args));
    if (linux.errno(pid) == .AGAIN) return error.ProcessLimit;
    if (pid > std.math.maxInt(i32)) return error.CloneIntoGroup;
    return @intCast(pid);
}

pub fn initPool() !void {
    try init();
    try set(control, "+pids +memory", .{});
}

fn counter(path: [*:0]const u8, prefix: []const u8) !u64 {
    const raw = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true, .NOFOLLOW = true }, 0);
    if (raw > std.math.maxInt(i32)) return error.CgroupOpen;
    const fd: i32 = @intCast(raw);
    defer close(fd);
    var buffer: [512]u8 = undefined;
    const n = linux.read(fd, &buffer, buffer.len);
    if (n > buffer.len) return error.CgroupRead;
    var lines = std.mem.splitScalar(u8, buffer[0..n], '\n');
    while (lines.next()) |line| {
        if (lines.index == null) break;
        if (std.mem.startsWith(u8, line, prefix))
            return std.fmt.parseInt(u64, line[prefix.len..], 10);
    }
    return error.CgroupCounter;
}

pub fn sample(index: u16, kind: enum { baseline, current }) !@import("../transport/protocol.zig").Sample {
    const usage = slots.paths(root ++ "/work", false, "/cpu.stat");
    const resident = slots.paths(root ++ "/work", false, "/memory.current");
    const tasks = slots.paths(root ++ "/work", false, "/pids.current");
    const cpu_us = std.math.cast(u48, try counter(usage[index].ptr, "usage_usec ")) orelse
        return error.Overflow;
    // Docker Engine v1.52 ContainerStats consumes only CPU for precpu_stats.
    if (kind == .baseline) return .{ .cpu_us = cpu_us, .memory_kib = 0, .pids = 0 };
    return .{
        .cpu_us = cpu_us,
        .memory_kib = std.math.cast(u32, (try counter(resident[index].ptr, "")) / 1024) orelse return error.Overflow,
        .pids = std.math.cast(u16, try counter(tasks[index].ptr, "")) orelse return error.Overflow,
    };
}

// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst, cgroup.freeze.
// A successful write requests a transition. cgroup.events confirms it.
pub fn freeze(index: u16, enabled: bool) !void {
    const paths = slots.paths(root ++ "/work", false, "/cgroup.freeze");
    try set(paths[index].ptr, "{d}", .{@intFromBool(enabled)});
}

// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst,
// cgroup.kill and cgroup.events. A PID namespace joiner is not init.
// Kill only its descendants and wait for migration/exit accounting.
pub fn drain(index: u16) !bool {
    const kill_paths = slots.paths(root ++ "/work", false, "/cgroup.kill");
    const events = slots.paths(root ++ "/work", false, "/cgroup.events");
    if (try counter(events[index].ptr, "populated ") == 0) return true;
    try set(kill_paths[index].ptr, "1", .{});
    return false;
}

pub fn frozen(index: u16) !bool {
    const paths = slots.paths(root ++ "/work", false, "/cgroup.events");
    return try counter(paths[index].ptr, "frozen ") == 1;
}
