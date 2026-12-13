// Linux v6.8 pipe2(2), poll(2), kill(2) and wait4(2). Only the agent
// accesses hvc0. One generation token authorizes one child result.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const agent = @import("agent");

fn ready(fd: i32) !void {
    var event = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&event, 1, 3000) != 1) return error.BuildTimeout;
}

fn expect(fd: i32, frame: []const u8) !void {
    try ready(fd);
    var buf: [32]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (n != frame.len or !std.mem.eql(u8, buf[0..n], frame)) return error.BadBuildFrame;
}

fn expectPart(fd: i32, frame: []const u8) !void {
    try ready(fd);
    var buf: [32]u8 = undefined;
    std.debug.assert(frame.len <= buf.len);
    var offset: usize = 0;
    for (0..frame.len) |_| {
        const n = linux.read(fd, &buf, frame.len - offset);
        if (n == 0 or n > frame.len - offset) return error.BadBuildFrame;
        if (!std.mem.eql(u8, buf[0..n], frame[offset..][0..n])) return error.BadBuildFrame;
        offset += n;
        if (offset == frame.len) return;
        try ready(fd);
    }
    return error.BadBuildFrame;
}

fn exchange(fd: i32, frame: []const u8, reply: []const u8) !void {
    if (linux.write(fd, frame.ptr, frame.len) != frame.len) return error.Disconnected;
    try expect(fd, reply);
}

fn writeToken(fd: i32, code: u8) !void {
    if (linux.write(fd, &[_]u8{code}, 1) != 1) return error.ChildInput;
}

fn readToken(fd: i32, code: u8) !void {
    try ready(fd);
    var byte: [1]u8 = undefined;
    if (linux.read(fd, &byte, 1) != 1 or byte[0] != code) return error.ChildOutput;
}

