const std = @import("std");
const split = @import("split_queue.zig");
const mmio = @import("mmio.zig");

// Virtio 1.3 §5.3.2, single-port console. Guest sends HELLO after opening hvc0.
// One bounded ASCII request per connection. A reset discards any partial response.
pub const Device = struct {
    transport: mmio.Transport,
    state: enum { opening, sending, waiting, answered } = .opening,
    line: [32]u8 = undefined,
    length: usize = 0,
    sent: usize = 0,
    id: u8,
    // The owner can switch from the line handshake to a binary sink.
    // The callback consumes the borrowed TX slice before queue completion.
    sink: ?struct {
        context: *anyopaque,
        consume: *const fn (*anyopaque, []const u8) anyerror!void,
    } = null,
    handler: ?struct {
        context: *anyopaque,
        exchange: *const fn (*anyopaque, []const u8, []u8) anyerror!usize,
    } = null,
    outgoing: [32]u8 = undefined,
    outgoing_len: usize = 0,

    pub fn init(ram: []u8, base: u64, id: u8) Device {
        return .{
            .transport = mmio.Transport.init(.{
                .device_id = 3,
                .vendor_id = 0x575350,
                .queue_count = 2,
                .ram = ram,
                .ram_base = base,
            }),
            .id = id,
        };
    }

    pub fn read(self: *Device, offset: u32) u32 {
        return self.transport.read(@fromBackingInt(offset));
    }

    pub fn write(self: *Device, register: mmio.Register, value: u32) !void {
        const notified = try self.transport.write(register, value);
        if (register == .status and value == 0) {
            const active = self.sink != null or (self.handler != null and self.state != .opening);
            self.sink = null;
            self.state = .opening;
            self.length = 0;
            self.sent = 0;
            if (active) return error.ControlReset;
        }
        const index = notified orelse return;
        var scratch: [split.size_max]split.Buffer = undefined;
        if (index == 1) {
            for (0..split.size_max) |_| {
                const chain = try self.transport.take(1, &scratch) orelse break;
                for (chain) |buffer| {
                    if (buffer.writable) return error.InvalidConsoleDirection;
                    if (self.sink) |sink| {
                        try sink.consume(sink.context, buffer.bytes);
                    } else {
                        for (buffer.bytes) |byte| try self.receive(byte);
                    }
                }
                try self.transport.complete(.{ .index = 1, .written_bytes = 0 });
            }
        }
        try self.flush(&scratch);
    }

    // Check before consuming a pending command. A guest TX frame may
    // span multiple kicks while the state still reads waiting.
    pub fn canRespond(self: *const Device) bool {
        return self.state == .waiting and self.length == 0;
    }

    // Complete a deferred handler response on the vCPU owner. The guest may
    // post its receive buffer later, in which case the next kick flushes it.
    pub fn respond(self: *Device, bytes: []const u8) !void {
        if (!self.canRespond() or bytes.len == 0 or
            bytes.len > self.outgoing.len) return error.InvalidDeferredResponse;
        @memcpy(self.outgoing[0..bytes.len], bytes);
        self.outgoing_len = bytes.len;
        self.sent = 0;
        self.state = .sending;
        var scratch: [split.size_max]split.Buffer = undefined;
        try self.flush(&scratch);
    }

    fn flush(self: *Device, scratch: []split.Buffer) !void {
        if (self.state != .sending) return;
        const request = self.outgoing[0..self.outgoing_len];
        for (0..split.size_max) |_| {
            const chain = try self.transport.take(0, scratch) orelse break;
            const before = self.sent;
            for (chain) |buffer| {
                if (!buffer.writable) return error.InvalidConsoleDirection;
                const count = @min(buffer.bytes.len, request.len - self.sent);
                @memcpy(buffer.bytes[0..count], request[self.sent..][0..count]);
                self.sent += count;
            }
            try self.transport.complete(.{
                .index = 0,
                .written_bytes = @intCast(self.sent - before),
            });
            if (self.sent == request.len) {
                self.state = .waiting;
                break;
            }
        }
    }

    pub fn verifyReply(self: *const Device) !void {
        if (self.state != .answered or self.length != 0) return error.MissingControlReply;
    }

    /// Shutdown invalidates partial frames. No guest buffers survive a successful write.
    pub fn finish(self: *Device) !void {
        const result = self.verifyReply();
        try self.write(.status, 0);
        try result;
    }

    fn receive(self: *Device, byte: u8) !void {
        if (byte != '\n') {
            if (self.length == self.line.len) return error.ControlFrameTooLong;
            self.line[self.length] = byte;
            self.length += 1;
            return;
        }
        const line = std.mem.trimEnd(u8, self.line[0..self.length], "\r");
        self.length = 0;
        if (self.handler) |handler| {
            // TX can finish while a previous deferred reply still lacks
            // RX credit. A deferred handler must not clobber that reply.
            if (self.state == .sending) {
                var scratch: [32]u8 = undefined;
                if (try handler.exchange(handler.context, line, &scratch) != 0)
                    return error.InvalidDeferredResponse;
                return;
            }
            self.outgoing_len = try handler.exchange(handler.context, line, &self.outgoing);
            if (self.outgoing_len > self.outgoing.len) return error.ControlFrameTooLong;
            if (self.state == .opening) self.state = .waiting;
            if (self.outgoing_len > 0) {
                self.sent = 0;
                self.state = .sending;
            }
            return;
        }
        if (self.state == .opening and std.mem.eql(u8, line, "1 HELLO")) {
            @memcpy(self.outgoing[0..9], "1 PING 0\n");
            self.outgoing[7] = self.id;
            self.outgoing_len = 9;
            self.state = .sending;
            return;
        }
        if (self.state != .waiting) return error.UnexpectedControlFrame;
        var expected = "1 PONG 0".*;
        expected[7] = self.id;
        if (!std.mem.eql(u8, line, &expected)) return error.InvalidControlReply;
        self.state = .answered;
    }
};

