// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187, 05-services.md
// ports and volumes short and long syntax, 07-volumes.md implicit local names.
const std = @import("std");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const local_volume = @import("local_volume.zig");
const images = @import("image_mounts.zig");
const memory = @import("memory_mounts.zig");

pub fn normalize(arena: Allocator, project: *Map, directory: ?Str, host: ?std.process.Environ, diagnostic: *@import("model.zig").Diagnostic, run: ?RunVolumes, behavior: @import("model.zig").LoadBehavior) !void {
    diagnostic.* = .{ .field = "volumes" };
    const declared = project.get("volumes") orelse Value{ .object = .empty };
    if (declared != .object) return error.InvalidVolumes;
    const name = project.get("name").?.string;
    const declarations = try volumeDeclarations(arena, declared.object, name, behavior);
    for (declarations.values()) |definition| {
        if (!behavior.inspect_volumes) try local_volume.validate(definition.object);
        try local_volume.resolve(arena, definition.object, .{ .directory = directory, .home = if (host) |env| env.getPosix("HOME") orelse "" else "" });
        const opts = definition.object.get("driver_opts") orelse continue;
        const device = opts.object.getPtr("device") orelse continue;
        if (device.* != .number_string) continue;
        const text = device.number_string;
        device.* = .{ .string = text };
    }
    var used: Map = if (behavior.all_resources) declarations else .empty;
    const services = project.get("services").?.object;
    for (services.keys(), services.values()) |key, *service| {
        diagnostic.* = .{ .service = key, .field = "volumes" };
        const temporary = try memory.lower(arena, &service.object, behavior);
        const v = service.object.getPtr("volumes") orelse continue;
        if (v.* != .array or v.array.items.len == 0) return error.ExpectedMountList;
        if (behavior.launch and v.array.items.len > @import("../container/mount.zig").limit) return error.TooManyMounts;
        for (v.array.items, 0..) |*item, index| {
            diagnostic.index = index;
            if (memory.temporary(item.*)) continue;
            if (images.matches(item.*)) {
                const destination = try images.normalize(&item.object, behavior.launch);
                if (behavior.launch and behavior.check_consistency) try checkTarget(v.array.items[0..index], destination, temporary);
                continue;
            }
            const spec = try Mount.parse(arena, item.*, behavior.launch);
            const source = spec.source orelse "";
            const target = spec.target;
            if (behavior.launch and behavior.check_consistency)
                try checkTarget(v.array.items[0..index], target, temporary);
            if (behavior.launch and !std.fs.path.isAbsolute(target)) return error.InvalidVolumeTarget;
            if (spec.source != null and source.len == 0) return error.InvalidVolumeSource;
            if (!spec.bind and spec.source != null) try collectVolume(arena, &used, declarations, source, behavior);
            const map = try normalizedMount(arena, spec, directory, host);
            item.* = .{ .object = map };
        }
    }
    diagnostic.* = .{};
    if (used.count() != 0) {
        try project.put(arena, "volumes", .{ .object = used });
    } else {
        _ = project.orderedRemove("volumes");
    }
    if (run) |overrides| try mergeRunVolumes(arena, project.*, declarations, overrides);
    if (behavior.launch) try local_volume.lower(arena, services, declarations);
}

fn normalizedMount(arena: Allocator, spec: Mount, directory: ?Str, host: ?std.process.Environ) !Map {
    const source = spec.source orelse "";
    const target = spec.target;
    const bind = spec.bind;
    const kind: Str = if (bind) "bind" else "volume";
    const path = if (bind)
        if (directory) |dir| try bindSource(arena, dir, source, host) else source
    else
        source;

    var map: Map = .empty;
    try map.put(arena, "type", .{ .string = kind });
    if (spec.source != null) try map.put(arena, "source", .{ .string = path });
    try map.put(arena, "target", .{ .string = target });
    if (spec.ro) try map.put(arena, "read_only", .{ .bool = true });
    if (spec.consistency) |hint| try map.put(arena, "consistency", .{ .string = hint });
    if (try spec.mountOptions(arena)) |options| try map.put(arena, kind, .{ .object = options });
    return map;
}

fn checkTarget(previous: []const Value, target: Str, private_tmp: ?@import("../container/MountLimits.zig")) !void {
    if (private_tmp != null and private_tmp.?.conflicts(target))
        return error.ConflictingMounts;
    for (previous) |prior| {
        if (eq(u8, prior.object.get("target").?.string, target)) return error.ConflictingMounts;
    }
}

