// Dedicated Wick BuildKit VM. The host exposes only an owner-private Unix
// socket and the cache disk. No host directories are mapped into the VM.
const std = @import("std");
const provision = @import("builder/provision.zig");
const wisp = @import("wisp");
const Vm = wisp.Vm;
const config = @import("config");
const Nat = @import("network/Nat.zig");
const Shutdown = @import("shutdown");
const dtb = @embedFile("dtb");

const Control = struct {
    io: std.Io,
    phase: enum { boot, starting, running, stopping, done, failed } = .boot,
    nat: *Nat,
    shutdown: i32,
    idle_ms: i64,
    last_busy_ms: i64,
    started_ms: i64,
    heartbeat_ms: std.atomic.Value(i64),

    // Bound boot, loss of guest control and shutdown independently of
    // BuildKit traffic. The timer joins before the VM can be destroyed.
    fn watchdog(self: *Control, vm: *Vm) void {
        while (true) {
            std.Io.sleep(self.io, .fromSeconds(1), .awake) catch return;
            const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (now - self.heartbeat_ms.load(.acquire) < 30_000) continue;
            std.log.err("builder guest heartbeat timed out", .{});
            vm.requestStop();
            return;
        }
    }

    // Wick builder control v1. The pending listener owns the first
    // connection until PID 1 confirms that buildkitd accepts TCP.
    fn exchange(ctx: *anyopaque, line: []const u8, out: []u8) !usize {
        const self: *Control = @ptrCast(@alignCast(ctx));
        if (self.phase == .boot and std.mem.eql(u8, line, "TIME")) {
            self.phase = .starting;
            const now = std.Io.Clock.real.now(self.io).toSeconds();
            return (try std.fmt.bufPrint(out, "{d}\n", .{now})).len;
        }
        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        if (std.mem.startsWith(u8, line, "ERR ")) {
            std.log.err("builder guest: {s}", .{line[4..]});
            self.phase = .failed;
        } else if (self.phase == .starting and std.mem.eql(u8, line, "READY")) {
            try self.nat.activateBuilder();
            self.phase = .running;
            self.last_busy_ms = now;
            std.log.info("builder ready in {d} ms", .{now - self.started_ms});
        } else if (self.phase == .stopping and std.mem.eql(u8, line, "DONE")) {
            self.phase = .done;
        } else if (self.phase == .running and std.mem.eql(u8, line, "POLL")) {
            var poll = std.c.pollfd{ .fd = self.shutdown, .events = std.c.POLL.IN, .revents = 0 };
            const result = std.c.poll((&poll)[0..1], 1, 0);
            if (result < 0) return error.PollFailed;
            if (self.nat.builderBusy()) self.last_busy_ms = now;
            if (result > 0 or now - self.last_busy_ms >= self.idle_ms) {
                self.nat.drainBuilder();
                self.phase = .stopping;
            }
        } else return error.InvalidControl;
        self.heartbeat_ms.store(now, .release);
        out[0] = if (self.phase == .running) '1' else '0';
        out[1] = '\n';
        return 2;
    }
};

