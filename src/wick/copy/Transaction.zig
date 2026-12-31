// Docker Engine v1.52 ContainerArchive, ContainerArchiveInfo, PutContainerArchive.
const std = @import("std");
const Server = @import("../server.zig");
const pages = @import("../images/pages.zig");
const wire = @import("wire.zig");
const Transfer = @import("../images/archive.zig").Transfer;
const Self = @This();
const Str = []const u8;
bytes: []u8 = &.{},
size: usize = 0,
spool: ?struct { file: std.Io.File, io: std.Io } = null,
sent: usize = 0,
received: usize = 0,
verb: u8 = 0,
image_commit: ?*@import("../images/Commit.zig") = null,

pub fn clear(self: *Self) void {
    if (self.spool) |s| s.file.close(s.io);
    if (self.image_commit) |job| job.destroy();
    if (self.bytes.len != 0) pages.freePages(self.bytes);
    self.* = .{};
}

fn pathOf(route: Str, buf: []u8, preserve: *bool) !Str {
    preserve.* = false;
    const query = std.mem.findScalar(u8, route, '?') orelse return error.MissingPath;
    var fields = std.mem.splitScalar(u8, route[query + 1 ..], '&');
    var path: ?Str = null;
    var ownership_seen = false;
    while (fields.next()) |field| {
        const value = std.mem.cutPrefix(u8, field, "path=") orelse {
            if (std.mem.cutPrefix(u8, field, "copyUIDGID=")) |option| {
                if (ownership_seen) return error.UnsupportedCopyOption;
                ownership_seen = true;
                preserve.* = if (std.mem.eql(u8, option, "1") or std.mem.eql(u8, option, "true"))
                    true
                else if (std.mem.eql(u8, option, "0") or std.mem.eql(u8, option, "false"))
                    false
                else
                    return error.UnsupportedCopyOption;
                continue;
            }
            if (std.mem.eql(u8, field, "noOverwriteDirNonDir=1") or std.mem.eql(u8, field, "noOverwriteDirNonDir=true")) continue;
            return error.UnsupportedCopyOption;
        };
        if (path != null or value.len > buf.len) return error.InvalidPath;
        @memcpy(buf[0..value.len], value);
        std.mem.replaceScalar(u8, buf[0..value.len], '+', ' ');
        path = std.Uri.percentDecodeInPlace(buf[0..value.len]);
    }
    const raw = path orelse return error.MissingPath;
    if (raw.len == 0 or raw.len > wire.path_max or std.mem.findScalar(u8, raw, 0) != null) return error.InvalidPath;
    return raw;
}

pub fn matches(action: Str, method: Str) bool {
    return std.mem.eql(u8, action, "/archive") or
        ((std.mem.eql(u8, action, "/export") or std.mem.eql(u8, action, "/top")) and std.mem.eql(u8, method, "GET")) or
        ((std.mem.eql(u8, action, "/wick-watch/archive") or std.mem.eql(u8, action, "/wick-stream/archive")) and std.mem.eql(u8, method, "PUT")) or
        ((std.mem.eql(u8, action, "/wick-watch-file") or std.mem.eql(u8, action, "/wick-watch-dir")) and std.mem.eql(u8, method, "DELETE"));
}

pub fn commit(slot: *Server, fd: i32, job: *@import("../images/Commit.zig"), pause: bool) !void {
    const primary = slot.primary();
    const catalog = &primary.volume_store;
    const socket = primary.archive_socket orelse return error.CommitBusy;
    if (!primary.volumes or !primary.streams or primary.catalog.suspended or socket.thread != null or catalog.op != .idle) return error.CommitBusy;
    const bytes = try pages.allocPages(wire.limit);
    @memcpy(bytes[0..3], if (pause) "K/\x00" else "E/\x00");
    catalog.copy = .{ .bytes = bytes, .verb = bytes[0], .size = 3, .image_commit = job };
    catalog.op = .archive;
    catalog.slot_index = slot.index;
    catalog.fd = fd;
}

