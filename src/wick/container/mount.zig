// Docker Engine API v1.52 POST /containers/create, HostConfig.Binds and
// HostConfig.Mounts. Managed binds receive independent live trees.
const std = @import("std");
pub const Mount = struct {
    Type: []const u8,
    Source: []const u8,
    Target: []const u8,
    ReadOnly: bool = false,
    BindOptions: ?std.json.Value = null,
    VolumeOptions: ?std.json.Value = null,
    TmpfsOptions: ?std.json.Value = null,
    Consistency: []const u8 = "",
};

pub const HostConfig = struct {
    NetworkMode: []const u8,
    RestartPolicy: ?@import("restart.zig").Wire = null,
    ExtraHosts: ?[]const []const u8 = null,
    Dns: ?[]const []const u8 = null,
    DnsSearch: ?[]const []const u8 = null,
    DnsOptions: ?[]const []const u8 = null,
    Privileged: bool = false,
    CapAdd: ?[]const []const u8 = null,
    CapDrop: ?[]const []const u8 = null,
    SecurityOpt: ?[]const []const u8 = null,
    GroupAdd: ?[]const []const u8 = null,
    Devices: ?[]const std.json.Value = null,
    DeviceRequests: ?[]const std.json.Value = null,
    DeviceCgroupRules: ?[]const []const u8 = null,
    PidMode: []const u8 = "",
    IpcMode: []const u8 = "",
    UTSMode: []const u8 = "",
    UsernsMode: []const u8 = "",
    CgroupnsMode: []const u8 = "",
    ReadonlyRootfs: bool = false,
    Sysctls: ?std.json.Value = null,
    BlkioWeight: u16 = 0,
    Memory: i64 = 0,
    MemorySwap: i64 = 0,
    MemoryReservation: i64 = 0,
    NanoCpus: i64 = 0,
    CpuPeriod: i64 = 0,
    CpuQuota: i64 = 0,
    CpuShares: i64 = 0,
    CpusetCpus: []const u8 = "",
    CpusetMems: []const u8 = "",
    PidsLimit: ?i64 = null,
    CgroupParent: []const u8 = "",
    OomKillDisable: ?bool = null,
    Annotations: ?std.json.Value = null,
    AutoRemove: bool = false,
    PortBindings: ?std.json.Value = null,
    PublishAllPorts: bool = false,
    Binds: ?[]const []const u8 = null,
    Mounts: ?[]const Mount = null,
    VolumesFrom: ?[]const []const u8 = null,
    Tmpfs: ?std.json.Value = null,

    pub fn dnsConfig(self: HostConfig) @import("../network/dns_config.zig").Config {
        return .{
            .nameservers = self.Dns orelse &.{},
            .search = self.DnsSearch orelse &.{},
            .options = self.DnsOptions orelse &.{},
        };
    }
};

// Engine v1.52 HostConfig.Tmpfs maps absolute destinations to option
// strings. Consume only the plain /tmp form. No client text reaches mount(2).
pub fn takeTmp(host: *HostConfig) !bool {
    const map = host.Tmpfs orelse return false;
    if (map != .object or map.object.count() != 1) return error.UnsupportedMount;
    const options = map.object.get("/tmp") orelse return error.UnsupportedMount;
    if (options != .string or options.string.len != 0) return error.UnsupportedMount;
    host.Tmpfs = null;
    return true;
}

test "private tmp accepts one fixed target without mount options" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "none" };
    try t.expect(!try takeTmp(&host));
    const plain = try std.json.parseFromSlice(std.json.Value, t.allocator, "{\"/tmp\":\"\"}", .{});
    defer plain.deinit();
    host.Tmpfs = plain.value;
    try t.expect(try takeTmp(&host));
    try t.expect(host.Tmpfs == null);
    const invalid = [_][]const u8{
        "[]",                          "{}",              "{\"/tmp\":1}", "{\"/tmp\":\"exec\"}",
        "{\"/tmp\":\"\",\"/a\":\"\"}", "{\"/dev\":\"\"}",
    };
    for (invalid) |json| {
        const value = try std.json.parseFromSlice(std.json.Value, t.allocator, json, .{});
        defer value.deinit();
        host.Tmpfs = value.value;
        try t.expectError(error.UnsupportedMount, takeTmp(&host));
    }
}

