// compose-spec/compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// schema/compose-spec.json, root properties and $defs/service including allOf.
const std = @import("std");
const schema = @embedFile("compose-spec.json");

pub fn main(init: std.process.Init) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(schema, &digest, .{});
    const pin = "49eb9a1e1de41315949f302f8e6221bb42acd6038977f7c0974e38596ec4cdf6";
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
    try out.writeAll("};\n");
    try out.flush();
}

fn properties(out: *std.Io.Writer, object: std.json.ObjectMap) !void {
    for (object.get("properties").?.object.keys()) |key| {
        try out.print("    @\"{f}\",\n", .{std.zig.fmtString(key)});
    }
}
