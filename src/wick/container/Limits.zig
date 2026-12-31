// Docker Engine API v1.52, ContainerCreate HostConfig.Resources.
// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst, CPU, Memory and PID.
const std = @import("std");
const Limits = @This();
const Parent = @import("CgroupParent.zig");
const HostConfig = @import("mount.zig").HostConfig;

memory_swap: i64 = 0,
cpu_zero: bool = false,
oom_score: i16 = 0,
reservation_bytes: u64 = 0,
cpu_shares: u32 = 0,
memory_bytes: u64 = 0,
nano_cpus: u64 = 0,
cpu_period_us: i64 = 0,
cpu_quota_us: i64 = 0,
pids: ?u32 = null,
parent: ?Parent = null,
cgroup_mode: enum { default, host, private } = .default,

pub const period_us = 100_000;
// Linux 6.12.121 kernel/sched/sched.h MAX_BW and core.c max_cfs_runtime.
pub const max_quota_us: i64 = (1 << (64 - 20)) - 1;
const nano_per_us = @divExact(1_000_000_000, period_us);

// Moby docker-v29.0.0 pkg/sysinfo/sysinfo_linux.go parseUintList.
// The only available CPU is 0. Check endpoints without expanding ranges.
pub const cpuset_max = 128;
fn availableCpus(raw: []const u8) bool {
    if (raw.len == 0) return true;
    if (raw.len > cpuset_max) return false;
    var entries = std.mem.splitScalar(u8, raw, ',');
    while (entries.next()) |entry| {
        var endpoints = std.mem.splitScalar(u8, entry, '-');
        if (!cpuZero(endpoints.first())) return false;
        if (endpoints.next()) |last| {
            if (!cpuZero(last) or endpoints.next() != null) return false;
        }
    }
    return true;
}

fn cpuZero(raw: []const u8) bool {
    const digits = std.mem.cutPrefix(u8, raw, "+") orelse raw;
    return digits.len != 0 and std.mem.allEqual(u8, digits, '0');
}

test "single CPU lists and ranges validate every endpoint" {
    for ([_][]const u8{ "", "0", "0-0", "0,0-0,00", "+0" }) |valid|
        try std.testing.expect(availableCpus(valid));
    for ([_][]const u8{ "0-", "-0", "0-0-0", "0,", "0,,0", "0, 0", "1", "0-9223372036854775807", &@as([cpuset_max + 1]u8, @splat('0')) }) |invalid|
        try std.testing.expect(!availableCpus(invalid));
}