pub const Plan = enum { empty, source, build };
pub const volume = Mount{ .Type = "volume", .Source = "wick-build", .Target = "/cache" };

pub fn select(host: HostConfig, allowed: ?[]const u8, cache: bool) !Plan {
    const binds: []const []const u8 = host.Binds orelse &.{};
    const mounts: []const Mount = host.Mounts orelse &.{};
    if ((host.VolumesFrom != null and host.VolumesFrom.?.len != 0) or host.Tmpfs != null)
        return error.UnsupportedMount;
    if (binds.len == 0 and mounts.len == 0) return .empty;
    const root = allowed orelse return error.NoExport;
    if (binds.len > 1 or mounts.len > 2 or (binds.len != 0 and mounts.len != 0))
        return error.ConflictingMounts;
    if (binds.len == 1) {
        const suffix = ":/src:ro";
        if (std.mem.indexOfScalar(u8, root, ':') != null or
            !std.mem.endsWith(u8, binds[0], suffix) or
            !std.mem.eql(u8, binds[0][0 .. binds[0].len - suffix.len], root))
            return error.UnsupportedMount;
        return .source;
    }
    var source = false;
    var writable = false;
    for (mounts) |m| {
        if (m.BindOptions != null or m.VolumeOptions != null or m.TmpfsOptions != null or
            m.Consistency.len != 0) return error.UnsupportedMount;
        if (m.ReadOnly and std.mem.eql(u8, m.Type, "bind") and
            std.mem.eql(u8, m.Source, root) and std.mem.eql(u8, m.Target, "/src"))
        {
            if (source) return error.ConflictingMounts;
            source = true;
        } else if (cache and !m.ReadOnly and std.mem.eql(u8, m.Type, volume.Type) and
            std.mem.eql(u8, m.Source, volume.Source) and std.mem.eql(u8, m.Target, volume.Target))
        {
            if (writable) return error.ConflictingMounts;
            writable = true;
        } else return error.UnsupportedMount;
    }
    if (!source) return error.UnsupportedMount;
    return if (writable) .build else .source;
}

test "only a single explicit read-only export may reach the fixture" {
    var host = HostConfig{ .NetworkMode = "none" };
    try std.testing.expectEqual(Plan.empty, try select(host, "/work", false));
    host.Binds = &.{"/work:/src:ro"};
    try std.testing.expectEqual(Plan.source, try select(host, "/work", false));
    try std.testing.expectError(error.NoExport, select(host, null, false));
    for ([_][]const u8{ "/work:/src", "/work:/src:rw", "/other:/src:ro", "/work/../work:/src:ro", "/work:/src/..:ro", "x" }) |bad| {
        host.Binds = &.{bad};
        try std.testing.expectError(error.UnsupportedMount, select(host, "/work", false));
    }
    var mounts = [_]Mount{.{ .Type = "bind", .Source = "/work", .Target = "/src", .ReadOnly = true }};
    host.Mounts = &mounts;
    try std.testing.expectError(error.ConflictingMounts, select(host, "/work", false));
    host.Binds = null;
    try std.testing.expectEqual(Plan.source, try select(host, "/work", false));
    mounts[0].ReadOnly = false;
    try std.testing.expectError(error.UnsupportedMount, select(host, "/work", false));
}

test "cache requires explicit authorization, the named volume and a read-only source" {
    const source = Mount{ .Type = "bind", .Source = "/work", .Target = "/src", .ReadOnly = true };
    var mounts = [_]Mount{ volume, source };
    var host = HostConfig{ .NetworkMode = "none", .Mounts = &mounts };
    try std.testing.expectEqual(Plan.build, try select(host, "/work", true));
    try std.testing.expectError(error.UnsupportedMount, select(host, "/work", false));
    mounts[0].Source = "../other";
    try std.testing.expectError(error.UnsupportedMount, select(host, "/work", true));
    mounts[0] = source;
    try std.testing.expectError(error.ConflictingMounts, select(host, "/work", true));
    host.Mounts = &.{volume};
    try std.testing.expectError(error.UnsupportedMount, select(host, "/work", true));
}

