// Managed bind mounts. Only the lifecycle worker changes the table. Each
// running container pins one tree per Mac mount until exit. No directory
// walks, copying, or cross-container write permissions are required.
const std = @import("std");
const Server = @import("wick");
const Export = @import("Export.zig");
const Sharing = @This();
const allocator = std.heap.page_allocator;
const paths = Server.shared_paths;

stage: *Export,
io: std.Io,
storage: [1024]u8 = @splat(0),
home: []const u8 = "",
access: std.atomic.Value(u8) = .init(0),
table: Export.Table = .{ .index = Server.treeIndex },

pub fn start(self: *Sharing, server: *Server) !void {
    comptime std.debug.assert(Server.managed_trees == Export.tree_count);
    const staging = std.Io.Dir{ .handle = self.stage.nodes[0].fd };
    const stage = self.storage[0..try staging.realPath(self.io, &self.storage)];
    const state = std.fs.path.dirname(stage) orelse return error.InvalidProject;
    if (!std.mem.eql(u8, std.fs.path.basename(state), ".wick")) return error.InvalidProject;
    self.home = std.fs.path.dirname(state) orelse return error.InvalidProject;
    if (self.home.len <= 1) return error.InvalidProject;
    self.stage.table = &self.table;
    server.sharing = .{ .context = self, .attach = attach, .release = release };
    server.project = .{ .managed_home = self.home, .path = "", .writable = true, .access = &self.access };
}

// Called after the pool and VM workers have joined, including partial boot.
pub fn stop(self: *Sharing) void {
    for (self.table.active, 0..) |tree, key| {
        if (tree != null) release(self, key);
    }
    if (self.table.idle) |tree| destroy(tree);
    self.table.idle = null;
    std.log.info("managed bind resumes={d}", .{self.table.resumed});
    self.stage.table = null;
}

fn attach(context: *anyopaque, key: usize, source: []const u8, file: bool, read_only: bool) !void {
    const self: *Sharing = @ptrCast(@alignCast(context));
    var buf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/{s}", .{source});
    var canonical: [1024]u8 = undefined;
    const full = try paths.canonical(path, &canonical);
    if (try paths.inspect(self.home, full, .existing) != file) return error.InvalidBindSource;
    const directory = if (file) std.fs.path.dirname(full) orelse return error.InvalidBindSource else full;
    const tree = try allocator.create(Export);
    errdefer allocator.destroy(tree);
    tree.* = .{};
    try tree.openManaged(directory);
    errdefer tree.deinit();
    var actual: [1024]u8 = undefined;
    const pinned = std.Io.Dir{ .handle = tree.nodes[0].fd };
    const len = try pinned.realPath(self.io, &actual);
    if (!std.mem.eql(u8, directory, actual[0..len])) return error.InvalidBindSource;
    if (file) {
        const name = std.fs.path.basename(full);
        @memcpy(tree.single[0..name.len], name);
        tree.single_len = name.len;
    }
    if (self.stage.changes) |changes| {
        try tree.enableCacheProbe(false);
        tree.changes = changes;
    }
    tree.access.store(if (read_only) 1 else 2, .release);
    self.stage.lockProject();
    const unused = self.table.attachManaged(key, tree);
    self.stage.unlockProject();
    if (try unused) |old| destroy(old);
}

fn release(context: *anyopaque, key: usize) void {
    const self: *Sharing = @ptrCast(@alignCast(context));
    self.stage.lockProject();
    const tree = self.table.detachManaged(key);
    self.stage.unlockProject();
    if (tree) |old| destroy(old);
}

fn destroy(tree: *Export) void {
    tree.deinit();
    allocator.destroy(tree);
}
