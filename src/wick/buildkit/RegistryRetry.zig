// BuildKit v0.26.2 control.proto: StatusResponse.Vertex and Solve trailers.
// Only retry registry reads during Dockerfile metadata resolution. Never
// use arbitrary build log lines to decide whether to repeat a solve.
const std = @import("std");
const Str = []const u8;
const State = @This();

metadata_only: bool = true,
status: ?u16 = null,

pub fn limit(value: ?Str) !u8 {
    const raw = value orelse return 2;
    if (raw.len != 1 or raw[0] < '0' or raw[0] > '5') return error.InvalidBuildRetries;
    return raw[0] - '0';
}

pub fn vertex(self: *State, name: Str, failure: Str) void {
    if (!std.mem.startsWith(u8, name, "[internal] load ") and
        !std.mem.startsWith(u8, name, "[auth] ") and
        !std.mem.startsWith(u8, name, "resolve image config for ")) self.metadata_only = false;
    if (registryStatus(failure)) |code| self.status = code;
}

pub fn transientStatus(self: State, message: Str) ?u16 {
    if (!self.metadata_only) return null;
    return registryStatus(message) orelse self.status;
}

fn registryStatus(message: Str) ?u16 {
    const prefix = "unexpected status from ";
    const at = std.mem.find(u8, message, prefix) orelse return null;
    const request = message[at + prefix.len ..];
    const url = std.mem.cutPrefix(u8, request, "HEAD request to ") orelse
        std.mem.cutPrefix(u8, request, "GET request to ") orelse return null;
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return null;
    const end = std.mem.find(u8, url, ": ") orelse return null;
    const path = url[0..end];
    if (std.mem.findAny(u8, path, " \r\n\t") != null) return null;
    if (std.mem.find(u8, path, "/v2/") == null or std.mem.find(u8, path, "/manifests/") == null) return null;
    // RFC 9110 section 15.6. Retry server and gateway failures only.
    const text = url[end + 2 ..];
    if (text.len < 3 or (text.len > 3 and text[3] != ' ')) return null;
    const code = std.fmt.parseInt(u16, text[0..3], 10) catch return null;
    return switch (code) {
        500, 502, 503, 504 => code,
        else => null,
    };
}

test "registry retry budget is bounded and can be disabled" {
    const t = std.testing;
    try t.expectEqual(2, try limit(null));
    try t.expectEqual(0, try limit("0"));
    try t.expectEqual(5, try limit("5"));
    for ([_]Str{ "", "-1", "6", "1_0", "a" }) |value|
        try t.expectError(error.InvalidBuildRetries, limit(value));
}

test "only transient registry metadata reads qualify before execution" {
    const t = std.testing;
    const head = "unexpected status from HEAD request to https://registry-1.docker.io/v2/library/node/manifests/lts-slim: ";
    const failure = head ++ "502 Bad Gateway";
    var state = State{};
    try t.expectEqual(@as(?u16, 502), state.transientStatus("failed to solve: " ++ failure));
    for ([_]Str{ "401", "403", "404", "429", "501", "5020" }) |code| {
        var buf: [160]u8 = undefined;
        try t.expect(state.transientStatus(try std.fmt.bufPrint(&buf, head ++ "{s}", .{code})) == null);
    }
    try t.expect(state.transientStatus("unexpected status from GET request to https://example.org/file: 502") == null);
    state.vertex("[internal] load metadata for docker.io/library/node:lts-slim", failure);
    try t.expectEqual(@as(?u16, 502), state.transientStatus(""));
    state.vertex("[1/2] RUN echo hello", "");
    try t.expect(state.transientStatus(failure) == null);
}
