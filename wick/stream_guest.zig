// Linux 6.12.121 Documentation/filesystems/devpts.rst and
// include/uapi/asm-generic/{ioctls,termbits,fcntl}.h. PID 1 owns the
// master and the pipe writer. Only the child receives the blocking end.
const std = @import("std");
const linux = std.os.linux;
const wire = @import("stream_wire.zig");
const ring = @import("ring.zig");
const Channel = @This();

mode: wire.Mode = .none,
writer: i32 = -1,
buffer: ?*wire.Buffer = null,
pos: usize = 0,
end: usize = 0,
input_eof: bool = false,
read_misses: u8 = 0,
write_misses: u8 = 0,
last_read: std.Io.Timestamp = .zero,
blocked: bool = false,
last_write: std.Io.Timestamp = .zero,

pub fn mount() !void {
    if (linux.mkdir("/wick-pts", 0o700) != 0) return error.PtyDirectory;
    const flags = linux.MS.NOSUID | linux.MS.NOEXEC;
    if (linux.mount("devpts", "/wick-pts", "devpts", flags, @intFromPtr("newinstance,ptmxmode=0600,mode=0620")) != 0)
        return error.PtyMount;
}

fn close(fd: i32) void {
    if (linux.close(fd) != 0) std.process.exit(53);
}

fn open(path: [*:0]const u8) !i32 {
    const fd = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOCTTY = true }, 0);
    if (fd > std.math.maxInt(i32)) return error.PtyOpen;
    return @intCast(fd);
}

pub fn resize(self: *Channel, packed_size: u32) !void {
    if (!self.mode.terminal()) return error.NotTerminal;
    var size = [4]u16{ @truncate(packed_size >> 16), @truncate(packed_size), 0, 0 };
    if (size[0] == 0 or size[1] == 0) return error.BadSize;
    const rc = linux.ioctl(self.writer, linux.T.IOCSWINSZ, @intFromPtr(&size));
    if (rc != 0 and linux.errno(rc) != .IO) return error.PtySize;
}

fn terminal(self: *Channel) !i32 {
    self.writer = try open("/wick-pts/ptmx");
    var unlock: u32 = 0;
    var number: u32 = 0;
    if (linux.ioctl(self.writer, linux.T.IOCSPTLCK, @intFromPtr(&unlock)) != 0 or
        linux.ioctl(self.writer, linux.T.IOCGPTN, @intFromPtr(&number)) != 0) return error.PtyUnlock;
    try self.resize(24 << 16 | 80);
    var path: [40]u8 = undefined;
    return open(try std.fmt.bufPrintSentinel(&path, "/wick-pts/{d}", .{number}, 0));
}

