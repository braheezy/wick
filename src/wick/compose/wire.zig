// Wick pool API v1. GET /wick/compose/v1 reads the pool in one event-loop
// turn. ContainerCreate.WickCompose carries identity, never a host path.
const std = @import("std");
const Str = []const u8;

pub const prepare_route = "/wick/prepare";
pub const route = "/wick/compose/v1";
pub const parallel_max = 8;
pub const parallel_default = 4;
pub const slots = @import("../transport/slots.zig").max;
// Per image, two 96-byte components, a colon and a separator.
// Snapshot includes one owned container and one image per slot plus export path.
pub const query_max = images_query.len + slots * 194;
pub const snapshot_max = slots * (1024 + 96 + layout_max + 32) + 8192;
pub const images_query = route ++ "?images=";

// Wick pool v1. Only running slots appear in this post-start view.
// Creation flags refer to the exact container ID, never to a service name.
pub const resources_query = route ++ "?resources=1";
pub const Volume = struct { name: Str, created: bool };
pub const Active = struct {
    state: enum { running, restarting, exited, created } = .running,
    id: Str,
    bindings: []const @import("../network/publish.zig").Binding,
    network: Str = "",
    layout: Str = "",
    membership: u8 = 1,
    first_member: bool = false,
    volumes: []const Volume = &.{},
};

pub const Image = struct { name: Str, digest: ?Str };

pub const network_max = 128;

pub fn validateNetwork(name: Str) !void {
    if (name.len == 0 or name.len > network_max or !std.ascii.isAlphanumeric(name[0]))
        return error.InvalidNetworkName;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.')
            return error.InvalidNetworkName;
    }
}

// The grant selects who can request VM-wide visibility. A project
// name cannot narrow the Linux process view once granted.
pub fn hostPidAllowed(grant: ?Str, project: ?Str) bool {
    const selected = grant orelse return false;
    if (std.mem.eql(u8, selected, "*")) return true;
    return selected.len != 0 and std.mem.eql(u8, selected, project orelse return false);
}

test "guest PID grants apply only to the selected project unless explicitly global" {
    const expect = std.testing.expect;
    try expect(!hostPidAllowed(null, "trial"));
    try expect(!hostPidAllowed("", ""));
    try expect(!hostPidAllowed("trial", null));
    try expect(!hostPidAllowed("trial", "trial2"));
    try expect(hostPidAllowed("trial", "trial"));
    try expect(hostPidAllowed("*", null));
    try expect(hostPidAllowed("*", "other"));
}

// Compose spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md container_name. Wick slots hold up to 64 bytes.
pub fn validateContainerName(value: Str) !void {
    if (value.len < 2 or value.len > 64 or !std.ascii.isAlphanumeric(value[0]))
        return error.InvalidContainerName;
    for (value) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.')
            return error.InvalidContainerName;
    }
    if (reservedName(value)) return error.ReservedContainerName;
}

pub fn reservedName(value: Str) bool {
    if (value.len != 12 and value.len != 64) return false;
    for (value) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

pub const layout_max = 8 * network_max + 7;

pub const Owner = struct {
    allocation: ?@import("../network/ipam.zig").Request = null,
    layout: Str = "",
    membership: u8 = 1,

    container_name: ?Str = null,
    one_off_service: ?Str = null,
    network: Str = "",
    project: Str,
    service: Str,
    number: u16 = 1,
    hash: Str,

    pub fn validateMode(self: Owner, mode: Str, vip: u16) !void {
        try self.validateLayout();
        if (self.layout.len != 0 and (vip != 0 or !std.mem.eql(u8, mode, "wick"))) return error.InvalidNetworkName;
    }

    pub fn validateLayout(self: Owner) !void {
        if (self.layout.len == 0) {
            if (self.membership != 1) return error.InvalidNetworkName;
            return;
        }
        if (self.layout.len > layout_max or self.membership == 0) return error.InvalidNetworkName;
        var names = std.mem.splitScalar(u8, self.layout, ',');
        var seen: [8]Str = undefined;
        var count: usize = 0;
        while (names.next()) |name_| : (count += 1) {
            if (count >= 8) return error.TooManyNetworks;
            try validateNetwork(name_);
            for (seen[0..count]) |previous| if (std.mem.eql(u8, previous, name_)) return error.DuplicateNetworkName;
            seen[count] = name_;
            if (count == @ctz(self.membership) and !std.mem.eql(u8, name_, self.network)) return error.InvalidNetworkName;
        }
        if (count < 2 or @as(u16, self.membership) >= @as(u16, 1) << @intCast(count)) return error.InvalidNetworkName;
    }

    // Empty on legacy owners and implicit project networks.
    pub fn networkName(self: Owner, buffer: *[network_max]u8) Str {
        if (self.network.len != 0) return self.network;
        // Validated container names fit in 64 bytes, including project.
        return std.fmt.bufPrint(buffer, "{s}_default", .{self.project}) catch unreachable;
    }

    pub fn name(self: Owner, buffer: *[64]u8) !Str {
        // Identity stores the canonical components even for a custom name.
        const generated = try self.canonical(buffer);
        const custom = self.container_name orelse return generated;
        if (self.number != 1) return error.NamedServiceScale;
        try validateContainerName(custom);
        return custom;
    }

    fn canonical(self: Owner, buffer: *[64]u8) !Str {
        try self.validateLayout();
        if (self.network.len != 0) try validateNetwork(self.network);
        if (self.project.len == 0 or !std.ascii.isAlphanumeric(self.project[0])) {
            return error.InvalidProject;
        }
        for (self.project) |ch| {
            if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-' and ch != '_') {
                return error.InvalidProject;
            }
        }
        if (!@import("../network/discovery.zig").valid(self.service)) return error.InvalidService;
        if (self.one_off_service) |service| {
            if (!@import("../network/discovery.zig").valid(service)) return error.InvalidService;
            if (self.number != 1) return error.InvalidReplicaNumber;
        }
        if (self.hash.len != 64) return error.InvalidHash;
        for (self.hash) |ch| if (!std.ascii.isHex(ch)) return error.InvalidHash;
        if (self.number == 0 or self.number > slots) return error.InvalidReplicaNumber;
        return std.fmt.bufPrint(buffer, "{s}-{s}-{d}", .{ self.project, self.service, self.number });
    }

    pub fn writeLabelFields(self: Owner, writer: *std.json.Stringify) !void {
        // Docker Compose 5.8.1 com.docker.compose.container-number label.
        var digits: [5]u8 = undefined;
        const number = std.fmt.bufPrint(&digits, "{d}", .{self.number}) catch unreachable;
        try writer.objectField("com.docker.compose.container-number");
        try writer.write(number);
        try writer.objectField("com.docker.compose.project");
        try writer.write(self.project);
        try writer.objectField("com.docker.compose.service");
        try writer.write(self.service);
        try writer.objectField("com.docker.compose.config-hash");
        try writer.write(self.hash);
    }
};

