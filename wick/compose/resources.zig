// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187, 05-services.md
// ports and volumes short syntax, 07-volumes.md implicit local names.
const std = @import("std");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub fn normalize(arena: Allocator, project: *Map, directory: Str) !void {
    const declared = project.get("volumes") orelse Value{ .object = .empty };
    if (declared != .object) return error.InvalidVolumes;
    for (declared.object.keys(), declared.object.values()) |key, config| {
        if (!validName(key)) return error.InvalidVolumeName;
        if (config == .null) continue;
        if (config != .object or config.object.count() != 0) return error.UnsupportedVolume;
    }
    var used: Map = .empty;
    const name = project.get("name").?.string;
    for (project.get("services").?.object.values()) |*service| {
        const v = service.object.getPtr("volumes") orelse continue;
        if (v.* != .array or v.array.items.len == 0) return error.ExpectedMountList;
        for (v.array.items) |*item| {
            if (item.* != .string) return error.ExpectedShortMount;
            var parts = std.mem.splitScalar(u8, item.string, ':');
            const source = parts.first();
            const target = parts.next() orelse return error.AnonymousVolume;
            const mode = parts.next() orelse "rw";
            const ro = eq(u8, mode, "ro");
            if ((!ro and !eq(u8, mode, "rw")) or parts.next() != null) {
                return error.UnsupportedMountMode;
            }
            if (!std.fs.path.isAbsolute(target)) return error.InvalidVolumeTarget;
            if (source.len == 0) return error.InvalidVolumeSource;
            const bind = source[0] == '/' or source[0] == '.';
            const kind: Str = if (bind) "bind" else "volume";
            const path = if (bind)
                try std.fs.path.resolveAlloc(arena, &.{ directory, source })
            else
                source;
            if (!bind and !used.contains(source)) {
                if (!declared.object.contains(source)) return error.UndefinedVolume;
                const id = try std.fmt.allocPrint(arena, "{s}_{s}", .{ name, source });
                var definition: Map = .empty;
                try definition.put(arena, "name", .{ .string = id });
                try used.put(arena, source, .{ .object = definition });
            }
            var map: Map = .empty;
            try map.put(arena, "type", .{ .string = kind });
            try map.put(arena, "source", .{ .string = path });
            try map.put(arena, "target", .{ .string = target });
            if (ro) try map.put(arena, "read_only", .{ .bool = true });
            try map.put(arena, kind, .{ .object = .empty });
            item.* = .{ .object = map };
        }
    }
    if (used.count() != 0) {
        try project.put(arena, "volumes", .{ .object = used });
    } else {
        _ = project.orderedRemove("volumes");
    }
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

pub fn ports(arena: Allocator, value: Value) !void {
    if (value != .array or value.array.items.len == 0) return error.ExpectedPortList;
    for (value.array.items) |*item| {
        if (item.* != .string) return error.ExpectedShortPort;
        var spec = std.mem.splitScalar(u8, item.string, '/');
        const address = spec.first();
        if (!eq(u8, spec.next() orelse "tcp", "tcp") or spec.next() != null) {
            return error.UnsupportedProtocol;
        }
        var parts = std.mem.splitBackwardsScalar(u8, address, ':');
        const guest = try port(parts.first());
        const host = parts.next() orelse return error.MissingPublishedPort;
        _ = try port(host);
        var map: Map = .empty;
        if (parts.next()) |ip| {
            if (!eq(u8, ip, "127.0.0.1") or parts.next() != null) return error.UnsupportedIP;
            try map.put(arena, "host_ip", .{ .string = ip });
        }
        try map.put(arena, "mode", .{ .string = "ingress" });
        try map.put(arena, "target", .{ .integer = guest });
        try map.put(arena, "published", .{ .string = host });
        try map.put(arena, "protocol", .{ .string = "tcp" });
        item.* = .{ .object = map };
    }
}
