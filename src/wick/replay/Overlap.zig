// Worker-owned two-client replay. The vCPU hands off one event at a time.
// Keep the client sockets open through exit so stream and wait bytes are checked.
const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig");
const Frame = @import("../transport/protocol.zig").Frame;
const Self = @This();
const pairs = 4;

const Slot = struct {
    server: Server,
    started: std.Io.Timestamp,
    acknowledged: bool = false,
    stdout: bool = false,
    stderr: bool = false,
};

slots: [2]?Slot = .{ null, null },
generation: u32 = 0,
round: usize = 0,
pair_started: std.Io.Timestamp = .zero,
phase: enum {
    opening,
    holding,
    building,
    full,
    draining,
    interrupt,
    stopping,
    shutdown,
} = .opening,

pub fn deinit(self: *Self) void {
    for (&self.slots) |*slot| {
        if (slot.*) |*job| job.server.deinit();
        slot.* = null;
    }
}

fn begin(self: *Self, io: std.Io, base: *Server, index: usize) !Frame {
    if (self.slots[index] != null) return error.SlotsFull;
    const build = index == 1 and self.phase == .building;
    self.generation += 1;
    self.slots[index] = .{
        .started = std.Io.Clock.awake.now(io),
        .server = .{
            .job_id = self.generation,
            .listener = -1,
            .cancel = base.cancel,
            .replay = true,
            .source = base.source,
            .cache = build,
        },
    };
    if (index == 0) self.pair_started = self.slots[index].?.started;
    try self.slots[index].?.server.beginJob();
    return .{ .op = if (build) .build else .hold, .id = self.generation };
}

fn find(self: *Self, id: u32) !usize {
    for (&self.slots, 0..) |*slot, i| {
        if (slot.* != null and slot.*.?.server.job_id == id) return i;
    }
    return error.StaleJob;
}

fn output(io: std.Io, job: *Slot, event: Frame) !void {
    const stdout = event.op == .stdout;
    const seen = if (stdout) &job.stdout else &job.stderr;
    if (seen.*) return error.DuplicateStream;
    job.server.stream(stdout, event.data);
    // Check the client endpoint while the child still owns its pipes.
    var bytes: [512]u8 = undefined;
    const n = c.recv(job.server.peers[1], &bytes, bytes.len, c.MSG_PEEK | c.MSG_DONTWAIT);
    if (n <= 0 or std.mem.indexOf(u8, bytes[0..@intCast(n)], event.data) == null)
        return error.MissingStream;
    if (!job.stdout and !job.stderr) {
        const elapsed = job.started.durationTo(std.Io.Clock.awake.now(io));
        std.log.info("Wick job={d} first_byte_ns={d}", .{ event.id, elapsed.toNanoseconds() });
    }
    seen.* = true;
}

fn finish(self: *Self, io: std.Io, base: *Server, index: usize, code: u8) !void {
    const job = &self.slots[index].?;
    try job.server.finish(code);
    if (index == 1) {
        if (code != 7 or !job.stdout or !job.stderr) return error.BuildFailed;
        job.server.restarted = base.restarted or self.round > 0;
        try job.server.verify();
    } else {
        if (code != 137 or job.stderr) return error.CancelFailed;
        const stream = "\x01\x00\x00\x00\x00\x00\x00\x0cwick stdout\n";
        if (!job.stdout and self.phase != .interrupt) return error.MissingStream;
        try job.server.verifyClient(if (job.stdout) stream else "", "{\"StatusCode\":137}\n");
    }
    const elapsed = job.started.durationTo(std.Io.Clock.awake.now(io));
    std.log.info("Wick job={d} complete_ns={d}", .{
        job.server.job_id.?, elapsed.toNanoseconds(),
    });
    job.server.deinit();
    self.slots[index] = null;
}

