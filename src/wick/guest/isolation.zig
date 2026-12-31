// Linux 6.12.121 include/uapi/linux/{audit,bpf_common,filter,seccomp,sched}.h
// and Documentation/userspace-api/seccomp_filter.rst. Generate classic BPF
// from the pinned Zig arm64 syscall enum. Only image processes enter here.
const std = @import("std");
const linux = std.os.linux;
const bpf = linux.BPF;
const seccomp = linux.SECCOMP;
const Sys = linux.SYS;
// AUDIT_ARCH_AARCH64 combines EM_AARCH64 with 64-bit and little-endian flags.
const arch = 0xc0000000 | @as(u32, @backingInt(std.elf.EM.AARCH64));
const deny = @as(u32, seccomp.RET.ERRNO) | @backingInt(linux.E.PERM);
const unavailable = @as(u32, seccomp.RET.ERRNO) | @backingInt(linux.E.NOSYS);
const clone = linux.CLONE;
const forbidden = clone.NEWNS | clone.NEWUTS | clone.NEWIPC | clone.NEWUSER | clone.NEWPID |
    clone.NEWNET | clone.NEWCGROUP | clone.NEWTIME | clone.PTRACE | clone.UNTRACED |
    // Keep application forks out of the supervisor's direct child set.
    clone.PARENT;

// Keep the ordinary path independent of arguments so Linux can cache
// unconditional allows. Check arguments for clone and mknodat.
// zig fmt: off
const allowed = [_]Sys{
    .read, .write, .close, .openat, .newfstatat, .fstat, .lseek, .readv, .writev,
    .pread64, .pwrite64, .preadv, .pwritev, .preadv2, .pwritev2, .fcntl, .flock,
    .ioctl, .dup, .dup3, .pipe2, .sendfile, .splice, .tee, .copy_file_range,
    .getdents64, .readlinkat, .faccessat, .faccessat2, .statx, .statfs, .fstatfs,
    .getcwd, .chdir, .fchdir, .mkdirat, .unlinkat, .linkat, .symlinkat, .renameat,
    .renameat2, .fchmod, .fchmodat, .fchmodat2, .fchown, .fchownat, .utimensat,
    .umask, .truncate, .ftruncate, .fallocate, .fsync, .fdatasync, .sync_file_range, .fadvise64,
    .readahead, .close_range, .openat2, .getxattr, .lgetxattr, .fgetxattr,
    .listxattr, .llistxattr, .flistxattr, .inotify_init1, .inotify_add_watch,
    .inotify_rm_watch, .eventfd2, .epoll_create1, .epoll_ctl, .epoll_pwait,
    .epoll_pwait2, .pselect6, .ppoll, .signalfd4, .timerfd_create,
    .timerfd_settime, .timerfd_gettime,
    // Linux 6.12.121 fs/aio.c, legacy native AIO. io_uring stays denied.
    .io_setup, .io_destroy, .io_submit, .io_cancel, .io_getevents, .io_pgetevents,
    // Linux 6.12.121 ipc/shm.c and ipc/sem.c. The supervisor creates a
    // private IPC namespace before the image runs. Exec joins that namespace.
    .shmget, .shmat, .shmdt, .shmctl, .semget, .semctl, .semop, .semtimedop,
    .setuid, .setgid, .setresuid, .setresgid, .setreuid, .setregid, .setgroups,
    .brk, .mmap, .munmap, .mremap, .mprotect, .msync, .madvise, .mincore,
    .memfd_create, .membarrier, .futex, .futex_waitv, .set_tid_address,
    .set_robust_list, .get_robust_list, .rseq, .sched_getaffinity, .sched_yield,
    .sched_getscheduler, .sched_getparam, .getcpu, .getpriority,
    .execve, .execveat, .exit, .exit_group, .wait4, .waitid, .restart_syscall,
    .getpid, .getppid, .gettid, .getpgid, .setpgid, .getsid, .setsid,
    .getuid, .geteuid, .getgid, .getegid, .getgroups, .getresuid, .getresgid,
    .getrlimit, .setrlimit, .prlimit64, .getrusage, .uname, .sysinfo, .getrandom,
    .prctl, .capget, .capset, .kill, .tkill, .tgkill, .sigaltstack, .rt_sigsuspend,
    .rt_sigaction, .rt_sigprocmask, .rt_sigpending, .rt_sigtimedwait,
    .rt_sigqueueinfo, .rt_tgsigqueueinfo, .rt_sigreturn,
    .times, .gettimeofday, .clock_gettime, .clock_getres, .clock_nanosleep,
    .nanosleep, .getitimer, .setitimer, .timer_create, .timer_gettime,
    .timer_getoverrun, .timer_settime, .timer_delete,
    .socket, .socketpair, .connect, .accept, .accept4, .bind, .listen, .shutdown,
    .getsockname, .getpeername, .getsockopt, .setsockopt, .sendmsg, .recvmsg,
    .sendmmsg, .recvmmsg, .sendto, .recvfrom,
};
// zig fmt: on

