// Fixture v2. Build a content-addressed index. Each package key covers
// twelve ordered file keys. The root key covers all ordered package keys.
// A missing input has the reserved all-zero key. Paths never come from IPC.
const std = @import("std");
const Io = std.Io;
const Hash = std.crypto.hash.sha2.Sha256;
const Key = [32]u8;
const max_groups = 384;
const parts = 12;
const steps = 22;
const slots = 8;
const State = struct {
    files: [max_groups][parts]Key = undefined,
    packages: [max_groups]Key = undefined,
};

fn leaf(io: Io, root: Io.Dir, id: usize) !Key {
    var path: [48]u8 = undefined;
    const name = try std.fmt.bufPrint(&path, "pkg{d}/part{d}", .{ id / parts, id % parts });
    const file = root.openFile(io, name, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return @splat(0);
        return err;
    };
    defer file.close(io);
    var input: [129]u8 = undefined;
    if (try file.readPositionalAll(io, &input, 0) != 128) return error.InvalidLength;
    var digest: Key = undefined;
    Hash.hash(input[0..128], &digest, .{});
    return digest;
}

// Little-endian group count, generation, delta count (255 means full),
// eight u16 file IDs, then an independent reference key for this generation.
const Batch = [4 + slots * 2 + @sizeOf(Key)]u8;
const Plan = struct {
    groups: usize,
    full: bool,
    ids: [slots]u16 = undefined,
    count: usize,
};

fn decode(batch: *const Batch, step: usize, groups: usize) !Plan {
    const n = std.mem.readInt(u16, batch[0..2], .little);
    if (n == 0 or n > max_groups or (step != 0 and n != groups)) return error.InvalidGroups;
    if (batch[2] != step) return error.StaleGeneration;
    const full = batch[3] == 255;
    if (!full and (step == 0 or batch[3] == 0 or batch[3] > slots)) return error.InvalidCount;
    var plan = Plan{ .groups = n, .full = full, .count = if (full) 0 else batch[3] };
    for (0..plan.count) |i| {
        const id = std.mem.readInt(u16, batch[4 + i * 2 ..][0..2], .little);
        if (id >= n * parts or (i != 0 and plan.ids[i - 1] >= id)) return error.InvalidId;
        plan.ids[i] = id;
    }
    return plan;
}

// First package of the competing build. The host independently checks
// its digest before accepting the trial, even though this job is cancelled.
pub fn firstPackage(io: Io) !Key {
    const root = try Io.Dir.openDirAbsolute(io, "/src", .{});
    defer root.close(io);
    var keys: [parts]Key = undefined;
    for (&keys, 0..) |*key, id| key.* = try leaf(io, root, id);
    var digest: Key = undefined;
    Hash.hash(std.mem.asBytes(&keys), &digest, .{});
    return digest;
}

fn update(io: Io, root: Io.Dir, state: *State, batch: *const Batch, plan: Plan) !void {
    var dirty = std.bit_set.Static(max_groups).empty;
    for (plan.ids[0..plan.count]) |id| {
        state.files[id / parts][id % parts] = try leaf(io, root, id);
        dirty.set(id / parts);
    }
    for (0..plan.groups) |group| {
        if (plan.full) {
            for (0..parts) |i| {
                state.files[group][i] = try leaf(io, root, group * parts + i);
            }
        } else if (!dirty.isSet(group)) continue;
        Hash.hash(std.mem.asBytes(&state.files[group]), &state.packages[group], .{});
    }
    var key: Key = undefined;
    Hash.hash(std.mem.sliceAsBytes(state.packages[0..plan.groups]), &key, .{});
    // No partial index is exposed. A mismatch aborts this disposable guest.
    if (!std.mem.eql(u8, &key, batch[4 + slots * 2 ..])) return error.WrongIndex;
}

const Wait = enum(u8) { poll, backoff, wake, notify, shared, second, quiet, output, single, burst, small, large, adaptive, fragmented, batch4, batch16, retire1, retire4, retire16, observe4, stop4 };
const linux = std.os.linux;

