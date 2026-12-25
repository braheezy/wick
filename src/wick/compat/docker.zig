// Adapt Docker CLI v29.10.2 Cobra paths to Wick's existing argv handlers.
// The invocation arena owns the canonical argv. Values borrow original argv.
const std = @import("std");
const schema = @import("flags.zig");
const Scanner = @import("parser.zig").Docker;
const Text = [:0]const u8;
const Args = []const Text;
const Invocation = @This();

handler: schema.Handler,
target: schema.Command,
args: Args,

pub fn parse(arena: std.mem.Allocator, args: Args) !Invocation {
    const matched = try Scanner.resolve(.global, args);
    if (matched.handler == .unsupported) try Scanner.reject(matched);
    const target = schema.tables[@backingInt(matched.command)].target;
    // Buildx accepts a superset of the legacy Docker build options.
    if (matched.handler == .build) return .{ .handler = .build, .target = target, .args = args[args.len - matched.rest.len - 1 ..] };
    var argv: std.ArrayList(Text) = .empty;
    const path = @tagName(target);
    if (std.mem.findScalar(u8, path, ' ')) |space| {
        try argv.append(arena, try arena.dupeSentinel(u8, path[0..space], 0));
        try argv.append(arena, path[space + 1 ..]);
    } else try argv.append(arena, path);

    var scanner = Scanner.init(matched.command, matched.rest);
    while (try scanner.next()) |token| {
        if (token.id) |id| {
            try argv.append(arena, try std.fmt.allocPrintSentinel(arena, "--{s}", .{@tagName(id)}, 0));
            if (!token.boolean) try argv.append(arena, token.value);
        } else {
            // Never reinterpret a literal after -- as a handler flag.
            if (token.value.len > 1 and token.value[0] == '-') return error.Usage;
            try argv.append(arena, token.value);
            if (!scanner.table.interspersed) {
                try argv.appendSlice(arena, scanner.rest);
                break;
            }
        }
    }
    return .{ .handler = matched.handler, .target = target, .args = argv.items };
}

test "Docker aliases canonicalize before handler dispatch" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Text{ "ls", "list", "ps" }) |alias| {
        const result = try parse(arena.allocator(), &.{ "container", alias, "-aq", "-fstatus=running" });
        try t.expectEqual(.ps, result.target);
        try t.expectEqualStrings("ps", result.args[0]);
        try t.expectEqualStrings("--all", result.args[1]);
        try t.expectEqualStrings("--quiet", result.args[2]);
        try t.expectEqualStrings("--filter", result.args[3]);
        try t.expectEqualStrings("status=running", result.args[4]);
    }
    const image = try parse(arena.allocator(), &.{ "image", "remove", "-f", "old" });
    try t.expectEqual(.rmi, image.target);
    const ctx = try parse(arena.allocator(), &.{ "context", "list" });
    try t.expectEqual(.offline, ctx.handler);
    try t.expectEqualStrings("ls", ctx.args[1]);
}

test "Docker process arguments never enter the host flag scanner" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try parse(arena.allocator(), &.{
        "container", "run", "-it", "--name=demo", "alpine", "echo", "--gpus", "--", "-d",
    });
    const expected: Args = &.{ "run", "--interactive", "--tty", "--name", "demo", "alpine", "echo", "--gpus", "--", "-d" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |a, b| try t.expectEqualStrings(a, b);
}

test "unregistered commands fail before engine startup and reject invalid syntax" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Args{
        &.{ "run", "--gpus", "all", "alpine" },
        &.{ "swarm", "init" },
        &.{ "stack", "up", "--compose-file", "demo.yml", "demo" },
        &.{ "container", "update", "--memory=128m", "app" },
        &.{ "push", "demo" },
        &.{ "--host", "tcp://example", "ps" },
    }) |args| try t.expectError(error.NotYetSupported, parse(arena.allocator(), args));
    for ([_]Args{
        &.{"unknown"},
        &.{ "network", "bogus" },
        &.{ "context", "ls", "--bogus" },
        &.{ "swarm", "init", "--advertise-addr" },
        &.{ "rm", "--", "--force" },
    }) |args| try t.expectError(error.Usage, parse(arena.allocator(), args));
}
