// Docker Engine v1.52 ContainerCreate, HostConfig.PortBindings.
const std = @import("std");
const HostConfig = @import("../container/mount.zig").HostConfig;
pub const Binding = struct { host: u16, guest: u16 };

fn port(text: []const u8) !u16 {
    if (text.len == 0 or text.len > 5 or text[0] == '0') return error.InvalidPort;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
    return std.fmt.parseInt(u16, text, 10) catch return error.InvalidPort;
}

pub const per_service = 8;
pub const per_pool = 32;
pub const Set = struct {
    entries: [per_service]Binding = @splat(.{ .host = 0, .guest = 0 }),
    len: usize = 0,

    pub fn slice(self: *const Set) []const Binding {
        return self.entries[0..self.len];
    }

    pub fn append(self: *Set, b: Binding) !void {
        if (self.len == per_service) return error.TooManyPorts;
        if (b.host == 0 or b.guest == 0) return error.InvalidPort;
        for (self.slice()) |prev| if (prev.host == b.host) return error.DuplicatePort;
        self.entries[self.len] = b;
        self.len += 1;
    }

    pub fn conflicts(self: *const Set, other: *const Set) bool {
        for (self.slice()) |a| {
            for (other.slice()) |b| if (a.host == b.host) return true;
        }
        return false;
    }
};

pub fn parse(host: HostConfig, allowed: bool) !Set {
    if (host.PublishAllPorts) return error.UnsupportedPublish;
    const ports = host.PortBindings orelse return .{};
    if (ports != .object) return error.InvalidBindings;
    if (ports.object.count() == 0) return .{};
    if (!allowed or ports.object.count() > per_service) return error.UnsupportedPublish;
    var result = Set{};
    for (ports.object.keys(), ports.object.values()) |key, list| {
        const raw = std.mem.cutSuffix(u8, key, "/tcp") orelse return error.UnsupportedProtocol;
        const target = try port(raw);
        if (list != .array or list.array.items.len == 0) return error.InvalidBindings;
        for (list.array.items) |entry| {
            if (entry != .object or entry.object.count() != 2) return error.InvalidBindings;
            const ip = entry.object.get("HostIp") orelse return error.MissingAddress;
            const number = entry.object.get("HostPort") orelse return error.MissingPort;
            if (ip != .string or !std.mem.eql(u8, ip.string, "127.0.0.1")) return error.NotLoopback;
            if (number != .string) return error.InvalidPort;
            try result.append(.{ .guest = target, .host = try port(number.string) });
        }
    }
    return result;
}

// Engine v1.52 ContainerList and ContainerInspect.NetworkSettings.Ports.
pub const ListPort = struct {
    IP: []const u8 = "127.0.0.1",
    Type: []const u8 = "tcp",
    PublicPort: u16,
    PrivatePort: u16,
};

pub const Ports = struct {
    bindings: []const Binding,

    pub fn jsonStringify(self: Ports, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        for (self.bindings, 0..) |b, i| {
            for (self.bindings[0..i]) |prev| {
                if (prev.guest == b.guest) break;
            } else {
                var key: [9]u8 = undefined;
                var port_text: [5]u8 = undefined;
                try writer.objectField(std.fmt.bufPrint(&key, "{d}/tcp", .{b.guest}) catch unreachable);
                try writer.beginArray();
                for (self.bindings[i..]) |other| {
                    if (other.guest != b.guest) continue;
                    const number = std.fmt.bufPrint(&port_text, "{d}", .{other.host}) catch unreachable;
                    try writer.write(.{ .HostIp = "127.0.0.1", .HostPort = number });
                }
                try writer.endArray();
            }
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
    const binding = (try parse(config.value, true)).entries[0];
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

test "group aliases by target and bound total host listeners" {
    const t = std.testing;
    var bindings = Set{};
    for (0..per_service) |i| {
        try bindings.append(.{ .host = @intCast(8000 + i), .guest = 80 });
    }
    try t.expectError(error.TooManyPorts, bindings.append(.{ .host = 9000, .guest = 90 }));
    const json = try std.json.Stringify.valueAlloc(t.allocator, Ports{ .bindings = bindings.slice() }, .{});
    defer t.allocator.free(json);
    const value = try std.json.parseFromSlice(std.json.Value, t.allocator, json, .{});
    defer value.deinit();
    const decoded = try parse(.{ .NetworkMode = "wick", .PortBindings = value.value }, true);
    try t.expectEqual(bindings, decoded);
    var other = Set{};
    try other.append(.{ .host = 8000, .guest = 81 });
    try t.expect(other.conflicts(&bindings));
    try t.expectError(error.DuplicatePort, other.append(.{ .host = 8000, .guest = 82 }));
}
