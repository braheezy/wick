pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const expected: usize = if (cache_enabled) 4 else if (@import("options").host_fs) 3 else 2;
    var trial = Trial{};
    if (net_enabled and args.len == expected + 1) {
        const Mode = enum {
            loopback,
            @"guest-tcp",
            @"host-pair",
            @"host-tcp",
            @"window-pair",
            @"window-baseline",
            @"window-tcp",
            @"window-loss",
        };
        const mode = std.meta.stringToEnum(Mode, args[expected]) orelse return error.UnknownTrial;
        trial.loopback = mode == .loopback or mode == .@"guest-tcp";
        trial.baseline = mode == .@"window-baseline";
        if (trial.baseline and !balloon_enabled) return error.BalloonRequired;
        trial.loss = mode == .@"window-loss";
        trial.windowed = trial.baseline or trial.loss or mode == .@"window-pair" or mode == .@"window-tcp";
        trial.unix = trial.baseline or trial.loss or mode == .@"host-pair" or mode == .@"window-pair";
        trial.http = mode != .loopback;
    } else if (@import("options").tree and args.len == expected + 2) {
        trial.spin = try std.fmt.parseInt(u12, args[expected], 10);
        trial.trace = try std.fmt.parseInt(u1, args[expected + 1], 10) == 1;
    } else if (args.len != expected) {
        std.log.err("usage: zig build linux-smoke -- /path/to/ARM64/Image", .{});
        return error.ExpectedLinuxImagePath;
    }

    if (!cache_enabled and fs_enabled and block_enabled) return error.ConflictingProbeModes;
    if (!cache_enabled and wick_enabled and block_enabled) return error.ConflictingProbeModes;
    const image = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        args[expected - 1],
        gpa,
        .limited(dtb_offset),
    );
    const layout = try linux_image.layout(image, dtb_offset);
    const root: ?*Export = if (@import("options").host_fs) try gpa.create(Export) else null;
    if (root) |dir| {
        dir.* = .{};
        if (@import("options").tree_attrs) dir.attr_ns = std.time.ns_per_ms;
        if (@import("options").tree_entries) dir.entry_ns = std.time.ns_per_ms;
        dir.refresh = @import("options").tree_refresh;
        dir.reuse = @import("options").tree_reuse;
        dir.plus = @import("options").tree_plus;
        if (@import("options").tree_profile) {
            const profile = try gpa.create(Export.Profile);
            profile.* = .{ .io = init.io };
            dir.profile = profile;
        }
        try dir.open(args[1]);
        trial.source = args[1];
    }
    defer if (root) |dir| dir.deinit();
    if (!block_enabled) {
        try bootOnce(init.io, image, layout.offset, &.{}, 0, root, trial);
        if (@import("options").tree and !@import("options").tree_watch and !wick_enabled) {
            root.?.report(treeVisits());
        }
        return;
    }

    // Unlink immediately so even a timeout cannot leave a disk behind.
    var path = "/tmp/wisp-block-XXXXXX".*;
    const fd = hvf.mkstemp(&path);
    if (fd < 0) return error.CreateDiskFailed;
    defer if (hvf.close(fd) != 0) std.log.err("disk close failed", .{});
    if (hvf.unlink(&path) != 0) return error.UnlinkDiskFailed;
    const size = if (cache_enabled) 16 * 1024 * 1024 else 4 * 1024 * 1024;
    if (hvf.ftruncate(fd, size) != 0) return error.ResizeDiskFailed;
    for (0..2) |iteration| {
        const flags = hvf.PROT_READ | hvf.PROT_WRITE;
        const mapped = hvf.mmap(null, size, flags, hvf.MAP_SHARED, fd, 0);
        if (mapped == hvf.MAP_FAILED) return error.MapDiskFailed;
        const bytes: [*]u8 = @ptrCast(mapped orelse return error.NullDiskMapping);
        const disk = bytes[0..size];
        if (cache_enabled and iteration == 0) {
            loadSeed(init.io, args[2], disk) catch |err| {
                if (hvf.munmap(mapped, size) != 0) return error.UnmapDiskFailed;
                return err;
            };
        }
        const result = bootOnce(init.io, image, layout.offset, disk, iteration, root, trial);
        if (hvf.munmap(mapped, size) != 0) return error.UnmapDiskFailed;
        try result;
    }
}

