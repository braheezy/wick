// Linux 6.12.121 Documentation/networking/{ip-sysctl,sysctl-net}.rst.
// Only per-netns integer controls. Never construct paths from client input.
const std = @import("std");
const Self = @This();
const Rule = struct {
    name: []const u8,
    path: [*:0]const u8,
    min: u32,
    max: u32,
};

fn rule(comptime name: anytype, min: u32, max: u32) Rule {
    var path = name[0..name.len].*;
    for (&path) |*c| {
        if (c.* == '.') c.* = '/';
    }
    return .{ .name = name, .path = "/mnt/sys/" ++ path, .min = min, .max = max };
}

pub const port_range = rule("net.ipv4.ip_local_port_range", 1, 65535);
pub const rules = [_]Rule{
    rule("net.ipv4.ip_unprivileged_port_start", 0, 65535),
    rule("net.core.somaxconn", 1, 65535),
    rule("net.ipv4.tcp_keepalive_time", 1, 32767),
    rule("net.ipv4.tcp_keepalive_intvl", 1, 32767),
    rule("net.ipv4.tcp_keepalive_probes", 1, 127),
    rule("net.ipv4.tcp_fin_timeout", 1, 32767),
    rule("net.ipv4.ip_nonlocal_bind", 0, 1),
    rule("net.ipv4.tcp_tw_reuse", 0, 2),
    rule("net.ipv4.tcp_syn_retries", 1, 127),
    rule("net.ipv4.tcp_synack_retries", 0, 127),
    rule("net.ipv4.tcp_retries2", 0, 127),
    rule("net.ipv4.tcp_max_syn_backlog", 1, 65535),
    rule("net.ipv4.tcp_slow_start_after_idle", 0, 1),
};
values: [rules.len]?u32 = @splat(null),

range: ?[2]u16 = null,

fn decimal(text: []const u8) !u32 {
    if (text.len == 0 or text.len > 5) return error.InvalidSysctlValue;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidSysctlValue;
    return std.fmt.parseUnsigned(u32, text, 10) catch error.InvalidSysctlValue;
}

fn ports(text: []const u8) ![2]u16 {
    if (text.len > 32) return error.InvalidSysctlValue;
    var fields = std.mem.tokenizeAny(u8, text, " \t");
    const low = try decimal(fields.next() orelse return error.InvalidSysctlValue);
    const high = try decimal(fields.next() orelse return error.InvalidSysctlValue);
    if (fields.next() != null or low < port_range.min or high > port_range.max or low > high)
        return error.InvalidSysctlValue;
    return .{ @intCast(low), @intCast(high) };
}

pub fn parse(map: std.json.Value) !Self {
    if (map != .object or map.object.count() > rules.len + 1) return error.InvalidSysctls;
    var result: Self = .{};
    for (map.object.keys(), map.object.values()) |key, item| {
        if (item != .string) return error.InvalidSysctlValue;
        if (std.mem.eql(u8, key, port_range.name)) {
            result.range = try ports(item.string);
            continue;
        }
        const n = try decimal(item.string);
        for (rules, 0..) |setting, i| {
            if (!std.mem.eql(u8, setting.name, key)) continue;
            if (n < setting.min or n > setting.max) return error.InvalidSysctlValue;
            result.values[i] = n;
            break;
        } else return error.UnsupportedSysctl;
    }
    if (result.range) |pair| {
        if ((result.values[0] orelse 0) > pair[0]) return error.InvalidSysctlValue;
    }
    return result;
}

pub fn jsonStringify(self: Self, writer: anytype) !void {
    try writer.beginObject();
    for (rules, self.values) |setting, value| {
        if (value) |n| {
            var buf: [10]u8 = undefined;
            try writer.objectField(setting.name);
            try writer.write(std.fmt.bufPrint(&buf, "{d}", .{n}) catch return error.WriteFailed);
        }
    }
    if (self.range) |pair| {
        var buf: [11]u8 = undefined;
        try writer.objectField(port_range.name);
        try writer.write(std.fmt.bufPrint(&buf, "{d} {d}", .{ pair[0], pair[1] }) catch return error.WriteFailed);
    }
    try writer.endObject();
}

test "private TCP settings and coordinated ephemeral range survive inspect" {
    const t = std.testing;
    const input =
        \\{"net.ipv4.ip_unprivileged_port_start":"40000","net.ipv4.ip_local_port_range":"40000 65535",
        \\ "net.ipv4.tcp_tw_reuse":"2","net.ipv4.tcp_syn_retries":"5","net.ipv4.tcp_synack_retries":"4",
        \\ "net.ipv4.tcp_retries2":"10","net.ipv4.tcp_max_syn_backlog":"2048","net.ipv4.tcp_slow_start_after_idle":"0"}
    ;
    const map = try std.json.parseFromSlice(std.json.Value, t.allocator, input, .{});
    defer map.deinit();
    const settings = try parse(map.value);
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, settings, .{});
    defer t.allocator.free(encoded);
    const inspected = try std.json.parseFromSlice(std.json.Value, t.allocator, encoded, .{});
    defer inspected.deinit();
    for (map.value.object.keys(), map.value.object.values()) |key, value| {
        try t.expectEqualStrings(value.string, inspected.value.object.get(key).?.string);
    }
    try t.expectEqual([2]u16{ 1, 65535 }, try ports("1\t65535"));
    for ([_][]const u8{ "", "0 2", "1", "2 1", "1 65536", "1 2 3", "1\n2", "1_2 20", "-1 5" }) |bad|
        try t.expectError(error.InvalidSysctlValue, ports(bad));
}
