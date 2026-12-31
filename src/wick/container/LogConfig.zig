// Engine API v1.52 HostConfig.LogConfig and Compose spec 2109aa20
// 05-services.md logging. Keep validated spelling for inspect and hashes.
// The engine retains payload bytes in a bounded session ring.
const std = @import("std");
const Config = @This();
const Str = []const u8;
const Value = std.json.Value;

pub const Wire = struct {
    Type: Str = "",
    Config: ?Value = null,
};

driver: enum { local, @"json-file", none } = .@"json-file",
blocking: bool = false,
compression_text: [5]u8 = @splat(0),
size: u64 = 0,
files: u32 = 1,
size_text: [32]u8 = @splat(0),
files_text: [10]u8 = @splat(0),

pub fn parse(wire: Wire) !Config {
    var result: Config = .{};
    if (wire.Type.len != 0) result.driver = std.meta.stringToEnum(@TypeOf(result.driver), wire.Type) orelse return error.UnsupportedLogDriver;
    if (result.driver == .local) {
        result.files = 5;
        result.size = 20 * 1024 * 1024;
    }
    const options = wire.Config orelse return result;
    if (options != .object) return error.InvalidLogOption;
    for (options.object.keys(), options.object.values()) |key, value| {
        if (result.driver == .none or value != .string) return error.InvalidLogOption;
        try result.option(key, value.string);
    }
    return result;
}

fn option(self: *Config, key: Str, value: Str) !void {
    if (std.mem.eql(u8, key, "max-size")) {
        if (value.len == 0 or value.len > self.size_text.len) return error.InvalidLogOption;
        self.size = @import("Limits.zig").memory(value) catch return error.InvalidLogOption;
        if (self.size == 0 or self.size > std.math.maxInt(i64)) return error.InvalidLogOption;
        @memcpy(self.size_text[0..value.len], value);
    } else if (std.mem.eql(u8, key, "max-file")) {
        if (value.len == 0 or value.len > self.files_text.len or std.mem.indexOfNone(u8, value, "0123456789") != null)
            return error.InvalidLogOption;
        self.files = std.fmt.parseInt(u32, value, 10) catch return error.InvalidLogOption;
        if (self.files == 0) return error.InvalidLogOption;
        @memcpy(self.files_text[0..value.len], value);
    } else if (std.mem.eql(u8, key, "mode")) {
        // Moby API v1.57.0 types/container/hostconfig.go LogModeBlocking.
        // Logs.append retains output synchronously before acknowledging it.
        if (!std.mem.eql(u8, value, "blocking")) return error.UnsupportedLogOption;
        self.blocking = true;
    } else if (std.mem.eql(u8, key, "compress")) {
        // Moby v28.5.1 daemon/logger/{local/local,jsonfilelog/jsonfilelog}.go
        // use strconv.ParseBool. Wick only stores uncompressed segments.
        for ([_]Str{ "0", "f", "F", "false", "False", "FALSE" }) |off| {
            if (!std.mem.eql(u8, off, value)) continue;
            @memcpy(self.compression_text[0..value.len], value);
            return;
        }
        return error.UnsupportedLogOption;
    } else return error.UnsupportedLogOption;
}

pub fn jsonStringify(self: Config, writer: *std.json.Stringify) !void {
    try writer.beginObject();
    try writer.objectField("Type");
    try writer.write(@tagName(self.driver));
    try writer.objectField("Config");
    try writer.beginObject();
    if (self.blocking) {
        try writer.objectField("mode");
        try writer.write("blocking");
    }
    if (self.compression_text[0] != 0) {
        try writer.objectField("compress");
        try writer.write(std.mem.sliceTo(&self.compression_text, 0));
    }
    if (self.size_text[0] != 0) {
        try writer.objectField("max-size");
        try writer.write(std.mem.sliceTo(&self.size_text, 0));
    }
    if (self.files_text[0] != 0) {
        try writer.objectField("max-file");
        try writer.write(std.mem.sliceTo(&self.files_text, 0));
    }
    try writer.endObject();
    try writer.endObject();
}

// A completed segment stays readable until the next byte. Saturate the
// retained window before narrowing to the ring capacity, even for huge
// limits or writes spanning several segments.
pub fn window(self: Config, offset: *u64, len: usize, capacity: usize) usize {
    if (self.size == 0) return capacity;
    std.debug.assert(len != 0 and offset.* <= self.size);
    offset.* = @intCast((@as(u128, offset.*) + len - 1) % self.size + 1);
    return @intCast(@min(capacity, (self.size *| (self.files - 1)) +| offset.*));
}

test "log config validates rotation options and retains original spelling" {
    const t = std.testing;
    const raw =
        \\{"Type":"local","Config":{"mode":"blocking","compress":"FALSE","max-size":"2k","max-file":"3"}}
    ;
    const wire = try std.json.parseFromSlice(Wire, t.allocator, raw, .{});
    defer wire.deinit();
    const config = try parse(wire.value);
    try t.expectEqual(2048, config.size);
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, config, .{});
    defer t.allocator.free(encoded);
    try t.expectEqualStrings(raw, encoded);
    try t.expectError(error.UnsupportedLogDriver, parse(.{ .Type = "other" }));
    try t.expectError(error.InvalidLogOption, parse(.{ .Type = "none", .Config = wire.value.Config }));
    var invalid: Config = .{};
    try t.expectError(error.InvalidLogOption, invalid.option("max-file", "0"));
    try t.expectError(error.InvalidLogOption, invalid.option("max-size", "-1"));
    try t.expectError(error.UnsupportedLogOption, invalid.option("compress", "true"));
    try t.expectError(error.UnsupportedLogOption, invalid.option("mode", "non-blocking"));
    try t.expectError(error.UnsupportedLogOption, invalid.option("compress", "off"));
}
