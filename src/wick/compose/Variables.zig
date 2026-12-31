// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 12-interpolation.md, 04-version-and-name.md. Docker Compose 5.8.1.
// All slices borrow the command arena or the process environment. Resolve
// only requested names. Never copy the host environment into a service.
const std = @import("std");
const Variables = @This();
const Str = []const u8;
const Value = std.json.Value;
const Map = std.json.ObjectMap;

arena: std.mem.Allocator,
host: ?std.process.Environ = null,
project: Map = .empty,
defaults: []const Map = &.{},
files: Map = .empty,
project_name: ?Str = null,
interpolate: bool = true,
working_directory: ?Str = null,
files_left: usize = 256,
input_left: usize = 2 * 1024 * 1024,
output_left: usize = 4 * 1024 * 1024,
warnings_left: usize = 16,

pub const Scope = struct {
    explicit: Map = .empty,
    file: Map = .empty,

    pub fn get(self: Scope, key: Str) ?Str {
        if (self.explicit.get(key)) |v| if (v == .string) return v.string;
        if (self.file.get(key)) |v| return v.string;
        return null;
    }
};

pub fn home(self: *const Variables) Str {
    const host = self.host orelse return "";
    return host.getPosix("HOME") orelse "";
}

pub fn paths(self: *const Variables, directory: ?Str) @import("paths.zig").Base {
    return .{ .directory = directory, .home = self.home() };
}

pub fn lookup(self: *const Variables, key: Str) ?Str {
    if (std.mem.eql(u8, key, "COMPOSE_PROJECT_NAME")) {
        if (self.project_name) |name| return name;
    }
    if (self.host) |host| if (host.getPosix(key)) |text| return text;
    if (std.mem.eql(u8, key, "PWD")) {
        if (self.working_directory) |path| return path;
    }
    if (self.project.get(key)) |v| return v.string;
    for (self.defaults) |scope| if (scope.get(key)) |v| return v.string;
    return null;
}

// Compose supplies the current directory when the shell does not set PWD.
// Resolve it before dotenv parsing so nested expressions see the same value.
pub fn resolveWorkingDirectory(self: *Variables) !void {
    if (self.host) |host| if (host.getPosix("PWD") != null) return;
    const c = @import("c");
    const cwd = c.realpath(".", null) orelse return error.ProjectDirectory;
    defer c.free(cwd);
    self.working_directory = try self.arena.dupe(u8, std.mem.span(cwd));
}

// Docker Compose v5.8.1 cmd/compose/config.go prints the project environment
// in lexical key order. Explicitly requested output can include secrets.
pub fn writeEnvironment(self: *const Variables, out: *std.Io.Writer) !void {
    var environment = try (self.host orelse std.process.Environ.empty).createMap(self.arena);
    defer environment.deinit();
    for (self.project.keys(), self.project.values()) |key, value| {
        if (!environment.contains(key)) try environment.put(key, value.string);
    }
    if (self.project_name) |name| try environment.put("COMPOSE_PROJECT_NAME", name);
    if (self.working_directory) |path| try environment.put("PWD", path);
    const keys = try self.arena.dupe(Str, environment.keys());
    std.mem.sort(Str, keys, {}, less);
    for (keys) |key| try out.print("{s}={s}\n", .{ key, environment.get(key).? });
}

fn less(_: void, left: Str, right: Str) bool {
    return std.mem.lessThan(u8, left, right);
}

fn start(c: u8) bool {
    return c == '_' or std.ascii.isAlphabetic(c);
}

pub fn charge(self: *Variables, len: usize) !void {
    if (len > self.output_left) return error.ExpansionTooLarge;
    self.output_left -= len;
}

fn put(self: *Variables, out: *std.ArrayList(u8), bytes: Str) !void {
    try self.charge(bytes.len);
    try out.appendSlice(self.arena, bytes);
}

pub fn expand(self: *Variables, input: Str, scope: Scope) !Str {
    if (std.mem.findScalar(u8, input, '$') == null) return input;
    var out: std.ArrayList(u8) = .empty;
    try self.expandInto(input, scope, &out, 0);
    return out.items;
}

