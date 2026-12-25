// One invocation borrows a canonical path and flag names from the schema.
// Unknown spellings borrow argv only until the CLI prints the error.
const std = @import("std");
const help = @import("../cli/help.zig");
const Str = []const u8;
const Diagnostic = @This();
const Kind = enum { arguments, command, unknown_command, flag, unknown_flag, missing, boolean, negative };

compose: bool = false,
path: Str = "",
kind: Kind = .arguments,
name: Str = "",
short: u8 = 0,

pub fn record(self: *Diagnostic, kind: Kind, name: Str, short: u8) void {
    self.kind = kind;
    self.name = name;
    self.short = short;
}

// Never echo values, control sequences or arbitrary positional arguments.
fn spelling(raw: Str) Str {
    if (raw.len == 0 or raw.len > 64) return "<invalid>";
    for (raw) |ch| switch (ch) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.' => {},
        else => return "<invalid>",
    };
    return raw;
}

fn flag(self: Diagnostic, out: *std.Io.Writer) !void {
    if (self.short != 0) try out.print("-{c} (", .{self.short});
    try out.print("--{s}", .{self.name});
    if (self.short != 0) try out.writeByte(')');
}

fn helpPath(self: Diagnostic) Str {
    const catalog = @import("../cli/catalog.zig");
    const rows: []const catalog.Row = if (self.compose) &catalog.compose else &catalog.root;
    const name = std.mem.sliceTo(self.path, ' ');
    for (rows) |row| {
        if (row.summary.len != 0 and std.mem.eql(u8, row.name, name)) return name;
    }
    return "";
}

pub fn render(self: Diagnostic, out: *std.Io.Writer, color: bool, unsupported: bool) !void {
    const root: Str = if (self.compose) "wick compose" else "wick";
    const bold: Str = if (color) "\x1b[1m" else "";
    const reset: Str = if (color) "\x1b[0m" else "";
    const red: Str = if (color) "\x1b[31;1m" else "";
    try out.print("{s}error{s}  {s}{s}", .{ red, reset, bold, root });
    if (self.path.len != 0) try out.print(" {s}", .{self.path});
    try out.writeAll(reset);
    switch (self.kind) {
        .command => try out.writeAll(" is not supported yet."),
        .unknown_command => try out.print(" has no command named '{s}'.", .{spelling(self.name)}),
        .unknown_flag => {
            const short = [_]u8{ '-', self.short };
            try out.print(" has no flag named '{s}'.", .{spelling(if (self.short == 0) self.name else &short)});
        },
        .arguments => try out.writeAll(if (unsupported) " does not support this combination of options." else " received invalid arguments."),
        .flag, .negative => {
            try out.writeAll(" does not yet support ");
            try self.flag(out);
            try out.writeAll(if (self.kind == .negative) " set to false." else ".");
        },
        .missing, .boolean => {
            try out.writeAll(" requires ");
            try out.writeAll(if (self.kind == .boolean) "true or false for " else "a value for ");
            try self.flag(out);
            try out.writeByte('.');
        },
    }
    if (self.compose and self.kind == .flag and std.mem.eql(u8, self.path, "down") and std.mem.eql(u8, self.name, "volumes"))
        try out.writeAll("\n       Omit the flag to remove containers and keep named volumes.");
    const topic = self.helpPath();
    try out.print("\n       See {s}wick help{s}", .{ bold, if (self.compose) @as(Str, " compose") else "" });
    if (topic.len != 0) try out.print(" {s}", .{topic});
    try out.print("{s}\n", .{reset});
}

pub fn show(self: Diagnostic, err: anyerror, mode: help.Color, env: std.process.Environ) bool {
    if (err != error.Usage and err != error.NotYetSupported) return false;
    const color = help.useColor(mode, env, 2);
    var buffer: [1024]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    self.render(&output, color, err == error.NotYetSupported) catch return false;
    @import("../client.zig").writeAll(2, output.buffered()) catch return false;
    return true;
}