const Job = struct {
    child: agent.Child,
    input: i32,
    live: bool = true,

    fn start(fd: i32, arg: [*:0]const u8) !Job {
        var pipe: [2]i32 = undefined;
        if (linux.pipe2(&pipe, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        defer _ = linux.close(pipe[0]);
        errdefer _ = linux.close(pipe[1]);
        return .{ .child = try agent.spawnWithInput(fd, .SRC, false, arg, pipe[0]), .input = pipe[1] };
    }

    fn reap(self: *Job, cancel: bool) !void {
        if (cancel and linux.kill(self.child.pid, .KILL) != 0) return error.Kill;
        var status: i32 = 0;
        if (linux.wait4(self.child.pid, &status, 0, null) != @as(usize, @intCast(self.child.pid))) return error.Wait;
        self.live = false;
        if (status != @as(i32, if (cancel) 9 else 0)) return error.ChildExit;
    }

    fn close(self: *Job) void {
        if (self.live) self.reap(true) catch std.process.exit(52);
        _ = linux.close(self.input);
        _ = linux.close(self.child.out);
        _ = linux.close(self.child.err);
    }
};

fn forward(fd: i32, stream: u8, code: u8) !void {
    var frame = "1 O 2 @\n".*;
    var ack = "1 A 2 O@\n".*;
    frame[2] = stream;
    frame[6] = code;
    ack[6] = stream;
    ack[7] = code;
    try exchange(fd, &frame, &ack);
}

fn generation(io: Io, signal: Io.File, fd: i32, step: u8) !void {
    // Allow at most one retired-run notification before the live frame.
    for (0..2) |_| {
        try ready(fd);
        var buf: [16]u8 = undefined;
        const n = linux.read(fd, &buf, buf.len);
        if (n != 8 or !std.mem.startsWith(u8, &buf, "1 G ") or buf[5] != ' ' or buf[7] != '\n')
            return error.BadGeneration;
        if (buf[4] == '1') continue;
        if (buf[4] != '2' or buf[6] != '@' + step) return error.StaleGeneration;
        break;
    } else return error.TooManyStale;
    var marker: [1]u8 = undefined;
    if (try signal.readPositional(io, &.{&marker}, 0) != 1 or marker[0] != step)
        return error.StaleGeneration;
}

const assembler = @import("assembly.zig");

fn checkWaitLifecycle(io: Io, log: Io.File, job: *Job) !void {
    try readToken(job.child.out, 'W');
    const start = Io.Clock.awake.now(io);
    try writeToken(job.input, 'W');
    try readToken(job.child.out, 'T');
    const timeout = start.durationTo(Io.Clock.awake.now(io));
    try writeToken(job.input, 'T');
    try readToken(job.child.err, assembler.cancel_wait);
    const cancel = Io.Clock.awake.now(io);
    try writeToken(job.input, assembler.cancel_wait);
    try readToken(job.child.out, 'C');
    const elapsed = cancel.durationTo(Io.Clock.awake.now(io));
    try writeToken(job.input, 'C');
    var line: [96]u8 = undefined;
    try log.writeStreamingAll(io, try std.fmt.bufPrint(
        &line,
        "editor timeout_ns={d} cancel_ns={d}\n",
        .{ timeout.toNanoseconds(), elapsed.toNanoseconds() },
    ));
}

fn publication(io: Io, log: Io.File, fd: i32, id: u8) !void {
    try ready(fd);
    var frame: [16]u8 = undefined;
    if (linux.read(fd, &frame, frame.len) != 8 or
        !std.mem.eql(u8, frame[0..6], "1 P 2 ") or frame[7] != '\n')
        return error.BadPublication;
    // Both fallback replies release the child into its bounded version
    // check. A completion is never authority to accept a source snapshot.
    switch (frame[6]) {
        '~' => try log.writeStreamingAll(io, "publication timeout\n"),
        '}' => try log.writeStreamingAll(io, "publication cancelled\n"),
        else => if (frame[6] != '!' + id) return error.StalePublication,
    }
}

fn measureWait(io: Io, log: Io.File, job: *Job, hook: u8, fd: i32, id: u8) !void {
    const phase = hook & ~@as(u8, assembler.notify_hook);
    try log.writeStreamingAll(io, if (phase == assembler.hash_hook)
        "cycle inject hash\n"
    else
        "cycle inject asm\n");
    if (hook != phase) try publication(io, log, fd, id);
    try writeToken(job.input, hook);
    try ready(job.child.out);
    var count: [2]u8 = undefined;
    if (linux.read(job.child.out, &count, count.len) != count.len) return error.BadProbeCount;
    try readToken(job.child.out, phase);
    var line: [64]u8 = undefined;
    try log.writeStreamingAll(io, try std.fmt.bufPrint(
        &line,
        "cycle published probes={d}\n",
        .{std.mem.readInt(u16, &count, .little)},
    ));
    try writeToken(job.input, phase);
}

fn assemblyResult(io: Io, log: Io.File, job: *Job, code: u8, fd: i32) !bool {
    const step = code - '@';
    for (0..assembler.attempts_max) |attempt| {
        const markers = [_][]const u8{ "cycle assemble\n", "cycle verify\n" };
        for (markers, 0..) |marker, i| {
            try ready(job.child.out);
            var token: [1]u8 = undefined;
            if (linux.read(job.child.out, &token, 1) != 1) return error.ChildOutput;
            if (token[0] != code) {
                const hook = if (i == 0) @as(u8, assembler.hash_hook) else assembler.asm_hook;
                if (step == 0 or step > 20) return error.BadHook;
                if (token[0] != hook and token[0] != hook | assembler.notify_hook)
                    return error.BadHook;
                const id: u8 = (step - 1) * 3 + @as(u8, @intCast(attempt));
                try measureWait(io, log, job, token[0], fd, id);
                try readToken(job.child.out, code);
            }
            try log.writeStreamingAll(io, marker);
            try writeToken(job.input, code);
        }
        try ready(job.child.out);
        var report: assembler.Report = undefined;
        if (linux.read(job.child.out, &report, report.len) != report.len or report[0] != code)
            return error.BadAssemblyReport;
        if (report[56] != 0) {
            if (report[56] > 2) return error.BadAssemblyReport;
            try log.writeStreamingAll(io, if (report[56] == 1)
                "retry batch hit\n"
            else
                "retry batch fallback\n");
        }
        const rebuilt = std.mem.readInt(u128, report[36..52], .little);
        if (report[1] == assembler.conflict) {
            if (!std.mem.allEqual(u8, report[3..35], 0)) return error.SpeculativeDigest;
            var buf: [96]u8 = undefined;
            try log.writeStreamingAll(io, try std.fmt.bufPrint(
                &buf,
                "cycle discard {d} runs={d} units={d} mask={d}\n",
                .{ step, report[2], rebuilt, report[35] },
            ));
            continue;
        }
        var line: [128]u8 = undefined;
        const object_bytes = std.mem.readInt(u32, report[52..56], .little);
        try log.writeStreamingAll(io, try std.fmt.bufPrint(
            &line,
            "source_mask={d} rebuilt={d} object_bytes={d}\n",
            .{ report[35], rebuilt, object_bytes },
        ));
        const digest = std.fmt.bytesToHex(report[3..35].*, .lower);
        try log.writeStreamingAll(io, try std.fmt.bufPrint(
            &line,
            "object {d} {d} {d} {s}\n",
            .{ step, report[1], report[2], digest },
        ));
        if (report[57] > 1 or (report[57] == 1 and step != 20))
            return error.BadAssemblyReport;
        return report[57] == 1;
    }
    // The outer lifecycle acknowledges completion, never a successful object.
    try log.writeStreamingAll(io, "snapshot exhausted\n");
    return false;
}

pub fn run(io: Io, log: Io.File, signal: Io.File, fd: i32, assembly: bool, output: bool, credits: ?wire.Credits, preempt: bool, group: usize, retire: bool, check: Check) !void {
    try exchange(fd, "1 HELLO\n", "1 SRC 1\n");
    {
        var first = try Job.start(fd, "INDEX_CANCEL");
        defer first.close();
        try writeToken(first.input, '@');
        try readToken(first.child.err, '@');
        try exchange(fd, "1 E 1 @\n", "1 K 1\n");
        try first.reap(true);
    }
    try exchange(fd, "1 X 1 137\n", "1 SRC 2\n");
    var job = try Job.start(fd, if (assembly) "INDEX_ASM" else if (output) "INDEX_OUTPUT" else "INDEX");
    defer job.close();
    const fragmented = credits == .fragmented;
    std.debug.assert(group == 1 or group == 4 or group == 16);
    // Reserve room for one worst-case record. Heavy escaping flushes early.
    const capacity = wire.Fragment.maximum_bytes + if (group == 1) 0 else group * wire.record;
    const scratch = try std.heap.page_allocator.alloc(u8, if (fragmented) capacity else 0);
    defer std.heap.page_allocator.free(scratch);
    var tx = Tx{ .fd = fd, .scratch = scratch, .group = group, .retire = retire, .check = check };
    var other: ?Job = null;
    defer if (other) |*active| active.close();
    if (credits != null) {
        var tty: linux.termios = undefined;
        if (linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&tty)) != 0) return error.Terminal;
        tty.oflag.OPOST = false;
        if (linux.ioctl(fd, linux.T.CSETS, @intFromPtr(&tty)) != 0) return error.Terminal;
    }
    for (0..23) |step| {
        if (step == 1 and credits != null) other = try producer(fd, credits.?, preempt);
        const code: u8 = @intCast('@' + step);
        if (step != 0) {
            try log.writeStreamingAll(io, "cycle edit\n");
            try generation(io, signal, fd, @intCast(step));
            try log.writeStreamingAll(io, "cycle awake\n");
        }
        try log.writeStreamingAll(io, "cycle begin\n");
        const start = Io.Clock.awake.now(io);
        var transfer: i128 = 0;
        if (other) |*active| {
            try writeToken(active.input, code);
            transfer += try batch(io, &tx, active, code, 0, credits.?, preempt);
            if (!preempt) try saturated(active);
            if (fragmented) {
                // Begin a new header, then service the index while the
                // producer cannot deliver the next record.
                const prefix = wire.Fragment.tag(code, 4);
                try tx.send(prefix[0..3]);
            }
        }
        // The competing producer is stalled and has finished its source reads.
        if (assembly) try log.writeStreamingAll(io, "cycle source\n");
        try writeToken(job.input, code);
        if (output) {
            try readToken(job.child.err, code);
            try forward(fd, 'E', code);
            if (step == 21) {
                try readToken(job.child.err, '#');
                var event = [_]linux.pollfd{.{ .fd = job.child.out, .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&event, 1, 10) != 0) return error.EarlyResult;
            }
            try writeToken(job.input, code);
        }
        var check_wait = false;
        if (assembly) {
            check_wait = try assemblyResult(io, log, &job, code, fd);
        } else try readToken(job.child.out, code);
        if (!preempt) {
            if (other) |*active| try saturated(active);
        }
        const result = Io.Clock.awake.now(io);
        if (fragmented and other != null) {
            var message = "\x001 O 2 @\x00".*;
            var ack = "1 A 2 O@\n".*;
            message[7] = code;
            ack[7] = code;
            try tx.send(&message);
            try expect(fd, &ack);
        } else try forward(fd, 'O', code);
        const end = Io.Clock.awake.now(io);
        var buf: [96]u8 = undefined;
        try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "cycle built {d} {d} ack={d}\n", .{
            step, start.durationTo(end).toNanoseconds(), result.durationTo(end).toNanoseconds(),
        }));
        if (check_wait) try checkWaitLifecycle(io, log, &job);
        if (other) |*active| {
            // A stalled producer cannot resume until the independent build
            // has both verified the key and received its acknowledgement.
            if (preempt) try writeToken(active.input, code);
            var index = credits.?.records(0);
            while (index < 64) : (index += credits.?.records(index))
                transfer += try batch(io, &tx, active, code, index, credits.?, preempt);
            if (preempt) _ = try batch(io, &tx, active, code, 64, credits.?, true);
            try saturated(active);
            const kill = Io.Clock.awake.now(io);
            try active.reap(true);
            var exit = "1 X A 137\n".*;
            var retired = "1 D A\n".*;
            exit[4] = code;
            retired[4] = code;
            if (fragmented) {
                var message = "\x001 X A 137\x00".*;
                message[5] = code;
                try tx.send(&message);
                try expect(fd, &retired);
            } else try exchange(fd, &exit, &retired);
            const elapsed = kill.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
            // Keep the old descriptors open across replacement. No old
            // bytes can be consumed via the new job's pipes.
            const replacement = if (step < 20) try producer(fd, credits.?, preempt) else null;
            var old = active.*;
            other = replacement;
            defer old.close();
            try saturated(&old);
            if (fragmented and replacement != null) {
                // Deliberately replay a real retired stderr record after
                // the next generation has taken ownership of the channel.
                var stale: [wire.record]u8 = undefined;
                if (linux.read(old.child.err, &stale, stale.len) != stale.len) return error.MissingStale;
                const encoded = scratch[0..wire.Fragment.maximum_bytes];
                const index_stale = if (retire) wire.Fragment.stderrAfter(tx.consumed) else 65;
                try tx.send(wire.Fragment.encode(encoded, code, index_stale, &stale));
            }
            if (retire) {
                try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "observed {d} records={d} further={d}\n", .{ step, tx.consumed, tx.further }));
            }
            try log.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "cycle stream {d} {d} {d}\n", .{ step, transfer, elapsed }));
        }
    }
    try job.reap(false);
    if (fragmented) {
        var report: [128]u8 = undefined;
        try log.writeStreamingAll(io, try std.fmt.bufPrint(&report, "stream_tx writes={d} bytes={d} peak={d} scratch={d}\n", .{ tx.writes, tx.bytes, tx.peak, scratch.len }));
    }
    try exchange(fd, "1 X 2 0\n", "1 STOP\n");
    try log.writeStreamingAll(io, "cycle cancel\n");
    try expect(fd, "1 G 2 !\n");
    try log.writeStreamingAll(io, "cycle cancelled\n");
}

