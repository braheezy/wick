// Linux 6.12.121 unix(7), accept4(2), send(2). Only PID 1 uses the
// transport. Each mounted socket has a separate listener and slot grant.
const std = @import("std");
const linux = std.os.linux;
const Channel = @import("stream_guest.zig");
const Control = @This();
const flags = linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK;
pub const paths = @import("../transport/slots.zig").paths("/wick-control", true, ".sock");
const Listener = struct { fd: i32 = -1, slot: u16 = 0 };
pub const limit = 16;
listeners: [limit]Listener = @splat(.{}),
clients: [16]?*Client = @splat(null),
next: std.Io.Timestamp = .zero,
count: usize = 0,

pub fn open(self: *Control, slot: u16) !void {
    const entry = for (&self.listeners) |*item| {
        if (item.fd < 0) break item;
    } else return error.TooManySockets;
    const raw = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | flags, 0);
    if (raw > std.math.maxInt(i32)) return error.Socket;
    const fd: i32 = @intCast(raw);
    errdefer _ = linux.close(fd);
    var addr = std.mem.zeroes(linux.sockaddr.un);
    addr.family = linux.AF.UNIX;
    const path = paths[slot];
    @memcpy(addr.path[0..path.len], path);
    if (linux.bind(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) return error.Bind;
    errdefer _ = linux.unlinkat(linux.AT.FDCWD, path.ptr, 0);
    if (linux.syscall3(.fchmodat, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path.ptr), 0o666) != 0)
        return error.SocketMode;
    if (linux.listen(fd, 16) != 0) return error.Listen;
    entry.* = .{ .fd = fd, .slot = slot };
    self.count += 1;
}

pub fn retire(self: *Control, slot: usize) void {
    if (self.count == 0) return;
    for (&self.listeners) |*entry| {
        if (entry.fd < 0 or entry.slot != slot) continue;
        _ = linux.close(entry.fd);
        _ = linux.unlinkat(linux.AT.FDCWD, paths[slot].ptr, 0);
        entry.* = .{};
        self.count -= 1;
    }
    for (&self.clients) |*item| {
        const client = item.* orelse continue;
        if (client.slot == slot) destroy(item);
    }
}

fn destroy(item: *?*Client) void {
    _ = linux.close(item.*.?.fd);
    std.heap.page_allocator.destroy(item.*.?);
    item.* = null;
}

fn accept(self: *Control, entry: Listener, pool: anytype) !void {
    for (&self.clients, 0..) |*item, i| {
        if (item.* != null) continue;
        const fd = linux.accept4(entry.fd, null, null, flags);
        if (fd > std.math.maxInt(i32)) return;
        const client = std.heap.page_allocator.create(Client) catch {
            _ = linux.close(@intCast(fd));
            return;
        };
        client.* = .{ .slot = entry.slot, .fd = @intCast(fd), .id = @intCast(i) };
        item.* = client;
        if ((try client.exchange(pool, 'O', "")) == 0) destroy(item);
        return;
    }
}

// Let idle listeners sleep with the rest of the supervisor. When every
// channel is busy the backlog must not spin the poll loop.
pub fn watch(self: *Control, storage: []linux.pollfd) usize {
    if (self.count == 0) return 0;
    for (self.clients) |client| {
        if (client != null) continue;
        var used: usize = 0;
        for (self.listeners) |entry| {
            if (entry.fd < 0) continue;
            storage[used] = .{ .fd = entry.fd, .events = linux.POLL.IN, .revents = 0 };
            used += 1;
        }
        return used;
    }
    return 0;
}

pub fn step(self: *Control, pool: anytype, now: std.Io.Timestamp) !i32 {
    if (self.count == 0) return -1;
    for (self.listeners) |entry| {
        if (entry.fd >= 0) try self.accept(entry, pool);
    }
    const remaining = now.durationTo(self.next).toMilliseconds();
    if (remaining > 0) return @intCast(remaining);
    var delay: i32 = -1;
    for (&self.clients) |*item| {
        const client = item.* orelse continue;
        if (!try client.pump(pool)) {
            _ = try client.exchange(pool, 'X', "");
            destroy(item);
        } else delay = Channel.minimum(delay, if (client.progress) 0 else 10);
    }
    self.next = now.addDuration(.fromMilliseconds(@max(0, delay)));
    return delay;
}

const Client = struct {
    fd: i32,
    slot: u16,
    id: u8,
    eof: bool = false,
    progress: bool = false,
    request: [16384]u8 = @splat(0),
    response: [16384]u8 = @splat(0),
    pending: []const u8 = "",
    output: []const u8 = "",

    fn exchange(self: *Client, pool: anytype, op: u8, bytes: []const u8) !?usize {
        var packet: [16400]u8 = undefined;
        packet[0] = self.id;
        packet[1] = op;
        @memcpy(packet[2..][0..bytes.len], bytes);
        const n = 2 + bytes.len;
        const end = std.mem.alignForward(usize, n, 16);
        @memset(packet[n..end], 0);
        const blocks = Channel.blocks(pool.pages.?);
        for (0..end / 16) |i| blocks[i] = packet[i * 16 ..][0..16].*;
        asm volatile ("dmb sy" ::: .{ .memory = true });
        const result = try pool.transfer(self.slot, 'D', n) orelse return null;
        if (op == 'R') {
            if (result > self.response.len) return error.BadAck;
            asm volatile ("dmb sy" ::: .{ .memory = true });
            for (0..(result + 15) / 16) |i| self.response[i * 16 ..][0..16].* = blocks[i];
            self.output = self.response[0..result];
        }
        return result;
    }

    fn pump(self: *Client, pool: anytype) !bool {
        // A full close must also cancel long-lived event subscriptions.
        var poll = [1]linux.pollfd{.{ .fd = self.fd, .events = 0, .revents = 0 }};
        if (linux.poll(&poll, 1, 0) == 1 and poll[0].revents & linux.POLL.HUP != 0) return false;
        self.progress = false;
        if (!self.eof and self.pending.len == 0) {
            const n = linux.read(self.fd, &self.request, self.request.len);
            if (n == 0) {
                self.eof = true;
                _ = try self.exchange(pool, 'H', "");
            } else if (n <= self.request.len) {
                self.pending = self.request[0..n];
            } else if (linux.errno(n) != .AGAIN and linux.errno(n) != .INTR) return false;
        }
        if (self.pending.len != 0) {
            if (try self.exchange(pool, 'W', self.pending)) |n| {
                if (n == 0 or n > self.pending.len) return false;
                self.pending = self.pending[n..];
                self.progress = true;
            }
        }
        if (self.output.len == 0) {
            const n = try self.exchange(pool, 'R', "") orelse return true;
            if (n == 0) return false;
        }
        const sent = linux.sendto(self.fd, self.output.ptr, self.output.len, linux.MSG.NOSIGNAL, null, 0);
        if (sent > self.output.len) return linux.errno(sent) == .AGAIN or linux.errno(sent) == .INTR;
        self.output = self.output[sent..];
        self.progress = true;
        return sent != 0;
    }
};