// Docker Engine v1.52 ContainerCreate. Only named local volumes, never
// arbitrary host paths. Long names span bounded Wick control frames.
// Linux 6.12 include/uapi/linux/limits.h NAME_MAX. Each local
// volume is a single directory component on the guest ext4 disk.
pub const name_max = 255;
pub fn anonymousName(name: []const u8) bool {
    if (name.len != 24 or !std.mem.startsWith(u8, name, "anon")) return false;
    for (name[4..]) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}
pub fn validName(name: []const u8) bool {
    if (name.len < 2 or name.len > name_max or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.' and ch != '-') return false;
    }
    return true;
}

pub const Guest = enum {
    socket,
    proc,
    sys,
    cgroup,
    pub fn path(self: Guest) []const u8 {
        return switch (self) {
            .socket => "/var/run/docker.sock",
            .proc => "/proc",
            .sys => "/sys",
            .cgroup => "/sys/fs/cgroup",
        };
    }
    pub fn parse(name: []const u8) ?Guest {
        inline for (std.meta.tags(Guest)) |kind| {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, name, "/"), kind.path())) return kind;
        }
        return null;
    }
    pub fn check(self: Guest, target: []const u8, ro: bool) !void {
        if (!ro and self != .socket) return error.ReadOnlyMonitor;
        const dest = if (self == .socket) target else std.mem.cutPrefix(u8, target, "/host") orelse return error.InvalidVolumeTarget;
        if (!std.mem.eql(u8, dest, self.path())) return error.InvalidVolumeTarget;
    }
};

pub const Source = enum {
    guest,
    volume,
    live,
    replica,
    disk,
    writeback,
    local,
    local_create,

    pub fn localBind(self: Source) bool {
        return self == .local or self == .local_create;
    }
    pub fn privateStorage(self: Source) bool {
        return self == .volume or self.localBind();
    }
    pub fn projectBind(self: Source) bool {
        return self != .volume and self != .guest and !self.localBind();
    }
};

pub const InitStorage = enum { private, live, denied };

pub fn initStorage(mounts: []const Named) InitStorage {
    var storage: InitStorage = .private;
    for (mounts) |mount| {
        if (mount.source.privateStorage()) continue;
        if (mount.source != .live) return .denied;
        storage = .live;
    }
    return storage;
}

pub const Named = struct {
    name: []const u8,
    target: []const u8,
    read_only: bool = false,
    no_copy: bool = false,
    source: Source = .volume,
    relative: []const u8 = "",
    file: bool = false,

    pub fn control(self: Named) bool {
        return self.source == .guest and self.file and !self.read_only;
    }

    fn observer(self: Named) bool {
        return self.source == .guest and !self.control();
    }

    pub fn validate(self: Named) !void {
        if (self.source == .guest) {
            const kind = Guest.parse(self.name) orelse return error.UnsupportedMount;
            if (!std.mem.eql(u8, self.name, kind.path())) return error.UnsupportedMount;
            if (self.relative.len != 0 or !self.no_copy or self.file != (kind == .socket)) return error.UnsupportedMount;
            return kind.check(self.target, self.read_only);
        }
        if (self.source.localBind()) {
            if (self.name.len > 256 or !std.mem.startsWith(u8, self.name, "/") or
                self.relative.len != 0 or self.file or !self.no_copy) return error.InvalidBindSource;
            try validateRelative(self.name[1..]);
        } else if (self.source != .volume and !std.mem.eql(u8, self.name, "project") and
            !(self.source == .live and tagIndex(self.name) != null))
            return error.InvalidProject;
        if ((self.source == .replica or self.source == .disk) and !self.read_only) return error.ReadOnlyProject;
        if (self.relative.len != 0) {
            if (self.source != .live) return error.NoExport;
            try validateRelative(self.relative);
        } else if (self.file) return error.InvalidProject;
        if (!self.source.localBind() and !validName(self.name)) return error.InvalidVolumeName;
        if (self.target.len < 2 or self.target.len > 256 or self.target[0] != '/')
            return error.InvalidVolumeTarget;
        var parts = std.mem.splitScalar(u8, self.target[1..], '/');
        var depth: usize = 0;
        while (parts.next()) |part| {
            if (depth == 0 and std.mem.eql(u8, part, "proc")) return error.InvalidVolumeTarget;
            if (depth >= 16 or part.len == 0 or std.mem.eql(u8, part, ".") or
                std.mem.eql(u8, part, "..")) return error.InvalidVolumeTarget;
            for (part) |ch| if (ch < 32 or ch == ':') return error.InvalidVolumeTarget;
            depth += 1;
        }
    }
};

