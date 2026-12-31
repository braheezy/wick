const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const wisp = b.addModule("wisp", .{
        .root_source_file = b.path("src/wisp/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const device_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/wisp/virtio/devices.h"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl }),
        .optimize = optimize,
    });
    const virtio_abi = b.createModule(.{ .root_source_file = device_headers.getOutput() });
    wisp.addImport("virtio_abi", virtio_abi);
    const transfer = b.addOptions();
    const wide = b.option(bool, "fs-wide", "Probe 1 MiB virtiofs reads") orelse false;
    const deep = b.option(bool, "fs-deep", "Double virtiofs queue depth") orelse false;
    transfer.addOption(bool, "wide", wide);
    transfer.addOption(bool, "deep", deep);
    wisp.addOptions("transfer", transfer);

    const groups = b.option(u16, "tree-groups", "Tree packages, 12 files each (1-384)") orelse 8;
    const tree_options = b.addOptions();
    tree_options.addOption(usize, "groups", groups);
    const pins = b.option(u8, "tree-pins", "Hold up to 120 source files open during tree walks") orelse 0;
    tree_options.addOption(usize, "pins", pins);
    const profile = b.option(bool, "tree-profile", "Time serial tree host and guest file operations") orelse false;
    tree_options.addOption(bool, "profile", profile);
    const tools = b.step("tree-tools", "Build native and ARM64 Linux tree benchmarks");
    for ([_]bool{ false, true }) |linux| {
        const runner = b.addExecutable(.{
            .name = if (linux) "tree-linux" else "tree-host",
            .root_module = b.createModule(.{
                .root_source_file = b.path("guest/tree.zig"),
                .target = if (linux) b.resolveTargetQuery(.{
                    .cpu_arch = .aarch64,
                    .os_tag = .linux,
                }) else b.graph.host,
                .optimize = .small,
            }),
        });
        runner.root_module.addOptions("tree_options", tree_options);
        tools.dependOn(&b.addInstallArtifact(runner, .{}).step);
    }
    const tree_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("guest/tree.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tree_tests.root_module.addOptions("tree_options", tree_options);
    const diagnostic = b.addExecutable(.{
        .name = "wisp-diagnostic",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wisp/diagnostic.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wisp", .module = wisp }},
        }),
    });
    b.installArtifact(diagnostic);

    const run = b.addRunArtifact(diagnostic);
    b.step("run", "Run the Wisp diagnostic").dependOn(&run.step);

    const block_bench = b.addExecutable(.{
        .name = "wisp-block-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wisp/block_bench.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    block_bench.root_module.addOptions("transfer", transfer);
    block_bench.root_module.addImport("virtio_abi", virtio_abi);
    const measure = b.addRunArtifact(block_bench);
    measure.stdio = .inherit;
    b.step("bench-block", "Measure split-ring block worker throughput and latency")
        .dependOn(&measure.step);

    // zig-cov test supplies both options. Keep instrumentation local to the test module.
    const coverage = b.option(bool, "coverage", "Instrument pure tests for zig-cov") orelse false;
    const runtime = b.option(std.Build.LazyPath, "coverage-rt", "Path to zig-cov-rt.o");
    const tests = b.addTest(.{
        .root_module = if (coverage) b.createModule(.{
            .root_source_file = b.path("src/wisp/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .fuzz = true,
        }) else wisp,
        .use_llvm = if (coverage) true else null,
    });
    if (coverage) {
        tests.root_module.addImport("virtio_abi", virtio_abi);
        tests.root_module.addOptions("transfer", transfer);
        if (runtime) |object| {
            tests.root_module.addObjectFile(object);
        } else {
            tests.step.dependOn(&b.addFail("Run zig-cov test to supply -Dcoverage-rt").step);
        }
    }
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run Wisp tests without hypervisor access").dependOn(&run_tests.step);
    const sources = &[_][]const u8{ "build.zig", "src", "guest", "examples" };
    const fmt = b.addFmt(.{
        .paths = b.pathList(sources ++ &[_][]const u8{"build.zig.zon"}),
        .check = true,
    });
    const check = b.step("check", "Check formatting and run pure tests");
    const layout = b.step("wick-layout", "Keep Wick implementation files in subsystem directories");
    checkWickLayout(b, layout) catch |err| {
        layout.dependOn(&b.addFail(b.fmt("Cannot inspect " ++ wick_dir ++ "/: {t}", .{err})).step);
    };
    check.dependOn(layout);
    const cache_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = wickRoot(b, .cache),
        .target = target,
        .optimize = optimize,
    }) });
    check.dependOn(&b.addRunArtifact(cache_tests).step);
    check.dependOn(&fmt.step);
    check.dependOn(&b.addRunArtifact(tree_tests).step);
    check.dependOn(&block_bench.step);
    check.dependOn(&run_tests.step);
    const lint = b.addSystemCommand(&[_][]const u8{"zlint"} ++ sources);
    b.step("lint", "Lint handwritten Zig with ZLint").dependOn(&lint.step);
    const complexity = b.addSystemCommand(&.{ "python3", "-B" });
    const metric = b.path("src/wick/harness/complexity.py");
    complexity.addFileArg(metric);
    complexity.addArgs(sources);
    const budgets = b.addSystemCommand(&.{ "python3", "-B" });
    budgets.addFileArg(metric);
    budgets.addArg("--check");
    const quality = b.step("wick-quality", "Run check and enforce Wick function complexity limits");
    const cli_drift = b.addSystemCommand(&.{ "python3", "-B" });
    cli_drift.addFileArg(b.path("src/wick/compat/generate.py"));
    cli_drift.addArg("--check");
    const compat_check = b.step("wick-compat-check", "Check offline compatibility inventories and docs");
    compat_check.dependOn(&cli_drift.step);
    const compat_tests = b.addSystemCommand(&.{ "python3", "-B" });
    compat_tests.addFileArg(b.path("src/wick/compat/report_test.py"));
    compat_check.dependOn(&compat_tests.step);
    const compat = b.addSystemCommand(&.{ "python3", "-B" });
    compat.addFileArg(b.path("src/wick/compat/report.py"));
    b.step("wick-compat", "Show compatibility summary").dependOn(&compat.step);
    const compat_docs = b.addSystemCommand(&.{ "python3", "-B" });
    compat_docs.addFileArg(b.path("src/wick/compat/report.py"));
    compat_docs.addArg("--check");
    compat_check.dependOn(&compat_docs.step);
    const compat_report = b.addSystemCommand(&.{ "python3", "-B" });
    compat_report.addFileArg(b.path("src/wick/compat/report.py"));
    compat_report.addArg("--output");
    b.step("wick-compat-report", "Write Markdown and JSON compatibility reports").dependOn(&compat_report.step);
    quality.dependOn(compat_check);
    quality.dependOn(check);
    quality.dependOn(&budgets.step);
    b.step("complexity", "Report Zig function complexity with Lizard").dependOn(&complexity.step);
    const report = b.addSystemCommand(&.{ "zig-cov", "test" });
    b.step("coverage", "Report pure test coverage with zig-cov").dependOn(&report.step);

    const smoke = b.step("hvf-smoke", "Sign and run the Hypervisor.framework lifecycle probe");
    const linux_smoke = b.step("linux-smoke", "Boot an uncompressed ARM64 Linux Image");
    const protocol = b.addExecutable(.{
        .name = "buildkit-protocol",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wick/buildkit/generate.zig"),
            .target = b.graph.host,
        }),
    });
    const wire = b.addRunArtifact(protocol).captureStdOut(.{ .basename = "buildkit.zig" });
    const protocol_module = b.createModule(.{ .root_source_file = wire });
    addKernel(b, protocol_module, target);
    if (target.result.os.tag != .macos or target.result.cpu.arch != .aarch64) {
        const unsupported = b.addFail("hvf-smoke requires an Apple Silicon macOS target");
        smoke.dependOn(&unsupported.step);
        linux_smoke.dependOn(&unsupported.step);
        return;
    }

    const managed_profile = b.option(bool, "managed", "Enable the complete Wick runtime profile") orelse false;
    const nat = b.option(bool, "wick-nat", "Enable Wick IPv4 through libslirp") orelse managed_profile;
    const generated_bindings = hostBindings(b, .hvf);
    const bindings = b.createModule(.{ .root_source_file = generated_bindings });
    const libslirp = @import("src/wick/network/slirp/library.zig").build(b, target, optimize);
    const slirp = wickSlirp(b, target, optimize, libslirp);
    const generate_hvf = b.step("hvf-bindings", "Generate Zig bindings from the selected macOS SDK");
    generated_bindings.addStepDependencies(generate_hvf);
    wisp.addImport("hvf", bindings);
    wisp.linkFramework("Hypervisor", .{});
    wisp.link_libc = true;
    if (coverage) {
        tests.root_module.addImport("hvf", bindings);
        tests.root_module.linkFramework("Hypervisor", .{});
    }
    const client_options: std.Build.Module.CreateOptions = .{
        .root_source_file = wickRoot(b, .client),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = bindings }},
    };
    const client = b.addExecutable(.{ .name = "wick", .root_module = b.createModule(client_options) });
    const client_tests = b.addTest(.{ .root_module = b.createModule(client_options) });
    const yaml = b.dependency("zig_yaml", .{ .target = target, .optimize = optimize });
    const libxev = b.dependency("libxev", .{});
    const release = b.addOptions();
    release.addOption([]const u8, "version", b.option([]const u8, "wick-version", "Wick release version") orelse @import("build.zig.zon").version);
    const watch_events = b.createModule(.{ .root_source_file = hostBindings(b, .events) });
    // Zig skips native SDK discovery with an explicit macOS deployment target.
    // Keep SDK paths off the Linux guest and host build tools.
    if (target.query.os_tag == .macos) {
        if (b.graph.environ_map.get("SDKROOT")) |sdk| {
            const root: std.Build.LazyPath = .{ .cwd_relative = sdk };
            libslirp.library.root_module.addSystemIncludePath(root.path(b, "usr/include"));
            for ([_]*std.Build.Module{ wisp, watch_events }) |module| {
                module.addLibraryPath(root.path(b, "usr/lib"));
                module.addSystemFrameworkPath(root.path(b, "System/Library/Frameworks"));
            }
        }
    }
    watch_events.linkFramework("CoreServices", .{});
    watch_events.linkFramework("CoreFoundation", .{});
    const feed = b.createModule(.{ .root_source_file = b.path("src/wick/host/Feed.zig") });
    feed.addImport("events", watch_events);
    const compose_fields = addCompose(b, client, check);
    for ([_]*std.Build.Module{ client.root_module, client_tests.root_module }) |module| {
        module.addOptions("release", release);
        module.addImport("yaml", yaml.module("yaml"));
        module.addImport("watch_feed", feed);
        module.addImport("compose_fields", compose_fields);
        module.addImport("buildkit", protocol_module);
    }
    const install_client = b.step("wick-client", "Install the native Wick client");
    install_client.dependOn(&b.addInstallArtifact(client, .{}).step);
    install_client.dependOn(&b.addInstallFile(b.path("NOTICE"), "share/wick/NOTICE").step);
    install_client.dependOn(&b.addInstallFile(yaml.path("LICENSES/MIT.txt"), "share/wick/LICENSE.zig-yaml").step);
    install_client.dependOn(&b.addInstallFile(libxev.path("LICENSE"), "share/wick/LICENSE.libxev").step);
    check.dependOn(&client.step);
    const zlib = b.createModule(.{ .root_source_file = hostBindings(b, .wick_zlib), .target = target });
    zlib.linkSystemLibrary("z", .{ .use_pkg_config = .no });
    // Compose pulls bring image and engine tests into the client test graph.
    const xev = libxev.module("xev");
    client_tests.root_module.addImport("xev", xev);
    client_tests.root_module.addImport("zlib", zlib);
    check.dependOn(&b.addRunArtifact(client_tests).step);
    const pull = b.addExecutable(.{
        .name = "wick-pull",
        .root_module = b.createModule(.{
            .root_source_file = wickRoot(b, .pull),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    pull.root_module.addImport("zlib", zlib);
    const download = b.addRunArtifact(pull);
    download.addPassthruArgs();
    download.stdio = .inherit;
    b.step("wick-pull", "Pull a Linux ARM64 Docker Hub image into a Wick store")
        .dependOn(&download.step);
    check.dependOn(&pull.step);
    const workspace_bench = b.addExecutable(.{
        .name = "wick-workspace-bench",
        .root_module = b.createModule(.{
            .root_source_file = wickRoot(b, .workspace_bench),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "c", .module = bindings }},
        }),
    });
    check.dependOn(&workspace_bench.step);
    const measure_workspace = b.addSystemCommand(&.{ "python3", "-B" });
    measure_workspace.addFileArg(b.path("src/wick/harness/workspace_bench.py"));
    measure_workspace.addArtifactArg(workspace_bench);
    measure_workspace.stdio = .inherit;
    b.step("workspace-bench", "Measure native discovery and WR01 processing at 100,000 files")
        .dependOn(&measure_workspace.step);

    // The server imports the mount policy and its pure tests.
    const server_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = wickRoot(b, .server),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = bindings }},
    }) });
    server_tests.root_module.addOptions("release", release);
    server_tests.root_module.addImport("xev", xev);
    server_tests.root_module.addImport("zlib", zlib);
    check.dependOn(&b.addRunArtifact(server_tests).step);
    const export_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wick/host/Export.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "hvf", .module = bindings },
                .{ .name = "wisp", .module = wisp },
            },
        }),
    });
    const run_exports = b.addRunArtifact(export_tests);
    check.dependOn(&run_exports.step);
    b.step("test-export", "Test macOS read-only exports without a VM")
        .dependOn(&run_exports.step);
    const assemble = b.addSystemCommand(&.{
        "/usr/bin/xcrun", "clang", "-target", "aarch64-none-elf", "-c",
    });
    assemble.addFileArg(b.path("tests/fixtures/guest_exit.S"));
    assemble.addArg("-o");
    const fixture_object = assemble.addOutputFileArg("guest_exit.o");
    const extract = b.addSystemCommand(&.{ b.graph.zig_exe, "objcopy", "-O", "binary" });
    extract.addFileArg(fixture_object);
    const fixture_binary = extract.addOutputFileArg("guest_exit.bin");
    const probe = b.addExecutable(.{
        .name = "wisp-hvf-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wisp/hvf/smoke.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "hvf", .module = bindings },
                .{ .name = "wisp", .module = wisp },
            },
        }),
    });
    probe.root_module.addAnonymousImport("guest_exit", .{ .root_source_file = fixture_binary });
    probe.root_module.linkFramework("Hypervisor", .{});

    smoke.dependOn(&signedRun(b, signProbe(b, probe)).step);

    const replay = b.option(bool, "wick-replay", "Replay Wick lifecycle") orelse false;
    const wick = b.option(bool, "wick", "Run the Wick Docker CLI fixture") orelse managed_profile;
    const options = b.addOptions();
    if (wick and replay) linux_smoke.dependOn(&b.addFail("Choose wick or wick-replay").step);
    const idle = b.option(bool, "idle-sample", "Measure 250 ms of guest idle after readiness") orelse false;
    options.addOption(bool, "idle_sample", idle);
    const recovery = b.option(bool, "vm-recovery", "Check VM rollback and drain before boot") orelse false;
    options.addOption(bool, "vm_recovery", recovery);
    options.addOption(bool, "wick", wick or replay);
    options.addOption(bool, "replay", replay);
    const seed = b.option([]const u8, "wick-cache", "Read-only 16 MiB empty ext4 seed for the two-boot Wick replay");
    const network = b.option(bool, "wick-net", "Exercise a host-local UDP service during cache replay") orelse false;
    if (network and (seed == null or !replay)) linux_smoke.dependOn(&b.addFail("wick-net requires wick-cache and wick-replay").step);
    const balloon = b.option(bool, "balloon", "Run two idle RAM cycles in the Wick network replay") orelse false;
    if (balloon and !network) linux_smoke.dependOn(&b.addFail("balloon requires wick-net").step);
    options.addOption(bool, "balloon", balloon);
    options.addOption(bool, "network", network);
    options.addOption(bool, "nat", nat);
    const volumes = b.option(bool, "wick-volumes", "Attach a persistent Wick ext4 disk") orelse managed_profile;
    options.addOption(bool, "volumes", volumes);
    const block = volumes or (b.option(bool, "block", "Check Virtio block across two boots") orelse false) or seed != null;
    options.addOption(bool, "cache", seed != null);
    options.addOption(bool, "block", block);
    const root: ?[]const u8 = b.option([]const u8, "fs-root", "Absolute read-only VirtioFS smoke directory") orelse
        if (managed_profile) @as(?[]const u8, "/") else null;
    const scale = b.option(bool, "scale", "Measure native host discovery at three sizes") orelse false;
    options.addOption(bool, "scale", scale);
    const discovery = b.option(bool, "discovery", "Measure independent host edits") orelse false;
    const cycles_enabled = b.option(bool, "incremental", "Enable the edit/build benchmark");
    const incremental = scale or discovery or (cycles_enabled orelse false);
    options.addOption(bool, "discovery", discovery);
    options.addOption(bool, "incremental", incremental);
    const mount_fs = b.option(bool, "fs", "Mount the VirtioFS fixture") orelse false;
    const fs = incremental or mount_fs or root != null or seed != null;
    const walk_tree = b.option(bool, "tree", "Run the developer tree workload") orelse managed_profile;
    const tree = incremental or walk_tree;
    if (tree and root == null and !incremental) {
        linux_smoke.dependOn(&b.addFail("Pass -Dfs-root pointing to a tree-host fixture").step);
    }
    const attrs = b.option(bool, "tree-attrs", "Trial 1 ms attribute validity during tree walks");
    const watch = b.option(bool, "tree-watch", "Verify live edits") orelse false;
    if (watch and !tree) linux_smoke.dependOn(&b.addFail("tree-watch requires -Dtree=true").step);
    const plus = b.option(bool, "tree-plus", "Request READDIRPLUS during tree walks") orelse false;
    const entries = b.option(bool, "tree-entries", "Trial 1 ms name validity") orelse false;
    if (!tree and (plus or entries)) {
        linux_smoke.dependOn(&b.addFail("Directory trials require -Dtree=true").step);
    }
    const parallel = b.option(bool, "tree-parallel", "Run two concurrent tree walks") orelse false;
    if (parallel and (!tree or watch)) {
        linux_smoke.dependOn(&b.addFail("tree-parallel requires tree without tree-watch").step);
    }
    if (profile and (!tree or parallel or watch)) {
        linux_smoke.dependOn(&b.addFail("tree-profile requires serial tree without tree-watch").step);
    }
    const filter = b.option(bool, "tree-filter", "Check cached paths before speculative opens under pressure") orelse plus;
    if (filter and !plus) linux_smoke.dependOn(&b.addFail("tree-filter requires tree-plus").step);
    const handoff = b.option(bool, "tree-handoff", "Measure VirtioFS handoff by opcode") orelse false;
    const intermittent = b.option(bool, "wick-intermittent", "Pause 50 ms between walks") orelse false;
    // The 6l comparison covers only fresh names with short-lived attributes.
    const poll_after_request = intermittent and !entries and !plus and (attrs orelse false);
    const spin_override = b.option(u12, "tree-spin", "Worker polls per wake (0..4095, 0 parks)");
    const spin = spin_override orelse @as(u12, if (poll_after_request) 2048 else 0);
    options.addOption(u12, "project_spin", spin_override orelse 2048);
    if ((handoff or spin != 0) and !tree) linux_smoke.dependOn(&b.addFail("worker trials require tree").step);
    options.addOption(bool, "tree_handoff", handoff);
    const local_status = b.option(bool, "fs-local-status", "Read FS IRQ status on the vCPU");
    options.addOption(bool, "fs_local_status", local_status orelse false);
    options.addOption(u12, "tree_spin", spin);
    const refresh = b.option(bool, "tree-refresh", "Keep verified cached names valid under pressure") orelse false;
    if (refresh and !entries) linux_smoke.dependOn(&b.addFail("tree-refresh requires tree-entries").step);
    options.addOption(bool, "tree_refresh", refresh);
    const reuse = b.option(bool, "tree-reuse", "Trial 100 us demand file entries under pressure") orelse false;
    if (reuse and !entries) linux_smoke.dependOn(&b.addFail("tree-reuse requires tree-entries").step);
    options.addOption(bool, "tree_reuse", reuse);
    options.addOption(bool, "tree_filter", filter);
    options.addOption(bool, "tree_profile", profile);
    const fail_start = b.option(bool, "wick-fail-start", "Replay an exec failure after mounting") orelse false;
    if (fail_start and (!replay or !tree or watch)) linux_smoke.dependOn(&b.addFail("wick-fail-start requires wick-replay and a timed tree").step);
    if (network and fail_start) linux_smoke.dependOn(&b.addFail("wick-net requires a successful cache start").step);
    options.addOption(bool, "fail_start", fail_start);
    if ((wick or replay) and fs and (!tree or parallel)) linux_smoke.dependOn(&b.addFail("Wick exports require a serial tree").step);
    if (intermittent and (!(wick or replay) or !tree or watch)) linux_smoke.dependOn(&b.addFail("wick-intermittent requires a timed Wick tree").step);
    if (seed != null and (!replay or !tree or intermittent or parallel or profile)) {
        linux_smoke.dependOn(&b.addFail("wick-cache requires serial wick-replay with tree and no tree-profile or intermittent").step);
    }
    options.addOption(bool, "intermittent", intermittent);
    options.addOption(bool, "tree_parallel", parallel);
    options.addOption(bool, "tree_plus", plus);
    options.addOption(bool, "tree_entries", entries);
    options.addOption(bool, "tree_watch", watch);
    options.addOption(bool, "tree_attrs", tree and (attrs orelse incremental));
    options.addOption(bool, "tree", tree);
    options.addOption(bool, "host_fs", incremental or root != null or seed != null);
    options.addOption(bool, "fs", fs);
    const init = b.addExecutable(.{
        .name = "init",
        .root_module = b.createModule(.{
            .root_source_file = b.path("guest/init.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                // Wick runs on Apple Silicon. Let std.crypto use ARM SHA-256
                // instructions when verifying each unpacked layer in the guest.
                .cpu_features_add = if (wick) std.Target.aarch64.featureSet(&.{.sha2}) else .empty,
            }),
            .optimize = .small,
        }),
    });
    const module_path = b.option([]const u8, "fs-module", "Uncompressed guest virtiofs.ko");
    options.addOption(bool, "fs_module", module_path != null);
    if (module_path) |path| {
        init.root_module.addAnonymousImport("virtiofs_ko", .{
            .root_source_file = .{ .cwd_relative = path },
        });
    }
    const uio = b.option([]const u8, "uio-module", "Guest Linux uio.ko");
    const platform = b.option([]const u8, "uio-platform", "Guest Linux uio_pdrv_genirq.ko");
    if ((uio == null) != (platform == null))
        init.step.dependOn(&b.addFail("Supply both uio-module and uio-platform").step);
    options.addOption(bool, "uio_modules", uio != null and platform != null);
    if (uio != null and platform != null) {
        init.root_module.addAnonymousImport("uio_ko", .{
            .root_source_file = .{ .cwd_relative = uio.? },
        });
        init.root_module.addAnonymousImport("uio_platform_ko", .{
            .root_source_file = .{ .cwd_relative = platform.? },
        });
    }
    init.root_module.addOptions("options", options);
    init.root_module.addOptions("tree_options", tree_options);
    const guest_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/wick/abi/guest_abi.h"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl }),
        .optimize = optimize,
    });
    const agent = b.createModule(.{ .root_source_file = wickRoot(b, .agent) });
    const lifecycle = b.option(bool, "wick-lifecycle", "Trace guest image completion at shutdown") orelse false;
    const diagnostics = b.addOptions();
    const parity = b.option(bool, "wick-parity", "Use two CPUs and 8 GiB for Wick benchmarks") orelse managed_profile;
    const Fill = enum { sparse, host, guest, both };
    const fill = b.option(Fill, "wick-fill", "2 GiB first-touch control for the Wick cache probe");
    if (fill != null and (!parity or !volumes)) {
        init.step.dependOn(&b.addFail("wick-fill requires wick-parity and wick-volumes").step);
    }
    options.addOption(bool, "fill_probe", fill != null);
    options.addOption(bool, "fill_host", fill == .host or fill == .both);
    options.addOption(bool, "fill_guest", fill == .guest or fill == .both);
    const readahead = b.option(
        u16,
        "wick-readahead-kib",
        "Guest VirtioFS read-ahead in KiB (0 keeps INIT)",
    ) orelse @as(u16, if (parity and volumes) 512 else 0);
    if (readahead > 4096 or readahead % 4 != 0)
        init.step.dependOn(&b.addFail("wick-readahead-kib requires 0..4096 in 4 KiB steps").step);
    diagnostics.addOption(u16, "readahead_kib", readahead);
    diagnostics.addOption(bool, "lifecycle", lifecycle);
    agent.addOptions("diagnostics", diagnostics);
    agent.addImport("guest_abi", b.createModule(.{ .root_source_file = guest_headers.getOutput() }));
    init.root_module.addImport("agent", agent);
    const guest_check = b.step("wick-guest-check", "Cross-compile Wick guest userspace with -Dwick=true");
    if (wick) {
        guest_check.dependOn(&init.step);
    } else {
        guest_check.dependOn(&b.addFail("Pass -Dwick=true to include the Wick guest agent").step);
    }
    const archive = b.addExecutable(.{
        .name = "wisp-initramfs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("guest/archive.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    addEmbedExample(b, wisp, target, optimize, archive, recovery);
    const builder = addBuilder(b, wisp, slirp, target, optimize, archive);
    builder.dependOn(&b.addInstallFile(libslirp.license, "share/wick/LICENSE.libslirp").step);
    const pack = b.addRunArtifact(archive);
    pack.addArtifactArg(init);
    if (wick or replay or scale) {
        const fixture = b.addExecutable(.{
            .name = "fixture",
            .root_module = b.createModule(.{
                .root_source_file = wickRoot(b, .fixture),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux }),
                .optimize = .small,
            }),
        });
        fixture.root_module.addOptions("options", options);
        const workload = b.createModule(.{ .root_source_file = b.path("guest/tree.zig") });
        workload.addOptions("tree_options", tree_options);
        fixture.root_module.addImport("tree", workload);
        pack.addArtifactArg(fixture);
    }
    const initramfs = pack.captureStdOut(.{ .basename = "initramfs.cpio" });

    const dtc = b.addSystemCommand(&.{ "dtc", "-I", "dts", "-O", "dtb", "-o" });
    const single_cpu = b.option(bool, "wick-single-cpu", "Keep the Wick parity RAM size and use one CPU") orelse false;
    const cpus: u8 = if (parity and !single_cpu) 2 else 1;
    const boot = @import("src/wisp/boot_layout.zig");
    const ram_mib: u16 = if (fill != null) 2048 else if (parity) 8192 else boot.default_mib;
    const memory = boot.calculate(ram_mib) catch unreachable;
    options.addOption(u8, "cpus", cpus);
    options.addOption(u16, "ram_mib", ram_mib);
    diagnostics.addOption(u16, "ram_mib", ram_mib);
    const dtb = dtc.addOutputFileArg("wisp.dtb");
    dtc.addFileArg(b.path(if (incremental) "guest/incremental.dts" else "guest/platform.dts"));
    if (incremental) dtc.addFileInput(b.path("guest/platform.dts"));
    const ring_dtc = b.addSystemCommand(&.{ "dtc", "-I", "dts", "-O", "dtb", "-o" });
    const ring_dtb = ring_dtc.addOutputFileArg("ring.dtb");
    ring_dtc.addFileArg(b.path("guest/ring.dts"));
    ring_dtc.addFileInput(b.path("guest/platform.dts"));

    const linux_probe = b.addExecutable(.{
        .name = "wisp-linux-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wick/host/launcher.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "hvf", .module = bindings },
                .{ .name = "wisp", .module = wisp },
            },
        }),
    });
    if (single_cpu and !parity)
        linux_probe.step.dependOn(&b.addFail("wick-single-cpu requires wick-parity").step);
    if (parity and (!wick or incremental or balloon or replay))
        linux_probe.step.dependOn(&b.addFail("wick-parity requires a live Wick guest").step);
    if (volumes and (!wick or replay or !tree or seed != null or parallel or watch)) {
        const fail = b.addFail("wick-volumes needs -Dwick=true -Dtree=true with serial image staging");
        linux_probe.step.dependOn(&fail.step);
    }
    if (nat) {
        if (!wick or replay or !tree) {
            const fail = b.addFail("wick-nat requires -Dwick=true -Dtree=true without replay");
            linux_probe.step.dependOn(&fail.step);
        }
    }
    linux_probe.root_module.addOptions("options", options);
    if (recovery) linux_probe.root_module.addImport("recovery", recoveryModule(b, wisp));
    const tree_module = b.createModule(.{ .root_source_file = b.path("guest/tree.zig") });
    tree_module.addOptions("tree_options", tree_options);
    linux_probe.root_module.addImport("tree", tree_module);
    linux_probe.root_module.addImport("wick", b.createModule(.{
        .root_source_file = wickRoot(b, .server),
        .imports = &.{
            .{ .name = "release", .module = release.createModule() },
            .{ .name = "c", .module = if (nat) slirp else bindings },
            .{ .name = "zlib", .module = zlib },
            .{ .name = "xev", .module = xev },
        },
    }));
    linux_probe.root_module.addAnonymousImport("initramfs", .{ .root_source_file = initramfs });
    const ring_tree = if (parity) boardTree(b, cpus, memory, .ring) else ring_dtb;
    const guest_tree = if (parity) boardTree(b, cpus, memory, .wick) else dtb;
    linux_probe.root_module.addAnonymousImport("stream_lock", .{
        .root_source_file = b.path("guest/kernel/stream.sha256"),
    });
    linux_probe.root_module.addAnonymousImport("generation_lock", .{
        .root_source_file = b.path("guest/kernel/generation.sha256"),
    });
    linux_probe.root_module.addAnonymousImport("ring_dtb", .{ .root_source_file = ring_tree });
    linux_probe.root_module.addAnonymousImport("dtb", .{ .root_source_file = guest_tree });
    const managed = wick and volumes and nat and parity and tree and !replay;
    options.addOption(bool, "managed", managed);
    if (managed) for (1..boot.max_cpus + 1) |n| {
        for ([_]u16{ 2048, 4096, 8192 }) |size| {
            const tree_name = b.fmt("managed-{d}-{d}", .{ n, size });
            const machine_layout = boot.calculate(size) catch unreachable;
            linux_probe.root_module.addAnonymousImport(tree_name, .{ .root_source_file = boardTree(b, @intCast(n), machine_layout, .ring) });
        }
    };
    const signed_linux = signProbe(b, linux_probe);
    const helpers = b.step("wick-components", "Install Wick and signed helpers without Linux images");
    helpers.dependOn(install_client);
    helpers.dependOn(builder);
    if (managed and root != null) {
        helpers.dependOn(&b.addInstallFile(signed_linux, "libexec/wick-engine").step);
    } else helpers.dependOn(&b.addFail("Use -Dmanaged for Wick runtime builds").step);
    const installed = b.step("wick-runtime", "Install Wick, signed helpers and kernels (-Dmanaged)");
    installed.dependOn(helpers);
    installKernels(b, installed);
    const monitor = b.step("wick-monitor-test", "Exercise the ARM64 Datadog checks on a disposable pool");
    if (wick and parity and tree and root != null and !volumes and !nat) {
        const test_agent = b.addSystemCommand(&.{ "python3", "-B" });
        test_agent.addFileArg(b.path("src/wick/monitor/test.py"));
        test_agent.addFileArg(signed_linux);
        test_agent.addArtifactArg(client);
        test_agent.addArg(root.?);
        test_agent.addPassthruArgs();
        test_agent.stdio = .inherit;
        monitor.dependOn(&test_agent.step);
    } else monitor.dependOn(&b.addFail("Use -Dwick=true -Dwick-parity=true -Dtree=true -Dfs-root=...").step);
    const stack = b.step("wick-compose-stack", "Exercise native Compose on disposable pool VMs");
    if (wick and nat and volumes and tree and root != null and !replay) {
        const test_stack = b.addSystemCommand(&.{ "python3", "-B" });
        test_stack.addFileArg(b.path("src/wick/compose/stack.py"));
        test_stack.addFileArg(signed_linux);
        test_stack.addArtifactArg(client);
        test_stack.addArg(root.?);
        if (parity) test_stack.addArg("--scale");
        test_stack.addPassthruArgs();
        test_stack.stdio = .inherit;
        stack.dependOn(&test_stack.step);
    } else {
        const msg = "Use -Dwick=true -Dwick-nat=true -Dwick-volumes=true -Dtree=true -Dfs-root=...";
        stack.dependOn(&b.addFail(msg).step);
    }
    const run_linux = signedRun(b, signed_linux);
    if (wick or watch) run_linux.stdio = .inherit;
    if (root) |path| run_linux.addArg(path);
    if (seed) |path| run_linux.addArg(path);
    run_linux.addPassthruArgs();
    linux_smoke.dependOn(&run_linux.step);

    const compose_bench = b.step("wick-compose-bench", "Measure Compose scaling on a disposable pool VM");
    const cli = b.step("wick-cli", "Exercise foreground and detached runs with the installed Docker CLI");
    if (wick and !replay and (!fs or (tree and root != null)) and (!block or volumes) and seed == null) {
        const test_cli = b.addSystemCommand(&.{ "python3", "-B" });
        test_cli.addFileArg(b.path("src/wick/harness/cli_test.py"));
        test_cli.addFileArg(signed_linux);
        if (root) |path| {
            const demo = b.addExecutable(.{ .name = "wick-command", .root_module = b.createModule(.{
                .root_source_file = wickRoot(b, .command_test),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux }),
                .optimize = .small,
            }) });
            test_cli.addArg("--image-test");
            test_cli.addArg(path);
            test_cli.addArtifactArg(demo);
            if (parity and tree and !volumes and !nat) {
                const measure_compose = b.addSystemCommand(&.{ "python3", "-B" });
                measure_compose.addFileArg(b.path("src/wick/harness/compose_bench.py"));
                measure_compose.addFileArg(signed_linux);
                measure_compose.addArtifactArg(client);
                measure_compose.addArtifactArg(demo);
                measure_compose.addArg(path);
                measure_compose.addPassthruArgs();
                measure_compose.stdio = .inherit;
                compose_bench.dependOn(&measure_compose.step);
            }
        }
        test_cli.addPassthruArgs();
        test_cli.stdio = .inherit;
        cli.dependOn(&test_cli.step);
    } else {
        cli.dependOn(&b.addFail("Use -Dwick=true with default VM settings").step);
    }

    if (compose_bench.dependencies.items.len == 0) {
        const msg = "Use -Dwick=true -Dtree=true -Dwick-parity=true -Dfs-root=...";
        compose_bench.dependOn(&b.addFail(msg).step);
    }

    const cache_bench = b.step("cache-bench", "Verify cold, warm, restarted and edited Wick cache workloads");
    if (seed != null and root == null and replay and !wick and tree and watch and
        !profile and !handoff and !parallel and !intermittent and !fail_start)
    {
        const run_cache = b.addSystemCommand(&.{"python3"});
        run_cache.addFileArg(b.path("src/wick/harness/cache_bench.py"));
        run_cache.addFileArg(signed_linux);
        run_cache.addArg(seed.?);
        run_cache.addPassthruArgs();
        run_cache.stdio = .inherit;
        cache_bench.dependOn(&run_cache.step);
    } else {
        cache_bench.dependOn(&b.addFail("cache-bench requires wick-cache, wick-replay, tree and tree-watch without fs-root or other trials").step);
    }

    const net_bench = b.step("net-bench", "Compare local UDP and guest loopback during Wick cache replay");
    if (network and seed != null and root == null and replay and !wick and tree and !watch and
        !profile and !handoff and !parallel and !intermittent and !fail_start)
    {
        const run_net = b.addSystemCommand(&.{ "python3", "-B" });
        run_net.addFileArg(b.path("src/wick/harness/net_bench.py"));
        run_net.addFileArg(signed_linux);
        run_net.addArg(seed.?);
        run_net.addPassthruArgs();
        run_net.stdio = .inherit;
        net_bench.dependOn(&run_net.step);
    } else {
        net_bench.dependOn(&b.addFail("net-bench requires wick-net, wick-cache, wick-replay and tree without fs-root or other trials").step);
    }

    const bulk_bench = b.step("bulk-bench", "Compare Wick bulk and mixed workloads");
    const Suite = enum { ports, all, adaptive, interrupt, independent, clients, connected };
    const suite = b.option(
        Suite,
        "bulk-policy",
        "Compare ports, ring policies or cancellation strategies",
    ) orelse .ports;
    const rounds = b.option(u8, "bulk-rounds", "Matched bulk benchmark rounds per mode") orelse 6;
    if (!balloon and seed != null and root == null and replay and !wick and tree and !watch and
        !profile and !handoff and !parallel and !intermittent and !fail_start and
        (!recovery or suite == .clients or suite == .connected))
    {
        const compare = b.addSystemCommand(&.{ "python3", "-B" });
        compare.addFileArg(b.path("src/wick/harness/bulk_bench.py"));
        compare.addFileArg(signed_linux);
        compare.addArg(seed.?);
        compare.addArg(if (network) "mixed" else "bulk");
        compare.addArg(@tagName(suite));
        compare.addArg(if (recovery) "reset" else "normal");
        compare.addArg(b.fmt("{d}", .{rounds}));
        compare.addPassthruArgs();
        compare.stdio = .inherit;
        bulk_bench.dependOn(&compare.step);
    } else {
        const message = "bulk-bench needs wick-cache, wick-replay, tree and no fs-root or balloon";
        bulk_bench.dependOn(&b.addFail(message).step);
    }

    const edits = b.step("edit-test", "Check immediate shared source visibility and cache keys");
    const streams = b.step("stream-test", "Check source-driven Wick output and EOF");
    const schedule_timing = b.step("schedule-bench", "Compare Wick scheduler readiness policies");
    const schedule = b.step("schedule-test", "Drive independent jobs in a warm Wick guest");
    const pairs = b.option(bool, "socket-pairs", "Supply preconnected Unix clients") orelse false;
    if (seed != null and root == null and tree and replay and !wick and !balloon and
        !watch and !parallel and !intermittent and !fail_start)
    {
        const schedule_run = b.addSystemCommand(&.{ "python3", "-B" });
        schedule_run.addFileArg(b.path("src/wick/harness/schedule_test.py"));
        schedule_run.addFileArg(signed_linux);
        schedule_run.addArg(seed.?);
        schedule_run.addArg(if (pairs) "connected" else "named");
        schedule_run.addArg(if (network) "mixed" else "source");
        schedule_run.addArg(if (recovery) "reset" else "normal");
        schedule_run.addPassthruArgs();
        schedule_run.stdio = .inherit;
        schedule.dependOn(&schedule_run.step);
        const schedule_compare = b.addSystemCommand(&.{ "python3", "-B" });
        schedule_compare.addFileArg(b.path("src/wick/harness/schedule_bench.py"));
        schedule_compare.addFileArg(signed_linux);
        schedule_compare.addArg(seed.?);
        schedule_compare.addArg(if (pairs) "connected" else "named");
        schedule_compare.addArg(if (network) "mixed" else "source");
        schedule_compare.addArg(b.fmt("{d}", .{rounds}));
        schedule_compare.addPassthruArgs();
        schedule_compare.stdio = .inherit;
        if (recovery) {
            const reset = b.addFail("Use schedule-test for active reset");
            schedule_timing.dependOn(&reset.step);
            streams.dependOn(&reset.step);
            edits.dependOn(&reset.step);
        } else {
            for ([_]*std.Build.Step{ streams, edits }, [_][]const u8{ "src/wick/harness/stream_test.py", "src/wick/harness/edit_test.py" }) |step, script| {
                const stream_run = b.addSystemCommand(&.{ "python3", "-B" });
                stream_run.addFileArg(b.path(script));
                stream_run.addFileArg(signed_linux);
                stream_run.addArg(seed.?);
                stream_run.addArg(if (pairs) "connected" else "named");
                stream_run.addArg(b.fmt("{d}", .{groups}));
                stream_run.addArg(b.fmt("{d}", .{rounds}));
                stream_run.addPassthruArgs();
                stream_run.stdio = .inherit;
                step.dependOn(&stream_run.step);
            }
            schedule_timing.dependOn(&schedule_compare.step);
        }
    } else {
        const msg = "schedule-test needs wick-cache, wick-replay and tree without fs-root or balloon";
        streams.dependOn(&b.addFail(msg).step);
        edits.dependOn(&b.addFail(msg).step);
        schedule.dependOn(&b.addFail(msg).step);
        schedule_timing.dependOn(&b.addFail(msg).step);
    }

    const detector_module = b.createModule(.{
        .root_source_file = b.path("src/wick/host/TreeDetector.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "hvf", .module = bindings }},
    });
    const events = b.createModule(.{ .root_source_file = hostBindings(b, .events) });
    events.linkFramework("CoreServices", .{});
    events.linkFramework("CoreFoundation", .{});
    detector_module.addImport("events", events);
    if (wick and volumes) linux_probe.root_module.addImport("events", events);
    const detector = b.addExecutable(.{ .name = "tree-detector", .root_module = detector_module });
    check.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = detector_module })).step);
    const repository = b.step("repository-bench", "Compare native, guest-local and exported Git operations");
    const scaling = b.step("scale-bench", "Compare bounded native tree detectors");
    if (scale and !wick and !replay and !block and !parallel and !watch and
        !plus and !entries and !profile and !handoff and (attrs orelse true) and
        root == null and !network and !recovery and !idle and pins == 0 and !discovery)
    {
        const compare = b.addSystemCommand(&.{ "python3", "-B" });
        compare.addFileArg(b.path("guest/scale_bench.py"));
        compare.addArtifactArg(detector);
        compare.addFileArg(signed_linux);
        compare.addPassthruArgs();
        compare.stdio = .inherit;
        scaling.dependOn(&compare.step);
        const git = b.addSystemCommand(&.{ "python3", "-B" });
        git.addFileArg(b.path("guest/repository_bench.py"));
        git.addFileArg(signed_linux);
        git.addPassthruArgs();
        git.stdio = .inherit;
        repository.dependOn(&git.step);
    } else {
        repository.dependOn(&b.addFail("Use -Dscale=true with default VM settings").step);
        scaling.dependOn(&b.addFail("Use -Dscale=true with default VM settings").step);
    }

    const cycles = b.step("incremental-bench", "Compare local and shared incremental builds");
    const detect = b.step("discovery-bench", "Compare host change detection policies");
    const chosen = if (discovery) detect else cycles;
    const other = if (discovery) cycles else detect;
    const flags = "Use -Ddiscovery=true for discovery-bench or -Dincremental=true for incremental-bench";
    other.dependOn(&b.addFail(flags).step);
    if (incremental and !scale and groups == 8 and !wick and !replay and !block and !parallel and
        !watch and !plus and !entries and !profile and !handoff and (attrs orelse true) and
        root == null and !network and !recovery and !idle and pins == 0)
    {
        const compare = b.addSystemCommand(&.{ "python3", "-B" });
        const script = if (discovery) "guest/discovery_bench.py" else "guest/incremental_bench.py";
        compare.addFileArg(b.path(script));
        compare.addFileArg(signed_linux);
        compare.addArg(b.fmt("{d}", .{rounds}));
        compare.addPassthruArgs();
        compare.stdio = .inherit;
        chosen.dependOn(&compare.step);
    } else {
        chosen.dependOn(&b.addFail(flags ++ " with default tree and VM settings").step);
    }

    const lookup_bench = b.step("lookup-bench", "Compare fresh path lookup policies");
    const tree_bench = b.step("tree-bench", "Compare parked and polling VirtioFS workers");
    if (seed == null and !wick and !fail_start and tree and root != null and !watch and !profile and !parallel and !handoff and spin != 0) {
        const compare = b.addSystemCommand(&.{"python3"});
        compare.addFileArg(b.path("guest/tree_bench.py"));
        compare.addFileArg(signed_linux);
        compare.addArg(root.?);
        compare.addArg(b.fmt("{d}", .{spin}));
        compare.addPassthruArgs();
        compare.stdio = .inherit;
        tree_bench.dependOn(&compare.step);
        if (plus and !entries and (attrs orelse false)) {
            const lookup = b.addSystemCommand(&.{ "python3", "-B" });
            lookup.addFileArg(b.path("guest/tree_bench.py"));
            lookup.addFileArg(signed_linux);
            lookup.addArg(root.?);
            lookup.addArg(b.fmt("{d}", .{spin}));
            lookup.addArg("lookup");
            lookup.addPassthruArgs();
            lookup.stdio = .inherit;
            lookup_bench.dependOn(&lookup.step);
        } else {
            lookup_bench.dependOn(&b.addFail("lookup-bench requires tree-plus and tree-attrs without tree-entries").step);
        }
    } else {
        lookup_bench.dependOn(&b.addFail("lookup-bench requires a serial tree, fs-root and tree-spin without profiling").step);
        tree_bench.dependOn(&b.addFail("tree-bench requires a serial -Dtree=true, -Dfs-root and nonzero -Dtree-spin without profiling").step);
    }

    const bench = b.step("bench", "Time the signed Linux boot probe with Hyperfine");
    if (b.option([]const u8, "image", "ARM64 Linux Image path for bench")) |image| {
        if (wick or replay or block or fs) {
            bench.dependOn(&b.addFail("bench measures the single-boot configuration").step);
            return;
        }
        const timing = b.addSystemCommand(&.{"/usr/bin/env"});
        timing.addFileArg2(signed_linux, .{ .prefix = "WISP_PROBE=" });
        timing.addArg(b.fmt("WISP_IMAGE={s}", .{image}));
        timing.addArgs(&.{ "hyperfine", "--shell", "/bin/sh" });
        timing.addArgs(&.{ "--warmup", "2", "--runs", "10" });
        timing.addArgs(&.{ "--export-json", "boot-benchmark.json" });
        timing.addArg("exec \"$WISP_PROBE\" \"$WISP_IMAGE\"");
        timing.stdio = .inherit;
        bench.dependOn(&timing.step);
    } else {
        bench.dependOn(&b.addFail("Pass -Dimage=/path/to/Image for bench").step);
    }
}

