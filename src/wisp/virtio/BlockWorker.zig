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
requests: [split.batch_max]Request = undefined,
features: u64 = 0,

const Request = struct { first: usize, end: usize, packet: []u8, written: u32 = 0 };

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
        // FIFO execution keeps a flush ordered with all writes in the batch.
        for (self.requests[0..self.count]) |*request| {
            const chain = self.local[request.first..request.end];
            request.written = self.device.processStaged(chain, self.features, request.packet) catch unreachable;
        }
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
    const transport = &self.device.transport;
    const queue = if (transport.queues[0].active) |*active| active else return;
    std.debug.assert(queue.inFlight() == 0);
    self.count = 0;
    errdefer {
        while (queue.inFlight() != 0) queue.untake();
        self.count = 0;
    }
    var first: usize = 0;
    var offset: usize = 0;
    for (&self.requests) |*request| {
        const chain = try transport.take(0, self.guest[first..]) orelse break;
        if (chain.len < 2) return error.MissingBlockStatus;
        const status = chain[chain.len - 1];
        if (!status.writable or status.bytes.len != 1) return error.InvalidBlockStatus;
        const packet_start = offset;
        if (!self.stage(chain, first, &offset)) {
            if (self.count == 0) return error.BlockRequestTooLarge;
            // Retry the whole chain with the full staging budget on the next poll.
            queue.untake();
            break;
        }
        request.* = .{ .first = first, .end = first + chain.len, .packet = self.staging[packet_start..offset] };
        first = request.end;
        self.count += 1;
    }
    if (self.count == 0) return;
    self.features = transport.driver_features;
    self.busy = true;
    self.submitted.set(self.io);
}

fn stage(self: *Worker, chain: []const split.Buffer, first: usize, offset: *usize) bool {
    // Check capacity before copying any prefix that would need to be staged twice.
    var remaining = self.staging.len - offset.*;
    for (chain) |buffer| {
        if (buffer.bytes.len > remaining) return false;
        remaining -= buffer.bytes.len;
    }
    for (chain, first..) |buffer, i| {
        const bytes = self.staging[offset.*..][0..buffer.bytes.len];
        if (!buffer.writable) @memcpy(bytes, buffer.bytes);
        self.local[i] = .{ .bytes = bytes, .writable = buffer.writable };
        offset.* += bytes.len;
    }
    return true;
}

fn publish(self: *Worker) !void {
    std.debug.assert(self.finished.isSet());
    defer {
        self.finished.reset();
        self.busy = false;
    }
    for (self.requests[0..self.count]) |request| {
        for (request.first..request.end) |i| {
            const buffer = self.local[i];
            if (!buffer.writable) continue;
            // Failed reads only initialize the status byte.
            if (i == request.end - 1 or request.written > 1) {
                // The FS worker may have reserved pages since submission.
                try self.device.transport.checkAccess(self.guest[i].bytes);
                @memcpy(self.guest[i].bytes, buffer.bytes);
            }
        }
        try self.device.transport.complete(.{ .index = 0, .written_bytes = request.written });
    }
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

test "batch orders write flush read and retries a chain that exceeds remaining staging" {
    const Hooks = struct {
        fn wake(_: u64) void {}
        fn sync(disk: []u8) !void {
            if (disk[0] != 42) return error.FlushBeforeWrite;
        }
    };
    for ([_]usize{ 1075, 546 }) |budget| {
        var ram: [2048]u8 = @splat(0);
        var disk: [512]u8 = @splat(0);
        var staging: [1075]u8 = undefined;
        var device = block.Device.init(.{ .ram = &ram, .base = 0, .disk = &disk });
        device.sync = Hooks.sync;
        device.transport.driver_features = (1 << 32) | (1 << 9);
        device.transport.status = 15;
        device.transport.queues[0].active = try split.Queue.init(&ram, 0, .{
            .size = 8,
            .descriptors = 0,
            .available = 128,
            .used = 160,
        });
        const addresses = [_]u64{ 256, 512, 304, 272, 305, 288, 1024, 306 };
        const lengths = [_]u32{ 16, 512, 1, 16, 1, 16, 512, 1 };
        const flags = [_]u8{ 1, 1, 2, 1, 2, 1, 3, 2 };
        for (addresses, lengths, flags, 0..) |address, length, flag, i| {
            const descriptor = ram[i * 16 ..][0..16];
            std.mem.writeInt(u64, descriptor[0..8], address, .little);
            std.mem.writeInt(u32, descriptor[8..12], length, .little);
            descriptor[12] = flag;
            descriptor[14] = @intCast(i + 1);
        }
        ram[130] = 3;
        ram[134] = 3;
        ram[136] = 5;
        ram[256] = 1;
        ram[272] = 4;
        ram[512] = 42;
        @memset(ram[304..307], 0xff);
        var worker = Worker{
            .io = std.testing.io,
            .device = &device,
            .wake = Hooks.wake,
            .wake_id = 0,
            .staging = staging[0..budget],
        };
        try worker.start();
        defer worker.shutdown() catch @panic("failed to drain batch");
        try worker.write(.queue_notify, 0);
        if (budget < staging.len) {
            try std.testing.expectEqual(@as(usize, 2), worker.count);
            worker.finished.waitUncancelable(worker.io);
            try worker.poll();
            try std.testing.expectEqual(@as(usize, 1), worker.count);
        } else {
            try std.testing.expectEqual(@as(usize, 3), worker.count);
        }
        try worker.write(.status, 0);
        try std.testing.expect(!worker.busy);
        try std.testing.expectEqual(@as(u64, 1), device.flush_count);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, ram[304..307]);
        try std.testing.expectEqual(@as(u8, 42), ram[1024]);
        try std.testing.expectEqual(@as(u8, 3), ram[162]);
        try std.testing.expectEqual(@as(u8, 3), ram[172]);
        try std.testing.expectEqual(@as(u8, 5), ram[180]);
        try std.testing.expectEqual(@as(u16, 513), std.mem.readInt(u16, ram[184..186], .little));
    }
}
