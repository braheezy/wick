// Docker Engine API v1.52, ContainerCreate HostConfig.Resources.
// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst, CPU, Memory and PID.
const std = @import("std");
const Limits = @This();
const Parent = @import("CgroupParent.zig");
const HostConfig = @import("mount.zig").HostConfig;

memory_bytes: u64 = 0,
nano_cpus: u64 = 0,
pids: ?u32 = null,
parent: ?Parent = null,

pub const period_us = 100_000;
const nano_per_us = @divExact(1_000_000_000, period_us);

pub fn parse(host: HostConfig) !Limits {
    if (host.MemorySwap != 0 or host.MemoryReservation != 0 or host.CpuPeriod != 0 or
        host.CpuQuota != 0 or host.CpuShares != 0 or host.CpusetCpus.len != 0 or
        host.CpusetMems.len != 0 or
        (host.OomKillDisable orelse false))
    {
        return error.UnsupportedLimits;
    }
    const count = host.PidsLimit orelse 0;
    if (count < -1 or count > 4096 or host.Memory < 0 or host.NanoCpus < 0) {
        return error.InvalidLimits;
    }
    const limits = Limits{
        .memory_bytes = @intCast(host.Memory),
        .nano_cpus = @intCast(host.NanoCpus),
        .pids = if (count > 0) @intCast(count) else null,
        .parent = if (host.CgroupParent.len != 0) try Parent.parse(host.CgroupParent) else null,
    };
    try limits.validate();
    return limits;
}

pub fn validate(self: Limits) !void {
    if (self.parent) |parent| try parent.validate();
    if (self.pids) |count| {
        if (count == 0 or count > 4096) return error.InvalidLimits;
    }
    const bytes = self.memory_bytes;
    if (bytes != 0 and (bytes < 6 * 1024 * 1024 or bytes > std.math.maxInt(i64))) return error.InvalidLimits;
    // The Wick probe runs on one vCPU. Reject sub-microsecond quota fractions.
    const cpu = self.nano_cpus;
    if (cpu != 0 and (cpu < 10_000_000 or cpu > 1_000_000_000 or
        cpu % nano_per_us != 0)) return error.InvalidLimits;
}

pub fn enabled(self: Limits) bool {
    return self.memory_bytes != 0 or self.nano_cpus != 0 or self.pids != null or self.parent != null;
}

pub fn quotaUs(self: Limits) u64 {
    std.debug.assert(self.nano_cpus > 0);
    return @divExact(self.nano_cpus, nano_per_us);
}

test "Docker limits preserve units and reject ambiguous or unsupported budgets" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "none", .PidsLimit = -1 };
    try t.expect(!(try parse(host)).enabled());
    host.PidsLimit = 2;
    host.Memory = 16 << 20;
    host.NanoCpus = 250_000_000;
    const limits = try parse(host);
    try t.expectEqual(25_000, limits.quotaUs());
    try t.expectEqual(2, limits.pids.?);
    try t.expectEqual(16 << 20, limits.memory_bytes);
    host.CpuQuota = 25_000;
    try t.expectError(error.UnsupportedLimits, parse(host));
}

test "cgroup parent survives launch settings and validates API input" {
    const t = std.testing;
    const limits = try parse(.{ .NetworkMode = "default", .CgroupParent = "/ci/build" });
    try t.expect(limits.enabled());
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, limits, .{});
    defer t.allocator.free(encoded);
    const decoded = try std.json.parseFromSlice(Limits, t.allocator, encoded, .{});
    defer decoded.deinit();
    try decoded.value.validate();
    try t.expectEqualStrings("/ci/build", decoded.value.parent.?.get());
    try t.expectError(error.InvalidCgroupParent, parse(.{
        .NetworkMode = "default",
        .CgroupParent = "../escape",
    }));
}

test "reject invalid signed Docker limits before narrowing or staging" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "default" };
    for ([_]i64{ -2, 4097, std.math.maxInt(i64) }) |count| {
        host.PidsLimit = count;
        try t.expectError(error.InvalidLimits, parse(host));
    }
    host.PidsLimit = null;
    for ([_]i64{ -1, 1, 6 * 1024 * 1024 - 1 }) |bytes| {
        host.Memory = bytes;
        try t.expectError(error.InvalidLimits, parse(host));
    }
    host.Memory = 0;
    for ([_]i64{ -1, 9_999_999, 100_000_001, 1_000_000_001 }) |cpu| {
        host.NanoCpus = cpu;
        try t.expectError(error.InvalidLimits, parse(host));
    }
}

