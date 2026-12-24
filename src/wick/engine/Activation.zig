// The managed process keeps the listening socket across idle VM shutdown.
// macOS 27.2 SDK poll.h, sys/socket.h. poll leaves every connection queued
// for the replacement session. A shutdown signal always takes precedence.
const std = @import("std");
const Server = @import("../server.zig");
const Activation = @This();

shutdown: i32,
listener: i32 = -1,
idle: bool = false,

pub fn open(self: *Activation, server: *Server) !void {
    if (self.listener < 0) {
        try server.openAt(false, true);
        self.listener = server.listener;
    } else {
        server.* = .{ .listener = self.listener };
        server.directory[0] = 0;
        @memcpy(server.path[0.."docker.sock".len], "docker.sock");
    }
    server.shutdown_fd = self.shutdown;
    server.activation = self;
    self.idle = false;
}

pub fn deinit(self: *Activation, io: std.Io) void {
    if (self.listener < 0) return;
    Server.close(self.listener);
    std.Io.Dir.cwd().deleteFile(io, "docker.sock") catch |err| {
        std.log.warn("socket cleanup: {s}", .{@errorName(err)});
    };
}

pub fn wait(self: *const Activation, io: std.Io) !bool {
    std.debug.assert(self.idle and self.listener >= 0);
    const dir = std.Io.Dir.cwd();
    const marker = try dir.createFile(io, "engine.idle", .{ .exclusive = true });
    marker.close(io);
    defer dir.deleteFile(io, "engine.idle") catch |err| {
        std.log.warn("idle marker cleanup: {s}", .{@errorName(err)});
    };
    var fds = [_]std.c.pollfd{
        .{ .fd = self.listener, .events = std.c.POLL.IN },
        .{ .fd = self.shutdown, .events = std.c.POLL.IN },
    };
    while (true) {
        if (std.c.poll(&fds, fds.len, -1) < 0) {
            if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
            return error.PollFailed;
        }
        if (fds[1].revents != 0) return false;
        if (fds[0].revents != std.c.POLL.IN) return error.ListenerFailed;
        return true;
    }
}
