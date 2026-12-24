// One producer on the stream thread, one consumer on the vCPU. Epochs are
// single-use. Reset permanently cancels the epoch and join precedes close.
const Broker = @This();
const std = @import("std");
const http = @import("http.zig");
const depth = 16;
comptime {
    std.debug.assert(depth == 2 * http.window);
}
const Counter = std.atomic.Value(u32);

io: std.Io,
pair: http.Pair,
thread: std.Thread,
wake: std.Io.Event = .unset,
stop: std.atomic.Value(bool) = .init(false),
requested: Counter = .init(0),
published: Counter = .init(0),
consumed: Counter = .init(0),
chunks: [depth]http.Chunk = undefined,
failure: ?anyerror = null,
// vCPU only. consumed is the first unacknowledged slot in windowed mode.
cursor: u32 = 0,
end: u32 = 0,

pub fn start(self: *Broker, io: std.Io, unix: bool) !void {
    self.* = .{ .io = io, .pair = try http.Pair.open(unix), .thread = undefined };
    errdefer self.pair.deinit();
    self.thread = try std.Thread.spawn(.{}, work, .{self});
}

pub fn cancel(self: *Broker) void {
    self.stop.store(true, .release);
    self.wake.set(self.io);
}

pub fn shutdown(self: *Broker) void {
    self.cancel();
    self.thread.join();
    self.pair.deinit();
    if (self.failure) |err| std.log.warn("HTTP stream failed: {t}", .{err});
}

fn work(self: *Broker) void {
    for (0..http.count) |i| {
        const index: u32 = @intCast(i);
        while (true) {
            if (self.stop.load(.acquire)) return;
            if (index < self.requested.load(.acquire) and
                index < self.consumed.load(.acquire) + depth) break;
            self.wake.waitUncancelable(self.io);
            self.wake.reset();
        }
        self.pair.transfer(index, &self.chunks[i % depth]) catch |err| {
            self.failure = err;
            self.cancel();
            return;
        };
        self.published.store(index + 1, .release);
    }
}

// No external I/O or guest pointers on the worker. A busy reply starts
// with 0xff, impossible for a valid chunk number.
pub fn pull(self: *Broker, data: []u8) bool {
    const index = self.consumed.load(.monotonic);
    if (index == http.count or self.stop.load(.acquire)) return false;
    if (!std.mem.eql(u8, data, &http.request(index))) return false;
    if (index == self.requested.load(.monotonic)) {
        self.requested.store(if (index == 0) 1 else http.count, .release);
        self.wake.set(self.io);
    }
    if (self.published.load(.acquire) <= index) {
        data[0] = 0xff;
        return true;
    }
    @memcpy(data, &self.chunks[index % depth]);
    self.consumed.store(index + 1, .release);
    if (index % (depth / 2) == 0) self.wake.set(self.io);
    return true;
}

// A request for the next window acknowledges the previous one. Retain
// the last window until teardown so a lost final datagram can be retried.
pub fn begin(self: *Broker, data: []u8) bool {
    if (data.len != @sizeOf(http.Chunk) or self.stop.load(.acquire)) return false;
    const index = std.mem.readInt(u32, data[0..4], .big);
    if (index >= http.count or self.cursor != self.end) return false;
    const base = self.consumed.load(.monotonic);
    if (index != base and index != self.end) return false;
    if (!std.mem.eql(u8, data, &http.request(index))) return false;

    if (index != base or self.requested.load(.monotonic) == 0) {
        self.consumed.store(index, .release);
        self.requested.store(if (index == 0) 1 else http.count, .release);
        self.wake.set(self.io);
    }
    const limit = if (index == 0) 1 else index + http.window;
    if (self.published.load(.acquire) < limit) {
        data[0] = 0xff;
        return true;
    }
    self.cursor = index;
    self.end = limit;
    return self.next(data);
}

pub fn next(self: *Broker, data: []u8) bool {
    if (self.cursor == self.end or self.stop.load(.acquire)) return false;
    std.debug.assert(self.cursor < self.end and self.end <= http.count);
    @memcpy(data, &self.chunks[self.cursor % depth]);
    self.cursor += 1;
    return true;
}

test "deny unknown requests and join during startup or in-flight I/O" {
    var broker: Broker = undefined;
    for (0..3) |i| {
        try broker.start(std.testing.io, true);
        defer broker.shutdown();
        var bytes = http.request(0);
        bytes[9] ^= 1;
        try std.testing.expect(!broker.pull(&bytes));
        try std.testing.expectEqual(0, broker.requested.load(.acquire));
        if (i == 0) continue;
        bytes = http.request(0);
        try std.testing.expect(broker.pull(&bytes));
        broker.cancel();
        try std.testing.expect(!broker.pull(&bytes));
    }
}

test "stalled consumer bounds read-ahead and cancellation discards queued bytes" {
    var broker: Broker = undefined;
    try broker.start(std.testing.io, true);
    defer broker.shutdown();
    for (0..2) |i| {
        var request = http.request(@intCast(i));
        try std.testing.expect(broker.pull(&request));
        if (request[0] == 0xff) {
            for (0..500) |_| {
                if (broker.published.load(.acquire) > i) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            request = http.request(@intCast(i));
            try std.testing.expect(broker.pull(&request));
        }
        try std.testing.expectEqualSlices(u8, &http.artifact(@intCast(i)), &request);
    }
    for (0..500) |_| {
        if (broker.published.load(.acquire) >= depth + 1) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    const available = broker.published.load(.acquire) - broker.consumed.load(.acquire);
    try std.testing.expect(available >= depth - 1 and available <= depth);
    var stale = http.request(1);
    try std.testing.expect(!broker.pull(&stale));
    broker.cancel();
    var following = http.request(2);
    try std.testing.expect(!broker.pull(&following));
}

fn waitForWindow(self: *Broker, base: u32) !http.Chunk {
    for (0..500) |_| {
        var bytes = http.request(base);
        if (!self.begin(&bytes)) return error.Rejected;
        if (bytes[0] != 0xff) return bytes;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.WindowTimeout;
}

test "lost window replays from retained slots until acknowledged, then reset stops delivery" {
    var broker: Broker = undefined;
    try broker.start(std.testing.io, true);
    defer broker.shutdown();
    var early = http.request(1);
    try std.testing.expect(!broker.begin(&early));
    for (0..2) |_| {
        const small = try broker.waitForWindow(0);
        try std.testing.expectEqualSlices(u8, &http.artifact(0), &small);
    }
    for (0..2) |_| {
        var chunk = try broker.waitForWindow(1);
        try std.testing.expectEqualSlices(u8, &http.artifact(1), &chunk);
        var duplicate = http.request(1);
        try std.testing.expect(!broker.begin(&duplicate));
        for (2..http.window + 1) |i| {
            try std.testing.expect(broker.next(&chunk));
            try std.testing.expectEqualSlices(u8, &http.artifact(@intCast(i)), &chunk);
        }
        try std.testing.expect(!broker.next(&chunk));
        try std.testing.expectEqual(1, broker.consumed.load(.acquire));
    }
    var skipped = http.request(2 * http.window + 1);
    try std.testing.expect(!broker.begin(&skipped));
    var chunk = try broker.waitForWindow(http.window + 1);
    try std.testing.expectEqual(1 + http.window, broker.consumed.load(.acquire));
    broker.cancel();
    try std.testing.expect(!broker.next(&chunk));
}
