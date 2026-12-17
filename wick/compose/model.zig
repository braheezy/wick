// compose-spec/compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 04-version-and-name.md, 05-services.md and 06-networks.md (implicit default).
const std = @import("std");
const fields = @import("compose_fields");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;

const services_max = 128;
const Options = struct {
    fallback: Str,
    directory: Str = "/",
    override: ?Str = null,
    diagnostic: ?*Diagnostic = null,
};

pub const Diagnostic = struct {
    service: ?Str = null,
    field: ?Str = null,
};

pub fn normalize(arena: Allocator, input: Str, options: Options) !Value {
    var scratch: Diagnostic = .{};
    const diagnostic = options.diagnostic orelse &scratch;
    diagnostic.* = .{};
    const raw = try @import("parse.zig").parse(arena, input);
    if (raw != .object) return error.ExpectedProject;
    var project = raw.object;
    for (project.keys()) |key| {
        diagnostic.field = key;
        const field = std.meta.stringToEnum(fields.Project, key) orelse
            return error.UnknownProjectField;
        switch (field) {
            .services, .name, .volumes => {},
            .version => if (project.get(key).? != .string) return error.InvalidVersion,
            else => return error.UnsupportedProjectField,
        }
    }
    diagnostic.field = null;
    _ = project.orderedRemove("version");
    const declared = if (project.get("name")) |v| try string(v) else options.fallback;
    const name = options.override orelse try projectName(arena, declared);
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return error.InvalidProjectName;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and
            byte != '-' and byte != '_') return error.InvalidProjectName;
    }
    try project.put(arena, "name", .{ .string = name });
    const services = project.get("services") orelse return error.MissingServices;
    if (services != .object or services.object.count() == 0) return error.ExpectedServices;
    if (services.object.count() > services_max) return error.TooManyServices;
    var network = false;
    for (services.object.keys(), services.object.values()) |key, *service| {
        if (key.len == 0) return error.InvalidServiceName;
        for (key) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') {
                return error.InvalidServiceName;
            }
        }
        diagnostic.service = key;
        if (service.* != .object) return error.ExpectedService;
        try normalizeService(arena, &service.object, diagnostic);
        diagnostic.* = .{};
        if (service.object.contains("networks")) network = true;
    }
    _ = try order(services.object);
    try @import("resources.zig").normalize(arena, &project, options.directory);
    if (network) {
        var config: Map = .empty;
        const id = try std.fmt.allocPrint(arena, "{s}_default", .{name});
        try config.put(arena, "name", .{ .string = id });
        try config.put(arena, "ipam", .{ .object = .empty });
        try project.put(arena, "networks", try defaultNetwork(arena, .{ .object = config }));
    }
    return .{ .object = project };
}

fn defaultNetwork(arena: Allocator, value: Value) !Value {
    var map: Map = .empty;
    try map.put(arena, "default", value);
    return .{ .object = map };
}

fn string(v: Value) !Str {
    if (v != .string) return error.ExpectedString;
    return v.string;
}

fn normalizeService(arena: Allocator, service: *Map, diagnostic: *Diagnostic) !void {
    for (service.keys(), service.values()) |key, *v| {
        diagnostic.field = key;
        const field = std.meta.stringToEnum(fields.Service, key) orelse
            return error.UnknownServiceField;
        switch (field) {
            .image => {
                const image = try string(v.*);
                if (image.len == 0 or std.mem.findAny(u8, image, " \r\n\t") != null) {
                    return error.InvalidImage;
                }
            },
            .command, .entrypoint => {
                if (v.* == .null) continue;
                if (v.* != .array) return error.ExpectedArgumentList;
                for (v.array.items) |item| _ = try string(item);
            },
            .network_mode => {
                if (!std.mem.eql(u8, try string(v.*), "none")) return error.UnsupportedNetworkMode;
            },
            .working_dir => {
                if (!std.fs.path.isAbsolute(try string(v.*))) return error.InvalidWorkingDirectory;
            },
            .ports => try @import("resources.zig").ports(arena, v.*),
            .volumes => {},
            .depends_on => v.* = try dependencies(arena, v.*),
            .environment => v.* = try environment(arena, v.*),
            else => return error.UnsupportedServiceField,
        }
    }
    diagnostic.field = null;
    if (!service.contains("image")) return error.MissingImage;
    if (!service.contains("command")) try service.put(arena, "command", .null);
    if (!service.contains("entrypoint")) try service.put(arena, "entrypoint", .null);
    if (!service.contains("network_mode")) {
        try service.put(arena, "networks", try defaultNetwork(arena, .null));
    }
}

