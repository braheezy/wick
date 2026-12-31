// Docker Engine API v1.52 ExecCreate, ExecStart, ExecInspect and the
// raw terminal and multiplexed streams. The session worker owns the upgraded fd.
const Exec = @This();
const std = @import("std");
const Server = @import("../server.zig");
const protocol = @import("../transport/protocol.zig");

stream: @import("Attach.zig") = .{},
state: enum { empty, created, running, exited } = .empty,
serial: u8 = 0,
last_started: u8 = 0,
sequence: u64 = 0,
awaiting_inspect: bool = false,
pending: bool = false,
fd: i32 = -1,
// A later create must not race the previous client's final inspect.
codes: [256]u8 = @splat(0),
sent: usize = 0,
staged: bool = false,
inline_exec: protocol.InlineExec = .{},
attached_output: bool = true,

fn id(run: *const [64]u8, sequence: u64, buffer: *[64]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "e{s}{x:0>16}", .{ run[17..], sequence }) catch unreachable;
}

pub fn create(self: *Exec, server: *Server, fd: i32, body: []const u8) !void {
    if (server.preparation != null or server.state != .running or server.detached.blocksExec() or
        self.state == .running or self.sequence == std.math.maxInt(u64))
        return Server.respond(fd, "409 Conflict", "{\"message\":\"exec unavailable\"}");
    if (body.len > protocol.exec_max) return error.ExecTooLarge;
    const parsed = try std.json.parseFromSlice(
        protocol.ExecConfig,
        std.heap.page_allocator,
        body,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    if (parsed.value.User.len != 0) {
        const identity = @import("../container/identity.zig");
        const spec = identity.execSpec(parsed.value.User) catch
            return Server.respond(fd, "400 Bad Request", "{\"message\":\"invalid exec user\"}");
        const shared = server.detached.host_pid or server.detached.pid_peer != null;
        if (shared and identity.requiresPrivatePid(spec))
            return Server.respond(fd, "403 Forbidden", "{\"message\":\"root exec requires a private PID namespace\"}");
    }
    try parsed.value.validate();
    if (parsed.value.Privileged and !allowsPrivileged(server)) {
        return Server.respond(fd, "403 Forbidden", "{\"message\":\"privileged exec requires private PID and network namespaces\"}");
    }

    if ((parsed.value.AttachStdin or parsed.value.Tty) and (!server.primary().streams or server.pool == null))
        return Server.respond(fd, "400 Bad Request", "{\"message\":\"interactive exec requires managed streams\"}");
    const io = server.image_store.?.io;
    // Abandon an unstarted request if its client never returned for start.
    if (self.state == .created) self.finish(server, 125);
    self.sequence += 1;
    self.serial = protocol.nextSerial(self.last_started);
    self.codes[self.sequence % self.codes.len] = 0;
    self.awaiting_inspect = false;
    self.sent = 0;
    self.stream = .{};
    self.state = .created;
    errdefer self.finish(server, 125);
    self.inline_exec = protocol.InlineExec.pack(parsed.value);
    self.attached_output = parsed.value.AttachStdout;
    if (self.inline_exec.len == 0) {
        const path = protocol.execPath(server.number, self.serial, server.index);
        const file = try server.image_stage.?.createFile(io, &path, .{
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        defer file.close(io);
        self.staged = true;
        try file.writeStreamingAll(io, body);
    }
    var buffer: [64]u8 = undefined;
    var response: [96]u8 = undefined;
    const key = id(&server.identity, self.sequence, &buffer);
    const result = try std.fmt.bufPrint(&response, "{{\"Id\":\"{s}\"}}", .{key});
    try Server.respond(fd, "201 Created", result);
}

fn allowsPrivileged(server: *Server) bool {
    const detached = &server.detached;
    if (detached.identity.networkOwner()) |owner| if (owner.internalOnly()) return false;
    return server.pool != null and server.primary().streams and detached.image_len != 0 and
        !detached.host_pid and detached.pid_peer == null and detached.network_peer == null and !detached.host_network;
}

pub fn lookup(self: *const Exec, run: *const [64]u8, rest: []const u8) ?u64 {
    if (rest.len < 64) return null;
    const number = std.fmt.parseInt(u64, rest[48..64], 16) catch return null;
    if (number == 0 or number > self.sequence or self.sequence - number >= self.codes.len) {
        return null;
    }
    var buffer: [64]u8 = undefined;
    if (!std.mem.eql(u8, rest[0..64], id(run, number, &buffer))) return null;
    return number;
}

pub fn handle(
    self: *Exec,
    server: *Server,
    fd: i32,
    request: Server.Request,
    path: []const u8,
) !void {
    const rest = path["/exec/".len..];
    const tag = self.lookup(&server.identity, rest) orelse
        return Server.respond(fd, "404 Not Found", "{\"message\":\"unknown exec\"}");
    const action = rest[64..];
    if (std.mem.eql(u8, request.method, "GET") and std.mem.eql(u8, action, "/json")) {
        var result: [256]u8 = undefined;
        const running = self.state == .running and tag == self.sequence;
        const data = try std.fmt.bufPrint(
            &result,
            "{{\"ID\":\"{s}\",\"ContainerID\":\"{s}\",\"Running\":{},\"ExitCode\":{d}}}",
            .{ rest[0..64], &server.identity, running, self.codes[tag % self.codes.len] },
        );
        try Server.respond(fd, "200 OK", data);
        if (tag == self.sequence) self.awaiting_inspect = false;
        return;
    }
    if (std.mem.eql(u8, request.method, "POST") and std.mem.eql(u8, action, "/resize")) {
        if (tag != self.sequence or self.state != .running or !self.inline_exec.tty)
            return Server.respond(fd, "409 Conflict", "{}");
        self.stream.size = @import("Detached.zig").terminalSize(request.path) catch
            return Server.respond(fd, "400 Bad Request", "{}");
        return Server.respond(fd, "200 OK", "");
    }
    if (!std.mem.eql(u8, request.method, "POST") or !std.mem.eql(u8, action, "/start"))
        return Server.respond(fd, "404 Not Found", "{}");
    if (tag != self.sequence or self.state != .created or
        server.state != .running or server.detached.blocksExec())
        return Server.respond(fd, "409 Conflict", "{\"message\":\"cannot start exec\"}");
    if (server.preparation) |job| {
        if (job.fd != fd) return Server.respond(fd, "409 Conflict", "{}");
    }
    const Start = struct { Detach: bool = false, Tty: bool = false, ConsoleSize: ?[2]u16 = null };
    errdefer self.finish(server, 125);
    const start = try std.json.parseFromSlice(
        Start,
        std.heap.page_allocator,
        request.body,
        .{ .ignore_unknown_fields = true },
    );
    defer start.deinit();
    if (start.value.Tty != self.inline_exec.tty) return error.UnsupportedExec;
    if (!start.value.Detach and !self.attached_output) return error.UnsupportedExec;
    if (start.value.Tty) {
        self.stream.mode = if (self.inline_exec.stdin) .interactive else .tty;
        if (start.value.ConsoleSize) |size| {
            if (size[0] != 0 and size[1] != 0) self.inline_exec.setSize(@as(u32, size[0]) << 16 | size[1]);
        }
    }
    if (try server.awaitWorkspace(fd)) return;
    const headers = "HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Type: application/vnd.docker.";
    if (start.value.Detach) {
        try Server.respond(fd, "200 OK", "");
    } else {
        try Server.send(fd, if (start.value.Tty) headers ++ "raw-stream\r\n\r\n" else headers ++ "multiplexed-stream\r\n\r\n");
        self.fd = fd;
    }
    self.inline_exec.detached = start.value.Detach;
    self.last_started = self.serial;
    self.state = .running;
    self.pending = true;
}

pub fn exchange(self: *Exec, transfer: *@import("Attach.zig").Transfer, stopping: bool) !?usize {
    if (self.state != .running) return error.BadExecFrame;
    const kind = transfer.frame.kind;
    switch (kind) {
        'J' => {
            if (!self.inline_exec.stdin) return error.BadExecFrame;
            if (stopping) return 0;
            const n = @import("Attach.zig").readInput(
                self.fd,
                self.inline_exec.tty,
                transfer,
            ) orelse return null;
            if (self.inline_exec.tty and n == 0) {
                // Detaching closes the socket, while a stdin half-close requests EOF.
                Server.reapClosedPeer(&self.fd);
                if (self.fd < 0) return null;
            }
            return n;
        },
        'p' => return self.stream.retry(&self.fd, stopping),
        'o', 'e' => return self.stream.output(&self.fd, transfer, kind == 'o'),
        else => return error.BadExecFrame,
    }
}

pub fn frame(self: *Exec, server: *Server, kind: u8, data: []const u8) !void {
    if (self.state != .running or data.len < 4 or data[2] != ' ') return error.BadExecFrame;
    var tag: [1]u8 = undefined;
    _ = try std.fmt.hexToBytes(&tag, data[0..2]);
    if (tag[0] != self.serial) return error.StaleExec;
    const payload = data[3..];
    if (kind == 'x') {
        if (payload.len > 3) return error.BadExecFrame;
        for (payload) |ch| if (!std.ascii.isDigit(ch)) return error.BadExecFrame;
        const code = std.fmt.parseInt(u8, payload, 10) catch return error.BadExecFrame;
        self.finish(server, code);
        return;
    }
    if (kind != 'o' and kind != 'e') return error.BadExecFrame;
    if (payload.len == 0 or payload.len > 2 * protocol.exec_chunk or payload.len % 2 != 0)
        return error.BadExecFrame;
    var packet: [8 + protocol.exec_chunk]u8 = @splat(0);
    const bytes = try std.fmt.hexToBytes(packet[8..], payload);
    if (bytes.len > protocol.log_limit - self.sent) return error.OutputLimit;
    self.sent += bytes.len;
    packet[0] = if (kind == 'o') 1 else 2;
    std.mem.writeInt(u32, packet[4..8], @intCast(bytes.len), .big);
    if (self.fd >= 0) Server.send(self.fd, packet[0 .. 8 + bytes.len]) catch {
        Server.close(self.fd);
        self.fd = -1;
    };
}

pub fn finish(self: *Exec, server: *Server, code: u8) void {
    if (self.state == .empty) return;
    if (self.staged) {
        const path = protocol.execPath(server.number, self.serial, server.index);
        server.image_stage.?.deleteFile(server.image_store.?.io, &path) catch |err| {
            std.log.warn("exec staging cleanup failed: {s}", .{@errorName(err)});
        };
        self.staged = false;
    }
    self.stream.size = null;
    self.stream.clear();
    Server.reapClosedPeer(&self.fd);
    if (self.fd >= 0) self.awaiting_inspect = true;
    Server.close(self.fd);
    self.fd = -1;
    self.pending = false;
    if (self.state != .exited) self.codes[self.sequence % self.codes.len] = if (self.stream.truncated) 125 else code;
    self.state = .exited;
}

// Admission must reject elevation before an exec request can be staged.
test "privileged exec requires a managed image and private namespaces" {
    const t = std.testing;
    var server = Server{ .listener = -1, .streams = true };
    try t.expect(!allowsPrivileged(&server));
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    try t.expect(!allowsPrivileged(&server));
    server.detached.image_len = 1;
    try t.expect(allowsPrivileged(&server));
    server.detached.identity = try @import("../compose/wire.zig").Identity.init(.{
        .project = "demo",
        .service = "db",
        .hash = &@as([64]u8, @splat('a')),
        .internal = 1,
    }, "demo-db-1");
    try t.expect(!allowsPrivileged(&server));
    server.detached.identity = .{};
    server.detached.host_pid = true;
    try t.expect(!allowsPrivileged(&server));
    server.detached.host_pid = false;
    server.detached.host_network = true;
    try t.expect(!allowsPrivileged(&server));
    server.state = .running;
    var pair: [2]i32 = @splat(-1);
    try t.expectEqual(0, @import("c").socketpair(@import("c").AF_UNIX, @import("c").SOCK_STREAM, 0, &pair));
    defer Server.close(pair[0]);
    defer Server.close(pair[1]);
    try server.execution.create(&server, pair[0], "{\"Cmd\":[\"true\"],\"Privileged\":true}");
    var response: [256]u8 = @splat(0);
    const len = @import("c").read(pair[1], &response, response.len);
    try t.expect(len > 0);
    try t.expect(std.mem.startsWith(u8, response[0..@intCast(len)], "HTTP/1.1 403"));
    try t.expectEqual(.empty, server.execution.state);
    try t.expect(!server.execution.staged);
    server.detached.host_network = false;
    server.detached.pid_peer = .{ .index = 0, .id = server.identity };
    try t.expect(!allowsPrivileged(&server));
    server.detached.pid_peer = null;
    server.streams = false;
    try t.expect(!allowsPrivileged(&server));
}

test "exec scope rejects stale replies and retains status across later serials" {
    var server = Server{ .listener = -1 };
    const exec = &server.execution;
    exec.state = .running;
    exec.serial = 10;
    exec.sequence = 10;
    var buffer: [64]u8 = undefined;
    const key = id(&server.identity, 10, &buffer);
    try std.testing.expectEqual(10, exec.lookup(&server.identity, key).?);
    try std.testing.expect(exec.lookup(&@as([64]u8, @splat('1')), key) == null);
    try std.testing.expect(exec.lookup(&server.identity, key[1..]) == null);
    try std.testing.expectError(error.StaleExec, exec.frame(&server, 'x', "09 0"));
    try std.testing.expectError(error.BadExecFrame, exec.frame(&server, 'x', "0a 256"));
    try std.testing.expectError(error.BadExecFrame, exec.frame(&server, 'o', "0a f"));
    try exec.frame(&server, 'o', "0a 000aff");
    try std.testing.expectEqual(3, exec.sent);
    exec.sent = protocol.log_limit;
    try std.testing.expectError(error.OutputLimit, exec.frame(&server, 'e', "0a 00"));
    try exec.frame(&server, 'x', "0a 17");
    try std.testing.expectError(error.BadExecFrame, exec.frame(&server, 'x', "0a 0"));
    exec.serial += 1;
    exec.sequence += 1;
    exec.state = .running;
    exec.finish(&server, 125);
    try std.testing.expectEqual(17, exec.codes[exec.lookup(&server.identity, key).?]);
    try std.testing.expectEqual(125, exec.codes[11]);
}

test "exec start rejects missing output attachments for attached execution" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running };
    const exec = &server.execution;
    var key: [64]u8 = @splat(0);
    var route_buffer: [80]u8 = @splat(0);
    const route = try std.fmt.bufPrint(&route_buffer, "/exec/{s}/start", .{
        id(&server.identity, 1, &key),
    });
    exec.* = .{ .state = .created, .serial = 1, .sequence = 1, .attached_output = false };
    try t.expectError(error.UnsupportedExec, exec.handle(&server, -1, .{
        .method = "POST",
        .path = route,
        .body = "{}",
    }, route));
    try t.expectEqual(.exited, exec.state);
    try t.expect(!exec.pending);
    try t.expectEqual(0, exec.last_started);
    try t.expectEqual(-1, exec.fd);
    try t.expectEqual(125, exec.codes[1]);
}

// Reject elevation before consulting staging state or replacing an existing exec.
test "denied privileged exec leaves the previous request intact" {
    const t = std.testing;
    const c = @import("c");
    var server = Server{ .listener = -1, .state = .running };
    const exec = &server.execution;
    exec.* = .{ .state = .created, .sequence = 1, .serial = 1 };
    var pair: [2]i32 = @splat(-1);
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer Server.close(pair[0]);
    defer Server.close(pair[1]);
    try exec.create(&server, pair[0], "{\"Cmd\":[\"true\"],\"Privileged\":true}");
    try t.expectEqual(.created, exec.state);
    try t.expectEqual(1, exec.sequence);
    try t.expectEqual(1, exec.serial);
    try t.expect(!exec.staged);
    try t.expect(!exec.pending);
    var response: [512]u8 = @splat(0);
    const len = c.recv(pair[1], &response, response.len, c.MSG_DONTWAIT);
    try t.expect(len > 0);
    try t.expect(std.mem.startsWith(u8, response[0..@intCast(len)], "HTTP/1.1 403"));
    try t.expect(std.mem.find(
        u8,
        response[0..@intCast(len)],
        "privileged exec requires private PID and network namespaces",
    ) != null);
}

test "reject unsupported exec options and invalid arguments before staging" {
    const valid = protocol.ExecConfig{
        .Cmd = &.{ "echo", "hi" },
        .AttachStdout = true,
        .AttachStderr = true,
    };
    try valid.validate();
    var invalid = valid;
    invalid.Detach = true;
    try std.testing.expectError(error.UnsupportedExec, invalid.validate());
    var cfg = valid;
    cfg.AttachStdout = false;
    try std.testing.expectError(error.UnsupportedExec, cfg.validate());
    cfg.AttachStderr = false;
    try cfg.validate();
    cfg = valid;
    cfg.Env = &.{"UNSET_ME"};
    try cfg.validate();
    cfg.Env = &.{"=missing_key"};
    try std.testing.expectError(error.InvalidEnvironment, cfg.validate());
    cfg = valid;
    cfg.Cmd = &.{"a\x00b"};
    try std.testing.expectError(error.InvalidArgument, cfg.validate());
    cfg = valid;
    cfg.WorkingDir = "relative";
    try std.testing.expectError(error.InvalidDirectory, cfg.validate());
    try std.testing.expectEqualStrings("exec-0033-ff", &protocol.execPath('3', 255, 0));
}

test "exec inspection expires exactly when the circular history slot is reused" {
    const t = std.testing;
    const identity: [64]u8 = @splat('b');
    var exec = Exec{ .sequence = 256 };
    var first: [64]u8 = undefined;
    var next: [64]u8 = undefined;
    const oldest = id(&identity, 1, &first);
    const latest = id(&identity, 257, &next);
    try t.expectEqual(1, exec.lookup(&identity, oldest).?);
    try t.expect(exec.lookup(&identity, latest) == null);
    exec.sequence += 1;
    try t.expect(exec.lookup(&identity, oldest) == null);
    try t.expectEqual(257, exec.lookup(&identity, latest).?);
    try t.expectEqual(1, protocol.nextSerial(255));
}

// Verify detached start acknowledges without retaining a stream, then records exit.
test "detached exec start returns HTTP 200 and retains the exit status" {
    const t = std.testing;
    const c = @import("c");
    var server = Server{ .listener = -1, .state = .running };
    const exec = &server.execution;
    exec.* = .{ .state = .created, .sequence = 1, .serial = 1, .attached_output = false };
    var pair: [2]i32 = @splat(-1);
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer Server.close(pair[0]);
    defer Server.close(pair[1]);
    var key: [64]u8 = @splat(0);
    var route: [80]u8 = @splat(0);
    const path = try std.fmt.bufPrint(&route, "/exec/{s}/start", .{id(&server.identity, 1, &key)});
    try exec.handle(&server, pair[0], .{
        .method = "POST",
        .path = path,
        .body = "{\"Detach\":true}",
    }, path);
    var response: [512]u8 = @splat(0);
    const size = c.read(pair[1], &response, response.len);
    try t.expect(size > 0);
    const bytes = response[0..@intCast(size)];
    try t.expect(std.mem.startsWith(u8, bytes, "HTTP/1.1 200 OK\r\n"));
    try t.expect(std.mem.indexOf(u8, bytes, "Content-Length: 0\r\n") != null);
    try t.expect(exec.state == .running and exec.pending and exec.inline_exec.detached);
    try t.expectEqual(-1, exec.fd);
    try t.expectEqual(1, exec.last_started);
    var transfer: @import("Attach.zig").Transfer = .{
        .frame = .{ .kind = 'o', .size = 2 },
    };
    @memcpy(transfer.packet[8..10], "hi");
    try t.expectEqual(1, (try exec.exchange(&transfer, false)).?);
    transfer.frame.kind = 'e';
    try t.expectEqual(1, (try exec.exchange(&transfer, false)).?);
    try t.expectEqual(0, exec.stream.pending.len);
    transfer.frame = .{ .kind = 'J', .size = 0 };
    try t.expectError(error.BadExecFrame, exec.exchange(&transfer, false));
    try exec.frame(&server, 'o', "01 6869");
    try exec.frame(&server, 'x', "01 23");
    try t.expect(exec.state == .exited and !exec.awaiting_inspect);
    try t.expectEqual(23, exec.codes[1]);
}

test "interactive exec detachment preserves the job and distinguishes stdin EOF" {
    const t = std.testing;
    const c = @import("c");
    var server = Server{ .listener = -1, .state = .running };
    const exec = &server.execution;
    exec.* = .{ .state = .running, .sequence = 1, .serial = 1 };
    exec.inline_exec.stdin = true;
    exec.inline_exec.tty = true;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    exec.fd = pair[0];
    defer Server.close(exec.fd);
    var transfer: @import("Attach.zig").Transfer = .{ .frame = .{ .kind = 'J', .size = 0 } };
    try t.expectEqual(0, c.shutdown(pair[1], c.SHUT_WR));
    try t.expectEqual(0, (try exec.exchange(&transfer, false)).?);
    try t.expectEqual(pair[0], exec.fd);
    Server.close(pair[1]);
    try t.expectEqual(null, try exec.exchange(&transfer, false));
    try t.expectEqual(-1, exec.fd);
    try t.expectEqual(.running, exec.state);
    try t.expectEqual(null, try exec.exchange(&transfer, false));
    try t.expectEqual(0, (try exec.exchange(&transfer, true)).?);
    // Output continues to drain and exit remains inspectable after detachment.
    transfer.frame = .{ .kind = 'o', .size = 2 };
    @memcpy(transfer.packet[8..10], "ok");
    try t.expectEqual(1, (try exec.exchange(&transfer, false)).?);
    try exec.frame(&server, 'x', "01 23");
    try t.expectEqual(.exited, exec.state);
    try t.expect(!exec.awaiting_inspect);
    try t.expectEqual(23, exec.codes[1]);
}
