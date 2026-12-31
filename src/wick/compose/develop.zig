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
    if (@import("yaml_scalar.zig").boolean(entry.*) orelse return error.ExpectedBoolean) {
        entry.* = .{ .bool = true };
    } else _ = value.object.orderedRemove(key);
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
    try normalizeHook(a, &item, vars);
    try u.put(a, rule, "exec", item);
}

pub fn lifecycle(a: A, value: V, vars: *Variables, config_only: bool) !void {
    if (value != .array or value.array.items.len > rules_max) return error.InvalidServiceHooks;
    for (value.array.items) |*spec| {
        try normalizeHook(a, spec, vars);
        if (!config_only) _ = try @import("hooks.zig").command(a, spec.*);
    }
}

fn normalizeHook(a: A, item: *V, vars: *Variables) !void {
    try validate(fields.Hook, item);
    const cmd = item.object.getPtr("command") orelse return error.MissingWatchCommand;
    cmd.* = try @import("command.zig").normalize(a, cmd.*);
    for ([_]Str{ "user", "working_dir" }) |key| {
        if (u.get(item.*, key)) |v| _ = try u.str(v);
    }
    if (item.object.getPtr("environment")) |env| {
        const pairs = try @import("dotenv.zig").mapping(vars, env.*, false);
        env.* = .{ .object = pairs };
    }
    try flag(item, "privileged");
}

// compose-go v2.17.0 paths.absSymbolicLink and utils.ResolveSymbolicLink.
// Only config renders a resolved prefix. Runtime Watch keeps the original
// path for its no-follow checks. The leaf need not exist yet.
fn displayPath(a: A, source: Str) !Str {
    if (!std.fs.path.isAbsolute(source)) return source;
    if (source.len >= std.Io.Dir.max_path_bytes or std.mem.findScalar(u8, source, 0) != null) return error.InvalidWatchPath;
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    var components = std.mem.tokenizeScalar(u8, source, '/');
    while (components.next() != null) {
        const end = components.index;
        const prefix = source[0..end];
        const stat = cwd.statFile(io, prefix, .{ .follow_symlinks = false }) catch return source;
        if (stat.kind != .sym_link) continue;
        const resolved = try cwd.realPathFileAlloc(io, prefix, a);
        return std.mem.concat(a, u8, &.{ resolved, source[end..] });
    }
    return source;
}

pub fn rebase(a: A, base: @import("paths.zig").Base, value: V, display: bool) !void {
    const rules = try u.list(value, "watch");
    if (rules.len > rules_max) return error.InvalidWatchRules;
    for (rules) |*rule| {
        if (rule.* != .object) return error.InvalidWatchRule;
        const path = rule.object.getPtr("path") orelse return error.MissingWatchPath;
        path.* = try @import("build_config.zig").local(a, base, path.*);
        if (display and base.directory != null) path.string = try displayPath(a, path.string);
    }
}

pub fn normalize(a: A, directory: ?Str, value: *V, vars: *Variables, check_consistency: bool, display: bool) !void {
    if (value.* == .null) value.* = .{ .object = .empty };
    try validate(fields.Develop, value);
    const watch = value.object.getPtr("watch") orelse return;
    if (watch.* != .array or watch.array.items.len > rules_max) return error.InvalidWatchRules;
    try rebase(a, vars.paths(directory), value.*, display);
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

test "legacy watch extensions merge before canonical fields and file overrides" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const project = try @import("model.zig").normalizeFiles(storage.allocator(), &.{
        \\services:
        \\  app:
        \\    image: alpine
        \\    develop: {watch: [{action: restart, path: config}]}
        \\    x-develop:
        \\      watch: [{action: sync, path: src, target: /src, x-initialSync: true}]
        ,
        \\services:
        \\  app:
        \\    x-develop:
        \\      watch: [{action: sync, path: lib, target: /lib, x-initialSync: true, initial_sync: false}]
    }, .{ .fallback = "test", .directory = "/project" });
    const app = u.get(u.get(project, "services").?, "app").?;
    try std.testing.expect(u.get(app, "x-develop") == null);
    const rules = try u.list(u.get(app, "develop").?, "watch");
    try std.testing.expectEqual(3, rules.len);
    try std.testing.expectEqualStrings("/project/src", try u.field(rules[0], "path"));
    try std.testing.expect(u.get(rules[0], "initial_sync").?.bool);
    try std.testing.expectEqualStrings("restart", try u.field(rules[1], "action"));
    try std.testing.expect(u.get(rules[2], "initial_sync") == null);
}
