// compose-spec/compose-spec revision in compat/pins.json,
// schema/compose-spec.json, root properties and $defs/service including allOf.
const std = @import("std");
const schema = @embedFile("compose-spec.json");

pub fn main(init: std.process.Init) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(schema, &digest, .{});
    const Pins = struct { schema: struct { sha256: []const u8 } };
    const pins = try std.json.parseFromSliceLeaky(
        Pins,
        init.arena.allocator(),
        @embedFile("compat_pins"),
        .{ .ignore_unknown_fields = true },
    );
    const pin = pins.schema.sha256;
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), pin)) return error.SchemaDrift;

    const arena = init.arena.allocator();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, schema, .{});
    const defs = root.object.get("$defs").?.object;
    const service = defs.get("service").?.object;
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &writer.interface;
    try out.writeAll("pub const Project = enum {\n");
    try properties(out, root.object);
    const include = defs.get("include").?.object.get("oneOf").?.array.items[1].object;
    try out.writeAll("};\npub const Include = enum {\n");
    try properties(out, include);
    try out.writeAll("};\npub const Service = enum {\n");
    for (service.get("allOf").?.array.items) |part| {
        const ref = part.object.get("$ref").?.string;
        const prefix = "#/$defs/";
        if (!std.mem.startsWith(u8, ref, prefix)) return error.UnsupportedReference;
        const base = defs.get(ref[prefix.len..]).?.object;
        if (base.contains("allOf")) return error.NestedComposition;
        try properties(out, base);
    }
    try properties(out, service);
    try out.writeAll("};\npub const ContainerSpec = enum {\n");
    try properties(out, defs.get("container_spec").?.object);
    const develop = defs.get("development").?.object;
    try out.writeAll("};\npub const Develop = enum {\n");
    try properties(out, develop);
    const rules = develop.get("properties").?.object.get("watch").?.object;
    const rule = rules.get("items").?.object;
    try out.writeAll("};\npub const Watch = enum {\n");
    try properties(out, rule);
    try out.writeAll("};\npub const Hook = enum {\n");
    try properties(out, defs.get("service_hook").?.object);
    try out.writeAll("};\npub const WatchAction = enum {\n");
    const action = rule.get("properties").?.object.get("action").?.object;
    for (action.get("enum").?.array.items) |item| {
        try out.print("    @\"{f}\",\n", .{std.zig.fmtString(item.string)});
    }
    const extends = service.get("properties").?.object.get("extends").?.object;
    try out.writeAll("};\npub const Extends = enum {\n");
    try properties(out, extends.get("oneOf").?.array.items[1].object);
    try out.writeAll("};\npub const EnvFile = enum {\n");
    const files = defs.get("env_file").?.object.get("oneOf").?.array.items[1].object;
    try properties(out, files.get("items").?.object.get("oneOf").?.array.items[1].object);
    try out.writeAll("};\npub const Healthcheck = enum {\n");
    try properties(out, defs.get("healthcheck").?.object);
    const container = defs.get("container_spec").?.object.get("properties").?.object;
    try networkFields(out, container);
    const volumes = container.get("volumes").?.object.get("items").?.object;
    try mountFields(out, defs, volumes);
    const workload = defs.get("workload_spec").?.object;
    const ports = workload.get("properties").?.object.get("ports").?.object.get("items").?.object;
    try out.writeAll("pub const ServicePort = enum {\n");
    try properties(out, ports.get("oneOf").?.array.items[2].object);
    try out.writeAll("};\npub const Dependency = enum {\n");
    const depends = workload.get("properties").?.object.get("depends_on").?.object;
    const patterns = depends.get("oneOf").?.array.items[1].object.get("patternProperties").?.object;
    if (patterns.count() != 1) return error.UnsupportedDependencySchema;
    try properties(out, patterns.values()[0].object);
    const build = workload.get("properties").?.object.get("build").?.object;
    try out.writeAll("};\npub const Build = enum {\n");
    try properties(out, build.get("oneOf").?.array.items[1].object);
    try resourceFields(out, defs);
    try out.writeAll("};\npub const Grant = enum {\n");
    const grant = defs.get("service_config_or_secret").?.object.get("items").?.object;
    try properties(out, grant.get("oneOf").?.array.items[1].object);
    try out.writeAll("};\n");
    try nestedShape(out, defs, "Grant", grant.get("oneOf").?.array.items[1].object);
    try emitStrings(out, defs, .{
        .build = build,
        .volumes = volumes,
        .ports = ports,
        .grant = grant,
        .rule = rule,
        .extends = extends,
    });
    try serviceShapes(out, defs);
    try out.flush();
}