// Compose spec 07-volumes.md. Resolve the engine name once, including
// unused declarations that a later compose run -v may reference.
fn volumeDeclarations(arena: Allocator, declared: Map, project: Str, behavior: @import("model.zig").LoadBehavior) !Map {
    var definitions: Map = .empty;
    var ownership: Map = .empty;
    for (declared.keys(), declared.values()) |key, config| {
        if (!validName(key)) return error.InvalidVolumeName;
        const definition = try volumeDefinition(arena, project, key, config, behavior);
        if (!behavior.inspect_volumes) if (definition.get("name")) |id| {
            const external = definition.contains("external");
            if (ownership.get(id.string)) |prior| {
                if (prior == .null or prior.bool != external or definition.contains("driver_opts")) return error.ConflictingVolumeOwnership;
            }
            try ownership.put(arena, id.string, if (definition.contains("driver_opts")) .null else .{ .bool = external });
        };
        try definitions.put(arena, key, .{ .object = definition });
    }
    return definitions;
}

fn volumeDefinition(arena: Allocator, project: Str, key: Str, config: Value, behavior: @import("model.zig").LoadBehavior) !Map {
    const input: Map = switch (config) {
        .null => .empty,
        .object => config.object,
        else => return error.UnsupportedVolume,
    };
    var result: Map = .empty;
    var name: ?Str = null;
    var external = false;
    for (input.keys(), input.values()) |field, value| {
        if (eq(u8, field, "name")) {
            if (value != .string) return error.InvalidVolumeName;
            name = value.string;
        } else if (eq(u8, field, "external")) {
            if (value == .object) {
                if (try @import("resource_metadata.zig").legacyName(input, value.object)) |legacy| name = legacy;
                external = true;
            } else {
                external = @import("yaml_scalar.zig").boolean(value) orelse return error.InvalidExternalVolume;
            }
        } else if (eq(u8, field, "labels")) {
            try volumeLabels(arena, input, &result);
        } else if (eq(u8, field, "driver_opts")) {
            if (value != .object) return error.UnsupportedVolumeDriverOptions;
            for (value.object.values()) |opt| if (opt != .string and opt != .number_string) return error.UnsupportedVolumeDriverOptions;
            if (value.object.count() != 0) try result.put(arena, field, value);
        } else if (eq(u8, field, "driver")) {
            if (value != .string or (!behavior.inspect_volumes and !eq(u8, value.string, "local"))) return error.UnsupportedVolumeDriver;
            if (value.string.len != 0) try result.put(arena, field, value);
        } else if (!std.mem.startsWith(u8, field, "x-")) return error.UnsupportedVolume;
    }
    if (external) {
        if (input.contains("driver") or input.contains("driver_opts") or input.contains("labels")) return error.InvalidExternalVolume;
        try result.put(arena, "external", .{ .bool = true });
    }
    if (name == null and behavior.normalize_defaults) name = if (external) key else try std.fmt.allocPrint(arena, "{s}_{s}", .{ project, key });
    if (name) |id| {
        const mounts = @import("../container/mount.zig");
        if (!behavior.inspect_volumes and (!mounts.validName(id) or mounts.anonymousName(id))) return error.InvalidVolumeName;
        if (id.len == 0) return result;
        try result.put(arena, "name", .{ .string = id });
    }
    return result;
}

fn collectVolume(arena: Allocator, used: *Map, declared: Map, source: Str, behavior: @import("model.zig").LoadBehavior) !void {
    if (used.contains(source)) return;
    const definition = declared.get(source) orelse {
        if (behavior.check_consistency) return error.UndefinedVolume;
        return;
    };
    try used.put(arena, source, definition);
}

// Compose v5.8.1 cmd/compose/run.go runOptions.apply and
// pkg/compose/create.go buildMount and fillBindMounts.
pub fn runVolume(arena: Allocator, raw: Str, directory: Str, host: ?std.process.Environ) !Value {
    const spec = try Mount.parse(arena, .{ .string = raw }, true);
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
    if (try spec.mountOptions(arena)) |opts| try map.put(arena, if (spec.bind) "bind" else "volume", .{ .object = opts });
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
            const spec = declared.get(source);
            const resolved = if (spec) |v| v.object.get("name").?.string else source;
            // Explicit names must never be mistaken for anonymous storage during --rm.
            if (!mounts.validName(resolved) or mounts.anonymousName(resolved))
                return error.InvalidVolumeName;
            item.object = try raw.object.clone(arena);
            item.object.getPtr("source").?.string = resolved;
            if (spec) |definition| {
                try item.object.put(arena, "run_key", .{ .string = source });
                try item.object.put(arena, "run_definition", definition);
            }
            for (declared.values()) |definition| {
                if (definition.object.contains("external") and eq(u8, definition.object.get("name").?.string, resolved)) {
                    try item.object.put(arena, "run_external", .{ .bool = true });
                    break;
                }
            }
        }
        const target = item.object.get("target").?.string;
        if (memory.conflicts(service.*, target))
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
    try map.put(arena, "target", .{ .string = try cleanTarget(arena, spec.target, false) });
    if (spec.ro) try map.put(arena, "read_only", .{ .string = "true" });
    try map.put(arena, "bind", .{ .object = (try spec.mountOptions(arena)).? });
    return .{ .object = map };
}

