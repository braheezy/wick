// Linux 6.12.121 include/uapi/linux/{mount,fcntl}.h, fs/namespace.c.
// The private root is on the VM's ext4 disk. Only a detached clone of the
// selected directory crosses chroot. Image extraction cannot modify it.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const mounts = @import("../container/mount.zig");
const path = "/image/cache/wick-volumes";

// This reserved staging directory cannot be a valid volume name. It is
// always empty and never mounted. A crash before rename may leave it behind.
const pending = ".creating";

// WICKROOT1 byte 10 carries the managed volume target. Zero on legacy boots.
pub var target_gib: u8 = 0;
var current_blocks: u64 = 0;

// Linux 6.12.121 fs/ext4/ext4.h, s_blocks_count_lo. Managed disks have
// 4 KiB blocks and at most 128 GiB. Read before mounting the volume disk.
pub fn readSize(device: [*:0]const u8) !void {
    const fd = linux.openat(linux.AT.FDCWD, device, .{ .ACCMODE = .RDONLY }, 0);
    if (fd > std.math.maxInt(i32)) return error.OpenVolumeDevice;
    defer _ = linux.close(@intCast(fd));
    var data: [2048]u8 = undefined;
    if (linux.read(@intCast(fd), &data, data.len) != data.len) return error.ReadVolumeDevice;
    current_blocks = std.mem.readInt(u32, data[1028..1032], .little);
}

// Linux 6.12.121 fs/ext4/ext4.h EXT4_IOC_RESIZE_FS, _IOW('f',16,__u64).
pub fn grow(gib: u8) !void {
    if (current_blocks == 0 or gib == 0 or gib > 128) return error.InvalidDiskSize;
    const blocks = @as(u64, gib) << 18;
    if (blocks < current_blocks) return error.VolumeDiskCannotShrink;
    if (blocks == current_blocks) return;
    const io = Io.Threaded.global_single_threaded.io();
    const dir = try root(io);
    defer dir.close(io);
    if (linux.ioctl(dir.handle, 0x40086610, @intFromPtr(&blocks)) != 0) return error.VolumeResizeFailed;
    current_blocks = blocks;
}

pub fn init() !void {
    const made = linux.mkdirat(linux.AT.FDCWD, binds, 0o700);
    if (made != 0 and linux.errno(made) != .EXIST) return error.VolumeRoot;
    const result = linux.mkdirat(linux.AT.FDCWD, path, 0o700);
    if (result != 0 and linux.errno(result) != .EXIST) return error.VolumeRoot;
    if (@as(u64, target_gib) << 18 > current_blocks) {
        grow(target_gib) catch |err| std.log.warn("volume growth failed {s}", .{@errorName(err)});
    }
    const io = Io.Threaded.global_single_threaded.io();
    const dir = try root(io);
    defer dir.close(io);
    dir.deleteDir(io, pending) catch |err| if (err != error.FileNotFound) return err;
}

fn root(io: Io) !Io.Dir {
    return Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false, .iterate = true });
}

fn ensure(io: Io, dir: Io.Dir, name: []const u8) !Io.Dir {
    if (!mounts.validName(name)) return error.InvalidVolumeName;
    var created = true;
    dir.createDir(io, name, .fromMode(0o700)) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        created = false;
    };
    const selected = try dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    errdefer selected.close(io);
    if (created and linux.fchown(selected.handle, 65534, 65534) != 0) return error.VolumeOwner;
    return selected;
}

