// Owner-only counters, active between the first grant and final reply.
// Virtio 1.3 §4.2.2. Keep the exact offset even for config-space reads.
const std = @import("std");
const Self = @This();
const Access = @import("wisp").Vm.Access;
const Bin = struct { address: u64 = 0, reads: usize = 0, writes: usize = 0 };

bins: [32]Bin = @splat(.{}),
used: usize = 0,
overflow: usize = 0,
progress: usize = 0,

pub fn record(self: *Self, access: Access) void {
    for (&self.bins, 0..) |*bin, i| {
        if (i == self.used) {
            bin.address = access.address;
            self.used += 1;
        }
        if (bin.address != access.address) continue;
        if (access.write != null) bin.writes += 1 else bin.reads += 1;
        return;
    }
    self.overflow += 1;
}

pub fn report(self: *const Self, total: usize) void {
    var sum = self.progress + self.overflow;
    for (self.bins[0..self.used]) |bin| {
        const names = [_][]const u8{ "block", "control", "fs", "net_or_data", "balloon", "second_block" };
        const device = if (bin.address >= 0x0a000000 and bin.address < 0x0a006000)
            names[(bin.address - 0x0a000000) / 4096]
        else
            "other";
        std.log.info("bulk mmio={s} addr=0x{x} reads={d} writes={d}", .{
            device, bin.address, bin.reads, bin.writes,
        });
        sum += bin.reads + bin.writes;
    }
    std.debug.assert(sum == total);
    std.log.info("bulk progress={d} overflow={d}", .{ self.progress, self.overflow });
}
