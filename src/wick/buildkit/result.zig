// BuildKit v0.26.2 client/solve.go, exporter/containerimage/exptypes.
// Progress is streamed to stderr. ExporterResponse is a protobuf string map.
const std = @import("std");
const u = @import("../runtime/util.zig");
const p = @import("proto.zig");
const t = p.tags;
const output = @import("../progress/report.zig");
const write = output.diagnostic;
const Request = @import("request.zig");
pub const Progress = struct {
    a: u.A,
    registry: *@import("RegistryRetry.zig"),
    quiet: bool,
    logs: output.BuildLogs = .{},
    target: u.Str = "build",
    build: @import("../progress/build.zig") = .{},

    fn vertex(self: *Progress, data: u.Str) !void {
        const err = try p.get(data, t.Vertex.@"error");
        self.registry.vertex(try p.get(data, t.Vertex.name), err);
        if (self.quiet) return;
        if (err.len != 0) {
            try self.logs.finish(self.target);
            try write(2, "ERROR ");
            try write(2, err);
            try write(2, "\n");
        }
        const sample = try self.build.observe(self.a, data) orelse return;
        if (output.rich()) {
            var buf: [160]u8 = undefined;
            const detail = try std.fmt.bufPrint(&buf, "{f}", .{sample});
            output.emit(.{ .action = "build", .name = self.target, .phase = .progress, .detail = detail, .build = sample });
        } else if (err.len == 0 and (sample.state == .cached or sample.discovered)) {
            const name = try p.get(data, t.Vertex.name);
            if (name.len == 0) return;
            if (sample.state == .cached) try write(2, "CACHED ");
            try write(2, name);
            try write(2, "\n");
        }
    }

    pub fn report(self: *Progress, bytes: u.Str) !void {
        var rows = p.Decode{ .rest = bytes };
        while (try rows.next()) |row| {
            if (self.quiet and row.tag != t.StatusResponse.vertexes) continue;
            switch (row.tag) {
                t.StatusResponse.vertexes => try self.vertex(row.data),
                t.StatusResponse.logs => {
                    const step = self.build.stepFor(try p.get(row.data, t.VertexLog.vertex));
                    try self.logs.push(self.target, step, try p.get(row.data, t.VertexLog.msg));
                },
                t.StatusResponse.warnings => try write(2, try p.get(row.data, t.VertexWarning.short)),
                else => {},
            }
        }
    }
};
fn index(req: *Request, root: u.Str, descriptor: u.V) !void {
    const a = req.a;
    const bytes = try u.json(a, .{ .schemaVersion = 2, .mediaType = "application/vnd.oci.image.index.v1+json", .manifests = &[_]u.V{descriptor} });
    try u.write(req.io, try u.fmt(a, "{s}/oci-layout", .{root}), "{\"imageLayoutVersion\":\"1.0.0\"}", true);
    try u.write(req.io, try u.fmt(a, "{s}/index.json", .{root}), bytes, true);
}
pub fn metadata(req: *Request, bytes: u.Str) !u.V {
    const a = req.a;
    var result = u.V{ .object = .empty };
    var rows = p.Decode{ .rest = bytes };
    while (try rows.next()) |row| {
        if (row.tag != t.SolveResponse.ExporterResponse) continue;
        const key = try a.dupe(u8, try p.get(row.data, 10));
        const value = try a.dupe(u8, try p.get(row.data, 18));
        var v = u.V{ .string = value };
        if (u.eq(u8, key, "containerimage.descriptor")) {
            const dec = std.base64.standard.Decoder;
            const data = try a.alloc(u8, try dec.calcSizeForSlice(value));
            try dec.decode(data, value);
            v = try u.parse(a, data);
            if (req.writable.get("export")) |root| try index(req, root, v);
        } else if (u.eq(u8, key, "cache.manifest")) {
            var it = req.cache_tags.iterator();
            while (it.next()) |entry| {
                const root = req.writable.get(entry.key_ptr.*) orelse return error.ReadOnlyStore;
                try @import("cache_index.zig").save(a, req.io, root, try u.parse(a, value), entry.value_ptr.*);
            }
        }
        try u.put(a, &result, key, v);
    }
    return result;
}
