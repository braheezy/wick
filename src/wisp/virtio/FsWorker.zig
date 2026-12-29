// The vCPU owns both rings. The worker borrows staged input, reply and
// backend between submitted and finished. Optional write-only payload
// vectors stay reserved through completion. Shutdown joins before VM teardown.
const Worker = @This();
const std = @import("std");
const fs = @import("fs.zig");
const split = @import("split_queue.zig");
const mmio = @import("mmio.zig");
const page_bytes = 4096;
const vector_max = @divExact(fs.Reply.payload_max, page_bytes);

pub const Handoff = @import("FsHandoff.zig");
handoff: ?*Handoff = null,
spin_limit: u12 = 0,
lookup_bursts: bool = false,
device: *fs.Device,
io: std.Io,
wake: *const fn (u64) void,
wake_id: u64,
thread: ?std.Thread = null,
submitted: std.Io.Event = .unset,
finished: std.Io.Event = .unset,
stop: bool = false,
busy: bool = false,
index: u8 = 0,
guest: [split.size_max]split.Buffer = undefined,
count: usize = 0,
input: [fs.input_max]u8 = undefined,
reply: fs.Reply = .{},
spans: [fs.Compare.parts_max]fs.Compare.Span = @splat(&.{}),
vectors: [vector_max]std.posix.iovec = undefined,
deferred: bool = false,
reservation: ?*[]const std.posix.iovec = null,
resetting: bool = false,
length: usize = 0,
capacity: usize = 0,
written: u32 = 0,
submissions: u64 = 0,
queued_reads: u64 = 0,
// Only the vCPU reads this snapshot while the worker owns the backend.
read_bytes: u64 = 0,

pub fn start(self: *Worker) !void {
    std.debug.assert(self.thread == null);
    self.stop = false;
    self.thread = try std.Thread.spawn(.{}, work, .{self});
}

// A fresh stat/open walk interleaves LOOKUP with OPEN, READ, RELEASE
// and FORGET. Stop polling after one miss or eight requests without
// another lookup. No timers or extra synchronization on the parked path.
const Burst = struct {
    remaining: u4 = 0,

    fn active(self: *Burst, input: []const u8) bool {
        if (input.len < @sizeOf(fs.Input)) {
            self.remaining = 0;
            return false;
        }
        const header = fs.decode(fs.Input, input[0..@sizeOf(fs.Input)]);
        if (header.len != input.len or header.total_extlen != 0) {
            self.remaining = 0;
            return false;
        }
        if (header.opcode == fs.abi.FUSE_LOOKUP) self.remaining = 8;
        if (self.remaining == 0) return false;
        self.remaining -= 1;
        return true;
    }
};

fn work(self: *Worker) void {
    var burst = Burst{};
    while (true) {
        self.submitted.waitUncancelable(self.io);
        self.submitted.reset();
        if (self.stop) return;
        if (self.resetting) {
            const backend = self.device.backend.?;
            backend.reset(backend.context);
            burst = .{};
            self.finished.set(self.io);
            continue;
        }
        if (self.handoff) |trace| trace.started = std.Io.Clock.awake.now(self.io);
        self.written = self.device.process(
            self.index,
            self.input[0..self.length],
            self.capacity,
            &self.reply,
        );
        // The input can be reused by the vCPU immediately after finished.
        const poll_next = self.spin_limit != 0 and
            (!self.lookup_bursts or burst.active(self.input[0..self.length]));
        if (self.handoff) |trace| trace.finished = std.Io.Clock.awake.now(self.io);
        self.finished.set(self.io);
        self.wake(self.wake_id);
        // Only the worker polls. The event remains set until the next
        // iteration consumes it, including a reset or shutdown notification.
        if (!poll_next) continue;
        if (self.handoff) |trace| trace.spin_attempts +|= 1;
        for (0..self.spin_limit) |_| {
            if (self.submitted.isSet()) {
                if (self.handoff) |trace| trace.spin_hits +|= 1;
                break;
            }
            std.atomic.spinLoopHint();
        } else burst = .{};
    }
}

pub fn shutdown(self: *Worker) !void {
    const thread = self.thread orelse return;
    defer {
        self.stop = true;
        self.submitted.set(self.io);
        thread.join();
        self.thread = null;
    }
    try self.drain();
}

