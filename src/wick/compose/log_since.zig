// Compose 5.8.1 cmd/compose/logs.go --since and --until and Engine v1.52 ContainerLogs.
// Resolve relative time once so all selected replicas share the same cutoff.
const std = @import("std");
const c = @import("c");
const timestamp = @import("../engine/timestamp.zig");
const Str = []const u8;

pub fn parse(raw: Str) !u64 {
    return cutoff(raw, c.clock_gettime_nsec_np(c.CLOCK_REALTIME)) catch error.Usage;
}

fn cutoff(raw: Str, now_ns: u64) !u64 {
    if (raw.len == 0 or raw.len > 64) return error.InvalidTime;
    if (raw[raw.len - 1] == 'Z') {
        const seconds = timestamp.utcSeconds(raw) orelse return error.InvalidTime;
        const fraction = if (raw.len == 20) "" else raw[19 .. raw.len - 1];
        return scaled(@intCast(seconds), fraction, std.time.ns_per_s);
    }
    if (std.ascii.isDigit(raw[raw.len - 1])) return number(raw, std.time.ns_per_s);
    var rest = raw;
    var duration_ns: u64 = 0;
    while (rest.len != 0) {
        const end = std.mem.findNone(u8, rest, "0123456789.") orelse return error.InvalidTime;
        const units = [_]struct { Str, u64 }{
            .{ "h", std.time.ns_per_hour }, .{ "ms", std.time.ns_per_ms },
            .{ "m", std.time.ns_per_min },  .{ "s", std.time.ns_per_s },
            .{ "us", std.time.ns_per_us },  .{ "ns", 1 },
        };
        for (units) |unit| {
            if (!std.mem.startsWith(u8, rest[end..], unit[0])) continue;
            const part = try number(rest[0..end], unit[1]);
            duration_ns = try std.math.add(u64, duration_ns, part);
            rest = rest[end + unit[0].len ..];
            break;
        } else return error.InvalidTime;
    }
    return now_ns -| duration_ns;
}

fn digits(raw: Str) !u64 {
    for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidTime;
    return std.fmt.parseInt(u64, raw, 10);
}

fn number(raw: Str, scale: u64) !u64 {
    const whole = std.mem.sliceTo(raw, '.');
    return scaled(try digits(whole), raw[whole.len..], scale);
}

fn scaled(whole: u64, fraction: Str, scale: u64) !u64 {
    const base = try std.math.mul(u64, whole, scale);
    if (fraction.len == 0) return base;
    if (fraction.len < 2 or fraction.len > 10) return error.InvalidTime;
    const numerator = @as(u128, try digits(fraction[1..])) * scale;
    const divisor = std.math.pow(u64, 10, fraction.len - 1);
    return std.math.add(u64, base, @intCast(numerator / divisor));
}

test "Compose logs cutoffs preserve fractions and reject malformed values" {
    const t = std.testing;
    try t.expectEqual(123_000_001, try cutoff("1970-01-01T00:00:00.123000001Z", 0));
    try t.expectEqual(1_000_000_000, try cutoff("1970-01-01T00:00:01Z", 0));
    try t.expectEqual(0, try cutoff("0", 42));
    try t.expectEqual(500_000_000, try cutoff("1m2.5s", 63_000_000_000));
    try t.expectEqual(1, try cutoff("10ms", 10_000_001));
    try t.expectEqual(0, try cutoff("42m", 1));
    for ([_]Str{
        "",
        "1.",
        "1.2.3",
        "1_2",
        "1&tail=0",
        "1s2",
        "-1s",
        "3d",
        "2025-02-29T00:00:00Z",
        "18446744073.709551616",
        "9999999999999h",
    }) |raw| {
        try t.expectError(error.Usage, parse(raw));
    }
}
