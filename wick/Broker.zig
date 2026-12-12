// One producer on the stream thread, one consumer on the vCPU. Epochs are
// single-use. Reset permanently cancels the epoch and join precedes close.
const Broker = @This();
const std = @import("std");
const http = @import("http.zig");
const depth = 16;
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
    var next = http.request(2);
    try std.testing.expect(!broker.pull(&next));
}