const Instruction = extern struct {
    code: u16,
    jt: u8 = 0,
    jf: u8 = 0,
    k: u32,
};
const Program = extern struct {
    len: u16,
    filter: [*]const Instruction,
};
const load = bpf.LD | bpf.W | bpf.ABS;
const equal = bpf.JMP | bpf.JEQ;
const bits = bpf.JMP | bpf.JSET;

// Linux 6.12.121 net/ipv4/fib_frontend.c and include/uapi/linux/sockios.h.
// The pinned stream kernel guards rtnetlink writes after no_new_privs.
// Keep legacy route mutation ioctls blocked independently.
const protect_routes = [_]Instruction{
    .{ .code = equal, .k = @backingInt(Sys.ioctl), .jf = 4 },
    .{ .code = load, .k = @offsetOf(seccomp.data, "arg1") },
    .{ .code = equal, .k = linux.SIOCADDRT, .jt = 1 },
    .{ .code = equal, .k = linux.SIOCDELRT, .jf = 1 },
    .{ .code = bpf.RET, .k = deny },
    .{ .code = load, .k = @offsetOf(seccomp.data, "nr") },
};
// Linux v6.12.121 kernel/sys.c setpriority(PRIO_PROCESS, 0, nice).
const self_nice = [_]Instruction{
    .{ .code = equal, .k = @backingInt(Sys.setpriority), .jf = 6 },
    .{ .code = load, .k = @offsetOf(seccomp.data, "arg0") },
    .{ .code = equal, .k = 0, .jf = 2 },
    .{ .code = load, .k = @offsetOf(seccomp.data, "arg1") },
    .{ .code = equal, .k = 0, .jt = 1 },
    .{ .code = bpf.RET, .k = deny },
    .{ .code = bpf.RET, .k = seccomp.RET.ALLOW },
};

// Linux 7.4 kernel/seccomp.c, seccomp_cache_prepare_bitmap and
// seccomp_is_const_allow. At installation Linux interprets the filter for
// each syscall number. Keep the argument guards first, then search only
// the boundaries where the unconditional decision changes.
const at_least = bpf.JMP | bpf.JGE;
const decisions = blk: {
    var last: usize = 0;
    for (allowed) |call| last = @max(last, @backingInt(call));
    // The final false entry closes the last allowed range.
    var table: [last + 2]bool = @splat(false);
    for (allowed) |call| table[@backingInt(call)] = true;
    break :blk table;
};

const boundaries = blk: {
    var numbers: [decisions.len]u32 = @splat(0);
    var count: usize = 0;
    for (1..decisions.len) |nr| {
        if (decisions[nr] == decisions[nr - 1]) continue;
        numbers[count] = nr;
        count += 1;
    }
    break :blk numbers[0..count].*;
};