// Raw config retains mount syntax that cannot be decoded before interpolation.
pub fn rawMounts(arena: Allocator, value: *Value, base: @import("paths.zig").Base) !void {
    try prepareMounts(arena, value, null, null);
    for (value.array.items) |*item| {
        if (item.* == .string) {
            const spec = Mount.short(item.string, true) catch continue;
            var map: Map = .empty;
            const kind: Str = if (spec.bind) "bind" else "volume";
            try map.put(arena, "type", .{ .string = kind });
            if (spec.source) |source| try map.put(arena, "source", .{ .string = source });
            try map.put(arena, "target", .{ .string = try std.fs.path.resolveAllocPosix(arena, &.{spec.target}) });
            if (spec.ro) try map.put(arena, "read_only", .{ .bool = true });
            if (try spec.mountOptions(arena)) |opts| {
                var options = opts;
                if (spec.bind) try options.put(arena, "create_host_path", .{ .bool = true });
                try map.put(arena, kind, .{ .object = options });
            }
            item.* = .{ .object = map };
        }
        if (item.* != .object) continue;
        if (item.object.getPtr("bind")) |bind| {
            if (bind.* != .object) return error.UnsupportedMount;
            if (!bind.object.contains("create_host_path")) try bind.object.put(arena, "create_host_path", .{ .bool = true });
        }
        const kind = item.object.get("type") orelse continue;
        if (kind != .string or !eq(u8, kind.string, "bind")) continue;
        const source = item.object.getPtr("source") orelse continue;
        if (source.* != .string) return error.InvalidVolumeSource;
        source.string = try base.path(arena, source.string);
    }
}

// compose-go v2.17.0 transform/volume.go cleans shorthand before
// override/uncity.go indexes mounts. Long targets stay literal until
// loader/normalize.go cleanVolumeTargets, after replacement by target.
fn cleanTarget(a: Allocator, target: Str, launch: bool) !Str {
    if (target.len == 0) return error.InvalidVolumeTarget;
    if (launch) {
        var depth: usize = 0;
        var parts = std.mem.tokenizeScalar(u8, target, '/');
        while (parts.next()) |part| {
            if (eq(u8, part, ".")) continue;
            if (eq(u8, part, "..")) {
                if (depth == 0) return error.InvalidVolumeTarget;
                depth -= 1;
            } else depth += 1;
        }
    }
    return std.fs.path.resolveAllocPosix(a, &.{target});
}

pub fn prepareMounts(a: Allocator, list: *Value, behavior: ?@import("model.zig").LoadBehavior, diagnostic: ?*@import("model.zig").Diagnostic) !void {
    if (list.* != .array) return error.ExpectedMountList;
    var indexed: Map = .empty;
    for (list.array.items, 0..) |item, i| {
        errdefer if (diagnostic) |d| {
            d.index = i;
        };
        const id = if (behavior == null) try rawMountTarget(a, item) else try mountTarget(a, item);
        try indexed.put(a, id, item);
    }
    list.array.shrinkRetainingCapacity(indexed.count());
    @memcpy(list.array.items, indexed.values());
    const mode = behavior orelse return;
    for (list.array.items) |*item| {
        if (item.* != .object) continue;
        const strip = @import("resource_metadata.zig").removeExtensions;
        strip(&item.object);
        for ([_]Str{ "bind", "volume", "image", "tmpfs" }) |key| {
            const options = item.object.getPtr(key) orelse continue;
            if (options.* == .object) strip(&options.object);
        }
    }
    if (!mode.normalize_defaults) return;
    for (list.array.items, 0..) |item, i| {
        if (item != .object) continue;
        errdefer if (diagnostic) |d| {
            d.index = i;
        };
        const target = item.object.getPtr("target") orelse return error.MissingMountField;
        if (target.* != .string) return error.ExpectedString;
        target.string = try cleanTarget(a, target.string, mode.launch);
    }
}

pub fn rawMountTarget(a: Allocator, value: Value) !Str {
    if (value == .string) {
        const spec = Mount.short(value.string, true) catch return value.string;
        return cleanTarget(a, spec.target, false);
    }
    if (value != .object) return error.ExpectedMount;
    return Mount.text(value.object, "target");
}

pub fn mountTarget(arena: Allocator, value: Value) !Str {
    if (value == .object) return Mount.text(value.object, "target");
    if (value != .string) return error.ExpectedMount;
    const spec = try Mount.short(value.string, false);
    return cleanTarget(arena, spec.target, false);
}

pub fn bindSource(arena: Allocator, directory: Str, source: Str, host: ?std.process.Environ) !Str {
    const home = if (host) |env| env.getPosix("HOME") orelse "" else "";
    const base = @import("paths.zig").Base{ .directory = directory, .home = home };
    return base.path(arena, source);
}