// Linux v6.8 include/uapi/asm-generic/{ioctls,termbits}.h and poll(2).
fn connect(second: bool, ready: bool) !i32 {
    const raw = linux.openat(linux.AT.FDCWD, if (second) "/dev/hvc1" else "/dev/hvc0", .{ .ACCMODE = .RDWR }, 0);
    if (raw > std.math.maxInt(i32)) return error.NoConsole;
    const fd: i32 = @intCast(raw);
    errdefer _ = linux.close(fd);
    var settings: linux.termios = undefined;
    if (linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&settings)) != 0) return error.Terminal;
    settings.lflag.ECHO = false;
    settings.lflag.ICANON = true;
    if (linux.ioctl(fd, linux.T.CSETS, @intFromPtr(&settings)) != 0) return error.Terminal;
    if (ready and linux.write(fd, "READY\n", 6) != 6) return error.Handshake;
    return fd;
}

fn receive(io: Io, fd: i32, expected: u8, stall: bool) !void {
    var events = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&events, 1, 2000) != 1) return error.NotifyTimeout;
    if (stall) {
        // The generation arrived before the delayed read. No second kick
        // may be required to observe the queued frame.
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        if (linux.poll(&events, 1, 0) != 1) return error.LostNotification;
    }
    var buf: [2]u8 = undefined;
    if (linux.read(fd, &buf, 2) != 2 or buf[0] != expected or buf[1] != '\n')
        return error.Notification;
}

// One reader demultiplexes both canonical lines. A generation can arrive
// before a probe reply. Both must match before advancing to the next edit.
const Probes = struct {
    control: i32,
    channel: i32,
    serial: u16 = 0,

    fn drive(self: *Probes, io: Io, log: Io.File, expected: u8, stall: bool) !void {
        const shared = self.control == self.channel;
        var polls = [_]linux.pollfd{
            .{ .fd = self.control, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = self.channel, .events = linux.POLL.IN, .revents = 0 },
        };
        const count: u32 = if (shared) 1 else 2;
        if (stall) {
            // Hold the notification unread while submitting a control request.
            var event = [_]linux.pollfd{.{ .fd = self.channel, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&event, 1, 2000) != 1) return error.NotifyTimeout;
        }
        var received = false;
        for (0..128) |round| {
            if (self.serial >= 9999) return error.ProbeLimit;
            self.serial += 1;
            var request: [6]u8 = undefined;
            _ = try std.fmt.bufPrint(&request, "P{d:0>4}\n", .{self.serial});
            const start = Io.Clock.awake.now(io);
            if (linux.write(self.control, &request, request.len) != request.len) return error.ProbeWrite;
            request[0] = 'R';
            if (stall and round == 0) try Io.sleep(io, .fromMilliseconds(10), .awake);
            var replied = false;
            for (0..3) |_| {
                const n = linux.poll(&polls, count, if (replied) 2 else 2000);
                if (n == 0 and replied) break;
                if (n == 0 or n > count) return error.ProbeTimeout;
                for (polls[0..count]) |event| {
                    if (event.revents == 0) continue;
                    var buf: [8]u8 = undefined;
                    const len = linux.read(event.fd, &buf, buf.len);
                    if (len == 2 and event.fd == self.channel and buf[0] == expected and buf[1] == '\n') {
                        if (received) return error.DuplicateGeneration;
                        received = true;
                    } else if (len == 6 and event.fd == self.control and std.mem.eql(u8, buf[0..6], &request)) {
                        if (replied) return error.DuplicateReply;
                        replied = true;
                        const ns = start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
                        var msg: [48]u8 = undefined;
                        try log.writeStreamingAll(io, try std.fmt.bufPrint(&msg, "probe {d}\n", .{ns}));
                    } else return error.BadFrame;
                }
                if (received and replied) return;
            }
            if (!replied) return error.MissingProbe;
        }
        return error.ProbeLimit;
    }
};

const Peer = struct {
    stop: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = undefined,

    fn run(self: *Peer, file: Io.File, log: Io.File) void {
        var threaded: Io.Threaded = .init_single_threaded;
        self.result = self.reads(threaded.io(), file, log);
    }

    fn reads(self: *Peer, io: Io, file: Io.File, log: Io.File) !void {
        const expected: [16][8]u8 = @splat(.{ 24, 0, 0, 0, 0, 0, 0, 0 });
        for (0..48) |_| {
            try Io.sleep(io, .fromMilliseconds(2), .awake);
            if (self.stop.load(.acquire)) return;
            var buf: [128]u8 = undefined;
            const start = Io.Clock.awake.now(io);
            if (try file.readPositional(io, &.{&buf}, 0) != buf.len) return error.ShortPeer;
            const ns = start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
            if (!std.mem.eql(u8, &buf, std.mem.asBytes(&expected))) return error.BadPeer;
            var msg: [48]u8 = undefined;
            try log.writeStreamingAll(io, try std.fmt.bufPrint(&msg, "peer {d}\n", .{ns}));
        }
    }
};

