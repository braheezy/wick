// Wick launch v2 uses one atomic file per occupied slot in the private stage.
// With PIPE L a prepared launch may send just the same JSON in shared memory.
// Magic and bounded JSON settings. A prepared launch references a separate
// pool layer archive. Other launches inline one tar per layer. Each
// variable record is prefixed by a little-endian u64 length.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
// Wick root disk v1. A fresh, unlinked ext4 volume for each managed VM.
// Offset zero lies in ext4's reserved 1024-byte boot area.
pub const root_disk_magic = "WICKROOT1";
// The following byte records capacity in GiB. See runtime/ext4.zig.
pub const root_disk_max_gib = 128;
pub const magic = "WICKIMG2";
pub const Length = [@sizeOf(u64)]u8;

fn recordLength(n: usize) Length {
    var bytes: Length = @splat(0);
    std.mem.writeInt(u64, &bytes, n, .little);
    return bytes;
}

pub const archive = "wick-base";
pub const archives = @import("../transport/slots.zig").paths(archive, false, "");
pub const Base = struct {
    index: u8 = 0,
    manifest: Str,
    overlay: bool = true,
    diff_ids: []const Str,
};
pub const path = "launch";
pub const paths = @import("../transport/slots.zig").paths(path, false, "");
pub const settings_max = 16384;
const Command = @import("Command.zig");
const Environment = @import("Environment.zig");
comptime {
    std.debug.assert(settings_max <= Command.bytes_max);
    std.debug.assert(settings_max <= Environment.json_max);
}
pub const settings_offset = magic.len + @sizeOf(Length);
pub const LaunchPrefix = [settings_offset + settings_max]u8;
pub const Budget = struct {
    layer: usize,
    archive: usize,

    // Leave space for concurrent extraction, private roots and guest RAM.
    pub fn forSession(ram_mib: usize, count: u16) Budget {
        std.debug.assert(count > 0 and count <= @import("../transport/slots.zig").max);
        if (ram_mib >= 8192 and count <= 8) return forGuest(true);
        if (ram_mib >= 256 and count <= 2) return compact;
        return forGuest(false);
    }

    // Disk-backed roots share the sparse device.
    pub fn disk(gib: u8) Budget {
        std.debug.assert(gib > 0 and gib <= root_disk_max_gib);
        const bytes = @as(usize, gib) << 30;
        return .{ .layer = bytes, .archive = bytes };
    }

    pub const compact: Budget = .{ .layer = 112 * 1024 * 1024, .archive = 128 * 1024 * 1024 };

    pub fn forGuest(large: bool) Budget {
        const mib = 1024 * 1024;
        if (large) return .{ .layer = 320 * mib, .archive = 352 * mib };
        return .{ .layer = 32 * mib, .archive = 64 * mib };
    }
};
pub const Limits = @import("Limits.zig");
const health = @import("health.zig");
pub const Settings = struct {
    image_init: bool = false,
    cap_add: u32 = 0,
    cap_drop: u32 = 0,
    ulimits: []const @import("ProcessLimits.zig").Rule = &.{},
    umask: ?u9 = null,
    container_init: bool = false,
    sysctls: ?std.json.Value = null,
    group_add: []const Str = &.{},
    prepare_only: bool = false,
    retain_root: bool = false,
    monitor: ?@import("../monitor/api.zig").Row = null,
    policy: @import("restart.zig") = .{},
    user: Str = "",
    hostname: Str = "",
    domainname: Str = "",
    resolver: @import("../network/resolv.zig").Config = .{},
    membership: u8 = 1,
    gateway_lane: ?u3 = null,
    endpoints: @import("../network/ipam.zig").Endpoints = @splat(null),
    container_alias: Str = "",
    extra_hosts: []const Str = &.{},
    egress: bool = false,
    bindings: []const @import("../network/publish.zig").Binding = &.{},
    vip_port: u16 = 0,
    probe: ?health.Config = null,
    read_only_root: bool = false,
    link_local: ?@import("../network/LinkLocal.zig") = null,
    mac_addresses: []const []const u8 = &.{},
    interfaces: []const []const u8 = &.{},
    bridge_output: bool = false,
    config_files: []const @import("ConfigFile.zig") = &.{},
    private_tmp: bool = false,
    mount_limits: @import("MountLimits.zig") = .{},
    base: ?Base = null,
    service_name: Str = "",
    limits: Limits = .{},
    argv: []const Str,
    env: []const Str,
    cwd: Str,
    image_workdir: bool = false,
    layers: usize,
    mounts: []const @import("mount.zig").Named = &.{},
};
pub const Defaults = struct {
    Labels: ?std.json.Value = null,
    ExposedPorts: ?std.json.Value = null,
    StopSignal: ?Str = null,
    Healthcheck: ?health.Config = null,
    Entrypoint: ?[]const Str = null,
    Cmd: ?[]const Str = null,
    Env: ?[]const Str = null,
    WorkingDir: Str = "",
    User: Str = "",
};

