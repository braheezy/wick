// ECMA-48 §8.3.117 SGR. Only insert styles around complete tokens.
// The caller bounds each fragment to 8 KiB and supplies disjoint scratch space.
const std = @import("std");
const Str = []const u8;
const Writer = std.Io.Writer;
const starts = std.mem.startsWith;
const bold = "\x1b[1m";
const dim = "\x1b[2m";
const red = "\x1b[31m";
const green = "\x1b[32m";
const yellow = "\x1b[33m";
const blue = "\x1b[34m";
const magenta = "\x1b[35m";
const cyan = "\x1b[36m";

const Rule = struct { phrase: Str, style: Str, package: bool = false };
const rules = [_]Rule{
    .{ .phrase = "go: downloading", .style = cyan, .package = true },
    .{ .phrase = "go: added", .style = green, .package = true },
    .{ .phrase = "Downloaded", .style = cyan, .package = true },
    .{ .phrase = "Resolved", .style = cyan },
    .{ .phrase = "Prepared", .style = blue },
    .{ .phrase = "Installed", .style = green },
    .{ .phrase = "Audited", .style = dim },
    .{ .phrase = "Requirement already satisfied:", .style = dim, .package = true },
    .{ .phrase = "Using cached", .style = dim, .package = true },
    .{ .phrase = "CACHED", .style = dim },
    .{ .phrase = "Collecting", .style = cyan, .package = true },
    .{ .phrase = "Downloading", .style = cyan, .package = true },
    .{ .phrase = "Installing collected packages:", .style = blue, .package = true },
    .{ .phrase = "Installing", .style = blue, .package = true },
    .{ .phrase = "Unpacking", .style = blue, .package = true },
    .{ .phrase = "Setting up", .style = blue, .package = true },
    .{ .phrase = "Compiling", .style = blue, .package = true },
    .{ .phrase = "Successfully installed", .style = green, .package = true },
    .{ .phrase = "Finished", .style = green },
    .{ .phrase = "OK:", .style = green },
};

pub fn render(buf: []u8, payload: Str) Str {
    const body = std.mem.cutSuffix(u8, payload, "\r") orelse payload;
    if (!std.unicode.utf8ValidateSlice(body)) return payload;
    for (body, 0..) |c, i| {
        if (std.ascii.isControl(c) and c != '\t') return payload;
        if (c == 0xc2 and body[i + 1] < 0xa0) return payload;
    }
    var out = Writer.fixed(buf);
    paint(&out, body) catch return payload;
    out.writeAll(payload[body.len..]) catch return payload;
    return out.buffered();
}

fn mark(out: *Writer, style: Str, text: Str) !void {
    try out.writeAll(style);
    try out.writeAll(text);
    try out.writeAll("\x1b[0m");
}

fn paint(out: *Writer, body: Str) !void {
    var rest = std.mem.trimStart(u8, body, " \t");
    try out.writeAll(body[0 .. body.len - rest.len]);
    if (starts(u8, rest, "{") or starts(u8, rest, "[{")) return json(out, rest);
    var http = false;
    var at_start = true;
    var package = false;
    while (rest.len > 0) {
        const n = fieldLen(rest);
        const word = rest[0..n];
        if (n == 0) {
            try out.writeByte(rest[0]);
            rest = rest[1..];
            continue;
        }
        const match = if (at_start) action(rest) else null;
        if (at_start and prefix(word)) {
            try mark(out, dim, word);
        } else if (match) |rule| {
            try mark(out, rule.style, rule.phrase);
            package = rule.package;
            rest = rest[rule.phrase.len..];
            at_start = false;
            continue;
        } else {
            const value = std.mem.trim(u8, word, "\"");
            const code = if (http) status(value) else null;
            if (method(value)) {
                http = true;
                try mark(out, bold, word);
            } else if (code) |style| {
                try mark(out, style, word);
                http = false;
            } else {
                if (starts(u8, value, "HTTP/")) http = true;
                try token(out, word, package);
            }
            package = false;
            at_start = false;
        }
        rest = rest[n..];
    }
}

