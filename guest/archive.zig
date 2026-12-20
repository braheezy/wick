pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2 and args.len != 3) return error.ExpectedInitPath;
    const binary = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        args[1],
        allocator,
        .limited(2 * 1024 * 1024),
    );

    const stdout = std.Io.File.stdout();
    var buffer: [4096]u8 = undefined;
    var writer = stdout.writer(init.io, &buffer);
    const output = &writer.interface;
    try entry(output, .{ .inode = 6, .name = "mnt", .mode = 0o040755 });
    try entry(output, .{ .inode = 1, .name = "dev", .mode = 0o040755 });
    try entry(output, .{
        .inode = 2,
        .name = "dev/console",
        .mode = 0o020600,
        .major = 5,
        .minor = 1,
    });
    try entry(output, .{ .inode = 3, .name = "init", .mode = 0o100755, .data = binary });
    if (args.len == 3) {
        const fixture = try std.Io.Dir.cwd().readFileAlloc(
            init.io,
            args[2],
            allocator,
            .limited(1024 * 1024),
        );
        try entry(output, .{ .inode = 4, .name = "image", .mode = 0o040755 });
        try entry(output, .{ .inode = 8, .name = "image/cache", .mode = 0o040755 });
        try entry(output, .{
            .inode = 7,
            .name = "image/src",
            .mode = 0o040755,
        });
        try entry(output, .{
            .inode = 5,
            .name = "image/fixture",
            .mode = 0o100755,
            .data = fixture,
        });
    }
    try entry(output, .{ .inode = 0, .name = "TRAILER!!!", .mode = 0 });
    try output.flush();
}

pub const Entry = struct {
    inode: u32,
    name: []const u8,
    mode: u32,
    data: []const u8 = "",
    major: u32 = 0,
    minor: u32 = 0,
};

pub fn entry(writer: *std.Io.Writer, file: Entry) !void {
    try header(writer, file, @intCast(file.data.len));
    try writer.writeAll(file.data);
    try padding(writer, file.data.len);
}

// Reserve a payload in a fixed output buffer for direct positional I/O.
// Fill the returned slice before writing the next entry.
pub fn reserve(writer: *std.Io.Writer, file: Entry, size: u32) ![]u8 {
    std.debug.assert(file.data.len == 0);
    try header(writer, file, size);
    const bytes = try writer.writableSlice(size);
    try padding(writer, size);
    return bytes;
}

fn header(writer: *std.Io.Writer, file: Entry, size: u32) !void {
    // Linux Documentation/driver-api/early-userspace/buffer-format.rst defines newc.
    const fields = [_]u32{
        file.inode,
        file.mode,
        0, // UID.
        0, // GID.
        1, // Link count.
        0, // Modification time.
        size,
        0, // Device major.
        0, // Device minor.
        file.major,
        file.minor,
        @intCast(file.name.len + 1),
        0, // Checksum is unused in newc.
    };
    try writer.writeAll("070701");
    for (fields) |field| try writer.print("{x:0>8}", .{field});
    try writer.writeAll(file.name);
    try writer.writeByte(0);
    try padding(writer, 110 + file.name.len + 1);
}

fn padding(writer: *std.Io.Writer, size_bytes: usize) !void {
    const zeros = [_]u8{ 0, 0, 0 };
    try writer.writeAll(zeros[0 .. (4 - size_bytes % 4) % 4]);
}

const std = @import("std");