fn wake(ctx: *anyopaque) void {
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    vm.interrupt();
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "provision")) {
        return provision.run(io, args[2..]);
    }
    if (args.len != 4 and args.len != 5) return error.ExpectedKernelDiskSocket;
    const idle = if (args.len == 5) try std.fmt.parseInt(u32, args[4], 10) else 120;
    if (idle < 2 or idle > 86400) return error.InvalidIdleSeconds;
    const socket = args[3];
    if (!std.fs.path.isAbsolute(socket)) return error.AbsoluteSocketRequired;
    const parent = try std.Io.Dir.openDirAbsolute(io, std.fs.path.dirname(socket) orelse
        return error.InvalidSocketPath, .{ .follow_symlinks = false });
    defer parent.close(io);
    try provision.requirePrivate(parent.handle);
    // SAFETY: open initializes the shutdown descriptor before the first poll.
    var shutdown: Shutdown = undefined;
    try shutdown.open();
    defer shutdown.close();
    const dir = std.Io.Dir.cwd();
    const file = try dir.openFile(io, args[2], .{
        .mode = .read_write,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .follow_symlinks = false,
    });
    defer file.close(io);
    try provision.requirePrivate(file.handle);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.InvalidDisk;
    const kernel = try dir.readFileAlloc(io, args[1], arena, .limited(128 * 1024 * 1024));
    while (true) {
        const nat = try std.heap.page_allocator.create(Nat);
        defer std.heap.page_allocator.destroy(nat);
        nat.* = .{ .context = nat, .wake = wake };
        try nat.init();
        nat.prepareBuilder(socket) catch |err| {
            nat.deinit();
            return err;
        };
        defer dir.deleteFile(io, socket) catch |err| std.log.warn("builder socket: {s}", .{@errorName(err)});
        defer nat.deinit();
        std.log.info("BUILDKIT_HOST=unix://{s}", .{socket});
        var polls = [_]std.c.pollfd{
            .{ .fd = shutdown.fd, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = nat.listener, .events = std.c.POLL.IN, .revents = 0 },
        };
        if (std.c.poll(&polls, polls.len, -1) <= 0) return error.PollFailed;
        if (polls[0].revents != 0) return;
        if (polls[1].revents & std.c.POLL.IN == 0) return error.ListenerFailed;
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        var control = Control{
            .io = io,
            .shutdown = shutdown.fd,
            .idle_ms = @as(i64, idle) * 1000,
            .nat = nat,
            .started_ms = now,
            .heartbeat_ms = .init(now),
            .last_busy_ms = now,
        };
        try boot(&control, kernel, file, args[2]);
        std.log.info("builder stopped, cache disk released by guest", .{});
    }
}

fn boot(control: *Control, kernel: []const u8, file: std.Io.File, path: []const u8) !void {
    const vm = try Vm.init(std.heap.page_allocator, .{
        .kernel = kernel,
        .cpu_count = config.cpus,
        .ram_mib = config.ram_mib,
        .dtb = dtb,
        .initramfs = @embedFile("initramfs"),
        .initrd_capacity = config.initrd_capacity,
    });
    var disk: ?wisp.FileDisk = null;
    const result = run(control, vm, file, &disk, path);
    const stopped = vm.deinit();
    if (disk) |*d| try d.deinit();
    try stopped;
    try result;
}

fn run(control: *Control, vm: *Vm, file: std.Io.File, disk: *?wisp.FileDisk, path: []const u8) !void {
    try @import("builder/emulator.zig").load(control.io, path, vm.ram);
    const io = control.io;
    const nat = control.nat;
    nat.context = vm;
    try @import("builder/seed.zig").seedGuest(io, vm, dtb);
    disk.* = try wisp.FileDisk.init(io, vm, file);
    var net = wisp.net.Device.init(vm.ram, Vm.ram_base, @import("network/link.zig").guest_mac, .{
        .context = nat,
        .exchange = Nat.transmit,
        .queued = true,
    });
    defer net.disconnect();
    var channel = wisp.control.Device.init(vm.ram, Vm.ram_base, '1');
    channel.handler = .{ .context = control, .exchange = Control.exchange };
    var board = wisp.Board{ .control = &channel, .expansion = .{ .network = &net } };
    try vm.start(io, .{ .block = &disk.*.?.device });
    defer nat.stop();
    var timer = try io.concurrent(Control.watchdog, .{ control, vm });
    defer timer.cancel(io);
    while (true) {
        const asserted = net.transport.interruptAsserted();
        try nat.service(&net);
        if (!asserted and net.transport.interruptAsserted()) try vm.setInterrupt(37, true);
        switch (try vm.next()) {
            .progress => continue,
            .power_off => {
                if (control.phase != .done) return error.BuilderDisconnected;
                return;
            },
            .mmio => |op| {
                const result = try board.access(vm, op);
                if (control.phase == .done or control.phase == .failed) channel.handler = null;
                try vm.complete(result.value);
            },
        }
    }
}