test "reset drops partial control traffic and stale replies fail correlation" {
    var ram: [16]u8 = @splat(0);
    var device = Device.init(&ram, 0, '2');
    device.state = .waiting;
    for ("1 PONG 1") |byte| try device.receive(byte);
    try std.testing.expectError(error.InvalidControlReply, device.receive('\n'));
    try device.receive('1');
    try std.testing.expectError(error.MissingControlReply, device.finish());
    try std.testing.expectEqual(@as(usize, 0), device.length);
    try std.testing.expect(device.state == .opening);
}

test "reset cancels deferred console output before the guest posts RX" {
    var ram: [16]u8 = undefined;
    var device = Device.init(&ram, 0, '1');
    device.state = .waiting;
    try device.respond("1 GO\n");
    try std.testing.expect(device.state == .sending);
    try std.testing.expectError(error.InvalidDeferredResponse, device.respond("1 GO\n"));
    try device.write(.status, 0);
    try std.testing.expect(device.state == .opening);
    try std.testing.expectError(error.InvalidDeferredResponse, device.respond("1 GO\n"));
}

test "reset aborts an active deferred handler and rejects its late reply" {
    const Deferred = struct {
        fn exchange(_: *anyopaque, _: []const u8, _: []u8) !usize {
            return 0;
        }
    };
    var ram: [16]u8 = undefined;
    var device = Device.init(&ram, 0, '1');
    device.handler = .{ .context = &ram, .exchange = Deferred.exchange };
    try device.write(.status, 0);
    for ("1 HELLO\n") |byte| try device.receive(byte);
    try std.testing.expectError(error.ControlReset, device.write(.status, 0));
    try std.testing.expectError(error.InvalidDeferredResponse, device.respond("1 RUN 1\n"));
}

test "binary sink reset revokes its borrow even without a line handshake" {
    const Sink = struct {
        fn consume(_: *anyopaque, _: []const u8) !void {}
    };
    var ram: [16]u8 = undefined;
    var device = Device.init(&ram, 0, '0');
    device.sink = .{ .context = &ram, .consume = Sink.consume };
    try std.testing.expectError(error.ControlReset, device.write(.status, 0));
    try std.testing.expect(device.sink == null);
    try device.write(.status, 0);
}

test "partial TX defers notification and a stalled RX survives the next request" {
    const Deferred = struct {
        fn exchange(_: *anyopaque, _: []const u8, output: []u8) !usize {
            output[0] = 'x';
            return 0;
        }
    };
    var ram: [16]u8 = undefined;
    var device = Device.init(&ram, 0, '1');
    device.handler = .{ .context = &ram, .exchange = Deferred.exchange };
    device.state = .waiting;
    try device.receive('P');
    try std.testing.expect(!device.canRespond());
    try std.testing.expectError(error.InvalidDeferredResponse, device.respond("A\n"));
    for ("0001\n") |byte| try device.receive(byte);
    try std.testing.expect(device.canRespond());
    try device.respond("A\n");
    try std.testing.expect(!device.canRespond());
    for ("P0002\n") |byte| try device.receive(byte);
    try std.testing.expect(device.state == .sending);
    try std.testing.expectEqualStrings("A\n", device.outgoing[0..device.outgoing_len]);
    try std.testing.expectError(error.ControlReset, device.write(.status, 0));
    try std.testing.expectError(error.InvalidDeferredResponse, device.respond("R0002\n"));
}

test "a complete reply can be verified before shutdown without surviving reset" {
    var ram: [16]u8 = @splat(0);
    var device = Device.init(&ram, 0, '3');
    device.state = .waiting;
    for ("1 PONG 3\n") |byte| try device.receive(byte);
    try device.verifyReply();
    try device.write(.status, 0);
    try std.testing.expectError(error.MissingControlReply, device.verifyReply());
    device.state = .waiting;
    for ("1 PONG 3\nx") |byte| try device.receive(byte);
    try std.testing.expectError(error.MissingControlReply, device.verifyReply());
}