fn syscallChecks() [boundaries.len]Instruction {
    // Lay out each subtree as pivot, lower subtree, upper subtree.
    // Each boundary consumes one instruction. Empty branches jump
    // directly to the two trailing returns (deny, allow).
    const Span = struct { begin: usize, end: usize };
    const count = boundaries.len;
    // SAFETY: Each parent initializes both nonempty subtrees before visiting them.
    var spans: [count]Span = undefined;
    // SAFETY: The loop fills one instruction for every boundary at compile time.
    var checks: [count]Instruction = undefined;
    spans[0] = .{ .begin = 0, .end = count };
    for (&checks, 0..) |*check, i| {
        const span = spans[i];
        std.debug.assert(span.begin < span.end and span.end <= count);
        const mid = span.begin + (span.end - span.begin) / 2;
        const nr = boundaries[mid];
        const next = i + 1;
        var lower = count + @as(usize, @intFromBool(decisions[nr - 1]));
        var upper = count + @as(usize, @intFromBool(decisions[nr]));
        if (span.begin < mid) {
            lower = next;
            spans[lower] = .{ .begin = span.begin, .end = mid };
        }
        if (mid + 1 < span.end) {
            upper = next + (mid - span.begin);
            spans[upper] = .{ .begin = mid + 1, .end = span.end };
        }
        check.* = .{
            .code = at_least,
            .k = nr,
            .jt = @intCast(upper - next),
            .jf = @intCast(lower - next),
        };
    }
    return checks;
}

const filter = blk: {
    const prefix = [_]Instruction{
        .{ .code = load, .k = @offsetOf(seccomp.data, "arch") },
        .{ .code = equal, .k = arch, .jt = 1 },
        .{ .code = bpf.RET, .k = seccomp.RET.KILL_PROCESS },
        .{ .code = load, .k = @offsetOf(seccomp.data, "nr") },
        // Linux 6.12.121 fs/namei.c do_mknodat. mkfifo uses mknodat,
        // whose third argument is the mode. Never allow device nodes.
        .{ .code = equal, .k = @backingInt(Sys.mknodat), .jf = 5 },
        .{ .code = load, .k = @offsetOf(seccomp.data, "arg2") },
        .{ .code = bpf.ALU | bpf.AND, .k = linux.S.IFMT },
        .{ .code = equal, .k = linux.S.IFIFO, .jt = 1 },
        .{ .code = bpf.RET, .k = deny },
        .{ .code = bpf.RET, .k = seccomp.RET.ALLOW },
        // Linux 6.12.121 kernel/sched/syscalls.c sched_setaffinity.
        // PID zero selects the calling thread, including in shared PID namespaces.
        .{ .code = equal, .k = @backingInt(Sys.sched_setaffinity), .jf = 4 },
        .{ .code = load, .k = @offsetOf(seccomp.data, "arg0") },
        .{ .code = equal, .k = 0, .jt = 1 },
        .{ .code = bpf.RET, .k = deny },
        .{ .code = bpf.RET, .k = seccomp.RET.ALLOW },
        // Let libc fall back to clone. BPF cannot inspect clone3's pointer.
        .{ .code = equal, .k = @backingInt(Sys.clone3), .jf = 1 },
        .{ .code = bpf.RET, .k = unavailable },
        .{ .code = equal, .k = @backingInt(Sys.clone), .jf = 4 },
        .{ .code = load, .k = @offsetOf(seccomp.data, "arg0") },
        .{ .code = bits, .k = forbidden, .jf = 1 },
        .{ .code = bpf.RET, .k = deny },
        .{ .code = bpf.RET, .k = seccomp.RET.ALLOW },
    };
    const checks = syscallChecks();
    break :blk prefix ++ checks ++ [_]Instruction{
        .{ .code = bpf.RET, .k = deny },
        .{ .code = bpf.RET, .k = seccomp.RET.ALLOW },
    };
};

