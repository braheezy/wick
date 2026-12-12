const std = @import("std");
const linux = std.os.linux;

pub fn serve(fd: i32, fail_start: bool) !void {
    // The fixture has bounded single-line streams. Each reply carries the request ID.
    var frame: [32]u8 = undefined;
    for (0..3) |_| {
        const size = linux.read(fd, &frame, frame.len);
        if (size == 7 and std.mem.eql(u8, frame[0..7], "1 STOP\n")) return;
        if (size != 8) return error.InvalidRequest;
        const mounted = std.mem.eql(u8, frame[0..6], "1 SRC ");
        if (!mounted and !std.mem.eql(u8, frame[0..6], "1 RUN ")) return error.InvalidRequest;
        if (frame[7] != '\n' or !std.ascii.isDigit(frame[6])) return error.InvalidRequest;
        try run(fd, frame[6], mounted, fail_start and mounted);
    }
    return error.RunLimit;
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(31);
}

fn run(fd: i32, id: u8, mounted: bool, fail_start: bool) !void {
    var output: [2]i32 = undefined;
    var diagnostic: [2]i32 = undefined;
    if (linux.pipe2(&output, .{}) != 0) return error.PipeFailed;
    defer close(output[0]);
    if (linux.pipe2(&diagnostic, .{}) != 0) {
        close(output[1]);
        return error.PipeFailed;
    }
    defer close(diagnostic[0]);
    const io = std.Io.Threaded.global_single_threaded.io();
    const started = std.Io.Clock.awake.now(io);
    // Linux 6.8 arm64 clone(2), with a private address space and SIGCHLD.
    const flags = linux.CLONE.NEWPID | linux.CLONE.NEWNS | linux.CLONE.NEWUTS |
        linux.CLONE.NEWIPC | linux.CLONE.NEWNET | @as(u32, @backingInt(linux.SIG.CHLD));
    const pid = linux.syscall5(.clone, flags, 0, 0, 0, 0);
    if (pid > std.math.maxInt(i32)) {
        close(output[1]);
        close(diagnostic[1]);
        return error.CloneFailed;
    }
    if (pid == 0) {
        close(fd);
        close(output[0]);
        close(diagnostic[0]);
        close(0);
        if (linux.dup3(output[1], 1, 0) != 1) std.process.exit(32);
        if (linux.dup3(diagnostic[1], 2, 0) != 2) std.process.exit(33);
        close(output[1]);
        close(diagnostic[1]);
        // Linux 6.8 include/uapi/linux/mount.h. Only this child owns the
        // mount. All exit paths release its namespace, including exec failure.
        if (mounted) {
            if (linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0) != 0) std.process.exit(37);
            const ro = linux.MS.RDONLY | linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
            if (linux.mount("wisp", "/image/src", "virtiofs", ro, 0) != 0) std.process.exit(38);
        }
        if (linux.chroot("/image") != 0 or linux.chdir("/") != 0) std.process.exit(34);
        if (linux.setgid(65534) != 0 or linux.setuid(65534) != 0) std.process.exit(35);
        const argv: [*:null]const ?[*:0]const u8 = if (mounted) &.{ "/fixture", "src" } else &.{"/fixture"};
        const program = if (fail_start) "/missing" else "/fixture";
        if (linux.execve(program, argv, &.{}) != 0) std.process.exit(36);
        unreachable;
    }
    close(output[1]);
    close(diagnostic[1]);
    if (mounted) metrics(io, output[0], started) catch |err| {
        var failed: i32 = 0;
        _ = linux.wait4(@intCast(pid), &failed, 0, null);
        return err;
    };
    var status: i32 = 0;
    if (linux.wait4(@intCast(pid), &status, 0, null) != pid) return error.WaitFailed;
    try forward(fd, .{ .source = output[0], .stream = 'O', .id = id });
    try forward(fd, .{ .source = diagnostic[0], .stream = 'E', .id = id });
    var buffer: [32]u8 = undefined;
    const code = if (status & 127 == 0) status >> 8 else 128 + (status & 127);
    const line = try std.fmt.bufPrint(&buffer, "1 X {c} {d}\n", .{ id, code });
    if (linux.write(fd, line.ptr, line.len) != line.len) return error.Disconnected;
}

fn forward(fd: i32, options: struct { source: i32, stream: u8, id: u8 }) !void {
    var line: [32]u8 = undefined;
    line[0..6].* = .{ '1', ' ', options.stream, ' ', options.id, ' ' };
    const size = linux.read(options.source, line[6..].ptr, 24);
    if (size > 24) return error.ReadFailed;
    if (size == 0) return;
    if (linux.write(fd, &line, size + 6) != size + 6) return error.Disconnected;
}

// Only the fixed fixture emits this bounded prelude before its Docker streams.
// Read it while the child runs so the live-edit host can react to each marker.
fn metrics(io: std.Io, pipe: i32, started: std.Io.Timestamp) !void {
    const log = try std.Io.Dir.cwd().openFile(io, "/dev/kmsg", .{ .mode = .write_only });
    defer log.close(io);
    var buf: [192]u8 = undefined;
    for (0..3) |index| {
        for (&buf, 0..) |*byte, pos| {
            const size = linux.read(pipe, @ptrCast(byte), 1);
            if (size == 0) return;
            if (size != 1) return error.ReadFailed;
            if (byte.* != '\n') continue;
            const line = buf[0 .. pos + 1];
            if (index == 0) {
                if (!std.mem.eql(u8, line, "ready\n")) return error.BadPrelude;
                const ns = started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
                try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "wick startup_ns={d}\n", .{ns}));
            } else {
                if (!std.mem.startsWith(u8, line, "tree ")) return error.BadPrelude;
                const more = std.mem.eql(u8, line, "tree waiting for edit\n");
                try log.writeStreamingAll(io, line);
                if (!more) return;
            }
            break;
        } else return error.LineTooLong;
    }
}