// Managed pools have 32 slots with eight mounts each. For host shares only the opaque
// slot/mount key and optional file basename cross the guest boundary.
pub const trees = 32 * limit;
pub fn tag(index: usize, buf: *[10]u8) []const u8 {
    std.debug.assert(index < trees);
    @memcpy(buf[0..7], "project");
    buf[7] = '0' + @as(u8, @intCast(index / 100));
    buf[8] = '0' + @as(u8, @intCast(index / 10 % 10));
    buf[9] = '0' + @as(u8, @intCast(index % 10));
    return buf;
}

pub fn tagIndex(name: []const u8) ?usize {
    if (name.len != 10 or !std.mem.startsWith(u8, name, "project")) return null;
    var index: usize = 0;
    for (name[7..]) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        index = index * 10 + (ch - '0');
    }
    return if (index < trees) index else null;
}

pub const Project = struct {
    managed_home: ?[]const u8 = null,
    path: []const u8,
    writable: bool,
    root_fd: ?i32 = null,
    writeback: bool = false,
    replica: bool = false,
    persistent: bool = false,
    access: *std.atomic.Value(u8),
    lease: ?*std.atomic.Value(u64) = null,

    pub fn shared(self: Project) bool {
        return !self.replica and !self.persistent and !self.writeback;
    }
};

pub const limit = 8;

fn validateRelative(path: []const u8) !void {
    if (path.len == 0 or path.len > 256) return error.NoExport;
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        if (depth == 16 or part.len == 0 or std.mem.eql(u8, part, ".") or
            std.mem.eql(u8, part, "..")) return error.NoExport;
        for (part) |ch| if (ch < 32 or ch == ':') return error.NoExport;
        depth += 1;
    }
}

pub fn relativeSource(root: []const u8, source: []const u8) ![]const u8 {
    if (std.mem.eql(u8, source, root)) return "";
    const tail = std.mem.cutPrefix(u8, source, root) orelse return error.NoExport;
    const relative = std.mem.cutPrefix(u8, tail, "/") orelse return error.NoExport;
    try validateRelative(relative);
    return relative;
}

// macOS SDK sys/fcntl.h. Inspect through the pinned export, never an
// absolute path supplied by a client. The guest repeats no-follow traversal.
pub fn isFile(root: i32, relative: []const u8) !bool {
    try validateRelative(relative);
    const c = std.c;
    var buf: [257]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}", .{relative}, 0);
    const fd = c.openat(root, path.ptr, @bitCast(@import("../workspace/Workspace.zig").confined));
    if (fd < 0) return error.NoExport;
    defer if (c.close(fd) != 0) std.process.exit(125);
    var stat: c.Stat = undefined;
    if (c.fstat(fd, &stat) != 0) return error.NoExport;
    if (c.S.ISDIR(stat.mode)) return false;
    if (!c.S.ISREG(stat.mode) or stat.nlink != 1) return error.NoExport;
    return true;
}

