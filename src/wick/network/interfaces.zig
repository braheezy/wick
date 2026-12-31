// Linux v6.12.121 include/uapi/linux/if.h IFNAMSIZ and net/core/dev.c
// dev_valid_name. Keep ioctl aliases and printf-style kernel templates out.
const std = @import("std");
const Str = []const u8;

pub fn check(name: Str) !void {
    if (name.len == 0 or name.len > 15 or std.mem.eql(u8, name, "lo") or
        std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidInterfaceName;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return error.InvalidInterfaceName;
}

pub fn validate(names: []const Str, membership: u8, ipam: bool) !void {
    if (names.len > 8) return error.InvalidInterfaceName;
    for (names, 0..) |name, lane| {
        if (name.len == 0) continue;
        try check(name);
        if (membership & (@as(u8, 1) << @intCast(lane)) == 0) return error.InvalidInterfaceName;
        if (ipam and name.len > 13) return error.InvalidInterfaceName;
        if (name.len == 4 and std.mem.startsWith(u8, name, "svc") and
            name[3] >= '0' and name[3] <= '7' and name[3] - '0' != lane) return error.ReservedInterfaceName;
        for (names[0..lane]) |other| if (std.mem.eql(u8, other, name)) return error.DuplicateInterfaceName;
    }
}

test "interface names are bounded, unique and attached" {
    const t = std.testing;
    try validate(&.{ "", "eth0" }, 2, false);
    for ([_]Str{ "lo", "..", "eth%d", "a/b", "eth0:0", "abcdefghijklmnop", "a\x00b" }) |name|
        try t.expectError(error.InvalidInterfaceName, check(name));
    try t.expectError(error.InvalidInterfaceName, validate(&.{"eth0"}, 2, false));
    try t.expectError(error.DuplicateInterfaceName, validate(&.{ "eth0", "eth0" }, 3, false));
    try t.expectError(error.ReservedInterfaceName, validate(&.{"svc1"}, 1, false));
}

// Keep Wick's bridge and generated peer addresses (02:00:xx:xx:01:xx)
// reserved. Static addresses must be unicast.
pub const Mac = [6]u8;
pub const empty: Mac = @splat(0);
pub const Macs = [8]Mac;
pub fn parse(text: Str) !Mac {
    if (text.len != 17) return error.InvalidMacAddress;
    var mac: Mac = empty;
    for (&mac, 0..) |*byte, i| {
        if (i != 0 and text[3 * i - 1] != ':') return error.InvalidMacAddress;
        const pair = text[3 * i ..][0..2];
        if (!std.ascii.isHex(pair[0]) or !std.ascii.isHex(pair[1])) return error.InvalidMacAddress;
        byte.* = try std.fmt.parseInt(u8, pair, 16);
    }
    if (mac[0] & 1 != 0 or std.mem.eql(u8, &mac, &empty)) return error.InvalidMacAddress;
    if (mac[0] == 2 and mac[1] == 0 and mac[4] == 1) return error.ReservedMacAddress;
    return mac;
}

pub fn formatMac(mac: Mac) [17]u8 {
    var result: [17]u8 = @splat(':');
    const hex = std.fmt.bytesToHex(mac, .lower);
    for (0..mac.len) |i| @memcpy(result[3 * i ..][0..2], hex[2 * i ..][0..2]);
    return result;
}

pub fn addresses(values: []const Str, membership: u8) !Macs {
    var result: Macs = @splat(empty);
    if (values.len > result.len) return error.InvalidMacAddress;
    for (values, 0..) |text, lane| {
        if (text.len == 0) continue;
        if (membership & (@as(u8, 1) << @intCast(lane)) == 0) return error.InvalidMacAddress;
        result[lane] = try parse(text);
    }
    return result;
}

pub fn overlaps(a: *const Macs, b: *const Macs) bool {
    for (a, b) |left, right| if (!std.mem.eql(u8, &left, &empty) and std.mem.eql(u8, &left, &right)) return true;
    return false;
}

test "static MAC addresses cannot impersonate the bridge or collide on one lane" {
    const t = std.testing;
    const mac = "02:42:ac:11:00:02";
    const first = try addresses(&.{mac}, 1);
    try t.expectEqualStrings(mac, &formatMac(first[0]));
    const second = try addresses(&.{ "", mac }, 2);
    try t.expect(overlaps(&first, &first));
    try t.expect(!overlaps(&first, &second));
    try t.expectError(error.ReservedMacAddress, parse("02:00:00:00:01:01"));
    for ([_]Str{ "ff:ff:ff:ff:ff:ff", "00:00:00:00:00:00", "02:4g:ac:11:00:02", "02:42:ac:11:00" }) |bad| try t.expectError(error.InvalidMacAddress, parse(bad));
}
