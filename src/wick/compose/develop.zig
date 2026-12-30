// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187, 22-develop.md
// and schema/$defs/{development,service_hook}. Compose 5.8.1 config renders
// absolute source paths, list patterns and an empty command on unused hooks.
const std = @import("std");
const fields = @import("compose_fields");
const u = @import("../runtime/util.zig");
const Variables = @import("Variables.zig");
const V = u.V;
const A = u.A;
const Str = u.Str;
pub const Action = fields.WatchAction;
pub const rules_max = 128;

pub fn syncs(action: Action) bool {
    return switch (action) {
        .sync, .@"sync+restart", .@"sync+exec" => true,
        .restart, .rebuild => false,
    };
}

fn validate(comptime Field: type, value: *V) !void {
    if (value.* != .object) return error.InvalidDevelop;
    var i = value.object.count();
    while (i > 0) {
        i -= 1;
        const key = value.object.keys()[i];
        if (std.mem.startsWith(u8, key, "x-")) {
            value.object.orderedRemoveAt(i);
        } else if (std.meta.stringToEnum(Field, key) == null) return error.UnknownDevelopField;
    }
}

fn flag(value: *V, key: Str) !void {
    const entry = value.object.getPtr(key) orelse return;
    const raw = try u.str(entry.*);
    if (std.ascii.eqlIgnoreCase(raw, "true")) {
        entry.* = .{ .bool = true };
    } else if (std.ascii.eqlIgnoreCase(raw, "false")) {
        _ = value.object.orderedRemove(key);
    } else return error.ExpectedBoolean;
}

fn patterns(a: A, rule: *V, key: Str) !void {
    const raw = rule.object.getPtr(key) orelse return;
    if (raw.* == .string) {
        var list = std.json.Array.init(a);
        try list.append(raw.*);
        raw.* = .{ .array = list };
    }
    const list = try u.items(raw.*);
    if (list.len > 1024) return error.TooManyPatterns;
    for (list) |item| {
        const pattern = try u.str(item);
        if (pattern.len > 1024 or std.mem.findScalar(u8, pattern, 0) != null) {
            return error.InvalidPattern;
        }
    }
    if (list.len == 0) _ = rule.object.orderedRemove(key);
}

fn hook(a: A, rule: *V, vars: *Variables) !void {
    var item = u.get(rule.*, "exec") orelse {
        var empty = V{ .object = .empty };
        try u.put(a, &empty, "command", .null);
        return u.put(a, rule, "exec", empty);
    };
    try validate(fields.Hook, &item);
    const cmd = item.object.getPtr("command") orelse return error.MissingWatchCommand;
    cmd.* = try @import("command.zig").normalize(a, cmd.*);
    for ([_]Str{ "user", "working_dir" }) |key| {
        if (u.get(item, key)) |v| _ = try u.str(v);
    }
    if (item.object.getPtr("environment")) |env| {
        const pairs = try @import("dotenv.zig").mapping(vars, env.*, false);
        env.* = .{ .object = pairs };
    }
    try flag(&item, "privileged");
    try u.put(a, rule, "exec", item);
}

pub fn rebase(a: A, directory: ?Str, value: V) !void {
    for (try u.list(value, "watch")) |*rule| {
        if (rule.* != .object) return error.InvalidWatchRule;
        const path = rule.object.getPtr("path") orelse return error.MissingWatchPath;
        path.* = try @import("build_config.zig").local(a, directory, path.*);
    }
}

pub fn normalize(a: A, directory: ?Str, value: *V, vars: *Variables, check_consistency: bool) !void {
    if (value.* == .null) value.* = .{ .object = .empty };
    try validate(fields.Develop, value);
    const watch = value.object.getPtr("watch") orelse return;
    if (watch.* != .array or watch.array.items.len > rules_max) return error.InvalidWatchRules;
    try rebase(a, directory, value.*);
    for (watch.array.items) |*rule| {
        try validate(fields.Watch, rule);
        const raw = try u.field(rule.*, "action");
        const action = std.meta.stringToEnum(Action, raw) orelse return error.InvalidWatchAction;
        if (u.get(rule.*, "target")) |target| {
            if ((try u.str(target)).len == 0 and check_consistency) return error.MissingWatchTarget;
        } else if (check_consistency and syncs(action)) return error.MissingWatchTarget;
        try patterns(a, rule, "ignore");
        try patterns(a, rule, "include");
        try flag(rule, "initial_sync");
        try hook(a, rule, vars);
    }
}

// Merged rules preserve order and keep all source paths relative to the
// project, regardless of which override supplied the rule.
test "watch rules merge across files and normalize commands" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const project = try @import("model.zig").normalizeFiles(storage.allocator(), &.{
        \\services:
        \\  app:
        \\    image: alpine
        \\    develop:
        \\      watch:
        \\        - {path: config, action: restart}
        ,
        \\services:
        \\  app:
        \\    develop:
        \\      watch:
        \\        - action: sync+exec
        \\          path: src
        \\          target: /srv
        \\          exec: {command: 'echo "two words"'}
    }, .{ .fallback = "test", .directory = "/project" });
    const app = u.get(u.get(project, "services").?, "app").?;
    const rules = try u.list(u.get(app, "develop").?, "watch");
    try std.testing.expectEqual(2, rules.len);
    try std.testing.expectEqualStrings("restart", try u.field(rules[0], "action"));
    try std.testing.expectEqualStrings("/project/src", try u.field(rules[1], "path"));
    const argv = try u.list(u.get(rules[1], "exec").?, "command");
    try std.testing.expectEqualStrings("two words", try u.str(argv[1]));
}
