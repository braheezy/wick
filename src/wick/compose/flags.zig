// Docker Compose v5.8.1, pflag v1.0.10 flag.go parseLongArg/parseSingleShortArg.
// All token slices borrow argv. Each step consumes an argument or a short flag.
const std = @import("std");
const schema = @import("../compat/compose/flags.zig");
const Args = []const [:0]const u8;
const Token = struct { id: ?schema.Flag = null, value: [:0]const u8 };
const Scanner = @This();

table: schema.Table,
rest: Args,
short: [:0]const u8 = "",
positional: bool = false,

pub fn unknown(name: []const u8) error{ Usage, NotYetSupported } {
    for (schema.known) |known| {
        if (std.mem.eql(u8, name, known)) return error.NotYetSupported;
    }
    return error.Usage;
}

pub fn init(command: schema.Command, args: Args) Scanner {
    return .{ .table = schema.tables[@backingInt(command)], .rest = args };
}

pub fn next(self: *Scanner) !?Token {
    if (self.short.len != 0) return try self.shorthand();
    if (self.rest.len == 0) return null;
    const arg = self.take();
    if (!self.positional and std.mem.eql(u8, arg, "-")) return error.Usage;
    if (self.positional or arg.len < 2 or arg[0] != '-') {
        self.positional = self.positional or !self.table.interspersed;
        return .{ .value = arg };
    }
    if (arg[1] != '-') {
        self.short = arg[1..];
        return try self.shorthand();
    }
    if (arg.len == 2) {
        self.positional = true;
        if (self.rest.len == 0) return null;
        return .{ .value = self.take() };
    }
    const raw = std.mem.sliceTo(arg[2..], '=');
    // cmd/compose/{exec,run}.go normalize the legacy spelling.
    const key = if (std.mem.eql(u8, raw, "no-TTY")) "no-tty" else raw;
    for (self.table.flags) |spec| {
        if (std.mem.eql(u8, key, @tagName(spec.id))) {
            return try self.option(spec, arg[2 + raw.len ..]);
        }
    }
    return error.Usage;
}

fn take(self: *Scanner) [:0]const u8 {
    const arg = self.rest[0];
    self.rest = self.rest[1..];
    return arg;
}

fn shorthand(self: *Scanner) !Token {
    const key = self.short[0];
    self.short = self.short[1..];
    for (self.table.flags) |spec| {
        if (spec.short == 0 or spec.short != key) continue;
        if (spec.boolean and !std.mem.startsWith(u8, self.short, "=")) {
            return self.option(spec, "");
        }
        const suffix = self.short;
        self.short = "";
        return self.option(spec, suffix);
    }
    return error.Usage;
}

fn option(self: *Scanner, spec: schema.Spec, suffix: [:0]const u8) !Token {
    const value = if (suffix.len != 0)
        if (suffix[0] == '=') suffix[1..] else suffix
    else if (spec.boolean)
        "true"
    else if (self.rest.len != 0)
        self.take()
    else
        return error.Usage;
    if (!spec.handled) return error.NotYetSupported;
    if (spec.boolean and spec.id != .prune and !std.mem.eql(u8, value, "true")) {
        if (std.mem.eql(u8, value, "false")) return error.NotYetSupported;
        return error.Usage;
    }
    return .{ .id = spec.id, .value = value };
}
