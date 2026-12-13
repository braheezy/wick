// Disposable Go 1.27.5 src/cmd/asm build. Linux v6.8 arm64 clone(2),
// execve(2), wait4(2). One namespace-local worker, one assembler at a time.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Hash = std.crypto.hash.sha2.Sha256;
const Key = [32]u8;
const tool_size = 4980896;
const tool_sha = "a65bea74daac99f7683f282b6384550bbb1c90c716b461ab00527e94375b165b";

// Keep the 2 MiB boot archive unchanged. Only a verified copy on the guest
// ramdisk is executable. Never execute from the host mount.
pub fn install(io: Io, root: Io.Dir) !void {
    try installVerified(io, root, ".assembler", "/image/asm", tool_size, tool_sha);
}

pub fn installVerified(io: Io, root: Io.Dir, name: []const u8, path: [*:0]const u8, size: usize, sha: []const u8) !void {
    const source = try root.openFile(io, name, .{ .follow_symlinks = false });
    defer source.close(io);
    const fd = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o755);
    if (fd > std.math.maxInt(i32)) return error.CreateTool;
    defer _ = linux.close(@intCast(fd));
    var hash = Hash.init(.{});
    var buf: [32768]u8 = undefined;
    var offset: usize = 0;
    while (offset < size) {
        const part = buf[0..@min(buf.len, size - offset)];
        if (try source.readPositionalAll(io, part, offset) != part.len) return error.ShortTool;
        hash.update(part);
        if (linux.write(@intCast(fd), part.ptr, part.len) != part.len) return error.CopyTool;
        offset += part.len;
    }
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), sha))
        return error.WrongTool;
}

fn assemble(input: [*:0]const u8, output: [*:0]const u8) !u8 {
    const pid = linux.syscall5(.clone, @as(u32, @backingInt(linux.SIG.CHLD)), 0, 0, 0, 0);
    if (pid > std.math.maxInt(i32)) return error.Clone;
    if (pid == 0) {
        const log = linux.openat(linux.AT.FDCWD, "/cache/log", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, 0o600);
        if (log > std.math.maxInt(i32)) std.process.exit(125);
        if (linux.dup3(@intCast(log), 1, 0) != 1 or linux.dup3(@intCast(log), 2, 0) != 2) std.process.exit(126);
        _ = linux.close(@intCast(log));
        _ = linux.execve("/asm", &.{ "/asm", "-I", "/src", "-p", "sample", "-o", output, input }, &.{"GOMAXPROCS=1"});
        std.process.exit(127);
    }
    var status: i32 = 0;
    if (linux.wait4(@intCast(pid), &status, 0, null) != pid) return error.Wait;
    if (status & 255 != 0) return error.Signal;
    return @intCast(status >> 8);
}

fn digest(io: Io, path: []const u8) !Key {
    var bytes: u32 = 0;
    return countedDigest(io, path, &bytes);
}

fn countedDigest(io: Io, path: []const u8, total: *u32) !Key {
    const file = try Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    var bytes: [8193]u8 = undefined;
    const len = try file.readPositionalAll(io, &bytes, 0);
    if (len == 0 or len == bytes.len) return error.BadSize;
    total.* += @intCast(len);
    var key: Key = undefined;
    Hash.hash(bytes[0..len], &key, .{});
    return key;
}

const outputs = [_][:0]const u8{ "/cache/a.o", "/cache/b.o", "/cache/c.o" };
// Fixture 7a uses the assembly batch's otherwise unused 32-byte key slot.
// D, base generation, target generation, dirty bits for a, b, c and value.h.
// Missing, replayed or unrecognized notifications never authorize cache hits.
const all = 0xf;
fn dirtyMask(previous: ?u8, step: u8, notice: *const Key) u8 {
    const base = previous orelse return all;
    if (step <= 1 or base != step - 1) return all;
    if (notice[0] != 'D' or notice[1] != base or notice[2] != step) return all;
    if (notice[3] > all or !std.mem.allEqual(u8, notice[4..], 0)) return all;
    return notice[3];
}

