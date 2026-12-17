// Wick's local subset of Docker Engine API v1.52 ContainerCreate,
// ContainerAttach (non-TTY multiplexed stream), ContainerWait and
// ContainerStart. Wick sends close-delimited replies and upgrades attach.
const std = @import("std");
const c = @import("c");
const Str = []const u8;

pub fn main(init: std.process.Init.Minimal) !void {
    var arg_memory: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&arg_memory);
    const args = init.args.toSlice(fixed.allocator()) catch std.process.exit(125);
    const host = init.environ.getPosix("DOCKER_HOST") orelse "";
    if (args.len >= 2 and std.mem.eql(u8, args[1], "compose")) {
        composeCommand(args[2..], host) catch |err| {
            std.debug.print("wick compose: {s}\n", .{@errorName(err)});
            if (err == error.Usage) std.debug.print("{s}", .{@import("compose/cli.zig").usage});
            std.process.exit(1);
        };
        return;
    }
    if (!std.mem.startsWith(u8, host, "unix:///") or args.len < 6 or args.len > 38 or
        !std.mem.eql(u8, args[1], "run") or !std.mem.eql(u8, args[2], "--rm") or
        !std.mem.eql(u8, args[3], "--network") or !std.mem.eql(u8, args[4], "none"))
    {
        std.debug.print("usage: DOCKER_HOST=unix:///path/to/docker.sock wick run --rm --network none IMAGE [COMMAND...]\n", .{});
        std.process.exit(125);
    }
    const code = run(host["unix://".len..], args[5], args[6..]) catch |err| {
        std.debug.print("wick run: {s}\n", .{@errorName(err)});
        std.process.exit(125);
    };
    std.process.exit(code);
}

fn composeCommand(args: []const [:0]const u8, host: Str) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    try @import("compose/cli.zig").run(arena.allocator(), args, host, &output.writer);
    try writeAll(1, output.written());
}

fn run(path: Str, image: Str, args: []const [:0]const u8) !u8 {
    var storage: [8192]u8 = undefined;
    var body = std.Io.Writer.fixed(&storage);
    try std.json.Stringify.value(.{
        .Image = image,
        .Cmd = args,
        .AttachStdout = true,
        .AttachStderr = true,
        .HostConfig = .{ .NetworkMode = "none", .AutoRemove = true },
    }, .{}, &body);
    var response = Response{};
    const id = try create(path, image, "/create", body.buffered(), &response);
    const attach = try response.post(path, &id, "/attach?stream=1&stdout=1&stderr=1", "", 101);
    defer _ = c.close(attach);
    if (response.len != 0) return error.EarlyOutput;
    var wait = Response{};
    const waiter = try wait.post(path, &id, "/wait?condition=removed", "", 200);
    defer _ = c.close(waiter);
    const start = try response.post(path, &id, "/start", "", 204);
    _ = c.close(start);
    response.len = 0;
    try response.finish(attach);
    try wait.finish(waiter);
    try streams(response.data[0..response.len]);
    const result = try std.json.parseFromSlice(struct { StatusCode: u8 }, std.heap.page_allocator, wait.data[0..wait.len], .{});
    defer result.deinit();
    return result.value.StatusCode;
}

pub fn create(path: Str, image: Str, route: Str, body: Str, response: *Response) ![64]u8 {
    const fd = response.post(path, "", route, body, 201) catch |err| blk: {
        if (err != error.MissingImage) return err;
        try pull(path, image, response);
        break :blk try response.post(path, "", route, body, 201);
    };
    defer _ = c.close(fd);
    try response.finish(fd);
    const result = try std.json.parseFromSlice(struct { Id: Str }, std.heap.page_allocator, response.data[0..response.len], .{ .ignore_unknown_fields = true });
    defer result.deinit();
    return parseId(result.value.Id);
}

fn parseId(id: Str) ![64]u8 {
    if (id.len != 64) return error.InvalidId;
    for (id) |byte| if (!std.ascii.isHex(byte)) return error.InvalidId;
    return id[0..64].*;
}

pub fn pull(path: Str, image: Str, response: *Response) !void {
    const ref = try @import("image.zig").Ref.parseName(image);
    var buf: [256]u8 = undefined;
    const route = try std.fmt.bufPrint(&buf, "/images/create?fromImage={s}&tag={s}", .{ ref.name, ref.tag });
    const fd = try response.post(path, "", route, "", 200);
    defer _ = c.close(fd);
    try response.finish(fd);
}

fn streams(bytes: Str) !void {
    var rest = bytes;
    while (rest.len != 0) {
        if (rest.len < 8 or !std.mem.eql(u8, rest[1..4], "\x00\x00\x00")) return error.InvalidFrame;
        const fd: i32 = switch (rest[0]) {
            1 => 1,
            2 => 2,
            else => return error.InvalidFrame,
        };
        const n = std.mem.readInt(u32, rest[4..8], .big);
        rest = rest[8..];
        if (n > rest.len) return error.InvalidFrame;
        try writeAll(fd, rest[0..n]);
        rest = rest[n..];
    }
}

