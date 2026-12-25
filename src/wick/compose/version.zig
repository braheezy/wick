// Docker Compose v5.8.1 cmd/compose/version.go output shapes.
// Report the Wick release, independent of any Docker plugin on PATH.
const std = @import("std");
const version = @import("release").version;
pub const Format = enum { pretty, json, short };

pub fn parse(arena: std.mem.Allocator, args: []const [:0]const u8, diagnostic: ?*@import("../compat/Diagnostic.zig")) !Format {
    var positionals: std.ArrayList([:0]const u8) = .empty;
    const options = try @import("../compat/parser.zig").Compose.parseReporting(.version, arena, args, &positionals, diagnostic);
    if (positionals.items.len != 0) return error.Usage;
    const format = std.meta.stringToEnum(Format, options.format orelse "pretty") orelse return error.Usage;
    if (format == .short) return error.Usage;
    return if (options.short orelse false) .short else format;
}

pub fn write(out: *std.Io.Writer, format: Format) !void {
    switch (format) {
        .pretty => try out.print("Wick Compose version v{s}\n", .{version}),
        .short => try out.print("{s}\n", .{version}),
        .json => {
            try std.json.Stringify.value(.{ .version = version }, .{}, out);
            try out.writeByte('\n');
        },
    }
}
