// Docker Engine API v1.52, /_ping and the container lifecycle.
// One client at a time. Attach and wait keep separate connections until the child exits.
const std = @import("std");
const c = @import("c");
pub const createRootDisk = @import("runtime/disk.zig").roots;
pub const Activation = @import("engine/Activation.zig");
pub const Settings = @import("runtime/Settings.zig");
pub const ring = @import("transport/ring.zig");
pub const Scheduler = @import("replay/Scheduler.zig");
pub const Bulk = @import("replay/Bulk.zig");
pub const Port = @import("transport/binary.zig").Port;
pub const Session = @import("engine/Session.zig");
const Server = @This();
pub const seedGuest = @import("builder/seed.zig").seedGuest;
pub const lockStore = @import("images/image.zig").lockStore;
pub const Pool = @import("engine/Pool.zig");
pub const slots = @import("transport/slots.zig");
pub const Writeback = @import("workspace/Writeback.zig");
pub const Workspace = @import("workspace/Workspace.zig");
pub const echo = @import("replay/echo.zig");
const mounts = @import("container/mount.zig");
const protocol = @import("transport/protocol.zig");
const publish = @import("network/publish.zig");
pub const Nat = if (@hasDecl(c, "slirp_new")) @import("network/Nat.zig") else void;
const compose = @import("compose/wire.zig");
const Detached = @import("engine/Detached.zig");
pub const Fixture = enum { silent, pause_out, pause_err, delayed, inspect, build, edits, relay };

listener: i32,
control_proxy: @import("engine/ControlProxy.zig") = .{},
writeback: ?*Writeback = null,
pool: ?*Pool = null,
streams: bool = false,
guest_bytes: u64 = 0,
guest_cpus: u32 = 1,
index: u16 = 0,
start_pending: bool = false,
guest_progress: bool = false,
extraction: @import("engine/Extraction.zig") = .{},
root_saved: bool = false,
drop_root: bool = false,
refresh: enum { idle, pending, sent } = .idle,
refresh_failures: u8 = 0,
detached: Detached = .{},
execution: @import("engine/Exec.zig") = .{},
nat: ?*Nat = null,
online: bool = false,
bindings: publish.Set = .{},
requested_bindings: publish.Set = .{},
vip_port: u16 = 0,
volumes: bool = false,
// Borrowed from the locked managed session, closed after server teardown.
volume_fd: ?i32 = null,
sharing: ?Sharing = null,
project: ?mounts.Project = null,
project_users: ProjectUsers = .{},
workspace: ?*Workspace = null,
volume_store: @import("volumes/Volumes.zig") = .{},
image_stage: ?std.Io.Dir = null,
// A null digest reserves a workspace barrier instead of an image build.
preparation: ?struct {
    fd: i32,
    digest: ?@import("images/image.zig").Digest,
    exclusive: bool = true,
    name: [64]u8 = undefined,
    name_len: usize = 0,
} = null,
// Serial sessions own one base. Pool sessions borrow an entry until removal.
prepared: @import("images/image.zig").Prepared = .{},
base_index: u8 = 0,
mount_pins: std.StaticBitSet(slots.base_max) = .empty,
staged: bool = false,
host_pid: ?[]const u8 = null,
monitor: ?[]const u8 = null,
runtime_secrets: bool = false,
inline_launch: bool = false,
inline_stage: bool = false,
startup: ?*@import("container/runtime_secrets.zig").Packet = null,
lose_exit: bool = false,
replacement: bool = false,
catalog: @import("images/catalog.zig").Cache = .{},
import_cache: @import("images/archive.zig").DiffCache = .{},
archive_socket: ?*@import("copy/Socket.zig") = null,
registry: @import("pull.zig").Registry = .{},
image_store: ?@import("images/image.zig").Store = null,
scheduled: bool = false,
allow_commands: bool = false,
fixture: ?Fixture = null,
inputs: ?*Inputs = null,
job_id: ?u32 = null,
cancel: i32 = -1,
persistent: bool = false,
path: [108:0]u8 = @splat(0),
directory: @TypeOf("/tmp/wick-XXXXXX".*) = "/tmp/wick-XXXXXX".*,
attached: i32 = -1,
waiting: i32 = -1,
state: enum { empty, created, running, exited } = .empty,
// The single outstanding v1 exchange uses a digit. Never use that digit
// as an external identity in a long-lived session.
number: u8 = '0',
shutdown_fd: i32 = -1,
idle_seconds: u32 = 0,
activation: ?*Activation = null,
stopping: bool = false,
identity: [64]u8 = @splat('0'),
exit_code: u8 = 0,
warming: bool = false,
automatic: bool = false,
source: ?[]const u8 = null,
plan: mounts.Plan = .empty,
cache: bool = false,
network: bool = false,
http: bool = false,
windowed: bool = false,
loopback: bool = false,
connected: bool = false,
restarted: bool = false,
edit: bool = false,
fail_start: bool = false,

replay: bool = false,
step: usize = 0,
peers: [4]i32 = @splat(-1),

pub fn open(self: *Server, replay: bool) !void {
    return self.openAt(replay, false);
}

// Managed launchers set cwd to the user's locked, private state directory.
pub fn openAt(self: *Server, replay: bool, managed: bool) !void {
    if (replay) {
        self.* = .{ .listener = -1, .replay = true };
        return;
    }
    self.* = .{ .listener = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0) };
    if (self.listener < 0) return error.SocketFailed;
    errdefer close(self.listener);
    if (managed) self.directory[0] = 0 else if (c.mkdtemp(&self.directory) == null) return error.DirectoryFailed;
    errdefer if (!managed) removeDir(&self.directory);
    const name = if (managed)
        try std.fmt.bufPrint(&self.path, "docker.sock", .{})
    else
        try std.fmt.bufPrint(&self.path, "{s}/docker.sock", .{self.directory});
    var address = std.mem.zeroes(c.struct_sockaddr_un);
    address.sun_family = c.AF_UNIX;
    address.sun_len = @sizeOf(@TypeOf(address));
    @memcpy(address.sun_path[0..name.len], name);
    if (c.bind(self.listener, @ptrCast(&address), address.sun_len) != 0) {
        std.log.err("Wick socket bind failed with errno {d}", .{std.c._errno().*});
        return error.BindFailed;
    }
    errdefer unlink(&self.path);
    // Docker opens one connection per target for multi-container stats and rm.
    if (c.listen(self.listener, slots.max) != 0) return error.ListenFailed;
    std.log.info("DOCKER_HOST=unix://{s}", .{name});
}

pub fn close(fd: i32) void {
    if (fd >= 0 and c.close(fd) != 0) std.log.warn("socket close failed", .{});
}

fn unlink(path: [*:0]const u8) void {
    if (c.unlink(path) != 0) std.log.warn("socket unlink failed", .{});
}

fn removeDir(path: [*:0]const u8) void {
    if (c.rmdir(path) != 0) std.log.warn("socket directory cleanup failed", .{});
}

pub fn imageBase(self: *Server) *@import("images/image.zig").Prepared {
    if (self.pool) |pool| return &pool.bases[self.base_index];
    return &self.prepared;
}

pub fn deinit(self: *Server) void {
    self.control_proxy.clear();
    self.catalog.clear();
    self.registry.deinit();
    self.execution.finish(self, 125);
    self.clearStage();
    if (self.image_stage) |dir| {
        if (self.image_store) |store| self.prepared.clear(store.io, dir);
    }
    self.detached.attach.clear();
    self.detached.clearMetadata();
    self.detached.logs.clear();
    close(self.attached);
    close(self.waiting);
    close(self.detached.stop_fd);
    close(self.extraction.fd);
    close(self.detached.control_fd);
    close(self.detached.stats.fd);
    close(self.detached.health_fd);
    for (self.detached.waiters) |entry| close(entry.fd);
    self.volume_store.clear();
    close(self.volume_store.fd);
    if (self.replay) {
        for (self.peers) |peer| close(peer);
        return;
    }
    if (self.index != 0 or self.job_id != null or self.inputs != null) return; // Borrowed listener.
    if (self.activation != null) return;
    close(self.listener);
    unlink(&self.path);
    if (self.directory[0] != 0) removeDir(&self.directory);
}

// macOS 27.2 SDK poll.h and sys/socket.h (MSG_DONTWAIT). Bound idle clients so a disconnect
// can unwind the VM and socket directory before the probe alarm.
fn waitReadable(fd: i32, cancel: i32) !void {
    return waitFor(fd, cancel, -1, 15000);
}

fn waitFor(fd: i32, cancel: i32, shutdown: i32, timeout_ms: i32) !void {
    var fds = [_]std.c.pollfd{
        .{ .fd = fd, .events = std.c.POLL.IN },
        .{ .fd = cancel, .events = std.c.POLL.IN },
        .{ .fd = shutdown, .events = std.c.POLL.IN },
    };
    const count = std.c.poll(&fds, fds.len, timeout_ms);
    if (count < 0) return error.PollFailed;
    if (count == 0) return error.ClientTimeout;
    if (fds[1].revents != 0) return error.Cancelled;
    if (fds[2].revents != 0) return error.Shutdown;
}

pub fn send(fd: i32, bytes: []const u8) !void {
    var position: usize = 0;
    while (position < bytes.len) {
        const size = c.send(fd, bytes[position..].ptr, bytes.len - position, c.MSG_DONTWAIT);
        if (size <= 0) return error.ClientDisconnected;
        position += @intCast(size);
    }
}

pub fn respond(fd: i32, status: []const u8, body: []const u8) !void {
    var buffer: [512]u8 = undefined;
    const headers = try std.fmt.bufPrint(
        &buffer,
        "HTTP/1.1 {s}\r\nApi-Version: 1.52\r\nOstype: linux\r\n" ++
            "Content-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, body.len },
    );
    // macOS 27.2 SDK sys/socket.h. Queue large inventories without waiting
    // for the client to drain the socket on the lifecycle worker.
    if (body.len > 8192 - buffer.len) {
        const size: c_int = @intCast(body.len + buffer.len);
        if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDBUF, &size, @sizeOf(c_int)) != 0)
            return error.SocketOptionFailed;
    }
    try send(fd, headers);
    try send(fd, body);
}

test "extraction retains only the requesting socket through setup and clears it on exit" {
    const t = std.testing;
    const server = try t.allocator.create(Server);
    defer t.allocator.destroy(server);
    server.* = .{ .listener = -1, .number = '1', .state = .running };
    var output: [32]u8 = @splat(0);
    const sample = "1 g 1 000000000001000000000002";
    try t.expectError(error.BadGuestFrame, exchange(server, sample, &output));
    for ([_]bool{ false, true }) |exited| {
        var pair: [2]i32 = @splat(-1);
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer close(pair[1]);
        server.extraction = .{ .fd = pair[0], .pending = true };
        try t.expect(server.retains(pair[0]));
        const n = try exchange(server, sample, &output);
        try t.expectEqualStrings("1 A 1\n", output[0..n]);
        if (exited) server.markExited(1) else _ = try exchange(server, "1 g 1 +", &output);
        try t.expect(!server.retains(pair[0]));
        var buf: [512]u8 = @splat(0);
        const size = c.read(pair[1], &buf, buf.len);
        try t.expect(size > 0);
        const bytes = buf[0..@intCast(size)];
        try t.expect(std.mem.startsWith(u8, bytes, @import("transport/extraction.zig").header));
        try t.expect(std.mem.indexOf(u8, bytes, "204 No Content") != null);
    }
}

test "maximum inventory fits before the HTTP client starts reading" {
    const t = std.testing;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer close(pair[0]);
    defer close(pair[1]);
    try nonblocking(pair[0]);
    const body: [compose.snapshot_max]u8 = @splat('x');
    try respond(pair[0], "200 OK", &body);
}

pub const Request = struct {
    method: []const u8,
    path: []const u8,
    body: []const u8,
    registry_auth: []const u8 = "",
    digest_only: bool = false,
    aggregate: bool = false,
    extract: bool = false,
    health_details: bool = false,
    upload: bool = false,
    length: ?usize = null,

    fn read(fd: i32, cancel: i32, buffer: []u8) !Request {
        return readUntil(fd, cancel, -1, buffer);
    }

    fn readUntil(fd: i32, cancel: i32, shutdown: i32, buffer: []u8) !Request {
        var count: usize = 0;
        while (count < buffer.len) {
            try waitFor(fd, cancel, shutdown, 15000);
            const size = c.read(fd, buffer[count..].ptr, buffer.len - count);
            if (size <= 0) return error.ClientDisconnected;
            count += @intCast(size);
            if (try parse(buffer, count)) |request| return request;
        }
        return error.RequestTooLarge;
    }

    pub fn parse(buffer: []const u8, count: usize) !?Request {
        std.debug.assert(count <= buffer.len);
        const end = std.mem.indexOf(u8, buffer[0..count], "\r\n\r\n") orelse return null;
        var lines = std.mem.splitSequence(u8, buffer[0..end], "\r\n");
        var fields = std.mem.tokenizeScalar(u8, lines.first(), ' ');
        const method = fields.next() orelse return error.BadRequest;
        var path = fields.next() orelse return error.BadRequest;
        if (std.mem.startsWith(u8, path, "/v1.52/")) path = path[6..];
        const version = fields.next() orelse return error.BadRequest;
        if (!std.mem.eql(u8, version, "HTTP/1.1") or fields.next() != null)
            return error.BadRequest;
        var length: usize = 0;
        const upload = std.mem.eql(u8, method, "POST") and
            std.mem.eql(u8, std.mem.sliceTo(path, '?'), "/images/load");
        const copy = std.mem.eql(u8, method, "PUT") and std.mem.startsWith(u8, path, "/containers/") and std.mem.endsWith(u8, std.mem.sliceTo(path, '?'), "/archive");
        var registry_auth: ?[]const u8 = null;
        var digest_only = false;
        var aggregate = false;
        var extract = false;
        var health_details = false;
        var chunked = false;
        var has_length = false;
        while (lines.next()) |line| {
            if (std.ascii.eqlIgnoreCase(line, @import("transport/probe.zig").request)) health_details = true;
            if (std.ascii.eqlIgnoreCase(line, @import("transport/extraction.zig").request)) extract = true;
            if (std.ascii.eqlIgnoreCase(line, "X-Wick-Pull: aggregate")) aggregate = true;
            if (std.ascii.eqlIgnoreCase(line, "X-Wick-Pull: digest")) digest_only = true;
            const key = "X-Registry-Auth:";
            if (std.ascii.startsWithIgnoreCase(line, key)) {
                if (registry_auth != null) return error.BadRequest;
                registry_auth = std.mem.trim(u8, line[key.len..], " \t");
            }
            if (std.ascii.startsWithIgnoreCase(line, "Transfer-Encoding:")) {
                if ((!upload and !copy) or chunked or
                    !std.ascii.eqlIgnoreCase(line, "Transfer-Encoding: chunked"))
                    return error.BadRequest;
                chunked = true;
            }
            if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                if (has_length) return error.BadRequest;
                has_length = true;
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " "), 10);
            }
        }
        if (upload or copy) {
            if (chunked == has_length or length > (if (copy) @as(usize, @import("copy/wire.zig").limit) else @import("images/image.zig").layer_max))
                return error.BadRequest;
            return .{
                .method = method,
                .path = path,
                .body = buffer[end + 4 .. count],
                .upload = upload,
                .length = if (chunked) null else length,
            };
        }
        if (length > buffer.len - end - 4) return error.RequestTooLarge;
        if (count - end - 4 < length) return null;
        if (count - end - 4 != length) return error.BadRequest;
        return .{ .method = method, .path = path, .body = buffer[end + 4 ..][0..length], .registry_auth = registry_auth orelse "", .digest_only = digest_only, .aggregate = aggregate, .extract = extract, .health_details = health_details };
    }
};

pub fn serving(self: *const Server) bool {
    return self.shutdown_fd >= 0;
}

// Compose 5.8.1 creates the replacement before stopping the old service.
// Only that exact generation may overlap its port reservation. The guest
// cannot launch until ContainerRename completes the handoff.
pub fn replacedService(self: *Server, candidate: *const Detached) !?*Server {
    if (candidate.labels.external != .replacement) return null;
    const pool = self.pool orelse return error.RequiresPair;
    const name = candidate.name[0..candidate.name_len];
    const target = name[@import("container/labels.zig").replacement_prefix..];
    for (pool.all()) |old| {
        if (old.state == .empty or old.detached.labels.external != .service) continue;
        if (!std.mem.eql(u8, old.identity[0..12], name[0..12])) continue;
        const d = &old.detached;
        if (std.mem.eql(u8, d.name[0..d.name_len], target)) return old;
    }
    return error.UnknownPredecessor;
}

