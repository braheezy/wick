// Engine API v1.52 ContainerConfig.StopTimeout and ContainerStop/Restart.
// Moby v28.5.1 daemon/stop.go and container/container.go use the stored
// timeout when the request omits t. Wick's control protocol bounds grace.
const std = @import("std");
const protocol = @import("../transport/protocol.zig");

pub const default_s: u8 = 10;

comptime {
    std.debug.assert(default_s <= protocol.grace_max_s);
    std.debug.assert(protocol.Lifecycle.restart + protocol.grace_max_s <= 99);
}

pub fn validate(seconds: i64) !u8 {
    if (seconds < 0 or seconds > protocol.grace_max_s) return error.UnsupportedTimeout;
    return @intCast(seconds);
}

pub fn decimal(raw: []const u8) !i64 {
    const digits = if (raw.len != 0 and (raw[0] == '+' or raw[0] == '-')) raw[1..] else raw;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.UnsupportedTimeout;
    return std.fmt.parseInt(i64, raw, 10) catch error.UnsupportedTimeout;
}

pub fn parse(raw: []const u8) !u8 {
    return validate(try decimal(raw));
}
