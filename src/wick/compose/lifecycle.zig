// Compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md stop_grace_period. Engine v1.52 ContainerStop and
// ContainerRestart accept integral seconds. Compose v5.8.1 ToSeconds truncates.
const std = @import("std");
const max_s = @import("../transport/protocol.zig").grace_max_s;
pub const default_s = 10;

const Policy = @import("../container/restart.zig");

// Compose v5.8.1 pkg/compose/create.go getRestartPolicy and
// mapRestartPolicyCondition. Translate only when preparing a container.
// config and service hashes retain the original policy string.
pub fn restart(raw: []const u8) !Policy {
    if (raw.len == 0) return .{};
    const condition = std.mem.sliceTo(raw, ':');
    if (condition.len == 0) return error.InvalidRestartPolicy;
    const name = if (std.mem.eql(u8, condition, "any"))
        "always"
    else if (std.mem.eql(u8, condition, "none"))
        "no"
    else
        condition;
    const suffix = if (condition.len == raw.len) "" else raw[condition.len + 1 ..];
    return Policy.fromWire(.{ .Name = name, .MaximumRetryCount = try attempts(suffix) });
}

fn attempts(text: []const u8) !u32 {
    // Compose ignores Atoi syntax errors. A concrete numeric limit
    // outside Wick's range must never wrap into unlimited retries.
    if (text.len == 0) return 0;
    const digits = if (text[0] == '+' or text[0] == '-') text[1..] else text;
    if (digits.len == 0) return 0;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return 0;
    const count = std.fmt.parseInt(i64, text, 10) catch return error.InvalidRestartPolicy;
    return std.math.cast(u32, count) orelse error.InvalidRestartPolicy;
}

test "Compose restart names and retry suffixes map to Engine policies" {
    const t = std.testing;
    for ([_][]const u8{ "any", "always", "any:0" }) |raw|
        try t.expectEqual(Policy.Mode.always, (try restart(raw)).mode);
    for ([_][]const u8{ "none", "no", "" }) |raw|
        try t.expectEqual(Policy.Mode.no, (try restart(raw)).mode);
    for ([_][]const u8{ "on-failure:", "on-failure:invalid", "on-failure:-0" }) |raw|
        try t.expectEqual(Policy{ .mode = .@"on-failure" }, try restart(raw));
    try t.expectEqual(3, (try restart("on-failure:+03")).limit);
    for ([_][]const u8{ "unknown", "any:1", "none:1", "on-failure:-1", "on-failure:4294967296" }) |raw|
        try t.expectError(error.InvalidRestartPolicy, restart(raw));
}

pub fn seconds(raw: []const u8) !u8 {
    if (raw.len == 0) return error.InvalidTimeout;
    for (raw) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidTimeout;
    const value = std.fmt.parseInt(u16, raw, 10) catch return error.InvalidTimeout;
    if (value > max_s) return error.InvalidTimeout;
    return @intCast(value);
}

const duration = @import("duration.zig");

pub fn grace(raw: []const u8) !u8 {
    const ns = duration.parse(raw) catch return error.InvalidTimeout;
    if (ns < 0) return error.InvalidTimeout;
    const whole = @divTrunc(ns, std.time.ns_per_s);
    if (whole > max_s) return error.InvalidTimeout;
    return @intCast(whole);
}

pub fn normalize(arena: std.mem.Allocator, raw: []const u8, config_only: bool) ![]const u8 {
    if (!config_only) _ = try grace(raw);
    return duration.format(arena, duration.parse(raw) catch return error.InvalidTimeout);
}

test "grace truncates at the Engine boundary and respects the guest protocol" {
    const t = std.testing;
    try t.expectEqual(0, try grace("500ms"));
    try t.expectEqual(1, try grace("1s900ms"));
    try t.expectEqual(30, try grace(".5m"));
    for ([_][]const u8{ "1", "-1s", "31s", "1_0s", "s" }) |bad|
        try t.expectError(error.InvalidTimeout, grace(bad));
}
