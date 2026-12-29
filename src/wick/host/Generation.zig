// Private Linux 7.4 probe ABI with guest/kernel/generation.h.
// The page lives in the smoke process until HVF destroys the VM. It is
// outside guest RAM and never backs a queue. Only the host can write it.
const Generation = @This();
const std = @import("std");
const c = std.c;
const hvf = @import("hvf");
const Word = std.atomic.Value(u64);

pub const Mode = enum { normal, delayed, unbounded, loss, fence, stalled, demand, demand_loss, balanced, balanced_loss, managed };

pub fn onDemand(mode: Mode) bool {
    return mode == .demand or mode == .demand_loss or isBalanced(mode);
}

pub fn isBalanced(mode: Mode) bool {
    return mode == .balanced or mode == .balanced_loss;
}

pub const adaptive: u32 = 1 << 28;
pub const balanced: u32 = 1 << 29;
pub const managed: u32 = 1 << 30;
pub const tracked: u32 = 1 << 31;
const page_bytes = 16384;
const bucket_count = 1024;
const buckets_offset = 40;
const address = 0x30000000;
// Unmapped IPA. The requesting vCPU handles this 32-bit load.
pub const validate_address = address + page_bytes;
pub const mount_count = 256;
const leases_offset = buckets_offset + bucket_count * @sizeOf(Word);
pub const Page = extern struct {
    generation: Word = .init(1),
    lease: Word = .init(0),
    max_age_ns: u64 = std.time.ns_per_ms,
    completed_polls: Word = .init(0),
    demand: u64 = 0,
    // A collision only forces an extra refill. No table ownership or eviction.
    buckets: [bucket_count]Word = @splat(.init(1)),
    mount_leases: [mount_count]Word = @splat(.init(0)),
    padding: [page_bytes - leases_offset - mount_count * @sizeOf(Word)]u8 = @splat(0),
};

comptime {
    std.debug.assert(@offsetOf(Page, "mount_leases") == leases_offset);
    std.debug.assert(@sizeOf(Page) == page_bytes);
    std.debug.assert(@offsetOf(Page, "buckets") == buckets_offset);
    std.debug.assert(@offsetOf(Page, "lease") == 8);
    std.debug.assert(@offsetOf(Page, "max_age_ns") == 16);
    std.debug.assert(@offsetOf(Page, "completed_polls") == 24);
    std.debug.assert(@offsetOf(Page, "demand") == 32);
}

page: *align(page_bytes) Page,
queue: c_int,
mode: Mode = .normal,
thread: ?std.Thread = null,
requests: u64 = 0,
// The filesystem worker updates these. Read only after it has joined.
comparisons: u64 = 0,
matches: u64 = 0,
checking: std.atomic.Value(bool) = .init(false),
requested: std.atomic.Value(bool) = .init(false),
stopping: std.atomic.Value(bool) = .init(false),

pub fn start(self: *Generation, io: std.Io, page: *align(page_bytes) Page, mode: Mode) !void {
    if (mode == .managed) {
        // The smoke harness lends stdin as a private duplex socket until join.
        const yes: c_int = 1;
        if (c.setsockopt(0, c.SOL.SOCKET, c.SO.NOSIGPIPE, &yes, @sizeOf(c_int)) != 0)
            return error.ExpectedPublisherSocket;
        page.* = .{};
        self.* = .{ .page = page, .queue = -1, .mode = mode };
        self.thread = try std.Thread.spawn(.{}, publish, .{self});
        return;
    }
    const queue = c.kqueue();
    if (queue < 0) return error.CacheWatch;
    errdefer if (c.close(queue) != 0) std.log.err("watch close failed", .{});
    // Disable expiry for the negative control and for the loss test,
    // where only the sticky zero should protect already-open handles.
    page.* = .{};
    if (mode == .unbounded or mode == .loss) page.max_age_ns = std.math.maxInt(u64);
    if (mode == .fence or mode == .stalled) page.completed_polls = .init(1);
    self.* = .{ .queue = queue, .page = page, .mode = mode };
    if (onDemand(mode)) {
        // Earlier fence kernels see a stationary nonzero counter and
        // fall back to GETATTR instead of silently trusting cached data.
        page.completed_polls = .init(1);
        page.demand = 1;
        return;
    }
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
    if (self.mode == .managed) {
        // A publisher that already disconnected has retired the generation.
        if (self.page.generation.load(.acquire) != 0 and c.shutdown(0, c.SHUT.RDWR) != 0)
            std.log.warn("publisher shutdown failed", .{});
    }
    if (self.thread) |thread| thread.join();
    self.thread = null;
    if (self.queue >= 0 and c.close(self.queue) != 0) std.log.err("watch close failed", .{});
    if (onDemand(self.mode)) std.log.info("project validation_requests={d}", .{self.requests});
    if (isBalanced(self.mode)) {
        std.log.info("project comparisons={d} matches={d}", .{ self.comparisons, self.matches });
    }
    std.log.info("project generation={d} lease={d} polls={d}", .{
        self.page.generation.load(.acquire), self.page.lease.load(.acquire), self.page.completed_polls.load(.acquire),
    });
}

