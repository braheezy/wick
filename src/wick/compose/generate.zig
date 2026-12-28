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
    try out.writeAll("};\npub const Deployment = enum {\n");
    const deployment = defs.get("deployment").?.object;
    try properties(out, deployment);
    const resources = deployment.get("properties").?.object.get("resources").?.object;
    try out.writeAll("};\npub const DeployResources = enum {\n");
    try properties(out, resources);
    try out.writeAll("};\npub const DeployLimits = enum {\n");
    try properties(out, resources.get("properties").?.object.get("limits").?.object);
    const container = defs.get("container_spec").?.object.get("properties").?.object;
    const volumes = container.get("volumes").?.object.get("items").?.object;
    try out.writeAll("};\npub const ServiceMount = enum {\n");
    try properties(out, volumes.get("oneOf").?.array.items[1].object);
    const workload = defs.get("workload_spec").?.object;
    try out.writeAll("};\npub const Dependency = enum {\n");
    const depends = workload.get("properties").?.object.get("depends_on").?.object;
    const patterns = depends.get("oneOf").?.array.items[1].object.get("patternProperties").?.object;
    if (patterns.count() != 1) return error.UnsupportedDependencySchema;
    try properties(out, patterns.values()[0].object);
    const build = workload.get("properties").?.object.get("build").?.object;
    try out.writeAll("};\npub const Build = enum {\n");
    try properties(out, build.get("oneOf").?.array.items[1].object);
    try out.writeAll("};\npub const Secret = enum {\n");
    try properties(out, defs.get("secret").?.object);
    try out.writeAll("};\npub const Grant = enum {\n");
    const grant = defs.get("service_config_or_secret").?.object.get("items").?.object;
    try properties(out, grant.get("oneOf").?.array.items[1].object);
    try out.writeAll("};\n");
    try out.flush();
}

fn properties(out: *std.Io.Writer, object: std.json.ObjectMap) !void {
    for (object.get("properties").?.object.keys()) |key| {
        try out.print("    @\"{f}\",\n", .{std.zig.fmtString(key)});
    }
}
