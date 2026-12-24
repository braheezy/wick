// Linux 6.12.121 tmpfs and mount namespaces. The launcher owns a writable
// root outside the workload chroot. Only the read-only clone enters it.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const wire = @import("replica.zig");
const base = "/image/cache";

fn ownDirectory(io: Io, root: Io.Dir, path: []const u8) !void {
    const dir = try root.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    if (linux.fchown(dir.handle, 65534, 65534) != 0) return error.WorkspaceOwner;
}

pub fn init(io: Io) !void {
    const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
    // Allow page rounding for small files plus metadata and the pending file.
    const opts = "size=48m,nr_inodes=5120,mode=0700";
    if (linux.mount("tmpfs", base, "tmpfs", flags, @intFromPtr(opts)) != 0)
        return error.WorkspaceMount;
    try Io.Dir.createDirAbsolute(io, base ++ "/tree", .fromMode(0o755));
    try ownDirectory(io, Io.Dir.cwd(), base ++ "/tree");
    try refresh(io);
}

const State = struct {
    old: wire.Index = .{},
    next: wire.Index = .{},
    delta: wire.Delta,
    previous: [wire.manifest_max + 1]u8 = undefined,
    incoming: [wire.manifest_max + 1]u8 = undefined,
    data: [wire.file_max + 1]u8 = undefined,
};

fn removeObsolete(io: Io, tree: Io.Dir, state: *const State) !void {
    var count = state.old.count;
    while (count != 0) {
        count -= 1;
        const old = state.old.entries[count];
        if (!state.delta.remove.isSet(count)) continue;
        if (old.digest == null) {
            try tree.deleteDir(io, old.path);
        } else try tree.deleteFile(io, old.path);
    }
}

// After a partial update the old manifest cannot describe the tree. Keep
// the mounted directory itself and discard its bounded private contents.
fn clear(io: Io, tree: Io.Dir) !void {
    var iter = tree.iterate();
    for (0..wire.max_entries + 1) |_| {
        const entry = try iter.next(io) orelse return;
        try tree.deleteTree(io, entry.name);
    }
    return error.WorkspaceFull;
}

fn update(io: Io, root: Io.Dir, tree: Io.Dir, state: *State) !void {
    const source = try Io.Dir.openDirAbsolute(io, "/image/src/project", .{});
    defer source.close(io);
    var remaining: usize = wire.total_max;
    for (state.next.items(), 0..) |item, index| {
        if (state.delta.keep.isSet(index)) continue;
        const expected = item.digest orelse {
            try tree.createDir(io, item.path, .fromMode(0o755));
            try ownDirectory(io, tree, item.path);
            continue;
        };
        const bytes = try source.readFile(io, item.path, &state.data);
        if (bytes.len > wire.file_max or bytes.len > remaining) return error.WorkspaceFull;
        remaining -= bytes.len;
        if (!std.mem.eql(u8, &wire.hash(bytes), &expected)) return error.WorkspaceChanged;
        const temp = try root.createFile(io, "pending", .{ .permissions = .fromMode(0o444) });
        defer temp.close(io);
        try temp.writeStreamingAll(io, bytes);
        if (linux.fchown(temp.handle, 65534, 65534) != 0) return error.WorkspaceOwner;
        try root.rename("pending", tree, item.path, io);
    }
}

pub fn refresh(io: Io) !void {
    const root = try Io.Dir.openDirAbsolute(io, base, .{});
    defer root.close(io);
    const stage = try Io.Dir.openDirAbsolute(io, "/image/src", .{});
    defer stage.close(io);
    const file = try stage.openFile(io, wire.name, .{ .follow_symlinks = false });
    defer file.close(io);
    var wanted: wire.Digest = undefined;
    if (try file.readPositionalAll(io, &wanted, 0) != wanted.len) return error.BadManifest;
    var current: wire.Digest = undefined;
    const previous = root.readFile(io, "ready", &current) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    if (std.mem.eql(u8, &wanted, previous)) return;

    const state = try std.heap.page_allocator.create(State);
    defer std.heap.page_allocator.destroy(state);
    state.old.count = 0;
    const size = try file.readPositionalAll(io, &state.incoming, wanted.len);
    const bytes = state.incoming[0..size];
    if (size > wire.manifest_max or !std.mem.eql(u8, &wire.hash(bytes), &wanted))
        return error.BadManifest;
    try state.next.decode(bytes);
    const tree = try root.openDir(io, "tree", .{ .iterate = true });
    defer tree.close(io);
    if (previous.len != 0) {
        const prior = try root.readFile(io, "index", &state.previous);
        if (!std.mem.eql(u8, &wire.hash(prior), previous)) return error.BadManifest;
        try state.old.decode(prior);
        state.delta = wire.diff(state.old.items(), state.next.items());
        try root.deleteFile(io, "ready");
        try removeObsolete(io, tree, state);
    } else {
        state.delta = .{};
        try clear(io, tree);
    }
    try update(io, root, tree, state);
    try root.writeFile(io, .{ .sub_path = "index", .data = bytes });
    try root.writeFile(io, .{ .sub_path = "token", .data = &wanted });
    try root.rename("token", root, "ready", io);
}
