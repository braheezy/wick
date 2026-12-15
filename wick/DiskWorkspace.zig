// One pinned source per session. The pair preparation worker owns this
// heap allocation until join. Only validated relative paths enter a batch.
const Self = @This();
const std = @import("std");
const c = std.c;
const Io = std.Io;
const wire = @import("replica.zig");
const disk = @import("disk_wire.zig");
const Workspace = @import("Workspace.zig");
const Bulk = @import("WorkspaceBulk.zig").For(disk.capacity);
const bundle_min = 16;

bulk: Bulk,
index: disk.Index,
paths: [disk.capacity][256]u8,
files: [disk.capacity]struct { size: u32, position: u32 },
offsets: [disk.capacity]usize,
body: [disk.body_max]u8,
data: [wire.file_max + 1]u8,
len: usize,
total: usize,
valid: bool,
packet: disk.Packet,

comptime {
    std.debug.assert(wire.file_max <= std.math.maxInt(u32));
    std.debug.assert(disk.capacity <= std.math.maxInt(u32));
    std.debug.assert(@sizeOf(Self) <= 52 * 1024 * 1024);
}

fn read(self: *Self, io: Io, fd: c_int, slot: usize, stat: c.Stat) !wire.Digest {
    if (!c.S.ISREG(stat.mode) or stat.nlink != 1) return error.UnsupportedEntry;
    const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
    const n = try file.readPositionalAll(io, &self.data, 0);
    if (n > wire.file_max or n > disk.bytes_max - self.total) return error.WorkspaceFull;
    self.bulk.record(slot, stat);
    var after: c.Stat = undefined;
    if (c.fstat(fd, &after) != 0 or !self.bulk.matches(slot, after) or after.size != n)
        return error.WorkspaceChanging;
    self.total += n;
    self.files[slot].size = @intCast(n);
    return wire.hash(self.data[0..n]);
}

fn walk(self: *Self, ws: *Workspace, dir: Io.Dir, prefix: []const u8) !void {
    var iter = dir.iterate();
    while (try iter.next(ws.io)) |entry| {
        const slot = self.index.count;
        if (slot == disk.capacity) return error.WorkspaceFull;
        if (entry.kind != .directory and entry.kind != .file) return error.UnsupportedEntry;
        const path = try std.fmt.bufPrintSentinel(&self.paths[slot], "{s}{s}{s}", .{
            prefix, if (prefix.len == 0) "" else "/", entry.name,
        }, 0);
        try wire.validate(path);
        const fd = c.openat(ws.root, path.ptr, @bitCast(Workspace.confined));
        if (fd < 0) return error.OpenEntry;
        defer std.debug.assert(c.close(fd) == 0);
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatEntry;
        self.index.count += 1;
        self.index.entries[slot] = .{ .path = path, .digest = null };
        if (c.S.ISDIR(stat.mode)) {
            try self.walk(ws, .{ .handle = fd }, path);
        } else self.index.entries[slot].digest = try self.read(ws.io, fd, slot, stat);
    }
}

fn rebuild(self: *Self, ws: *Workspace) !void {
    self.total = 0;
    self.index.count = 0;
    const root = Io.Dir{ .handle = ws.root };
    const dir = try root.openDir(ws.io, ".", .{ .iterate = true });
    defer dir.close(ws.io);
    try self.walk(ws, dir, "");
    self.len = (try wire.encodeFor(disk.capacity, &self.index, &self.body, &self.offsets)).len;
    for (self.paths[0..self.index.count], 0..) |*buf, slot| {
        const pos = self.index.position(std.mem.sliceTo(buf, 0)) orelse return error.MissingEntry;
        self.bulk.slots[pos] = slot;
        self.files[slot].position = @intCast(pos);
    }
    try self.bulk.inspect(&self.index, ws.root, Workspace.confined);
    if (self.bulk.changed.count() != 0) return error.WorkspaceChanging;
}

fn position(self: *const Self, slot: usize) usize {
    const pos = self.files[slot].position;
    std.debug.assert(self.bulk.slots[pos] == slot);
    return pos;
}

