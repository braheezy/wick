const std = @import("std");
const Io = std.Io;

pub fn show(io: Io, path: []const u8) !void {
    const file = try Io.Dir.openFileAbsolute(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    var stdout = Io.File.stdout().writerStreaming(io, &.{});
    try lastLines(io, file, 100, &stdout.interface);
}

// Bound both passes by the original EOF. A running engine can keep writing
// while we scan, and a restart can truncate this same inode.
fn lastLines(io: Io, file: Io.File, count: u32, out: *Io.Writer) !void {
    std.debug.assert(count > 0);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.InvalidEngineLog;
    var buffer: [16 * 1024]u8 = undefined;
    var offset = stat.size;
    var remaining = count;
    scan: while (offset > 0) {
        const size = @min(offset, buffer.len);
        offset -= size;
        if (try file.readPositionalAll(io, buffer[0..size], offset) != size)
            return error.LogTruncated;
        // A terminal newline belongs to the last line, including an empty one.
        var end: usize = size;
        if (offset + size == stat.size and buffer[size - 1] == '\n') end -= 1;
        while (std.mem.lastIndexOfScalar(u8, buffer[0..end], '\n')) |index| {
            remaining -= 1;
            if (remaining == 0) {
                offset += index + 1;
                break :scan;
            }
            end = index;
        }
    }
    while (offset < stat.size) {
        const size = @min(stat.size - offset, buffer.len);
        if (try file.readPositionalAll(io, buffer[0..size], offset) != size)
            return error.LogTruncated;
        try out.writeAll(buffer[0..size]);
        offset += size;
    }
}

test "partial, blank and binary lines across reverse read boundaries" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const long = &@as([16 * 1024 - 1]u8, @splat('x'));
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "", .expected = "" },
        .{ .input = "\n", .expected = "\n" },
        .{ .input = "a\nb\n", .expected = "a\nb\n" },
        .{ .input = "a\nb\n\n", .expected = "b\n\n" },
        .{ .input = "a\nb\r\nc\x00", .expected = "b\r\nc\x00" },
        .{ .input = "a\nb\n" ++ long ++ "\n", .expected = "b\n" ++ long ++ "\n" },
        .{ .input = "a\n" ++ long ++ long ++ "\nc", .expected = long ++ long ++ "\nc" },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = case.input });
        const file = try tmp.dir.openFile(io, "log", .{});
        defer file.close(io);
        var output = Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        try lastLines(io, file, 2, &output.writer);
        try std.testing.expectEqualStrings(case.expected, output.written());
    }
}
