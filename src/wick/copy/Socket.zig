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
    if (self.tx.verb == 'G' or self.tx.verb == 'E') return self.tx.download(&socket);
    if (self.tx.bytes[0] == 'S') return self.stage(&socket);
    const archive = try socket.upload(self.tx.bytes[self.tx.size..], self.length);
    self.tx.size += archive.len;
}

extern "c" fn mkstemp(path: [*:0]u8) c_int;

// Complete the socket upload off the pool loop. Only a validated stream
// may start a guest transaction. Transaction.clear closes the unlinked fd.
fn stage(self: *Self, socket: *Transfer) !void {
    const wire = @import("wire.zig");
    var path = "/private/tmp/wick-watch.XXXXXX".*;
    const fd = mkstemp(&path);
    if (fd < 0) return error.CreateTemporaryFile;
    const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(socket.io);
    if (std.c.unlink(&path) != 0) return error.Unlink;
    var buffer: [32768]u8 = undefined;
    var writer = file.writerStreaming(socket.io, &buffer);
    try writer.interface.writeAll(self.tx.bytes[0..self.tx.size]);
    const n = try socket.receive(&writer.interface, self.length, wire.watch_max + wire.watch_header);
    try writer.interface.flush();
    var header: [wire.watch_header]u8 = undefined;
    if (try file.readPositionalAll(socket.io, &header, self.tx.size) != header.len) return error.ShortArchive;
    try wire.validateWatch(&header, n);
    self.tx.size += n;
    self.tx.spool = .{ .io = socket.io, .file = file };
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
    if (self.tx.verb == 'G' or self.tx.verb == 'E') return;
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

test "watch chunked upload validates length before crossing pool frames" {
    const t = std.testing;
    const capacity = @import("../transport/stream_wire.zig").capacity;
    const path = "Sfile\x00";
    const prefix = "14\r\n";
    const delimiter = "\r\n20000\r\n";
    const footer = "\r\n0\r\n\r\n";
    const start = prefix.len + @import("wire.zig").watch_header + delimiter.len;
    const body = try t.allocator.alloc(u8, start + capacity + footer.len);
    defer t.allocator.free(body);
    @memset(body, 0);
    @memcpy(body[0..prefix.len], prefix);
    @memcpy(body[start - delimiter.len .. start], delimiter);
    @memset(body[start..][0..capacity], 42);
    @memcpy(body[start + capacity ..], footer);
    var socket = Self{};
    socket.tx.bytes = try @import("../images/pages.zig").allocPages(path.len);
    defer socket.tx.clear();
    @memcpy(socket.tx.bytes, path);
    socket.tx.size = path.len;
    var transfer = Transfer{ .fd = -1, .io = t.io, .deadline = 0, .pending = body };
    try t.expectError(error.BadWatchStream, socket.stage(&transfer));
    try t.expect(socket.tx.spool == null);
    std.mem.writeInt(u64, body[prefix.len..][0..8], capacity, .little);
    transfer.pending = body;
    try socket.stage(&transfer);
    var frame = @import("../engine/Attach.zig").Transfer{ .frame = .{ .kind = 'C', .size = 0 } };
    try t.expectEqual(capacity, (try socket.tx.exchange(&frame)).?);
    try t.expectEqualStrings(path, frame.packet[8..][0..path.len]);
    const last = (try socket.tx.exchange(&frame)).?;
    try t.expectEqual(path.len + 20, last);
    try t.expect(std.mem.allEqual(u8, frame.packet[8..][0..last], 42));
}