fn patch(self: *Self, ws: *Workspace, batch: *disk.Batch) !void {
    // Subtract the whole old set first so a simultaneous shrink can fund growth.
    const count = self.bulk.changed.count();
    const small = count <= disk.changes_max;
    if (!batch.profile and count < bundle_min) batch.transport = .files;
    // The change set uses walk order. Only a delta needs sorted WR01
    // positions. Resolve the affected names without scanning the tree.
    var positions: [disk.changes_max]usize = undefined;
    var it = self.bulk.changed.iterator(.{});
    for (0..count) |i| {
        const slot = it.next().?;
        self.total -= self.files[slot].size;
        if (small) positions[i] = self.position(slot);
    }
    if (small) std.mem.sort(usize, positions[0..count], {}, std.sort.asc(usize));
    it = self.bulk.changed.iterator(.{});
    for (0..count) |i| {
        const pos = if (small) positions[i] else self.position(it.next().?);
        const item = &self.index.entries[pos];
        const slot = self.bulk.slots[pos];
        const path = self.paths[slot][0..item.path.len :0];
        const fd = c.openat(ws.root, path.ptr, @bitCast(Workspace.confined));
        if (fd < 0) return error.OpenEntry;
        defer std.debug.assert(c.close(fd) == 0);
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0) return error.StatEntry;
        const digest = try self.read(ws.io, fd, slot, stat);
        if (small) {
            if (ws.recent) |recent| recent.remember(ws.io, fd, item.path);
        }
        if (std.mem.eql(u8, &item.digest.?, &digest)) continue;
        item.digest = digest;
        self.body[self.offsets[pos]..][0..32].* = digest;
        if (!small) continue;
        try batch.add(item.*, self.offsets[pos]);
        const bytes = self.data[0..self.files[slot].size];
        if (batch.transport != .files and !self.packet.append(bytes))
            batch.transport = .files;
    }
}

// Event names are lookup keys only. Open exclusively through the pinned
// root and the validated index. Unknown names require a membership scan.
fn select(self: *Self, ws: *Workspace, hints: *const Workspace.Hints) bool {
    if (hints.count == 0) return false;
    self.bulk.changed = .empty;
    var unknown = false;
    var parent: ?[]const u8 = null;
    var siblings = true;
    for (hints.paths[0..hints.count]) |*name| {
        const path = std.mem.sliceTo(name, 0);
        const dir = std.fs.path.dirnamePosix(path) orelse "";
        if (!std.mem.eql(u8, parent orelse dir, dir)) siblings = false;
        parent = dir;
        const pos = self.index.position(path) orelse {
            unknown = true;
            continue;
        };
        if (self.index.entries[pos].digest == null) return false;
        self.bulk.changed.set(self.bulk.slots[pos]);
    }
    if (unknown) {
        if (!siblings) return false;
        self.bulk.inspectParent(&self.index, ws.root, Workspace.confined, parent.?) catch
            return false;
    }
    return true;
}

pub fn publish(self: *Self, ws: *Workspace, hints: ?*const Workspace.Hints) !void {
    errdefer self.valid = false;
    var batch = disk.Batch{ .base = if (ws.published) ws.last_digest else @splat(0), .target = undefined };
    const start = Io.Clock.awake.now(ws.io);
    self.packet.len = 0;
    ws.upload = &.{};
    batch.transport = if (ws.profile_disk) ws.transport else .bundle;
    batch.profile = ws.profile_disk;
    const direct = self.valid and hints != null and self.select(ws, hints.?);
    if (self.valid and !direct) {
        self.bulk.inspect(&self.index, ws.root, Workspace.confined) catch {
            self.valid = false;
        };
    }
    if (self.valid) {
        if (self.bulk.changed.count() == 0) return;
        self.patch(ws, &batch) catch |err| {
            if (!direct) return err;
            // A known file may have disappeared or become a directory.
            batch.count = 0;
            try self.rebuild(ws);
        };
        if (direct and batch.count > 0) ws.direct += 1;
    } else try self.rebuild(ws);
    self.valid = true;
    const body = self.body[0..self.len];
    const discovered = Io.Clock.awake.now(ws.io);
    // The measured wins start at 16 small replacements.
    if (batch.count == 0 or (!batch.profile and batch.count < bundle_min)) batch.transport = .files;
    if (batch.transport != .files) batch.payload_len = self.packet.len;
    const payload = self.packet.bytes[0..batch.payload_len];
    batch.target = wire.hash(body);
    if (ws.published and std.mem.eql(u8, &batch.base, &batch.target)) return;

    const hashed = Io.Clock.awake.now(ws.io);
    var header: [disk.header_max]u8 = undefined;
    const bytes = batch.encode(&header);
    var file = try ws.stage.createFileAtomic(ws.io, wire.name, .{
        .permissions = .fromMode(0o400),
        .replace = ws.published,
    });
    defer file.deinit(ws.io);
    try file.file.writeStreamingAll(ws.io, bytes);
    if (batch.transport == .bundle) try file.file.writeStreamingAll(ws.io, payload);
    try file.file.writeStreamingAll(ws.io, body);
    if (ws.published) try file.replace(ws.io) else try file.link(ws.io);
    ws.published = true;
    ws.last_digest = batch.target;
    if (batch.transport == .shared) ws.upload = payload;
    if (ws.profile_disk) {
        std.log.info("transport_host {d} {d} {d} {d}", .{
            batch.count,
            start.durationTo(discovered).toMicroseconds(),
            discovered.durationTo(hashed).toMicroseconds(),
            hashed.durationTo(Io.Clock.awake.now(ws.io)).toMicroseconds(),
        });
    }
    std.log.info("disk workspace entries={d} replacements={d} header={d} body={d} host_bytes={d}", .{
        self.index.count, batch.count, bytes.len, body.len, @sizeOf(Self),
    });
}