// The caller closes the returned child fd after clone. The master becomes
// child.out on successful launch and is closed there exactly once.
pub fn prepare(self: *Channel) !?i32 {
    if (self.mode.input()) self.buffer = try std.heap.page_allocator.create(wire.Buffer);
    if (self.mode == .output or self.mode == .none) return null;
    const child = if (self.mode.terminal()) try self.terminal() else blk: {
        var ends: [2]i32 = undefined;
        if (linux.pipe2(&ends, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        self.writer = ends[1];
        // Larger pipes reduce exchanges when a producer uses small writes.
        // A kernel refusing F_SETPIPE_SZ still supports partial transfers.
        _ = linux.fcntl(self.writer, linux.F.SETPIPE_SZ, wire.capacity * 2);
        break :blk ends[0];
    };
    errdefer close(child);
    const flags: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    if (linux.fcntl(self.writer, linux.F.SETFL, flags) != 0) return error.Nonblocking;
    return child;
}

pub fn deinit(self: *Channel, launched: bool) void {
    if (self.writer >= 0 and (!launched or !self.mode.terminal())) close(self.writer);
    if (self.buffer) |buffer| std.heap.page_allocator.destroy(buffer);
    self.* = .{};
}

fn eof(self: *Channel) void {
    if (self.buffer) |buffer| std.heap.page_allocator.destroy(buffer);
    self.buffer = null;
    if (!self.mode.terminal()) {
        close(self.writer);
        self.writer = -1;
    }
}

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
}

// Retry short bursts immediately. Bound idle polling for a slow peer.
fn backoff(misses: u8) i32 {
    if (misses <= 2) return 0;
    return @as(i32, 1) << @intCast(@min(misses - 3, 4));
}

fn delay(start: std.Io.Timestamp, ms: i32) i32 {
    if (ms == 0) return 0;
    return @intCast(@max(0, ms - start.durationTo(now()).toMilliseconds()));
}

pub fn minimum(a: i32, b: i32) i32 {
    if (a < 0) return b;
    if (b < 0) return a;
    return @min(a, b);
}

pub fn preparePoll(self: *Channel, input: *linux.pollfd) i32 {
    input.fd = -1;
    var timeout: i32 = -1;
    if (self.buffer != null) {
        if (self.pos < self.end) {
            input.fd = self.writer;
            input.events = linux.POLL.OUT;
        } else timeout = delay(self.last_read, backoff(self.read_misses));
    }
    if (self.blocked) timeout = minimum(timeout, delay(self.last_write, backoff(self.write_misses)));
    return timeout;
}

// UIO maps ARM device memory. Copy aligned words only, including a padded
// final word. The mapping is DONTFORK and the console serializes ownership.
fn words(pages: *ring.Region) *volatile [wire.capacity / 8]u64 {
    return @ptrCast(@alignCast(pages));
}

pub fn inputStep(self: *Channel, pool: anytype, id: u16, writable: bool) !void {
    const buffer = self.buffer orelse return;
    if (self.pos == self.end) {
        if (delay(self.last_read, backoff(self.read_misses)) > 0) return;
        const n = try pool.transfer(id, 'I', 0) orelse {
            self.last_read = now();
            self.read_misses +|= 1;
            return;
        };
        self.read_misses = 0;
        if (n == 0) {
            if (!self.mode.terminal()) return self.eof();
            // A PTY has no half-close. Deliver the canonical EOF character.
            buffer[0] = 4;
        } else {
            asm volatile ("dmb sy" ::: .{ .memory = true });
            const src = words(pool.pages.?);
            for (0..(n + 7) / 8) |i| std.mem.writeInt(u64, buffer[i * 8 ..][0..8], src[i], .little);
        }
        self.pos = 0;
        self.end = @max(n, 1);
        self.input_eof = n == 0;
    } else if (!writable) return;
    const bytes = buffer[self.pos..self.end];
    const written = linux.write(self.writer, bytes.ptr, bytes.len);
    if (written > bytes.len) {
        if (linux.errno(written) == .AGAIN or linux.errno(written) == .INTR) return;
        return self.eof();
    }
    self.pos += written;
    if (self.pos == self.end and self.input_eof) self.eof();
}

pub fn retry(self: *Channel, pool: anytype, id: u16) !void {
    if (!self.blocked or delay(self.last_write, backoff(self.write_misses)) > 0) return;
    self.blocked = (try pool.transfer(id, 'P', 0)) == null;
    if (self.blocked) {
        self.write_misses +|= 1;
        self.last_write = now();
    }
}

// Shared scratch is used only by the single PID 1 poll loop.
var output: wire.Buffer = undefined;

// BusyBox head writes small records. Give an active producer a bounded
// opportunity to fill a packet. Never wait on a terminal or interactive pipe.
fn collect(fd: i32, batch: bool) !usize {
    var used: usize = 0;
    for (0..128) |_| {
        const rest = output[used..];
        const n = linux.read(fd, rest.ptr, rest.len);
        if (n > rest.len) {
            if (linux.errno(n) == .INTR or linux.errno(n) == .AGAIN) {
                if (used == 0) return error.WouldBlock;
                break;
            }
            if (linux.errno(n) == .IO) return error.Hangup;
            return error.ServiceRead;
        }
        used += n;
        if (n == 0 or !batch or used == output.len or used < 512) break;
        var poll = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        var timeout = linux.timespec{ .sec = 0, .nsec = 25_000 };
        if (linux.ppoll(&poll, 1, &timeout, null) != 1) break;
    }
    return used;
}

pub fn drain(self: *Channel, pool: anytype, id: u16, pipe: *linux.pollfd, kind: u8) !void {
    const n = collect(pipe.fd, self.mode == .output and kind == 'O') catch |err| switch (err) {
        error.WouldBlock => return,
        error.Hangup => if (self.mode.terminal()) @as(usize, 0) else return err,
        else => return err,
    };
    if (n == 0) {
        pipe.fd = -1;
        return;
    }
    @memset(output[n..std.mem.alignForward(usize, n, 8)], 0);
    const dest = words(pool.pages.?);
    for (0..(n + 7) / 8) |i| dest[i] = std.mem.readInt(u64, output[i * 8 ..][0..8], .little);
    asm volatile ("dmb sy" ::: .{ .memory = true });
    self.write_misses = 0;
    self.blocked = (try pool.transfer(id, kind, n)) == null;
    if (self.blocked) self.last_write = now();
}
