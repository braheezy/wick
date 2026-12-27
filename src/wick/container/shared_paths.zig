// Managed engine defaults. Resolve /tmp explicitly on macOS. Other symlinks
// are never traversed, including symlinks in an intermediate component.
const std = @import("std");
const Str = []const u8;

pub fn within(root: Str, path: Str) bool {
    const tail = std.mem.cutPrefix(u8, path, root) orelse return false;
    return tail.len == 0 or tail[0] == '/';
}

pub fn check(home: Str, path: Str) !void {
    if (path.len == 0 or path[0] != '/' or path.len > 256) return error.InvalidBindSource;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".") or
            std.mem.indexOfScalar(u8, part, 0) != null) return error.InvalidBindSource;
    }
    if (within(path, home)) return error.PrivateRuntimeDirectory;
    if (within(home, path)) {
        const child = std.mem.sliceTo(path[home.len + 1 ..], '/');
        if (std.ascii.eqlIgnoreCase(child, ".wick")) return error.PrivateRuntimeDirectory;
        return;
    }
    if (!within("/Volumes", path) and !within("/private/tmp", path)) return error.OutsideSharedDirectories;
}

pub fn canonical(path: Str, buf: *[1024]u8) ![:0]const u8 {
    const prefix = if (within("/tmp", path)) "/private" else "";
    return std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ prefix, path }, 0) catch return error.InvalidBindSource;
}

// macOS SDK sys/fcntl.h. Repeated by the host against its pinned source at
// start, so validation during planning never authorizes a subsequent open.
pub fn local(home: Str, source: Str) !bool {
    var buf: [1024]u8 = undefined;
    const path = try canonical(source, &buf);
    check(home, path) catch |err| {
        if (err != error.OutsideSharedDirectories) return err;
        return true;
    };
    return false;
}

const Policy = enum { existing, preview, create };

pub fn inspect(home: Str, source: Str, policy: Policy) !bool {
    const c = std.c;
    const sdk = @import("c");
    var buf: [1024]u8 = undefined;
    const path = try canonical(source, &buf);
    try check(home, path);
    const flags: u32 = sdk.O_NOFOLLOW_ANY | sdk.O_NONBLOCK | sdk.O_CLOEXEC | sdk.O_NOCTTY;
    const fd = c.openat(c.AT.FDCWD, path.ptr, @bitCast(flags));
    if (fd < 0) {
        if (policy == .existing or c._errno().* != sdk.ENOENT) return error.InvalidBindSource;
        if (policy == .create) try makeDirs(path);
        return false;
    }
    defer _ = c.close(fd);
    // SAFETY: fstat initializes the metadata on success.
    var stat: c.Stat = undefined;
    if (c.fstat(fd, &stat) != 0) return error.InvalidBindSource;
    if (c.S.ISDIR(stat.mode)) return false;
    if (!c.S.ISREG(stat.mode) or stat.nlink != 1) return error.InvalidBindSource;
    return true;
}

// Pin each parent before mkdirat. Never follow a substituted symlink.
fn makeDirs(path: Str) !void {
    const c = @import("c");
    const flags = c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC;
    var parent = c.open("/", flags);
    if (parent < 0) return error.InvalidBindSource;
    defer _ = c.close(parent);
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        var buf: [257]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&buf, "{s}", .{part}, 0);
        var next = c.openat(parent, name.ptr, flags);
        if (next < 0 and std.c._errno().* == c.ENOENT) {
            if (mkdirat(parent, name.ptr, 0o755) != 0 and std.c._errno().* != c.EEXIST)
                return error.InvalidBindSource;
            next = c.openat(parent, name.ptr, flags);
        }
        if (next < 0) return error.InvalidBindSource;
        _ = c.close(parent);
        parent = next;
    }
}
extern "c" fn mkdirat(fd: c_int, name: [*:0]const u8, mode: u16) c_int;

test "managed roots have component boundaries and exclude runtime state" {
    const home = "/Users/test";
    try check(home, "/Users/test/code/api");
    try check(home, "/Volumes/SSD/project");
    try check(home, "/private/tmp/test");
    try std.testing.expectError(error.OutsideSharedDirectories, check(home, "/Users/test-extra/file"));
    try std.testing.expectError(error.PrivateRuntimeDirectory, check(home, "/Users/test/.Wick/docker.sock"));
    try std.testing.expectError(error.PrivateRuntimeDirectory, check(home, home));
    try std.testing.expectError(error.InvalidBindSource, check(home, "/Volumes/data/../other"));
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("/private/tmp/a", try canonical("/tmp/a", &buffer));
}
