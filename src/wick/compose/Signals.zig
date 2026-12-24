const std = @import("std");

// Only the CLI owner installs handlers. Signal delivery can interrupt poll
// or a build. Finish the current transaction before stopping the project.
const Signals = @This();
interrupt: std.posix.Sigaction,
terminate: std.posix.Sigaction,
var notify: std.atomic.Value(i32) = .init(-1);
pub var stopping: std.atomic.Value(bool) = .init(false);

fn stop(_: std.posix.SIG) callconv(.c) void {
    const fd = notify.load(.acquire);
    if (fd >= 0 and !stopping.swap(true, .acq_rel)) _ = std.c.write(fd, "s", 1);
}

pub fn install(fd: i32) Signals {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = stop },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    // SAFETY: sigaction writes both prior dispositions before return.
    var prior: Signals = undefined;
    stopping.store(false, .release);
    notify.store(fd, .release);
    std.posix.sigaction(.INT, &action, &prior.interrupt);
    std.posix.sigaction(.TERM, &action, &prior.terminate);
    return prior;
}

pub fn restore(prior: Signals) void {
    std.posix.sigaction(.INT, &prior.interrupt, null);
    std.posix.sigaction(.TERM, &prior.terminate, null);
    notify.store(-1, .release);
}
