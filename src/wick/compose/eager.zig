// Speculative work never mutates a service. The plan and socket path live
// until join. Each worker owns a response buffer and one immutable task.
const std = @import("std");
const wire = @import("wire.zig");
const plan = @import("plan.zig");
const client = @import("../client.zig");
const report = @import("../progress/report.zig");
const Str = []const u8;
const Eager = @This();

const Work = struct {
    image: Str = "",
    name: Str = "",
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Work, path: Str) void {
        defer self.done.store(true, .release);
        var response = client.Response{ .receive_timeout_s = 300 };
        response.extraction = .{ .action = "extract", .name = self.name, .replica = 1, .phase = .progress, .detail = "Extracting" };
        // Busy, missing or replaced images fall back to authoritative
        // preparation during create/start. No retry of the speculative POST.
        const fd = response.open(path, "POST", wire.prepare_route, self.image, 204) catch return;
        defer _ = @import("c").close(fd);
        response.finish(fd) catch return;
        if (report.rich()) report.emit(.{ .action = "prepare", .name = self.name, .phase = .completed });
    }

    fn join(self: *Work) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

path: Str,
width: usize,
steps: []const plan.Step,
jobs: [wire.parallel_max]Work = @splat(.{}),
seen: [@import("model.zig").services_max]Str = undefined,
count: usize = 0,
mutex: std.c.pthread_mutex_t = .{},

pub fn finish(self: *Eager) void {
    for (&self.jobs) |*job| job.join();
}

fn remember(self: *Eager, image: Str) bool {
    for (self.seen[0..self.count]) |prior| if (std.mem.eql(u8, image, prior)) return false;
    if (self.count == self.seen.len) return false;
    self.seen[self.count] = image;
    self.count += 1;
    return true;
}

fn offer(self: *Eager, image: Str, name: Str, limit: usize) bool {
    for (self.jobs[0..limit]) |*job| {
        if (job.done.load(.acquire)) job.join();
        if (job.thread != null) continue;
        if (!self.remember(image)) return true;
        job.* = .{ .image = image, .name = name };
        job.thread = std.Thread.spawn(.{}, Work.run, .{ job, self.path }) catch return false;
        return true;
    }
    return false;
}

// The build label is borrowed from a temporary Buildx arena. Retain only
// matching plan strings. BuildKit owns one lane until the solve returns.
pub fn built(self: *Eager, name: Str) void {
    for (self.steps) |step| {
        if (step.action != .create or !std.mem.eql(u8, name, step.service)) continue;
        _ = self.offer(step.request.?.image, step.service, self.width -| 1);
        break;
    }
}

// Called only by pull workers with no further transfers to claim.
pub fn pulled(self: *Eager, image: Str, name: Str) void {
    if (std.c.pthread_mutex_lock(&self.mutex) != .SUCCESS) unreachable;
    defer if (std.c.pthread_mutex_unlock(&self.mutex) != .SUCCESS) unreachable;
    _ = self.offer(image, name, self.width);
}

// Make room for actual starts. Never speculate across an exclusive
// volume reservation. Only wait for the images this batch needs otherwise.
pub fn before(self: *Eager, steps: []const plan.Step, n: usize) void {
    for (0..n) |i| {
        const req = steps[i * 2].request.?;
        _ = self.remember(req.image);
        if (req.mounts_list.len != 0) self.finish();
        for (&self.jobs) |*job| {
            if (std.mem.eql(u8, job.image, req.image)) job.join();
        }
    }
    self.reserve(n);
}

pub fn reserve(self: *Eager, lanes: usize) void {
    for (self.jobs[self.width -| lanes..]) |*job| job.join();
}

pub fn fill(self: *Eager, steps: []const plan.Step, reserved: usize) void {
    const limit = self.width -| reserved;
    if (limit == 0) return;
    for (steps) |step| {
        if (step.action != .create) continue;
        if (!self.offer(step.request.?.image, step.service, limit)) break;
    }
}

test "preparation deduplicates references across batches" {
    var eager = Eager{ .path = "", .width = 2, .steps = &.{} };
    try std.testing.expect(eager.remember("db"));
    eager.finish();
    try std.testing.expect(!eager.remember("db"));
    try std.testing.expect(eager.remember("app"));
}