pub fn validateBindModes(entry: Map) !void {
    if (entry.get("bind")) |bind| {
        for ([_]Str{ "recursive", "selinux" }) |key| {
            if (bind.object.get(key)) |v| _ = try Mount.bindOption(key, v);
        }
    }
}

const Mount = struct {
    source: ?Str,
    target: Str,
    ro: bool,
    bind: bool,
    options: ?Map,
    consistency: ?Str = null,
    nocopy: bool = false,
    propagation: ?Str = null,
    selinux: ?Str = null,

    fn mountOptions(self: Mount, a: Allocator) !?Map {
        var result = self.options orelse return null;
        if (self.nocopy) try result.put(a, "nocopy", .{ .bool = true });
        if (self.propagation) |mode| try result.put(a, "propagation", .{ .string = mode });
        if (self.selinux) |mode| try result.put(a, "selinux", .{ .string = mode });
        return result;
    }

    fn flag(v: Value) !bool {
        return @import("yaml_scalar.zig").boolean(v) orelse error.InvalidMountFlag;
    }

    fn parse(arena: Allocator, value: Value, launch: bool) !Mount {
        var mount = try parseRaw(arena, value);
        if (launch) try mount.validateLaunch();
        if (value == .string) mount.target = try cleanTarget(arena, mount.target, launch);
        return mount;
    }

    fn parseRaw(arena: Allocator, value: Value) !Mount {
        if (value == .string) return short(value.string, false);
        if (value != .object) return error.ExpectedMount;
        const input = value.object;
        const Field = @import("compose_fields").ServiceMount;
        for (input.keys()) |key| {
            switch (std.meta.stringToEnum(Field, key) orelse return error.UnknownMountField) {
                .type, .source, .target, .read_only, .bind, .volume, .consistency => {},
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
                if (bind and try bindOption(key, v)) {
                    try fields.put(arena, key, v);
                    continue;
                }
                if (!bind and eq(u8, key, "subpath")) {
                    if (v != .string or !input.contains("source")) return error.InvalidVolumeSubpath;
                    try @import("../container/mount.zig").validateSubpath(v.string);
                    try fields.put(arena, key, v);
                    continue;
                }
                if (!bind and eq(u8, key, "labels")) {
                    try volumeLabels(arena, nested.object, &fields);
                    continue;
                }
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
            .consistency = try parseConsistency(input, bind),
        };
    }

    fn text(input: Map, key: Str) !Str {
        const v = input.get(key) orelse return error.MissingMountField;
        if (v != .string) return error.ExpectedString;
        return v.string;
    }

    fn short(raw: Str, template: bool) !Mount {
        // compose-go v2.17.0 format/volume.go ParseVolume returns
        // one- and two-byte anonymous targets without a volume block.
        if (raw.len > 0 and raw.len <= 2) return .{
            .source = null,
            .target = raw,
            .ro = false,
            .bind = false,
            .options = null,
        };
        const parts = try mountParts(raw, template);
        const source = parts[0].?;
        const target = parts[1] orelse return .{
            .source = null,
            .target = source,
            .ro = false,
            .bind = false,
            .options = .empty,
        };
        var spec = Mount{
            .source = source,
            .target = target,
            .ro = false,
            .bind = std.mem.startsWith(u8, source, "/") or std.mem.startsWith(u8, source, ".") or @import("paths.zig").homePath(source),
            .options = .empty,
        };
        var modes = std.mem.splitScalar(u8, parts[2] orelse "rw", ',');
        // compose-go v2.17.0 format/volume.go applies options left to right.
        while (modes.next()) |mode| {
            if (eq(u8, mode, "ro") or eq(u8, mode, "rw")) {
                spec.ro = eq(u8, mode, "ro");
            } else if (!spec.bind and eq(u8, mode, "nocopy")) {
                spec.nocopy = true;
            } else if (spec.bind and propagationMode(mode)) {
                spec.propagation = mode;
            } else if (spec.bind and labelMode(mode)) {
                spec.selinux = mode;
            } else if (!spec.bind or !hint(mode)) return error.UnsupportedMountMode;
        }
        return spec;
    }

    fn propagationMode(mode: Str) bool {
        return privateMode(mode) or eq(u8, mode, "shared") or eq(u8, mode, "rshared") or
            eq(u8, mode, "slave") or eq(u8, mode, "rslave");
    }

    fn validateLaunch(self: Mount) !void {
        if (!self.bind) return;
        if (self.propagation) |mode| {
            if (!privateMode(mode)) return error.UnsupportedMountMode;
        }
        const options = self.options orelse return;
        const mode = options.get("propagation") orelse return;
        if (!privateMode(mode.string)) return error.UnsupportedMount;
    }

    fn privateMode(mode: Str) bool {
        return eq(u8, mode, "private") or eq(u8, mode, "rprivate");
    }

    fn labelMode(mode: Str) bool {
        return eq(u8, mode, "z") or eq(u8, mode, "Z");
    }

    // Wick exposes one private filesystem per bind. There are no guest
    // submounts to propagate or relabel on the macOS sharing backend.
    fn bindOption(key: Str, value: Value) !bool {
        if (eq(u8, key, "create_host_path")) return false;
        if (value != .string) return error.UnsupportedMount;
        const mode = value.string;
        if (eq(u8, key, "propagation") and propagationMode(mode)) return true;
        if (eq(u8, key, "selinux") and labelMode(mode)) return true;
        if (eq(u8, key, "recursive")) {
            for ([_]Str{ "enabled", "disabled", "writable", "readonly" }) |allowed|
                if (eq(u8, mode, allowed)) return true;
        }
        return error.UnsupportedMount;
    }

    fn hint(mode: Str) bool {
        return eq(u8, mode, "consistent") or eq(u8, mode, "cached") or eq(u8, mode, "delegated");
    }

    fn parseConsistency(input: Map, bind: bool) !?Str {
        const value = input.get("consistency") orelse return null;
        if (!bind or value != .string or !hint(value.string)) return error.UnsupportedMountMode;
        return value.string;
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
// merging. Validate combined short and long mounts in memory.lower.
pub fn tmpfs(arena: Allocator, value: *Value) !void {
    if (value.* == .string) {
        var list = std.json.Array.init(arena);
        try list.append(value.*);
        value.* = .{ .array = list };
    }
    if (value.* != .array) return error.UnsupportedTmpfs;
    for (value.array.items) |item| if (item != .string) return error.UnsupportedTmpfs;
    try @import("merge.zig").uniqueList(arena, &value.array, "tmpfs");
}

pub fn normalizePorts(arena: Allocator, value: *Value, private: bool, config_only: bool) !void {
    if (private) return expose(arena, value, config_only);
    value.* = .{ .array = try ports(arena, value.*, if (config_only) .config else .launch) };
}

// Compose 05-services.md, expose. These are private declarations, not
// host bindings. Preserve ranges without allocating an entry per port.
fn expose(arena: Allocator, value: *Value, config_only: bool) !void {
    if (value.* != .array) return error.ExpectedPortList;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var count: usize = 0;
    for (value.array.items) |item| {
        if (item != .string) return error.ExpectedString;
        const raw = item.string;
        if (!config_only) try exposedPort(raw);
        if ((try seen.getOrPut(arena, raw)).found_existing) continue;
        value.array.items[count] = item;
        count += 1;
    }
    value.array.items.len = count;
}

fn exposedPort(raw: Str) !void {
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
}

// compose-go v2.17.0 types/ServicePortConfig and ParsePortConfig.
// Expand target ranges before deduplicating bindings. A range on the
// published side alone remains a request for one available host port.
const publish = @import("../network/publish.zig");
const max_ports = 4096;

const PortMode = enum { raw, config, launch };

pub fn ports(arena: Allocator, value: Value, mode: PortMode) !std.json.Array {
    if (value != .array or value.array.items.len == 0) return error.ExpectedPortList;
    var result = std.json.Array.init(arena);
    for (value.array.items) |item| {
        if (result.items.len >= max_ports) return error.TooManyPorts;
        if (item == .object) {
            try result.append(if (mode == .raw) item else .{ .object = try longPort(arena, item.object, mode == .launch) });
        } else if (item == .string) {
            try shortPorts(arena, &result, item.string, mode == .launch);
        } else return error.ExpectedShortPort;
    }
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    var count: usize = 0;
    for (result.items) |*item| {
        const key = try portIdentity(arena, item.object);
        if (mode == .config) omitPortDefaults(&item.object);
        if (mode != .raw) {
            if (item.object.getPtr("published")) |published| {
                if (published.* == .number_string) {
                    const digits = published.number_string;
                    published.* = .{ .string = digits };
                }
            }
        }
        const slot = try seen.getOrPut(arena, key);
        if (!slot.found_existing) {
            slot.value_ptr.* = count;
            count += 1;
        }
        result.items[slot.value_ptr.*] = item.*;
    }
    result.shrinkRetainingCapacity(count);
    return result;
}

// compose-go v2.17.0 types.ParsePortConfig uses Docker nat decimal
// parsing. Zero requests a dynamic host port, never a container port.
fn shortNumber(text: Str) !u16 {
    const digits = std.mem.cutPrefix(u8, text, "+") orelse text;
    if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null) return error.InvalidPort;
    return std.fmt.parseInt(u16, digits, 10) catch error.InvalidPort;
}

fn shortRange(text: Str) !publish.Range {
    var parts = std.mem.splitScalar(u8, text, '-');
    const first = try shortNumber(parts.first());
    const last = if (parts.next()) |end| try shortNumber(end) else first;
    if (last < first or parts.next() != null) return error.InvalidPort;
    return .{ .first = first, .last = last };
}

pub fn validateBindIp(ip: Str, launch: bool) !void {
    if (ip.len == 0) return error.UnsupportedIP;
    if (launch) {
        _ = try publish.Address.parseIp(ip);
        return;
    }
    if (std.mem.findScalar(u8, ip, '%') != null) return error.UnsupportedIP;
    _ = std.Io.net.IpAddress.parse(ip, 0) catch return error.UnsupportedIP;
}

// Compose-go v2.17.0 types/ParsePortConfig accepts bracketed and bare
// IPv6 addresses. Split the two port fields from the right first.
fn shortBindIp(raw: Str, launch: bool) !Str {
    if (raw.len == 0) return "";
    const ip = if (std.mem.cutPrefix(u8, raw, "[")) |rest|
        std.mem.cutSuffix(u8, rest, "]") orelse return error.UnsupportedIP
    else
        raw;
    if (ip.len == 0) return error.UnsupportedIP;
    try validateBindIp(ip, launch);
    return ip;
}

fn shortPorts(a: Allocator, result: *std.json.Array, text: Str, launch: bool) !void {
    var spec = std.mem.splitScalar(u8, text, '/');
    var parts = std.mem.splitBackwardsScalar(u8, spec.first(), ':');
    const suffix = spec.next() orelse "";
    const protocol = try std.ascii.allocLowerString(a, if (suffix.len == 0) "tcp" else suffix);
    if (spec.next() != null) return error.UnsupportedProtocol;
    if (!eq(u8, protocol, "tcp") and !eq(u8, protocol, "udp") and (launch or !eq(u8, protocol, "sctp"))) return error.UnsupportedProtocol;
    const targets = try shortRange(parts.first());
    if (targets.count() > max_ports - result.items.len) return error.TooManyPorts;
    const host = parts.next() orelse "";
    const ip = try shortBindIp(parts.rest(), launch);
    const hosts = if (host.len == 0) null else try shortRange(host);
    if (hosts) |range| {
        if (targets.count() > 1 and range.count() != targets.count()) return error.InvalidPort;
        if (launch and targets.count() == 1 and range.first == 0 and range.last != 0) return error.InvalidPort;
    }
    if (targets.first == 0) return error.ZeroTargetPort;
    const start = result.items.len;
    for (0..targets.count()) |offset| {
        var map: Map = .empty;
        try map.put(a, "mode", .{ .string = "ingress" });
        if (ip.len != 0) try map.put(a, "host_ip", .{ .string = ip });
        try map.put(a, "target", .{ .integer = @intCast(targets.first + offset) });
        if (hosts) |range| {
            const published = if (targets.count() == 1 and range.count() > 1)
                try std.fmt.allocPrint(a, "{d}-{d}", .{ range.first, range.last })
            else
                try std.fmt.allocPrint(a, "{d}", .{range.first + offset});
            try map.put(a, "published", .{ .string = published });
        }
        try map.put(a, "protocol", .{ .string = protocol });
        try result.append(.{ .object = map });
    }
    // ParsePortConfig sorts the "target/protocol" strings per input
    // entry. Sort completed pairs so the published offset stays intact.
    if (targets.count() > 1) std.mem.sort(Value, result.items[start..], {}, targetLess);
}

fn targetLess(_: void, left: Value, right: Value) bool {
    var a: [5]u8 = @splat(0);
    var b: [5]u8 = @splat(0);
    const x: u16 = @intCast(left.object.get("target").?.integer);
    const y: u16 = @intCast(right.object.get("target").?.integer);
    const len_a = std.fmt.printInt(&a, x, 10, .lower, .{});
    const len_b = std.fmt.printInt(&b, y, 10, .lower, .{});
    return std.mem.lessThan(u8, a[0..len_a], b[0..len_b]);
}

test "Compose mount identity cleans short paths and preserves long paths" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const raw = "/var//cache/./tmp/../app/";
    try std.testing.expectEqualStrings("/var/cache/app", try mountTarget(arena, .{ .string = raw }));
    var long: Map = .empty;
    try long.put(arena, "target", .{ .string = raw });
    try std.testing.expectEqualStrings(raw, try mountTarget(arena, .{ .object = long }));
    try std.testing.expectEqualStrings("/var/www/html", try mountTarget(arena, .{ .string = "./app:/var/www/html/" }));
    try std.testing.expectEqualStrings("/data", try mountTarget(arena, .{ .string = "db:/data//:ro" }));
    try std.testing.expectEqualStrings("/cache", try mountTarget(arena, .{ .string = "/cache/" }));
}

// compose-go v2.17.0 loader/interpolate.go casts target as decimal.
// types.ServicePortConfig uses uint32 and omits zero values on output.
fn longTarget(text: Str, launch: bool) !u32 {
    const digits = std.mem.cutPrefix(u8, text, "+") orelse text;
    if (digits.len == 0) return error.InvalidPort;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
    const target = std.fmt.parseInt(u32, digits, 10) catch return error.InvalidPort;
    if (launch and (target == 0 or target > std.math.maxInt(u16))) return error.InvalidPort;
    return target;
}

fn omitPortDefaults(map: *Map) void {
    if (map.get("target").?.integer == 0) _ = map.orderedRemove("target");
    for ([_]Str{ "mode", "name", "protocol", "app_protocol" }) |key| {
        const entry = map.get(key) orelse continue;
        if (entry.string.len == 0) _ = map.orderedRemove(key);
    }
}

// Compose 5.8.1 config supplies ingress and TCP for long bindings.
// Host and ingress both publish directly on the local engine.
fn longPort(arena: Allocator, input: Map, launch: bool) !Map {
    for (input.keys()) |key| {
        if (std.mem.startsWith(u8, key, "x-")) continue;
        _ = std.meta.stringToEnum(@import("compose_fields").ServicePort, key) orelse
            return error.UnknownPortField;
    }
    const target = try longTarget(try portText(input, "target", ""), launch);
    const published = try portText(input, "published", "");
    if (launch and published.len != 0 and !eq(u8, published, "0")) _ = try publish.Range.parse(published);
    const protocol = try portText(input, "protocol", "tcp");
    if (launch and !eq(u8, protocol, "tcp") and !eq(u8, protocol, "udp")) return error.UnsupportedProtocol;
    const mode = try portText(input, "mode", "ingress");
    if (launch and !eq(u8, mode, "host") and !eq(u8, mode, "ingress")) return error.UnsupportedPortMode;
    var result: Map = .empty;
    if (input.contains("name")) try result.put(arena, "name", .{ .string = try portText(input, "name", "") });
    try result.put(arena, "mode", .{ .string = mode });
    if (input.contains("host_ip")) {
        const ip = try portText(input, "host_ip", "");
        try validateBindIp(ip, launch);
        try result.put(arena, "host_ip", .{ .string = ip });
    }
    try result.put(arena, "target", .{ .integer = target });
    if (published.len != 0) try result.put(arena, "published", input.get("published").?);
    try result.put(arena, "protocol", .{ .string = protocol });
    if (input.contains("app_protocol")) try result.put(arena, "app_protocol", .{ .string = try portText(input, "app_protocol", "") });
    return result;
}

fn portText(map: Map, key: Str, fallback: Str) !Str {
    const value = map.get(key) orelse return fallback;
    if (value == .number_string and eq(u8, key, "published")) return value.number_string;
    if (value != .string) return error.InvalidPort;
    return value.string;
}

pub fn portIdentity(arena: Allocator, input: Map) !Str {
    const ip = try portText(input, "host_ip", "");
    const protocol = try portText(input, "protocol", "tcp");
    const target_value = input.get("target") orelse return error.InvalidPort;
    const target = if (target_value == .integer) try std.fmt.allocPrint(arena, "{d}", .{target_value.integer}) else try portText(input, "target", "");
    const host = try portText(input, "published", "");
    const address = if (eq(u8, ip, "0.0.0.0")) "" else ip;
    const prefix = if (address.len == 0) "" else ":";
    const separator = if (host.len == 0 and address.len == 0) "" else ":";
    // Short syntax expands into string publications. Long syntax can
    // carry an integer, which has a distinct key even with the same digits.
    const tag: Str = if ((input.get("published") orelse Value.null) == .number_string) "\x00integer:" else "";
    const key = try std.mem.concat(arena, u8, &.{ tag, address, prefix, host, separator, target });
    if (eq(u8, protocol, "tcp")) return key;
    return std.mem.concat(arena, u8, &.{ key, "/", protocol });
}

// Unselected services still have short or long input syntax. Compare
// resolved Engine names because multiple Compose keys may alias a volume.
pub fn retainedVolumes(arena: Allocator, project: Map, all: Map) !Map {
    const selected = project.get("services").?.object;
    var retained: Map = .empty;
    const volumes = project.get("volumes") orelse return retained;
    for (all.keys(), all.values()) |key, service| {
        if (selected.contains(key)) continue;
        const list = service.object.get("volumes") orelse continue;
        if (list != .array) return error.ExpectedMountList;
        for (list.array.items) |item| {
            if (memory.temporary(item) or images.matches(item)) continue;
            const mount = try Mount.parseRaw(arena, item);
            if (mount.bind) continue;
            const source = mount.source orelse continue;
            const definition = volumes.object.get(source) orelse continue;
            try retained.put(arena, definition.object.get("name").?.string, .null);
        }
    }
    return retained;
}

// Compose run overrides already carry the resolved name, including
// declarations that are absent from the selected service model.
pub fn externalVolume(project: Map, item: Map) ?Str {
    if (!eq(u8, item.get("type").?.string, "volume")) return null;
    const source = item.get("source") orelse return null;
    if (item.contains("run_volume")) return if (item.contains("run_external")) source.string else null;
    const volume = project.get("volumes").?.object.get(source.string).?.object;
    if (!volume.contains("external")) return null;
    return volume.get("name").?.string;
}

fn volumeLabels(arena: Allocator, input: Map, result: *Map) !void {
    try @import("labels.zig").resource(arena, input, result);
    const labels = result.get("labels") orelse return;
    if (labels.object.contains("com.docker.volume.anonymous")) return error.ReservedLabel;
}

// Compose v5.8.1 pkg/compose/create.go. Existing volumes retain the labels
// assigned at creation. A one-off -v can select an otherwise unused key.
pub fn attachVolumeLabels(arena: Allocator, project: Map, service: Map, volumes: []@import("../container/mount.zig").Mount, supported: bool) !void {
    const list = service.get("volumes") orelse return;
    for (list.array.items, volumes) |item, *mount| {
        const spec = item.object;
        if (!eq(u8, mount.Type, "volume") or mount.Source.len == 0) continue;
        const run = spec.contains("run_volume");
        const key = spec.get(if (run) "run_key" else "source") orelse continue;
        const definition = if (run) spec.get("run_definition").? else project.get("volumes").?.object.get(key.string).?;
        if (definition.object.contains("external")) continue;
        const user = definition.object.get("labels");
        if (!supported) {
            if (user != null) return error.VolumeLabelsUnavailable;
            continue;
        }
        var labels: Map = if (user) |value| try value.object.clone(arena) else .empty;
        try labels.put(arena, "com.docker.compose.project", project.get("name").?);
        try labels.put(arena, "com.docker.compose.volume", key);
        try @import("../container/labels.zig").validateInput(labels);
        var bytes: [@import("../volumes/volume_wire.zig").maximum]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        std.json.Stringify.value(Value{ .object = labels }, .{}, &writer) catch return error.LabelsTooLarge;
        if (mount.VolumeOptions == null) mount.VolumeOptions = .{ .object = .empty };
        try mount.VolumeOptions.?.object.put(arena, "Labels", .{ .object = labels });
    }
}

test "bind modes survive run overrides and inherited source rebasing" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const raw = "./src:/app:shared,rw,private,z,ro,Z";
    const run = try runVolume(a, raw, "/work", null);
    const inherited = try rebaseShortBind(a, raw, "/work/src");
    for ([_]Value{ run, inherited }) |volume| {
        try t.expectEqualStrings("/work/src", volume.object.get("source").?.string);
        const opts = volume.object.get("bind").?.object;
        try t.expectEqualStrings("private", opts.get("propagation").?.string);
        try t.expectEqualStrings("Z", opts.get("selinux").?.string);
    }
    try t.expect(run.object.get("read_only").?.bool);
    for ([_]Str{ "enabled", "disabled", "readonly", "writable" }) |mode|
        try t.expect(try Mount.bindOption("recursive", .{ .string = mode }));
    try t.expectError(error.UnsupportedMount, Mount.bindOption("recursive", .{ .string = "yes" }));
    try t.expectError(error.UnsupportedMount, Mount.bindOption("selinux", .{ .string = "private" }));
    const writable = try runVolume(a, "cache:/app:ro,nocopy,rw", "/work", null);
    try t.expect(!writable.object.contains("read_only"));
    try t.expect(writable.object.get("volume").?.object.get("nocopy").?.bool);
    for ([_]Str{ "shared", "rshared", "slave", "rslave" }) |mode| {
        const short = try std.fmt.allocPrint(a, "./src:/app:private,{s}", .{mode});
        try t.expectError(error.UnsupportedMountMode, runVolume(a, short, "/work", null));
        const doc = try std.fmt.allocPrint(a, "services: {{app: {{image: alpine, volumes: [{{type: bind, source: ./src, target: /app, bind: {{propagation: {s}}}}}]}}}}", .{mode});
        try t.expectError(error.UnsupportedMount, @import("model.zig").normalize(a, doc, .{ .fallback = "demo" }));
    }
    try t.expectError(error.UnsupportedMountMode, runVolume(a, "cache:/app:Z", "/work", null));
}

test "Compose published ports distinguish empty declarations from invalid bindings" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const project = try @import("model.zig").normalize(storage.allocator(), "services: {a: {image: x, ports: []}}", .{ .fallback = "demo" });
    const service = project.object.get("services").?.object.get("a").?.object;
    try std.testing.expect(!service.contains("ports"));
}