const admin_filter = filter[0..4].* ++ protect_routes ++ filter[4..].*;
const nice_filter = filter[0..4].* ++ self_nice ++ filter[4..].*;
const both_filter = filter[0..4].* ++ protect_routes ++ self_nice ++ filter[4..].*;

// Linux 6.12.121 security/commoncap.c cap_convert_nscap. Permit libcap
// file operations only under the private image startup policy. All execs
// retain no_new_privs and the kernel checks the caller's current caps.
const file_caps = [_]Instruction{
    .{ .code = equal, .k = @backingInt(Sys.setxattr), .jt = 1 },
    .{ .code = equal, .k = @backingInt(Sys.fsetxattr), .jf = 1 },
    .{ .code = bpf.RET, .k = seccomp.RET.ALLOW },
};

fn withFileCaps(comptime base: []const Instruction) []const Instruction {
    return comptime &(base[0..4].* ++ file_caps ++ base[4..base.len].*);
}

fn programFor(mask: u32) []const Instruction {
    const admin = mask & (1 << linux.CAP.NET_ADMIN) != 0;
    const nice = mask & (1 << linux.CAP.SYS_NICE) != 0;
    if (mask & (1 << linux.CAP.SETFCAP) != 0) {
        if (admin) return if (nice) withFileCaps(&both_filter) else withFileCaps(&admin_filter);
        return if (nice) withFileCaps(&nice_filter) else withFileCaps(&filter);
    }
    if (admin) return if (nice) &both_filter else &admin_filter;
    return if (nice) &nice_filter else &filter;
}

// Linux 6.12.121 include/uapi/linux/{capability,prctl}.h, version 3.
// The ABI's pid is a signed 32-bit value, even on a 64-bit guest.
pub const Header = extern struct { version: u32 = 0x20080522, pid: i32 = 0 };
pub const Caps = [2]linux.cap_user_data_t;

comptime {
    std.debug.assert(@sizeOf(Header) == 8 and @sizeOf(Caps) == 24);
    std.debug.assert(@sizeOf(Instruction) == 8 and @offsetOf(Instruction, "k") == 4);
    std.debug.assert(@sizeOf(Program) == 16 and @offsetOf(Program, "filter") == 8);
    std.debug.assert(@sizeOf(seccomp.data) == 64 and @offsetOf(seccomp.data, "arg0") == 16);
    std.debug.assert(arch == 0xc00000b7 and @backingInt(Sys.clone) == 220);
    std.debug.assert(boundaries.len > 0 and boundaries.len <= std.math.maxInt(u8));
}

// Linux 6.12.121 include/uapi/linux/capability.h. Image init can prepare
// private data, supervise its children and drop to a service account.
// Linux 6.12.121 security/commoncap.c cap_capset and cap_task_prctl.
// setpriv needs SETPCAP for PR_CAPBSET_DROP. The kernel still enforces
// the launcher-installed ceiling for inheritable and permitted sets.
pub const init_caps: u32 = (1 << linux.CAP.CHOWN) | (1 << linux.CAP.DAC_OVERRIDE) |
    (1 << linux.CAP.FOWNER) | (1 << linux.CAP.SETGID) | (1 << linux.CAP.SETUID) | (1 << linux.CAP.KILL) | (1 << linux.CAP.SETPCAP) | (1 << linux.CAP.SETFCAP);

const InitStorage = @import("../container/mount.zig").InitStorage;

fn startupCaps(storage: InitStorage) !u32 {
    return switch (storage) {
        .private => init_caps,
        // Keep file capability writes and their seccomp exceptions guest-local.
        .live => init_caps & ~@as(u32, 1 << linux.CAP.SETFCAP),
        .denied => error.RootIdentity,
    };
}

pub const IdentityMode = enum { inherit, override, privileged_override };

const CapabilitySets = struct { mask: u32, ambient: u32 };

