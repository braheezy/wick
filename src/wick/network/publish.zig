// Docker Engine v1.52 ContainerCreate, HostConfig.PortBindings.
const std = @import("std");
const Exposed = @import("Exposed.zig");
const HostConfig = @import("../container/mount.zig").HostConfig;
pub const Protocol = enum { tcp, udp };
pub const Defaults = [8]?Address;
pub const binding_key = "com.docker.network.bridge.host_binding_ipv4";
// Docker CLI v29.10.2 network create -o and Engine v1.52 NetworkCreate.Options.
pub fn bindingDefault(options: ?std.json.Value) !?Address {
    const map = options orelse return null;
    if (map != .object) return error.UnsupportedNetwork;
    if (map.object.count() == 0) return null;
    if (map.object.count() != 1) return error.UnsupportedNetwork;
    const address = map.object.get(binding_key) orelse return error.UnsupportedNetwork;
    if (address != .string or address.string.len == 0) return error.UnsupportedIP;
    return try Address.parseIp(address.string);
}

pub const Address = enum {
    loopback,
    wildcard,

    pub fn parseIp(value: []const u8) !Address {
        if (value.len == 0 or std.mem.eql(u8, value, "0.0.0.0")) return .wildcard;
        if (std.mem.eql(u8, value, "127.0.0.1")) return .loopback;
        return error.UnsupportedIP;
    }

    pub fn text(self: Address) []const u8 {
        return if (self == .loopback) "127.0.0.1" else "0.0.0.0";
    }

    pub fn bytes(self: Address) [4]u8 {
        return if (self == .loopback) .{ 127, 0, 0, 1 } else @splat(0);
    }
};

// Docker Engine v1.52 PortBinding.HostPort may request an inclusive range.
// Only unresolved host requests carry an interval. Guest relays are concrete.
pub const Range = struct {
    first: u16,
    last: u16,

    pub fn parse(text: []const u8) !Range {
        var parts = std.mem.splitScalar(u8, text, '-');
        const first = try port(parts.first());
        const last = if (parts.next()) |end| try port(end) else first;
        if (parts.next() != null or last < first) return error.InvalidPort;
        return .{ .first = first, .last = last };
    }

    // Cap host bind attempts on the engine lifecycle thread.
    pub fn attempts(self: Range) usize {
        return @min(self.count(), 1024);
    }

    pub fn count(self: Range) usize {
        return @as(usize, self.last) - self.first + 1;
    }
};

pub const Binding = struct {
    range: ?Range = null,
    address: Address = .loopback,
    host: u16,
    guest: u16,
    protocol: Protocol = .tcp,

    pub fn requested(self: Binding, text: []const u8) !Binding {
        var result = self;
        result.host = 0;
        result.range = null;
        if (text.len == 0 or std.mem.eql(u8, text, "0")) return result;
        const span = try Range.parse(text);
        if (span.first == span.last) result.host = span.first else result.range = span;
        return result;
    }

    pub fn hostText(self: Binding, buffer: *[11]u8) []const u8 {
        if (self.range) |span| {
            // Two five-digit u16 values and a hyphen fit exactly.
            const n = std.fmt.printInt(buffer, span.first, 10, .lower, .{});
            buffer[n] = '-';
            const m = std.fmt.printInt(buffer[n + 1 ..], span.last, 10, .lower, .{});
            return buffer[0 .. n + 1 + m];
        }
        if (self.host == 0) return "";
        return buffer[0..std.fmt.printInt(buffer, self.host, 10, .lower, .{})];
    }

    pub fn target(self: Binding) Exposed.Port {
        return .{
            .number = self.guest,
            .protocol = switch (self.protocol) {
                .tcp => .tcp,
                .udp => .udp,
            },
        };
    }

    pub fn key(self: Binding) usize {
        return @as(usize, @backingInt(self.protocol)) * 65536 + self.host;
    }
};

