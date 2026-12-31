// Compose spec 2109aa20 05-services.md volumes.tmpfs and shm_size.
const Limits = @import("../container/MountLimits.zig");
const std = @import("std");
const V = std.json.Value;
const Map = std.json.ObjectMap;
const A = std.mem.Allocator;
const eq = std.mem.eql;

// compose-go v2.17.0 types/types.go ShmSize uses a zero byte count
// for the Engine default on both service and build declarations.
pub fn sharedSize(a: A, value: V, launch: bool) !V {
    if (value != .string) return error.InvalidLimits;
    const bytes = try unitBytes(value.string);
    if (launch and bytes != 0) _ = try Limits.requested(bytes, Limits.shm_max);
    return .{ .string = try std.fmt.allocPrint(a, "{d}", .{bytes}) };
}

pub fn omitDefaultShm(fields: *Map) void {
    const bytes = fields.get("shm_size") orelse return;
    if (eq(u8, bytes.string, "0")) _ = fields.orderedRemove("shm_size");
}

// compose-go v2.17.0 types/bytes.go byteValue, parseString and setBytes.
// The plain integer path must not lose precision through f64.
pub fn unitBytes(raw: []const u8) !u64 {
    const digits = std.mem.cutPrefix(u8, raw, "+") orelse raw;
    if (digits.len != 0 and std.mem.findNone(u8, digits, "0123456789") == null) {
        return std.fmt.parseInt(u63, digits, 10) catch return error.InvalidLimits;
    }
    const end = std.mem.findNone(u8, raw, "0123456789.eE+-") orelse raw.len;
    if (end == 0 or raw[0] == '+' or raw[0] == '-') return error.InvalidLimits;
    const unit = std.mem.cutPrefix(u8, raw[end..], " ") orelse raw[end..];
    const multiplier = try @import("../container/Limits.zig").multiplier(unit);
    const number = std.fmt.parseFloat(f64, raw[0..end]) catch return error.InvalidLimits;
    const bytes = number * @as(f64, @floatFromInt(multiplier));
    if (!std.math.isFinite(bytes) or bytes < 0 or bytes >= 0x1p63) return error.InvalidLimits;
    if (multiplier == 1 and @trunc(bytes) != bytes) return error.InvalidLimits;
    return @intFromFloat(bytes);
}

test "Compose byte sizes preserve integers and truncate only scaled fractions" {
    const t = std.testing;
    try t.expectEqual(9007199254740993, try unitBytes("9007199254740993"));
    try t.expectEqual(104857, try unitBytes("1e-1 MiB"));
    try t.expectEqual(512, try unitBytes(".5k"));
    try t.expectEqual(1200, try unitBytes("1.2e3"));
    for ([_][]const u8{ "", "1.5", "0.1b", "1e", "1  m", " 1m", "1_0", "+1m", "1e999", "9223372036854775808", "8192p" }) |bad| {
        try t.expectError(error.InvalidLimits, unitBytes(bad));
    }
}

pub fn temporary(item: V) bool {
    if (item != .object) return false;
    const kind = item.object.get("type") orelse return false;
    return kind == .string and eq(u8, kind.string, "tmpfs");
}

fn normalize(a: A, item: *V) !void {
    const target = item.object.get("target") orelse return error.InvalidVolumeTarget;
    if (target != .string) return error.UnsupportedTmpfs;

    for (item.object.keys()) |key| {
        if (!eq(u8, key, "type") and !eq(u8, key, "target") and !eq(u8, key, "tmpfs") and !eq(u8, key, "read_only")) return error.UnsupportedTmpfs;
    }
    if (item.object.getPtr("read_only")) |v| {
        const ro = @import("yaml_scalar.zig").boolean(v.*) orelse return error.UnsupportedTmpfs;
        if (ro) v.* = .{ .bool = true } else _ = item.object.orderedRemove("read_only");
    }
    const options = item.object.getPtr("tmpfs") orelse return;
    if (options.* != .object) return error.UnsupportedTmpfs;
    for (options.object.keys(), options.object.values()) |key, *v| {
        if (eq(u8, key, "size")) {
            v.* = try sharedSize(a, v.*, false);
        } else if (eq(u8, key, "mode")) {
            if (v.* != .string or v.string.len == 0) return error.UnsupportedTmpfs;
            const mode = try std.fmt.parseInt(u16, v.string, if (v.string[0] == '0') 8 else 10);
            if (mode > 0o1777) return error.UnsupportedTmpfs;
            v.* = .{ .integer = mode };
        } else return error.UnsupportedTmpfs;
    }
    if (options.object.get("size")) |v| {
        if (eq(u8, v.string, "0")) _ = options.object.orderedRemove("size");
    }
    if (options.object.get("mode")) |v| {
        if (v.integer == 0) _ = options.object.orderedRemove("mode");
    }
}

fn longPath(a: A, mount: V) ![]const u8 {
    const path = mount.object.get("target").?.string;
    const suffix: []const u8 = if (mount.object.contains("read_only")) ",ro" else "";
    const options = if (mount.object.get("tmpfs")) |v| v.object else Map.empty;
    const mode: u16 = if (options.get("mode")) |v| @intCast(v.integer) else 0o1777;
    if (options.get("size")) |bytes| {
        return std.fmt.allocPrint(a, "{s}:size={s},mode={o}{s}", .{ path, bytes.string, mode, suffix });
    }
    return std.fmt.allocPrint(a, "{s}:mode={o}{s}", .{ path, mode, suffix });
}

