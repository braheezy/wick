// The vCPU owns both rings. The worker borrows only the two fixed staging buffers
// and the backend between submitted and finished. Shutdown joins before VM teardown.
const Worker = @This();
const std = @import("std");
const fs = @import("fs.zig");
const split = @import("split_queue.zig");
const mmio = @import("mmio.zig");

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
resetting: bool = false,
length: usize = 0,
capacity: usize = 0,
written: u32 = 0,
submissions: u64 = 0,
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

fn drain(self: *Worker) !void {
    if (!self.busy) return;
    self.finished.waitUncancelable(self.io);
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
    try self.publish();
    try self.submit();
}

fn submit(self: *Worker) !void {
    std.debug.assert(!self.busy);
    // Check both queues even after a coalesced notification.
    for ([_]u8{ self.index ^ 1, self.index }) |index| {
        const chain = try self.device.transport.take(index, &self.guest) orelse continue;
        self.length = 0;
        self.capacity = 0;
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
        self.index = index;
        self.count = chain.len;
        self.busy = true;
        self.submissions +|= 1;
        if (self.handoff) |trace| trace.submitted = std.Io.Clock.awake.now(self.io);
        self.submitted.set(self.io);
        return;
    }
}

fn publish(self: *Worker) !void {
    std.debug.assert(self.finished.isSet());
    if (self.handoff) |trace| trace.publishing = std.Io.Clock.awake.now(self.io);
    var offset: usize = 0;
    for (self.guest[0..self.count]) |buffer| {
        if (!buffer.writable) continue;
        const size = @min(buffer.bytes.len, self.written - offset);
        @memcpy(buffer.bytes[0..size], self.reply.bytes[offset..][0..size]);
        offset += size;
        if (offset == self.written) break;
    }
    std.debug.assert(offset == self.written);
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
