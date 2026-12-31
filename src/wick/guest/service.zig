// Linux 6.12.121 include/uapi/asm-generic/unistd.h, pidfd_open, ppoll,
// kill and wait4. The guest agent owns the child until it has been reaped.
const std = @import("std");
const linux = std.os.linux;
const limits = @import("../transport/slots.zig");
const protocol = @import("../transport/protocol.zig");
const agent = @import("../agent.zig");
const stream = @import("../transport/stream_wire.zig");
const Channel = @import("stream_guest.zig");
const Job = @import("supervisor.zig").Job;
const Service = @This();
const Lifecycle = protocol.Lifecycle;
const cgroup = @import("cgroup.zig");
const Balancer = @import("../network/Balancer.zig");
const ExecChild = @import("ExecChild.zig");

fd: i32,
id: u8,
slot_index: u16,
pid: i32,
target: i32,
saved: *@import("rootfs.zig").LaunchRecord,
pool: ?*Pool = null,
pending: u8 = 0,
upload: bool = false,
last: u8 = 0,
inline_exec: protocol.InlineExec = .{},
execution: ?ExecChild = null,
samples: u8 = 0,
first_sample: ?std.Io.Timestamp = null,
refresh_pending: bool = false,
refresh_pid: i32 = -1,
channel: Channel = .{},
retained: usize = 0,
log_overflow: bool = false,
grace_ms: i64 = -1,
stop_at: std.Io.Timestamp = .zero,
killed: bool = false,
draining: bool = false,
action: u8 = 0,
restart_signal: u8 = 15,
stop_signal: linux.SIG = .TERM,
freezing: ?std.Io.Timestamp = null,
frozen: bool = false,
restart_fd: i32 = -1,
relaunch: bool = false,
policy_fd: i32 = -1,
attempts: @import("../container/restart.zig").Attempts = .{},
started: std.Io.Timestamp = .zero,
waiting: ?u8 = null,
automatic: bool = false,

pub fn serve(fd: i32, id: u8, connected: bool) !u8 {
    var slot: ?Live = try Live.start(fd, id, connected, null, .none, 0, -1, .fresh, .{});
    defer if (slot) |*live| live.deinit();
    while (slot) |*live| {
        const timeout_ms = try live.prepare();
        const count = linux.poll(&live.polls, live.polls.len, timeout_ms);
        if (linux.errno(count) == .INTR) continue;
        if (count > live.polls.len) return error.ServicePoll;
        if (live.polls[0].revents != 0) _ = try live.service.control(false);
        if (!try live.step()) continue;
        const code = try live.job.reap();
        if (live.service.restart_fd < 0) return code;
        try Live.retire(&slot);
        if (slot == null) return 125;
    }
    unreachable;
}