fn signProbe(b: *std.Build, executable: *std.Build.Step.Compile) std.Build.LazyPath {
    // Zig 0.17 labels stderr from successful commands as "failed command".
    // Drop only codesign's expected notice when replacing Zig's ad hoc signature.
    const sign = b.addSystemCommand(&.{
        "/bin/sh",       "-eu", "-c",
        \\/bin/cp "$1" "$3"
        \\if message=$(/usr/bin/codesign --force --sign - --entitlements "$2" "$3" 2>&1); then
        \\  case "$message" in
        \\    ""|"$3: replacing existing signature") ;;
        \\    *) printf '%s\n' "$message" >&2 ;;
        \\  esac
        \\else
        \\  status=$?
        \\  printf '%s\n' "$message" >&2
        \\  exit "$status"
        \\fi
        \\/usr/bin/codesign --verify --strict "$3"
        ,
        "wisp-hvf-sign",
    });
    sign.addArtifactArg(executable);
    sign.addFileArg(b.path("src/wisp/hvf/entitlements.plist"));
    return sign.addOutputFileArg(executable.name);
}

fn signedRun(b: *std.Build, signed_probe: std.Build.LazyPath) *std.Build.Step.Run {
    const run_probe = b.addSystemCommand(&.{"/usr/bin/env"});
    run_probe.addFileArg(signed_probe);
    return run_probe;
}

