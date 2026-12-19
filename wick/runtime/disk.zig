// Format a private sibling, then publish without replacement. An interrupted
// first boot must never turn an existing user volume into a format target.
const std = @import("std");
const c = @import("c");
pub const mkfs = "/opt/homebrew/opt/e2fsprogs/sbin/mke2fs";

pub fn create(a: std.mem.Allocator, io: std.Io, disk: [:0]const u8) !void {
    const tmp = try std.fmt.allocPrintSentinel(a, "{s}.XXXXXX", .{disk}, 0);
    const fd = c.mkstemp(tmp.ptr);
    if (fd < 0) return error.CreateVolumeDisk;
    defer _ = c.unlink(tmp.ptr);
    if (c.close(fd) != 0) return error.CloseDisk;
    var child = try std.process.spawn(io, .{ .argv = &.{ mkfs, "-q", "-t", "ext4", "-F", "-b", "4096", "-m", "0", tmp, "1G" }, .stdin = .ignore, .stdout = .ignore });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.FormatVolumeDisk;
    if (c.link(tmp.ptr, disk.ptr) != 0) return error.PublishVolumeDisk;
}