// Config checks duplicate destinations without applying the guest tmpfs
// path restrictions, page budget or mount count to an offline project.
fn configTargets(a: A, service: *Map, check: bool) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    if (service.get("tmpfs")) |list| {
        for (list.array.items) |item| {
            const path = std.mem.sliceTo(item.string, ':');
            if (check and (try seen.getOrPut(a, path)).found_existing) return error.ConflictingMounts;
        }
    }
    const volumes = service.get("volumes") orelse return;
    if (volumes != .array) return error.ExpectedMountList;
    for (volumes.array.items) |*item| {
        if (temporary(item.*)) try normalize(a, item);
        if (!check) continue;
        const path = try @import("resources.zig").mountTarget(a, item.*);
        if ((try seen.getOrPut(a, path)).found_existing) return error.ConflictingMounts;
    }
}

pub fn lower(a: A, service: *Map, behavior: @import("model.zig").LoadBehavior) !?Limits {
    if (!behavior.launch) {
        try configTargets(a, service, behavior.check_consistency);
        return null;
    }
    var paths = std.json.Array.init(a);
    if (service.get("tmpfs")) |list| try paths.appendSlice(list.array.items);
    const initial = paths.items.len;
    if (service.getPtr("volumes")) |volumes| {
        if (volumes.* != .array) return error.ExpectedMountList;
        var kept: usize = 0;
        for (volumes.array.items) |*item| {
            if (temporary(item.*)) {
                try normalize(a, item);
                try paths.append(.{ .string = try longPath(a, item.*) });
                continue;
            }
            volumes.array.items[kept] = item.*;
            kept += 1;
        }
        if (initial != paths.items.len) {
            volumes.array.shrinkRetainingCapacity(kept);
            if (kept == 0) _ = service.orderedRemove("volumes");
            try service.put(a, "tmpfs", .{ .array = paths });
        }
    }
    if (paths.items.len == 0) return null;
    var limits: Limits = .{};
    try parsePaths(&limits, paths.items);
    if (service.contains("secrets") and limits.conflicts("/run/secrets")) return error.SecretMountConflict;
    if (service.get("use_api_socket") != null and service.get("use_api_socket").?.bool and
        limits.conflicts("/var/run/docker.sock")) return error.ConflictingMounts;
    return limits;
}

fn parsePaths(limits: *Limits, paths: []const V) !void {
    for (paths) |item| {
        if (item != .string) return error.UnsupportedTmpfs;
        const pair = std.mem.cutScalar(u8, item.string, ':');
        if (pair) |parts| {
            if (parts[1].len == 0) return error.UnsupportedTmpfs;
            try limits.add(parts[0], parts[1]);
        } else try limits.add(item.string, "");
    }
    try limits.finish();
}

pub fn conflicts(service: Map, path: []const u8) bool {
    const values = service.get("tmpfs") orelse return false;
    for (values.array.items) |item| {
        var pair = std.mem.splitScalar(u8, item.string, ':');
        if (@import("../container/ConfigFile.zig").overlap(path, pair.first())) return true;
    }
    return false;
}

pub fn limitsFor(service: Map, snapshot: @import("wire.zig").Snapshot) !Limits {
    var limits: Limits = .{};
    if (service.get("storage_opt")) |opts| {
        if (!snapshot.storage_size) return error.StorageSizeUnavailable;
        limits.upper = try Limits.storage(opts);
    }
    if (service.get("shm_size")) |bytes| limits.shm = try std.fmt.parseInt(u32, bytes.string, 10);
    if (service.get("tmpfs")) |paths| {
        try parsePaths(&limits, paths.array.items);
        if (limits.count != 0 and !snapshot.tmpfs_targets) return error.TmpfsTargetsUnavailable;
    }
    if (limits.enabled() and !snapshot.mount_limits) return error.MountLimitsUnavailable;
    return limits;
}

pub fn write(writer: *std.json.Stringify, limits: Limits, tmp: bool) !void {
    var buf: [48]u8 = undefined;
    if (tmp) {
        try writer.objectField("Tmpfs");
        try writer.write(Limits.Wire{ .limits = &limits });
    }
    if (limits.shm != Limits.shm_max) {
        try writer.objectField("ShmSize");
        try writer.write(limits.shm);
    }
    if (limits.upper) |size_bytes| {
        try writer.objectField("StorageOpt");
        try writer.write(.{ .size = std.fmt.bufPrint(&buf, "{d}", .{size_bytes}) catch return error.WriteFailed });
    }
}

test "storage requests fail closed on older engines" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snap = @import("wire.zig").Snapshot{ .capacity = 1, .containers = &.{}, .images = &.{}, .volumes = false, .publish = false, .export_path = null, .writable = false };
    var service: Map = .empty;
    try service.put(a, "shm_size", .{ .string = "8388608" });
    try t.expectError(error.MountLimitsUnavailable, limitsFor(service, snap));
    snap.mount_limits = true;
    var storage: Map = .empty;
    try storage.put(a, "size", .{ .string = "32m" });
    try service.put(a, "storage_opt", .{ .object = storage });
    try t.expectError(error.StorageSizeUnavailable, limitsFor(service, snap));
    snap.storage_size = true;
    const result = try limitsFor(service, snap);
    try t.expectEqual(32 << 20, result.upper.?);
    try t.expectEqual(8 << 20, result.shm);
    try t.expectError(error.UnsupportedStorageOption, Limits.storage(.{ .object = .empty }));
}