fn wait(io: Io, marker: Io.File, policy: Wait, step: u8) !void {
    if (policy == .poll) return @import("journal.zig").wait(io, marker, step);
    var delay_ns: i64 = 50_000;
    for (0..1024) |_| {
        var byte: [1]u8 = undefined;
        if (try marker.readPositional(io, &.{&byte}, 0) != 1) return error.BadMarker;
        if (byte[0] == step) return;
        if (policy != .backoff or byte[0] != step - 1) return error.BadMarker;
        try Io.sleep(io, .fromNanoseconds(delay_ns), .awake);
        delay_ns = @min(delay_ns * 2, std.time.ns_per_ms);
    }
    return error.EditTimeout;
}

pub fn run(io: Io, log: Io.File) !void {
    const root = try Io.Dir.openDirAbsolute(io, "/mnt", .{});
    defer root.close(io);
    const signal = try root.openFile(io, ".step", .{ .follow_symlinks = false });
    defer signal.close(io);
    var config: [1]u8 = undefined;
    if (try signal.readPositional(io, &.{&config}, 1) != 1) return error.BadMarker;
    if (config[0] >= 254) {
        return @import("repository.zig").run(io, log, root, signal, config[0] == 254);
    }
    const traffic = config[0] & 128 != 0;
    const peer_file = if (traffic) try root.openFile(io, "pkg2/part0", .{ .follow_symlinks = false }) else null;
    defer if (peer_file) |file| file.close(io);
    const assembly = config[0] & 64 != 0;
    if (assembly) try @import("assembly.zig").install(io, root);
    const policy = std.enums.fromInt(Wait, config[0] & 63) orelse return error.BadMarker;
    const retire = policy == .stop4 or policy == .observe4 or policy == .retire1 or policy == .retire4 or policy == .retire16;
    const preempt = retire or policy == .small or policy == .large or policy == .adaptive or policy == .fragmented or policy == .batch4 or policy == .batch16;
    const sustained = policy == .single or policy == .burst or preempt;
    if (policy == .quiet or policy == .output or sustained) {
        const port = try connect(false, false);
        defer _ = linux.close(port);
        return @import("lifecycle.zig").run(io, log, signal, port, assembly, policy == .output, switch (policy) {
            .single, .small => .small,
            .burst, .large => .large,
            .adaptive => .adaptive,
            .fragmented, .batch4, .batch16, .retire1, .retire4, .retire16, .observe4, .stop4 => .fragmented,
            else => null,
        }, preempt, switch (policy) {
            .batch4, .retire4, .observe4, .stop4 => 4,
            .batch16, .retire16 => 16,
            else => 1,
        }, retire, switch (policy) {
            .observe4 => .observe,
            .stop4 => .stop,
            else => .off,
        });
    }
    const coexist = policy == .shared or policy == .second;
    const control = if (coexist) try connect(false, false) else -1;
    defer if (control >= 0) {
        _ = linux.close(control);
    };
    const fd = if (policy == .notify or policy == .second) try connect(policy == .second, true) else -1;
    var probes = Probes{ .control = control, .channel = if (policy == .shared) control else fd };
    defer if (fd >= 0) {
        _ = linux.close(fd);
    };
    var state = State{};
    var groups: usize = 0;
    for (0..steps + 1) |step| {
        if (step > 0) {
            try log.writeStreamingAll(io, "cycle edit\n");
            var peer = Peer{};
            const worker = if (peer_file) |f| try std.Thread.spawn(.{}, Peer.run, .{ &peer, f, log }) else null;
            {
                defer if (worker) |thread| {
                    peer.stop.store(true, .release);
                    thread.join();
                };
                if (coexist) {
                    try probes.drive(io, log, @intCast('A' + step - 1), step == 21);
                } else if (policy == .notify) {
                    try receive(io, fd, @intCast('A' + step - 1), step == 21);
                }
                try wait(io, signal, policy, @intCast(step));
                if (traffic) try log.writeStreamingAll(io, "cycle awake\n");
            }
            if (worker != null) try peer.result;
        }
        try log.writeStreamingAll(io, "cycle begin\n");
        const start = Io.Clock.awake.now(io);
        const file = try root.openFile(io, ".batch", .{ .follow_symlinks = false });
        defer file.close(io);
        var raw: [@sizeOf(Batch) + 1]u8 = undefined;
        if (try file.readPositionalAll(io, &raw, 0) != @sizeOf(Batch)) return error.InvalidBatch;
        const batch = raw[0..@sizeOf(Batch)];
        const plan = try decode(batch, step, groups);
        groups = plan.groups;
        try update(io, root, &state, batch, plan);
        const ns = start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
        var msg: [96]u8 = undefined;
        try log.writeStreamingAll(io, try std.fmt.bufPrint(&msg, "cycle built {d} {d}\n", .{
            step, ns,
        }));
    }
    if (policy == .wake or policy == .notify or coexist) {
        try log.writeStreamingAll(io, "cycle cancel\n");
        var byte: [1]u8 = undefined;
        if (coexist) {
            try probes.drive(io, log, '!', false);
        } else if (policy == .notify) {
            try receive(io, fd, '!', false);
        } else if (try signal.readPositional(io, &.{&byte}, 0) != 0) {
            return error.ExpectedCancellation;
        }
        try log.writeStreamingAll(io, "cycle cancelled\n");
    }
}

