const std = @import("std");
const second = std.time.ns_per_s;
pub fn stamp(ns: u64, buf: *[31]u8) []const u8 {
    const epoch = std.time.epoch.EpochSeconds{ .secs = ns / second };
    const year = epoch.getEpochDay().calculateYearDay();
    const date = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}Z ", .{
        year.year, date.month.numeric(), date.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(), ns % second,
    }) catch unreachable;
}

// RFC 3339 UTC. Callers needing subsecond precision handle the fraction separately.
pub fn utcSeconds(date: []const u8) ?i64 {
    if (date.len < 20 or date[date.len - 1] != 'Z') return null;
    if (date.len > 30 or (date.len != 20 and (date.len < 22 or date[19] != '.'))) return null;
    for (date[0 .. date.len - 1], 0..) |ch, i| {
        const valid = switch (i) {
            4, 7 => ch == '-',
            10 => ch == 'T',
            13, 16 => ch == ':',
            19 => ch == '.',
            else => std.ascii.isDigit(ch),
        };
        if (!valid) return null;
    }
    const year = std.fmt.parseInt(u16, date[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, date[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, date[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u8, date[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(u8, date[14..16], 10) catch return null;
    const seconds = std.fmt.parseInt(u8, date[17..19], 10) catch return null;
    if (year < 1970 or year > 9999 or month < 1 or month > 12 or day < 1 or day > 31 or
        hour > 23 or minute > 59 or seconds > 59) return null;
    if (day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return null;
    const prior: i64 = year - 1;
    const leaps = @divFloor(prior, 4) - @divFloor(prior, 100) + @divFloor(prior, 400);
    var days: i64 = (prior - 1969) * 365 + leaps - 477;
    for (1..month) |i| days += std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(i)));
    return (((days + day - 1) * 24 + hour) * 60 + minute) * 60 + seconds;
}
