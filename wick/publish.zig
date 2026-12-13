// Docker Engine v1.52 ContainerCreate, HostConfig.PortBindings.
const std = @import("std");
const HostConfig = @import("mount.zig").HostConfig;
pub const Binding = struct { host: u16, guest: u16 };

fn port(text: []const u8) !u16 {
    if (text.len == 0 or text.len > 5 or text[0] == '0') return error.InvalidPort;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
    return std.fmt.parseInt(u16, text, 10) catch return error.InvalidPort;
}

pub fn parse(host: HostConfig, allowed: bool) !?Binding {
    if (host.PublishAllPorts) return error.UnsupportedPublish;
    var ports = host.PortBindings orelse return null;
    if (ports != .object) return error.InvalidBindings;
    if (ports.object.count() == 0) return null;
    if (!allowed or ports.object.count() != 1) return error.UnsupportedPublish;
    const key = ports.object.keys()[0];
    if (!std.mem.endsWith(u8, key, "/tcp")) return error.UnsupportedProtocol;
    const list = ports.object.values()[0];
    if (list != .array or list.array.items.len != 1) return error.InvalidBindings;
    const entry = list.array.items[0];
    if (entry != .object or entry.object.count() != 2) return error.InvalidBindings;
    const ip = entry.object.get("HostIp") orelse return error.MissingAddress;
    const number = entry.object.get("HostPort") orelse return error.MissingPort;
    if (ip != .string or !std.mem.eql(u8, ip.string, "127.0.0.1")) return error.NotLoopback;
    if (number != .string) return error.InvalidPort;
    return .{ .guest = try port(key[0 .. key.len - 4]), .host = try port(number.string) };
}

// Engine v1.52 ContainerList and ContainerInspect.NetworkSettings.Ports.
pub const ListPort = struct {
    IP: []const u8 = "127.0.0.1",
    Type: []const u8 = "tcp",
    PublicPort: u16,
    PrivatePort: u16,
};

pub const Ports = struct {
    binding: ?Binding,

    pub fn jsonStringify(self: Ports, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        if (self.binding) |b| {
            var key: [9]u8 = undefined;
            var port_text: [5]u8 = undefined;
            try writer.objectField(std.fmt.bufPrint(&key, "{d}/tcp", .{b.guest}) catch unreachable);
            const number = std.fmt.bufPrint(&port_text, "{d}", .{b.host}) catch unreachable;
            try writer.write(.{.{ .HostIp = "127.0.0.1", .HostPort = number }});
        }
        try writer.endObject();
    }
};

test "only explicit loopback TCP publishing is accepted on a networked image" {
    const allocator = std.testing.allocator;
    const config = try std.json.parseFromSlice(HostConfig, allocator,
        \\{"NetworkMode":"default","PortBindings":{"80/tcp":[{"HostIp":"127.0.0.1","HostPort":"8080"}]}}
    , .{});
    defer config.deinit();
    const binding = (try parse(config.value, true)).?;
    try std.testing.expectEqual(Binding{ .guest = 80, .host = 8080 }, binding);
    try std.testing.expectError(error.UnsupportedPublish, parse(config.value, false));
    for ([_][]const u8{ "", "0", "-1", "65536", "1_2", "01", "*", " 80" }) |text| {
        try std.testing.expectError(error.InvalidPort, port(text));
    }
    const bad = [_][]const u8{
        \\{"80/tcp":[{"HostIp":"0.0.0.0","HostPort":"8080"}]}
        ,
        \\{"80/udp":[{"HostIp":"127.0.0.1","HostPort":"8080"}]}
        ,
        \\{"80/tcp":[]}
        ,
        \\{"80/tcp":[{},{}]}
        ,
        \\{"80/tcp":[],"81/tcp":[]}
        ,
        \\{"80/tcp":[{"HostIp":"127.0.0.1","HostPort":80}]}
    };
    for (bad) |input| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, input, .{});
        defer parsed.deinit();
        if (parse(.{ .NetworkMode = "default", .PortBindings = parsed.value }, true)) |_| {
            return error.ExpectedRejection;
        } else |_| {}
    }
}
