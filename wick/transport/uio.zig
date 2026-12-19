// Linux v6.8 drivers/uio/{uio,uio_pdrv_genirq}.c and
// Documentation/driver-api/uio-howto.rst. Only the dedicated board's
// single UIO device is accepted. No mapping or fd survives into a child.
const std = @import("std");
const linux = std.os.linux;
const ring = @import("ring.zig");
const root = "/sys/class/uio/uio0/";

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(51);
}

fn attribute(comptime path: []const u8, buf: *[64]u8) ![]const u8 {
    const raw = linux.openat(linux.AT.FDCWD, root ++ path, .{ .CLOEXEC = true }, 0);
    if (raw > std.math.maxInt(i32)) return error.MissingAttribute;
    defer close(@intCast(raw));
    const n = linux.read(@intCast(raw), buf, buf.len);
    if (n == 0 or n >= buf.len or buf[n - 1] != '\n') return error.InvalidAttribute;
    return buf[0 .. n - 1];
}

fn validate() !void {
    if (linux.mkdir("/sys", 0o700) != 0) return error.SysDirectory;
    const flags = linux.MS.RDONLY | linux.MS.NOSUID | linux.MS.NOEXEC | linux.MS.NODEV;
    if (linux.mount("sysfs", "/sys", "sysfs", flags, 0) != 0) return error.SysMount;
    defer if (linux.umount2("/sys", 0) != 0) std.process.exit(52);
    var buf: [64]u8 = undefined;
    var fields: [3]u64 = undefined;
    inline for (.{ "addr", "size", "offset" }, 0..) |key, i| {
        const text = try attribute("maps/map0/" ++ key, &buf);
        fields[i] = try std.fmt.parseInt(u64, text, 0);
    }
    try ring.checkResource(try attribute("name", &buf), fields[0], fields[1], fields[2]);
    const next = linux.openat(linux.AT.FDCWD, root ++ "maps/map1", .{ .DIRECTORY = true }, 0);
    if (next <= std.math.maxInt(i32)) close(@intCast(next));
    if (linux.errno(next) != .NOENT) return error.ExtraMapping;
}

pub fn map() !?*ring.Region {
    const raw = linux.openat(linux.AT.FDCWD, "/dev/uio0", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(raw) == .NOENT) return null;
    if (raw > std.math.maxInt(i32)) return error.OpenUio;
    const fd: i32 = @intCast(raw);
    defer close(fd);
    try validate();
    // uio_mmap must reject a mapping extending even one page past map0.
    const oversized = ring.size + 4096;
    const extra = linux.mmap(null, oversized, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (linux.errno(extra) == .SUCCESS) {
        if (linux.munmap(@ptrFromInt(extra), oversized) != 0) std.process.exit(52);
        return error.UnboundedUio;
    }
    if (linux.errno(extra) != .INVAL) return error.UnexpectedMappingError;
    const ptr = linux.mmap(
        null,
        ring.size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        fd,
        0,
    );
    if (linux.errno(ptr) != .SUCCESS) return error.MapRing;
    const pages: *ring.Region = @ptrFromInt(ptr);
    errdefer if (linux.munmap(pages, ring.size) != 0) std.process.exit(52);
    if (linux.madvise(pages, ring.size, linux.MADV.DONTFORK) != 0) return error.InheritedRing;
    return pages;
}