fn writeAll(fd: i32, bytes: Str) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

fn parseStatus(head: Str) !u16 {
    if (head.len < 13 or !std.mem.startsWith(u8, head, "HTTP/1.1 ") or head[12] != ' ')
        return error.BadResponse;
    for (head[9..12]) |digit| if (!std.ascii.isDigit(digit)) return error.BadResponse;
    return std.fmt.parseInt(u16, head[9..12], 10);
}

test "reject malformed status lines, path injection and truncated attach frames" {
    const t = std.testing;
    try t.expectEqual(201, try parseStatus("HTTP/1.1 201 Created"));
    for ([_]Str{ "HTTP/1.1", "HTTP/1.1 2010 Created", "HTTP/1.1 +01 OK" }) |line|
        try t.expectError(error.BadResponse, parseStatus(line));
    var id: [64]u8 = @splat('a');
    _ = try parseId(&id);
    id[2] = '/';
    try t.expectError(error.InvalidId, parseId(&id));
    try t.expectError(error.InvalidId, parseId("short"));
    for ([_]Str{ "\x01", "\x01\x00\x00\x00\xff\xff\xff\xff", "\x03\x00\x00\x00\x00\x00\x00\x00" }) |frame|
        try t.expectError(error.InvalidFrame, streams(frame));
}

pub const Response = struct {
    data: [@import("compose/wire.zig").snapshot_max + 1024]u8 = undefined,
    len: usize = 0,

    fn read(self: *Response, fd: i32) !bool {
        if (self.len == self.data.len) return error.ResponseTooLarge;
        const space = self.data[self.len..];
        const n = c.read(fd, space.ptr, space.len);
        if (n < 0) return error.ReadFailed;
        self.len += @intCast(n);
        return n != 0;
    }

    fn finish(self: *Response, fd: i32) !void {
        while (try self.read(fd)) {}
    }

    fn post(self: *Response, path: Str, id: Str, action: Str, body: Str, expected: u16) !i32 {
        const base: Str = if (std.mem.startsWith(u8, action, "/images/")) "" else "/containers";
        const separator: Str = if (id.len == 0) "" else "/";
        var buffer: [384]u8 = undefined;
        const route = try std.fmt.bufPrint(&buffer, "{s}{s}{s}{s}", .{
            base, separator, id, action,
        });
        return self.open(path, "POST", route, body, expected);
    }

    pub fn request(self: *Response, path: Str, method: Str, route: Str, expected: u16) !Str {
        const fd = try self.open(path, method, route, "", expected);
        defer _ = c.close(fd);
        try self.finish(fd);
        return self.data[0..self.len];
    }

    fn open(self: *Response, path: Str, method: Str, route: Str, body: Str, expected: u16) !i32 {
        var address = std.mem.zeroes(c.struct_sockaddr_un);
        if (path.len >= address.sun_path.len) return error.PathTooLong;
        address.sun_family = c.AF_UNIX;
        address.sun_len = @sizeOf(@TypeOf(address));
        @memcpy(address.sun_path[0..path.len], path);
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        const timeout = c.struct_timeval{ .tv_sec = 20, .tv_usec = 0 };
        for ([_]i32{ c.SO_RCVTIMEO, c.SO_SNDTIMEO }) |option| {
            if (c.setsockopt(fd, c.SOL_SOCKET, option, &timeout, @sizeOf(@TypeOf(timeout))) != 0)
                return error.SocketFailed;
        }
        if (c.connect(fd, @ptrCast(&address), address.sun_len) != 0) return error.ConnectionFailed;
        const connection: Str = if (expected == 101) "Upgrade\r\nUpgrade: tcp" else "close";
        var header: [@import("compose/wire.zig").query_max + 512]u8 = undefined;
        const message = try std.fmt.bufPrint(
            &header,
            "{s} /v1.52{s} HTTP/1.1\r\nHost: localhost\r\nConnection: {s}\r\n" ++
                "Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n",
            .{ method, route, connection, body.len },
        );
        try writeAll(fd, message);
        try writeAll(fd, body);
        self.len = 0;
        while (try self.read(fd)) {
            const end = std.mem.indexOf(u8, self.data[0..self.len], "\r\n\r\n") orelse continue;
            const status = try parseStatus(self.data[0..end]);
            if (status == 404 and expected == 201) return error.MissingImage;
            if (status != expected) return error.RequestRejected;
            self.len -= end + 4;
            std.mem.copyForwards(u8, self.data[0..self.len], self.data[end + 4 ..][0..self.len]);
            return fd;
        }
        return error.TruncatedResponse;
    }
};

test {
    _ = @import("compose/model.zig");
    _ = @import("compose/plan.zig");
    _ = @import("compose/execute.zig");
    _ = @import("compose/cli.zig");
}
