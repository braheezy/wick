// Fixture-only format v1. Source digest, output digest, then 65,536
// little-endian u32 multiples of the source constant. No cached code executes.
const std = @import("std");
const linux = std.os.linux;
const Hash = std.crypto.hash.Blake3;
const Digest = [32]u8;
const artifact_bytes = 64 + 65536 * 4;
const Artifact = [artifact_bytes]u8;
const cwd = linux.AT.FDCWD;

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(121);
}

fn open(path: [*:0]const u8, flags: linux.O) !i32 {
    const raw = linux.openat(cwd, path, flags, 0o600);
    return switch (linux.errno(raw)) {
        .SUCCESS => @intCast(raw),
        .NOENT => error.Missing,
        .NOSPC => error.Full,
        .EXIST => error.Exists,
        else => error.Open,
    };
}

const Source = struct { digest: Digest, value: u32 };

fn source() !Source {
    const fd = try open("/src/pkg0/mod0.zig", .{ .NOFOLLOW = true });
    defer close(fd);
    var buf: [64]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (n >= buf.len) return error.BadSource;
    return parse(buf[0..n]);
}

fn parse(text: []const u8) !Source {
    const prefix = "pub const value: u32 = ";
    if (text.len <= prefix.len + 2 or !std.mem.startsWith(u8, text, prefix) or
        !std.mem.endsWith(u8, text, ";\n")) return error.BadSource;
    const digits = text[prefix.len .. text.len - 2];
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.BadSource;
    var digest: Digest = undefined;
    Hash.hash(text, &digest, .{});
    return .{ .digest = digest, .value = try std.fmt.parseInt(u32, digits, 10) };
}

fn load(bytes: *Artifact) !bool {
    const fd = open("/cache/table.v1", .{ .NOFOLLOW = true, .NONBLOCK = true }) catch |err| {
        if (err == error.Missing) return false;
        return err;
    };
    defer close(fd);
    if (linux.read(fd, bytes, bytes.len) != bytes.len) return error.ShortArtifact;
    var extra: [1]u8 = undefined;
    if (linux.read(fd, &extra, 1) != 0) return error.LongArtifact;
    try verify(bytes);
    return true;
}

fn verify(bytes: *const Artifact) !void {
    var digest: Digest = undefined;
    Hash.hash(bytes[64..], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[32..64])) return error.CorruptArtifact;
}

fn generate(bytes: *Artifact, input: Source) void {
    bytes[0..32].* = input.digest;
    for (0..65536) |index| {
        std.mem.writeInt(u32, bytes[64 + index * 4 ..][0..4], input.value *% @as(u32, @intCast(index)), .little);
    }
    Hash.hash(bytes[64..], bytes[32..64], .{});
}

const tmp = "/cache/table.tmp";

fn stage() !i32 {
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true };
    return open(tmp, flags) catch |err| {
        // Only one writer owns this volume. SIGKILL skips errdefer.
        // unlinkat removes the stale name without following symlinks.
        if (err != error.Exists) return err;
        if (linux.unlinkat(cwd, tmp, 0) != 0) return error.RemoveStaging;
        return open(tmp, flags);
    };
}

// Fault fixture. Leave a partial replacement beside the valid artifact
// while the cache-only producer stalls on its first output window.
pub fn interruptReplacement() !void {
    const fd = try stage();
    defer close(fd);
    if (linux.write(fd, "partial", 7) != 7) return error.Write;
}

// Linux 6.8 fsync(2), renameat(2). A failed staging write leaves the old
// generation in place. Flush the new file before publishing its directory entry.
fn publish(io: std.Io, bytes: *const Artifact) !u64 {
    const dir = try open("/cache", .{ .DIRECTORY = true });
    defer close(dir);
    const fd = try stage();
    defer close(fd);
    errdefer _ = linux.unlinkat(cwd, tmp, 0);
    const rc = linux.fallocate(fd, 0, 0, bytes.len);
    if (linux.errno(rc) == .NOSPC) return error.Full;
    if (rc != 0 or linux.write(fd, bytes, bytes.len) != bytes.len) return error.Write;
    const started = std.Io.Clock.awake.now(io);
    if (linux.fsync(fd) != 0) return error.FlushFile;
    if (linux.renameat(cwd, tmp, cwd, "/cache/table.v1") != 0) return error.Publish;
    if (linux.fsync(dir) != 0) return error.FlushDirectory;
    return @intCast(started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
}

fn checkFull(io: std.Io, bytes: *Artifact) !void {
    const path = "/cache/fill";
    const fd = try open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true });
    defer close(fd);
    defer _ = linux.unlinkat(cwd, path, 0);
    const chunk = 128 * 1024;
    for (0..128) |i| {
        const rc = linux.fallocate(fd, 0, @intCast(i * chunk), chunk);
        if (linux.errno(rc) == .NOSPC) break;
        if (rc != 0) return error.Fallocate;
    } else return error.DiskNotFull;
    const old = bytes[0..64].*;
    bytes[0] ^= 1;
    if (publish(io, bytes)) |_| return error.UnexpectedWrite else |err| {
        if (err != error.Full) return err;
    }
    if (!try load(bytes) or !std.mem.eql(u8, &old, bytes[0..64])) return error.LostArtifact;
}

