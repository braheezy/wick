// Buildx v0.39.1 util/buildflags/attests.go and build/opt.go.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Request = @import("../buildkit/request.zig");
const A = u.A;
const Str = u.Str;
const V = u.V;
const eq = u.eq;

fn boolean(value: Str) ?bool {
    if (u.is(value, "true", "True") or u.is(value, "TRUE", "1") or
        u.is(value, "t", "T")) return true;
    if (u.is(value, "false", "False") or u.is(value, "FALSE", "0") or
        u.is(value, "f", "F")) return false;
    return null;
}

pub fn shorthand(a: A, kind: Str, value: Str) !?Str {
    if (value.len == 0) return null;
    if (boolean(value)) |enabled| {
        return try u.fmt(a, "type={s}{s}", .{ kind, if (enabled) "" else ",disabled=true" });
    }
    return try u.fmt(a, "type={s},{s}", .{ kind, value });
}

fn descriptor(a: A, raw: V) !V {
    var out = V{ .object = .empty };
    if (raw == .string) {
        try parseText(a, &out, raw.string);
    } else {
        const fields = try u.map(raw);
        for (fields.keys(), fields.values()) |key, value| {
            if (eq(u8, key, "disabled")) {
                if (value != .bool) return error.InvalidAttestation;
                if (!value.bool) continue;
            } else _ = try u.str(value);
            try u.put(a, &out, key, value);
        }
    }
    const kind = try u.field(out, "type");
    if (!u.is(kind, "sbom", "provenance")) return error.UnsupportedAttestation;
    return out;
}

// CSV fields may quote the entire key/value pair, including embedded commas
// and escaped quotes. Duplicate attributes use the last value, as in Buildx.
fn parseText(a: A, out: *V, input: Str) !void {
    var rest = input;
    while (true) {
        const field = try csvField(a, &rest);
        const key = u.key(field);
        if (key.len == 0 or key.len == field.len) return error.InvalidBuildAttribute;
        const value = field[key.len + 1 ..];
        const reserved = std.mem.trim(u8, key, " \t");
        if (std.ascii.eqlIgnoreCase(reserved, "disabled")) {
            if (boolean(value) orelse return error.InvalidAttestation) {
                try u.put(a, out, "disabled", .{ .bool = true });
            } else _ = out.object.orderedRemove("disabled");
        } else if (std.ascii.eqlIgnoreCase(reserved, "type")) {
            try u.put(a, out, "type", .{ .string = value });
        } else try u.put(a, out, key, .{ .string = value });
        if (rest.len == 0) break;
        rest = rest[1..];
    }
}

// Leave the delimiter unconsumed so a trailing empty attribute is rejected.
fn csvField(a: A, rest: *Str) !Str {
    const input = rest.*;
    if (input.len == 0) return error.InvalidBuildAttribute;
    if (input[0] != '"') {
        const field = std.mem.sliceTo(input, ',');
        if (std.mem.findAny(u8, field, "\"\r\n") != null) return error.InvalidBuildAttribute;
        rest.* = input[field.len..];
        return field;
    }
    var writer: std.Io.Writer.Allocating = .init(a);
    var offset: usize = 1;
    while (offset < input.len) {
        const byte = input[offset];
        offset += 1;
        if (byte == '"') {
            if (offset == input.len or input[offset] == ',') {
                rest.* = input[offset..];
                return writer.written();
            }
            if (input[offset] != '"') return error.InvalidBuildAttribute;
            offset += 1;
        }
        try writer.writer.writeByte(byte);
    }
    return error.InvalidBuildAttribute;
}

pub fn merge(a: A, values: *std.json.Array, raw: V) !void {
    const item = try descriptor(a, raw);
    const kind = try u.field(item, "type");
    for (values.items) |*existing| {
        if (eq(u8, try u.field(existing.*, "type"), kind)) {
            existing.* = item;
            return;
        }
    }
    try values.append(item);
}