const Map = std.json.ObjectMap;
const Nested = struct {
    build: Map,
    volumes: Map,
    ports: Map,
    grant: Map,
    rule: Map,
    extends: Map,
};

fn emitStrings(out: *std.Io.Writer, defs: Map, nested: Nested) !void {
    try out.writeAll("pub const Strings = struct {\n");
    try out.writeAll("    pub const Field = struct { key: []const u8, scalar: bool, list: enum { none, strings, numbers } };\n");
    for ([_][]const u8{
        "service",        "container_spec", "workload_spec", "network",     "volume",
        "secret",         "config",         "service_hook",  "healthcheck", "job",
        "pre_start_hook",
    }) |name| try stringFields(out, defs, name, defs.get(name).?.object);
    try stringFields(out, defs, "build", nested.build.get("oneOf").?.array.items[1].object);
    try stringFields(out, defs, "mount", nested.volumes.get("oneOf").?.array.items[1].object);
    try stringFields(out, defs, "port", nested.ports.get("oneOf").?.array.items[2].object);
    try stringFields(out, defs, "grant", nested.grant.get("oneOf").?.array.items[1].object);
    try stringFields(out, defs, "watch", nested.rule);
    try stringFields(out, defs, "extends", nested.extends.get("oneOf").?.array.items[1].object);
    try out.writeAll("};\n");
}

fn resourceFields(out: *std.Io.Writer, defs: Map) !void {
    try out.writeAll("};\npub const Network = enum {\n");
    try properties(out, defs.get("network").?.object);
    try out.writeAll("};\npub const Volume = enum {\n");
    try properties(out, defs.get("volume").?.object);
    try out.writeAll("};\npub const Secret = enum {\n");
    try properties(out, defs.get("secret").?.object);
    try out.writeAll("};\npub const Config = enum {\n");
    try properties(out, defs.get("config").?.object);
}

fn networkFields(out: *std.Io.Writer, container: std.json.ObjectMap) !void {
    const networks = container.get("networks").?.object.get("oneOf").?.array.items[1].object;
    const members = networks.get("patternProperties").?.object;
    if (members.count() != 1) return error.UnsupportedNetworkSchema;
    try out.writeAll("};\npub const ServiceNetwork = enum {\n");
    try properties(out, members.values()[0].object.get("oneOf").?.array.items[0].object);
}

fn properties(out: *std.Io.Writer, object: std.json.ObjectMap) !void {
    for (object.get("properties").?.object.keys()) |key| {
        try out.print("    @\"{f}\",\n", .{std.zig.fmtString(key)});
    }
}

// Follow local references and oneOf alternatives, including string lists
// whose sibling form is a map. Map values are validated separately.
const Kind = enum { string, number, integer, boolean, object, array, null };
const Kinds = std.EnumSet(Kind);

const Shape = struct {
    kinds: Kinds = .empty,
    elements: Kinds = .empty,
    string: bool = false,
    other: bool = false,
    list: enum { none, strings, numbers } = .none,

    fn visit(self: *Shape, defs: Map, spec: Map, depth: u8) anyerror!void {
        if (depth == 8) return error.NestedComposition;
        if (spec.get("$ref")) |ref| {
            const name = std.mem.cutPrefix(u8, ref.string, "#/$defs/") orelse return error.UnsupportedReference;
            const target = defs.get(name) orelse return error.UnsupportedReference;
            return self.visit(defs, target.object, depth + 1);
        }
        if (spec.get("oneOf")) |options| {
            for (options.array.items) |option| try self.visit(defs, option.object, depth + 1);
            return;
        }
        const kind = spec.get("type") orelse return;
        if (kind == .array) {
            for (kind.array.items) |part| self.add(part.string);
        } else if (std.mem.eql(u8, kind.string, "array")) {
            self.kinds.insert(.array);
            const items = spec.get("items") orelse return;
            var element: Shape = .{};
            try element.visit(defs, items.object, depth + 1);
            self.elements.setUnion(element.kinds);
            if (element.string) self.list = if (element.other) .numbers else .strings;
        } else self.add(kind.string);
    }

    fn add(self: *Shape, kind: []const u8) void {
        self.kinds.insert(std.meta.stringToEnum(Kind, kind) orelse unreachable);
        if (std.mem.eql(u8, kind, "string")) {
            self.string = true;
        } else if (!std.mem.eql(u8, kind, "object") and !std.mem.eql(u8, kind, "null")) self.other = true;
    }
};

