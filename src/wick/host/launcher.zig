const Snapshot = @import("Snapshot.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    var args = try init.minimal.args.toSlice(gpa);
    const expected: usize = if (cache_enabled) 4 else if (@import("options").host_fs) 3 else 2;
    var trial = Trial{};
    var base: ?u64 = null;
    var automatic = false;
    var live_project = false;
    var batch: @import("wick").Workspace.SnapshotBatch = undefined;
    if (wick_enabled and !@import("options").replay and !cache_enabled and args.len > expected) {
        const last = args[args.len - 1];
        if (std.mem.startsWith(u8, last, "store=")) {
            const path = last["store=".len..];
            if (!std.fs.path.isAbsolute(path)) return error.ExpectedAbsoluteImageStore;
            trial.store = try std.Io.Dir.openDirAbsolute(init.io, path, .{ .follow_symlinks = false });
            args = args[0 .. args.len - 1];
        }
    }
    while (trial.store != null and args.len > expected) {
        const grant = args[args.len - 1];
        if (std.mem.cutPrefix(u8, grant, "monitor=")) |project| {
            if (trial.monitor != null or project.len == 0 or project.len > 63) return error.InvalidMonitorProject;
            trial.monitor = project;
        } else if (std.mem.cutPrefix(u8, grant, "pid-host=")) |project| {
            if (trial.host_pid != null or project.len == 0 or project.len > 63) return error.InvalidHostPidProject;
            if (!std.mem.eql(u8, project, "*")) {
                for (project, 0..) |ch, i| {
                    if (std.ascii.isLower(ch) or std.ascii.isDigit(ch)) continue;
                    if (i == 0 or (ch != '-' and ch != '_')) return error.InvalidHostPidProject;
                }
            }
            trial.host_pid = project;
        } else break;
        args = args[0 .. args.len - 1];
    }
    defer if (trial.store) |dir| dir.close(init.io);
    const store_lock: ?std.Io.File = if (wick_enabled and trial.store != null)
        try @import("wick").lockStore(init.io, trial.store.?)
    else
        null;
    defer if (store_lock) |lock| lock.close(init.io);
    if (trial.store != null and fs_enabled and args.len > expected) {
        const option = args[args.len - 1];
        const staged = std.mem.startsWith(u8, option, "project-rw-staged=");
        trial.delay_read = std.mem.startsWith(u8, option, "project-rw-delay=");
        trial.merge_reads = std.mem.startsWith(u8, option, "project-rw-merge=");
        trial.small_reads = std.mem.startsWith(u8, option, "project-rw-pages=");
        trial.parallel_reads = std.mem.startsWith(u8, option, "project-rw-parallel=");
        const writable = staged or trial.delay_read or trial.merge_reads or trial.small_reads or
            trial.parallel_reads or
            std.mem.startsWith(u8, option, "project-rw=") or
            std.mem.startsWith(u8, option, "project-rw-direct=");
        live_project = std.mem.startsWith(u8, option, "project-ro=") or
            std.mem.startsWith(u8, option, "project-rw=");
        if (std.mem.startsWith(u8, option, "project-cache-balanced-loss="))
            trial.generations = .balanced_loss;
        if (std.mem.startsWith(u8, option, "project-cache-managed=")) trial.generations = .managed;
        if (std.mem.startsWith(u8, option, "project-cache-generation=")) trial.generations = .normal;
        if (std.mem.startsWith(u8, option, "project-cache-delayed=")) trial.generations = .delayed;
        if (std.mem.startsWith(u8, option, "project-cache-loss=")) trial.generations = .loss;
        if (std.mem.startsWith(u8, option, "project-cache-unbounded="))
            trial.generations = .unbounded;
        if (std.mem.startsWith(u8, option, "project-cache-fence=")) trial.generations = .fence;
        if (std.mem.startsWith(u8, option, "project-cache-stalled=")) trial.generations = .stalled;
        if (std.mem.startsWith(u8, option, "project-cache-demand=")) trial.generations = .demand;
        if (std.mem.startsWith(u8, option, "project-cache-demand-loss="))
            trial.generations = .demand_loss;
        trial.auto_invalidate = trial.generations != null or
            std.mem.startsWith(u8, option, "project-cache-auto=");
        automatic = std.mem.startsWith(u8, option, "project-discover=");
        const publish = automatic or std.mem.startsWith(u8, option, "project-publish=");
        trial.advise = publish or std.mem.startsWith(u8, option, "project-snapshot=");
        trial.snapshot = trial.advise or std.mem.startsWith(u8, option, "project-snapshot-plain=");
        trial.place_reads = trial.snapshot or trial.auto_invalidate or
            std.mem.startsWith(u8, option, "project-cache-vector=");
        const cached = trial.place_reads or std.mem.startsWith(u8, option, "project-cache-probe=");
        const replica = std.mem.startsWith(u8, option, "workspace-ro=");
        const sync = std.mem.startsWith(u8, option, "workspace-rw=");
        if (cached or sync or replica or writable or live_project or
            std.mem.startsWith(u8, option, "project-direct="))
        {
            const offset = std.mem.indexOfScalar(u8, option, '=').? + 1;
            trial.cache_probe = cached;
            if (!cached and !sync and !replica) trial.place_reads = !staged;
            const project = option[offset..];
            trial.replica = replica;
            if (!std.fs.path.isAbsolute(project)) return error.ExpectedAbsoluteProject;
            // Live walks interleave lookup with short metadata and read requests.
            // Park on a miss or after eight requests including the lookup.
            trial.spin = @import("options").project_spin;
            trial.project = project;
            trial.project_writable = writable or sync;
            if (publish) {
                const end = args.len - 1;
                var index = end;
                while (index > expected) {
                    const record = args[index - 1];
                    if (!std.mem.startsWith(u8, record, "replace=") and
                        !std.mem.eql(u8, record, "tree-changed")) break;
                    index -= 1;
                }
                const records = args[index..end];
                const seal = "snapshot-count=";
                var declared: ?u32 = null;
                if (index > expected and std.mem.startsWith(u8, args[index - 1], seal)) {
                    index -= 1;
                    declared = try std.fmt.parseInt(u32, args[index][seal.len..], 10);
                }
                const key = "snapshot-base=";
                if (index <= expected or !std.mem.startsWith(u8, args[index - 1], key))
                    return error.MissingBase;
                base = try std.fmt.parseInt(u64, args[index - 1][key.len..], 10);
                if (automatic and (declared != null or records.len != 0)) return error.InvalidBatch;
                try batch.prepare(base.?, declared, records);
                args = args[0..index];
            }
            if (sync) {
                const state = "workspace-state=";
                if (!volumes_enabled or args.len <= expected + 1 or
                    !std.mem.startsWith(u8, args[args.len - 2], state))
                    return error.MissingWorkspaceState;
                trial.state_path = args[args.len - 2][state.len..];
                args = args[0 .. args.len - 1];
            }
            args = args[0 .. args.len - 1];
        }
    }
    if (trial.replica and args.len > expected) {
        const prefix = "workspace-watches=";
        const option = args[args.len - 1];
        trial.trace_follow = std.mem.eql(u8, option, "workspace-follow-trace");
        trial.follow = trial.trace_follow or std.mem.eql(u8, option, "workspace-follow");
        const bench = "workspace-transport=";
        if (std.mem.startsWith(u8, option, bench)) {
            if (!volumes_enabled) return error.MissingVolumeDisk;
            trial.profile_disk = true;
            trial.transport = std.meta.stringToEnum(
                @import("wick").Workspace.Transport,
                option[bench.len..],
            ) orelse return error.BadTransport;
        }
        if (trial.profile_disk or trial.follow or std.mem.eql(u8, option, "workspace-disk")) {
            if (!volumes_enabled) return error.MissingVolumeDisk;
            trial.workspace_disk = true;
            args = args[0 .. args.len - 1];
        } else if (std.mem.eql(u8, option, "workspace-bulk")) {
            trial.workspace_bulk = true;
            args = args[0 .. args.len - 1];
        } else if (std.mem.startsWith(u8, option, prefix)) {
            const budget = try std.fmt.parseInt(usize, option[prefix.len..], 10);
            if (budget > @import("wick").Workspace.watch_limit) return error.InvalidWatchBudget;
            trial.watch_budget = budget;
            args = args[0 .. args.len - 1];
        }
    }
    if (trial.store != null and args.len > expected and std.mem.eql(u8, args[args.len - 1], "managed")) {
        if (!@import("options").managed) return error.UnsupportedEngine;
        const settings = try @import("wick").Settings.read(init.io, .cwd());
        trial.managed = true;
        trial.configure(settings);
        args = args[0 .. args.len - 1];
    }
    var volume_path: ?[]const u8 = null;
    if (volumes_enabled) {
        if (trial.store == null or args.len <= expected) return error.MissingVolumeDisk;
        const arg = args[args.len - 1];
        if (!std.mem.startsWith(u8, arg, "volumes=")) return error.MissingVolumeDisk;
        volume_path = arg["volumes=".len..];
        args = args[0 .. args.len - 1];
    }
    if (trial.store != null and args.len > expected and std.mem.eql(u8, args[args.len - 1], "root=tmpfs")) {
        trial.overlay = false;
        args = args[0 .. args.len - 1];
    }
    if (trial.store != null and fs_enabled and args.len == expected + 1 and
        (std.mem.eql(u8, args[expected], "serve") or std.mem.eql(u8, args[expected], "pair") or
            std.mem.startsWith(u8, args[expected], "slots=")))
    {
        const mode = args[expected];
        if (std.mem.eql(u8, mode, "pair")) {
            trial.slot_count = @import("wick").slots.legacy;
        } else if (std.mem.startsWith(u8, mode, "slots=")) {
            trial.slot_count = try @import("wick").slots.capacity(mode["slots=".len..]);
        }
        if (trial.slot_count != null and (net_enabled or balloon_enabled))
            return error.UnsupportedPairOptions;
        trial.serve = true;
        args = args[0..expected];
    }
    if (trial.managed and trial.slot_count != 32) return error.InvalidManagedPool;
    const lose_exit = trial.store != null and fs_enabled and args.len > expected and
        std.mem.eql(u8, args[args.len - 1], "lose-exit");
    if (lose_exit) args = args[0 .. args.len - 1];
    var wake_marker = false;
    var inputs = @import("wick").Inputs{};
    defer inputs.deinit();
    const argument = if (args.len == expected + 1) args[expected] else "";
    const name = std.mem.sliceTo(argument, '=');
    trial.measure = std.meta.stringToEnum(@import("wick").Scheduler.Readiness, name);
    const visibility = std.meta.stringToEnum(enum { strict, cached, attrs, fresh }, name);
    const scheduled = visibility != null or trial.measure != null or std.mem.startsWith(u8, argument, "scheduled=");
    const inherited = args.len == expected + 1 and
        std.mem.startsWith(u8, args[expected], "clients=");
    if (inherited or (scheduled and argument.len > name.len)) {
        const prefix = name.len + 1;
        try inputs.parse(args[expected][prefix..]);
        trial.inputs = &inputs;
    }
    const policy: ?@import("wick").Bulk.Policy = if (scheduled) .scheduled else if (inherited)
        .clients
    else if (args.len == expected + 1)
        std.meta.stringToEnum(@import("wick").Bulk.Policy, args[expected])
    else
        null;
    if (cache_enabled and args.len == expected + 1 and
        (policy != null or std.mem.eql(u8, args[expected], "overlap") or
            std.meta.stringToEnum(@import("wick").Port, args[expected]) != null))
    {
        if (@import("options").tree_watch or @import("options").fail_start)
            return error.ConflictingProbeModes;
        trial.port = std.meta.stringToEnum(@import("wick").Port, args[expected]);
        if (policy) |value| {
            if (trial.measure != null and @import("options").vm_recovery)
                return error.ConflictingProbeModes;
            trial.policy = value;
            trial.port = .ring;
        }
        trial.overlap = trial.port == null;
        if (net_enabled and (trial.overlap or trial.port == .separate or balloon_enabled))
            return error.ConflictingProbeModes;
    } else if (wick_enabled and !@import("options").replay and inherited and !cache_enabled) {
        // Foreground CLI fixture uses the same HTTP handler as the named listener.
        std.debug.assert(trial.inputs != null);
    } else if (wick_enabled and !@import("options").replay and args.len == expected + 1 and
        std.mem.eql(u8, args[expected], "persistent"))
    {
        trial.persistent = true;
    } else if (net_enabled and args.len == expected + 1) {
        const Mode = enum {
            persistent,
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
        trial.persistent = mode == .persistent;
        trial.http = !trial.persistent and mode != .loopback;
    } else if (@import("options").tree and args.len == expected + 2) {
        const mode = args[expected];
        var limit = mode;
        if (std.mem.indexOfScalar(u8, mode, '=')) |index| {
            const prefix = mode[0..index];
            limit = mode[index + 1 ..];
            if (std.mem.eql(u8, prefix, "demand")) {
                trial.demand_only = true;
            } else if (@import("options").scale) {
                const Policy = enum { wake, notify, shared, second, quiet, output, single, burst, small, large, adaptive, fragmented, batch4, batch16, retire1, retire4, retire16, observe4, stop4 };
                const wait_policy = std.meta.stringToEnum(Policy, prefix) orelse return error.UnknownTrial;
                wake_marker = wait_policy == .wake;
                trial.notify = !wake_marker;
                if (wait_policy == .quiet or wait_policy == .output) trial.build_output = wait_policy == .output;
                trial.stop = wait_policy == .stop4;
                trial.retire = trial.stop or wait_policy == .observe4 or wait_policy == .retire1 or wait_policy == .retire4 or wait_policy == .retire16;
                trial.fragmented = trial.retire or wait_policy == .fragmented or wait_policy == .batch4 or wait_policy == .batch16;
                trial.preempt = trial.fragmented or wait_policy == .small or wait_policy == .large or wait_policy == .adaptive;
                trial.adaptive = trial.fragmented or wait_policy == .adaptive;
                if (wait_policy == .single or wait_policy == .burst or trial.preempt) {
                    trial.build_output = false;
                    trial.burst = wait_policy == .burst or wait_policy == .large;
                }
                trial.coexist = wait_policy == .shared or wait_policy == .second or trial.build_output != null;
                if (wait_policy == .second) trial.port = .separate;
            } else return error.UnknownTrial;
        }
        trial.spin = try std.fmt.parseInt(u12, limit, 10);
        trial.trace = try std.fmt.parseInt(u1, args[expected + 1], 10) == 1;
    } else if (args.len != expected) {
        std.log.err("usage: zig build linux-smoke -- /path/to/ARM64/Image", .{});
        return error.ExpectedLinuxImagePath;
    }

    if (!volumes_enabled and !cache_enabled and (fs_enabled or wick_enabled) and block_enabled) {
        return error.ConflictingProbeModes;
    }
    const image = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        args[expected - 1],
        gpa,
        .limited(dtb_offset),
    );
    try trial.selectCache(image, live_project);
    if (@import("options").vm_recovery) {
        try @import("recovery").verify(init.io, .{
            .kernel = image,
            .dtb = dtb,
            .initramfs = initramfs,
        });
    }
    const root: ?*Export = if (@import("options").host_fs) try gpa.create(Export) else null;
    if (root) |dir| {
        dir.* = .{};
        if (wake_marker) dir.marker_fd = 0;
        if (@import("options").tree_attrs) dir.attr_ns = std.time.ns_per_ms;
        if (@import("options").tree_entries) dir.entry_ns = std.time.ns_per_ms;
        if (visibility) |v| {
            if (v == .fresh) {
                trial.demand_only = true;
                trial.spin = 2048;
            }
            dir.attr_ns = if (v == .strict) 0 else std.time.ns_per_ms;
            dir.entry_ns = if (v == .cached) std.time.ns_per_ms else 0;
        }
        dir.refresh = @import("options").tree_refresh;
        dir.reuse = @import("options").tree_reuse;
        // With zero entry validity, speculative grants cost a confined
        // open and FORGET before Linux revalidates the same name.
        dir.plus = @import("options").tree_plus and !trial.demand_only;
        if (@import("options").tree_profile) {
            const profile = try gpa.create(Export.Profile);
            profile.* = .{ .io = init.io };
            dir.profile = profile;
        }
        try dir.open(args[1]);
        trial.source = args[1];
    }
    var captured = false;
    defer if (captured) Snapshot.remove(init.io, trial.store.?);
    var publication: Snapshot.Publication = undefined;
    var active = false;
    defer if (active) publication.dir.close(init.io);
    var released = false;
    defer if (!released) {
        if (root) |dir| dir.deinit();
    };
    var grant = std.atomic.Value(u8).init(0);
    var writeback: @import("wick").Writeback = undefined;
    var source_root: ?std.Io.Dir = null;
    defer if (source_root) |source| source.close(init.io);
    var state_root: ?std.Io.Dir = null;
    defer if (state_root) |state| state.close(init.io);
    if (trial.project) |path| {
        if (root == null or trial.inputs != null) return error.MissingStage;
        const project = try gpa.create(Export);
        project.* = .{};
        if (trial.state_path) |state_path| {
            if (trial.slot_count == null) return error.RequiresPair;
            source_root = try Export.pinProject(init.io, path, root.?, trial.store.?, volume_path);
            state_root = try Export.pinProject(
                init.io,
                state_path,
                root.?,
                trial.store.?,
                volume_path,
            );
            const project_dir = source_root.?;
            const state_dir = state_root.?;
            var a: [1024]u8 = undefined;
            var b: [1024]u8 = undefined;
            const p = a[0..try project_dir.realPath(init.io, &a)];
            const q = b[0..try state_dir.realPath(init.io, &b)];
            if (Export.contains(p, q) or Export.contains(q, p)) return error.ProjectOverlap;
            state_dir.createDir(init.io, "transfer", .fromMode(0o700)) catch |err| {
                if (err != error.PathAlreadyExists) return err;
            };
            // Never resolve the state path again or export the actual source.
            const transfer = try state_dir.openDir(init.io, "transfer", .{
                .iterate = true,
                .follow_symlinks = false,
            });
            project.adoptProject(transfer) catch |err| {
                transfer.close(init.io);
                return err;
            };
            writeback = .{
                .io = init.io,
                .project = project_dir,
                .state = state_dir,
                .transfer = transfer,
                .stage = .{ .handle = root.?.nodes[0].fd },
                .access = &project.access,
            };
            trial.writeback = &writeback;
            trial.grant = &grant;
        } else if (trial.snapshot) {
            const source = try Export.pinProject(init.io, path, root.?, trial.store.?, volume_path);
            defer source.close(init.io);
            var snapshot = Snapshot{ .io = init.io, .store = trial.store.?, .source = source };
            const dest = if (base) |generation| blk: {
                if (volume_path == null) return error.MissingVolumeDisk;
                snapshot.automatic = automatic;
                const reason = if (automatic) "discover" else @tagName(batch.reason);
                std.log.info("workspace batch={s}", .{reason});
                const tree = try publication.begin(&snapshot, generation, batch.replacements());
                active = true;
                break :blk tree;
            } else try snapshot.capture();
            captured = !active;
            errdefer dest.close(init.io);
            try project.adoptProject(dest);
        } else try project.openProject(init.io, path, root.?, trial.store.?, volume_path);
        root.?.project = project;
        if (trial.cache_probe) try project.enableCacheProbe(trial.snapshot or trial.generations == .managed);
        project.advise = trial.advise;
        project.parallel = trial.parallel_reads;
        if (trial.delay_read) project.placement_delay = init.io;
    }
    if (volume_path) |path| {
        if (root == null) return error.MissingStage;
        if (trial.managed and trial.idle_seconds != 0) {
            return managedSession(init.io, image, root.?, trial, path, args[0]);
        }
        try volumeSession(init.io, image, root.?, trial, lose_exit, path);
        if (active) {
            root.?.deinit();
            released = true;
            try publication.finish();
        }
        return;
    }
    if (!block_enabled) {
        if (@import("options").vm_recovery and @import("options").idle_sample and !wick_enabled and !fs_enabled) {
            if (bootOnce(init.io, image, &.{}, 0, null, .{ .interrupt_idle = true })) |_| {
                return error.MissedIdleStop;
            } else |err| if (err != error.ShutdownRequested) return err;
        }
        if (wick_enabled and trial.store != null and root != null) {
            return imageSession(init.io, image, root.?, trial, lose_exit, &.{});
        }
        try bootOnce(init.io, image, &.{}, 0, root, trial);
        if (@import("options").tree and !@import("options").tree_watch and !wick_enabled) {
            if (@import("options").incremental) {
                root.?.reportVisibility();
            } else root.?.report(treeVisits());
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
    if ((trial.overlap or trial.port != null) and @import("options").vm_recovery) {
        // The reset boot is deliberately unclean. Never reuse that disk.
        const scratch = try gpa.alloc(u8, size);
        defer gpa.free(scratch);
        try loadSeed(init.io, args[2], scratch);
        var reset = trial;
        reset.reset_overlap = true;
        if (bootOnce(init.io, image, scratch, 0, root, reset)) |_| {
            return error.MissedControlReset;
        } else |err| if (err != error.ControlReset) return err;
        std.log.info("Wick active control reset verified", .{});
    }
    const boots: usize = if (trial.policy == .scheduled and trial.measure == null) 1 else 2;
    for (0..boots) |iteration| {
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
        const result = bootOnce(init.io, image, disk, iteration, root, trial);
        if (hvf.munmap(mapped, size) != 0) return error.UnmapDiskFailed;
        try result;
    }
    if (visibility != null) if (root) |dir| dir.reportVisibility();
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

// macOS 26 SDK sys/fcntl.h, F_PUNCHHOLE. Only the block worker issues
// operations on this exclusively locked sparse file during a session.
fn discardVolume(file: std.Io.File, offset: u64, length: u64) !void {
    var hole = std.mem.zeroes(hvf.fpunchhole_t);
    hole.fp_offset = @intCast(offset);
    hole.fp_length = @intCast(length);
    if (hvf.fcntl(file.handle, hvf.F_PUNCHHOLE, &hole) != 0) return error.DiscardFailed;
}

fn syncDisk(disk: []u8) !void {
    if (hvf.msync(disk.ptr, disk.len, hvf.MS_SYNC) != 0) return error.DiskFlushFailed;
}

// Keep the pinned project and kernel across idle periods. Only the VM
// session borrows the volume mapping. Power down and flush it before
// waiting for the next connection. Explicit shutdown ends the helper.
fn managedSession(
    io: std.Io,
    image: []const u8,
    root: *Export,
    initial: Trial,
    path: []const u8,
    executable: []const u8,
) !void {
    // SAFETY: open initializes the signal queue before any read.
    var signals: @import("Shutdown.zig") = undefined;
    try signals.open();
    defer signals.close();
    var activation = @import("wick").Activation{ .shutdown = signals.fd };
    defer activation.deinit(io);
    var trial = initial;
    trial.activation = &activation;
    while (true) {
        try volumeSession(io, image, root, trial, false, path);
        if (!activation.idle) return;
        const backend = root.backend();
        backend.reset(backend.context);
        // Let a removed Homebrew keg retire after its last container.
        std.Io.Dir.cwd().access(io, executable, .{}) catch return;
        if (!try activation.wait(io)) return;
        const settings = try @import("wick").Settings.read(io, .cwd());
        trial.configure(settings);
    }
}

// Darwin 27.2 SDK sys/mman.h. The caller supplies a dedicated, formatted
// image outside the staging export. Lock before mapping and hold until both
// workers and any replacement VM have stopped. Never resize or format it.
fn volumeSession(
    io: std.Io,
    image: []const u8,
    root: *Export,
    trial: Trial,
    lose_exit: bool,
    path: []const u8,
) !void {
    if (!std.fs.path.isAbsolute(path)) return error.ExpectedAbsoluteDisk;
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{
        .mode = .read_write,
        .follow_symlinks = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size < 16 * 1024 * 1024 or
        stat.size > 128 * 1024 * 1024 * 1024 or stat.size % 4096 != 0)
        return error.InvalidVolumeDisk;
    // Linux 6.12.121 fs/ext4/ext4.h, s_magic at byte 56 of the superblock.
    var magic: [2]u8 = undefined;
    if (try file.readPositionalAll(io, &magic, 1024 + 56) != 2 or
        std.mem.readInt(u16, &magic, .little) != 0xef53) return error.InvalidVolumeDisk;
    if (trial.managed) {
        // Reserve logical sectors once. Only written blocks consume host storage.
        try file.setLength(io, 128 << 30);
        var managed = trial;
        managed.volume_file = file;
        const session = imageSession(io, image, root, managed, lose_exit, &.{});
        try file.sync(io);
        return session;
    }
    const flags = hvf.PROT_READ | hvf.PROT_WRITE;
    if (trial.writeback) |wb| try wb.bind(stat.inode);
    const mapped = hvf.mmap(null, stat.size, flags, hvf.MAP_SHARED, file.handle, 0);
    if (mapped == hvf.MAP_FAILED) return error.MapDiskFailed;
    const bytes: [*]u8 = @ptrCast(mapped orelse return error.NullDiskMapping);
    const disk = bytes[0..stat.size];
    const result = imageSession(io, image, root, trial, lose_exit, disk);
    const flushed = syncDisk(disk);
    if (hvf.munmap(mapped, disk.len) != 0) return error.UnmapDiskFailed;
    try flushed;
    try file.sync(io);
    try result;
}

// Keep client admission and the staging directory alive across one
// replacement. Each boot owns a fresh worker, control channel and VM.
fn imageSession(
    io: std.Io,
    image: []const u8,
    root: *Export,
    initial: Trial,
    lose_exit: bool,
    disk: []u8,
) !void {
    var trial = initial;
    const stage = try std.Io.Dir.openDirAbsolute(io, trial.source.?, .{ .follow_symlinks = false });
    defer stage.close(io);
    var signals: @import("Shutdown.zig") = undefined;
    const watch_signals = trial.serve and trial.activation == null;
    if (watch_signals) try signals.open();
    defer if (watch_signals) signals.close();
    var server: @import("wick") = undefined;
    if (trial.inputs) |inputs| {
        server = .{ .listener = -1, .inputs = inputs };
    } else if (trial.activation) |activation| {
        try activation.open(&server);
    } else try server.openAt(false, trial.managed);
    defer server.deinit();
    server.idle_seconds = trial.idle_seconds;
    if (watch_signals) server.shutdown_fd = signals.fd;
    var workspace: @import("wick").Workspace = undefined;
    if (trial.replica) {
        if (!trial.serve) return error.RequiresListener;
        workspace = .{ .root = root.project.?.nodes[0].fd, .stage = stage, .io = io };
        if (trial.watch_budget) |budget| workspace.watch_budget = budget;
        workspace.use_bulk = trial.workspace_bulk;
        workspace.persistent = trial.workspace_disk;
        if (trial.profile_disk and trial.slot_count == null) return error.RequiresPair;
        workspace.trace_follow = trial.trace_follow;
        workspace.profile_disk = trial.profile_disk;
        workspace.transport = trial.transport;
        server.workspace = &workspace;
    }
    defer if (trial.replica) workspace.deinit();
    const feed = if (wick_enabled and volumes_enabled and trial.follow) blk: {
        if (trial.slot_count == null) return error.RequiresPair;
        try workspace.subscribe(trial.project.?);
        workspace.enableRecent();
        break :blk @import("Feed.zig").open(trial.project.?, &workspace) catch
            return error.WorkspaceFeed;
    } else null;
    defer if (wick_enabled and volumes_enabled) {
        if (feed) |stream| stream.close();
    };
    // SAFETY: only the managed branch installs and tears down this callback.
    var sharing: @import("Sharing.zig") = undefined;
    if (trial.managed and trial.project == null) {
        sharing = .{ .stage = root, .io = io };
        try sharing.start(&server);
    }
    defer if (server.sharing != null) sharing.stop();
    server.writeback = trial.writeback;
    if (trial.project) |path| {
        server.project = .{
            .path = path,
            .root_fd = if (root.project) |project| project.nodes[0].fd else null,
            .writable = trial.project_writable,
            .replica = trial.replica,
            .persistent = trial.workspace_disk,
            .writeback = trial.writeback != null,
            .access = trial.grant orelse &root.project.?.access,
            .lease = if (trial.generations != null) &generation_page.lease else null,
        };
    }
    server.image_stage = stage;
    server.monitor = trial.monitor;
    if (trial.host_pid != null and trial.slot_count == null) return error.HostPidNeedsPool;
    server.host_pid = trial.host_pid;
    server.prepared.overlay = trial.overlay;
    server.volumes = volumes_enabled;
    if (trial.volume_file) |file| server.volume_fd = file.handle;
    var pool: @import("wick").Pool = undefined;
    if (trial.slot_count) |count| try pool.admit(std.heap.page_allocator, &server, count, trial.ram_mib);
    defer if (trial.slot_count != null) pool.deinit(std.heap.page_allocator);
    server.lose_exit = lose_exit;
    trial.foreground = &server;
    for (0..2) |attempt| {
        bootOnce(io, image, disk, 0, root, trial) catch |err| {
            // Linux 6.12 may reset the console before PSCI poweroff. Either
            // exit invalidates the guest. Never replay the interrupted job.
            if (err != error.GuestDisconnected and err != error.ControlReset) return err;
            if (trial.slot_count != null) return err;
            const backend = root.backend();
            backend.reset(backend.context);
            try server.guestLost();
            if (attempt != 0) return err;
            std.log.info("Wick guest lost after run {c}, starting replacement", .{server.number});
            continue;
        };
        if (lose_exit and attempt == 0) return error.MissedGuestLoss;
        return;
    }
    unreachable;
}

const Trial = struct {
    // Private FUSE OPEN bits are meaningful only to a pinned reader.
    fn selectCache(self: *Trial, image: []const u8, live: bool) !void {
        const dynamic = self.managed and self.project == null;
        const candidate = dynamic or (live and self.serve);
        if (!candidate and self.generations != .managed and self.generations != .balanced_loss) return;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(image, &hash, .{});
        const hex = std.fmt.bytesToHex(hash, .lower);
        const probe = std.mem.eql(u8, &hex, @embedFile("generation_lock")[0..64]);
        const stream = std.mem.eql(u8, &hex, @embedFile("stream_lock")[0..64]);
        if (!probe and self.generations == .managed) return error.ExpectedManagedKernel;
        if (!probe and self.generations == .balanced_loss) return error.ExpectedBalancedKernel;
        if (dynamic and !stream) return error.ExpectedStreamKernel;
        if (candidate and (stream or (probe and self.slot_count == null))) {
            self.generations = .balanced;
            self.auto_invalidate = true;
            self.cache_probe = true;
            std.log.info("live project uses balanced cache", .{});
        }
    }

    fn configure(self: *Trial, settings: @import("wick").Settings) void {
        self.root_disk_gib = settings.root_disk_gib;
        self.volume_disk_gib = settings.volume_disk_gib;
        self.cpus = settings.cpus;
        self.ram_mib = @as(u16, settings.memory_gib) * 1024;
        self.idle_seconds = settings.idle_seconds;
    }

    activation: ?*@import("wick").Activation = null,
    managed: bool = false,
    root_disk_gib: u8 = 0,
    volume_disk_gib: u8 = 32,
    volume_file: ?std.Io.File = null,
    cpus: u8 = @import("options").cpus,
    ram_mib: u16 = @import("options").ram_mib,
    idle_seconds: u32 = 0,
    host_pid: ?[]const u8 = null,
    monitor: ?[]const u8 = null,
    serve: bool = false,
    overlay: bool = true,
    slot_count: ?u16 = null,
    project: ?[:0]const u8 = null,
    snapshot: bool = false,
    advise: bool = false,
    cache_probe: bool = false,
    auto_invalidate: bool = false,
    generations: ?Generation.Mode = null,
    place_reads: bool = false,
    merge_reads: bool = false,
    parallel_reads: bool = false,
    small_reads: bool = false,
    delay_read: bool = false,
    project_writable: bool = false,
    replica: bool = false,
    watch_budget: ?usize = null,
    workspace_bulk: bool = false,
    workspace_disk: bool = false,
    trace_follow: bool = false,
    profile_disk: bool = false,
    transport: @import("wick").Workspace.Transport = .files,
    state_path: ?[:0]const u8 = null,
    writeback: ?*@import("wick").Writeback = null,
    grant: ?*std.atomic.Value(u8) = null,
    follow: bool = false,
    foreground: ?*@import("wick") = null,
    store: ?std.Io.Dir = null,
    notify: bool = false,
    coexist: bool = false,
    build_output: ?bool = null,
    burst: ?bool = null,
    preempt: bool = false,
    adaptive: bool = false,
    fragmented: bool = false,
    retire: bool = false,
    stop: bool = false,
    measure: ?@import("wick").Scheduler.Readiness = null,
    persistent: bool = false,
    inputs: ?*@import("wick").Inputs = null,
    policy: @import("wick").Bulk.Policy = .baseline,
    port: ?@import("wick").Port = null,
    overlap: bool = false,
    reset_overlap: bool = false,
    interrupt_idle: bool = false,
    loopback: bool = false,
    http: bool = false,
    unix: bool = false,
    windowed: bool = false,
    loss: bool = false,
    baseline: bool = false,
    source: ?[]const u8 = null,
    demand_only: bool = false,
    spin: u12 = @import("options").tree_spin,
    trace: bool = @import("options").tree_handoff,
};

fn streamPool(trial: Trial) bool {
    return trial.slot_count != null and !trial.profile_disk and trial.writeback == null;
}

const seedGuest = @import("wick").seedGuest;

fn bootMachine(io: std.Io, image: []const u8, trial: Trial, ring_tree: bool) !*Vm {
    if (@import("options").managed and trial.managed) {
        inline for (1..5) |n| {
            inline for (.{ 2048, 4096, 8192 }) |size| {
                if (trial.cpus == n and trial.ram_mib == size) {
                    const name = comptime std.fmt.comptimePrint("managed-{d}-{d}", .{ n, size });
                    return bootTree(io, image, trial, @embedFile(name));
                }
            }
        }
        return error.UnknownMachineShape;
    }
    if (ring_tree) return bootTree(io, image, trial, @embedFile("ring_dtb"));
    return bootTree(io, image, trial, dtb);
}

fn bootTree(io: std.Io, image: []const u8, trial: Trial, comptime tree: []const u8) !*Vm {
    const vm = try Vm.init(std.heap.page_allocator, .{ .kernel = image, .cpu_count = trial.cpus, .ram_mib = trial.ram_mib, .dtb = tree, .initramfs = initramfs });
    seedGuest(io, vm, tree) catch |err| {
        try vm.deinit();
        return err;
    };
    return vm;
}

fn bootOnce(
    io: std.Io,
    image: []const u8,
    disk: []u8,
    iteration: usize,
    root: ?*Export,
    trial: Trial,
) !void {
    const ring_tree = streamPool(trial) or trial.profile_disk or trial.port == .ring;
    const vm = try bootMachine(io, image, trial, ring_tree);
    // SAFETY: start initializes the state before publication to VM workers.
    var changes: Generation = undefined;
    if (trial.generations) |mode| {
        changes.start(io, &generation_page, mode) catch |err| {
            try vm.deinit();
            return err;
        };
        const stage = root.?;
        if (stage.table != null) changes.page.demand = 2;
        (stage.project orelse stage).changes = &changes;
    }
    defer if (trial.generations != null) {
        // A partial shutdown can leave mounts for Sharing.stop. No worker
        // can issue another read after VM teardown. Retire borrowed pointers.
        if (root.?.table) |table| {
            if (table.idle) |tree| tree.changes = null;
            for (table.active) |item| {
                if (item) |tree| tree.changes = null;
            }
        }
        (root.?.project orelse root.?).changes = null;
        changes.stop();
    };
    const result = bootGuest(io, vm, disk, iteration, root, trial);
    try vm.deinit();
    try result;
    std.log.info("guest powered off and VM resources released", .{});
}

fn volumeDevice(io: std.Io, trial: Trial, ram: []u8, disk: []u8) !Block {
    var device = if (trial.volume_file) |file|
        try Block.initFile(ram, ram_base, io, file)
    else
        Block.init(.{ .ram = ram, .base = ram_base, .disk = disk });
    if (trial.volume_file != null) device.enableDiscard(discardVolume);
    if (block_enabled and !trial.reset_overlap) {
        device.sync = syncDisk;
        device.sync_granularity = std.heap.pageSize();
    }
    return device;
}

fn generationState(stage: *Export) *Generation {
    return (stage.project orelse stage).changes.?;
}

fn bootGuest(
    io: std.Io,
    vm: *Vm,
    disk: []u8,
    iteration: usize,
    root: ?*Export,
    trial: Trial,
) !void {
    var broker: Echo.Broker = undefined;
    const proxy = net_enabled and trial.http and !trial.loopback;
    if (proxy) try broker.start(io, trial.unix);
    defer if (proxy) broker.shutdown();
    const ram = vm.ram;

    // A host-side alarm also bounds a vCPU run that never returns to the exit loop.
    if (!trial.serve) _ = hvf.alarm(if (wick_enabled) 120 else 30);
    defer _ = hvf.alarm(0);

    const roots = if (trial.managed) try @import("wick").createRootDisk(io, .cwd(), trial.root_disk_gib, trial.volume_disk_gib) else null;
    defer if (roots) |file| file.close(io);
    var second = if (roots) |file| try Block.initFile(ram, ram_base, io, file) else null;
    var device = try volumeDevice(io, trial, ram, disk);
    var peer = Echo.Peer{
        .windowed = trial.windowed,
        .broker = if (proxy) &broker else null,
        .loss = if (trial.loss) .request else .off,
    };
    var devices = Devices{
        .vm = vm,
        .net = Net.init(ram, ram_base, Echo.mac, .{
            .context = &peer,
            .exchange = Echo.Peer.exchange,
            .next = if (trial.windowed) Echo.Peer.next else null,
            .reset = Echo.Peer.reset,
        }),
        .trial = trial,
        .fs = Fs.init(ram, ram_base),
        .block = &device,
        .data = Control.init(ram, ram_base, '0'),
        .control = Control.init(ram, ram_base, if (iteration == 0) '1' else '2'),
    };
    defer devices.net.disconnect();
    if (balloon_enabled) {
        devices.reclaim.device = @import("wisp").balloon.Device.init(ram, ram_base, &devices.reclaim.masks);
    }
    // Shared uploads, bulk grants and ballooning access RAM outside MMIO.
    const place = trial.place_reads and trial.transport != .shared and
        trial.port == null and !balloon_enabled;
    if (place) {
        devices.control.transport.reserved = &vm.reserved;
        devices.data.transport.reserved = &vm.reserved;
        devices.net.transport.reserved = &vm.reserved;
        device.transport.reserved = &vm.reserved;
        if (second) |*d| d.transport.reserved = &vm.reserved;
    }
    if (root) |dir| {
        if (trial.generations) |mode| {
            if (Generation.onDemand(mode)) devices.validation = generationState(dir);
        }
        devices.fs.backend = dir.backend();
        devices.fs.backend.?.place_reads = place;
        devices.fs.backend.?.place_small_reads = place and trial.small_reads;
        devices.fs.backend.?.merge_reads = trial.merge_reads;
        devices.fs.backend.?.auto_invalidate = trial.auto_invalidate;
    }
    const scheduler = if (trial.policy == .scheduled)
        try std.heap.page_allocator.create(@import("wick").Scheduler)
    else
        null;
    defer if (scheduler) |s| std.heap.page_allocator.destroy(s);
    if (scheduler) |s| s.* = .{ .readiness = trial.measure orelse .interruptible };
    var bulk: @import("wick").Bulk = undefined;
    var local_server: @import("wick") = undefined;
    const server = trial.foreground orelse &local_server;
    if (wick_enabled) {
        if (trial.foreground == null) {
            if (trial.inputs) |inputs| {
                server.* = .{ .listener = -1, .inputs = inputs };
            } else try server.open(@import("options").replay and
                trial.policy != .clients and scheduler == null);
        }
        if (trial.store) |dir| {
            server.guest_bytes = ram.len;
            server.guest_cpus = trial.cpus;
            try server.setImageStore(.{
                .io = io,
                .allocator = std.heap.page_allocator,
                .dir = dir,
                .budget = if (trial.managed and trial.overlay) .disk(trial.root_disk_gib) else .forSession(trial.ram_mib, trial.slot_count orelse 1),
            });
        }
        server.source = if (trial.store == null) trial.source else null;
        server.fail_start = @import("options").fail_start and iteration == 0;
        server.cache = cache_enabled;
        server.network = net_enabled;
        server.persistent = trial.persistent;
        devices.session = .{ .io = io, .server = server, .context = vm, .wake = wakeVm };
        if (streamPool(trial)) {
            const ring = @import("wick").ring;
            devices.session.stream_pages = ram[ring.address - ram_base ..][0..ring.size];
        }
        if (trial.transport == .shared) {
            const ring = @import("wick").ring;
            devices.session.setUpload(ram[ring.address - ram_base ..][0..ring.size]);
        }
        if (trial.port) |port| {
            bulk = .{ .port = port, .policy = trial.policy, .scheduler = scheduler };
            devices.session.bulk = &bulk;
            if (port == .ring) {
                const ring = @import("wick").ring;
                const end = dtb_offset + @embedFile("ring_dtb").len;
                comptime std.debug.assert(end <= ring.address - ram_base);
                devices.session.region = ram[ring.address - ram_base ..][0..ring.size];
            }
        }
        if (trial.overlap) devices.session.overlap = .{};
        if (balloon_enabled) devices.session.memory = .ready;
        server.http = trial.http;
        server.windowed = trial.windowed;
        if (proxy) peer.authorized = &devices.session.connected;
        server.loopback = trial.loopback;
        server.restarted = iteration != 0;
        server.edit = cache_enabled and @import("options").tree_watch;
        devices.control.handler = .{ .context = &devices.session, .exchange = Session.exchange };
    }
    defer if (wick_enabled and trial.foreground == null) server.deinit();
    const setup_started = std.Io.Clock.awake.now(io);
    if (@import("options").fill_probe and !trial.cache_probe) return error.ExpectedCacheProbe;
    if (@import("options").fill_host) {
        // Before HVF maps RAM, fault in every host page without changing
        // the kernel, DTB or initramfs. Charge this to VM setup.
        const page_bytes = 16 * 1024;
        for (0..@divExact(ram.len, page_bytes)) |i| {
            const byte: *volatile u8 = &ram[i * page_bytes];
            byte.* = byte.*;
        }
    }
    var handoff = FsWorker.Handoff{};
    const Nat = @import("wick").Nat;
    const nat = if (nat_enabled) try std.heap.page_allocator.create(Nat) else {};
    defer if (nat_enabled) std.heap.page_allocator.destroy(nat);
    if (nat_enabled) {
        nat.* = .{ .context = vm, .wake = wakeVm };
        try nat.init();
        server.setNat(nat);
        devices.net.backend = .{ .context = nat, .exchange = Nat.transmit, .queued = true };
    }
    defer if (nat_enabled) {
        server.setNat(null);
        nat.deinit();
    };
    try vm.start(io, .{
        .local_read = if (devices.validation) |changes| .{
            .address = Generation.validate_address,
            .context = changes,
            .read = Generation.validate,
        } else if (fs_enabled and @import("options").fs_local_status) blk: {
            break :blk @import("wisp").Board.fsStatus(&devices.fs);
        } else null,
        .block = if (block_enabled) &device else null,
        .second_block = if (second) |*d| d else null,
        .fs = if (fs_enabled) &devices.fs else null,
        .handoff = if (trial.trace) &handoff else null,
        .spin_limit = trial.spin,
        .guarded_placement = place,
        .lookup_bursts = trial.demand_only or trial.project != null,
    });
    if (trial.generations != null) {
        generationState(root.?).map() catch |err| {
            try vm.stop();
            return err;
        };
    }
    if (wick_enabled) devices.session.start() catch |err| {
        try vm.stop();
        return err;
    };
    const result = run(io, setup_started, &devices);
    if (wick_enabled) devices.session.stop();
    if (nat_enabled) nat.stop();
    const online = vm.onlineCpuCount();
    std.log.info("guest online_cpus={d} ram_mib={d}", .{ online, vm.ram.len / Vm.boot.mib });
    try vm.stop();
    if (trial.replica) {
        const project = root.?.project.?;
        std.log.info("workspace source_bytes={d} peak_nodes={d} peak_fds={d}", .{
            project.read_bytes, project.peak, project.peak_fds,
        });
    }
    if (trial.trace) handoff.report();
    if (trial.trace or trial.cache_probe or place or trial.project_writable) {
        if (root) |dir| {
            if (dir.project) |project| project.reportVisibility();
        }
    }
    const verified = try result;
    if (online != trial.cpus) return error.MissingGuestCpu;
    if (net_enabled) {
        const net = &devices.net;
        std.log.info("net udp={d} tx={d} rx={d} drops={d} kicks={d} copied={d} irq={d} ipv6={d}", .{
            peer.replies, net.sent, net.received, net.dropped, net.kicks, net.copied, net.assertions, peer.ipv6,
        });
        const expected: usize = if (trial.port != null)
            2 * Echo.rounds
        else if (trial.loopback) 0 else if (trial.persistent) 3 * Echo.rounds else Echo.rounds;
        if (proxy) {
            const delivered = if (trial.windowed) broker.cursor else broker.consumed.load(.acquire);
            if (trial.loss and peer.loss != .done) return error.MissingLossInjection;
            if (delivered != Echo.chunks) return error.IncompleteArtifact;
        } else if (scheduler) |s| {
            // Cancelled jobs may have completed any prefix of the UDP trial.
            if (peer.replies < s.network_finished * Echo.rounds or
                peer.replies > s.network_started * Echo.rounds)
                return error.UnexpectedNetworkTraffic;
        } else if (peer.replies != expected) return error.UnexpectedNetworkTraffic;
    }
    if (cache_enabled or volumes_enabled) {
        if (!verified or device.flush_count == 0) return error.CacheNotFlushed;
        const label = if (volumes_enabled) "volumes" else "cache";
        std.log.info(label ++ " boot={d} flushes={d}", .{ iteration + 1, device.flush_count });
    } else if (verified != (iteration == 1)) return error.UnexpectedDiskContents;
    if (block_enabled and iteration == 0 and device.flush_count == 0) return error.MissingFlush;
}

const Export = @import("Export.zig");
const Generation = @import("Generation.zig");
var generation_page: Generation.Page align(16384) = .{};
const FsWorker = @import("wisp").FsWorker;
const Fs = @import("wisp").fs.Device;
const fs_enabled = @import("options").fs;
const wick_enabled = @import("options").wick;
const volumes_enabled = @import("options").volumes;
const cache_enabled = @import("options").cache;
const block_enabled = @import("options").block;
const Control = @import("wisp").control.Device;
const Echo = @import("wick").echo;
const Net = @import("wisp").net.Device;
comptime {
    std.debug.assert(Echo.window <= @import("wisp").net.burst_max);
}
const nat_enabled = @import("options").nat;
const net_enabled = @import("options").network;
const balloon_enabled = @import("options").balloon;
const Session = @import("wick").Session;

fn wakeVm(context: *anyopaque) void {
    const vm: *Vm = @ptrCast(@alignCast(context));
    vm.interrupt();
}

const Devices = struct {
    validation: ?*Generation = null,
    session: Session = undefined,
    vm: *Vm,
    reclaim: if (balloon_enabled) @import("Reclaim.zig") else void = if (balloon_enabled) .{} else {},
    net: Net,
    trial: Trial,
    fs: Fs,
    block: *Block,
    control: Control,
    data: Control,
};

const Block = @import("wisp").block.Device;
const std = @import("std");
const hvf = @import("hvf");
const Vm = @import("wisp").Vm;
const ram_base = Vm.ram_base;
const ram_size_bytes = Vm.ram_size_bytes;
const dtb_offset = Vm.dtb_offset;
const initrd_offset = Vm.initrd_offset;

const dtb = @embedFile("dtb");
const initramfs = @embedFile("initramfs");

comptime {
    std.debug.assert(dtb.len <= initrd_offset - dtb_offset);
    if (balloon_enabled) std.debug.assert(ram_size_bytes == @import("Reclaim.zig").ram_bytes);
    std.debug.assert(initramfs.len <= ram_size_bytes - initrd_offset);
    std.debug.assert(dtb_offset % 8 == 0);
}

const IdleStop = struct {
    vm: *Vm,
    io: std.Io,
    requested: std.Io.Timestamp = .zero,

    fn interrupt(self: *IdleStop) void {
        std.Io.sleep(self.io, .fromMilliseconds(25), .awake) catch return;
        self.requested = std.Io.Clock.awake.now(self.io);
        self.vm.requestStop();
    }
};

fn run(io: std.Io, started: std.Io.Timestamp, devices: *Devices) !bool {
    const vm = devices.vm;
    var console = Console{ .vm = vm, .board = .{
        .control = if (block_enabled or wick_enabled or devices.trial.notify) &devices.control else null,
        .expansion = if (net_enabled or nat_enabled)
            .{ .network = &devices.net }
        else if (devices.trial.port == .separate)
            .{ .console = &devices.data }
        else
            .empty,
        .balloon = if (balloon_enabled) &devices.reclaim.device else null,
    } };
    const coexist = @import("options").scale and devices.trial.coexist;
    const separate = coexist and devices.trial.port == .separate;
    const channel = if (separate) &devices.data else &devices.control;
    var server = @import("wick"){ .listener = -1 };
    const stream = if (devices.trial.burst != null) try std.heap.page_allocator.create(Session.BuildStream) else null;
    defer if (stream) |s| std.heap.page_allocator.destroy(s);
    if (stream) |s| s.* = .{ .burst = devices.trial.burst.?, .preempt = devices.trial.preempt, .adaptive = devices.trial.adaptive };
    const framing = if (devices.trial.fragmented) try std.heap.page_allocator.create(Session.BuildStream.Framing) else null;
    defer if (framing) |f| std.heap.page_allocator.destroy(f);
    if (framing) |f| {
        f.* = .{ .retire = devices.trial.retire, .stop = devices.trial.stop };
        stream.?.framing = f;
    }
    if (coexist) {
        devices.session = .{ .io = io, .server = &server, .context = vm, .wake = wakeVm, .probe = 0 };
        if (devices.trial.build_output) |output| {
            devices.session.probe = null;
            devices.session.build = .{ .output = output, .stream = stream };
        }
        try devices.session.start();
        devices.control.handler = .{ .context = &devices.session, .exchange = Session.submitFixture };
        std.log.info("probe_session_bytes={d} console_bytes={d}", .{ @sizeOf(Session), @sizeOf(Control) });
    }
    defer if (coexist) {
        devices.control.handler = null;
        devices.control.sink = null;
        devices.session.stop();
        if (framing) |f| std.log.info("fragment_bytes={d} stale={d} stalls={d} rx={d} chunks={d}", .{ @sizeOf(Session.BuildStream.Framing), f.skipped, f.stalls, f.wire_bytes, f.chunks });
        if (stream) |s| std.log.info("build_peak={d} retained={d}", .{ s.peak, @sizeOf(Session.BuildStream) });
    };
    var notifier = Notifier{ .vm = vm, .preempt = devices.trial.preempt, .build = devices.trial.build_output != null, .opened = coexist and !separate };
    const listener = if (@import("options").scale and devices.trial.notify) blk: {
        if (!notifier.opened) channel.handler = .{ .context = &notifier, .exchange = Notifier.open };
        break :blk try std.Thread.spawn(.{}, Notifier.listen, .{&notifier});
    } else null;
    defer if (listener) |thread| {
        notifier.stopping.store(true, .release);
        thread.join();
        channel.handler = null;
    };
    var idle = IdleStop{ .vm = vm, .io = io };
    var stopper: ?std.Thread = null;
    defer if (stopper) |thread| {
        thread.join();
        const elapsed = idle.requested.durationTo(std.Io.Clock.awake.now(io));
        std.log.info("idle stop to owner_us={d}", .{elapsed.toMicroseconds()});
    };
    const kernel_entry = std.Io.Clock.awake.now(io);
    std.log.info("VM setup: {d} ms", .{started.durationTo(kernel_entry).toMilliseconds()});
    // Large tree walks issue several MMIO exits per FUSE request. Scale only
    // the benchmark budget with its bounded visit count. Keep the host alarm.
    const timed_tree = @import("options").tree and !@import("options").tree_watch;
    const exit_count_max: usize = if (devices.trial.serve)
        std.math.maxInt(usize)
    else if (@import("options").scale)
        4_000_000
    else if (timed_tree) @max(1_000_000, 32 * treeVisits()) else 1_000_000;
    var answered = false;
    var bulk_start: ?usize = null;
    var cancel_at: ?std.Io.Timestamp = null;
    var arrival: u64 = 0;
    var discarded: usize = 0;
    var full_at: u64 = 0;
    var profile = @import("ExitProfile.zig"){};
    for (0..exit_count_max) |exit_index| {
        if (nat_enabled) {
            const asserted = devices.net.transport.interruptAsserted();
            try devices.session.server.nat.?.service(&devices.net);
            if (!asserted and devices.net.transport.interruptAsserted())
                try vm.setInterrupt(37, true);
        }
        // Never overwrite a partially sent frame. One outstanding probe
        // gets first service, then the pending generation can use the port.
        if (coexist and devices.control.state == .waiting and devices.control.length == 0) {
            if (try devices.session.poll()) |bytes| {
                if (stream) |s| {
                    if (std.mem.startsWith(u8, bytes, "1 K ") and s.phase == .killed) {
                        cancel_at = std.Io.Clock.awake.now(io);
                    }
                    if (std.mem.startsWith(u8, bytes, "1 D ")) {
                        const sent = cancel_at orelse return error.UnexpectedExit;
                        const latency = sent.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
                        if (s.preempt) {
                            const end = hvf.clock_gettime_nsec_np(hvf.CLOCK_UPTIME_RAW);
                            if (devices.trial.retire) {
                                discarded = s.discardedBytes();
                                std.log.info("late_bytes={d}", .{framing.?.late_bytes});
                            }
                            std.log.info("cancel_end={d} arrival={d} discarded={d} full_at={d}", .{ end, arrival, discarded, full_at });
                        }
                        cancel_at = null;
                        std.log.info("retired={c} kill_ns={d} package={s}", .{
                            bytes[4], latency, std.fmt.bytesToHex(s.package, .lower),
                        });
                        if (bytes[4] == 'T') std.log.info("stream_resident={d}", .{try vm.residentBytes()});
                    }
                    devices.control.sink = if (s.phase == .sending or (framing != null and s.phase == .result))
                        .{ .context = &devices.session, .consume = Session.consumeBuild }
                    else
                        null;
                }
                try devices.control.respond(bytes);
                try vm.setInterrupt(35, devices.control.transport.interruptAsserted());
            }
        }
        if (listener != null) {
            const pending = notifier.pending.load(.acquire);
            if (pending >= 129 and pending <= 148) {
                if (devices.session.phase != .running) return error.UnexpectedCancel;
                const s = stream orelse return error.UnexpectedCancel;
                const id = pending - 128 + '@';
                if (channel.state == .waiting and try s.revoke(id)) {
                    arrival = notifier.arrived.load(.acquire);
                    discarded = s.discardedBytes();
                    full_at = s.full_at;
                    if (notifier.pending.swap(0, .acquire) != pending) return error.UnexpectedCancel;
                    if (framing == null) channel.sink = null;
                    cancel_at = std.Io.Clock.awake.now(io);
                    try channel.respond(&.{ '1', ' ', 'K', ' ', id, ' ', '6', '4', '\n' });
                    try vm.setInterrupt(35, channel.transport.interruptAsserted());
                }
            } else if (pending != 0) try notifier.deliver(channel, if (separate) 37 else 35);
        }
        if (devices.trial.interrupt_idle and console.ready_at != null and stopper == null) {
            stopper = try std.Thread.spawn(.{}, IdleStop.interrupt, .{&idle});
        }
        if (devices.trial.interrupt_idle and console.sampled) return error.MissedIdleStop;
        if (wick_enabled) {
            const writable = devices.control.canRespond();
            if (try devices.session.pollControl(writable)) |bytes| {
                if (devices.trial.port) |port| {
                    if (devices.control.sink == null) {
                        bulk_start = exit_index;
                        devices.control.sink = .{
                            .context = &devices.session,
                            .consume = Session.consumeControl,
                        };
                        if (port == .separate) {
                            devices.data.sink = .{
                                .context = &devices.session,
                                .consume = Session.consumeData,
                            };
                        }
                    }
                    if (devices.trial.reset_overlap and std.mem.startsWith(u8, bytes, "3 K ")) {
                        const target = if (port == .separate) &devices.data else &devices.control;
                        try target.write(.status, 0);
                        return error.MissedControlReset;
                    }
                    if (devices.session.phase == .done) {
                        profile.report(exit_index - bulk_start.?);
                        std.log.info("bulk exits={d} resident_bytes={d}", .{
                            exit_index - bulk_start.?,
                            try vm.residentBytes(),
                        });
                    }
                }
                // The first rejected third start leaves both real slots occupied.
                if (devices.trial.reset_overlap and std.mem.startsWith(u8, bytes, "2 K ")) {
                    try devices.control.write(.status, 0);
                    return error.MissedControlReset;
                }
                try devices.control.respond(bytes);
                try vm.setInterrupt(35, devices.control.transport.interruptAsserted());
                // Abandon a live grant with the other reader stalled.
                if (devices.trial.reset_overlap) {
                    if (devices.session.grant) |grant| {
                        if (grant.first == 4 and devices.trial.policy != .scheduled and
                            devices.trial.policy != .interrupt and
                            devices.trial.policy != .live and !devices.trial.policy.paused())
                        {
                            try devices.control.write(.status, 0);
                            return error.MissedControlReset;
                        }
                    }
                }
            }
        }
        if (wick_enabled and devices.session.arrival_armed)
            try deliverKill(devices, false);
        if (balloon_enabled) try devices.reclaim.update(io, devices, vm.busy());
        switch (try vm.next()) {
            .progress => {
                if (bulk_start != null) profile.progress += 1;
                continue;
            },
            .power_off => {
                if (devices.trial.build_output != null and devices.session.phase != .done) return error.GuestDisconnected;
                if (@import("options").idle_sample and !console.sampled) return error.NoIdle;
                const ready_at = console.ready_at orelse return error.GuestPoweredOffBeforeReady;
                if (@import("options").fill_probe) {
                    std.log.info("fill ready_ms={d} host={} guest={}", .{
                        started.durationTo(ready_at).toMilliseconds(),
                        @import("options").fill_host,
                        @import("options").fill_guest,
                    });
                }
                std.log.info("kernel entry to PID 1 ready: {d} ms", .{
                    kernel_entry.durationTo(ready_at).toMilliseconds(),
                });
                if (block_enabled and !wick_enabled) {
                    if (!answered) return error.MissingControlReply;
                    std.log.info("guest answered control request {c}", .{devices.control.id});
                }
                if (balloon_enabled and devices.reclaim.cycles != 2) return error.MissingCycles;
                if (wick_enabled) {
                    if (devices.session.phase != .done) return error.GuestDisconnected;
                }
                if (fs_enabled) {
                    if (!wick_enabled and vm.fs.?.read_bytes == 0) return error.MissingFixtureRead;
                    if (wick_enabled and (cache_enabled or !@import("options").replay or @import("options").fail_start)) {
                        std.log.info("placement queued={d}", .{vm.fs.?.queued_reads});
                        std.log.info("Wick filesystem submissions={d}", .{vm.fs.?.submissions});
                    } else if (@import("options").incremental) {
                        std.log.info("cycle submissions={d}", .{vm.fs.?.submissions});
                    } else if (@import("options").tree_watch) {
                        std.log.info("VirtioFS live edits verified", .{});
                    } else if (@import("options").tree) {
                        std.log.info("tree vcpu_exits={d}/{d}", .{
                            exit_index + 1,
                            exit_count_max,
                        });
                        const visits = treeVisits();
                        const signals = vm.fs.?.submissions;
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
            .mmio => |access| {
                if (wick_enabled and devices.session.arrival_armed) {
                    const tx = access.address == 0x0a001050 and access.write == 1;
                    try deliverKill(devices, tx);
                    // Use the negotiated policy. Missing UIO downgrades
                    // the requested live replay to ordinary console credit.
                    if (devices.session.arrival_armed) devices.session.arrive();
                }
                if (bulk_start != null) profile.record(access);
                const value = try console.mmio(io, access);
                try vm.complete(value);
                // Linux 6.12.121 drivers/virtio/virtio.c, virtio_dev_shutdown,
                // resets devices before SYSTEM_OFF. Record completed work before
                // reset and only release handlers after the last RX frame.
                if (block_enabled and !wick_enabled and console.ready_at != null and !answered) {
                    try devices.control.verifyReply();
                    answered = true;
                }
                if (wick_enabled and devices.session.phase == .done and
                    devices.control.state == .waiting and devices.control.length == 0)
                {
                    devices.control.handler = null;
                    devices.control.sink = null;
                    devices.data.sink = null;
                }
            },
        }
    }
    return error.LinuxExitBudgetExceeded;
}

const Console = struct {
    vm: *Vm,
    idle_cpu: std.Io.Timestamp = .zero,
    sampled: bool = false,

    verified: bool = false,
    board: @import("wisp").Board = .{},
    line: [1024]u8 = undefined,
    line_len: usize = 0,
    ready_at: ?std.Io.Timestamp = null,

    fn sample(self: *Console, io: std.Io) !void {
        const start = self.ready_at orelse return error.NoReady;
        const cpu = self.idle_cpu.durationTo(std.Io.Clock.cpu_process.now(io));
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io));
        if (elapsed.toMilliseconds() < 240) return error.ShortIdle;
        const resident = try self.vm.residentBytes();
        std.log.info("idle_ns={d} cpu_ns={d} resident_bytes={d}", .{
            elapsed.toNanoseconds(), cpu.toNanoseconds(), resident,
        });
        self.sampled = true;
    }

    fn mmio(self: *Console, io: std.Io, access: Vm.Access) !u64 {
        const result = try self.board.access(self.vm, access);
        if (result.tx) |byte| try self.transmit(io, byte);
        return result.value;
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
                if (@import("options").fill_probe) {
                    std.log.info("fill ready_resident_mib={d}", .{try self.vm.residentBytes() / Vm.boot.mib});
                }
            }
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r\n"), "WISP_DISK_OK")) {
                if (!wick_enabled) self.ready_at = std.Io.Clock.awake.now(io);
                self.verified = true;
            }
            if (@import("options").idle_sample and !self.sampled) {
                const text = std.mem.trimEnd(u8, line, "\r\n");
                if (std.mem.eql(u8, text, "WISP_IDLE_DONE")) {
                    try self.sample(io);
                } else if (std.mem.eql(u8, text, "WISP_PID1_READY") or
                    std.mem.eql(u8, text, "WISP_DISK_OK"))
                {
                    self.idle_cpu = std.Io.Clock.cpu_process.now(io);
                }
            }
            if (byte == '\r' and self.line_len < self.line.len) return;
            if (@import("options").scale) {
                const stamp = hvf.clock_gettime_nsec_np(hvf.CLOCK_UPTIME_RAW);
                if (std.mem.indexOf(u8, line, "] peer ")) |at| {
                    const ns = std.fmt.parseInt(u64, std.mem.trimEnd(u8, line[at + 7 ..], "\r\n"), 10) catch return error.BadPeer;
                    std.log.info("peer_ns={d} at_ns={d}", .{ ns, stamp });
                    self.line_len = 0;
                    return;
                }
                if (std.mem.indexOf(u8, line, "] cycle published probes=") != null)
                    std.log.info("published_ns={d}", .{stamp});
                if (std.mem.indexOf(u8, line, "] cycle awake") != null)
                    std.log.info("awake_ns={d}", .{stamp});
            }
            if (@import("options").incremental and std.mem.indexOf(u8, line, "cycle ") != null) {
                if (std.mem.indexOf(u8, line, "cycle stag") != null or std.mem.indexOf(u8, line, "cycle repo") != null) {
                    std.log.info("mirror_resident={d}", .{try self.vm.residentBytes()});
                }
                const cpu = std.Io.Clock.cpu_process.now(io);
                const now = std.Io.Clock.awake.now(io);
                std.log.info("cycle_cpu_ns={d} wall_ns={d} requests={d} read_bytes={d}", .{
                    cpu.nanoseconds, now.nanoseconds, self.vm.fs.?.submissions, self.vm.fs.?.read_bytes,
                });
            }
            try std.Io.File.stdout().writeStreamingAll(io, line);
            self.line_len = 0;
        }
    }
};

fn deliverKill(devices: *Devices, tx: bool) !void {
    if (devices.control.state != .waiting) return;
    const bytes = try devices.session.independent(tx) orelse return;
    try devices.control.respond(bytes);
    if (devices.trial.reset_overlap) {
        try devices.control.write(.status, 0);
        return error.MissedControlReset;
    }
    try devices.vm.setInterrupt(35, devices.control.transport.interruptAsserted());
}

// Scale-only, single outstanding generation. The pipe reader borrows only
// Vm.interrupt. Console buffers and interrupt levels stay on the owner.
const Notifier = struct {
    const Publication = Export.Publication;
    vm: *Vm,
    pending: std.atomic.Value(u8) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    opened: bool = false,
    build: bool = false,
    preempt: bool = false,
    arrived: std.atomic.Value(u64) = .init(0),

    fn open(context: *anyopaque, line: []const u8, _: []u8) !usize {
        const self: *Notifier = @ptrCast(@alignCast(context));
        if (self.opened or !std.mem.eql(u8, line, "READY")) return error.BadHandshake;
        self.opened = true;
        return 0;
    }

    fn listen(self: *Notifier) void {
        var last: u8 = 0;
        var publication = Publication{};
        // The VM alarm bounds total lifetime. Short polls also bound join
        // when the run fails with the pipe writer still open.
        while (!self.stopping.load(.acquire)) {
            const raw = Export.awaitFixtureSignal(0, last, 25, self.preempt, self.build) catch |err| switch (err) {
                error.Timeout => blk: {
                    if (publication.armed != null) {
                        const now = hvf.clock_gettime_nsec_np(hvf.CLOCK_UPTIME_RAW);
                        break :blk publication.expire(now) orelse continue;
                    }
                    // A producer that promised a complete frame may stop
                    // sending. Fail closed after one idle poll. Never treat
                    // the remaining binary bytes as a control line.
                    const held = self.pending.load(.acquire);
                    if (held >= 129 and held <= 148 and
                        self.pending.cmpxchgStrong(held, 254, .acq_rel, .acquire) == null)
                    {
                        self.vm.interrupt();
                        return;
                    }
                    continue;
                },
                error.Cancelled => @as(u8, 255),
                else => @as(u8, 254),
            };
            const next = if (raw >= Publication.timeout or !self.build) raw else blk: {
                const now = hvf.clock_gettime_nsec_np(hvf.CLOCK_UPTIME_RAW);
                const result = publication.signal(raw, last, now) catch break :blk @as(u8, 254);
                break :blk result orelse continue;
            };
            if (next >= 129 and next <= 148) self.arrived.store(hvf.clock_gettime_nsec_np(hvf.CLOCK_UPTIME_RAW), .release);
            if (self.pending.cmpxchgStrong(0, next, .release, .monotonic) != null) {
                self.pending.store(254, .release);
                self.vm.interrupt();
                return;
            }
            self.vm.interrupt();
            if (next >= 254) return;
            if (next < 128) last = next;
        }
    }

    fn deliver(self: *Notifier, control: *Control, spi: u32) !void {
        if (!self.opened or control.state != .waiting or control.length != 0 or self.pending.load(.acquire) == 0) return;
        const next = self.pending.swap(0, .acquire);
        if (next == 254) return error.NotificationFailure;
        if (self.build and (next == Publication.timeout or next == Publication.cancel or
            Publication.isCompletion(next)))
        {
            const tag: u8 = switch (next) {
                Publication.timeout => '~',
                Publication.cancel => '}',
                else => '!' + (next - Publication.complete),
            };
            try control.respond(&.{ '1', ' ', 'P', ' ', '2', ' ', tag, '\n' });
            return self.vm.setInterrupt(spi, control.transport.interruptAsserted());
        }
        const code: u8 = if (next == 255) '!' else 'A' + next - 1;
        if (self.build) {
            var buffer: [32]u8 = undefined;
            const stale: []const u8 = if (next == 1) "1 G 1 A\n" else "";
            try control.respond(try std.fmt.bufPrint(&buffer, "{s}1 G 2 {c}\n", .{ stale, code }));
        } else try control.respond(&.{ code, '\n' });
        try self.vm.setInterrupt(spi, control.transport.interruptAsserted());
    }
};