// Start a write-only transfer only after the owner's last guest access.
// The snapshot lives through finished, even if the guest changes the ring.
pub fn beginPlacement(self: *Worker) bool {
    if (!self.deferred) return false;
    std.debug.assert(self.busy and !self.finished.isSet());
    self.deferred = false;
    if (self.reservation) |pages| {
        std.debug.assert(pages.*.len == 0);
        pages.* = self.reply.vectors;
    }
    self.submitted.set(self.io);
    return true;
}

pub fn endPlacement(self: *Worker) void {
    self.finished.waitUncancelable(self.io);
}

fn drain(self: *Worker) !void {
    if (!self.busy) return;
    // Reset or shutdown before guest reentry can use the ordinary path.
    if (self.deferred) {
        self.deferred = false;
        self.reply.vectors = &.{};
        self.submitted.set(self.io);
    }
    self.endPlacement();
    try self.publish();
}

pub fn write(self: *Worker, register: mmio.Register, value: u32) !void {
    if (self.thread == null) return error.WorkerStopped;
    if (value == 0 and (register == .status or register == .queue_ready)) try self.drain();
    const notified = try self.device.transport.write(register, value);
    if (register == .status and value == 0) {
        self.device.initialized = false;
        self.device.plus = false;
        self.device.did_read = false;
        if (self.device.backend != null) {
            self.resetting = true;
            self.submitted.set(self.io);
            self.finished.waitUncancelable(self.io);
            self.finished.reset();
            self.resetting = false;
        }
    }
    if (notified != null and !self.busy) try self.submit();
}

pub fn poll(self: *Worker) !void {
    if (!self.busy or !self.finished.isSet()) return;
    const placing = self.reply.placed;
    try self.publish();
    try self.submit();
    // No guest reentry between completions and this second queue take.
    if (placing and self.deferred) self.queued_reads +|= 1;
}

fn submit(self: *Worker) !void {
    std.debug.assert(!self.busy);
    // Check both queues even after a coalesced notification.
    for ([_]u8{ self.index ^ 1, self.index }) |index| {
        const chain = try self.device.transport.take(index, &self.guest) orelse continue;
        self.length = 0;
        self.capacity = 0;
        self.reply.comparison = &.{};
        const compare = index == 1 and self.device.backend != null and
            self.device.backend.?.compare_pages and self.comparison(chain);
        if (!compare) self.stage(chain);
        self.index = index;
        self.count = chain.len;
        self.busy = true;
        self.submissions +|= 1;
        if (self.handoff) |trace| trace.submitted = std.Io.Clock.awake.now(self.io);
        self.deferred = self.preparePlacement(chain);
        if (self.deferred) return;
        self.submitted.set(self.io);
        return;
    }
}

fn stage(self: *Worker, chain: []const split.Buffer) void {
    for (chain) |buffer| {
        if (buffer.writable) {
            self.capacity = @min(self.reply.bytes.len, self.capacity + buffer.bytes.len);
        } else {
            if (buffer.bytes.len > self.input.len - self.length) {
                self.length = 0;
                break;
            }
            @memcpy(self.input[self.length..][0..buffer.bytes.len], buffer.bytes);
            self.length += buffer.bytes.len;
        }
    }
}

// Queue.take has already checked guest ranges. The worker borrows only
// opaque read-only bytes until completion. Reset and shutdown drain first.
fn comparison(self: *Worker, chain: []const split.Buffer) bool {
    // Linux 7.4 virtio_fs.c virtio_fs_enqueue_req. Only the two fixed
    // input headers are parsed. Borrow checked payloads until publication.
    const h = @sizeOf(fs.Input);
    const r = @sizeOf(fs.abi.fuse_read_in);
    if (chain.len < 5 or chain.len > fs.Compare.parts_max + 4) return false;
    if (chain[0].writable or chain[0].bytes.len != h) return false;
    if (chain[1].writable or chain[1].bytes.len != r) return false;
    var header = fs.decode(fs.Input, chain[0].bytes);
    if (header.opcode != fs.Compare.opcode or header.total_extlen != 0) return false;
    const out = chain[chain.len - 2 ..];
    if (!out[0].writable or out[0].bytes.len != fs.Reply.header_size) return false;
    if (!out[1].writable or out[1].bytes.len != @sizeOf(u64)) return false;
    const payload = chain[2 .. chain.len - 2];
    var size: usize = 0;
    for (payload, 0..) |part, i| {
        if (part.writable or part.bytes.len == 0 or part.bytes.len > fs.Compare.part_max) return false;
        if (part.bytes.len % page_bytes != 0) return false;
        self.spans[i] = part.bytes;
        size += part.bytes.len;
    }
    const body = fs.decode(fs.abi.fuse_read_in, chain[1].bytes);
    if (body.size != size or header.len != h + r + size) return false;
    header.len = h + r;
    @memcpy(self.input[0..h], std.mem.asBytes(&header));
    @memcpy(self.input[h .. h + r], std.mem.asBytes(&body));
    self.reply.comparison = self.spans[0..payload.len];
    self.length = h + r;
    self.capacity = fs.Reply.header_size + @sizeOf(u64);
    return true;
}

