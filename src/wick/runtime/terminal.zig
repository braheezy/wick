// Darwin SDK sys/ttycom.h and termios.h. Docker Engine API v1.52 ExecResize.
const std = @import("std");
const c = @import("c");
const client = @import("../client.zig");
const Terminal = @This();
const Str = []const u8;
const Attributes = c.struct_termios;
extern "c" fn ioctl(c_int, c_ulong, ...) c_int;

var notify: std.atomic.Value(i32) = .init(-1);
fn changed(_: std.posix.SIG) callconv(.c) void {
    const fd = notify.load(.acquire);
    if (fd >= 0) _ = c.write(fd, "w", 1);
}

pipe: [2]i32,
prior: std.posix.Sigaction,
saved: ?Attributes = null,
route: Str,
path: Str,

pub fn validateInput(tty: bool, input: bool) !void {
    if (tty and input and c.isatty(0) != 1) return error.ExpectedTerminal;
}

pub fn size() [2]u16 {
    var ws: std.posix.winsize = undefined;
    if (ioctl(1, std.c.T.IOCGWINSZ, &ws) != 0 or ws.row == 0 or ws.col == 0) return .{ 24, 80 };
    return .{ ws.row, ws.col };
}

pub fn init(path: Str, route: Str, input: bool) !Terminal {
    const pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    var t: Terminal = .{ .pipe = pipe, .prior = undefined, .route = route, .path = path };
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = changed }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART };
    notify.store(pipe[1], .release);
    std.posix.sigaction(.WINCH, &act, &t.prior);
    errdefer t.deinit();
    if (input) {
        var raw: Attributes = undefined;
        if (c.tcgetattr(0, &raw) != 0) return error.ExpectedTerminal;
        t.saved = raw;
        c.cfmakeraw(&raw);
        if (c.tcsetattr(0, c.TCSANOW, &raw) != 0) return error.RawMode;
    }
    return t;
}

pub fn resize(t: Terminal, response: *client.Response) !void {
    var buf: [256]u8 = undefined;
    _ = c.read(t.pipe[0], &buf, buf.len);
    const ws = size();
    const route = try std.fmt.bufPrint(&buf, "{s}/resize?h={d}&w={d}", .{ t.route, ws[0], ws[1] });
    _ = try response.request(t.path, "POST", route, 200);
}

pub fn restoreInput(saved: Attributes) void {
    // Darwin sets PENDIN on the transition back to canonical input.
    // Ask the line discipline to process pending input without dropping it.
    if (c.tcsetattr(0, c.TCSANOW, &saved) != 0) {
        std.log.warn("could not restore terminal input attributes", .{});
        return;
    }
    var pending: c_int = 0;
    _ = ioctl(0, c.FIONREAD, &pending);
}

pub fn deinit(t: Terminal) void {
    if (t.saved) |saved| restoreInput(saved);
    notify.store(-1, .release);
    std.posix.sigaction(.WINCH, &t.prior, null);
    for (t.pipe) |fd| _ = c.close(fd);
}
