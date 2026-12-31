// moby/buildkit v0.26.2 Linux ARM64 release asset and SHA-256.
// Only verified bytes can reach the gzip and tar decoders.
const std = @import("std");
const https = @import("../transport/https.zig");
const disk_image = @import("../runtime/disk.zig");
const Io = std.Io;
const Str = []const u8;
const eql = std.mem.eql;
const url = "https://github.com/moby/buildkit/releases/download/v0.26.2/" ++
    "buildkit-v0.26.2.linux-arm64.tar.gz";
const digest = "9911bf7081398155ca67edbf9620702b815ba9d8b8c58b4f860f5ed01602bb6d";
const limit_bytes = 128 * 1024 * 1024;
const emulator = "bin/buildkit-qemu-x86_64";
const tools = [_]Str{ emulator, "bin/buildkitd", "bin/buildkit-runc" };

const Options = struct {
    disk: Str,
    archive: ?Str = null,
    gib: u8 = 16,
    git: bool = false,
    git_packages: ?Str = null,
    add_amd64_emulator: bool = false,

    fn parse(args: []const Str) !Options {
        if (args.len == 0 or !std.fs.path.isAbsolute(args[0])) return error.AbsoluteDiskRequired;
        var options = Options{ .disk = args[0] };
        var size_given = false;
        var index: usize = 1;
        while (index < args.len) : (index += 1) {
            const flag = args[index];
            if (eql(u8, flag, "--with-git")) {
                options.git = true;
                continue;
            }
            if (eql(u8, flag, "--add-amd64-emulator")) {
                options.add_amd64_emulator = true;
                continue;
            }
            index += 1;
            if (index == args.len) return error.MissingValue;
            const value = args[index];
            if (eql(u8, flag, "--archive")) {
                options.archive = value;
            } else if (eql(u8, flag, "--git-packages")) {
                options.git = true;
                options.git_packages = value;
            } else if (eql(u8, flag, "--gib")) {
                size_given = true;
                options.gib = try std.fmt.parseInt(u8, value, 10);
                if (options.gib == 0 or options.gib > 128) return error.InvalidDiskSize;
            } else return error.InvalidArgument;
        }
        if ((size_given or options.git) and options.add_amd64_emulator) return error.InvalidArgument;
        return options;
    }
};

pub fn run(io: Io, args: []const Str) !void {
    const options = try Options.parse(args);
    const disk = std.fs.path.basename(options.disk);
    const parent = std.fs.path.dirname(options.disk) orelse return error.InvalidDiskPath;
    const state = try Io.Dir.cwd().createDirPathOpen(io, parent, .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .follow_symlinks = false },
    });
    defer state.close(io);
    try requirePrivate(state.handle);
    if (options.add_amd64_emulator) {
        const info = try state.statFile(io, disk, .{ .follow_symlinks = false });
        if (info.kind != .file) return error.InvalidDiskPath;
    } else {
        if (state.statFile(io, disk, .{ .follow_symlinks = false })) |_| {
            return error.PathAlreadyExists;
        } else |err| if (err != error.FileNotFound) return err;
    }

    // Stage both outputs on the target filesystem. Publish the disk last,
    // without replacing an existing disk even if another launcher won a race.
    var random: [16]u8 = undefined;
    io.random(&random);
    const name = ".provision-" ++ std.fmt.bytesToHex(random, .lower);
    try state.createDir(io, name, .fromMode(0o700));
    defer state.deleteTree(io, name) catch |err| {
        std.log.warn("Builder staging cleanup failed ({t})", .{err});
    };
    const work = try state.openDir(io, name, .{ .follow_symlinks = false });
    defer work.close(io);
    try work.createDirPath(io, "root/bin");
    const root = try work.openDir(io, "root", .{});
    defer root.close(io);
    try installTools(io, root, options);

    var path: [std.fs.max_path_bytes]u8 = undefined;
    const helper = try std.fmt.bufPrint(&path, "{s}.qemu-x86_64", .{disk});
    try root.rename(emulator, work, "emulator", io);
    if (!options.add_amd64_emulator) try formatDisk(io, work, root, options);
    work.renamePreserve("emulator", state, helper, io) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
    if (!options.add_amd64_emulator) try work.renamePreserve("disk", state, disk, io);
}

