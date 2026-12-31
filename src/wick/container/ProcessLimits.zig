// Docker Engine v1.52 HostConfig.Ulimits and moby/moby/api v1.57.0
// types/container/hostconfig.go Umask. Linux 6.12.121 include/uapi/
// asm-generic/resource.h, kernel/sys.c do_prlimit and kernel/sys.c umask.
const std = @import("std");
const Self = @This();

// docker/go-units v0.5.0 ulimit.go ulimitNameMapping excludes address space.
pub const Kind = enum { core, cpu, data, fsize, locks, memlock, msgqueue, nice, nofile, nproc, rss, rtprio, rttime, sigpending, stack };
pub const Rule = struct {
    Name: Kind,
    Soft: i64,
    Hard: i64,

    fn validate(self: Rule) !void {
        if (self.Soft < -1 or self.Hard < -1) return error.InvalidUlimit;
        if (self.Hard >= 0 and (self.Soft < 0 or self.Soft > self.Hard))
            return error.InvalidUlimit;
        // No task may raise the guest's zero scheduling ceilings.
        if ((self.Name == .nice or self.Name == .rtprio) and self.Hard != 0) return error.InvalidUlimit;
        if (self.Name == .nofile and (self.Hard < 0 or self.Hard > 1 << 20))
            return error.InvalidUlimit;
    }
};
const capacity = std.meta.tags(Kind).len;
entries: [capacity]Rule = @splat(.{ .Name = .core, .Soft = 0, .Hard = 0 }),
count: u8 = 0,
mask: ?u9 = null,

pub fn slice(self: *const Self) []const Rule {
    return self.entries[0..self.count];
}

pub fn enabled(self: Self) bool {
    return self.count != 0 or self.mask != null;
}

pub fn add(self: *Self, rule: Rule) !void {
    try rule.validate();
    if (self.count == capacity) return error.InvalidUlimit;
    for (self.slice()) |old| if (old.Name == rule.Name) return error.DuplicateUlimit;
    self.entries[self.count] = rule;
    self.count += 1;
}

pub fn parse(rules: []const Rule, mask: ?u9) !Self {
    var result = Self{ .mask = mask };
    if (rules.len > capacity) return error.InvalidUlimit;
    for (rules) |rule| try result.add(rule);
    return result;
}

fn amount(value: i64) u64 {
    std.debug.assert(value >= -1);
    return if (value == -1) std.math.maxInt(u64) else @intCast(value);
}

// Only call in the guest child after capability and identity setup.
// Never change the supervisor or raise a hard limit on its behalf.
pub fn apply(rules: []const Rule, mask: ?u9) !void {
    const linux = std.os.linux;
    const validated = try parse(rules, mask);
    for (validated.slice()) |rule| {
        const resource: linux.rlimit_resource = switch (rule.Name) {
            .core => .CORE,
            .cpu => .CPU,
            .data => .DATA,
            .fsize => .FSIZE,
            .locks => .LOCKS,
            .memlock => .MEMLOCK,
            .msgqueue => .MSGQUEUE,
            .nice => .NICE,
            .nofile => .NOFILE,
            .nproc => .NPROC,
            .rss => .RSS,
            .rtprio => .RTPRIO,
            .rttime => .RTTIME,
            .sigpending => .SIGPENDING,
            .stack => .STACK,
        };
        const limit = linux.rlimit{ .cur = amount(rule.Soft), .max = amount(rule.Hard) };
        if (linux.setrlimit(resource, &limit) != 0) return error.WorkloadResourceLimit;
    }
    if (mask) |bits| {
        if (linux.syscall1(.umask, bits) > 0o777) return error.WorkloadUmask;
    }
}

test "bounded process limits retain explicit zero and reject duplicate or invalid limits" {
    const t = std.testing;
    const valid = Rule{ .Name = .nofile, .Soft = 256, .Hard = 1024 };
    const parsed = try parse(&.{valid}, 0);
    try t.expectEqual(0, parsed.mask.?);
    try t.expectEqual(1, parsed.slice().len);
    try t.expectError(error.DuplicateUlimit, parse(&.{ valid, valid }, null));
    try t.expectError(error.InvalidUlimit, parse(&.{.{ .Name = .core, .Soft = -1, .Hard = 1 }}, null));
    try t.expectError(error.InvalidUlimit, parse(&.{.{ .Name = .nofile, .Soft = 1, .Hard = 1048577 }}, null));
    try t.expectEqual(std.math.maxInt(u64), amount(-1));
}
