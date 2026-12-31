// Linux 6.12.121 fs/namespace.c open_tree and move_mount. Prepare detached
// read-only file mounts before entering the image, including on restarts.
const std = @import("std");
const linux = std.os.linux;
const volumes = @import("../volumes/volume_guest.zig");
const ConfigFile = @import("../container/ConfigFile.zig");
const Io = std.Io;
const Trees = @This();
fds: [ConfigFile.limit]i32 = @splat(-1),
count: usize = 0,

pub fn close(self: *Trees) void {
    for (self.fds[0..self.count]) |fd| {
        if (linux.close(fd) != 0) std.process.exit(64);
    }
    self.count = 0;
}

pub fn prepare(self: *Trees, io: Io, settings: *const @import("../container/launch.zig").Settings) !void {
    const files = settings.config_files;
    if (files.len == 0) return;
    try ConfigFile.validate(files, settings.mounts, false);
    const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
    if (linux.mount("tmpfs", "/mnt", "tmpfs", flags, @intFromPtr("size=128k,nr_inodes=16,mode=0700")) != 0)
        return error.ConfigMount;
    {
        const dir = try Io.Dir.openDirAbsolute(io, "/mnt", .{ .follow_symlinks = false });
        defer dir.close(io);
        for (files, 0..) |entry, i| {
            const name = [_]u8{'0' + @as(u8, @intCast(i))};
            const file = try dir.createFile(io, &name, .{ .exclusive = true });
            defer file.close(io);
            try file.writeStreamingAll(io, entry.content);
            if (linux.fchown(file.handle, entry.uid, entry.gid) != 0 or linux.fchmod(file.handle, entry.mode) != 0)
                return error.ConfigPermissions;
            self.fds[i] = try volumes.cloneTree(file.handle);
            self.count += 1;
        }
    }
    if (linux.umount2("/mnt", 0) != 0) return error.ConfigUnmount;
    for (self.fds[0..self.count], files) |fd, entry| {
        if (entry.mode & 0o111 == 0) {
            try volumes.protect(fd);
        } else {
            // Linux v6.12.121 include/uapi/linux/mount.h mount_attr v0.
            // Set RDONLY, NOSUID and NODEV, clear NOEXEC for executable configs.
            const attrs = [4]u64{ 1 | 2 | 4, 8, 0, 0 };
            if (linux.syscall5(.mount_setattr, @intCast(fd), @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&attrs), @sizeOf(@TypeOf(attrs))) != 0)
                return error.ConfigPermissions;
        }
    }
}

pub fn attach(self: *Trees, io: Io, root: Io.Dir, files: []const ConfigFile) !void {
    for (files, self.fds[0..self.count]) |entry, fd| {
        const dir = try @import("rootfs.zig").walkParent(io, root, entry.target[1..], true);
        defer dir.close(io);
        try volumes.attach(io, fd, dir, .{ .name = "config", .target = entry.target, .file = true, .read_only = true }, true, null);
    }
    self.close();
}
