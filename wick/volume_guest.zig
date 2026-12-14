// Linux 6.12.121 include/uapi/linux/{mount,fcntl}.h, fs/namespace.c.
// The private root is on the VM's ext4 disk. Only a detached clone of the
// selected directory crosses chroot. Image extraction cannot modify it.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const mounts = @import("mount.zig");
const path = "/image/cache/wick-volumes";

pub fn init() !void {
    const result = linux.mkdirat(linux.AT.FDCWD, path, 0o700);
    if (result != 0 and linux.errno(result) != .EXIST) return error.VolumeRoot;
}

fn root(io: Io) !Io.Dir {
    return Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false, .iterate = true });
}

fn ensure(io: Io, dir: Io.Dir, name: []const u8) !Io.Dir {
    if (!mounts.validName(name)) return error.InvalidVolumeName;
    dir.createDir(io, name, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
    const selected = try dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    errdefer selected.close(io);
    if (linux.fchown(selected.handle, 65534, 65534) != 0) return error.VolumeOwner;
    return selected;
}

pub fn prepare(io: Io, volume: mounts.Named) !i32 {
    try volume.validate();
    if (volume.source == .writeback) {
        const tree = try @import("writeback_guest.zig").prepare(io);
        defer tree.close(io);
        return cloneTree(tree);
    }
    if (volume.source == .disk) {
        const tree = try @import("disk_guest.zig").prepare(io);
        defer tree.close(io);
        return cloneTree(tree);
    }
    if (volume.source == .replica) {
        try @import("replica_guest.zig").init(io);
        const replica = try Io.Dir.openDirAbsolute(io, "/image/cache/tree", .{});
        defer replica.close(io);
        return cloneTree(replica);
    }
    if (volume.source == .live) {
        const project = try Io.Dir.openDirAbsolute(io, "/image/src/project", .{
            .follow_symlinks = false,
            .iterate = true,
        });
        defer project.close(io);
        return cloneTree(project);
    }
    const dir = try root(io);
    defer dir.close(io);
    const selected = try dir.openDir(io, volume.name, .{ .follow_symlinks = false, .iterate = true });
    defer selected.close(io);
    return cloneTree(selected);
}

fn cloneTree(selected: Io.Dir) !i32 {
    const open_tree_clone = 1;
    const flags = open_tree_clone | linux.AT.EMPTY_PATH | @as(u32, @bitCast(linux.O{ .CLOEXEC = true }));
    const raw = linux.syscall3(.open_tree, @intCast(selected.handle), @intFromPtr(""), flags);
    if (raw > std.math.maxInt(i32)) return error.CloneVolume;
    return @intCast(raw);
}

pub fn attach(io: Io, fd: i32, parent: Io.Dir, volume: mounts.Named) !void {
    defer if (linux.close(fd) != 0) std.process.exit(64);
    const leaf = std.fs.path.basename(volume.target);
    parent.createDir(io, leaf, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    const dest = try parent.openDir(io, leaf, .{ .follow_symlinks = false, .iterate = true });
    defer dest.close(io);
    if (!volume.no_copy) {
        var iter = dest.iterate();
        if (try iter.next(io) != null) return error.CopyUpUnsupported;
    }
    var flags = std.mem.zeroes(linux.MOVE_MOUNT);
    flags.F_EMPTY_PATH = true;
    flags.T_EMPTY_PATH = true;
    if (linux.move_mount(fd, "", dest.handle, "", flags) != 0) return error.AttachVolume;
    if (volume.read_only) {
        var buf: [257]u8 = undefined;
        const target = try std.fmt.bufPrintSentinel(&buf, "{s}", .{volume.target}, 0);
        const ro = linux.MS.BIND | linux.MS.REMOUNT | linux.MS.RDONLY |
            linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
        if (linux.mount(null, target, null, ro, 0) != 0) return error.ReadOnlyVolume;
    }
}

// Wick v1 volume exchange. L grants one inventory entry. '-' ends the
// scan. C and D make a named directory or remove its tree, then return
// '+' or '!'. Deletion requires idle services. Creation may run alongside a sibling.
pub fn control(fd: i32, frame: []const u8) !void {
    if (std.mem.eql(u8, frame, "1 V L\n")) {
        const io = Io.Threaded.global_single_threaded.io();
        const dir = try root(io);
        defer dir.close(io);
        var iter = dir.iterate();
        for (0..mounts.volumes_max + 1) |_| {
            const entry = try iter.next(io) orelse return send(fd, "-");
            if (entry.kind != .directory or !mounts.validName(entry.name)) return error.BadVolume;
            try send(fd, entry.name);
            var ack: [32]u8 = undefined;
            if (linux.read(fd, &ack, ack.len) != 6 or !std.mem.eql(u8, ack[0..6], "1 V L\n"))
                return error.BadInventoryGrant;
        }
        return error.VolumeLimit;
    }
    try send(fd, if (try change(frame)) "+" else "!");
}

pub fn change(frame: []const u8) !bool {
    const io = Io.Threaded.global_single_threaded.io();
    const dir = try root(io);
    defer dir.close(io);
    if (frame.len < 9 or frame[5] != ' ' or frame[frame.len - 1] != '\n')
        return error.InvalidVolumeRequest;
    mutate(io, dir, frame[4], frame[6 .. frame.len - 1]) catch return false;
    return true;
}

fn mutate(io: Io, dir: Io.Dir, action: u8, name: []const u8) !void {
    if (!mounts.validName(name)) return error.InvalidVolumeName;
    switch (action) {
        'C' => {
            const selected = try ensure(io, dir, name);
            defer selected.close(io);
            if (linux.fsync(selected.handle) != 0) return error.VolumeSync;
        },
        'D' => try dir.deleteTree(io, name),
        else => return error.InvalidVolumeRequest,
    }
    if (linux.fsync(dir.handle) != 0) return error.VolumeSync;
}

fn send(fd: i32, value: []const u8) !void {
    var buf: [32]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "1 V {s}\n", .{value});
    if (linux.write(fd, line.ptr, line.len) != line.len) return error.Disconnected;
}