pub fn port(text: []const u8) !u16 {
    if (text.len == 0 or text.len > 5 or text[0] == '0') return error.InvalidPort;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
    return std.fmt.parseInt(u16, text, 10) catch return error.InvalidPort;
}

pub const per_service = 8;
pub const per_pool = 32;
// Assign fixed ports first, then take the lowest available port from
// each interval in order of its last probe. Keep equal deadlines stable.
// Sort indices so inspect and guest relay slots retain declaration order.
pub fn allocationOrder(bindings: []const Binding, indices: []usize) []const usize {
    std.debug.assert(bindings.len <= per_pool and bindings.len <= indices.len);
    for (bindings, 0..) |binding, i| {
        const end = deadline(binding);
        var j = i;
        while (j != 0 and deadline(bindings[indices[j - 1]]) > end) : (j -= 1) {
            indices[j] = indices[j - 1];
        }
        indices[j] = i;
    }
    return indices[0..bindings.len];
}

fn deadline(binding: Binding) usize {
    if (binding.host != 0) return 0;
    const span = binding.range orelse return std.math.maxInt(usize);
    return @as(usize, span.first) + span.attempts() - 1;
}

// Wick Compose snapshot v1 port_hints. Zero means no preference.
// ContainerCreate groups PortBindings by guest port and protocol, so
// transmit hint positions in that same order, including fixed entries.
pub const Hints = [per_service]u16;

pub fn wireHints(bindings: []const Binding, preferred: Hints) Hints {
    std.debug.assert(bindings.len <= per_service);
    var hints: Hints = @splat(0);
    var used: [per_service]bool = @splat(false);
    var count: usize = 0;
    for (bindings, 0..) |key, i| {
        if (used[i]) continue;
        for (bindings[i..], i..) |other, j| {
            if (other.guest != key.guest or other.protocol != key.protocol) continue;
            used[j] = true;
            hints[count] = preferred[j];
            count += 1;
        }
    }
    std.debug.assert(count == bindings.len);
    return hints;
}

pub const Set = struct {
    preferred: Hints = @splat(0),
    entries: [per_service]Binding = @splat(.{ .host = 0, .guest = 0 }),
    len: usize = 0,

    pub fn prefer(self: *Set, hints: Hints) !void {
        for (hints, 0..) |port_number, i| {
            if (port_number == 0) continue;
            if (i >= self.len) return error.InvalidPortHint;
            const span = self.entries[i].range orelse return error.InvalidPortHint;
            if (port_number < span.first or port_number - span.first >= span.attempts())
                return error.InvalidPortHint;
        }
        self.preferred = hints;
    }

    pub fn slice(self: *const Set) []const Binding {
        return self.entries[0..self.len];
    }

    pub fn append(self: *Set, b: Binding) !void {
        if (b.host == 0) return error.InvalidPort;
        return self.request(b);
    }

    // Only a host request may have an unassigned port. Guest settings
    // always contain concrete relay listeners.
    fn request(self: *Set, b: Binding) !void {
        if (self.len == per_service) return error.TooManyPorts;
        if (b.guest == 0) return error.InvalidPort;
        if (b.host != 0 and self.containsBinding(b)) return error.DuplicatePort;
        self.entries[self.len] = b;
        self.len += 1;
    }

    pub fn hasTarget(self: *const Set, target: Exposed.Port) bool {
        for (self.slice()) |binding| if (std.meta.eql(binding.target(), target)) return true;
        return false;
    }

    // -P is explicit authorization for all declared targets without an
    // explicit host binding. Reserve each listener in the existing budget.
    pub fn publishAll(self: *Set, targets: *const Exposed, allowed: bool, fallback: ?Address) !void {
        if (!allowed) return error.UnsupportedPublish;
        for (targets.slice()) |target| {
            if (self.hasTarget(target)) continue;
            const protocol: Protocol = switch (target.protocol) {
                .tcp => .tcp,
                .udp => .udp,
                .sctp => return error.UnsupportedProtocol,
            };
            try self.request(.{
                .address = fallback orelse .wildcard,
                .host = 0,
                .guest = target.number,
                .protocol = protocol,
            });
        }
    }

    pub fn containsBinding(self: *const Set, binding: Binding) bool {
        for (self.slice()) |b| if (b.key() == binding.key()) return true;
        return false;
    }

    pub fn contains(self: *const Set, host: u16) bool {
        for (self.slice()) |b| if (b.host == host) return true;
        return false;
    }

    // Pool routes belong to the slot until its root is discarded. Reserve
    // one separate listener for the pool's shared replica endpoint.
    pub fn relays(self: Set, slot: u16, vip: bool) Set {
        const slots = @import("../transport/slots.zig");
        const base = 20000;
        comptime std.debug.assert(base + slots.max * per_service < 32768);
        std.debug.assert(slot < slots.max);
        std.debug.assert(!vip or self.len <= 1);
        var routes = self;
        routes.preferred = @splat(0);
        for (routes.entries[0..routes.len], 0..) |*b, i| {
            b.range = null;
            b.host = if (vip) base else @intCast(base + 1 + @as(usize, slot) * per_service + i);
        }
        return routes;
    }

    pub fn conflicts(self: *const Set, other: *const Set) bool {
        for (self.slice()) |a| {
            if (a.host != 0 and other.containsBinding(a)) return true;
        }
        return false;
    }
};