fn stringFields(out: *std.Io.Writer, defs: Map, name: []const u8, object: Map) !void {
    try out.print("    pub const {s} = [_]Field{{", .{name});
    const fields = object.get("properties").?.object;
    for (fields.keys(), fields.values()) |key, spec| {
        var shape: Shape = .{};
        try shape.visit(defs, spec.object, 0);
        const scalar = shape.string and !shape.other;
        if (!scalar and shape.list == .none) continue;
        try out.print(".{{.key=\"{f}\",.scalar={},.list=.{s}}},", .{ std.zig.fmtString(key), scalar, @tagName(shape.list) });
    }
    try out.writeAll("};\n");
}

// Reuse the schema traversal for raw config, where unexpanded strings
// must be distinguished from YAML numbers, booleans and collections.
fn serviceShapes(out: *std.Io.Writer, defs: Map) !void {
    try out.writeAll("pub const Kind = enum {");
    for (std.meta.tags(Kind)) |kind| try out.print("@\"{s}\",", .{@tagName(kind)});
    try out.writeAll("};\npub const Shape = struct { allowed: []const Kind, items: []const Kind };\n");
    try out.writeAll("pub fn serviceShape(field: Service) Shape { return switch (field) {\n");
    for ([_][]const u8{ "container_spec", "workload_spec", "service" }) |section| {
        const props = defs.get(section).?.object.get("properties").?.object;
        try emitShapes(out, defs, props);
    }
    try out.writeAll("}; }\n");
    const workload = defs.get("workload_spec").?.object.get("properties").?.object;
    const build = workload.get("build").?.object.get("oneOf").?.array.items[1].object;
    const depends = workload.get("depends_on").?.object.get("oneOf").?.array.items[1].object;
    const edge = depends.get("patternProperties").?.object.values()[0].object;
    const ports = workload.get("ports").?.object.get("items").?.object;
    try nestedShape(out, defs, "ServicePort", ports.get("oneOf").?.array.items[2].object);
    try nestedShape(out, defs, "Build", build);
    try nestedShape(out, defs, "Healthcheck", defs.get("healthcheck").?.object);
    try nestedShape(out, defs, "Dependency", edge);
    try nestedShape(out, defs, "Hook", defs.get("service_hook").?.object);
}

fn nestedShape(out: *std.Io.Writer, defs: Map, name: []const u8, spec: Map) !void {
    try out.print("pub fn shape{s}(field: {s}) Shape {{ return switch (field) {{\n", .{ name, name });
    try emitShapes(out, defs, spec.get("properties").?.object);
    try out.writeAll("}; }\n");
}

fn emitKinds(out: *std.Io.Writer, kinds: Kinds) !void {
    try out.writeAll("&.{");
    for (std.meta.tags(Kind)) |kind| {
        if (kinds.contains(kind)) try out.print(".@\"{s}\",", .{@tagName(kind)});
    }
    try out.writeAll("}");
}

fn emitShapes(out: *std.Io.Writer, defs: Map, props: Map) !void {
    for (props.keys(), props.values()) |key, spec| {
        var shape: Shape = .{};
        try shape.visit(defs, spec.object, 0);
        try out.print(".@\"{f}\" => .{{.allowed=", .{std.zig.fmtString(key)});
        try emitKinds(out, shape.kinds);
        try out.writeAll(",.items=");
        try emitKinds(out, shape.elements);
        try out.writeAll("},\n");
    }
}

fn mountFields(out: *std.Io.Writer, defs: Map, volumes: Map) !void {
    try out.writeAll("};\npub const ServiceMount = enum {\n");
    const mount = volumes.get("oneOf").?.array.items[1].object;
    try properties(out, mount);
    try out.writeAll("};\n");
    try nestedShape(out, defs, "ServiceMount", mount);
    for ([_][]const u8{ "bind", "volume", "tmpfs", "image" }, [_][]const u8{ "MountBind", "MountVolume", "MountTmpfs", "MountImage" }) |key, name| {
        const options = mount.get("properties").?.object.get(key).?.object;
        try out.print("pub const {s} = enum {{\n", .{name});
        try properties(out, options);
        try out.writeAll("};\n");
        try nestedShape(out, defs, name, options);
    }
}
