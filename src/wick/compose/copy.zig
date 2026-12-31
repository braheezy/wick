// Docker Compose v5.8.1 cmd/compose/cp.go and pkg/compose/cp.go.
// Resolve service names only through the project's managed snapshot.
const std = @import("std");
const wire = @import("wire.zig");
const Str = []const u8;
const Copy = @This();
const eq = std.mem.eql;

output: ?Str = null,
paths: [2]Str = .{ "", "" },
remote: usize = 0,
service: Str = "",
index: u16 = 0,
all: bool = false,
archive: bool = false,
follow: bool = false,
dry: bool = false,

pub fn parse(self: *Copy, arena: std.mem.Allocator, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
    var scanner = @import("../compat/parser.zig").Compose.init(.cp, args).reportTo(diagnostic);
    var count: usize = 0;
    while (try scanner.next()) |token| {
        const flag = token.id orelse {
            if (count == 2 or token.value.len == 0) return error.ExpectedCopyPaths;
            self.paths[count] = token.value;
            count += 1;
            continue;
        };
        const enabled = eq(u8, token.value, "true");
        switch (flag) {
            .all => self.all = enabled,
            .archive => self.archive = enabled,
            .@"follow-link" => self.follow = enabled,
            .@"dry-run" => self.dry = enabled,
            .index => self.index = try std.fmt.parseInt(u16, token.value, 10),
            else => return error.NotYetSupported,
        }
    }
    if (count != 2) return error.ExpectedCopyPaths;
    for (self.paths, 0..) |path, i| {
        const colon = std.mem.findScalar(u8, path, ':') orelse continue;
        if (self.service.len != 0 or colon == 0 or colon + 1 == path.len) return error.ExpectedContainerPath;
        self.remote = i;
        self.service = path[0..colon];
    }
    if (self.service.len == 0) return error.ExpectedContainerPath;
    try selection.targets.put(arena, self.service, .null);
}

// Compose v5.8.1 cmd/compose/export.go. A zero index leaves selection
// unspecified. Never concatenate archives from multiple containers.
pub fn parseExport(self: *Copy, arena: std.mem.Allocator, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
    var scanner = @import("../compat/parser.zig").Compose.init(.@"export", args).reportTo(diagnostic);
    self.output = "-";
    while (try scanner.next()) |token| {
        const flag = token.id orelse {
            if (self.service.len != 0 or token.value.len == 0) return error.ExpectedSingleService;
            self.service = token.value;
            continue;
        };
        switch (flag) {
            .@"dry-run" => self.dry = eq(u8, token.value, "true"),
            .index => self.index = try std.fmt.parseInt(u16, token.value, 10),
            .output => self.output = if (token.value.len == 0) "-" else token.value,
            else => return error.NotYetSupported,
        }
    }
    if (self.service.len == 0) return error.ExpectedSingleService;
    try selection.targets.put(arena, self.service, .null);
}

pub fn matches(self: Copy, project: Str, record: wire.Container) bool {
    const owner = record.owner orelse return false;
    if (!eq(u8, project, owner.project)) return false;
    if (!self.all and owner.one_off_service != null) return false;
    if (self.index != 0 and self.index != owner.number) return false;
    return eq(u8, self.service, owner.one_off_service orelse owner.service);
}

pub fn run(self: Copy, arena: std.mem.Allocator, records: []const wire.Container, path: Str, response: *@import("../client.zig").Response, dry: bool) !u8 {
    if (records.len == 0) return error.ServiceNotRunning;
    if (self.output) |output| {
        if (records.len != 1) return error.ExpectedSingleContainer;
        if (dry) return 0;
        const route = try std.fmt.allocPrint(arena, "/containers/{s}/export", .{records[0].id});
        try @import("../runtime/archive.zig").stream(std.Io.Threaded.global_single_threaded.io(), path, route, output, response);
        return 0;
    }
    // A stream cannot be replayed to several replicas.
    if (self.remote == 1 and records.len > 1 and eq(u8, self.paths[0], "-")) return error.ExpectedSingleContainer;
    if (dry) return 0;
    for (records) |record| {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        var paths = self.paths;
        paths[self.remote] = try std.fmt.allocPrint(arena, "{s}{s}", .{ record.id, paths[self.remote][self.service.len..] });
        try @import("../runtime/archive.zig").copy(scratch.allocator(), std.Io.Threaded.global_single_threaded.io(), path, &paths, response, .{
            .preserve_owner = self.archive,
            .follow_link = self.follow,
        });
        if (self.remote == 0) break;
    }
    return 0;
}