const Observer = @import("../monitor/observer.zig");
const host_ports = @import("../network/host_ports.zig");
const Upstreams = @import("../network/Upstreams.zig");
const Live = struct {
    upstreams: ?Upstreams = null,
    observed: @import("../network/publish.zig").Set = .{},
    scan_ticks: u8 = 0,
    member: ?*Observer.Member = null,
    joiner_exited: bool = false,
    service: Service,
    job: Job,
    polls: [12]linux.pollfd,
    probe: @import("Probe.zig") = .{},
    ready: i32,
    published: bool,
    name: [@import("../network/discovery.zig").labels_max]u8 = undefined,
    name_len: usize = 0,

    fn membership(live: *const Live) u8 {
        if (live.name_len == 0) return 0;
        return live.service.saved.membership;
    }

    fn dnsName(live: *const Live) []const u8 {
        const name = live.name[0..live.name_len];
        return if (std.mem.eql(u8, name, @import("../network/bridge.zig").standalone)) "" else name;
    }

    fn setup(live: *Live, pool: *Pool) !void {
        var message: [@import("../network/discovery.zig").labels_max]u8 = undefined;
        const count = linux.recvfrom(live.ready, &message, message.len, linux.MSG.TRUNC, null, null);
        if (linux.errno(count) == .INTR) return;
        if (count == 0 or linux.errno(count) == .CONNRESET) {
            live.polls[4].fd = -1;
            const saved = live.service.saved;
            if (saved.extraction) {
                const end = [_]u8{ '1', ' ', 'g', ' ', live.service.id, ' ', if (saved.prepared) '+' else '!', '\n' };
                try live.service.send(&end);
            }
            if (pool.host_pid and saved.prepared) {
                var frame: [32]u8 = undefined;
                try live.service.send(try std.fmt.bufPrint(&frame, "1 i {c} {d}\n", .{
                    live.service.id, live.service.pid,
                }));
            }
            if (saved.prepared and saved.monitored) {
                live.member = Observer.Member.create(saved.bytes[0..saved.len]) catch |err| {
                    std.debug.print("monitor member {s}\n", .{@errorName(err)});
                    return;
                };
            }
            return;
        }
        if (count == 25 and message[0] == '@' and live.service.saved.extraction) {
            var frame: [32]u8 = @splat(0);
            try live.service.send(try std.fmt.bufPrint(&frame, "1 g {c} {s}\n", .{ live.service.id, message[1..25] }));
            return;
        }
        if (count > 1 and count <= message.len and message[0] == cgroup.parent_request) {
            const result = cgroup.reserve(live.service.slot_index, message[1..count]);
            const reply = if (result) |_| "+" else |_| "-";
            _ = linux.sendto(live.ready, reply, 1, linux.MSG.NOSIGNAL, null, 0);
            return;
        }
        if (count == 1 and (message[0] == '?' or message[0] == 'D')) {
            const opened = if (message[0] == '?') pool.monitor.open() else pool.control.open(live.service.slot_index);
            opened catch {
                _ = linux.sendto(live.ready, "-", 1, linux.MSG.NOSIGNAL, null, 0);
                return;
            };
            _ = linux.sendto(live.ready, "+", 1, linux.MSG.NOSIGNAL, null, 0);
            return;
        }
        if (count == 1 and message[0] == '!') {
            const s = &live.service;
            if (s.policy_fd >= 0 or (!s.saved.retain_root and s.saved.policy.mode == .no)) return error.BadSetup;
            s.policy_fd = @import("rootfs.zig").cloneRoot(s.target, s.saved) catch {
                _ = linux.sendto(live.ready, "-", 1, linux.MSG.NOSIGNAL, null, 0);
                return;
            };
            s.started = now();
            _ = linux.sendto(live.ready, "+", 1, linux.MSG.NOSIGNAL, null, 0);
            return;
        }
        if (count == @sizeOf(Upstreams.Frame) and message[0] == '%') {
            if (live.name_len == 0 or live.upstreams != null) return error.BadSetup;
            live.upstreams = Upstreams.acquire(live.service.target, message[0..@sizeOf(Upstreams.Frame)]) catch {
                _ = linux.sendto(live.ready, "-", 1, linux.MSG.NOSIGNAL, null, 0);
                return;
            };
            _ = linux.sendto(live.ready, "+", 1, linux.MSG.NOSIGNAL, null, 0);
            return;
        }
        if (count > live.name.len or live.name_len != 0) return error.BadSetup;
        const isolated = std.mem.eql(u8, message[0..count], @import("../network/bridge.zig").standalone);
        if (!isolated and !@import("../network/discovery.zig").validLabels(message[0..count])) return error.BadSetup;
        @memcpy(live.name[0..count], message[0..count]);
        pool.attach(live, std.mem.sliceTo(live.name[0..count], 0)) catch |err| {
            std.debug.print("bridge {s}\n", .{@errorName(err)});
            _ = linux.sendto(live.ready, "-", 1, linux.MSG.NOSIGNAL, null, 0);
            return;
        };
        if (linux.sendto(live.ready, "+", 1, linux.MSG.NOSIGNAL, null, 0) == 1) live.name_len = count;
    }

    const Source = union(enum) {
        fresh,
        restart: *@import("rootfs.zig").LaunchRecord,
    };

    fn pinNamespace(pool: ?*Pool, saved: *@import("rootfs.zig").LaunchRecord, options: protocol.StartOptions) void {
        if (options.pid == .host) saved.host_pid = true;
        const index = options.ipc_peer orelse options.network_peer orelse
            if (options.pid == .service) options.pid.service else return;
        saved.pid_join = options.pid == .service;
        saved.network_peer = options.network_peer;
        saved.ipc_peer = options.ipc_peer;
        saved.namespace_fd = -1;
        const s = if (pool.?.slots[index]) |*owner| &owner.service else return;
        if (s.saved.sharesPid() or s.waiting != null or s.grace_ms >= 0) return;
        if (options.network_peer != null and (s.saved.host_network or s.saved.network_peer != null)) return;
        if (options.ipc_peer != null and s.saved.ipc_owner != options.ipc_peer) return;
        const raw = linux.fcntl(s.target, linux.F.DUPFD_CLOEXEC, 0);
        if (raw <= std.math.maxInt(i32)) saved.namespace_fd = @intCast(raw);
    }

    fn start(fd: i32, id: u8, connected: bool, pool: ?*Pool, stream_mode: stream.Mode, slot_index: u16, root_fd: i32, source: Source, options: protocol.StartOptions) !Live {
        // The final writer closes on execve or startup failure. Do not join
        // the child's mount namespace while it is still assembling the root.
        // A restart takes ownership of the original private mapping, including
        // secret grants. Never read a second launch packet from shared pages.
        const saved = switch (source) {
            .restart => |record| record,
            else => try @import("rootfs.zig").LaunchRecord.create(),
        };
        errdefer saved.destroy();
        if (options.host_network) saved.host_network = true;
        if (saved.host_network) {
            if (!connected or pool == null) return error.InvalidNetwork;
            try pool.?.uplink();
            if (!pool.?.listeners_mounted) {
                try host_ports.mount();
                pool.?.listeners_mounted = true;
            }
            pool.?.scan_at = .zero;
        }
        if (options.shareable_shm) |size| {
            // Report a failed mount through normal child startup so the
            // pool can drain this request and retain unrelated services.
            if (@import("shared_memory.zig").create(slot_index, size)) |_| {
                saved.ipc_owner = slot_index;
            } else |err| {
                saved.ipc_failure = err;
            }
        }
        pinNamespace(pool, saved, options);
        saved.extraction = options.extraction;
        saved.root_fd = root_fd;
        saved.prepared = false;
        saved.vip_port = 0;
        saved.timing = null;
        switch (options.packet) {
            .none => {},
            .secrets => try saved.secrets.consume(pool.?.pages.?, id),
            .settings => {
                saved.len = try @import("../container/runtime_secrets.zig").Packet.receive(&saved.bytes, pool.?.pages.?, id);
                saved.inline_settings = true;
            },
        }
        var ready: [2]i32 = undefined;
        if (pool != null) {
            if (linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &ready) != 0) return error.SocketPair;
        } else if (linux.pipe2(&ready, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        errdefer close(ready[0]);

        var channel = Channel{ .mode = stream_mode };
        errdefer channel.deinit(false);
        var child = blk: {
            const input = try channel.prepare();
            defer if (input) |input_fd| close(input_fd);
            defer close(ready[1]);
            const setup_fds = if (pool != null) ready else null;
            const mode: protocol.Mode = if (connected and pool == null) .NAT else .IMG;
            break :blk try agent.spawnSlot(
                fd,
                mode,
                false,
                null,
                input,
                slot_index,
                setup_fds,
                saved,
                stream_mode.terminal(),
            );
        };
        if (stream_mode == .output or stream_mode == .duplex) {
            _ = linux.fcntl(child.out, linux.F.SETPIPE_SZ, stream.capacity * 2);
        }
        if (stream_mode.terminal()) {
            close(child.out);
            child.out = channel.writer;
        }
        errdefer if (!stream_mode.terminal()) close(child.out);
        errdefer close(child.err);
        var job = Job{ .id = id, .child = child };
        errdefer _ = job.abort();
        const raw = linux.pidfd_open(child.pid, 0);
        if (raw > std.math.maxInt(i32)) return error.PidfdFailed;
        const pidfd: i32 = @intCast(raw);
        var polls: [12]linux.pollfd = @splat(.{ .fd = -1, .events = linux.POLL.IN, .revents = 0 });
        if (pool == null) polls[0].fd = fd;
        polls[1].fd = child.out;
        polls[2].fd = child.err;
        polls[4].fd = ready[0];
        return .{
            .job = job,
            .ready = ready[0],
            .published = connected and pool != null,
            .polls = polls,
            .service = .{
                .fd = fd,
                .id = id,
                .slot_index = slot_index,
                .pid = child.pid,
                .target = pidfd,
                .saved = saved,
                .pool = pool,
                .channel = channel,
            },
        };
    }

    // Only join the mount namespace. This process never executes user
    // code or inherits an application PID or memory budget.
    fn refresh(live: *Live) !void {
        const self = &live.service;
        self.refresh_pending = false;
        if (self.grace_ms >= 0) return self.reportRefresh(false);
        var pidfd: i32 = -1;
        const pid = ExecChild.fork(&pidfd) catch return self.reportRefresh(false);
        if (pid == 0) {
            close(self.fd);
            if (linux.setns(self.target, linux.CLONE.NEWNS) != 0) std.process.exit(125);
            const io = std.Io.Threaded.global_single_threaded.io();
            @import("../workspace/disk_guest.zig").refresh(io) catch std.process.exit(126);
            std.process.exit(0);
        }
        self.refresh_pid = pid;
        live.polls[8].fd = pidfd;
    }

    fn reapRefresh(live: *Live, cancel: bool) !bool {
        const pid = live.service.refresh_pid;
        std.debug.assert(pid > 0);
        if (cancel) {
            const result = linux.kill(pid, .KILL);
            if (result != 0 and linux.errno(result) != .SRCH) return error.SignalFailed;
        }
        var status: i32 = 0;
        if (linux.wait4(pid, &status, 0, null) != @as(usize, @intCast(pid)))
            return error.WaitFailed;
        close(live.polls[8].fd);
        live.polls[8].fd = -1;
        live.service.refresh_pid = -1;
        return status == 0;
    }

    fn deinit(live: *Live) void {
        live.releaseChild();
        live.service.saved.destroy();
    }

    fn releaseChild(live: *Live) void {
        if (live.member) |member| {
            member.destroy();
            live.member = null;
        }
        if (live.service.restart_fd >= 0) close(live.service.restart_fd);
        if (live.service.waiting != null) {
            if (live.service.policy_fd >= 0) close(live.service.policy_fd);
            return;
        }
        if (live.service.refresh_pid > 0) {
            _ = live.reapRefresh(true) catch std.process.exit(53);
        }
        if (live.service.execution) |*execution| execution.deinit();
        _ = live.job.abort();
        // Exiting PID namespace init kills any in-flight probe. Join its
        // launcher before releasing the mapping or reusing this slot.
        live.probe.disarm();
        if (live.probe.pid > 0) _ = live.probe.finish(&live.polls[10].fd) catch std.process.exit(53);
        if (live.service.policy_fd >= 0) close(live.service.policy_fd);
        close(live.service.target);
        live.service.channel.deinit(true);
        close(live.job.child.out);
        close(live.job.child.err);
        if (live.service.pool) |pool| pool.bridge.forward.cancel(live.service.slot_index);
        if (live.upstreams) |*servers| servers.close();
        close(live.ready);
    }

    // The old service is already reaped. Transfer the cloned mount to
    // the new child via fork, then close the supervisor copy on every path.
    fn retire(slot: *?Live) !void {
        const live = &slot.*.?;
        const service = &live.service;
        const automatic = service.waiting != null;
        const attempts = service.attempts;
        const root_fd = service.restart_fd;
        service.restart_fd = -1;
        defer if (root_fd >= 0) close(root_fd);
        const index = service.slot_index;
        const id = service.id;
        const fd = service.fd;
        const pool = service.pool;
        const published = live.published;
        const mode = service.channel.mode.afterRetry();
        const last = service.last;
        const retained = service.retained;
        const overflow = service.log_overflow;
        const saved = service.saved;
        // Only a successfully launched, reaped pool workload can hand off
        // its detached root. Closing the other descriptors must not drop it.
        if (root_fd < 0 and service.policy_fd >= 0 and saved.retain_root and
            (saved.prepared or automatic))
        {
            const stopped = &pool.?.stopped[index];
            std.debug.assert(stopped.* == null);
            stopped.* = .{
                .root = service.policy_fd,
                .saved = saved,
                .retained = retained,
                .overflow = overflow,
            };
            service.policy_fd = -1;
            live.releaseChild();
            slot.* = null;
            return cgroup.cleanup(index);
        }
        live.releaseChild();
        slot.* = null;
        if (root_fd < 0) {
            saved.destroy();
            @import("rootfs.zig").discardUpper(index);
            return cgroup.cleanup(index);
        }
        {
            errdefer saved.destroy();
            try cgroup.cleanup(index);
        }
        slot.* = Live.start(fd, id, published, pool, mode, index, root_fd, .{ .restart = saved }, .{}) catch |err| {
            std.debug.print("restart {s}\n", .{@errorName(err)});
            return;
        };
        const replacement = &slot.*.?.service;
        replacement.relaunch = true;
        replacement.automatic = automatic;
        if (automatic) replacement.attempts = attempts;
        replacement.retained = retained;
        replacement.last = last;
        replacement.log_overflow = overflow;
    }

    // The child has been reaped. Keep the slot active with a poll deadline
    // and no watched child descriptors. A stop cancels the retry.
    fn schedule(live: *Live, code: u8) !bool {
        const s = &live.service;
        if (s.saved.policy.mode == .no or s.policy_fd < 0 or s.grace_ms >= 0 or !s.saved.prepared) return false;
        if (s.saved.namespace_fd) |owner| {
            // The owner may itself be restarting. Its new namespace must
            // never be selected by an old sidecar's automatic retry.
            var event = linux.pollfd{ .fd = owner, .events = linux.POLL.IN, .revents = 0 };
            if (linux.poll(@ptrCast(&event), 1, 0) != 0) return false;
        }
        const current = now();
        const uptime = s.started.durationTo(current).toMilliseconds();
        _ = s.attempts.next(s.saved.policy, code, uptime) orelse return false;
        // Release PID, probe and pipe resources now, including for a long
        // backoff. Only the mapping, root and log/exec counters survive.
        const root = s.policy_fd;
        const mode = s.channel.mode;
        const executing = s.execution != null;
        s.policy_fd = -1;
        live.releaseChild();
        // The attach socket expires with the old process. Its replacement
        // sends logs without depending on a reader or keeping the slot active.
        s.channel.mode = mode.afterRetry();
        s.execution = null;
        s.restart_fd = root;
        s.waiting = code;
        s.stop_at = current;
        s.saved.prepared = false;
        var frame: [32]u8 = undefined;
        try s.send(try std.fmt.bufPrint(&frame, "1 P {c} {d}\n", .{ s.id, code }));
        if (executing) try s.report(125);
        try live.drainRequests();
        return true;
    }

    // Pool v1 l -CODE marks the exit of a manually restarted process.
    // Wait for the host to retire its streams before launching a new child.
    fn manualExit(live: *Live, code: u8) !void {
        const s = &live.service;
        var frame: [16]u8 = undefined;
        try s.send(try std.fmt.bufPrint(&frame, "1 l {c} -{d}\n", .{ s.id, code }));
        // Keep the old mode until releaseChild closes the PTY or pipe.
    }

    fn remaining(live: *Live) i32 {
        const s = &live.service;
        if (s.restart_fd < 0) return 0;
        return @intCast(@max(0, s.attempts.delay_ms - s.stop_at.durationTo(now()).toMilliseconds()));
    }

    // Requests already in transit at exit belong to the old process.
    fn drainRequests(live: *Live) !void {
        const s = &live.service;
        if (s.pending != 0) {
            s.last = s.pending;
            s.pending = 0;
            try s.report(125);
        }
        if (s.action != 0) try s.ackControl(false);
        if (s.samples != 0) {
            s.samples = 0;
            const frame = [_]u8{ '1', ' ', 's', ' ', s.id, ' ', '!', '\n' };
            try s.send(&frame);
        }
    }

    fn prepare(live: *Live) !i32 {
        if (live.service.waiting != null) {
            const s = &live.service;
            if (s.pending != 0 or s.action != 0 or s.samples != 0) return 0;
            return live.remaining();
        }
        const polls = &live.polls;
        const self = &live.service;
        if (live.joiner_exited) return 1;
        if (self.saved.sharesPid() or (polls[1].fd < 0 and polls[2].fd < 0)) polls[3].fd = self.target;
        if (polls[4].fd < 0 and self.pending != 0) try self.launch(polls[5..8]);
        if (polls[4].fd < 0 and self.refresh_pending) try live.refresh();
        var stop_ms = Channel.minimum(try self.timeout(), self.channel.preparePoll(&polls[9]));
        polls[11].fd = -1;
        if (self.execution) |*exec| {
            stop_ms = Channel.minimum(stop_ms, exec.input.preparePoll(&polls[11]));
        }
        if (polls[4].fd < 0 and (self.action != 0 or self.relaunch))
            return Channel.minimum(stop_ms, if (self.freezing == null) 0 else 1);
        if (live.probing()) {
            stop_ms = Channel.minimum(stop_ms, live.probe.delay(self.saved.timing.?, now()));
        }
        if (polls[4].fd >= 0 or self.samples == 0) return stop_ms;
        const ms = self.sampleDelay();
        return if (stop_ms < 0) ms else @min(ms, stop_ms);
    }

    fn probing(live: *const Live) bool {
        const s = &live.service;
        return !live.joiner_exited and live.polls[4].fd < 0 and s.saved.prepared and s.saved.timing != null and
            s.grace_ms < 0 and !s.frozen and s.action == 0 and !s.relaunch;
    }

    fn checkHealth(live: *Live) !void {
        const s = &live.service;
        const probe = &live.probe;
        const watch = &live.polls[10];
        const current = now();
        const code: u8 = if (watch.revents != 0)
            try probe.finish(&watch.fd)
        else blk: {
            if (!live.probing() or probe.delay(s.saved.timing.?, current) != 0) return;
            probe.launch(s.target, s.slot_index, s.saved, &watch.fd, current) catch break :blk 125;
            return;
        };
        probe.last = current;
        if (!live.probing()) return;
        const previous = probe.state;
        probe.state.record(s.saved.timing.?, probe.elapsed_ms, code);
        if (std.meta.eql(previous, probe.state)) return;
        // Wick pool v1 h. A timeout is distinct from a command that exits 124.
        var buf: [32]u8 = @splat(0);
        var result: [3]u8 = @splat(0);
        const detail = if (code == 124 and s.saved.probe_timeout) "T" else try std.fmt.bufPrint(&result, "{d}", .{code});
        try s.send(try std.fmt.bufPrint(&buf, "1 h {c} {d} {d} {s}\n", .{
            s.id, @backingInt(probe.state.Status), probe.state.FailingStreak, detail,
        }));
    }

    fn step(live: *Live) !bool {
        const polls = &live.polls;
        const self = &live.service;
        if (self.waiting != null) {
            try live.drainRequests();
            if (self.saved.namespace_fd != null and polls[3].revents != 0 and self.restart_fd >= 0) {
                close(self.restart_fd);
                self.restart_fd = -1;
            }
            return live.remaining() == 0;
        }
        if (polls[3].revents != 0 and polls[4].fd < 0) {
            if (!self.saved.sharesPid() or !self.saved.prepared) return true;
            // A descendant may still hold either output pipe open.
            live.joiner_exited = true;
            polls[3].fd = -1;
        }
        if (live.joiner_exited) {
            const empty = try cgroup.drain(self.slot_index);
            if (empty and polls[1].fd < 0 and polls[2].fd < 0 and
                self.execution == null and live.probe.pid < 0) return true;
        }
        if (polls[8].revents != 0) try self.reportRefresh(try live.reapRefresh(false));
        if (polls[4].revents != 0) {
            if (self.pool) |pool| try live.setup(pool) else polls[4].fd = -1;
        }
        if (polls[4].fd < 0 and self.relaunch) {
            self.relaunch = false;
            if (self.automatic) {
                self.automatic = false;
                if (self.saved.prepared) {
                    const frame = [_]u8{ '1', ' ', 'P', ' ', self.id, ' ', '+', '\n' };
                    try self.send(&frame);
                }
            } else try self.ackControl(self.saved.prepared);
        } else if (polls[4].fd < 0 and self.action != 0) {
            try self.applyControl();
        }
        if (live.probe.pid > 0 or live.probing()) try live.checkHealth();
        if (polls[4].fd < 0 and self.samples != 0 and self.sampleDelay() == 0)
            try self.reportSample();
        if (self.channel.mode != .none) {
            const pool = self.pool.?;
            try self.channel.inputStep(pool, self.slot_index, polls[9].revents != 0, 'I');
            try self.channel.retry(pool, self.slot_index, 'P');
        }
        for (polls[1..3], "OE") |*pipe, kind| {
            if (pipe.revents == 0 or self.channel.blocked) continue;
            if (self.channel.mode == .none) {
                try self.drain(pipe, kind, null);
            } else try self.channel.drain(self.pool.?, self.slot_index, pipe, kind);
        }
        if (self.execution) |*execution| try live.execStep(execution);
        return false;
    }

    fn outputBlocked(live: *const Live, index: usize) bool {
        return switch (index) {
            1, 2 => live.service.channel.blocked,
            5, 6 => live.service.execution.?.input.blocked,
            else => false,
        };
    }

    fn execStep(live: *Live, execution: *ExecChild) !void {
        const self = &live.service;
        const polls = &live.polls;
        const channel = &execution.input;
        if (self.pool) |pool| {
            try channel.inputStep(pool, self.slot_index, polls[11].revents != 0, 'J');
            try channel.retry(pool, self.slot_index, 'p');
        }
        for (polls[5..7], "oe") |*pipe, kind| {
            if (pipe.revents == 0 or channel.blocked) continue;
            if (self.inline_exec.detached) {
                try discardExecOutput(pipe, self.inline_exec.tty);
            } else if (self.pool != null and self.pool.?.pages != null) {
                try channel.drain(self.pool.?, self.slot_index, pipe, kind);
            } else try self.drain(pipe, kind, execution);
        }
        if (polls[5].fd < 0 and polls[6].fd < 0) polls[7].fd = execution.pidfd;
        if (polls[7].revents != 0) {
            const code = try execution.job.reap();
            const status = if (execution.overflow) @as(u8, 125) else code;
            execution.deinit();
            self.execution = null;
            polls[7].fd = -1;
            try self.report(status);
        }
    }
};

// Drain without retaining bytes or using console credit for a detached exec.
fn discardExecOutput(pipe: *linux.pollfd, tty: bool) !void {
    // SAFETY: read writes into this buffer and no bytes are consumed.
    var bytes: [4096]u8 = undefined;
    const n = linux.read(pipe.fd, &bytes, bytes.len);
    switch (linux.errno(n)) {
        .SUCCESS => if (n == 0) {
            pipe.fd = -1;
        },
        .AGAIN, .INTR => {},
        .IO => if (tty) {
            pipe.fd = -1;
        } else return error.ServiceRead,
        else => return error.ServiceRead,
    }
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(53);
}

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
}

