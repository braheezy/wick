// moby/buildkit v0.26.2 Linux ARM64 release. Verify before decompressing.
// Publish only complete files using same-volume links without replacement.
const std = @import("std");
const u = @import("../runtime/util.zig");
const c = @import("c");
const Str = u.Str;
const A = u.A;
const Options = @This();
const digest = "9911bf7081398155ca67edbf9620702b815ba9d8b8c58b4f860f5ed01602bb6d";
const emulator = "bin/buildkit-qemu-x86_64";
const limit = 128 * 1024 * 1024;
archive: ?Str = null,
mkfs: Str = @import("../runtime/disk.zig").mkfs,
gib: u8 = 16,
emulator_only: bool = false,

pub fn cli(a: A, env: std.process.Environ, args: []const [:0]const u8) !void {
    if (args.len == 0) return error.ExpectedDisk;
    var options = Options{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const key = args[i];
        if (u.eq(u8, key, "--emulator-only")) {
            options.emulator_only = true;
            continue;
        }
        i += 1;
        if (i == args.len) return error.MissingValue;
        if (u.eq(u8, key, "--archive")) options.archive = args[i] else if (u.eq(u8, key, "--mkfs")) options.mkfs = args[i] else if (u.eq(u8, key, "--gib")) options.gib = try std.fmt.parseInt(u8, args[i], 10) else return error.InvalidOption;
    }
    var threaded = std.Io.Threaded.init(a, .{ .environ = env });
    defer threaded.deinit();
    try options.create(a, threaded.io(), args[0]);
}

fn unpack(io: std.Io, root: std.Io.Dir, bytes: Str, only: bool) !void {
    if (!u.eq(u8, &u.hash(bytes), digest)) return error.InvalidBuildKitDigest;
    var compressed = std.Io.Reader.fixed(bytes);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gzip = std.compress.flate.Decompress.init(&compressed, .gzip, &window);
    var names: [1024]u8 = undefined;
    var links: [1024]u8 = undefined;
    var it = std.tar.Iterator.init(&gzip.reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    var count: usize = 0;
    for (0..128) |_| {
        const entry = try it.next() orelse break;
        if (!u.eq(u8, entry.name, emulator) and (only or (!u.eq(u8, entry.name, "bin/buildkitd") and !u.eq(u8, entry.name, "bin/buildkit-runc")))) continue;
        if (entry.kind != .file or entry.size == 0 or entry.size > limit) return error.InvalidBuildKitBinary;
        const file = try root.createFile(io, entry.name, .{ .exclusive = true, .permissions = .fromMode(0o755) });
        defer file.close(io);
        var buf: [32768]u8 = undefined;
        var w = file.writer(io, &buf);
        try it.streamRemaining(entry, &w.interface);
        try w.interface.flush();
        count += 1;
    }
    if (count != @as(usize, if (only) 1 else 3)) return error.MissingBuildKitTool;
}

pub fn create(opts: Options, a: A, io: std.Io, disk: [:0]const u8) !void {
    if (!std.fs.path.isAbsolute(disk) or opts.gib == 0 or opts.gib > 128) return error.InvalidDisk;
    const base = std.fs.path.dirname(disk) orelse return error.InvalidDisk;
    _ = try u.cwd.createDirPathStatus(io, base, .fromMode(0o700));
    try @import("../runtime/local.zig").privateDir(try std.fmt.allocPrintSentinel(a, "{s}", .{base}, 0));
    if (!opts.emulator_only and c.access(disk.ptr, c.F_OK) == 0) return error.DiskAlreadyExists;
    const tmp = try u.dir(a, base);
    defer u.removeTemp(io, tmp);
    const archive = opts.archive orelse blk: {
        const path = try u.fmt(a, "{s}/release.tgz", .{tmp});
        try @import("download.zig").fetch(io, path);
        break :blk path;
    };
    const path = try u.fmt(a, "{s}/root", .{tmp});
    const root = try u.cwd.createDirPathOpen(io, path, .{});
    defer root.close(io);
    for ([_]Str{ "etc/ssl/certs", "sys", "proc", "dev", "var/lib", "run", "tmp", "root", "bin" }) |sub| try root.createDirPath(io, sub);
    const bytes = try u.read(std.heap.page_allocator, io, archive, limit);
    defer std.heap.page_allocator.free(bytes);
    try unpack(io, root, bytes, opts.emulator_only);
    const emu = try std.fmt.allocPrintSentinel(a, "{s}/" ++ emulator, .{path}, 0);
    const sibling = try std.fmt.allocPrintSentinel(a, "{s}.qemu-x86_64", .{disk}, 0);
    if (c.link(emu.ptr, sibling.ptr) != 0 and std.c._errno().* != c.EEXIST) return error.PublishEmulator;
    if (opts.emulator_only) return;
    try root.deleteFile(io, emulator);
    try root.writeFile(io, .{ .sub_path = "etc/ssl/certs/ca-certificates.crt", .data = try u.read(a, io, "/etc/ssl/cert.pem", 4 << 20) });
    try root.writeFile(io, .{ .sub_path = "etc/resolv.conf", .data = "nameserver 10.73.0.3\n" });
    try root.writeFile(io, .{ .sub_path = "etc/hosts", .data = "127.0.0.1 localhost\n" });
    const target = try std.fmt.allocPrintSentinel(a, "{s}/disk", .{tmp}, 0);
    (try u.cwd.createFile(io, target, .{ .exclusive = true, .permissions = .fromMode(0o600) })).close(io);
    try u.run(io, &.{ opts.mkfs, "-q", "-t", "ext4", "-b", "4096", "-m", "0", "-d", path, "-F", target, try u.fmt(a, "{d}G", .{opts.gib}) }, null);
    if (c.link(target.ptr, disk.ptr) != 0) return error.PublishBuilderDisk;
}