fn capabilitySets(
    ids: @import("../container/identity.zig").Ids,
    mode: IdentityMode,
    image_init: bool,
    requested: u32,
    dropped: u32,
    storage: InitStorage,
) !CapabilitySets {
    const exec_override = mode != .inherit;
    if (!exec_override and !image_init and ids.uid == 0) return error.RootIdentity;
    const supported = @import("../container/capabilities.zig").supported;
    if (requested & (~supported | dropped) != 0) return error.InvalidCapabilities;
    if (mode == .privileged_override) std.debug.assert(requested == supported);
    const additions = if (mode == .override) 0 else requested;
    const mask = if (image_init and !exec_override and ids.uid == 0)
        ((try startupCaps(storage)) & ~dropped) | additions
    else
        additions;
    return .{ .mask = mask, .ambient = if (ids.uid != 0) additions else 0 };
}

pub fn restrict(
    ids: @import("../container/identity.zig").Ids,
    mode: IdentityMode,
    image_init: bool,
    requested: u32,
    dropped: u32,
    storage: InitStorage,
) !void {
    const sets = try capabilitySets(ids, mode, image_init, requested, dropped, storage);
    const mask = sets.mask;
    const ambient = sets.ambient;
    // Linux 6.12.121 fs/file.c sysctl_nr_open defaults to 1 << 20.
    // Set the workload limits before dropping CAP_SYS_RESOURCE. This
    // changes neither the supervisor's poll budget nor the macOS limits.
    const files: linux.rlimit = .{ .cur = 1 << 20, .max = 1 << 20 };
    if (linux.setrlimit(.NOFILE, &files) != 0) return error.WorkloadDescriptorLimit;
    const pr = linux.PR;
    // Drop the bounding set while CAP_SETPCAP is still effective. Refuse a
    // kernel with additional capabilities until its ABI has been reviewed.
    const last = linux.CAP.LAST_CAP;
    const probe = linux.prctl(@backingInt(pr.CAPBSET_READ), last + 1, 0, 0, 0);
    if (linux.errno(probe) != .INVAL) return error.CapabilityRange;
    for (0..last + 1) |cap| {
        if (cap < 32 and mask & (@as(u32, 1) << @intCast(cap)) != 0) continue;
        if (linux.prctl(@backingInt(pr.CAPBSET_DROP), cap, 0, 0, 0) != 0) {
            return error.BoundingSet;
        }
    }
    if (linux.prctl(@backingInt(pr.CAP_AMBIENT), pr.CAP_AMBIENT_CLEAR_ALL, 0, 0, 0) != 0) {
        return error.AmbientSet;
    }
    // Wick's default unprivileged UID needs the explicit additions across
    // execve. Keep only those bits, never the image-init set, in ambient.
    if (ambient != 0 and linux.prctl(@backingInt(pr.SET_KEEPCAPS), 1, 0, 0, 0) != 0) return error.KeepCapabilities;
    // Linux 6.12.121 kernel/groups.c setgroups replaces inherited groups.
    if (ids.supplementary.count > ids.supplementary.entries.len) return error.InvalidGroups;
    const groups = ids.supplementary.entries[0..ids.supplementary.count];
    for (groups) |gid| if (gid == 0 or gid == std.math.maxInt(u32)) return error.InvalidGroups;
    if (linux.setgroups(groups.len, groups.ptr) != 0 or linux.setgid(ids.gid) != 0 or linux.setuid(ids.uid) != 0) {
        return error.DropPrivileges;
    }
    if (ambient != 0 and linux.prctl(@backingInt(pr.SET_KEEPCAPS), 0, 0, 0, 0) != 0) return error.KeepCapabilities;
    const header = Header{};
    var caps = std.mem.zeroes(Caps);
    caps[0].effective = mask;
    caps[0].permitted = mask;
    caps[0].inheritable = ambient;
    if (linux.syscall2(.capset, @intFromPtr(&header), @intFromPtr(&caps)) != 0) {
        return error.ClearCapabilities;
    }
    var bits_left = ambient;
    while (bits_left != 0) : (bits_left &= bits_left - 1) {
        if (linux.prctl(@backingInt(pr.CAP_AMBIENT), pr.CAP_AMBIENT_RAISE, @ctz(bits_left), 0, 0) != 0) return error.AmbientSet;
    }
    if (linux.prctl(@backingInt(pr.SET_NO_NEW_PRIVS), 1, 0, 0, 0) != 0) {
        return error.NoNewPrivileges;
    }
    if (mask & (1 << linux.CAP.NET_ADMIN) != 0)
        try @import("../network/bridge.zig").requireRouteGuard();
    const code = programFor(mask);
    const program = Program{ .len = @intCast(code.len), .filter = code.ptr };
    if (linux.seccomp(seccomp.SET_MODE_FILTER, 0, &program) != 0) return error.Seccomp;
}