// The seed is never mapped writable. Copy directly into the disposable
// mapping once, then remap the same disk for the clean restart.
fn loadSeed(io: std.Io, path: []const u8, disk: []u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    if (try file.length(io) != disk.len) return error.InvalidSeedSize;
    if (try file.readPositionalAll(io, disk, 0) != disk.len) return error.ShortSeed;
}

fn treeVisits() u64 {
    return @import("tree").visits * (if (@import("options").tree_parallel) 2 else 1);
}

fn syncDisk(disk: []u8) !void {
    if (hvf.msync(disk.ptr, disk.len, hvf.MS_SYNC) != 0) return error.DiskFlushFailed;
}

const Trial = struct {
    loopback: bool = false,
    http: bool = false,
    unix: bool = false,
    windowed: bool = false,
    loss: bool = false,
    baseline: bool = false,
    source: ?[]const u8 = null,
    spin: u12 = @import("options").tree_spin,
    trace: bool = @import("options").tree_handoff,
};

fn bootOnce(
    io: std.Io,
    image: []const u8,
    offset: usize,
    disk: []u8,
    iteration: usize,
    root: ?*Export,
    trial: Trial,
) !void {
    var broker: Echo.Broker = undefined;
    const proxy = net_enabled and trial.http and !trial.loopback;
    if (proxy) try broker.start(io, trial.unix);
    defer if (proxy) broker.shutdown();
    const ram = try allocateRam();
    @memcpy(ram[offset..][0..image.len], image);
    @memcpy(ram[dtb_offset..][0..dtb.len], dtb);
    @memcpy(ram[initrd_offset..][0..initramfs.len], initramfs);

    // A host-side alarm also bounds a vCPU run that never returns to the exit loop.
    _ = hvf.alarm(if (wick_enabled) 120 else 30);
    defer _ = hvf.alarm(0);

    var device = Block.init(.{ .ram = ram, .base = ram_base, .disk = disk });
    if (block_enabled) device.sync = syncDisk;
    var peer = Echo.Peer{
        .windowed = trial.windowed,
        .broker = if (proxy) &broker else null,
        .loss = if (trial.loss) .request else .off,
    };
    var devices = Devices{
        .net = Net.init(ram, ram_base, Echo.mac, .{
            .context = &peer,
            .exchange = Echo.Peer.exchange,
            .next = if (trial.windowed) Echo.Peer.next else null,
            .reset = Echo.Peer.reset,
        }),
        .trial = trial,
        .fs = Fs.init(ram, ram_base),
        .block = &device,
        .control = Control.init(ram, ram_base, if (iteration == 0) '1' else '2'),
    };
    defer devices.net.disconnect();
    if (balloon_enabled) {
        devices.reclaim.device = @import("wisp").balloon.Device.init(ram, ram_base, &devices.reclaim.masks);
    }
    if (root) |dir| devices.fs.backend = dir.backend();
    var server: @import("wick") = undefined;
    if (wick_enabled) {
        server.open(@import("options").replay) catch |failure| {
            try releaseRam(ram);
            return failure;
        };
        server.source = trial.source;
        server.fail_start = @import("options").fail_start and iteration == 0;
        server.cache = cache_enabled;
        server.network = net_enabled;
        if (balloon_enabled) server.memory = .ready;
        server.http = trial.http;
        server.windowed = trial.windowed;
        if (proxy) peer.authorized = &server.connected;
        server.loopback = trial.loopback;
        server.restarted = iteration != 0;
        server.edit = cache_enabled and @import("options").tree_watch;
        devices.control.handler = .{ .context = &server, .exchange = @import("wick").exchange };
    }
    defer if (wick_enabled) server.deinit();
    const setup_started = std.Io.Clock.awake.now(io);
    check("hv_vm_create", hvf.hv_vm_create(null)) catch |failure| {
        try releaseRam(ram);
        return failure;
    };
    const result = boot(io, ram, ram_base + offset, setup_started, &devices);
    // A failed destroy leaves the memory mapped until this process exits.
    try check("hv_vm_destroy", hvf.hv_vm_destroy());
    try releaseRam(ram);
    const verified = try result;
    if (net_enabled) {
        const net = &devices.net;
        std.log.info("net udp={d} tx={d} rx={d} drops={d} kicks={d} copied={d} irq={d} ipv6={d}", .{
            peer.replies, net.sent, net.received, net.dropped, net.kicks, net.copied, net.assertions, peer.ipv6,
        });
        const expected: usize = if (trial.loopback) 0 else Echo.rounds;
        if (proxy) {
            const delivered = if (trial.windowed) broker.cursor else broker.consumed.load(.acquire);
            if (trial.loss and peer.loss != .done) return error.MissingLossInjection;
            if (delivered != Echo.chunks) return error.IncompleteArtifact;
        } else if (peer.replies != expected) return error.UnexpectedNetworkTraffic;
    }
    if (cache_enabled) {
        if (!verified or device.flush_count == 0) return error.CacheNotFlushed;
        std.log.info("cache boot={d} flushes={d}", .{ iteration + 1, device.flush_count });
    } else if (verified != (iteration == 1)) return error.UnexpectedDiskContents;
    if (block_enabled and iteration == 0 and device.flush_count == 0) return error.MissingFlush;
    std.log.info("guest powered off and VM resources released", .{});
}

