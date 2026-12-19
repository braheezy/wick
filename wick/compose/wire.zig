// Wick pool API v1. GET /wick/compose/v1 reads the pool in one event-loop
// turn. ContainerCreate.WickCompose carries identity, never a host path.
const std = @import("std");
const Str = []const u8;

pub const route = "/wick/compose/v1";
pub const parallel_max = 8;
pub const parallel_default = 4;
pub const slots = @import("../slots.zig").max;
// Per image, two 96-byte components, a colon and a separator.
// Snapshot includes one owned container and one image per slot plus export path.
pub const query_max = images_query.len + slots * 194;
pub const snapshot_max = slots * 1024 + 8192;
pub const images_query = route ++ "?images=";

pub const Image = struct { name: Str, digest: ?Str };

pub const Owner = struct {
    project: Str,
    service: Str,
    number: u16 = 1,
    hash: Str,

    pub fn name(self: Owner, buffer: *[64]u8) !Str {
        if (self.project.len == 0 or !std.ascii.isAlphanumeric(self.project[0])) {
            return error.InvalidProject;
        }
        for (self.project) |ch| {
            if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-' and ch != '_') {
                return error.InvalidProject;
            }
        }
        if (!@import("../discovery.zig").valid(self.service)) return error.InvalidService;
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

pub const Container = struct {
    id: Str,
    name: Str,
    state: enum { created, running, exited },
    owner: ?Owner,
    digest: ?Str,
    private: bool,
    published: bool,
    bindings: []const @import("../publish.zig").Binding = &.{},
    vip: bool = false,
    bound: bool,
};

pub const Snapshot = struct {
    container_labels: bool = false,
    multiple_ports: bool = false,
    multiple_mounts: bool = false,
    live_paths: bool = false,
    service_vip: bool = false,
    runtime_secrets: bool = false,
    parallelism: u8 = 1,
    capacity: u16 = @import("../slots.zig").legacy,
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
    project_len: u8 = 0,
    service_len: u8 = 0,
    bytes: [64]u8 = undefined,
    hash: [64]u8 = undefined,

    pub fn init(owner: Owner, name: Str) !Identity {
        var id: Identity = .{};
        const expected = try owner.name(&id.bytes);
        if (!std.mem.eql(u8, expected, name)) return error.InvalidComposeName;
        id.number = owner.number;
        id.project_len = @intCast(owner.project.len);
        id.service_len = @intCast(owner.service.len);
        @memcpy(&id.hash, owner.hash);
        return id;
    }

    pub fn get(self: *const Identity) ?Owner {
        if (self.project_len == 0) return null;
        return .{
            .number = self.number,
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
    const owner = Owner{ .project = "p", .service = &@as([60]u8, @splat('s')), .hash = &hash };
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
