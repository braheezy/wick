// One backend worker writes these totals. The probe reads them after joining it.
const Profile = @This();
const std = @import("std");

pub const Op = enum {
    lookup_open,
    plus_open,
    reopen,
    dir_open,
    verify,
    getattr,
    read,
    discard,
    evict,
    retire,
    closedir,
};
const Total = struct { calls: u64 = 0, ns: u64 = 0 };
const Kind = enum { file, dir };
const Prior = enum { no_entry, grant_zero, grant_expired, grant_valid, demand_zero, demand_expired, demand_valid };
const Demand = struct {
    calls: u64 = 0,
    age_ns: u64 = 0,
    forgotten: u64 = 0,
    since_forget_ns: u64 = 0,
};
const Walk = struct {
    demand: [2][std.enums.values(Prior).len]Demand = @splat(@splat(.{})),
    errors: u64 = 0,
    short_entries: u64 = 0,
    short_opens: u64 = 0,
    short_repeats: u64 = 0,
    short_forgets: Total = .{},
    totals: [std.enums.values(Op).len]Total = @splat(.{}),
    resident: u64 = 0,
    missing: u64 = 0,
    dropped: u64 = 0,
    probes: [3]u64 = @splat(0),
    demanded: [3]u64 = @splat(0),
};

pub const Outcome = enum { skipped, failed, granted };
const Sample = struct {
    hash: u64 = 0,
    outcome: ?Outcome = null,
    id: u64 = 0,
    at: std.Io.Timestamp = .zero,
    valid_ns: u32 = 0,
    forgotten: ?std.Io.Timestamp = null,
    short: bool = false,
    opened: bool = false,

    fn prior(self: *const Sample, age_ns: u64) Prior {
        if (self.id == 0) return .no_entry;
        const grant = self.outcome == .granted;
        if (self.valid_ns == 0) return if (grant) .grant_zero else .demand_zero;
        if (age_ns >= self.valid_ns) return if (grant) .grant_expired else .demand_expired;
        return if (grant) .grant_valid else .demand_valid;
    }
};
samples: [16384]Sample = @splat(.{}),
io: std.Io,
roots: u64 = 0,
first: Walk = .{},
warm: Walk = .{},

fn current(self: *Profile) *Walk {
    return if (self.roots > 1) &self.warm else &self.first;
}

pub fn nextWalk(self: *Profile) void {
    self.roots +|= 1;
    @memset(&self.samples, .{});
}

// Diagnostic fingerprints only. Retain the most recent reply per path
// within this traversal, even after its last lookup reference is dropped.
fn locate(self: *Profile, path: []const u8) ?*Sample {
    const hash = std.hash.Wyhash.hash(1, path);
    for (0..32) |i| {
        const sample = &self.samples[(hash +% i) % self.samples.len];
        if (sample.id == 0 and sample.outcome == null) sample.hash = hash;
        if (sample.hash == hash) return sample;
    }
    self.current().dropped +|= 1;
    return null;
}

// Count a successful OPEN once per short reply. Any intervening lookup
// replaces the sample, so a retry cannot be mistaken for guest reuse.
pub fn opened(self: *Profile, path: []const u8, id: u64) void {
    const sample = self.locate(path) orelse return;
    if (sample.id != id or !sample.short or sample.opened or sample.forgotten != null) return;
    sample.opened = true;
    self.current().short_opens +|= 1;
}

pub fn forget(self: *Profile, path: []const u8, id: u64) void {
    const sample = self.locate(path) orelse return;
    if (sample.id != id or sample.forgotten != null) return;
    const now = std.Io.Clock.awake.now(self.io);
    sample.forgotten = now;
    if (sample.short) {
        const total = &self.current().short_forgets;
        total.calls +|= 1;
        total.ns +|= @intCast(sample.at.durationTo(now).toNanoseconds());
    }
}

pub const Reply = struct { id: u64, directory: bool, valid_ns: u32, short: bool = false };