pub const Overrides = struct {
    // Prepared images only. Null after staging means use the atomic file.
    startup: ?*?*@import("runtime_secrets.zig").Packet = null,
    allow_image_init: bool = false,
    cap_add: u32 = 0,
    cap_drop: u32 = 0,
    ulimits: []const @import("ProcessLimits.zig").Rule = &.{},
    umask: ?u9 = null,
    container_init: bool = false,
    sysctls: ?std.json.Value = null,
    group_add: []const Str = &.{},
    prepare_only: bool = false,
    retain_root: bool = false,
    monitor: ?@import("../monitor/api.zig").Row = null,
    policy: @import("restart.zig") = .{},
    user: Str = "",
    hostname: Str = "",
    domainname: Str = "",
    resolver: @import("../network/resolv.zig").Config = .{},
    membership: u8 = 1,
    gateway_lane: ?u3 = null,
    endpoints: @import("../network/ipam.zig").Endpoints = @splat(null),
    container_alias: Str = "",
    extra_hosts: []const Str = &.{},
    egress: bool = false,
    bindings: []const @import("../network/publish.zig").Binding = &.{},
    vip_port: u16 = 0,
    probe: ?health.Config = null,
    stored_command: ?*Command = null,
    stored_labels: ?@import("labels.zig").Create = null,
    expected_manifest: ?[64]u8 = null,
    stored_exposed: ?*@import("../network/Exposed.zig") = null,
    stored_environment: ?*Environment = null,
    shared_pid: bool = false,
    stop_signal: Str = "",
    stored_signal: ?*@import("../transport/protocol.zig").Lifecycle.StoredSignal = null,
    stored_user: ?*@import("identity.zig").Stored = null,
    resolved: ?*health.Stored = null,
    read_only_root: bool = false,
    link_local: ?@import("../network/LinkLocal.zig") = null,
    mac_addresses: []const []const u8 = &.{},
    interfaces: []const []const u8 = &.{},
    bridge_output: bool = false,
    config_files: []const @import("ConfigFile.zig") = &.{},
    private_tmp: bool = false,
    mount_limits: @import("MountLimits.zig") = .{},
    cmd: []const Str,
    env: []const Str = &.{},
    tty: bool = false,
    entrypoint: ?[]const Str = null,
    clear_cmd: bool = false,
};

// Engine API v1.52 ContainerConfig.Entrypoint: a sole empty string resets
// the entrypoint. Keep the explicit override for command and identity policy.
fn effectiveEntrypoint(requested: ?[]const Str, inherited: ?[]const Str) ?[]const Str {
    const entry = requested orelse return inherited;
    if (entry.len == 1 and entry[0].len == 0) return null;
    return entry;
}

// A configured image ENTRYPOINT remains the executable even when arguments
// change. Without one, only the unmodified image CMD is image-provided.
// Live binds use reduced capabilities in the guest.
fn imageInit(override: Overrides, user: Str, entry: []const Str, mounts: []const @import("mount.zig").Named) bool {
    if (!override.allow_image_init or override.shared_pid or user.len != 0) return false;
    if (override.entrypoint != null) return false;
    if (entry.len == 0 and (override.clear_cmd or override.cmd.len != 0)) return false;
    return @import("mount.zig").initStorage(mounts) != .denied;
}

pub const Serialized = struct {
    bytes: LaunchPrefix,
    len: usize = 0,
};

