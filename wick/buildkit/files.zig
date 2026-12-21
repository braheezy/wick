// fsutil 586307ad452f send.go. File IDs are positions in the ordered stat
// stream, including directories. Reopen only requested regular files through
// the original directory descriptor and never follow an intervening symlink.
const std = @import("std");
const u = @import("../runtime/util.zig");
const root = @import("../guest/rootfs.zig");
const Str = u.Str;
const p = @import("proto.zig");
const t = p.tags;
const Rpc = @import("http2.zig").Rpc;
const Filter = @import("filter.zig");
const Files = @This();
const Entry = struct {
    path: Str,
    link: Str = "",
    mode: u32,
    size: u64,
    mtime_ns: i64,
    requested: bool = false,
    fn packet(entry: Entry, a: u.A) !Str {
        var msg = p.Encode{ .a = a };
        try msg.put(t.Stat.path, entry.path);
        try msg.num(t.Stat.mode, entry.mode);
        try msg.num(t.Stat.modTime, @bitCast(entry.mtime_ns));
        if (entry.size != 0) try msg.num(t.Stat.size, entry.size);
        if (entry.link.len != 0) try msg.put(t.Stat.linkname, entry.link);
        return msg.data();
    }
};
a: u.A,
io: std.Io,
dir: std.Io.Dir,
filter: Filter,
entries: std.ArrayList(Entry) = .empty,
pending: std.ArrayList(usize) = .empty,
index: usize = 0,
cursor: usize = 0,
offset: u64 = 0,
file: ?std.Io.File = null,
visited: usize = 0,

pub fn init(a: u.A, io: std.Io, path: Str, h: @import("hpack.zig").Headers) !Files {
    const base = try u.cwd.openDir(io, path, .{ .iterate = true });
    errdefer base.close(io);
    var f = Files{ .a = a, .io = io, .dir = base, .filter = try Filter.init(a, h) };
    try f.walk(base, "", 0);
    return f;
}
pub fn deinit(f: *Files) void {
    if (f.file) |file| file.close(f.io);
    f.dir.close(f.io);
}
fn less(_: void, l: Str, r: Str) bool {
    return std.mem.lessThan(u8, l, r);
}
fn walk(f: *Files, dir: std.Io.Dir, parent: Str, depth: u8) anyerror!void {
    if (depth >= 48) return error.PathTooDeep;
    var names: std.ArrayList(Str) = .empty;
    var it = dir.iterate();
    while (try it.next(f.io)) |entry| {
        if (f.visited >= 250000) return error.ContextTooLarge;
        f.visited += 1;
        try names.append(f.a, try f.a.dupe(u8, entry.name));
    }
    std.mem.sort(Str, names.items, {}, less);
    for (names.items) |name| {
        const path = if (parent.len == 0) name else try u.fmt(f.a, "{s}/{s}", .{ parent, name });
        if (path.len > 1024) return error.PathTooLong;
        const stat = try dir.statFile(f.io, name, .{ .follow_symlinks = false });
        if (!try f.filter.allowed(path, stat.kind == .directory)) continue;
        const kind: u32 = switch (stat.kind) {
            .file => 0,
            .directory => 1 << 31,
            .sym_link => 1 << 27,
            else => continue,
        };
        var entry = Entry{
            .path = path,
            .mode = kind | (stat.permissions.toMode() & 0o777),
            .size = if (stat.kind == .file) stat.size else 0,
            .mtime_ns = std.math.cast(i64, stat.mtime.nanoseconds) orelse return error.InvalidTimestamp,
        };
        if (stat.kind == .sym_link) {
            var buf: [4096]u8 = undefined;
            const n = try dir.readLink(f.io, name, &buf);
            entry.link = try f.a.dupe(u8, buf[0..n]);
        }
        try f.entries.append(f.a, entry);
        if (stat.kind == .directory) {
            const child = try dir.openDir(f.io, name, .{ .iterate = true, .follow_symlinks = false });
            defer child.close(f.io);
            try f.walk(child, path, depth + 1);
        }
    }
}
pub fn packet(f: *Files, r: *Rpc, data: Str) !bool {
    switch (try p.num(data, t.Packet.type)) {
        t.PacketType.PACKET_REQ => {
            const id = try p.num(data, t.Packet.ID);
            if (id >= f.index or id >= f.entries.items.len) return error.BadFileId;
            const entry = &f.entries.items[id];
            if (entry.mode & ~@as(u32, 0o777) != 0 or entry.requested) return error.InvalidFileRequest;
            entry.requested = true;
            try f.pending.append(f.a, id);
            return false;
        },
        t.PacketType.PACKET_FIN => {
            if (f.cursor != f.pending.items.len or f.index <= f.entries.items.len) return error.PrematureFinish;
            try r.send(data);
            return true;
        },
        else => return error.FileSyncRejected,
    }
}
pub fn produce(f: *Files, r: *Rpc, a: u.A) !bool {
    var msg = p.Encode{ .a = a };
    if (f.cursor < f.pending.items.len) {
        const id = f.pending.items[f.cursor];
        if (f.file == null) {
            const path = f.entries.items[id].path;
            const dir = try root.walkParent(f.io, f.dir, path, false);
            defer dir.close(f.io);
            f.file = try dir.openFile(f.io, std.fs.path.basename(path), .{ .follow_symlinks = false, .allow_directory = false });
            if ((try f.file.?.stat(f.io)).kind != .file) return error.ChangedContext;
        }
        var buf: [32768]u8 = undefined;
        const n = try f.file.?.readPositional(f.io, &.{&buf}, f.offset);
        const entry = f.entries.items[id];
        if (n > entry.size - f.offset or (n == 0 and f.offset != entry.size)) return error.ChangedContext;
        f.offset += n;
        try msg.num(t.Packet.type, t.PacketType.PACKET_DATA);
        try msg.num(t.Packet.ID, id);
        if (n > 0) try msg.put(t.Packet.data, buf[0..n]) else {
            const st = try f.file.?.stat(f.io);
            if (st.size != entry.size or st.mtime.nanoseconds != entry.mtime_ns) return error.ChangedContext;
            f.file.?.close(f.io);
            f.file = null;
            f.offset = 0;
            f.cursor += 1;
        }
    } else if (f.index <= f.entries.items.len) {
        if (f.index < f.entries.items.len) try msg.put(t.Packet.stat, try f.entries.items[f.index].packet(a));
        f.index += 1;
    } else return false;
    try r.send(msg.data());
    return true;
}
