const std = @import("std");
const linux = std.os.linux;

pub fn serve(fd: i32) !void {
    // The fixture has bounded single-line streams. Each reply carries the request ID.
    var frame: [32]u8 = undefined;
    for (0..3) |_| {
        const size = linux.read(fd, &frame, frame.len);
        if (size == 7 and std.mem.eql(u8, frame[0..7], "1 STOP\n")) return;
        if (size != 8 or !std.mem.eql(u8, frame[0..6], "1 RUN ")) return error.InvalidRequest;
        if (frame[7] != '\n' or !std.ascii.isDigit(frame[6])) return error.InvalidRequest;
        try run(fd, frame[6]);
    }
    return error.RunLimit;
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(31);
}

fn run(fd: i32, id: u8) !void {
    var output: [2]i32 = undefined;
    var diagnostic: [2]i32 = undefined;
    if (linux.pipe2(&output, .{}) != 0) return error.PipeFailed;
    if (linux.pipe2(&diagnostic, .{}) != 0) return error.PipeFailed;
    // Linux 6.8 arm64 clone(2), with a private address space and SIGCHLD.
    const flags = linux.CLONE.NEWPID | linux.CLONE.NEWNS | linux.CLONE.NEWUTS |
        linux.CLONE.NEWIPC | linux.CLONE.NEWNET | @as(u32, @backingInt(linux.SIG.CHLD));
    const pid = linux.syscall5(.clone, flags, 0, 0, 0, 0);
    if (pid > std.math.maxInt(i32)) return error.CloneFailed;
    if (pid == 0) {
        close(fd);
        close(output[0]);
        close(diagnostic[0]);
        close(0);
        if (linux.dup3(output[1], 1, 0) != 1) std.process.exit(32);
        if (linux.dup3(diagnostic[1], 2, 0) != 2) std.process.exit(33);
        close(output[1]);
        close(diagnostic[1]);
        if (linux.chroot("/image") != 0 or linux.chdir("/") != 0) std.process.exit(34);
        if (linux.setgid(65534) != 0 or linux.setuid(65534) != 0) std.process.exit(35);
        if (linux.execve("/fixture", &.{"/fixture"}, &.{}) != 0) std.process.exit(36);
        unreachable;
    }
    close(output[1]);
    close(diagnostic[1]);
    defer close(output[0]);
    defer close(diagnostic[0]);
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
