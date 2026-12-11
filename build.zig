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
}