pub const Trees = struct {
    list: mounts.List = .{},
    fds: [mounts.limit]i32 = undefined,
    count: usize = 0,

    pub fn prepareAll(self: *Trees, io: Io, entries: []const mounts.Named, slot: u16) !void {
        std.debug.assert(self.count == 0);
        for (entries) |entry| try self.list.insert(entry);
        for (self.list.slice()) |entry| {
            const fd = if (entry.source == .guest) try guestTree(entry, slot) else try prepare(io, entry);
            self.fds[self.count] = fd;
            self.count += 1;
            if (entry.source.localBind()) {
                const stat = try metadata(fd);
                self.list.entries[self.count - 1].file = linux.S.ISREG(stat.mode);
            }
            if (entry.read_only and entry.source != .volume) try protect(fd);
        }
    }

    // Linux v6.12.121 include/uapi/linux/mount.h. Allow executables
    // only on detached Docker volume clones. Keep NODEV and NOSUID.
    pub fn finishVolume(self: *Trees, i: usize, read_only: bool) !void {
        std.debug.assert(self.list.slice()[i].source == .volume);
        const attrs = [4]u64{ 2 | 4 | @as(u64, @intFromBool(read_only)), 8, 0, 0 };
        if (linux.syscall5(.mount_setattr, @intCast(self.fds[i]), @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&attrs), @sizeOf(@TypeOf(attrs))) != 0)
            return error.VolumeMountFlags;
    }

    pub fn close(self: *Trees) void {
        for (self.fds[0..self.count]) |fd| {
            if (linux.close(fd) != 0) std.process.exit(64);
        }
        self.count = 0;
    }
};

// Linux v6.12.121 include/uapi/linux/mount.h mount_attr version 0.
// Apply flags on the detached descriptor before publishing it. Resolving
// an absolute target again could follow a concurrent rename in a parent.
pub fn protect(fd: i32) !void {
    const attrs = [4]u64{ 1 | 2 | 4 | 8, 0, 0, 0 }; // RDONLY, NOSUID, NODEV, NOEXEC
    if (linux.syscall5(.mount_setattr, @intCast(fd), @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&attrs), @sizeOf(@TypeOf(attrs))) != 0) return error.ReadOnlyVolume;
}

fn liveTree(io: Io, volume: mounts.Named) !i32 {
    try volume.validate();
    var buffer: [40]u8 = undefined;
    const source_path = try std.fmt.bufPrint(&buffer, "/image/src/{s}", .{volume.name});
    var dir = try Io.Dir.openDirAbsolute(io, source_path, .{ .follow_symlinks = false });
    defer dir.close(io);
    if (volume.relative.len != 0) {
        var parts = std.mem.splitScalar(u8, volume.relative, '/');
        while (parts.next()) |part| {
            if (volume.file and parts.peek() == null) {
                const file = try dir.openFile(io, part, .{ .follow_symlinks = false });
                defer file.close(io);
                if ((try file.stat(io)).kind != .file) return error.InvalidProject;
                return cloneTree(file.handle);
            }
            const next = try dir.openDir(io, part, .{ .follow_symlinks = false });
            dir.close(io);
            dir = next;
        }
    }
    return cloneTree(dir.handle);
}

// Sibling of the inventory root. No name in a volume request can reach it.
const binds = "/image/cache/wick-binds";

fn localTree(io: Io, volume: mounts.Named) !i32 {
    var dir = try Io.Dir.openDirAbsolute(io, binds, .{ .follow_symlinks = false });
    defer dir.close(io);
    var parts = std.mem.splitScalar(u8, volume.name[1..], '/');
    while (parts.next()) |part| {
        var created = false;
        if (volume.source == .local_create) {
            created = true;
            dir.createDir(io, part, .fromMode(0o755)) catch |err| {
                if (err != error.PathAlreadyExists) return err;
                created = false;
            };
        }
        const next = dir.openDir(io, part, .{ .follow_symlinks = false, .iterate = true }) catch |err| {
            if (err != error.NotDir or parts.peek() != null) return err;
            // O_PATH pins special files without activating them. Check the pinned inode.
            var buf: [257]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&buf, "{s}", .{part}, 0);
            const raw = linux.openat(dir.handle, name.ptr, .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
            if (raw > std.math.maxInt(i32)) return error.InvalidBindSource;
            const fd: i32 = @intCast(raw);
            defer _ = linux.close(fd);
            if (!linux.S.ISREG((try metadata(fd)).mode)) return error.InvalidBindSource;
            return cloneTree(fd);
        };
        dir.close(io);
        dir = next;
        if (created and linux.fchown(dir.handle, 65534, 65534) != 0) return error.VolumeOwner;
    }
    return cloneTree(dir.handle);
}

