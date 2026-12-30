// Docker Engine API v1.52 SystemInfo, SystemVersion and object inspection.
// Render field paths without evaluating arbitrary template code.
const std = @import("std");
const client = @import("../client.zig");
const Str = []const u8;
const Value = std.json.Value;
const A = std.mem.Allocator;
const eq = std.mem.eql;
const Kind = enum { container, image, network, volume };
const release = @import("release").version;

fn lookup(value: Value, path: Str) !Value {
    if (eq(u8, path, ".")) return value;
    var fields = std.mem.splitScalar(u8, std.mem.cutPrefix(u8, path, ".") orelse return error.UnsupportedFormat, '.');
    var current = value;
    while (fields.next()) |key| {
        if (current != .object) return error.InvalidField;
        current = current.object.get(key) orelse return error.InvalidField;
    }
    return current;
}

fn expression(out: *std.Io.Writer, value: Value, field: Str) !void {
    if (std.mem.cutPrefix(u8, field, "len ")) |path| {
        const v = try lookup(value, path);
        const count = switch (v) {
            .array => v.array.items.len,
            .object => v.object.count(),
            .string => v.string.len,
            .null => 0,
            else => return error.InvalidField,
        };
        return out.print("{d}", .{count});
    }
    if (std.mem.cutPrefix(u8, field, "(index ")) |rest| {
        const close = std.mem.findScalar(u8, rest, ')') orelse return error.UnsupportedFormat;
        var parts = std.mem.tokenizeScalar(u8, rest[0..close], ' ');
        const array = try lookup(value, parts.next() orelse return error.InvalidField);
        const index = try std.fmt.parseInt(usize, parts.next() orelse return error.InvalidField, 10);
        if (array != .array or index >= array.array.items.len or parts.next() != null) return error.InvalidField;
        const result = try lookup(array.array.items[index], rest[close + 1 ..]);
        return if (result == .string) out.writeAll(result.string) else std.json.Stringify.value(result, .{}, out);
    }
    const json = std.mem.cutPrefix(u8, field, "json ");
    const result = try lookup(value, json orelse field);
    if (json == null and result == .string) return out.writeAll(result.string);
    return std.json.Stringify.value(result, .{}, out);
}

pub fn render(out: *std.Io.Writer, value: Value, template: Str) !void {
    if (eq(u8, template, "json")) return std.json.Stringify.value(value, .{}, out);
    var rest = template;
    while (std.mem.indexOf(u8, rest, "{{")) |i| {
        try out.writeAll(rest[0..i]);
        rest = rest[i + 2 ..];
        const end = std.mem.indexOf(u8, rest, "}}") orelse return error.UnsupportedFormat;
        try expression(out, value, std.mem.trim(u8, rest[0..end], " "));
        rest = rest[end + 2 ..];
    }
    try out.writeAll(rest);
}

fn object(a: A, r: *client.Response, path: Str, kind: ?Kind, name: Str, size: bool) !Str {
    if (name.len == 0 or name[0] == '-' or std.mem.indexOfAny(u8, name, "?#&%") != null) return error.InvalidName;
    for (std.enums.values(Kind)) |k| {
        if (kind != null and kind.? != k) continue;
        const suffix: Str = if (k == .container or k == .image) "/json" else "";
        const query = if (size and k == .container) "?size=1" else "";
        const route = try std.fmt.allocPrint(a, "/{s}s/{s}{s}{s}", .{
            @tagName(k), name, suffix, query,
        });
        return r.request(path, "GET", route, 200) catch |err| {
            if (kind == null and r.status == 404) continue;
            return err;
        };
    }
    return error.ObjectNotFound;
}

pub fn run(a: A, path: Str, r: *client.Response, argv: []const Str) !void {
    var kind = std.meta.stringToEnum(Kind, argv[0]);
    const args = if (kind != null) argv[1..] else argv;
    var template: ?Str = null;
    var size = false;
    var names: std.ArrayList(Str) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "-")) {
            try names.append(a, arg);
            continue;
        }
        if (kind == .container) {
            if (eq(u8, arg, "--size") or eq(u8, arg, "--size=false")) {
                size = eq(u8, arg, "--size");
                continue;
            }
        }
        const key = std.mem.sliceTo(arg, '=');
        const v = if (key.len < arg.len) arg[key.len + 1 ..] else blk: {
            i += 1;
            if (i == args.len) return error.MissingValue;
            break :blk args[i];
        };
        if (eq(u8, key, "--format") or eq(u8, key, "-f")) {
            template = v;
        } else if (eq(u8, key, "--type") and kind == null) {
            kind = std.meta.stringToEnum(Kind, v) orelse return error.InvalidType;
        } else return error.InvalidOption;
    }
    var output: std.Io.Writer.Allocating = .init(a);
    const out = &output.writer;
    if (eq(u8, args[0], "inspect")) {
        if (names.items.len == 0) return error.MissingTarget;
        if (template == null) try out.writeByte('[');
        for (names.items, 0..) |name, n| {
            const data = try object(a, r, path, kind, name, size);
            if (n != 0) try out.writeByte(if (template == null) ',' else '\n');
            if (template) |pattern| {
                try render(out, try std.json.parseFromSliceLeaky(Value, a, data, .{}), pattern);
            } else try out.writeAll(data);
        }
        if (template == null) try out.writeByte(']');
    } else {
        if (names.items.len != 0) return error.InvalidArguments;
        const version = eq(u8, args[0], "version");
        const data = try r.request(path, "GET", if (version) "/version" else "/info", 200);
        const value = try std.json.parseFromSliceLeaky(Value, a, data, .{});
        var wrapper: Value = .{ .object = .empty };
        if (version) {
            try wrapper.object.put(a, "Server", value);
            try wrapper.object.put(a, "Client", try std.json.parseFromSliceLeaky(Value, a, "{\"Version\":\"" ++ release ++ "\"}", .{}));
        }
        const summary: Str = if (version)
            "Wick {{.Client.Version}}\nEngine {{.Server.Version}} ({{.Server.Os}}/{{.Server.Arch}})"
        else
            "Wick {{.ServerVersion}} ({{.OSType}}/{{.Architecture}})\n" ++
                "CPUs: {{.NCPU}}\nMemory (bytes): {{.MemTotal}}\n" ++
                "Containers: {{.Containers}} ({{.ContainersRunning}} running, " ++
                "{{.ContainersPaused}} paused, {{.ContainersStopped}} stopped)\nImages: {{.Images}}";
        try render(out, if (version) wrapper else value, template orelse summary);
    }
    try out.writeByte('\n');
    try client.writeAll(1, output.written());
}