fn recoveryModule(b: *std.Build, wisp: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/wisp/hvf/vm_recovery.zig"),
        .imports = &.{.{ .name = "wisp", .module = wisp }},
    });
}

fn addEmbedExample(
    b: *std.Build,
    wisp: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    archive: *std.Build.Step.Compile,
    recovery: bool,
) void {
    const boot = @import("src/wisp/boot_layout.zig");
    const step = b.step("embed", "Boot standalone Linux repeatedly with an optional new disk");
    const boots = b.option(u8, "embed-boots", "VM lifecycles in one process (2-255)") orelse 2;

    const artifacts = b.step("embed-artifacts", "Install the standalone device tree and initramfs");
    const ram = b.option(u16, "embed-ram-mib", "Even guest RAM size in MiB (128-8192)") orelse boot.default_mib;
    const disk = b.option(bool, "embed-disk", "Require a fresh raw disk path") orelse true;
    const cpus = b.option(u8, "embed-cpus", "Guest vCPU count (1-4)") orelse 1;
    if (cpus == 0 or cpus > boot.max_cpus) {
        const fail = b.addFail("embed-cpus must be between 1 and 4");
        step.dependOn(&fail.step);
        artifacts.dependOn(&fail.step);
        return;
    }
    const memory = boot.calculate(ram) catch {
        const fail = b.addFail("embed-ram-mib must be even and between 128 and 8192");
        step.dependOn(&fail.step);
        artifacts.dependOn(&fail.step);
        return;
    };
    const config = b.addOptions();
    config.addOption(u8, "cpus", cpus);
    config.addOption(u16, "ram_mib", ram);
    config.addOption(bool, "disk", disk);
    config.addOption(bool, "recovery", recovery);
    const guest = b.addExecutable(.{
        .name = "embed-init",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/init.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux }),
            .optimize = .small,
        }),
    });
    guest.root_module.addOptions("config", config);
    guest.root_module.addAnonymousImport("disk", .{ .root_source_file = b.path("guest/disk.zig") });
    const pack = b.addRunArtifact(archive);
    pack.addArtifactArg(guest);
    const initramfs = pack.captureStdOut(.{ .basename = "embed.cpio" });
    const dtb = boardTree(b, cpus, memory, .embed);
    artifacts.dependOn(&b.addInstallFile(dtb, "embed.dtb").step);
    artifacts.dependOn(&b.addInstallFile(initramfs, "embed.cpio").step);

    if (boots < 2) {
        step.dependOn(&b.addFail("embed-boots must be at least two").step);
        return;
    }
    const example = b.addExecutable(.{
        .name = "wisp-embed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/embed.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wisp", .module = wisp }},
        }),
    });
    const host = b.addOptions();
    host.addOption(u8, "boots", boots);
    example.root_module.addOptions("host", host);
    example.root_module.addOptions("config", config);
    example.root_module.addAnonymousImport("dtb", .{ .root_source_file = dtb });
    example.root_module.addAnonymousImport("initramfs", .{ .root_source_file = initramfs });
    if (recovery) example.root_module.addImport("recovery", recoveryModule(b, wisp));
    const run = signedRun(b, signProbe(b, example));
    run.stdio = .inherit;
    run.addPassthruArgs();
    step.dependOn(&run.step);
}