// Linux 6.12.121 open_tree(2) clones only the selected immutable tree.
// The pool keeps the digest pinned through the last container removal.
fn imageTree(io: Io, volume: mounts.Named) !i32 {
    const base = volume.image_base orelse return error.InvalidBase;
    if (base.index >= @import("../transport/slots.zig").base_max or base.manifest.len != 64) return error.InvalidBase;
    var buf: [64]u8 = undefined;
    const root_path = try std.fmt.bufPrint(&buf, "/bases/base{d}", .{@as(u16, base.index) + 1});
    const root_dir = try Io.Dir.openDirAbsolute(io, root_path, .{ .follow_symlinks = false, .iterate = true });
    defer root_dir.close(io);
    if (linux.flock(root_dir.handle, std.posix.LOCK.SH) != 0) return error.BaseLock;
    var marker: [65]u8 = undefined;
    if (!std.mem.eql(u8, try root_dir.readFile(io, "ready", &marker), base.manifest)) return error.ImageChanged;
    const tree = try root_dir.openDir(io, "tree", .{ .follow_symlinks = false, .iterate = true });
    defer tree.close(io);
    if (volume.relative.len != 0) return cloneSubdirectory(tree, volume.relative);
    return cloneTree(tree.handle);
}

pub fn prepare(io: Io, volume: mounts.Named) !i32 {
    try volume.validate();
    if (volume.source == .image) return imageTree(io, volume);
    if (volume.source.localBind()) return localTree(io, volume);
    if (volume.source == .writeback) {
        const tree = try @import("../workspace/writeback_guest.zig").prepare(io);
        defer tree.close(io);
        return cloneTree(tree.handle);
    }
    if (volume.source == .disk) {
        const tree = try @import("../workspace/disk_guest.zig").prepare(io);
        defer tree.close(io);
        return cloneTree(tree.handle);
    }
    if (volume.source == .replica) {
        try @import("../workspace/replica_guest.zig").init(io);
        const replica = try Io.Dir.openDirAbsolute(io, "/image/cache/tree", .{});
        defer replica.close(io);
        return cloneTree(replica.handle);
    }
    if (volume.source == .live) return liveTree(io, volume);
    const dir = try root(io);
    defer dir.close(io);
    const selected = try dir.openDir(io, volume.name, .{ .follow_symlinks = false, .iterate = true });
    defer selected.close(io);
    if (volume.relative.len != 0) return cloneSubdirectory(selected, volume.relative);
    return cloneTree(selected.handle);
}

// Linux v6.12.121 include/uapi/linux/openat2.h, fs/open.c do_sys_openat2.
// Resolve the whole path in one confined lookup even if another container
// renames components. Never fall back to walking an unchecked path.
fn cloneSubdirectory(parent: Io.Dir, relative: []const u8) !i32 {
    const OpenHow = extern struct { flags: u64, mode: u64, resolve: u64 };
    comptime std.debug.assert(@sizeOf(OpenHow) == 24 and @offsetOf(OpenHow, "resolve") == 16);
    const no_xdev = 0x01;
    const no_symlinks = 0x04;
    const beneath = 0x08;
    const flags = linux.O{ .DIRECTORY = true, .CLOEXEC = true, .PATH = true };
    const how = OpenHow{ .flags = @as(u32, @bitCast(flags)), .mode = 0, .resolve = no_xdev | no_symlinks | beneath };
    var buffer: [257]u8 = undefined;
    const subdir = try std.fmt.bufPrintSentinel(&buffer, "{s}", .{relative}, 0);
    const raw = linux.syscall4(.openat2, @intCast(parent.handle), @intFromPtr(subdir.ptr), @intFromPtr(&how), @sizeOf(OpenHow));
    if (raw > std.math.maxInt(i32)) return error.InvalidVolumeSubpath;
    const fd: i32 = @intCast(raw);
    defer if (linux.close(fd) != 0) std.process.exit(64);
    return cloneTree(fd);
}

