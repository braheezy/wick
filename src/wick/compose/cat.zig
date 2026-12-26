const std = @import("std");
const help = @import("../cli/help.zig");
const Str = []const u8;
const Writer = std.Io.Writer;
const eq = std.mem.eql;
extern "c" fn isatty(fd: c_int) c_int;

pub const Paging = enum { auto, always, never };

pub fn show(arena: std.mem.Allocator, env: std.process.Environ, colors: help.Color, paging: Paging, source: Str, out: *Writer) !void {
    if (isatty(1) != 1) return out.writeAll(source);
    const color = help.useColor(colors, env, 1);
    const page = switch (paging) {
        .always => true,
        .never => false,
        .auto => overflows(source, @import("../runtime/terminal.zig").size()),
    };
    if (!page) return render(out, source, color);
    var buffer: Writer.Allocating = .init(arena);
    try render(&buffer.writer, source, color);
    try paginate(arena, env, buffer.written());
}

// Measure source before inserting ANSI styles. Count a final newline as
// terminating the last row, and account for controls escaped by Paint.span.
fn overflows(source: Str, size: [2]u16) bool {
    const rows, const columns = size;
    std.debug.assert(rows > 0 and columns > 0);
    var used: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (lines.index == null and line.len == 0) break;
        var cells: usize = 0;
        for (line, 0..) |byte, i| {
            if (byte == '\r' and i + 1 == line.len and lines.index != null) break;
            if (byte == '\t') {
                cells += 8 - (cells % columns) % 8;
            } else if (byte < 32 or byte == 127) {
                cells += 4;
            } else if (byte & 0xc0 != 0x80) {
                // Estimate one cell per UTF-8 code point.
                cells += 1;
            }
        }
        used += 1 + (@max(1, cells) - 1) / columns;
        if (used > rows) return true;
    }
    return false;
}

fn paginate(arena: std.mem.Allocator, env: std.process.Environ, bytes: Str) !void {
    // Only the user's pager setting supplies arguments. Never evaluate source as shell input.
    var args: std.ArrayList(Str) = .empty;
    var words = std.mem.tokenizeAny(u8, env.getPosix("PAGER") orelse "", " \t");
    while (words.next()) |word| try args.append(arena, word);
    if (args.items.len == 0) try args.append(arena, "less");
    if (args.items.len == 1 and eq(u8, std.fs.path.basename(args.items[0]), "less"))
        try args.append(arena, "-R");

    var threaded = std.Io.Threaded.init(arena, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = args.items, .stdin = .pipe });
    defer child.kill(io);
    child.stdin.?.writeStreamingAll(io, bytes) catch |err| switch (err) {
        error.BrokenPipe => {}, // The reader can quit before the last page.
        else => return err,
    };
    child.stdin.?.close(io);
    child.stdin = null;
    if (!(try child.wait(io)).success()) return error.PagerFailed;
}

const dim = "\x1b[90m";
const option = "\x1b[38;5;110m";
const variable = "\x1b[38;5;222m";
const network = "\x1b[1;38;5;79m";
const comment = "\x1b[3;38;5;245m";
const host = "\x1b[38;5;215m";
const guest = "\x1b[38;5;80m";
const heading = "\x1b[1;4m";
const image = "\x1b[1;38;5;150m";

fn identity(name: Str) Str {
    const accents = [_]Str{ "\x1b[1;94m", "\x1b[1;95m", "\x1b[1;96m", "\x1b[1;93m", "\x1b[1;92m" };
    return accents[std.hash.Wyhash.hash(0, std.mem.trim(u8, name, "\"'")) % accents.len];
}

