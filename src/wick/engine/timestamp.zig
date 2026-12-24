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