pub fn parse(host: HostConfig, allowed: bool) !Set {
    return parseWithDefault(host, allowed, null);
}

pub fn parseWithDefault(host: HostConfig, allowed: bool, fallback: ?Address) !Set {
    if (host.PublishAllPorts and !allowed) return error.UnsupportedPublish;
    const ports = host.PortBindings orelse return .{};
    if (ports != .object) return error.InvalidBindings;
    if (ports.object.count() == 0) return .{};
    if (!allowed or ports.object.count() > per_service) return error.UnsupportedPublish;
    var result = Set{};
    for (ports.object.keys(), ports.object.values()) |key, list| {
        var parts = std.mem.splitScalar(u8, key, '/');
        const target = try port(parts.first());
        const protocol = std.meta.stringToEnum(Protocol, parts.next() orelse "") orelse return error.UnsupportedProtocol;
        if (parts.next() != null) return error.UnsupportedProtocol;
        if (list != .array or list.array.items.len == 0) return error.InvalidBindings;
        for (list.array.items) |entry| {
            if (entry != .object or entry.object.count() != 1 + @as(usize, @intFromBool(entry.object.contains("HostIp")))) return error.InvalidBindings;
            const ip = entry.object.get("HostIp") orelse std.json.Value{ .string = "" };
            const number = entry.object.get("HostPort") orelse return error.MissingPort;
            if (ip != .string) return error.UnsupportedIP;
            if (number != .string) return error.InvalidPort;
            const binding = Binding{ .address = if (ip.string.len == 0) fallback orelse .wildcard else try Address.parseIp(ip.string), .protocol = protocol, .guest = target, .host = 0 };
            try result.request(try binding.requested(number.string));
        }
    }
    return result;
}

// Engine v1.52 ContainerList and ContainerInspect.NetworkSettings.Ports.
pub const ListPort = struct {
    IP: []const u8 = "127.0.0.1",
    Type: []const u8 = "tcp",
    PublicPort: u16 = 0,
    PrivatePort: u16,
};

pub const Ports = struct {
    exposed: []const @import("Exposed.zig").Port = &.{},
    bindings: []const Binding,

    pub fn jsonStringify(self: Ports, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        for (self.bindings, 0..) |b, i| {
            for (self.bindings[0..i]) |prev| {
                if (prev.guest == b.guest and prev.protocol == b.protocol) break;
            } else {
                var key: [10]u8 = undefined;
                var port_text: [11]u8 = undefined;
                const entry = b.target();
                try writer.objectField(try entry.key(&key));
                try writer.beginArray();
                for (self.bindings[i..]) |other| {
                    if (other.guest != b.guest or other.protocol != b.protocol) continue;
                    const number = other.hostText(&port_text);
                    try writer.write(.{ .HostIp = other.address.text(), .HostPort = number });
                }
                try writer.endArray();
            }
        }
        for (self.exposed) |target| {
            for (self.bindings) |binding| {
                if (std.meta.eql(binding.target(), target)) break;
            } else {
                var buffer: [10]u8 = undefined;
                try writer.objectField(try target.key(&buffer));
                try writer.write(null);
            }
        }
        try writer.endObject();
    }
};

