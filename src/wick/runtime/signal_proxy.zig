// Docker CLI v29.10.2 cli/command/container/{attach,signals}.go.
// Docker Engine API v1.52 ContainerKill. Darwin SDK sys/signal.h.
const std = @import("std");
const c = @import("c");
const client = @import("../client.zig");
const Proxy = @This();
const Str = []const u8;
const SIG = std.posix.SIG;

// Use names because Darwin and Linux assign different signal numbers.
// Docker skips CHLD, PIPE and URG. The first and last default to ignoring
// the signal on Darwin; explicitly ignore PIPE during attachment.
const signals = [_]SIG{
    .HUP, .INT,  .QUIT, .ABRT,   .ALRM, .TERM,  .TSTP, .CONT, .TTIN, .TTOU,
    .IO,  .XCPU, .XFSZ, .VTALRM, .PROF, .WINCH, .USR1, .USR2, .ILL,  .TRAP,
    .FPE, .BUS,  .SEGV, .SYS,    .EMT,  .INFO,  .PIPE,
};
var notify: std.atomic.Value(i32) = .init(-1);
var stopping: std.atomic.Value(bool) = .init(false);

pipe: [2]i32,
prior: [signals.len]std.posix.Sigaction,
thread: std.Thread,

fn received(signal: SIG) callconv(.c) void {
    const fd = notify.load(.acquire);
    if (fd < 0) return;
    const byte: u8 = @intCast(@backingInt(signal));
    // Like Docker's bounded signal channel, excess notifications may be dropped.
    const errno = std.c._errno();
    const saved = errno.*;
    _ = std.c.write(fd, &.{byte}, 1);
    errno.* = saved;
}

// A hardware fault belongs to the client. Only proxy externally sent faults.
fn faultReceived(signal: SIG, info: *const std.c.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    // Darwin can report code zero for kill(2); a sender PID identifies it.
    if (info.pid > 0 or info.code == c.SI_USER or info.code == c.SI_QUEUE) {
        received(signal);
        return;
    }
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(signal, &action, null);
    if (std.c.raise(signal) != 0) {
        std.c._exit(128 + @as(c_int, @intCast(@backingInt(signal))));
    }
}

pub fn init(arena: std.mem.Allocator, path: Str, id: Str) !Proxy {
    const response = try arena.create(client.Response);
    response.* = .{};
    const pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    errdefer for (pipe) |fd| {
        _ = c.close(fd);
    };
    stopping.store(false, .release);
    const thread = try std.Thread.spawn(.{}, forward, .{ pipe[0], path, id, response });
    // SAFETY: sigaction fills every prior action before returning the proxy.
    var proxy: Proxy = .{ .pipe = pipe, .prior = undefined, .thread = thread };
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = received },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.debug.assert(notify.load(.acquire) == -1);
    notify.store(pipe[1], .release);
    const fault_action: std.posix.Sigaction = .{
        .handler = .{ .sigaction = faultReceived },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART | std.posix.SA.SIGINFO,
    };
    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (signals, &proxy.prior) |signal, *prior| {
        switch (signal) {
            .ILL, .TRAP, .FPE, .BUS, .SEGV, .SYS, .EMT => {
                std.posix.sigaction(signal, &fault_action, prior);
            },
            .PIPE => std.posix.sigaction(signal, &ignore, prior),
            else => std.posix.sigaction(signal, &action, prior),
        }
    }
    return proxy;
}

pub fn deinit(proxy: Proxy) void {
    notify.store(-1, .release);
    stopping.store(true, .release);
    // The writer stays open until the worker has stopped opening RPC sockets.
    _ = c.write(proxy.pipe[1], "s", 1);
    proxy.thread.join();
    for (signals, &proxy.prior) |signal, *prior| std.posix.sigaction(signal, prior, null);
    _ = c.close(proxy.pipe[1]);
    _ = c.close(proxy.pipe[0]);
}

fn forward(fd: i32, path: Str, id: Str, response: *client.Response) void {
    var poll = std.c.pollfd{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
    while (!stopping.load(.acquire)) {
        const ready = std.c.poll(@ptrCast(&poll), 1, 1000);
        if (ready < 0) {
            if (std.c.errno(-1) == .INTR) continue;
            return;
        }
        if (stopping.load(.acquire)) return;
        if (ready == 0) continue;
        if (poll.revents & std.c.POLL.IN == 0) return;
        var byte: u8 = 0;
        if (c.read(fd, &byte, 1) != 1) continue;
        for (signals) |signal| {
            if (@backingInt(signal) != byte) continue;
            send(path, id, @tagName(signal), response) catch |err| {
                std.log.debug("attach signal forwarding failed: {s}", .{@errorName(err)});
            };
            break;
        }
    }
}

fn send(path: Str, id: Str, name: Str, response: *client.Response) !void {
    var buffer: [32]u8 = undefined;
    const action = try std.fmt.bufPrint(&buffer, "/kill?signal={s}", .{name});
    const fd = try response.post(path, id, action, "", 204);
    _ = c.close(fd);
}
