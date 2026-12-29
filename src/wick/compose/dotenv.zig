// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187
// 05-services.md env_file and environment. Docker Compose 5.8.1
// config, --env-file and --no-env-resolution.
const std = @import("std");
const Variables = @import("Variables.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const eq = std.mem.eql;
const space = " \t\r";

pub fn project(vars: *Variables, directory: Str, files: []const Str) !void {
    if (files.len != 0) {
        for (files) |path| try read(vars, &vars.project, .empty, path, true, false);
        return;
    }
    if (vars.lookup("COMPOSE_DISABLE_ENV_FILE")) |flag| {
        if (eq(u8, flag, "1") or std.ascii.eqlIgnoreCase(flag, "true")) return;
    }
    if (vars.lookup("COMPOSE_ENV_FILES")) |paths| {
        var items = std.mem.splitScalar(u8, paths, ',');
        while (items.next()) |path| try read(vars, &vars.project, .empty, path, true, false);
        return;
    }
    const path = try std.fs.path.join(vars.arena, &.{ directory, ".env" });
    try read(vars, &vars.project, .empty, path, false, false);
}

// Only an omitted include env_file selects the subproject's optional .env.
// The parent environment stays visible while parsing the nested defaults.
pub fn defaults(vars: *Variables, directory: Str, files: []const Str) !Map {
    var env: Map = .empty;
    if (files.len == 0) {
        const path = try std.fs.path.join(vars.arena, &.{ directory, ".env" });
        try read(vars, &env, .empty, path, false, false);
    } else {
        for (files) |path| try read(vars, &env, .empty, path, true, false);
    }
    return env;
}

fn read(vars: *Variables, dest: *Map, explicit: Map, path: Str, required: bool, raw: bool) !void {
    const bytes = try fileBytes(vars, path, required) orelse return;
    try parse(vars, dest, explicit, bytes, raw);
}

// Compose 5.8.1 resolves label files against earlier labels and the
// current file. Never substitute host or project secrets into metadata.
pub fn labels(vars: *Variables, dest: *Map, path: Str) !void {
    const bytes = try fileBytes(vars, path, true) orelse unreachable;
    var isolated = Variables{
        .arena = vars.arena,
        .project = dest.*,
        .output_left = vars.output_left,
        .warnings_left = vars.warnings_left,
    };
    var entries: Map = .empty;
    try parse(&isolated, &entries, .empty, bytes, false);
    vars.output_left = isolated.output_left;
    vars.warnings_left = isolated.warnings_left;
    for (entries.keys(), entries.values()) |key, value| try dest.put(vars.arena, key, value);
}

fn fileBytes(vars: *Variables, path: Str, required: bool) !?Str {
    if (path.len == 0 or eq(u8, path, "-") or std.mem.findAny(u8, path, "\r\n\x00") != null)
        return error.InvalidEnvFile;
    if (vars.files_left == 0) return error.TooManyEnvFiles;
    vars.files_left -= 1;
    // Share the input bytes, never the expansion. Each service can
    // supply different overrides for references within the same file.
    const bytes = if (vars.files.get(path)) |cached| cached.string else blk: {
        const data = readText(vars.arena, path, vars.input_left) catch |err| {
            if (!required and err == error.FileNotFound) return null;
            return err;
        };
        try vars.files.put(vars.arena, path, .{ .string = data });
        break :blk data;
    };
    if (bytes.len > vars.input_left) return error.EnvFileTooLarge;
    vars.input_left -= bytes.len;
    return bytes;
}

// Darwin macOS 27.2 SDK sys/fcntl.h. Check the opened file itself,
// using O_NONBLOCK so a FIFO cannot stall project evaluation.
pub fn readText(arena: std.mem.Allocator, path: Str, limit: usize) !Str {
    const sdk = @import("c");
    const c = std.c;
    const name = try arena.dupeSentinel(u8, path, 0);
    const fd = sdk.open(name.ptr, sdk.O_RDONLY | sdk.O_CLOEXEC | sdk.O_NOCTTY | sdk.O_NONBLOCK);
    if (fd < 0) {
        if (c._errno().* == @backingInt(c.E.NOENT)) return error.FileNotFound;
        return error.OpenEnvFile;
    }
    defer _ = c.close(fd);
    var stat: c.Stat = undefined;
    if (c.fstat(fd, &stat) != 0 or !c.S.ISREG(stat.mode)) return error.InvalidEnvFile;
    const size = std.math.cast(usize, stat.size) orelse return error.InvalidEnvFile;
    if (size > @min(limit, 256 * 1024)) return error.EnvFileTooLarge;
    const bytes = try arena.alloc(u8, size + 1);
    const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
    const io = std.Io.Threaded.global_single_threaded.io();
    if (try file.readPositionalAll(io, bytes, 0) != size) return error.EnvFileChanged;
    if (!std.unicode.utf8ValidateSlice(bytes[0..size]) or std.mem.findScalar(u8, bytes[0..size], 0) != null)
        return error.InvalidEnvFile;
    return bytes[0..size];
}

fn parse(vars: *Variables, dest: *Map, explicit: Map, input: Str, raw: bool) !void {
    var rest = if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) input[3..] else input;
    while (rest.len != 0) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        var line = std.mem.trimStart(u8, rest[0..end], space);
        rest = rest[@min(end + 1, rest.len)..];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len == 0 or line[0] == '#') continue;
        if (!raw and (std.mem.startsWith(u8, line, "export ") or std.mem.startsWith(u8, line, "export\t")))
            line = std.mem.trimStart(u8, line[7..], space);
        const sep = std.mem.findAny(u8, line, if (raw) "=" else "=:") orelse line.len;
        const key = std.mem.trimEnd(u8, line[0..sep], space);
        if (key.len == 0 or key.len > 256) return error.InvalidEnvKey;
        for (key) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.' and ch != '-') return error.InvalidEnvKey;
        }
        const scope = Variables.Scope{ .explicit = explicit, .file = dest.* };
        const text = if (sep == line.len)
            vars.lookup(key) orelse scope.get(key) orelse continue
        else if (raw)
            line[sep + 1 ..]
        else
            try parseValue(vars, scope, line[sep + 1 ..], &rest);
        if (sep == line.len) try vars.charge(text.len);
        if (dest.count() >= 4096 and !dest.contains(key)) return error.TooManyVariables;
        try dest.put(vars.arena, key, .{ .string = text });
    }
}