// Validate and snapshot the complete list before guest reentry. The
// backend still checks access, file identity, handle and offset.
fn preparePlacement(self: *Worker, chain: []const split.Buffer) bool {
    const backend = self.device.backend orelse return false;
    if (!backend.place_reads) return false;
    const prefix = @sizeOf(fs.Input);
    if (self.index != 1 or self.length != prefix + @sizeOf(fs.abi.fuse_read_in)) return false;
    const header = fs.decode(fs.Input, self.input[0..prefix]);
    if (header.opcode != fs.abi.FUSE_READ or header.len != self.length or header.total_extlen != 0)
        return false;
    const read = fs.decode(fs.abi.fuse_read_in, self.input[prefix..self.length]);
    if (!backend.place_small_reads and read.size != fs.Reply.payload_max) return false;
    if (read.size == 0 or read.size > fs.Reply.payload_max) return false;
    if (read.size % page_bytes != 0) return false;
    const pages = self.vectors[0..@divExact(read.size, page_bytes)];
    if (!readVectors(chain, pages)) return false;
    self.reply.vectors = if (backend.merge_reads) contiguous(pages) else pages;
    return true;
}

// Queue.take already validated every region and descriptor direction.
// Require a separate FUSE header and the exact requested payload, never spare
// guest capacity. All other layouts retain ordinary staged publication.
fn readVectors(chain: []const split.Buffer, vectors: []std.posix.iovec) bool {
    var header: ?usize = null;
    if (vectors.len == 0 or vectors.len > vector_max) return false;
    // A clear bit proves this page is new. On a collision check the
    // full address, so pages 16 MiB apart cannot hide an alias.
    var seen: std.bit_set.Static(4096) = .empty;
    var count: usize = 0;
    for (chain) |buffer| {
        if (!buffer.writable) continue;
        if (header == null) {
            if (buffer.bytes.len != fs.Reply.header_size) return false;
            header = @intFromPtr(buffer.bytes.ptr);
            continue;
        }
        const bytes = buffer.bytes;
        const address = @intFromPtr(bytes.ptr);
        if (bytes.len != page_bytes or address % page_bytes != 0) return false;
        if (count == vectors.len) return false;
        if (address < header.? + fs.Reply.header_size and header.? < address + bytes.len)
            return false;
        const bucket = (address / page_bytes) % 4096;
        if (seen.isSet(bucket)) {
            for (vectors[0..count]) |previous| {
                if (previous.base == bytes.ptr) return false;
            }
        }
        seen.set(bucket);
        vectors[count] = .{ .base = bytes.ptr, .len = bytes.len };
        count += 1;
    }
    return count == vectors.len;
}

// All pages are distinct slices of the same pinned RAM mapping.
// Merge in descriptor order only after validating every original page.
fn contiguous(pages: []std.posix.iovec) []std.posix.iovec {
    std.debug.assert(pages.len > 0 and pages.len <= vector_max);
    var used: usize = 1;
    for (pages[1..]) |page| {
        const last = &pages[used - 1];
        if (last.base + last.len == page.base) {
            last.len += page.len;
        } else {
            pages[used] = page;
            used += 1;
        }
    }
    return pages[0..used];
}

