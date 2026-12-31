// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187, 05-services.md
// ports and volumes short and long syntax, 07-volumes.md implicit local names.
const std = @import("std");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub fn normalize(arena: Allocator, project: *Map, directory: ?Str, host: ?std.process.Environ, diagnostic: *@import("model.zig").Diagnostic, run: ?RunVolumes, behavior: @import("model.zig").LoadBehavior) !void {
    diagnostic.* = .{ .field = "volumes" };
    const declared = project.get("volumes") orelse Value{ .object = .empty };
    if (declared != .object) return error.InvalidVolumes;
    for (declared.object.keys(), declared.object.values()) |key, config| {
        if (!validName(key)) return error.InvalidVolumeName;
        if (config == .null) continue;
        if (config != .object or config.object.count() != 0) return error.UnsupportedVolume;
    }
    var used: Map = .empty;
    const name = project.get("name").?.string;
    const services = project.get("services").?.object;
    for (services.keys(), services.values()) |key, *service| {
        const v = service.object.getPtr("volumes") orelse continue;
        diagnostic.* = .{ .service = key, .field = "volumes" };
        if (v.* != .array or v.array.items.len == 0) return error.ExpectedMountList;
        if (v.array.items.len > @import("../container/mount.zig").limit) return error.TooManyMounts;
        for (v.array.items, 0..) |*item, index| {
            diagnostic.index = index;
            const spec = if (behavior.normalize_defaults or item.* == .string)
                try Mount.parse(arena, item.*)
            else
                try Mount.parseRaw(arena, item.*);
            const source = spec.source orelse "";
            const target = spec.target;
            if (behavior.check_consistency and service.object.contains("tmpfs") and (eq(u8, target, "/tmp") or std.mem.startsWith(u8, target, "/tmp/")))
                return error.ConflictingMounts;
            for (v.array.items[0..index]) |prior| {
                if (behavior.check_consistency and eq(u8, prior.object.get("target").?.string, target)) return error.ConflictingMounts;
            }
            if (!std.fs.path.isAbsolute(target)) return error.InvalidVolumeTarget;
            if (spec.source != null and source.len == 0) return error.InvalidVolumeSource;
            const bind = spec.bind;
            const kind: Str = if (bind) "bind" else "volume";
            const path = if (bind)
                if (directory) |dir| try bindSource(arena, dir, source, host) else source
            else
                source;
            if (!bind and spec.source != null) {
                try collectVolume(arena, &used, declared.object, name, source, behavior);
            }
            var map: Map = .empty;
            try map.put(arena, "type", .{ .string = kind });
            if (spec.source != null) try map.put(arena, "source", .{ .string = path });
            try map.put(arena, "target", .{ .string = target });
            if (spec.ro) try map.put(arena, "read_only", .{ .bool = true });
            if (spec.options) |options| try map.put(arena, kind, .{ .object = options });
            item.* = .{ .object = map };
        }
    }
    diagnostic.* = .{};
    if (used.count() != 0) {
        try project.put(arena, "volumes", .{ .object = used });
    } else {
        _ = project.orderedRemove("volumes");
    }
    if (run) |overrides| try mergeRunVolumes(arena, project.*, declared.object, overrides);
}

fn collectVolume(arena: Allocator, used: *Map, declared: Map, name: Str, source: Str, behavior: @import("model.zig").LoadBehavior) !void {
    if (used.contains(source)) return;
    if (!declared.contains(source)) {
        if (behavior.check_consistency) return error.UndefinedVolume;
        return;
    }
    const id = try std.fmt.allocPrint(arena, "{s}_{s}", .{ name, source });
    var definition: Map = .empty;
    if (behavior.normalize_defaults) try definition.put(arena, "name", .{ .string = id });
    try used.put(arena, source, .{ .object = definition });
}

// Compose v5.8.1 cmd/compose/run.go runOptions.apply and
// pkg/compose/create.go buildMount and fillBindMounts.
pub fn runVolume(arena: Allocator, raw: Str, directory: Str, host: ?std.process.Environ) !Value {
    const spec = try Mount.parse(arena, .{ .string = raw });
    const mounts = @import("../container/mount.zig");
    const source = spec.source orelse "";
    if (spec.source != null and source.len == 0) return error.InvalidVolumeSource;
    if (!spec.bind and spec.source != null) {
        if (!validName(source)) return error.InvalidVolumeName;
    }
    try (mounts.Named{ .name = "project", .target = spec.target }).validate();
    var map: Map = .empty;
    try map.put(arena, "type", .{ .string = if (spec.bind) "bind" else "volume" });
    try map.put(arena, "target", .{ .string = spec.target });
    if (spec.source != null) {
        const path = if (spec.bind) try bindSource(arena, directory, source, host) else source;
        try map.put(arena, "source", .{ .string = path });
        if (!spec.bind) try map.put(arena, "run_volume", .{ .bool = true });
    }
    if (spec.ro) try map.put(arena, "read_only", .{ .bool = true });
    if (spec.bind) try map.put(arena, "bind", .{ .object = .empty });
    return .{ .object = map };
}