// Compile the bootstrap client independently of the VM and kernel images.
fn addKernel(b: *std.Build, protocol: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const driver = b.addExecutable(.{
        .name = "kernel-client",
        .root_module = b.createModule(.{
            .root_source_file = wickRoot(b, .kernel_client),
            .target = target,
            .optimize = .safe,
            .link_libc = true,
            .imports = &.{.{ .name = "buildkit", .module = protocol }},
        }),
    });
    b.step("kernel-client", "Compile the BuildKit kernel bootstrap client").dependOn(&driver.step);
    const rebuild = b.option(bool, "kernel-rebuild", "Recompile Linux from source") orelse false;
    const context = b.option([]const u8, "kernel-builder", "BuildKit address for the Linux builder (defaults to BUILDKIT_HOST)");
    for (std.enums.values(Kernel)) |kind| addKernelTarget(b, driver, context, rebuild, kind);
}

const Kernel = enum { stock, stream, builder, ctime, generation, pipeline };

fn addKernelTarget(b: *std.Build, driver: *std.Build.Step.Compile, context: ?[]const u8, rebuild: bool, kind: Kernel) void {
    const name = switch (kind) {
        .stock => "kernel",
        .stream => "kernel-stream",
        .builder => "kernel-builder",
        .ctime => "kernel-ctime",
        .generation => "kernel-generation",
        .pipeline => "kernel-pipeline",
    };
    const step = b.step(name, switch (kind) {
        .stock => "Build and verify the pinned ARM64 Linux Image with BuildKit",
        .stream => "Build the pinned ARM64 Linux Image with UIO for Wick streams",
        .builder => "Build the pinned ARM64 Linux Image for BuildKit and runc",
        .ctime => "Build the experimental change-time invalidation kernel",
        .generation => "Build the shared generation probe kernel",
        .pipeline => "Build the paired direct read probe kernel",
    });
    const inputs = b.addWriteFiles();
    if (kind == .ctime or kind == .generation or kind == .stream) {
        _ = inputs.addCopyFile(b.path("guest/kernel/ctime.sed"), "ctime.sed");
    }
    if (kind == .pipeline) {
        _ = inputs.addCopyFile(b.path("guest/kernel/pipeline.h"), "pipeline.h");
        _ = inputs.addCopyFile(b.path("guest/kernel/pipeline.sed"), "pipeline.sed");
    }
    if (kind == .generation or kind == .stream) {
        _ = inputs.addCopyFile(b.path("guest/kernel/generation.h"), "generation.h");
        _ = inputs.addCopyFile(b.path("guest/kernel/generation.sed"), "generation.sed");
    }
    if (kind == .stream) {
        _ = inputs.addCopyFile(b.path("guest/kernel/filemap.sed"), "filemap.sed");
    }
    for ([_][]const u8{ "Dockerfile", "packages.sha256", "wisp.config" }) |file| {
        if (kind == .builder and std.mem.eql(u8, file, "wisp.config")) {
            _ = inputs.add(file, @embedFile("guest/kernel/wisp.config") ++
                @embedFile("guest/kernel/builder.config"));
        } else if (kind == .stream and std.mem.eql(u8, file, "wisp.config")) {
            _ = inputs.add(file, @embedFile("guest/kernel/wisp.config") ++
                "\nCONFIG_UIO=y\nCONFIG_UIO_PDRV_GENIRQ=y\nCONFIG_EXT4_FS_SECURITY=y\n");
        } else _ = inputs.addCopyFile(b.path(b.pathJoin(&.{ "guest/kernel", file })), file);
    }
    const compile = b.addRunArtifact(driver);
    compile.addArg(context orelse "");
    compile.addDirectoryArg(inputs.getDirectory());
    const output = compile.addOutputDirectoryArg("kernel");
    compile.addArg(switch (kind) {
        .stock, .builder => "",
        .stream => "stream-runtime",
        .ctime => "cache-test",
        .generation => "generation-test",
        .pipeline => "pipeline-test",
    });
    compile.addArg(if (rebuild) "rebuild" else "cached");
    compile.has_side_effects = rebuild;
    const verify = if (b.graph.host.result.os.tag == .linux) b.addSystemCommand(&.{ "sha256sum", "-c" }) else b.addSystemCommand(&.{ "/usr/bin/shasum", "-a", "256", "-c" });
    verify.setCwd(output);
    const hashes = switch (kind) {
        .stock => "guest/kernel/artifacts.sha256",
        .stream => "guest/kernel/stream.sha256",
        .builder => "guest/kernel/builder.sha256",
        .ctime => "guest/kernel/ctime.sha256",
        .generation => "guest/kernel/generation.sha256",
        .pipeline => "guest/kernel/pipeline.sha256",
    };
    verify.addFileArg2(b.path(hashes), .{ .make_absolute = true });
    verify.has_side_effects = true;
    for ([_][]const u8{ "Image", "config" }) |file| {
        const install = b.addInstallFile(output.path(b, file), b.pathJoin(&.{ name, file }));
        install.step.dependOn(&verify.step);
        step.dependOn(&install.step);
    }
}