fn publish(self: *Worker) !void {
    std.debug.assert(self.finished.isSet());
    if (self.reservation) |pages| pages.* = &.{};
    self.reply.vectors = &.{};
    self.reply.comparison = &.{};
    if (self.handoff) |trace| trace.publishing = std.Io.Clock.awake.now(self.io);
    const staged = if (self.reply.placed) fs.Reply.header_size else self.written;
    self.reply.placed = false;
    var offset: usize = 0;
    for (self.guest[0..self.count]) |buffer| {
        if (!buffer.writable) continue;
        const size = @min(buffer.bytes.len, staged - offset);
        @memcpy(buffer.bytes[0..size], self.reply.bytes[offset..][0..size]);
        offset += size;
        if (offset == staged) break;
    }
    std.debug.assert(offset == staged);
    self.read_bytes = self.device.read_bytes;
    self.busy = false;
    self.finished.reset();
    try self.device.transport.complete(.{ .index = self.index, .written_bytes = self.written });
    if (self.handoff) |trace| {
        trace.record(self.input[0..self.length], self.written, std.Io.Clock.awake.now(self.io));
    }
}

test "reset and shutdown drain a staged request before releasing the queue" {
    const Hooks = struct {
        fn wake(_: u64) void {}
        fn request(_: *anyopaque, _: fs.Input, _: []const u8, _: *fs.Reply) void {
            unreachable; // INIT is handled by the device.
        }
        fn onReset(context: *anyopaque) void {
            const resets: *usize = @ptrCast(@alignCast(context));
            resets.* += 1;
        }
    };
    var ram: [512]u8 = @splat(0);
    var device = fs.Device.init(&ram, 0);
    var resets: usize = 0;
    device.backend = .{ .context = &resets, .request = Hooks.request, .reset = Hooks.onReset };
    var worker = Worker{
        .device = &device,
        .io = std.testing.io,
        .wake = Hooks.wake,
        .wake_id = 0,
    };
    var trace = Handoff{};
    for (0..4) |iteration| {
        const reset = iteration % 2 == 0;
        device.initialized = false;
        worker.spin_limit = if (iteration < 2) 0 else std.math.maxInt(u12);
        worker.handoff = if (iteration < 2) null else &trace;
        @memset(&ram, 0);
        ram[0..16].* = .{ 128, 0, 0, 0, 0, 0, 0, 0, 104, 0, 0, 0, 1, 0, 1, 0 };
        ram[16..32].* = .{ 0, 1, 0, 0, 0, 0, 0, 0, 80, 0, 0, 0, 2, 0, 0, 0 };
        ram[34] = 1;
        ram[128] = 104;
        ram[132] = 26;
        ram[136] = 42;
        ram[168] = 7;
        ram[172] = 39;
        device.transport.status = 15;
        device.transport.queues[1].active = try split.Queue.init(&ram, 0, .{
            .size = 2,
            .descriptors = 0,
            .available = 32,
            .used = 48,
        });
        try worker.start();
        defer worker.shutdown() catch @panic("cannot join test worker");
        try worker.write(.queue_notify, 1);
        ram[136] = 99;
        try std.testing.expect(worker.busy);
        try std.testing.expectEqual(@as(u8, 0), ram[50]);
        if (reset) try worker.write(.status, 0);
        try worker.shutdown();
        try std.testing.expectEqual(@as(u8, 1), ram[50]);
        try std.testing.expectEqual(@as(u8, 42), ram[264]);
        try std.testing.expectEqual(!reset, device.initialized);
        try std.testing.expectError(error.WorkerStopped, worker.write(.queue_notify, 1));
        try std.testing.expect(!worker.busy and !worker.submitted.isSet() and !worker.finished.isSet());
    }
    try std.testing.expectEqual(2, resets);
    try std.testing.expectEqual(4, worker.submissions);
    var traced: u64 = 0;
    for (trace.totals) |total| traced += total.calls;
    try std.testing.expectEqual(2, traced);
}