fn parseValue(vars: *Variables, scope: Variables.Scope, input: Str, rest: *Str) !Str {
    var line = std.mem.trimStart(u8, input, space);
    if (line.len == 0) return "";
    const quote = line[0];
    if (quote != '\'' and quote != '"') {
        for (line, 0..) |ch, i| {
            if (ch == '#' and ((i == 0 and line.len != input.len) or (i != 0 and std.ascii.isWhitespace(line[i - 1])))) {
                line = line[0..i];
                break;
            }
        }
        return vars.expand(std.mem.trimEnd(u8, line, space), scope);
    }
    line = line[1..];
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const ch = line[i];
            if (ch == quote) {
                const suffix = std.mem.trimStart(u8, line[i + 1 ..], space);
                if (suffix.len != 0 and suffix[0] != '#') return error.InvalidEnvQuote;
                return if (quote == '\'') out.items else vars.expand(out.items, scope);
            }
            if (ch != '\\' or i + 1 == line.len) {
                try out.append(vars.arena, ch);
                continue;
            }
            const next = line[i + 1];
            if (next == quote) {
                try out.append(vars.arena, quote);
            } else if (quote == '\'') {
                try out.append(vars.arena, ch);
                continue;
            } else switch (next) {
                'n' => try out.append(vars.arena, '\n'),
                't' => try out.append(vars.arena, '\t'),
                'r' => try out.append(vars.arena, '\r'),
                '\\' => try out.append(vars.arena, '\\'),
                '$' => try out.appendSlice(vars.arena, "$$"),
                else => try out.appendSlice(vars.arena, line[i .. i + 2]),
            }
            i += 1;
        }
        if (rest.len == 0) return error.InvalidEnvQuote;
        try out.append(vars.arena, '\n');
        const end = std.mem.findScalar(u8, rest.*, '\n') orelse rest.len;
        line = std.mem.trimEnd(u8, rest.*[0..end], "\r");
        rest.* = rest.*[@min(end + 1, rest.len)..];
    }
}