// Only the builder, NAT-enabled engine and network tests link libslirp.
fn wickSlirp(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    network: @import("src/wick/network/slirp/library.zig").Network,
) *std.Build.Module {
    const slirp = b.createModule(.{
        .root_source_file = hostBindings(b, .{ .wick_nat = network.include }),
        .target = target,
    });
    slirp.linkLibrary(network.library);
    slirp.linkSystemLibrary("resolv", .{ .use_pkg_config = .no });

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = wickRoot(b, .nat_test),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = slirp }},
    }) });
    const run = b.addRunArtifact(tests);
    // Port binding and listener cleanup need to run on every invocation.
    run.has_side_effects = true;
    b.step("wick-nat-test", "Exercise libslirp forwarding without a VM").dependOn(&run.step);
    return slirp;
}

const HostAbi = union(enum) { hvf, events, wick_nat: std.Build.LazyPath, wick_zlib };

fn hostBindings(b: *std.Build, kind: HostAbi) std.Build.LazyPath {
    const translate = b.addSystemCommand(&.{
        "/bin/sh",           "-eu",           "-c",
        \\sdk=${SDKROOT:-$(/usr/bin/xcrun --sdk macosx --show-sdk-path)}
        \\export ZIG_LOCAL_CACHE_DIR="$3.translate-cache"
        \\out="$3.tmp.$$"
        \\trap 'rm -f "$out"' EXIT
        \\"$1" translate-c -target aarch64-macos -lc -isystem "$sdk/usr/include" \
        \\    -F "$sdk/System/Library/Frameworks" ${4:+-isystem "$4"} "$2" > "$out"
        \\mv -f "$out" "$3"
        ,
        "wisp-hvf-bindings", b.graph.zig_exe,
    });
    translate.addFileArg(b.path(switch (kind) {
        .hvf => "src/wisp/hvf/bindings.h",
        .events => "src/wick/host/events.h",
        .wick_nat => "src/wick/abi/nat.h",
        .wick_zlib => "src/wick/abi/zlib.h",
    }));
    const output = translate.addOutputFileArg(b.fmt("{s}.zig", .{@tagName(kind)}));
    if (kind == .wick_nat) translate.addDirectoryArg2(kind.wick_nat, .{});
    // SDK headers can change independently of the repository inputs.
    translate.has_side_effects = true;
    return output;
}