pub fn options(a: A, initial: []const V, opts: @import("options.zig")) !V {
    var values = std.json.Array.init(a);
    for (initial) |item| try merge(a, &values, item);
    for (opts.attest.items) |raw| try merge(a, &values, .{ .string = raw });
    for ([_]Str{ "sbom", "provenance" }, [_]?Str{ opts.sbom, opts.provenance }) |kind, raw| {
        if (try shorthand(a, kind, raw orelse "")) |spec| {
            try merge(a, &values, .{ .string = spec });
        }
    }
    return .{ .array = values };
}

// BuildKit v0.26.2 frontend/attestations/parse.go consumes the CSV attributes.
pub fn apply(req: *Request, values: []const V) !bool {
    var enabled = false;
    var provenance = false;
    for (values) |value| {
        const kind = try u.field(value, "type");
        if (eq(u8, kind, "provenance")) provenance = true;
        if (u.get(value, "disabled") != null) continue;
        var fields: std.ArrayList(Str) = .empty;
        const object = try u.map(value);
        for (object.keys(), object.values()) |key, raw| {
            const string = try u.str(raw);
            if (std.mem.findAny(u8, key, "=,\"\r\n") != null) return error.InvalidAttestation;
            const escaped = try std.mem.replaceOwned(u8, req.a, string, "\"", "\"\"");
            try fields.append(req.a, try u.fmt(req.a, "\"{s}={s}\"", .{ key, escaped }));
        }
        const key = try u.fmt(req.a, "attest:{s}", .{kind});
        try req.opt(key, try std.mem.join(req.a, ",", fields.items));
        enabled = true;
    }
    if (!provenance) try defaultProvenance(req);
    return enabled;
}

fn defaultProvenance(req: *Request) !void {
    if (req.env.getPosix("BUILDX_NO_DEFAULT_ATTESTATIONS")) |raw| {
        if (boolean(raw) orelse return error.InvalidAttestationBoolean) return;
    }
    try req.opt("attest:provenance", "mode=min,inline-only=true");
}

test "explicit attestations override by type and reach BuildKit frontend attributes" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const options_value = try @import("options.zig").parse(a, &.{
        "--attest=type=sbom,generator=old", "--sbom=generator=fixture/scanner:latest",
        "--provenance=false",               ".",
    });
    const values = try options(a, &.{}, options_value);
    var req = Request.init(a, std.testing.io, .empty, null);
    try std.testing.expect(try apply(&req, values.array.items));
    const sbom = req.attrs.get("attest:sbom").?;
    const fields = try Request.Fields.parse(a, sbom);
    try std.testing.expectEqualStrings("fixture/scanner:latest", fields.values.get("generator").?);
    try std.testing.expect(!req.attrs.contains("attest:provenance"));
    const disabled = try options(a, values.array.items, .{ .sbom = "false" });
    var disabled_req = Request.init(a, std.testing.io, .empty, null);
    try std.testing.expect(!(try apply(&disabled_req, disabled.array.items)));
    try std.testing.expectEqual(@as(usize, 0), disabled_req.attrs.count());
    try std.testing.expectError(error.InvalidBuildAttribute, options(a, &.{}, .{ .sbom = "bad" }));
}

test "Buildx CSV attributes normalize reserved keys and preserve quoted parameters" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const entry = try descriptor(a, .{
        .string = "TYPE=sbom,disabled=true,disabled=false," ++
            "\"parameter=foo,bar\",generator=old,generator=new",
    });
    try std.testing.expectEqualStrings("sbom", try u.field(entry, "type"));
    try std.testing.expectEqualStrings("foo,bar", try u.field(entry, "parameter"));
    try std.testing.expectEqualStrings("new", try u.field(entry, "generator"));
    try std.testing.expect(u.get(entry, "disabled") == null);
    try std.testing.expectError(error.InvalidBuildAttribute, descriptor(a, .{
        .string = "type=sbom,",
    }));
    var req = Request.init(a, std.testing.io, .empty, null);
    try std.testing.expect(try apply(&req, &.{entry}));
    const provenance = req.attrs.get("attest:provenance").?;
    try std.testing.expectEqualStrings("mode=min,inline-only=true", provenance);
}
