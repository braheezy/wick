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
    var quoted = false;
    var active = false;
    var dollar = false;
    var i: usize = 0;
    // Docker Compose v5.8.1 links go-shellwords v1.0.17, Parser.Parse
    // with ParseEnv, ParseBacktick and ParseComment disabled.
    while (i < raw.len) : (i += 1) {
        var byte = raw[i];
        const after_dollar = dollar;
        dollar = false;
        const group = quote == '`' or quote == ')';
        if (byte == '\\' and quote != '\'') {
            i += 1;
            if (i == raw.len) return error.InvalidCommand;
            quoted = true;
            if (group) {
                buf[end] = byte;
                end += 1;
                byte = raw[i];
            } else byte = switch (raw[i]) {
                'n' => '\n',
                't' => '\t',
                else => raw[i],
            };
        } else if (quote) |delimiter| {
            if (byte == delimiter) {
                quote = null;
                if (!group) continue;
            } else if (delimiter == ')' and byte == '(') return error.InvalidCommand;
        } else switch (byte) {
            ' ', '\t', '\n', '\r' => {
                if (active) try result.append(.{ .string = buf[start..end] });
                start = end;
                active = false;
                quoted = false;
                continue;
            },
            '\'', '"' => {
                quoted = true;
                active = true;
                quote = byte;
                continue;
            },
            '$' => dollar = true,
            '`' => quote = byte,
            '(' => quote = if (after_dollar) ')' else return error.InvalidCommand,
            ')' => return error.InvalidCommand,
            '|', '&', '<', '>', ';' => {
                // A bare descriptor in 2>file belongs to the redirect.
                if ((byte == '<' or byte == '>') and !quoted and start < end and
                    std.mem.findNone(u8, buf[start..end], "0123456789") == null) active = false;
                break;
            },
            else => {},
        }
        active = true;
        buf[end] = byte;
        end += 1;
    }
    if (quote != null) return error.InvalidCommand;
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
    for ([_][]const u8{ "echo (", "echo )", "echo $(oops", "echo `oops", "echo $(nested())" }) |bad|
        try std.testing.expectError(error.InvalidCommand, split(arena, bad));
    const words = try split(arena,
        \\echo a\tb \n `a b` $(echo "c | d") \| '2'>file
    );
    const literal = [_][]const u8{ "echo", "a\tb", "\n", "`a b`", "$(echo \"c | d\")", "|", "2" };
    try std.testing.expectEqual(literal.len, words.array.items.len);
    for (words.array.items, literal) |item, text| try std.testing.expectEqualStrings(text, item.string);
    for ([_][]const u8{ "echo hello | cat", "echo hello;ignored", "echo hello 23>file", "echo hello&&exit" }) |line| {
        const parsed = try split(arena, line);
        try std.testing.expectEqual(2, parsed.array.items.len);
        try std.testing.expectEqualStrings("hello", parsed.array.items[1].string);
    }
}