// A single trusted writer sends P after completing a batch. Only the
// echoed P establishes completion. EOF or protocol loss poisons all reads.
fn publish(self: *Generation) void {
    defer if (!self.stopping.load(.acquire)) {
        self.disable();
        // A half-close lets the harness observe poison before testing reads.
        if (c.shutdown(0, c.SHUT.WR) != 0) std.log.warn("publisher disconnected", .{});
    };
    while (!self.stopping.load(.acquire)) {
        var command: [1]u8 = undefined;
        if (c.read(0, &command, 1) != 1 or !self.commit(command[0])) return;
        if (c.write(0, &command, 1) != 1) return;
    }
}

fn commit(self: *Generation, command: u8) bool {
    std.debug.assert(self.mode == .managed);
    if (command != 'P') {
        self.disable();
        return false;
    }
    self.changed();
    return self.page.generation.load(.acquire) != 0;
}

pub fn watch(self: *Generation, fd: c_int, node_id: u64) bool {
    if (self.page.generation.load(.acquire) == 0) return false;
    @import("watch_fd.zig").watch64(self.queue, fd, node_id) catch {
        self.disable();
        return false;
    };
    return true;
}

fn disable(self: *Generation) void {
    // Zero is sticky. Managed reads fail, balanced reads bypass cache.
    self.page.generation.store(0, .release);
}

fn changed(self: *Generation) void {
    const word = &self.page.generation;
    const previous = word.load(.acquire);
    if (previous == 0) return;
    // Exactly one consumer increments. Wrap poisons the page. A concurrent disable wins.
    if (word.cmpxchgStrong(previous, previous +% 1, .acq_rel, .acquire)) |actual|
        std.debug.assert(actual == 0);
}

// The filesystem worker and validating vCPU can publish concurrently.
// Increment per bucket so a delayed vnode batch cannot undo a guest write.
pub fn invalidate(self: *Generation, node_id: u64) void {
    std.debug.assert(isBalanced(self.mode));
    const bucket = &self.page.buckets[node_id % bucket_count];
    if (bucket.fetchAdd(1, .acq_rel) == std.math.maxInt(u64)) self.disable();
}

