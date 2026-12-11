const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const wisp = b.addModule("wisp", .{
        .root_source_file = b.path("src/wisp.zig"),
        .target = target,
        .optimize = optimize,
    });

    const diagnostic = b.addExecutable(.{
        .name = "wisp-diagnostic",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wisp", .module = wisp }},
        }),
    });
    b.installArtifact(diagnostic);

    const run = b.addRunArtifact(diagnostic);
    b.step("run", "Run the Wisp diagnostic").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = wisp });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run Wisp tests without hypervisor access").dependOn(&run_tests.step);

    const smoke = b.step("hvf-smoke", "Sign and run the Hypervisor.framework lifecycle probe");
    if (target.result.os.tag != .macos or target.result.cpu.arch != .aarch64) {
        const unsupported = b.addFail("hvf-smoke requires an Apple Silicon macOS target");
        smoke.dependOn(&unsupported.step);
        return;
    }

    const translate = b.addSystemCommand(&.{
        "/bin/sh",           "-eu",           "-c",
        \\sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
        \\export ZIG_LOCAL_CACHE_DIR="$3.translate-cache"
        \\exec "$1" translate-c -target aarch64-macos -lc -isystem "$sdk/usr/include" \
        \\    -F "$sdk/System/Library/Frameworks" "$2" > "$3"
        ,
        "wisp-hvf-bindings", b.graph.zig_exe,
    });
    translate.addFileArg(b.path("src/hvf/bindings.h"));
    const generated_bindings = translate.addOutputFileArg("hvf.zig");
    // SDK headers can change independently of the repository inputs.
    translate.has_side_effects = true;
    b.step("hvf-bindings", "Generate Zig bindings from the selected macOS SDK")
        .dependOn(&translate.step);
    const bindings = b.createModule(.{ .root_source_file = generated_bindings });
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
            .root_source_file = b.path("src/hvf/smoke.zig"),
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

    const sign = b.addSystemCommand(&.{
        "/bin/sh",       "-eu", "-c",
        \\/bin/cp "$1" "$3"
        \\/usr/bin/codesign --force --sign - --entitlements "$2" "$3"
        \\/usr/bin/codesign --verify --strict "$3"
        ,
        "wisp-hvf-sign",
    });
    sign.addArtifactArg(probe);
    sign.addFileArg(b.path("src/hvf/entitlements.plist"));
    const signed_probe = sign.addOutputFileArg("wisp-hvf-smoke");
    const run_probe = b.addSystemCommand(&.{"/usr/bin/env"});
    run_probe.addFileArg(signed_probe);
    smoke.dependOn(&run_probe.step);
}
