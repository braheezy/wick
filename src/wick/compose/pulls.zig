const std = @import("std");
const Engine = @import("execute.zig").Engine;
const report = @import("../progress/report.zig");
const wire = @import("wire.zig");

pub const Job = struct {
    image: []const u8,
    service: ?[]const u8 = null,
    failure: ?anyerror = null,
    allow_failure: bool = false,

    fn start(self: Job) report.Task {
        const service = self.service orelse return report.start("image", self.image, 1);
        return report.start("pull", if (report.rich()) self.image else service, 1);
    }
};

pub fn limit(parallel: u8, targeted: bool) u8 {
    return if (targeted) 1 else parallel;
}

// Reconcile places one pull per missing image before any container mutations.
pub fn prefix(steps: []const @import("plan.zig").Step, engine: *Engine, width: usize) !usize {
    var jobs: [@import("model.zig").services_max]Job = undefined;
    var count: usize = 0;
    for (steps) |step| {
        if (step.action != .pull) break;
        jobs[count] = .{ .image = step.request.?.image, .service = step.service };
        count += 1;
    }
    if (count != 0) if (engine.eager) |eager| {
        eager.reserve(@min(count, width));
    };
    try run(engine, jobs[0..count], width, false);
    return count;
}

pub fn run(engine: *Engine, jobs: []Job, width: usize, ignore_errors: bool) !void {
    if (jobs.len == 0) return;
    std.debug.assert(width > 0 and width <= wire.parallel_max);
    var queue = Queue{ .eager = engine.eager, .jobs = jobs, .ignore_errors = ignore_errors, .quiet = engine.quiet_pull };
    var threads: [wire.parallel_max - 1]std.Thread = undefined;
    var count: usize = 0;
    while (count + 1 < @min(width, jobs.len)) : (count += 1) {
        threads[count] = std.Thread.spawn(.{}, Queue.worker, .{ &queue, engine.path, engine.env }) catch break;
    }
    queue.drain(engine);
    for (threads[0..count]) |thread| thread.join();
    for (jobs) |job| {
        const err = job.failure orelse continue;
        if (job.service) |service| std.debug.print("pull {s} failed\n", .{service});
        if (!ignore_errors and !job.allow_failure) return err;
        std.debug.print("wick compose: {s}: {s}\n", .{ job.image, @errorName(err) });
    }
}

const Queue = struct {
    eager: ?*@import("eager.zig") = null,
    jobs: []Job,
    ignore_errors: bool,
    quiet: bool,
    next: std.atomic.Value(usize) = .init(0),

    fn worker(self: *Queue, path: []const u8, env: ?std.process.Environ) void {
        var engine = Engine{ .path = path, .env = env };
        self.drain(&engine);
    }

    // Each claim grants exclusive access to a job until join. Close admission
    // on failure and let outstanding requests finish before returning.
    fn drain(self: *Queue, engine: *Engine) void {
        const previous = report.suppress_progress;
        report.suppress_progress = previous or self.quiet;
        defer report.suppress_progress = previous;
        for (0..self.jobs.len) |_| {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.jobs.len) return;
            const job = &self.jobs[i];
            const task = job.start();
            engine.pull(job.image) catch |err| {
                if (!self.ignore_errors and !job.allow_failure) self.next.store(self.jobs.len, .monotonic);
                job.failure = err;
                task.fail(err);
                continue;
            };
            task.done();
            if (self.next.load(.monotonic) >= self.jobs.len) {
                if (self.eager) |eager| eager.pulled(job.image, job.service orelse job.image);
            }
        }
    }
};
