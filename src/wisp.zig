pub const Board = @import("Board.zig");
pub const FileDisk = @import("hvf/FileDisk.zig");
pub const Vm = @import("hvf/Vm.zig");
pub const balloon = @import("virtio/balloon.zig");
pub const net = @import("virtio/net.zig");
pub const FsWorker = @import("virtio/FsWorker.zig");
pub const fs = @import("virtio/fs.zig");
pub const BlockWorker = @import("virtio/BlockWorker.zig");
pub const control = @import("virtio/control.zig");
const std = @import("std");
pub const block = @import("virtio/block.zig");
pub const guest_memory = @import("guest_memory.zig");
pub const linux_image = @import("linux_image.zig");

test {
    if (comptime supportsHostTarget(@import("builtin").target)) {
        _ = Vm;
        _ = @import("hvf/Secondary.zig");
        _ = Board;
        _ = FileDisk;
    }
    _ = fs;
    _ = net;
    _ = balloon;
    _ = FsWorker;
    _ = control;
    _ = BlockWorker;
    _ = block;
    _ = guest_memory;
    _ = linux_image;
    _ = @import("virtio/split_queue.zig");
    _ = @import("virtio/mmio.zig");
}

/// Reports whether the target matches Wisp's host platform.
pub fn supportsHostTarget(target: std.Target) bool {
    if (target.os.tag != .macos) return false;
    return target.cpu.arch == .aarch64;
}

test "host support requires both macOS and AArch64" {
    // Resolve targets without inspecting hypervisor capabilities.
    const apple_silicon = try std.zig.system.resolveTargetQuery(std.testing.io, .{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
    });
    const intel_mac = try std.zig.system.resolveTargetQuery(std.testing.io, .{
        .cpu_arch = .x86_64,
        .os_tag = .macos,
    });
    const arm_linux = try std.zig.system.resolveTargetQuery(std.testing.io, .{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
    });

    try std.testing.expect(supportsHostTarget(apple_silicon));
    try std.testing.expect(!supportsHostTarget(intel_mac));
    try std.testing.expect(!supportsHostTarget(arm_linux));
}
