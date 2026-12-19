// Wick launch v1: one atomic file per occupied slot in the private stage.
// Magic and bounded JSON settings. A prepared launch references a separate
// pool layer archive. Other launches inline one tar per layer. Each
// variable record is prefixed by a little-endian u32 length.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
pub const magic = "WICKIMG1";
pub const archive = "wick-base";
pub const archives = @import("slots.zig").paths(archive, false, "");
pub const Base = struct {
    index: u8 = 0,
    manifest: Str,
    overlay: bool = true,
    diff_ids: []const Str,
};
pub const path = "launch";
pub const paths = @import("slots.zig").paths(path, false, "");
pub const settings_max = 16384;
pub const Budget = struct {
    layer: usize,
    archive: usize,

    // Leave space for concurrent extraction, private roots and guest RAM.
    pub fn forSession(ram_mib: usize, count: u16) Budget {
        std.debug.assert(count > 0 and count <= @import("slots.zig").max);
        return forGuest(ram_mib >= 8192 and count <= 8);
    }

    pub fn forGuest(large: bool) Budget {
        const mib = 1024 * 1024;
        if (large) return .{ .layer = 320 * mib, .archive = 352 * mib };
        return .{ .layer = 32 * mib, .archive = 64 * mib };
    }
};
pub const Limits = @import("Limits.zig");
pub const Settings = struct {
    read_only_root: bool = false,
    private_tmp: bool = false,
    base: ?Base = null,
    service_name: Str = "",
    limits: Limits = .{},
    argv: []const Str,
    env: []const Str,
    cwd: Str,
    layers: usize,
    volume: ?@import("mount.zig").Named = null,
};
pub const Defaults = struct {
    Entrypoint: ?[]const Str = null,
    Cmd: ?[]const Str = null,
    Env: ?[]const Str = null,
    WorkingDir: Str = "",
    User: Str = "",
};

pub const Overrides = struct {
    read_only_root: bool = false,
    private_tmp: bool = false,
    cmd: []const Str,
    env: []const Str = &.{},
    entrypoint: ?[]const Str = null,
    clear_cmd: bool = false,
};

pub const Builder = struct {
    overrides: Overrides = .{ .cmd = &.{} },
    base: ?Base = null,
    archive_only: bool = false,
    service_name: Str = "",
    cwd: Str = "",
    limits: Limits = .{},
    io: Io,
    file: Io.File,
    volume: ?@import("mount.zig").Named = null,
    remaining: usize = Budget.forGuest(false).archive,
    layer_max: usize = Budget.forGuest(false).layer,

    fn record(self: *Builder, data: Str) !void {
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, @intCast(data.len), .little);
        try self.file.writeStreamingAll(self.io, &size);
        try self.file.writeStreamingAll(self.io, data);
    }

    pub fn start(self: *Builder, defaults: Defaults, layers: usize) !void {
        const override = self.overrides;
        const entry = override.entrypoint orelse defaults.Entrypoint orelse &.{};
        const args = if (override.clear_cmd or override.entrypoint != null or override.cmd.len > 0)
            override.cmd
        else
            defaults.Cmd orelse &.{};
        var env_storage: [64]Str = undefined;
        const env = try mergeEnv(&env_storage, defaults.Env orelse &.{}, override.env);
        for (entry) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArguments;
        for (args) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArguments;
        if (defaults.User.len != 0) return error.UnsupportedUser;
        var argv: [32]Str = undefined;
        const count = entry.len + args.len;
        if (count == 0 or count > argv.len or env.len > 64) return error.InvalidArguments;
        @memcpy(argv[0..entry.len], entry);
        @memcpy(argv[entry.len..count], args);
        const cwd = if (self.cwd.len > 0) self.cwd else defaults.WorkingDir;
        const settings = Settings{
            .read_only_root = override.read_only_root,
            .private_tmp = override.private_tmp,
            .base = self.base,
            .service_name = self.service_name,
            .argv = argv[0..count],
            .env = env,
            .layers = layers,
            .volume = self.volume,
            .limits = self.limits,
            .cwd = if (cwd.len == 0) "/" else cwd,
        };
        var buf: [settings_max]u8 = undefined;
        var writer = Io.Writer.fixed(&buf);
        try std.json.Stringify.value(settings, .{}, &writer);
        try self.file.writeStreamingAll(self.io, magic);
        try self.record(writer.buffered());
    }

    pub fn append(self: *Builder, compressed: Str, expected: Str) !void {
        const allocator = std.heap.page_allocator;
        // RFC 1952 §2.3.1 ISIZE is a hint only. Bound it before allocation
        // and still verify the complete single member, trailer and diff ID.
        if (compressed.len < 18) return error.InvalidGzip;
        const size = std.mem.readInt(u32, compressed[compressed.len - 4 ..][0..4], .little);
        const limit = @min(self.remaining, self.layer_max);
        const buffer = try allocator.alloc(u8, @min(size, limit) + 1);
        defer allocator.free(buffer);
        const tar = inflateLayer(compressed, buffer) catch |err| {
            if (err == error.LayerTooLarge and size < limit) return error.InvalidGzip;
            return err;
        };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(tar, &digest, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), expected)) return error.DiffMismatch;
        self.remaining -= tar.len;
        try self.record(tar);
    }
};

