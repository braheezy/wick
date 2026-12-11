// One persistent worker per smoke disk. Only the vCPU owner accesses guest RAM or rings.
// The two events transfer exclusive ownership of staged bytes and request metadata.
const Worker = @This();
const std = @import("std");
const block = @import("block.zig");
const split = @import("split_queue.zig");
const mmio = @import("mmio.zig");

io: std.Io,
device: *block.Device,
wake: *const fn (u64) void,
wake_id: u64,
staging: []u8,
thread: ?std.Thread = null,
submitted: std.Io.Event = .unset,
finished: std.Io.Event = .unset,
busy: bool = false,
stop: bool = false,
count: usize = 0,
guest: [split.size_max]split.Buffer = undefined,
local: [split.size_max]split.Buffer = undefined,
written: u32 = 0,
features: u64 = 0,

pub fn start(self: *Worker) !void {
    std.debug.assert(self.thread == null);
    self.thread = try std.Thread.spawn(.{}, work, .{self});
}

pub fn shutdown(self: *Worker) !void {
    const thread = self.thread orelse return;
    defer {
        self.stop = true;
        self.submitted.set(self.io);
        thread.join();
        self.thread = null;
    }
    if (self.busy) {
        self.finished.waitUncancelable(self.io);
        try self.publish();
    }
}

fn work(self: *Worker) void {
    // The owner sends a stop event after the last accepted operation completes.
    while (true) {
        self.submitted.waitUncancelable(self.io);
        self.submitted.reset();
        if (self.stop) return;
        // Framing was checked before submission. Device errors use the Virtio status byte.
        const chain = self.local[0..self.count];
        self.written = self.device.process(chain, self.features) catch unreachable;
        self.finished.set(self.io);
        self.wake(self.wake_id);
    }
}

pub fn write(self: *Worker, register: mmio.Register, value: u32) !void {
    if (self.thread == null) return error.WorkerStopped;
    if (self.busy and value == 0 and (register == .status or register == .queue_ready)) {
        // Reset must retire the outstanding borrow before the driver can reuse its pages.
        self.finished.waitUncancelable(self.io);
        try self.publish();
    }
    const notified = try self.device.transport.write(register, value);
    if (notified != null and !self.busy) try self.submit();
}

pub fn poll(self: *Worker) !void {
    if (!self.busy or !self.finished.isSet()) return;
    try self.publish();
    try self.submit();
}

fn submit(self: *Worker) !void {
    std.debug.assert(!self.busy);
    const chain = try self.device.transport.take(0, &self.guest) orelse return;
    if (chain.len < 2) return error.MissingBlockStatus;
    const status = chain[chain.len - 1];
    if (!status.writable or status.bytes.len != 1) return error.InvalidBlockStatus;
    var offset: usize = 0;
    for (chain, 0..) |buffer, i| {
        if (buffer.bytes.len > self.staging.len - offset) return error.BlockRequestTooLarge;
        const bytes = self.staging[offset..][0..buffer.bytes.len];
        if (!buffer.writable) @memcpy(bytes, buffer.bytes);
        self.local[i] = .{ .bytes = bytes, .writable = buffer.writable };
        offset += bytes.len;
    }
    self.features = self.device.transport.driver_features;
    self.count = chain.len;
    self.busy = true;
    self.submitted.set(self.io);
}

fn publish(self: *Worker) !void {
    std.debug.assert(self.finished.isSet());
    const last = self.count - 1;
    for (self.local[0..self.count], 0..) |buffer, i| {
        if (!buffer.writable) continue;
        // Failed reads only initialize the status byte.
        if (i == last or self.written > 1) @memcpy(self.guest[i].bytes, buffer.bytes);
    }
    self.finished.reset();
    self.busy = false;
    try self.device.transport.complete(.{ .index = 0, .written_bytes = self.written });
}

test "shutdown drains an accepted write before releasing borrowed buffers" {
    // A write submitted through the ring must use its snapshot even if guest memory changes.
    const Hooks = struct {
        fn wake(_: u64) void {}
    };
    var ram: [1024]u8 = @splat(0);
    var disk: [512]u8 = @splat(0);
    var staging: [529]u8 = undefined;
    var device = block.Device.init(.{ .ram = &ram, .base = 0, .disk = &disk });
    ram[0..16].* = .{ 128, 0, 0, 0, 0, 0, 0, 0, 16, 0, 0, 0, 1, 0, 1, 0 };
    ram[16..32].* = .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 1, 0, 2, 0 };
    ram[32..48].* = .{ 0, 3, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0 };
    ram[66] = 1;
    ram[128] = 1;
    ram[256] = 42;
    ram[768] = 0xff;
    device.transport.queues[0].active = try split.Queue.init(&ram, 0, .{
        .size = 4,
        .descriptors = 0,
        .available = 64,
        .used = 80,
    });
    device.transport.status = 15;
    var worker = Worker{
        .io = std.testing.io,
        .device = &device,
        .wake = Hooks.wake,
        .wake_id = 0,
        .staging = &staging,
    };
    try worker.start();
    defer worker.shutdown() catch @panic("failed to drain test worker");
    try worker.write(.queue_notify, 0);
    ram[256] = 99;
    try std.testing.expect(worker.busy);
    try std.testing.expectEqual(@as(u8, 0xff), ram[768]);
    try worker.shutdown();
    try std.testing.expectEqual(@as(u8, 42), disk[0]);
    try std.testing.expectEqual(@as(u8, 0), ram[768]);
    try std.testing.expectEqual(@as(u8, 1), ram[82]);
    try std.testing.expectError(error.WorkerStopped, worker.write(.queue_notify, 0));
}
