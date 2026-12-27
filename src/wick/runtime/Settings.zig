// Shared by the CLI and host launcher. The signed launcher only accepts
// machine shapes for which the build embedded a matching device tree.
const std = @import("std");
const Self = @This();
const eq = std.mem.eql;
const Str = []const u8;

cpus: u8 = 2,
memory_gib: u8 = 8,
root_disk_gib: u8 = 32,
volume_disk_gib: u8 = 32,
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
    if (s.root_disk_gib == 0 or s.root_disk_gib > @import("../container/launch.zig").root_disk_max_gib)
        return error.ExpectedOneTo128GiBRootDisk;
    if (s.volume_disk_gib == 0 or s.volume_disk_gib > 128) return error.ExpectedOneTo128GiBVolumeDisk;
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
        } else if (eq(u8, args[i], "--root-disk")) {
            const size = std.mem.cutSuffix(u8, raw, "G") orelse return error.ExpectedRootDiskInGiB;
            s.root_disk_gib = try std.fmt.parseInt(u8, size, 10);
        } else if (eq(u8, args[i], "--volume-disk")) {
            const size = std.mem.cutSuffix(u8, raw, "G") orelse return error.ExpectedVolumeDiskInGiB;
            s.volume_disk_gib = try std.fmt.parseInt(u8, size, 10);
        } else if (eq(u8, args[i], "--idle-seconds")) {
            s.idle_seconds = try std.fmt.parseInt(u32, raw, 10);
        } else return error.UnknownEngineOption;
    }
    try s.validate();
}

fn hasVolumeOption(args: []const [:0]const u8) bool {
    for (args) |arg| if (eq(u8, arg, "--volume-disk")) return true;
    return false;
}

pub fn configure(io: std.Io, root: Str, args: []const [:0]const u8, socket: ?Str) !void {
    const dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer dir.close(io);
    var value = try read(io, dir);
    try value.apply(args);
    if (hasVolumeOption(args)) {
        if (socket) |path| {
            var route: [64]u8 = undefined;
            const endpoint = try std.fmt.bufPrint(&route, "/wick/storage/grow/{d}", .{value.volume_disk_gib});
            var response = @import("../client.zig").Response{ .receive_timeout_s = 120 };
            _ = try response.request(path, "POST", endpoint, 200);
        } else if (dir.openFile(io, "volumes.ext4", .{ .follow_symlinks = false })) |file| {
            defer file.close(io);
            var count: [4]u8 = undefined;
            if (try file.readPositionalAll(io, &count, 1028) != count.len) return error.InvalidVolumeDisk;
            if (std.mem.readInt(u32, &count, .little) > @as(u32, value.volume_disk_gib) << 18)
                return error.VolumeDiskCannotShrink;
        } else |err| if (err != error.FileNotFound) return err;
    }
    var buf: [512]u8 = undefined;
    var output = std.Io.Writer.fixed(&buf);
    try std.json.Stringify.value(value, .{}, &output);
    try output.writeByte('\n');
    if (args.len != 0) {
        try dir.writeFile(io, .{ .sub_path = "settings.next", .data = output.buffered() });
        try dir.rename("settings.next", dir, "settings.json", io);
        try std.Io.File.stderr().writeStreamingAll(io, "Settings saved. A running engine applies volume growth immediately. Other changes apply on restart.\n");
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

test "sparse root disk capacity is independent of RAM" {
    var s = Self{};
    try s.apply(&.{ "--memory", "2G", "--root-disk", "128G" });
    try std.testing.expectEqual(128, s.root_disk_gib);
    try std.testing.expectError(error.ExpectedOneTo128GiBRootDisk, s.apply(&.{ "--root-disk", "0G" }));
    try std.testing.expectError(error.ExpectedOneTo128GiBRootDisk, s.apply(&.{ "--root-disk", "129G" }));
}

test "persistent capacity is separate from the disposable root disk" {
    const t = std.testing;
    var s = Self{};
    try s.apply(&.{ "--volume-disk", "128G" });
    try t.expectEqual(128, s.volume_disk_gib);
    try t.expectEqual(32, s.root_disk_gib);
    try t.expectError(error.ExpectedOneTo128GiBVolumeDisk, s.apply(&.{ "--volume-disk", "0G" }));
    try t.expectError(error.ExpectedOneTo128GiBVolumeDisk, s.apply(&.{ "--volume-disk", "129G" }));
}
