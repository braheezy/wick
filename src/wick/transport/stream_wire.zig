// Wick pool v1 PIPE. One console transaction grants PID 1 exclusive use of
// the first 128 KiB until it publishes B, then the VM owner until reply b.
// J requests exec stdin, o/e publish exec stdout/stderr and p retries
// pending exec output. I/O/E/P retain their container attach semantics.
// No guest addresses. Only a bounded length and slot ID cross the console.
const std = @import("std");

pub const capacity = 128 * 1024;
pub const Buffer = [capacity]u8;
comptime {
    std.debug.assert(capacity <= @import("ring.zig").size);
}

pub const Mode = enum(u8) {
    none = '0',
    output = '1',
    duplex = '2',
    tty = '3',
    interactive = '4',
    logs = '5', // Detached output, no attach backpressure or stdin.
    // PIPE v1: held pipes keep stdin open without idle host polling.
    // Host "1 I <slot>" enables guest I0 reads. A zero-byte reply
    // parks a held writer, while duplex still closes stdin on EOF.
    logs_open = '6',
    output_open = '7',

    pub fn held(self: Mode) bool {
        return self == .logs_open or self == .output_open;
    }

    pub fn detached(open: bool) Mode {
        return if (open) .logs_open else .logs;
    }

    pub fn afterRetry(self: Mode) Mode {
        // A fresh PTY outlives each individual attach connection.
        if (self == .none or self.terminal()) return self;
        return detached(self.held() or self.input());
    }

    pub fn attached(self: Mode) bool {
        return self != .none and self != .logs and self != .logs_open;
    }
    pub fn input(self: Mode) bool {
        return self == .duplex or self == .interactive;
    }
    pub fn terminal(self: Mode) bool {
        return self == .tty or self == .interactive;
    }
};

test "policy retries keep the terminal and detach pipe readers" {
    try std.testing.expectEqual(Mode.interactive, Mode.interactive.afterRetry());
    try std.testing.expectEqual(Mode.tty, Mode.tty.afterRetry());
    try std.testing.expectEqual(Mode.logs_open, Mode.duplex.afterRetry());
    try std.testing.expectEqual(Mode.logs, Mode.output.afterRetry());
}

pub fn length(text: []const u8) !usize {
    if (text.len == 0 or text.len > 6) return error.BadStreamLength;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.BadStreamLength;
    const n = try std.fmt.parseInt(usize, text, 10);
    if (n > capacity) return error.BadStreamLength;
    return n;
}

pub const Frame = struct {
    kind: u8,
    size: usize,
    pub fn decode(payload: []const u8) !Frame {
        if (payload.len < 2) return error.BadStreamFrame;
        const n = try length(payload[1..]);
        switch (payload[0]) {
            'D' => if (n < 2 or n > 16386) return error.BadStreamFrame,
            'O', 'E', 'o', 'e', 'T' => if (n == 0) return error.BadStreamFrame,
            'I', 'J', 'P', 'p', 'C' => if (n != 0) return error.BadStreamFrame,
            else => return error.BadStreamFrame,
        }
        return .{ .kind = payload[0], .size = n };
    }
};

test "pool stream sizes are validated before touching shared pages" {
    try std.testing.expectEqual(16386, (try Frame.decode("D16386")).size);
    try std.testing.expectEqual(capacity, (try Frame.decode("O131072")).size);
    try std.testing.expectError(error.BadStreamLength, Frame.decode("E131073"));
    try std.testing.expectError(error.BadStreamLength, Frame.decode("E1_2"));
    for ([_][]const u8{ "", "I1", "J1", "p3", "o0", "e0", "P3", "O0", "X0", "D0", "D1", "D16387" }) |bad|
        try std.testing.expectError(error.BadStreamFrame, Frame.decode(bad));
}