// Evaluate the emitted bytecode without a guest. Use fixed UAPI offsets to
// catch bad field selection and conditional offsets in the generated filter.
fn evaluate(machine: u32, number: u32, flags: u32) !u32 {
    return evaluateArgs(&filter, machine, number, .{ flags, 0, flags });
}
fn evaluateArgs(code: []const Instruction, machine: u32, number: u32, args: [3]u32) !u32 {
    var accumulator: u32 = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const inst = code[pc];
        pc += 1;
        switch (inst.code) {
            load => accumulator = switch (inst.k) {
                0 => number,
                4 => machine,
                16 => args[0],
                24 => args[1],
                32 => args[2],
                else => return error.InvalidLoad,
            },
            bpf.ALU | bpf.AND => accumulator &= inst.k,
            at_least => pc += if (accumulator >= inst.k) inst.jt else inst.jf,
            equal => pc += if (accumulator == inst.k) inst.jt else inst.jf,
            bits => pc += if (accumulator & inst.k != 0) inst.jt else inst.jf,
            bpf.RET => return inst.k,
            else => return error.InvalidOpcode,
        }
    }
    return error.InvalidJump;
}

test "arm64 filter checks the ABI first and denies unknown calls" {
    const t = std.testing;
    try t.expectEqual(seccomp.RET.KILL_PROCESS, try evaluate(0x40000028, 63, 0));
    try t.expectEqual(deny, try evaluate(arch, 0xffffffff, 0));
    for (allowed) |call| {
        try t.expectEqual(seccomp.RET.ALLOW, try evaluate(arch, @intCast(@backingInt(call)), 0));
    }
    const blocked = [_]Sys{
        .mount,
        .ptrace,
        .setns,
        .unshare,
        .bpf,
        .seccomp,
        .io_uring_setup,
        .io_uring_enter,
        .io_uring_register,
    };
    for (blocked) |call| {
        try t.expectEqual(deny, try evaluate(arch, @intCast(@backingInt(call)), 0));
    }
}

test "mknodat permits FIFOs but denies devices" {
    const nr = @backingInt(Sys.mknodat);
    try std.testing.expectEqual(seccomp.RET.ALLOW, try evaluate(arch, nr, linux.S.IFIFO | 0o600));
    for ([_]u32{ linux.S.IFCHR, linux.S.IFBLK, linux.S.IFREG, 0 }) |kind|
        try std.testing.expectEqual(deny, try evaluate(arch, nr, kind | 0o666));
}

test "native AIO can create, use and release a context" {
    const calls = [_]Sys{ .io_setup, .io_submit, .io_getevents, .io_pgetevents, .io_cancel, .io_destroy };
    for (calls) |call| {
        const decision = try evaluate(arch, @intCast(@backingInt(call)), 0);
        try std.testing.expectEqual(seccomp.RET.ALLOW, decision);
    }
}

