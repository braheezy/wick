// Docker Compose v5.8.1 cmd/compose/version.go output shapes.
// Report the Wick release, independent of any Docker plugin on PATH.
const std = @import("std");
const version = @import("release").version;
pub const Format = enum { pretty, json, short };

pub fn parse(args: []const [:0]const u8) !Format {
    var short = false;
    var format: Format = .pretty;
    var scanner = @import("flags.zig").init(.version, args);
    while (try scanner.next()) |token| {
        switch (token.id orelse return error.Usage) {
            .@"dry-run" => {},
            .short => short = true,
            .format => {
                format = std.meta.stringToEnum(Format, token.value) orelse return error.Usage;
                if (format == .short) return error.Usage;
            },
            else => return error.NotYetSupported,
        }
    }
    return if (short) .short else format;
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