fn signal(self: *Service, sig: linux.SIG) !void {
    const result = linux.kill(self.pid, sig);
    if (result != 0 and linux.errno(result) != .SRCH) return error.SignalFailed;
}

// Cover a full guest CPU quota period so a throttled service contributes
// both its running and throttled intervals. Only pending pairs arm a timer.
fn sampleDelay(self: *Service) i32 {
    const first = self.first_sample orelse return 0;
    return @intCast(@max(0, @as(i64, self.saved.sample_interval_ms) - first.durationTo(now()).toMilliseconds()));
}

fn sendMeter(self: *Service, reading: anyerror!protocol.Meter) !void {
    const meter = reading catch return;
    var buf: [32]u8 = undefined;
    try self.send(try std.fmt.bufPrint(&buf, "1 s {c} {s}\n", .{ self.id, meter.encode() }));
}

fn reportSample(self: *Service) !void {
    var buf: [32]u8 = undefined;
    std.debug.assert(self.samples == 1 or self.samples == 2);
    const value = @import("cgroup.zig").sample(
        self.slot_index,
        if (self.samples == 2) .baseline else .current,
    ) catch {
        self.samples = 0;
        self.first_sample = null;
        return self.send(try std.fmt.bufPrint(&buf, "1 s {c} !\n", .{self.id}));
    };
    if (self.samples == 1) {
        const meters = @import("meters.zig");
        try self.sendMeter(meters.cache(self.slot_index));
        try self.sendMeter(meters.block(self.slot_index));
        if (!self.saved.host_network and self.saved.network_peer == null)
            try self.sendMeter(meters.network(self.pid));
    }
    self.samples -= 1;
    self.first_sample = if (self.samples == 0) null else now();
    try self.send(try std.fmt.bufPrint(&buf, "1 s {c} {s}\n", .{ self.id, value.encode() }));
}

