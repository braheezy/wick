// Offline fixture for the pull renderer. Each nonzero unit takes one tick.
// Zero-sized entries represent cached layers and transfer no bytes.
const std = @import("std");
const report = @import("report.zig");
const Transfer = @import("transfer.zig");
const Image = struct {
    name: []const u8,
    ticks: []const u8,
    unit: u64,
    index: usize = 0,
    partial: u8 = 0,
    downloaded: u64 = 0,
    cached: u8 = 0,

    fn advance(self: *Image, elapsed_ms: u64) !void {
        if (self.index == self.ticks.len) return;
        var total: u64 = 0;
        for (self.ticks) |count| total += count * self.unit;
        const count = self.ticks[self.index];
        if (count == 0) {
            self.cached += 1;
        } else {
            self.partial += 1;
            self.downloaded += self.unit;
        }
        const complete = self.partial == count;
        const sample = Transfer{
            .layer = @intCast(self.index + 1),
            .layers = @intCast(self.ticks.len),
            .cached = self.cached,
            .downloaded = self.downloaded,
            .total = total,
        };
        try sample.validate();
        var buf: [12]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "{x:0>12}", .{std.hash.Wyhash.hash(self.index, self.name) & 0xffffffffffff});
        report.emit(.{
            .action = "layer",
            .phase = .progress,
            .name = self.name,
            .layer = id,
            .detail = if (count == 0) "Already exists" else if (complete) "Pull complete" else "Downloading",
            .current = if (complete) 0 else self.partial * self.unit,
            .total = if (complete) 0 else count * self.unit,
            .transfer = sample,
            .estimate = sample.estimate(elapsed_ms),
        });
        if (complete) {
            self.index += 1;
            self.partial = 0;
        }
    }
};

pub fn run(mode: report.Mode, env: std.process.Environ, colors: @import("../cli/help.zig").Color) !void {
    report.begin(mode, "pull preview", env, colors);
    defer report.finish();
    var images = [_]Image{
        .{ .name = "preview/api:latest", .unit = 16 << 20, .ticks = &.{ 0, 0, 4, 14, 1, 0, 32, 2, 6, 0, 1, 20, 4, 3, 16, 2, 1, 12 } },
        .{ .name = "preview/worker:latest", .unit = 8 << 20, .ticks = &.{ 0, 24, 0, 1, 7, 1, 0, 12, 2, 22, 3, 9 } },
    };
    var tasks: [images.len]report.Task = undefined;
    for (&images, &tasks) |*image, *task| task.* = report.start("image", image.name, 1);
    var elapsed_ms: u64 = 0;
    while (true) : (elapsed_ms += 100) {
        var active = false;
        for (&images, tasks) |*image, task| {
            if (image.index == image.ticks.len) continue;
            try image.advance(elapsed_ms);
            if (image.index == image.ticks.len) task.done() else active = true;
        }
        try report.check();
        if (!active) break;
        if (report.animated()) {
            var empty: [0]std.c.pollfd = .{};
            _ = std.c.poll(&empty, 0, 100);
        }
    }
}
