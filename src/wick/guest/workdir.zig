// OCI Image Spec v1.1.1 layer.md, File Attributes. Retain the numeric
// owner of each layer directory in the base, independent of which
// container first populates it. Ordinary root-owned /tmp stays root-owned.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Ids = @import("../container/identity.zig").Ids;

// POSIX.1-2017 pax, ustar header uid and gid fields. Unsupported owner
// encodings keep the extractor's root ownership and never qualify for remap.
fn ownerId(raw: *const [8]u8) ?u32 {
    const digits = std.mem.trim(u8, raw, " \x00");
    if (digits.len == 0) return null;
    for (digits) |digit| if (digit < '0' or digit > '7') return null;
    return std.fmt.parseInt(u32, digits, 8) catch null;
}

pub fn directoryOwner(fd: i32, header: *const [512]u8) !void {
    // A later layer can change both ownership and the sticky bit. Apply
    // the pair together so stale permissions never grant ownership.
    const uid = ownerId(header[108..116]);
    const gid = ownerId(header[116..124]);
    const owner: Ids = if (uid != null and gid != null)
        .{ .uid = uid.?, .gid = gid.? }
    else
        .{ .uid = 0, .gid = 0 };
    if (linux.fchown(fd, owner.uid, owner.gid) != 0) return error.DirectoryOwnership;
}

fn eligible(owner: Ids, mode: u16) bool {
    return owner.uid != 0 and mode & 0o1777 == 0o1777;
}

// A default Docker process can create files in a root-owned image
// WORKDIR. Give Wick's fallback identity that ability on the private
// directory alone. Never recurse through a root-owned working tree.
fn privateWorkdir(owner: Ids, mode: u16) bool {
    return owner.uid == 0 and owner.gid == 0 and mode & 0o7777 == 0o755;
}

fn adopt(dir: Io.Dir, expected: ?Ids, ids: Ids, image_workdir: bool) !?Ids {
    var stat: linux.Statx = std.mem.zeroes(linux.Statx);
    const mask: linux.STATX = .{ .MODE = true, .UID = true, .GID = true };
    if (linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, mask, &stat) != 0)
        return error.DirectoryOwnership;
    const owner: Ids = .{ .uid = stat.uid, .gid = stat.gid };
    if (image_workdir and privateWorkdir(owner, stat.mode)) {
        std.debug.assert(expected == null);
        if (linux.fchown(dir.handle, ids.uid, ids.gid) != 0) return error.DirectoryOwnership;
        return null;
    }
    if (!eligible(owner, stat.mode)) return null;
    if (expected) |parent| {
        if (!std.meta.eql(parent, owner)) return null;
    }
    if (linux.fchown(dir.handle, ids.uid, ids.gid) != 0) return error.DirectoryOwnership;
    return owner;
}

// Only on a new, private root before attaching mounts or executing image
// code. A non-root entrypoint may need to restore permissions (e.g. tar)
// inside an image's pre-created 01777 working tree. Follow only matching
// directories, never links, files, mounted data or a previously used root.
pub fn prepare(io: Io, root: Io.Dir, cwd: []const u8, ids: Ids, image_workdir: bool) !void {
    const fs = @import("rootfs.zig");
    const path = std.mem.trim(u8, cwd, "/");
    if (path.len == 0) return;
    fs.safe(path) catch return;
    const parent = fs.walkParent(io, root, path, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
        else => return err,
    };
    defer parent.close(io);
    const options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
    const dir = parent.openDir(io, std.fs.path.basename(path), options) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
        else => return err,
    };
    defer dir.close(io);
    const owner = try adopt(dir, null, ids, image_workdir) orelse return;
    var walker = try dir.walkSelectively(std.heap.page_allocator);
    defer {
        while (walker.stack.items.len != 0) walker.leave(io);
        walker.deinit();
    }
    // Bound the optional workdir adoption walk separately from extraction.
    for (0..32 * 16384) |_| {
        const entry = try walker.next(io) orelse return;
        if (entry.kind != .directory) continue;
        try fs.safe(entry.path);
        const child = try entry.dir.openDir(io, entry.basename, options);
        defer child.close(io);
        if (try adopt(child, owner, ids, false) != null) try walker.enter(io, entry);
    } else return error.TooManyEntries;
}

test "only non-root sticky shared image directories qualify for adoption" {
    const t = std.testing;
    const user = Ids{ .uid = 33, .gid = 33 };
    try t.expectEqual(@as(?u32, 33), ownerId("0000041\x00"));
    try t.expectEqual(null, ownerId("00000_1\x00"));
    try t.expectEqual(null, ownerId("0000048\x00"));
    try t.expect(eligible(user, 0o41777));
    try t.expect(!eligible(.{ .uid = 0, .gid = 0 }, 0o41777));
    try t.expect(!eligible(user, 0o40777));
    try t.expect(!eligible(user, 0o41755));
}

test "default writable workdir adoption excludes sticky and restricted directories" {
    const root = Ids{ .uid = 0, .gid = 0 };
    try std.testing.expect(privateWorkdir(root, 0o40755));
    try std.testing.expect(!privateWorkdir(root, 0o41777));
    try std.testing.expect(!privateWorkdir(root, 0o40555));
    try std.testing.expect(!privateWorkdir(root, 0o40700));
    try std.testing.expect(!privateWorkdir(.{ .uid = 0, .gid = 33 }, 0o40755));
}
