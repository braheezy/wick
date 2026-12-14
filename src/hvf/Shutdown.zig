// macOS 27.2 SDK sys/event.h and sys/signal.h. Register before publishing
// the socket. The session worker polls this descriptor without consuming
// the event. Restore signal dispositions after the final worker joins.
const std = @import("std");
const c = std.c;
const Shutdown = @This();
const signals = [_]c.SIG{ .INT, .TERM };

fd: i32,
previous: [signals.len]c.Sigaction = undefined,
count: usize = 0,

pub fn open(self: *Shutdown) !void {
    self.* = .{ .fd = c.kqueue() };
    if (self.fd < 0) return error.SignalQueue;
    errdefer self.close();
    var changes: [signals.len]c.Kevent = undefined;
    for (signals, &changes) |sig, *change| {
        change.* = .{
            .ident = @backingInt(sig),
            .filter = c.EVFILT.SIGNAL,
            .flags = c.EV.ADD,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
    }
    var empty: [0]c.Kevent = .{};
    if (c.kevent(self.fd, &changes, changes.len, &empty, 0, null) != 0) return error.SignalWatch;
    var action = std.mem.zeroes(c.Sigaction);
    action.handler.handler = c.SIG.IGN;
    for (signals, &self.previous) |sig, *old| {
        if (c.sigaction(sig, &action, old) != 0) return error.SignalAction;
        self.count += 1;
    }
}

pub fn close(self: *Shutdown) void {
    for (signals[0..self.count], self.previous[0..self.count]) |sig, *old| {
        if (c.sigaction(sig, old, null) != 0) std.log.warn("signal restore failed", .{});
    }
    if (c.close(self.fd) != 0) std.log.warn("signal close failed", .{});
}
