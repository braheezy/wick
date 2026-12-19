// Linux v6.12.121 unix(7), accept4(2), poll(2). RFC 9112 sections 2, 3, 6, 9.
// PID 1 owns one lazy listener and one bounded exchange. Never forward
// client paths or wait synchronously for an Agent in the lifecycle loop.
const std = @import("std");
const linux = std.os.linux;
const api = @import("api.zig");
const Observer = @This();
pub const path = "/wick-monitor.sock";
const flags = linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK;
const Buffers = struct {
    input: [8192]u8,
    output: [1024 * 1024]u8,
    rows: [api.limit]api.Row,
};

// Parse the allowlisted launch field once after exec closes the setup
// channel. Strings can borrow from the record until releaseChild.
pub const Member = struct {
    row: api.Row,
    timestamp: [31]u8,
    scratch: [16384]u8,

    pub fn create(data: []const u8) !*Member {
        const member = try std.heap.page_allocator.create(Member);
        errdefer member.destroy();
        var arena = std.heap.FixedBufferAllocator.init(&member.scratch);
        const parsed = try std.json.parseFromSliceLeaky(struct { monitor: api.Row }, arena.allocator(), data, .{ .ignore_unknown_fields = true });
        member.row = parsed.monitor;
        const time = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io());
        member.row.started = @import("../engine/timestamp.zig").stamp(@intCast(time.nanoseconds), &member.timestamp)[0..30];
        return member;
    }

    pub fn destroy(self: *Member) void {
        std.heap.page_allocator.destroy(self);
    }
};

listener: i32 = -1,
peer: i32 = -1,
started: std.Io.Timestamp = undefined,
buffers: *Buffers = undefined,
received: usize = 0,
pending: []const u8 = "",

pub fn open(self: *Observer) !void {
    if (self.listener >= 0) return;
    const buffers = try std.heap.page_allocator.create(Buffers);
    errdefer std.heap.page_allocator.destroy(buffers);
    const raw = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | flags, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    const listener: i32 = @intCast(raw);
    errdefer _ = linux.close(listener);
    var addr = std.mem.zeroes(linux.sockaddr.un);
    addr.family = linux.AF.UNIX;
    @memcpy(addr.path[0..path.len], path);
    if (linux.bind(listener, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) return error.Bind;
    errdefer _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    // Reachability is granted only through the detached socket bind.
    if (linux.syscall3(.fchmodat, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path), 0o666) != 0) return error.SocketMode;
    if (linux.listen(listener, 16) != 0) return error.Listen;
    self.* = .{ .listener = listener, .buffers = buffers };
}

pub fn deinit(self: *Observer) void {
    if (self.listener < 0) return;
    if (self.peer >= 0) self.finish();
    _ = linux.close(self.listener);
    _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    std.heap.page_allocator.destroy(self.buffers);
    self.* = .{};
}

fn finish(self: *Observer) void {
    _ = linux.close(self.peer);
    self.peer = -1;
    self.received = 0;
    self.pending = "";
}

pub fn prepare(self: *Observer) linux.pollfd {
    return .{ .fd = if (self.peer < 0) self.listener else self.peer, .events = if (self.pending.len == 0) linux.POLL.IN else linux.POLL.OUT, .revents = 0 };
}

pub fn delay(self: *Observer, now: std.Io.Timestamp) i32 {
    if (self.peer < 0) return -1;
    return @intCast(@max(0, 1000 - self.started.durationTo(now).toMilliseconds()));
}

pub fn step(self: *Observer, event: linux.pollfd, now: std.Io.Timestamp, slots: anytype) void {
    if (self.delay(now) == 0) return self.finish();
    if (event.revents == 0) return;
    if (self.peer < 0) {
        const fd = linux.accept4(self.listener, null, null, flags);
        if (fd > std.math.maxInt(i32)) return;
        self.peer = @intCast(fd);
        self.started = now;
        return;
    }
    if (self.pending.len != 0) {
        const n = linux.sendto(self.peer, self.pending.ptr, self.pending.len, linux.MSG.NOSIGNAL, null, 0);
        if (linux.errno(n) == .AGAIN or linux.errno(n) == .INTR) return;
        if (n == 0 or n >= self.pending.len) return self.finish();
        self.pending = self.pending[n..];
        return;
    }
    const input = &self.buffers.input;
    const tail = input[self.received..];
    const n = linux.read(self.peer, tail.ptr, tail.len);
    if (linux.errno(n) == .AGAIN or linux.errno(n) == .INTR) return;
    if (n == 0 or n > tail.len) return self.finish();
    const start = self.received -| 3;
    self.received += n;
    if (std.mem.find(u8, input[start..self.received], "\r\n\r\n") == null) {
        if (self.received == input.len) self.finish();
        return;
    }
    const line = std.mem.sliceTo(input[0..self.received], '\r');
    self.pending = reply(self.buffers, line, slots) catch "HTTP/1.1 503 Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
}

fn reply(b: *Buffers, line: []const u8, slots: anytype) ![]const u8 {
    var count: usize = 0;
    for (slots, 0..) |*slot, i| {
        if (slot.* == null) continue;
        const member = slot.*.?.member orelse continue;
        if (count == b.rows.len) return error.TooManyMembers;
        b.rows[count] = member.row;
        b.rows[count].index = @intCast(i);
        count += 1;
    }
    const body = b.output[256..];
    const response = try api.handle(line, b.rows[0..count], body, sample);
    var buf: [256]u8 = undefined;
    const header = try std.fmt.bufPrint(&buf, "HTTP/1.1 {s}\r\nAPI-Version: 1.52\r\nOSType: linux\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ response.status, response.body.len });
    const offset = buf.len - header.len;
    @memcpy(b.output[offset..256], header);
    const len = if (std.mem.startsWith(u8, line, "HEAD ")) 0 else response.body.len;
    if (len != 0 and body.ptr != response.body.ptr) @memcpy(body[0..len], response.body);
    return b.output[offset .. 256 + len];
}

const Stats = struct {
    id: []const u8,
    cpu_stats: struct { cpu_usage: struct { total_usage: u64 }, system_cpu_usage: u64, online_cpus: u32 },
    memory_stats: struct { usage: u64, limit: u64 },
    pids_stats: struct { current: u64, limit: u64 },
};

fn sample(row: api.Row) !Stats {
    const current = try @import("../guest/cgroup.zig").sample(row.index, .current);
    const now = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
    return .{
        .id = row.id,
        .cpu_stats = .{
            .cpu_usage = .{ .total_usage = @as(u64, current.cpu_us) * 1000 },
            .online_cpus = row.cpus,
            .system_cpu_usage = @intCast(now.nanoseconds * row.cpus),
        },
        .memory_stats = .{ .usage = @as(u64, current.memory_kib) * 1024, .limit = row.memory },
        .pids_stats = .{ .current = current.pids, .limit = row.pids },
    };
}
