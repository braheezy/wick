// Compose spec 2109aa20513b6aa60c40c994b7b1496911734187
// 05-services.md cgroup_parent, cpus, mem_limit and pids_limit.
const std = @import("std");
const Limits = @import("../container/Limits.zig");
const Map = std.json.ObjectMap;
const Value = std.json.Value;

const Field = enum { cpuset, memswap_limit, oom_score_adj, mem_reservation, cpu_shares, mem_limit, cpu_period, cpu_quota, cpus, pids_limit, cgroup_parent };

fn normalizeValue(arena: std.mem.Allocator, field: Field, value: *Value) !void {
    if (value.* != .string) return error.InvalidLimits;
    const raw = value.string;
    value.* = switch (field) {
        .cpuset => value.*,
        .oom_score_adj => blk: {
            const score = try std.fmt.parseInt(i64, raw, 10);
            if (score < -1000 or score > 1000) return error.InvalidLimits;
            break :blk .{ .integer = score };
        },
        .memswap_limit => if (std.mem.eql(u8, raw, "-1")) value.* else .{
            .string = try std.fmt.allocPrint(arena, "{d}", .{try @import("memory_mounts.zig").unitBytes(raw)}),
        },
        .cgroup_parent => blk: {
            _ = try @import("../container/CgroupParent.zig").parse(raw);
            break :blk value.*;
        },
        .mem_limit, .mem_reservation => .{ .string = try std.fmt.allocPrint(arena, "{d}", .{try @import("memory_mounts.zig").unitBytes(raw)}) },
        .pids_limit => .{ .integer = try Limits.pidLimit(raw) },
        .cpu_shares, .cpu_period, .cpu_quota => .{ .integer = try std.fmt.parseInt(i64, raw, 10) },
        .cpus => blk: {
            if (std.mem.findNone(u8, raw, "0123456789.eE+-") != null) return error.InvalidLimits;
            const count = std.fmt.parseFloat(f64, raw) catch return error.InvalidLimits;
            if (!std.math.isFinite(count) or count < 0) return error.InvalidLimits;
            // compose-go v2.17.0 types.ServiceConfig.CPUS is float32.
            // Preserve its shortest decimal spelling in the f64 JSON model.
            const cpu: f32 = @floatCast(count);
            if (!std.math.isFinite(cpu) or (cpu == 0 and count != 0)) return error.InvalidLimits;
            var buffer: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&buffer, "{e}", .{cpu});
            break :blk .{ .float = try std.fmt.parseFloat(f64, text) };
        },
    };
}

// Compose 5.8.1 casts both fields to signed microseconds. The guest
// cgroup v2 CPU controller has no real-time bandwidth controls.
pub fn normalizeRealtime(service: *Map, diagnostic: *@import("model.zig").Diagnostic, launch: bool) !void {
    for ([_][]const u8{ "cpu_rt_period", "cpu_rt_runtime" }) |field| {
        const value = service.getPtr(field) orelse continue;
        diagnostic.field = field;
        if (value.* != .string or std.mem.findScalar(u8, value.string, '_') != null) return error.InvalidLimits;
        const us = std.fmt.parseInt(i64, value.string, 10) catch return error.InvalidLimits;
        if (us == 0) {
            _ = service.orderedRemove(field);
            continue;
        }
        if (launch) return error.UnsupportedRealtimeCpu;
        value.* = .{ .integer = us };
    }
}

test "real-time CPU defaults are omitted and nonzero launch budgets fail" {
    const t = std.testing;
    var service: Map = .empty;
    defer service.deinit(t.allocator);
    var diagnostic: @import("model.zig").Diagnostic = .{};
    for ([_][]const u8{ "cpu_rt_period", "cpu_rt_runtime" }) |key| {
        try service.put(t.allocator, key, .{ .string = "0" });
        try normalizeRealtime(&service, &diagnostic, true);
        try t.expect(!service.contains(key));
        try service.put(t.allocator, key, .{ .string = "100000" });
        try t.expectError(error.UnsupportedRealtimeCpu, normalizeRealtime(&service, &diagnostic, true));
        try normalizeRealtime(&service, &diagnostic, false);
        try t.expectEqual(100000, service.get(key).?.integer);
        _ = service.orderedRemove(key);
    }
}

