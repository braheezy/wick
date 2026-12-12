// Docker Engine API v1.52 POST /containers/create, HostConfig.Binds and
// HostConfig.Mounts. This fixture exposes exactly one pre-opened export.
const std = @import("std");
const Mount = struct {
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
    Binds: ?[]const []const u8 = null,
    Mounts: ?[]const Mount = null,
    VolumesFrom: ?[]const []const u8 = null,
    Tmpfs: ?std.json.Value = null,
};

pub fn select(host: HostConfig, allowed: ?[]const u8) !bool {
    const binds: []const []const u8 = host.Binds orelse &.{};
    const mounts: []const Mount = host.Mounts orelse &.{};
    if ((host.VolumesFrom != null and host.VolumesFrom.?.len != 0) or host.Tmpfs != null)
        return error.UnsupportedMount;
    if (binds.len == 0 and mounts.len == 0) return false;
    const root = allowed orelse return error.NoExport;
    if (binds.len + mounts.len != 1) return error.ConflictingMounts;
    if (binds.len == 1) {
        const suffix = ":/src:ro";
        if (std.mem.indexOfScalar(u8, root, ':') != null or
            !std.mem.endsWith(u8, binds[0], suffix) or
            !std.mem.eql(u8, binds[0][0 .. binds[0].len - suffix.len], root))
            return error.UnsupportedMount;
    } else {
        const m = mounts[0];
        if (!m.ReadOnly or !std.mem.eql(u8, m.Type, "bind") or
            !std.mem.eql(u8, m.Source, root) or !std.mem.eql(u8, m.Target, "/src") or
            m.BindOptions != null or m.VolumeOptions != null or m.TmpfsOptions != null or
            m.Consistency.len != 0) return error.UnsupportedMount;
    }
    return true;
}

test "only a single explicit read-only export may reach the fixture" {
    var host = HostConfig{ .NetworkMode = "none" };
    try std.testing.expect(!try select(host, "/work"));
    host.Binds = &.{"/work:/src:ro"};
    try std.testing.expect(try select(host, "/work"));
    try std.testing.expectError(error.NoExport, select(host, null));
    for ([_][]const u8{ "/work:/src", "/work:/src:rw", "/other:/src:ro", "/work/../work:/src:ro", "/work:/src/..:ro", "x" }) |bad| {
        host.Binds = &.{bad};
        try std.testing.expectError(error.UnsupportedMount, select(host, "/work"));
    }
    var mounts = [_]Mount{.{ .Type = "bind", .Source = "/work", .Target = "/src", .ReadOnly = true }};
    host.Mounts = &mounts;
    try std.testing.expectError(error.ConflictingMounts, select(host, "/work"));
    host.Binds = null;
    try std.testing.expect(try select(host, "/work"));
    mounts[0].ReadOnly = false;
    try std.testing.expectError(error.UnsupportedMount, select(host, "/work"));
}