pub const List = struct {
    entries: [limit]Named = undefined,
    len: usize = 0,

    pub fn slice(self: *const List) []const Named {
        return self.entries[0..self.len];
    }

    // A parent always has a shorter absolute path. Preserve input order
    // for equal lengths and reject two mounts at the same destination.
    pub fn insert(self: *List, entry: Named) !void {
        if (self.len == limit) return error.TooManyMounts;
        try entry.validate();
        var at = self.len;
        for (self.slice(), 0..) |other, i| {
            if (other.observer() != entry.observer()) return error.ConflictingMounts;
            if (std.mem.eql(u8, other.target, entry.target)) return error.ConflictingMounts;
            if (other.target.len > entry.target.len) at = @min(at, i);
        }
        std.mem.copyBackwards(Named, self.entries[at + 1 .. self.len + 1], self.entries[at..self.len]);
        self.entries[at] = entry;
        self.len += 1;
    }
};

pub fn imageMounts(host: HostConfig, project: ?Project, volumes: bool) !List {
    var result = List{};
    const binds: []const []const u8 = host.Binds orelse &.{};
    const items: []const Mount = host.Mounts orelse &.{};
    if (binds.len + items.len > limit) return error.TooManyMounts;
    if (host.Tmpfs != null or (host.VolumesFrom != null and host.VolumesFrom.?.len != 0)) return error.UnsupportedMount;
    var single = host;
    single.Mounts = null;
    for (binds, 0..) |_, i| {
        single.Binds = binds[i..][0..1];
        try result.insert((try imageMount(single, project, volumes)).?);
    }
    single.Binds = null;
    for (items, 0..) |_, i| {
        single.Mounts = items[i..][0..1];
        try result.insert((try imageMount(single, project, volumes)).?);
    }
    var workspace = false;
    for (result.slice()) |m| {
        if (!m.source.projectBind() or m.source == .live) continue;
        if (workspace) return error.ConflictingMounts;
        workspace = true;
    }
    return result;
}

pub fn named(host: HostConfig) !?Named {
    return imageMount(host, null, true);
}

