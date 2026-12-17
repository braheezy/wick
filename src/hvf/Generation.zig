// Private Linux 6.12.121 probe ABI with guest/kernel/generation.h.
// The page lives in the smoke process until HVF destroys the VM. It is
// outside guest RAM and never backs a queue. Only the host can write it.
const Generation = @This();
const std = @import("std");
const c = std.c;
const hvf = @import("hvf");
const Word = std.atomic.Value(u64);

pub const Mode = enum { normal, delayed, unbounded, loss };
pub const tracked: u32 = 1 << 31;
const page_bytes = 16384;
const address = 0x30000000;
pub const Page = extern struct {
    generation: Word = .init(1),
    lease: Word = .init(0),
    max_age_ns: u64 = std.time.ns_per_ms,
    padding: [page_bytes - 24]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(Page) == page_bytes);
    std.debug.assert(@offsetOf(Page, "lease") == 8);
    std.debug.assert(@offsetOf(Page, "max_age_ns") == 16);
}

page: *align(page_bytes) Page,
queue: c_int,
mode: Mode = .normal,
thread: ?std.Thread = null,
stopping: std.atomic.Value(bool) = .init(false),

pub fn start(self: *Generation, io: std.Io, page: *align(page_bytes) Page, mode: Mode) !void {
    const queue = c.kqueue();
    if (queue < 0) return error.CacheWatch;
    errdefer if (c.close(queue) != 0) std.log.err("watch close failed", .{});
    // Disable expiry for the negative control and for the loss test,
    // where only the sticky zero should protect already-open handles.
    page.* = .{};
    if (mode == .unbounded or mode == .loss) page.max_age_ns = std.math.maxInt(u64);
    self.* = .{ .queue = queue, .page = page, .mode = mode };
    self.thread = try std.Thread.spawn(.{}, listen, .{ self, io });
}

// macOS 27.2 SDK Hypervisor/hv_vm.h. Map before first guest entry.
pub fn map(self: *Generation) !void {
    if (hvf.hv_vm_map(self.page, address, page_bytes, hvf.HV_MEMORY_READ) != 0)
        return error.GenerationMap;
}

// Join after the FS worker has stopped registering watches.
pub fn stop(self: *Generation) void {
    self.stopping.store(true, .release);
    self.thread.?.join();
    self.thread = null;
    if (c.close(self.queue) != 0) std.log.err("watch close failed", .{});
    std.log.info("project generation={d} lease={d}", .{
        self.page.generation.load(.acquire), self.page.lease.load(.acquire),
    });
}

pub fn watch(self: *Generation, fd: c_int) bool {
    if (self.page.generation.load(.acquire) == 0) return false;
    @import("watch_fd.zig").watchFd(self.queue, fd, 0) catch {
        self.disable();
        return false;
    };
    return true;
}

fn disable(self: *Generation) void {
    // Zero is sticky. Already-open handles revert to GETATTR on every read.
    self.page.generation.store(0, .release);
}

fn changed(self: *Generation) void {
    const word = &self.page.generation;
    const previous = word.load(.acquire);
    if (previous == 0) return;
    // Only the listener increments. A concurrent disable must win.
    if (word.cmpxchgStrong(previous, previous +% 1, .acq_rel, .acquire)) |actual|
        std.debug.assert(actual == 0);
}

fn listen(self: *Generation, io: std.Io) void {
    // macOS 27.2 SDK sys/event.h. Closing the pinned descriptor removes
    // its watch. An open FUSE handle pins the descriptor through RELEASE.
    var events: [128]c.Kevent = undefined;
    const timeout = c.timespec{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
    while (!self.stopping.load(.acquire)) {
        const n = c.kevent(self.queue, &events, 0, &events, events.len, &timeout);
        if (n < 0 or n == events.len) return self.disable();
        if (n == 0) continue;
        for (events[0..@intCast(n)]) |event| {
            if (event.flags & (c.EV.ERROR | c.EV.EOF) != 0 or event.fflags & c.NOTE.REVOKE != 0)
                return self.disable();
        }
        switch (self.mode) {
            .normal => {},
            .loss => return self.disable(),
            .delayed, .unbounded => {
                std.Io.sleep(io, .fromMilliseconds(250), .awake) catch return self.disable();
            },
        }
        self.changed();
    }
}

test "an exhausted or failed generation stays disabled" {
    var page: Page align(page_bytes) = .{};
    var state = Generation{ .page = &page, .queue = -1 };
    state.changed();
    try std.testing.expectEqual(2, page.generation.load(.acquire));
    page.generation.store(std.math.maxInt(u64), .release);
    state.changed();
    state.changed();
    try std.testing.expectEqual(0, page.generation.load(.acquire));
    page.generation.store(1, .release);
    try std.testing.expect(!state.watch(0));
    state.changed();
    try std.testing.expectEqual(0, page.generation.load(.acquire));
}

test "a watched file advances the shared generation and the worker joins" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "input", .{});
    defer file.close(t.io);
    var page: Page align(page_bytes) = .{};
    var state: Generation = undefined;
    try state.start(t.io, &page, .normal);
    defer state.stop();
    try t.expect(state.watch(file.handle));
    try file.writePositionalAll(t.io, "changed", 0);
    for (0..100) |_| {
        if (page.generation.load(.acquire) != 1) break;
        try std.Io.sleep(t.io, .fromMilliseconds(5), .awake);
    }
    try t.expect(page.generation.load(.acquire) > 1);
    try t.expectEqual(std.time.ns_per_ms, page.max_age_ns);
}
