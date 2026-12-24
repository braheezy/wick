// Docker Engine API v1.52, ContainerCreate HostConfig.Resources.
// Linux 6.12.121 Documentation/admin-guide/cgroup-v2.rst, CPU, Memory and PID.
const std = @import("std");
const Limits = @This();
const HostConfig = @import("mount.zig").HostConfig;

memory_bytes: u64 = 0,
nano_cpus: u64 = 0,
pids: ?u32 = null,

pub const period_us = 100_000;
const nano_per_us = @divExact(1_000_000_000, period_us);

pub fn parse(host: HostConfig) !Limits {
    if (host.MemorySwap != 0 or host.MemoryReservation != 0 or host.CpuPeriod != 0 or
        host.CpuQuota != 0 or host.CpuShares != 0 or host.CpusetCpus.len != 0 or
        host.CpusetMems.len != 0 or host.CgroupParent.len != 0 or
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
    };
    try limits.validate();
    return limits;
}

pub fn validate(self: Limits) !void {
    if (self.pids) |count| {
        if (count == 0 or count > 4096) return error.InvalidLimits;
    }
    const bytes = self.memory_bytes;
    if (bytes != 0 and (bytes < 6 * 1024 * 1024 or bytes > 128 * 1024 * 1024 or
        bytes % 4096 != 0)) return error.InvalidLimits;
    // The Wick probe runs on one vCPU. Reject sub-microsecond quota fractions.
    const cpu = self.nano_cpus;
    if (cpu != 0 and (cpu < 10_000_000 or cpu > 1_000_000_000 or
        cpu % nano_per_us != 0)) return error.InvalidLimits;
}

pub fn enabled(self: Limits) bool {
    return self.memory_bytes != 0 or self.nano_cpus != 0 or self.pids != null;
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

test "reject invalid signed Docker limits before narrowing or staging" {
    const t = std.testing;
    var host = HostConfig{ .NetworkMode = "default" };
    for ([_]i64{ -2, 4097, std.math.maxInt(i64) }) |count| {
        host.PidsLimit = count;
        try t.expectError(error.InvalidLimits, parse(host));
    }
    host.PidsLimit = null;
    for ([_]i64{ -1, 1, 6 * 1024 * 1024 + 1, 129 << 20 }) |bytes| {
        host.Memory = bytes;
        try t.expectError(error.InvalidLimits, parse(host));
    }
    host.Memory = 0;
    for ([_]i64{ -1, 9_999_999, 100_000_001, 1_000_000_001 }) |cpu| {
        host.NanoCpus = cpu;
        try t.expectError(error.InvalidLimits, parse(host));
    }
}
