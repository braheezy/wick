// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md healthcheck. Docker Compose 5.8.1 config duration spelling.
const std = @import("std");
const Field = @import("compose_fields").Healthcheck;
const health = @import("../container/health.zig");
const Value = std.json.Value;
const Str = []const u8;
const Allocator = std.mem.Allocator;

fn number(raw: Str) !u64 {
    for (raw) |c| if (!std.ascii.isDigit(c)) return error.InvalidHealthNumber;
    return std.fmt.parseInt(u32, raw, 10) catch error.InvalidHealthNumber;
}

fn duration(raw: Str) !u64 {
    var rest = raw;
    var total: u64 = 0;
    for (0..4) |_| {
        const end = std.mem.findNone(u8, rest, "0123456789") orelse
            return error.InvalidHealthDuration;
        const whole = try number(rest[0..end]);
        rest = rest[end..];
        if (rest[0] == '.') {
            const digits = std.mem.findScalar(u8, rest, 's') orelse
                return error.InvalidHealthDuration;
            if (digits < 2 or digits > 4) return error.InvalidHealthDuration;
            total += (try number(rest[1..digits])) * @as(u64, switch (digits) {
                2 => 100,
                3 => 10,
                else => 1,
            });
            rest = rest[digits..];
        }
        const unit: u64 = if (std.mem.startsWith(u8, rest, "ms")) blk: {
            rest = rest[1..];
            break :blk 1;
        } else switch (rest[0]) {
            's' => 1000,
            'm' => 60000,
            'h' => 3600000,
            else => return error.InvalidHealthDuration,
        };
        total += whole * unit;
        if (total > health.max_ms) return error.InvalidHealthDuration;
        rest = rest[1..];
        if (rest.len == 0) return total;
    }
    return error.InvalidHealthDuration;
}

fn format(arena: Allocator, value: u64) !Str {
    if (value == 0) return "0s";
    if (value < 1000) return std.fmt.allocPrint(arena, "{d}ms", .{value});
    var buf: [32]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    if (value >= 3600000) try out.print("{d}h", .{value / 3600000});
    if (value >= 60000) try out.print("{d}m", .{value / 60000 % 60});
    try out.print("{d}", .{value / 1000 % 60});
    if (value % 1000 != 0) {
        var digits: [3]u8 = undefined;
        const frac = try std.fmt.bufPrint(&digits, "{d:0>3}", .{value % 1000});
        try out.print(".{s}", .{std.mem.trimEnd(u8, frac, "0")});
    }
    try out.writeByte('s');
    return arena.dupe(u8, out.buffered());
}

pub fn normalize(arena: Allocator, value: Value, check_consistency: bool) !void {
    if (value != .object) return error.InvalidHealthcheck;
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
            const n = field.array.items.len;
            if (n == 0 or n > 33) return error.InvalidHealthTest;
            for (field.array.items) |arg| if (arg != .string) return error.InvalidHealthTest;
            continue;
        }
        if (field.* != .string) return error.InvalidHealthcheck;
        const raw = field.string;
        switch (option) {
            .@"test" => unreachable,
            .disable => {
                const yes = std.ascii.eqlIgnoreCase(raw, "true");
                if (!yes and !std.ascii.eqlIgnoreCase(raw, "false"))
                    return error.InvalidHealthcheck;
                field.* = .{ .bool = yes };
            },
            .retries => {
                const n = try number(raw);
                if (n == 0 or n > std.math.maxInt(u16)) return error.InvalidHealthNumber;
                field.* = .{ .integer = @intCast(n) };
            },
            .interval, .timeout, .start_period, .start_interval => {
                const n = try duration(raw);
                if (n == 0 and option != .start_period) return error.InvalidHealthDuration;
                field.* = .{ .string = try format(arena, n) };
            },
        }
    }
    const cfg = try config(arena, value.object);
    if (!check_consistency) {
        if (cfg.Test) |args| {
            const first = args[0];
            if (!std.mem.eql(u8, first, "CMD") and !std.mem.eql(u8, first, "CMD-SHELL") and
                !std.mem.eql(u8, first, "NONE")) return;
        }
    }
    _ = try health.Config.resolve(null, cfg);
}

pub fn config(arena: Allocator, map: std.json.ObjectMap) !health.Config {
    var cfg = health.Config{};
    if (map.get("disable")) |flag| {
        if (flag.bool) {
            if (map.contains("test")) return error.InvalidHealthTest;
            return .{ .Test = &.{"NONE"} };
        }
    }
    if (map.get("test")) |cmd| {
        const args = try arena.alloc(Str, cmd.array.items.len);
        for (args, cmd.array.items) |*arg, item| arg.* = item.string;
        cfg.Test = args;
    }
    if (map.get("retries")) |v| cfg.Retries = @intCast(v.integer);
    const fields = .{ "interval", "timeout", "start_period", "start_interval" };
    const names = .{ "Interval", "Timeout", "StartPeriod", "StartInterval" };
    inline for (fields, names) |key, name| {
        if (map.get(key)) |v| @field(cfg, name) = try duration(v.string) * std.time.ns_per_ms;
    }
    return cfg;
}