const wire = agent.binary;

// Linux v6.8 include/uapi/linux/fcntl.h and asm-generic/ioctls.h.
fn producer(fd: i32, credits: wire.Credits, preempt: bool) !Job {
    const name: [*:0]const u8 = if (!preempt) "STREAM_BUILD" else if (credits == .large) "STALL_LARGE" else "STALL_SMALL";
    var job = try Job.start(fd, name);
    errdefer job.close();
    for ([_]i32{ job.child.out, job.child.err }) |pipe| {
        if (linux.fcntl(pipe, linux.F.SETPIPE_SZ, wire.record) != wire.record) return error.PipeCapacity;
    }
    return job;
}

fn saturated(job: *const Job) !void {
    for ([_]i32{ job.child.out, job.child.err }) |pipe| {
        try ready(pipe);
        var queued: i32 = 0;
        if (linux.ioctl(pipe, linux.T.FIONREAD, @intFromPtr(&queued)) != 0 or queued != wire.record)
            return error.NotSaturated;
    }
}

fn batch(io: Io, tx: *Tx, job: *const Job, code: u8, first: usize, credits: wire.Credits, preempt: bool) !i128 {
    const fd = tx.fd;
    const start = Io.Clock.awake.now(io);
    if (credits == .fragmented) {
        try fragments(tx, job, code, first);
        return start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
    }
    const revoke = preempt and first == 64;
    const paused = revoke and code % 2 == 1;
    const event = wire.Event{
        .kind = if (credits.records(first) == 16) .burst else .data,
        .id = code,
        .value = @as(u32, @intCast(first)) | (if (paused) wire.pause_flag else 0),
    };
    var buf: [wire.maximum]u8 = undefined;
    event.encode(buf[0..wire.header]);
    const records = event.payload() / wire.record;
    for (0..records) |i| {
        const pipe = if (i % 2 == 0) job.child.out else job.child.err;
        try ready(pipe);
        const offset = wire.header + i * wire.record;
        if (linux.read(pipe, buf[offset..].ptr, wire.record) != wire.record) return error.ShortRecord;
    }
    const len = wire.header + (if (paused) wire.tail else event.payload());
    var sent: usize = 0;
    for (0..256) |_| {
        // Both cancellation arms expose the same initial prefix. The live
        // sender keeps writing without waiting for the driver's request.
        const limit = if (revoke and sent == 0) wire.header + wire.tail else len - sent;
        const n = linux.write(fd, buf[sent..].ptr, limit);
        if (n == 0 or n > len - sent) return error.StreamSend;
        sent += n;
        if (sent == len) break;
    } else return error.SendLimit;
    var reply: [32]u8 = undefined;
    if (revoke) {
        try expect(fd, try std.fmt.bufPrint(&reply, "1 K {c} 64\n", .{code}));
        return 0;
    }
    const op: u8 = if (!preempt and first + records == 64) 'K' else 'B';
    try expect(fd, try std.fmt.bufPrint(&reply, "1 {c} {c} {d}\n", .{ op, code, first + records }));
    return start.durationTo(Io.Clock.awake.now(io)).toNanoseconds();
}