// CLI/build mappings can inherit a value by name. An unresolved service
// key unsets the image default. Unresolved build arguments are omitted.
pub fn mapping(vars: *Variables, value: Value, omit_unresolved: bool) !Map {
    var result: Map = .empty;
    const count = switch (value) {
        .object => value.object.count(),
        .array => value.array.items.len,
        else => return error.InvalidEnvironment,
    };
    for (0..count) |i| {
        var key: Str = undefined;
        var v: Value = .null;
        if (value == .object) {
            key = value.object.keys()[i];
            v = value.object.values()[i];
            if (v != .string and v != .null) return error.InvalidEnvironment;
        } else {
            const item = value.array.items[i];
            if (item != .string) return error.InvalidEnvironment;
            key = std.mem.sliceTo(item.string, '=');
            if (key.len != item.string.len) v = .{ .string = item.string[key.len + 1 ..] };
        }
        if (key.len == 0 or std.mem.findScalar(u8, key, '=') != null) return error.InvalidEnvKey;
        if (v == .null) {
            if (vars.lookup(key)) |text| {
                try vars.charge(text.len);
                v = .{ .string = text };
            } else if (omit_unresolved) {
                _ = result.orderedRemove(key);
                continue;
            }
        }
        try result.put(vars.arena, key, v);
    }
    return result;
}

// Docker Compose v5.8.1 cmd/compose/run.go getEnvironment and
// cmd/compose/exec.go runExec. Run drops unresolved CLI names, while exec
// retains them as removal entries. Files fill only absent command keys.
pub fn command(vars: *Variables, args: []const Str, files: []const Str, exec: bool) !Map {
    var list = std.json.Array.init(vars.arena);
    for (args) |arg| try list.append(.{ .string = arg });
    var resolved = try mapping(vars, .{ .array = list }, !exec);
    if (resolved.count() > 64) return error.TooManyVariables;
    for (files) |path| {
        const bytes = try fileBytes(vars, path, true) orelse unreachable;
        // Compose-go v2.17.0 dotenv.ParseWithLookup: previously selected
        // command values take priority over current file values. Do not
        // let an env-from-file reference import unrelated host/project data.
        var isolated = Variables{
            .arena = vars.arena,
            .project = resolved,
            .output_left = vars.output_left,
            .warnings_left = vars.warnings_left,
        };
        var entries: Map = .empty;
        try parse(&isolated, &entries, .empty, bytes, false);
        vars.output_left = isolated.output_left;
        vars.warnings_left = isolated.warnings_left;
        for (entries.keys(), entries.values()) |key, value| {
            if (resolved.contains(key)) continue;
            if (resolved.count() == 64) return error.TooManyVariables;
            try resolved.put(vars.arena, key, value);
        }
    }
    return resolved;
}

pub fn service(vars: *Variables, service_map: *Map, directory: Str, resolve: bool) !void {
    const arena = vars.arena;
    const explicit = if (service_map.get("environment")) |v| try mapping(vars, v, false) else Map.empty;
    var merged: Map = .empty;
    if (service_map.get("env_file")) |files| {
        const items: []const Value = switch (files) {
            .string => &.{files},
            .array => files.array.items,
            else => return error.InvalidEnvFile,
        };
        var normalized = std.json.Array.init(arena);
        for (items) |item| {
            var path: Str = "";
            var raw = false;
            var required = true;
            switch (item) {
                .string => path = item.string,
                .object => |obj| for (obj.keys(), obj.values()) |key, v| {
                    if (v != .string) return error.InvalidEnvFile;
                    const field = std.meta.stringToEnum(@import("compose_fields").EnvFile, key) orelse return error.UnknownEnvFileField;
                    switch (field) {
                        .path => path = v.string,
                        .required => {
                            if (std.ascii.eqlIgnoreCase(v.string, "false")) required = false else if (!std.ascii.eqlIgnoreCase(v.string, "true")) return error.InvalidEnvFile;
                        },
                        .format => {
                            if (!eq(u8, v.string, "raw")) return error.UnsupportedEnvFileFormat;
                            raw = true;
                        },
                    }
                },
                else => return error.InvalidEnvFile,
            }
            if (path.len == 0 or eq(u8, path, "-")) return error.InvalidEnvFile;
            const absolute = try std.fs.path.resolveAlloc(arena, &.{ directory, path });
            if (resolve) {
                try read(vars, &merged, explicit, absolute, required, raw);
            } else {
                var spec: Map = .empty;
                try spec.put(arena, "path", .{ .string = absolute });
                if (raw) try spec.put(arena, "format", .{ .string = "raw" });
                if (!required) try spec.put(arena, "required", .{ .bool = false });
                try normalized.append(.{ .object = spec });
            }
        }
        if (resolve) {
            _ = service_map.orderedRemove("env_file");
        } else try service_map.put(arena, "env_file", .{ .array = normalized });
    }
    for (explicit.keys(), explicit.values()) |key, v| try merged.put(arena, key, v);
    if (merged.count() == 0) {
        _ = service_map.orderedRemove("environment");
    } else try service_map.put(arena, "environment", .{ .object = merged });
}