fn boardTree(
    b: *std.Build,
    cpus: u8,
    memory: @import("src/wisp/boot_layout.zig").Layout,
    profile: enum { embed, wick, ring },
) std.Build.LazyPath {
    const embed = profile == .embed;
    const ring = profile == .ring;
    const boot = @import("src/wisp/boot_layout.zig");
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("guest/platform.dts"), "platform.dts");
    if (ring) _ = files.addCopyFile(b.path("guest/ring.dts"), "ring.dts");
    // Linux v6.8 Documentation/devicetree/bindings/arm/cpus.yaml and
    // interrupt-controller/arm,gic-v3.yaml. Aff0 equals the CPU index.
    var nodes: []const u8 = "";
    for (1..cpus) |index| {
        nodes = b.fmt(
            \\{s}
            \\cpu@{x} {{
            \\    compatible = "arm,arm-v8";
            \\    device_type = "cpu";
            \\    enable-method = "psci";
            \\    reg = <{d}>;
            \\}};
        , .{ nodes, index, index });
    }
    const dts = files.add("embed.dts", b.fmt(
        \\/include/ "{s}"
        \\/ {{
        \\    {s}
        \\    cpus {{ cpu@0 {{ enable-method = "psci"; }}; {s} }};
        \\    interrupt-controller@8000000 {{
        \\        reg = <0 0x08000000 0 0x10000>, <0 0x080a0000 0 0x{x}>;
        \\    }};
        \\    chosen {{
        \\        {s}
        \\        linux,initrd-start = <0x{x} 0x{x}>;
        \\        linux,initrd-end = <0x{x} 0x{x}>;
        \\    }};
        \\    memory@40000000 {{ reg = <0 0x40000000 0x{x} 0x{x}>; }};
        \\}};
    , .{
        if (ring) "ring.dts" else "platform.dts",
        if (embed) "compatible = \"wisp,embedded\";" else "",
        nodes,
        @as(usize, cpus) * boot.redistributor_bytes,
        if (embed) "bootargs = \"console=ttyS0,115200 rdinit=/init quiet\";" else "",
        (boot.base + memory.initrd_offset) >> 32,
        (boot.base + memory.initrd_offset) & 0xffffffff,
        (boot.base + memory.ram_bytes) >> 32,
        (boot.base + memory.ram_bytes) & 0xffffffff,
        memory.ram_bytes >> 32,
        memory.ram_bytes & 0xffffffff,
    }));
    const dtc = b.addSystemCommand(&.{ "dtc", "-I", "dts", "-O", "dtb", "-o" });
    const dtb = dtc.addOutputFileArg("embed.dtb");
    dtc.addFileArg(dts);
    return dtb;
}