// Docker Engine v1.52 ContainerRename. Preserve the service DNS alias
// and immutable labels. A full pool can still finish a pending rename.
fn finishReplacement(self: *Server, fd: i32, path: []const u8) !void {
    const d = &self.detached;
    if (self.state != .created or d.labels.external != .replacement)
        return respond(fd, "409 Conflict", "{\"message\":\"no pending replacement\"}");
    const target = d.name[@import("container/labels.zig").replacement_prefix..d.name_len];
    const query = std.mem.indexOfScalar(u8, path, '?') orelse return error.InvalidName;
    const argument = path[query + 1 ..];
    if (!std.mem.startsWith(u8, argument, "name=") or !std.mem.eql(u8, argument[5..], target))
        return error.InvalidName;
    _ = self.pool.?.freeSlotForName(target) catch
        return respond(fd, "409 Conflict", "{\"message\":\"container name in use\"}");
    std.mem.copyForwards(u8, d.name[0..target.len], target);
    d.name_len = target.len;
    d.labels.external = .service;
    return respond(fd, "204 No Content", "");
}

pub const reservedName = compose.reservedName;

pub fn atLimit(self: *const Server) bool {
    return !self.serving() and self.number >= self.limit();
}

pub fn assignId(self: *Server, next: u8) !void {
    if (self.serving()) {
        const store = self.image_store orelse return error.MissingStore;
        var nonce: [32]u8 = undefined;
        try store.io.randomSecure(&nonce);
        // A routing hint survives in both full Docker and exec IDs.
        // Always verify the complete identity, including the random 240 bits.
        if (self.pool != null) std.mem.writeInt(u16, nonce[30..32], self.index, .big);
        self.identity = std.fmt.bytesToHex(nonce, .lower);
    } else {
        const id = self.job_id orelse (next - '0');
        _ = try std.fmt.bufPrint(&self.identity, "{d:0>64}", .{id});
    }
}

pub fn created(self: *const Server, fd: i32) !void {
    var result: [256]u8 = undefined;
    const warning = if (self.detached.blkio_weight_discarded)
        "\"Your kernel does not support Block I/O weight or the cgroup is not mounted. " ++
            "Weight discarded.\""
    else
        "";
    const body = try std.fmt.bufPrint(
        &result,
        "{{\"Id\":\"{s}\",\"Warnings\":[{s}]}}",
        .{ &self.identity, warning },
    );
    try respond(fd, "201 Created", body);
    if (self.pool) |pool| pool.events.lifecycle(self, .create);
}

pub fn removeStopped(self: *Server) !void {
    std.debug.assert(self.state == .created or self.state == .exited);
    if (self.state == .created) {
        self.markExited(125);
    } else {
        self.endOutput();
    }
    try self.finishClients();
    self.detached.logs.clear();
    self.releaseSlot();
}

fn releaseSlot(self: *Server) void {
    // A canceled create was never visible. Explicit removal goes through
    // markExited even for a container which has never run.
    if (!self.warming and self.state != .created) {
        if (self.pool) |pool| pool.events.lifecycle(self, .destroy);
    }
    if (self.root_saved) {
        self.drop_root = true;
        self.root_saved = false;
        self.clearStage();
    }
    self.finishDetachedWaiters(true);
    self.detached.clearMetadata();
    self.warming = false;
    self.state = .empty;
}

pub fn cancelCreate(self: *Server) void {
    std.debug.assert(self.state == .created);
    self.clearStage();
    self.releaseSlot();
}

fn owns(self: *Server, path: []const u8) bool {
    if (self.state == .empty) return false;
    if (std.mem.startsWith(u8, path, "/exec/"))
        return self.execution.lookup(&self.identity, path["/exec/".len..]) != null;
    return self.containerAction(path) != null;
}

// Engine v1.52 container routes accept one complete ID or name component.
// Borrow the remaining path so lookup and dispatch use the same boundary.
fn containerAction(self: *const Server, path: []const u8) ?[]const u8 {
    if (self.warming or self.state == .empty) return null;
    const rest = std.mem.cutPrefix(u8, path, "/containers/") orelse return null;
    const key = std.mem.sliceTo(rest, '/');
    if (std.mem.eql(u8, key, &self.identity)) return rest[key.len..];
    if (self.serving() and std.mem.eql(u8, key, self.identity[0..12])) return rest[key.len..];
    return self.detached.matches(path);
}

// Install shared backends before starting the worker and detach NAT after join.
pub fn setImageStore(self: *Server, store: @import("images/image.zig").Store) !void {
    std.debug.assert(self.index == 0);
    self.catalog.clear();
    self.image_store = store;
    if (self.pool) |pool| {
        pool.bridge = try @import("network/ComposeNetwork.zig").restore(store);
        for (pool.extra) |*record| record.image_store = store;
    }
}

pub fn setNat(self: *Server, nat: ?*Nat) void {
    std.debug.assert(self.index == 0);
    self.nat = nat;
    if (self.pool) |pool| {
        for (pool.extra) |*record| record.nat = nat;
    }
}

pub fn primary(self: *Server) *Server {
    return if (self.pool) |pool| pool.records[0] else self;
}

fn otherOwner(self: *Server, path: []const u8) ?*Server {
    const pool = self.pool orelse return null;
    const exec = std.mem.startsWith(u8, path, "/exec/");
    const prefix: []const u8 = if (exec) "/exec/" else "/containers/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const key = std.mem.sliceTo(path[prefix.len..], '/');
    if (key.len == 64) {
        const end: usize = if (exec) 48 else 64;
        if (std.fmt.parseInt(u16, key[end - 4 .. end], 16)) |index| {
            if (index < pool.all().len and pool.records[index].owns(path))
                return pool.records[index];
        } else |_| {}
    }
    // Preserve names, short IDs and fixtures without a routing hint.
    for (pool.all()[1..]) |record| {
        if (record.owns(path)) return record;
    }
    return null;
}

fn awaitingInspect(self: *Server) bool {
    if (self.execution.awaiting_inspect) return true;
    if (self.pool) |pool| {
        for (pool.extra) |*record| if (record.execution.awaiting_inspect) return true;
    }
    return false;
}

fn retains(self: *const Server, fd: i32) bool {
    if (self.preparation) |job| if (job.fd == fd) return true;
    if (self.extraction.fd == fd) return true;
    if (self.detached.logs.retains(fd)) return true;
    for (self.detached.waiters) |entry| if (entry.fd == fd) return true;
    return self.attached == fd or self.waiting == fd or self.detached.stop_fd == fd or self.detached.control_fd == fd or
        self.detached.health_fd == fd or self.detached.stats.fd == fd or
        self.execution.fd == fd or self.volume_store.fd == fd;
}

// Engine v1.52 HostConfig.NetworkMode and PidMode container:<name>. Resolve by
// canonical Compose identity, then pin the full ID through start.
pub fn ipcPeer(self: *Server, owner: ?compose.Owner, name: []const u8) !Detached.PidPeer {
    var peer = self.namespaceTarget(owner, name) catch return error.IpcOwnerRequired;
    const target = &self.pool.?.all()[peer.index].detached;
    if (!target.ipc_shareable or target.namespacePeer() != null) return error.IpcOwnerRequired;
    peer.kind = .ipc;
    return peer;
}

pub fn networkPeer(self: *Server, owner: ?compose.Owner, name: []const u8) !Detached.PidPeer {
    var peer = self.namespaceTarget(owner, name) catch return error.NetworkOwnerRequired;
    const target = &self.pool.?.all()[peer.index].detached;
    if (target.host_network or target.network_peer != null) return error.NetworkOwnerRequired;
    peer.kind = .network;
    return peer;
}

pub fn pidPeer(self: *Server, owner: ?compose.Owner, name: []const u8) !Detached.PidPeer {
    return self.namespaceTarget(owner, name);
}

// Create pins identity even for compose create. startContainer requires the same live target.
fn namespaceTarget(self: *Server, owner: ?compose.Owner, name: []const u8) !Detached.PidPeer {
    const caller = owner orelse return error.PidOwnerRequired;
    const pool = self.pool orelse return error.RequiresPair;
    for (pool.all()) |slot| {
        if (slot.state != .running and slot.state != .created) continue;
        if (slot.detached.restarting) continue;
        const d = &slot.detached;
        const pinned = std.mem.eql(u8, &slot.identity, name);
        if (!pinned and !std.mem.eql(u8, d.name[0..d.name_len], name)) continue;
        const target = d.identity.get() orelse break;
        if (!std.mem.eql(u8, caller.project, target.project) or target.one_off_service != null or (!pinned and target.number != 1) or
            std.mem.eql(u8, caller.service, target.service) or d.pid_peer != null or d.host_pid) break;
        return .{ .index = slot.index, .id = slot.identity };
    }
    return error.PidOwnerRequired;
}

// Send one bounded view without exposing bind sources or holding any
// slot references across a worker turn. The planner snapshot stays unchanged.
fn startupResources(self: *const Server, fd: i32) !void {
    const bytes = try std.heap.page_allocator.alloc(u8, compose.snapshot_max);
    defer std.heap.page_allocator.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    try out.writeByte('[');
    var first = true;
    for (self.pool.?.all()) |slot| {
        const d = &slot.detached;
        if (slot.warming or slot.state == .empty) continue;
        const owner = d.identity.get() orelse continue;
        if (!first) try out.writeByte(',');
        first = false;
        var network: [compose.network_max]u8 = @splat(0);
        var storage: [@import("container/mount.zig").limit]compose.Volume = @splat(.{ .name = "", .created = false });
        try std.json.Stringify.value(compose.Active{
            .state = if (d.restarting) .restarting else switch (slot.state) {
                .running => .running,
                .exited => .exited,
                .created => .created,
                .empty => unreachable,
            },
            .id = &slot.identity,
            .bindings = slot.bindings.slice(),
            .network = if (d.private) owner.networkName(&network) else "",
            .layout = owner.layout,
            .membership = owner.membership,
            .first_member = d.first_member,
            .volumes = d.namedVolumes(&storage),
        }, .{}, &out);
    }
    try out.writeByte(']');
    try respond(fd, "200 OK", out.buffered());
}

fn snapshotImages(self: *const Server, path: []const u8, images: []compose.Image, digests: []@import("images/image.zig").Digest) !usize {
    var image_count: usize = 0;
    if (std.mem.startsWith(u8, path, compose.images_query)) {
        const store = self.image_store orelse return error.MissingStore;
        var names = std.mem.splitScalar(u8, path[compose.images_query.len..], ',');
        while (names.next()) |name| {
            if (image_count == compose.slots) return error.TooManyImages;
            const i = image_count;
            image_count += 1;
            images[i] = .{ .name = name, .digest = null };
            digests[i] = store.resolveWithAge(name, &images[i].tag_age_ns) catch |err| {
                if (err == error.FileNotFound) continue;
                return err;
            };
            images[i].digest = &digests[i];
        }
    } else if (!std.mem.eql(u8, path, compose.route)) return error.InvalidQuery;
    return image_count;
}

fn snapshot(self: *const Server, fd: i32, path: []const u8) !void {
    var images: [compose.slots]compose.Image = undefined;
    var digests: [compose.slots]@import("images/image.zig").Digest = undefined;
    const image_count = try self.snapshotImages(path, &images, &digests);
    var containers: [compose.slots]compose.Container = undefined;
    var count: usize = 0;
    for (self.pool.?.all()) |slot| {
        if (slot.warming or slot.state == .empty) continue;
        const d = &slot.detached;
        containers[count] = .{
            .image = d.image[0..d.image_len],
            .paused = d.paused,
            .id = &slot.identity,
            .name = d.name[0..d.name_len],
            .state = switch (slot.state) {
                .empty => unreachable,
                .created => .created,
                .running => .running,
                .exited => .exited,
            },
            .restarting = d.restarting,
            .resumable = slot.root_saved,
            .owner = d.identity.get(),
            .has_dependencies = d.labels.has_dependencies,
            .optional_dependencies = d.labels.optional_dependencies,
            .joined_project = if (d.identity.joined) d.identity.networkOwner().?.project else "",
            .external = if (d.labels.external == .service) d.labels.display.get() else null,
            .digest = if (slot.imageBase().digest) |*digest| digest else null,
            .private = d.private,
            .alias = d.alias[0..d.alias_len],
            .published = slot.bindings.len != 0,
            .bindings = slot.bindings.slice(),
            .vip = slot.vip_port != 0,
            .bound = d.project,
        };
        count += 1;
    }
    const buffer = try std.heap.page_allocator.alloc(u8, compose.snapshot_max);
    defer std.heap.page_allocator.free(buffer);
    var out = std.Io.Writer.fixed(buffer);
    try std.json.Stringify.value(compose.Snapshot{
        .container_list = true,
        .bind_home = if (self.project) |project| project.managed_home else null,
        .runtime_secrets = self.pool.?.records[0].runtime_secrets,
        .parallelism = @min(compose.parallel_max, self.pool.?.all().len),
        .capacity = @intCast(self.pool.?.all().len),
        .containers = containers[0..count],
        .images = images[0..image_count],
        .volumes = self.volumes,
        .publish = self.nat != null,
        .restart_policies = true,
        .service_pid = true,
        .container_namespaces = true,
        .container_volumes = true,
        .image_volumes = self.volumes,
        .service_network = true,
        .service_ipc = true,
        .host_pid = self.pool.?.records[0].host_pid,
        .image_users = true,
        .stop_signals = true,
        .capabilities = true,
        .named_capability_drops = true,
        .shared_project = if (self.project) |project| project.shared() else false,
        .named_networks = true,
        .image_mounts = self.guest_progress and self.prepared.overlay,
        .eager_images = self.guest_progress and self.prepared.overlay,
        .multi_bridge = true,
        .ipv4_ipam = true,
        .ipv4_ranges = true,
        .multi_ipam = true,
        .auxiliary_addresses = true,
        .network_binding_defaults = true,
        .network_labels = true,
        .service_gateway = true,
        .shared_network = if (self.pool.?.bridge.shared()) self.pool.?.bridge.name() else null,
        .log_config = true,
        .api_socket = self.pool.?.records[0].streams,
        .resolver_settings = true,
        .extra_hosts = true,
        .container_labels = true,
        .project_sources = true,
        .dependency_labels = true,
        .optional_dependencies = true,
        .project_images = true,
        .container_annotations = true,
        .task_limits = true,
        .link_local_ips = true,
        .network_interfaces = true,
        .network_sysctls = true,
        .mount_limits = true,
        .tmpfs_targets = true,
        .storage_size = self.prepared.overlay,
        .process_limits = true,
        .container_init = true,
        .supplementary_groups = true,
        .service_links = true,
        .service_alias_control = true,
        .scoped_aliases = true,
        .internal_networks = true,
        .attachable_networks = true,
        .inline_configs = true,
        .volume_subpath = true,
        .anonymous_labels = true,
        .volume_labels = true,
        .multiple_ports = true,
        .port_hints = true,
        .start_port_hints = true,
        .multiple_mounts = true,
        .monitor = self.pool.?.records[0].monitor,
        .live_paths = if (self.project) |project| !project.replica and !project.writeback else false,
        .service_vip = true,
        .export_path = if (self.project) |project| project.path else null,
        .writable = if (self.project) |project| project.writable else false,
    }, .{}, &out);
    try respond(fd, "200 OK", out.buffered());
}

fn handlePoolRequest(self: *Server, fd: i32, request: Request, path: []const u8, post: bool) !bool {
    const pool = self.pool.?;
    if (std.mem.eql(u8, path, compose.route) and std.mem.eql(u8, request.method, "GET")) {
        if (std.mem.eql(u8, request.path, compose.resources_query)) {
            try self.startupResources(fd);
        } else try self.snapshot(fd, request.path);
        return true;
    }
    if (post and std.mem.eql(u8, path, "/commit")) {
        @import("images/Commit.zig").start(self, fd, request) catch |err| switch (err) {
            error.UnknownContainer => try respond(fd, "404 Not Found", "{}"),
            error.ServiceNotRunning, error.CommitBusy => try respond(fd, "409 Conflict", "{\"message\":\"commit requires an available running container\"}"),
            else => try respond(fd, "400 Bad Request", "{\"message\":\"invalid commit options or unsupported image change\"}"),
        };
        return true;
    }
    if (post and std.mem.eql(u8, request.path, compose.prepare_route)) {
        try @import("engine/warm.zig").begin(self, fd, request);
        return true;
    }
    if (post and try @import("engine/prune.zig").handle(self, fd, request, path)) return true;
    if (std.mem.eql(u8, path, "/networks") or std.mem.startsWith(u8, path, "/networks/")) {
        try pool.bridge.handle(self, request, fd, path);
        return true;
    }
    // A diskless pool has no volumes for Compose discovery.
    if (!self.volumes and std.mem.eql(u8, request.method, "GET") and
        std.mem.eql(u8, path, "/volumes"))
    {
        try respond(fd, "200 OK", "{\"Volumes\":[],\"Warnings\":[]}");
        return true;
    }
    return false;
}

