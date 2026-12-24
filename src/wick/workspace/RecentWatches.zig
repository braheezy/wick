// macOS 27.2 SDK sys/event.h EVFILT_VNODE and sys/fcntl.h F_DUPFD_CLOEXEC.
// A bounded accelerator for files already validated by the disk scanner.
// FSEvents remains subscribed even if no vnode registration succeeds.
const Self = @This();
const std = @import("std");
const c = std.c;
const sdk = @import("c");
const Workspace = @import("Workspace.zig");
const limit = 32;
const Slot = struct {
    fd: c_int = -1,
    tag: usize = 0,
    path: [256]u8 = undefined,

    fn close(self: *Slot) void {
        if (self.fd >= 0) std.debug.assert(c.close(self.fd) == 0);
        self.fd = -1;
    }
};

queue: c_int,
thread: std.Thread = undefined,
mutex: std.Io.Mutex = .init,
slots: [limit]Slot = @splat(.{}),
next: usize = 0,
generation: usize = 0,
delivered: usize = 0,

pub fn start(ws: *Workspace) !*Self {
    const self = try std.heap.page_allocator.create(Self);
    errdefer std.heap.page_allocator.destroy(self);
    self.* = .{ .queue = c.kqueue() };
    if (self.queue < 0) return error.Watch;
    errdefer std.debug.assert(c.close(self.queue) == 0);
    // The otherwise unused reverse half of the hint socket signals shutdown.
    try self.register(ws.events[1], c.EVFILT.READ, 0, 0);
    self.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, run, .{ self, ws });
    return self;
}

pub fn stop(self: *Self, ws: *Workspace) void {
    std.debug.assert(sdk.shutdown(ws.events[0], sdk.SHUT_WR) == 0);
    self.thread.join();
    std.debug.assert(c.close(self.queue) == 0);
    for (&self.slots) |*slot| slot.close();
    if (ws.trace_follow) std.log.info("workspace vnode={d}", .{self.delivered});
    std.heap.page_allocator.destroy(self);
}

fn register(self: *Self, fd: c_int, filter: i16, flags: u32, tag: usize) !void {
    const change = [_]c.Kevent{.{
        .ident = @intCast(fd),
        .filter = filter,
        .flags = c.EV.ADD | c.EV.CLEAR,
        .fflags = flags,
        .data = 0,
        .udata = tag,
    }};
    var unused: [1]c.Kevent = undefined;
    if (c.kevent(self.queue, &change, 1, &unused, 0, null) != 0) return error.Watch;
}

pub fn remember(self: *Self, io: std.Io, fd: c_int, path: []const u8) void {
    std.debug.assert(path.len > 0 and path.len < 256);
    const copy = sdk.fcntl(fd, sdk.F_DUPFD_CLOEXEC, @as(c_int, 0));
    if (copy < 0) return;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const index = for (&self.slots, 0..) |*slot, i| {
        if (slot.fd >= 0 and std.mem.eql(u8, std.mem.sliceTo(&slot.path, 0), path)) break i;
    } else blk: {
        const i = self.next;
        self.next = (i + 1) % limit;
        break :blk i;
    };
    const slot = &self.slots[index];
    slot.close();
    self.generation +%= limit;
    slot.tag = self.generation + index;
    slot.fd = copy;
    @memcpy(slot.path[0..path.len], path);
    slot.path[path.len] = 0;
    const flags = c.NOTE.WRITE | c.NOTE.RENAME | c.NOTE.DELETE | c.NOTE.REVOKE;
    self.register(copy, c.EVFILT.VNODE, flags, slot.tag) catch slot.close();
}

fn run(self: *Self, ws: *Workspace) void {
    var events: [limit + 1]c.Kevent = undefined;
    while (true) {
        const n = c.kevent(self.queue, &events, 0, &events, events.len, null);
        if (n < 0) {
            if (c._errno().* == sdk.EINTR) continue;
            std.log.warn("workspace vnode notifications unavailable", .{});
            return;
        }
        for (events[0..@intCast(n)]) |event| {
            if (event.filter == c.EVFILT.READ) return;
            self.mutex.lockUncancelable(ws.io);
            defer self.mutex.unlock(ws.io);
            const slot = &self.slots[event.udata % limit];
            // A queued notification can outlive the original descriptor.
            if (slot.fd < 0 or event.udata != slot.tag) continue;
            if (event.fflags & (c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.REVOKE) != 0)
                slot.close();
            ws.relativeHint(std.mem.sliceTo(&slot.path, 0));
            self.delivered +|= 1;
        }
    }
}
