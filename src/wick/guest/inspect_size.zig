// Logical bytes in a guest-private image tree or OverlayFS upper directory.
// Linux 6.12.121 stat(2), openat(2). Never follow symlinks or user mounts.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const options: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
const entry_max = 1_000_000;
const depth_max = 64;

const Scan = struct {
    entries: usize = 0,
    bytes: u48 = 0,
    links: std.AutoHashMapUnmanaged(Io.File.INode, void) = .empty,

    fn visit(self: *Scan, io: Io, parent: Dir, depth: usize) !void {
        if (depth == depth_max) return error.SizeTreeTooDeep;
        var iter = parent.iterate();
        while (try iter.next(io)) |entry| {
            if (self.entries == entry_max) return error.SizeTreeTooLarge;
            self.entries += 1;
            const stat = parent.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err|
                switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
            switch (stat.kind) {
                .directory => {
                    const child = try parent.openDir(io, entry.name, options);
                    defer child.close(io);
                    try self.visit(io, child, depth + 1);
                },
                .file, .sym_link => {
                    if (stat.nlink > 1) {
                        const link = try self.links.getOrPut(std.heap.page_allocator, stat.inode);
                        if (link.found_existing) continue;
                    }
                    const size = std.math.cast(u48, stat.size) orelse return error.SizeOverflow;
                    self.bytes = try std.math.add(u48, self.bytes, size);
                },
                else => {},
            }
        }
    }
};

pub fn measure(io: Io, path: []const u8) !u48 {
    const dir = try Dir.openDirAbsolute(io, path, options);
    defer dir.close(io);
    var scan: Scan = .{};
    defer scan.links.deinit(std.heap.page_allocator);
    try scan.visit(io, dir, 0);
    return scan.bytes;
}

test "logical size includes symlinks and counts a hardlinked file once" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "12345678" });
    try tmp.dir.hardLink("file", tmp.dir, "link", t.io, .{});
    try tmp.dir.symLink(t.io, "missing", "symlink", .{});
    try tmp.dir.createDir(t.io, "directory", .default_dir);
    const root = try tmp.dir.openDir(t.io, ".", options);
    defer root.close(t.io);
    var scan: Scan = .{};
    defer scan.links.deinit(std.heap.page_allocator);
    try scan.visit(t.io, root, 0);
    try t.expectEqual(15, scan.bytes);
}