test "clone permits ordinary forks and threads but rejects namespace creation" {
    const t = std.testing;
    try t.expectEqual(unavailable, try evaluate(arch, 435, 0));
    try t.expectEqual(seccomp.RET.ALLOW, try evaluate(arch, 220, 17));
    const thread = clone.VM | clone.SIGHAND | clone.THREAD | clone.SETTLS;
    try t.expectEqual(seccomp.RET.ALLOW, try evaluate(arch, 220, thread));
    try t.expectEqual(deny, try evaluate(arch, 220, clone.PARENT | 17));
    const namespaces = [_]u32{
        clone.NEWNS,  clone.NEWUTS, clone.NEWIPC,    clone.NEWUSER,
        clone.NEWPID, clone.NEWNET, clone.NEWCGROUP, clone.NEWTIME,
    };
    for (namespaces) |flag| try t.expectEqual(deny, try evaluate(arch, 220, flag | 17));
}

test "CoreCLR can set affinity only on the calling thread" {
    const call = @backingInt(Sys.sched_setaffinity);
    try std.testing.expectEqual(seccomp.RET.ALLOW, try evaluate(arch, call, 0));
    for ([_]u32{ 1, 42, 0xffffffff }) |pid| try std.testing.expectEqual(deny, try evaluate(arch, call, pid));
}

test "image init can drop capabilities without namespace privileges" {
    const t = std.testing;
    for ([_]Sys{ .shmget, .shmat, .shmdt, .shmctl, .semget, .semctl, .semop, .semtimedop, .setuid, .setgid, .setgroups, .capset, .sync_file_range }) |call| {
        try t.expectEqual(seccomp.RET.ALLOW, try evaluate(arch, @intCast(@backingInt(call)), 0));
    }
    for ([_]Sys{ .setns, .unshare, .mount, .ptrace }) |call| {
        try t.expectEqual(deny, try evaluate(arch, @intCast(@backingInt(call)), 0));
    }
    try t.expectEqual(0x800001eb, try startupCaps(.private));
    try t.expectEqual(0x1eb, try startupCaps(.live));
    try t.expectError(error.RootIdentity, startupCaps(.denied));
    for ([_]Sys{ .setxattr, .fsetxattr }) |call| {
        try t.expectEqual(deny, try evaluate(arch, @intCast(@backingInt(call)), 0));
        try t.expectEqual(seccomp.RET.ALLOW, try evaluateArgs(programFor(init_caps), arch, @intCast(@backingInt(call)), @splat(0)));
    }
}

// Elevation preserves the selected identity and the reviewed capability ceiling.
test "privileged exec retains reviewed capabilities across identity overrides" {
    const t = std.testing;
    const supported = @import("../container/capabilities.zig").supported;
    const user = @import("../container/identity.zig").Ids{ .uid = 123, .gid = 456 };
    const root = @import("../container/identity.zig").Ids{ .uid = 0, .gid = 0 };
    const elevated_user = CapabilitySets{ .mask = supported, .ambient = supported };
    const elevated_root = CapabilitySets{ .mask = supported, .ambient = 0 };
    const removed = @as(u32, 1) << linux.CAP.CHOWN;
    const reduced = try capabilitySets(root, .inherit, true, 0, removed, .private);
    try t.expectEqual(init_caps & ~removed, reduced.mask);
    try t.expectError(error.InvalidCapabilities, capabilitySets(user, .inherit, false, supported, supported, .private));
    const no_caps = CapabilitySets{ .mask = 0, .ambient = 0 };
    try t.expectEqual(elevated_user, try capabilitySets(user, .inherit, false, supported, 0, .private));
    try t.expectEqual(elevated_user, try capabilitySets(user, .privileged_override, false, supported, 0, .private));
    try t.expectEqual(elevated_root, try capabilitySets(root, .privileged_override, false, supported, 0, .private));
    try t.expectEqual(no_caps, try capabilitySets(user, .override, false, supported, 0, .private));
    try t.expectEqual(no_caps, try capabilitySets(root, .override, false, supported, 0, .private));
    try t.expectError(error.InvalidCapabilities, capabilitySets(
        user,
        .privileged_override,
        false,
        supported | 1,
        0,
        .private,
    ));
}