const Paint = struct {
    out: *Writer,
    color: bool,

    fn span(self: Paint, style: Str, bytes: Str) !void {
        if (bytes.len == 0) return;
        const styled = self.color and style.len != 0;
        if (styled) try self.out.writeAll(style);
        // Keep untrusted terminal control sequences inert even with NO_COLOR.
        var start: usize = 0;
        for (bytes, 0..) |byte, i| {
            if (byte == '\t' or (byte >= 32 and byte != 127)) continue;
            try self.out.writeAll(bytes[start..i]);
            try self.out.print("\\x{x:0>2}", .{byte});
            start = i + 1;
        }
        try self.out.writeAll(bytes[start..]);
        if (styled) try self.out.writeAll("\x1b[0m");
    }

    fn references(self: Paint, value: Str, kind: Kind) !void {
        var start: usize = 0;
        for (value, 0..) |byte, i| {
            if (std.mem.indexOfScalar(u8, "[], \t", byte) == null) continue;
            const name = value[start..i];
            if (name.len > 0) try self.span(kind.nameStyle(name), name);
            try self.out.writeByte(byte);
            start = i + 1;
        }
        try self.span("", value[start..]);
    }

    fn assignment(self: Paint, item: Str) !void {
        const end = std.mem.indexOfScalar(u8, item, '=') orelse item.len;
        try self.span(variable, item[0..end]);
        try self.span("", item[end..]);
    }

    fn binding(self: Paint, value: Str, port: bool) !void {
        // Split from the right to keep IP addresses and variable defaults together.
        var end = value.len;
        const bare = std.mem.trimEnd(u8, value, "\"'");
        if (!port and (std.mem.endsWith(u8, bare, ":ro") or std.mem.endsWith(u8, bare, ":rw")))
            end = std.mem.lastIndexOfScalar(u8, value, ':').?;
        const split = std.mem.lastIndexOfScalar(u8, value[0..end], ':') orelse
            return self.span(guest, value);
        if (split == 0 or split + 1 == value.len or value[split + 1] == ' ') return self.span("", value);
        try self.span(host, value[0..split]);
        try self.span(dim, ":");
        try self.span(guest, value[split + 1 .. end]);
        try self.span(dim, value[end..]);
    }
};

// Remember the role of each mapping so a service called "environment"
// or a network called "ports" cannot change how its children are painted.
const Kind = enum {
    root,
    options,
    services,
    depends_on,
    networks,
    environment,
    volumes,
    ports,
    secrets,
    configs,

    fn child(parent: Kind, key: Str) Kind {
        if (parent != .root and parent != .options) return .options;
        const name = std.mem.trim(u8, key, " \"'");
        const kind = std.meta.stringToEnum(Kind, name) orelse return .options;
        return if (kind == .root) .options else kind;
    }

    fn nameStyle(parent: Kind, key: Str) Str {
        return switch (parent) {
            .root => heading,
            .networks => network,
            .environment => variable,
            .services, .depends_on, .volumes, .configs, .secrets => identity(key),
            .options, .ports => option,
        };
    }
};

const Frame = struct { indent: usize, kind: Kind };
const Context = struct {
    stack: [32]Frame = @splat(.{ .indent = 0, .kind = .root }),
    depth: usize = 0,

    fn line(self: *Context, paint: Paint, text: Str) !void {
        const body = std.mem.trimStart(u8, text, " \t");
        const indent = text.len - body.len;
        try paint.span("", text[0..indent]);
        if (body.len == 0 or body[0] == '#') return paint.span(comment, body);
        // YAML allows a sequence dash to align with the key introducing it.
        const sequence = std.mem.startsWith(u8, body, "- ");
        while (self.depth > 0) {
            const previous = self.stack[self.depth - 1].indent;
            if (previous < indent or (previous == indent and sequence)) break;
            self.depth -= 1;
        }
        const parent: Kind = if (self.depth == 0) .root else self.stack[self.depth - 1].kind;
        const end = commentStart(body);
        const code = std.mem.trimEnd(u8, body[0..end], " \t");
        try self.entry(paint, indent, parent, code);
        try paint.span(comment, body[code.len..]);
    }

    fn entry(self: *Context, paint: Paint, indent: usize, parent: Kind, code: Str) !void {
        if (std.mem.startsWith(u8, code, "- ")) {
            const item = std.mem.trimStart(u8, code[1..], " \t");
            try paint.span(dim, code[0 .. code.len - item.len]);
            return switch (parent) {
                .networks, .depends_on => paint.span(parent.nameStyle(item), item),
                .environment => paint.assignment(item),
                .ports, .volumes => paint.binding(item, parent == .ports),
                else => paint.span("", item),
            };
        }
        const colon = std.mem.indexOfScalar(u8, code, ':') orelse return paint.span("", code);
        const key = code[0..colon];
        const kind = parent.child(key);
        try paint.span(parent.nameStyle(key), key);
        try paint.span(dim, ":");
        const value = code[colon + 1 ..];
        if (value.len == 0 and self.depth < self.stack.len) {
            self.stack[self.depth] = .{ .indent = indent, .kind = kind };
            self.depth += 1;
        }
        if ((kind == .depends_on or kind == .networks) and std.mem.endsWith(u8, value, "]"))
            return paint.references(value, kind);
        try paint.span(if (parent == .options and eq(u8, key, "image")) image else "", value);
    }
};