fn archiveRequest(request: Request, path: []const u8) bool {
    return request.upload or
        (std.mem.eql(u8, path, "/images/get") and std.mem.eql(u8, request.method, "GET"));
}

pub fn handle(self: *Server, fd: i32, request: Request) !void {
    const path = std.mem.sliceTo(request.path, '?');
    const post = std.mem.eql(u8, request.method, "POST");
    // Image changes may carry environment values. Keep the query out of logs.
    std.log.info("Wick {s} {s}", .{ request.method, path });
    if (self.image_store) |store| {
        if (self.pool) |pool| {
            if (std.mem.eql(u8, path, "/events") and std.mem.eql(u8, request.method, "GET"))
                return pool.events.subscribe(fd, request.path);
        }
        if (std.mem.eql(u8, request.method, "GET")) {
            if (std.mem.startsWith(u8, path, "/distribution/"))
                return @import("images/distribution.zig").handle(store, fd, request, path);
        }
        if (post and std.mem.startsWith(u8, path, "/images/")) self.catalog.clear();
        if (std.mem.eql(u8, path, "/system/df") and std.mem.eql(u8, request.method, "GET"))
            return @import("images/disk_usage.zig").request(self, store, fd, request.path);
        if (std.mem.eql(u8, path, "/info") and std.mem.eql(u8, request.method, "GET"))
            return @import("engine/system.zig").info(self, store, fd);
        const Prune = @import("images/Prune.zig");
        if (Prune.matches(request)) {
            if (self.catalog.suspended) return respond(fd, "409 Conflict", "{}");
            self.catalog.clear();
            var prune: Prune = .{};
            prune.capture(self) catch return respond(fd, "409 Conflict", "{}");
            prune.run(store, request);
            return prune.complete(fd);
        }
        if (archiveRequest(request, path))
            return @import("images/archive.zig").handle(store, fd, request, &self.import_cache);
        const push = @import("images/push.zig");
        if (push.matches(request)) return push.handle(store, fd, request, null);
        if (std.mem.startsWith(u8, path, "/images/") and !std.mem.eql(u8, path, "/images/create")) {
            return @import("images/catalog.zig").handle(self, store, fd, request) catch |err| {
                if (err == error.FileNotFound)
                    return respond(fd, "404 Not Found", "{\"message\":\"No such image\"}");
                return err;
            };
        }
    }
    if (self.image_stage != null and std.mem.eql(u8, request.method, "GET") and
        std.mem.eql(u8, path, "/containers/json"))
        return self.detached.list(self, fd, request.path);
    if (self.pool) |pool| {
        if (try self.handlePoolRequest(fd, request, path, post)) return;
        if (self.volume_store.op != .idle and !std.mem.eql(u8, path, "/_ping"))
            return respond(fd, "409 Conflict", "{\"message\":\"volume operation in progress\"}");
        if (post and std.mem.eql(u8, request.path, "/wick/workspace/sync")) {
            const wb = self.writeback orelse return error.NoExport;
            if (pool.running() or pool.preparing() != null)
                return respond(fd, "409 Conflict", "{\"message\":\"stop services first\"}");
            try wb.begin();
            self.volume_store.op = if (wb.initial) .initialize else .snapshot;
            self.volume_store.fd = fd;
            return;
        }
        const create = post and std.mem.eql(u8, path, "/containers/create");
        const pull = post and std.mem.eql(u8, path, "/images/create");
        if ((pull or std.mem.startsWith(u8, path, "/volumes/")) and
            pool.preparing() != null)
            return respond(fd, "409 Conflict", "{\"message\":\"preparation in progress\"}");
        // Pulling updates the shared store independently of slot occupancy.
        if (pull) return self.pullImage(fd, request, &self.registry, null);
        if (create) {
            const candidate = try Detached.init(request.path, "");
            const record = pool.available(candidate.name[0..candidate.name_len]) catch |err| {
                const body = switch (err) {
                    error.NameInUse => "{\"message\":\"container name in use\"}",
                    error.NoFreeSlot => "{\"message\":\"all service slots occupied\"}",
                };
                return respond(fd, "409 Conflict", body);
            };
            return record.handleSlot(fd, request, path, post);
        }
        if (self.otherOwner(path)) |record| return record.handleSlot(fd, request, path, post);
    }
    return self.handleSlot(fd, request, path, post);
}

pub fn awaitWorkspace(self: *Server, fd: i32) !bool {
    if (!self.detached.project) return false;
    const workspace = self.workspace orelse return false;
    if (self.pool == null) {
        try workspace.publish();
        return false;
    }
    // Pooled sessions share the coordinator. Only the reserved request may
    // resume after join. Other slots may keep running unrelated commands.
    if (self.preparation) |job| {
        if (job.fd == fd and job.digest == null) return false;
        return error.PreparationBusy;
    }
    if (self.pool.?.preparing() != null) return error.PreparationBusy;
    if (!try workspace.needsScan()) return false;
    self.preparation = .{ .fd = fd, .digest = null };
    return true;
}

// The event loop resumes the validated request on its reserved slot.
pub fn resumeCreate(self: *Server, request: Request) !void {
    const job = self.preparation.?;
    std.debug.assert(self.state == .empty);
    std.debug.assert(self.imageBase().matches(job.digest.?));
    if (std.mem.eql(u8, request.path, compose.prepare_route)) return @import("engine/warm.zig").launch(self, job.fd, request.body);
    try self.handleSlot(job.fd, request, "/containers/create", true);
}

// Docker Engine v1.52 ImageCreate ErrorResponse. Only include a validated
// image label and local diagnostics, never registry bodies or auth headers.
fn pullFailure(buffer: []u8, name: []const u8, err: anyerror) ![]const u8 {
    return formatPullFailure(buffer, name, err, false);
}

fn formatPullFailure(buffer: []u8, name: []const u8, err: anyerror, streaming: bool) ![]const u8 {
    const image = @import("images/image.zig");
    const reason: []const u8 = switch (err) {
        error.StoredLayerTooLarge => std.fmt.comptimePrint("a layer exceeds the signed file size range of {d} bytes", .{image.layer_max}),
        error.TooManyLayers => std.fmt.comptimePrint("image exceeds Wick's limit of {d} layers", .{image.layers_max}),
        error.PullTimeout => std.fmt.comptimePrint("no registry progress for {d} seconds", .{@import("pull.zig").idle_seconds}),
        error.Unauthorized => "registry authentication failed. Run wick login for this registry",
        error.RateLimited => "registry rate limit reached. Sign in or try again later",
        error.NoArm64Image => "registry has no Linux ARM64 image for this reference",
        error.ImageNotFound => "registry could not find this image or tag",
        error.NoSpaceLeft => "insufficient disk space in the Wick image store",
        error.DigestMismatch => "downloaded content failed digest verification",
        error.CorruptCache => "cached image data failed verification",
        else => @errorName(err),
    };
    var message: [384]u8 = undefined;
    const text = try std.fmt.bufPrint(&message, "Cannot pull {s}: {s}", .{ name, reason });
    var writer = std.Io.Writer.fixed(buffer);
    if (streaming) {
        try std.json.Stringify.value(.{ .@"error" = text, .errorDetail = .{ .message = text } }, .{}, &writer);
        try writer.writeByte('\n');
    } else try std.json.Stringify.value(.{ .message = text }, .{}, &writer);
    return writer.buffered();
}

test "Docker pull errors identify the image and precise limit" {
    var buf: [512]u8 = undefined;
    const t = std.testing;
    try t.expectEqualStrings(
        \\{"message":"Cannot pull wordpress:latest: no registry progress for 120 seconds"}
    , try pullFailure(&buf, "wordpress:latest", error.PullTimeout));
    try t.expect(std.mem.indexOf(u8, try pullFailure(&buf, "app:dev", error.StoredLayerTooLarge), "signed file size range") != null);
    try t.expect(std.mem.indexOf(u8, try pullFailure(&buf, "app:dev", error.ImageNotFound), "image or tag") != null);
}

test "late pull failures terminate the Docker progress stream with an error" {
    var buf: [1024]u8 = @splat(0);
    const line = try formatPullFailure(&buf, "app:dev", error.DigestMismatch, true);
    const t = std.testing;
    try t.expectEqual('\n', line[line.len - 1]);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, line, .{});
    defer parsed.deinit();
    const message = parsed.value.object.get("error").?.string;
    try t.expectEqualStrings("Cannot pull app:dev: downloaded content failed digest verification", message);
    const detail = parsed.value.object.get("errorDetail").?;
    try t.expectEqualStrings(message, detail.object.get("message").?.string);
}

pub fn pullImage(self: *Server, fd: i32, request: Request, anonymous: *@import("pull.zig").Registry, cancelled: ?*const std.atomic.Value(bool)) !void {
    const store = self.image_store orelse
        return respond(fd, "501 Not Implemented", "{\"message\":\"No image store configured\"}");
    var decoded: [512]u8 = undefined;
    const ref = @import("pull.zig").fromQuery(request.path, &decoded) catch |err| {
        const message = switch (err) {
            error.UnsupportedPullPlatform => "{\"message\":\"Only linux/arm64 and linux/arm64/v8 pulls are supported\"}",
            else => "{\"message\":\"Unsupported image reference\"}",
        };
        return respond(fd, "400 Bad Request", message);
    };
    const auth = @import("images/auth.zig");
    var secret: [auth.basic_max]u8 = undefined;
    defer if (request.registry_auth.len != 0) @import("container/runtime_secrets.zig").wipe(&secret);
    const basic = auth.basic(ref, request.registry_auth, &secret) catch
        return respond(fd, "400 Bad Request", "{\"message\":\"Invalid or unsupported registry credentials\"}");
    // Never reuse an authenticated token or validator across requests, even
    // for the same repository. Only anonymous pulls share the warm cache.
    var private = @import("pull.zig").Registry{ .basic = basic };
    defer if (basic.len != 0) private.deinit();
    const registry = if (basic.len == 0) anonymous else &private;
    var output = @import("pull.zig").Output{ .fd = fd, .send = send, .aggregate = request.aggregate };
    const digest = registry.download(store, ref, cancelled, if (request.digest_only) null else &output) catch |err| {
        if (err == error.ClientDisconnected) return err;
        var label: [194]u8 = undefined;
        const name = try ref.label(&label);
        std.log.warn("Wick pull failed for {s}: {s}", .{ name, @errorName(err) });
        const status = switch (err) {
            error.Unauthorized => "401 Unauthorized",
            error.ImageNotFound => "404 Not Found",
            error.RateLimited => "429 Too Many Requests",
            error.PullTimeout => "504 Gateway Timeout",
            else => "502 Bad Gateway",
        };
        var body: [1024]u8 = @splat(0);
        if (output.started) return send(fd, try formatPullFailure(&body, name, err, true));
        return respond(fd, status, try pullFailure(&body, name, err));
    };
    var progress: [128]u8 = undefined;
    const message = "{{\"status\":\"Digest: sha256:{s}\"}}\n";
    const body = try std.fmt.bufPrint(&progress, message, .{&digest});
    if (output.started) return send(fd, body);
    return respond(fd, "200 OK", body);
}

// The session worker serializes starts and exits. A published VIP holds
// one libslirp listener from the first start through the last member exit.
pub fn sharesEndpoint(self: *const Server, owner: ?compose.Owner, port: u16, bindings: publish.Set) bool {
    if (port == 0 or port != self.vip_port or !std.meta.eql(bindings, self.bindings)) return false;
    const a = owner orelse return false;
    const b = self.detached.identity.get() orelse return false;
    return std.mem.eql(u8, a.project, b.project) and std.mem.eql(u8, a.service, b.service);
}

fn hasPublisher(self: *const Server) bool {
    if (self.vip_port == 0) return false;
    const pool = self.pool orelse return false;
    for (pool.all()) |other| {
        if (other == self or other.state != .running or !other.online) continue;
        if (other.sharesEndpoint(self.detached.identity.get(), self.vip_port, self.bindings)) return true;
    }
    return false;
}

fn handleSlot(self: *Server, fd: i32, request: Request, path: []const u8, post: bool) !void {
    if (self.pool) |pool| {
        pool.target = self;
        pool.dirty.set(self.index);
    }
    if (self.serving() and post and std.mem.eql(u8, request.path, "/wick/shutdown")) {
        if (request.body.len != 0) return error.BadRequest;
        self.stopping = true;
        return respond(fd, "202 Accepted", "");
    }
    if (std.mem.eql(u8, path, "/version") and std.mem.eql(u8, request.method, "GET")) return @import("engine/system.zig").version(fd);
    if (std.mem.eql(u8, path, "/_ping")) return respond(fd, "200 OK", "");
    if (post and self.volume_fd != null and self.pool != null) {
        if (std.mem.cutPrefix(u8, path, "/wick/storage/grow/")) |size| {
            const gib = std.fmt.parseInt(u8, size, 10) catch 0;
            if (gib == 0 or gib > 128) return respond(fd, "400 Bad Request", "{}");
            if (self.volume_store.op != .idle) return respond(fd, "409 Conflict", "{}");
            self.volume_store.grow_gib = gib;
            self.volume_store.fd = fd;
            self.volume_store.op = .grow;
            return;
        }
    }
    if (self.volumes and (std.mem.eql(u8, path, "/volumes") or
        std.mem.startsWith(u8, path, "/volumes/")))
        return self.volume_store.handle(self, fd, request, path);
    // Docker CLI 29.10.2 retries a missing Image via Engine v1.52 ImageCreate.
    if ((self.serving() or self.detached.enabled) and self.state != .empty and post and
        (std.mem.eql(u8, path, "/containers/create") or std.mem.eql(u8, path, "/images/create")))
        return respond(fd, "409 Conflict", "{\"message\":\"remove the current container first\"}");
    if (post and std.mem.eql(u8, path, "/images/create")) return self.pullImage(fd, request, &self.registry, null);
    if (post and std.mem.eql(u8, path, "/containers/create") and self.state == .empty) {
        return @import("engine/Create.zig").handle(self, fd, request);
    }

    if (self.detached.enabled and self.state != .empty and std.mem.startsWith(u8, path, "/exec/"))
        return self.execution.handle(self, fd, request, path);
    const action = self.containerAction(path) orelse return unknownEndpoint(fd);
    return self.handleContainer(fd, request, action, post);
}

fn waitReady(self: *Server, fd: i32, allow_unprobed: bool, details: bool) !void {
    if (self.state != .running) return Detached.rejectHealth(fd, details, .{ .reason = .stopped });
    if (self.detached.probe.len != 0) return self.detached.waitHealthy(fd, details);
    if (allow_unprobed) return respond(fd, "204 No Content", "");
    return Detached.rejectHealth(fd, details, .{ .reason = .disabled });
}

// Engine v1.52 ContainerDelete has independent force, link and v query flags.
const RemoveOptions = struct {
    force: ?bool = null,
    link: ?bool = null,
    volumes: ?bool = null,
    unknown: bool = false,

    fn parse(path: []const u8) !RemoveOptions {
        var result: RemoveOptions = .{};
        const at = std.mem.indexOfScalar(u8, path, '?') orelse return result;
        var parts = std.mem.splitScalar(u8, path[at + 1 ..], '&');
        while (parts.next()) |part| {
            const key = std.mem.sliceTo(part, '=');
            var key_buffer: [15]u8 = undefined;
            if (key.len > key_buffer.len) {
                result.unknown = true;
                continue;
            }
            @memcpy(key_buffer[0..key.len], key);
            const decoded = std.Uri.percentDecodeInPlace(key_buffer[0..key.len]);
            const flag = if (std.mem.eql(u8, decoded, "link"))
                &result.link
            else if (std.mem.eql(u8, decoded, "force"))
                &result.force
            else if (std.mem.eql(u8, decoded, "v"))
                &result.volumes
            else {
                result.unknown = true;
                continue;
            };
            if (flag.* != null or key.len == part.len) return error.InvalidRemoveQuery;
            const value = part[key.len + 1 ..];
            var value_buffer: [15]u8 = undefined;
            if (value.len > value_buffer.len) return error.InvalidRemoveQuery;
            @memcpy(value_buffer[0..value.len], value);
            flag.* = try removeBool(std.Uri.percentDecodeInPlace(value_buffer[0..value.len]));
        }
        return result;
    }
};

fn removeBool(value: []const u8) !bool {
    for ([_][]const u8{ "1", "true", "True", "TRUE", "t", "T" }) |word| {
        if (std.mem.eql(u8, value, word)) return true;
    }
    for ([_][]const u8{ "0", "false", "False", "FALSE", "f", "F" }) |word| {
        if (std.mem.eql(u8, value, word)) return false;
    }
    return error.InvalidRemoveQuery;
}

