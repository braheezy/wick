// Docker Engine API v1.52 ContainerInspect: size is an optional boolean.
// Wick pool v1 replies with two bounded hexadecimal logical byte counts.
const std = @import("std");
const eq = std.mem.eql;

pub const Sizes = struct {
    writable: u48,
    root: u48,

    pub fn parse(data: []const u8) !Sizes {
        if (data.len != 27 or !eq(u8, data[0..2], "+ ") or data[14] != ' ')
            return error.InvalidSizeReply;
        const writable = try parseBytes(data[2..14]);
        const root = try parseBytes(data[15..27]);
        if (root < writable) return error.InvalidSizeReply;
        return .{ .writable = writable, .root = root };
    }

    fn parseBytes(data: []const u8) !u48 {
        for (data) |byte| {
            if (!std.ascii.isHex(byte)) return error.InvalidSizeReply;
        }
        return std.fmt.parseInt(u48, data, 16);
    }

    pub fn format(self: Sizes, buffer: *[32]u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "1 V + {x:0>12} {x:0>12}\n", .{
            self.writable, self.root,
        });
    }
};

pub fn requested(path: []const u8) !bool {
    const at = std.mem.findScalar(u8, path, '?') orelse return false;
    var fields = std.mem.splitScalar(u8, path[at + 1 ..], '&');
    while (fields.next()) |field| {
        const value = std.mem.cutPrefix(u8, field, "size=") orelse continue;
        for ([_][]const u8{ "1", "true", "TRUE", "True", "t", "T" }) |yes| {
            if (eq(u8, value, yes)) return true;
        }
        for ([_][]const u8{ "0", "false", "FALSE", "False", "f", "F", "" }) |no| {
            if (eq(u8, value, no)) return false;
        }
        return error.InvalidSizeQuery;
    }
    return false;
}

test "inspect size query and bounded reply" {
    const t = std.testing;
    try t.expect(!try requested("/containers/id/json"));
    try t.expect(!try requested("/containers/id/json?size=false"));
    try t.expect(try requested("/containers/id/json?size=1"));
    try t.expectError(error.InvalidSizeQuery, requested("/containers/id/json?size=maybe"));
    const sizes: Sizes = .{ .writable = 1024, .root = 1 << 38 };
    var buffer: [32]u8 = @splat(0);
    const reply = try sizes.format(&buffer);
    try t.expectEqual(sizes, try Sizes.parse(reply[4 .. reply.len - 1]));
    try t.expectError(error.InvalidSizeReply, Sizes.parse("+ 1 2"));
    try t.expectError(error.InvalidSizeReply, Sizes.parse("+ 00000000000a 000000000009"));
    try t.expectError(error.InvalidSizeReply, Sizes.parse("+ 0000000_000a 000000000010"));
}
