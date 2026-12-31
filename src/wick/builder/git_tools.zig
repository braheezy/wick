// Alpine 3.23 aarch64 main, APK v2 signed control and data gzip members.
// git-tools.lock lists each full APK SHA-256 and data offset, then selected
// regular members in archive order and their destination names. Never run
// package scripts or install archive paths, links, ownership or permissions.
const std = @import("std");
const https = @import("../transport/https.zig");
const Entry = @import("../runtime/ext4.zig").Entry;
const Io = std.Io;
const A = std.mem.Allocator;
const Str = []const u8;
const base = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/aarch64/";
const manifest = @embedFile("git-tools.lock");
const Entries = std.ArrayList(Entry);

pub fn install(a: A, io: Io, entries: *Entries, directory: ?Str) !void {
    const dir = if (directory) |path| try Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false }) else null;
    defer if (dir) |d| d.close(io);
    for ([_]Str{ "lib", "usr", "usr/bin", "usr/lib", "usr/libexec", "usr/libexec/git-core", "usr/share", "usr/share/git-core", "usr/share/git-core/templates" }) |path|
        try entries.append(a, .{ .path = path });
    try entries.append(a, .{ .path = "etc/passwd", .source = .{ .text = "root:x:0:0:root:/root:/bin/sh\n" } });
    try entries.append(a, .{ .path = "etc/group", .source = .{ .text = "root:x:0:\n" } });
    const buffer = try a.alloc(u8, 8 << 20);
    var packages = std.mem.tokenizeSequence(u8, manifest, "@ ");
    while (packages.next()) |package| {
        var lines = std.mem.tokenizeScalar(u8, package, '\n');
        var header = std.mem.tokenizeScalar(u8, lines.next().?, ' ');
        const name = header.next().?;
        const digest = header.next().?;
        const offset = try std.fmt.parseInt(usize, header.next().?, 10);
        const bytes = if (dir) |d| try read(io, d, name, buffer) else try https.get(io, try std.mem.concat(a, u8, &.{ base, name }), buffer, 60);
        try verify(bytes, digest);
        if (offset >= bytes.len) return error.InvalidGitPackage;
        try extract(a, entries, bytes[offset..], &lines);
    }
}

fn read(io: Io, dir: Io.Dir, name: Str, buffer: []u8) !Str {
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > buffer.len) return error.InvalidGitPackage;
    const data = buffer[0..stat.size];
    if (try file.readPositionalAll(io, data, 0) != data.len) return error.InvalidGitPackage;
    return data;
}

fn verify(bytes: Str, expected: Str) !void {
    // SAFETY: hash initializes every byte before comparison.
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), expected)) return error.InvalidGitPackageDigest;
}

fn extract(a: A, entries: *Entries, data: Str, lines: *std.mem.TokenIterator(u8, .scalar)) !void {
    var input = Io.Reader.fixed(data);
    const flate = std.compress.flate;
    // SAFETY: decompressor and tar iterator initialize the returned slices.
    var window: [flate.max_window_len]u8 = undefined;
    var gzip = flate.Decompress.init(&input, .gzip, &window);
    var names: [512]u8 = @splat(0);
    var links: [512]u8 = @splat(0);
    var tar = std.tar.Iterator.init(&gzip.reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    var remaining: usize = 2048;
    while (lines.next()) |line| {
        var paths = std.mem.tokenizeScalar(u8, line, ' ');
        const source = paths.next().?;
        while (remaining != 0) {
            remaining -= 1;
            const file = try tar.next() orelse return error.MissingGitTool;
            if (!std.mem.eql(u8, file.name, source)) continue;
            if (file.kind != .file or file.size == 0 or file.size > 8 << 20) return error.InvalidGitTool;
            const bytes = try a.alloc(u8, file.size);
            var writer = Io.Writer.fixed(bytes);
            try tar.streamRemaining(file, &writer);
            if (writer.end != bytes.len) return error.InvalidGitTool;
            while (paths.next()) |path| try entries.append(a, .{ .path = path, .source = .{ .program = bytes } });
            break;
        } else return error.MissingGitTool;
    }
}

test "Git packages fail closed before decoding" {
    var fields = std.mem.tokenizeScalar(u8, manifest, ' ');
    _ = fields.next();
    _ = fields.next();
    try std.testing.expectError(error.InvalidGitPackageDigest, verify("invalid", fields.next().?));
}
