// Engine API v1.52 Config.ExposedPorts and NetworkSettings.Ports.
// Compose v5.8.1 pkg/compose/create.go buildContainerPorts.
const std = @import("std");
const publish = @import("publish.zig");
const Self = @This();
pub const limit = 128;
pub const Port = struct {
    number: u16,
    protocol: publish.Protocol,

    pub fn key(self: Port, buf: *[9]u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{d}/{s}", .{ self.number, @tagName(self.protocol) }) catch return error.WriteFailed;
    }

    pub fn published(self: Port, bindings: []const publish.Binding) bool {
        for (bindings) |b| if (b.guest == self.number and b.protocol == self.protocol) return true;
        return false;
    }

    fn less(_: void, a: Port, b: Port) bool {
        if (a.number != b.number) return a.number < b.number;
        return @backingInt(a.protocol) < @backingInt(b.protocol);
    }
};

// Only the initialized prefix is exposed by slice().
entries: [limit]Port = @splat(.{ .number = 0, .protocol = .tcp }),
len: usize = 0,

pub fn slice(self: *const Self) []const Port {
    return self.entries[0..self.len];
}

fn add(self: *Self, number: u16, protocol: publish.Protocol) !void {
    for (self.slice()) |item| if (item.number == number and item.protocol == protocol) return;
    if (self.len == limit) return error.TooManyExposedPorts;
    self.entries[self.len] = .{ .number = number, .protocol = protocol };
    self.len += 1;
}

fn merge(self: *Self, bindings: []const publish.Binding) !void {
    for (bindings) |b| try self.add(b.guest, b.protocol);
    std.mem.sort(Port, self.entries[0..self.len], {}, Port.less);
}

pub fn fromService(service: std.json.ObjectMap, ports: ?publish.Ports) !Self {
    var result = Self{};
    if (service.get("expose")) |items| {
        for (items.array.items) |item| {
            var parts = std.mem.splitScalar(u8, item.string, '/');
            const span = try publish.Range.parse(parts.first());
            const protocol = std.meta.stringToEnum(publish.Protocol, parts.next() orelse "tcp") orelse return error.UnsupportedProtocol;
            if (span.count() > limit) return error.TooManyExposedPorts;
            for (0..span.count()) |offset| try result.add(span.first + @as(u16, @intCast(offset)), protocol);
        }
    }
    try result.merge(if (ports) |p| p.bindings else &.{});
    return result;
}

pub fn parse(value: ?std.json.Value, bindings: []const publish.Binding) !Self {
    return parseMap(value, bindings, false);
}

fn parseMap(value: ?std.json.Value, bindings: []const publish.Binding, image: bool) !Self {
    var result = Self{};
    if (value) |map| {
        if (map != .object or map.object.count() > limit) return error.InvalidExposedPorts;
        for (map.object.keys(), map.object.values()) |name, entry| {
            if (entry != .object or entry.object.count() != 0) return error.InvalidExposedPorts;
            var parts = std.mem.splitScalar(u8, name, '/');
            const number = try publish.port(parts.first());
            const name_protocol = parts.next() orelse if (image) "tcp" else return error.InvalidExposedPorts;
            const protocol = std.meta.stringToEnum(publish.Protocol, name_protocol) orelse return error.InvalidExposedPorts;
            if (parts.next() != null) return error.InvalidExposedPorts;
            try result.add(number, protocol);
        }
    }
    try result.merge(bindings);
    return result;
}

// OCI Image Spec v1.1.1 config.md, config.ExposedPorts. Copy only
// numeric targets before the image configuration arena is released.
pub fn inherit(self: *Self, value: ?std.json.Value) !void {
    const image = try parseMap(value orelse return, &.{}, true);
    var combined = self.*;
    for (image.slice()) |entry| try combined.add(entry.number, entry.protocol);
    std.mem.sort(Port, combined.entries[0..combined.len], {}, Port.less);
    self.* = combined;
}

pub fn jsonStringify(self: Self, writer: *std.json.Stringify) !void {
    try writer.beginObject();
    for (self.slice()) |entry| {
        var buf: [9]u8 = undefined;
        try writer.objectField(try entry.key(&buf));
        try writer.beginObject();
        try writer.endObject();
    }
    try writer.endObject();
}

test "image targets respect the combined limit without partial merges" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var targets = Self{};
    for (1..limit) |number| try targets.add(@intCast(number), .tcp);
    const image = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"53/udp":{},"65535/tcp":{}}
    , .{});
    try t.expectError(error.TooManyExposedPorts, targets.inherit(image));
    try t.expectEqual(limit - 1, targets.len);
    try targets.add(65535, .tcp);
    try t.expectError(error.TooManyExposedPorts, targets.inherit(image));
    var buf: [9]u8 = undefined;
    try t.expectEqualStrings("65535/tcp", try targets.entries[limit - 1].key(&buf));
}
