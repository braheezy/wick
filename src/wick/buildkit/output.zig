// BuildKit v0.26.2 session/filesync/filesync.go. FileSend carries raw
// BytesMessage chunks for archives or fsutil packets for local exports.
const std = @import("std");
const u = @import("../runtime/util.zig");
const root = @import("../guest/rootfs.zig");
const p = @import("proto.zig");
const t = p.tags;
const Rpc = @import("http2.zig").Rpc;
const Output = @This();
const File = std.Io.File;
const Dir = std.Io.Dir;
const Entry = struct { path: u.Str, mode: u32, size: u64 };
io: std.Io,
a: u.A,
dir: ?Dir = null,
archive: ?File.Atomic = null,
entries: std.ArrayList(Entry) = .empty,
cursor: usize = 0,
writing: ?File.Atomic = null,
parent: ?Dir = null,
received: u64 = 0,
complete: bool = false,
finished: bool = false,

pub fn init(a: u.A, io: std.Io, target: @import("request.zig").Destination) !Output {
    var out = Output{ .io = io, .a = a };
    if (target.local) {
        out.dir = try u.cwd.createDirPathOpen(io, target.path, .{});
    } else if (!u.eq(u8, target.path, "-")) {
        out.archive = try u.cwd.createFileAtomic(io, target.path, .{ .replace = true });
    }
    return out;
}
pub fn deinit(o: *Output) void {
    if (o.writing) |*w| w.deinit(o.io);
    if (o.parent) |d| d.close(o.io);
    if (o.archive) |*file| file.deinit(o.io);
    if (o.dir) |dir| dir.close(o.io);
}
pub fn close(o: *Output) !void {
    if (o.dir != null and !o.finished) return error.IncompleteExport;
    if (o.archive) |*file| try file.replace(o.io);
}
pub fn receive(o: *Output, r: *Rpc, data: u.Str) !bool {
    if (o.dir == null) {
        const file = if (o.archive) |f| f.file else File.stdout();
        try file.writeStreamingAll(o.io, try p.get(data, t.BytesMessage.data));
        return false;
    }
    switch (try p.num(data, t.Packet.type)) {
        t.PacketType.PACKET_STAT => {
            if (o.complete or o.entries.items.len >= 250000) return error.InvalidStat;
            const stat = try p.get(data, t.Packet.stat);
            if (stat.len == 0) o.complete = true else try o.add(stat);
        },
        t.PacketType.PACKET_DATA => {
            if (o.writing == null or try p.num(data, t.Packet.ID) != o.cursor) return error.InvalidFileResponse;
            const bytes = try p.get(data, t.Packet.data);
            const size = o.entries.items[o.cursor].size;
            if (bytes.len > size - o.received) return error.InvalidFileSize;
            if (bytes.len > 0) {
                try o.writing.?.file.writeStreamingAll(o.io, bytes);
                o.received += bytes.len;
            } else {
                if (o.received != size) return error.TruncatedExport;
                try o.writing.?.replace(o.io);
                o.writing.?.deinit(o.io);
                o.writing = null;
                o.parent.?.close(o.io);
                o.parent = null;
                o.cursor += 1;
                o.received = 0;
            }
        },
        t.PacketType.PACKET_FIN => {
            if (!o.finished) return error.IncompleteExport;
            return true;
        },
        else => return error.ExportRejected,
    }
    if (o.writing == null) try o.advance(r);
    return false;
}
fn add(o: *Output, stat: u.Str) !void {
    const path = try p.get(stat, t.Stat.path);
    try root.safe(path);
    const mode = std.math.cast(u32, try p.num(stat, t.Stat.mode)) orelse return error.InvalidMode;
    const link = try p.get(stat, t.Stat.linkname);
    if (mode & (1 << 31) != 0 or mode & (1 << 27) != 0) {
        const parent = try root.walkParent(o.io, o.dir.?, path, true);
        defer parent.close(o.io);
        const leaf = std.fs.path.basename(path);
        if (mode & (1 << 31) != 0) {
            parent.createDir(o.io, leaf, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            (try parent.openDir(o.io, leaf, .{ .follow_symlinks = false })).close(o.io);
        } else {
            try root.safe(link);
            try parent.symLink(o.io, link, leaf, .{});
        }
    } else if (mode & 0xff000000 != 0 or link.len != 0) return error.UnsupportedExportType;
    try o.entries.append(o.a, .{ .path = try o.a.dupe(u8, path), .mode = mode, .size = try p.num(stat, t.Stat.size) });
}
fn advance(o: *Output, r: *Rpc) !void {
    while (o.cursor < o.entries.items.len) : (o.cursor += 1) {
        const item = o.entries.items[o.cursor];
        if (item.mode & 0xff000000 != 0) continue;
        o.parent = try root.walkParent(o.io, o.dir.?, item.path, true);
        o.writing = try o.parent.?.createFileAtomic(o.io, std.fs.path.basename(item.path), .{ .permissions = .fromMode(@intCast(item.mode & 0o777)), .replace = true });
        break;
    }
    if (o.writing == null and !o.complete) return;
    var m = p.Encode{ .a = o.a };
    if (o.writing == null) {
        try m.num(t.Packet.type, t.PacketType.PACKET_FIN);
        o.finished = true;
    } else {
        try m.num(t.Packet.type, t.PacketType.PACKET_REQ);
        try m.num(t.Packet.ID, o.cursor);
    }
    try r.send(m.data());
}