test "explicit loopback stays local and invalid publish requests fail" {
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
        \\{"80/tcp":[{"HostIp":"192.0.2.1","HostPort":"8080"}]}
        ,
        \\{"80/sctp":[{"HostIp":"127.0.0.1","HostPort":"8080"}]}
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

test "dynamic loopback requests stay unresolved until start and relays are disjoint" {
    const t = std.testing;
    const config = try std.json.parseFromSlice(HostConfig, t.allocator,
        \\{"NetworkMode":"default","PortBindings":{"8080/tcp":[{"HostIp":"127.0.0.1","HostPort":""},{"HostIp":"127.0.0.1","HostPort":"0"}]}}
    , .{});
    defer config.deinit();
    const requests = try parse(config.value, true);
    try t.expectEqual(2, requests.len);
    try t.expect(!requests.conflicts(&requests));
    try t.expectError(error.UnsupportedPublish, parse(config.value, false));
    var seen = std.StaticBitSet(65536).empty;
    var full = Set{};
    for (0..per_service) |_| try full.request(.{ .guest = 8080, .host = 0 });
    for (0..@import("../transport/slots.zig").max) |index| {
        const routes = full.relays(@intCast(index), false);
        for (routes.slice()) |route| {
            try t.expect(route.host != 0 and !seen.isSet(route.host));
            seen.set(route.host);
        }
    }
    var vip = Set{};
    try vip.append(.{ .host = 9000, .guest = 8080 });
    try t.expect(!seen.isSet(vip.relays(0, true).entries[0].host));
    try t.expectEqual(vip.relays(0, true), vip.relays(1, true));
    try t.expectError(error.InvalidPort, vip.append(.{ .host = 0, .guest = 80 }));
}

test "TCP and UDP with identical numbers are distinct mappings" {
    const t = std.testing;
    var tcp: Set = .{};
    var udp: Set = .{};
    try tcp.append(.{ .host = 5000, .guest = 5000 });
    try udp.append(.{ .host = 5000, .guest = 5000, .protocol = .udp });
    try t.expect(!tcp.conflicts(&udp));
    try tcp.append(udp.entries[0]);
    try t.expect(tcp.conflicts(&udp));
    try t.expectError(error.DuplicatePort, tcp.append(udp.entries[0]));
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, Ports{ .bindings = tcp.slice() }, .{});
    defer t.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, bytes, .{});
    defer parsed.deinit();
    const decoded = try parse(.{ .NetworkMode = "wick", .PortBindings = parsed.value }, true);
    try t.expectEqualSlices(Binding, tcp.slice(), decoded.slice());
}

test "Docker default and explicit wildcard bind all IPv4 interfaces" {
    for ([_][]const u8{ "{\"HostPort\":\"80\"}", "{\"HostIp\":\"\",\"HostPort\":\"80\"}", "{\"HostIp\":\"0.0.0.0\",\"HostPort\":\"80\"}" }, 0..) |item, index| {
        const a = std.testing.allocator;
        const json = try std.fmt.allocPrint(a, "{{\"80/tcp\":[{s}]}}", .{item});
        defer a.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        const set = try parse(.{ .NetworkMode = "default", .PortBindings = parsed.value }, true);
        try std.testing.expectEqual(Address.wildcard, set.entries[0].address);
        const joined = try parseWithDefault(.{ .NetworkMode = "demo", .PortBindings = parsed.value }, true, .loopback);
        const expected: Address = if (index == 2) .wildcard else .loopback;
        try std.testing.expectEqual(expected, joined.entries[0].address);
    }
}