pub const RunVolumes = struct { target: Str, mounts: []const Value };

fn mergeRunVolumes(arena: Allocator, project: Map, declared: Map, run: RunVolumes) !void {
    if (run.mounts.len == 0) return;
    const services = project.get("services").?.object;
    const service = &services.getPtr(run.target).?.object;
    const mounts = @import("../container/mount.zig");
    var merged = std.json.Array.init(arena);
    if (service.get("volumes")) |prior| try merged.appendSlice(prior.array.items);
    for (run.mounts) |raw| {
        var item = raw;
        if (item.object.contains("run_volume")) {
            const source = item.object.get("source").?.string;
            const name = project.get("name").?.string;
            const resolved = if (declared.contains(source))
                try std.fmt.allocPrint(arena, "{s}_{s}", .{ name, source })
            else
                source;
            // Explicit names must never be mistaken for anonymous storage during --rm.
            if (!mounts.validName(resolved) or mounts.anonymousName(resolved))
                return error.InvalidVolumeName;
            item.object = try raw.object.clone(arena);
            item.object.getPtr("source").?.string = resolved;
        }
        const target = item.object.get("target").?.string;
        if (service.contains("tmpfs") and
            (eq(u8, target, "/tmp") or std.mem.startsWith(u8, target, "/tmp/")))
            return error.ConflictingMounts;
        for (merged.items) |*prior| {
            if (!eq(u8, prior.object.get("target").?.string, target)) continue;
            prior.* = item;
            break;
        } else {
            if (merged.items.len == mounts.limit) return error.TooManyMounts;
            try merged.append(item);
        }
    }
    try service.put(arena, "volumes", .{ .array = merged });
}

// Keep the mount type explicit when a relative inherited path loses its ./ prefix.
pub fn rebaseShortBind(arena: Allocator, raw: Str, path: Str) !Value {
    const spec = try Mount.short(raw, false);
    if (!spec.bind) return error.InvalidVolumeSource;
    var map: Map = .empty;
    try map.put(arena, "type", .{ .string = "bind" });
    try map.put(arena, "source", .{ .string = path });
    try map.put(arena, "target", .{ .string = spec.target });
    if (spec.ro) try map.put(arena, "read_only", .{ .string = "true" });
    try map.put(arena, "bind", .{ .object = .empty });
    return .{ .object = map };
}

// Raw config retains mount syntax that cannot be decoded before interpolation.
pub fn rawMounts(arena: Allocator, value: Value, directory: ?Str) !void {
    if (value != .array) return error.ExpectedMountList;
    for (value.array.items) |*item| {
        if (item.* == .string) {
            const spec = Mount.short(item.string, true) catch continue;
            var map: Map = .empty;
            const kind: Str = if (spec.bind) "bind" else "volume";
            try map.put(arena, "type", .{ .string = kind });
            if (spec.source) |source| try map.put(arena, "source", .{ .string = source });
            try map.put(arena, "target", .{ .string = spec.target });
            if (spec.ro) try map.put(arena, "read_only", .{ .bool = true });
            var options: Map = .empty;
            if (spec.bind) try options.put(arena, "create_host_path", .{ .bool = true });
            try map.put(arena, kind, .{ .object = options });
            item.* = .{ .object = map };
        }
        if (item.* != .object) continue;
        const kind = item.object.get("type") orelse continue;
        if (kind != .string or !eq(u8, kind.string, "bind")) continue;
        const source = item.object.getPtr("source") orelse continue;
        if (source.* != .string) return error.InvalidVolumeSource;
        source.string = try @import("paths.zig").resolve(arena, directory, source.string);
    }
}

pub fn rawMountTarget(value: Value) !Str {
    if (value == .string) {
        const spec = Mount.short(value.string, true) catch return value.string;
        return spec.target;
    }
    if (value != .object) return error.ExpectedMount;
    return Mount.text(value.object, "target");
}

pub fn mountTarget(arena: Allocator, value: Value) !Str {
    return (try Mount.parse(arena, value)).target;
}