fn removeContainer(self: *Server, fd: i32, request: Request) !void {
    const options = RemoveOptions.parse(request.path) catch
        return respond(fd, "400 Bad Request", "{\"message\":\"invalid removal query\"}");
    // Wick has no legacy links. A container's primary name cannot be unlinked.
    if (options.link orelse false)
        return respond(fd, "409 Conflict", "{\"message\":\"cannot remove the default name of the container\"}");
    const running = self.state == .running and self.detached.enabled;
    const force = (options.force orelse false) and !options.unknown;
    const stopped = self.state == .exited or (self.serving() and self.state == .created);
    if (running and !self.detached.canRemoveRunning(force))
        return self.detached.removeRunning(fd, force);
    if (running or stopped) {
        const catalog = &self.primary().volume_store;
        const count = if (options.volumes orelse false)
            try self.removableVolumes(fd) orelse return
        else
            0;
        if (running) {
            try self.detached.removeRunning(fd, force);
        } else try self.removeStopped();
        if (count != 0) {
            catalog.removeContainerVolumes(count, self, fd);
        } else if (stopped) return respond(fd, "204 No Content", "");
        return;
    }
    return unknownEndpoint(fd);
}

// Moby client v0.6.3 container_start.go (ContainerStart) sends the experimental
// checkpoint parameter to request process restoration. Reject before scheduling.
fn checkpointRequested(path: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, path, '?') orelse return false;
    var fields = std.mem.splitScalar(u8, path[at + 1 ..], '&');
    while (fields.next()) |field| {
        const key = std.mem.sliceTo(field, '=');
        if (key.len == field.len or key.len + 1 == field.len) continue;
        var decoded: ["checkpoint".len * 3]u8 = undefined;
        if (key.len > decoded.len) continue;
        @memcpy(decoded[0..key.len], key);
        if (std.mem.eql(u8, std.Uri.percentDecodeInPlace(decoded[0..key.len]), "checkpoint"))
            return true;
    }
    return false;
}

fn removableVolumes(self: *Server, fd: i32) !?usize {
    const catalog = &self.primary().volume_store;
    if (catalog.op != .idle or (self.pool != null and self.pool.?.preparing() != null)) {
        try respond(fd, "409 Conflict", "{\"message\":\"volume operation in progress\"}");
        return null;
    }
    return try catalog.containerVolumes(self);
}

fn handleContainer(self: *Server, fd: i32, request: Request, action: []const u8, post: bool) !void {
    std.debug.assert(self.state != .empty);
    if (std.mem.eql(u8, request.method, "DELETE")) {
        if (action.len == 0) return self.removeContainer(fd, request);
        // A legacy alias can have the same spelling as a Wick action.
        const options = RemoveOptions.parse(request.path) catch
            return respond(fd, "400 Bad Request", "{\"message\":\"invalid removal query\"}");
        if (options.link orelse false) return unknownEndpoint(fd);
    }
    if (@import("copy/Transaction.zig").matches(action, request.method)) {
        return @import("copy/Transaction.zig").start(self, fd, request);
    }
    if (post and (std.mem.eql(u8, action, "/wick-ready") or std.mem.eql(u8, action, "/wick-health")))
        return self.waitReady(fd, std.mem.eql(u8, action, "/wick-ready"), request.health_details);
    if (self.detached.enabled and post and std.mem.eql(u8, action, "/exec"))
        return self.execution.create(self, fd, request.body);
    if (post and std.mem.eql(u8, action, "/rename"))
        return self.finishReplacement(fd, request.path);
    const starting = post and std.mem.eql(u8, action, "/start");
    const restarting = post and std.mem.eql(u8, action, "/restart");
    if (starting and checkpointRequested(request.path))
        return respond(fd, "400 Bad Request", "{\"message\":\"checkpoint restoration is unsupported\"}");
    if ((starting or restarting) and self.detached.labels.external == .replacement)
        return respond(fd, "409 Conflict", "{\"message\":\"replacement pending rename\"}");
    const resume_root = self.state == .exited and (starting or restarting);
    if (resume_root and !self.root_saved)
        return respond(fd, "409 Conflict", "{\"message\":\"no retained container root\"}");
    const launch_created = self.state == .created and (starting or restarting);
    if (restarting and (resume_root or launch_created)) _ = try Detached.graceSeconds(request.path);
    if (starting and self.state == .running) return respond(fd, "304 Not Modified", "");
    const lifecycle = !resume_root and !launch_created and
        (self.detached.enabled or (self.serving() and self.state != .running));
    if (lifecycle and try self.detached.handle(self, fd, request, &self.identity, action)) {
        return;
    }
    if (post and std.mem.eql(u8, action, "/attach") and self.canAttach()) {
        return self.attachClient(fd, request);
    }
    if (post and std.mem.eql(u8, action, "/wait")) return self.registerWait(fd, request.path);
    if (launch_created or resume_root)
        return self.startContainer(fd, resume_root, request.extract, if (starting) request.body else "");
    return unknownEndpoint(fd);
}

test "checkpoint start rejects restoration before lifecycle changes" {
    const t = std.testing;
    try t.expect(!checkpointRequested("/containers/demo/start"));
    try t.expect(!checkpointRequested("/containers/demo/start?checkpoint="));
    try t.expect(!checkpointRequested("/containers/demo/start?checkpoint"));
    try t.expect(!checkpointRequested("/containers/demo/start?other=checkpoint"));
    try t.expect(!checkpointRequested("/containers/demo/start?checkpoint-dir=custom"));
    try t.expect(checkpointRequested("/containers/demo/start?checkpoint=saved"));
    try t.expect(checkpointRequested("/containers/demo/start?x=1&%63heckpoint=saved"));
    try t.expect(checkpointRequested("/containers/demo/start?checkpoint=&checkpoint=saved"));
    const server = try t.allocator.create(Server);
    defer t.allocator.destroy(server);
    server.* = .{ .listener = -1, .state = .created };
    server.detached = try Detached.init("/containers/create?name=demo", "alpine");
    for ([_]@TypeOf(server.state){ .created, .exited, .running }) |state| {
        server.state = state;
        var sockets: [2]i32 = undefined;
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets));
        defer close(sockets[0]);
        defer close(sockets[1]);
        try server.handle(sockets[0], .{
            .method = "POST",
            .path = "/containers/demo/start?checkpoint=saved&checkpoint-dir=%2Fcustom",
            .body = "",
        });
        try t.expectEqual(state, server.state);
        try t.expect(!server.start_pending);
        try t.expect(server.preparation == null);
        var response: [512]u8 = undefined;
        const count = c.read(sockets[1], &response, response.len);
        try t.expect(count > 0);
        const received = response[0..@intCast(count)];
        try t.expect(std.mem.startsWith(u8, received, "HTTP/1.1 400"));
        try t.expect(std.mem.indexOf(u8, received, "checkpoint restoration is unsupported") != null);
    }
}

test "slot routing and container actions require a complete path component" {
    const t = std.testing;
    var slot = Server{ .listener = -1, .shutdown_fd = 0, .state = .created };
    const id: [64]u8 = @splat('a');
    slot.identity = id;
    slot.detached = try Detached.init("/containers/create?name=app", "alpine");
    for ([_][]const u8{ &id, id[0..12], "app" }) |key| {
        var buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/containers/{s}/start", .{key});
        try t.expect(slot.owns(path));
        try t.expectEqualStrings("/start", slot.containerAction(path).?);
        buf[path.len - "/start".len] = 'x';
        try t.expect(!slot.owns(path));
    }
}

fn unknownEndpoint(fd: i32) !void {
    try respond(fd, "404 Not Found", "{\"message\":\"unknown fixture or endpoint\"}");
}

// A failed pre-start attachment can leave its socket behind until the client
// closes it. Do not mistake a stdin half-close for a disconnected reader.
pub fn reapClosedPeer(fd: *i32) void {
    if (fd.* < 0) return;
    // Darwin poll(2) reports a hangup for a read-side EOF as well.
    // Request write readiness to distinguish a fully closed peer.
    var poll_fd = std.c.pollfd{ .fd = fd.*, .events = std.c.POLL.OUT };
    if (std.c.poll(@ptrCast(&poll_fd), 1, 0) != 1) return;
    if (poll_fd.revents & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL) == 0) return;
    close(fd.*);
    fd.* = -1;
}

fn canAttach(self: *Server) bool {
    if (self.detached.control >= protocol.Lifecycle.restart) return false;
    const mode = self.detached.attach.mode;
    const live_stream = self.pool != null and mode != .none and
        (mode.terminal() or !mode.input());
    if (self.state == .created or self.state == .exited or live_stream)
        reapClosedPeer(&self.attached);
    if (self.attached >= 0) return false;
    if (live_stream) {
        // A pending packet belongs to the previous subscriber. Retire it on
        // the guest's next retry without delivering its tail to the new peer.
        self.detached.attach.sent = self.detached.attach.pending.len;
    }
    return switch (self.state) {
        .created => true,
        .exited => self.root_saved,
        .running => self.scheduled or live_stream,
        else => false,
    };
}

fn attachClient(self: *Server, fd: i32, request: Request) !void {
    // Engine API v1.52 ContainerAttach. Policy containers can subscribe
    // to streams before start. Retries keep open stdin without an attach client.
    if (self.primary().streams) {
        // Darwin sys/socket.h (macOS 27.2 SDK). Absorb several
        // transfers while the peer drains a previous packet.
        const size: c_int = 4 * @import("transport/stream_wire.zig").capacity;
        for ([_]c_int{ c.SO_SNDBUF, c.SO_RCVBUF }) |option| {
            if (c.setsockopt(fd, c.SOL_SOCKET, option, &size, @sizeOf(c_int)) != 0)
                return error.SocketOptionFailed;
        }
    }
    if (self.pool != null) try self.detached.selectStreams(request.path);
    errdefer {
        self.detached.attach_stdin = false;
        self.detached.attach_stdout = false;
        self.detached.attach_stderr = false;
    }
    const live_input = self.state == .running and self.detached.attach_stdin;
    const mode = self.detached.attach.mode;
    if (live_input and !mode.terminal() and !mode.held()) return error.UnsupportedQuery;
    if (live_input and self.detached.restarting) return error.UnsupportedQuery;
    const upgrade = "HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Type: application/vnd.docker.";
    try send(fd, if (self.detached.tty) upgrade ++ "raw-stream\r\n\r\n" else upgrade ++ "multiplexed-stream\r\n\r\n");
    self.attached = fd;
    if (live_input and mode.held()) self.detached.attach.wake_input = true;
}

// Engine API v1.52 ContainerWait condition=next-exit is used before a
// container is started, including when restarting a stopped root.
fn registerWait(self: *Server, fd: i32, path: []const u8) !void {
    const query = if (std.mem.indexOfScalar(u8, path, '?')) |at| path[at + 1 ..] else "";
    const next_exit = std.mem.eql(u8, query, "condition=next-exit");
    const removal = std.mem.eql(u8, query, "condition=removed");
    if (!next_exit and !removal and query.len != 0 and !std.mem.eql(u8, query, "condition=not-running"))
        return respond(fd, "400 Bad Request", "{\"message\":\"invalid wait condition\"}");
    var buffer: [128]u8 = undefined;
    // Moby v28.5.1 container/state.go conditionAlreadyMet: a created
    // container already satisfies the default not-running condition.
    const not_running = query.len == 0 or std.mem.eql(u8, query, "condition=not-running");
    const created_ready = self.serving() and self.state == .created and not_running;
    if (created_ready or (self.detached.enabled and self.state == .exited and not_running)) {
        const body = try std.fmt.bufPrint(&buffer, "{{\"StatusCode\":{d}}}\n", .{self.exit_code});
        return respond(fd, "200 OK", body);
    }
    const slot = self.waitSlot(removal) orelse
        return respond(fd, "409 Conflict", "{\"message\":\"too many waiters\"}");
    try send(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
        "Connection: close\r\n\r\n");
    slot.* = fd;
}

// Engine v1.52 ContainerWait. Compose run registers before start and
// separate compose wait clients can follow the same process concurrently.
fn waitSlot(self: *Server, removal: bool) ?*i32 {
    if (!self.detached.enabled) {
        reapClosedPeer(&self.waiting);
        return if (self.waiting < 0) &self.waiting else null;
    }
    for (&self.detached.waiters) |*entry| {
        reapClosedPeer(&entry.fd);
        if (entry.fd >= 0) continue;
        entry.removal = removal;
        return &entry.fd;
    }
    return null;
}

fn reportExtraction(self: *Server, requested: bool, resume_root: bool) bool {
    return requested and !resume_root and self.pool != null and self.primary().guest_progress;
}

test "next-exit waiter on a stopped container observes the next code" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .exited, .exit_code = 17 };
    server.detached.enabled = true;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer close(pair[1]);
    defer close(server.detached.waiters[0].fd);
    try server.registerWait(pair[0], "/containers/demo/wait?condition=next-exit");
    try t.expectEqual(pair[0], server.detached.waiters[0].fd);
    server.exit_code = 23;
    try server.finishClients();
    try t.expectEqual(-1, server.detached.waiters[0].fd);
    var bytes: [256]u8 = undefined;
    var len: usize = 0;
    while (len < bytes.len) {
        const n = c.read(pair[1], bytes[len..].ptr, bytes.len - len);
        try t.expect(n >= 0);
        if (n == 0) break;
        len += @intCast(n);
    }
    try t.expect(std.mem.endsWith(u8, bytes[0..len], "{\"StatusCode\":23}\n"));
}

test "pre-start peer cleanup preserves a socket with stdin half-closed" {
    const t = std.testing;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer close(pair[0]);
    try t.expectEqual(0, c.shutdown(pair[1], c.SHUT_WR));
    reapClosedPeer(&pair[0]);
    try t.expect(pair[0] >= 0);
    close(pair[1]);
    reapClosedPeer(&pair[0]);
    try t.expectEqual(-1, pair[0]);
}

pub const Sharing = struct {
    context: *anyopaque,
    attach: *const fn (*anyopaque, usize, []const u8, bool, bool) anyerror!void,
    release: *const fn (*anyopaque, usize) void,
};

pub const managed_trees = mounts.trees;
pub const treeIndex = mounts.tagIndex;
pub const shared_paths = @import("container/shared_paths.zig");

fn startBinds(self: *Server) !void {
    const shares = self.primary().sharing orelse return;
    errdefer self.stopBinds();
    for (self.detached.mounts[0..self.detached.mount_count], 0..) |*item, i| {
        if (!item.live) continue;
        const key = @as(usize, self.index) * mounts.limit + i;
        try shares.attach(shares.context, key, item.source[0..item.source_len], item.file, item.read_only);
    }
}

fn stopBinds(self: *Server) void {
    const shares = self.primary().sharing orelse return;
    for (self.detached.mounts[0..self.detached.mount_count], 0..) |*item, i| {
        if (item.live) shares.release(shares.context, @as(usize, self.index) * mounts.limit + i);
    }
}

// Creation reserves the bridge until exit. A retained writable root does
// not retain the service DNS alias. Resume must acquire both again on
// the lifecycle worker before opening ports or acknowledging the start.
pub fn networkAdmission(self: *const Server, candidate: *const Detached, predecessor: ?*Server) !bool {
    const pool = self.pool.?;
    const shared = pool.bridge.shared() or pool.bridge.attachable;
    const owner = candidate.identity.networkOwner();
    var first = pool.bridge.length == 0;
    for (pool.all()) |slot| {
        if (slot == self or slot.state == .empty or slot.state == .exited) continue;
        const other = &slot.detached;
        if (!other.private) continue;
        if (slot != predecessor) {
            if (@import("network/LinkLocal.zig").overlaps(candidate.link_local, other.link_local)) return error.DuplicateIPAddress;
            if (@import("network/interfaces.zig").overlaps(&candidate.macs, &other.macs)) return error.DuplicateMacAddress;
            try @import("network/ipam.zig").checkPair(candidate.endpoints, other.endpoints, candidate.identity.membership & other.identity.membership);
        }
        first = false;
        if (shared) {
            if (slot == predecessor) continue;
            if (!std.ascii.eqlIgnoreCase(candidate.alias[0..candidate.alias_len], other.alias[0..other.alias_len])) continue;
            if (owner == null) return error.DuplicateDNSName;
        }
        if ((candidate.identity.joined or other.identity.joined) and
            candidate.identity.membership & other.identity.membership != 0 and
            std.ascii.eqlIgnoreCase(candidate.alias[0..candidate.alias_len], other.alias[0..other.alias_len])) return error.DuplicateDNSName;
        if (!compose.compatible(owner, other.identity.networkOwner())) return error.NetworkInUse;
    }
    return first;
}

