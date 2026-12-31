// Engine API v1.52 ContainerConfig.ExposedPorts. Docker CLI v29.10.2
// opts.go and Moby v28.5.1 daemon/commit.go merge and container_operations.go.
const std = @import("std");
const Str = []const u8;
pub const Protocol = enum { tcp, udp, sctp };
pub const Target = struct {
    number: u16,
    protocol: Protocol,

    pub const key_bytes_max = 5 + 1 + @tagName(Protocol.sctp).len;

    pub fn key(self: Target, buffer: *[key_bytes_max]u8) Str {
        std.debug.assert(self.number != 0);
        return std.fmt.bufPrint(buffer, "{d}/{s}", .{
            self.number, @tagName(self.protocol),
        }) catch @panic("port key exceeds its fixed representation");
    }
};

pub const limit = 64;
pub const Set = struct {
    entries: [limit]Target = @splat(.{ .number = 0, .protocol = .tcp }),
    len: usize = 0,

    pub fn slice(self: *const Set) []const Target {
        return self.entries[0..self.len];
    }

    pub fn contains(self: *const Set, target: Target) bool {
        for (self.slice()) |entry| if (std.meta.eql(entry, target)) return true;
        return false;
    }

    pub fn add(self: *Set, target: Target) !void {
        if (target.number == 0) return error.InvalidPort;
        if (self.contains(target)) return;
        if (self.len == self.entries.len) return error.TooManyExposedPorts;
        self.entries[self.len] = target;
        self.len += 1;
    }

    pub fn addSpec(self: *Set, raw: Str) !void {
        var parts = std.mem.splitScalar(u8, raw, '/');
        var bounds = std.mem.splitScalar(u8, parts.first(), '-');
        const first = try port(bounds.first());
        const last = if (bounds.next()) |end| try port(end) else first;
        if (last < first or bounds.next() != null) return error.InvalidPort;
        const protocol = std.meta.stringToEnum(Protocol, parts.next() orelse "tcp") orelse
            return error.UnsupportedProtocol;
        if (parts.next() != null) return error.UnsupportedProtocol;
        if (@as(usize, last) - first + 1 > limit) return error.TooManyExposedPorts;
        for (first..@as(usize, last) + 1) |number| {
            try self.add(.{ .number = @intCast(number), .protocol = protocol });
        }
    }

    pub fn mergeMap(self: *Set, raw: ?std.json.Value) !void {
        const value = raw orelse return;
        if (value != .object) return error.InvalidExposedPorts;
        if (value.object.count() > limit) return error.TooManyExposedPorts;
        for (value.object.keys(), value.object.values()) |key, entry| {
            if (entry != .null and (entry != .object or entry.object.count() != 0))
                return error.InvalidExposedPorts;
            var parts = std.mem.splitScalar(u8, key, '/');
            const number = try port(parts.first());
            const protocol = std.meta.stringToEnum(Protocol, parts.next() orelse "") orelse
                return error.UnsupportedProtocol;
            if (parts.next() != null) return error.UnsupportedProtocol;
            try self.add(.{ .number = number, .protocol = protocol });
        }
    }

    pub fn jsonStringify(self: Set, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        for (self.slice()) |target| {
            var buffer: [Target.key_bytes_max]u8 = undefined;
            try writer.objectField(target.key(&buffer));
            try writer.write(std.json.Value{ .object = .empty });
        }
        try writer.endObject();
    }
};

pub fn port(text: Str) !u16 {
    if (text.len == 0 or text.len > 5 or text[0] == '0') return error.InvalidPort;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
    return std.fmt.parseInt(u16, text, 10) catch error.InvalidPort;
}

test "bounded exposed ranges and deduplication" {
    const t = std.testing;
    var set = Set{};
    try set.addSpec("80-82");
    try set.addSpec("81/tcp");
    try set.addSpec("80/udp");
    try set.addSpec("65535/sctp");
    try t.expectEqual(5, set.len);
    try t.expect(set.contains(.{ .number = 65535, .protocol = .sctp }));
    try t.expectError(error.TooManyExposedPorts, set.addSpec("1-65535"));
    for ([_]Str{ "0", "65536", "82-80", "80/tcp/udp", "80-" }) |bad| {
        const result = set.addSpec(bad);
        if (result) |_| return error.ExpectedRejection else |_| {}
    }
}