// Docker CLI v29.10.2 opts/opts.go MemBytes and Compose v5.8.1
// config --format json use binary units, truncating fractional bytes.
pub fn memory(raw: []const u8) !u64 {
    const text = std.mem.trim(u8, raw, " ");
    const split = std.mem.indexOfNone(u8, text, "0123456789.") orelse text.len;
    const unit = std.mem.trimStart(u8, text[split..], " ");
    const scale = try multiplier(unit);
    return scaled(text[0..split], scale, false);
}

fn multiplier(unit: []const u8) !u64 {
    if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "b")) return 1;
    const suffix = unit[1..];
    if (suffix.len != 0 and !std.ascii.eqlIgnoreCase(suffix, "b") and !std.ascii.eqlIgnoreCase(suffix, "ib"))
        return error.InvalidLimits;
    const index = std.mem.findScalar(u8, "kmgtp", std.ascii.toLower(unit[0])) orelse return error.InvalidLimits;
    return @as(u64, 1) << @intCast(10 * (index + 1));
}

fn scaled(text: []const u8, scale: u64, exact: bool) !u64 {
    var parts = std.mem.splitScalar(u8, text, '.');
    const whole = parts.first();
    const fraction = parts.next() orelse "";
    if (parts.next() != null or whole.len + fraction.len == 0 or fraction.len > 18) return error.InvalidLimits;
    for (whole) |c| if (!std.ascii.isDigit(c)) return error.InvalidLimits;
    const integer = if (whole.len == 0) 0 else std.fmt.parseInt(u64, whole, 10) catch return error.InvalidLimits;
    var numerator: u128 = 0;
    var denominator: u128 = 1;
    for (fraction) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidLimits;
        numerator = numerator * 10 + (c - '0');
        denominator *= 10;
    }
    if (exact and numerator * scale % denominator != 0) return error.InvalidLimits;
    const result = @as(u128, integer) * scale + numerator * scale / denominator;
    if (result > std.math.maxInt(i64)) return error.InvalidLimits;
    return @intCast(result);
}

pub fn cpus(raw: []const u8) !u64 {
    return scaled(raw, 1_000_000_000, true);
}

// Docker CLI v29.10.2, vendor/github.com/spf13/pflag/uint16.go:
// ParseUint with base zero accepts explicit radix prefixes and legacy octal.
pub fn blkioWeight(raw: []const u8) !u16 {
    if (raw.len == 0 or !std.ascii.isDigit(raw[0])) return error.InvalidLimits;
    if (std.mem.find(u8, raw, "__") != null) return error.InvalidLimits;
    var base: u8 = 10;
    var digits = raw;
    if (raw.len > 1 and raw[0] == '0') {
        base = switch (std.ascii.toLower(raw[1])) {
            'b' => 2,
            'o' => 8,
            'x' => 16,
            else => return std.fmt.parseInt(u16, raw, 8) catch error.InvalidLimits,
        };
        digits = raw[2..];
        if (digits.len != 0 and digits[0] == '_') digits = digits[1..];
        if (digits.len == 0 or !std.ascii.isHex(digits[0])) return error.InvalidLimits;
    }
    return std.fmt.parseInt(u16, digits, base) catch error.InvalidLimits;
}

test "Docker block IO weight uses unsigned 16-bit pflag syntax" {
    const t = std.testing;
    const valid = [_][]const u8{ "0", "500", "65535", "0x1f4", "0X_1F4", "0764", "5_00" };
    const weights = [_]u16{ 0, 500, 65535, 500, 500, 500, 500 };
    for (valid, weights) |raw, weight| {
        try t.expectEqual(weight, try blkioWeight(raw));
    }
    const invalid = [_][]const u8{ "-0", "+1", "65536", "1.5", "bad", "", "0x", "0x+1", "09", "1__0" };
    for (invalid) |raw| {
        try t.expectError(error.InvalidLimits, blkioWeight(raw));
    }
}

pub fn pidLimit(raw: []const u8) !i64 {
    if (std.mem.eql(u8, raw, "-1")) return -1;
    for (raw) |c| if (!std.ascii.isDigit(c)) return error.InvalidLimits;
    return std.fmt.parseInt(i64, raw, 10) catch error.InvalidLimits;
}

test "resource flags use binary memory units and precise nano CPUs" {
    const t = std.testing;
    for ([_][]const u8{ "1.5G", "1.5GiB", "1536mb", "1610612736" }) |raw|
        try t.expectEqual(1610612736, try memory(raw));
    try t.expectEqual(1181116006, try memory("1.1g"));
    try t.expectEqual(500000000, try cpus("0.5"));
    for ([_][]const u8{ "-1G", "1..2M", "1e9", "1.5GBB", "9223372036854775808", "1_2m", "" }) |bad|
        try t.expectError(error.InvalidLimits, memory(bad));
    try (Limits{ .memory_bytes = 1610612736 }).validate();
}
