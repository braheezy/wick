// Linux v6.12.121 fs/locks.c (flock), fs/ext4/xattr_trusted.c.
// Called in a single-threaded launcher before attaching any user mounts.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const marker = "trusted.wick.populating";
const options: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };

const Frame = struct {
    src: Dir,
    dst: Dir,
    iterator: Dir.Iterator,

    fn close(self: Frame, io: Io) void {
        self.src.close(io);
        self.dst.close(io);
    }

    fn open(io: Io, src: Dir, dst: Dir, name: []const u8) !Frame {
        const from = try src.openDir(io, name, options);
        errdefer from.close(io);
        const to = try dst.openDir(io, name, options);
        return .{ .src = from, .dst = to, .iterator = from.iterate() };
    }
};

// SAFETY: Only frames below depth are read, after Frame.open initializes them.
var stack: [64]Frame = undefined;
// SAFETY: Consumers use only the prefix returned by a successful read.
var buffer: [64 * 1024]u8 = undefined;

fn inherit(src: i32, dst: i32) !void {
    var info = std.mem.zeroes(linux.Statx);
    if (linux.statx(src, "", linux.AT.EMPTY_PATH, .{ .MODE = true, .UID = true, .GID = true }, &info) != 0)
        return error.VolumeMetadata;
    if (linux.fchown(dst, info.uid, info.gid) != 0) return error.VolumeOwner;
    if (linux.fchmod(dst, info.mode & 0o1777) != 0) return error.VolumeMode;
}

fn copyFile(io: Io, frame: *Frame, name: []const u8) !void {
    const src = try frame.src.openFile(io, name, .{ .follow_symlinks = false });
    defer src.close(io);
    const dst = try frame.dst.createFile(io, name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer dst.close(io);
    while (true) {
        const n = src.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try dst.writeStreamingAll(io, buffer[0..n]);
    }
    try inherit(src.handle, dst.handle);
}

fn copyTree(io: Io, src: Dir, dst: Dir) !void {
    stack[0] = try Frame.open(io, src, dst, ".");
    var depth: usize = 1;
    defer for (stack[0..depth]) |frame| frame.close(io);
    while (depth > 0) {
        const frame = &stack[depth - 1];
        const entry = try frame.iterator.next(io) orelse {
            try inherit(frame.src.handle, frame.dst.handle);
            frame.close(io);
            depth -= 1;
            continue;
        };
        switch (entry.kind) {
            .directory => {
                if (depth == stack.len) return error.VolumeTreeTooDeep;
                try frame.dst.createDir(io, entry.name, .fromMode(0o700));
                stack[depth] = try Frame.open(io, frame.src, frame.dst, entry.name);
                depth += 1;
            },
            .file => try copyFile(io, frame, entry.name),
            .sym_link => {
                const n = try frame.src.readLink(io, entry.name, &buffer);
                try frame.dst.symLink(io, buffer[0..n], entry.name, .{});
            },
            else => return error.UnsupportedVolumeEntry,
        }
    }
}

pub fn seed(io: Io, fd: i32, src: Dir) !void {
    const tree = Dir{ .handle = fd };
    const dst = try tree.openDir(io, ".", options);
    defer dst.close(io);
    // LOCK_EX | LOCK_NB. A failed copy must never look like a reusable volume.
    if (linux.flock(dst.handle, 2 | 4) != 0) return error.VolumeBusy;
    if (linux.errno(linux.fgetxattr(dst.handle, marker, &buffer, 1)) != .NODATA)
        return error.IncompleteVolumeCopy;
    var existing = dst.iterate();
    if (try existing.next(io) != null) return;
    var image = src.iterate();
    if (try image.next(io) == null) return;
    if (linux.fsetxattr(dst.handle, marker, "1", 1, 0) != 0) return error.VolumeMetadata;
    try copyTree(io, src, dst);
    if (linux.fremovexattr(dst.handle, marker) != 0) return error.VolumeMetadata;
}