test "lookup polling expires after a bounded run and rejects truncated headers" {
    var burst = Burst{};
    var header = fs.Input{ .len = @sizeOf(fs.Input), .opcode = fs.abi.FUSE_READ };
    const input = std.mem.asBytes(&header);
    try std.testing.expect(!burst.active(input));
    header.opcode = fs.abi.FUSE_LOOKUP;
    try std.testing.expect(burst.active(input));
    header.opcode = fs.abi.FUSE_FORGET;
    for (0..7) |_| try std.testing.expect(burst.active(input));
    try std.testing.expect(!burst.active(input));
    header.opcode = fs.abi.FUSE_LOOKUP;
    try std.testing.expect(burst.active(input));
    try std.testing.expect(!burst.active(input[0..4]));
    try std.testing.expect(burst.active(input));
    header.len += 1;
    try std.testing.expect(!burst.active(input));
    header.len -= 1;
    header.total_extlen = 1;
    try std.testing.expect(!burst.active(input));
    header.total_extlen = 0;
    header.opcode = fs.abi.FUSE_READ;
    try std.testing.expect(!burst.active(input));
}

test "placement rejects short, aliased and misaligned destinations" {
    const t = std.testing;
    const ram = try t.allocator.alignedAlloc(
        u8,
        .fromByteUnits(4096),
        fs.Reply.payload_max + 16 * 1024 * 1024,
    );
    defer t.allocator.free(ram);
    const pages = fs.Reply.payload_max / 4096;
    var chain: [pages + 1]split.Buffer = undefined;
    chain[0] = .{ .bytes = ram[0..16], .writable = true };
    for (chain[1..], 1..) |*page, i| {
        page.* = .{ .bytes = ram[i * 4096 ..][0..4096], .writable = true };
    }
    var vectors: [pages]std.posix.iovec = undefined;
    try t.expect(readVectors(&chain, &vectors));
    try t.expect(!readVectors(chain[0..pages], &vectors));
    try t.expect(!readVectors(&chain, vectors[0 .. pages - 1]));
    try t.expect(readVectors(chain[0..2], vectors[0..1]));
    try t.expect(!readVectors(chain[0..1], vectors[0..0]));
    try t.expect(!readVectors(chain[0..3], vectors[0..1]));
    // Same bitmap bucket, two distinct pages, then a real alias.
    const far = 4096 + 16 * 1024 * 1024;
    chain[pages].bytes = ram[far..][0..4096];
    try t.expect(readVectors(&chain, &vectors));
    chain[pages - 1].bytes = chain[pages].bytes;
    try t.expect(!readVectors(&chain, &vectors));
    chain[pages - 1].bytes = ram[(pages - 1) * 4096 ..][0..4096];
    chain[1].bytes = chain[2].bytes;
    try t.expect(!readVectors(&chain, &vectors));
    chain[1].bytes = ram[1..4097];
    try t.expect(!readVectors(&chain, &vectors));
    chain[1].bytes = ram[0..4096];
    try t.expect(!readVectors(&chain, &vectors));
}

test "coalescing preserves guest order and separate nonadjacent spans" {
    const t = std.testing;
    var ram: [4 * page_bytes]u8 = undefined;
    var pages: [4]std.posix.iovec = undefined;
    for (&pages, [_]usize{ 2, 3, 0, 1 }) |*page, index| {
        page.* = .{ .base = ram[index * page_bytes ..].ptr, .len = page_bytes };
    }
    const spans = contiguous(&pages);
    try t.expectEqual(2, spans.len);
    try t.expectEqual(2 * page_bytes, spans[0].len);
    try t.expectEqual(2 * page_bytes, spans[1].len);
    try t.expect(spans[0].base == ram[2 * page_bytes ..].ptr);
    try t.expect(spans[1].base == ram[0..].ptr);
}

