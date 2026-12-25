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
    target: u.Str = "build",
    cached_count: usize = 0,
    seen: std.AutoHashMapUnmanaged([32]u8, bool) = .empty,
    pub fn report(self: *Progress, bytes: u.Str) !void {
        var rows = p.Decode{ .rest = bytes };
        while (try rows.next()) |row| {
            switch (row.tag) {
                t.StatusResponse.vertexes => {
                    const name = try p.get(row.data, t.Vertex.name);
                    const err = try p.get(row.data, t.Vertex.@"error");
                    if (err.len != 0) {
                        try write(2, "ERROR ");
                        try write(2, err);
                        try write(2, "\n");
                    } else if (name.len != 0) {
                        const cached = try p.num(row.data, t.Vertex.cached) != 0;
                        var hash: [32]u8 = undefined;
                        std.crypto.hash.sha2.Sha256.hash(try p.get(row.data, t.Vertex.digest), &hash, .{});
                        if (self.seen.count() < 16384) {
                            const state = try self.seen.getOrPut(self.a, hash);
                            if (state.found_existing and (!cached or state.value_ptr.*)) continue;
                            state.value_ptr.* = cached;
                        }
                        if (output.rich()) {
                            // Dockerfile command text can contain credentials. Keep
                            // it out of the project dashboard and progress records.
                            if (cached) self.cached_count += 1;
                            var buf: [96]u8 = @splat(0);
                            const status = try std.fmt.bufPrint(&buf, "{d} step{s}, {d} cached", .{ self.seen.count(), if (self.seen.count() == 1) @as(u.Str, "") else "s", self.cached_count });
                            output.emit(.{ .action = "build", .name = self.target, .phase = .progress, .detail = status });
                            continue;
                        }
                        if (cached) try write(2, "CACHED ");
                        try write(2, name);
                        try write(2, "\n");
                    }
                },
                t.StatusResponse.logs => try write(2, try p.get(row.data, t.VertexLog.msg)),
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
            var it = req.writable.iterator();
            while (it.next()) |entry| if (std.mem.startsWith(u8, entry.key_ptr.*, "local:")) try index(req, entry.value_ptr.*, try u.parse(a, value));
        }
        try u.put(a, &result, key, v);
    }
    return result;
}