pub fn parse(host: HostConfig) !Limits {
    // Docker CLI v29.10.1 cli/command/container/opts.go sends -1 for
    // the Engine default. The guest has no swap and supports zero.
    const swappiness = host.MemorySwappiness orelse -1;
    if ((swappiness != -1 and swappiness != 0) or
        !availableCpus(host.CpusetCpus) or
        host.CpusetMems.len != 0 or
        (host.OomKillDisable orelse false))
    {
        return error.UnsupportedLimits;
    }
    if (host.MemoryReservation < 0 or host.CpuShares < 0 or host.CpuShares > 262144) return error.InvalidLimits;
    if (host.OomScoreAdj < -1000 or host.OomScoreAdj > 1000) return error.InvalidLimits;
    const count = host.PidsLimit orelse 0;
    if (count == 1 and (host.Init orelse false)) return error.InvalidLimits;
    if (count < -1 or count > 4096 or host.Memory < 0 or host.NanoCpus < 0) {
        return error.InvalidLimits;
    }
    const limits = Limits{
        .cgroup_mode = if (host.CgroupnsMode.len == 0) .default else std.meta.stringToEnum(@FieldType(Limits, "cgroup_mode"), host.CgroupnsMode) orelse return error.UnsupportedLimits,
        .memory_swap = host.MemorySwap,
        .cpu_zero = host.CpusetCpus.len != 0,
        .oom_score = @intCast(host.OomScoreAdj),
        .reservation_bytes = @intCast(host.MemoryReservation),
        .cpu_shares = @intCast(host.CpuShares),
        .memory_bytes = @intCast(host.Memory),
        .nano_cpus = @intCast(host.NanoCpus),
        .cpu_period_us = host.CpuPeriod,
        .cpu_quota_us = host.CpuQuota,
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
    if (self.oom_score < -1000 or self.oom_score > 1000 or self.memory_swap < -1) return error.InvalidLimits;
    if (self.memory_swap > 0 and (self.memory_bytes == 0 or self.memory_swap < self.memory_bytes)) return error.InvalidLimits;
    try self.validateSoftLimits();
    const bytes = self.memory_bytes;
    if (bytes != 0 and (bytes < 6 * 1024 * 1024 or bytes > std.math.maxInt(i64))) return error.InvalidLimits;
    try self.validateCpu();
}

// Linux 6.12.121 kernel/sched/core.c, tg_set_cfs_bandwidth. Keep
// explicit CFS settings separate from NanoCpus all the way to cpu.max.
fn validateCpu(self: Limits) !void {
    const period = self.cpu_period_us;
    const quota = self.cpu_quota_us;
    if (period != 0 and (period < 1000 or period > 1_000_000)) return error.InvalidLimits;
    if (quota != -1 and quota != 0 and (quota < 1000 or quota > max_quota_us)) return error.InvalidLimits;
    if (self.nano_cpus != 0 and (period != 0 or quota != 0)) return error.InvalidLimits;
    // Moby docker-v29.0.0 daemon/daemon_unix.go caps NanoCPUs at the
    // online CPU count. Explicit CFS quotas may span multiple periods.
    const cpu = self.nano_cpus;
    if (cpu != 0 and (cpu < 10_000_000 or cpu > 1_000_000_000)) return error.InvalidLimits;
}

fn periodUs(self: Limits) i64 {
    return if (self.cpu_period_us == 0) period_us else self.cpu_period_us;
}

// Align stats with whole scheduling periods, retaining at least the
// default 100 ms observation window and rounding up to poll resolution.
pub fn sampleIntervalMs(self: Limits) u16 {
    const period: u32 = @intCast(self.periodUs());
    std.debug.assert(period >= 1000 and period <= 1_000_000);
    const windows = 1 + (period_us - 1) / period;
    return @intCast(1 + (windows * period - 1) / std.time.us_per_ms);
}

pub fn hasBandwidth(self: Limits) bool {
    return self.nano_cpus != 0 or self.cpu_period_us != 0 or self.cpu_quota_us != 0;
}

pub fn cpuMax(self: Limits, buffer: *[32]u8) ![]const u8 {
    try self.validateCpu();
    if (self.nano_cpus != 0) return std.fmt.bufPrint(buffer, "{d} {d}", .{ self.quotaUs(), period_us });
    if (self.cpu_quota_us <= 0) return std.fmt.bufPrint(buffer, "max {d}", .{self.periodUs()});
    return std.fmt.bufPrint(buffer, "{d} {d}", .{ self.cpu_quota_us, self.periodUs() });
}

pub fn enabled(self: Limits) bool {
    return self.cpu_zero or self.oom_score != 0 or self.memory_swap != 0 or
        self.reservation_bytes != 0 or self.cpu_shares != 0 or self.memory_bytes != 0 or self.hasBandwidth() or self.pids != null or self.parent != null or self.cgroup_mode == .private;
}

fn validateSoftLimits(self: Limits) !void {
    if (self.cpu_shares == 1 or self.cpu_shares > 262144) return error.InvalidLimits;
    const low = self.reservation_bytes;
    if (low == 0) return;
    if (low < 6 * 1024 * 1024 or low > std.math.maxInt(i64)) return error.InvalidLimits;
    if (self.memory_bytes != 0 and low > self.memory_bytes) return error.InvalidLimits;
}

// opencontainers/cgroups v0.0.6 utils.go ConvertCPUSharesToCgroupV2Value.
pub fn cpuWeight(self: Limits) u32 {
    std.debug.assert(self.cpu_shares >= 2 and self.cpu_shares <= 262144);
    if (self.cpu_shares == 2) return 1;
    if (self.cpu_shares == 262144) return 10000;
    const log = @log2(@as(f64, @floatFromInt(self.cpu_shares)));
    const exponent = (log * log + 125 * log) / 612.0 - 7.0 / 34.0;
    return @intFromFloat(@ceil(std.math.pow(f64, 10, exponent)));
}

test "soft memory and CPU weights are independent of hard caps" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "default", .MemoryReservation = 8 << 20 };
    try t.expect((try parse(host)).enabled());
    host.Memory = 6 << 20;
    try t.expectError(error.InvalidLimits, parse(host));
    host.Memory = 16 << 20;
    for ([_]i64{ 2, 1024, 262144 }, [_]u32{ 1, 100, 10000 }) |shares, weight| {
        host.CpuShares = shares;
        try t.expectEqual(weight, (try parse(host)).cpuWeight());
    }
    for ([_]i64{ -1, 1, 262145 }) |shares| {
        host.CpuShares = shares;
        try t.expectError(error.InvalidLimits, parse(host));
    }
}