fn addCompose(
    b: *std.Build,
    client: *std.Build.Step.Compile,
    check: *std.Build.Step,
) *std.Build.Module {
    const generator = b.addExecutable(.{
        .name = "compose-fields",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wick/compose/generate.zig"),
            .target = b.graph.host,
        }),
    });
    generator.root_module.addAnonymousImport("compat_pins", .{
        .root_source_file = b.path("src/wick/compat/pins.json"),
    });
    const generate = b.addRunArtifact(generator);
    const fields = generate.captureStdOut(.{ .basename = "fields.zig" });

    const schema = b.createModule(.{
        .root_source_file = wickRoot(b, .compose_drift),
        .target = b.graph.host,
    });
    const checker = b.addExecutable(.{ .name = "compose-drift", .root_module = schema });
    check.dependOn(&checker.step);
    check.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = schema })).step);
    const drift = b.addRunArtifact(checker);
    drift.has_side_effects = true;
    b.step("wick-compose-drift", "Check upstream Compose schema").dependOn(&drift.step);

    const compare = b.addSystemCommand(&.{"python3"});
    compare.addFileArg(b.path("src/wick/compose/compare.py"));
    compare.addArtifactArg(client);
    const verify = b.addSystemCommand(&.{ "python3", "-B" });
    verify.addFileArg(b.path("src/wick/compat/verify.py"));
    verify.addArtifactArg(client);
    b.step("wick-compat-test", "Compare Compose config and check compatibility evidence").dependOn(&verify.step);
    b.step("wick-compose-test", "Compare Wick config with Docker Compose").dependOn(&compare.step);
    return b.createModule(.{ .root_source_file = fields });
}