pub fn step(self: *Self, io: std.Io, base: *Server, line: []const u8, out: []u8) !usize {
    if (self.phase == .opening) {
        if (!std.mem.eql(u8, line, "1 HELLO")) return error.ExpectedHello;
        self.phase = .holding;
        return (try self.begin(io, base, 0)).encode(out);
    }
    const event = try Frame.decode(line);
    if (event.op == .drained) {
        if (self.phase != .shutdown) return error.UnexpectedDrain;
        std.log.info("Wick overlap pairs={d} interrupted=1 shutdown_jobs=2", .{self.round});
        for (&self.slots) |*slot| {
            const job = (slot.* orelse return error.IncompleteShutdown);
            if (!job.acknowledged) return error.BeforeStart;
        }
        for (&self.slots) |*slot| {
            const server = &slot.*.?.server;
            try server.finish(137);
            try server.verifyClient("", "{\"StatusCode\":137}\n");
        }
        const ack = Frame{ .op = .done };
        return ack.encode(out);
    }
    const command = try self.react(io, base, event);
    return command.encode(out);
}

fn react(self: *Self, io: std.Io, base: *Server, event: Frame) !Frame {
    if (event.op == .busy) {
        if (self.phase != .full or event.id != self.generation) return error.UnexpectedBusy;
        self.phase = .draining;
        return .{ .op = .cancel, .id = self.slots[0].?.server.job_id.? };
    }
    if (event.op == .tick) return .{ .op = .next };
    const index = try self.find(event.id);
    const job = &self.slots[index].?;
    if (event.op == .started) {
        if (job.acknowledged) return error.DuplicateStart;
        job.acknowledged = true;
        switch (self.phase) {
            .holding => return .{ .op = .next },
            .building => {
                self.phase = .full;
                self.generation += 1;
                return .{ .op = .hold, .id = self.generation };
            },
            .interrupt => return .{ .op = .cancel, .id = event.id },
            .stopping => {
                if (index == 0) return self.begin(io, base, 1);
                self.phase = .shutdown;
                return .{ .op = .stop };
            },
            else => return error.UnexpectedStart,
        }
    }
    if (!job.acknowledged) return error.BeforeStart;
    switch (event.op) {
        .stdout, .stderr => {
            try output(io, job, event);
            if (self.phase == .holding) {
                self.phase = .building;
                return self.begin(io, base, 1);
            }
        },
        .exit => {
            if (self.phase != .draining and self.phase != .interrupt) return error.UnexpectedExit;
            try self.finish(io, base, index, try std.fmt.parseInt(u8, event.data, 10));
            if (self.slots[0] == null and self.slots[1] == null) {
                if (self.phase == .interrupt) {
                    self.phase = .stopping;
                } else {
                    const duration = self.pair_started.durationTo(std.Io.Clock.awake.now(io));
                    std.log.info("Wick pair_ns={d}", .{duration.toNanoseconds()});
                    self.round += 1;
                    self.phase = if (self.round == pairs) .interrupt else .holding;
                }
                return self.begin(io, base, 0);
            }
        },
        else => return error.UnexpectedEvent,
    }
    return .{ .op = .next };
}

test "late events cannot affect a reused slot or cancel a different generation" {
    var base = Server{ .listener = -1, .replay = true, .source = "/fixture" };
    var jobs = Self{};
    defer jobs.deinit();
    var buf: [32]u8 = undefined;
    _ = try jobs.step(std.testing.io, &base, "1 HELLO", &buf);
    try std.testing.expectError(error.SlotsFull, jobs.begin(std.testing.io, &base, 0));
    try std.testing.expectError(
        error.BeforeStart,
        jobs.step(std.testing.io, &base, "2 X 00000001 7", &buf),
    );
    _ = try jobs.step(std.testing.io, &base, "2 A 00000001", &buf);
    try std.testing.expectError(
        error.DuplicateStart,
        jobs.step(std.testing.io, &base, "2 A 00000001", &buf),
    );
    jobs.deinit();
    _ = try jobs.begin(std.testing.io, &base, 0);
    try std.testing.expectError(
        error.StaleJob,
        jobs.step(std.testing.io, &base, "2 X 00000001 137", &buf),
    );
    try std.testing.expectEqual(0, try jobs.find(2));
    try std.testing.expectError(
        error.UnexpectedDrain,
        jobs.step(std.testing.io, &base, "2 Z 00000000", &buf),
    );
}
