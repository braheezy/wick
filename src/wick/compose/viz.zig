// Docker Compose v5.8.1 cmd/compose/viz.go. Emit DOT without invoking Graphviz.
const std = @import("std");
const Writer = std.Io.Writer;
const Map = std.json.ObjectMap;
const Str = []const u8;

pub fn parse(arena: std.mem.Allocator, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !Options {
    var result = Options{};
    var scanner = @import("../compat/parser.zig").Compose.init(.@"alpha viz", args).reportTo(diagnostic);
    while (try scanner.next()) |token| {
        const flag = token.id orelse {
            selection.mode = .config_target;
            try selection.targets.put(arena, token.value, .null);
            continue;
        };
        const enabled = std.mem.eql(u8, token.value, "true");
        switch (flag) {
            .image => result.image = enabled,
            .networks => result.networks = enabled,
            .ports => result.ports = enabled,
            .spaces => result.spaces = enabled,
            .@"dry-run" => {},
            .@"indentation-size" => {
                result.width = try std.fmt.parseInt(u8, token.value, 10);
                if (result.width > 64) return error.Usage;
            },
            else => return error.NotYetSupported,
        }
    }
    return result;
}

pub const Options = struct {
    width: u8 = 1,
    spaces: bool = false,
    image: bool = false,
    networks: bool = false,
    ports: bool = false,

    pub fn write(self: Options, a: std.mem.Allocator, project: Map, out: *Writer) !void {
        const services = project.get("services").?.object;
        const padding: [64]u8 = @splat(if (self.spaces) ' ' else '\t');
        const indent = padding[0..self.width];
        try out.print("digraph \"{s}\" {{\n{s}layout=dot;\n", .{ project.get("name").?.string, indent });
        for (services.keys(), services.values()) |name, service| {
            try out.print("{s}\"{s}\" [style=\"filled\" label=<<font point-size=\"15\">{s}</font>", .{ indent, name, name });
            if (self.networks) if (service.object.get("networks")) |nets| {
                if (nets.object.count() > 0) {
                    try section(out, "Networks");
                    for (nets.object.keys()) |key| {
                        try out.writeAll("<br/>");
                        try escape(out, key);
                    }
                    try out.writeAll("</font>");
                }
            };
            if (self.ports) if (service.object.get("ports")) |ports| {
                if (ports.array.items.len > 0) {
                    try section(out, "Ports");
                    for (ports.array.items) |port| try binding(out, port.object);
                    try out.writeAll("</font>");
                }
            };
            if (self.image) {
                try section(out, "Image");
                try out.writeAll("<br/>");
                try escape(out, try @import("model.zig").imageName(a, project, name));
                try out.writeAll("</font>");
            }
            try out.writeAll(">];\n");
        }
        try out.writeByte('\n');
        for (services.keys(), services.values()) |name, service| {
            const deps = service.object.get("depends_on") orelse continue;
            for (deps.object.keys()) |dep| {
                if (services.contains(dep)) try out.print("{s}\"{s}\" -> \"{s}\";\n", .{ indent, name, dep });
            }
        }
        try out.writeAll("}\n\n");
    }
};

fn binding(out: *Writer, port: Map) !void {
    try out.writeAll("<br/>");
    for ([_]Str{ "host_ip", "published" }) |key| {
        const field = port.get(key) orelse continue;
        try escape(out, field.string);
        try out.writeByte(':');
    }
    const target = if (port.get("target")) |number| number.integer else 0;
    try out.print("{d} (", .{target});
    if (port.get("protocol")) |protocol| try escape(out, protocol.string);
    try out.writeAll(", ");
    if (port.get("mode")) |mode| try escape(out, mode.string);
    try out.writeByte(')');
}

fn section(out: *Writer, title: Str) !void {
    try out.print("<font point-size=\"10\"><br/><br/><b>{s}:</b>", .{title});
}

fn escape(out: *Writer, value: Str) !void {
    for (value) |ch| switch (ch) {
        '<' => try out.writeAll("&lt;"),
        '>' => try out.writeAll("&gt;"),
        '&' => try out.writeAll("&amp;"),
        else => try out.writeByte(ch),
    };
}