fn resumePortConflict(self: *const Server) bool {
    if (self.bindings.len == 0) return false;
    for (self.pool.?.all()) |other| {
        if (other == self or other.state == .empty or other.state == .exited) continue;
        if (other.sharesEndpoint(self.detached.identity.get(), self.vip_port, self.bindings)) continue;
        if (self.bindings.conflicts(&other.bindings)) return true;
    }
    return false;
}

// Wick Compose snapshot v1 start_port_hints. Preferences belong to
// this attempt. Never change the stored HostConfig or trust a client to
// extend a range, move a fixed mapping or select a different protocol.
fn startBindings(self: *const Server, body: []const u8) !publish.Set {
    var bindings = self.bindings;
    if (body.len == 0) return bindings;
    if (body.len > 128 or self.pool == null or self.detached.identity.get() == null) return error.InvalidPortHint;
    const decoded = try std.json.parseFromSlice(struct { WickPortHints: publish.Hints }, std.heap.page_allocator, body, .{});
    defer decoded.deinit();
    try bindings.prefer(decoded.value.WickPortHints);
    return bindings;
}

fn startContainer(self: *Server, fd: i32, resume_root: bool, extract: bool, body_data: []const u8) !void {
    const requested = self.startBindings(body_data) catch
        return respond(fd, "400 Bad Request", "{\"message\":\"invalid start port preference\"}");
    if (self.detached.namespacePeer()) |peer| {
        const target = self.pool.?.all()[peer.index];
        if (target.state != .running or target.detached.restarting or !std.mem.eql(u8, &target.identity, &peer.id))
            return respond(fd, "409 Conflict", "{\"message\":\"namespace owner changed\"}");
    }
    if (self.detached.project and self.writeback != null and self.writeback.?.initial)
        return respond(fd, "409 Conflict", "{\"message\":\"sync workspace first\"}");
    // Pool services always use the acknowledged binary log path.
    // The attach socket is an optional subscriber, independent of wait.
    const supervised = self.staged and (self.pool != null or self.attached < 0);
    if (self.detached.project and !self.project.?.shared() and self.project.?.access.load(.acquire) != 0)
        return respond(fd, "409 Conflict", "{\"message\":\"project already mounted\"}");
    if (resume_root and self.detached.private) {
        self.detached.first_member = self.networkAdmission(&self.detached, null) catch
            return respond(fd, "409 Conflict", "{\"message\":\"network in use or alias taken\"}");
    }
    if (try self.awaitWorkspace(fd)) return;
    if (supervised and self.inputs != null) return error.RequiresListener;
    if (resume_root and self.resumePortConflict())
        return respond(fd, "409 Conflict", "{\"message\":\"port in use\"}");
    const start_network = Nat != void and self.online and !self.lose_exit and
        !self.hasPublisher();
    if (Nat != void and start_network) {
        self.bindings = self.nat.?.acquire(requested, if (self.pool != null) self.index else null, self.vip_port != 0) catch {
            if (resume_root)
                return respond(fd, "409 Conflict", "{\"message\":\"network start failed\"}");
            self.markExited(125);
            try self.finishClients();
            self.releaseSlot();
            const body = "{\"message\":\"network start failed\"}";
            return respond(fd, "500 Internal Server Error", body);
        };
    }
    errdefer if (Nat != void and start_network) {
        self.nat.?.release(self.bindings);
        self.bindings = self.requested_bindings;
    };
    try self.startBinds();
    errdefer self.stopBinds();
    if (self.reportExtraction(extract, resume_root)) {
        self.extraction = .{ .fd = fd, .pending = true };
    } else try respond(fd, "204 No Content", "");
    if (self.detached.project) {
        self.primary().project_users.update(self.project.?, self.detached.read_only, true);
    }
    if (resume_root) {
        self.detached.resetHealth();
        self.execution.last_started = 0;
        self.exit_code = 0;
    }
    if (self.primary().streams)
        self.detached.attach.mode = self.detached.streamMode(self.attached >= 0);
    self.detached.started_ns = c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
    self.start_pending = self.pool != null;
    self.detached.enabled = supervised;
    self.state = .running;
    if (self.pool) |pool| pool.events.lifecycle(self, .start);
}

// The lifecycle worker and the kill reader take turns owning accept.
// The embedding probe can supply preconnected Unix streams for sandbox tests.
pub const Inputs = struct {
    pub const inputs_max = 96;
    fds: [inputs_max]i32 = undefined,
    count: usize = 0,
    next: usize = 0,

    pub fn parse(self: *Inputs, list: []const u8) !void {
        var parts = std.mem.splitScalar(u8, list, ',');
        while (parts.next()) |part| {
            if (self.count == self.fds.len) return error.TooManyClients;
            const fd = try std.fmt.parseInt(i32, part, 10);
            if (fd < 3 or std.mem.indexOfScalar(i32, self.fds[0..self.count], fd) != null)
                return error.InvalidClient;
            var kind: c_int = 0;
            var size: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_TYPE, &kind, &size) != 0 or
                kind != c.SOCK_STREAM) return error.InvalidClient;
            var addr = std.mem.zeroes(c.struct_sockaddr_un);
            size = @sizeOf(@TypeOf(addr));
            if (c.getpeername(fd, @ptrCast(&addr), &size) != 0 or addr.sun_family != c.AF_UNIX)
                return error.InvalidClient;
            self.fds[self.count] = fd;
            self.count += 1;
        }
    }

    pub fn deinit(self: *Inputs) void {
        for (self.fds[self.next..self.count]) |fd| close(fd);
    }
};

fn connection(self: *Server) !i32 {
    if (!self.replay and self.inputs == null) {
        const timeout_ms: i32 = if (self.serving()) -1 else 15000;
        try waitFor(self.listener, self.cancel, self.shutdown_fd, timeout_ms);
    }
    return self.acceptReady();
}

pub fn acceptReady(self: *Server) !i32 {
    const fd = if (self.inputs) |inputs| take: {
        if (inputs.next == inputs.count) return error.NoClient;
        const fd = inputs.fds[inputs.next];
        inputs.next += 1;
        break :take fd;
    } else if (self.replay) try self.nextRequest() else c.accept(self.listener, null, null);
    if (fd < 0) {
        if (std.c._errno().* == c.EAGAIN) return error.WouldBlock;
        return error.AcceptFailed;
    }
    errdefer close(fd);
    var flag: c_int = 1;
    if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_NOSIGPIPE, &flag, @sizeOf(c_int)) != 0)
        return error.SocketOptionFailed;
    try nonblocking(fd);
    return fd;
}

pub fn nonblocking(fd: i32) !void {
    // Darwin sys/fcntl.h (macOS 27.2 SDK). Keep partial stream writes
    // interruptible even when the peer has stopped reading.
    const flags = c.fcntl(fd, c.F_GETFL);
    if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0)
        return error.SocketOptionFailed;
}

pub fn acceptRequest(self: *Server) !void {
    const fd = self.connection() catch |err| {
        if (err != error.Shutdown) return err;
        self.stopping = true;
        return;
    };
    defer self.releaseClient(fd);
    var buffer: [32768]u8 = undefined;
    const request = Request.readUntil(fd, self.cancel, self.shutdown_fd, &buffer) catch |err| {
        if (err == error.Shutdown) self.stopping = true;
        if (err == error.Cancelled or self.replay) return err;
        return;
    };
    try self.dispatch(fd, request);
}

pub fn releaseClient(self: *Server, fd: i32) void {
    if (self.retains(fd)) return;
    if (self.archive_socket) |socket| if (socket.fd == fd) return;
    if (self.pool) |pool| {
        if (pool.events.retains(fd)) return;
        if (pool.target) |record| if (record.retains(fd)) return;
    }
    close(fd);
}

pub fn dispatch(self: *Server, fd: i32, request: Request) !void {
    self.handle(fd, request) catch |failure| {
        if (failure == error.ClientDisconnected and !self.replay) return;
        std.log.warn("request rejected: {s}", .{@errorName(failure)});
        var buffer: [256]u8 = undefined;
        const body = std.fmt.bufPrint(&buffer, "{{\"message\":\"request rejected: {s}\"}}", .{@errorName(failure)}) catch "{\"message\":\"invalid request\"}";
        respond(fd, "400 Bad Request", body) catch |err| {
            if (self.replay) return err;
        };
    };
}

fn sendStream(fd: i32, header: []const u8, data: []const u8) !void {
    try send(fd, header);
    try send(fd, data);
    try send(fd, "\n");
}

pub fn limit(self: *const Server) u8 {
    if (self.persistent) return '0' + protocol.runs_max;
    if (!self.cache) return '2';
    return if (self.restarted) '4' else '3';
}

pub fn clearStage(self: *Server) void {
    if (self.startup) |packet| packet.destroy();
    self.startup = null;
    if (self.inline_stage) {
        self.inline_stage = false;
        self.staged = false;
        return;
    }
    if (!self.staged) return;
    const io = self.image_store.?.io;
    const dir = self.image_stage.?;
    dir.deleteFile(io, @import("container/launch.zig").paths[self.index]) catch |err| {
        std.log.warn("image staging cleanup failed: {s}", .{@errorName(err)});
        return;
    };
    self.staged = false;
}

// Only the foreground owner calls this, after joining the session worker
// and destroying the VM. Never retry a command with an unknown outcome.
pub fn guestLost(self: *Server) !void {
    std.debug.assert(self.cancel == -1);
    if (!self.staged or self.state != .running) return error.GuestDisconnected;
    self.markExited(125);
    try self.finishClients();
    if (self.staged) return error.StagingBusy;
    if (!self.automatic or self.atLimit() or self.stopping) return error.GuestDisconnected;
    self.releaseSlot();
    self.lose_exit = false;
    self.replacement = true;
}

fn command(self: *const Server) protocol.Mode {
    if (self.staged and self.lose_exit) return .LOS;
    if (self.staged and self.online) return if (self.detached.enabled) .PUB else .NAT;
    if (self.staged and self.detached.enabled) return .DET;
    if (self.staged) return .IMG;
    if (self.plan == .empty) return .RUN;
    if (self.fail_start and self.number == '1') return if (self.cache) .ERR else .BAD;
    if (self.plan == .source) return .SRC;
    if (self.connected and self.windowed) return .WIN;
    if (self.connected and self.http) return if (self.loopback) .TCP else .GET;
    if (self.connected) return if (self.loopback) .LOC else .NET;
    if (self.restarted and self.number == '3') return .FUL;
    if (self.restarted and self.number == '2' and self.edit) return .EDT;
    return .BLD;
}

fn refreshReply(self: *Server, data: []const u8) !void {
    if (self.refresh != .sent or data.len != 1) return error.BadGuestFrame;
    switch (data[0]) {
        '+' => self.refresh_failures = 0,
        '!' => {
            self.refresh_failures +|= 1;
            if (self.refresh_failures <= 2) {
                self.workspace.?.hint(null);
            } else std.log.warn("workspace refresh failed", .{});
        },
        else => return error.BadGuestFrame,
    }
    if (self.workspace) |ws| ws.trace("ack");
    self.refresh = .idle;
}

fn controlReply(self: *Server, data: []const u8) !void {
    const d = &self.detached;
    if (d.control_fd < 0 or d.pending_control) return error.BadGuestFrame;
    if (std.mem.cutPrefix(u8, data, "-")) |status| return self.manualExit(status);
    if (data.len != 1 or (data[0] != '+' and data[0] != '!')) return error.BadGuestFrame;
    if (self.pool != null and d.control >= protocol.Lifecycle.restart and data[0] == '+' and
        (!d.manual_handoff or (self.primary().host_pid != null and d.guest_pid == 0))) return error.BadGuestFrame;
    const started = d.manual_handoff and data[0] == '+';
    d.completeControl(data[0] == '+');
    if (started) {
        self.exit_code = 0;
        self.pool.?.events.lifecycle(self, .start);
        self.pool.?.events.lifecycle(self, .restart);
    }
}

// Pool v1 l -CODE is an intermediate reply, not the HTTP restart result.
// A manual restart ends waiters for the old child but retains the slot.
fn manualExit(self: *Server, status: []const u8) !void {
    const d = &self.detached;
    const pool = self.pool orelse return error.BadGuestFrame;
    if (d.control < protocol.Lifecycle.restart or d.restarting or status.len == 0 or status.len > 3) return error.BadGuestFrame;
    for (status) |digit| if (!std.ascii.isDigit(digit)) return error.BadGuestFrame;
    self.exit_code = std.fmt.parseInt(u8, status, 10) catch return error.BadGuestFrame;
    d.guest_pid = 0;
    d.manual_handoff = true;
    d.restarting = true;
    try self.retireStreams();
    self.finishDetachedWaiters(false);
    if (self.waiting >= 0) try self.finishWait(&self.waiting);
    pool.events.lifecycle(self, .die);
}