pub fn requirePrivate(fd: i32) !void {
    // SAFETY: macOS fstat initializes the owner and mode on success.
    var stat: std.c.Stat = undefined;
    if (std.c.fstat(fd, &stat) != 0) return error.StatFailed;
    if (stat.uid != std.c.getuid() or stat.mode & 0o077 != 0) return error.PrivateStateRequired;
}

fn installTools(io: Io, root: Io.Dir, options: Options) !void {
    // Keep one bounded snapshot so a local archive cannot change after hashing.
    const buffer = try std.heap.page_allocator.alloc(u8, limit_bytes);
    defer std.heap.page_allocator.free(buffer);
    const bytes = if (options.archive) |path| blk: {
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size > buffer.len) return error.InvalidReleaseSize;
        if (try file.readPositionalAll(io, buffer[0..stat.size], 0) != stat.size)
            return error.TruncatedRelease;
        break :blk buffer[0..stat.size];
    } else try https.get(io, url, buffer, 300);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    if (!eql(u8, &std.fmt.bytesToHex(hash, .lower), digest)) return error.InvalidReleaseDigest;

    var input = Io.Reader.fixed(bytes);
    const flate = std.compress.flate;
    var window: [flate.max_window_len]u8 = undefined;
    var gzip = flate.Decompress.init(&input, .gzip, &window);
    try extract(io, root, &gzip.reader, if (options.add_amd64_emulator) tools[0..1] else &tools);
}

fn extract(io: Io, root: Io.Dir, input: *Io.Reader, selected: []const Str) !void {
    var names: [256]u8 = undefined;
    var links: [256]u8 = undefined;
    var tar = std.tar.Iterator.init(input, .{
        .file_name_buffer = &names,
        .link_name_buffer = &links,
    });
    var missing = selected.len;
    var buffer: [64 * 1024]u8 = undefined;
    for (0..64) |_| {
        const entry = try tar.next() orelse return error.MissingBuildKitTool;
        for (selected) |tool| {
            if (!eql(u8, tool, entry.name)) continue;
            if (entry.kind != .file or entry.size == 0 or entry.size > limit_bytes)
                return error.InvalidBuildKitTool;
            const file = try root.createFile(io, tool, .{ .exclusive = true });
            defer file.close(io);
            var output = file.writer(io, &buffer);
            try tar.streamRemaining(entry, &output.interface);
            try output.interface.flush();
            try file.setPermissions(io, .fromMode(0o755));
            missing -= 1;
            if (missing == 0) return;
            break;
        }
    }
    return error.TooManyReleaseEntries;
}

fn formatDisk(io: Io, work: Io.Dir, root: Io.Dir, options: Options) !void {
    const daemon = try root.openFile(io, tools[1], .{ .follow_symlinks = false });
    defer daemon.close(io);
    const runtime = try root.openFile(io, tools[2], .{ .follow_symlinks = false });
    defer runtime.close(io);
    const certificates = try Io.Dir.openFileAbsolute(io, "/etc/ssl/cert.pem", .{});
    defer certificates.close(io);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: std.ArrayList(@import("../runtime/ext4.zig").Entry) = .empty;
    try entries.appendSlice(a, &.{
        .{ .path = "bin" },
        .{ .path = tools[1], .source = .{ .executable = daemon } },
        .{ .path = tools[2], .source = .{ .executable = runtime } },
        .{ .path = "etc" },
        .{ .path = "etc/ssl" },
        .{ .path = "etc/ssl/certs" },
        .{ .path = "etc/ssl/certs/ca-certificates.crt", .source = .{ .file = certificates } },
        .{ .path = "etc/resolv.conf", .source = .{ .text = "nameserver 10.73.0.3\n" } },
        .{ .path = "etc/hosts", .source = .{ .text = "127.0.0.1 localhost\n" } },
        .{ .path = "sys" },
        .{ .path = "proc" },
        .{ .path = "dev" },
        .{ .path = "var" },
        .{ .path = "var/lib" },
        .{ .path = "run" },
        .{ .path = "tmp" },
        .{ .path = "root" },
    });
    if (options.git) try @import("git_tools.zig").install(a, io, &entries, options.git_packages);
    try disk_image.create(io, work, "disk", .{
        .size_mib = @as(u32, options.gib) * 1024,
        .entries = entries.items,
    });
}