// Bound nesting separately from YAML depth. Only expand the selected arm.
// Values from the environment are data, never templates to parse again.
fn expandInto(self: *Variables, input: Str, scope: Scope, out: *std.ArrayList(u8), depth: u8) anyerror!void {
    if (depth >= 16) return error.InterpolationTooDeep;
    var rest = input;
    while (std.mem.findScalar(u8, rest, '$')) |pos| {
        try self.put(out, rest[0..pos]);
        rest = rest[pos + 1 ..];
        if (rest.len == 0 or (!start(rest[0]) and rest[0] != '{')) {
            try self.put(out, "$");
            if (rest.len != 0 and rest[0] == '$') rest = rest[1..];
            continue;
        }
        const braced = rest[0] == '{';
        if (braced) rest = rest[1..];
        if (rest.len == 0 or !start(rest[0])) return error.InvalidInterpolation;
        var n: usize = 1;
        while (n < rest.len and (start(rest[n]) or std.ascii.isDigit(rest[n]))) n += 1;
        const key = rest[0..n];
        rest = rest[n..];
        const value = self.lookup(key) orelse scope.get(key);
        if (!braced or std.mem.startsWith(u8, rest, "}")) {
            if (braced) rest = rest[1..];
            if (value) |text| {
                try self.put(out, text);
            } else if (self.host != null and self.warnings_left != 0) {
                self.warnings_left -= 1;
                std.debug.print("wick compose: {s} is unset, using an empty string\n", .{key});
            }
            continue;
        }
        const colon = std.mem.startsWith(u8, rest, ":");
        if (colon) rest = rest[1..];
        if (rest.len == 0 or std.mem.findScalar(u8, "-+?", rest[0]) == null) return error.InvalidInterpolation;
        const op = rest[0];
        rest = rest[1..];
        var nesting: usize = 0;
        const end = for (rest, 0..) |c, i| {
            if (c == '{') nesting += 1;
            if (c == '}') {
                if (nesting == 0) break i;
                nesting -= 1;
            }
        } else return error.InvalidInterpolation;
        const word = rest[0..end];
        rest = rest[end + 1 ..];
        const set = value != null and (!colon or value.?.len != 0);
        if (op == '?' and !set) {
            if (self.host != null) {
                std.debug.print("wick compose: required variable {s} is missing", .{key});
                if (word.len != 0) std.debug.print(" ({f})", .{std.zig.fmtString(word)});
                std.debug.print("\n", .{});
            }
            return error.RequiredVariable;
        }
        if ((op == '-' and !set) or (op == '+' and set)) {
            try self.expandInto(word, scope, out, depth + 1);
        } else if (op != '+') try self.put(out, value.?);
    }
    try self.put(out, rest);
}

// YAML is bounded to 16 levels by parse.zig. Mapping keys are literal.
// Config is the last consumer and escapes dollars for another Compose read.
pub fn transform(self: *Variables, value: *Value, comptime config: bool) anyerror!void {
    if (!self.interpolate) return;
    switch (value.*) {
        .string => |text| {
            if (std.mem.findScalar(u8, text, '$') == null) return;
            value.string = if (config) try std.mem.replaceOwned(u8, self.arena, text, "$", "$$") else try self.expand(text, .{});
        },
        .array => |array| for (array.items) |*child| try self.transform(child, config),
        .object => |object| for (object.values()) |*child| try self.transform(child, config),
        else => {},
    }
}

test "empty, missing, nested, required and literal interpolation" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var vars = Variables{ .arena = storage.allocator() };
    try vars.project.put(vars.arena, "A", .{ .string = "" });
    try vars.project.put(vars.arena, "B", .{ .string = "$A" });
    const cases = [_]struct { Str, Str }{
        .{ "$A/$MISSING/$B", "//$A" },
        .{ "${A:-fallback}/${A-fallback}", "fallback/" },
        .{ "${A+yes}/${A:+yes}/${B:+yes}", "yes//yes" },
        .{ "${MISSING:-${A:-${B}}}", "$A" },
        .{ "${B:-${MISSING:?oops}}", "$A" },
        .{ "$$A $1 $$$$ $${B}", "$A $1 $$ ${B}" },
        .{ "${A?ok}", "" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], try vars.expand(case[0], .{}));
    try std.testing.expectError(error.RequiredVariable, vars.expand("${A:?missing}", .{}));
    try std.testing.expectError(error.RequiredVariable, vars.expand("${X?missing}", .{}));
    try std.testing.expectError(error.InvalidInterpolation, vars.expand("${A", .{}));
    vars.output_left = 1;
    try std.testing.expectError(error.ExpansionTooLarge, vars.expand("$B", .{}));
}
