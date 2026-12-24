// macOS 27.2 SDK hv_vcpu.h. Register access, run and destroy must stay on
// the creating thread. Only hv_vcpus_exit crosses thread boundaries.
const Secondary = @This();
const std = @import("std");
const hvf = @import("hvf");
const vcpu = @import("cpu.zig");

io: std.Io,
primary: hvf.hv_vcpu_t,
index: u8,
local_read: ?vcpu.LocalRead = null,
thread: ?std.Thread = null,
id: hvf.hv_vcpu_t = 0,
info: [*c]hvf.hv_vcpu_exit_t = null,
command: std.Io.Event = .unset,
parked: std.Io.Event = .unset,
pause: std.atomic.Value(bool) = .init(false),
shutdown: bool = false,
failure: ?anyerror = null,

// The owner changes these only while parked. The worker consumes the
// startup registers or previous trap result before the next guest entry.
online: bool = false,
launch: ?struct { pc: u64, context: u64 } = null,
pending: ?vcpu.Trap = null,
reply: ?struct { trap: vcpu.Trap, value: u64 } = null,

pub fn create(self: *Secondary) !void {
    self.thread = try std.Thread.spawn(.{}, work, .{self});
    self.parked.waitUncancelable(self.io);
    if (self.failure) |err| return err;
}

pub fn destroy(self: *Secondary) !void {
    const thread = self.thread orelse return;
    self.shutdown = true;
    self.command.set(self.io);
    thread.join();
    self.thread = null;
    if (self.failure) |err| return err;
}

fn work(self: *Secondary) void {
    vcpu.check("secondary create", hvf.hv_vcpu_create(&self.id, &self.info, null)) catch |err| {
        self.failure = err;
        self.parked.set(self.io);
        return;
    };
    defer vcpu.check("secondary destroy", hvf.hv_vcpu_destroy(self.id)) catch |err| {
        self.failure = err;
    };
    vcpu.configureCpu(self.id, self.info, self.index) catch |err| {
        self.failure = err;
    };
    // Each command returns one trap after any bounded local reads.
    while (true) {
        self.parked.set(self.io);
        self.command.waitUncancelable(self.io);
        self.command.reset();
        if (self.shutdown) return;
        self.enter() catch |err| {
            self.failure = err;
        };
        if (self.pending != null or self.failure != null) vcpu.wake(self.primary);
    }
}

fn enter(self: *Secondary) !void {
    if (self.launch) |start| {
        try vcpu.bootCpu(self.id, start.pc, start.context);
        self.launch = null;
    }
    if (self.reply) |answer| {
        try vcpu.replyCpu(self.id, answer.trap, answer.value);
        self.reply = null;
    }
    // A kick after a simultaneous exit can cancel the next run instead.
    // Consume that stale cancellation without waking the primary again.
    while (!self.pause.load(.acquire)) {
        const trap = try vcpu.runCpu(self.id, self.info, self.local_read, &self.pause);
        if (trap == .canceled) continue;
        self.pending = trap;
        return;
    }
}

pub fn releaseCpu(self: *Secondary) void {
    std.debug.assert(self.parked.isSet());
    std.debug.assert(self.pending == null);
    self.parked.reset();
    self.pause.store(false, .release);
    self.command.set(self.io);
}

pub fn park(self: *Secondary) void {
    self.pause.store(true, .release);
    if (!self.parked.isSet()) vcpu.wake(self.id);
}

pub fn wait(self: *Secondary) void {
    self.waitForPark(kick);
}

fn kick(self: *Secondary) void {
    vcpu.wake(self.id);
}

fn waitForPark(self: *Secondary, comptime retry: fn (*Secondary) void) void {
    std.debug.assert(self.pause.load(.acquire));
    // A peer often acknowledges the HVF kick before a timed wait can sleep.
    // Bound polling per barrier and retain the retry path for delayed peers.
    const spin_limit = 512;
    for (0..spin_limit) |_| {
        if (self.parked.isSet()) return;
        std.atomic.spinLoopHint();
    }
    if (self.parked.isSet()) return;
    // A peer can still be in HVF's wait-for-interrupt path after a kick.
    // Keep all memory borrowed until the peer acknowledges, even on cancel.
    const previous = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(previous);
    const interval: std.Io.Timeout = .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(10),
    } };
    for (0..8) |_| {
        if (self.parked.isSet()) return;
        self.parked.waitTimeout(self.io, interval) catch |err| switch (err) {
            error.Timeout => if (!self.parked.isSet()) retry(self),
            error.Canceled => unreachable, // cancellation is blocked above
        };
    }
    // Never abandon a live CPU. After bounded retries a cross-thread
    // requestStop can still interrupt every vCPU to complete the barrier.
    self.parked.waitUncancelable(self.io);
}

test "a missed peer kick is retried before returning guest memory to the owner" {
    const Mock = struct {
        fn acknowledge(cpu: *Secondary) void {
            std.debug.assert(!cpu.parked.isSet());
            cpu.parked.set(cpu.io);
        }
    };
    var cpu = Secondary{ .io = std.testing.io, .primary = 0, .index = 1 };
    cpu.pause.store(true, .release);
    cpu.waitForPark(Mock.acknowledge);
    try std.testing.expect(cpu.parked.isSet());
    cpu.waitForPark(Mock.acknowledge);
}
