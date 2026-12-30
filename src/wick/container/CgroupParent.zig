// Docker CLI v29.10.2, cli/command/container/opts.go, cgroup-parent.
// Docker Engine API v1.52, ContainerCreate HostConfig.CgroupParent.
const std = @import("std");
const Parent = @This();

pub const max = 96;
bytes: [max]u8 = @splat(0),
len: u8 = 0,

pub fn parse(raw: []const u8) !Parent {
    if (raw.len > max) return error.InvalidCgroupParent;
    const components_path = std.mem.trimStart(u8, raw, "/");
    if (raw.len - components_path.len > 1) return error.InvalidCgroupParent;
    if (components_path.len != 0) {
        var components = std.mem.splitScalar(u8, components_path, '/');
        var depth: u8 = 0;
        while (components.next()) |name| {
            depth += 1;
            if (depth > 4 or name.len == 0 or std.mem.eql(u8, name, "work") or
                std.mem.startsWith(u8, name, "work-"))
                return error.InvalidCgroupParent;
            for (name) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_')
                    return error.InvalidCgroupParent;
            }
        }
    }
    var result = Parent{ .len = @intCast(raw.len) };
    @memcpy(result.bytes[0..raw.len], raw);
    return result;
}

pub fn get(self: *const Parent) []const u8 {
    std.debug.assert(self.len <= max);
    return self.bytes[0..self.len];
}

pub fn validate(self: *const Parent) !void {
    if (self.len > max) return error.InvalidCgroupParent;
    _ = try parse(self.get());
}

pub fn relative(self: *const Parent) []const u8 {
    return std.mem.trimStart(u8, self.get(), "/");
}

test "cgroup parent paths are bounded and cannot collide with control files or slot leaves" {
    for ([_][]const u8{ "", "/", "team", "/team/build", "one/two/three/four" }) |raw| {
        const parent = try parse(raw);
        try std.testing.expectEqualStrings(raw, parent.get());
        try parent.validate();
    }
    const too_long: [max + 1]u8 = @splat('x');
    const invalid = [_][]const u8{
        "../team",      "/team/..",  "//team", "team/",   "team//build", "work", "team/work-2",
        "cgroup.procs", "a/b/c/d/e", "a\x00b", &too_long,
    };
    for (invalid) |raw| {
        try std.testing.expectError(error.InvalidCgroupParent, parse(raw));
    }
}