test "dotenv quoting, BOM, CRLF, inheritance, raw mode and invalid input" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var vars = Variables{ .arena = storage.allocator() };
    try vars.project.put(vars.arena, "HOST", .{ .string = "parent" });
    var dest: Map = .empty;
    try parse(&vars, &dest, .empty, "\xef\xbb\xbfexport A=one\r\nB=\"$A\\n$HOST\" # ok\r\n" ++
        "C='literal $A\r\nnext'\r\nD=hash#value # comment\nE=\nHOST\n", false);
    const t = std.testing;
    try t.expectEqualStrings("one\nparent", dest.get("B").?.string);
    try t.expectEqualStrings("literal $A\nnext", dest.get("C").?.string);
    try t.expectEqualStrings("hash#value", dest.get("D").?.string);
    try t.expectEqualStrings("", dest.get("E").?.string);
    try t.expectEqualStrings("parent", dest.get("HOST").?.string);
    try parse(&vars, &dest, .empty, "A=  '$HOST' # raw  \n", true);
    try t.expectEqualStrings("  '$HOST' # raw  ", dest.get("A").?.string);
    try t.expectError(error.InvalidEnvQuote, parse(&vars, &dest, .empty, "A=\"open", false));
    try t.expectError(error.InvalidEnvKey, parse(&vars, &dest, .empty, "bad key=x", false));
    try t.expectError(error.InvalidEnvQuote, parse(&vars, &dest, .empty, "A='ok'junk", false));
}

test "shared env files expand independently and service values stay local" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var vars = Variables{ .arena = storage.allocator() };
    try vars.files.put(vars.arena, "/shared", .{ .string = "REF=$LOCAL\nFROM_FILE=yes\n" });
    const raw =
        \\services:
        \\  a: {image: alpine, environment: [LOCAL=one], env_file: shared}
        \\  b: {image: alpine, environment: [LOCAL=two], env_file: shared}
        \\  c: {image: alpine, environment: ["REF=${FROM_FILE:-absent}"]}
    ;
    const result = try @import("model.zig").normalize(vars.arena, raw, .{ .fallback = "test", .variables = &vars });
    const services = result.object.get("services").?.object;
    for (services.values(), [_]Str{ "one", "two", "absent" }) |item, expected| {
        const merged = item.object.get("environment").?.object;
        try std.testing.expectEqualStrings(expected, merged.get("REF").?.string);
    }
}

test "command environment files fill absent values without importing unrelated project inputs" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var vars = Variables{ .arena = storage.allocator() };
    try vars.project.put(vars.arena, "FROM_PROJECT", .{ .string = "project" });
    try vars.project.put(vars.arena, "PRIVATE", .{ .string = "unrequested" });
    try vars.files.put(vars.arena, "first", .{ .string = "FROM_PROJECT=ignored\nVALUE=one\nREF=$FROM_PROJECT/$VALUE\nPRIVATE_REF=$PRIVATE\nEMPTY=file\n" });
    try vars.files.put(vars.arena, "second", .{ .string = "VALUE=two\nSECOND=$VALUE\n" });
    const resolved = try command(&vars, &.{ "FROM_PROJECT", "MISSING", "EMPTY=" }, &.{ "first", "second" }, false);
    try t.expectEqualStrings("project", resolved.get("FROM_PROJECT").?.string);
    try t.expectEqualStrings("one", resolved.get("VALUE").?.string);
    try t.expectEqualStrings("project/one", resolved.get("REF").?.string);
    try t.expectEqualStrings("one", resolved.get("SECOND").?.string);
    try t.expectEqualStrings("", resolved.get("PRIVATE_REF").?.string);
    try t.expectEqualStrings("", resolved.get("EMPTY").?.string);
    try t.expect(!resolved.contains("MISSING"));
    try t.expect(!resolved.contains("PRIVATE"));
    const exec = try command(&vars, &.{ "FROM_PROJECT", "MISSING=before", "MISSING", "EMPTY=" }, &.{}, true);
    try t.expect(exec.get("MISSING").? == .null);
    try t.expectEqualStrings("", exec.get("EMPTY").?.string);
}