const Check = enum { off, observe, stop };

const Tx = struct {
    check: Check,
    consumed: usize = 0,
    observed: ?usize = null,
    further: usize = 0,

    fd: i32,
    scratch: []u8,
    group: usize,
    retire: bool,
    writes: usize = 0,
    bytes: usize = 0,
    peak: usize = 0,

    // The console has one reader. While a grant is incomplete, the only
    // legal unsolicited reply is a kill for this generation.
    fn revoked(self: *Tx, code: u8) !bool {
        if (self.check == .off or self.observed != null) return false;
        var events = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
        const n = linux.poll(&events, 1, 0);
        if (n == 0) return false;
        if (n != 1 or events[0].revents != linux.POLL.IN) return error.ConsoleClosed;
        try self.killReply(code);
        return self.check == .stop;
    }

    fn killReply(self: *Tx, code: u8) !void {
        var reply = "1 K A 64\n".*;
        reply[4] = code;
        // Force a split even when the full reply is already buffered.
        try expectPart(self.fd, reply[0..2]);
        try expectPart(self.fd, reply[2..]);
        self.observed = self.bytes;
    }

    fn send(self: *Tx, data: []const u8) !void {
        self.peak = @max(self.peak, data.len);
        var sent: usize = 0;
        for (0..64) |_| {
            const n = linux.write(self.fd, data[sent..].ptr, data.len - sent);
            if (linux.errno(n) == .INTR) continue;
            if (n == 0 or n > data.len - sent) return error.StreamSend;
            self.writes += 1;
            self.bytes += n;
            sent += n;
            if (sent == data.len) return;
        }
        return error.SendLimit;
    }
};

