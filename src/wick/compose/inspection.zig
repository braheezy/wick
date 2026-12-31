// Docker Compose v5.8.1 cmd/compose/{port,images}.go and pkg/api/api.go
// PortPublisher. Use observed bindings and manifests, never a desired tag.
const std = @import("std");
const wire = @import("wire.zig");
const publish = @import("../network/publish.zig");
const reference = @import("../images/reference.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Port = struct {
    protocol: ?publish.Protocol = null,
    target: ?u16 = null,

    pub fn setProtocol(self: *Port, value: Str) !void {
        for ([_]publish.Protocol{ .tcp, .udp }) |protocol| {
            if (std.ascii.eqlIgnoreCase(value, @tagName(protocol))) {
                self.protocol = protocol;
                return;
            }
        }
        return error.UnsupportedProtocol;
    }

    fn less(_: void, a: publish.Binding, b: publish.Binding) bool {
        if (a.guest != b.guest) return a.guest < b.guest;
        if (a.host != b.host) return a.host < b.host;
        return @backingInt(a.protocol) < @backingInt(b.protocol);
    }

    pub fn write(self: Port, records: []const wire.Container, out: *Writer) !u8 {
        const target = self.target orelse 0;
        var bindings: [publish.per_pool]publish.Binding = undefined;
        var count: usize = 0;
        var running = false;
        for (records) |record| {
            if (record.state != .running or record.restarting) continue;
            running = true;
            for (record.bindings) |binding| {
                if (self.target != null and binding.protocol != (self.protocol orelse .tcp)) continue;
                if (self.protocol) |protocol| if (binding.protocol != protocol) continue;
                if (target != 0 and binding.guest != target) continue;
                if (count == bindings.len) return error.InvalidSnapshot;
                bindings[count] = binding;
                count += 1;
            }
        }
        if (!running) return error.ServiceNotRunning;
        if (count == 0 and target != 0) return error.PortNotPublished;
        std.mem.sort(publish.Binding, bindings[0..count], {}, less);
        for (bindings[0..count]) |binding| {
            if (target == 0) try out.print("{d}/{s} -> ", .{ binding.guest, @tagName(binding.protocol) });
            try out.print("{s}:{d}\n", .{ binding.address.text(), binding.host });
            if (target != 0) break;
        }
        return 0;
    }
};

// Engine API v1.52 ImageList. The snapshot holds manifest digests, while
// ImageList.Id is the image configuration digest returned by images -q.
const Summary = struct {
    Id: Str,
    RepoDigests: []const Str,
    RepoTags: []const Str,
    Size: u64,
    Created: i64 = 0,
};

const Row = struct {
    ContainerName: Str,
    ID: Str,
    Repository: Str,
    Tag: Str,
    Platform: Str = "linux/arm64",
    Size: u64,
    Created: ?Str = null,

    fn less(_: void, a: Row, b: Row) bool {
        return std.mem.lessThan(u8, a.ContainerName, b.ContainerName);
    }
};

fn created(arena: Allocator, seconds: i64) !?Str {
    if (seconds <= 0) return null;
    const ns = try std.math.mul(u64, @intCast(seconds), std.time.ns_per_s);
    var buf: [31]u8 = undefined;
    const stamp = @import("../engine/timestamp.zig").stamp(ns, &buf);
    return try std.mem.concat(arena, u8, &.{ stamp[0..19], "Z" });
}

fn imageRow(arena: Allocator, record: wire.Container, summary: Summary) !Row {
    _ = try reference.key(summary.Id);
    const ref = if (record.image.len != 0)
        try reference.Ref.parseName(record.image)
    else if (summary.RepoTags.len != 0)
        try reference.Ref.parseName(summary.RepoTags[0])
    else
        null;
    return .{
        .ID = summary.Id,
        .ContainerName = record.name,
        .Repository = if (ref) |r| r.name else "",
        .Tag = if (ref) |r| if (r.pinned()) "" else r.tag else "",
        .Size = summary.Size,
        .Created = try created(arena, summary.Created),
    };
}

fn manifestIndex(arena: Allocator, summaries: []const Summary) !std.StringHashMapUnmanaged(usize) {
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    for (summaries, 0..) |summary, i| {
        for (summary.RepoDigests) |repo| {
            const at = std.mem.findScalar(u8, repo, '@') orelse return error.InvalidSnapshot;
            const digest = repo[at + 1 ..];
            _ = try reference.key(digest);
            try index.put(arena, digest[7..], i);
        }
    }
    return index;
}

pub fn images(arena: Allocator, records: []const wire.Container, path: Str, response: *@import("../client.zig").Response, format: anytype, out: *Writer) !u8 {
    const rows = try arena.alloc(Row, records.len);
    if (records.len != 0) {
        const data = try response.request(path, "GET", "/images/json", 200);
        const summaries = try std.json.parseFromSliceLeaky([]const Summary, arena, data, .{ .ignore_unknown_fields = true });
        const index = try manifestIndex(arena, summaries);
        for (records, rows) |record, *row| {
            const raw = record.digest orelse return error.MissingImageStatus;
            const digest = std.mem.cutPrefix(u8, raw, "sha256:") orelse raw;
            const i = index.get(digest) orelse return error.MissingImageStatus;
            row.* = try imageRow(arena, record, summaries[i]);
        }
        std.mem.sort(Row, rows, {}, Row.less);
    }
    switch (format) {
        .quiet => {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            for (rows) |row| {
                if (!(try seen.getOrPut(arena, row.ID)).found_existing) try out.print("{s}\n", .{row.ID[7..]});
            }
        },
        .json => {
            try std.json.Stringify.value(rows, .{ .emit_null_optional_fields = false }, out);
            try out.writeByte('\n');
        },
        .table => {
            try out.writeAll("CONTAINER\tREPOSITORY\tTAG\tPLATFORM\tIMAGE ID\tSIZE\tCREATED\n");
            for (rows) |row| {
                try out.print("{s}\t{s}\t{s}\t{s}\t{s}\t{d}B\t{s}\n", .{
                    row.ContainerName,                           if (row.Repository.len == 0) "<none>" else row.Repository,
                    if (row.Tag.len == 0) "<none>" else row.Tag, row.Platform,
                    row.ID[7..19],                               row.Size,
                    row.Created orelse "N/A",
                });
            }
        },
        .services => unreachable,
    }
    return 0;
}