fn bindSource(arena: Allocator, directory: Str, source: Str, host: ?std.process.Environ) !Str {
    if (std.mem.cutPrefix(u8, source, "~/")) |relative| {
        const home = (host orelse return error.MissingHome).getPosix("HOME") orelse return error.MissingHome;
        if (!std.fs.path.isAbsolute(home)) return error.MissingHome;
        return std.fs.path.resolveAlloc(arena, &.{ home, std.mem.trimStart(u8, relative, "/") });
    }
    return std.fs.path.resolveAlloc(arena, &.{ directory, source });
}

const Mount = struct {
    source: ?Str,
    target: Str,
    ro: bool,
    bind: bool,
    options: ?Map,

    fn flag(v: Value) !bool {
        if (v != .string) return error.InvalidMountFlag;
        if (std.ascii.eqlIgnoreCase(v.string, "true")) return true;
        if (std.ascii.eqlIgnoreCase(v.string, "false")) return false;
        return error.InvalidMountFlag;
    }

    fn parse(arena: Allocator, value: Value) !Mount {
        var mount = try parseRaw(arena, value);
        // Use the same directory target for merges, duplicate checks and launch.
        // Preserve interior components for the guest path safety checks.
        mount.target = std.mem.trimEnd(u8, mount.target, "/");
        return mount;
    }

    fn parseRaw(arena: Allocator, value: Value) !Mount {
        if (value == .string) return short(value.string, false);
        if (value != .object) return error.ExpectedMount;
        const input = value.object;
        const Field = @import("compose_fields").ServiceMount;
        for (input.keys()) |key| {
            switch (std.meta.stringToEnum(Field, key) orelse return error.UnknownMountField) {
                .type, .source, .target, .read_only, .bind, .volume => {},
                else => return error.UnsupportedMount,
            }
        }
        const kind = try text(input, "type");
        const bind = eq(u8, kind, "bind");
        if (!bind and !eq(u8, kind, "volume")) return error.UnsupportedMount;
        if (input.contains(if (bind) "volume" else "bind")) return error.UnsupportedMount;
        var options: ?Map = null;
        if (input.get(kind)) |nested| {
            if (nested != .object) return error.UnsupportedMount;
            var fields: Map = .empty;
            const expected = if (bind) "create_host_path" else "nocopy";
            for (nested.object.keys(), nested.object.values()) |key, v| {
                if (!eq(u8, key, expected)) return error.UnsupportedMount;
                const yes = try flag(v);
                if (bind or yes) try fields.put(arena, key, .{ .bool = yes });
            }
            options = fields;
        }
        const target = try text(input, "target");
        return .{
            .source = if (bind or input.contains("source")) try text(input, "source") else null,
            .target = target,
            .ro = if (input.get("read_only")) |v| try flag(v) else false,
            .bind = bind,
            .options = options,
        };
    }

    fn text(input: Map, key: Str) !Str {
        const v = input.get(key) orelse return error.MissingMountField;
        if (v != .string) return error.ExpectedString;
        return v.string;
    }

    fn short(raw: Str, template: bool) !Mount {
        const parts = try mountParts(raw, template);
        const source = parts[0].?;
        const target = parts[1] orelse return .{
            .source = null,
            .target = source,
            .ro = false,
            .bind = false,
            .options = .empty,
        };
        const mode = parts[2] orelse "rw";
        const ro = eq(u8, mode, "ro");
        if (!ro and !eq(u8, mode, "rw")) return error.UnsupportedMountMode;
        return .{
            .source = source,
            .target = target,
            .ro = ro,
            .bind = std.mem.startsWith(u8, source, "/") or std.mem.startsWith(u8, source, ".") or std.mem.startsWith(u8, source, "~/"),
            .options = .empty,
        };
    }
};

// A colon inside an unresolved braced expression is part of the source or
// target, as in ${SOURCE:-./data}:/data. Runtime mounts retain normal parsing.
fn mountParts(raw: Str, template: bool) ![3]?Str {
    var parts: [3]?Str = @splat(null);
    var count: usize = 0;
    var start: usize = 0;
    var depth: usize = 0;
    for (raw, 0..) |byte, i| {
        if (template) {
            if (byte == '{' and (depth != 0 or (i > 0 and raw[i - 1] == '$'))) depth += 1;
            if (byte == '}' and depth != 0) depth -= 1;
        }
        if (byte != ':' or depth != 0) continue;
        if (count == parts.len - 1) return error.UnsupportedMountMode;
        parts[count] = raw[start..i];
        count += 1;
        start = i + 1;
    }
    if (depth != 0) return error.UnsupportedMountMode;
    parts[count] = raw[start..];
    return parts;
}

fn validName(key: Str) bool {
    for (key) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') {
            return false;
        }
    }
    return key.len != 0;
}

pub fn port(text: Str) !u16 {
    if (text.len == 0 or text[0] == '0') return error.InvalidPort;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
    return std.fmt.parseInt(u16, text, 10) catch error.InvalidPort;
}

