// Compose v5.8.1 cmd/compose/config.go renders the normalized project as YAML.
// JSON includes null command/entrypoint and empty IPAM defaults omitted by YAML.
const std = @import("std");
const Yaml = @import("yaml").Stringify;
const Value = std.json.Value;

pub fn write(project: Value, out: *std.Io.Writer) !void {
    var writer: Yaml = .init(out, .{});
    try node(&writer, project, .project, 0);
    try writer.endDocument();
}

const Scope = enum { project, services, service, build, networks, network, ulimits, ulimit, other };

fn childScope(scope: Scope, key: []const u8) Scope {
    return switch (scope) {
        .project => if (std.mem.eql(u8, key, "services") or std.mem.eql(u8, key, "jobs"))
            .services
        else if (std.mem.eql(u8, key, "networks"))
            .networks
        else
            .other,
        .services => .service,
        .networks => .network,
        .service => if (std.mem.eql(u8, key, "build")) .build else if (std.mem.eql(u8, key, "ulimits")) .ulimits else .other,
        .build => if (std.mem.eql(u8, key, "ulimits")) .ulimits else .other,
        .ulimits => .ulimit,
        else => .other,
    };
}

fn omit(scope: Scope, key: []const u8, value: Value) bool {
    if (scope == .service and value == .null) {
        return std.mem.eql(u8, key, "command") or std.mem.eql(u8, key, "entrypoint");
    }
    if (scope == .network and std.mem.eql(u8, key, "ipam")) {
        return value == .object and value.object.count() == 0;
    }
    return false;
}

fn node(writer: *Yaml, value: Value, scope: Scope, depth: usize) Yaml.Error!void {
    // The normalized tree derives from the bounded Compose parser.
    std.debug.assert(depth < Yaml.max_depth);
    switch (value) {
        .null => try writer.write(null),
        .bool => |v| try writer.write(v),
        .integer => |v| try writer.write(v),
        .float => |v| try writer.write(v),
        .number_string => |v| try writer.print("{s}", .{v}),
        .string => |v| try writer.write(v),
        .array => |array| {
            try writer.beginSequence();
            for (array.items) |item| try node(writer, item, .other, depth + 1);
            try writer.endSequence();
        },
        .object => |object| {
            try writer.beginMapping();
            if (scope == .ulimit) {
                for ([_][]const u8{ "soft", "hard" }) |key| {
                    if (object.contains(key)) continue;
                    try writer.mappingKey(key);
                    try writer.write(@as(i64, 0));
                }
            }
            for (object.keys(), object.values()) |key, child| {
                if (omit(scope, key, child)) continue;
                try writer.mappingKey(key);
                try node(writer, child, childScope(scope, key), depth + 1);
            }
            try writer.endMapping();
        },
    }
}