pub const Builder = struct {
    overrides: Overrides = .{ .cmd = &.{} },
    base: ?Base = null,
    archive_only: bool = false,
    service_name: Str = "",
    cwd: Str = "",
    limits: Limits = .{},
    io: Io,
    output: union(enum) { file: Io.File, prepared: *Serialized },
    mounts: []const @import("mount.zig").Named = &.{},
    remaining: usize = Budget.forGuest(false).archive,
    layer_max: usize = Budget.forGuest(false).layer,

    pub fn start(self: *Builder, defaults: Defaults, layers: usize) !void {
        const override = self.overrides;
        const entrypoint = effectiveEntrypoint(override.entrypoint, defaults.Entrypoint);
        const cmd: ?[]const Str = if (override.clear_cmd or override.cmd.len > 0)
            override.cmd
        else if (override.entrypoint != null)
            null
        else
            defaults.Cmd;
        const entry = entrypoint orelse &.{};
        const args = cmd orelse &.{};
        var env_storage: [Environment.count_max]Str = undefined;
        const env = try launchEnvironment(&env_storage, defaults.Env orelse &.{}, override);
        for (entry) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArguments;
        for (args) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArguments;
        const user = if (override.user.len == 0) defaults.User else override.user;
        try @import("identity.zig").validateService(user, override.shared_pid);
        if (override.stored_signal) |stored| try stored.set(override.stop_signal, defaults.StopSignal);
        const image_init = imageInit(override, user, entry, self.mounts);
        if (override.stored_user) |stored| stored.save(if (image_init) "0:0" else user);
        var argv: [Command.count_max]Str = undefined;
        const count = entry.len + args.len;
        if (count == 0 or count > argv.len or env.len > 64) return error.InvalidArguments;
        @memcpy(argv[0..entry.len], entry);
        @memcpy(argv[entry.len..count], args);
        // Moby v28.5.1 daemon/commit.go merge. Preserve the configured
        // working directory for inspect; the launch fallback is "/" only.
        const cwd = if (self.cwd.len > 0) self.cwd else defaults.WorkingDir;
        const probe = if (override.resolved) |stored|
            try stored.resolve(defaults.Healthcheck, override.probe)
        else
            null;
        const settings = Settings{
            .image_init = image_init,
            .cap_add = override.cap_add,
            .cap_drop = override.cap_drop,
            .ulimits = override.ulimits,
            .umask = override.umask,
            .container_init = override.container_init,
            .sysctls = override.sysctls,
            .group_add = override.group_add,
            .prepare_only = override.prepare_only,
            .retain_root = override.retain_root,
            .monitor = override.monitor,
            .policy = override.policy,
            .user = user,
            .hostname = override.hostname,
            .domainname = override.domainname,
            .resolver = override.resolver,
            .membership = override.membership,
            .gateway_lane = override.gateway_lane,
            .endpoints = override.endpoints,
            .container_alias = override.container_alias,
            .extra_hosts = override.extra_hosts,
            .bindings = override.bindings,
            .egress = override.egress,
            .vip_port = override.vip_port,
            .probe = probe,
            .read_only_root = override.read_only_root,
            .link_local = override.link_local,
            .mac_addresses = override.mac_addresses,
            .interfaces = override.interfaces,
            .config_files = override.config_files,
            .bridge_output = override.bridge_output,
            .private_tmp = override.private_tmp,
            .mount_limits = try override.mount_limits.forGuest(),
            .base = self.base,
            .service_name = self.service_name,
            .argv = argv[0..count],
            .env = env,
            .layers = layers,
            .mounts = self.mounts,
            .limits = self.limits,
            .cwd = if (cwd.len == 0) "/" else cwd,
            .image_workdir = self.cwd.len == 0 and defaults.WorkingDir.len != 0,
        };
        // SAFETY: fill the WICKIMG2 header and publish only initialized bytes.
        var buf: LaunchPrefix = undefined;
        var writer = Io.Writer.fixed(buf[settings_offset..]);
        try std.json.Stringify.value(settings, .{}, &writer);
        const size = writer.buffered().len;
        @memcpy(buf[0..magic.len], magic);
        buf[magic.len..settings_offset].* = recordLength(size);
        const record = buf[0 .. settings_offset + size];
        switch (self.output) {
            .prepared => |out| {
                std.debug.assert(self.base != null);
                @memcpy(out.bytes[0..record.len], record);
                out.len = record.len;
            },
            .file => |file| try file.writeStreamingAll(self.io, record),
        }
        // Capture the effective image defaults and overrides only after
        // the serialized launch record has passed the settings size bound.
        if (override.stored_command) |command| {
            try command.save(.{ .entrypoint = entrypoint, .cmd = cmd, .working_dir = cwd });
        }
        if (override.stored_labels) |labels| try labels.inherit(defaults.Labels);
        if (override.stored_exposed) |ports| try ports.inherit(defaults.ExposedPorts);
        if (override.stored_environment) |environment| try environment.save(env);
    }

    pub fn append(self: *Builder, compressed: Str, expected: Str) !void {
        // Only an unpublished stage file is writable. Fill the length prefix
        // after verifying the complete gzip member and its uncompressed diff ID.
        const offset = try self.output.file.length(self.io);
        errdefer self.output.file.setLength(self.io, offset) catch |err| {
            std.log.warn("archive rollback: {s}", .{@errorName(err)});
        };
        const n = try inflateLayer(compressed, expected, @min(self.remaining, self.layer_max), .{
            .io = self.io,
            .file = self.output.file,
            .offset = offset + @sizeOf(Length),
        });
        try self.finishLayer(offset, n);
    }

    fn finishLayer(self: *Builder, offset: u64, n: usize) !void {
        std.debug.assert(n <= @min(self.remaining, self.layer_max));
        const size = recordLength(n);
        try self.output.file.writePositionalAll(self.io, &size, offset);
        self.remaining -= n;
    }

    // OCI v1.1.1 config.md DiffID. For an uncompressed layer mapLayer
    // already hashed precisely the bytes covered by the diff ID.
    pub fn appendVerifiedRaw(self: *Builder, tar: Str, verified: Str, expected: Str) !void {
        if (tar.len > @min(self.remaining, self.layer_max)) return error.LayerTooLarge;
        if (!std.mem.eql(u8, verified, expected)) return error.DiffMismatch;
        const offset = try self.output.file.length(self.io);
        try self.output.file.writePositionalAll(self.io, tar, offset + @sizeOf(Length));
        try self.finishLayer(offset, tar.len);
    }
};

