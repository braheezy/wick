// compose-go v2.17.0 types/duration.go uses go-str2duration v2.1.0
// ParseDuration for input and Go time.Duration.String for output.
const std = @import("std");
const Str = []const u8;
const time = std.time;
const max_ns = std.math.maxInt(i64);

fn unit(raw: Str) !u64 {
    const units = [_]struct { Str, u64 }{
        .{ "ns", 1 },              .{ "us", time.ns_per_us },
        .{ "µs", time.ns_per_us },
        .{ "μs", time.ns_per_us },
        .{ "ms", time.ns_per_ms }, .{ "s", time.ns_per_s },
        .{ "m", time.ns_per_min }, .{ "h", time.ns_per_hour },
        .{ "d", time.ns_per_day }, .{ "w", 7 * time.ns_per_day },
    };
    for (units) |entry| if (std.mem.eql(u8, raw, entry[0])) return entry[1];
    return error.InvalidDuration;
}

fn component(text: Str, scale: u64) !u64 {
    var parts = std.mem.splitScalar(u8, text, '.');
    const whole = parts.first();
    const fraction = parts.next() orelse "";
    if (parts.next() != null or whole.len + fraction.len == 0) return error.InvalidDuration;
    const count = if (whole.len == 0) 0 else std.fmt.parseInt(u64, whole, 10) catch return error.InvalidDuration;
    if (count > max_ns / scale) return error.InvalidDuration;
    var digits: u64 = 0;
    var divisor: f64 = 1;
    for (fraction) |c| {
        const next = digits *| 10 +| (c - '0');
        if (next > max_ns) break;
        digits = next;
        divisor *= 10;
    }
    const partial = @as(f64, @floatFromInt(digits)) * (@as(f64, @floatFromInt(scale)) / divisor);
    return count * scale + @as(u64, @intFromFloat(partial));
}

pub fn parse(raw: Str) !i64 {
    if (raw.len == 0 or raw.len > 256) return error.InvalidDuration;
    const negative = raw[0] == '-';
    var rest = raw[@intFromBool(negative or raw[0] == '+')..];
    if (std.mem.eql(u8, rest, "0")) return 0;
    if (rest.len == 0) return error.InvalidDuration;
    var total: u64 = 0;
    while (rest.len != 0) {
        const end = std.mem.findNone(u8, rest, "0123456789.") orelse return error.InvalidDuration;
        const suffix = rest[end..];
        const n = std.mem.findAny(u8, suffix, "0123456789.") orelse suffix.len;
        const amount = try component(rest[0..end], try unit(suffix[0..n]));
        if (amount > max_ns - total) return error.InvalidDuration;
        total += amount;
        rest = suffix[n..];
    }
    const ns: i64 = @intCast(total);
    return if (negative) -ns else ns;
}

pub fn format(a: std.mem.Allocator, ns: i64) !Str {
    if (ns == 0) return a.dupe(u8, "0s");
    const value = @abs(ns);
    var buf: [48]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    if (ns < 0) try out.writeByte('-');
    if (value >= time.ns_per_hour) try out.print("{d}h", .{value / time.ns_per_hour});
    if (value >= time.ns_per_min) try out.print("{d}m", .{value / time.ns_per_min % 60});
    const scales = [_]struct { u64, Str }{
        .{ time.ns_per_s, "s" }, .{ time.ns_per_ms, "ms" },
        .{ time.ns_per_us, "µs" },
        .{ 1, "ns" },
    };
    for (scales) |entry| {
        const scale = entry[0];
        if (value < scale) continue;
        try out.print("{d}", .{value % time.ns_per_min / scale});
        var fraction = value % scale;
        if (fraction > 0) try out.writeByte('.');
        while (fraction > 0) {
            fraction *= 10;
            try out.writeByte('0' + @as(u8, @intCast(fraction / scale)));
            fraction %= scale;
        }
        try out.writeAll(entry[1]);
        break;
    }
    return a.dupe(u8, out.buffered());
}

test "Compose durations preserve signed nanoseconds and canonical units" {
    const t = std.testing;
    for ([_]Str{ "0", ".25m", "1.5h", "1w2d", "1ms3us4ns", "-2μs", "+123ns", "1s2s3s4s5s" }, [_]Str{ "0s", "15s", "1h30m0s", "216h0m0s", "1.003004ms", "-2µs", "123ns", "15s" }) |raw, want| {
        const actual = try format(t.allocator, try parse(raw));
        defer t.allocator.free(actual);
        try t.expectEqualStrings(want, actual);
    }
    for ([_]Str{ "", ".", "1", "s", "1..2s", "1s-2m", "1e2s", "9223372036854775807ns1ns", "9999999999999999999w" }) |bad|
        try t.expectError(error.InvalidDuration, parse(bad));
}
