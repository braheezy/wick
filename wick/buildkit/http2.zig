// RFC 9113 sections 3.4, 4, 5.2 and 6. gRPC PROTOCOL-HTTP2.md.
// Both the control connection and the reversed session use this codec.
// The owner drains output before reading more. Buffers never outlive the call.
const std = @import("std");
const a = std.heap.page_allocator;
const Str = []const u8;
pub const Hpack = @import("hpack.zig");
const List = std.ArrayList(u8);
pub const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
const max_frame = 16384;
const max_message = 4 << 20;
const window = 4 << 20;
const Connection = @This();
pub const Frame = struct { kind: u8, flags: u8, id: u32, data: Str };
input: List = .empty,
output: List = .empty,
block: List = .empty,
continuation: u32 = 0,
flags: u8 = 0,
table: Hpack = .{},
credit: i64 = 65535,
initial: i64 = 65535,
consumed: u32 = 0,

pub fn deinit(c: *Connection) void {
    c.input.deinit(a);
    c.output.deinit(a);
    c.block.deinit(a);
    c.table.deinit();
}
pub fn start(c: *Connection, client: bool) !void {
    if (client) try c.output.appendSlice(a, preface);
    try c.frame(4, 0, 0, "\x00\x04\x00\x40\x00\x00\x00\x03\x00\x00\x00\x20");
    try c.update(0, window - 65535);
}
pub fn frame(c: *Connection, kind: u8, flags: u8, id: u32, data: Str) !void {
    if (data.len > max_frame or c.output.items.len > 8 << 20) return error.ExcessiveFrame;
    var head: [9]u8 = undefined;
    std.mem.writeInt(u24, head[0..3], @intCast(data.len), .big);
    head[3] = kind;
    head[4] = flags;
    std.mem.writeInt(u32, head[5..9], id, .big);
    try c.output.appendSlice(a, &head);
    try c.output.appendSlice(a, data);
}
fn update(c: *Connection, id: u32, n: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, n, .big);
    try c.frame(8, 0, id, &bytes);
}
pub fn feed(c: *Connection, data: Str) !void {
    if (data.len > max_message or c.input.items.len + data.len > max_message + max_frame + 9) return error.ExcessiveFrame;
    try c.input.appendSlice(a, data);
}
pub fn discard(buf: *List, n: usize) void {
    std.mem.copyForwards(u8, buf.items[0 .. buf.items.len - n], buf.items[n..]);
    buf.items.len -= n;
}
pub fn next(c: *Connection) !?Frame {
    const s = c.input.items;
    if (s.len < 9) return null;
    const n = std.mem.readInt(u24, s[0..3], .big);
    if (n > max_frame) return error.ExcessiveFrame;
    if (n + 9 > s.len) return null;
    return .{ .kind = s[3], .flags = s[4], .id = std.mem.readInt(u32, s[5..9], .big) & 0x7fffffff, .data = s[9..][0..n] };
}
pub fn finish(c: *Connection, f: Frame) void {
    discard(&c.input, f.data.len + 9);
}
pub fn handle(c: *Connection, f: Frame, streams: anytype) !?Frame {
    if (c.continuation != 0 and (f.kind != 9 or f.id != c.continuation)) return error.BadContinuation;
    switch (f.kind) {
        0 => {
            if (f.id == 0 or f.flags & 8 != 0) return error.InvalidData;
            const n: u32 = @intCast(f.data.len);
            c.consumed += n;
            if (c.consumed >= 32768) {
                try c.update(0, c.consumed);
                c.consumed = 0;
            }
            return f;
        },
        1, 9 => {
            if (f.id == 0 or f.flags & 8 != 0 or (f.kind == 9 and c.continuation == 0)) return error.InvalidHeaders;
            if (f.kind == 1) {
                c.flags = f.flags;
                c.block.clearRetainingCapacity();
            }
            const skip: usize = if (f.kind == 1 and f.flags & 32 != 0) 5 else 0;
            if (skip > f.data.len or c.block.items.len + f.data.len > 65536) return error.InvalidHeaders;
            try c.block.appendSlice(a, f.data[skip..]);
            c.continuation = if (f.flags & 4 == 0) f.id else 0;
            if (c.continuation == 0) return .{ .kind = 1, .id = f.id, .flags = c.flags, .data = c.block.items };
        },
        3 => return f,
        4 => {
            if (f.id != 0 or f.data.len % 6 != 0) return error.InvalidSettings;
            if (f.flags & 1 != 0) return null;
            var i: usize = 0;
            while (i < f.data.len) : (i += 6) {
                if (std.mem.readInt(u16, f.data[i..][0..2], .big) != 4) continue;
                const n = std.mem.readInt(u32, f.data[i + 2 ..][0..4], .big);
                if (n > 0x7fffffff) return error.InvalidWindow;
                for (streams) |*s| s.rpc.credit += @as(i64, n) - c.initial;
                c.initial = n;
            }
            try c.frame(4, 1, 0, "");
        },
        6 => {
            if (f.data.len != 8 or f.id != 0) return error.InvalidPing;
            if (f.flags & 1 == 0) try c.frame(6, 1, 0, f.data);
        },
        7 => return error.BuildKitDisconnected,
        8 => {
            if (f.data.len != 4) return error.InvalidWindow;
            const n = std.mem.readInt(u32, f.data[0..4], .big) & 0x7fffffff;
            if (n == 0) return error.InvalidWindow;
            if (f.id == 0) {
                try increase(&c.credit, n);
            } else for (streams) |*s| {
                if (s.rpc.id == f.id) try increase(&s.rpc.credit, n);
            }
        },
        else => {},
    }
    return null;
}
fn increase(credit: *i64, n: u32) !void {
    credit.* += n;
    if (credit.* > 0x7fffffff) return error.InvalidWindow;
}
pub const Rpc = struct {
    id: u32 = 0,
    credit: i64 = 65535,
    consumed: u32 = 0,
    rx: List = .empty,
    tx: List = .empty,
    end: bool = false,
    pub fn deinit(r: *Rpc) void {
        r.rx.deinit(a);
        r.tx.deinit(a);
    }
    pub fn receive(r: *Rpc, c: *Connection, data: Str) !void {
        r.consumed += @intCast(data.len);
        if (r.consumed >= 32768) {
            try c.update(r.id, r.consumed);
            r.consumed = 0;
        }
        if (r.rx.items.len + data.len > max_message + max_frame + 5) return error.ExcessiveMessage;
        try r.rx.appendSlice(a, data);
    }
    pub fn message(r: *Rpc) !?Str {
        const s = r.rx.items;
        if (s.len < 5) return null;
        if (s[0] != 0) return error.GrpcCompression;
        const n = std.mem.readInt(u32, s[1..5], .big);
        if (n > max_message) return error.ExcessiveMessage;
        if (s.len < n + 5) return null;
        return s[5..][0..n];
    }
    pub fn send(r: *Rpc, data: Str) !void {
        if (data.len > max_message or r.tx.items.len > 8 << 20) return error.ExcessiveMessage;
        var head: [5]u8 = undefined;
        head[0] = 0;
        std.mem.writeInt(u32, head[1..5], @intCast(data.len), .big);
        try r.tx.appendSlice(a, &head);
        try r.tx.appendSlice(a, data);
    }
    pub fn flush(r: *Rpc, c: *Connection) !void {
        var pos: usize = 0;
        while (pos < r.tx.items.len and c.credit > 0 and r.credit > 0) {
            const n: usize = @intCast(@min(r.tx.items.len - pos, max_frame, c.credit, r.credit));
            try c.frame(0, if (r.end and pos + n == r.tx.items.len) 1 else 0, r.id, r.tx.items[pos..][0..n]);
            c.credit -= @intCast(n);
            r.credit -= @intCast(n);
            pos += n;
        }
        if (pos != 0) discard(&r.tx, pos);
    }
};
test "fragmented gRPC prefix, coalesced payloads, oversized and partial frames" {
    var c = Connection{};
    defer c.deinit();
    var r = Rpc{ .id = 1 };
    defer r.deinit();
    try r.receive(&c, "\x00\x00\x00");
    try std.testing.expect(try r.message() == null);
    try r.receive(&c, "\x00\x01a\x00\x00\x00\x00\x00");
    try std.testing.expectEqualStrings("a", (try r.message()).?);
    discard(&r.rx, 6);
    try std.testing.expectEqual(0, (try r.message()).?.len);
    try c.feed("\xff\xff\xff");
    try std.testing.expect(try c.next() == null);
    try c.feed("\x00\x00\x00\x00\x00\x01");
    try std.testing.expectError(error.ExcessiveFrame, c.next());
}

