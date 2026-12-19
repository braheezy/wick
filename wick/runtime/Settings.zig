// Shared by the CLI and host launcher. The signed launcher only accepts
// machine shapes for which the build embedded a matching device tree.
const std = @import("std");
const Self = @This();
const eq = std.mem.eql;
const Str = []const u8;

cpus: u8 = 2,
memory_gib: u8 = 8,
idle_seconds: u32 = 600,

pub fn read(io: std.Io, dir: std.Io.Dir) !Self {
    var buf: [512]u8 = undefined;
    const text = dir.readFile(io, "settings.json", &buf) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    const parsed = try std.json.parseFromSlice(Self, std.heap.page_allocator, text, .{});
    defer parsed.deinit();
    try parsed.value.validate();
    return parsed.value;
}

fn validate(s: Self) !void {
    if (s.cpus < 1 or s.cpus > 4) return error.ExpectedOneToFourCpus;
    if (s.memory_gib != 2 and s.memory_gib != 4 and s.memory_gib != 8) return error.ExpectedTwoFourOrEightGiB;
    if (s.idle_seconds > 86400) return error.IdleTimeoutTooLarge;
}

fn apply(s: *Self, args: []const [:0]const u8) !void {
    if (args.len % 2 != 0) return error.MissingOptionValue;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const raw = args[i + 1];
        if (eq(u8, args[i], "--cpus")) {
            s.cpus = try std.fmt.parseInt(u8, raw, 10);
        } else if (eq(u8, args[i], "--memory")) {
            const size = std.mem.cutSuffix(u8, raw, "G") orelse return error.ExpectedMemoryInGiB;
            s.memory_gib = try std.fmt.parseInt(u8, size, 10);
        } else if (eq(u8, args[i], "--idle-seconds")) {
            s.idle_seconds = try std.fmt.parseInt(u32, raw, 10);
        } else return error.UnknownEngineOption;
    }
    try s.validate();
}

pub fn configure(io: std.Io, root: Str, args: []const [:0]const u8) !void {
    const dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer dir.close(io);
    var value = try read(io, dir);
    try value.apply(args);
    var buf: [512]u8 = undefined;
    var output = std.Io.Writer.fixed(&buf);
    try std.json.Stringify.value(value, .{}, &output);
    try output.writeByte('\n');
    if (args.len != 0) {
        try dir.writeFile(io, .{ .sub_path = "settings.next", .data = output.buffered() });
        try dir.rename("settings.next", dir, "settings.json", io);
        try std.Io.File.stderr().writeStreamingAll(io, "Settings saved for the next engine start.\n");
    }
    try std.Io.File.stdout().writeStreamingAll(io, output.buffered());
}

test "bounded machine settings" {
    var settings = Self{};
    try settings.apply(&.{ "--cpus", "4", "--memory", "4G", "--idle-seconds", "0" });
    try std.testing.expectEqual(4, settings.cpus);
    try std.testing.expectEqual(4, settings.memory_gib);
    try std.testing.expectEqual(0, settings.idle_seconds);
    try std.testing.expectError(error.ExpectedTwoFourOrEightGiB, settings.apply(&.{ "--memory", "3G" }));
    try std.testing.expectError(error.ExpectedOneToFourCpus, settings.apply(&.{ "--cpus", "0" }));
}
