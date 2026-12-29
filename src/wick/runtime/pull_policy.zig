// Docker CLI v29.10.2 cli/command/container/create.go, pull policies.
const std = @import("std");

pub const Policy = enum {
    missing,
    always,
    never,

    pub fn parse(value: []const u8) !Policy {
        // validatePullOpt accepts an explicit empty value, which skips pulling.
        if (value.len == 0) return .never;
        return std.meta.stringToEnum(Policy, value) orelse error.Usage;
    }
};
