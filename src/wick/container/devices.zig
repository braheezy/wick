// Linux Documentation/admin-guide/devices.txt, character majors 1 and 5.
// Docker Engine v1.52 HostConfig.Devices and DeviceCgroupRules. Only
// declarations equivalent to the fixed guest /dev policy are admissible.
const std = @import("std");
const V = std.json.Value;
const Str = []const u8;
const eq = std.mem.eql;

pub const nodes = [_]struct { path: [:0]const u8, major: u8 = 1, minor: u8 }{
    .{ .path = "/dev/tty", .major = 5, .minor = 0 },
    .{ .path = "/dev/null", .minor = 3 },
    .{ .path = "/dev/zero", .minor = 5 },
    .{ .path = "/dev/random", .minor = 8 },
    .{ .path = "/dev/urandom", .minor = 9 },
};

pub fn allowed(source: Str, target: Str, access: Str) bool {
    if (!eq(u8, source, target) or !eq(u8, access, "rwm")) return false;
    for (nodes) |node| if (eq(u8, source, node.path)) return true;
    return false;
}

pub fn rule(text: Str) bool {
    inline for (nodes) |node| {
        const expected = std.fmt.comptimePrint("c {d}:{d} rwm", .{ node.major, node.minor });
        if (eq(u8, text, expected)) return true;
    }
    return false;
}

pub fn textField(v: V, key: Str) ?Str {
    if (v != .object) return null;
    const field = v.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

pub fn accepts(host: @import("mount.zig").HostConfig, image: bool) bool {
    const mappings = host.Devices orelse &.{};
    const rules = host.DeviceCgroupRules orelse &.{};
    if (mappings.len > nodes.len or rules.len > nodes.len) return false;
    if (!image and (mappings.len != 0 or rules.len != 0)) return false;
    for (rules) |item| if (!rule(item)) return false;
    for (mappings) |item| {
        if (item != .object or item.object.count() != 3) return false;
        const source = textField(item, "PathOnHost") orelse return false;
        const target = textField(item, "PathInContainer") orelse return false;
        const access = textField(item, "CgroupPermissions") orelse return false;
        if (!allowed(source, target, access)) return false;
    }
    return true;
}

test "device declarations cannot widen the guest device allowlist" {
    const t = std.testing;
    try t.expect(!rule("c 1:* rwm"));
    try t.expect(!rule("b 1:3 rwm"));
    try t.expect(!allowed("/dev/zero", "/dev/null", "rwm"));
    try t.expect(!allowed("/dev/null", "/dev/null", "r"));
    try t.expect(!allowed("/dev/mem", "/dev/mem", "rwm"));
    try t.expect(rule("c 5:0 rwm"));
}
