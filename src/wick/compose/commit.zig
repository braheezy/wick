// Compose v5.8.1 cmd/compose/commit.go, Engine API v1.52 ImageCommit.
const std = @import("std");
const wire = @import("wire.zig");
const Ref = @import("../images/image.zig").Ref;
const Str = []const u8;
const A = std.mem.Allocator;
const Self = @This();
const encode = @import("../runtime/util.zig").encode;

author: Str = "",
message: Str = "",
changes: std.ArrayList(Str) = .empty,
pause: bool = true,
dry: bool = false,
destination: ?Ref = null,
index: u16 = 0,

pub fn parse(self: *Self, a: A, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
    var scanner = @import("../compat/parser.zig").Compose.init(.commit, args).reportTo(diagnostic);
    var service: ?Str = null;
    while (try scanner.next()) |token| {
        const value = token.value;
        const id = token.id orelse {
            if (value.len == 0) return error.Usage;
            if (service == null) {
                service = value;
            } else {
                if (self.destination != null) return error.Usage;
                const ref = try Ref.parseName(value);
                if (ref.pinned()) return error.InvalidReference;
                self.destination = ref;
            }
            continue;
        };
        switch (id) {
            .author => self.author = value,
            .message => self.message = value,
            .change => {
                if (self.changes.items.len >= 32) return error.TooManyChanges;
                try self.changes.append(a, value);
            },
            .index => self.index = try std.fmt.parseInt(u16, value, 10),
            .pause => self.pause = std.mem.eql(u8, value, "true"),
            .@"dry-run" => self.dry = std.mem.eql(u8, value, "true"),
            else => return error.Usage,
        }
    }
    try selection.targets.put(a, service orelse return error.ExpectedSingleService, .null);
}

pub fn run(self: Self, a: A, records: []const wire.Container, path: Str, response: *@import("../client.zig").Response, dry: bool) !u8 {
    if (records.len == 0) return error.ServiceNotRunning;
    if (records.len != 1) return error.ExpectedSingleContainer;
    const record = records[0];
    var route: std.Io.Writer.Allocating = .init(a);
    const w = &route.writer;
    try w.print("/commit?container={s}", .{try encode(a, record.id)});
    if (self.destination) |ref| {
        const repo = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ if (ref.gitlab()) "" else "docker.io/", ref.prefix(), ref.name });
        try w.print("&repo={s}&tag={s}", .{ try encode(a, repo), try encode(a, ref.tag) });
    }
    if (self.author.len > 0) try w.print("&author={s}", .{try encode(a, self.author)});
    if (self.message.len > 0) try w.print("&comment={s}", .{try encode(a, self.message)});
    if (!self.pause) try w.writeAll("&pause=0");
    for (self.changes.items) |change| try w.print("&changes={s}", .{try encode(a, change)});
    if (route.written().len > 8192) return error.RequestTooLarge;
    if (dry) return 0;
    const body = try response.request(path, "POST", route.written(), 201);
    const result = try std.json.parseFromSliceLeaky(struct { Id: Str }, a, body, .{ .ignore_unknown_fields = true });
    _ = try @import("../images/reference.zig").key(result.Id);
    const message = try std.fmt.allocPrint(a, " {s} Committed as {s}\n", .{ record.name, result.Id });
    try std.Io.File.stderr().writeStreamingAll(std.Io.Threaded.global_single_threaded.io(), message);
    return 0;
}
