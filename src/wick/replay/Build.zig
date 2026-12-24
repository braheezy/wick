// Scale fixture extension of Wick v1. Exactly one reply grants the next
// frame. '@' denotes the baseline, A..V are the 22 measured/recovery edits.
const std = @import("std");
const Build = @This();
output: bool,
stream: ?*@import("BuildStream.zig") = null,
phase: enum { hello, cancelling, killed, progress, result, exit, done } = .hello,
generation: u8 = '@',

pub fn exchange(self: *Build, line: []const u8, reply: []u8) !usize {
    if (self.stream) |s| {
        if (s.phase == .sending) return s.accept(reply);
        if (s.phase == .killed) {
            var exit = "1 X A 137".*;
            exit[4] = s.generation;
            if (!std.mem.eql(u8, line, &exit)) return error.ExpectedKill;
            s.phase = .idle;
            const retired = s.generation;
            if (self.generation <= 'T') s.begin(self.generation);
            return (try std.fmt.bufPrint(reply, "1 D {c}\n", .{retired})).len;
        }
    }
    const text: []const u8 = switch (self.phase) {
        .hello => blk: {
            if (!std.mem.eql(u8, line, "1 HELLO")) return error.ExpectedHello;
            self.phase = .cancelling;
            break :blk "1 SRC 1\n";
        },
        .cancelling => blk: {
            if (!std.mem.eql(u8, line, "1 E 1 @")) return error.ExpectedProgress;
            self.phase = .killed;
            break :blk "1 K 1\n";
        },
        .killed => blk: {
            if (!std.mem.eql(u8, line, "1 X 1 137")) return error.ExpectedKill;
            self.phase = if (self.output) .progress else .result;
            break :blk "1 SRC 2\n";
        },
        .progress, .result => {
            const progress = self.phase == .progress;
            const prefix = if (progress) "1 E 2 " else "1 O 2 ";
            if (line.len != 7 or !std.mem.startsWith(u8, line, prefix) or line[6] != self.generation)
                return error.StaleBuild;
            const size = (try std.fmt.bufPrint(reply, "1 A 2 {c}{c}\n", .{ line[2], self.generation })).len;
            if (progress) {
                self.phase = .result;
            } else if (self.generation == 'V') {
                self.phase = .exit;
            } else {
                if (self.stream) |s| {
                    if (s.phase == .result) s.phase = .sending;
                    if (self.generation == '@') s.begin('A');
                }
                self.generation += 1;
                self.phase = if (self.output) .progress else .result;
            }
            return size;
        },
        .exit => blk: {
            if (!std.mem.eql(u8, line, "1 X 2 0")) return error.ExpectedExit;
            self.phase = .done;
            break :blk "1 STOP\n";
        },
        .done => return error.ControlBusy,
    };
    if (text.len > reply.len) return error.ShortReply;
    @memcpy(reply[0..text.len], text);
    return text.len;
}

test "restart rejects old run, early result and repeated progress" {
    var build = Build{ .output = true };
    var reply: [32]u8 = undefined;
    for ([_][]const u8{ "1 HELLO", "1 E 1 @", "1 X 1 137" }) |line| _ = try build.exchange(line, &reply);
    try std.testing.expectError(error.StaleBuild, build.exchange("1 E 1 @", &reply));
    try std.testing.expectError(error.StaleBuild, build.exchange("1 O 2 @", &reply));
    _ = try build.exchange("1 E 2 @", &reply);
    try std.testing.expectError(error.StaleBuild, build.exchange("1 E 2 @", &reply));
    _ = try build.exchange("1 O 2 @", &reply);
    try std.testing.expectError(error.StaleBuild, build.exchange("1 E 2 @", &reply));
}