fn prefix(word: Str) bool {
    if (std.mem.eql(u8, word, "npm")) return true;
    if (word[0] == '(' and word[word.len - 1] == ')') {
        return std.mem.findScalar(u8, word, '/') != null;
    }
    return timestamp(word);
}

fn timestamp(word: Str) bool {
    if (word.len < 8 or !std.ascii.isDigit(word[0])) return false;
    return (word.len >= 10 and word[4] == '-' and word[7] == '-') or
        (word.len == 8 and word[2] == ':' and word[5] == ':');
}

fn action(rest: Str) ?Rule {
    if (starts(u8, rest, "+ ") and std.mem.find(u8, rest, "==") != null) {
        return .{ .phrase = "+", .style = green, .package = true };
    }
    if (starts(u8, rest, "added ") and std.mem.find(u8, rest, " package") != null) {
        return .{ .phrase = "added", .style = green };
    }
    if (starts(u8, rest, "Get:") and rest.len > 4 and std.ascii.isDigit(rest[4])) {
        return .{ .phrase = "Get:", .style = cyan };
    }
    for (rules) |rule| {
        if (!starts(u8, rest, rule.phrase)) continue;
        if (rest.len == rule.phrase.len or std.ascii.isWhitespace(rest[rule.phrase.len])) {
            return rule;
        }
    }
    return null;
}

fn token(out: *Writer, word: Str, package: bool) !void {
    if (starts(u8, word, "https://") or starts(u8, word, "http://")) {
        return mark(out, cyan, word);
    }
    if (package) return packageToken(out, word);
    if (keyEnd(word)) |end| {
        try mark(out, bold, word[0..end]);
        try out.writeByte('=');
        return field(out, word[0..end], word[end + 1 ..]);
    }
    if (styleFor(word)) |style| return mark(out, style, word);
    const value = std.mem.trim(u8, word, "(),");
    const digits = std.mem.cutPrefix(u8, value, "v") orelse value;
    const n = versionLen(digits);
    const contextual = word[0] == '(' or value.len != digits.len;
    if (n > 0 and (contextual or (n == digits.len and std.mem.countScalar(u8, digits, '.') == 2))) {
        const start = std.mem.find(u8, word, value).?;
        try out.writeAll(word[0..start]);
        try mark(out, magenta, value);
        return out.writeAll(word[start + value.len ..]);
    }
    try out.writeAll(word);
}

fn packageToken(out: *Writer, word: Str) !void {
    for (word, 0..) |c, i| {
        if (c != '-' and c != '=') continue;
        const start = i + @as(usize, if (starts(u8, word[i..], "==")) 2 else 1);
        const n = versionLen(word[start..]);
        if (n == 0) continue;
        try mark(out, bold, word[0..i]);
        try out.writeAll(word[i..start]);
        try mark(out, magenta, word[start..][0..n]);
        return out.writeAll(word[start + n ..]);
    }
    try mark(out, bold, word);
}

// Accept two or three numeric components. Leave IPv4 addresses alone.
fn versionLen(bytes: Str) usize {
    var dots: usize = 0;
    var n: usize = 0;
    while (n < bytes.len) : (n += 1) {
        if (std.ascii.isDigit(bytes[n])) continue;
        if (bytes[n] != '.' or n == 0 or n + 1 == bytes.len) break;
        if (!std.ascii.isDigit(bytes[n + 1])) break;
        dots += 1;
    }
    return if (dots == 1 or dots == 2) n else 0;
}