// Names are case sensitive. DNS aliases are not. Only replicas of the
// same project service may share an alias on the bridge.
pub fn compatible(left: ?Owner, right: ?Owner) bool {
    const a = left orelse return right == null;
    const b = right orelse return false;
    var a_buf: [network_max]u8 = undefined;
    var b_buf: [network_max]u8 = undefined;
    if (a.layout.len != 0 or b.layout.len != 0) {
        if (!std.mem.eql(u8, a.layout, b.layout) or !std.mem.eql(u8, a.project, b.project)) return false;
        if (a.membership & b.membership == 0) return true;
    } else if (!std.mem.eql(u8, a.networkName(&a_buf), b.networkName(&b_buf))) return false;
    if (!std.ascii.eqlIgnoreCase(a.service, b.service)) return true;
    return std.mem.eql(u8, a.project, b.project) and std.mem.eql(u8, a.service, b.service);
}

pub const Container = struct {
    id: Str,
    name: Str,
    state: enum { created, running, exited },
    restarting: bool = false,
    resumable: bool = false,
    owner: ?Owner,
    // Docker Compose label metadata is for ps only. Never reconcile it.
    external: ?Owner = null,
    digest: ?Str,
    private: bool,
    alias: Str = "",
    published: bool,
    bindings: []const @import("../network/publish.zig").Binding = &.{},
    vip: bool = false,
    bound: bool,
};

pub const Snapshot = struct {
    bind_home: ?Str = null,
    restart_policies: bool = false,
    service_pid: bool = false,
    host_pid: ?Str = null,
    image_users: bool = false,
    stop_signals: bool = false,
    capabilities: bool = false,
    shared_project: bool = false,
    named_networks: bool = false,
    eager_images: bool = false,
    multi_bridge: bool = false,
    ipv4_ipam: bool = false,
    shared_network: ?Str = null,
    extra_hosts: bool = false,
    container_labels: bool = false,
    multiple_ports: bool = false,
    multiple_mounts: bool = false,
    live_paths: bool = false,
    service_vip: bool = false,
    monitor: ?[]const u8 = null,
    runtime_secrets: bool = false,
    parallelism: u8 = 1,
    capacity: u16 = @import("../transport/slots.zig").legacy,
    containers: []const Container,
    images: []const Image,
    volumes: bool,
    publish: bool,
    export_path: ?Str,
    writable: bool,
};