const Destination = struct { io: Io, file: Io.File, offset: u64 };

// RFC 1952 §2.3.1 and macOS SDK zlib 1.2.12 inflate(3). Ignore ISIZE as
// an allocation hint. Stream one gzip member, checking its trailer and
// hashing even when the archive importer only needs a verified byte count.
pub fn inflateLayer(compressed: Str, expected: Str, limit: usize, output: ?Destination) !usize {
    const z = @import("zlib");
    if (compressed.len < 18) return error.InvalidGzip;

    var stream: z.z_stream = .{};
    const gzip_window_bits = 15 + 16;
    const status = z.inflateInit2_(&stream, gzip_window_bits, z.ZLIB_VERSION, @sizeOf(z.z_stream));
    if (status == z.Z_MEM_ERROR) return error.OutOfMemory;
    if (status != z.Z_OK) return error.InflateInitFailed;
    defer std.debug.assert(z.inflateEnd(&stream) == z.Z_OK);
    // zlib's avail_in counts one window. Keep the full cursor in usize
    // and never use total_in, total_out or gzip ISIZE for framing.
    var pending = compressed;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [128 * 1024]u8 = undefined;
    var total: usize = 0;
    while (true) {
        if (stream.avail_in == 0 and pending.len != 0) {
            const count = @min(pending.len, buffer.len);
            stream.next_in = @constCast(pending.ptr);
            stream.avail_in = @intCast(count);
            pending = pending[count..];
        }
        const before = stream.avail_in;
        stream.next_out = &buffer;
        stream.avail_out = buffer.len;
        const result = z.inflate(&stream, z.Z_NO_FLUSH);
        if (result == z.Z_MEM_ERROR) return error.OutOfMemory;
        if (result != z.Z_OK and result != z.Z_STREAM_END) return error.InvalidGzip;
        const n = buffer.len - stream.avail_out;
        if (n > limit - total) return error.LayerTooLarge;
        hash.update(buffer[0..n]);
        if (output) |dest| try dest.file.writePositionalAll(dest.io, buffer[0..n], dest.offset + total);
        total += n;
        if (result == z.Z_STREAM_END) break;
        if (n == 0 and stream.avail_in == before) return error.InvalidGzip;
    }
    if (pending.len != 0 or stream.avail_in != 0 or total == 0) return error.InvalidGzip;
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), expected)) return error.DiffMismatch;
    return total;
}

