// Compose v5.8.1 cmd/compose/config.go, --no-path-resolution.
const std = @import("std");
const Str = []const u8;

// A null directory leaves the spelling intact, including dot components.
pub fn resolve(arena: std.mem.Allocator, directory: ?Str, path: Str) !Str {
    const base = directory orelse return path;
    // Intermediate include/extends rebasing must leave home paths intact.
    if (homePath(path)) return path;
    return std.fs.path.resolveAlloc(arena, &.{ base, path });
}

// compose-go v2.17.0 paths/resolve.go absPath, maybeUnixPath and ExpandUser.
pub fn homePath(path: Str) bool {
    return std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/");
}

pub const Base = struct {
    directory: ?Str,
    // Null during intermediate rebasing. Final resolution uses the process
    // HOME only, never a value supplied by a project's environment file.
    home: ?Str = null,

    pub fn path(self: Base, a: std.mem.Allocator, source: Str) !Str {
        if (self.directory != null and homePath(source)) {
            const home = self.home orelse return source;
            if (!std.fs.path.isAbsolute(home)) return error.MissingHome;
            return std.fs.path.resolveAlloc(a, &.{ home, std.mem.trimStart(u8, source[1..], "/") });
        }
        return resolve(a, self.directory, source);
    }
};

// compose-go loader/extends.go and loader/include.go rebase nested documents.
// Use the importing document for relative paths while file loading stays absolute.
pub fn rebaseDirectory(
    arena: std.mem.Allocator,
    parent: Str,
    child: Str,
    absolute: bool,
) !Str {
    if (absolute) return child;
    const relative = try std.fs.path.relativeAlloc(arena, parent, null, parent, child);
    return if (relative.len == 0) "." else relative;
}

test "home expansion waits for final path resolution and requires absolute HOME" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nested = Base{ .directory = "/project/lib" };
    const final = Base{ .directory = "/project", .home = "/home/demo" };
    const raw = Base{ .directory = null, .home = "/home/demo" };
    try t.expectEqualStrings("~/src", try nested.path(a, "~/src"));
    try t.expectEqualStrings("~/src", try raw.path(a, "~/src"));
    try t.expectEqualStrings("/home/demo", try final.path(a, "~"));
    try t.expectEqualStrings("/home/demo/src", try final.path(a, "~//src"));
    try t.expectEqualStrings("/project/~other/src", try final.path(a, "~other/src"));
    for ([_]Str{ "", "relative" }) |home| {
        const invalid = Base{ .directory = "/project", .home = home };
        try t.expectError(error.MissingHome, invalid.path(a, "~/src"));
    }
}
