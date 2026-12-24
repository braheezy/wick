// RFC 7541 sections 4–6, appendices A and B. Never index outbound metadata.
// The decoder owns its dynamic table across streams. Decoded headers belong
// to one call and remain valid after eviction.
const std = @import("std");
const Str = []const u8;
const A = std.mem.Allocator;
const eq = std.mem.eql;
const Header = struct { name: Str, value: Str };
const Table = @This();
const names = [_]Str{ "", ":authority", ":method", ":method", ":path", ":path", ":scheme", ":scheme", ":status", ":status", ":status", ":status", ":status", ":status", ":status", "accept-charset", "accept-encoding", "accept-language", "accept-ranges", "accept", "access-control-allow-origin", "age", "allow", "authorization", "cache-control", "content-disposition", "content-encoding", "content-language", "content-length", "content-location", "content-range", "content-type", "cookie", "date", "etag", "expect", "expires", "from", "host", "if-match", "if-modified-since", "if-none-match", "if-range", "if-unmodified-since", "last-modified", "link", "location", "max-forwards", "proxy-authenticate", "proxy-authorization", "range", "referer", "refresh", "retry-after", "server", "set-cookie", "strict-transport-security", "transfer-encoding", "user-agent", "vary", "via", "www-authenticate" };
const values = [_]Str{ "", "", "GET", "POST", "/", "/index.html", "http", "https", "200", "204", "206", "304", "400", "404", "500", "", "gzip, deflate" };
const Node = struct { child: [2]u16 = .{ 0, 0 }, symbol: ?u8 = null };
const tree = blk: {
    @setEvalBranchQuota(100000);
    var nodes: [514]Node = @splat(.{});
    var n: u16 = 1;
    for (@import("huffman.zig").codes, 0..) |code, ch| {
        var p: u16 = 0;
        var bits = 31 - @clz(code);
        while (bits > 0) {
            bits -= 1;
            const bit = (code >> @intCast(bits)) & 1;
            if (nodes[p].child[bit] == 0) {
                nodes[p].child[bit] = n;
                n += 1;
            }
            p = nodes[p].child[bit];
        }
        nodes[p].symbol = ch;
    }
    break :blk nodes;
};
fn huffman(a: A, bytes: Str) !Str {
    const buf = try a.alloc(u8, bytes.len * 8 / 5);
    var n: usize = 0;
    var pos: u16 = 0;
    var padding: u8 = 0;
    var ones = true;
    for (bytes) |b| {
        for (0..8) |i| {
            const bit = (b >> @intCast(7 - i)) & 1;
            pos = tree[pos].child[bit];
            if (pos == 0) return error.InvalidHuffman;
            padding += 1;
            ones = ones and bit == 1;
            if (tree[pos].symbol) |ch| {
                buf[n] = ch;
                n += 1;
                pos = 0;
                padding = 0;
                ones = true;
            }
        }
    }
    if (padding > 7 or !ones) return error.InvalidPadding;
    return buf[0..n];
}
fn take(src: *Str) !u8 {
    if (src.len == 0) return error.TruncatedHeader;
    const b = src.*[0];
    src.* = src.*[1..];
    return b;
}
fn number(src: *Str, mask: u8) !usize {
    var n: usize = (try take(src)) & mask;
    if (n < mask) return n;
    for (0..5) |i| {
        const b = try take(src);
        n += @as(usize, b & 127) << @intCast(i * 7);
        if (b < 128) return n;
    }
    return error.InvalidLength;
}
fn string(a: A, src: *Str) !Str {
    if (src.len == 0) return error.TruncatedHeader;
    const compressed = src.*[0] & 128 != 0;
    const n = try number(src, 127);
    if (n > src.len) return error.TruncatedHeader;
    const bytes = src.*[0..n];
    src.* = src.*[n..];
    return if (compressed) huffman(a, bytes) else a.dupe(u8, bytes);
}
pub const Headers = struct {
    fields: std.ArrayList(Header) = .empty,
    pub fn get(h: Headers, name: Str) ?Str {
        for (h.fields.items) |pair| if (eq(u8, name, pair.name)) return pair.value;
        return null;
    }
};
entries: [128]Header = @splat(.{ .name = "", .value = "" }),
count: usize = 0,
size: usize = 0,
limit: usize = 4096,
fn lookup(t: *Table, a: A, index: usize) !Header {
    if (index == 0 or index >= names.len + t.count) return error.InvalidHeaderIndex;
    if (index < names.len) return .{ .name = names[index], .value = if (index < values.len) values[index] else "" };
    const h = t.entries[index - names.len];
    return .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
}
fn evict(t: *Table, reserve: usize) void {
    while (t.count > 0 and t.size + reserve > t.limit) {
        t.count -= 1;
        const h = t.entries[t.count];
        t.size -= 32 + h.name.len + h.value.len;
        std.heap.page_allocator.free(h.name.ptr[0 .. h.name.len + h.value.len]);
    }
}
pub fn deinit(t: *Table) void {
    t.evict(4097);
}
fn insert(t: *Table, h: Header) !void {
    const size = 32 + h.name.len + h.value.len;
    t.evict(size);
    if (size > t.limit) return;
    const buf = try std.mem.concat(std.heap.page_allocator, u8, &.{ h.name, h.value });
    std.mem.copyBackwards(Header, t.entries[1..][0..t.count], t.entries[0..t.count]);
    t.entries[0] = .{ .name = buf[0..h.name.len], .value = buf[h.name.len..] };
    t.count += 1;
    t.size += size;
}
pub fn decode(t: *Table, a: A, block: Str) !Headers {
    var src = block;
    var result = Headers{};
    var total: usize = 0;
    while (src.len != 0) {
        const b = src[0];
        var h: Header = .{ .name = "", .value = "" };
        if (b >= 128) {
            h = try t.lookup(a, try number(&src, 127));
        } else if (b >= 32 and b < 64) {
            t.limit = try number(&src, 31);
            if (t.limit > 4096) return error.InvalidTableSize;
            t.evict(0);
            continue;
        } else {
            const idx = try number(&src, if (b >= 64) 63 else 15);
            h.name = if (idx == 0) try string(a, &src) else (try t.lookup(a, idx)).name;
            h.value = try string(a, &src);
            if (b >= 64) try t.insert(h);
        }
        total += 32 + h.name.len + h.value.len;
        if (total > 131072 or h.name.len == 0) return error.InvalidHeaders;
        try result.fields.append(a, h);
    }
    return result;
}
pub const Encode = struct {
    a: A,
    bytes: std.ArrayList(u8) = .empty,
    fn literal(e: *Encode, s: Str) !void {
        if (s.len < 127) {
            try e.bytes.append(e.a, @intCast(s.len));
        } else {
            try e.bytes.append(e.a, 127);
            var n = s.len - 127;
            while (n >= 128) : (n >>= 7) try e.bytes.append(e.a, @as(u8, @truncate(n)) | 128);
            try e.bytes.append(e.a, @intCast(n));
        }
        try e.bytes.appendSlice(e.a, s);
    }
    pub fn add(e: *Encode, name: Str, value: Str) !void {
        try e.bytes.append(e.a, 0);
        try e.literal(name);
        try e.literal(value);
    }
};
test "RFC 7541 C.4.1 and dynamic table reference" {
    var t = Table{};
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try t.decode(a, "\x82\x86\x84\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff");
    try std.testing.expectEqualStrings("www.example.com", h.get(":authority").?);
    try std.testing.expectEqualStrings("www.example.com", (try t.decode(a, "\xbe")).get(":authority").?);
    try std.testing.expectError(error.InvalidHeaderIndex, t.decode(a, "\xbf"));
}