const Export = @import("Export.zig");
const FsWorker = @import("wisp").FsWorker;
const Fs = @import("wisp").fs.Device;
const fs_enabled = @import("options").fs;
const wick_enabled = @import("options").wick;
const cache_enabled = @import("options").cache;
const block_enabled = @import("options").block;
const Control = @import("wisp").control.Device;
const Echo = @import("wick").echo;
const Net = @import("wisp").net.Device;
comptime {
    std.debug.assert(Echo.window <= @import("wisp").net.burst_max);
}
const net_enabled = @import("options").network;
const balloon_enabled = @import("options").balloon;
const Devices = struct {
    reclaim: if (balloon_enabled) @import("Reclaim.zig") else void = if (balloon_enabled) .{} else {},
    net: Net,
    trial: Trial,
    fs: Fs,
    block: *Block,
    control: Control,
};
const Worker = @import("wisp").BlockWorker;
const Block = @import("wisp").block.Device;
const std = @import("std");
const hvf = @import("hvf");
const linux_image = @import("wisp").linux_image;

const ram_base = 0x4000_0000;
const ram_size_bytes = 256 * 1024 * 1024;
const dtb_offset = 252 * 1024 * 1024;
const initrd_offset = 254 * 1024 * 1024;
const gic_distributor_base = 0x0800_0000;
const gic_redistributor_base = 0x080a_0000;
const uart_base = 0x0900_0000;
const dtb = @embedFile("dtb");
const initramfs = @embedFile("initramfs");

comptime {
    std.debug.assert(dtb.len <= initrd_offset - dtb_offset);
    if (balloon_enabled) std.debug.assert(ram_size_bytes == @import("Reclaim.zig").ram_bytes);
    std.debug.assert(initramfs.len <= ram_size_bytes - initrd_offset);
    std.debug.assert(dtb_offset % 8 == 0);
}

fn allocateRam() ![]u8 {
    // Anonymous pages start zeroed without eagerly touching the full guest address space.
    const mapped = hvf.mmap(
        null,
        ram_size_bytes,
        hvf.PROT_READ | hvf.PROT_WRITE,
        hvf.MAP_PRIVATE | hvf.MAP_ANON,
        -1,
        0,
    );
    if (mapped == hvf.MAP_FAILED) return error.HostRamAllocationFailed;
    const bytes: [*]u8 = @ptrCast(mapped orelse return error.NullHostMapping);
    return bytes[0..ram_size_bytes];
}

fn releaseRam(ram: []u8) !void {
    if (hvf.munmap(ram.ptr, ram.len) != 0) return error.HostRamReleaseFailed;
}