fn timeout(self: *Service) !i32 {
    if (self.grace_ms < 0 or self.killed) return -1;
    const remaining = self.grace_ms - self.stop_at.durationTo(now()).toMilliseconds();
    if (self.draining) {
        // Spend at most half the grace period (capped at five seconds)
        // draining, leaving the application time to handle the configured signal.
        const budget = @min(@divTrunc(self.grace_ms, 2), 5000);
        const left = remaining - (self.grace_ms - budget);
        if (left > 0 and self.hasFlows()) return @intCast(left);
        self.draining = false;
        if (remaining > 0) try self.signal(self.stop_signal);
    }
    if (remaining > 0) return @intCast(remaining);
    try self.signal(.KILL);
    self.killed = true;
    return -1;
}

fn control(self: *Service, awaiting_ack: bool) !bool {
    var buf: [32]u8 = undefined;
    const n = linux.read(self.fd, &buf, buf.len);
    if (n < 6 or n > buf.len or buf[n - 1] != '\n' or buf[4] != self.id)
        return error.BadServiceCommand;
    if (awaiting_ack and n == 6 and std.mem.eql(u8, buf[0..4], "1 A ")) return true;
    try self.command(buf[0..n]);
    return false;
}

fn resize(self: *Service, buf: []const u8) !void {
    const n = buf.len;
    // Extended W carries the exec serial followed by its packed winsize.
    // Ignore a resize crossing the final exit acknowledgement.
    if (n == 17) {
        const serial = try std.fmt.parseInt(u8, buf[6..8], 16);
        const size = try std.fmt.parseInt(u32, buf[8..16], 16);
        if (serial == 0 or size >> 16 == 0 or size & 0xffff == 0) return error.BadServiceCommand;
        if (self.execution) |*child| {
            if (child.serial == serial and child.input.mode.terminal()) try child.input.resize(size);
        } else if (self.pending == serial and self.inline_exec.tty) {
            self.inline_exec.size = size;
        }
        return;
    }
    if (n <= 15) {
        try self.channel.resize(try std.fmt.parseInt(u32, buf[6 .. n - 1], 16));
        return;
    }
    return error.BadServiceCommand;
}

fn command(self: *Service, buf: []const u8) !void {
    const n = buf.len;
    if (n >= 8 and n <= 12 and std.mem.eql(u8, buf[0..4], "1 L ") and buf[5] == ' ') {
        const lifecycle_request = try Lifecycle.Command.parse(buf[6 .. n - 1]);
        const code = lifecycle_request.code;
        if (code < Lifecycle.restart and lifecycle_request.sig != 15) return error.BadServiceCommand;
        self.restart_signal = lifecycle_request.sig;
        if (!Lifecycle.valid(code) or self.action != 0 or self.relaunch) return error.BadServiceCommand;
        self.action = code;
        return;
    }
    if (n == 6 and std.mem.startsWith(u8, buf, "1 I ") and self.pool != null)
        return self.channel.wakeInput();
    if (n >= 8 and std.mem.eql(u8, buf[0..4], "1 W ") and buf[5] == ' ') return self.resize(buf);
    if (n == 8 and std.mem.eql(u8, buf[0..4], "1 S ") and buf[5] == ' ') {
        if (self.pool == null or self.samples != 0 or (buf[6] != '1' and buf[6] != '2'))
            return error.BadServiceCommand;
        self.samples = buf[6] - '0';
        return;
    }
    if (n == 6 and std.mem.eql(u8, buf[0..4], "1 R ")) {
        if (self.pool == null or !self.pool.?.volumes or self.refresh_pending or
            self.refresh_pid > 0) return error.BadServiceCommand;
        self.refresh_pending = true;
        return;
    }
    const upload = n >= 9 and std.mem.eql(u8, buf[0..4], "1 M ");
    if (n >= 9 and (upload or std.mem.eql(u8, buf[0..4], "1 J ")) and buf[5] == ' ') {
        return self.queueExec(buf, upload);
    }
    if (n < 8 or !std.mem.eql(u8, buf[0..4], "1 K ") or buf[5] != ' ')
        return error.BadServiceCommand;
    const request = try Lifecycle.Command.parse(buf[6 .. n - 1]);
    const seconds = request.code;
    if (seconds > protocol.grace_max_s) return error.BadServiceCommand;
    if (self.waiting != null) {
        if (self.restart_fd >= 0) {
            if (self.saved.retain_root) self.policy_fd = self.restart_fd else close(self.restart_fd);
        }
        self.restart_fd = -1;
        return;
    }
    if (self.restart_fd >= 0) {
        close(self.restart_fd);
        self.restart_fd = -1;
    } else if (self.grace_ms >= 0) return error.BadServiceCommand;
    if (self.frozen or self.freezing != null) {
        try cgroup.freeze(self.slot_index, false);
        self.freezing = null;
        self.frozen = false;
    }
    try self.stop(seconds, request.sig);
}