test "index batches require a full baseline and sorted bounded IDs" {
    var batch: Batch = @splat(0);
    batch[0] = 8;
    batch[3] = 255;
    try std.testing.expect((try decode(&batch, 0, 0)).full);
    batch[3] = 2;
    try std.testing.expectError(error.InvalidCount, decode(&batch, 0, 0));
    try std.testing.expectError(error.StaleGeneration, decode(&batch, 1, 8));
    batch[2] = 1;
    try std.testing.expectError(error.InvalidId, decode(&batch, 1, 8));
    batch[6] = 96;
    try std.testing.expectError(error.InvalidId, decode(&batch, 1, 8));
    batch[6] = 95;
    try std.testing.expectEqual(2, (try decode(&batch, 1, 8)).count);
}

// The namespace child sees only its read-only source and three pipes.
pub fn buildChild(io: Io, arg: []const u8) !void {
    const root = try Io.Dir.openDirAbsolute(io, "/src", .{});
    defer root.close(io);
    const assembly = std.mem.eql(u8, arg, "INDEX_ASM");
    var cache = @import("assembly.zig").Cache{};
    const cancel = std.mem.eql(u8, arg, "INDEX_CANCEL");
    const output = std.mem.eql(u8, arg, "INDEX_OUTPUT");
    var state = State{};
    var groups: usize = 0;
    for (0..steps + 1) |step| {
        const code: u8 = @intCast('@' + step);
        var token: [1]u8 = undefined;
        if (linux.read(0, &token, 1) != 1 or token[0] != code) return error.StaleGeneration;
        const file = try root.openFile(io, ".batch", .{ .follow_symlinks = false });
        defer file.close(io);
        var raw: [@sizeOf(Batch) + 1]u8 = undefined;
        if (try file.readPositionalAll(io, &raw, 0) != @sizeOf(Batch)) return error.InvalidBatch;
        const batch = raw[0..@sizeOf(Batch)];
        const plan = try decode(batch, step, groups);
        groups = plan.groups;
        if (cancel) {
            // Stop at a deterministic point after reading real input.
            _ = try leaf(io, root, 0);
            if (linux.write(2, &token, 1) != 1) return error.Progress;
            _ = linux.read(0, &token, 1);
            return error.MissedKill;
        }
        if (assembly) {
            const notice = batch[4 + slots * 2 ..][0..32];
            try cache.build(io, code, notice, plan.full);
            continue;
        }
        if (output and linux.write(2, &token, 1) != 1) return error.Progress;
        try update(io, root, &state, batch, plan);
        if (output) {
            // Hashing can overlap progress delivery. Publication requires
            // the same generation's acknowledgement from the worker.
            if (step == 21 and linux.write(2, "#", 1) != 1) return error.Barrier;
            if (linux.read(0, &token, 1) != 1 or token[0] != code) return error.BadCredit;
        }
        if (linux.write(1, &token, 1) != 1) return error.Result;
    }
}