test "flow control pauses a split unary message until both windows reopen" {
    var conn = Connection{ .credit = 4 };
    defer conn.deinit();
    var streams = [_]struct { rpc: Rpc }{.{ .rpc = .{ .id = 1, .end = true, .credit = 3 } }};
    const r = &streams[0].rpc;
    defer r.deinit();
    try r.send("abc");
    try r.flush(&conn);
    try std.testing.expectEqual(5, r.tx.items.len);
    try std.testing.expectEqual(0, conn.output.items[4]);
    _ = try conn.handle(.{ .kind = 8, .id = 1, .flags = 0, .data = "\x00\x00\x00\x05" }, &streams);
    try r.flush(&conn);
    try std.testing.expectEqual(4, r.tx.items.len);
    _ = try conn.handle(.{ .kind = 8, .id = 0, .flags = 0, .data = "\x00\x00\x00\x04" }, &streams);
    conn.output.clearRetainingCapacity();
    try r.flush(&conn);
    try std.testing.expectEqual(0, r.tx.items.len);
    try std.testing.expectEqual(1, conn.output.items[4]);
    try std.testing.expectEqualStrings("\x03abc", conn.output.items[9..]);
    try std.testing.expectError(error.InvalidWindow, conn.handle(.{ .kind = 8, .id = 0, .flags = 0, .data = "\x00\x00\x00\x00" }, &streams));
}

test "continuation blocks cannot switch streams" {
    var conn = Connection{};
    defer conn.deinit();
    var streams = [_]struct { rpc: Rpc }{};
    try std.testing.expect(try conn.handle(.{ .kind = 1, .id = 3, .flags = 1, .data = "abc" }, &streams) == null);
    try std.testing.expectError(error.BadContinuation, conn.handle(.{ .kind = 9, .id = 1, .flags = 4, .data = "def" }, &streams));
    const completed = (try conn.handle(.{ .kind = 9, .id = 3, .flags = 4, .data = "def" }, &streams)).?;
    try std.testing.expectEqualStrings("abcdef", completed.data);
    try std.testing.expectEqual(1, completed.flags);
}