// Moby v28.5.1 container/container.go CreateDaemonEnvironment adds TERM
// for TTYs before applying configured image and request environment values.
fn launchEnvironment(
    buffer: *[Environment.count_max]Str,
    base: []const Str,
    override: Overrides,
) ![]const Str {
    const merged = try mergeEnv(buffer, base, override.env);
    if (!override.tty) return merged;
    for (merged) |entry| {
        if (std.mem.eql(u8, std.mem.sliceTo(entry, '='), "TERM")) return merged;
    }
    // An explicit bare TERM removes the daemon default as well.
    for (override.env) |entry| {
        if (std.mem.eql(u8, entry, "TERM")) return merged;
    }
    if (merged.len == buffer.len) return error.InvalidEnvironment;
    buffer[merged.len] = "TERM=xterm";
    return buffer[0 .. merged.len + 1];
}

pub fn mergeEnv(buffer: *[Environment.count_max]Str, base: []const Str, overrides: []const Str) ![]const Str {
    if (base.len > buffer.len or overrides.len > buffer.len) return error.InvalidEnvironment;
    var count = base.len;
    @memcpy(buffer[0..count], base);
    for (overrides) |entry| {
        const key = std.mem.sliceTo(entry, '=');
        if (key.len == 0 or std.mem.findScalar(u8, entry, 0) != null) {
            return error.InvalidEnvironment;
        }
        // Docker Engine v1.52 Config.Env. A bare name removes an
        // inherited value, while NAME= sets it to the empty string.
        if (key.len == entry.len) {
            var kept: usize = 0;
            for (buffer[0..count]) |existing| {
                if (std.mem.eql(u8, std.mem.sliceTo(existing, '='), key)) continue;
                buffer[kept] = existing;
                kept += 1;
            }
            count = kept;
            continue;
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

test "archive budgets follow guest memory and slot count" {
    const t = std.testing;
    try t.expectEqual(Budget.forGuest(false), Budget.forSession(128, 1));
    try t.expectEqual(Budget.compact, Budget.forSession(256, 2));
    try t.expectEqual(Budget.forGuest(false), Budget.forSession(8192, 9));
    try t.expectEqual(Budget.forGuest(true), Budget.forSession(8192, 8));
}

test "a large diff mismatch keeps the previously published archive intact" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = archive, .data = "old" });
    const tar = try t.allocator.alloc(u8, 4 * 1024 * 1024);
    defer t.allocator.free(tar);
    @memset(tar, 0);
    {
        var output = try tmp.dir.createFileAtomic(t.io, archive, .{ .replace = true });
        defer output.deinit(t.io);
        var builder = Builder{ .io = t.io, .output = .{ .file = output.file }, .archive_only = true, .remaining = tar.len };
        const wrong = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
        try t.expectError(error.DiffMismatch, builder.appendVerifiedRaw(tar, "verified", &wrong));
        try t.expectEqual(tar.len, builder.remaining);
    }
    var buf: [8]u8 = undefined;
    try t.expectEqualStrings("old", try tmp.dir.readFile(t.io, archive, &buf));
}

test "bare overrides unset image defaults and empty assignments preserve the key" {
    var env: [64]Str = undefined;
    const merged = try mergeEnv(&env, &.{ "APP=old", "OTHER=value", "APP2=keep" }, &.{ "APP", "OTHER=", "ABSENT" });
    try std.testing.expectEqual(2, merged.len);
    try std.testing.expectEqualStrings("OTHER=", merged[0]);
    try std.testing.expectEqualStrings("APP2=keep", merged[1]);
}

test "WICKIMG2 length is little endian above four GiB" {
    const t = std.testing;
    try t.expectEqualStrings("WICKIMG2", magic);
    try t.expectEqualSlices(u8, &.{ 0, 2, 0, 0, 1, 0, 0, 0 }, &recordLength(0x1_0000_0200));
    try t.expectEqual(8 << 30, Budget.disk(8).layer);
}

