// BuildKit v0.26.2 solver/llbsolver/ops/exec_binfmt.go looks up
// buildkit-qemu-x86_64 in the daemon PATH for linux/amd64 execs.
const std = @import("std");
const newc = @import("newc");
const capacity = @import("config").initrd_capacity;
const sha = "d02e1860d3a9130557e627e11751a7ef82acb985b1db17dc864a9a4cbea79abf";
const size = 8125544;

// Linux 6.12.121 Documentation/driver-api/early-userspace/buffer-format.rst
// allows concatenated newc archives. Read only at VM activation.
pub fn load(io: std.Io, disk: []const u8, ram: []u8) !void {
    const allocator = std.heap.page_allocator;
    const path = try std.mem.concat(allocator, u8, &.{ disk, ".qemu-x86_64" });
    defer allocator.free(path);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size != size) return error.InvalidEmulator;
    // Vm.init has already placed PID 1 at the start of this region.
    const start = ram.len - capacity + @embedFile("initramfs").len;
    var out = std.Io.Writer.fixed(ram[start..]);
    try newc.entry(&out, .{ .name = "tools", .inode = 1, .mode = 0o040755 });
    const binary = try newc.reserve(&out, .{ .name = "tools/buildkit-qemu-x86_64", .inode = 2, .mode = 0o100755 }, size);
    if (try file.readPositionalAll(io, binary, 0) != size) return error.InvalidEmulator;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary, &digest, .{});
    if (!std.mem.eql(u8, sha, &std.fmt.bytesToHex(digest, .lower))) return error.InvalidEmulator;
    try newc.entry(&out, .{ .name = "TRAILER!!!", .inode = 0, .mode = 0 });
}
