// Compose spec 2109aa20 08-configs.md. Configs are ordinary launch
// metadata. Secret bytes must continue to use runtime_secrets.zig.
const std = @import("std");
const ConfigFile = @This();
const Str = []const u8;
pub const limit = 8;
target: Str,
content: Str,
uid: u32 = 0,
gid: u32 = 0,
mode: u9 = 0o444,

fn beneath(path: Str, parent: Str) bool {
    const rest = std.mem.cutPrefix(u8, path, parent) orelse return false;
    return rest.len == 0 or rest[0] == '/';
}

pub fn overlap(a: Str, b: Str) bool {
    return beneath(a, b) or beneath(b, a);
}

pub fn validate(files: []const ConfigFile, mounts: []const @import("mount.zig").Named, private_tmp: bool) !void {
    if (files.len > limit) return error.TooManyConfigs;
    var remaining: usize = 4096;
    for (files, 0..) |file, index| {
        if (file.uid == std.math.maxInt(u32) or file.gid == std.math.maxInt(u32)) return error.InvalidConfigOwner;
        if (file.content.len > remaining) return error.ConfigTooLarge;
        remaining -= file.content.len;
        const target = file.target;
        if (target.len < 2 or target[0] != '/') return error.InvalidConfigTarget;
        @import("mount.zig").validateSubpath(target[1..]) catch return error.InvalidConfigTarget;
        for ([_]Str{ "/dev", "/proc", "/sys", "/run/secrets", "/etc/hosts", "/etc/resolv.conf", "/etc/hostname", "/etc/passwd", "/etc/group" }) |path| {
            if (overlap(target, path)) return error.InvalidConfigTarget;
        }
        if (private_tmp and overlap(target, "/tmp")) return error.ConflictingMounts;
        for (files[0..index]) |prior| if (overlap(target, prior.target)) return error.ConflictingMounts;
        for (mounts) |mount| if (overlap(target, mount.target)) return error.ConflictingMounts;
    }
}

test "inline configs reject traversal, special files and shadowing" {
    const t = std.testing;
    var files = [_]ConfigFile{.{ .target = "/etc/app/config", .content = "test" }};
    try validate(&files, &.{}, false);
    try t.expectError(error.ConflictingMounts, validate(&files, &.{.{ .name = "data", .target = "/etc/app" }}, false));
    for ([_]Str{ "/proc/1", "/etc/../app", "/run/secrets/key", "/dev/null", "/etc", "relative" }) |path| {
        files[0].target = path;
        try t.expectError(error.InvalidConfigTarget, validate(&files, &.{}, false));
    }
}