pub fn normalize(arena: std.mem.Allocator, service: *Map, diagnostic: *@import("model.zig").Diagnostic, launch: bool) !void {
    // compose-go v2.17.0 omits zero swappiness and false OOM disable.
    if (service.get("mem_swappiness")) |v| {
        diagnostic.field = "mem_swappiness";
        if (v != .string or std.mem.findNone(u8, v.string, "0123456789") != null) return error.InvalidLimits;
        const percent = try std.fmt.parseInt(u8, v.string, 10);
        if (percent > 100) return error.InvalidLimits;
        if (percent == 0) {
            _ = service.orderedRemove("mem_swappiness");
        } else service.getPtr("mem_swappiness").?.* = .{ .string = try std.fmt.allocPrint(arena, "{d}", .{percent}) };
    }
    if (service.get("oom_kill_disable")) |v| {
        diagnostic.field = "oom_kill_disable";
        if (try @import("model.zig").serviceBool(.oom_kill_disable, v)) {
            service.getPtr("oom_kill_disable").?.* = .{ .bool = true };
        } else _ = service.orderedRemove("oom_kill_disable");
    }
    if (service.getPtr("umask")) |mask| {
        diagnostic.field = "umask";
        if (mask.* == .null) {
            _ = service.orderedRemove("umask");
        } else mask.* = try parseMask(mask.*);
    }
    if (service.get("ulimits")) |rules| {
        diagnostic.field = "ulimits";
        try normalizeRules(rules, launch);
        if (rules.object.count() == 0) _ = service.orderedRemove("ulimits");
        if (launch) _ = try process(service.*, true);
    }
    inline for (std.meta.tags(Field)) |field| {
        if (service.getPtr(@tagName(field))) |value| {
            diagnostic.field = @tagName(field);
            try normalizeValue(arena, field, value);
            // compose-go v2.17.0 ServiceConfig omits zero resource values.
            const omit = switch (field) {
                .cgroup_parent => value.string.len == 0,
                .mem_limit, .mem_reservation, .memswap_limit => std.mem.eql(u8, value.string, "0"),
                .cpus => value.float == 0,
                .cpuset => value.string.len == 0,
                else => value.integer == 0,
            };
            if (omit) {
                std.debug.assert(service.orderedRemove(@tagName(field)));
            }
        }
    }
}

pub fn resolve(service: Map) !Limits {
    if (service.contains("mem_swappiness")) return error.UnsupportedMemorySwappiness;
    if (service.contains("oom_kill_disable")) return error.UnsupportedOomKillDisable;
    var host = @import("../container/mount.zig").HostConfig{ .NetworkMode = "default" };
    if (service.get("cgroup_parent")) |v| host.CgroupParent = v.string;
    if (service.get("cpuset")) |v| host.CpusetCpus = v.string;
    if (service.get("memswap_limit")) |v| host.MemorySwap = try std.fmt.parseInt(i64, v.string, 10);
    if (service.get("oom_score_adj")) |v| host.OomScoreAdj = v.integer;
    if (service.get("mem_limit")) |v| host.Memory = try std.fmt.parseInt(i64, v.string, 10);
    if (service.get("mem_reservation")) |v| host.MemoryReservation = try std.fmt.parseInt(i64, v.string, 10);
    if (service.get("cpu_shares")) |v| host.CpuShares = v.integer;
    if (service.get("init")) |v| host.Init = v.bool;
    if (service.get("pids_limit")) |v| host.PidsLimit = v.integer;
    if (service.get("cpus")) |v| {
        if (!(v.float >= 0 and v.float <= 1)) return error.InvalidLimits;
        // Compose v5.8.1 pkg/compose/create.go multiplies before widening.
        const cpu: f32 = @floatCast(v.float);
        host.NanoCpus = @intFromFloat(cpu * 1e9);
        if (cpu != 0 and host.NanoCpus == 0) return error.InvalidLimits;
    }
    if (service.get("cpu_period")) |v| host.CpuPeriod = v.integer;
    if (service.get("cpu_quota")) |v| host.CpuQuota = v.integer;
    return Limits.parse(host);
}

test "Compose preserves CPU bandwidth and rejects competing CPU budgets" {
    const t = std.testing;
    var service: Map = .empty;
    defer service.deinit(t.allocator);
    try service.put(t.allocator, "cpu_period", .{ .integer = 100_000 });
    try service.put(t.allocator, "cpu_quota", .{ .integer = 50_000 });
    try t.expectEqual(50_000, (try resolve(service)).cpu_quota_us);
    try service.put(t.allocator, "cpu_quota", .{ .integer = -1 });
    try t.expectEqual(-1, (try resolve(service)).cpu_quota_us);
    for ([_]i64{ -2, 999, Limits.max_quota_us + 1, std.math.maxInt(i64) }) |quota| {
        try service.put(t.allocator, "cpu_quota", .{ .integer = quota });
        try t.expectError(error.InvalidLimits, resolve(service));
    }
    try service.put(t.allocator, "cpu_quota", .{ .integer = 10_000 });
    try service.put(t.allocator, "cpus", .{ .float = 0.1 });
    try t.expectError(error.InvalidLimits, resolve(service));
    _ = service.orderedRemove("cpus");
    try service.put(t.allocator, "cpu_period", .{ .integer = 50_000 });
    try t.expectEqual(50_000, (try resolve(service)).cpu_period_us);
    try service.put(t.allocator, "cpu_quota", .{ .integer = 150_001 });
    var buffer: [32]u8 = undefined;
    try t.expectEqualStrings("150001 50000", try (try resolve(service)).cpuMax(&buffer));
    try service.put(t.allocator, "cpu_quota", .{ .integer = Limits.max_quota_us });
    try t.expectEqual(Limits.max_quota_us, (try resolve(service)).cpu_quota_us);
}