pub fn exchange(context: *anyopaque, line: []const u8, output: []u8) !usize {
    const self: *Server = @ptrCast(@alignCast(context));
    if (std.mem.eql(u8, line, "1 HELLO")) {
        if (self.state != .empty) return error.UnexpectedGuestHello;
        if (self.number != '0' and !self.replacement) return error.UnexpectedGuestHello;
        self.replacement = false;
        if (self.volumes) self.volume_store.begin();
    } else if (self.volumes and std.mem.startsWith(u8, line, "1 V ")) {
        try self.volume_store.reply(self, line[4..]);
    } else {
        if (!std.mem.startsWith(u8, line, "1 ")) return error.BadGuestFrame;
        if (line.len < 7 or self.state != .running or line[4] != self.number)
            return error.BadGuestFrame;
        const data = line[6..];
        switch (line[2]) {
            'l' => {
                try self.controlReply(data);
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            'P', 'n' => {
                if (self.pool == null) return error.BadGuestFrame;
                if (line[2] == 'n') try self.listeners(data) else try self.policyChange(data);
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            'g' => {
                try self.extraction.frame(data);
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            'i' => {
                if (self.pool == null or self.primary().host_pid == null) return error.BadGuestFrame;
                try self.detached.pidFrame(data);
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            'h' => {
                const old = self.detached.health_state.Status;
                try self.detached.healthFrame(data);
                if (self.pool) |pool| {
                    if (old != self.detached.health_state.Status) pool.events.health(self);
                }
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            's' => {
                try self.detached.stats.frame(self, data);
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            'r' => {
                try self.refreshReply(data);
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            'o', 'e', 'x' => {
                try self.execution.frame(self, line[2], data);
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            'O', 'E' => {
                if (self.detached.enabled) {
                    var buf: [protocol.log_chunk]u8 = undefined;
                    const payload = try self.detached.append(line[2], data, &buf);
                    if (self.attached >= 0) self.detached.forward(self, line[2], payload);
                    if (self.workspace) |ws| ws.trace("output");
                    output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                    return 6;
                }
                self.stream(line[2] == 'O', data);
                return 0;
            },
            'X' => {
                const retained = std.mem.endsWith(u8, data, "R");
                if (retained and (self.pool == null or !self.staged or self.automatic or
                    self.detached.namespacePeer() != null)) return error.BadGuestFrame;
                self.exit_code = try self.detached.exitStatus(data[0 .. data.len - @intFromBool(retained)], self.pool != null);
                self.root_saved = retained;
            },
            else => return error.BadGuestFrame,
        }
        self.primary().volume_store.containerExited(self);
        try self.finish(self.exit_code);
        if (self.replay) try self.verify();
        if (self.automatic or self.detached.remove_on_exit) {
            self.detached.logs.clear();
            self.releaseSlot();
        }
        if (self.pool != null) {
            output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
            return 6;
        }
    }
    while (self.state != .running) {
        if (self.volume_store.op != .idle) return self.volume_store.command(output);
        // A rejected bind can also retire the final ID without a guest exit.
        if (self.stopping or (self.state == .empty and self.atLimit())) {
            if (self.stopping and self.execution.awaiting_inspect) self.drainExec();
            @memcpy(output[0..7], "1 STOP\n");
            return 7;
        }
        try self.acceptRequest();
    }
    if (self.replay) {
        const expected: mounts.Plan = if (self.number == self.limit() or self.source == null)
            .empty
        else if (self.cache) .build else .source;
        if (self.plan != expected) return error.UnexpectedMount;
    }
    var request = protocol.Request{ .mode = self.command(), .id = self.number };
    if (request.mode.image()) {
        const now = std.Io.Clock.real.now(self.image_store.?.io);
        request.unix_ns = std.math.cast(u63, now.nanoseconds) orelse return error.InvalidHostTime;
    }
    return request.encode(output);
}

// Docker reads the exit code with a separate GET after stream EOF.
// During shutdown admit only final inspections, with a fixed total wait
// even if an unrelated client leaves a partial request on the socket.
pub fn drainExec(self: *Server) void {
    const io = self.image_store.?.io;
    const start = std.Io.Clock.awake.now(io);
    for (0..2 * slots.max) |_| {
        if (!self.awaitingInspect()) return;
        waitFor(self.listener, self.cancel, -1, remaining(io, start)) catch return;
        const fd = self.acceptReady() catch return;
        defer close(fd);
        var buffer: [4096]u8 = undefined;
        var count: usize = 0;
        while (count < buffer.len) {
            waitFor(fd, self.cancel, -1, remaining(io, start)) catch return;
            const n = c.read(fd, buffer[count..].ptr, buffer.len - count);
            if (n <= 0) break;
            count += @intCast(n);
            const req = (Request.parse(&buffer, count) catch break) orelse continue;
            if (std.mem.eql(u8, req.method, "GET") and std.mem.startsWith(u8, req.path, "/exec/")) {
                const target = self.otherOwner(req.path) orelse self;
                target.execution.handle(target, fd, req, req.path) catch break;
            } else respond(fd, "503 Service Unavailable", "{}") catch break;
            break;
        }
    }
}

fn remaining(io: std.Io, start: std.Io.Timestamp) i32 {
    const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    return @intCast(@max(0, 1000 - elapsed));
}

const Arrival = struct {
    fd: i32,
    request: []const u8,
    result: anyerror!void = undefined,

    fn write(self: *Arrival) void {
        var none: [0]std.c.pollfd = .{};
        _ = std.c.poll(&none, 0, 25);
        self.result = send(self.fd, self.request);
    }
};

fn nextRequest(self: *Server) !i32 {
    const steps = [_][]const u8{ "create", "attach", "wait", "start" };
    if (self.step >= steps.len) return error.UnexpectedRequest;
    var pair: [2]i32 = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) != 0) return error.SocketPairFailed;
    errdefer close(pair[0]);
    self.peers[self.step] = pair[1];
    var path_buffer: [128]u8 = undefined;
    const path = if (self.step == 0) "create" else try std.fmt.bufPrint(
        &path_buffer,
        "{d:0>64}/{s}",
        .{ self.job_id orelse (self.number - '0'), steps[self.step] },
    );
    // Replay a mounted run followed by an isolated run in the same VM.
    const selected = [_]mounts.Mount{
        .{ .Type = "bind", .Source = self.source orelse "", .Target = "/src", .ReadOnly = true },
        mounts.volume,
    };
    const count: usize = if (self.number + 1 == self.limit() or self.source == null)
        0
    else if (self.cache) 2 else 1;
    var storage: [7168]u8 = undefined;
    var body = std.Io.Writer.fixed(&storage);
    if (self.step == 0) try std.json.Stringify.value(.{
        .Image = "wick-fixture:latest",
        .HostConfig = .{
            .NetworkMode = if (self.network and (self.number == '0' or (self.persistent and (self.number == '3' or self.number == '6')))) "wick-local" else "none",
            .AutoRemove = true,
            .Mounts = selected[0..count],
        },
    }, .{}, &body);
    var buffer: [8192]u8 = undefined;
    const payload = body.buffered();
    const request = try std.fmt.bufPrint(
        &buffer,
        "POST /v1.52/containers/{s} HTTP/1.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ path, payload.len, payload },
    );
    if (self.persistent and self.step == 0) {
        // Borrow the request and both endpoints only until the sender joins.
        // No client bytes are queued when the server begins waiting.
        var client = Arrival{ .fd = pair[1], .request = request };
        const thread = try std.Thread.spawn(.{}, Arrival.write, .{&client});
        const readable = waitReadable(pair[0], self.cancel);
        thread.join();
        try client.result;
        try readable;
    } else try send(pair[1], request);
    self.step += 1;
    return pair[0];
}

fn expectedOutput(self: *const Server) []const u8 {
    if (!self.cache or self.number == self.limit()) return "wick stdout\n";
    if (!self.restarted and (self.number == '1' or (self.fail_start and self.number == '2'))) return "cache cold\n";
    if (self.restarted and self.number == '3') return "cache full\n";
    if (self.restarted and self.number == '2' and self.edit) return "cache changed\n";
    return "cache hit\n";
}

pub fn verify(self: *Server) !void {
    const failed = self.fail_start and self.number == '1';
    const text = self.expectedOutput();
    var streams: [64]u8 = @splat(0);
    streams[0] = 1;
    streams[7] = @intCast(text.len);
    @memcpy(streams[8..][0..text.len], text);
    const err = "\x02\x00\x00\x00\x00\x00\x00\x0cwick stderr\n";
    @memcpy(streams[8 + text.len ..][0..err.len], err);
    const length = if (failed) 0 else 8 + text.len + err.len;
    const exit = if (failed) "{\"StatusCode\":36}\n" else "{\"StatusCode\":7}\n";
    try self.verifyClient(streams[0..length], exit);
}

pub fn verifyClient(self: *Server, expected: []const u8, exit: []const u8) !void {
    try self.verifyResponses(expected, exit);
}

pub fn verifyRemaining(self: *Server, exit: []const u8) !void {
    try self.verifyResponses(null, exit);
}

fn verifyResponses(self: *Server, expected: ?[]const u8, exit: []const u8) !void {
    const statuses = [_][]const u8{ "201", "101", "200", "204" };
    for (&self.peers, statuses, 0..) |*peer, status, index| {
        if (index == 1 and expected == null) continue;
        var buffer: [1024]u8 = undefined;
        var used: usize = 0;
        while (used < buffer.len) {
            const count = c.read(peer.*, buffer[used..].ptr, buffer.len - used);
            if (count < 0) return error.ReadFailed;
            if (count == 0) break;
            used += @intCast(count);
        }
        close(peer.*);
        peer.* = -1;
        if (used < 12 or !std.mem.eql(u8, buffer[9..12], status)) return error.BadHttpStatus;
        const end = std.mem.indexOf(u8, buffer[0..used], "\r\n\r\n") orelse return error.NoBody;
        const data = buffer[end + 4 .. used];
        if (index == 1 and !std.mem.eql(u8, data, expected.?)) return error.InvalidStreams;
        if (index == 2 and !std.mem.eql(u8, data, exit)) return error.InvalidExitCode;
    }
    self.step = 0;
    std.log.info("verified Wick streams and exit code {d} for run {c}", .{ self.exit_code, self.number });
}

test "disconnected attach and wait peers release a mounted auto-remove run" {
    var server = Server{
        .listener = -1,
        .number = '2',
        .state = .running,
        .plan = .build,
        .automatic = true,
    };
    defer close(server.attached);
    defer close(server.waiting);
    for ([_]*i32{ &server.attached, &server.waiting }) |target| {
        var pair: [2]i32 = undefined;
        try std.testing.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        target.* = pair[0];
        defer close(pair[1]);
        var flag: c_int = 1;
        try std.testing.expectEqual(0, c.setsockopt(target.*, c.SOL_SOCKET, c.SO_NOSIGPIPE, &flag, @sizeOf(c_int)));
    }
    var output: [32]u8 = undefined;
    try std.testing.expectEqual(0, try exchange(&server, "1 O 2 data", &output));
    try std.testing.expectEqual(-1, server.attached);
    const size = try exchange(&server, "1 X 2 7", &output);
    try std.testing.expectEqualStrings("1 STOP\n", output[0..size]);
    try std.testing.expectEqual(-1, server.waiting);
    try std.testing.expect(server.state == .empty and server.plan == .empty);
}

test "rejected create leaves the next mount decision untouched" {
    var server = Server{ .listener = -1, .source = "/allowed" };
    var pair: [2]i32 = undefined;
    try std.testing.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer close(pair[0]);
    defer close(pair[1]);
    const request = Request{
        .method = "POST",
        .path = "/containers/create",
        .body =
        \\{"Image":"wick-fixture:latest","HostConfig":{"NetworkMode":"none","Binds":["/other:/src:ro"]}}
        ,
    };
    try std.testing.expectError(error.UnsupportedMount, server.handle(pair[0], request));
    try std.testing.expect(server.state == .empty and server.number == '0' and server.plan == .empty);
    var valid = request;
    valid.body =
        \\{"Image":"wick-fixture:latest","HostConfig":{"NetworkMode":"none","Binds":["/allowed:/src:ro"]}}
    ;
    try server.handle(pair[0], valid);
    try std.testing.expect(server.state == .created and server.plan == .source);
}

test "local networking requires explicit authorization and the build fixture" {
    _ = echo;
    var server = Server{ .listener = -1 };
    const request = Request{
        .method = "POST",
        .path = "/containers/create",
        .body =
        \\{"Image":"wick-fixture:latest","HostConfig":{"NetworkMode":"wick-local"}}
        ,
    };
    try std.testing.expectError(error.UnsupportedNetwork, server.handle(-1, request));
    server.network = true;
    try std.testing.expectError(error.UnsupportedNetwork, server.handle(-1, request));
    try std.testing.expect(server.state == .empty and server.number == '0');
}

test "session rejects pipelined frames and cancels a waiting worker" {
    const Wake = struct {
        fn notify(_: *anyopaque) void {}
    };
    var pair: [2]i32 = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) == 0);
    defer close(pair[0]);
    defer close(pair[1]);
    var server = Server{ .listener = pair[0] };
    var session = Session{
        .io = std.testing.io,
        .server = &server,
        .context = &server,
        .wake = Wake.notify,
    };
    try session.start();
    {
        defer session.stop();
        try std.testing.expectEqual(0, try Session.exchange(&session, "1 HELLO", &.{}));
        try std.testing.expectError(error.ControlBusy, Session.exchange(&session, "1 HELLO", &.{}));
        try std.testing.expect(try session.poll() == null);
        // Wait until the worker has taken the batch before cancelling.
        for (0..1000) |_| {
            if (!session.submit.isSet()) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.WorkerDidNotStart;
    }
    try std.testing.expectEqual(-1, server.cancel);
}

test "cancellation takes priority over a partial HTTP request" {
    var pair: [2]i32 = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) == 0);
    defer close(pair[0]);
    defer close(pair[1]);
    var cancel: [2]i32 = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &cancel) == 0);
    defer close(cancel[0]);
    close(cancel[1]);
    try send(pair[1], "POST /");
    var buf: [32]u8 = undefined;
    try std.testing.expectError(error.Cancelled, Request.read(pair[0], cancel[0], &buf));
}

pub fn stream(self: *Server, stdout: bool, data: []const u8) void {
    if (self.attached >= 0) {
        var header: [8]u8 = @splat(0);
        header[0] = if (stdout) 1 else 2;
        std.mem.writeInt(u32, header[4..8], @intCast(data.len + 1), .big);
        sendStream(self.attached, &header, data) catch {
            close(self.attached);
            self.attached = -1;
        };
    }
}

pub fn finish(self: *Server, code: u8) !void {
    self.markExited(code);
    if (self.detached.enabled) {
        return self.finishClients();
    }
    while (self.waiting < 0) {
        if (self.stopping) return;
        try self.acceptRequest();
    }
    try self.replyWait();
}

fn finishClients(self: *Server) !void {
    self.detached.completeStop();
    if (self.waiting >= 0) try self.replyWait();
    self.finishDetachedWaiters(false);
}

fn finishDetachedWaiters(self: *Server, removing: bool) void {
    for (&self.detached.waiters) |*entry| {
        if (entry.fd < 0 or (entry.removal and !removing)) continue;
        self.finishWait(&entry.fd) catch {
            close(entry.fd);
            entry.fd = -1;
        };
    }
}

fn listeners(self: *Server, data: []const u8) !void {
    if (Nat == void or !self.online or !self.detached.host_network or data.len == 0 or data[0] != '.') return error.BadGuestFrame;
    const desired = try @import("network/host_ports.zig").decode(data[1..]);
    var budget: usize = publish.per_pool;
    for (self.pool.?.all()) |other| {
        if (other != self and other.state == .running) budget -|= other.bindings.len;
    }
    try self.nat.?.reconcile(&self.bindings, desired, budget);
}

fn policyChange(self: *Server, data: []const u8) !void {
    try self.detached.policyFrame(self, data);
    self.extraction.finish();
    if (self.detached.restarting) try self.retireStreams();
    self.pool.?.events.policy(self);
}

fn retireStreams(self: *Server) !void {
    self.control_proxy.clear();
    if (self.detached.host_network) try self.listeners(".");
    // Compose 5.8.1 follows ContainerLogs from the next start event.
    // End the previous subscription before publishing die.
    const next_mode = self.detached.attach.mode.afterRetry();
    self.endOutput();
    self.detached.logs.retry();
    self.detached.attach.mode = next_mode;
}

fn endOutput(self: *Server) void {
    const attach = &self.detached.attach;
    if (attach.total >= 16 * 1024 * 1024)
        std.log.info("attach bytes={d} requests={d} retries={d}", .{ attach.total, attach.requests, attach.retries });
    self.detached.attach.clear();
    self.detached.attach = .{};
    self.detached.attach_stdin = false;
    self.detached.attach_stdout = false;
    self.detached.attach_stderr = false;
    close(self.attached);
    self.attached = -1;
}

pub fn markExited(self: *Server, code: u8) void {
    self.control_proxy.clear();
    if (self.warming and code != 0 and self.extraction.fd >= 0) {
        respond(self.extraction.fd, "500 Internal Server Error", "{}") catch {};
        close(self.extraction.fd);
        self.extraction.fd = -1;
    }
    self.extraction.finish();
    self.endOutput();
    self.detached.logs.finish();
    const already_died = self.detached.manual_handoff;
    self.detached.completeControl(false);
    self.detached.manual_handoff = false;
    self.detached.paused = false;
    self.detached.guest_pid = 0;
    self.detached.restarting = false;
    self.detached.stats.cancel();
    self.detached.endHealth(.{ .reason = .stopped });
    self.refresh = .idle;
    self.refresh_failures = 0;
    if (self.state == .running and self.detached.project) {
        self.stopBinds();
        self.primary().project_users.update(self.project.?, self.detached.read_only, false);
    }
    self.execution.finish(self, 125);
    if (Nat != void and self.online and !self.lose_exit and self.state == .running and !self.hasPublisher()) {
        if (self.nat) |nat| nat.release(self.bindings);
        self.bindings = self.requested_bindings;
    }
    if (!self.root_saved) self.clearStage();
    self.exit_code = code;
    self.plan = .empty;
    self.connected = false;
    const running = self.state == .running;
    self.state = .exited;
    if (running and !self.warming and !already_died) {
        if (self.pool) |pool| pool.events.lifecycle(self, .die);
    }
}

pub fn replyWait(self: *Server) !void {
    std.debug.assert(self.waiting >= 0 and self.state == .exited);
    try self.finishWait(&self.waiting);
}

fn finishWait(self: *Server, fd: *i32) !void {
    var buffer: [64]u8 = undefined;
    const body = try std.fmt.bufPrint(&buffer, "{{\"StatusCode\":{d}}}\n", .{self.exit_code});
    send(fd.*, body) catch |err| if (self.replay) return err;
    close(fd.*);
    fd.* = -1;
}

pub fn beginJob(self: *Server) !void {
    for (0..12) |_| {
        try self.acceptRequest();
        if (self.state == .running) break;
    }
    if (self.attached < 0 or self.waiting < 0) return error.MissingClient;
    if (self.state != .running or !self.automatic) return error.BadLifecycle;
    const expected: mounts.Plan = if (self.cache) .build else .source;
    if (self.plan != expected) return error.BadMount;
}

test "a stalled attach reader drops only its own stream" {
    var slow = Server{ .listener = -1, .replay = true, .source = "/fixture", .job_id = 42 };
    defer slow.deinit();
    var fast = Server{ .listener = -1, .replay = true, .source = "/fixture", .job_id = 43 };
    defer fast.deinit();
    try slow.beginJob();
    try fast.beginJob();
    const bytes: [4096]u8 = @splat('x');
    for (0..1024) |_| {
        slow.stream(true, &bytes);
        if (slow.attached == -1) break;
    } else return error.MissingBackpressure;
    try std.testing.expect(slow.waiting >= 0);
    fast.stream(true, "wick stdout");
    fast.stream(false, "wick stderr");
    try fast.finish(7);
    try fast.verify();
    try slow.finish(137);
    try std.testing.expectEqual(-1, slow.waiting);
}

// Docker Engine API v1.52 POST /containers/{id}/kill. This fixture
// supports only SIGKILL and full IDs. A reply is owed only after wait4.
pub fn killTarget(request: Request) !u32 {
    if (!std.mem.eql(u8, request.method, "POST") or request.body.len != 0)
        return error.BadRequest;
    const prefix = "/containers/";
    if (!std.mem.startsWith(u8, request.path, prefix)) return error.BadRequest;
    const rest = request.path[prefix.len..];
    if (rest.len < 64) return error.BadRequest;
    const action = rest[64..];
    const allowed = [_][]const u8{
        "/kill", "/kill?signal=KILL", "/kill?signal=SIGKILL", "/kill?signal=9",
    };
    for (allowed) |value| {
        if (std.mem.eql(u8, value, action)) break;
    } else return error.BadRequest;
    for (rest[0..64]) |digit| if (!std.ascii.isDigit(digit)) return error.BadRequest;
    return std.fmt.parseInt(u32, rest[0..64], 10);
}

pub const Kill = struct {
    fd: i32,
    arrived: std.Io.Timestamp,
};

pub fn awaitKill(self: *Server, io: std.Io, target: u32, peer: u32) !Kill {
    for (0..8) |_| {
        const fd = try self.connection();
        var transfer = false;
        defer if (!transfer) close(fd);
        try waitReadable(fd, self.cancel);
        const arrived = std.Io.Clock.awake.now(io);
        var buffer: [4096]u8 = undefined;
        const request = Request.read(fd, self.cancel, &buffer) catch |err| {
            if (err == error.Cancelled) return err;
            continue;
        };
        const id = killTarget(request) catch {
            respond(fd, "400 Bad Request", "{\"message\":\"invalid kill\"}") catch {};
            continue;
        };
        if (id != target) {
            const status = if (id == peer) "409 Conflict" else "404 Not Found";
            respond(fd, status, "{\"message\":\"no cancellable job\"}") catch {};
            continue;
        }
        transfer = true;
        return .{ .fd = fd, .arrived = arrived };
    }
    return error.KillRequestLimit;
}

pub fn acknowledgeKill(fd: i32) void {
    defer close(fd);
    respond(fd, "204 No Content", "") catch |err| {
        std.log.info("kill client disconnected after acceptance: {s}", .{@errorName(err)});
    };
}

pub fn waitWritable(self: *const Server) !void {
    var fds = [_]std.c.pollfd{
        .{ .fd = self.attached, .events = std.c.POLL.OUT },
        .{ .fd = self.cancel, .events = std.c.POLL.IN },
    };
    if (std.c.poll(&fds, fds.len, 1000) <= 0) return error.ClientTimeout;
    if (fds[1].revents != 0) return error.Cancelled;
}

const zero_digits = "000000000000000000000000000000000000000000000000000000000000000";

test "kill requires an exact generation and a supported signal" {
    const prefix = "/containers/" ++ zero_digits ++ "4/kill";
    var req = Request{ .method = "POST", .body = "", .path = prefix };
    for ([_][]const u8{ prefix, prefix ++ "?signal=9", prefix ++ "?signal=SIGKILL" }) |path| {
        req.path = path;
        try std.testing.expectEqual(4, try killTarget(req));
    }
    for ([_][]const u8{
        "/containers/4/kill",
        prefix ++ "?signal=TERM",
        prefix ++ "?signal=9&signal=9",
        prefix ++ "/",
    }) |path| {
        req.path = path;
        try std.testing.expectError(error.BadRequest, killTarget(req));
    }
    req.path = prefix;
    req.method = "GET";
    try std.testing.expectError(error.BadRequest, killTarget(req));
    req.method = "POST";
    req.body = "x";
    try std.testing.expectError(error.BadRequest, killTarget(req));
}

test "ambiguous HTTP framing cannot issue a kill" {
    const line = "POST /containers/" ++ zero_digits ++ "1/kill HTTP/1.1\r\n";
    for ([_][]const u8{
        "Content-Length: 0\r\nContent-Length: 0\r\n\r\n",
        "Transfer-Encoding: chunked\r\n\r\n",
        "Content-Length: 0\r\n\r\nPOST /",
    }) |suffix| {
        var pair: [2]i32 = undefined;
        try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) == 0);
        defer close(pair[0]);
        defer close(pair[1]);
        var buf: [512]u8 = undefined;
        try send(pair[1], try std.fmt.bufPrint(&buf, line ++ "{s}", .{suffix}));
        try std.testing.expectError(error.BadRequest, Request.read(pair[0], -1, &buf));
    }
}