test "reject invalid disk sizes and paths before touching the filesystem" {
    const expectError = std.testing.expectError;
    try expectError(error.AbsoluteDiskRequired, Options.parse(&.{"relative"}));
    try expectError(error.InvalidDiskSize, Options.parse(&.{ "/disk", "--gib", "0" }));
    try expectError(error.InvalidDiskSize, Options.parse(&.{ "/disk", "--gib", "129" }));
    try expectError(error.MissingValue, Options.parse(&.{ "/disk", "--archive" }));
    try expectError(error.InvalidArgument, Options.parse(&.{ "/disk", "--gib", "128", "--add-amd64-emulator" }));
    try expectError(error.InvalidArgument, Options.parse(&.{ "/disk", "--with-git", "--add-amd64-emulator" }));
    try expectError(error.MissingValue, Options.parse(&.{ "/disk", "--git-packages" }));
    const offline = try Options.parse(&.{ "/disk", "--git-packages", "/packages" });
    try std.testing.expect(offline.git);
    try std.testing.expectEqualStrings("/packages", offline.git_packages.?);
    const options = try Options.parse(&.{ "/disk", "--add-amd64-emulator" });
    try std.testing.expect(options.add_amd64_emulator);
}

test "bad archives leave no staged files and existing disks survive" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    try tmp.dir.createDir(io, "state", .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = "bad", .data = "invalid" });
    const archive = try tmp.dir.realPathFileAlloc(io, "bad", allocator);
    defer allocator.free(archive);
    const state = try tmp.dir.realPathFileAlloc(io, "state", allocator);
    defer allocator.free(state);
    const disk = try allocator.print("{s}/disk", .{state});
    defer allocator.free(disk);
    const args = [_]Str{ disk, "--archive", archive };
    const add = args ++ [_]Str{"--add-amd64-emulator"};
    try std.testing.expectError(error.FileNotFound, run(io, &add));
    try std.testing.expectError(error.InvalidReleaseDigest, run(io, &args));
    const dir = try tmp.dir.openDir(io, "state", .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    try std.testing.expect(try entries.next(io) == null);
    try dir.writeFile(io, .{ .sub_path = "disk", .data = "keep" });
    try std.testing.expectError(error.PathAlreadyExists, run(io, &args));
    try std.testing.expectError(error.InvalidReleaseDigest, run(io, &add));
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("keep", try dir.readFile(io, "disk", &buffer));
}

test "extract only the requested regular files from a release" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "bin", .fromMode(0o700));
    var buffer: [4096]u8 = undefined;
    var output = Io.Writer.fixed(&buffer);
    var tar = std.tar.Writer{ .underlying_writer = &output };
    try tar.writeFileBytes(tools[1], "daemon", .{});
    try tar.writeFileBytes(emulator, "qemu", .{});
    try tar.writeLink(tools[2], "target", .{});
    try tar.finishPedantically();
    var input = Io.Reader.fixed(output.buffered());
    try extract(io, tmp.dir, &input, tools[0..1]);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqualStrings("qemu", try tmp.dir.readFile(io, emulator, &bytes));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, tools[1], .{}));
    input = .fixed(output.buffered());
    const link = extract(io, tmp.dir, &input, tools[2..]);
    try std.testing.expectError(error.InvalidBuildKitTool, link);
}