// Worker pipe record: token, status, attempts, SHA-256, source mask,
// then a little-endian bitmap in object digest order and verified byte count.
// Byte 56 records scan, hit or fallback. Byte 57 requests wait lifecycle checks.
pub const Report = [58]u8;
const extra_count = @bitSizeOf(u96);
const unit_count = outputs.len + extra_count;

// G extends D with a little-endian bitmap for extra0.s through extra95.s.
fn graphMask(previous: ?u8, step: u8, notice: *const Key) u8 {
    if (notice[0] != 'G' or !std.mem.allEqual(u8, notice[16..], 0)) return all;
    if (notice[3] & 4 == 0 and !std.mem.allEqual(u8, notice[4..16], 0)) return all;
    var base: Key = @splat(0);
    base[0..4].* = .{ 'D', notice[1], notice[2], notice[3] };
    return dirtyMask(previous, step, &base);
}

const Sources = struct {
    extra: [extra_count]Key = undefined,
    // The first refresh always reads every input before any hash is used.
    hashes: [4]Key = undefined,
    moved: bool = false,

    fn refresh(self: *Sources, io: Io, mask: u8) !void {
        if (mask & 1 != 0) self.hashes[0] = try digest(io, "/src/a.s");
        if (mask & 2 != 0) {
            self.moved = false;
            self.hashes[1] = digest(io, "/src/b.s") catch |err| blk: {
                if (err != error.FileNotFound) return err;
                self.moved = true;
                break :blk try digest(io, "/src/moved.s");
            };
        }
        if (mask & 4 != 0) self.hashes[2] = try digest(io, "/src/c.s");
        if (mask & 8 != 0) {
            self.hashes[3] = digest(io, "/src/value.h") catch |err| switch (err) {
                error.FileNotFound => @splat(0),
                else => return err,
            };
        }
    }
};

fn boundary(code: u8) !void {
    var token = [1]u8{code};
    if (linux.write(1, &token, 1) != 1) return error.Progress;
    if (linux.read(0, &token, 1) != 1 or token[0] != code) return error.StaleGeneration;
}

fn outputPath(i: usize, buf: *[32]u8) ![:0]const u8 {
    if (i < outputs.len) return outputs[i];
    return std.fmt.bufPrintSentinel(buf, "/cache/extra{d}.o", .{i - outputs.len}, 0);
}

// Fixture-only optimistic snapshot. Each generation owns eight epoch values.
// The single editor publishes odd before a write and the next even after it.
pub const attempts_max = 3;
pub const conflict = 2;
pub const hash_hook = 1;
pub const asm_hook = 2;

const Commit = struct {
    version: u8,
    batch: ?Key = null,
};

fn epoch(io: Io) !Commit {
    const file = try Io.Dir.cwd().openFile(io, "/src/.epoch", .{ .follow_symlinks = false });
    defer file.close(io);
    var bytes: [34]u8 = undefined;
    const len = try file.readPositionalAll(io, &bytes, 0);
    if (len == 1) return .{ .version = bytes[0] };
    if (len != 33 or bytes[0] & 1 != 0) return error.InvalidEpoch;
    return .{ .version = bytes[0], .batch = bytes[1..33].* };
}

fn stable(start: u8, end: u8) bool {
    return start & 1 == 0 and start == end;
}

// Linux v6.8 poll(2). The lifecycle parent owns the sole stdin writer.
// No next-generation command is legal until this worker returns a report.
const Wait = enum { spin, parked, cancel_test };
const parked_limit = 128;
pub const notify_hook = 4;
pub const cancel_wait = '!';

fn publicationReady(start: u8, seen: u8) !bool {
    // The worker starts from an accepted even generation. Only its odd
    // write marker and the immediately following commit are legal here.
    if (start & 1 != 0 or start > 252) return error.InvalidEpoch;
    if (seen < start or seen > start + 2) return error.InvalidEpoch;
    return seen == start + 2;
}