// Stored inline because a detached slot outlives its decoded create request.
pub const Identity = struct {
    number: u16 = 1,
    layout: [layout_max]u8 = undefined,
    layout_len: u16 = 0,
    membership: u8 = 1,
    network_len: u8 = 0,
    network: [network_max]u8 = undefined,
    custom_len: u8 = 0,
    custom: [64]u8 = @splat(0),
    project_len: u8 = 0,
    service_len: u8 = 0,
    one_off_service_len: u8 = 0,
    one_off_service: [63]u8 = @splat(0),
    bytes: [64]u8 = undefined,
    hash: [64]u8 = undefined,

    pub fn init(owner: Owner, name: Str) !Identity {
        var id: Identity = .{};
        const expected = try owner.name(&id.bytes);
        if (!std.mem.eql(u8, expected, name)) return error.InvalidComposeName;
        if (owner.container_name) |custom| {
            id.custom_len = @intCast(custom.len);
            @memcpy(id.custom[0..custom.len], custom);
        }
        if (owner.one_off_service) |service| {
            std.debug.assert(service.len <= id.one_off_service.len);
            id.one_off_service_len = @intCast(service.len);
            @memcpy(id.one_off_service[0..service.len], service);
        }
        id.number = owner.number;
        id.membership = owner.membership;
        id.layout_len = @intCast(owner.layout.len);
        @memcpy(id.layout[0..owner.layout.len], owner.layout);
        id.network_len = @intCast(owner.network.len);
        @memcpy(id.network[0..owner.network.len], owner.network);
        id.project_len = @intCast(owner.project.len);
        id.service_len = @intCast(owner.service.len);
        @memcpy(&id.hash, owner.hash);
        return id;
    }

    pub fn get(self: *const Identity) ?Owner {
        if (self.project_len == 0) return null;
        std.debug.assert(self.one_off_service_len <= self.one_off_service.len);
        return .{
            .number = self.number,
            .one_off_service = if (self.one_off_service_len == 0) null else self.one_off_service[0..self.one_off_service_len],
            .layout = self.layout[0..self.layout_len],
            .membership = self.membership,
            .container_name = if (self.custom_len > 0) self.custom[0..self.custom_len] else null,
            .network = self.network[0..self.network_len],
            .project = self.bytes[0..self.project_len],
            .service = self.bytes[self.project_len + 1 ..][0..self.service_len],
            .hash = &self.hash,
        };
    }

    pub fn jsonStringify(self: Identity, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        if (self.get()) |owner| try owner.writeLabelFields(writer);
        try writer.endObject();
    }
};

test "Docker decodes empty container labels as a string map" {
    var bytes: [8]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(Identity{}, .{}, &writer);
    try std.testing.expectEqualStrings("{}", writer.buffered());
}

test "snapshot holds full-length image references and identities at capacity" {
    const component: [96]u8 = @splat('a');
    const image = component ++ ":" ++ component;
    try std.testing.expect(images_query.len + (image.len + 1) * slots <= query_max);

    const hash: [64]u8 = @splat('a');
    const owner = Owner{
        .container_name = &@as([64]u8, @splat('z')),
        .one_off_service = &@as([63]u8, @splat('t')),
        .network = &@as([network_max]u8, @splat('n')),
        .project = "p",
        .service = &@as([60]u8, @splat('s')),
        .hash = &hash,
    };
    var name: [64]u8 = undefined;
    const containers: [slots]Container = @splat(.{
        .id = &hash,
        .name = try owner.name(&name),
        .owner = owner,
        .digest = &hash,
        .state = .running,
        .private = true,
        .published = false,
        .bound = false,
    });
    const images: [slots]Image = @splat(.{ .name = image, .digest = &hash });
    var buffer: [snapshot_max]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(Snapshot{
        .capacity = slots,
        .containers = &containers,
        .images = &images,
        .volumes = true,
        .publish = true,
        .export_path = "/" ++ @as([1023]u8, @splat('x')),
        .writable = false,
    }, .{}, &writer);
}

test "one bridge reserves network names and case insensitive service aliases" {
    const hash: [64]u8 = @splat('a');
    const a = Owner{ .project = "first", .service = "api", .hash = &hash };
    var b = Owner{ .project = "second", .service = "db", .hash = &hash };
    try std.testing.expect(!compatible(a, b));
    try std.testing.expect(!compatible(a, null));
    b.network = "first_default";
    try std.testing.expect(compatible(a, b));
    b.service = "API";
    try std.testing.expect(!compatible(a, b));
    b = a;
    b.number = 2;
    try std.testing.expect(compatible(a, b));
    try std.testing.expectError(error.InvalidNetworkName, validateNetwork("../bad"));
    const long: [network_max + 1]u8 = @splat('n');
    try std.testing.expectError(error.InvalidNetworkName, validateNetwork(&long));
}

test "explicit names retain service identity and cannot override the requested route" {
    const t = std.testing;
    var owner = Owner{ .project = "demo", .service = "search", .hash = &@as([64]u8, @splat('a')) };
    try t.expectError(error.InvalidComposeName, Identity.init(owner, "es"));
    owner.container_name = "es";
    try t.expectError(error.InvalidComposeName, Identity.init(owner, "demo-search-1"));
    const id = try Identity.init(owner, "es");
    const restored = id.get().?;
    try t.expectEqualStrings("demo", restored.project);
    try t.expectEqualStrings("search", restored.service);
    try t.expectEqualStrings("es", restored.container_name.?);
    owner.number = 2;
    try t.expectError(error.NamedServiceScale, Identity.init(owner, "es"));
    for ([_]Str{ "", "-bad", "a/b", "a?b", "a&b", "a%20", &@as([65]u8, @splat('a')) }) |invalid|
        try t.expectError(error.InvalidContainerName, validateContainerName(invalid));
    try t.expectError(error.ReservedContainerName, validateContainerName("123456abcdef"));
}
