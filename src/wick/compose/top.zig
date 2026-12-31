// Docker Compose v5.8.1 cmd/compose/top.go and pkg/compose/top.go.
// The Engine chooses the process columns. Prefix rows with service and index.
const std = @import("std");
const Str = []const u8;
const wire = @import("wire.zig");
const Table = struct { Titles: []const Str, Processes: []const []const Str };
const Row = []const Str;

fn append(a: std.mem.Allocator, rows: *std.ArrayList(Row), widths: []usize, service: Str, index: Str, cells: Row) !void {
    if (cells.len + 2 != widths.len or rows.items.len >= 4097) return error.InvalidProcessTable;
    const row = try a.alloc(Str, widths.len);
    row[0] = service;
    row[1] = index;
    @memcpy(row[2..], cells);
    for (row, widths) |cell, *width| {
        if (cell.len > 1024) return error.InvalidProcessTable;
        for (cell) |ch| if (ch < 32 or ch == 127) return error.InvalidProcessTable;
        width.* = @max(width.*, cell.len + 2);
    }
    try rows.append(a, row);
}

pub fn show(a: std.mem.Allocator, records: []const wire.Container, path: Str, response: *@import("../client.zig").Response, out: *std.Io.Writer) !u8 {
    var widths: [34]usize = @splat(4);
    var rows: std.ArrayList(Row) = .empty;
    var titles: Row = &.{};
    var total: usize = 0;
    for (records) |record| {
        const owner = record.owner orelse record.external orelse continue;
        if (record.state != .running or record.restarting or owner.one_off_service != null) continue;
        const route = try std.fmt.allocPrint(a, "/containers/{s}/top", .{record.id});
        const data = try response.request(path, "GET", route, 200);
        total += data.len;
        if (total > 4 * 1024 * 1024) return error.ProcessTableTooLarge;
        const table = try std.json.parseFromSliceLeaky(Table, a, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
        if (table.Titles.len == 0 or table.Titles.len > 32) return error.InvalidProcessTable;
        if (titles.len == 0) {
            titles = table.Titles;
            try append(a, &rows, widths[0 .. titles.len + 2], "SERVICE", "#", titles);
        }
        if (titles.len != table.Titles.len) return error.InvalidProcessTable;
        for (titles, table.Titles) |expected, actual| if (!std.mem.eql(u8, expected, actual)) return error.InvalidProcessTable;
        const index = try std.fmt.allocPrint(a, "{d}", .{owner.number});
        for (table.Processes) |cells| try append(a, &rows, widths[0 .. titles.len + 2], owner.service, index, cells);
    }
    for (rows.items) |row| {
        for (row, 0..) |cell, i| {
            try out.writeAll(cell);
            if (i + 1 != row.len) try out.splatByteAll(' ', widths[i] - cell.len);
        }
        try out.writeByte('\n');
    }
    return 0;
}