pub fn quotaUs(self: Limits) u64 {
    std.debug.assert(self.nano_cpus > 0);
    // Moby docker-v29.0.0 daemon/daemon_unix.go uses integer division
    // for NanoCPUs * period / 1e9. Preserve NanoCPUs for inspection.
    return self.nano_cpus / nano_per_us;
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
    try t.expectError(error.InvalidLimits, parse(host));
}

test "CPU bandwidth survives launch encoding with its exact scheduling window" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "none", .CpuPeriod = 75_001, .CpuQuota = 12_345 };
    var buf: [32]u8 = undefined;
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, try parse(host), .{});
    defer t.allocator.free(bytes);
    const result = try std.json.parseFromSlice(Limits, t.allocator, bytes, .{});
    defer result.deinit();
    try t.expect(result.value.enabled());
    try t.expectEqual(151, result.value.sampleIntervalMs());
    try t.expectEqual(100, (Limits{ .cpu_period_us = 1000 }).sampleIntervalMs());
    try t.expectEqual(1000, (Limits{ .cpu_period_us = 1_000_000 }).sampleIntervalMs());
    try t.expectEqualStrings("12345 75001", try result.value.cpuMax(&buf));
    host.CpuQuota = -1;
    try t.expectEqualStrings("max 75001", try (try parse(host)).cpuMax(&buf));
    host.CpuQuota = 0;
    try t.expectEqualStrings("max 75001", try (try parse(host)).cpuMax(&buf));
    for ([_]i64{ -1, 999, 1_000_001, std.math.maxInt(i64) }) |period| {
        host.CpuPeriod = period;
        try t.expectError(error.InvalidLimits, parse(host));
    }
    host.CpuPeriod = 0;
    host.CpuQuota = 12345;
    try t.expectEqualStrings("12345 100000", try (try parse(host)).cpuMax(&buf));
    host.CpuQuota = 0;
    host.NanoCpus = 125_009_999;
    try t.expectEqualStrings("12500 100000", try (try parse(host)).cpuMax(&buf));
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
    for ([_]i64{ -1, 9_999_999, 1_000_000_001 }) |cpu| {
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

pub fn multiplier(unit: []const u8) !u64 {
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

test "validate combined memory, CPU affinity and OOM preferences before launch" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "default", .Memory = 16 << 20, .MemorySwap = 16 << 20, .CpusetCpus = "0", .OomScoreAdj = 1000 };
    const limits = try parse(host);
    try t.expect(limits.cpu_zero);
    try t.expectEqual(1000, limits.oom_score);
    try t.expectEqual(16 << 20, limits.memory_swap);
    for ([_]i64{ -2, 8 << 20 }) |invalid| {
        host.MemorySwap = invalid;
        try t.expectError(error.InvalidLimits, parse(host));
    }
    host.MemorySwap = -1;
    _ = try parse(host);
    host.OomScoreAdj = -1000;
    try t.expectEqual(-1000, (try parse(host)).oom_score);
    for ([_]i64{ -1001, 1001 }) |invalid| {
        host.OomScoreAdj = invalid;
        try t.expectError(error.InvalidLimits, parse(host));
    }
    host.OomScoreAdj = 0;
    host.CpusetCpus = "0,1";
    try t.expectError(error.UnsupportedLimits, parse(host));
    host.CpusetCpus = "";
    for ([_]i64{ -1, 0 }) |default| {
        host.MemorySwappiness = default;
        _ = try parse(host);
    }
    for ([_]i64{ -2, 1, 50, 101 }) |unsupported| {
        host.MemorySwappiness = unsupported;
        try t.expectError(error.UnsupportedLimits, parse(host));
    }
}
