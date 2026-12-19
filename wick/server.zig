// Docker Engine API v1.52, /_ping and the container lifecycle.
// One client at a time. Attach and wait keep separate connections until the child exits.
const std = @import("std");
const c = @import("c");
pub const ring = @import("ring.zig");
pub const Scheduler = @import("Scheduler.zig");
pub const Bulk = @import("Bulk.zig");
pub const Port = @import("binary.zig").Port;
pub const Session = @import("Session.zig");
const Server = @This();
pub const seedGuest = @import("seed.zig").seedGuest;
pub const lockStore = @import("image.zig").lockStore;
pub const Pool = @import("Pool.zig");
pub const slots = @import("slots.zig");
pub const Writeback = @import("Writeback.zig");
pub const Workspace = @import("Workspace.zig");
pub const echo = @import("echo.zig");
const mounts = @import("mount.zig");
const protocol = @import("protocol.zig");
const publish = @import("publish.zig");
pub const Nat = if (@hasDecl(c, "slirp_new")) @import("Nat.zig") else void;
const compose = @import("compose/wire.zig");
const Detached = @import("Detached.zig");
const Fixture = enum { silent, pause_out, pause_err, delayed, inspect, build, edits, relay };

listener: i32,
writeback: ?*Writeback = null,
pool: ?*Pool = null,
streams: bool = false,
guest_bytes: u64 = 0,
guest_cpus: u32 = 1,
index: u16 = 0,
start_pending: bool = false,
root_saved: bool = false,
drop_root: bool = false,
refresh: enum { idle, pending, sent } = .idle,
refresh_failures: u8 = 0,
detached: Detached = .{},
execution: @import("Exec.zig") = .{},
nat: ?*Nat = null,
online: bool = false,
bindings: publish.Set = .{},
vip_port: u16 = 0,
volumes: bool = false,
project: ?mounts.Project = null,
project_users: ProjectUsers = .{},
workspace: ?*Workspace = null,
volume_store: @import("Volumes.zig") = .{},
image_stage: ?std.Io.Dir = null,
// A null digest reserves a workspace barrier instead of an image build.
preparation: ?struct {
    fd: i32,
    digest: ?@import("image.zig").Digest,
    exclusive: bool = true,
    name: [64]u8 = undefined,
    name_len: usize = 0,
} = null,
// Serial sessions own one base. Pool sessions borrow an entry until removal.
prepared: @import("image.zig").Prepared = .{},
base_index: u8 = 0,
staged: bool = false,
host_pid: ?[]const u8 = null,
monitor: ?[]const u8 = null,
runtime_secrets: bool = false,
secrets: ?*@import("runtime_secrets.zig").Packet = null,
lose_exit: bool = false,
replacement: bool = false,
catalog: @import("catalog.zig").Cache = .{},
import_cache: @import("archive.zig").DiffCache = .{},
registry: @import("pull.zig").Registry = .{},
image_store: ?@import("image.zig").Store = null,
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
stopping: bool = false,
identity: [64]u8 = @splat('0'),
exit_code: u8 = 0,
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
    if (replay) {
        self.* = .{ .listener = -1, .replay = true };
        return;
    }
    self.* = .{ .listener = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0) };
    if (self.listener < 0) return error.SocketFailed;
    errdefer close(self.listener);
    if (c.mkdtemp(&self.directory) == null) return error.DirectoryFailed;
    errdefer removeDir(&self.directory);
    const name = try std.fmt.bufPrint(&self.path, "{s}/docker.sock", .{self.directory});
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

pub fn imageBase(self: *Server) *@import("image.zig").Prepared {
    if (self.pool) |pool| return &pool.bases[self.base_index];
    return &self.prepared;
}

