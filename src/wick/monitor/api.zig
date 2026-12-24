// Docker Engine API v1.52 Ping, SystemVersion, SystemInfo, ContainerList,
// ImageList, ContainerInspect, ImageInspect and ContainerStats. Read subset
// exercised by Datadog Agent 7.67.0 (bdf863ccc9) negotiating v1.49.
const std = @import("std");
const Str = []const u8;
pub const limit = 128;
pub const Row = struct {
    id: Str,
    name: Str,
    image: Str,
    digest: Str,
    labels: std.json.Value,
    cpus: u32,
    memory: u64,
    pids: u32,
    started: Str = "",
    index: u16 = 0,
};
pub const Response = struct { status: Str = "200 OK", body: Str };
pub fn handle(line: Str, rows: []const Row, out: []u8, comptime sample: anytype) !Response {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const method = parts.next().?;
    const target = parts.next() orelse return error.Request;
    const denied = Response{ .status = "403 Forbidden", .body = "{}" };
    const version = parts.next() orelse return denied;
    if (parts.next() != null or !std.mem.eql(u8, version, "HTTP/1.1")) return denied;
    const get = std.mem.eql(u8, method, "GET");
    var path = std.mem.sliceTo(target, '?');
    if (std.mem.startsWith(u8, path, "/v1.")) {
        const slash = std.mem.findScalar(u8, path[4..], '/') orelse return denied;
        if (slash != 2 or !std.ascii.isDigit(path[4]) or !std.ascii.isDigit(path[5])) return denied;
        path = path[4 + slash ..];
    }
    if ((get or std.mem.eql(u8, method, "HEAD")) and std.mem.eql(u8, path, "/_ping"))
        return .{ .body = "OK" };
    if (!get) return denied;
    if (std.mem.eql(u8, path, "/version")) return .{ .body = engine_version };
    if (std.mem.eql(u8, path, "/info")) return .{ .body =
    \\{"Name":"wick","OSType":"linux","Architecture":"aarch64","CgroupVersion":"2"}
    };
    if (rows.len > limit) return error.SnapshotTooLarge;
    var writer = std.Io.Writer.fixed(out);
    var json = std.json.Stringify{ .writer = &writer };
    const images = std.mem.eql(u8, path, "/images/json");
    if (images or std.mem.eql(u8, path, "/containers/json")) {
        try json.beginArray();
        for (rows, 0..) |row, i| {
            if (images) {
                for (rows[0..i]) |prev| {
                    if (std.mem.eql(u8, prev.digest, row.digest)) break;
                } else try json.write(.{ .Id = row.digest, .RepoTags = [_]Str{row.image} });
            } else try json.write(.{ .Id = row.id, .Names = [_]Str{row.name}, .Image = row.image, .ImageID = row.digest, .Labels = row.labels, .State = "running", .Status = "Up" });
        }
        try json.endArray();
        return .{ .body = writer.buffered() };
    }
    if (std.mem.startsWith(u8, path, "/images/")) {
        const image = std.mem.cutSuffix(u8, path["/images/".len..], "/json") orelse return denied;
        for (rows) |row| {
            if (!std.mem.eql(u8, image, row.digest)) continue;
            try json.write(.{ .Id = row.digest, .RepoTags = [_]Str{row.image}, .Os = "linux", .Architecture = "arm64", .Config = .{ .Image = row.image } });
            return .{ .body = writer.buffered() };
        }
        return .{ .status = "404 Not Found", .body = "{}" };
    }
    if (!std.mem.startsWith(u8, path, "/containers/")) return denied;
    const suffix = path["/containers/".len..];
    const id = std.mem.sliceTo(suffix, '/');
    if (id.len != 64) return denied;
    for (id) |ch| if (!std.ascii.isHex(ch)) return denied;
    const action = suffix[id.len..];
    for (rows) |row| {
        if (!std.mem.eql(u8, id, row.id)) continue;
        if (std.mem.eql(u8, action, "/json")) {
            try json.write(.{ .Id = id, .Name = row.name, .Image = row.digest, .Config = .{ .Image = row.image, .Labels = row.labels }, .State = .{ .Running = true, .Status = "running", .StartedAt = row.started }, .HostConfig = .{ .Privileged = false }, .NetworkSettings = .{ .IPAddress = "" } });
        } else if (std.mem.eql(u8, action, "/stats")) {
            const query = target[std.mem.sliceTo(target, '?').len..];
            if (!std.mem.eql(u8, query, "?one-shot=1&stream=0") and
                !std.mem.eql(u8, query, "?stream=false") and
                !std.mem.eql(u8, query, "?stream=false&one-shot=true")) return denied;
            try json.write(try sample(row));
        } else return denied;
        return .{ .body = writer.buffered() };
    }
    return .{ .status = "404 Not Found", .body = "{}" };
}

test "observer allows read routes only and rejects arbitrary paths and versions" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    for ([_]Str{
        "POST /v1.49/containers/create HTTP/1.1",
        "DELETE /containers/abc HTTP/1.1",
        "GET /v1.49/containers/../json HTTP/1.1",
        "GET /v1.49/events HTTP/1.1",
        "GET /v1.49/images/get HTTP/1.1",
        "GET /v1../containers/json HTTP/1.1",
        "GET /wick/compose/v1 HTTP/1.1",
        "HEAD /containers/json HTTP/1.1",
    }) |line| try t.expectEqualStrings("403 Forbidden", (try handle(line, &.{}, &buf, unavailable)).status);
    try t.expectEqualStrings("OK", (try handle("HEAD /_ping HTTP/1.1", &.{}, &buf, unavailable)).body);
    try t.expectEqualStrings("[]", (try handle("GET /v1.49/containers/json?all=1 HTTP/1.1", &.{}, &buf, unavailable)).body);
}

fn unavailable(_: Row) !u8 {
    return error.Unavailable;
}

pub const engine_version =
    \\{"Version":"wick","ApiVersion":"1.52","Os":"linux","Arch":"arm64"}
;