// macOS SDK zlib 1.2.12, inflateInit2 and inflate. Require a single gzip
// member with a valid trailer. An extra byte detects oversized output.
fn inflateLayer(compressed: Str, buffer: []u8) !Str {
    const z = @import("zlib");
    std.debug.assert(buffer.len > 0 and buffer.len <= Budget.forGuest(true).layer + 1);
    if (compressed.len > std.math.maxInt(c_uint)) return error.LayerTooLarge;
    var stream: z.z_stream = .{};
    const gzip_window_bits = 15 + 16;
    const status = z.inflateInit2_(&stream, gzip_window_bits, z.ZLIB_VERSION, @sizeOf(z.z_stream));
    if (status == z.Z_MEM_ERROR) return error.OutOfMemory;
    if (status != z.Z_OK) return error.InflateInitFailed;
    defer std.debug.assert(z.inflateEnd(&stream) == z.Z_OK);
    stream.next_in = @constCast(compressed.ptr);
    stream.avail_in = @intCast(compressed.len);
    stream.next_out = buffer.ptr;
    stream.avail_out = @intCast(buffer.len);
    const result = z.inflate(&stream, z.Z_FINISH);
    if (result == z.Z_MEM_ERROR) return error.OutOfMemory;
    if (stream.avail_out == 0) return error.LayerTooLarge;
    if (result != z.Z_STREAM_END or stream.avail_in != 0) return error.InvalidGzip;
    return buffer[0 .. buffer.len - stream.avail_out];
}

pub fn mergeEnv(buffer: *[64]Str, base: []const Str, overrides: []const Str) ![]const Str {
    if (base.len > buffer.len or overrides.len > buffer.len) return error.InvalidEnvironment;
    var count = base.len;
    @memcpy(buffer[0..count], base);
    for (overrides) |entry| {
        const key = std.mem.sliceTo(entry, '=');
        if (key.len == 0 or key.len == entry.len or std.mem.findScalar(u8, entry, 0) != null) {
            return error.InvalidEnvironment;
        }
        for (buffer[0..count]) |*existing| {
            if (std.mem.eql(u8, std.mem.sliceTo(existing.*, '='), key)) {
                existing.* = entry;
                break;
            }
        } else {
            if (count == buffer.len) return error.InvalidEnvironment;
            buffer[count] = entry;
            count += 1;
        }
    }
    return buffer[0..count];
}

test "compact and dense guests retain small archive budgets" {
    const t = std.testing;
    try t.expectEqual(Budget.forGuest(false), Budget.forSession(256, 1));
    try t.expectEqual(Budget.forGuest(false), Budget.forSession(8192, 9));
    try t.expectEqual(Budget.forGuest(true), Budget.forSession(8192, 8));
}