fn installKernels(b: *std.Build, step: *std.Build.Step) void {
    const dir = b.option([]const u8, "kernel-dir", "Directory with Image and builder.Image");
    const pins = .{ @embedFile("guest/kernel/stream.sha256"), @embedFile("guest/kernel/builder.sha256") };
    inline for (.{ "Image", "builder.Image" }, .{ "kernel-stream", "kernel-builder" }, pins) |name, folder, pin| {
        const source: std.Build.LazyPath = if (dir) |path|
            .{ .cwd_relative = b.pathJoin(&.{ path, name }) }
        else
            b.path("zig-out/" ++ folder ++ "/Image");
        const check = b.addSystemCommand(&.{ "/usr/bin/shasum", "-a", "256" });
        check.addFileArg(source);
        const verify = b.addSystemCommand(&.{ "/usr/bin/grep", "-q", "^" ++ pin[0..64] ++ " " });
        verify.addFileArg(check.captureStdOut(.{ .basename = "kernel.sha256" }));
        const install = b.addInstallFile(source, "share/wick/" ++ name);
        install.step.dependOn(&verify.step);
        step.dependOn(&install.step);
    }
}

fn addBuilder(
    b: *std.Build,
    wisp: *std.Build.Module,
    slirp: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    archive: *std.Build.Step.Compile,
) *std.Build.Step {
    const step = b.step("wick-builder", "Install the standalone Wick BuildKit VM");
    const guest = b.addExecutable(.{
        .name = "builder-init",
        .root_module = b.createModule(.{
            .root_source_file = wickRoot(b, .builder_init),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux }),
            .optimize = .small,
        }),
    });
    const pack = b.addRunArtifact(archive);
    pack.addArtifactArg(guest);
    const host = b.addExecutable(.{
        .name = "wick-builder",
        .root_module = b.createModule(.{
            .root_source_file = wickRoot(b, .builder),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const cpus = b.option(u8, "builder-cpus", "BuildKit guest CPUs") orelse 2;
    const ram = b.option(u16, "builder-ram-mib", "BuildKit guest RAM in MiB") orelse 2048;
    const boot = @import("src/wisp/boot_layout.zig");
    if (cpus == 0 or cpus > boot.max_cpus or ram < 512 or ram > boot.max_mib or ram % 2 != 0) {
        step.dependOn(&b.addFail("builder needs 1–4 CPUs and even RAM in 512–8192 MiB").step);
        return step;
    }
    const options = b.addOptions();
    options.addOption(u8, "cpus", cpus);
    const initrd_capacity = 10 * boot.mib;
    options.addOption(usize, "initrd_capacity", initrd_capacity);
    host.root_module.addAnonymousImport("newc", .{ .root_source_file = b.path("guest/archive.zig") });
    options.addOption(u16, "ram_mib", ram);
    host.root_module.addOptions("config", options);
    host.root_module.addImport("wisp", wisp);
    host.root_module.addImport("shutdown", b.createModule(.{
        .root_source_file = b.path("src/wick/host/Shutdown.zig"),
    }));
    host.root_module.addImport("c", slirp);
    host.root_module.addAnonymousImport("dtb", .{
        .root_source_file = boardTree(b, cpus, boot.calculateWithInitrd(ram, initrd_capacity) catch unreachable, .embed),
    });
    host.root_module.addAnonymousImport("initramfs", .{
        .root_source_file = pack.captureStdOut(.{ .basename = "builder.cpio" }),
    });
    step.dependOn(&b.addInstallFile(signProbe(b, host), "libexec/wick-builder").step);
    return step;
}

// Zig module roots stay above the subsystems they import. Use the same
// declarations for build paths and the layout check.
const wick_dir = "src/wick";
const WickRoot = enum {
    agent,
    builder,
    builder_init,
    cache,
    client,
    command_test,
    kernel_client,
    compose_drift,
    fixture,
    nat_test,
    pull,
    server,
    workspace_bench,
};

fn wickRoot(b: *std.Build, comptime root: WickRoot) std.Build.LazyPath {
    return b.path(wick_dir ++ "/" ++ @tagName(root) ++ ".zig");
}

fn checkWickLayout(b: *std.Build, step: *std.Build.Step) !void {
    b.dependOnDirectoryContents(b.path(wick_dir));
    const io = b.graph.io;
    const path = try b.root.join(b.allocator, wick_dir);
    const dir = try path.root_dir.handle.openDir(io, path.sub_path, .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        if (std.mem.cutSuffix(u8, entry.name, ".zig")) |stem| {
            if (std.meta.stringToEnum(WickRoot, stem) != null) continue;
        } else if (!std.mem.endsWith(u8, entry.name, ".py") and
            !std.mem.endsWith(u8, entry.name, ".h")) continue;
        const msg = "Move " ++ wick_dir ++ "/{s} to its subsystem. Only Wick module roots belong here.";
        step.dependOn(&b.addFail(b.fmt(msg, .{entry.name})).step);
    }
}