test "entrypoint initialization checks every mount and identity override" {
    const t = std.testing;
    var opts = Overrides{ .cmd = &.{}, .allow_image_init = true };
    const entry = &[_]Str{"entrypoint"};
    var mount = @import("mount.zig").Named{ .name = "data", .target = "/data" };
    try t.expect(imageInit(opts, "", entry, &.{mount}));
    try t.expect(!imageInit(opts, "1234", entry, &.{mount}));
    // Builder.start rejects an empty final argv independently.
    try t.expect(imageInit(opts, "", &.{}, &.{}));
    opts.cmd = &.{"sh"};
    try t.expect(!imageInit(opts, "", &.{}, &.{}));
    try t.expect(imageInit(opts, "", entry, &.{}));
    opts.cmd = &.{};
    opts.clear_cmd = true;
    try t.expect(!imageInit(opts, "", &.{}, &.{}));
    opts.clear_cmd = false;
    for ([_]@import("mount.zig").Source{ .local, .local_create }) |source| {
        mount.source = source;
        try t.expect(imageInit(opts, "", entry, &.{mount}));
    }
    mount.source = .live;
    try t.expect(imageInit(opts, "", entry, &.{mount}));
    try t.expect(imageInit(opts, "", &.{}, &.{mount}));
    try t.expect(!imageInit(opts, "1000", &.{}, &.{mount}));
    const live = mount;
    for ([_]@import("mount.zig").Source{ .guest, .replica, .disk, .writeback }) |source| {
        mount.source = source;
        try t.expect(!imageInit(opts, "", entry, &.{ live, mount }));
        try t.expect(!imageInit(opts, "", entry, &.{mount}));
        var local = mount;
        local.source = .local;
        try t.expect(!imageInit(opts, "", entry, &.{ local, mount }));
    }
    opts.shared_pid = true;
    try t.expect(!imageInit(opts, "", &.{}, &.{}));
    try t.expect(!imageInit(opts, "", entry, &.{}));
    opts.shared_pid = false;
    opts.entrypoint = entry;
    try t.expect(!imageInit(opts, "", entry, &.{}));
    opts.entrypoint = &.{};
    try t.expect(!imageInit(opts, "", &.{}, &.{}));
    opts.entrypoint = null;
    opts.allow_image_init = false;
    try t.expect(!imageInit(opts, "", &.{}, &.{}));
    try t.expect(!imageInit(opts, "", entry, &.{}));
}