// Return zero on any uncertainty. The guest then goes through FUSE.
// Neither the address nor the value supplied by the guest selects an fd.
pub fn validate(context: *anyopaque) u32 {
    const self: *Generation = @ptrCast(@alignCast(context));
    std.debug.assert(onDemand(self.mode));
    // Do not authorize a second CPU while the first owns an unpublished
    // batch. Contention takes the synchronous FUSE path immediately.
    if (self.checking.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return 0;
    defer self.checking.store(false, .release);
    std.debug.assert(self.thread == null);
    if (self.page.generation.load(.acquire) == 0) return 0;
    self.requests +|= 1;
    if ((self.mode == .demand_loss or self.mode == .balanced_loss) and self.requests == 8) {
        self.disable();
        return 0;
    }
    var events: [128]c.kevent64_s = undefined;
    const n = c.kevent64(self.queue, &events, 0, &events, events.len, .{ .IMMEDIATE = true }, null);
    if (!validBatch(&events, n)) {
        self.disable();
        return 0;
    }
    if (n != 0) {
        self.changed();
        if (isBalanced(self.mode)) {
            for (events[0..@intCast(n)]) |event| self.invalidate(event.udata);
        }
    }
    return @intFromBool(self.page.generation.load(.acquire) != 0);
}

fn validBatch(events: []const c.kevent64_s, count: c_int) bool {
    if (count < 0 or count >= events.len) return false;
    for (events[0..@intCast(count)]) |event| {
        if (event.flags & (c.EV.ERROR | c.EV.EOF) != 0) return false;
        if (event.fflags & c.NOTE.REVOKE != 0) return false;
    }
    return true;
}

// Each synchronous attribute check can request another bounded burst.
// Idle readers cannot keep a core spinning. The guest falls back to
// GETATTR if the listener is sleeping or the burst has ended.
pub fn requestPolls(self: *Generation) void {
    if (self.mode == .fence or self.mode == .stalled) self.requested.store(true, .release);
}

fn listen(self: *Generation, io: std.Io) void {
    // macOS 27.2 SDK sys/event.h. Closing the pinned descriptor removes
    // its watch. An open FUSE handle pins the descriptor through RELEASE.
    const fenced = self.mode == .fence or self.mode == .stalled;
    const timeout = c.timespec{
        .sec = 0,
        .nsec = if (fenced) std.time.ns_per_ms else 20 * std.time.ns_per_ms,
    };
    var remaining: u16 = 0;
    var events: [128]c.kevent64_s = undefined;
    while (!self.stopping.load(.acquire)) {
        if (fenced and self.requested.load(.acquire)) {
            self.requested.store(false, .release);
            remaining = 16384;
        }
        const immediate = remaining != 0;
        const wait = if (immediate) null else &timeout;
        remaining -|= 1;
        const flags = c.KEVENT.FLAG{ .IMMEDIATE = immediate };
        const n = c.kevent64(self.queue, &events, 0, &events, events.len, flags, wait);
        if (!validBatch(&events, n)) return self.disable();
        if (n != 0) {
            switch (self.mode) {
                .normal, .fence => {},
                .demand, .demand_loss, .balanced, .balanced_loss, .managed => unreachable,
                .loss => return self.disable(),
                .delayed, .unbounded, .stalled => {
                    std.Io.sleep(io, .fromMilliseconds(250), .awake) catch return self.disable();
                },
            }
            self.changed();
        }
        // Publish only after processing every event from this poll. Never
        // let the count wrap to the asynchronous control's sentinel.
        if (fenced) {
            const polls = &self.page.completed_polls;
            const previous = polls.load(.monotonic);
            if (previous == std.math.maxInt(u64)) return self.disable();
            polls.store(previous + 1, .release);
        }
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
    try std.testing.expect(!state.watch(0, 1));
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
    for ([_]Mode{ .normal, .fence, .loss }) |mode| {
        try state.start(t.io, &page, mode);
        defer state.stop();
        try t.expect(state.watch(file.handle, 1));
        state.requestPolls();
        try file.writePositionalAll(t.io, @tagName(mode), 0);
        for (0..100) |_| {
            if (page.generation.load(.acquire) != 1) break;
            try std.Io.sleep(t.io, .fromMilliseconds(5), .awake);
        }
        if (mode == .loss) {
            try t.expectEqual(0, page.generation.load(.acquire));
            try t.expect(!state.watch(file.handle, 1));
            continue;
        }
        try t.expect(page.generation.load(.acquire) > 1);
        try t.expectEqual(std.time.ns_per_ms, page.max_age_ns);
        if (mode == .fence) {
            const first = page.completed_polls.load(.acquire);
            try t.expect(first != 0);
            for (0..100) |_| {
                if (page.completed_polls.load(.acquire) >= first + 2) break;
                try std.Io.sleep(t.io, .fromMilliseconds(5), .awake);
            } else return error.MissingPollCompletion;
        } else try t.expectEqual(0, page.completed_polls.load(.acquire));
    }
}

test "demand consumes changes only on request and declines contention" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "input", .{});
    defer file.close(t.io);
    var page: Page align(page_bytes) = .{};
    var state: Generation = undefined;
    for ([_]Mode{ .demand, .balanced }) |mode| {
        try state.start(t.io, &page, mode);
        defer state.stop();
        try t.expect(state.thread == null);
        try t.expect(state.watch(file.handle, 1));
        try file.writePositionalAll(t.io, "edit", 0);
        state.checking.store(true, .release);
        try t.expectEqual(0, validate(&state));
        try t.expectEqual(0, state.requests);
        try t.expectEqual(1, page.generation.load(.acquire));
        state.checking.store(false, .release);
        try t.expectEqual(1, validate(&state));
        try t.expectEqual(2, page.generation.load(.acquire));
        try t.expectEqual(1, state.requests);
    }
}

