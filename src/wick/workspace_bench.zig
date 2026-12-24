// Host-only fixture. Exercise the production metadata reader and WR01 codec
// at a separate capacity, without exposing a larger guest or runtime limit.
const std = @import("std");
const c = std.c;
const Io = std.Io;
const wire = @import("workspace/replica.zig");
const confined = @import("workspace/Workspace.zig").confined;
const capacity = 100_000 + 1_000;
const Index = wire.IndexFor(capacity);
const Bulk = @import("workspace/WorkspaceBulk.zig").For(capacity);
const body_max = wire.manifestMax(capacity);
const Clock = Io.Clock.awake;

const State = struct {
    paths: [capacity][256]u8,
    bulk: Bulk,
    sorted: Index,
    offsets: [capacity]usize,
    body: [body_max]u8,
    previous: [body_max]u8,
    old: Index,
    next: Index,
    prior_digest: wire.Digest,

    fn read(self: *State, io: Io, root: c_int, path: [:0]const u8, slot: usize) !wire.Digest {
        const fd = c.openat(root, path.ptr, @bitCast(confined));
        if (fd < 0) return error.OpenEntry;
        defer std.debug.assert(c.close(fd) == 0);
        var stat: c.Stat = undefined;
        if (c.fstat(fd, &stat) != 0 or !c.S.ISREG(stat.mode) or stat.nlink != 1)
            return error.UnsupportedFile;
        self.bulk.record(slot, stat);
        const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
        var buf: [1025]u8 = undefined;
        if (try file.readPositionalAll(io, &buf, 0) != 1024) return error.WrongSize;
        if (c.fstat(fd, &stat) != 0 or !self.bulk.matches(slot, stat)) return error.Unstable;
        return wire.hash(buf[0..1024]);
    }

    // The fixture has exactly two levels. Reopen every path from the pinned root.
    fn walk(self: *State, io: Io, root: c_int, dir: Io.Dir, prefix: []const u8) !void {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const slot = self.sorted.count;
            if (slot == capacity) return error.Full;
            const path = try std.fmt.bufPrintSentinel(&self.paths[slot], "{s}{s}{s}", .{
                prefix, if (prefix.len == 0) "" else "/", entry.name,
            }, 0);
            try wire.validate(path);
            self.sorted.count += 1;
            if (prefix.len == 0 and entry.kind == .directory) {
                self.sorted.entries[slot] = .{ .path = path, .digest = null };
                const fd = c.openat(root, path.ptr, @bitCast(confined | @import("c").O_DIRECTORY));
                if (fd < 0) return error.OpenDirectory;
                defer std.debug.assert(c.close(fd) == 0);
                try self.walk(io, root, .{ .handle = fd }, path);
            } else if (prefix.len != 0 and entry.kind == .file) {
                const digest = try self.read(io, root, path, slot);
                self.sorted.entries[slot] = .{ .path = path, .digest = digest };
            } else return error.BadTree;
        }
    }

    fn full(self: *State, io: Io, root: Io.Dir) !usize {
        const dir = try root.openDir(io, ".", .{ .iterate = true });
        defer dir.close(io);
        self.sorted.count = 0;
        const start = Clock.now(io);
        try self.walk(io, root.handle, dir, "");
        const walked = Clock.now(io);
        const bytes = try wire.encodeFor(capacity, &self.sorted, &self.body, &self.offsets);
        const digest = wire.hash(bytes);
        const encoded = Clock.now(io);
        for (self.paths[0..self.sorted.count], 0..) |*buf, slot| {
            const path = std.mem.sliceTo(buf, 0);
            const pos = self.sorted.position(path) orelse return error.Missing;
            self.bulk.slots[pos] = slot;
        }
        const mapped = Clock.now(io);
        try report("full {s} {d} {d} {d} {d} {d}", .{
            std.fmt.bytesToHex(digest, .lower),       self.sorted.count,                          bytes.len + digest.len,
            start.durationTo(walked).toNanoseconds(), walked.durationTo(encoded).toNanoseconds(), encoded.durationTo(mapped).toNanoseconds(),
        });
        return bytes.len;
    }

    fn sample(self: *State, io: Io, root: c_int, len: usize, edit: bool) !void {
        const body = self.body[0..len];
        const previous = self.previous[0..len];
        if (edit) @memcpy(previous, body);
        const start = Clock.now(io);
        try self.bulk.inspect(&self.sorted, root, confined);
        const inspected = Clock.now(io);
        if (self.bulk.changed.count() != @as(usize, @intFromBool(edit))) return error.MissedEdit;
        if (!edit) {
            try report("clean {d}", .{start.durationTo(inspected).toNanoseconds()});
            return;
        }
        const slot = self.bulk.changed.findFirstSet() orelse return error.Missing;
        const path = std.mem.sliceTo(&self.paths[slot], 0);
        const pos = self.sorted.position(path) orelse return error.Missing;
        const digest = try self.read(io, root, self.paths[slot][0..path.len :0], slot);
        self.sorted.entries[pos].digest = digest;
        @memcpy(body[self.offsets[pos]..][0..digest.len], &digest);
        const patched = Clock.now(io);
        const wanted = wire.hash(body);
        const hashed = Clock.now(io);

        // Mirror guest validation and comparison in memory. No VM or transport.
        if (!std.mem.eql(u8, &wire.hash(body), &wanted)) return error.BadDigest;
        try self.next.decode(body);
        if (!std.mem.eql(u8, &wire.hash(previous), &self.prior_digest)) return error.BadPrevious;
        try self.old.decode(previous);
        const decoded = Clock.now(io);
        const delta = wire.diffFor(capacity, self.old.items(), self.next.items());
        if (delta.remove.count() != 0 or delta.keep.count() + 1 != self.sorted.count or
            delta.keep.isSet(pos)) return error.BadDelta;
        const compared = Clock.now(io);
        self.prior_digest = wanted;
        try report("edit {s} {d} {d} {d} {d} {d}", .{
            std.fmt.bytesToHex(wanted, .lower),            start.durationTo(inspected).toNanoseconds(),
            inspected.durationTo(patched).toNanoseconds(), patched.durationTo(hashed).toNanoseconds(),
            hashed.durationTo(decoded).toNanoseconds(),    decoded.durationTo(compared).toNanoseconds(),
        });
    }
};

fn report(comptime fmt: []const u8, args: anytype) !void {
    var buf: [512]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, fmt ++ "\n", args);
    if (c.write(1, line.ptr, line.len) != line.len) return error.Output;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedFixture;
    const root = try Io.Dir.openDirAbsolute(init.io, args[1], .{ .follow_symlinks = false });
    defer root.close(init.io);
    const state = try std.heap.page_allocator.create(State);
    defer std.heap.page_allocator.destroy(state);
    const len = try state.full(init.io, root);
    state.prior_digest = wire.hash(state.body[0..len]);
    for (0..40) |_| {
        var cmd: [1]u8 = undefined;
        if (c.read(0, &cmd, 1) != 1 or (cmd[0] != 'c' and cmd[0] != 'e')) return error.Command;
        try state.sample(init.io, root.handle, len, cmd[0] == 'e');
    }
    if (try state.full(init.io, root) != len) return error.ChangedSize;
    var usage: c.rusage = undefined;
    if (c.getrusage(0, &usage) != 0) return error.Rusage;
    try report("bytes {d} {d} {d} {d} {d}", .{
        @sizeOf(Index), @sizeOf(Bulk), body_max, @sizeOf(State), usage.maxrss,
    });
}
