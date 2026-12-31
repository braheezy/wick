// Docker CLI v29.10.2 and Compose v5.8.1, pflag flag.go parseLongArg/parseSingleShortArg.
// Tokens borrow argv or static defaults. Each step consumes an argument or a short flag.
const std = @import("std");
pub const Diagnostic = @import("Diagnostic.zig");
pub const Docker = Parser(@import("flags.zig"), false);
pub const Compose = Parser(@import("compose/flags.zig"), true);
const Text = [:0]const u8;
const Args = []const [:0]const u8;
// Compose v5.8.1 pflag bool.go uses strconv.ParseBool. Canonicalize
// boolean tokens only, preserving strings and the guest argv verbatim.
fn composeBoolean(raw: Text) Text {
    const value = parseComposeBool(raw) orelse return raw;
    return if (value) "true" else "false";
}

pub fn parseComposeBool(raw: []const u8) ?bool {
    for ([_]Text{ "1", "t", "T", "TRUE", "True", "true" }) |yes| {
        if (std.mem.eql(u8, raw, yes)) return true;
    }
    for ([_]Text{ "0", "f", "F", "FALSE", "False", "false" }) |no| {
        if (std.mem.eql(u8, raw, no)) return false;
    }
    return null;
}

fn Parser(comptime schema: type, comptime compose: bool) type {
    return struct {
        const Token = struct { id: ?schema.Flag = null, boolean: bool = false, value: [:0]const u8 };
        const Scanner = @This();

        table: schema.Table,
        rest: Args,
        short: [:0]const u8 = "",
        positional: bool = false,
        check_support: bool = true,
        diagnostic: ?*Diagnostic = null,

        pub const Match = struct {
            command: schema.Command,
            handler: schema.Handler,
            rest: Args,
        };

        // Every edge consumes one argument. Resolve aliases in the current scope only.
        pub fn resolve(root: schema.Command, args: Args, diagnostic: ?*Diagnostic) !Match {
            var command = root;
            var rest = args;
            while (rest.len != 0) {
                const children = schema.tables[@backingInt(command)].children;
                if (children.len == 0 or std.mem.startsWith(u8, rest[0], "-")) break;
                for (children) |child| {
                    if (!std.mem.eql(u8, child.name, rest[0])) continue;
                    command = child.command;
                    if (diagnostic) |d| d.path = @tagName(command);
                    rest = rest[1..];
                    break;
                } else {
                    if (diagnostic) |d| d.record(.unknown_command, rest[0], 0);
                    return error.Usage;
                }
            }
            const table = schema.tables[@backingInt(command)];
            return .{ .command = command, .handler = table.handler, .rest = rest };
        }

        pub fn reject(match: Match, diagnostic: ?*Diagnostic) !noreturn {
            var scanner = init(match.command, match.rest).reportTo(diagnostic);
            scanner.check_support = match.command == .global;
            if (diagnostic) |d| d.record(.command, "", 0);
            // Help is a frontend option, absent from some upstream tables.
            if (match.rest.len == 1 and @import("../cli/help.zig").flag(match.rest[0]))
                return error.NotYetSupported;
            while (try scanner.next() != null) {}
            return error.NotYetSupported;
        }

        pub fn init(command: schema.Command, args: Args) Scanner {
            return .{ .table = schema.tables[@backingInt(command)], .rest = args };
        }

        pub fn reportTo(self: Scanner, diagnostic: ?*Diagnostic) Scanner {
            var scanner = self;
            scanner.diagnostic = diagnostic;
            return scanner;
        }

        pub fn next(self: *Scanner) !?Token {
            if (self.short.len != 0) return try self.shorthand();
            if (self.rest.len == 0) return null;
            const arg = self.take();
            if (compose and self.table.handler != .cp and !self.positional and std.mem.eql(u8, arg, "-")) return error.Usage;
            if (self.positional or arg.len < 2 or arg[0] != '-') {
                self.positional = self.positional or !self.table.interspersed;
                return .{ .value = arg };
            }
            if (arg[1] != '-') {
                self.short = arg[1..];
                return try self.shorthand();
            }
            if (arg.len == 2) {
                self.positional = true;
                if (self.rest.len == 0) return null;
                return .{ .value = self.take() };
            }
            const raw = std.mem.sliceTo(arg[2..], '=');
            // cmd/compose/{exec,run}.go normalize the legacy spelling.
            // Docker Compose 5.8.1 cmd/compose/down.go normalizes --volume.
            const key = if (compose and std.mem.eql(u8, raw, "no-TTY"))
                "no-tty"
            else if (compose and self.table.handler == .down and std.mem.eql(u8, raw, "volume"))
                "volumes"
            else
                raw;
            for (self.table.flags) |spec| {
                if (std.mem.eql(u8, key, @tagName(spec.id))) {
                    return try self.option(spec, arg[2 + raw.len ..], 0);
                }
            }
            if (self.diagnostic) |d| d.record(.unknown_flag, arg[0 .. 2 + raw.len], 0);
            return error.Usage;
        }

        fn take(self: *Scanner) [:0]const u8 {
            const arg = self.rest[0];
            self.rest = self.rest[1..];
            return arg;
        }

        fn shorthand(self: *Scanner) !Token {
            const key = self.short[0];
            self.short = self.short[1..];
            for (self.table.flags) |spec| {
                if (spec.short == 0 or spec.short != key) continue;
                if (spec.kind == .boolean and !std.mem.startsWith(u8, self.short, "=")) {
                    return self.option(spec, "", key);
                }
                const suffix = self.short;
                self.short = "";
                return self.option(spec, suffix, key);
            }
            if (self.diagnostic) |d| d.record(.unknown_flag, "", key);
            return error.Usage;
        }

        fn option(self: *Scanner, spec: schema.Spec, suffix: [:0]const u8, short: u8) !Token {
            const raw = if (suffix.len != 0)
                if (suffix[0] == '=') suffix[1..] else suffix
            else if (spec.kind == .boolean)
                "true"
            else if (spec.implicit.len != 0)
                spec.implicit
            else if (self.rest.len != 0)
                self.take()
            else {
                if (self.diagnostic) |d| d.record(.missing, @tagName(spec.id), short);
                return error.Usage;
            };
            if (self.check_support and !spec.handled) {
                if (self.diagnostic) |d| d.record(.flag, @tagName(spec.id), short);
                return error.NotYetSupported;
            }
            const value = if (compose and spec.kind == .boolean) composeBoolean(raw) else raw;
            if (spec.kind == .boolean and !std.mem.eql(u8, value, "true")) {
                if (!std.mem.eql(u8, value, "false")) {
                    if (self.diagnostic) |d| d.record(.boolean, @tagName(spec.id), short);
                    return error.Usage;
                }
                if (self.check_support and !spec.allow_false) {
                    if (self.diagnostic) |d| d.record(.negative, @tagName(spec.id), short);
                    return error.NotYetSupported;
                }
            }
            return .{ .id = spec.id, .boolean = spec.kind == .boolean, .value = value };
        }

        // Instantiate only for handlers using typed options. The arena owns repeated
        // values and positional lists. Strings borrow argv, including custom pflag values.
        fn fieldType(kind: schema.Kind) type {
            return switch (kind) {
                .boolean => ?bool,
                .signed => ?i64,
                .unsigned => ?u64,
                .real => ?f64,
                .many => std.ArrayList(Text),
                .text => ?Text,
            };
        }

        pub fn Options(comptime command: schema.Command) type {
            @setEvalBranchQuota(10000);
            const specs = schema.tables[@backingInt(command)].flags;
            var names: [specs.len][:0]const u8 = undefined;
            var types: [specs.len]type = undefined;
            for (specs, 0..) |spec, i| {
                names[i] = @tagName(spec.id);
                types[i] = fieldType(spec.kind);
            }
            return @Struct(.auto, null, &names, &types, &@splat(.{}));
        }

        pub fn parse(comptime command: schema.Command, arena: std.mem.Allocator, args: Args, positionals: *std.ArrayList(Text)) !Options(command) {
            return parseReporting(command, arena, args, positionals, null);
        }

        pub fn parseReporting(comptime command: schema.Command, arena: std.mem.Allocator, args: Args, positionals: *std.ArrayList(Text), diagnostic: ?*Diagnostic) !Options(command) {
            @setEvalBranchQuota(30000);
            const specs = comptime schema.tables[@backingInt(command)].flags;
            // SAFETY: The loop initializes every field from the same specs as Options.
            var options: Options(command) = undefined;
            inline for (specs) |spec| {
                @field(options, @tagName(spec.id)) = if (spec.kind == .many) .empty else null;
            }
            var scanner = init(command, args).reportTo(diagnostic);
            while (try scanner.next()) |token| {
                const id = token.id orelse {
                    try positionals.append(arena, token.value);
                    continue;
                };
                inline for (specs) |spec| {
                    if (id == spec.id) {
                        const field = &@field(options, @tagName(spec.id));
                        switch (spec.kind) {
                            .many => try field.append(arena, token.value),
                            .boolean => field.* = std.mem.eql(u8, token.value, "true"),
                            .text => field.* = token.value,
                            .signed => field.* = std.fmt.parseInt(i64, token.value, 10) catch return error.Usage,
                            .unsigned => field.* = std.fmt.parseInt(u64, token.value, 10) catch return error.Usage,
                            .real => field.* = std.fmt.parseFloat(f64, token.value) catch return error.Usage,
                        }
                    }
                }
            }
            return options;
        }
    };
}

