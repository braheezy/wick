// Docker Engine API v1.52 HostConfig.CapAdd and CapDrop. Linux 6.12.121
// include/uapi/linux/capability.h. Only explicitly reviewed bits cross
// the private launch boundary. No implicit expansion of ALL.
const std = @import("std");
const linux = std.os.linux;
const Str = []const u8;
const Set = @This();
const names = [_]Str{ "NET_ADMIN", "NET_BIND_SERVICE", "SYS_NICE", "SYS_TIME" };
pub const supported_count = names.len;
pub const supported = blk: {
    var result: u32 = 0;
    for (names) |name| result |= bit(name);
    break :blk result;
};

mask: u32 = 0,

fn bit(comptime name: Str) u32 {
    return @as(u32, 1) << @field(linux.CAP, name);
}

pub fn add(self: *Set, raw: Str) !void {
    const value = if (std.ascii.startsWithIgnoreCase(raw, "CAP_")) raw[4..] else raw;
    inline for (names) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) {
            self.mask |= bit(name);
            return;
        }
    }
    return error.UnsupportedCapability;
}

pub fn parse(items: []const Str) !Set {
    if (items.len > 64) return error.TooManyCapabilities;
    var result = Set{};
    for (items) |item| try result.add(item);
    return result;
}

pub fn values(self: Set, buffer: *[supported_count]Str) []const Str {
    std.debug.assert(self.mask & ~supported == 0);
    var count: usize = 0;
    inline for (names) |name| {
        if (self.mask & bit(name) != 0) {
            buffer[count] = name;
            count += 1;
        }
    }
    return buffer[0..count];
}

pub fn jsonStringify(self: Set, writer: *std.json.Stringify) !void {
    var buffer: [supported_count]Str = undefined;
    try writer.write(self.values(&buffer));
}

test "additions normalize aliases, deduplicate and reject unreviewed capabilities" {
    const t = std.testing;
    const set = try parse(&.{ "cap_net_admin", "NET_ADMIN", "sys_nice", "SYS_TIME" });
    try t.expectEqual(@as(u32, 0x02801000), set.mask);
    const json = try std.json.Stringify.valueAlloc(t.allocator, set, .{});
    defer t.allocator.free(json);
    try t.expectEqualStrings("[\"NET_ADMIN\",\"SYS_NICE\",\"SYS_TIME\"]", json);
    for ([_]Str{ "ALL", "SYS_ADMIN", "CAP_CAP_NET_ADMIN", "12", "" }) |name| try t.expectError(error.UnsupportedCapability, parse(&.{name}));
}