// Linux v6.12.121 fs/namespace.c open_tree(OPEN_TREE_CLONE).
// The launcher owns a private mount namespace. Pin a single filesystem
// before chroot, without recursively importing any guest submounts.
fn guestTree(entry: mounts.Named, slot: u16) !i32 {
    const kind = mounts.Guest.parse(entry.name).?;
    const cgroup = @import("../guest/cgroup.zig");
    // SAFETY: slotPath initializes the returned sentinel-terminated path.
    var cgroup_path: cgroup.PathBuffer = undefined;
    const source_path: [*:0]const u8 = switch (kind) {
        .socket => if (entry.control()) @import("../guest/Control.zig").paths[slot].ptr else @import("../monitor/observer.zig").path,
        .cgroup => cgroup.slotPath(slot, "", &cgroup_path).ptr,
        .proc, .sys => "/mnt",
    };
    // work<N> starts at 0700. Grant traversal only on this slot's
    // directory. The parent stays private and the clone is read-only.
    if (kind == .cgroup and linux.syscall3(.fchmodat, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(source_path), 0o755) != 0) return error.MonitorMode;
    const temporary = kind == .proc or kind == .sys;
    if (temporary) {
        const fs: [*:0]const u8 = if (kind == .proc) "proc" else "sysfs";
        const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC | linux.MS.RDONLY;
        if (linux.mount(fs, source_path, fs, flags, 0) != 0) return error.MonitorMount;
    }
    defer if (temporary and linux.umount2(source_path, 0) != 0) std.process.exit(64);
    const fd = linux.openat(linux.AT.FDCWD, source_path, .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (fd > std.math.maxInt(i32)) return error.MonitorSource;
    defer _ = linux.close(@intCast(fd));
    return cloneTree(@intCast(fd));
}

pub fn cloneTree(fd: i32) !i32 {
    const open_tree_clone = 1;
    const flags = open_tree_clone | linux.AT.EMPTY_PATH | @as(u32, @bitCast(linux.O{ .CLOEXEC = true }));
    const raw = linux.syscall3(.open_tree, @intCast(fd), @intFromPtr(""), flags);
    if (raw > std.math.maxInt(i32)) return error.CloneVolume;
    return @intCast(raw);
}

fn metadata(fd: i32) !linux.Statx {
    var stat = std.mem.zeroes(linux.Statx);
    const mask = linux.STATX{ .TYPE = true, .MODE = true, .UID = true, .GID = true };
    if (linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &stat) != 0) return error.VolumeOwner;
    return stat;
}

// Apply image directory metadata before publishing a fresh named volume.
// Never walk into a populated tree or modify host paths or a read-only grant.
fn initializeDirectory(io: Io, fd: i32, dest: Io.Dir, uid: u32) !void {
    const tree = Io.Dir{ .handle = fd };
    const dir = try tree.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const current = try metadata(dir.handle);
    if (current.uid != 65534 or current.gid != 65534 or current.mode & 0o7777 != 0o700) return;
    var iter = dir.iterate();
    if (try iter.next(io) != null) return;
    const image = try metadata(dest.handle);
    // Explicit service accounts may inherit directories the image assigned
    // to them. Keep the existing fallback for unrelated or missing paths.
    if (uid != 0 and uid != image.uid) return;
    if (linux.fchown(dir.handle, image.uid, image.gid) != 0) return error.VolumeOwner;
    if (linux.fchmod(dir.handle, image.mode & 0o1777) != 0) return error.VolumeMode;
}