fn boot(io: std.Io, ram: []u8, entry: u64, started: std.Io.Timestamp, devices: *Devices) !bool {
    const permissions = hvf.HV_MEMORY_READ | hvf.HV_MEMORY_WRITE | hvf.HV_MEMORY_EXEC;
    try check("hv_vm_map", hvf.hv_vm_map(ram.ptr, ram_base, ram.len, permissions));
    const result = bootMapped(io, entry, started, devices);
    try check("hv_vm_unmap", hvf.hv_vm_unmap(ram_base, ram.len));
    return result;
}

fn bootMapped(io: std.Io, entry: u64, started: std.Io.Timestamp, devices: *Devices) !bool {
    const gic = hvf.hv_gic_config_create() orelse return error.GicConfigurationFailed;
    defer hvf.os_release(gic);
    try check("GIC distributor", hvf.hv_gic_config_set_distributor_base(gic, gic_distributor_base));
    try check(
        "GIC redistributor",
        hvf.hv_gic_config_set_redistributor_base(gic, gic_redistributor_base),
    );
    try check("hv_gic_create", hvf.hv_gic_create(gic));

    var vcpu: hvf.hv_vcpu_t = 0;
    var exit_info: [*c]hvf.hv_vcpu_exit_t = null;
    try check("hv_vcpu_create", hvf.hv_vcpu_create(&vcpu, &exit_info, null));
    const result = runWithWorker(io, vcpu, exit_info, entry, started, devices);
    try check("hv_vcpu_destroy", hvf.hv_vcpu_destroy(vcpu));
    return result;
}

fn wakeVcpu(id: u64) void {
    // macOS SDK 27.2 hv_vcpu.h guarantees a pending exit even between hv_vcpu_run calls.
    var target: hvf.hv_vcpu_t = id;
    check("hv_vcpus_exit", hvf.hv_vcpus_exit(&target, 1)) catch |failure| {
        std.log.err("worker wake failed: {s}", .{@errorName(failure)});
    };
}

fn runWithWorker(
    io: std.Io,
    vcpu: hvf.hv_vcpu_t,
    exit_info: [*c]hvf.hv_vcpu_exit_t,
    entry: u64,
    started: std.Io.Timestamp,
    devices: *Devices,
) !bool {
    const allocator = std.heap.page_allocator;
    const size = if (block_enabled) devices.block.disk.len + 17 else 0;
    const staging = try allocator.alloc(u8, size);
    defer allocator.free(staging);
    var worker = Worker{
        .io = io,
        .device = devices.block,
        .wake = wakeVcpu,
        .wake_id = vcpu,
        .staging = staging,
    };
    if (block_enabled) try worker.start();
    var handoff = FsWorker.Handoff{};
    var fs_worker = FsWorker{
        .handoff = if (devices.trial.trace) &handoff else null,
        .spin_limit = devices.trial.spin,
        .io = io,
        .device = &devices.fs,
        .wake = wakeVcpu,
        .wake_id = vcpu,
    };
    if (fs_enabled) fs_worker.start() catch |err| {
        try worker.shutdown();
        return err;
    };
    const result = run(io, vcpu, exit_info, entry, started, devices, &worker, &fs_worker);
    const fs_result = fs_worker.shutdown();
    try worker.shutdown();
    try fs_result;
    if (devices.trial.trace) handoff.report();
    return result;
}