test "every Docker and Compose command has a typed option struct" {
    @setEvalBranchQuota(200000);
    inline for (.{ @import("flags.zig"), @import("compose/flags.zig") }, .{ Docker, Compose }) |schema, scanner| {
        inline for (schema.tables, 0..) |table, i| {
            const command: schema.Command = @fromBackingInt(@intCast(i));
            const fields = @typeInfo(scanner.Options(command)).@"struct".field_names;
            try std.testing.expectEqual(table.flags.len, fields.len);
        }
    }
}

test "every command edge, alias and local or inherited flag resolves in scope" {
    inline for (.{ @import("flags.zig"), @import("compose/flags.zig") }, .{ Docker, Compose }) |schema, scanner| {
        for (schema.tables, 0..) |table, i| {
            const command: schema.Command = @fromBackingInt(@intCast(i));
            for (table.children) |child| {
                const result = try scanner.resolve(command, &.{child.name}, null);
                try std.testing.expectEqual(child.command, result.command);
            }
            for (table.flags) |spec| {
                var storage: [128]u8 = undefined;
                const name = try std.fmt.bufPrintSentinel(&storage, "--{s}", .{@tagName(spec.id)}, 0);
                try checkSpelling(scanner, command, spec, name);
                if (spec.kind == .boolean and spec.handled) {
                    const arg = try std.fmt.bufPrintSentinel(&storage, "--{s}=false", .{@tagName(spec.id)}, 0);
                    var scan = scanner.init(command, &.{arg});
                    if (spec.allow_false) {
                        try std.testing.expectEqualStrings("false", (try scan.next()).?.value);
                    } else {
                        try std.testing.expectError(error.NotYetSupported, scan.next());
                    }
                }
                if (spec.short != 0) {
                    const short = [_:0]u8{ '-', spec.short };
                    try checkSpelling(scanner, command, spec, &short);
                }
            }
        }
    }
}