test "publish allocation preserves stable slots and respects effective probe ends" {
    const base = Binding{ .host = 0, .guest = 80 };
    const bindings = [_]Binding{
        base,
        try base.requested("10000-20000"),
        try base.requested("10000-10001"),
        try base.requested("9999"),
        try base.requested("10001-11024"),
        try base.requested("10000-10001"),
    };
    var indices: [per_service]usize = undefined;
    try std.testing.expectEqualSlices(usize, &.{ 3, 2, 5, 1, 4, 0 }, allocationOrder(&bindings, &indices));
}

test "Compose port hints follow grouped Engine bindings and cannot widen a request" {
    const t = std.testing;
    const web = Binding{ .host = 0, .guest = 80 };
    const other = Binding{ .host = 0, .guest = 81 };
    const raw = [_]Binding{ try web.requested("10000-20000"), try other.requested("30000"), try web.requested("40000-40001") };
    const hints = wireHints(&raw, .{ 11023, 0, 40001, 0, 0, 0, 0, 0 });
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, Ports{ .bindings = &raw }, .{});
    defer t.allocator.free(encoded);
    const json = try std.json.parseFromSlice(std.json.Value, t.allocator, encoded, .{});
    defer json.deinit();
    var set = try parse(.{ .NetworkMode = "wick", .PortBindings = json.value }, true);
    try set.prefer(hints);
    try t.expectEqual(40001, set.preferred[1]);
    for ([_]u16{ 9999, 11024, 65535 }) |bad| {
        var invalid = hints;
        invalid[0] = bad;
        try t.expectError(error.InvalidPortHint, set.prefer(invalid));
    }
    for (2..per_service) |i| {
        var invalid = hints;
        invalid[i] = 30000;
        try t.expectError(error.InvalidPortHint, set.prefer(invalid));
    }
    try t.expectEqual(hints, set.preferred);
}

// Explicit binding(s) win over automatic allocation for the same target.
// Exposure by itself serializes as a null network port mapping.
test "publish all respects explicit targets, limits and protocol" {
    const t = std.testing;
    var targets = Exposed{};
    try targets.addSpec("80-81");
    try targets.addSpec("53/udp");
    var bindings = Set{};
    try bindings.append(.{ .host = 8080, .guest = 80 });
    try t.expectError(error.UnsupportedPublish, bindings.publishAll(&targets, false, null));
    try bindings.publishAll(&targets, true, null);
    try t.expectEqual(3, bindings.len);
    try t.expectEqual(Binding{ .host = 8080, .guest = 80 }, bindings.entries[0]);
    try t.expectEqual(Binding{ .address = .wildcard, .host = 0, .guest = 81 }, bindings.entries[1]);
    try t.expectEqual(Binding{ .address = .wildcard, .host = 0, .guest = 53, .protocol = .udp }, bindings.entries[2]);
    var local = Set{};
    try local.publishAll(&targets, true, .loopback);
    for (local.slice()) |entry| try t.expectEqual(Address.loopback, entry.address);
    try targets.addSpec("82/sctp");
    try t.expectError(error.UnsupportedProtocol, bindings.publishAll(&targets, true, null));
    const json = try std.json.Stringify.valueAlloc(t.allocator, Ports{
        .bindings = bindings.slice()[0..1],
        .exposed = targets.slice(),
    }, .{});
    defer t.allocator.free(json);
    try t.expectEqualStrings(
        "{\"80/tcp\":[{\"HostIp\":\"127.0.0.1\",\"HostPort\":\"8080\"}],\"81/tcp\":null,\"53/udp\":null,\"82/sctp\":null}",
        json,
    );
    var many = Exposed{};
    try many.addSpec("1000-1008");
    var fresh = Set{};
    try t.expectError(error.TooManyPorts, fresh.publishAll(&many, true, null));
}
