// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md command and entrypoint, 12-interpolation.md.
// Docker Compose 5.8.1 config splits scalar commands into argv. Never
// invoke a host shell or expand variables while decoding the command.
const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub fn normalize(arena: Allocator, input: Value) !Value {
    switch (input) {
        .null => return .null,
        .array => {
            for (input.array.items) |arg| if (arg != .string) return error.ExpectedString;
            return input;
        },
        .string => return split(arena, input.string),
        else => return error.ExpectedArgumentList,
    }
}

fn split(arena: Allocator, raw: []const u8) !Value {
    const buf = try arena.alloc(u8, raw.len);
    var result = std.json.Array.init(arena);
    var start: usize = 0;
    var end: usize = 0;
    var quote: ?u8 = null;
    var escaped = false;
    // An empty pair of quotes is an argument even without any bytes.
    var active = false;
    for (raw) |byte| {
        if (escaped) {
            escaped = false;
        } else if (byte == '\\' and quote != '\'') {
            escaped = true;
            continue;
        } else if (quote) |delimiter| {
            if (byte == delimiter) {
                quote = null;
                continue;
            }
        } else switch (byte) {
            ' ', '\t', '\n', '\r' => {
                if (active) try result.append(.{ .string = buf[start..end] });
                start = end;
                active = false;
                continue;
            },
            '\'', '"' => {
                active = true;
                quote = byte;
                continue;
            },
            // Reject ambiguous syntax rather than silently dropping a suffix.
            '|', '&', '<', '>', ';', '(', ')', '`' => return error.UseExplicitShell,
            else => {},
        }
        active = true;
        buf[end] = byte;
        end += 1;
    }
    if (escaped or quote != null) return error.InvalidCommand;
    if (active) try result.append(.{ .string = buf[start..end] });
    return .{ .array = result };
}

test "scalar commands preserve empty arguments and quoting without evaluating shell code" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const raw =
        \\echo a" b"c '' d\ e 'literal\path' "$$NAME" '$$$$'
    ;
    const args = try split(arena, raw);
    const expected = [_][]const u8{ "echo", "a bc", "", "d e", "literal\\path", "$$NAME", "$$$$" };
    try std.testing.expectEqual(expected.len, args.array.items.len);
    for (args.array.items, expected) |item, text| try std.testing.expectEqualStrings(text, item.string);
    try std.testing.expectError(error.InvalidCommand, split(arena, "echo 'oops"));
    try std.testing.expectError(error.InvalidCommand, split(arena, "echo x\\"));
    try std.testing.expectError(error.UseExplicitShell, split(arena, "echo hello | cat"));
}