fn finishCommit(self: *Self, server: *Server, fd: i32, ok: bool) !void {
    const primary = server.primary();
    if (!ok or self.received == 0 or self.bytes[0] != '+')
        return Server.respond(fd, "409 Conflict", "{\"message\":\"container snapshot failed\"}");
    if (primary.catalog.suspended) return Server.respond(fd, "409 Conflict", "{\"message\":\"image store busy\"}");
    const id = self.image_commit.?.publish(primary.image_store.?, self.bytes[1..self.received]) catch
        return Server.respond(fd, "500 Internal Server Error", "{\"message\":\"image publication failed\"}");
    primary.catalog.clear();
    // SAFETY: bufPrint returns just the initialized response.
    var body: [128]u8 = undefined;
    return Server.respond(fd, "201 Created", try std.fmt.bufPrint(&body, "{{\"Id\":\"{s}\"}}", .{id}));
}

pub fn start(slot: *Server, fd: i32, req: Server.Request) !void {
    const primary = slot.primary();
    const catalog = &primary.volume_store;
    const socket = primary.archive_socket orelse return error.RequiresListener;
    if (socket.thread != null) return Server.respond(fd, "409 Conflict", "{\"message\":\"copy busy\"}");
    if (primary.pool == null or !primary.streams or !primary.volumes or catalog.op != .idle or
        (slot.state != .running and !slot.root_saved))
        return Server.respond(fd, "409 Conflict", "{\"message\":\"copy requires a running or retained container\"}");
    const top = std.mem.endsWith(u8, std.mem.sliceTo(req.path, '?'), "/top");
    if (top and (slot.state != .running or std.mem.findScalar(u8, req.path, '?') != null))
        return Server.respond(fd, "400 Bad Request", "{\"message\":\"top requires a running container and default columns\"}");
    const verb: u8 = if (top)
        'T'
    else if (std.mem.endsWith(u8, std.mem.sliceTo(req.path, '?'), "/export"))
        'E'
    else if (std.mem.eql(u8, req.method, "HEAD"))
        'H'
    else if (std.mem.eql(u8, req.method, "GET"))
        'G'
    else if (std.mem.eql(u8, req.method, "PUT"))
        'P'
    else if (std.mem.eql(u8, req.method, "DELETE") and
        std.mem.endsWith(u8, std.mem.sliceTo(req.path, '?'), "/wick-watch-file"))
        'D'
    else if (std.mem.eql(u8, req.method, "DELETE") and
        std.mem.endsWith(u8, std.mem.sliceTo(req.path, '?'), "/wick-watch-dir"))
        'R'
    else
        return error.BadMethod;
    var path_buf: [wire.path_max * 3]u8 = undefined;
    var preserve = false;
    const path = if (verb == 'E' or top) "/" else try pathOf(req.path, &path_buf, &preserve);
    if (preserve and verb != 'P') return error.UnsupportedCopyOption;
    const self = &catalog.copy;
    self.bytes = try pages.allocPages(if (top) wire.top_limit else wire.limit);
    errdefer self.clear();
    self.verb = verb;
    const watch = std.mem.endsWith(u8, std.mem.sliceTo(req.path, '?'), "/wick-watch/archive");
    const stream = std.mem.endsWith(u8, std.mem.sliceTo(req.path, '?'), "/wick-stream/archive");
    if ((stream or watch) and preserve) return error.UnsupportedCopyOption;
    self.bytes[0] = if (stream) 'S' else if (watch) 'W' else if (preserve) 'A' else verb;
    @memcpy(self.bytes[1..][0..path.len], path);
    self.bytes[path.len + 1] = 0;
    self.size = path.len + 2;
    if (verb == 'P') return socket.begin(slot, fd, self, req);
    catalog.op = .archive;
    catalog.slot_index = slot.index;
    catalog.fd = fd;
}

pub fn exchange(self: *Self, transfer: *@import("../engine/Attach.zig").Transfer) !?usize {
    const frame = transfer.frame;
    if (self.bytes.len == 0) return error.BadCopyFrame;
    if (frame.kind == 'C') {
        if (self.received != 0) return error.BadCopyFrame;
        const n = @min(self.size - self.sent, @import("../transport/stream_wire.zig").capacity);
        const packet = transfer.packet[8..][0..n];
        if (self.spool) |s| {
            if (try s.file.readPositionalAll(s.io, packet, self.sent) != n) return error.ShortArchive;
        } else @memcpy(packet, self.bytes[self.sent..][0..n]);
        transfer.input_len = n;
        self.sent += n;
        return n;
    }
    if (self.sent != self.size or frame.size > self.bytes.len - self.received) return error.BadCopyFrame;
    @memcpy(self.bytes[self.received..][0..frame.size], transfer.packet[8..][0..frame.size]);
    self.received += frame.size;
    return frame.size;
}

