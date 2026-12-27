// The start request lends its socket to the slot until setup closes,
// process exit, or teardown. A disconnected reader cannot block guest ACKs.
const std = @import("std");
const Server = @import("../server.zig");
const Sequence = @import("../transport/extraction.zig");
const Extraction = @This();
fd: i32 = -1,
pending: bool = false,
wait_exit: bool = false,
sequence: Sequence = .{},

pub fn frame(self: *Extraction, data: []const u8) !void {
    if (!self.pending) return error.BadGuestFrame;
    if (std.mem.eql(u8, data, "+")) {
        if (!self.wait_exit) self.finish();
        return;
    }
    try self.sequence.accept(data);
    if (self.fd < 0) return;
    var bytes: [96]u8 = @splat(0);
    const message = try std.fmt.bufPrint(&bytes, Sequence.header ++ "{s}\r\n\r\n", .{data});
    Server.send(self.fd, message) catch {
        Server.close(self.fd);
        self.fd = -1;
    };
}

pub fn finish(self: *Extraction) void {
    if (self.fd >= 0) {
        // ContainerStart acknowledges scheduling. Wait and logs carry exit status.
        Server.respond(self.fd, "204 No Content", "") catch |err| {
            if (err != error.ClientDisconnected) std.log.warn("start reply failed: {s}", .{@errorName(err)});
        };
        Server.close(self.fd);
    }
    self.* = .{};
}
