// Docker Engine API v1.52 system/df and resource prune response objects.
const std = @import("std");
const c = @import("c");
const u = @import("util.zig");
const Str = u.Str;
const V = u.V;
const A = u.A;
const eq = u.eq;
const write = @import("../client.zig").writeAll;

fn number(value: V, key: Str) !u64 {
    const field = u.get(value, key) orelse return error.MissingField;
    if (field != .integer or field.integer < 0) return error.InvalidCount;
    return @intCast(field.integer);
}

fn size(a: A, n: u64) !Str {
    const units = [_]Str{ "B", "KiB", "MiB", "GiB", "TiB" };
    var unit: u64 = 1;
    var i: usize = 0;
    while (i + 1 < units.len and n / unit >= 1024) : (i += 1) unit *= 1024;
    if (n % unit == 0) return u.fmt(a, "{d} {s}", .{ n / unit, units[i] });
    return u.fmt(a, "{d:.1} {s}", .{ @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(unit)), units[i] });
}

pub fn imageRemoval(a: A, data: V) !void {
    for (try u.items(data)) |item| {
        if (u.get(item, "Untagged")) |tag| {
            try u.line(a, try u.fmt(a, "Untagged  {s}", .{try u.str(tag)}));
        }
        if (u.get(item, "Deleted")) |id| {
            try u.line(a, try u.fmt(a, "Deleted   {s}", .{try u.str(id)}));
        }
    }
    for (try u.items(data)) |item| {
        if (u.get(item, "SpaceReclaimed") != null) {
            const bytes = try number(item, "SpaceReclaimed");
            try u.line(a, try u.fmt(a, "Image space reclaimed  {s}", .{try size(a, bytes)}));
        }
    }
}

pub fn disk(a: A, report: V, verbose: bool) !void {
    const images = u.get(report, "ImageUsage") orelse return error.InvalidUsage;
    const containers = u.get(report, "ContainerUsage") orelse return error.InvalidUsage;
    const volumes = u.get(report, "VolumeUsage") orelse return error.InvalidUsage;
    if (u.get(report, "VolumeDisk")) |stats| {
        const free = try number(stats, "Available");
        const total = try number(stats, "Capacity");
        const inodes = try number(stats, "FreeInodes");
        try u.line(a, try u.fmt(a, "Volume disk   {s} free of {s}   {d} free inodes   (volumes and VM-local binds)", .{ try size(a, free), try size(a, total), inodes }));
        if (u.get(stats, "HostAllocated")) |allocated| {
            if (allocated == .integer) try u.line(a, try u.fmt(a, "Mac storage   {s} allocated to the sparse volume disk", .{try size(a, try number(stats, "HostAllocated"))}));
        }
        if (free < total / 20 or inodes == 0) try u.line(a, "Low volume space. Remove unused volumes or grow with wick engine config --volume-disk <size>G.");
    } else try u.line(a, "Volume disk   capacity unavailable");
    try u.line(a, try u.fmt(a, "Volumes       {d} total, {d} referenced", .{ try number(volumes, "TotalCount"), try number(volumes, "ActiveCount") }));
    try u.line(a, try u.fmt(a, "Containers    {d} total, {d} running", .{ try number(containers, "TotalCount"), try number(containers, "ActiveCount") }));
    try u.line(a, try u.fmt(a, "Image store   {s}, {s} reclaimable   {d} images", .{ try size(a, try number(images, "TotalSize")), try size(a, try number(images, "Reclaimable")), try number(images, "TotalCount") }));
    if (!verbose) return;
    try detail(a, images, containers, volumes);
}
fn detail(a: A, images: V, containers: V, volumes: V) !void {
    try u.line(a, "\nREFS    VOLUME");
    for (try u.list(volumes, "Items")) |item| {
        const info = u.get(item, "UsageData") orelse return error.InvalidUsage;
        try u.line(a, try u.fmt(a, "{d:<8}{s}", .{ try number(info, "RefCount"), try u.field(item, "Name") }));
    }
    try u.line(a, "\nSIZE          IMAGE");
    for (try u.list(images, "Items")) |item| {
        const tags = u.get(item, "RepoTags");
        const label = if (tags != null and tags.? == .array and tags.?.array.items.len > 0) try u.str(tags.?.array.items[0]) else try u.field(item, "Id");
        try u.line(a, try u.fmt(a, "{s:<14}{s}", .{ try size(a, try number(item, "Size")), label }));
    }
    try u.line(a, "\nSTATE         CONTAINER");
    for (try u.list(containers, "Items")) |item| {
        const names = try u.list(item, "Names");
        const label = if (names.len > 0) std.mem.trimStart(u8, try u.str(names[0]), "/") else try u.field(item, "Id");
        try u.line(a, try u.fmt(a, "{s:<14}{s}", .{ try u.field(item, "State"), label }));
    }
}