fn run(
    io: std.Io,
    vcpu: hvf.hv_vcpu_t,
    exit_info: [*c]hvf.hv_vcpu_exit_t,
    entry: u64,
    started: std.Io.Timestamp,
    devices: *Devices,
    worker: *Worker,
    fs_worker: *FsWorker,
) !bool {
    if (exit_info == null) return error.MissingVcpuExitInfo;
    // Register CPU 0's affinity with the in-kernel GIC before Linux probes its redistributor.
    try check("set MPIDR_EL1", hvf.hv_vcpu_set_sys_reg(vcpu, hvf.HV_SYS_REG_MPIDR_EL1, 1 << 31));
    // Linux ARM64 direct boot enters EL1h with DAIF masked and DTB in X0.
    try set(vcpu, hvf.HV_REG_CPSR, 0x3c5);
    try set(vcpu, hvf.HV_REG_PC, entry);
    try set(vcpu, hvf.HV_REG_X0, ram_base + dtb_offset);
    try set(vcpu, hvf.HV_REG_X1, 0);
    try set(vcpu, hvf.HV_REG_X2, 0);
    try set(vcpu, hvf.HV_REG_X3, 0);

    var console = Console{};
    const kernel_entry = std.Io.Clock.awake.now(io);
    std.log.info("VM setup: {d} ms", .{started.durationTo(kernel_entry).toMilliseconds()});
    // Large tree walks issue several MMIO exits per FUSE request. Scale only
    // the benchmark budget with its bounded visit count. Keep the host alarm.
    const timed_tree = @import("options").tree and !@import("options").tree_watch;
    const exit_count_max = if (timed_tree) @max(1_000_000, 32 * treeVisits()) else 1_000_000;
    for (0..exit_count_max) |exit_index| {
        if (fs_worker.busy) {
            const previous = devices.fs.transport.interruptAsserted();
            try fs_worker.poll();
            const level = devices.fs.transport.interruptAsserted();
            if (previous != level) try check("fs SPI", hvf.hv_gic_set_spi(36, level));
        }
        if (worker.busy) {
            const previous = devices.block.transport.interruptAsserted();
            try worker.poll();
            const level = devices.block.transport.interruptAsserted();
            if (previous != level) try check("block SPI", hvf.hv_gic_set_spi(34, level));
        }
        if (balloon_enabled) try devices.reclaim.update(io, devices, worker.busy or fs_worker.busy);
        try check("hv_vcpu_run", hvf.hv_vcpu_run(vcpu));
        switch (exit_info.*.reason) {
            hvf.HV_EXIT_REASON_EXCEPTION => {},
            hvf.HV_EXIT_REASON_CANCELED => continue,
            else => {
                std.log.err("unexpected Linux vCPU exit reason {d}", .{exit_info.*.reason});
                return error.UnexpectedLinuxExit;
            },
        }

        const exception = exit_info.*.exception;
        const syndrome = exception.syndrome;
        const exception_class: u6 = @truncate(syndrome >> 26);
        switch (exception_class) {
            0x16 => if (try psci(vcpu)) {
                const ready_at = console.ready_at orelse return error.GuestPoweredOffBeforeReady;
                std.log.info("kernel entry to PID 1 ready: {d} ms", .{
                    kernel_entry.durationTo(ready_at).toMilliseconds(),
                });
                if (block_enabled and !cache_enabled) {
                    try devices.control.finish();
                    std.log.info("guest answered control request {c}", .{devices.control.id});
                }
                if (balloon_enabled and devices.reclaim.cycles != 2) return error.MissingCycles;
                if (wick_enabled) {
                    const server: *@import("wick") = @ptrCast(
                        @alignCast(devices.control.handler.?.context),
                    );
                    if (server.number != server.limit() or server.state != .empty) {
                        return error.GuestDisconnected;
                    }
                }
                if (fs_enabled) {
                    try fs_worker.shutdown();
                    if (!wick_enabled and !devices.fs.did_read) return error.MissingFixtureRead;
                    if (wick_enabled and (cache_enabled or !@import("options").replay or @import("options").fail_start)) {
                        std.log.info("Wick filesystem submissions={d}", .{fs_worker.submissions});
                    } else if (@import("options").tree_watch) {
                        std.log.info("VirtioFS live edits verified", .{});
                    } else if (@import("options").tree) {
                        std.log.info("tree vcpu_exits={d}/{d}", .{
                            exit_index + 1,
                            exit_count_max,
                        });
                        const visits = treeVisits();
                        const signals = fs_worker.submissions;
                        std.log.info("tree worker_signals={d} visits={d} " ++
                            "signals_per_file={d}.{d:0>2}", .{
                            signals, visits, signals / visits, signals * 100 / visits % 100,
                        });
                    } else {
                        std.log.info("VirtioFS fixture verified across two mounts", .{});
                    }
                }
                return console.verified;
            },
            0x24 => {
                const ipa = exception.physical_address;
                if (ipa >= 0x0a000000 and ipa < 0x0a000200) {
                    const offset: u32 = @intCast(ipa - 0x0a000000);
                    try deviceAccess(worker, vcpu, syndrome, offset, 34);
                } else if (ipa >= 0x0a001000 and ipa < 0x0a001200) {
                    const offset: u32 = @intCast(ipa - 0x0a001000);
                    try deviceAccess(&devices.control, vcpu, syndrome, offset, 35);
                } else if (ipa >= 0x0a002000 and ipa < 0x0a002200) {
                    const offset: u32 = @intCast(ipa - 0x0a002000);
                    try deviceAccess(fs_worker, vcpu, syndrome, offset, 36);
                } else if (ipa >= 0x0a003000 and ipa < 0x0a003200) {
                    try deviceAccess(&devices.net, vcpu, syndrome, @intCast(ipa - 0x0a003000), 37);
                } else if (ipa >= 0x0a004000 and ipa < 0x0a004200) {
                    const offset: u32 = @intCast(ipa - 0x0a004000);
                    if (balloon_enabled) {
                        try deviceAccess(&devices.reclaim.device, vcpu, syndrome, offset, 38);
                    } else {
                        try deviceAccess(&devices.net, vcpu, syndrome, offset, 38);
                    }
                } else {
                    try console.mmio(io, vcpu, syndrome, ipa);
                }
            },
            0x18 => try systemRegister(vcpu, syndrome),
            else => {
                std.log.err("unhandled Linux exception ESR=0x{x} PC=0x{x} IPA=0x{x}", .{
                    syndrome, try get(vcpu, hvf.HV_REG_PC), exception.physical_address,
                });
                return error.UnhandledLinuxException;
            },
        }
    }

    return error.LinuxExitBudgetExceeded;
}

