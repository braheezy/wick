// Docker Engine API v1.52 POST /containers/create, HostConfig.Binds and
// HostConfig.Mounts. This fixture exposes exactly one pre-opened export.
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
    AutoRemove: bool = false,
    PortBindings: ?std.json.Value = null,
    PublishAllPorts: bool = false,
    Binds: ?[]const []const u8 = null,
    Mounts: ?[]const Mount = null,
    VolumesFrom: ?[]const []const u8 = null,
    Tmpfs: ?std.json.Value = null,
};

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