pub fn deinit(self: *Server) void {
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
    close(self.detached.control_fd);
    close(self.detached.stats.fd);
    close(self.detached.health_fd);
    close(self.detached.wait_fd);
    self.volume_store.clear();
    close(self.volume_store.fd);
    if (self.replay) {
        for (self.peers) |peer| close(peer);
        return;
    }
    if (self.index != 0 or self.job_id != null or self.inputs != null) return; // Borrowed listener.
    close(self.listener);
    unlink(&self.path);
    removeDir(&self.directory);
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
        var chunked = false;
        var has_length = false;
        while (lines.next()) |line| {
            if (std.ascii.startsWithIgnoreCase(line, "Transfer-Encoding:")) {
                if (!upload or chunked or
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
        if (upload) {
            if (chunked == has_length or length > @import("archive.zig").max_bytes)
                return error.BadRequest;
            return .{
                .method = method,
                .path = path,
                .body = buffer[end + 4 .. count],
                .upload = true,
                .length = if (chunked) null else length,
            };
        }
        if (length > buffer.len - end - 4) return error.RequestTooLarge;
        if (count - end - 4 < length) return null;
        if (count - end - 4 != length) return error.BadRequest;
        return .{ .method = method, .path = path, .body = buffer[end + 4 ..][0..length] };
    }
};

pub fn serving(self: *const Server) bool {
    return self.shutdown_fd >= 0;
}

// Compose 5.8.1 creates the replacement before stopping the old service.
// Only that exact generation may overlap its port reservation. The guest
// cannot launch until ContainerRename completes the handoff.
fn replacedService(self: *Server, candidate: *const Detached) !?*Server {
    if (candidate.labels.external != .replacement) return null;
    const pool = self.pool orelse return error.RequiresPair;
    const name = candidate.name[0..candidate.name_len];
    const target = name[@import("labels.zig").replacement_prefix..];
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
    const target = d.name[@import("labels.zig").replacement_prefix..d.name_len];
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

fn reservedName(name: []const u8) bool {
    if (name.len != 12 and name.len != 64) return false;
    for (name) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

fn atLimit(self: *const Server) bool {
    return !self.serving() and self.number >= self.limit();
}

fn assignId(self: *Server, next: u8) !void {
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
    var result: [128]u8 = undefined;
    const body = try std.fmt.bufPrint(
        &result,
        "{{\"Id\":\"{s}\",\"Warnings\":[]}}",
        .{&self.identity},
    );
    try respond(fd, "201 Created", body);
}

fn releaseSlot(self: *Server) void {
    if (self.root_saved) {
        self.drop_root = true;
        self.root_saved = false;
        self.clearStage();
    }
    self.detached.clearMetadata();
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
    if (!std.mem.startsWith(u8, path, "/containers/")) return false;
    const key = std.mem.sliceTo(path["/containers/".len..], '/');
    return std.mem.eql(u8, key, &self.identity) or std.mem.eql(u8, key, self.identity[0..12]) or
        self.detached.matches(path) != null;
}

// Install shared backends before starting the worker and detach NAT after join.
pub fn setImageStore(self: *Server, store: @import("image.zig").Store) void {
    std.debug.assert(self.index == 0);
    self.catalog.clear();
    self.image_store = store;
    if (self.pool) |pool| {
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
    if (self.detached.logs.retains(fd)) return true;
    return self.attached == fd or self.waiting == fd or self.detached.stop_fd == fd or self.detached.control_fd == fd or
        self.detached.health_fd == fd or self.detached.stats.fd == fd or self.detached.wait_fd == fd or
        self.execution.fd == fd or self.volume_store.fd == fd;
}

// Engine v1.52 HostConfig.PidMode container:<name>. Resolve by
// canonical Compose identity, then pin the full ID through start.
fn pidPeer(self: *Server, owner: ?compose.Owner, name: []const u8) !Detached.PidPeer {
    const caller = owner orelse return error.PidOwnerRequired;
    const pool = self.pool orelse return error.RequiresPair;
    for (pool.all()) |slot| {
        if (slot.state != .running or slot.detached.restarting) continue;
        const d = &slot.detached;
        if (!std.mem.eql(u8, d.name[0..d.name_len], name)) continue;
        const target = d.identity.get() orelse break;
        if (!std.mem.eql(u8, caller.project, target.project) or target.number != 1 or
            std.mem.eql(u8, caller.service, target.service) or d.pid_peer != null or d.host_pid) break;
        return .{ .index = slot.index, .id = slot.identity };
    }
    return error.PidOwnerRequired;
}

fn snapshot(self: *const Server, fd: i32, path: []const u8) !void {
    var images: [compose.slots]compose.Image = undefined;
    var digests: [compose.slots]@import("image.zig").Digest = undefined;
    var image_count: usize = 0;
    if (std.mem.startsWith(u8, path, compose.images_query)) {
        const store = self.image_store orelse return error.MissingStore;
        var names = std.mem.splitScalar(u8, path[compose.images_query.len..], ',');
        while (names.next()) |name| {
            if (image_count == compose.slots) return error.TooManyImages;
            const i = image_count;
            image_count += 1;
            images[i] = .{ .name = name, .digest = null };
            digests[i] = store.resolve(name) catch |err| {
                if (err == error.FileNotFound) continue;
                return err;
            };
            images[i].digest = &digests[i];
        }
    } else if (!std.mem.eql(u8, path, compose.route)) return error.InvalidQuery;
    var containers: [compose.slots]compose.Container = undefined;
    var count: usize = 0;
    for (self.pool.?.all()) |slot| {
        if (slot.state == .empty) continue;
        const d = &slot.detached;
        containers[count] = .{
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
            .digest = if (slot.imageBase().digest) |*digest| digest else null,
            .private = d.private,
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
        .runtime_secrets = self.pool.?.records[0].runtime_secrets,
        .parallelism = @min(compose.parallel_max, self.pool.?.all().len),
        .capacity = @intCast(self.pool.?.all().len),
        .containers = containers[0..count],
        .images = images[0..image_count],
        .volumes = self.volumes,
        .publish = self.nat != null,
        .restart_policies = true,
        .service_pid = true,
        .host_pid = self.pool.?.records[0].host_pid,
        .image_users = true,
        .shared_project = if (self.project) |project| project.shared() else false,
        .named_networks = true,
        .extra_hosts = true,
        .container_labels = true,
        .multiple_ports = true,
        .multiple_mounts = true,
        .monitor = self.pool.?.records[0].monitor,
        .live_paths = if (self.project) |project| !project.replica and !project.writeback else false,
        .service_vip = true,
        .export_path = if (self.project) |project| project.path else null,
        .writable = if (self.project) |project| project.writable else false,
    }, .{}, &out);
    try respond(fd, "200 OK", out.buffered());
}

pub fn handle(self: *Server, fd: i32, request: Request) !void {
    const path = std.mem.sliceTo(request.path, '?');
    const post = std.mem.eql(u8, request.method, "POST");
    std.log.info("Wick {s} {s}", .{ request.method, request.path });
    if (self.image_store) |store| {
        if (self.pool) |pool| {
            if (std.mem.eql(u8, path, "/events") and std.mem.eql(u8, request.method, "GET"))
                return pool.events.subscribe(fd, request.path);
        }
        if (post and std.mem.startsWith(u8, path, "/images/")) self.catalog.clear();
        if (std.mem.eql(u8, path, "/system/df") and std.mem.eql(u8, request.method, "GET"))
            return @import("disk_usage.zig").handle(self, store, fd, request.path);
        // Engine v1.52 SystemInfo. Buildx v0.39.1 util/dockerutil/features.go
        // selects the Docker exporter when DriverStatus has no OCI snapshotter.
        if (std.mem.eql(u8, path, "/info") and std.mem.eql(u8, request.method, "GET")) {
            var bytes: [256]u8 = undefined;
            var out = std.Io.Writer.fixed(&bytes);
            try std.json.Stringify.value(.{
                .Driver = "wick",
                .DriverStatus = &[_][2][]const u8{},
                .OSType = "linux",
                .Architecture = "aarch64",
                .NCPU = self.guest_cpus,
            }, .{}, &out);
            return respond(fd, "200 OK", out.buffered());
        }
        const Prune = @import("Prune.zig");
        if (Prune.matches(request)) {
            if (self.catalog.suspended) return respond(fd, "409 Conflict", "{}");
            var prune: Prune = .{};
            prune.capture(self) catch return respond(fd, "409 Conflict", "{}");
            prune.run(store, request);
            return prune.complete(fd);
        }
        if (request.upload or
            (std.mem.eql(u8, path, "/images/get") and std.mem.eql(u8, request.method, "GET")))
            return @import("archive.zig").handle(store, fd, request, &self.import_cache);
        if (std.mem.startsWith(u8, path, "/images/") and !std.mem.eql(u8, path, "/images/create")) {
            return @import("catalog.zig").handle(self, store, fd, request) catch |err| {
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
        if (std.mem.eql(u8, path, compose.route) and std.mem.eql(u8, request.method, "GET")) {
            return self.snapshot(fd, request.path);
        }
        if (std.mem.eql(u8, path, "/networks") or std.mem.startsWith(u8, path, "/networks/"))
            return pool.bridge.handle(self, request, fd, path);
        // A diskless pool has no volumes for Compose discovery.
        if (!self.volumes and std.mem.eql(u8, request.method, "GET") and
            std.mem.eql(u8, path, "/volumes"))
            return respond(fd, "200 OK", "{\"Volumes\":[],\"Warnings\":[]}");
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
        if (pull) return self.pullImage(fd, request.path);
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
    try self.handleSlot(job.fd, request, "/containers/create", true);
}

pub fn pullImage(self: *Server, fd: i32, path: []const u8) !void {
    const store = self.image_store orelse
        return respond(fd, "501 Not Implemented", "{\"message\":\"No image store configured\"}");
    var decoded: [512]u8 = undefined;
    const ref = @import("pull.zig").fromQuery(path, &decoded) catch
        return respond(fd, "400 Bad Request", "{\"message\":\"Unsupported image reference\"}");
    const digest = self.registry.download(store, ref) catch |err| {
        std.log.warn("Wick pull failed: {s}", .{@errorName(err)});
        return respond(fd, "502 Bad Gateway", "{\"message\":\"Image pull failed\"}");
    };
    var progress: [128]u8 = undefined;
    const message = "{{\"status\":\"Digest: sha256:{s}\"}}\n";
    const body = try std.fmt.bufPrint(&progress, message, .{&digest});
    return respond(fd, "200 OK", body);
}

// The session worker serializes starts and exits. A published VIP holds
// one libslirp listener from the first start through the last member exit.
fn sharesEndpoint(self: *const Server, owner: ?compose.Owner, port: u16, bindings: publish.Set) bool {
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
    if (std.mem.eql(u8, path, "/_ping")) return respond(fd, "200 OK", "");
    if (self.volumes and (std.mem.eql(u8, path, "/volumes") or
        std.mem.startsWith(u8, path, "/volumes/")))
        return self.volume_store.handle(self, fd, request, path);
    // Docker CLI 29.10.2 retries a missing Image via Engine v1.52 ImageCreate.
    if ((self.serving() or self.detached.enabled) and self.state != .empty and post and
        (std.mem.eql(u8, path, "/containers/create") or std.mem.eql(u8, path, "/images/create")))
        return respond(fd, "409 Conflict", "{\"message\":\"remove the current container first\"}");
    if (post and std.mem.eql(u8, path, "/images/create")) return self.pullImage(fd, request.path);
    if (post and std.mem.eql(u8, path, "/containers/create") and self.state == .empty) {
        if (self.staged) return error.StagingBusy;
        if (self.image_stage != null and self.atLimit()) return error.RunLimit;
        const Config = struct {
            Image: []const u8,
            Tty: bool = false,
            AttachStdout: bool = false,
            AttachStderr: bool = false,
            OpenStdin: bool = false,
            AttachStdin: bool = false,
            User: []const u8 = "",
            WorkingDir: []const u8 = "",
            Cmd: ?[]const []const u8 = null,
            Env: ?[]const []const u8 = null,
            Entrypoint: ?[]const []const u8 = null,
            Healthcheck: ?@import("health.zig").Config = null,
            WickSecrets: ?[]const u8 = null,
            NetworkingConfig: ?std.json.Value = null,
            WickVIP: u16 = 0,
            WickCompose: ?compose.Owner = null,
            Labels: ?std.json.Value = null,
            HostConfig: @import("mount.zig").HostConfig,
            Volumes: ?std.json.Value = null,
        };
        const config = try std.json.parseFromSlice(
            Config,
            std.heap.page_allocator,
            request.body,
            .{ .ignore_unknown_fields = true },
        );
        defer config.deinit();
        const value = config.value;
        const streaming = self.primary().streams;
        if (!streaming and self.pool != null and (value.AttachStdin or value.OpenStdin))
            return error.UnsupportedStdin;
        const connected = std.mem.eql(u8, value.HostConfig.NetworkMode, "wick-local");
        const args = value.Cmd orelse &.{};
        const fixture = if (args.len == 1 and self.allow_commands)
            std.meta.stringToEnum(Fixture, args[0])
        else
            null;
        // Engine API v1.52 ContainerCreate returns 404 for a missing local image.
        const image_run = !std.mem.eql(u8, value.Image, "wick-fixture:latest");
        if (self.serving() and !image_run) return error.UnsupportedFixture;
        var security = value.HostConfig;
        var peer: ?Detached.PidPeer = null;
        const host_pid = std.mem.eql(u8, security.PidMode, "host");
        if (host_pid) {
            const project = if (value.WickCompose) |owner| owner.project else null;
            if (!image_run or self.pool == null or !compose.hostPidAllowed(self.primary().host_pid, project))
                return respond(fd, "403 Forbidden", "{\"message\":\"guest host PID namespace not granted\"}");
            security.PidMode = "";
        } else if (std.mem.cutPrefix(u8, security.PidMode, "container:")) |target| {
            peer = try self.pidPeer(value.WickCompose, target);
            security.PidMode = "";
        }
        if (!@import("policy.zig").accepts(security, value.User, image_run)) {
            const message = "{\"message\":\"unsupported container security options\"}";
            return respond(fd, "400 Bad Request", message);
        }
        if (image_run and self.image_stage == null) {
            return respond(fd, "404 Not Found", "{\"message\":\"No such image\"}");
        }
        const has_volumes = if (value.Volumes) |volumes|
            volumes != .object or volumes.object.count() != 0
        else
            false;
        const net = value.HostConfig.NetworkMode;
        const standard = std.mem.eql(u8, net, "none") or
            (image_run and (net.len == 0 or std.mem.eql(u8, net, "default")));
        const managed = self.pool != null and self.pool.?.bridge.length != 0;
        const external = managed and std.mem.eql(u8, net, self.pool.?.bridge.name());
        if (external and (value.WickCompose != null or !image_run)) return error.InvalidNetworkName;
        if (managed and std.mem.eql(u8, net, "wick"))
            return respond(fd, "409 Conflict", "{\"message\":\"bridge reserved by Docker Compose\"}");
        const private = external or (self.pool != null and image_run and std.mem.eql(u8, net, "wick"));
        if ((!standard and !connected and !private) or has_volumes or (value.Tty and !streaming) or
            (!image_run and args.len != 0 and fixture == null))
        {
            return respond(fd, "400 Bad Request", "{\"message\":\"unsupported fixture config\"}");
        }
        const publishable = if (self.pool != null) private else !std.mem.eql(u8, net, "none");
        const can_publish = self.nat != null and image_run and publishable;
        const limits = @import("Limits.zig").parse(value.HostConfig) catch {
            const message = "{\"message\":\"invalid or unsupported limits\"}";
            return respond(fd, "400 Bad Request", message);
        };
        if (!image_run and limits.enabled()) return error.UnsupportedLimits;
        const bindings = publish.parse(value.HostConfig, can_publish) catch
            return respond(fd, "400 Bad Request", "{\"message\":\"unsupported port mapping\"}");
        const online = can_publish and (self.pool == null or bindings.len != 0);
        if (value.WickVIP != 0) {
            if (!private or value.WickCompose == null) return error.InvalidServiceVIP;
            if (bindings.len > 1 or (bindings.len == 1 and bindings.entries[0].guest != value.WickVIP)) return error.InvalidServiceVIP;
        }

        var host = value.HostConfig;
        const private_tmp = image_run and try mounts.takeTmp(&host);
        const selected = if (image_run)
            try mounts.imageMounts(host, self.project, self.volumes)
        else
            mounts.List{};
        const extra_hosts = value.HostConfig.ExtraHosts orelse &.{};
        const monitored = if (self.primary().monitor) |project|
            self.pool != null and value.WickCompose != null and std.mem.eql(u8, value.WickCompose.?.project, project)
        else
            false;
        var observer = false;
        var secret_conflict: ?[]const u8 = null;
        for (selected.slice()) |v| {
            if (v.source == .guest) {
                if (!monitored) return error.MonitorUnavailable;
                if (v.file) observer = true;
            }
            if (extra_hosts.len != 0 and @import("extra_hosts.zig").conflicts(v.target))
                return error.ExtraHostsMountConflict;
            if (private_tmp and (std.mem.eql(u8, v.target, "/tmp") or std.mem.startsWith(u8, v.target, "/tmp/")))
                return error.ConflictingMounts;
            if (@import("runtime_secrets.zig").conflicts(v.target)) secret_conflict = v.target;
        }
        if (value.WickSecrets != null and (!image_run or self.pool == null or !self.primary().runtime_secrets))
            return error.RuntimeSecretsUnavailable;
        const plan: mounts.Plan = if (selected.len != 0)
            .empty
        else
            try mounts.select(host, self.source, self.cache);
        const cwd = value.WorkingDir;
        if (cwd.len != 0 and (cwd.len > 256 or cwd[0] != '/' or
            std.mem.indexOfScalar(u8, cwd, 0) != null)) return error.InvalidWorkingDirectory;
        if (fixture) |kind| {
            const required: mounts.Plan = if (kind == .build or kind == .edits) .build else .source;
            if (plan != required or connected) return error.BadMount;
        }
        if (self.scheduled and plan == .empty) return error.BadMount;
        if (connected and (!self.network or plan != .build)) return error.UnsupportedNetwork;
        var detached: Detached = if (image_run)
            try Detached.init(request.path, value.Image)
        else
            .{};
        const Policy = @import("restart.zig");
        detached.policy = Policy.fromWire(host.RestartPolicy orelse .{}) catch
            return respond(fd, "400 Bad Request", "{\"message\":\"invalid restart policy\"}");
        if (detached.policy.mode != .no) {
            if (self.pool == null or !image_run or host.AutoRemove or value.Tty or
                value.OpenStdin or value.AttachStdin)
                return respond(fd, "400 Bad Request", "{\"message\":\"restart requires a detached pool container without auto-remove\"}");
            for (selected.slice()) |v| {
                if (v.source != .guest and v.source != .volume and v.source != .live) return error.RestartNeedsLiveProject;
            }
        }
        detached.tty = value.Tty;
        detached.read_only_root = host.ReadonlyRootfs;
        detached.private_tmp = private_tmp;
        detached.setMounts(selected.slice());
        detached.pid_peer = peer;
        detached.host_pid = host_pid;
        detached.explicit_private_pid = std.mem.eql(u8, host.PidMode, "private");
        detached.open_stdin = value.OpenStdin or value.AttachStdin;
        const container_name = detached.name[0..detached.name_len];
        if (value.WickCompose) |owner| {
            if (self.pool == null or !image_run) return error.RequiresPair;
            detached.identity = try compose.Identity.init(owner, container_name);
        }
        if (value.WickCompose) |owner| {
            if (!private and owner.network.len != 0) return error.InvalidNetworkName;
        }
        // A pool has one Linux bridge. Check membership on create even if
        // another client changed the pool since the planner's snapshot.
        if (private) for (self.pool.?.all()) |sibling| {
            if (sibling == self or sibling.state == .empty or !sibling.detached.private) continue;
            if (!compose.compatible(value.WickCompose, sibling.detached.identity.get())) {
                return respond(fd, "409 Conflict", "{\"message\":\"network in use or alias taken\"}");
            }
        };
        if (!image_run and extra_hosts.len != 0) return error.UnsupportedFixture;
        detached.extra_hosts = try @import("extra_hosts.zig").Stored.init(extra_hosts, private);
        defer detached.clearMetadata();
        detached.labels = try @import("labels.zig").Stored.create(detached.identity, value.Labels, container_name);
        const predecessor = try self.replacedService(&detached);
        if (self.pool) |pool| {
            var ports = bindings.len;
            var counted_vip = false;
            for (pool.all()) |sibling| {
                if (sibling == predecessor) continue;
                if (sibling == self or sibling.state == .empty or sibling.state == .exited) continue;
                if (sibling.sharesEndpoint(value.WickCompose, value.WickVIP, bindings)) continue;
                if (bindings.conflicts(&sibling.bindings) or (value.WickVIP != 0 and sibling.vip_port != 0))
                    return respond(fd, "409 Conflict", "{\"message\":\"service endpoint in use\"}");
                if (sibling.vip_port != 0) {
                    if (counted_vip) continue;
                    counted_vip = true;
                }
                ports += sibling.bindings.len;
            }
            if (ports > publish.per_pool)
                return respond(fd, "409 Conflict", "{\"message\":\"too many published ports\"}");
        }
        // Compose supplies the final alias even during temporary creation.
        const canonical = if (predecessor) |old|
            old.detached.name[0..old.detached.name_len]
        else
            container_name;
        const alias = if (external)
            try self.pool.?.bridge.service(value.Labels, value.NetworkingConfig, canonical)
        else if (value.WickCompose) |o| o.service else container_name;
        const service_name = if (private) alias else "";
        if (private and !@import("discovery.zig").valid(service_name))
            return respond(fd, "400 Bad Request", "{\"message\":\"wick requires a DNS label as container name\"}");
        detached.private = private;
        // Full IDs and the prefix printed by docker ps must never be
        // reinterpreted as a name belonging to a later container.
        if (self.serving() and reservedName(detached.name[0..detached.name_len])) {
            return error.ReservedName;
        }
        const next = if (self.pool != null)
            slots.id(self.index)
        else if (self.number == '9') '1' else self.number + 1;
        try self.assignId(next);
        if (image_run) {
            if (plan != .empty or connected) return error.BadMount;
            const store = self.image_store orelse return error.MissingStore;
            const dir = self.image_stage.?;
            if (self.serving()) {
                const digest = store.resolve(value.Image) catch |err| {
                    if (err == error.FileNotFound)
                        return respond(fd, "404 Not Found", "{\"message\":\"No such image\"}");
                    return err;
                };
                if (self.pool) |pool| {
                    if (self.preparation != null) {
                        if (!self.imageBase().matches(digest)) return error.ImageChanged;
                    } else {
                        const catalog = &self.primary().volume_store;
                        const exclusive = catalog.requiresReservation(selected.slice());
                        if (!pool.admits(exclusive)) {
                            return respond(fd, "409 Conflict", "{\"message\":\"preparation busy\"}");
                        }
                        self.base_index = pool.selectBase(digest) catch
                            return respond(fd, "409 Conflict", "{\"message\":\"all image bases pinned\"}");
                        if (!self.imageBase().matches(digest)) {
                            self.preparation = .{
                                .fd = fd,
                                .digest = digest,
                                .exclusive = exclusive,
                                .name = detached.name,
                                .name_len = detached.name_len,
                            };
                            return;
                        }
                    }
                } else try store.prepare(dir, digest, &self.prepared);
            }
            // Preparation may defer this request. Decode only on the final pass.
            var pending: ?*@import("runtime_secrets.zig").Packet = null;
            defer if (pending) |packet| packet.destroy();
            if (value.WickSecrets) |encoded| {
                pending = try std.heap.page_allocator.create(@import("runtime_secrets.zig").Packet);
                try pending.?.decode(encoded, secret_conflict);
            }
            const primary_server = self.primary();
            const memory = primary_server.guest_bytes;
            const a = config.arena.allocator();
            const info: ?@import("monitor/api.zig").Row = if (monitored and !observer) .{
                .id = &self.identity,
                .name = try std.fmt.allocPrint(a, "/{s}", .{detached.name[0..detached.name_len]}),
                .digest = try std.fmt.allocPrint(a, "sha256:{s}", .{self.imageBase().digest.?}),
                .image = value.Image,
                .labels = try @import("monitor/metadata.zig").labels(a, value.WickCompose.?, value.Labels orelse .{ .object = .empty }),
                .memory = if (limits.memory_bytes == 0) memory else @min(memory, limits.memory_bytes),
                .pids = limits.pids orelse 0,
                .cpus = primary_server.guest_cpus,
            } else null;
            store.stageMounted(
                dir,
                value.Image,
                .{
                    .monitor = info,
                    .cmd = args,
                    .policy = detached.policy,
                    // Retain only reusable pool roots. A PID joiner cannot
                    // safely follow its owner into a new namespace.
                    .retain_root = self.pool != null and !host.AutoRemove and peer == null and
                        (!detached.project or self.project.?.shared()),
                    .user = value.User,
                    .stored_user = &detached.user,
                    .stored_command = &detached.command,
                    .extra_hosts = extra_hosts,
                    .vip_port = value.WickVIP,
                    .bindings = bindings.slice(),
                    .probe = value.Healthcheck,
                    .resolved = if (self.pool != null) &detached.probe else null,
                    .env = value.Env orelse &.{},
                    .entrypoint = value.Entrypoint,
                    .read_only_root = detached.read_only_root,
                    .private_tmp = private_tmp,
                    .clear_cmd = value.WickCompose != null and value.Cmd != null,
                },
                selected.slice(),
                limits,
                cwd,
                service_name,
                self.index,
                if (self.serving()) self.imageBase() else null,
            ) catch |err| {
                if (err == error.FileNotFound)
                    return respond(fd, "404 Not Found", "{\"message\":\"No such image\"}");
                return err;
            };
            self.secrets = pending;
            pending = null;
            self.staged = true;
        }
        errdefer self.clearStage();
        const pending = try self.primary().volume_store.mountAll(fd, selected.slice());
        if (pending) {
            self.primary().volume_store.slot_index = self.index;
        } else try self.created(fd);
        self.execution = .{};
        self.detached.logs.clear();
        std.debug.assert(self.detached.labels.json.len == 0);
        self.detached = detached;
        detached.extra_hosts = .{};
        detached.labels = .{};
        detached.command = "";
        self.detached.limits = limits;
        self.online = online;
        self.bindings = bindings;
        self.vip_port = value.WickVIP;
        if (image_run)
            self.detached.created_s = std.Io.Clock.real.now(self.image_store.?.io).toSeconds();
        self.exit_code = 0;
        self.fixture = fixture;
        self.plan = plan;
        self.connected = connected;
        self.automatic = value.HostConfig.AutoRemove;
        self.number = next;
        self.state = .created;
        return;
    }

    if (self.detached.enabled and self.state != .empty and std.mem.startsWith(u8, path, "/exec/"))
        return self.execution.handle(self, fd, request, path);
    var buffer: [128]u8 = undefined;
    const base = try std.fmt.bufPrint(&buffer, "/containers/{s}", .{&self.identity});
    const short = base[0 .. "/containers/".len + 12];
    const suffix = if (std.mem.startsWith(u8, path, base))
        path[base.len..]
    else if (self.serving() and std.mem.startsWith(u8, path, short) and
        (path.len == short.len or path[short.len] == '/'))
        path[short.len..]
    else
        self.detached.matches(path);
    if (self.state != .empty and suffix != null) {
        const action = suffix.?;
        if (post and std.mem.eql(u8, action, "/wick-health")) {
            if (self.state != .running or self.detached.probe.len == 0)
                return respond(fd, "409 Conflict", "{}");
            return self.detached.waitHealthy(fd);
        }
        if (self.detached.enabled and post and std.mem.eql(u8, action, "/exec"))
            return self.execution.create(self, fd, request.body);
        if (post and std.mem.eql(u8, action, "/rename"))
            return self.finishReplacement(fd, request.path);
        const starting = post and std.mem.eql(u8, action, "/start");
        const restarting = post and std.mem.eql(u8, action, "/restart");
        if ((starting or restarting) and self.detached.labels.external == .replacement)
            return respond(fd, "409 Conflict", "{\"message\":\"replacement pending rename\"}");
        const resume_root = self.state == .exited and (starting or restarting);
        if (resume_root and !self.root_saved)
            return respond(fd, "409 Conflict", "{\"message\":\"no retained container root\"}");
        if (resume_root and restarting) _ = try Detached.graceSeconds(request.path);
        if (starting and self.state == .running) return respond(fd, "304 Not Modified", "");
        const lifecycle = !resume_root and (self.detached.enabled or (self.serving() and self.state != .running));
        if (lifecycle and try self.detached.handle(self, fd, request, &self.identity, action)) {
            return;
        }
        if (self.serving() and self.state == .created and action.len == 0 and
            std.mem.eql(u8, request.method, "DELETE"))
        {
            self.markExited(125);
            try self.finishClients();
            self.releaseSlot();
            return respond(fd, "204 No Content", "");
        }
        if (post and std.mem.eql(u8, action, "/attach") and
            (self.state == .created or (self.scheduled and self.state == .running)) and
            self.attached < 0)
        {
            if (self.detached.policy.mode != .no)
                return respond(fd, "409 Conflict", "{\"message\":\"restart requires detached mode\"}");
            if (self.primary().streams) {
                // Darwin sys/socket.h (macOS 27.2 SDK). Absorb several
                // transfers while the peer drains a previous packet.
                const size: c_int = 4 * @import("stream_wire.zig").capacity;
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
            const upgrade = "HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Type: application/vnd.docker.";
            try send(fd, if (self.detached.tty) upgrade ++ "raw-stream\r\n\r\n" else upgrade ++ "multiplexed-stream\r\n\r\n");
            self.attached = fd;
            return;
        }
        if (post and std.mem.eql(u8, action, "/wait")) {
            if (self.detached.enabled and self.state == .exited) {
                const body = try std.fmt.bufPrint(&buffer, "{{\"StatusCode\":{d}}}\n", .{self.exit_code});
                return respond(fd, "200 OK", body);
            }
            // CLI 29.10 registers a next-exit waiter even for run -d.
            // Reserve one more connection for a concurrent docker wait.
            const slot = if (self.detached.enabled) &self.detached.wait_fd else &self.waiting;
            if (slot.* >= 0)
                return respond(fd, "409 Conflict", "{\"message\":\"already waiting\"}");
            try send(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
                "Connection: close\r\n\r\n");
            slot.* = fd;
            return;
        }
        if ((starting and self.state == .created) or resume_root) {
            if (self.detached.pid_peer) |peer| {
                const target = self.pool.?.all()[peer.index];
                if (target.state != .running or target.detached.restarting or !std.mem.eql(u8, &target.identity, &peer.id))
                    return respond(fd, "409 Conflict", "{\"message\":\"PID namespace owner changed\"}");
            }
            if (self.detached.project and self.writeback != null and self.writeback.?.initial)
                return respond(fd, "409 Conflict", "{\"message\":\"sync workspace first\"}");
            // Pool services always use the acknowledged binary log path.
            // The attach socket is an optional subscriber, independent of wait.
            const supervised = self.staged and (self.pool != null or self.attached < 0);
            if (self.detached.project and !self.project.?.shared() and self.project.?.access.load(.acquire) != 0)
                return respond(fd, "409 Conflict", "{\"message\":\"project already mounted\"}");
            if (try self.awaitWorkspace(fd)) return;
            if (supervised and self.inputs != null) return error.RequiresListener;
            if (resume_root and self.bindings.len != 0) {
                for (self.pool.?.all()) |other| {
                    if (other == self or other.state == .empty or other.state == .exited) continue;
                    if (other.sharesEndpoint(self.detached.identity.get(), self.vip_port, self.bindings)) continue;
                    if (self.bindings.conflicts(&other.bindings))
                        return respond(fd, "409 Conflict", "{\"message\":\"port in use\"}");
                }
            }
            const start_network = Nat != void and self.online and !self.lose_exit and
                !self.hasPublisher();
            if (Nat != void and start_network) {
                self.nat.?.acquire(self.bindings, self.pool != null) catch {
                    if (resume_root)
                        return respond(fd, "409 Conflict", "{\"message\":\"network start failed\"}");
                    self.markExited(125);
                    try self.finishClients();
                    self.releaseSlot();
                    const body = "{\"message\":\"network start failed\"}";
                    return respond(fd, "500 Internal Server Error", body);
                };
            }
            errdefer if (Nat != void and start_network) self.nat.?.release(self.bindings);
            try respond(fd, "204 No Content", "");
            if (self.detached.project) {
                self.primary().project_users.update(self.project.?, self.detached.read_only, true);
            }
            if (resume_root) {
                self.detached.health_state = .{};
                self.detached.attach = .{};
                self.detached.attach_stdin = false;
                self.detached.attach_stdout = false;
                self.detached.attach_stderr = false;
                self.execution.last_started = 0;
                self.exit_code = 0;
            }
            if (self.primary().streams and (self.attached >= 0 or self.detached.tty)) {
                const input = self.detached.attach_stdin;
                self.detached.attach.mode = if (self.detached.tty)
                    (if (input) .interactive else .tty)
                else if (input) .duplex else .output;
            }
            if (self.primary().streams and self.detached.attach.mode == .none)
                self.detached.attach.mode = .logs;
            self.detached.started_ns = c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
            self.start_pending = self.pool != null;
            self.detached.enabled = supervised;
            self.state = .running;
            return;
        }
        if (std.mem.eql(u8, request.method, "DELETE") and action.len == 0 and
            self.state == .exited)
        {
            self.detached.logs.clear();
            self.releaseSlot();
            return respond(fd, "204 No Content", "");
        }
    }
    try respond(fd, "404 Not Found", "{\"message\":\"unknown fixture or endpoint\"}");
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
        respond(fd, "400 Bad Request", "{\"message\":\"invalid request\"}") catch |err| {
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

fn clearStage(self: *Server) void {
    if (self.secrets) |packet| packet.destroy();
    self.secrets = null;
    if (!self.staged) return;
    const io = self.image_store.?.io;
    const dir = self.image_stage.?;
    dir.deleteFile(io, @import("launch.zig").paths[self.index]) catch |err| {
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
                if (self.detached.control_fd < 0 or self.detached.pending_control or data.len != 1 or
                    (data[0] != '+' and data[0] != '!')) return error.BadGuestFrame;
                self.detached.completeControl(data[0] == '+');
                output[0..6].* = .{ '1', ' ', 'A', ' ', self.number, '\n' };
                return 6;
            },
            'P' => {
                if (self.pool == null) return error.BadGuestFrame;
                try self.detached.policyFrame(self, data);
                self.pool.?.events.publish(self);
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
                    if (old != self.detached.health_state.Status) pool.events.publish(self);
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
                    self.detached.pid_peer != null)) return error.BadGuestFrame;
                self.exit_code = try self.detached.exitStatus(data[0 .. data.len - @intFromBool(retained)], self.pool != null);
                self.root_saved = retained;
            },
            else => return error.BadGuestFrame,
        }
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
    if (self.detached.wait_fd >= 0) {
        self.waiting = self.detached.wait_fd;
        self.detached.wait_fd = -1;
        try self.replyWait();
    }
}

pub fn markExited(self: *Server, code: u8) void {
    const attach = &self.detached.attach;
    if (attach.total >= 16 * 1024 * 1024)
        std.log.info("attach bytes={d} requests={d} retries={d}", .{ attach.total, attach.requests, attach.retries });
    self.detached.attach.clear();
    self.detached.completeControl(false);
    self.detached.paused = false;
    self.detached.guest_pid = 0;
    self.detached.restarting = false;
    self.detached.logs.finish();
    self.detached.stats.cancel();
    self.detached.endHealth(false);
    self.refresh = .idle;
    self.refresh_failures = 0;
    if (self.state == .running and self.detached.project) {
        self.primary().project_users.update(self.project.?, self.detached.read_only, false);
    }
    self.execution.finish(self, 125);
    if (Nat != void and self.online and !self.lose_exit and self.state == .running and !self.hasPublisher()) {
        if (self.nat) |nat| nat.release(self.bindings);
    }
    if (!self.root_saved) self.clearStage();
    self.exit_code = code;
    self.plan = .empty;
    self.connected = false;
    close(self.attached);
    self.attached = -1;
    self.state = .exited;
}

pub fn replyWait(self: *Server) !void {
    std.debug.assert(self.waiting >= 0 and self.state == .exited);
    var buffer: [64]u8 = undefined;
    const body = try std.fmt.bufPrint(&buffer, "{{\"StatusCode\":{d}}}\n", .{self.exit_code});
    send(self.waiting, body) catch |err| if (self.replay) return err;
    close(self.waiting);
    self.waiting = -1;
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
    _ = Detached;
    _ = @import("Nat.zig");
    _ = @import("pull.zig");
}
test {
    _ = @import("workspace_probe.zig");
    _ = @import("replica.zig");
    _ = @import("disk_wire.zig");
    _ = Workspace;
    _ = Writeback;
    _ = @import("checkpoint.zig");
    _ = @import("rootfs.zig");
    _ = @import("isolation.zig");
}

test "lost guest retires staged image even after both clients disconnect" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = @import("launch.zig").path;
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

test "PID joins pin one running owner in the same project" {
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
    try t.expectEqual(1, peer.index);
    try t.expectEqualSlices(u8, &target.identity, &peer.id);
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(null, name));
    try t.expectError(error.PidOwnerRequired, requester.pidPeer(owner, name));
    caller.project = "elsewhere";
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
