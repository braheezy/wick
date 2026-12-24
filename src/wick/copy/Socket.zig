// One outstanding socket operation for the pool. The loop owns the slot
// and descriptor, the worker borrows only the bytes until join.
const std = @import("std");
const Server = @import("../server.zig");
const c = @import("c");
const Self = @This();
const Transaction = @import("Transaction.zig");
const Transfer = @import("../images/archive.zig").Transfer;

fd: i32 = -1,
signal: [2]i32 = .{ -1, -1 },
thread: ?std.Thread = null,
armed: bool = false,
slot: u16 = 0,
id: [64]u8 = undefined,
tx: Transaction = .{},
length: ?usize = null,
prefix: [32768]u8 = undefined,
count: usize = 0,
result: anyerror!void = {},

pub fn begin(self: *Self, slot: *Server, fd: i32, tx: *Transaction, req: ?Server.Request) !void {
    std.debug.assert(self.thread == null);
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &self.signal) != 0) return error.SocketPairFailed;
    errdefer for (self.signal) |s| Server.close(s);
    if (req) |r| {
        if (r.body.len > self.prefix.len) return error.RequestTooLarge;
        self.count = r.body.len;
        @memcpy(self.prefix[0..r.body.len], r.body);
        self.length = r.length;
    }
    self.slot = slot.index;
    self.id = slot.identity;
    self.fd = fd;
    self.tx = tx.*;
    errdefer {
        self.fd = -1;
        self.tx = .{};
    }
    self.thread = try std.Thread.spawn(.{}, run, .{ self, slot.image_store.?.io });
    tx.* = .{};
}

fn run(self: *Self, io: std.Io) void {
    defer Server.close(self.signal[1]);
    self.result = self.exchange(io);
}

fn exchange(self: *Self, io: std.Io) !void {
    var socket = Transfer{ .fd = self.fd, .io = io, .deadline = std.Io.Clock.awake.now(io).nanoseconds + 15 * std.time.ns_per_s, .pending = self.prefix[0..self.count] };
    if (self.tx.verb == 'G') return self.tx.download(&socket);
    const archive = try socket.upload(self.tx.bytes[self.tx.size..], self.length);
    self.tx.size += archive.len;
}

pub fn finish(self: *Self, server: ?*Server) void {
    const worker = self.thread orelse return;
    if (server == null) _ = c.shutdown(self.fd, c.SHUT_RDWR);
    worker.join();
    Server.close(self.signal[0]);
    self.thread = null;
    self.armed = false;
    defer {
        self.tx.clear();
        Server.close(self.fd);
        self.fd = -1;
    }
    const primary = server orelse return;
    if (self.tx.verb == 'G') return;
    self.result catch {
        Server.respond(self.fd, "400 Bad Request", "{\"message\":\"invalid or oversized archive\"}") catch {};
        return;
    };
    const target = primary.pool.?.all()[self.slot];
    if (primary.volume_store.op != .idle or !std.mem.eql(u8, &self.id, &target.identity) or (target.state != .running and !target.root_saved)) {
        Server.respond(self.fd, "409 Conflict", "{\"message\":\"copy destination changed or busy\"}") catch {};
        return;
    }
    primary.volume_store.copy = self.tx;
    self.tx = .{};
    primary.volume_store.fd = self.fd;
    self.fd = -1;
    primary.volume_store.slot_index = self.slot;
    primary.volume_store.op = .archive;
}