pub fn run(io: std.Io, mode: @import("transport/protocol.zig").Mode) ![]const u8 {
    const out = std.Io.File.stdout();
    if (mode == .EDT) {
        const before = try source();
        try out.writeStreamingAll(io, "tree waiting for cache edit\n");
        for (0..5000) |_| {
            if (!std.mem.eql(u8, &before.digest, &(try source()).digest)) break;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        } else return error.EditTimeout;
    }
    const start = std.Io.Clock.awake.now(io);
    const input = try source();
    var bytes: Artifact = undefined;
    const exists = try load(&bytes);
    const hit = exists and std.mem.eql(u8, bytes[0..32], &input.digest);
    const full = mode == .FUL;
    var flush_ns: u64 = 0;
    if (full) {
        if (!hit) return error.ExpectedHit;
        try checkFull(io, &bytes);
    } else if (!hit) {
        generate(&bytes, input);
        flush_ns = try publish(io, &bytes);
    }
    const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    const result = if (full) "cache full\n" else if (hit) "cache hit\n" else if (exists) "cache changed\n" else "cache cold\n";
    var buf: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "tree {s} total_ns={d} flush_ns={d}\n", .{ result[0 .. result.len - 1], elapsed, flush_ns });
    try out.writeStreamingAll(io, line);
    return result;
}

test "fixture rejects incomplete declarations and integer overflow" {
    for ([_][]const u8{ "", "pub const value: u32 = ;\n", "pub const value: u32 = -1;\n", "pub const value: u32 = 3" }) |bad| {
        try std.testing.expectError(error.BadSource, parse(bad));
    }
    try std.testing.expectError(error.Overflow, parse("pub const value: u32 = 4294967296;\n"));
}

test "source replacement changes the cache key and damaged output fails verification" {
    const original = try parse("pub const value: u32 = 3;\n");
    const replacement = try parse("pub const value: u32 = 7;\n");
    const bytes = try std.testing.allocator.create(Artifact);
    defer std.testing.allocator.destroy(bytes);
    generate(bytes, original);
    try verify(bytes);
    try std.testing.expectEqualSlices(u8, &original.digest, bytes[0..32]);
    try std.testing.expect(!std.mem.eql(u8, &replacement.digest, bytes[0..32]));
    try std.testing.expectEqualSlices(u8, &.{ 6, 0, 0, 0 }, bytes[72..76]);
    bytes[75] ^= 1;
    try std.testing.expectError(error.CorruptArtifact, verify(bytes));
    generate(bytes, replacement);
    try std.testing.expectEqualSlices(u8, &.{ 14, 0, 0, 0 }, bytes[72..76]);
}

// Replay durable compiler cache writes even on a warm guest. Each pass
// reopens the source and verifies the artifact before replacing it.
pub fn refresh(io: std.Io, replace: bool) !bool {
    const input = try source();
    var bytes: Artifact = undefined;
    const hit = try load(&bytes);
    if (hit and !std.mem.eql(u8, bytes[0..32], &input.digest)) return error.WrongSource;
    if (!hit or replace) {
        generate(&bytes, input);
        _ = try publish(io, &bytes);
    }
    return hit;
}

// Reopen the published artifact independently of the builder's source read.
pub fn checkValue(value: u32) !void {
    var buf: [64]u8 = undefined;
    const expected = try parse(try std.fmt.bufPrint(&buf, "pub const value: u32 = {d};\n", .{value}));
    var bytes: Artifact = undefined;
    if (!try load(&bytes)) return error.Missing;
    if (!std.mem.eql(u8, bytes[0..32], &expected.digest)) return error.WrongSource;
    for (0..65536) |index| {
        const actual = std.mem.readInt(u32, bytes[64 + index * 4 ..][0..4], .little);
        if (actual != value *% @as(u32, @intCast(index))) return error.WrongOutput;
    }
}
