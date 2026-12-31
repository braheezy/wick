// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst, "Organizing
// Processes", "Controlling Controllers", CPU, Memory and PID. PID 1 owns
// the mount. Each slot keeps its own directory until the service and its
// exec launcher have been reaped.
const std = @import("std");
const linux = std.os.linux;
const Limits = @import("../container/Limits.zig");
const root = "/wick-cgroup";
const slots = @import("../transport/slots.zig");
const Parent = @import("../container/CgroupParent.zig");
const leaves = slots.paths("work", false, "");
const control = root ++ "/cgroup.subtree_control";
pub const PathBuffer = [root.len + Parent.max + 64]u8;
// Wick pool setup v1. A launcher requests reservation before joining its leaf.
pub const parent_request: u8 = '#';

// PID 1 publishes a slot's parent before acknowledging the setup request.
// Trusted fork children inherit this mapping, including exec and probes.
var parents: ?*[slots.max]Parent = null;

pub fn relativePath(index: usize, buffer: *PathBuffer) []const u8 {
    return slotPath(index, "", buffer)[root.len..];
}

pub fn slotPath(index: usize, comptime suffix: []const u8, buffer: *PathBuffer) [:0]const u8 {
    const relative = if (parents) |table| table[index].relative() else "";
    const separator = if (relative.len == 0) "" else "/";
    comptime std.debug.assert(suffix.len <= 32);
    return std.fmt.bufPrintSentinel(buffer, root ++ "/{s}{s}{s}{s}", .{
        relative, separator, leaves[index], suffix,
    }, 0) catch @panic("cgroup path exceeds fixed buffer");
}

// Only the supervisor creates shared parents and their slot leaves, so
// another slot's cleanup cannot remove a directory during startup.
pub fn reserve(index: u16, raw: []const u8) !void {
    const parent = try Parent.parse(raw);
    const table = parents orelse return error.CgroupRoot;
    if (raw.len == 0 or table[index].len != 0) return error.CgroupCreate;
    table[index] = parent;
    errdefer cleanup(index) catch std.process.exit(66);
    try set(control, "+pids +memory +cpu", .{});
    const relative = parent.relative();
    var components = std.mem.splitScalar(u8, relative, '/');
    var length: usize = 0;
    while (components.next()) |name| {
        if (name.len == 0) break;
        length += name.len;
        // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
        var buffer: PathBuffer = undefined;
        const directory = try std.fmt.bufPrintSentinel(&buffer, root ++ "/{s}", .{relative[0..length]}, 0);
        const result = linux.mkdirat(linux.AT.FDCWD, directory.ptr, 0o700);
        if (result != 0 and linux.errno(result) != .EXIST) return error.CgroupCreate;
        const subtree = try std.fmt.bufPrintSentinel(&buffer, root ++ "/{s}/cgroup.subtree_control", .{relative[0..length]}, 0);
        try set(subtree, "+pids +memory +cpu", .{});
        enableIo(subtree);
        length += 1;
    }
    // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
    var buffer: PathBuffer = undefined;
    if (linux.mkdirat(linux.AT.FDCWD, slotPath(index, "", &buffer).ptr, 0o700) != 0)
        return error.CgroupCreate;
}

fn requestParent(fd: i32, parent: Parent) !void {
    // SAFETY: Only the initialized prefix is sent to the supervisor.
    var message: [Parent.max + 1]u8 = undefined;
    message[0] = parent_request;
    const raw = parent.get();
    @memcpy(message[1..][0..raw.len], raw);
    const len = 1 + raw.len;
    if (linux.sendto(fd, &message, len, linux.MSG.NOSIGNAL, null, 0) != len)
        return error.CgroupCreate;
    var reply: [1]u8 = undefined;
    if (linux.read(fd, &reply, 1) != 1 or reply[0] != '+') return error.CgroupCreate;
}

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
    if (linux.errno(fd) == .NOENT) return error.CgroupMissing;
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
pub fn prepare(limits: Limits, slot_index: u16, setup: ?i32, supervised: bool) !?i32 {
    const pooled = setup != null;
    // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
    var buffer: PathBuffer = undefined;
    try limits.validate();
    if (!supervised and !limits.enabled()) return null;
    if (!pooled and limits.pids != null) try set(control, "+pids", .{});
    if (!pooled and (limits.memory_bytes != 0 or limits.reservation_bytes != 0)) try set(control, "+memory", .{});
    if (limits.hasBandwidth() or limits.cpu_shares != 0) try set(control, "+cpu", .{});
    if (limits.parent) |parent| {
        try requestParent(setup orelse return error.CgroupCreate, parent);
    } else if (linux.mkdirat(linux.AT.FDCWD, slotPath(slot_index, "", &buffer).ptr, 0o700) != 0) {
        return error.CgroupCreate;
    }
    if (limits.pids) |count| try set(slotPath(slot_index, "/pids.max", &buffer), "{d}", .{count});
    if (limits.reservation_bytes != 0) {
        try set(slotPath(slot_index, "/memory.low", &buffer), "{d}", .{limits.reservation_bytes});
    }
    if (limits.cpu_shares != 0) {
        try set(slotPath(slot_index, "/cpu.weight", &buffer), "{d}", .{limits.cpuWeight()});
    }
    if (limits.memory_bytes != 0) {
        try set(slotPath(slot_index, "/memory.max", &buffer), "{d}", .{limits.memory_bytes});
        // Engine MemorySwap includes RAM. Linux memory.swap.max counts swap alone.
        // Kernels without CONFIG_SWAP omit this file and cannot swap pages.
        if (limits.memory_swap > 0) {
            const swap = @as(u64, @intCast(limits.memory_swap)) - limits.memory_bytes;
            set(slotPath(slot_index, "/memory.swap.max", &buffer), "{d}", .{swap}) catch |err| switch (err) {
                error.CgroupMissing => {},
                else => return err,
            };
        }
    }
    if (limits.hasBandwidth()) {
        var bandwidth: [32]u8 = undefined;
        try set(slotPath(slot_index, "/cpu.max", &buffer), "{s}", .{try limits.cpuMax(&bandwidth)});
    }
    return try open(slotPath(slot_index, "/cgroup.procs", &buffer));
}