fn systemRegister(vcpu: hvf.hv_vcpu_t, syndrome: u64) !void {
    // Linux clears OSLAR_EL1 and OSDLR_EL1. This VM exposes no guest debug resources.
    const iss = syndrome & 0x1ff_ffff;
    const register_encoding = iss & ~@as(u64, 0x3e0);
    if (register_encoding != 0x28_0400 and register_encoding != 0x28_0406) {
        std.log.err("unhandled system register access ESR=0x{x}", .{syndrome});
        return error.UnhandledSystemRegister;
    }
    try advancePc(vcpu);
}

// PSCI 0.2 function IDs and return values are defined by Arm DEN0022.
fn psci(vcpu: hvf.hv_vcpu_t) !bool {
    const call = try get(vcpu, hvf.HV_REG_X0);
    switch (call) {
        0x8400_0000 => try set(vcpu, hvf.HV_REG_X0, 2),
        0x8400_0008 => return true,
        else => try set(vcpu, hvf.HV_REG_X0, std.math.maxInt(u64)),
    }
    return false;
}

fn deviceAccess(
    device: anytype,
    vcpu: hvf.hv_vcpu_t,
    syndrome: u64,
    offset: u32,
    spi: u32,
) !void {
    if (syndrome & (1 << 24) == 0) return error.MissingDataAbortSyndrome;
    const enabled = switch (spi) {
        34 => block_enabled,
        35 => block_enabled or wick_enabled,
        36 => fs_enabled,
        37 => net_enabled,
        38 => balloon_enabled,
        else => unreachable,
    };
    const width = (syndrome >> 22) & 3;
    const byte_read = (spi == 36 or spi == 37) and offset >= 0x100 and width == 0 and syndrome & 64 == 0;
    if (!byte_read and (width != 2 or offset % 4 != 0)) return error.InvalidDeviceAccess;
    const backend = switch (@TypeOf(device)) {
        *Worker, *FsWorker => device.device,
        else => device,
    };
    const register: u5 = @truncate(syndrome >> 16);
    if (syndrome & (1 << 6) != 0) {
        const value: u32 = if (register == 31) 0 else @truncate(try get(vcpu, register));
        const asserted = backend.transport.interruptAsserted();
        if (enabled) {
            try device.write(@fromBackingInt(offset), value);
        }
        const level = backend.transport.interruptAsserted();
        if (level != asserted) try check("Virtio SPI", hvf.hv_gic_set_spi(spi, level));
    } else if (register != 31) {
        // A zero device ID marks an empty Virtio-MMIO slot for the boot-only probe.
        const value = if (!enabled and offset == 8) 0 else backend.read(offset);
        try set(vcpu, register, if (byte_read) value & 255 else value);
    }
    try advancePc(vcpu);
}