test "capability filters preserve routes, shared clock and self-only nice" {
    const t = std.testing;
    const code = programFor(init_caps | @import("../container/capabilities.zig").supported);
    for ([_]Sys{ .adjtimex, .clock_adjtime, .clock_settime, .settimeofday, .sched_setscheduler }) |call|
        try t.expectEqual(deny, try evaluateArgs(code, arch, @intCast(@backingInt(call)), @splat(0)));
    try t.expectEqual(seccomp.RET.ALLOW, try evaluateArgs(code, arch, @backingInt(Sys.socket), .{ linux.AF.NETLINK, 0, linux.NETLINK.ROUTE }));
    try t.expectEqual(seccomp.RET.ALLOW, try evaluateArgs(code, arch, @backingInt(Sys.socket), .{ linux.AF.INET, 0, 0 }));
    for ([_]u32{ linux.SIOCADDRT, linux.SIOCDELRT }) |op| try t.expectEqual(deny, try evaluateArgs(code, arch, @backingInt(Sys.ioctl), .{ 0, op, 0 }));
    try t.expectEqual(seccomp.RET.ALLOW, try evaluateArgs(code, arch, @backingInt(Sys.setpriority), @splat(0)));
    try t.expectEqual(deny, try evaluateArgs(code, arch, @backingInt(Sys.setpriority), .{ 0, 1, 0 }));
    try t.expectEqual(deny, try evaluateArgs(code, arch, @backingInt(Sys.setpriority), .{ 1, 0, 0 }));
    try t.expectEqual(deny, try evaluate(arch, @backingInt(Sys.setpriority), 0));
}

// Reconstruct the previous linear suffix independently of the boundary
// generator. Compare all policy variants, including calls between ranges.
test "syscall search preserves the linear filter for every capability variant" {
    const t = std.testing;
    const admin = @as(u32, 1) << linux.CAP.NET_ADMIN;
    const nice = @as(u32, 1) << linux.CAP.SYS_NICE;
    const files = @as(u32, 1) << linux.CAP.SETFCAP;
    const masks = [_]u32{
        0,     admin,         nice,         admin | nice,
        files, files | admin, files | nice, files | admin | nice,
    };
    const inputs = [_][3]u32{
        @splat(0),
        .{ clone.NEWNS, linux.SIOCADDRT, linux.S.IFCHR },
        .{ 17, linux.SIOCDELRT, linux.S.IFIFO | 0o600 },
    };
    for (masks) |mask| {
        const code = programFor(mask);
        const prefix = code.len - boundaries.len - 2;
        // SAFETY: Only the initialized prefix, comparisons and two returns are evaluated.
        var linear: [both_filter.len + file_caps.len + allowed.len]Instruction = undefined;
        @memcpy(linear[0..prefix], code[0..prefix]);
        for (allowed, 0..) |call, i| {
            linear[prefix + i] = .{
                .code = equal,
                .k = @intCast(@backingInt(call)),
                .jt = @intCast(allowed.len - i),
            };
        }
        const end = prefix + allowed.len;
        linear[end] = .{ .code = bpf.RET, .k = deny };
        linear[end + 1] = .{ .code = bpf.RET, .k = seccomp.RET.ALLOW };
        for (0..@max(512, decisions.len)) |i| {
            const nr: u32 = @intCast(i);
            for (inputs) |args| {
                const expected = try evaluateArgs(linear[0 .. end + 2], arch, nr, args);
                try t.expectEqual(expected, try evaluateArgs(code, arch, nr, args));
            }
        }
        for ([_]u32{ 0x7fffffff, 0x80000000, 0xffffffff }) |nr| {
            try t.expectEqual(deny, try evaluateArgs(code, arch, nr, @splat(0)));
        }
    }
}