pub fn enter(group: ?i32, limits: Limits) !void {
    if (group) |fd| try join(fd);
    // Linux 6.12.121 kernel/cgroup/namespace.c copy_cgroup_ns snapshots
    // the caller's current cgroup as the namespace root.
    if (limits.cgroup_mode == .private) {
        if (group == null or linux.unshare(linux.CLONE.NEWCGROUP) != 0) return error.CgroupNamespace;
    }
}

pub fn join(fd: i32) !void {
    defer close(fd);
    if (linux.write(fd, "0", 1) != 1) return error.CgroupJoin;
}

pub fn cleanup(slot_index: u16) !void {
    // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
    var buffer: PathBuffer = undefined;
    const result = linux.unlinkat(linux.AT.FDCWD, slotPath(slot_index, "", &buffer).ptr, linux.AT.REMOVEDIR);
    if (result != 0 and linux.errno(result) != .NOENT) return error.CgroupBusy;
    const table = parents orelse return;
    var relative = table[slot_index].relative();
    while (relative.len != 0) {
        const directory = try std.fmt.bufPrintSentinel(&buffer, root ++ "/{s}", .{relative}, 0);
        const removed = linux.unlinkat(linux.AT.FDCWD, directory.ptr, linux.AT.REMOVEDIR);
        switch (linux.errno(removed)) {
            .SUCCESS, .NOENT => {},
            .BUSY, .NOTEMPTY => break,
            else => return error.CgroupBusy,
        }
        relative = relative[0 .. std.mem.lastIndexOfScalar(u8, relative, '/') orelse 0];
    }
    table[slot_index] = .{};
}

// Linux 6.12.121 include/uapi/linux/sched.h, struct clone_args version 2.
// Migration via cgroup.procs can exceed pids.max. Fork directly into the
// service group so the kernel accounts the child before it starts.
pub fn forkExec(slot_index: u16) !i32 {
    // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
    var buffer: PathBuffer = undefined;
    const group = slotPath(slot_index, "", &buffer);
    const flags = linux.O{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true };
    const raw = linux.openat(linux.AT.FDCWD, group.ptr, flags, 0);
    if (linux.errno(raw) == .NOENT) {
        if (parents) |table| {
            if (table[slot_index].len != 0) return error.CgroupOpen;
        }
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

// Kernels without BLK_CGROUP can still report all other meters.
fn enableIo(path: [*:0]const u8) void {
    set(path, "+io", .{}) catch return;
}

pub fn initPool() !void {
    try init();
    try set(control, "+pids +memory", .{});
    enableIo(control);
    const raw = linux.mmap(null, @sizeOf([slots.max]Parent), .{ .READ = true, .WRITE = true }, .{
        .TYPE = .SHARED,
        .ANONYMOUS = true,
    }, -1, 0);
    if (linux.errno(raw) != .SUCCESS or raw == 0) return error.CgroupRoot;
    parents = @ptrFromInt(raw);
    parents.?.* = @splat(.{});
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
    // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
    var buffer: PathBuffer = undefined;
    const cpu_us = std.math.cast(u48, try counter(slotPath(index, "/cpu.stat", &buffer), "usage_usec ")) orelse
        return error.Overflow;
    // Docker Engine v1.52 ContainerStats consumes only CPU for precpu_stats.
    if (kind == .baseline) return .{ .cpu_us = cpu_us, .memory_kib = 0, .pids = 0 };
    return .{
        .cpu_us = cpu_us,
        .memory_kib = std.math.cast(u32, (try counter(slotPath(index, "/memory.current", &buffer), "")) / 1024) orelse return error.Overflow,
        .pids = std.math.cast(u16, try counter(slotPath(index, "/pids.current", &buffer), "")) orelse return error.Overflow,
    };
}

// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst, cgroup.freeze.
// A successful write requests a transition. cgroup.events confirms it.
pub fn freeze(index: u16, enabled: bool) !void {
    // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
    var buffer: PathBuffer = undefined;
    try set(slotPath(index, "/cgroup.freeze", &buffer), "{d}", .{@intFromBool(enabled)});
}

// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst,
// cgroup.kill and cgroup.events. A PID namespace joiner is not init.
// Kill only its descendants and wait for migration/exit accounting.
pub fn drain(index: u16) !bool {
    // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
    var buffer: PathBuffer = undefined;
    if (try counter(slotPath(index, "/cgroup.events", &buffer), "populated ") == 0) return true;
    try set(slotPath(index, "/cgroup.kill", &buffer), "1", .{});
    return false;
}

pub fn frozen(index: u16) !bool {
    // SAFETY: Path formatting initializes the returned sentinel-terminated slice.
    var buffer: PathBuffer = undefined;
    return try counter(slotPath(index, "/cgroup.events", &buffer), "frozen ") == 1;
}
