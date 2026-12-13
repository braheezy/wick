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
    const source = try root.openFile(io, ".assembler", .{ .follow_symlinks = false });
    defer source.close(io);
    const fd = linux.openat(linux.AT.FDCWD, "/image/asm", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o755);
    if (fd > std.math.maxInt(i32)) return error.CreateTool;
    defer _ = linux.close(@intCast(fd));
    var hash = Hash.init(.{});
    var buf: [32768]u8 = undefined;
    var offset: usize = 0;
    while (offset < tool_size) {
        const part = buf[0..@min(buf.len, tool_size - offset)];
        if (try source.readPositionalAll(io, part, offset) != part.len) return error.ShortTool;
        hash.update(part);
        if (linux.write(@intCast(fd), part.ptr, part.len) != part.len) return error.CopyTool;
        offset += part.len;
    }
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), tool_sha))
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
    const file = try Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    var bytes: [8193]u8 = undefined;
    const len = try file.readPositionalAll(io, &bytes, 0);
    if (len == 0 or len == bytes.len) return error.BadSize;
    var key: Key = undefined;
    Hash.hash(bytes[0..len], &key, .{});
    return key;
}

const outputs = [_][*:0]const u8{ "/cache/a.o", "/cache/b.o", "/cache/c.o" };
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

const Sources = struct {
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

pub const Cache = struct {
    keys: [3]?Key = @splat(null),
    sources: Sources = .{},
    previous: ?u8 = null,

    // The fixture has one declared include, used only by the last unit.
    // Always reread outputs, including hits, before reporting the digest.
    pub fn build(self: *Cache, io: Io, code: u8, notice: *const Key) !void {
        // The baseline precedes competing job startup. Force an empty
        // object and dependency cache again on the first contested build.
        if (code == 'A') {
            for (outputs) |out| {
                if (linux.unlinkat(linux.AT.FDCWD, out, 0) != 0) return error.ClearObject;
            }
            self.keys = @splat(null);
        }
        const step = code - '@';
        const mask = dirtyMask(self.previous, step, notice);
        self.previous = null;
        try self.sources.refresh(io, mask);
        var report: [36]u8 = @splat(0);
        report[0] = code;
        report[35] = mask;
        var combined = Hash.init(.{});
        const names = [_][:0]const u8{
            "/src/a.s",
            if (self.sources.moved) "/src/moved.s" else "/src/b.s",
            "/src/c.s",
        };
        for (names, outputs, 0..) |name, out, i| {
            var inputs = Hash.init(.{});
            inputs.update(name);
            inputs.update(&self.sources.hashes[i]);
            if (i == 2) inputs.update(&self.sources.hashes[3]);
            const key = inputs.finalResult();
            if (self.keys[i] == null or !std.mem.eql(u8, &self.keys[i].?, &key)) {
                self.keys[i] = null;
                report[2] += 1;
                report[1] = try assemble(name.ptr, out);
                if (report[1] != 0) break;
                self.keys[i] = key;
            }
            combined.update(&try digest(io, std.mem.span(out)));
        }
        // A failed compile leaves the next generation without a trusted base.
        if (report[1] == 0) {
            combined.final(report[3..35]);
            self.previous = step;
        }
        if (linux.write(1, &report, report.len) != report.len) return error.Report;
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