fn checkSpelling(comptime S: type, command: anytype, spec: anytype, name: Text) !void {
    var scanner = S.init(command, &.{ name, "sample" });
    errdefer std.log.warn("{s} {s}", .{ @tagName(command), name });
    if (!spec.handled) {
        try std.testing.expectError(error.NotYetSupported, scanner.next());
        scanner = S.init(command, &.{ name, "sample" });
        scanner.check_support = false;
    }
    const token = (try scanner.next()).?;
    try std.testing.expectEqual(spec.id, token.id.?);
    const expected = if (spec.kind == .boolean) "true" else if (spec.implicit.len != 0) spec.implicit else "sample";
    try std.testing.expectEqualStrings(expected, token.value);
}

test "typed fields preserve repeated values, absent options and integer values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var positionals: std.ArrayList(Text) = .empty;
    const options = try Compose.parse(.exec, arena.allocator(), &.{
        "--index=2", "-TeA=1", "--env", "B=2", "api", "echo", "--index=3",
    }, &positionals);
    try t.expectEqual(@as(?i64, 2), options.index);
    try t.expect(options.@"no-tty".? and options.user == null);
    try t.expectEqualStrings("A=1", options.env.items[0]);
    try t.expectEqualStrings("B=2", options.env.items[1]);
    try t.expectEqualStrings("--index=3", positionals.items[2]);
}