fn environment(arena: Allocator, value: Value) !Value {
    var map: Map = .empty;
    switch (value) {
        .object => |object| {
            for (object.values()) |v| _ = try string(v);
            map = object;
        },
        .array => |list| {
            for (list.items) |v| {
                const item = try string(v);
                const i = std.mem.findScalar(u8, item, '=') orelse return error.UnresolvedVariable;
                try map.put(arena, item[0..i], .{ .string = item[i + 1 ..] });
            }
        },
        else => return error.InvalidEnvironment,
    }
    if (map.count() == 0 or map.contains("")) return error.InvalidEnvironment;
    return .{ .object = map };
}

// compose-go loader.NormalizeProjectName behavior is exercised by compare.py.
fn projectName(arena: Allocator, raw: Str) !Str {
    const buffer = try arena.alloc(u8, raw.len);
    var len: usize = 0;
    for (raw) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) {
            if (len == 0 or (byte != '-' and byte != '_')) continue;
        }
        buffer[len] = std.ascii.toLower(byte);
        len += 1;
    }
    return buffer[0..len];
}

fn dependencies(arena: Allocator, value: Value) !Value {
    if (value != .array or value.array.items.len == 0) return error.ExpectedDependencies;
    var map: Map = .empty;
    for (value.array.items) |item| {
        const key = try string(item);
        if (map.contains(key)) return error.DuplicateDependency;
        var options: Map = .empty;
        try options.put(arena, "condition", .{ .string = "service_started" });
        try options.put(arena, "required", .{ .bool = true });
        try map.putNoClobber(arena, key, .{ .object = options });
    }
    return .{ .object = map };
}

// Each successful pass resolves at least one service, even in reverse order.
pub fn order(services: Map) ![services_max]u8 {
    var indices: [services_max]u8 = undefined;
    var ready: [services_max]bool = @splat(false);
    std.debug.assert(services.count() <= ready.len);
    var count: usize = 0;
    for (0..services.count()) |_| {
        const before = count;
        for (services.values(), 0..) |service, i| {
            if (ready[i]) continue;
            if (service.object.get("depends_on")) |deps| {
                var blocked = false;
                for (deps.object.keys()) |key| {
                    const index = services.getIndex(key) orelse return error.UndefinedDependency;
                    if (!ready[index]) blocked = true;
                }
                if (blocked) continue;
            }
            indices[count] = @intCast(i);
            ready[i] = true;
            count += 1;
        }
        if (count == services.count()) return indices;
        if (before == count) return error.DependencyCycle;
    }
    unreachable;
}

test "normalize a two-service project without Docker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try normalize(arena.allocator(),
        \\name: Demo_Project
        \\services:
        \\  web:
        \\    image: alpine
        \\    depends_on: [db]
        \\    environment: ["KEY=a=b"]
        \\  db: {image: redis}
    , .{ .fallback = "unused" });
    try std.testing.expectEqualStrings("demo_project", result.object.get("name").?.string);
    const services = result.object.get("services").?.object;
    const web = services.get("web").?.object;
    const db = web.get("depends_on").?.object.get("db").?.object;
    try std.testing.expect(db.get("required").?.bool);
    const env = web.get("environment").?.object;
    try std.testing.expectEqualStrings("a=b", env.get("KEY").?.string);
}

test "reject malformed, ambiguous and unsupported Compose inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { Str, anyerror }{
        .{ "services: [", error.InvalidYaml },
        .{ "services: {}\nservices: {}", error.DuplicateKey },
        .{ "services: {}\n---\nservices: {}", error.MultipleDocuments },
        .{ "services: &s [*s]", error.UnsupportedAlias },
        .{ "services: [[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]", error.TooDeep },
        .{ "services: {a: {image: x, build: .}}", error.UnsupportedServiceField },
        .{ "services: {a: {imgae: x}}", error.UnknownServiceField },
        .{ "services: {a: {image: '$VAR'}}", error.UnsupportedInterpolation },
        .{ "services: {a: {image: x, depends_on: [b]}}", error.UndefinedDependency },
        .{ "services: {a: {image: x, depends_on: [a]}}", error.DependencyCycle },
    };
    for (cases) |case| {
        try std.testing.expectError(case[1], normalize(arena.allocator(), case[0], .{
            .fallback = "test",
        }));
    }
}
