// containerd/api v1.10.0 services/content/v1/content.proto and BuildKit
// v0.26.2 session/content. Never use the remote ref as a host path.
const std = @import("std");
const u = @import("../runtime/util.zig");
const p = @import("proto.zig");
const t = p.tags;
const Rpc = @import("http2.zig").Rpc;
const Str = u.Str;
const Content = @This();
io: std.Io,
dir: std.Io.Dir,
file: ?std.Io.File = null,
writing: ?std.Io.File.Atomic = null,
hasher: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
expected: Str = "",
offset: u64 = 0,
size: u64 = 0,

pub fn init(io: std.Io, path: Str, writing: bool) !Content {
    const root = if (writing) try u.cwd.createDirPathOpen(io, path, .{}) else try u.cwd.openDir(io, path, .{});
    defer root.close(io);
    const blobs = try subdir(io, root, "blobs", writing);
    defer blobs.close(io);
    return .{ .io = io, .dir = try subdir(io, blobs, "sha256", writing) };
}
fn subdir(io: std.Io, dir: std.Io.Dir, path: Str, writing: bool) !std.Io.Dir {
    if (writing) dir.createDir(io, path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return dir.openDir(io, path, .{ .follow_symlinks = false });
}
pub fn deinit(s: *Content) void {
    if (s.file) |f| f.close(s.io);
    if (s.writing) |*w| w.deinit(s.io);
    s.dir.close(s.io);
}
fn leaf(digest: Str) !Str {
    const name = std.mem.cutPrefix(u8, digest, "sha256:") orelse return error.InvalidDigest;
    if (name.len != 64) return error.InvalidDigest;
    for (name) |ch| if (!std.ascii.isHex(ch)) return error.InvalidDigest;
    return name;
}
pub fn open(s: *Content, r: *Rpc, a: u.A, data: Str, info: bool) !bool {
    if (s.file != null) return error.DuplicateRequest;
    const digest = try p.get(data, if (info) t.InfoRequest.digest else t.ReadContentRequest.digest);
    s.file = try s.dir.openFile(s.io, try leaf(digest), .{ .follow_symlinks = false, .allow_directory = false });
    const st = try s.file.?.stat(s.io);
    if (st.kind != .file) return error.InvalidBlob;
    s.size = st.size;
    if (info) {
        var body = p.Encode{ .a = a };
        try body.put(t.Info.digest, digest);
        try body.num(t.Info.size, st.size);
        var msg = p.Encode{ .a = a };
        try msg.put(t.InfoResponse.info, body.data());
        try r.send(msg.data());
        return true;
    }
    s.offset = try p.num(data, t.ReadContentRequest.offset);
    if (s.offset > s.size) return error.InvalidOffset;
    const limit = try p.num(data, t.ReadContentRequest.size);
    if (limit != 0) s.size = @min(s.size, s.offset +| limit);
    return false;
}
pub fn produce(s: *Content, r: *Rpc, a: u.A) !bool {
    if (s.offset == s.size) return true;
    var buf: [32768]u8 = undefined;
    const n = try s.file.?.readPositional(s.io, &.{buf[0..@min(buf.len, s.size - s.offset)]}, s.offset);
    if (n == 0) return error.TruncatedBlob;
    var m = p.Encode{ .a = a };
    try m.num(t.ReadContentResponse.offset, s.offset);
    try m.put(t.ReadContentResponse.data, buf[0..n]);
    try r.send(m.data());
    s.offset += n;
    return s.offset == s.size;
}
pub fn write(s: *Content, r: *Rpc, a: u.A, owner: u.A, data: Str) !bool {
    const action = try p.num(data, t.WriteContentRequest.action);
    const expected = try p.get(data, t.WriteContentRequest.expected);
    if (expected.len != 0) {
        _ = try leaf(expected);
        if (s.expected.len == 0) s.expected = try owner.dupe(u8, expected);
        if (!u.eq(u8, s.expected, expected)) return error.ChangedDigest;
    }
    if (s.writing == null) {
        if (s.expected.len == 0) return error.MissingBlobDigest;
        s.writing = try s.dir.createFileAtomic(s.io, try leaf(s.expected), .{ .replace = true });
    }
    const bytes = try p.get(data, t.WriteContentRequest.data);
    if (action > t.WriteAction.COMMIT or (action != t.WriteAction.STAT and try p.num(data, t.WriteContentRequest.offset) != s.offset)) return error.InvalidContentWrite;
    if (bytes.len != 0) {
        try s.writing.?.file.writeStreamingAll(s.io, bytes);
        s.hasher.update(bytes);
        s.offset += bytes.len;
    }
    var response = p.Encode{ .a = a };
    try response.num(t.WriteContentResponse.action, action);
    try response.num(t.WriteContentResponse.offset, s.offset);
    if (action == t.WriteAction.COMMIT) {
        var digest: [32]u8 = undefined;
        s.hasher.final(&digest);
        if (!u.eq(u8, &std.fmt.bytesToHex(digest, .lower), try leaf(s.expected))) return error.InvalidBlobDigest;
        try s.writing.?.replace(s.io);
        try response.put(t.WriteContentResponse.digest, s.expected);
    }
    try r.send(response.data());
    return action == t.WriteAction.COMMIT;
}
test "blob IDs cannot select paths" {
    try std.testing.expectError(error.InvalidDigest, leaf("sha256:../bad"));
}
