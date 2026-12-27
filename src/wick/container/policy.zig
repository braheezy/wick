// Docker Engine API v1.52 POST /containers/create, Config and HostConfig.
// The image launcher always drops privileges, including for custom users.
const std = @import("std");
const Host = @import("mount.zig").HostConfig;
const Str = []const u8;
pub const user = @import("identity.zig").fallback;

fn defaultsOnly(mode: Str) bool {
    return mode.len == 0 or std.mem.eql(u8, mode, "private");
}

pub fn accepts(host: Host, identity: Str, image: bool) bool {
    if (host.Privileged or (host.ReadonlyRootfs and !image)) return false;
    if (host.CapAdd) |items| {
        if (items.len != 0 and !image) return false;
        _ = @import("capabilities.zig").parse(items) catch return false;
    }
    const lists = .{
        host.GroupAdd,
        host.Devices,
        host.DeviceRequests,
        host.DeviceCgroupRules,
    };
    inline for (lists) |list| {
        if (list) |items| {
            if (items.len != 0) return false;
        }
    }
    if (!defaultsOnly(host.PidMode) or !defaultsOnly(host.IpcMode) or
        !defaultsOnly(host.UTSMode) or host.UsernsMode.len != 0 or host.CgroupnsMode.len != 0)
    {
        return false;
    }
    if (host.Sysctls) |map| {
        if (map != .object or map.object.count() != 0) return false;
    }
    if (identity.len != 0) {
        if (!image) return false;
        _ = @import("identity.zig").Spec.parse(identity) catch return false;
    }
    const drops: []const Str = host.CapDrop orelse &.{};
    if (drops.len > 1) return false;
    if (drops.len == 1 and (!image or !std.ascii.eqlIgnoreCase(drops[0], "ALL"))) return false;
    const opts: []const Str = host.SecurityOpt orelse &.{};
    if (opts.len == 0) return true;
    if (!image or opts.len != 1) return false;
    return std.mem.eql(u8, opts[0], "no-new-privileges") or
        std.mem.eql(u8, opts[0], "no-new-privileges=true");
}

test "image policy accepts only requests matching enforced restrictions" {
    const t = std.testing;
    var host = Host{
        .NetworkMode = "none",
        .CapDrop = &.{"ALL"},
        .SecurityOpt = &.{"no-new-privileges=true"},
    };
    try t.expect(accepts(host, user, true));
    host.ReadonlyRootfs = true;
    try t.expect(accepts(host, user, true));
    try t.expect(!accepts(.{ .NetworkMode = "none", .ReadonlyRootfs = true }, "", false));
    try t.expect(!accepts(host, "0", true));
    try t.expect(!accepts(host, "", false));
    host.SecurityOpt = &.{ "no-new-privileges", "seccomp=unconfined" };
    try t.expect(!accepts(host, "", true));
    host.SecurityOpt = null;
    inline for (.{ "PidMode", "IpcMode", "UTSMode", "UsernsMode", "CgroupnsMode" }) |field| {
        var changed = host;
        @field(changed, field) = "host";
        try t.expect(!accepts(changed, "", true));
    }
}
