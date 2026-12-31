// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187
// 05-services.md env_file and environment. Docker Compose 5.8.1
// config, --env-file and --no-env-resolution.
const std = @import("std");
const Variables = @import("Variables.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const eq = std.mem.eql;

pub fn project(vars: *Variables, directory: Str, files: []const Str) !void {
    if (files.len != 0) {
        for (files) |path| try read(vars, &vars.project, .empty, path, true, "");
        return;
    }
    if (try disabled(vars)) return;
    try readDefault(vars, &vars.project, directory);
    // Compose v5.8.1 cmd/compose/compose.go setEnvWithDotEnv promotes
    // COMPOSE_* before loading the model. A local opt-out therefore keeps
    // the settings used for discovery but drops ordinary interpolation data.
    if (try disabled(vars)) {
        var settings: Map = .empty;
        for (vars.project.keys(), vars.project.values()) |key, value| {
            if (std.mem.startsWith(u8, key, "COMPOSE_")) try settings.put(vars.arena, key, value);
        }
        vars.project = settings;
    }
}

fn disabled(vars: *const Variables) !bool {
    const value = vars.lookup("COMPOSE_DISABLE_ENV_FILE") orelse return false;
    return @import("../compat/parser.zig").parseComposeBool(value) orelse error.InvalidDisableEnvFile;
}

// compose-go v2.17.0 cli/options.go WithEnvFiles skips a directory
// named .env only for implicit discovery. Explicit paths must be files.
fn readDefault(vars: *Variables, dest: *Map, directory: Str) !void {
    const path = try std.fs.path.join(vars.arena, &.{ directory, ".env" });
    const name = try vars.arena.dupeSentinel(u8, path, 0);
    var stat = std.mem.zeroes(std.c.Stat);
    if (std.c.fstatat(std.c.AT.FDCWD, name.ptr, &stat, 0) == 0 and std.c.S.ISDIR(stat.mode)) return;
    try read(vars, dest, .empty, path, false, "");
}

// COMPOSE_FILE can move the project directory. Its .env supplies only
// missing values, below the invocation directory's .env and shell.
pub fn secondary(vars: *Variables, directory: Str) !void {
    if (try disabled(vars)) return;
    var extra: Map = .empty;
    try readDefault(vars, &extra, directory);
    for (extra.keys(), extra.values()) |key, value| {
        if (!vars.project.contains(key)) try vars.project.put(vars.arena, key, value);
    }
}

// Only an omitted include env_file selects the subproject's optional .env.
// The parent environment stays visible while parsing the nested defaults.
pub fn defaults(vars: *Variables, directory: Str, files: []const Str) !Map {
    var env: Map = .empty;
    if (files.len == 0) {
        const path = try std.fs.path.join(vars.arena, &.{ directory, ".env" });
        try read(vars, &env, .empty, path, false, "");
    } else {
        for (files) |path| try read(vars, &env, .empty, path, true, "");
    }
    return env;
}

fn read(vars: *Variables, dest: *Map, explicit: Map, path: Str, required: bool, format: Str) !void {
    const bytes = try fileBytes(vars, path, required) orelse return;
    // compose-go v2.17.0 dotenv/format.go ParseWithFormat. Missing
    // optional files skip parser selection, just like unresolved files.
    const raw = eq(u8, format, "raw");
    if (!raw and format.len != 0 and !eq(u8, format, ".env")) return error.UnsupportedEnvFileFormat;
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
    return readFile(arena, path, limit, true);
}

pub fn readFile(arena: std.mem.Allocator, path: Str, limit: usize, follow: bool) !Str {
    const sdk = @import("c");
    const c = std.c;
    const name = try arena.dupeSentinel(u8, path, 0);
    const fd = sdk.open(name.ptr, sdk.O_RDONLY | sdk.O_CLOEXEC | sdk.O_NOCTTY | sdk.O_NONBLOCK | (if (follow) @as(c_int, 0) else sdk.O_NOFOLLOW));
    if (fd < 0) {
        if (c._errno().* == @backingInt(c.E.NOENT)) return error.FileNotFound;
        return error.OpenEnvFile;
    }
    return readRegular(arena, fd, limit);
}

// Darwin macOS 27.2 SDK sys/fcntl.h, openat with O_RESOLVE_BENEATH
// and O_NOFOLLOW_ANY. Only accept validated relative file names.
pub fn readBeneath(arena: std.mem.Allocator, dir: std.Io.Dir, path: Str, limit: usize) !Str {
    try @import("../container/mount.zig").validateSubpath(path);
    const name = try arena.dupeSentinel(u8, path, 0);
    const fd = std.c.openat(dir.handle, name.ptr, @bitCast(@import("../workspace/Workspace.zig").confined));
    if (fd < 0) return error.InvalidConfigFile;
    return readRegular(arena, fd, limit);
}

fn readRegular(arena: std.mem.Allocator, fd: i32, limit: usize) !Str {
    const c = std.c;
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

// Go unicode.IsSpace (Unicode White_Space), used by kvfile on
// leading whitespace and compose-go on unquoted value suffixes.
pub fn trimWhitespace(text: Str, comptime leading: bool) !Str {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidEnvFile;
    return trimValid(text, leading);
}

fn trimValid(text: Str, comptime leading: bool) Str {
    const view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    var boundary: usize = 0;
    while (it.nextCodepoint()) |cp| {
        const blank = switch (cp) {
            9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
            else => false,
        };
        if (leading and !blank) break;
        if (leading or !blank) boundary = it.i;
    }
    return if (leading) text[boundary..] else text[0..boundary];
}

// Compose v5.8.1 cmd/compose/compose.go rawEnv uses Docker CLI
// pkg/kvfile. Only the first '=' separates the key from its literal value.
fn skipSpace(input: Str) Str {
    var it = std.unicode.Utf8View.initUnchecked(input).iterator();
    var start: usize = 0;
    while (it.nextCodepoint()) |cp| switch (cp) {
        9, 11...13, 32, 0x85, 0xa0 => start = it.i,
        else => break,
    };
    return input[start..];
}

// compose-go v2.17.0 dotenv/parser.go locateKeyName accepts Unicode
// letters and numbers. Interpolation uses a separate ASCII grammar.
fn keyCharacter(cp: u21) bool {
    switch (cp) {
        9, 11...13, 0x85, 0xa0, '_', '.', '-', '[', ']' => return true,
        else => if (cp < 128) return std.ascii.isAlphanumeric(@intCast(cp)),
    }
    const limits = &@import("unicode_generated.zig").boundaries;
    var low: usize = 0;
    var high: usize = limits.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (limits[mid] <= cp) low = mid + 1 else high = mid;
    }
    return low % 2 == 1;
}

fn fileKey(input: Str, raw: bool) !Str {
    const key = if (raw) input else trimValid(input, false);
    if (key.len == 0 or key.len > 256) return error.InvalidEnvKey;
    if (raw) {
        if (std.mem.findAny(u8, key, " \t") != null) return error.InvalidEnvKey;
    } else {
        var it = std.unicode.Utf8View.initUnchecked(key).iterator();
        while (it.nextCodepoint()) |cp| {
            if (!keyCharacter(cp)) return error.InvalidEnvKey;
        }
    }
    return key;
}

fn parse(vars: *Variables, dest: *Map, explicit: Map, input: Str, raw: bool) !void {
    var rest = if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) input[3..] else input;
    // readRegular validates UTF-8. Resume after closing quotes without
    // scanning the remaining physical line again for each assignment.
    var pending: Str = "";
    while (rest.len != 0 or pending.len != 0) {
        if (pending.len == 0) {
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            if (raw and end >= 64 * 1024) return error.EnvFileTooLarge;
            pending = rest[0..end];
            if (!raw and end < rest.len and std.mem.eql(u8, trimValid(pending, true), "export")) return error.InvalidEnvKey;
            rest = rest[@min(end + 1, rest.len)..];
        }
        var line = trimValid(pending, true);
        pending = "";
        if (raw and std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
        if (line.len == 0 or line[0] == '#') continue;
        if (!raw and std.mem.startsWith(u8, line, "export") and line.len > 6 and
            std.mem.findScalar(u8, " \t\r\x0c", line[6]) != null)
            line = skipSpace(line[6..]);
        const sep = std.mem.findAny(u8, line, if (raw) "=" else "=:") orelse line.len;
        const key = try fileKey(line[0..sep], raw);
        const scope = Variables.Scope{ .explicit = explicit, .file = dest.* };
        const text = if (sep == line.len)
            vars.lookup(key) orelse scope.get(key) orelse continue
        else if (raw)
            line[sep + 1 ..]
        else
            try parseValue(vars, scope, line[sep + 1 ..], &rest, &pending);
        if (sep == line.len) try vars.charge(text.len);
        if (dest.count() >= 4096 and !dest.contains(key)) return error.TooManyVariables;
        try dest.put(vars.arena, key, .{ .string = text });
    }
}

// compose-go v2.17.0 dotenv/parser.go expandEscapes strips the
// leading zero before decoding a three-digit octal byte as a rune.
// Short and invalid sequences retain their backslash without that zero.
fn octalEscape(a: std.mem.Allocator, out: *std.ArrayList(u8), tail: Str) !usize {
    var count: usize = 0;
    while (count < 3 and count < tail.len and std.ascii.isDigit(tail[count])) count += 1;
    const digits = tail[0..count];
    const code = if (count == 3) std.fmt.parseInt(u8, digits, 8) catch null else null;
    if (code) |byte| {
        if (byte == 0) return error.InvalidEnvFile;
        var encoded: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(byte, &encoded);
        try out.appendSlice(a, encoded[0..len]);
    } else {
        try out.append(a, '\\');
        try out.appendSlice(a, digits);
    }
    return count;
}

fn parseValue(vars: *Variables, scope: Variables.Scope, input: Str, rest: *Str, pending: *Str) !Str {
    var line = skipSpace(input);
    if (line.len == 0) return "";
    const quote = line[0];
    if (quote != '\'' and quote != '"') {
        // compose-go v2.17.0 dotenv/parser.go extractVarValue cuts
        // at a literal space followed by '#', after leading space removal.
        const end = std.mem.find(u8, line, " #") orelse line.len;
        return vars.expand(try trimWhitespace(line[0..end], false), scope);
    }
    line = line[1..];
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const ch = line[i];
            if (ch == quote) {
                pending.* = line[i + 1 ..];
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
                try out.appendSlice(vars.arena, line[i .. i + 2]);
            } else switch (next) {
                '0' => i += try octalEscape(vars.arena, &out, line[i + 2 ..]),
                'a' => try out.append(vars.arena, 0x07),
                'b' => try out.append(vars.arena, 0x08),
                'f' => try out.append(vars.arena, 0x0c),
                'v' => try out.append(vars.arena, 0x0b),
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
        line = rest.*[0..end];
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

pub fn service(vars: *Variables, service_map: *Map, directory: ?Str, resolve: bool) !void {
    const arena = vars.arena;
    const explicit = if (service_map.get("environment")) |v| try mapping(vars, v, false) else Map.empty;
    var merged: Map = .empty;
    if (service_map.getPtr("env_file")) |files| {
        if (files.* == .array) try @import("merge.zig").uniqueList(arena, &files.array, "env_file");
        const items: []const Value = switch (files.*) {
            .string => &.{files.*},
            .array => files.array.items,
            else => return error.InvalidEnvFile,
        };
        var normalized = std.json.Array.init(arena);
        for (items) |item| {
            var path: ?Str = null;
            var format: Str = "";
            var required = true;
            switch (item) {
                .string => path = item.string,
                .object => |obj| for (obj.keys(), obj.values()) |key, v| {
                    if (v != .string) return error.InvalidEnvFile;
                    const field = std.meta.stringToEnum(@import("compose_fields").EnvFile, key) orelse return error.UnknownEnvFileField;
                    switch (field) {
                        .path => path = v.string,
                        .required => {
                            required = @import("yaml_scalar.zig").boolean(v) orelse return error.InvalidEnvFile;
                        },
                        .format => format = v.string,
                    }
                },
                else => return error.InvalidEnvFile,
            }
            const name = path orelse return error.InvalidEnvFile;
            const source = if (name.len == 0) "" else try vars.paths(directory).path(arena, name);
            if (resolve) {
                if (source.len == 0) {
                    if (required) return error.FileNotFound;
                    continue;
                }
                // A service path is always a regular file, including "-".
                const file = if (eq(u8, source, "-")) "./-" else source;
                try read(vars, &merged, explicit, file, required, format);
            } else {
                var spec: Map = .empty;
                if (source.len != 0) try spec.put(arena, "path", .{ .string = source });
                if (format.len != 0) try spec.put(arena, "format", .{ .string = format });
                if (!required) try spec.put(arena, "required", .{ .bool = false });
                try normalized.append(.{ .object = spec });
            }
        }
        if (resolve or normalized.items.len == 0) {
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
    try t.expectEqualStrings("literal $A\r\nnext", dest.get("C").?.string);
    try t.expectEqualStrings("hash#value", dest.get("D").?.string);
    try t.expectEqualStrings("", dest.get("E").?.string);
    try t.expectEqualStrings("parent", dest.get("HOST").?.string);
    try parse(&vars, &dest, .empty, "A=  '$HOST' # raw  \n", true);
    try t.expectEqualStrings("  '$HOST' # raw  ", dest.get("A").?.string);
    try t.expectError(error.InvalidEnvQuote, parse(&vars, &dest, .empty, "A=\"open", false));
    try t.expectError(error.InvalidEnvKey, parse(&vars, &dest, .empty, "bad key=x", false));
    try t.expectError(error.InvalidEnvQuote, parse(&vars, &dest, .empty, "A='ok' B='open", false));
}

test "dotenv preserves literal hashes and distinguishes raw file keys" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var vars = Variables{ .arena = storage.allocator() };
    var dest: Map = .empty;
    try parse(&vars, &dest, .empty, "A= #literal\nB=x\t#keep # drop\nC[0]=\"\\0123\\0377\\077\"\n", false);
    const t = std.testing;
    try t.expectEqualStrings("#literal", dest.get("A").?.string);
    try t.expectEqualStrings("x\t#keep", dest.get("B").?.string);
    try t.expectEqualStrings("Sÿ\\77", dest.get("C[0]").?.string);
    try parse(&vars, &dest, .empty, "\u{2004}raw:key=\\0123 # keep  \n", true);
    try t.expectEqualStrings("\\0123 # keep  ", dest.get("raw:key").?.string);
    try t.expectError(error.InvalidEnvKey, parse(&vars, &dest, .empty, "BAD =value", true));
    try t.expectError(error.InvalidEnvFile, parse(&vars, &dest, .empty, "BAD=\"\\0000\"", false));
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

test "dotenv Unicode letter and number range boundaries" {
    const limits = &@import("unicode_generated.zig").boundaries;
    try std.testing.expect(limits.len % 2 == 0);
    for (limits[1..], limits[0 .. limits.len - 1]) |next, previous| {
        try std.testing.expect(next > previous);
    }
    for ([_]u21{ 'ª', '²', '½', 'é', '变', 'Ⅶ', '𐐀', 0x33479 }) |cp|
        try std.testing.expect(keyCharacter(cp));
    for ([_]u21{ '©', '«', '×', 0x301, '💜', 0x3347a, 0x10ffff }) |cp|
        try std.testing.expect(!keyCharacter(cp));
}