const Console = struct {
    verified: bool = false,
    registers: [8]u8 = @splat(0),
    line: [1024]u8 = undefined,
    line_len: usize = 0,
    ready_at: ?std.Io.Timestamp = null,

    fn mmio(self: *Console, io: std.Io, vcpu: hvf.hv_vcpu_t, syndrome: u64, ipa: u64) !void {
        // Arm ESR_ELx data abort ISS. The UART exposes eight byte-addressed registers.
        if (ipa < uart_base or ipa >= uart_base + self.registers.len) {
            std.log.err("unmapped guest access IPA=0x{x} ESR=0x{x}", .{ ipa, syndrome });
            return error.UnhandledGuestAddress;
        }
        if (syndrome & (1 << 24) == 0) return error.MissingDataAbortSyndrome;
        if ((syndrome >> 22) & 3 != 0) return error.UnsupportedUartAccessSize;
        const index: usize = @intCast(ipa - uart_base);
        const register: u5 = @truncate(syndrome >> 16);
        const dlab = self.registers[3] & 0x80 != 0;

        if (syndrome & (1 << 6) != 0) {
            const value: u8 = if (register == 31) 0 else @truncate(try get(vcpu, register));
            if (index == 0 and !dlab) {
                try self.transmit(io, value);
            } else {
                self.registers[index] = value;
            }
        } else if (register != 31) {
            const value: u8 = switch (index) {
                2 => 0xc1, // FIFO present with no interrupt pending.
                5 => 0x60, // Holding register and transmitter empty.
                6 => 0xb0, // CTS, DSR, and carrier detect.
                else => self.registers[index],
            };
            try set(vcpu, register, value);
        }

        try advancePc(vcpu);
    }

    fn transmit(self: *Console, io: std.Io, byte: u8) !void {
        self.line[self.line_len] = byte;
        self.line_len += 1;
        // Linux expands LF to CRLF. The final LF can miss the 16-byte UART
        // FIFO during poweroff, so recognize a complete marker at either boundary.
        if (byte == '\n' or byte == '\r' or self.line_len == self.line.len) {
            const line = self.line[0..self.line_len];
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r\n"), "WISP_PID1_READY")) {
                self.ready_at = std.Io.Clock.awake.now(io);
            }
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r\n"), "WISP_DISK_OK")) {
                if (!cache_enabled) self.ready_at = std.Io.Clock.awake.now(io);
                self.verified = true;
            }
            if (byte == '\r' and self.line_len < self.line.len) return;
            try std.Io.File.stdout().writeStreamingAll(io, line);
            self.line_len = 0;
        }
    }
};

fn advancePc(vcpu: hvf.hv_vcpu_t) !void {
    const pc = try get(vcpu, hvf.HV_REG_PC);
    try set(vcpu, hvf.HV_REG_PC, pc +% 4);
}

fn get(vcpu: hvf.hv_vcpu_t, register: hvf.hv_reg_t) !u64 {
    var value: u64 = 0;
    try check("hv_vcpu_get_reg", hvf.hv_vcpu_get_reg(vcpu, register, &value));
    return value;
}

fn set(vcpu: hvf.hv_vcpu_t, register: hvf.hv_reg_t, value: u64) !void {
    try check("hv_vcpu_set_reg", hvf.hv_vcpu_set_reg(vcpu, register, value));
}

fn check(operation: []const u8, status: hvf.hv_return_t) error{HypervisorCallFailed}!void {
    if (status == hvf.HV_SUCCESS) return;
    std.log.err("{s} failed with status {d}", .{ operation, status });
    return error.HypervisorCallFailed;
}