fn queueExec(self: *Service, buf: []const u8, upload: bool) !void {
    const n = buf.len;
    var tag: [1]u8 = undefined;
    _ = try std.fmt.hexToBytes(&tag, buf[6..8]);
    if (tag[0] != protocol.nextSerial(self.last) or self.execution != null or self.pending != 0)
        return error.BadServiceCommand;
    self.inline_exec = try protocol.InlineExec.decode(buf[8 .. n - 1]);
    if ((self.inline_exec.stdin or self.inline_exec.tty) and (self.pool == null or self.pool.?.pages == null))
        return error.BadServiceCommand;
    self.upload = upload;
    self.pending = tag[0];
}

fn hasFlows(self: *const Service) bool {
    const pool = self.pool orelse return false;
    const relay = pool.relay orelse return false;
    return relay.members.isSet(self.slot_index) and relay.busy(self.slot_index);
}

fn stop(self: *Service, seconds: u8, sig: u8) !void {
    self.stop_signal = @fromBackingInt(@intCast(sig));
    self.stop_at = now();
    self.grace_ms = @as(i64, seconds) * 1000;
    self.draining = seconds != 0 and self.hasFlows();
    if (seconds != 0 and !self.draining) try self.signal(self.stop_signal);
    _ = try self.timeout();
}

fn ackControl(self: *Service, success: bool) !void {
    self.action = 0;
    const frame = [_]u8{ '1', ' ', 'l', ' ', self.id, ' ', if (success) '+' else '!', '\n' };
    try self.send(&frame);
}

fn applyControl(self: *Service) !void {
    const code = self.action;
    if (self.grace_ms >= 0) return self.ackControl(false);
    if (code >= Lifecycle.restart) {
        if (self.execution != null or self.frozen)
            return self.ackControl(false);
        self.restart_fd = @import("rootfs.zig").retainRoot(self.target, self.saved) catch |err| {
            std.debug.print("retain root {s}\n", .{@errorName(err)});
            return self.ackControl(false);
        };
        self.action = 0;
        return self.stop(code - Lifecycle.restart, self.restart_signal);
    }
    if (code == Lifecycle.pause or code == Lifecycle.unpause) {
        const pause = code == Lifecycle.pause;
        if (self.freezing == null) {
            cgroup.freeze(self.slot_index, pause) catch return self.ackControl(false);
            self.freezing = now();
        }
        // Keep polling other slots while tasks reach a freezer checkpoint.
        if ((cgroup.frozen(self.slot_index) catch !pause) != pause) {
            if (self.freezing.?.durationTo(now()).toMilliseconds() < 1000) return;
            try cgroup.freeze(self.slot_index, self.frozen);
            self.freezing = null;
            return self.ackControl(false);
        }
        self.freezing = null;
        self.frozen = pause;
        return self.ackControl(true);
    }
    std.debug.assert(code > 0 and code < Lifecycle.signals.len);
    try self.ackControl(linux.kill(self.pid, @fromBackingInt(@intCast(code))) == 0);
}

fn launch(self: *Service, polls: *[3]linux.pollfd) !void {
    self.last = self.pending;
    self.pending = 0;
    if (self.grace_ms >= 0) return self.report(125);
    try @import("../workspace/disk_guest.zig").snapshot(self.upload);
    const execution = ExecChild.spawn(
        self.fd,
        self.target,
        self.id,
        self.last,
        &self.inline_exec,
        self.slot_index,
        self.saved,
    ) catch
        return self.report(125);
    self.execution = execution;
    polls[0].fd = execution.job.child.out;
    polls[1].fd = execution.job.child.err;
}

fn reportRefresh(self: *Service, success: bool) !void {
    const frame = [_]u8{ '1', ' ', 'r', ' ', self.id, ' ', if (success) '+' else '!', '\n' };
    try self.send(&frame);
}

fn report(self: *Service, code: u8) !void {
    var frame: [32]u8 = undefined;
    const line = try std.fmt.bufPrint(&frame, "1 x {c} {x:0>2} {d}\n", .{ self.id, self.last, code });
    try self.send(line);
}

fn send(self: *Service, line: []const u8) !void {
    if (self.pool) |pool| return pool.send(self.id, self.slot_index, line);
    if (linux.write(self.fd, line.ptr, line.len) != line.len) return error.Disconnected;
    // One exec, lifecycle request and stop may cross the acknowledgement.
    for (0..4) |_| {
        if (try self.control(true)) return;
    }
    return error.MissingAck;
}

fn drain(self: *Service, pipe: *linux.pollfd, kind: u8, execution: ?*ExecChild) !void {
    var bytes: [4096]u8 = undefined;
    const retained = if (execution) |e| &e.sent else &self.retained;
    const left = protocol.log_limit - retained.*;
    const chunk: usize = if (execution != null) protocol.exec_chunk else protocol.log_chunk;
    const size = if (left == 0) bytes.len else @min(left, chunk);
    const n = linux.read(pipe.fd, &bytes, size);
    if (n > size) return error.ServiceRead;
    if (n == 0) {
        pipe.fd = -1;
        return;
    }
    if (left == 0) {
        if (execution) |e| e.overflow = true else self.log_overflow = true;
        return;
    }
    var frame: [32]u8 = undefined;
    const line = if (execution) |e|
        try std.fmt.bufPrint(&frame, "1 {c} {c} {x:0>2} {x}\n", .{ kind, self.id, e.serial, bytes[0..n] })
    else
        try std.fmt.bufPrint(&frame, "1 {c} {c} {x}\n", .{ kind, self.id, bytes[0..n] });
    retained.* += n;
    try self.send(line);
}

// A stopped slot owns no running job, watch, cgroup or live child mount.
// Its generation ends on a D command, or at pool shutdown.
const Stopped = struct {
    root: i32,
    saved: *@import("rootfs.zig").LaunchRecord,
    retained: usize,
    overflow: bool,

    fn discard(self: Stopped) void {
        close(self.root);
        self.saved.destroy();
    }
};

