// Protocol Buffers encoding guide, wire types 0, 1, 2 and 5. The generated
// field keys include wire types, so a mismatched value cannot alias a field.
const std = @import("std");
const Str = []const u8;
const A = std.mem.Allocator;
pub const tags = @import("buildkit");
pub const Encode = struct {
    a: A,
    buf: std.ArrayList(u8) = .empty,
    pub fn data(e: Encode) Str {
        return e.buf.items;
    }
    fn integer(e: *Encode, n: u64) !void {
        var x = n;
        while (x >= 128) : (x >>= 7) try e.buf.append(e.a, @as(u8, @truncate(x)) | 128);
        try e.buf.append(e.a, @intCast(x));
    }
    pub fn num(e: *Encode, tag: u32, n: u64) !void {
        std.debug.assert(tag & 7 == 0);
        try e.integer(tag);
        try e.integer(n);
    }
    pub fn put(e: *Encode, tag: u32, s: Str) !void {
        std.debug.assert(tag & 7 == 2);
        try e.integer(tag);
        try e.integer(s.len);
        try e.buf.appendSlice(e.a, s);
    }
    pub fn pair(e: *Encode, tag: u32, key: Str, value: Str) !void {
        var m = Encode{ .a = e.a };
        defer m.buf.deinit(e.a);
        try m.put(10, key);
        try m.put(18, value);
        try e.put(tag, m.data());
    }
};
pub const Field = struct { tag: u32, n: u64 = 0, data: Str = "" };
pub const Decode = struct {
    rest: Str,
    fn take(d: *Decode, n: u64) !Str {
        if (n > d.rest.len) return error.TruncatedProtobuf;
        const s = d.rest[0..n];
        d.rest = d.rest[n..];
        return s;
    }
    fn integer(d: *Decode) !u64 {
        var v: u64 = 0;
        for (0..10) |i| {
            const x = (try d.take(1))[0];
            if (i == 9 and x > 1) return error.InvalidVarint;
            v |= @as(u64, x & 127) << @intCast(i * 7);
            if (x & 128 == 0) return v;
        }
        return error.InvalidVarint;
    }
    pub fn next(d: *Decode) !?Field {
        if (d.rest.len == 0) return null;
        const raw = try d.integer();
        if (raw < 8 or raw > std.math.maxInt(u32)) return error.InvalidTag;
        var f = Field{ .tag = @intCast(raw) };
        switch (f.tag & 7) {
            0 => f.n = try d.integer(),
            1 => _ = try d.take(8),
            2 => f.data = try d.take(try d.integer()),
            5 => _ = try d.take(4),
            else => return error.InvalidWireType,
        }
        return f;
    }
};
pub fn field(s: Str, tag: u32) !Field {
    var d = Decode{ .rest = s };
    while (try d.next()) |f| if (f.tag == tag) return f;
    return .{ .tag = 0 };
}
pub fn get(s: Str, tag: u32) !Str {
    return (try field(s, tag)).data;
}
pub fn num(s: Str, tag: u32) !u64 {
    return (try field(s, tag)).n;
}

test "pinned BuildKit solve and fsutil packet wire fixtures" {
    var m = Encode{ .a = std.testing.allocator };
    defer m.buf.deinit(m.a);
    try m.put(tags.SolveRequest.Ref, "a");
    try m.put(tags.SolveRequest.Session, "s");
    try m.put(tags.SolveRequest.Frontend, "abc");
    try std.testing.expectEqualStrings("\x0a\x01a\x2a\x01s\x32\x03abc", m.data());
    try std.testing.expectEqual(300, try num("\x18\xac\x02", tags.Packet.ID));
    try std.testing.expectError(error.TruncatedProtobuf, get("\x0a\x05ab", 10));
    try std.testing.expectError(error.InvalidVarint, num("\x08" ++ "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff", 8));
}