test "edit fixture requires the read-only export and exclusive build volume" {
    var server = Server{ .listener = -1, .source = "/allowed", .cache = true, .allow_commands = true };
    var pair: [2]i32 = undefined;
    try std.testing.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer close(pair[0]);
    defer close(pair[1]);
    const prefix =
        \\{"Image":"wick-fixture:latest","Cmd":["edits"],"HostConfig":{"NetworkMode":"none","Mounts":[
        \\{"Type":"bind","Source":"/allowed","Target":"/src","ReadOnly":true}
    ;
    var request = Request{ .method = "POST", .path = "/containers/create", .body = prefix ++ "]}}" };
    try std.testing.expectError(error.BadMount, server.handle(pair[0], request));
    try std.testing.expect(server.state == .empty);
    request.body = prefix ++
        \\,{"Type":"volume","Source":"wick-build","Target":"/cache"}]}}
    ;
    try server.handle(pair[0], request);
    try std.testing.expect(server.fixture == .edits and server.plan == .build);
}

test "create replies with a block IO warning only for a discarded weight" {
    const t = std.testing;
    for ([_]u16{ 0, 9, 500, 1001, 65535 }) |weight| {
        var server = Server{ .listener = -1 };
        var pair: [2]i32 = undefined;
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer close(pair[0]);
        defer close(pair[1]);
        var body: [160]u8 = undefined;
        const request_body = try std.fmt.bufPrint(
            &body,
            "{{\"Image\":\"wick-fixture:latest\",\"HostConfig\":{{\"NetworkMode\":\"none\"," ++
                "\"BlkioWeight\":{d}}}}}",
            .{weight},
        );
        try server.handle(pair[0], .{
            .method = "POST",
            .path = "/containers/create",
            .body = request_body,
        });
        var received: [512]u8 = undefined;
        const count = c.recv(pair[1], &received, received.len, c.MSG_DONTWAIT);
        try t.expect(count > 0);
        const reply = received[0..@intCast(count)];
        try t.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 201"));
        try t.expect(server.state == .created);
        try t.expectEqual(weight != 0, server.detached.blkio_weight_discarded);
        try t.expectEqual(weight != 0, std.mem.find(u8, reply, "Weight discarded.") != null);
    }
}

test "Docker CLI create accepts empty Volumes and keeps rejected requests stateless" {
    var server = Server{ .listener = -1 };
    const cases = .{
        .{ "alpine:latest", "{}", "404 Not Found" },
        .{ "wick-fixture:latest", "{\"/data\":{}}", "400 Bad Request" },
        .{ "wick-fixture:latest", "[]", "400 Bad Request" },
        .{ "wick-fixture:latest", "{}", "201 Created" },
    };
    inline for (cases, 0..) |case, index| {
        try std.testing.expect(server.state == .empty and server.number == '0');
        var pair: [2]i32 = undefined;
        try std.testing.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer close(pair[0]);
        defer close(pair[1]);
        try server.handle(pair[0], .{
            .method = "POST",
            .path = "/containers/create",
            .body = "{\"Image\":\"" ++ case[0] ++ "\",\"Volumes\":" ++ case[1] ++
                ",\"HostConfig\":{\"NetworkMode\":\"none\",\"AutoRemove\":true}}",
        });
        const prefix = "HTTP/1.1 " ++ case[2] ++ "\r\n";
        var received: [prefix.len]u8 = undefined;
        const count = c.recv(pair[1], &received, prefix.len, c.MSG_DONTWAIT);
        try std.testing.expect(count == prefix.len);
        try std.testing.expectEqualStrings(prefix, &received);
        if (index == cases.len - 1) try std.testing.expect(server.automatic);
    }
    try std.testing.expect(server.state == .created and server.number == '1');
}

test {
    _ = @import("network/resolv.zig");
    _ = @import("network/host_ports.zig");
    _ = @import("copy/Transaction.zig");
    _ = Detached;
    _ = @import("network/Nat.zig");
    _ = @import("pull.zig");
}
test {
    _ = @import("harness/workspace_probe.zig");
    _ = @import("workspace/replica.zig");
    _ = @import("workspace/disk_wire.zig");
    _ = Workspace;
    _ = Writeback;
    _ = @import("workspace/checkpoint.zig");
    _ = @import("guest/rootfs.zig");
    _ = @import("guest/top.zig");
    _ = @import("guest/isolation.zig");
    _ = @import("guest/container_init.zig");
}

test "lost guest retires staged image even after both clients disconnect" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = @import("container/launch.zig").path;
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "unfinished" });
    var server = Server{
        .listener = -1,
        .state = .running,
        .number = '1',
        .automatic = true,
        .staged = true,
        .image_stage = tmp.dir,
        .image_store = .{ .io = t.io, .dir = tmp.dir, .allocator = t.allocator },
    };
    defer close(server.attached);
    defer close(server.waiting);
    for ([_]*i32{ &server.attached, &server.waiting }) |fd| {
        var pair: [2]i32 = undefined;
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        fd.* = pair[0];
        defer close(pair[1]);
        var flag: c_int = 1;
        try t.expectEqual(0, c.setsockopt(fd.*, c.SOL_SOCKET, c.SO_NOSIGPIPE, &flag, @sizeOf(c_int)));
    }
    try server.guestLost();
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, path, .{}));
    try t.expect(server.attached == -1 and server.waiting == -1);
    try t.expect(server.state == .empty and server.number == '1' and server.replacement);
    try t.expectError(error.GuestDisconnected, server.guestLost());
    var response: [32]u8 = undefined;
    try t.expectError(error.BadGuestFrame, exchange(&server, "1 X 1 0", &response));
}

test "serving preserves the probe budget and reserves Docker identity shapes" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '2' };
    try t.expect(server.atLimit());
    server.shutdown_fd = 3;
    try t.expect(!server.atLimit());
    try t.expect(reservedName("abcdef012345"));
    try t.expect(reservedName(&@as([64]u8, @splat('1'))));
    try t.expect(!reservedName("abcdef01234z"));
    try t.expect(!reservedName("web"));
}

test "pooled attach disconnect keeps the log, exit status and slot ACKs" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1', .state = .running, .automatic = true };
    var pool: Pool = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    server.detached.enabled = true;
    try server.detached.selectStreams("/attach?stream=1&stdout=1");
    var sockets: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets));
    server.attached = sockets[0];
    defer close(server.attached);
    {
        defer close(sockets[1]);
        var flag: c_int = 1;
        try t.expectEqual(0, c.setsockopt(server.attached, c.SOL_SOCKET, c.SO_NOSIGPIPE, &flag, @sizeOf(c_int)));
    }
    var reply: [32]u8 = undefined;
    for ([_][]const u8{ "1 E 1 00", "1 O 1 41", "1 X 1 7" }, 0..) |line, i| {
        const size = try exchange(&server, line, &reply);
        try t.expectEqualStrings("1 A 1\n", reply[0..size]);
        if (i == 0) try t.expect(server.attached >= 0);
        if (i == 1) try t.expectEqual(-1, server.attached);
    }
    try t.expectEqual(2, server.detached.used);
    try t.expect(server.detached.logs.history == null);
    try t.expectEqual(7, server.exit_code);
    try t.expect(server.state == .empty);
}

// Only the pool event loop mutates these counts. Each service owns one
// grant regardless of its mount count. Linux enforces each clone's RDONLY
// flag even while another service holds a writable grant to the export.
const ProjectUsers = struct {
    readers: u16 = 0,
    writers: u16 = 0,

    fn update(self: *ProjectUsers, project: mounts.Project, read_only: bool, start: bool) void {
        const empty = self.readers == 0 and self.writers == 0;
        const count = if (read_only) &self.readers else &self.writers;
        if (start) {
            std.debug.assert(empty or project.shared());
            count.* += 1;
        } else {
            std.debug.assert(count.* != 0);
            count.* -= 1;
        }
        const active = self.readers != 0 or self.writers != 0;
        const access: u8 = if (self.writers != 0) 2 else if (active) 1 else 0;
        if (active) project.access.store(access, .release);
        if (empty == active) {
            if (project.lease) |lease| {
                const previous = lease.fetchAdd(1, .release);
                std.debug.assert(previous & 1 == @intFromBool(!active));
            }
        }
        if (!active) project.access.store(0, .release);
    }
};

test "mixed live grants retain the lease until the last service exits" {
    var access = std.atomic.Value(u8).init(0);
    var lease = std.atomic.Value(u64).init(0);
    const project = mounts.Project{ .path = "/export", .writable = true, .access = &access, .lease = &lease };
    var users = ProjectUsers{};
    users.update(project, true, true);
    try std.testing.expectEqual(1, access.load(.acquire));
    users.update(project, false, true);
    users.update(project, false, true);
    users.update(project, false, false);
    try std.testing.expectEqual(2, access.load(.acquire));
    users.update(project, false, false);
    try std.testing.expectEqual(1, access.load(.acquire));
    try std.testing.expectEqual(1, lease.load(.acquire));
    users.update(project, true, false);
    try std.testing.expectEqual(0, access.load(.acquire));
    try std.testing.expectEqual(2, lease.load(.acquire));
}

test "namespace joins pin a created or running owner in the same project" {
    const t = std.testing;
    var requester = Server{ .listener = -1 };
    var pool: Pool = undefined;
    try pool.init(t.allocator, &requester, 2);
    defer pool.deinit(t.allocator);
    const hash: [64]u8 = @splat('a');
    const owner = compose.Owner{ .project = "trial", .service = "db", .hash = &hash };
    var caller = compose.Owner{ .project = "trial", .service = "side", .hash = &hash };
    const target = pool.records[1];
    const name = "trial-db-1";
    target.detached.identity = try compose.Identity.init(owner, name);
    @memcpy(target.detached.name[0..name.len], name);
    target.detached.name_len = name.len;
    target.identity = @splat('f');
    target.state = .running;
    const peer = try requester.pidPeer(caller, name);
    try t.expectEqualDeep(peer, try requester.pidPeer(caller, &target.identity));
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(caller, target.identity[0..12]));
    var replica = owner;
    replica.number = 2;
    target.detached.identity = try compose.Identity.init(replica, "trial-db-2");
    try t.expectEqualDeep(peer, try requester.pidPeer(caller, &target.identity));
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(caller, name));
    target.detached.identity = try compose.Identity.init(owner, name);
    const network = try requester.networkPeer(caller, name);
    try t.expect(network.kind == .network and network.index == peer.index);
    target.state = .created;
    _ = try requester.networkPeer(caller, name);
    try t.expectEqualDeep(peer, try requester.pidPeer(caller, name));
    target.state = .running;
    target.detached.host_network = true;
    try t.expectError(error.NetworkOwnerRequired, requester.networkPeer(caller, name));
    target.detached.host_network = false;
    try t.expectEqual(1, peer.index);
    try t.expectEqualSlices(u8, &target.identity, &peer.id);
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(null, name));
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(owner, name));
    caller.project = "elsewhere";
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(caller, &target.identity));
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(caller, name));
    caller.project = "trial";
    target.detached.restarting = true;
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(caller, name));
    target.detached.restarting = false;
    target.detached.pid_peer = peer;
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(caller, name));
    target.detached.pid_peer = null;
    target.state = .exited;
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(caller, name));
}

test "image create accepts a single registry auth header" {
    const head = "POST /v1.52/images/create?fromImage=alpine&tag=latest HTTP/1.1\r\nx-registry-auth: e30=\r\n";
    const packet = head ++ "\r\n";
    const parsed = (try Request.parse(packet, packet.len)).?;
    try std.testing.expectEqualStrings("e30=", parsed.registry_auth);
    const duplicate = head ++ "X-Registry-Auth: e30=\r\n\r\n";
    try std.testing.expectError(error.BadRequest, Request.parse(duplicate, duplicate.len));
}

