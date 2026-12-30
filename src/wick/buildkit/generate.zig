// Compile the local protobuf projection into complete wire keys and RPC paths.
// The schema uses one declaration per line. No host protoc or network needed.
const std = @import("std");
const schema = @embedFile("wire.schema");
const Str = []const u8;
const eq = std.mem.eql;
pub fn main(init: std.process.Init) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(schema, &digest, .{});
    if (!eq(u8, &std.fmt.bytesToHex(digest, .lower), "4454cb373d6c2db8822dd862ada9d74f1a6f93d9ba19a63b2c2939c63e4a458f")) return error.SchemaDrift;
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buf);
    const out = &writer.interface;
    var package: Str = "";
    var service: Str = "";
    var enumeration = false;
    var lines = std.mem.tokenizeScalar(u8, schema, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t(;=");
        const first = words.next() orelse continue;
        if (eq(u8, first, "//")) continue;
        if (eq(u8, first, "}")) {
            try out.writeAll("};\n");
            continue;
        }
        const name = words.next() orelse return error.InvalidSchema;
        if (eq(u8, first, "package")) {
            package = name;
            continue;
        }
        if (eq(u8, first, "service") or eq(u8, first, "message") or eq(u8, first, "enum")) {
            enumeration = eq(u8, first, "enum");
            service = name;
            try out.print("pub const {s}=struct{{\n", .{name});
        } else if (eq(u8, first, "rpc")) {
            try out.print("pub const {s}=\"/{s}.{s}/{s}\";\n", .{ name, package, service, name });
        } else if (enumeration) {
            try out.print("pub const {s}={d};\n", .{ first, try std.fmt.parseInt(u32, name, 10) });
        } else {
            const field = if (eq(u8, first, "repeated") or std.mem.startsWith(u8, first, "map<")) words.next() orelse return error.InvalidSchema else name;
            const id = try std.fmt.parseInt(u29, words.next() orelse return error.InvalidSchema, 10);
            const scalar = std.meta.stringToEnum(enum { int32, int64, uint32, uint64, bool, PacketType, WriteAction, BuildHistoryEventType }, first) != null;
            try out.print("pub const @\"{s}\":u32={d};\n", .{ field, @as(u32, id) * 8 + @as(u32, if (scalar) 0 else 2) });
        }
    }
    try out.flush();
}
