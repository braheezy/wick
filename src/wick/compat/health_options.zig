// Docker CLI v29.10.2 cli/command/container/opts.go, Healthcheck.
const std = @import("std");
const health = @import("../container/health.zig");
const Flag = @import("flags.zig").Flag;
const Str = []const u8;
const Options = @This();

command: Str = "",
disabled: bool = false,
interval_ns: i64 = 0,
timeout_ns: i64 = 0,
start_period_ns: i64 = 0,
start_interval_ns: i64 = 0,
retries: i64 = 0,

pub fn collect(self: *Options, id: Flag, value: Str) !bool {
    switch (id) {
        .@"health-cmd" => self.command = value,
        .@"no-healthcheck" => self.disabled = std.mem.eql(u8, value, "true"),
        .@"health-interval" => self.interval_ns = try duration(value),
        .@"health-timeout" => self.timeout_ns = try duration(value),
        .@"health-start-period" => self.start_period_ns = try duration(value),
        .@"health-start-interval" => self.start_interval_ns = try duration(value),
        .@"health-retries" => self.retries = try decimal(value),
        else => return false,
    }
    return true;
}

pub fn config(self: Options, arena: std.mem.Allocator) !?health.Config {
    const having_settings = self.command.len != 0 or self.interval_ns != 0 or
        self.timeout_ns != 0 or self.start_period_ns != 0 or self.start_interval_ns != 0 or
        self.retries != 0;
    if (self.disabled) {
        if (having_settings) return error.ConflictingHealthcheck;
        return .{ .Test = &.{"NONE"} };
    }
    if (!having_settings) return null;
    const result = health.Config{
        .Test = if (self.command.len != 0)
            try arena.dupe(Str, &.{ "CMD-SHELL", self.command })
        else
            null,
        .Interval = std.math.cast(u64, self.interval_ns) orelse return error.InvalidHealthDuration,
        .Timeout = std.math.cast(u64, self.timeout_ns) orelse return error.InvalidHealthDuration,
        .StartPeriod = std.math.cast(u64, self.start_period_ns) orelse return error.InvalidHealthDuration,
        .StartInterval = std.math.cast(u64, self.start_interval_ns) orelse return error.InvalidHealthDuration,
        .Retries = std.math.cast(u16, self.retries) orelse return error.InvalidHealthNumber,
    };
    _ = try health.Config.effective(null, result);
    return result;
}

fn decimal(raw: Str) !i64 {
    const number = if (raw.len != 0 and (raw[0] == '+' or raw[0] == '-')) raw[1..] else raw;
    for (number) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidHealthNumber;
    return std.fmt.parseInt(i64, raw, 10) catch error.InvalidHealthNumber;
}

// Go time.ParseDuration (go1.26, time/format.go). Parse signed compound
// durations without floating point; final wire values are whole milliseconds.
fn duration(raw: Str) !i64 {
    if (raw.len == 0 or raw.len > 128) return error.InvalidHealthDuration;
    const negative = raw[0] == '-';
    var rest = if (negative or raw[0] == '+') raw[1..] else raw;
    if (std.mem.eql(u8, rest, "0")) return 0;
    if (rest.len == 0) return error.InvalidHealthDuration;
    var total_ns: u128 = 0;
    for (0..64) |_| {
        total_ns += try durationPart(&rest);
        if (total_ns > std.math.maxInt(i64)) return error.InvalidHealthDuration;
        if (rest.len == 0) {
            const value: i64 = @intCast(total_ns);
            return if (negative) -value else value;
        }
    }
    return error.InvalidHealthDuration;
}

fn digits(rest: *Str) Str {
    const count = std.mem.findNone(u8, rest.*, "0123456789") orelse rest.len;
    const text = rest.*[0..count];
    rest.* = rest.*[count..];
    return text;
}

fn durationPart(rest: *Str) !u128 {
    const whole = digits(rest);
    const fraction = if (std.mem.cutPrefix(u8, rest.*, ".")) |after_dot| blk: {
        rest.* = after_dot;
        break :blk digits(rest);
    } else "";
    if (whole.len == 0 and fraction.len == 0) return error.InvalidHealthDuration;
    if (fraction.len > 18) return error.InvalidHealthDuration;
    const scale_ns: u128 = try unit(rest);
    const integer = if (whole.len == 0) 0 else std.fmt.parseInt(u64, whole, 10) catch return error.InvalidHealthDuration;
    var result_ns = @as(u128, integer) * scale_ns;
    if (fraction.len != 0) {
        const numerator = std.fmt.parseInt(u64, fraction, 10) catch
            return error.InvalidHealthDuration;
        var denominator: u128 = 1;
        for (fraction) |_| denominator *= 10;
        result_ns += @divFloor(@as(u128, numerator) * scale_ns, denominator);
    }
    return result_ns;
}

fn unit(rest: *Str) !u64 {
    const names = [_]Str{ "ns", "us", "µs", "μs", "ms", "s", "m", "h" };
    const scales = [_]u64{ 1, 1000, 1000, 1000, 1000000, 1000000000, 60000000000, 3600000000000 };
    for (names, scales) |name, scale| {
        if (std.mem.cutPrefix(u8, rest.*, name)) |next| {
            rest.* = next;
            return scale;
        }
    }
    return error.InvalidHealthDuration;
}

test "health durations preserve fractional units and compound values" {
    const t = std.testing;
    try t.expectEqual(0, try duration("0"));
    try t.expectEqual(90 * std.time.ns_per_s, try duration("1.5m"));
    try t.expectEqual(1500 * std.time.ns_per_ms, try duration("1s500ms"));
    try t.expectEqual(2 * std.time.ns_per_ms, try duration("1ms500us500µs"));
    try t.expectEqual(500 * std.time.ns_per_ms, try duration(".5s"));
    try t.expectEqual(-std.time.ns_per_s, try duration("-1s"));
    for ([_]Str{ "", "2", "s", ".s", "1.2.3s", "1d", "1s-2s", "9999999999999999999h" }) |bad| {
        try t.expectError(error.InvalidHealthDuration, duration(bad));
    }
}
