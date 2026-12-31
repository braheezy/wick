// compose-go v2.17.0 types/jobs.go and schema/compose-spec.json,
// $defs/job and schedule. Compose v5.8.1 falls back to a one-off
// service for explicit runs against Engine v1.52.
const std = @import("std");
const V = std.json.Value;
const Map = std.json.ObjectMap;
const A = std.mem.Allocator;
const Str = []const u8;
const eq = std.mem.eql;

pub fn fields(job: Map) !void {
    for ([_]Str{ "deploy", "develop", "restart", "scale", "attach", "container_name", "provider", "links", "external_links", "pre_start", "post_start", "pre_stop" }) |key| {
        if (job.contains(key)) return error.InvalidJobField;
    }
}

fn schedule(a: A, entry: *V, raw: bool) !void {
    if (entry.* == .string) {
        var row: Map = .empty;
        try row.put(a, "cron", entry.*);
        entry.* = .{ .object = row };
    }
    if (entry.* != .object or !entry.object.contains("cron")) return error.InvalidJobSchedule;
    for (entry.object.keys(), entry.object.values()) |key, field| {
        if (std.mem.startsWith(u8, key, "x-")) continue;
        if (field != .string) return error.InvalidJobSchedule;
        if (eq(u8, key, "cron") or eq(u8, key, "timezone")) continue;
        if (eq(u8, key, "concurrency")) {
            if (!raw and !eq(u8, field.string, "forbid") and !eq(u8, field.string, "queue")) return error.InvalidJobSchedule;
        } else if (eq(u8, key, "missed_fires")) {
            if (!raw and !eq(u8, field.string, "skip") and !eq(u8, field.string, "one")) return error.InvalidJobSchedule;
        } else return error.InvalidJobSchedule;
    }
}

fn manual(value: V) !bool {
    return @import("yaml_scalar.zig").boolean(value) orelse error.InvalidJobTrigger;
}

pub fn triggers(a: A, job: *Map, raw: bool) !V {
    const value = job.get("triggers") orelse return error.MissingJobTriggers;
    if (value != .object or (!value.object.contains("manual") and !value.object.contains("schedule"))) return error.InvalidJobTrigger;
    for (value.object.keys(), value.object.values()) |key, *field| {
        if (eq(u8, key, "manual")) {
            if (!raw) {
                const allowed = try manual(field.*);
                field.* = .{ .bool = allowed };
            }
        } else if (eq(u8, key, "schedule")) {
            if (field.* != .array) return error.InvalidJobSchedule;
            for (field.array.items) |*entry| try schedule(a, entry, raw);
        } else if (!std.mem.startsWith(u8, key, "x-")) return error.InvalidJobTrigger;
    }
    _ = job.orderedRemove("triggers");
    return value;
}