test "create annotations survive inspect and list then clear on slot reuse" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    defer server.detached.clearMetadata();
    const prefix =
        \\{"Image":"wick-fixture:latest","HostConfig":{"NetworkMode":"none"
    ;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer close(pair[0]);
    defer close(pair[1]);
    const path = "/containers/create";
    try t.expectError(error.InvalidAnnotations, server.handle(pair[0], .{
        .method = "POST",
        .path = path,
        .body = prefix ++ ",\"Annotations\":{\"bad\":1}}}",
    }));
    try t.expectEqual(.empty, server.state);
    try t.expectError(error.InvalidLabels, server.handle(pair[0], .{
        .method = "POST",
        .path = path,
        .body = prefix ++ ",\"Annotations\":{\"discard\":\"me\"}},\"Labels\":[]}",
    }));
    try t.expectEqual(.empty, server.state);
    try server.handle(pair[0], .{
        .method = "POST",
        .path = path,
        .body = prefix ++ ",\"Annotations\":{\"org.example\":\"a=b\",\"bare\":\"\"}}}",
    });
    try t.expectEqual(.created, server.state);
    server.detached.enabled = true;
    var bytes: [8192]u8 = undefined;
    try t.expect(c.recv(pair[1], &bytes, bytes.len, c.MSG_DONTWAIT) > 0);
    const inspect_path = try std.fmt.bufPrint(&bytes, "/containers/{s}/json", .{&server.identity});
    try server.handle(pair[0], .{ .method = "GET", .path = inspect_path, .body = "" });
    const count = c.recv(pair[1], &bytes, bytes.len, c.MSG_DONTWAIT);
    try t.expect(count > 0);
    const expected = "\"Annotations\":{\"org.example\":\"a=b\",\"bare\":\"\"}";
    try t.expect(std.mem.find(u8, bytes[0..@intCast(count)], expected) != null);
    var writer = std.Io.Writer.fixed(&bytes);
    try server.detached.writeEntry(&server, &writer);
    try t.expect(std.mem.find(u8, writer.buffered(), expected) != null);

    try server.removeStopped();
    try t.expectEqual(.empty, server.state);
    try server.handle(pair[0], .{ .method = "POST", .path = path, .body = prefix ++ "}}" });
    writer = std.Io.Writer.fixed(&bytes);
    try server.detached.writeEntry(&server, &writer);
    try t.expect(std.mem.find(u8, writer.buffered(), "\"Annotations\":{}") != null);
}

test "link and malformed removal requests preserve containers in every lifecycle state" {
    const t = std.testing;
    var server = Server{ .listener = -1, .shutdown_fd = 0 };
    server.detached = try Detached.init("/containers/create?name=app", "alpine");
    server.detached.enabled = true;
    for ([_]@TypeOf(server.state){ .created, .running, .exited }) |state| {
        server.state = state;
        for ([_][]const u8{
            "/containers/app?link=1",
            "/containers/app?force=true&link=true",
            "/containers/app?%6cink=%31&force=1",
            "/containers/app?link=invalid",
            "/containers/app?link=false&link=true",
            "/containers/app/alias?link=1",
            "/containers/app/wick-watch-file?link=1",
            "/containers/app?force=1&v=invalid",
            "/containers/app?v=false&v=true",
            "/containers/app?force=1&link=1&v=1",
        }, [_][]const u8{ "409", "409", "409", "400", "400", "404", "404", "400", "400", "409" }) |path, status| {
            var pair: [2]i32 = undefined;
            try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
            defer close(pair[0]);
            defer close(pair[1]);
            try server.handle(pair[0], .{ .method = "DELETE", .path = path, .body = "" });
            var response: [512]u8 = undefined;
            const len = c.read(pair[1], &response, response.len);
            try t.expect(len >= 12);
            try t.expectEqualStrings(status, response[9..12]);
            try t.expectEqual(state, server.state);
            try t.expectEqual(-1, server.detached.stop_fd);
            try t.expect(!server.detached.remove_on_exit);
        }
    }
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer close(pair[0]);
    defer close(pair[1]);
    try server.handle(pair[0], .{
        .method = "DELETE",
        .path = "/containers/app?link=false&v=false",
        .body = "",
    });
    try t.expectEqual(.empty, server.state);

    server.detached = try Detached.init("/containers/create?name=app", "alpine");
    server.detached.enabled = true;
    server.state = .running;
    try server.handle(pair[0], .{
        .method = "DELETE",
        .path = "/containers/app?link=0&force=1",
        .body = "",
    });
    try t.expectEqual(pair[0], server.detached.stop_fd);
    try t.expect(server.detached.remove_on_exit);
}

test "ImageCommit routes a paused snapshot and releases the archive request" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var socket: @import("copy/Socket.zig") = .{};
    var server = Server{
        .listener = -1,
        .number = '1',
        .state = .running,
        .automatic = true,
        .volumes = true,
        .streams = true,
        .archive_socket = &socket,
        .image_store = .{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir },
    };
    // SAFETY: init initializes the pool and socketpair fills both descriptors.
    var pool: Pool = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    server.detached.enabled = true;
    try server.detached.command.save(.{ .cmd = &.{"sleep"}, .entrypoint = null });
    defer server.detached.command.clear();
    var sockets: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets));
    defer close(sockets[1]);
    const path = try std.fmt.allocPrint(t.allocator, "/commit?container={s}&repo=test&changes=LABEL+test%3Dyes", .{&server.identity});
    defer t.allocator.free(path);
    try server.handle(sockets[0], .{ .method = "POST", .path = path, .body = "" });
    const copy = &server.volume_store.copy;
    defer copy.clear();
    try t.expectEqualStrings("K/\x00", copy.bytes[0..copy.size]);
    copy.bytes[0] = '+';
    @memset(copy.bytes[1..1025], 0);
    copy.received = 1025;
    try server.volume_store.reply(&server, "+");
    try t.expect(copy.image_commit == null and copy.bytes.len == 0);
    // SAFETY: only examine bytes received from the server socket.
    var response: [512]u8 = undefined;
    const count = c.read(sockets[1], &response, response.len);
    try t.expect(count > 0);
    try t.expect(std.mem.find(u8, response[0..@intCast(count)], "201 Created") != null);
    _ = try server.image_store.?.resolve("test:latest");
}

test "late pipe attachments can send stdin after output-only and disconnected peers" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1', .state = .running };
    var pool: Pool = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    const d = &server.detached;
    d.enabled = true;
    d.open_stdin = true;
    d.attach.mode = d.streamMode(false);
    defer close(server.attached);
    var transfer: @import("engine/Attach.zig").Transfer = .{ .frame = try @import("transport/stream_wire.zig").Frame.decode("I0") };
    for ([_]bool{ false, true, true }) |input| {
        try t.expect(server.canAttach());
        var pair: [2]i32 = undefined;
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer close(pair[1]);
        try server.attachClient(pair[0], .{ .method = "POST", .path = if (input) "/attach?stream=1&stdin=1&stdout=1" else "/attach?stream=1&stdout=1", .body = "" });
        try t.expectEqual(input, d.attach.wake_input);
        d.attach.wake_input = false;
        try t.expect(!server.canAttach());
        try t.expectEqual(3, c.write(pair[1], "abc", 3));
        if (input) {
            try t.expectEqual(3, (try d.attach.exchange(&server, &transfer)).?);
            try t.expectEqualStrings("abc", transfer.packet[8..11]);
            transfer.input_len = 0;
            try t.expectEqual(null, try d.attach.exchange(&server, &transfer));
        }
        try t.expectEqual(0, c.shutdown(pair[1], c.SHUT_WR));
        try t.expectEqual(0, (try d.attach.exchange(&server, &transfer)).?);
        try t.expectEqual(pair[0], server.attached);
    }
}

test "manual restart retires old streams and waiters before acknowledging fresh pipes and PTYs" {
    const t = std.testing;
    const Mode = @import("transport/stream_wire.zig").Mode;
    for ([_]Mode{ .interactive, .tty, .duplex, .output, .output_open, .logs_open, .logs }) |mode| {
        var server = Server{ .listener = -1, .state = .running, .number = '1' };
        var pool: Pool = undefined;
        try pool.init(t.allocator, &server, 1);
        defer pool.deinit(t.allocator);
        const d = &server.detached;
        d.enabled = true;
        d.attach.mode = mode;
        d.tty = mode.terminal();
        d.open_stdin = mode.held() or mode.input();
        if (mode != .logs) {
            server.primary().host_pid = "host";
            d.guest_pid = 44;
        }
        d.restart_count = 3;
        var control: [2]i32 = undefined;
        var peer: [2]i32 = undefined;
        var wait: [2]i32 = undefined;
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &control));
        defer close(control[1]);
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &peer));
        defer close(peer[1]);
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &wait));
        defer close(wait[1]);
        server.attached = peer[0];
        d.waiters[0].fd = wait[0];
        d.attach.pending = try std.heap.page_allocator.dupe(u8, "old");
        defer d.attach.clear();
        try t.expect(try d.handle(&server, control[0], .{ .method = "POST", .path = "/restart?t=0", .body = "" }, &server.identity, "/restart"));
        try t.expect(d.pending_control and !server.canAttach());
        try t.expectError(error.BadGuestFrame, server.controlReply("-143"));
        d.pending_control = false;
        for ([_][]const u8{ "+", "-", "--1", "-256", "-x" }) |bad| try t.expectError(error.BadGuestFrame, server.controlReply(bad));
        try server.controlReply("-143");
        try t.expectError(error.BadGuestFrame, server.controlReply("-143"));
        try t.expect(d.restarting and d.control_fd == control[0] and d.guest_pid == 0);
        try t.expectEqual(mode.afterRetry(), d.attach.mode);
        try t.expect(d.attach.pending.len == 0 and server.attached < 0 and d.waiters[0].fd < 0);
        var bytes: [256]u8 = undefined;
        const n = c.recv(wait[1], &bytes, bytes.len, c.MSG_DONTWAIT);
        try t.expect(n > 0);
        try t.expectEqualStrings("{\"StatusCode\":143}\n", bytes[0..@intCast(n)]);
        try t.expectEqual(0, c.recv(peer[1], &bytes, bytes.len, c.MSG_DONTWAIT));
        try t.expectEqual(-1, c.recv(control[1], &bytes, bytes.len, c.MSG_DONTWAIT));
        if (mode != .logs) {
            try t.expectError(error.BadGuestFrame, server.controlReply("+"));
            try d.pidFrame("45");
            try t.expectError(error.BadGuestFrame, d.pidFrame("46"));
        }
        try server.controlReply("+");
        try t.expect(!d.restarting and d.control_fd < 0 and d.guest_pid == @as(u32, if (mode == .logs) 0 else 45));
        try t.expectEqual(3, d.restart_count);
        try t.expectEqual(0, server.exit_code);
        try t.expect(server.canAttach());
        const size = c.recv(control[1], &bytes, bytes.len, c.MSG_DONTWAIT);
        try t.expect(size > 0 and std.mem.startsWith(u8, bytes[0..@intCast(size)], "HTTP/1.1 204"));
        for ([_][]const u8{ "die", "start", "restart" }, 0..) |action, i| {
            try t.expectEqualStrings(action, pool.events.history[i].?.action);
        }
    }
}

test "failed manual replacement preserves removal wait and emits a single exit" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running, .number = '1' };
    var pool: Pool = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    const d = &server.detached;
    var control: [2]i32 = undefined;
    var waiter: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &control));
    defer close(control[1]);
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &waiter));
    defer close(waiter[1]);
    defer close(waiter[0]);
    d.enabled = true;
    d.control_fd = control[0];
    d.control = protocol.Lifecycle.restart;
    d.waiters[0].fd = waiter[0];
    d.waiters[0].removal = true;
    try server.controlReply("-137");
    try server.controlReply("!");
    server.markExited(125);
    try t.expectEqual(waiter[0], d.waiters[0].fd);
    try t.expect(!d.restarting and !d.manual_handoff);
    try t.expectEqualStrings("die", pool.events.history[0].?.action);
    try t.expect(pool.events.history[1] == null);
    var response: [256]u8 = undefined;
    const n = c.recv(control[1], &response, response.len, c.MSG_DONTWAIT);
    try t.expect(n > 0 and std.mem.startsWith(u8, response[0..@intCast(n)], "HTTP/1.1 409"));
}

test "Compose waiters share a process and removal follows slot retirement" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .running };
    server.detached.enabled = true;
    var clients: [8]i32 = @splat(-1);
    defer for (clients) |fd| close(fd);
    defer for (server.detached.waiters) |entry| close(entry.fd);
    var bytes: [256]u8 = undefined;
    for (&clients, 0..) |*client_fd, i| {
        var pair: [2]i32 = undefined;
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        client_fd.* = pair[1];
        try server.registerWait(pair[0], switch (i) {
            0 => "/wait?condition=removed",
            1 => "/wait?condition=next-exit",
            else => "/wait?condition=not-running",
        });
        try t.expect(server.retains(pair[0]));
        const n = c.recv(pair[1], &bytes, bytes.len, c.MSG_DONTWAIT);
        try t.expect(n > 0 and std.mem.startsWith(u8, bytes[0..@intCast(n)], "HTTP/1.1 200"));
    }
    try t.expect(server.waitSlot(false) == null);
    try server.finish(37);
    try t.expectEqual(-1, c.recv(clients[0], &bytes, bytes.len, c.MSG_DONTWAIT));
    for (clients[1..]) |fd| {
        const n = c.recv(fd, &bytes, bytes.len, c.MSG_DONTWAIT);
        try t.expect(n > 0);
        try t.expectEqualStrings("{\"StatusCode\":37}\n", bytes[0..@intCast(n)]);
    }
    var late: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &late));
    defer close(late[1]);
    try server.registerWait(late[0], "/wait?condition=removed");
    try t.expect(server.retains(late[0]));
    try server.removeStopped();
    for ([_]i32{ clients[0], late[1] }) |fd| {
        const n = c.recv(fd, &bytes, bytes.len, c.MSG_DONTWAIT);
        try t.expect(n > 0 and std.mem.endsWith(u8, bytes[0..@intCast(n)], "{\"StatusCode\":37}\n"));
    }
    for (server.detached.waiters) |entry| try t.expectEqual(-1, entry.fd);
}

test "staged start preferences are bounded by the original port mapping and expire after each attempt" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .created };
    var pool: Pool = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    const body =
        \\{"WickPortHints":[30003,0,0,0,0,0,0,0]}
    ;
    server.bindings.len = 1;
    server.bindings.entries[0] = .{ .host = 0, .guest = 80, .range = .{ .first = 30000, .last = 30003 } };
    try t.expectError(error.InvalidPortHint, server.startBindings(body));
    const hash: [64]u8 = @splat('a');
    server.detached.identity = try compose.Identity.init(.{ .project = "demo", .service = "web", .hash = &hash }, "demo-web-1");
    for ([_]@TypeOf(server.state){ .created, .exited }) |state| {
        server.state = state;
        const attempt = try server.startBindings(body);
        try t.expectEqual(30003, attempt.preferred[0]);
        try t.expectEqual(0, (try server.startBindings("")).preferred[0]);
        try t.expectEqual(0, server.bindings.preferred[0]);
        try t.expectError(error.InvalidPortHint, server.startBindings(
            \\{"WickPortHints":[30004,0,0,0,0,0,0,0]}
        ));
    }
}

test "private exposed ports survive Engine create, inspect and list without listeners" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    defer server.detached.clearMetadata();
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer close(pair[0]);
    defer close(pair[1]);
    const prefix =
        \\{"Image":"wick-fixture:latest","HostConfig":{"NetworkMode":"none"},"ExposedPorts":
    ;
    var bytes: [8192]u8 = undefined;
    inline for (.{ "{\"0/tcp\":{}}", "{\"53/udp\":1}", "{\"65536/tcp\":{}}", "{\"80/tcp/udp\":{}}" }) |invalid| {
        try server.handle(pair[0], .{ .method = "POST", .path = "/containers/create", .body = prefix ++ invalid ++ "}" });
        const n = c.recv(pair[1], &bytes, bytes.len, c.MSG_DONTWAIT);
        try t.expect(n > 0 and std.mem.startsWith(u8, bytes[0..@intCast(n)], "HTTP/1.1 400"));
        try t.expectEqual(.empty, server.state);
    }
    try server.handle(pair[0], .{ .method = "POST", .path = "/containers/create", .body = prefix ++ "{\"53/udp\":{},\"53/tcp\":{}}}" });
    try t.expect(c.recv(pair[1], &bytes, bytes.len, c.MSG_DONTWAIT) > 0);
    try t.expectEqual(.created, server.state);
    try t.expectEqual(0, server.bindings.len);
    server.state = .running;
    server.detached.enabled = true;
    try server.detached.inspect(&server, pair[0], &server.identity, null);
    const count = c.recv(pair[1], &bytes, bytes.len, c.MSG_DONTWAIT);
    try t.expect(count > 0);
    const response = bytes[0..@intCast(count)];
    try t.expect(std.mem.find(u8, response, "\"ExposedPorts\":{\"53/tcp\":{},\"53/udp\":{}}") != null);
    try t.expect(std.mem.find(u8, response, "\"Ports\":{\"53/tcp\":null,\"53/udp\":null}") != null);
    var writer = std.Io.Writer.fixed(&bytes);
    try server.detached.writeEntry(&server, &writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, writer.buffered(), .{});
    defer parsed.deinit();
    const ports = parsed.value.object.get("Ports").?.array.items;
    try t.expectEqual(2, ports.len);
    for (ports) |item| {
        try t.expectEqual(53, item.object.get("PrivatePort").?.integer);
        try t.expectEqual(0, item.object.get("PublicPort").?.integer);
    }
}
