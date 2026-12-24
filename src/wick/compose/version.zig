// Docker Compose v5.8.1 cmd/compose/version.go output shapes.
// Report the Wick release, independent of any Docker plugin on PATH.
const std = @import("std");
const eq = std.mem.eql;
const version = @import("release").version;
pub const Format = enum { pretty, json, short };

pub fn parse(args: []const [:0]const u8) !Format {
    var short = false;
    var format: Format = .pretty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(u8, arg, "--dry-run")) continue;
        if (eq(u8, arg, "--short")) {
            short = true;
            continue;
        }
        const value = if (eq(u8, arg, "--format") or eq(u8, arg, "-f")) blk: {
            i += 1;
            if (i == args.len) return error.Usage;
            break :blk args[i];
        } else std.mem.cutPrefix(u8, arg, "--format=") orelse std.mem.cutPrefix(u8, arg, "-f=") orelse return error.Usage;
        format = std.meta.stringToEnum(Format, value) orelse return error.Usage;
        if (format == .short) return error.Usage;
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