test "placement snapshots descriptors, publishes only the header and drains before reset" {
    const t = std.testing;
    const Hooks = struct {
        fn wake(_: u64) void {}
        fn reset(_: *anyopaque) void {}
        fn request(_: *anyopaque, _: fs.Input, _: []const u8, reply: *fs.Reply) void {
            if (reply.vectors.len == 0) {
                @memset(reply.payload(), 9);
            } else {
                for (reply.vectors, 0..) |v, i| @memset(v.base[0..v.len], @intCast(1 + i % 255));
                reply.placed = true;
            }
            reply.len = @intCast(fs.Reply.header_size + reply.capacity);
        }
    };
    const payload = 5 * 4096;
    const ram = try t.allocator.alignedAlloc(u8, .fromByteUnits(4096), payload + fs.Reply.payload_max);
    defer t.allocator.free(ram);
    var device = fs.Device.init(ram, 0);
    device.backend = .{
        .context = &device,
        .buffered_reads = false,
        .place_reads = true,
        .request = Hooks.request,
        .reset = Hooks.reset,
    };
    var worker = Worker{ .device = &device, .io = t.io, .wake = Hooks.wake, .wake_id = 0 };
    var reserved: []const std.posix.iovec = &.{};
    worker.reservation = &reserved;
    for (0..4) |pass| {
        const pages: usize = if (pass == 3) 1 else vector_max;
        const length = pages * page_bytes;
        device.backend.?.place_small_reads = pass == 3;
        device.backend.?.merge_reads = pass == 2;
        @memset(ram, 0);
        const input = fs.Input{ .len = 80, .opcode = fs.abi.FUSE_READ, .unique = 77 };
        const body = fs.abi.fuse_read_in{ .size = @intCast(length) };
        @memcpy(ram[16384..16424], std.mem.asBytes(&input));
        @memcpy(ram[16424..16464], std.mem.asBytes(&body));
        const count = 2 + pages;
        for (0..count) |i| {
            const desc = ram[i * 16 ..][0..16];
            const offset: usize = switch (i) {
                0 => 16384,
                1 => 16512,
                else => payload + (i - 2) * 4096,
            };
            std.mem.writeInt(u64, desc[0..8], offset, .little);
            const len: u32 = switch (i) {
                0 => 80,
                1 => 16,
                else => 4096,
            };
            std.mem.writeInt(u32, desc[8..12], len, .little);
            desc[12] = if (i == 0) 1 else if (i + 1 == count) 2 else 3;
            std.mem.writeInt(u16, desc[14..16], @intCast(i + 1), .little);
        }
        ram[8194] = 1;
        device.initialized = true;
        device.transport.status = 15;
        device.transport.queues[1].active = try split.Queue.init(ram, 0, .{
            .size = @min(512, split.size_max),
            .descriptors = 0,
            .available = 8192,
            .used = 10240,
        });
        try worker.start();
        defer worker.shutdown() catch @panic("cannot join test worker");
        try worker.write(.queue_notify, 1);
        try t.expect(worker.deferred);
        @memset(ram[32..40], 0);
        if (pass == 0) {
            try worker.write(.status, 0);
        } else {
            try t.expect(worker.beginPlacement());
            try t.expectEqual(if (pass == 2) @as(usize, 1) else pages, reserved.len);
            if (pass == 1) {
                worker.endPlacement();
                try t.expectEqual(vector_max, reserved.len);
                try worker.poll();
                try t.expectEqual(0, reserved.len);
            }
        }
        try worker.shutdown();
        try t.expectEqual(0, reserved.len);
        try t.expectEqual(1, ram[10242]);
        const used = std.mem.readInt(u32, ram[10248..10252], .little);
        try t.expectEqual(fs.Reply.header_size + length, used);
        try t.expectEqual(77, ram[16520]);
        try t.expectEqual(@as(u8, if (pass == 0) 9 else 1), ram[payload]);
        const last: u8 = switch (pass) {
            0 => 9,
            1 => 1 + (vector_max - 1) % 255,
            else => 1,
        };
        try t.expectEqual(last, ram[payload + length - 1]);
        try t.expect(std.mem.allEqual(u8, ram[payload + length ..], 0));
        try t.expect(!worker.busy and !worker.deferred and worker.reply.vectors.len == 0);
    }
}