pub fn confirm(group: Str, all: bool, volumes: bool) !bool {
    const system = eq(u8, group, "system");
    if (system or eq(u8, group, "container")) try write(2, "Remove stopped containers and their writable layers.\n");
    if (system or eq(u8, group, "network")) try write(2, "Remove unused networks.\n");
    if (system or eq(u8, group, "image")) try write(2, if (all) "Remove all unused images.\n" else "Remove dangling images.\n");
    if (eq(u8, group, "volume") or volumes) {
        try write(2, if (!system and all)
            "Permanently delete all unreferenced volumes, including named volumes and their data.\n"
        else
            "Remove unused anonymous volumes. Named volumes are kept.\n");
    } else if (system) try write(2, "Keep all volumes.\n");
    try write(2, "Continue? [y/N] ");
    var buf: [16]u8 = @splat(0);
    for (&buf, 0..) |*ch, i| {
        const n = c.read(0, ch, 1);
        if (n < 0) return error.ReadFailed;
        if (n == 0 or ch.* == '\n') {
            const answer = std.mem.trim(u8, buf[0..i], " \r\t");
            return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
        }
    }
    return false;
}

pub const Summary = struct {
    count: usize = 0,
    reclaimed: u64 = 0,
    volume_bytes: ?u64 = null,

    pub fn add(self: *Summary, a: A, data: V) !void {
        if (u.get(data, "VolumesDeleted") != null) {
            self.volume_bytes = try number(data, "SpaceReclaimed");
        } else if (u.get(data, "SpaceReclaimed") != null) self.reclaimed = try std.math.add(u64, self.reclaimed, try number(data, "SpaceReclaimed"));
        for ([_]Str{ "ContainersDeleted", "NetworksDeleted", "ImagesDeleted", "CachesDeleted", "VolumesDeleted" }, [_]Str{ "container", "network", "image", "cache", "volume" }) |key, kind| {
            const values = u.get(data, key) orelse continue;
            if (values == .null) continue;
            for (try u.items(values)) |item| {
                const name = if (item == .string) item.string else u.field(item, "Deleted") catch try u.field(item, "Untagged");
                const action: Str = if (u.get(item, "Untagged") != null) "Untagged" else "Removed";
                try u.line(a, try u.fmt(a, "{s} {s}  {s}", .{ action, kind, name }));
                self.count += 1;
            }
        }
    }

    pub fn finish(self: Summary, a: A, group: Str) !void {
        if (self.count == 0 and self.reclaimed == 0) try u.line(a, "Nothing eligible for removal.");
        if (eq(u8, group, "system") or eq(u8, group, "image"))
            try u.line(a, try u.fmt(a, "Image space reclaimed  {s}", .{try size(a, self.reclaimed)}));
        if (self.volume_bytes) |n| try u.line(a, try u.fmt(a, "Volume space reclaimed  {s}", .{try size(a, n)}));
        if (eq(u8, group, "system"))
            try u.line(a, "Named volumes kept. Check references with wick system df -v before using wick volume rm NAME.");
    }
};