test "inspect metadata captures resolved defaults, environment, directory and entrypoint reset" {
    const t = std.testing;
    var record: Serialized = .{ .bytes = undefined };
    var command: Command = .{};
    defer command.clear();
    var environment: Environment = .{};
    defer environment.clear();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const identity = @import("../compose/wire.zig").Identity{};
    var saved_labels = @import("labels.zig").Stored{};
    defer saved_labels.clear();
    const Exposed = @import("../network/Exposed.zig");
    var exposed = try Exposed.parse(try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"53/tcp":{},"8080/tcp":{}}
    , .{}), &.{});
    // No layers or VM are needed to exercise the same launch serialization.
    var builder: Builder = .{
        .io = t.io,
        .output = .{ .prepared = &record },
        .base = .{ .manifest = "", .diff_ids = &.{} },
        .overrides = .{
            .cmd = &.{},
            .env = &.{ "REMOVE", "EMPTY=", "A=override" },
            .ulimits = &.{.{ .Name = .nofile, .Soft = 4096, .Hard = 8192 }},
            .umask = 0,
            .private_tmp = true,
            .mount_limits = .{ .upper = (32 << 20) - 1, .shm = (8 << 20) - 1, .tmp = (4 << 20) - 1, .mode = 0o700 },
            .container_init = true,
            .group_add = &.{ "staff", "1000" },
            .stored_command = &command,
            .stored_environment = &environment,
            .stored_exposed = &exposed,
            .stored_labels = .{ .destination = &saved_labels, .identity = &identity },
        },
    };
    const defaults: Defaults = .{
        .Labels = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
            \\{"version":"1.0","com.docker.compose.project":"spoofed"}
        , .{}),
        .ExposedPorts = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
            \\{"53/udp":{},"53":{},"80":{}}
        , .{}),
        .Entrypoint = &.{ "sh", "-c" },
        .Cmd = &.{"echo default"},
        .Env = &.{ "A=image", "REMOVE=image", "EMPTY=image", "KEEP=default" },
        .WorkingDir = "/work",
    };
    var buffer: [Command.count_max]Str = undefined;
    try builder.start(defaults, 0);
    try t.expectEqualStrings(
        \\{"version":"1.0"}
    , saved_labels.json);
    const keys = try std.json.Stringify.valueAlloc(arena.allocator(), exposed, .{});
    try t.expectEqualStrings(
        \\{"53/tcp":{},"53/udp":{},"80/tcp":{},"8080/tcp":{}}
    , keys);
    const inherited = command.parts(command.argv(&buffer));
    try t.expectEqualStrings("sh", inherited.entrypoint.?[0]);
    try t.expectEqualStrings("echo default", inherited.cmd.?[0]);
    try t.expectEqualStrings("/work", inherited.working_dir);
    try t.expectEqualStrings("[\"A=override\",\"EMPTY=\",\"KEEP=default\"]", environment.json);
    const settings = try std.json.parseFromSlice(Settings, t.allocator, record.bytes[settings_offset..record.len], .{});
    defer settings.deinit();
    try t.expectEqualStrings(inherited.working_dir, settings.value.cwd);
    try t.expectEqual(0, settings.value.umask.?);
    try t.expect(settings.value.private_tmp);
    try t.expectEqual((8 << 20) - 1, builder.overrides.mount_limits.shm);
    try t.expectEqual(8 << 20, settings.value.mount_limits.shm);
    try t.expectEqual(32 << 20, settings.value.mount_limits.upper.?);
    try t.expectEqual(4 << 20, settings.value.mount_limits.tmp);
    try t.expectEqual(0o700, settings.value.mount_limits.mode);
    try settings.value.mount_limits.validate();
    try t.expect(settings.value.container_init);
    try t.expectEqualStrings("staff", settings.value.group_add[0]);
    try t.expectEqual(1, settings.value.ulimits.len);
    try t.expectEqual(.nofile, settings.value.ulimits[0].Name);
    try t.expectEqual(4096, settings.value.ulimits[0].Soft);
    try t.expectEqual(8192, settings.value.ulimits[0].Hard);
    try t.expect(settings.value.image_workdir);
    const encoded_env = try std.json.Stringify.valueAlloc(t.allocator, settings.value.env, .{});
    defer t.allocator.free(encoded_env);
    try t.expectEqualStrings(environment.json, encoded_env);
    command.clear();
    environment.clear();
    builder.overrides.entrypoint = &.{""};
    builder.cwd = "/tmp";
    builder.overrides.cmd = &.{ "echo", "two words", "" };
    try builder.start(defaults, 0);
    const reset = command.parts(command.argv(&buffer));
    try t.expect(reset.entrypoint == null);
    try t.expectEqualStrings("echo", reset.cmd.?[0]);
    try t.expectEqualStrings("two words", reset.cmd.?[1]);
    try t.expectEqualStrings("", reset.cmd.?[2]);
    try t.expectEqualStrings("/tmp", reset.working_dir);
    command.clear();
    environment.clear();
    builder.cwd = "";
    try builder.start(.{}, 0);
    try t.expectEqualStrings("", command.working_dir);
    const root_settings = try std.json.parseFromSlice(Settings, t.allocator, record.bytes[settings_offset..record.len], .{});
    defer root_settings.deinit();
    try t.expectEqualStrings("/", root_settings.value.cwd);
    try t.expect(!root_settings.value.image_workdir);
}

test "terminal default respects image and request environment" {
    const t = std.testing;
    // SAFETY: launchEnvironment returns only initialized entries.
    var buffer: [Environment.count_max]Str = undefined;
    const defaults = try launchEnvironment(&buffer, &.{}, .{ .cmd = &.{}, .tty = true });
    try t.expectEqualStrings("TERM=xterm", defaults[0]);
    const image = try launchEnvironment(&buffer, &.{"TERM=vt100"}, .{ .cmd = &.{}, .tty = true });
    try t.expectEqualStrings("TERM=vt100", image[0]);
    const requested = try launchEnvironment(&buffer, &.{"TERM=vt100"}, .{
        .cmd = &.{},
        .tty = true,
        .env = &.{"TERM="},
    });
    try t.expectEqualStrings("TERM=", requested[0]);
    const removed = try launchEnvironment(&buffer, &.{"TERM=vt100"}, .{
        .cmd = &.{},
        .tty = true,
        .env = &.{"TERM"},
    });
    try t.expectEqual(@as(usize, 0), removed.len);
    const pipe = try launchEnvironment(&buffer, &.{}, .{ .cmd = &.{} });
    try t.expectEqual(@as(usize, 0), pipe.len);
}
