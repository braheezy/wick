// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md healthcheck. Docker Compose 5.8.1 config duration spelling.
const std = @import("std");
const Field = @import("compose_fields").Healthcheck;
const health = @import("../container/health.zig");
const Value = std.json.Value;
const Str = []const u8;
const Allocator = std.mem.Allocator;

fn number(text: Str) !i64 {
    const raw = std.mem.cutPrefix(u8, text, "+") orelse text;
    for (raw) |c| if (!std.ascii.isDigit(c)) return error.InvalidHealthNumber;
    return std.fmt.parseInt(i64, raw, 10) catch error.InvalidHealthNumber;
}

const duration = @import("duration.zig");

fn launchTime(ns: i64) !u64 {
    if (ns < 0 or ns > health.max_ms * std.time.ns_per_ms) return error.InvalidHealthDuration;
    if (ns != 0 and ns < std.time.ns_per_ms) return error.InvalidHealthDuration;
    return @intCast(ns);
}

pub fn normalize(arena: Allocator, value: *Value, check_consistency: bool, config_only: bool) !void {
    if (value.* != .object) return error.InvalidHealthcheck;
    var index = value.object.count();
    while (index != 0) {
        index -= 1;
        if (std.mem.startsWith(u8, value.object.keys()[index], "x-")) value.object.orderedRemoveAt(index);
    }
    for (value.object.keys(), value.object.values()) |key, *field| {
        const option = std.meta.stringToEnum(Field, key) orelse
            return error.UnknownHealthField;
        if (option == .@"test") {
            if (field.* == .string) {
                var list = std.json.Array.init(arena);
                try list.append(.{ .string = "CMD-SHELL" });
                try list.append(field.*);
                field.* = .{ .array = list };
            }
            if (field.* != .array) return error.InvalidHealthTest;
            for (field.array.items) |arg| if (arg != .string) return error.InvalidHealthTest;
            continue;
        }
        if (field.* != .string) return error.InvalidHealthcheck;
        const raw = field.string;
        switch (option) {
            .@"test" => unreachable,
            .disable => {
                const disabled = @import("yaml_scalar.zig").boolean(field.*) orelse return error.InvalidHealthcheck;
                field.* = .{ .bool = disabled };
            },
            .retries => {
                const n = try number(raw);
                if (!config_only and n > std.math.maxInt(u16)) return error.InvalidHealthNumber;
                field.* = .{ .integer = n };
            },
            .interval, .timeout, .start_period, .start_interval => {
                const ns = duration.parse(raw) catch return error.InvalidHealthDuration;
                if (!config_only) _ = try launchTime(ns);
                field.* = .{ .string = try duration.format(arena, ns) };
            },
        }
    }
    if (value.object.get("disable")) |disabled| {
        if (!disabled.bool) _ = value.object.orderedRemove("disable");
    }
    // compose-go v2.17.0 loader/validate.go checkServiceHealthCheck
    // validates the keyword. The engine validates the runnable command.
    if (value.object.get("test")) |cmd| {
        const args = cmd.array.items;
        if (args.len == 0) {
            _ = value.object.orderedRemove("test");
        } else if (check_consistency) {
            const first = args[0].string;
            if (!std.mem.eql(u8, first, "CMD") and !std.mem.eql(u8, first, "CMD-SHELL") and
                !std.mem.eql(u8, first, "NONE")) return error.InvalidHealthTest;
        }
    }
    if (!config_only) _ = try health.Config.resolve(null, try config(arena, value.object));
}

// Compose v5.8.1 pkg/compose/convert.go ToMobyHealthCheck.
pub fn config(arena: Allocator, map: std.json.ObjectMap) !health.Config {
    var cfg = health.Config{};
    if (map.contains("start_interval") and !map.contains("start_period")) return error.HealthStartIntervalRequiresStartPeriod;
    if (map.get("disable")) |flag| {
        if (flag.bool) cfg.Test = &.{"NONE"};
    }
    if (cfg.Test == null) if (map.get("test")) |cmd| {
        const args = try arena.alloc(Str, cmd.array.items.len);
        for (args, cmd.array.items) |*arg, item| arg.* = item.string;
        cfg.Test = args;
    };
    if (map.get("retries")) |v| cfg.Retries = std.math.cast(u16, v.integer) orelse return error.InvalidHealthNumber;
    const fields = .{ "interval", "timeout", "start_period", "start_interval" };
    const names = .{ "Interval", "Timeout", "StartPeriod", "StartInterval" };
    inline for (fields, names) |key, name| {
        if (map.get(key)) |v| @field(cfg, name) = try launchTime(try duration.parse(v.string));
    }
    return cfg;
}