pub fn finish(self: *Self, slot: *Server, fd: i32, ok: bool) !bool {
    if (self.image_commit != null) {
        try self.finishCommit(slot, fd, ok);
        return false;
    }
    if (ok and (self.verb == 'G' or self.verb == 'E') and self.received > 0 and self.bytes[0] == '+') {
        try slot.primary().archive_socket.?.begin(slot, fd, self, null);
        return true;
    }
    try self.reply(fd, ok, null);
    return false;
}

pub fn download(self: *Self, socket: *Transfer) !void {
    try self.reply(socket.fd, true, socket);
}

fn reply(self: *Self, fd: i32, ok: bool, socket: ?*Transfer) !void {
    const data = self.bytes[0..self.received];
    if (!ok or data.len == 0) return Server.respond(fd, "400 Bad Request", "{\"message\":\"archive operation failed\"}");
    if (data[0] == 'N') return Server.respond(fd, "404 Not Found", "{\"message\":\"no such container path\"}");
    if (data[0] != '+') return Server.respond(fd, "400 Bad Request", "{\"message\":\"unsupported path or archive\"}");
    if (self.verb == 'P' or self.verb == 'D' or self.verb == 'R') return Server.respond(fd, "200 OK", "");
    if (self.verb == 'T') {
        if (!std.mem.startsWith(u8, data, "+{\"Titles\":"))
            return Server.respond(fd, "400 Bad Request", "{\"message\":\"guest process table unavailable\"}");
        return Server.respond(fd, "200 OK", data[1..]);
    }
    if (self.verb == 'E') {
        const body = data[1..];
        // A guest predating E can return stat metadata instead of tar.
        if (body.len < 1024 or body.len % 512 != 0)
            return Server.respond(fd, "400 Bad Request", "{\"message\":\"invalid container export\"}");
        var header: [160]u8 = undefined;
        try Server.send(fd, try std.fmt.bufPrint(&header, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/x-tar\r\nContent-Length: {d}\r\n\r\n", .{body.len}));
        try (socket orelse return error.MissingTransfer).send(body);
        return;
    }
    const end = std.mem.findScalar(u8, data, '\n') orelse return error.InvalidMetadata;
    if (end > 4096) return error.InvalidMetadata;
    var encoded: [5500]u8 = undefined;
    const stat = std.base64.standard.Encoder.encode(&encoded, data[1..end]);
    const body = if (self.verb == 'H') "" else data[end + 1 ..];
    var header: [6000]u8 = undefined;
    try Server.send(fd, try std.fmt.bufPrint(&header, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/x-tar\r\nX-Docker-Container-Path-Stat: {s}\r\nContent-Length: {d}\r\n\r\n", .{ stat, body.len }));
    if (socket) |stream| try stream.send(body);
}

test "archive query preserves encoded plus and rejects ambiguous paths" {
    var buf: [64]u8 = undefined;
    var preserve = false;
    try std.testing.expectEqualStrings("/a b+c", try pathOf("?path=%2Fa+b%2Bc&noOverwriteDirNonDir=true", &buf, &preserve));
    try std.testing.expectError(error.InvalidPath, pathOf("?path=a&path=b", &buf, &preserve));
    try std.testing.expectError(error.InvalidPath, pathOf("?path=a%00b", &buf, &preserve));
    try std.testing.expectEqualStrings("a", try pathOf("?path=a&copyUIDGID=1", &buf, &preserve));
    try std.testing.expect(preserve);
    try std.testing.expectEqualStrings("a", try pathOf("?path=a&copyUIDGID=false", &buf, &preserve));
    try std.testing.expect(!preserve);
    try std.testing.expectError(error.UnsupportedCopyOption, pathOf("?path=a&copyUIDGID=2", &buf, &preserve));
    try std.testing.expectError(error.UnsupportedCopyOption, pathOf("?path=a&copyUIDGID=1&copyUIDGID=0", &buf, &preserve));
}