fn method(value: Str) bool {
    for ([_]Str{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS" }) |verb| {
        if (std.mem.eql(u8, value, verb)) return true;
    }
    return false;
}

fn status(value: Str) ?Str {
    if (value.len != 3 or !std.ascii.isDigit(value[1]) or !std.ascii.isDigit(value[2])) {
        return null;
    }
    return switch (value[0]) {
        '1', '3' => cyan,
        '2' => green,
        '4' => yellow,
        '5' => red,
        else => null,
    };
}

fn address(word: Str) bool {
    if (word.len < 2 or word.len > 64) return false;
    if (std.mem.cutPrefix(u8, word, "localhost:")) |port| {
        _ = std.fmt.parseInt(u16, port, 10) catch return false;
        return true;
    }
    if (std.mem.findAny(u8, word, ".:") == null) return false;
    if (std.mem.countScalar(u8, word, ':') > 1 and word[0] != '[') {
        _ = std.Io.net.IpAddress.parseIp6(word, 0) catch return false;
    } else {
        _ = std.Io.net.IpAddress.parseLiteral(word) catch return false;
    }
    return true;
}

fn measurement(word: Str) bool {
    var n: usize = 0;
    var dot = false;
    for (word) |c| {
        if (c == '.' and !dot) {
            dot = true;
        } else if (!std.ascii.isDigit(c)) break;
        n += 1;
    }
    if (n == 0 or word[n - 1] == '.') return false;
    const suffix = std.mem.trimStart(u8, word[n..], " ");
    const units = [_]Str{
        "ns",  "us",
        "µs",
        "ms",  "s",
        "m",   "h",
        "B",   "KB",
        "MB",  "GB",
        "KiB", "MiB",
        "GiB",
    };
    for (units) |unit| {
        if (std.ascii.eqlIgnoreCase(suffix, unit)) return true;
    }
    return false;
}

fn styleFor(word: Str) ?Str {
    const same = std.ascii.eqlIgnoreCase;
    const level = std.mem.trim(u8, word, "[]:");
    for ([_]Str{ "error", "failed", "fatal", "err!", "panic" }) |name| {
        if (same(level, name)) return red;
    }
    if (same(level, "warn") or same(level, "warning")) return yellow;
    if (same(level, "info")) return blue;
    if (same(level, "debug") or same(level, "trace")) return dim;
    if (timestamp(word)) return dim;
    if (measurement(word) or address(word)) return cyan;
    return null;
}

fn keyEnd(word: Str) ?usize {
    for (word, 0..) |c, i| {
        if (c == '=' and i > 0) return i;
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') break;
    }
    return null;
}

// Skip escaped quotes without decoding or copying the original field.
fn quotedLen(text: Str) usize {
    var escaped = false;
    for (text[1..], 1..) |c, i| {
        if (!escaped and c == '"') return i + 1;
        escaped = !escaped and c == '\\';
    }
    return text.len;
}

fn fieldLen(rest: Str) usize {
    const n = std.mem.findAny(u8, rest, " \t") orelse rest.len;
    // Only look ahead through a short unit, even on an unbroken log fragment.
    if (n > 0 and n < rest.len and std.ascii.isDigit(rest[0]) and rest[n] == ' ') {
        const next = rest[n + 1 ..][0..@min(4, rest.len - n - 1)];
        const size = n + 1 + (std.mem.findAny(u8, next, " \t") orelse next.len);
        if (measurement(rest[0..size])) return size;
    }
    const end = keyEnd(rest[0..n]) orelse return n;
    const value = rest[end + 1 ..];
    if (!starts(u8, value, "\"")) return n;
    return end + 1 + quotedLen(value);
}

fn field(out: *Writer, key: Str, raw: Str) !void {
    const value = std.mem.trim(u8, raw, "\"");
    if (value.len == 0) return out.writeAll(raw);
    if (std.mem.eql(u8, key, "status") or std.mem.eql(u8, key, "status_code")) {
        if (status(value)) |style| return mark(out, style, raw);
    }
    if (method(value)) return mark(out, bold, raw);
    if (styleFor(value)) |style| return mark(out, style, raw);
    if (std.mem.eql(u8, value, "null")) return mark(out, dim, raw);
    if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false")) {
        return mark(out, magenta, raw);
    }
    try mark(out, if (std.ascii.isDigit(value[0])) magenta else cyan, raw);
}

// A flat lexical pass handles nested JSON without a parse tree or recursion.
fn json(out: *Writer, text: Str) !void {
    var rest = text;
    var key: Str = "";
    while (rest.len != 0) {
        if (std.mem.findScalar(u8, "{}[],: \t", rest[0]) != null) {
            try out.writeByte(rest[0]);
            rest = rest[1..];
            continue;
        }
        const n = if (rest[0] == '"')
            quotedLen(rest)
        else
            std.mem.findAny(u8, rest, "{}[],: \t") orelse rest.len;
        const raw = rest[0..n];
        rest = rest[n..];
        if (raw[0] == '"' and starts(u8, std.mem.trimStart(u8, rest, " \t"), ":")) {
            key = std.mem.trim(u8, raw, "\"");
            try mark(out, bold, raw);
        } else {
            try field(out, key, raw);
            key = "";
        }
    }
}

