// Command-scoped allocations belong to the caller's arena.
const std = @import("std");
const c = @import("c");
pub const Str = []const u8;
pub const A = std.mem.Allocator;
pub const V = std.json.Value;
pub const fmt = std.fmt.allocPrint;
pub const eq = std.mem.eql;
pub const cwd = std.Io.Dir.cwd();
pub const Args = struct {
    list: []const Str,
    pub fn next(self: *Args) !Str {
        if (self.list.len == 0) return error.MissingValue;
        const v = self.list[0];
        self.list = self.list[1..];
        return v;
    }
    pub fn value(self: *Args, arg: Str) !Str {
        if (std.mem.findScalar(u8, arg, '=')) |at| return arg[at + 1 ..];
        return self.next();
    }
};
pub fn key(arg: Str) Str {
    return std.mem.sliceTo(arg, '=');
}
pub fn is(arg: Str, short: Str, long: Str) bool {
    return eq(u8, arg, short) or eq(u8, arg, long);
}
pub fn str(v: V) !Str {
    return if (v == .string) v.string else error.ExpectedString;
}
pub fn get(v: V, k: Str) ?V {
    return if (v == .object) v.object.get(k) else null;
}
pub fn field(v: V, k: Str) !Str {
    return str(get(v, k) orelse return error.MissingField);
}
pub fn items(v: V) ![]const V {
    return if (v == .array) v.array.items else error.ExpectedArray;
}
pub fn list(v: V, k: Str) ![]const V {
    return items(get(v, k) orelse return &.{});
}
pub fn map(v: V) !std.json.ObjectMap {
    return if (v == .object) v.object else error.ExpectedObject;
}
pub fn put(a: A, v: *V, k: Str, x: V) !void {
    if (v.* != .object) return error.ExpectedObject;
    try v.object.put(a, k, x);
}
pub fn dir(a: A, base: Str) ![:0]const u8 {
    const path = try std.fmt.allocPrintSentinel(a, "{s}/wick.XXXXXX", .{base}, 0);
    if (c.mkdtemp(path.ptr) == null) return error.CreateTemporaryDirectory;
    return path;
}
pub fn removeTemp(io: std.Io, path: Str) void {
    cwd.deleteTree(io, path) catch |err| {
        std.log.warn("could not remove temporary directory {s} ({t})", .{ path, err });
    };
}
pub fn parse(a: A, data: Str) !V {
    return std.json.parseFromSliceLeaky(V, a, data, .{ .allocate = .alloc_always });
}
pub fn json(a: A, x: anytype) !Str {
    return std.json.Stringify.valueAlloc(a, x, .{});
}
pub fn read(a: A, io: std.Io, path: Str, limit: usize) !Str {
    if (eq(u8, path, "-")) {
        var buf: [8192]u8 = undefined;
        var reader = std.Io.File.stdin().readerStreaming(io, &buf);
        return reader.interface.allocRemaining(a, .limited(limit));
    }
    return cwd.readFileAlloc(io, path, a, .limited(limit));
}
pub fn write(io: std.Io, path: Str, bytes: Str, replace: bool) !void {
    var file = try cwd.createFileAtomic(io, path, .{ .permissions = .fromMode(0o600), .replace = replace });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    if (replace) try file.replace(io) else try file.link(io);
}
pub fn line(a: A, s: Str) !void {
    try @import("../client.zig").writeAll(1, try fmt(a, "{s}\n", .{s}));
}
pub fn encode(a: A, s: Str) !Str {
    var w: std.Io.Writer.Allocating = .init(a);
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-_.~", ch) != null) try w.writer.writeByte(ch) else try w.writer.print("%{X:0>2}", .{ch});
    }
    return w.written();
}
pub fn hash(s: Str) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
pub fn run(io: std.Io, args: []const Str, directory: ?Str) !void {
    for (args) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
    var child = try std.process.spawn(io, .{ .argv = args, .cwd = if (directory) |path| .{ .path = path } else .inherit, .stdin = .ignore });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.CommandFailed;
}