// compose-go v2.17.0 types/types.go UlimitsConfig MarshalJSON omits
// zero members. MarshalYAML restores them, including the scalar zero case.
const Process = @import("../container/ProcessLimits.zig");
pub fn normalizeRules(value: Value, launch: bool) !void {
    try @import("build_options.zig").limits(value, launch);
    for (value.object.values()) |*item| {
        if (item.* == .integer) {
            if (item.integer == 0) item.* = .{ .object = .empty };
            continue;
        }
        for ([_][]const u8{ "soft", "hard" }) |key| {
            if (item.object.get(key).?.integer == 0) _ = item.object.orderedRemove(key);
        }
    }
}

fn parseMask(value: Value) !Value {
    if (value != .string or value.string.len == 0) return error.InvalidUmask;
    const octal = value.string[0] == '0';
    const raw = std.mem.cutPrefix(u8, value.string, "0o") orelse value.string;
    for (raw) |c| if (!std.ascii.isDigit(c)) return error.InvalidUmask;
    const bits = std.fmt.parseInt(u9, raw, if (octal) 8 else 10) catch return error.InvalidUmask;
    return .{ .integer = bits };
}

pub fn bound(item: Value, key: []const u8) i64 {
    if (item == .integer) return item.integer;
    return if (item.object.get(key)) |v| v.integer else 0;
}

pub fn process(service: Map, supported: bool) !Process {
    var result: Process = .{};
    if (service.get("umask")) |mask| result.mask = @intCast(mask.integer);
    if (service.get("ulimits")) |rules| {
        // Stable ordering also keeps the request hash independent of YAML order.
        for (rules.object.keys()) |name| {
            _ = std.meta.stringToEnum(Process.Kind, name) orelse return error.UnsupportedUlimit;
        }
        inline for (std.meta.tags(Process.Kind)) |kind| {
            if (rules.object.get(@tagName(kind))) |item|
                try result.add(.{ .Name = kind, .Soft = bound(item, "soft"), .Hard = bound(item, "hard") });
        }
    }
    if (result.enabled() and !supported) return error.ProcessLimitsUnavailable;
    return result;
}

test "private init needs a PID slot for the application" {
    const t = std.testing;
    var service: Map = .empty;
    defer service.deinit(t.allocator);
    try service.put(t.allocator, "pids_limit", .{ .integer = 1 });
    try service.put(t.allocator, "init", .{ .bool = false });
    _ = try resolve(service);
    try service.put(t.allocator, "init", .{ .bool = true });
    try t.expectError(error.InvalidLimits, resolve(service));
    try service.put(t.allocator, "pids_limit", .{ .integer = 2 });
    _ = try resolve(service);
}

test "Compose accepts scientific CPU counts without silently removing a limit" {
    const t = std.testing;
    var service: Map = .empty;
    defer service.deinit(t.allocator);
    var count = Value{ .string = "1.25e-1" };
    try normalizeValue(t.allocator, .cpus, &count);
    try service.put(t.allocator, "cpus", count);
    try t.expectEqual(125_000_000, (try resolve(service)).nano_cpus);
    count = .{ .string = "0.333333333" };
    try normalizeValue(t.allocator, .cpus, &count);
    try t.expectEqual(0.33333334, count.float);
    try service.put(t.allocator, "cpus", count);
    try t.expectEqual(333_333_344, (try resolve(service)).nano_cpus);
    count = .{ .string = "1e-10" };
    try normalizeValue(t.allocator, .cpus, &count);
    try service.put(t.allocator, "cpus", count);
    try t.expectError(error.InvalidLimits, resolve(service));
}

test "cgroup v2 rejects unsupported memory settings only at launch" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var service: Map = .empty;
    var diagnostic: @import("model.zig").Diagnostic = .{};
    try service.put(a, "mem_swappiness", .{ .string = "101" });
    try t.expectError(error.InvalidLimits, normalize(a, &service, &diagnostic, true));
    try service.put(a, "mem_swappiness", .{ .string = "100" });
    try normalize(a, &service, &diagnostic, true);
    try t.expectError(error.UnsupportedMemorySwappiness, resolve(service));
    try service.put(a, "mem_swappiness", .{ .string = "0" });
    try service.put(a, "oom_kill_disable", .{ .string = "true" });
    try normalize(a, &service, &diagnostic, true);
    try t.expect(!service.contains("mem_swappiness"));
    try t.expectError(error.UnsupportedOomKillDisable, resolve(service));
    try service.put(a, "oom_kill_disable", .{ .string = "false" });
    try normalize(a, &service, &diagnostic, true);
    try t.expect(!(try resolve(service)).enabled());
}