test "demand loss is sticky and incomplete batches are rejected" {
    const t = std.testing;
    var page: Page align(page_bytes) = .{};
    var state: Generation = undefined;
    for ([_]Mode{ .demand_loss, .balanced_loss }) |mode| {
        try state.start(t.io, &page, mode);
        defer state.stop();
        for (0..7) |_| try t.expectEqual(1, validate(&state));
        try t.expectEqual(0, validate(&state));
        try t.expectEqual(0, validate(&state));
        try t.expectEqual(8, state.requests);
        try t.expectEqual(0, page.generation.load(.acquire));
    }

    var events = std.mem.zeroes([2]c.kevent64_s);
    try t.expect(!validBatch(&events, -1));
    try t.expect(!validBatch(&events, 2));
    events[0].fflags = c.NOTE.REVOKE;
    try t.expect(!validBatch(&events, 1));
}

test "a malformed publication permanently disables managed reads" {
    var page: Page align(page_bytes) = .{};
    var state = Generation{ .page = &page, .queue = -1, .mode = .managed };
    try std.testing.expect(state.commit('P'));
    try std.testing.expectEqual(2, page.generation.load(.acquire));
    try std.testing.expect(!state.commit('?'));
    try std.testing.expect(!state.commit('P'));
    try std.testing.expectEqual(0, page.generation.load(.acquire));
}

test "balanced event batches stamp only the affected buckets, including collisions" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const first = try tmp.dir.createFile(t.io, "first", .{});
    defer first.close(t.io);
    const second = try tmp.dir.createFile(t.io, "second", .{});
    defer second.close(t.io);
    const alias = try tmp.dir.createFile(t.io, "alias", .{});
    defer alias.close(t.io);
    var page: Page align(page_bytes) = .{};
    var state: Generation = undefined;
    try state.start(t.io, &page, .balanced);
    defer state.stop();
    const node_id: u64 = (1 << 62) + 23;
    try t.expect(state.watch(first.handle, node_id));
    try t.expect(state.watch(second.handle, node_id + 1));
    try t.expect(state.watch(alias.handle, node_id + bucket_count));

    try first.writePositionalAll(t.io, "first", 0);
    try second.writePositionalAll(t.io, "second", 0);
    try t.expectEqual(1, validate(&state));
    try t.expectEqual(2, page.buckets[23].load(.acquire));
    try t.expectEqual(2, page.buckets[24].load(.acquire));
    try t.expectEqual(1, page.buckets[25].load(.acquire));

    try alias.writePositionalAll(t.io, "collision", 0);
    // A guest write precedes the drain of the queued aliased host edit.
    state.invalidate(node_id);
    try t.expectEqual(3, page.buckets[23].load(.acquire));
    try t.expectEqual(1, validate(&state));
    try t.expectEqual(4, page.buckets[23].load(.acquire));
    try t.expectEqual(2, page.buckets[24].load(.acquire));
    try t.expectEqual(1, validate(&state));
    try t.expectEqual(3, page.generation.load(.acquire));
}