fn waitForEpoch(io: Io, start: u8, mode: Wait) !u16 {
    const limit: usize = if (mode == .spin) 1024 else parked_limit;
    for (0..limit) |index| {
        const seen = (try epoch(io)).version;
        if (try publicationReady(start, seen)) return @intCast(index + 1);
        if (mode == .spin or index + 1 == limit) continue;
        if (mode == .cancel_test and index == 0) {
            if (linux.write(2, "!", 1) != 1) return error.Progress;
        }
        var event = [_]linux.pollfd{.{ .fd = 0, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&event, 1, 1);
        if (ready == 0) continue;
        if (ready != 1 or event[0].revents != linux.POLL.IN) return error.EditorDisconnected;
        var token: [1]u8 = undefined;
        if (linux.read(0, &token, 1) != 1 or token[0] != cancel_wait)
            return error.StaleGeneration;
        return error.EditorCancelled;
    }
    return error.EditorTimeout;
}

fn inject(io: Io, hook: u8, start: u8, parked: bool, notify: bool) !void {
    try boundary(if (notify) hook | notify_hook else hook);
    const probes = try waitForEpoch(io, start, if (parked) .parked else .spin);
    var count: [2]u8 = undefined;
    std.mem.writeInt(u16, &count, probes, .little);
    if (linux.write(1, &count, count.len) != count.len) return error.Progress;
    // Keep source work out of the interval sampled by the lifecycle parent.
    try boundary(hook);
}

fn checkWaitLifecycle(io: Io, version: u8) !void {
    // The editor has stopped at this version. No publication can satisfy
    // either wait. A subsequent build checks pipe framing after cancellation.
    try boundary('W');
    if (waitForEpoch(io, version, .parked)) |_| {
        return error.UnexpectedPublication;
    } else |err| if (err != error.EditorTimeout) return err;
    try boundary('T');
    if (waitForEpoch(io, version, .cancel_test)) |_| {
        return error.UnexpectedPublication;
    } else |err| if (err != error.EditorCancelled) return err;
    try boundary('C');
}

// Private 7j fixture. Fixed slots a, b/moved, c, header, extra0..95.
// Each little-endian length precedes the bytes. Only the header may be absent.
const batch_max = 16 * 1024;

fn decodeBatch(bytes: []const u8, version: u8, expected: Key) !Sources {
    if (bytes.len < 4 or bytes.len > batch_max) return error.BadBatch;
    if (!std.mem.eql(u8, bytes[0..2], "B1") or bytes[2] != version or
        version & 1 != 0 or bytes[3] > 1) return error.BadBatch;
    var digest_batch: Key = undefined;
    Hash.hash(bytes, &digest_batch, .{});
    if (!std.mem.eql(u8, &expected, &digest_batch)) return error.BadBatch;
    var sources = Sources{ .moved = bytes[3] == 1 };
    var rest = bytes[4..];
    for (0..unit_count + 1) |slot| {
        if (rest.len < 2) return error.BadBatch;
        const len = std.mem.readInt(u16, rest[0..2], .little);
        rest = rest[2..];
        if (len > 8192 or len > rest.len or (len == 0 and slot != 3))
            return error.BadBatch;
        const key = if (slot < 4) &sources.hashes[slot] else &sources.extra[slot - 4];
        if (len == 0) {
            key.* = @splat(0);
        } else {
            Hash.hash(rest[0..len], key, .{});
        }
        rest = rest[len..];
    }
    if (rest.len != 0) return error.BadBatch;
    return sources;
}

fn readBatch(io: Io, version: u8, expected: ?Key) !?Sources {
    const key = expected orelse return null;
    const file = Io.Dir.cwd().openFile(io, "/src/.retry", .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    defer file.close(io);
    var bytes: [batch_max + 1]u8 = undefined;
    const len = try file.readPositionalAll(io, &bytes, 0);
    return decodeBatch(bytes[0..len], version, key) catch return null;
}

pub const Cache = struct {
    notify: bool = false,
    parked: bool = false,
    batch_enabled: bool = false,
    guarded: bool = false,
    stress: bool = false,
    selective: bool = false,
    hook: u8 = 0,
    start: u8 = 0,
    reuse_after_failure: bool = false,
    graph: bool = false,
    keys: [unit_count]?Key = @splat(null),
    sources: Sources = .{},
    previous: ?u8 = null,

    fn unitKey(self: *Cache, io: Io, i: usize, name: []const u8, changed: u96) !Key {
        var inputs = Hash.init(.{});
        inputs.update(name);
        if (i < outputs.len) {
            inputs.update(&self.sources.hashes[i]);
        } else {
            const extra = i - outputs.len;
            if (changed & (@as(u96, 1) << @intCast(extra)) != 0)
                self.sources.extra[extra] = try digest(io, name);
            inputs.update(&self.sources.extra[extra]);
        }
        // c.s and the last seven extra units depend on value.h.
        if (i == 2 or i >= unit_count - 7) inputs.update(&self.sources.hashes[3]);
        return inputs.finalResult();
    }

    fn compileUnits(
        self: *Cache,
        io: Io,
        step: u8,
        inputs: []const [:0]const u8,
        keys: []const Key,
        report: *Report,
    ) !void {
        std.debug.assert(inputs.len == keys.len);
        std.debug.assert(inputs.len <= unit_count);
        var rebuilt: u128 = 0;
        for (inputs, 0..) |name, i| {
            if (i == 3 and self.hook == asm_hook) try inject(io, asm_hook, self.start, self.parked, self.notify);
            var obj: [32]u8 = undefined;
            const out = try outputPath(i, &obj);
            // Empty the cache again for the first contested generation.
            if (step == 1) {
                if (linux.unlinkat(linux.AT.FDCWD, out.ptr, 0) != 0) return error.ClearObject;
                self.keys[i] = null;
            }
            const key = keys[i];
            if (self.keys[i] == null or !std.mem.eql(u8, &self.keys[i].?, &key)) {
                self.keys[i] = null;
                report[2] += 1;
                rebuilt |= @as(u128, 1) << @intCast(i);
                const status = try assemble(name.ptr, out.ptr);
                if (status != 0) {
                    if (status != 1) return error.Assembler;
                    report[1] = status;
                    continue;
                }
                self.keys[i] = key;
            }
        }
        std.mem.writeInt(u128, report[36..52], rebuilt, .little);
    }

    fn verifyObjects(self: *const Cache, io: Io, count: usize, report: *Report) !void {
        var combined = Hash.init(.{});
        var object_bytes: u32 = 0;
        for (self.keys[0..count], 0..) |key, i| {
            if (key == null) {
                combined.update(&@as(Key, @splat(0)));
                continue;
            }
            var obj: [32]u8 = undefined;
            combined.update(&try countedDigest(io, try outputPath(i, &obj), &object_bytes));
        }
        std.mem.writeInt(u32, report[52..56], object_bytes, .little);
        if (report[1] == 0 or self.graph) combined.final(report[3..35]);
    }

    // The baseline fixes the graph size for the worker's lifetime.
    pub fn build(self: *Cache, io: Io, code: u8, notice: *const Key, full: bool) !void {
        const step = code - '@';
        if (step == 0) {
            const valid = std.mem.allEqual(u8, notice[1..], 0);
            self.notify = valid and notice[0] == 'N';
            self.parked = self.notify or (valid and notice[0] == 'W');
            self.batch_enabled = self.parked or (valid and (notice[0] == 'B' or notice[0] == 'C'));
            self.selective = self.parked or (valid and (notice[0] == 'U' or notice[0] == 'B'));
            self.stress = self.selective or (valid and notice[0] == 'T');
            self.guarded = self.stress or self.batch_enabled or (valid and notice[0] == 'S');
            self.reuse_after_failure = self.guarded or (valid and notice[0] == 'R');
            self.graph = self.reuse_after_failure or notice[0] == 'G';
        }
        self.start = step * 8;
        var batch_key: ?Key = null;
        for (0..attempts_max) |attempt| {
            self.hook = if (self.stress and (attempt == 0 or step == 16)) switch (step) {
                2, 9, 12, 14, 16 => hash_hook,
                5, 8, 13, 20 => asm_hook,
                else => 0,
            } else 0;
            const retry_batch = self.batch_enabled and attempt != 0;
            const batch = if (retry_batch) try readBatch(io, self.start, batch_key) else null;
            if (batch) |sources| self.sources = sources;
            var report = try self.buildAttempt(io, code, notice, full, batch != null);
            if (retry_batch) report[56] = if (batch != null) 1 else 2;
            const commit = if (self.guarded) try epoch(io) else Commit{ .version = self.start };
            const end = commit.version;
            if (stable(self.start, end)) {
                if (report[1] == 0 or self.reuse_after_failure) self.previous = step;
                const check_wait = self.parked and step == 20;
                report[57] = @intFromBool(check_wait);
                try sendReport(&report);
                if (check_wait) try checkWaitLifecycle(io, end);
                return;
            }
            self.reject(std.mem.readInt(u128, report[36..52], .little), attempt + 1 == attempts_max);
            report[1] = conflict;
            @memset(report[3..35], 0);
            try sendReport(&report);
            if (attempt + 1 == attempts_max) return;
            if (end <= self.start or end / 8 != step or end & 1 != 0) return error.InvalidEpoch;
            self.start = end;
            batch_key = commit.batch;
        }
        unreachable;
    }

    fn reject(self: *Cache, attempted: u128, exhausted: bool) void {
        // Rehash every source on retry. A write can destroy the previous
        // object even if the source later returns to its original bytes.
        self.previous = null;
        if (!self.selective or exhausted) {
            self.keys = @splat(null);
            return;
        }
        var touched = attempted;
        while (touched != 0) {
            const i = @ctz(touched);
            std.debug.assert(i < unit_count);
            self.keys[i] = null;
            touched &= touched - 1;
        }
    }

    fn sendReport(report: *const Report) !void {
        if (linux.write(1, report, report.len) != report.len) return error.Report;
    }

    fn buildAttempt(
        self: *Cache,
        io: Io,
        code: u8,
        notice: *const Key,
        full: bool,
        batched: bool,
    ) !Report {
        const step = code - '@';
        const previous = if (full) null else self.previous;
        const mask = if (self.graph)
            graphMask(previous, step, notice)
        else
            dirtyMask(previous, step, notice);
        self.previous = null;
        if (batched) {
            std.debug.assert(mask == all and self.graph);
        } else {
            try self.sources.refresh(io, mask);
        }
        const changed: u96 = if (batched)
            0
        else if (mask == all)
            std.math.maxInt(u96)
        else
            std.mem.readInt(u96, notice[4..16], .little);
        var report: Report = @splat(0);
        report[0] = code;
        report[35] = mask;
        var keys: [unit_count]Key = undefined;
        const names = [_][:0]const u8{
            "/src/a.s",
            if (self.sources.moved) "/src/moved.s" else "/src/b.s",
            "/src/c.s",
        };
        const count: usize = if (self.graph) unit_count else names.len;
        var paths: [unit_count][32]u8 = undefined;
        var inputs: [unit_count][:0]const u8 = undefined;
        for (0..count) |i| {
            if (i == 48 and self.hook == hash_hook) try inject(io, hash_hook, self.start, self.parked, self.notify);
            const src = &paths[i];
            inputs[i] = if (i < names.len) names[i] else try std.fmt.bufPrintSentinel(
                src,
                "/src/extra{d}.s",
                .{i - names.len},
                0,
            );
            keys[i] = try self.unitKey(io, i, inputs[i], changed);
        }
        try boundary(code);
        try self.compileUnits(io, step, inputs[0..count], keys[0..count], &report);
        try boundary(code);
        try self.verifyObjects(io, count, &report);
        return report;
    }
};

test "only a contiguous assembly notification permits source reuse" {
    var notice: Key = @splat(0);
    try std.testing.expectEqual(all, dirtyMask(6, 7, &notice));
    notice[0..4].* = .{ 'D', 6, 7, 0 };
    try std.testing.expectEqual(0, dirtyMask(6, 7, &notice));
    try std.testing.expectEqual(all, dirtyMask(null, 7, &notice));
    try std.testing.expectEqual(all, dirtyMask(5, 7, &notice));
    try std.testing.expectEqual(all, dirtyMask(7, 8, &notice));
    notice[3] = 3;
    try std.testing.expectEqual(3, dirtyMask(6, 7, &notice));
    notice[3] = 16;
    try std.testing.expectEqual(all, dirtyMask(6, 7, &notice));
    notice[3] = 0;
    notice[31] = 1;
    try std.testing.expectEqual(all, dirtyMask(6, 7, &notice));
}

test "graph notices bind extra source bits to the generation and group" {
    var notice: Key = @splat(0);
    notice[0..4].* = .{ 'G', 6, 7, 4 };
    notice[15] = 128;
    try std.testing.expectEqual(4, graphMask(6, 7, &notice));
    try std.testing.expectEqual(all, graphMask(5, 7, &notice));
    try std.testing.expectEqual(all, dirtyMask(6, 7, &notice));
    notice[3] = 0;
    try std.testing.expectEqual(all, graphMask(6, 7, &notice));
    notice[3] = 4;
    notice[16] = 1;
    try std.testing.expectEqual(all, graphMask(6, 7, &notice));
}

test "accept only a stable committed editor epoch" {
    try std.testing.expect(stable(8, 8));
    try std.testing.expect(!stable(8, 9));
    try std.testing.expect(!stable(9, 9));
    try std.testing.expect(!stable(8, 10));
    try std.testing.expect(!stable(10, 8));
}

test "rejection removes overwritten keys across retries and exhaustion clears all" {
    const key: Key = @splat(42);
    var cache = Cache{ .selective = true, .previous = 4, .keys = @splat(key) };
    const last = unit_count - 1;
    cache.reject(@as(u128, 1) << last, false);
    try std.testing.expect(cache.previous == null);
    try std.testing.expect(cache.keys[last] == null);
    try std.testing.expectEqual(key, cache.keys[0].?);
    cache.reject(1, false);
    try std.testing.expect(cache.keys[0] == null);
    try std.testing.expect(cache.keys[last] == null);
    try std.testing.expectEqual(key, cache.keys[1].?);
    cache.reject(0, true);
    for (cache.keys) |entry| try std.testing.expect(entry == null);
    cache.keys[1] = key;
    cache.selective = false;
    cache.reject(0, false);
    try std.testing.expect(cache.keys[1] == null);
}

fn fixtureDigest(bytes: []const u8) Key {
    var key: Key = undefined;
    Hash.hash(bytes, &key, .{});
    return key;
}

test "retry batches bind the epoch, spelling, every slot and exact frame length" {
    var frame: [304]u8 = undefined;
    frame[0..4].* = "B1\x12\x01".*;
    for (0..3) |i| frame[4 + i * 3 ..][0..3].* = "\x01\x00a".*;
    frame[13..15].* = .{ 0, 0 };
    for (0..96) |i| frame[15 + i * 3 ..][0..3].* = "\x01\x00b".*;
    frame[303] = '!';
    const bytes = frame[0 .. frame.len - 1];
    const key = fixtureDigest(bytes);
    const inputs = try decodeBatch(bytes, 18, key);
    try std.testing.expect(inputs.moved);
    try std.testing.expectEqual(fixtureDigest("a"), inputs.hashes[2]);
    try std.testing.expectEqual(@as(Key, @splat(0)), inputs.hashes[3]);
    try std.testing.expectEqual(fixtureDigest("b"), inputs.extra[95]);
    try std.testing.expectError(error.BadBatch, decodeBatch(bytes, 20, key));
    try std.testing.expectError(error.BadBatch, decodeBatch(&frame, 18, fixtureDigest(&frame)));
    const short = bytes[0 .. bytes.len - 1];
    try std.testing.expectError(error.BadBatch, decodeBatch(short, 18, fixtureDigest(short)));
    frame[6] = 'x';
    try std.testing.expectError(error.BadBatch, decodeBatch(bytes, 18, key));
    frame[4] = 0;
    try std.testing.expectError(error.BadBatch, decodeBatch(bytes, 18, fixtureDigest(bytes)));
    frame[5] = 0xff;
    try std.testing.expectError(error.BadBatch, decodeBatch(bytes, 18, fixtureDigest(bytes)));
}

test "editor wait accepts only the next even publication" {
    try std.testing.expect(!try publicationReady(18, 18));
    try std.testing.expect(!try publicationReady(18, 19));
    try std.testing.expect(try publicationReady(18, 20));
    try std.testing.expectError(error.InvalidEpoch, publicationReady(18, 17));
    try std.testing.expectError(error.InvalidEpoch, publicationReady(18, 22));
    try std.testing.expectError(error.InvalidEpoch, publicationReady(19, 20));
    try std.testing.expectError(error.InvalidEpoch, publicationReady(254, 0));
}
