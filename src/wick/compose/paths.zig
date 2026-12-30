// Compose v5.8.1 cmd/compose/config.go, --no-path-resolution.
const std = @import("std");
const Str = []const u8;

// A null directory leaves the spelling intact, including dot components.
pub fn resolve(arena: std.mem.Allocator, directory: ?Str, path: Str) !Str {
    const base = directory orelse return path;
    return std.fs.path.resolveAlloc(arena, &.{ base, path });
}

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