test "native install colors distinguish package names, versions and archive suffixes" {
    var buf: [256]u8 = undefined;
    const expect = std.testing.expectEqualStrings;
    try expect(
        "\x1b[36mCollecting\x1b[0m \x1b[1midna\x1b[0m==\x1b[35m3.10\x1b[0m",
        render(&buf, "Collecting idna==3.10"),
    );
    try expect(
        "  \x1b[2mUsing cached\x1b[0m \x1b[1ma-b\x1b[0m-\x1b[35m1.2\x1b[0m-py3.whl",
        render(&buf, "  Using cached a-b-1.2-py3.whl"),
    );
    try expect(
        "\x1b[2m(1/2)\x1b[0m \x1b[34mInstalling\x1b[0m \x1b[1mjq\x1b[0m " ++
            "(\x1b[35m1.8.2-r0\x1b[0m)",
        render(&buf, "(1/2) Installing jq (1.8.2-r0)"),
    );
}

test "address, size and partial keyword boundaries stay intact" {
    var buf: [256]u8 = undefined;
    const plain = "FinishedLater 999.0.0.1 12.9 warningless 404";
    try std.testing.expectEqualStrings(plain, render(&buf, plain));
    try std.testing.expectEqualStrings(
        "\x1b[31mERROR\x1b[0m \x1b[36mhttp://127.0.0.1/error\x1b[0m",
        render(&buf, "ERROR http://127.0.0.1/error"),
    );
}

test "package, server and structured tokens preserve every byte" {
    const Case = struct { Str, Str, Str };
    const cases = [_]Case{
        .{ "Get:1 http://deb.example", cyan, "Get:" },
        .{ "Setting up hello (2.10-3)\r", magenta, "2.10-3" },
        .{ " + httpx==0.28.1", bold, "httpx" },
        .{ "Resolved 3 packages in 24ms", cyan, "24ms" },
        .{ "npm warn deprecated", yellow, "warn" },
        .{ "added 42 packages in 2s", green, "added" },
        .{ "go: downloading example.org/demo v1.2.3", bold, "example.org/demo" },
        .{ "Compiling demo v1.2.3", magenta, "v1.2.3" },
        .{ "INFO Listening on [::1]:8080", cyan, "[::1]:8080" },
        .{ "Listening on localhost:3000", cyan, "localhost:3000" },
        .{ "127.0.0.1 \"GET / HTTP/1.1\" 200", green, "200" },
        .{ "POST /demo 404 1.2 KiB", yellow, "404" },
        .{ "12.9 MiB in 31 packages", cyan, "12.9 MiB" },
        .{ "2026-01-02T12:34:56Z INFO", dim, "2026-01-02T12:34:56Z" },
        .{ "level=warn msg=\"demo retry\" status=503", red, "503" },
        .{ "{\"level\":\"error\",\"nested\":[true,null]}", red, "\"error\"" },
        .{ "{\"msg\":\"a \\\"quote\\\"\" , \"status\":200}", green, "200" },
        .{ "{\"partial\":\"unfinished", bold, "\"partial\"" },
    };
    for (cases) |case| {
        var buf: [512]u8 = undefined;
        var needle: [128]u8 = undefined;
        const output = render(&buf, case[0]);
        const span = try std.fmt.bufPrint(&needle, "{s}{s}\x1b[0m", .{ case[1], case[2] });
        try std.testing.expect(std.mem.find(u8, output, span) != null);
        var plain = case[0];
        var rest = output;
        while (rest.len > 0) {
            if (rest[0] == 0x1b) {
                const end = std.mem.findScalar(u8, rest, 'm') orelse return error.BadStyle;
                rest = rest[end + 1 ..];
            } else {
                try std.testing.expect(plain.len > 0 and plain[0] == rest[0]);
                plain = plain[1..];
                rest = rest[1..];
            }
        }
        try std.testing.expectEqual(0, plain.len);
    }
}