fn fragments(tx: *Tx, job: *const Job, code: u8, first: usize) !void {
    const count = if (first == 64 and !tx.retire) 1 else wire.Credits.fragmented.records(first);
    var record: [wire.record]u8 = undefined;
    const fd = tx.fd;
    var used: usize = 0;
    var records: usize = 0;
    var sent: usize = 0;
    var partial = false;
    tx.observed = null;
    for (0..count) |i| {
        if (records == tx.group or tx.scratch.len - used < wire.Fragment.maximum_bytes) {
            try tx.send(tx.scratch[sent..used]);
            if (try tx.revoked(code)) {
                used = 0;
                break;
            }
            used = 0;
            sent = 0;
            records = 0;
        }
        const pipe = if (i % 2 == 0) job.child.out else job.child.err;
        try ready(pipe);
        if (linux.read(pipe, &record, record.len) != record.len) return error.ShortRecord;
        if (first == 64) tx.consumed = i + 1;
        const frame = wire.Fragment.encode(tx.scratch[used..][0..wire.Fragment.maximum_bytes], code, @intCast(first + i), &record);
        if (first == 64 and tx.retire and i == wire.Fragment.cutRecord(code)) {
            // Split the current group inside the header or payload. These
            // fixture offsets end on complete symbols, including escaped zero.
            const cuts = [_]usize{ 1, 4, 5, 7, 8, 10, 137, 1023, 2049, 4095 };
            const cut = cuts[(code - 'A') / 2];
            try tx.send(tx.scratch[0 .. used + cut]);
            if (code % 2 != 0 or try tx.revoked(code)) {
                partial = true;
                used = 0;
                break;
            }
            // Resume the same group at the first unsent byte.
            sent = used + cut;
            used += frame.len;
            records += 1;
        } else if (first == 64 and !tx.retire) {
            // No pause indication on wire. Sweep the header and payload,
            // including an escape pair, without telling the receiver where.
            const cuts = [_]usize{ 1, 2, 3, 4, 6, 9, 137, 1023, 2049, 4095 };
            const cut = cuts[(code - 'A') / 2];
            try tx.send(frame[0..cut]);
            if (code % 2 == 0) try tx.send(frame[cut..]);
        } else {
            used += frame.len;
            records += 1;
        }
    }
    if (used != 0) try tx.send(tx.scratch[sent..used]);
    if (first == 64 and tx.check != .off) {
        if (tx.observed == null) try tx.killReply(code);
        tx.further = tx.bytes - tx.observed.?;
        if (partial) try tx.send("\x00");
        return;
    }
    var reply: [32]u8 = undefined;
    const op: u8 = if (first == 64) 'K' else 'B';
    const next = if (first == 64) first else first + count;
    try expect(fd, try std.fmt.bufPrint(&reply, "1 {c} {c} {d}\n", .{ op, code, next }));
    if (tx.retire and first == 64 and code % 2 != 0) try tx.send("\x00");
}