test "comparison snapshots metadata and rejects malformed input spans" {
    const t = std.testing;
    const Hooks = struct {
        fn wake(_: u64) void {}
    };
    var ram: [4096]u8 = @splat(0);
    var device = fs.Device.init(&ram, 0);
    var worker = Worker{
        .device = &device,
        .io = t.io,
        .wake = Hooks.wake,
        .wake_id = 0,
    };
    const prefix = @sizeOf(fs.Input) + @sizeOf(fs.abi.fuse_read_in);
    var header = fs.Input{ .opcode = fs.Compare.opcode, .len = prefix + ram.len };
    var body = fs.abi.fuse_read_in{ .fh = 7, .size = ram.len };
    var output: [24]u8 = @splat(0);
    var chain = [_]split.Buffer{
        .{ .bytes = std.mem.asBytes(&header), .writable = false },
        .{ .bytes = std.mem.asBytes(&body), .writable = false },
        .{ .bytes = &ram, .writable = false },
        .{ .bytes = output[0..16], .writable = true },
        .{ .bytes = output[16..], .writable = true },
    };
    try t.expect(!worker.comparison(chain[0..4]));
    chain[2].writable = true;
    try t.expect(!worker.comparison(&chain));
    chain[2].writable = false;
    chain[2].bytes = ram[0..4095];
    try t.expect(!worker.comparison(&chain));
    chain[2].bytes = &ram;
    body.size = 0;
    try t.expect(!worker.comparison(&chain));
    body.size = ram.len;
    header.len -= 1;
    try t.expect(!worker.comparison(&chain));
    header.len += 1;
    try t.expect(worker.comparison(&chain));
    body.fh = 9;
    try t.expectEqual(7, fs.decode(fs.abi.fuse_read_in, worker.input[40..80]).fh);
    try t.expectEqual(80, worker.length);
    try t.expectEqual(24, worker.capacity);
}

test "reset and shutdown join comparisons before returning the borrowed pages" {
    const t = std.testing;
    const Hooks = struct {
        fn wake(_: u64) void {}
        fn reset(_: *anyopaque) void {}
        fn request(_: *anyopaque, header: fs.Input, body: []const u8, reply: *fs.Reply) void {
            std.debug.assert(header.opcode == fs.Compare.opcode);
            std.debug.assert(fs.decode(fs.abi.fuse_read_in, body).fh == 77);
            std.debug.assert(reply.comparison.len == 1);
            const span = reply.comparison[0];
            std.debug.assert(span.len == page_bytes and span[page_bytes - 1] == 42);
            reply.put(fs.Compare.cookie);
        }
    };
    var ram: [2 * page_bytes]u8 = @splat(0);
    var device = fs.Device.init(&ram, 0);
    device.backend = .{
        .compare_pages = true,
        .context = &device,
        .request = Hooks.request,
        .reset = Hooks.reset,
    };
    var worker = Worker{ .device = &device, .io = t.io, .wake = Hooks.wake, .wake_id = 0 };
    for ([_]bool{ true, false }) |reset| {
        @memset(&ram, 0);
        const header = fs.Input{ .opcode = fs.Compare.opcode, .len = 80 + page_bytes };
        const body = fs.abi.fuse_read_in{ .size = page_bytes, .fh = 77 };
        @memcpy(ram[512..552], std.mem.asBytes(&header));
        @memcpy(ram[552..592], std.mem.asBytes(&body));
        ram[ram.len - 1] = 42;
        const offsets = [_]u64{ 512, 552, page_bytes, 640, 656 };
        const lengths = [_]u32{ 40, 40, page_bytes, 16, 8 };
        const flags = [_]u8{ 1, 1, 1, 3, 2 };
        for (offsets, lengths, flags, 0..) |offset, length, flag, i| {
            const desc = ram[i * 16 ..][0..16];
            std.mem.writeInt(u64, desc[0..8], offset, .little);
            std.mem.writeInt(u32, desc[8..12], length, .little);
            desc[12] = flag;
            desc[14] = @intCast(i + 1);
        }
        ram[130] = 1;
        device.initialized = true;
        device.transport.status = 15;
        device.transport.queues[1].active = try split.Queue.init(&ram, 0, .{
            .size = 8,
            .descriptors = 0,
            .available = 128,
            .used = 256,
        });
        try worker.start();
        defer worker.shutdown() catch @panic("cannot join comparison worker");
        try worker.write(.queue_notify, 1);
        try t.expect(worker.busy);
        // Rewrite the descriptor and handle after submission.
        @memset(ram[32..48], 0);
        ram[552] = 0;
        if (reset) try worker.write(.status, 0);
        try worker.shutdown();
        try t.expectEqual(0, worker.reply.comparison.len);
        try t.expectEqual(1, ram[258]);
        try t.expectEqual(24, std.mem.readInt(u32, ram[264..268], .little));
        try t.expectEqual(fs.Compare.cookie, std.mem.readInt(u64, ram[656..664], .little));
    }
}
