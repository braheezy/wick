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
    if (raw.len >= 10 and raw[4] == '-') return calendar(raw);
    if (std.ascii.isDigit(raw[raw.len - 1])) return number(raw, std.time.ns_per_s);
    // Docker log filters use Go time.ParseDuration, without Compose YAML's day/week units.
    if (raw[0] == '-' or std.mem.findAny(u8, raw, "dw") != null) return error.InvalidTime;
    const duration_ns = try @import("duration.zig").parse(raw);
    return now_ns -| @as(u64, @intCast(duration_ns));
}

// Engine v1.52 time filters. Validate calendar components before libc
// can normalize an invalid date. Apply the zone before scaling to nanoseconds.
fn calendar(raw: Str) !u64 {
    const end = std.mem.findAny(u8, raw[10..], "Z+-") orelse raw.len - 10;
    const date = raw[0 .. 10 + end];
    const zone = raw[date.len..];
    var buffer = "0000-00-00T00:00:00.000000000Z".*;
    if (date.len > 29 or (date.len < 19 and date.len != 10 and date.len != 13 and date.len != 16))
        return error.InvalidTime;
    @memcpy(buffer[0..date.len], date);
    const len = @max(19, date.len);
    buffer[len] = 'Z';
    const utc = timestamp.utcSeconds(buffer[0 .. len + 1]) orelse return error.InvalidTime;
    const seconds = if (zone.len == 0) try localSeconds(&buffer) else utc - try offset(zone);
    if (seconds < 0) return error.InvalidTime;
    return scaled(@intCast(seconds), buffer[19..len], std.time.ns_per_s);
}

fn offset(zone: Str) !i64 {
    if (std.mem.eql(u8, zone, "Z")) return 0;
    if (zone.len != 6 or zone[3] != ':' or (zone[0] != '+' and zone[0] != '-')) return error.InvalidTime;
    const hours = try digits(zone[1..3]);
    const minutes = try digits(zone[4..]);
    if (hours > 23 or minutes > 59) return error.InvalidTime;
    const seconds: i64 = @intCast((hours * 60 + minutes) * 60);
    return if (zone[0] == '-') -seconds else seconds;
}

// Darwin macOS 27.2 SDK time.h, mktime. Infer daylight saving at the
// selected instant instead of using the current local offset.
fn localSeconds(date: Str) !i64 {
    var tm = std.mem.zeroes(c.struct_tm);
    tm.tm_year = @intCast(try digits(date[0..4]) - 1900);
    tm.tm_mon = @intCast(try digits(date[5..7]) - 1);
    tm.tm_mday = @intCast(try digits(date[8..10]));
    tm.tm_hour = @intCast(try digits(date[11..13]));
    tm.tm_min = @intCast(try digits(date[14..16]));
    tm.tm_sec = @intCast(try digits(date[17..19]));
    tm.tm_isdst = -1;
    return c.mktime(&tm);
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
    try t.expectEqual(1, try cutoff(".5ms1µs1μs", 502_001));
    try t.expectEqual(1, try cutoff("+1.s", 1_000_000_001));
    try t.expectEqual(0, try cutoff("42m", 1));
    for ([_]Str{
        "",
        "1970-01-01T00:00:00+01:00",
        "2026-01-01T00:00:00+01:60",
        "2026-01-01T00:00:00Zjunk",
        "2026-02-29",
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
