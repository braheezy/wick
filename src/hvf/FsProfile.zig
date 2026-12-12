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
const Walk = struct {
    totals: [std.enums.values(Op).len]Total = @splat(.{}),
    resident: u64 = 0,
    missing: u64 = 0,
};

io: std.Io,
roots: u64 = 0,
first: Walk = .{},
warm: Walk = .{},

fn current(self: *Profile) *Walk {
    return if (self.roots > 1) &self.warm else &self.first;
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
        for (std.enums.values(Op), walk.totals) |op, total| {
            std.log.info("tree profile {s} {s} calls={d} ns={d}", .{
                phase, @tagName(op), total.calls, total.ns,
            });
        }
    }
}