pub fn observe(self: *Profile, path: []const u8, outcome: ?Outcome, reply: ?Reply, start: std.Io.Timestamp) void {
    const walk = self.current();
    if (outcome) |kind| walk.probes[@backingInt(kind)] +|= 1;
    const sample = self.locate(path) orelse return;
    if (outcome == null) {
        const entry = reply orelse {
            walk.errors +|= 1;
            return;
        };
        if (entry.short) walk.short_entries +|= 1;
        if (sample.short) walk.short_repeats +|= 1;
        if (sample.outcome) |kind| walk.demanded[@backingInt(kind)] +|= 1;
        const age: u64 = if (sample.id == 0) 0 else @intCast(sample.at.durationTo(start).toNanoseconds());
        const kind: Kind = if (entry.directory) .dir else .file;
        const total = &walk.demand[@backingInt(kind)][@backingInt(sample.prior(age))];
        total.calls +|= 1;
        total.age_ns +|= age;
        if (sample.forgotten) |at| {
            total.forgotten +|= 1;
            total.since_forget_ns +|= @intCast(at.durationTo(start).toNanoseconds());
        }
    }
    sample.* = .{
        .hash = sample.hash,
        .outcome = outcome,
        .short = if (reply) |entry| entry.short else false,
        .id = if (reply) |entry| entry.id else 0,
        .valid_ns = if (reply) |entry| entry.valid_ns else 0,
        .at = std.Io.Clock.awake.now(self.io),
    };
}

pub fn match(self: *Profile, resident: bool) void {
    const walk = self.current();
    if (resident) walk.resident +|= 1 else walk.missing +|= 1;
}

pub fn record(self: *Profile, op: Op, start: std.Io.Timestamp) void {
    const elapsed = start.durationTo(std.Io.Clock.awake.now(self.io));
    const total = &self.current().totals[@backingInt(op)];
    total.calls +|= 1;
    total.ns +|= @intCast(elapsed.toNanoseconds());
}

pub fn report(self: *const Profile) void {
    std.log.info("tree profile roots={d}", .{self.roots});
    inline for (.{ "first", "warm" }) |phase| {
        const walk = &@field(self, phase);
        std.log.info("tree profile {s} resident={d} missing={d}", .{
            phase, walk.resident, walk.missing,
        });
        for (std.enums.values(Outcome), walk.probes, walk.demanded) |kind, probes, demanded| {
            std.log.info("tree probes {s} {s} count={d} demanded={d} dropped={d}", .{
                phase, @tagName(kind), probes, demanded, walk.dropped,
            });
        }
        std.log.info("tree demand {s} errors={d}", .{ phase, walk.errors });
        std.log.info("tree reuse {s} entries={d} opens={d} repeats={d} forgets={d} forget_age_ns={d}", .{
            phase, walk.short_entries, walk.short_opens, walk.short_repeats, walk.short_forgets.calls, walk.short_forgets.ns,
        });
        for (std.enums.values(Kind), walk.demand) |kind, totals| {
            for (std.enums.values(Prior), totals) |prior, total| {
                if (total.calls == 0) continue;
                std.log.info("tree demand {s} {s} {s} calls={d} age_ns={d} forgotten={d} since_forget_ns={d}", .{
                    phase,           @tagName(kind),        @tagName(prior), total.calls, total.age_ns,
                    total.forgotten, total.since_forget_ns,
                });
            }
        }
        for (std.enums.values(Op), walk.totals) |op, total| {
            std.log.info("tree profile {s} {s} calls={d} ns={d}", .{
                phase, @tagName(op), total.calls, total.ns,
            });
        }
    }
}

test "demand separates grant expiry, zero validity and last-reference forget" {
    const profile = try std.testing.allocator.create(Profile);
    defer std.testing.allocator.destroy(profile);
    profile.* = .{ .io = std.testing.io };
    profile.nextWalk();
    const grant = Reply{ .id = 12, .directory = true, .valid_ns = 1000 };
    profile.observe("dir", .granted, grant, .zero);
    const sample = profile.locate("dir").?;
    try std.testing.expectEqual(Prior.grant_valid, sample.prior(999));
    const zero = Reply{ .id = 12, .directory = true, .valid_ns = 0 };
    const expiry = std.Io.Timestamp{ .nanoseconds = sample.at.nanoseconds + 1000 };
    profile.observe("dir", null, zero, expiry);
    profile.forget("dir", 11);
    try std.testing.expect(sample.forgotten == null);
    profile.forget("dir", 12);
    const retry = std.Io.Timestamp{ .nanoseconds = sample.forgotten.?.nanoseconds + 123 };
    profile.observe("dir", null, grant, retry);
    const totals = profile.first.demand[@backingInt(Kind.dir)];
    try std.testing.expectEqual(1000, totals[@backingInt(Prior.grant_expired)].age_ns);
    const repeat = totals[@backingInt(Prior.demand_zero)];
    try std.testing.expectEqual(1, repeat.forgotten);
    try std.testing.expectEqual(123, repeat.since_forget_ns);
    try std.testing.expectEqual(1, profile.first.demanded[@backingInt(Outcome.granted)]);
    profile.nextWalk();
    profile.observe("dir", null, grant, .zero);
    try std.testing.expectEqual(1, profile.warm.demand[@backingInt(Kind.dir)][@backingInt(Prior.no_entry)].calls);
}