// One console reader and one outstanding guest reply. Slot reuse is fenced
// by the host's exit acknowledgement, including commands crossing that exit.
const Pool = struct {
    stopped: []?Stopped,
    host_pid: bool,
    monitor: Observer = .{},
    control: @import("Control.zig") = .{},
    volumes: bool,
    network: bool,
    mutation: [32]u8 = undefined,
    disk_reply: [32]u8 = undefined,
    mutation_len: usize = 0,
    writeback: bool = false,
    bridge: @import("../network/bridge.zig") = .{},
    standalone_bridge: @import("../network/bridge.zig") = .{},
    relay: ?*Balancer = null,
    vip_configured: bool = false,
    uplink_configured: bool = false,
    fd: i32,
    slots: []?Live,
    pages: ?*@import("../transport/ring.zig").Region = null,
    transferring: bool = false,
    result: ?usize = null,
    seeded: bool = false,
    done: bool = false,

    // Linux 6.12.121 include/uapi/linux/eventpoll.h. Only PID 1 mutates
    // registrations. Park stable detached services until a pipe, pidfd or
    // control command needs them. Remove every watch before slot reuse.
    epoll: i32,
    active: std.StaticBitSet(limits.max) = .empty,
    received_work: bool = false,

    listeners_mounted: bool = false,
    scan_at: ?std.Io.Timestamp = null,

    fn listenerDelay(self: *Pool) !i32 {
        const last = self.scan_at orelse return -1;
        const elapsed = last.durationTo(now()).toMilliseconds();
        if (elapsed < 500) return @intCast(500 - elapsed);
        self.scan_at = null;
        const io = std.Io.Threaded.global_single_threaded.io();
        var scan = host_ports.Scan{};
        scan.read(io);
        for (self.slots, 0..) |*slot, i| {
            const live = if (slot.*) |*v| v else continue;
            const s = &live.service;
            if (!s.saved.host_network) continue;
            self.scan_at = now();
            if (s.waiting != null or live.polls[4].fd >= 0 or !s.saved.prepared) continue;
            const set = scan.owned(io, i);
            live.scan_ticks += 1;
            if (live.scan_ticks < 10 and std.meta.eql(set, live.observed)) continue;
            live.observed = set;
            live.scan_ticks = 0;
            var buf: [24]u8 = undefined;
            var frame: [32]u8 = undefined;
            try s.send(try std.fmt.bufPrint(&frame, "1 n {c} .{s}\n", .{ s.id, host_ports.encode(&set, &buf) }));
            if (self.received_work) return 0;
        }
        return if (self.scan_at != null) 500 else -1;
    }

    fn uplink(self: *Pool) !void {
        if (self.uplink_configured) return;
        try @import("../network/network.zig").router();
        try self.bridge.forward.open();
        self.uplink_configured = true;
    }

    fn attach(self: *Pool, live: *Live, name: []const u8) !void {
        const service = &live.service;
        const isolated = std.mem.eql(u8, name, @import("../network/bridge.zig").standalone);
        if (isolated and (!live.published or service.saved.vip_port != 0)) return error.InvalidPublication;
        const bridge = if (isolated) &self.standalone_bridge else &self.bridge;
        try bridge.attach(service.pid, service.slot_index, isolated, service.saved.membership);
        if (!isolated) {
            var bits = service.saved.membership;
            while (bits != 0) : (bits &= bits - 1) {
                const lane: u3 = @intCast(@ctz(bits));
                try bridge.gateway(lane, if (service.saved.endpoints[lane]) |ep| ep.pool.gateway else 0);
            }
        }
        const port = service.saved.vip_port;
        const bindings = service.saved.bindings;
        if (!live.published and bindings.len != 0) return error.InvalidPublication;
        if (live.published) try self.uplink();
        if (port == 0 and bindings.len == 0) return;
        const net = @import("../network/network.zig");
        if (port != 0 and !self.vip_configured) {
            try net.configureSubnet("wick0:vip", @import("../network/discovery.zig").vip, @splat(255));
            self.vip_configured = true;
        }
        if (self.relay == null) self.relay = try Balancer.create();
        const relay = self.relay.?;
        errdefer if (relay.count == 0) {
            relay.destroy();
            self.relay = null;
        };
        try relay.attach(service.slot_index, name, port, bindings, service.saved.gateway_lane);
    }

    pub fn routable(self: *Pool, index: usize) bool {
        const live = if (self.slots[index]) |*item| item else return false;
        const s = &live.service;
        if (live.polls[4].fd >= 0 or !s.saved.prepared or live.polls[3].revents != 0)
            return false;
        if (s.grace_ms >= 0 or s.frozen or s.action != 0 or s.relaunch) return false;
        return s.saved.timing == null or live.probe.state.Status == .healthy;
    }

    fn retireBackend(self: *Pool, index: usize) void {
        self.control.retire(index);
        const relay = self.relay orelse return;
        relay.remove(index);
        if (relay.count == 0) {
            relay.destroy();
            self.relay = null;
        }
    }

    fn watchIdle(self: *Pool, index: usize, op: u32) !void {
        const live = &self.slots[index].?;
        var event = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = index } };
        const probe_fd = if (live.probe.pid > 0) live.polls[10].fd else live.probe.timer;
        for ([_]i32{ live.polls[1].fd, live.polls[2].fd, live.polls[3].fd, probe_fd }) |fd| {
            if (fd < 0) continue;
            if (linux.epoll_ctl(self.epoll, op, fd, &event) != 0)
                return error.ServiceWatch;
        }
    }

    fn activate(self: *Pool, index: usize) !void {
        if (self.active.isSet(index)) return;
        try self.watchIdle(index, linux.EPOLL.CTL_DEL);
        self.slots[index].?.probe.disarm();
        self.active.set(index);
    }

    fn park(self: *Pool, index: usize) !void {
        const live = &self.slots[index].?;
        const service = &live.service;
        if (service.waiting != null or live.joiner_exited) return;
        if (live.polls[4].fd >= 0 or service.channel.mode.attached()) return;
        if (service.channel.buffer != null or service.channel.blocked) return;
        if (service.action != 0 or service.relaunch) return;
        if (service.grace_ms >= 0 or service.samples != 0) return;
        if (service.pending != 0 or service.execution != null) return;
        if (service.refresh_pending or service.refresh_pid >= 0) return;
        if (live.probing() and live.probe.pid < 0) {
            const ms = live.probe.delay(service.saved.timing.?, now());
            if (!live.probe.arm(ms)) return;
        }
        if (live.polls[1].fd < 0 and live.polls[2].fd < 0) live.polls[3].fd = service.target;
        try self.watchIdle(index, linux.EPOLL.CTL_ADD);
        self.active.unset(index);
    }

    fn wakeIdle(self: *Pool) !void {
        // Collect the entire batch before processing commands. Multiple
        // pipes may wake one slot. Level readiness survives the next poll.
        var events: [64]linux.epoll_event = undefined;
        const n = linux.epoll_wait(self.epoll, &events, events.len, 0);
        if (linux.errno(n) == .INTR) return;
        if (n > events.len) return error.ServicePoll;
        for (events[0..n]) |event| try self.activate(event.data.u64);
    }

    fn occupied(self: *const Pool) bool {
        for (self.slots) |*slot| if (slot.* != null) return true;
        return false;
    }

    // A surviving sidecar could retain the old veth or IPC namespace
    // across slot reuse. Terminate its private init before owner restart.
    fn stopNamespacePeers(self: *Pool, index: usize) !void {
        for (self.slots) |*slot| {
            const live = if (slot.*) |*item| item else continue;
            const peer = live.service.saved.network_peer orelse live.service.saved.ipc_peer orelse continue;
            if (peer != index or live.service.waiting != null) continue;
            try live.service.signal(.KILL);
        }
    }

    fn startOptions(self: *Pool, buf: []u8) !protocol.StartOptions {
        const n = buf.len;
        var options = protocol.StartOptions{};
        if (n != 25) {
            if (n < 27 or n > 31 or std.mem.indexOfScalar(u8, " GNB", buf[24]) == null) return error.BadServiceCommand;
            options = try protocol.StartOptions.decode(buf[26 .. n - 1], self.slots.len, self.host_pid);
            options.extraction = buf[24] == 'G' or buf[24] == 'B';
            if (options.network_peer != null and buf[24] != ' ' and buf[24] != 'G') return error.BadServiceCommand;
            options.host_network = buf[24] == 'N' or buf[24] == 'B';
            if (self.pages == null and (options.packet != .none or buf[25] != '0')) return error.BadServiceCommand;
            options.mode = switch (buf[25]) {
                '0' => if (options.packet != .none or options.extraction or options.host_network or options.pid != .private or options.network_peer != null or options.ipc_peer != null or options.shareable_shm != null) .none else return error.BadServiceCommand,
                '1'...@backingInt(stream.Mode.output_open) => @fromBackingInt(buf[25]),
                else => return error.BadServiceCommand,
            };
            buf[24] = '\n';
        }
        return options;
    }

    fn receive(self: *Pool, awaiting: ?u8, expected_bank: u8) !bool {
        var buf: [32]u8 = undefined;
        const n = linux.read(self.fd, &buf, buf.len);
        if (n < 6 or n > buf.len or buf[n - 1] != '\n') return error.BadServiceCommand;
        const line = buf[0..n];
        const tag = line[1];
        if (tag != ' ' and (line[2] == 'V' or std.mem.eql(u8, line[2..], "STOP\n")))
            return error.BadServiceCommand;
        line[1] = ' ';
        if (std.mem.eql(u8, line, "1 STOP\n")) {
            if (self.occupied()) return error.EarlyStop;
            self.done = true;
            return true;
        }
        if (n >= 8 and std.mem.startsWith(u8, line, "1 b ")) {
            if (!self.transferring or expected_bank != tag or awaiting != line[4] or line[5] != ' ') return error.BadAck;
            const text = line[6 .. n - 1];
            self.result = if (std.mem.eql(u8, text, "-")) null else try stream.length(text);
            return true;
        }
        if (n == 6 and std.mem.startsWith(u8, line, "1 A ")) {
            if (self.transferring) return error.BadAck;
            if (expected_bank != tag or awaiting == null or awaiting.? != line[4]) return error.BadAck;
            return true;
        }
        self.received_work = true;
        // A volume request may cross an outstanding service ACK. Delay
        // its reply until the console is free again.
        if (self.volumes and std.mem.startsWith(u8, line, "1 V ")) {
            if (self.mutation_len != 0) return error.DuplicateMutation;
            @memcpy(self.mutation[0..n], line);
            self.mutation_len = n;
            // An import grants the previous snapshot acknowledgement.
            return awaiting == 'V' and std.mem.eql(u8, line, "1 V W apply\n");
        }
        // Wick pool v1. D forgets an exited generation. U starts it with
        // the requested stream mode, without reading another secret packet.
        if (n == 6 and std.mem.startsWith(u8, line, "1 D ")) {
            const i = try limits.resolve(tag, line[4], self.slots.len);
            const old = self.stopped[i] orelse return error.UnknownService;
            if (self.slots[i] != null) return error.DuplicateStart;
            self.stopped[i] = null;
            old.discard();
            @import("rootfs.zig").discardUpper(i);
            return false;
        }
        if (n == 10 and std.mem.startsWith(u8, line, "1 U ")) {
            if (line[5] != ' ' or line[7] != ' ') return error.BadServiceCommand;
            const i = try limits.resolve(tag, line[4], self.slots.len);
            if (line[6] < '0' or line[6] > @backingInt(stream.Mode.output_open)) return error.BadServiceCommand;
            const mode: stream.Mode = @fromBackingInt(line[6]);
            if (mode != .none and self.pages == null) return error.BadServiceCommand;
            const published = switch (line[8]) {
                '0' => false,
                '1' => if (self.network) true else return error.BadServiceCommand,
                else => return error.BadServiceCommand,
            };
            const old = self.stopped[i] orelse return error.UnknownService;
            if (self.slots[i] != null) return error.DuplicateStart;
            self.stopped[i] = null;
            defer close(old.root);
            self.slots[i] = try Live.start(self.fd, line[4], published, self, mode, i, old.root, .{ .restart = old.saved }, .{});
            const service = &self.slots[i].?.service;
            service.retained = old.retained;
            service.log_overflow = old.overflow;
            self.active.set(i);
            return false;
        }
        if (std.mem.startsWith(u8, line, "1 DET ") or std.mem.startsWith(u8, line, "1 PUB ")) {
            const options = try self.startOptions(line);
            const mode = options.mode;
            const request = try protocol.Request.decode(buf[0..25]);
            if (request.mode != .DET and !(self.network and request.mode == .PUB)) return error.BadServiceCommand;
            const index = try limits.resolve(tag, request.id, self.slots.len);
            const slot = &self.slots[index];
            if (slot.* != null or self.stopped[index] != null) return error.DuplicateStart;
            if (!self.seeded) {
                try agent.seedClock(request.unix_ns.?);
                self.seeded = true;
            }
            slot.* = try Live.start(self.fd, request.id, request.mode == .PUB, self, mode, index, -1, .fresh, options);
            self.active.set(slot.*.?.service.slot_index);
            return false;
        }
        const slot = &self.slots[try limits.resolve(tag, line[4], self.slots.len)];
        if (slot.*) |*live| {
            try self.activate(live.service.slot_index);
            try live.service.command(line);
        } else if (expected_bank != tag or awaiting != line[4]) return error.UnknownService;
        return false;
    }

    pub fn transfer(self: *Pool, index: u16, kind: u8, size: usize) !?usize {
        std.debug.assert(!self.transferring and self.pages != null);
        self.transferring = true;
        defer self.transferring = false;
        var frame: [32]u8 = undefined;
        const id = limits.id(index);
        try self.send(id, index, try std.fmt.bufPrint(&frame, "1 B {c} {c}{d}\n", .{ id, kind, size }));
        return self.result;
    }

    fn send(self: *Pool, id: u8, index: usize, line: []const u8) !void {
        var frame: [32]u8 = undefined;
        @memcpy(frame[0..line.len], line);
        frame[1] = limits.bank(index);
        if (linux.write(self.fd, &frame, line.len) != line.len) return error.Disconnected;
        // Each slot admits at most one start, one exec, one refresh, one stats request, two resizes, one input wake, one lifecycle request and one stop before ACK.
        // One shared volume mutation may also cross the acknowledgement.
        for (0..9 * self.slots.len + 2) |_| if (try self.receive(id, frame[1])) return;
        return error.MissingAck;
    }

    fn checkpoint(self: *Pool, frame: []const u8) []const u8 {
        const reject = "1 V !\n";
        if (!self.writeback or self.occupied()) return reject;
        const apply = std.mem.eql(u8, frame, "1 V W apply\n");
        const initial = std.mem.eql(u8, frame, "1 V W init\n");
        if (!apply and !initial and !std.mem.eql(u8, frame, "1 V W scan\n")) return reject;
        const io = std.Io.Threaded.global_single_threaded.io();
        @import("../workspace/writeback_guest.zig").run(io, apply, initial) catch |err| switch (err) {
            error.CaseCollision => return "1 V C\n",
            else => return reject,
        };
        return "1 V +\n";
    }

    fn inspectSize(self: *Pool, frame: []const u8) ![]const u8 {
        const index = try std.fmt.parseInt(u16, frame[6 .. frame.len - 1], 10);
        if (index >= self.slots.len) return error.UnknownService;
        const saved = if (self.slots[index]) |*live| blk: {
            if (!live.service.saved.prepared) return error.NotReady;
            break :blk live.service.saved;
        } else if (self.stopped[index]) |old| old.saved else null;
        // A cold image extraction can fail by exiting its caller. Isolate
        // the measurement from PID 1 and return only a bounded reply.
        // SAFETY: pipe2 initializes both descriptors on success.
        var ends: [2]i32 = undefined;
        if (linux.pipe2(&ends, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        defer close(ends[0]);
        defer close(ends[1]);
        const pid = linux.syscall5(.clone, @backingInt(linux.SIG.CHLD), 0, 0, 0, 0);
        if (pid > std.math.maxInt(i32)) return error.CloneFailed;
        if (pid == 0) {
            const io = std.Io.Threaded.global_single_threaded.io();
            const sizes = @import("rootfs.zig").inspectSize(io, index, saved) catch
                std.process.exit(1);
            const reply = sizes.format(&self.disk_reply) catch std.process.exit(1);
            if (linux.write(ends[1], reply.ptr, reply.len) != reply.len) std.process.exit(1);
            std.process.exit(0);
        }
        var status: i32 = 0;
        if (linux.wait4(@intCast(pid), &status, 0, null) != pid or status != 0)
            return error.MeasureFailed;
        const count = linux.read(ends[0], &self.disk_reply, self.disk_reply.len);
        if (count != self.disk_reply.len) return error.MeasureFailed;
        return self.disk_reply[0..count];
    }

    fn mutate(self: *Pool, frame: []const u8) ![]const u8 {
        if (std.mem.startsWith(u8, frame, "1 V G ")) {
            if (frame.len < 8 or frame.len > 10) return "1 V !\n";
            const gib = std.fmt.parseInt(u8, frame[6 .. frame.len - 1], 10) catch return "1 V !\n";
            @import("../volumes/volume_guest.zig").grow(gib) catch return "1 V !\n";
            return "1 V +\n";
        }
        if (std.mem.eql(u8, frame, "1 V S\n")) return @import("../volumes/volume_guest.zig").usage(&self.disk_reply) catch "1 V !\n";
        if (std.mem.startsWith(u8, frame, "1 V P ")) return @import("../volumes/volume_guest.zig").prune(frame, &self.disk_reply) catch "1 V !\n";
        if (std.mem.startsWith(u8, frame, "1 V W ")) return self.checkpoint(frame);
        if (std.mem.startsWith(u8, frame, "1 V I ")) return self.inspectSize(frame) catch "1 V !\n";
        if (std.mem.startsWith(u8, frame, "1 V A ")) {
            @import("../copy/guest.zig").run(self, frame) catch return "1 V !\n";
            return "1 V +\n";
        }
        return if (try @import("../volumes/volume_guest.zig").change(frame)) "1 V +\n" else "1 V !\n";
    }

    fn mutationReady(self: *Pool) bool {
        if (self.mutation_len == 0) return false;
        const frame = self.mutation[0..self.mutation_len];
        if (std.mem.startsWith(u8, frame, "1 V I ")) {
            // Cold inspection can acquire a shared base lock. Finish all
            // launch handshakes first so no extractor waits on PID 1.
            for (self.slots) |*slot| {
                if (slot.*) |*live| {
                    if (live.polls[4].fd >= 0) return false;
                }
            }
            return true;
        }
        if (!std.mem.startsWith(u8, frame, "1 V A ")) return true;
        const slot = std.fmt.parseInt(u16, frame[6 .. frame.len - 1], 10) catch return true;
        if (slot >= self.slots.len) return true;
        const live = if (self.slots[slot]) |*l| l else return true;
        return live.polls[4].fd < 0;
    }

    fn applyMutation(self: *Pool) !?bool {
        if (self.mutationReady()) {
            const reply = try self.mutate(self.mutation[0..self.mutation_len]);
            self.mutation_len = 0;
            try self.send('V', 0, reply);
            return self.done;
        }
        return null;
    }

    fn respondDns(self: *Pool) void {
        var names: [limits.max][]const u8 = @splat("");
        var resolved: [limits.max]@import("../network/discovery.zig").Addresses = @splat(@splat(0));
        var masks: [limits.max]u8 = @splat(0);
        var upstreams: [limits.max]?Upstreams = @splat(null);
        var egress: [limits.max]bool = @splat(false);
        for (self.slots, 0..) |*slot, i| {
            const live = if (slot.*) |*live| live else continue;
            masks[i] = live.membership();
            upstreams[i] = live.upstreams;
            egress[i] = live.service.saved.egress;
            for (live.service.saved.endpoints, 0..) |entry, lane| {
                if (entry) |ep| resolved[i][lane] = ep.ip;
            }
            if (live.polls[4].fd >= 0 or !live.service.saved.prepared) continue;
            if (live.service.grace_ms >= 0 or live.polls[3].revents != 0) continue;
            names[i] = live.dnsName();
        }
        const label = if (self.relay) |relay| relay.label() else "";
        self.bridge.respond(names[0..self.slots.len], masks[0..self.slots.len], resolved[0..self.slots.len], egress[0..self.slots.len], upstreams[0..self.slots.len], label);
    }

    fn cycle(self: *Pool) !bool {
        if (try self.applyMutation()) |done| return done;
        const width = @typeInfo(@FieldType(Live, "polls")).array.len;
        // poll counts disabled entries against RLIMIT_NOFILE. Pack only
        // active descriptors and scatter back before accepting new starts.
        var storage: [5 + 64 + width * limits.max + Balancer.descriptors + @import("Control.zig").limit]linux.pollfd = undefined;
        var sources: [width * limits.max]*linux.pollfd = undefined;
        for (storage[0..3], [_]i32{ self.fd, self.bridge.fd, self.epoll }) |*item, fd| {
            item.* = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
        }
        var used: usize = 3;
        self.received_work = false;
        var delay = Channel.minimum(try self.listenerDelay(), try self.control.step(self, now()));
        if (self.received_work) return false;
        const batch = self.active;
        var prepare = batch.iterator(.{});
        while (prepare.next()) |i| {
            const live = &self.slots[i].?;
            delay = Channel.minimum(delay, try live.prepare());
            if (live.service.waiting != null) {
                if (live.service.saved.namespace_fd) |owner| {
                    // All previous child descriptors were released before
                    // backoff. Watch only the pinned owner during the delay.
                    live.polls[3] = .{ .fd = owner, .events = linux.POLL.IN, .revents = 0 };
                    sources[used - 3] = &live.polls[3];
                    storage[used] = live.polls[3];
                    used += 1;
                }
                continue;
            }
            for (&live.polls, 0..) |*item, j| {
                item.revents = 0;
                if (item.fd < 0) continue;
                if (live.outputBlocked(j)) continue;
                sources[used - 3] = item;
                storage[used] = item.*;
                used += 1;
            }
        }
        // A failed launch or refresh can send a reply during prepare.
        // Commands read before its ACK may need a new descriptor or timer.
        if (self.received_work) return false;
        const monitor_index = used;
        if (self.monitor.listener >= 0) {
            storage[used] = self.monitor.prepare();
            used += 1;
            delay = Channel.minimum(delay, self.monitor.delay(now()));
        }
        const forward = &self.bridge.forward;
        const dns_index = used;
        used += forward.prepare(&delay, storage[used..]);
        const dns_end = used;
        used += self.control.watch(storage[used..]);
        const flow_start = used;
        if (self.relay) |relay| used += relay.prepare(storage[used..], now(), &delay);
        const polls = storage[0..used];
        const count = linux.poll(polls.ptr, polls.len, delay);
        if (linux.errno(count) == .INTR) return false;
        if (count > polls.len) return error.ServicePoll;
        forward.step(self.bridge.fd, polls[dns_index..dns_end]);
        if (monitor_index < dns_index) self.monitor.step(polls[monitor_index], now(), self.slots);
        for (polls[3..monitor_index], sources[0 .. monitor_index - 3]) |event, item| item.revents = event.revents;
        if (polls[2].revents != 0) try self.wakeIdle();
        if (polls[0].revents != 0 and try self.receive(null, ' ')) return true;
        if (self.relay) |relay| relay.step(polls[flow_start..], now(), self);
        if (polls[1].revents != 0) self.respondDns();
        var dispatch = batch.iterator(.{});
        while (dispatch.next()) |i| {
            const slot = &self.slots[i];
            const live = &slot.*.?;
            if (!try live.step()) {
                try self.park(i);
                continue;
            }
            const code = live.service.waiting orelse blk: {
                const status = try live.job.reap();
                try self.stopNamespacePeers(i);
                self.retireBackend(i);
                if (try live.schedule(status)) continue;
                if (live.service.restart_fd >= 0) try live.manualExit(status);
                break :blk status;
            };
            self.active.unset(i);
            const id = live.service.id;
            const suffix: []const u8 = if (live.service.log_overflow) "!" else "";
            try Live.retire(slot);
            if (slot.* != null) {
                self.active.set(i);
                continue;
            }
            // Persist even unexported changes before acknowledging stop.
            if (self.writeback) {
                const io = std.Io.Threaded.global_single_threaded.io();
                const disk = try std.Io.Dir.openDirAbsolute(io, "/image/cache", .{
                    .iterate = true,
                });
                defer disk.close(io);
                if (linux.syncfs(disk.handle) != 0) return error.CheckpointSync;
            }
            var buf: [32]u8 = undefined;
            const kept: []const u8 = if (self.stopped[i] != null) "R" else "";
            try self.send(id, i, try std.fmt.bufPrint(&buf, "1 X {c} {d}{s}{s}\n", .{
                id, code, suffix, kept,
            }));
        }
        return false;
    }
};

pub fn servePool(
    fd: i32,
    volumes: bool,
    network: bool,
    greeting: protocol.PoolMode.Greeting,
) !void {
    const allocator = std.heap.page_allocator;
    // Linux 6.12.121 include/uapi/asm-generic/resource.h. Reserve room
    // for setup, streams, pidfds, exec and refresh before admitting work.
    var files: linux.rlimit = undefined;
    if (linux.getrlimit(.NOFILE, &files) != 0) return error.DescriptorBudget;
    const required = 64 + Balancer.descriptors + @as(usize, greeting.count) * 19;
    if (files.cur < required) {
        files.cur = required;
        files.max = @max(files.max, required);
        if (linux.setrlimit(.NOFILE, &files) != 0) return error.DescriptorBudget;
    }
    const records = try allocator.alloc(?Live, greeting.count);
    defer allocator.free(records);
    @memset(records, null);
    const raw = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (raw > std.math.maxInt(i32)) return error.ServiceWatch;
    const epoll: i32 = @intCast(raw);
    defer close(epoll);
    try @import("cgroup.zig").initPool();
    const stopped = try allocator.alloc(?Stopped, greeting.count);
    defer allocator.free(stopped);
    @memset(stopped, null);
    defer for (stopped) |entry| {
        if (entry) |old| old.discard();
    };
    var pool = Pool{
        .stopped = stopped,
        .host_pid = greeting.host_pid,
        .fd = fd,
        .volumes = volumes,
        .network = network,
        .writeback = greeting.mode == .SYNC,
        .slots = records,
        .epoll = epoll,
    };
    if (greeting.mode == .PIPE) {
        try Channel.mount();
        pool.pages = try @import("../transport/uio.zig").map() orelse return error.MissingStreamPages;
    }
    defer if (pool.pages) |pages| {
        if (linux.munmap(pages, @import("../transport/ring.zig").size) != 0) std.process.exit(53);
    };
    defer pool.monitor.deinit();
    defer if (pool.relay) |relay| relay.destroy();
    defer if (pool.bridge.forward.fd >= 0) close(pool.bridge.forward.fd);
    defer if (pool.bridge.fd >= 0) close(pool.bridge.fd);
    defer for (pool.slots) |*slot| {
        if (slot.*) |*live| live.deinit();
    };
    while (!pool.done and !try pool.cycle()) {}
}
