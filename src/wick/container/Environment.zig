// Engine API v1.52 ContainerInspectResponse.Config.Env. Capture the merged
// image and create-request environment before guest-only secret injection.
const Environment = @This();
const std = @import("std");
const Str = []const u8;
const storage = std.heap.smp_allocator;

pub const count_max = 64;
pub const json_max = 16384;

json: []u8 = &.{},

pub fn save(self: *Environment, entries: []const Str) !void {
    std.debug.assert(self.json.len == 0);
    if (entries.len > count_max) return error.InvalidEnvironment;
    if (entries.len == 0) return;
    var bytes: [json_max]u8 = undefined;
    defer @import("runtime_secrets.zig").wipe(&bytes);
    var writer = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(entries, .{}, &writer);
    self.json = try storage.dupe(u8, writer.buffered());
}

pub fn clear(self: *Environment) void {
    if (self.json.len != 0) {
        @import("runtime_secrets.zig").wipe(self.json);
        storage.free(self.json);
    }
    self.* = .{};
}

pub fn jsonStringify(self: Environment, writer: *std.json.Stringify) !void {
    if (self.json.len == 0) return writer.write(&[_]Str{});
    try writer.beginWriteRaw();
    try writer.writer.writeAll(self.json);
    writer.endWriteRaw();
}

test "environment metadata retains exact JSON values and clears on slot release" {
    const t = std.testing;
    var environment: Environment = .{};
    defer environment.clear();
    var source = "A=two words".*;
    try environment.save(&.{ &source, "EMPTY=", "B=x=y", "CONTROL=\x01\n\t\"\\", "UNICODE=é" });
    @memset(&source, 'x');
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, environment, .{});
    defer t.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice([]const Str, t.allocator, encoded, .{});
    defer parsed.deinit();
    const expected = [_]Str{ "A=two words", "EMPTY=", "B=x=y", "CONTROL=\x01\n\t\"\\", "UNICODE=é" };
    try t.expectEqual(expected.len, parsed.value.len);
    for (parsed.value, expected) |actual, value| try t.expectEqualStrings(value, actual);
    environment.clear();
    const empty = try std.json.Stringify.valueAlloc(t.allocator, environment, .{});
    defer t.allocator.free(empty);
    try t.expectEqualStrings("[]", empty);
    const many: [count_max + 1]Str = @splat("X=1");
    try t.expectError(error.InvalidEnvironment, environment.save(&many));
    const large: [json_max]u8 = @splat('x');
    try t.expectError(error.WriteFailed, environment.save(&.{&large}));
    try t.expectEqual(0, environment.json.len);
}