pub fn attach(io: Io, fd: i32, parent: Io.Dir, volume: mounts.Named, create: bool, init_uid: ?u32) !void {
    const leaf = std.fs.path.basename(volume.target);
    if (volume.file) {
        const dest = parent.openFile(io, leaf, .{ .follow_symlinks = false }) catch |err| blk: {
            if (!create or err != error.FileNotFound) return err;
            break :blk try parent.createFile(io, leaf, .{ .exclusive = true });
        };
        defer dest.close(io);
        if ((try dest.stat(io)).kind != .file) return error.InvalidVolumeTarget;
        return move(fd, dest.handle);
    }
    if (create) parent.createDir(io, leaf, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
    const dest = try parent.openDir(io, leaf, .{ .follow_symlinks = false, .iterate = true });
    defer dest.close(io);
    if (!volume.no_copy) {
        if (init_uid != null and create and volume.source == .volume and !volume.read_only)
            try initializeDirectory(io, fd, dest, init_uid.?);
    }
    try move(fd, dest.handle);
}

fn move(fd: i32, target: i32) !void {
    var flags = std.mem.zeroes(linux.MOVE_MOUNT);
    flags.F_EMPTY_PATH = true;
    flags.T_EMPTY_PATH = true;
    if (linux.move_mount(fd, "", target, "", flags) != 0) return error.AttachVolume;
}

// Linux v6.12.121 fs/ext4/xattr_trusted.c and fs/xattr.c. The trusted
// namespace requires CAP_SYS_ADMIN, which workloads never receive. Moving
// or deleting the volume inode moves or deletes its metadata with it.
const wire = @import("volume_wire.zig");
const attribute = "trusted.wick.labels";
var incoming: wire.Packet = .{};
var name_parts: wire.NameParts = .{};

fn inventory(fd: i32, io: Io, dir: Io.Dir, name: []const u8) !void {
    const selected = try dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    defer selected.close(io);
    var data: [wire.maximum]u8 = undefined;
    const size = linux.fgetxattr(selected.handle, attribute, &data, data.len);
    if (linux.errno(size) != .NODATA) {
        if (size == 0 or size > data.len) return error.BadVolumeLabels;
        var offset: usize = 0;
        while (offset < size) : (offset += wire.chunk) {
            var encoded: [24]u8 = undefined;
            var message: [26]u8 = undefined;
            const text = wire.encode(data[offset..size], &encoded);
            try send(fd, try std.fmt.bufPrint(&message, "T {s}", .{text}));
            try grant(fd);
        }
    }
    var rest = name;
    while (rest.len > wire.tail_max) : (rest = rest[wire.name_chunk..]) {
        var line: [2 + wire.name_chunk]u8 = undefined;
        try send(fd, try std.fmt.bufPrint(&line, "N {s}", .{rest[0..wire.name_chunk]}));
        try grant(fd);
    }
    try send(fd, rest);
    try grant(fd);
}

fn grant(fd: i32) !void {
    var ack: [32]u8 = undefined;
    if (linux.read(fd, &ack, ack.len) != 6 or !std.mem.eql(u8, ack[0..6], "1 V L\n"))
        return error.BadInventoryGrant;
}

// Wick v1 volume exchange. L grants one inventory entry. '-' ends the
// scan. T stages labels, M creates with labels, C creates without them.
// D removes an unreferenced tree. Each mutation returns '+' or '!'.
// Wick volume v1 S reports Linux 6.12 statfs counts in 4 KiB
// blocks. Never scan a live container tree or trust its pathnames.
fn diskStats() !@import("guest_abi").struct_statfs {
    var stats = @import("guest_abi").struct_statfs{};
    if (linux.syscall2(.statfs, @intFromPtr(path), @intFromPtr(&stats)) != 0 or stats.f_bsize != 4096) return error.VolumeStats;
    return stats;
}

pub fn usage(buf: *[32]u8) ![]const u8 {
    const stats = try diskStats();
    return std.fmt.bufPrint(buf, "1 V S {x} {x} {x}\n", .{ stats.f_blocks, stats.f_bavail, stats.f_ffree });
}

// P removes one unreferenced volume. Measure the net change on the
// shared filesystem, including metadata released by directory removal.
pub fn prune(frame: []const u8, buf: *[32]u8) ![]const u8 {
    const before = try diskStats();
    if (!try change(frame)) return "1 V !\n";
    const after = diskStats() catch return "1 V + 0\n";
    return std.fmt.bufPrint(buf, "1 V + {x}\n", .{after.f_bavail -| before.f_bavail});
}

pub fn control(fd: i32, frame: []const u8) !void {
    if (std.mem.eql(u8, frame, "1 V L\n")) {
        const io = Io.Threaded.global_single_threaded.io();
        const dir = try root(io);
        defer dir.close(io);
        var iter = dir.iterate();
        for (0..mounts.volumes_max + 1) |_| {
            const entry = try iter.next(io) orelse return send(fd, "-");
            if (entry.kind != .directory or !mounts.validName(entry.name)) return error.BadVolume;
            try inventory(fd, io, dir, entry.name);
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
    // A single supervisor serializes complete requests for this disk.
    const value = frame[6 .. frame.len - 1];
    if (frame[4] == 'N' or frame[4] == 'T') {
        const result = if (frame[4] == 'N') name_parts.append(value) else if (name_parts.len == 0) incoming.append(value) else error.BadVolumeChunk;
        result catch {
            incoming.len = 0;
            name_parts.len = 0;
            return false;
        };
        return true;
    }
    defer incoming.len = 0;
    const name = name_parts.finish(value) catch return false;
    if ((frame[4] == 'M') != (incoming.len > 0)) return false;
    mutate(io, dir, frame[4], name) catch return false;
    return true;
}

fn mutate(io: Io, dir: Io.Dir, action: u8, name: []const u8) !void {
    if (!mounts.validName(name)) return error.InvalidVolumeName;
    switch (action) {
        // Linux v6.12.121 include/uapi/linux/fs.h RENAME_NOREPLACE.
        // Publish the name and trusted metadata together, never replacing
        // an existing volume or exposing an unlabeled partial creation.
        'M' => {
            try dir.createDir(io, pending, .fromMode(0o700));
            errdefer dir.deleteDir(io, pending) catch {};
            const selected = try dir.openDir(io, pending, .{ .follow_symlinks = false, .iterate = true });
            defer selected.close(io);
            if (linux.fchown(selected.handle, 65534, 65534) != 0) return error.VolumeOwner;
            if (linux.fsetxattr(selected.handle, attribute, &incoming.bytes, incoming.len, 1) != 0)
                return error.VolumeLabels;
            if (linux.fsync(selected.handle) != 0) return error.VolumeSync;
            var buf: [mounts.name_max + 1]u8 = undefined;
            @memcpy(buf[0..name.len], name);
            buf[name.len] = 0;
            const target = buf[0..name.len :0];
            if (linux.renameat2(dir.handle, pending, dir.handle, target.ptr, .{ .NOREPLACE = true }) != 0)
                return error.VolumePublish;
        },
        'C' => {
            const selected = try ensure(io, dir, name);
            defer selected.close(io);
            if (linux.fsync(selected.handle) != 0) return error.VolumeSync;
        },
        'D', 'P' => try dir.deleteTree(io, name),
        else => return error.InvalidVolumeRequest,
    }
    if (linux.fsync(dir.handle) != 0) return error.VolumeSync;
}

fn send(fd: i32, value: []const u8) !void {
    var buf: [32]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "1 V {s}\n", .{value});
    if (linux.write(fd, line.ptr, line.len) != line.len) return error.Disconnected;
}