pub fn imageMount(host: HostConfig, project: ?Project, volumes: bool) !?Named {
    const binds: []const []const u8 = host.Binds orelse &.{};
    const mounts: []const Mount = host.Mounts orelse &.{};
    if ((host.VolumesFrom != null and host.VolumesFrom.?.len != 0) or host.Tmpfs != null)
        return error.UnsupportedMount;
    if (binds.len + mounts.len == 0) return null;
    if (binds.len + mounts.len != 1) return error.ConflictingMounts;
    var create = binds.len == 1;
    var result: Named = undefined;
    if (binds.len == 1) {
        var fields = std.mem.splitScalar(u8, binds[0], ':');
        const name = fields.next().?;
        const target = fields.next() orelse return error.InvalidVolumeTarget;
        const mode = fields.next() orelse "rw";
        const ro = std.mem.eql(u8, mode, "ro");
        if ((!ro and !std.mem.eql(u8, mode, "rw")) or fields.next() != null)
            return error.UnsupportedMount;
        result = .{
            .name = name,
            .target = target,
            .read_only = ro,
            .source = if (std.fs.path.isAbsolute(name)) .live else .volume,
        };
    } else {
        const m = mounts[0];
        const bind = std.mem.eql(u8, m.Type, "bind");
        if (!bind and !std.mem.eql(u8, m.Type, "volume")) return error.UnsupportedMount;
        if (m.TmpfsOptions != null or m.Consistency.len != 0) return error.UnsupportedMount;
        if (m.BindOptions) |opts| {
            if (!bind or opts != .object) return error.UnsupportedMount;
            if (opts.object.count() != 0) {
                const flag = opts.object.get("CreateMountpoint") orelse return error.UnsupportedMount;
                if (opts.object.count() != 1 or flag != .bool) return error.UnsupportedMount;
                create = flag.bool;
            }
        }
        if (bind and m.VolumeOptions != null) return error.UnsupportedMount;
        result = .{
            .name = m.Source,
            .target = m.Target,
            .read_only = m.ReadOnly,
            .source = if (bind) .live else .volume,
        };
        if (m.VolumeOptions) |opts| {
            if (opts != .object) return error.UnsupportedMount;
            if (opts.object.count() != 0) {
                const skip = opts.object.get("NoCopy") orelse return error.UnsupportedMount;
                if (opts.object.count() != 1 or skip != .bool) return error.UnsupportedMount;
                result.no_copy = skip.bool;
            }
        }
    }
    if (result.source == .live) {
        result.name = std.mem.trimEnd(u8, result.name, "/");
        if (Guest.parse(result.name)) |kind| {
            result.source = .guest;
            result.name = kind.path();
            result.file = kind == .socket;
            result.no_copy = true;
            try result.validate();
            return result;
        }
        try liveSource(&result, project orelse return error.UnsupportedMount, volumes, create);
    } else if (!volumes) return error.UnsupportedMount;
    try result.validate();
    return result;
}
fn liveSource(result: *Named, allowed: Project, volumes: bool, create: bool) !void {
    if (!std.fs.path.isAbsolute(result.name)) return error.UnsupportedMount;
    result.relative = try relativeSource(allowed.path, result.name);
    if (allowed.managed_home) |home| {
        const paths = @import("shared_paths.zig");
        if (!result.read_only and !allowed.writable) return error.ReadOnlyProject;
        if (try paths.local(home, result.name)) {
            if (!volumes) return error.NoVolumeDisk;
            result.source = if (create) .local_create else .local;
            result.relative = "";
            result.no_copy = true;
            return;
        }
        result.file = try paths.inspect(home, result.name, if (create) .create else .existing);
    } else if (result.relative.len != 0) {
        if (allowed.replica or allowed.writeback) return error.NoExport;
        result.file = try isFile(allowed.root_fd orelse return error.NoExport, result.relative);
    }
    if (!result.read_only and !allowed.writable) return error.ReadOnlyProject;
    // Host paths stay out of the guest launch record.
    if (allowed.persistent and (!volumes or !allowed.replica)) return error.UnsupportedMount;
    if (allowed.replica) result.source = if (allowed.persistent) .disk else .replica;
    if (allowed.writeback) {
        if (!volumes or !allowed.writable or allowed.replica) return error.UnsupportedMount;
        result.source = .writeback;
    }
    result.name = "project";
    result.no_copy = true;
}

pub const volumes_max = 64;

test "image volumes reject host paths, traversal, multiple mounts and unsupported options" {
    const invalid = [_][]const u8{
        "/tmp:/data",     "../host:/data", "ok:relative",                                     "ok:/",       "ok:/a/../b",
        "ok:/a//b",       "ok:/a/.",       "ok:/a/",                                          "ok:/a\x00b", "ok:/data:cached",
        "ok:/data:ro:rw", "-bad:/data",    (&@as([name_max + 1]u8, @splat('a'))) ++ ":/data",
    };
    const t = std.testing;
    for (invalid) |bind| {
        if (named(.{ .NetworkMode = "none", .Binds = &.{bind} })) |_| {
            return error.AcceptedInvalidVolume;
        } else |err| switch (err) {
            error.InvalidVolumeName, error.InvalidVolumeTarget, error.UnsupportedMount => {},
            else => return err,
        }
    }
    try t.expectError(error.ConflictingMounts, named(.{
        .NetworkMode = "none",
        .Binds = &.{"data:/data"},
        .Mounts = &.{volume},
    }));
    try t.expectError(error.UnsupportedMount, named(.{
        .NetworkMode = "none",
        .Mounts = &.{.{ .Type = "bind", .Source = "data", .Target = "/cache" }},
    }));
    const selected = (try named(.{ .NetworkMode = "none", .Binds = &.{"data-01:/srv/data:ro"} })).?;
    try t.expectEqualStrings("data-01", selected.name);
    try t.expectEqualStrings("/srv/data", selected.target);
    try t.expect(selected.read_only);
}

