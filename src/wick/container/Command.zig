// Engine API v1.52 ContainerConfig.{Entrypoint,Cmd,WorkingDir},
// ContainerInspectResponse.{Path,Args} and ContainerList.Command. Own the
// resolved process metadata until the container slot is released. The display
// string shares the command argument bytes.
const Command = @This();
const std = @import("std");
const Str = []const u8;

pub const count_max = 32;
pub const bytes_max = 16384;
const storage = std.heap.smp_allocator;
comptime {
    std.debug.assert(count_max <= std.math.maxInt(u8));
    std.debug.assert(bytes_max <= std.math.maxInt(u16));
}

text: Str = "",
working_dir: Str = "",
lengths: [count_max]u16 = @splat(0),
entry_count: ?u8 = null,
cmd_count: ?u8 = null,

pub const Parts = struct {
    entrypoint: ?[]const Str,
    cmd: ?[]const Str,
    working_dir: Str = "",
};

pub fn save(self: *Command, options: Parts) !void {
    std.debug.assert(self.entry_count == null);
    std.debug.assert(self.cmd_count == null);
    std.debug.assert(self.text.len == 0);
    std.debug.assert(self.working_dir.len == 0);
    std.debug.assert(options.working_dir.len <= bytes_max);
    const entry = options.entrypoint orelse &.{};
    const cmd = options.cmd orelse &.{};
    const count = entry.len + cmd.len;
    std.debug.assert(count <= count_max);
    std.debug.assert(count != 0);
    var arguments: [count_max]Str = undefined;
    @memcpy(arguments[0..entry.len], entry);
    @memcpy(arguments[entry.len..count], cmd);
    var bytes: usize = count - 1;
    for (arguments[0..count], 0..) |arg, index| {
        std.debug.assert(arg.len <= bytes_max);
        self.lengths[index] = @intCast(arg.len);
        bytes += arg.len;
    }
    std.debug.assert(bytes <= bytes_max);
    self.text = try std.mem.join(storage, " ", arguments[0..count]);
    errdefer self.clear();
    if (options.working_dir.len != 0) {
        self.working_dir = try storage.dupe(u8, options.working_dir);
    }
    self.entry_count = if (options.entrypoint != null) @intCast(entry.len) else null;
    self.cmd_count = if (options.cmd != null) @intCast(cmd.len) else null;
}

pub fn argv(self: *const Command, buffer: *[count_max]Str) []const Str {
    const count = @as(usize, self.entry_count orelse 0) + (self.cmd_count orelse 0);
    std.debug.assert(count <= buffer.len);
    var offset: usize = 0;
    for (buffer[0..count], self.lengths[0..count], 0..) |*arg, length, index| {
        const end = offset + length;
        std.debug.assert(end <= self.text.len);
        arg.* = self.text[offset..end];
        offset = end;
        if (index + 1 < count) {
            std.debug.assert(offset < self.text.len);
            std.debug.assert(self.text[offset] == ' ');
            offset += 1;
        }
    }
    std.debug.assert(offset == self.text.len);
    return buffer[0..count];
}

pub fn parts(self: *const Command, args: []const Str) Parts {
    const entry_count = self.entry_count orelse 0;
    std.debug.assert(args.len == @as(usize, entry_count) + (self.cmd_count orelse 0));
    return .{
        .entrypoint = if (self.entry_count != null) args[0..entry_count] else null,
        .cmd = if (self.cmd_count != null) args[entry_count..] else null,
        .working_dir = self.working_dir,
    };
}

pub fn clear(self: *Command) void {
    if (self.text.len != 0) storage.free(self.text);
    if (self.working_dir.len != 0) storage.free(self.working_dir);
    self.* = .{};
}

test "command metadata keeps argument boundaries and distinguishes absent from empty options" {
    const t = std.testing;
    var command: Command = .{};
    defer command.clear();
    var dir = "/work dir".*;
    try command.save(.{ .entrypoint = &.{ "sh", "-c" }, .cmd = &.{ "two words", "", "x\ny" }, .working_dir = &dir });
    @memset(&dir, 'x');
    var buffer: [count_max]Str = undefined;
    const args = command.argv(&buffer);
    try t.expectEqualStrings("sh -c two words  x\ny", command.text);
    const resolved = command.parts(args);
    try t.expectEqualStrings("-c", resolved.entrypoint.?[1]);
    try t.expectEqualStrings("two words", resolved.cmd.?[0]);
    try t.expectEqualStrings("", resolved.cmd.?[1]);
    try t.expectEqualStrings("x\ny", resolved.cmd.?[2]);
    try t.expectEqualStrings("/work dir", resolved.working_dir);
    command.clear();
    try command.save(.{ .entrypoint = &.{}, .cmd = &.{"true"} });
    const cleared = command.parts(command.argv(&buffer));
    try t.expectEqual(0, cleared.entrypoint.?.len);
    try t.expectEqualStrings("true", cleared.cmd.?[0]);
    try t.expectEqualStrings("", cleared.working_dir);
    command.clear();
    try command.save(.{ .entrypoint = &.{"true"}, .cmd = null });
    try t.expect(command.parts(command.argv(&buffer)).cmd == null);
}
