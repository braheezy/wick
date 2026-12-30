// Docker Engine v1.52 ImageCreate. Wick sends newline-delimited layer
// messages and a final digest, or an error even after the HTTP 200.
const std = @import("std");
const report = @import("report.zig");
const Str = []const u8;
const Decoder = @This();
const Transfer = @import("transfer.zig");

// Container creation reports implicit transfer progress to stderr.
pub threadlocal var stderr_progress: bool = false;
const Message = struct {
    status: Str = "",
    wickTransfer: ?Transfer = null,
    id: Str = "",
    @"error": ?Str = null,
    progressDetail: ?struct { current: u64, total: u64 } = null,
};
image: Str,
line: [2048]u8 = @splat(0),
used: usize = 0,
digest: bool = false,
start_ms: ?u64 = null,

pub fn feed(self: *Decoder, bytes: Str) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        if (n > self.line.len - self.used) return error.PullMessageTooLarge;
        @memcpy(self.line[self.used..][0..n], rest[0..n]);
        self.used += n;
        if (n == rest.len) return;
        try self.consume();
        rest = rest[n + 1 ..];
    }
}
pub fn finish(self: *Decoder) !void {
    if (self.used > 0) try self.consume();
    if (!self.digest) return error.TruncatedResponse;
}
fn consume(self: *Decoder) !void {
    var buf: [8192]u8 = @splat(0);
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    const m = try std.json.parseFromSliceLeaky(Message, fixed.allocator(), self.line[0..self.used], .{ .ignore_unknown_fields = true });
    self.used = 0;
    if (m.@"error" != null) return error.PullFailed;
    if (self.digest) return error.InvalidPullMessage;
    if (std.mem.cutPrefix(u8, m.status, "Digest: sha256:")) |hex| {
        if (hex.len != 64) return error.InvalidPullMessage;
        for (hex) |ch| if (!std.ascii.isHex(ch)) return error.InvalidPullMessage;
        self.digest = true;
        if (stderr_progress) try statusLine("", m.status);
        return;
    }
    if (m.status.len == 0 or m.id.len != 12) return error.InvalidPullMessage;
    for (m.id) |ch| if (!std.ascii.isHex(ch)) return error.InvalidPullMessage;
    const detail = m.progressDetail;
    if (detail) |d| if (d.current > d.total) return error.InvalidPullMessage;
    var estimate: ?Transfer.Estimate = null;
    if (m.wickTransfer) |sample| {
        try sample.validate();
        const ms = report.now();
        if (self.start_ms == null and sample.total > 0 and !std.mem.eql(u8, m.status, "Already exists")) self.start_ms = ms;
        estimate = sample.estimate(ms -| (self.start_ms orelse ms));
    }
    if (stderr_progress) try statusLine(m.id, m.status);
    report.emit(.{ .transfer = m.wickTransfer, .estimate = estimate, .action = "layer", .phase = .progress, .name = self.image, .detail = m.status, .layer = m.id, .current = if (detail) |d| d.current else 0, .total = if (detail) |d| d.total else 0 });
}

fn statusLine(id: Str, status: Str) !void {
    var storage: [2048]u8 = @splat(0);
    const bytes = if (id.len == 0)
        try std.fmt.bufPrint(&storage, "{s}\n", .{status})
    else
        try std.fmt.bufPrint(&storage, "{s}: {s}\n", .{ id, status });
    try report.diagnostic(2, bytes);
}

test "fragmented pull messages require a final digest and propagate late failures" {
    const t = std.testing;
    var d = Decoder{ .image = "db" };
    const msg = "{\"status\":\"Downloading\",\"id\":\"abcdefabcdef\",\"progressDetail\":{\"current\":5,\"total\":9}}\n";
    for (msg) |ch| try d.feed(&.{ch});
    try t.expectError(error.TruncatedResponse, d.finish());
    try t.expectError(error.PullFailed, d.feed("{\"error\":\"broken\"}\n"));
    try d.feed(msg ++ "{\"status\":\"Digest: sha256:" ++ @as([64]u8, @splat('a')) ++ "\"}\n");
    try d.finish();
    try t.expectError(error.PullMessageTooLarge, d.feed(&@as([2049]u8, @splat('x'))));
}