test "explicit NoCopy is distinct from an implicit volume mount" {
    const t = std.testing;
    const config = try std.json.parseFromSlice(HostConfig, t.allocator,
        \\{"NetworkMode":"none","Mounts":[{"Type":"volume","Source":"cache",
        \\"Target":"/data","VolumeOptions":{"NoCopy":true}}]}
    , .{});
    defer config.deinit();
    const selected = (try named(config.value)).?;
    try t.expect(selected.no_copy and !selected.read_only);
}

test "project mounts require exact authority and keep host paths out of launch settings" {
    const t = std.testing;
    var access = std.atomic.Value(u8).init(0);
    const allowed = Project{ .path = "/work", .writable = false, .access = &access };
    var host = HostConfig{ .NetworkMode = "none", .Binds = &.{"/work:/workspace:ro"} };
    const selected = (try imageMount(host, allowed, false)).?;
    try t.expect(selected.source == .live and selected.read_only and selected.no_copy);
    try t.expectEqualStrings("project", selected.name);
    var replica = allowed;
    replica.replica = true;
    try t.expectEqual(Source.replica, (try imageMount(host, replica, true)).?.source);
    var persistent = replica;
    persistent.persistent = true;
    try t.expectError(error.UnsupportedMount, imageMount(host, persistent, false));
    try t.expectEqual(Source.disk, (try imageMount(host, persistent, true)).?.source);
    try t.expectEqualStrings("/workspace", selected.target);
    try t.expectError(error.UnsupportedMount, imageMount(host, null, true));
    host.Binds = &.{"/work:/workspace"};
    try t.expectError(error.ReadOnlyProject, imageMount(host, allowed, true));
    try t.expectError(error.ReadOnlyProject, imageMount(host, replica, true));
    try t.expectError(error.ReadOnlyProject, imageMount(host, persistent, true));
    for ([_][]const u8{ "/work2:/workspace:ro", "/work/../work:/workspace:ro", "/work/sub:/workspace:ro" }) |bind| {
        host.Binds = &.{bind};
        try t.expectError(error.NoExport, imageMount(host, allowed, true));
    }
    host.Binds = &.{ "/work:/workspace:ro", "cache:/cache" };
    try t.expectError(error.ConflictingMounts, imageMount(host, allowed, true));
    try t.expectEqual(0, access.load(.acquire));
}

test "writeback requires a separate explicit disk-backed grant and keeps host paths private" {
    const t = std.testing;
    var access = std.atomic.Value(u8).init(0);
    const project = Project{
        .path = "/work",
        .writable = true,
        .writeback = true,
        .access = &access,
    };
    var host = HostConfig{ .NetworkMode = "none", .Binds = &.{"/work:/src"} };
    try t.expectError(error.UnsupportedMount, imageMount(host, project, false));
    const selected = (try imageMount(host, project, true)).?;
    try t.expectEqual(Source.writeback, selected.source);
    try t.expectEqualStrings("project", selected.name);
    try t.expect(!selected.read_only);
    host.Binds = &.{"/work:/src:ro"};
    try t.expect((try imageMount(host, project, true)).?.read_only);
    host.Binds = &.{"/work/sub:/src"};
    try t.expectError(error.NoExport, imageMount(host, project, true));
}

test "project and volume targets cannot shadow the process mount" {
    for ([_][]const u8{ "/proc", "/proc/self", "/proc/self/fd" }) |target| {
        const mount = Named{ .name = "data", .target = target };
        try std.testing.expectError(error.InvalidVolumeTarget, mount.validate());
    }
}