// Compose 05-services.md, tmpfs. Normalize scalar and list syntax after
// merging. The engine accepts only a fixed /tmp mount without options.
pub fn tmpfs(arena: Allocator, value: *Value) !void {
    if (value.* == .string) {
        var list = std.json.Array.init(arena);
        try list.append(value.*);
        value.* = .{ .array = list };
    }
    if (value.* != .array) return error.UnsupportedTmpfs;
    for (value.array.items) |item| {
        if (item != .string or !eq(u8, item.string, "/tmp")) return error.UnsupportedTmpfs;
    }
    if (value.array.items.len > 1) value.array.shrinkRetainingCapacity(1);
}

// Compose 05-services.md, expose. These are private declarations, not
// host bindings. Preserve ranges without allocating an entry per port.
pub fn expose(arena: Allocator, value: *Value) !void {
    if (value.* != .array) return error.ExpectedPortList;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var count: usize = 0;
    for (value.array.items) |item| {
        if (item != .string) return error.ExpectedString;
        const raw = item.string;
        var spec = std.mem.splitScalar(u8, raw, '/');
        var bounds = std.mem.splitScalar(u8, spec.first(), '-');
        const first = try port(bounds.first());
        if (bounds.next()) |end| {
            if (try port(end) < first or bounds.next() != null) return error.InvalidPort;
        }
        if (spec.next()) |protocol| {
            if (!eq(u8, protocol, "tcp") and !eq(u8, protocol, "udp")) return error.UnsupportedProtocol;
            if (spec.next() != null) return error.UnsupportedProtocol;
        }
        if ((try seen.getOrPut(arena, raw)).found_existing) continue;
        value.array.items[count] = item;
        count += 1;
    }
    value.array.items.len = count;
}

// Raw config also canonicalizes anonymous published ports, which do not
// require a fixed host port. Runtime planning still uses ports().
pub fn rawPort(arena: Allocator, item: *Value) !void {
    if (item.* != .string) return error.ExpectedShortPort;
    if (std.mem.findScalar(u8, item.string, ':') != null) {
        var list = std.json.Array.init(arena);
        try list.append(item.*);
        try ports(arena, .{ .array = list });
        item.* = list.items[0];
        return;
    }
    var spec = std.mem.splitScalar(u8, item.string, '/');
    const target = try port(spec.first());
    const protocol = spec.next() orelse "tcp";
    if (spec.next() != null) return error.UnsupportedProtocol;
    if (!eq(u8, protocol, "tcp") and !eq(u8, protocol, "udp"))
        return error.UnsupportedProtocol;
    var map: Map = .empty;
    try map.put(arena, "mode", .{ .string = "ingress" });
    try map.put(arena, "target", .{ .integer = target });
    try map.put(arena, "protocol", .{ .string = protocol });
    item.* = .{ .object = map };
}

pub fn ports(arena: Allocator, value: Value) !void {
    if (value != .array or value.array.items.len == 0) return error.ExpectedPortList;
    for (value.array.items) |*item| {
        if (item.* != .string) return error.ExpectedShortPort;
        var spec = std.mem.splitScalar(u8, item.string, '/');
        const address = spec.first();
        const protocol = spec.next() orelse "tcp";
        const supported = eq(u8, protocol, "tcp") or eq(u8, protocol, "udp");
        if (!supported or spec.next() != null) {
            return error.UnsupportedProtocol;
        }
        var parts = std.mem.splitBackwardsScalar(u8, address, ':');
        const guest = try port(parts.first());
        const host = parts.next() orelse return error.MissingPublishedPort;
        _ = try port(host);
        var map: Map = .empty;
        if (parts.next()) |ip| {
            if (parts.next() != null) return error.UnsupportedIP;
            _ = try @import("../network/publish.zig").Address.parseIp(ip);
            try map.put(arena, "host_ip", .{ .string = ip });
        }
        try map.put(arena, "mode", .{ .string = "ingress" });
        try map.put(arena, "target", .{ .integer = guest });
        try map.put(arena, "published", .{ .string = host });
        try map.put(arena, "protocol", .{ .string = protocol });
        item.* = .{ .object = map };
    }
}

test "Compose directory targets ignore trailing slashes" {
    const arena = std.testing.allocator;
    try std.testing.expectEqualStrings("/var/www/html", try mountTarget(arena, .{ .string = "./app:/var/www/html/" }));
    try std.testing.expectEqualStrings("/data", try mountTarget(arena, .{ .string = "db:/data//:ro" }));
    try std.testing.expectEqualStrings("/cache", try mountTarget(arena, .{ .string = "/cache/" }));
}