fn commentStart(text: Str) usize {
    var quote: u8 = 0;
    var escape = false;
    for (text, 0..) |byte, i| {
        if (escape) {
            escape = false;
        } else if (quote != 0) {
            if (byte == quote) quote = 0;
            escape = quote == '"' and byte == '\\';
        } else if (byte == '"' or byte == '\'') {
            quote = byte;
        } else if (byte == '#' and i > 0 and std.ascii.isWhitespace(text[i - 1])) return i;
    }
    return text.len;
}

fn render(out: *Writer, source: Str, color: bool) !void {
    var context = Context{};
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const crlf = lines.index != null and std.mem.endsWith(u8, line, "\r");
        const text = if (crlf) line[0 .. line.len - 1] else line;
        try context.line(.{ .out = out, .color = color }, text);
        if (lines.index != null) try out.writeByte('\n');
    }
}

test "service accents link definitions to dependencies and bindings show direction" {
    const t = std.testing;
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const source = "services:\n  db:\n  web:\n    depends_on: [db]\n    ports:\n      - 8080:80";
    try render(&out.writer, source, true);
    const db = try std.mem.concat(t.allocator, u8, &.{ identity("db"), "db\x1b[0m" });
    defer t.allocator.free(db);
    try t.expectEqual(2, std.mem.count(u8, out.written(), db));
    try t.expect(std.mem.indexOf(u8, out.written(), host ++ "8080") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), guest ++ "80") != null);
}

test "terminal rendering escapes input controls and tolerates incomplete source" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render(&out.writer, "# \x1b[2J\r\nservices: [", false);
    try std.testing.expectEqualStrings("# \\x1b[2J\nservices: [", out.written());
}

test "paging measures wrapped rows without counting a trailing phantom line" {
    const expect = std.testing.expect;
    const size = [2]u16{ 2, 8 };
    try expect(!overflows("12345678\r\nsecond\n", size));
    try expect(!overflows("1234567890123456", size));
    try expect(overflows("12345678901234567", size));
    try expect(overflows("\n\n\n", size));
    try expect(overflows("\tx\ny", size));
    try expect(overflows("12345\x1b\ny", size));
}

test "user names, options and comments have distinct roles" {
    const t = std.testing;
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try render(&out.writer,
        \\services:
        \\  environment:
        \\    networks: [elastic]
        \\    environment:
        \\      MODE: dev # local
        \\  worker:
        \\    networks:
        \\    - elastic
        \\    environment:
        \\      - MODE=dev
        \\networks:
        \\  elastic:
        \\    driver: bridge
    , true);
    const bytes = out.written();
    try t.expectEqual(3, std.mem.count(u8, bytes, network ++ "elastic"));
    try t.expectEqual(2, std.mem.count(u8, bytes, variable ++ "MODE\x1b[0m"));
    try t.expectEqual(2, std.mem.count(u8, bytes, option ++ "environment"));
    try t.expect(std.mem.indexOf(u8, bytes, option ++ "driver") != null);
    try t.expect(std.mem.indexOf(u8, bytes, comment ++ " # local") != null);
}