test "image mount set orders parents, supports aliases and rejects duplicate targets" {
    const t = std.testing;
    var access = std.atomic.Value(u8).init(0);
    const project = Project{ .path = "/work", .writable = false, .access = &access };
    var host = HostConfig{
        .NetworkMode = "none",
        .Binds = &.{ "cache:/app/node_modules", "/work:/app:ro" },
        .Mounts = &.{.{ .Type = "volume", .Source = "cache", .Target = "/mirror", .ReadOnly = true }},
    };
    const selected = try imageMounts(host, project, true);
    try t.expectEqual(3, selected.len);
    try t.expectEqualStrings("/app", selected.entries[0].target);
    try t.expect(selected.entries[0].read_only);
    try t.expect(selected.entries[1].read_only and !selected.entries[2].read_only);
    host.Binds = &.{"/work:/mirror:ro"};
    try t.expectError(error.ConflictingMounts, imageMounts(host, project, true));
    const many: [limit + 1][]const u8 = @splat("cache:/tmp");
    host.Binds = &many;
    try t.expectError(error.TooManyMounts, imageMounts(host, project, true));
}

test "bind descendants require a complete prefix and normal relative components" {
    const t = std.testing;
    try t.expectEqualStrings("dir/config", try relativeSource("/work", "/work/dir/config"));
    for ([_][]const u8{ "/work2/x", "/work/", "/work/.", "/work/../etc", "/work/a//b", "/work/a/..", "/work/\x00" }) |bad| {
        try t.expectError(error.NoExport, relativeSource("/work", bad));
    }
}

test "explicit control socket mixes with volumes but never observer mounts" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "none", .Binds = &.{ "/var/run/docker.sock:/var/run/docker.sock", "data:/data" } };
    const list = try imageMounts(host, null, true);
    try t.expectEqual(2, list.len);
    try t.expect(list.slice()[1].control());
    try t.expectEqual(InitStorage.denied, initStorage(list.slice()));
    host.Binds = &.{ "/var/run/docker.sock:/var/run/docker.sock", "/proc:/host/proc:ro" };
    try t.expectError(error.ConflictingMounts, imageMounts(host, null, true));
}

test "monitor binds require fixed read-only views and no project export" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "none", .Binds = &.{
        "/sys/:/host/sys:ro",
        "/var/run/docker.sock:/var/run/docker.sock:ro",
        "/sys/fs/cgroup:/host/sys/fs/cgroup:ro",
        "/proc:/host/proc:ro",
    } };
    const list = try imageMounts(host, null, false);
    try t.expectEqual(4, list.len);
    for (list.slice()) |entry| {
        try t.expect(entry.source == .guest and entry.read_only and entry.no_copy);
        try t.expectEqual(entry.file, Guest.parse(entry.name).? == .socket);
    }
    host.Binds = &.{"/proc:/host/proc"};
    try t.expectError(error.ReadOnlyMonitor, imageMounts(host, null, false));
    host.Binds = &.{"/proc:/host/other:ro"};
    try t.expectError(error.InvalidVolumeTarget, imageMounts(host, null, false));
    host.Binds = &.{"/proc/1:/host/proc:ro"};
    try t.expectError(error.UnsupportedMount, imageMounts(host, null, false));
    host.Binds = &.{ "/proc:/host/proc:ro", "cache:/host" };
    try t.expectError(error.ConflictingMounts, imageMounts(host, null, true));
}

test "managed local binds stay separate from host grants and named volumes" {
    const t = std.testing;
    var access = std.atomic.Value(u8).init(2);
    const project = Project{ .access = &access, .path = "", .managed_home = "/Users/test", .writable = true };
    var host = HostConfig{ .NetworkMode = "none", .Binds = &.{"/etc/pihole/:/data:ro"} };
    const item = (try imageMount(host, project, true)).?;
    try t.expect(item.source == .local_create and item.read_only and item.no_copy);
    try t.expectEqualStrings("/etc/pihole", item.name);
    try t.expectError(error.NoVolumeDisk, imageMount(host, project, false));
    host.Binds = &.{"/Users/test/.wick:/state"};
    try t.expectError(error.PrivateRuntimeDirectory, imageMount(host, project, true));
    host.Binds = &.{"/etc/../escape:/state"};
    try t.expectError(error.NoExport, imageMount(host, project, true));
    host.Binds = null;
    host.Mounts = &.{.{ .Type = "bind", .Source = "/opt/data", .Target = "/data" }};
    try t.expect((try imageMount(host, project, true)).?.source == .local);
}
