// Docker Engine v1.52 ContainerCreate.Labels, ContainerList.Labels and
// ContainerInspect.Config.Labels. The engine owns the Compose namespace.
const std = @import("std");
const dependency = @import("../compose/dependency_label.zig");
const wire = @import("../compose/wire.zig");
const Map = std.json.ObjectMap;
const Str = []const u8;

pub const bytes_max = 4096;
pub const count_max = 128;
const stored_max = bytes_max + wire.ProjectSource.bytes_max + dependency.max_bytes + 704;
// The event adds timestamps, IDs, action, name and two image references.
pub const event_max = stored_max + 2048;
// A single Darwin page per small label map would dominate dense pools.
const storage = std.heap.smp_allocator;

pub fn validate(map: Map) !void {
    return validateMap(map, false);
}

// Validate client input before sending it to the engine. The engine
// separately verifies external Compose identity against the container name.
pub fn validateInput(map: Map) !void {
    return validateMap(map, true);
}

fn validateMap(map: Map, external: bool) !void {
    if (map.count() > count_max) return error.TooManyLabels;
    for (map.keys(), map.values()) |key, value| {
        if (key.len == 0 or std.mem.findAny(u8, key, "=\x00\r\n") != null)
            return error.InvalidLabelKey;
        if (!external and std.mem.startsWith(u8, key, "com.docker.compose.")) return error.ReservedLabel;
        if (value != .string or std.mem.findScalar(u8, value.string, 0) != null)
            return error.InvalidLabelValue;
    }
    var bytes: [bytes_max]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    const labels = std.json.Value{ .object = map };
    std.json.Stringify.value(labels, .{}, &out) catch return error.LabelsTooLarge;
}

// Docker Compose 5.8.1 service labels. Check the complete service identity
// against the requested name, but never populate WickCompose from labels.
const External = enum { none, service, replacement };
pub const replacement_prefix = 13;

fn validateExternal(map: Map, name: Str, display: *wire.Identity) !External {
    const prefix = "com.docker.compose.";
    const project = map.get(prefix ++ "project") orelse return error.ReservedLabel;
    const service = map.get(prefix ++ "service") orelse return error.ReservedLabel;
    const number = map.get(prefix ++ "container-number") orelse return error.ReservedLabel;
    const oneoff = map.get(prefix ++ "oneoff") orelse return error.ReservedLabel;
    if (!std.mem.eql(u8, oneoff.string, "False")) return error.ReservedLabel;
    if (number.string.len == 0 or number.string[0] == '0') return error.InvalidReplicaNumber;
    for (number.string) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidReplicaNumber;
    const owner = wire.Owner{
        .project = project.string,
        .service = service.string,
        .number = try std.fmt.parseInt(u16, number.string, 10),
        .hash = map.get(prefix ++ "config-hash").?.string,
    };
    var buffer: [64]u8 = undefined;
    const canonical = try owner.name(&buffer);
    display.* = try wire.Identity.init(owner, canonical);
    if (std.mem.eql(u8, canonical, name)) return .service;
    // Compose 5.8.1 stages <old short ID>_<canonical name> before removal.
    // Server checks the prefix against the previous generation in this pool.
    if (name.len <= replacement_prefix or name[12] != '_') return error.ReservedLabel;
    if (!std.mem.eql(u8, canonical, name[replacement_prefix..])) return error.ReservedLabel;
    for (name[0..12]) |ch| if (!std.ascii.isHex(ch)) return error.ReservedLabel;
    return .replacement;
}

// Engine v1.52 ContainerList, NetworkList and VolumeList. Docker Compose
// 5.8.1 sends label predicates as a set. Docker CLI also uses arrays.
const List = @import("list_filters.zig");
pub const Query = struct {
    all: bool = false,
    limit: ?usize = null,
    extra: List = .{},
    statuses: std.EnumSet(Status) = .empty,

    predicates: [32]Str = undefined,
    count: usize = 0,

    pub fn includes(self: *const Query, state: Str, running: bool) bool {
        if (self.statuses.count() == 0) return self.all or self.limit != null or running;
        return self.statuses.contains(std.meta.stringToEnum(Status, state) orelse return false);
    }

    pub fn parse(arena: std.mem.Allocator, path: Str) !Query {
        return parseFor(arena, path, .volumes);
    }
    const Status = enum { created, running, paused, restarting, exited, removing, dead };
    pub fn parseFor(arena: std.mem.Allocator, path: Str, resource: enum { containers, networks, volumes }) !Query {
        var result = Query{};
        const at = std.mem.indexOfScalar(u8, path, '?') orelse return result;
        var seen = false;
        var fields = std.mem.splitScalar(u8, path[at + 1 ..], '&');
        while (fields.next()) |field| {
            if (!result.all and std.mem.eql(u8, field, "all=1")) {
                result.all = true;
                continue;
            }
            if (resource == .containers) {
                // ContainerList size is validated separately before selecting slots.
                if (std.mem.startsWith(u8, field, "size=")) continue;
                if (std.mem.cutPrefix(u8, field, "limit=")) |value| {
                    if (result.limit != null) return error.UnsupportedListFilter;
                    result.limit = std.fmt.parseInt(usize, value, 10) catch
                        return error.UnsupportedListFilter;
                    if (result.limit == 0) return error.UnsupportedListFilter;
                    continue;
                }
            }
            const raw = std.mem.cutPrefix(u8, field, "filters=") orelse return error.UnsupportedListFilter;
            if (seen or raw.len > bytes_max) return error.UnsupportedListFilter;
            const buffer = try arena.dupe(u8, raw);
            std.mem.replaceScalar(u8, buffer, '+', ' ');
            const data = std.Uri.percentDecodeInPlace(buffer);
            seen = true;
            const filters = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
            if (filters != .object or filters.object.count() == 0) return error.UnsupportedListFilter;
            for (filters.object.keys(), filters.object.values()) |key, values| {
                const kind = std.meta.stringToEnum(List.Kind, key) orelse return error.UnknownField;
                if (kind != .label) switch (resource) {
                    .containers => {},
                    .networks => if (kind != .id and kind != .name) return error.UnknownField,
                    .volumes => return error.UnknownField,
                };
                try result.collect(values, kind);
            }
        }
        return result;
    }

    pub fn collect(self: *Query, values: std.json.Value, kind: List.Kind) !void {
        switch (values) {
            .object => |set| {
                if (set.count() == 0) return error.UnsupportedListFilter;
                for (set.keys(), set.values()) |key, value| {
                    if (value != .bool or !value.bool) return error.UnsupportedListFilter;
                    try self.addFilter(key, kind);
                }
            },
            .array => |items| {
                if (items.items.len == 0) return error.UnsupportedListFilter;
                for (items.items) |item| {
                    if (item != .string) return error.UnsupportedListFilter;
                    try self.addFilter(item.string, kind);
                }
            },
            else => return error.UnsupportedListFilter,
        }
    }

    fn addFilter(self: *Query, key: Str, kind: List.Kind) !void {
        if (kind == .label) return self.add(key);
        if (kind != .status) return self.extra.add(kind, key);
        self.statuses.insert(std.meta.stringToEnum(Status, key) orelse return error.UnsupportedListFilter);
    }

    fn add(self: *Query, predicate: Str) !void {
        if (self.count == self.predicates.len or predicate.len == 0 or predicate[0] == '=')
            return error.UnsupportedListFilter;
        self.predicates[self.count] = predicate;
        self.count += 1;
    }

    pub fn matches(self: *const Query, stored: Stored, identity: wire.Identity) !bool {
        if (self.count == 0) return true;
        if (stored.json.len == 0 and identity.get() == null) return false;
        // Bound scratch lifetime to a single slot even in a full pool.
        var arena = std.heap.ArenaAllocator.init(storage);
        defer arena.deinit();
        const allocator = arena.allocator();
        const json = if (stored.json.len != 0) stored.json else try std.json.Stringify.valueAlloc(allocator, identity, .{});
        const map = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        for (self.predicates[0..self.count]) |predicate| {
            const key = std.mem.sliceTo(predicate, '=');
            const value = map.object.get(key) orelse return false;
            if (key.len < predicate.len and !std.mem.eql(u8, value.string, predicate[key.len + 1 ..]))
                return false;
        }
        return true;
    }
};

// OCI v1.1.1 config.md Labels and Moby v28.5.1 daemon/commit.go
// merge. Only the explicit request may supply Compose identity metadata.
// Borrowed during synchronous staging. The slot retains only encoded JSON.
pub const Create = struct {
    destination: *Stored,
    identity: *const wire.Identity,
    input: ?std.json.Value = null,
    name: Str = "",
    source: ?wire.ProjectSource = null,
    deps: ?Str = null,
    optional_dependencies: ?dependency.Mask = null,

    pub fn save(self: Create, input: ?std.json.Value) !void {
        if (self.optional_dependencies) |mask| try dependency.validateMask(self.deps orelse return error.InvalidDependencyLabel, mask);
        var next = try Stored.withMetadata(self.identity.*, input, self.name, self.source, self.deps);
        next.optional_dependencies = self.optional_dependencies;
        self.destination.clear();
        self.destination.* = next;
    }

    pub fn inherit(self: Create, image: ?std.json.Value) !void {
        const defaults = image orelse return;
        if (defaults != .object) return error.InvalidLabels;
        if (defaults.object.count() == 0) return;
        var arena = std.heap.ArenaAllocator.init(storage);
        defer arena.deinit();
        const a = arena.allocator();
        const explicit = self.input orelse std.json.Value{ .object = .empty };
        if (explicit != .object) return error.InvalidLabels;
        var merged = try explicit.object.clone(a);
        for (defaults.object.keys(), defaults.object.values()) |key, value| {
            if (std.mem.startsWith(u8, key, "com.docker.compose.") or merged.contains(key)) continue;
            if (merged.count() >= count_max) return error.TooManyLabels;
            try merged.putNoClobber(a, key, value);
        }
        if (merged.count() != explicit.object.count()) try self.save(.{ .object = merged });
    }
};

// Never retain a borrowed request slice or allocate
// for an unlabeled slot. The complete object includes the verified owner.
pub const Stored = struct {
    external: External = .none,
    has_dependencies: bool = false,
    optional_dependencies: ?dependency.Mask = null,
    display: wire.Identity = .{},
    json: Str = "",

    pub fn init(identity: wire.Identity, input: ?std.json.Value) !Stored {
        return create(identity, input, "");
    }

    pub fn create(identity: wire.Identity, input: ?std.json.Value, name: Str) !Stored {
        return withSource(identity, input, name, null);
    }

    pub fn withSource(identity: wire.Identity, input: ?std.json.Value, name: Str, source: ?wire.ProjectSource) !Stored {
        return withMetadata(identity, input, name, source, null);
    }

    pub fn withMetadata(identity: wire.Identity, input: ?std.json.Value, name: Str, source: ?wire.ProjectSource, deps: ?Str) !Stored {
        if (deps) |text| {
            if (identity.get() == null) return error.ReservedLabel;
            try dependency.validate(text);
        }
        if (source) |meta| {
            if (identity.get() == null) return error.ReservedLabel;
            try meta.validate();
        }
        const value = input orelse std.json.Value{ .object = .empty };
        if (value != .object) return error.InvalidLabels;
        if (value.object.count() == 0 and source == null and deps == null) return .{};
        const external = identity.get() == null and name.len != 0 and
            value.object.contains("com.docker.compose.config-hash");
        try validateMap(value.object, external);
        var display: wire.Identity = .{};
        const kind = if (external) try validateExternal(value.object, name, &display) else .none;
        var bytes: [stored_max]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        var writer = std.json.Stringify{ .writer = &out };
        try writer.beginObject();
        if (identity.get()) |owner| try owner.writeLabelFields(&writer);
        if (deps) |text| {
            try writer.objectField(dependency.key);
            try writer.write(text);
        }
        if (source) |meta| {
            try writer.objectField(wire.ProjectSource.files_label);
            try writer.write(meta.files);
            try writer.objectField(wire.ProjectSource.directory_label);
            try writer.write(meta.directory);
        }
        for (value.object.keys(), value.object.values()) |key, entry| {
            try writer.objectField(key);
            try writer.write(entry.string);
        }
        try writer.endObject();
        return .{ .has_dependencies = deps != null and deps.?.len != 0, .external = kind, .display = display, .json = try storage.dupe(u8, out.buffered()) };
    }

    // Engine v1.52 VolumeCreate labels describe disk metadata only.
    pub fn volume(input: ?std.json.Value) !Stored {
        const value = input orelse return .{};
        if (value != .object) return error.InvalidLabels;
        if (value.object.count() == 0) return .{};
        try validateMap(value.object, true);
        var bytes: [@import("../volumes/volume_wire.zig").maximum]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        std.json.Stringify.value(value, .{}, &out) catch return error.LabelsTooLarge;
        return .{ .json = try storage.dupe(u8, out.buffered()) };
    }

    pub fn clear(self: *Stored) void {
        if (self.json.len != 0) storage.free(self.json);
        self.* = .{};
    }

    pub fn view(self: Stored, identity: wire.Identity) View {
        return .{ .json = self.json, .identity = identity };
    }
};

pub const View = struct {
    json: Str,
    identity: wire.Identity,

    pub fn jsonStringify(self: View, writer: *std.json.Stringify) !void {
        if (self.json.len == 0) return self.identity.jsonStringify(writer);
        try writer.beginWriteRaw();
        try writer.writer.writeAll(self.json);
        writer.endWriteRaw();
    }
};

test "raw create labels cannot replace Compose identity or exceed response budgets" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const identity: wire.Identity = .{};
    var map: Map = .empty;
    try map.put(allocator, "com.docker.compose.service", .{ .string = "fake" });
    try t.expectError(error.ReservedLabel, Stored.init(identity, .{ .object = map }));
    map.clearRetainingCapacity();
    try map.put(allocator, "nested", .{ .object = .empty });
    try t.expectError(error.InvalidLabelValue, Stored.init(identity, .{ .object = map }));
    const large: [bytes_max]u8 = @splat('x');
    try map.put(allocator, "nested", .{ .string = &large });
    try t.expectError(error.LabelsTooLarge, Stored.init(identity, .{ .object = map }));
    map.clearRetainingCapacity();
    for (0..count_max + 1) |i| {
        const key = try std.fmt.allocPrint(allocator, "l{d}", .{i});
        try map.put(allocator, key, .{ .string = "" });
    }
    try t.expectError(error.TooManyLabels, Stored.init(identity, .{ .object = map }));
}

test "serialized labels outlive create input and clear on repeated teardown" {
    const t = std.testing;
    var labels = blk: {
        var input = std.heap.ArenaAllocator.init(t.allocator);
        defer input.deinit();
        var map: Map = .empty;
        const value = try input.allocator().dupe(u8, "api");
        try map.put(input.allocator(), "tier", .{ .string = value });
        break :blk try Stored.init(.{}, .{ .object = map });
    };
    defer labels.clear();
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, labels.view(.{}), .{});
    defer t.allocator.free(encoded);
    try t.expectEqualStrings("{\"tier\":\"api\"}", encoded);
    labels.clear();
    try t.expectEqual(0, labels.json.len);
}

test "project files require a native identity and survive label serialization" {
    const t = std.testing;
    const name = "trial-api-1";
    const native = try wire.Identity.init(.{
        .project = "trial",
        .service = "api",
        .hash = &@as([64]u8, @splat('b')),
    }, name);
    const meta = wire.ProjectSource{ .files = "/trial/a.yml,/trial/b.yml", .directory = "/trial" };
    try t.expectError(error.ReservedLabel, Stored.withSource(.{}, null, name, meta));
    try t.expectError(error.InvalidLabelValue, Stored.withSource(native, null, name, .{ .files = "a\nb", .directory = "/trial" }));
    const large: [wire.ProjectSource.bytes_max]u8 = @splat('x');
    try t.expectError(error.LabelsTooLarge, Stored.withSource(native, null, name, .{ .files = &large, .directory = "/trial" }));
    const edges = "db:service_healthy:true";
    try t.expectError(error.ReservedLabel, Stored.withMetadata(.{}, null, name, null, edges));
    try t.expectError(error.InvalidDependencyLabel, Stored.withMetadata(native, null, name, null, "bad"));
    var labels = try Stored.withMetadata(native, null, name, meta, edges);
    try t.expect(labels.has_dependencies);
    defer labels.clear();
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, labels.json, .{});
    defer parsed.deinit();
    const fields = parsed.value.object;
    try t.expectEqualStrings(edges, fields.get(dependency.key).?.string);
    try t.expectEqualStrings(meta.files, fields.get(wire.ProjectSource.files_label).?.string);
    try t.expectEqualStrings(meta.directory, fields.get(wire.ProjectSource.directory_label).?.string);
    try t.expectEqualStrings("trial", fields.get("com.docker.compose.project").?.string);
    try t.expectError(error.ReservedLabel, Stored.withSource(native, parsed.value, name, meta));
}

test "Docker Compose service metadata cannot confer native identity or override it" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"com.docker.compose.project":"trial","com.docker.compose.service":"api",
        \\ "com.docker.compose.container-number":"1","com.docker.compose.oneoff":"False",
        \\ "com.docker.compose.config-hash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
    , .{});
    const name = "trial-api-1";
    const native = try wire.Identity.init(.{
        .project = "trial",
        .service = "api",
        .hash = &@as([64]u8, @splat('b')),
    }, name);
    try t.expectError(error.ReservedLabel, Stored.create(native, input, name));
    try t.expectError(error.ReservedLabel, Stored.create(.{}, input, "other-api-1"));
    var external = try Stored.create(.{}, input, name);
    defer external.clear();
    try t.expect(external.external == .service);
    var staged = try Stored.create(.{}, input, "0123456789ab_" ++ name);
    defer staged.clear();
    try t.expect(staged.external == .replacement);
    try t.expectError(error.ReservedLabel, Stored.create(.{}, input, "z123456789ab_" ++ name));
    const query = try Query.parse(a, "?filters={\"label\":{\"com.docker.compose.oneoff=False\":true}}");
    try t.expect(try query.matches(external, .{}));
    try t.expect(!try query.matches(.{}, native));
    const both = try Query.parse(a, "?filters={\"label\":[\"com.docker.compose.project=trial\"]}");
    try t.expect(try both.matches(.{}, native));
    try t.expect(try both.matches(external, .{}));
}

test "container label filters require every predicate and preserve exact values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data: Stored = .{ .json = "{\"tier\":\"a=b c\",\"empty\":\"\"}" };
    const query = try Query.parse(a, "?all=1&filters=%7B%22label%22%3A%7B%22tier%3Da%3Db+c%22%3Atrue%2C%22empty%22%3Atrue%7D%7D");
    try t.expect(query.all);
    try t.expect(try query.matches(data, .{}));
    try t.expect(!try query.matches(.{}, .{}));
    for ([_]Str{ "missing", "tier=a", "empty=1" }) |bad| {
        const path = try std.mem.concat(a, u8, &.{ "?filters={\"label\":[\"tier\",\"", bad, "\"]}" });
        const filter = try Query.parse(a, path);
        try t.expect(!try filter.matches(data, .{}));
    }
    for ([_]Str{
        "?all=1&all=1",                          "?filters={\"label\":[]}",  "?filters={\"label\":[\"=x\"]}",
        "?filters={\"label\":{\"tier\":false}}", "?filters={\"label\":[0]}", "?filters={\"label\":[\"tier\"]}&filters={\"label\":[\"empty\"]}",
    }) |path| try t.expectError(error.UnsupportedListFilter, Query.parse(a, path));
    try t.expectError(error.UnknownField, Query.parse(a, "?filters={\"status\":[\"running\"]}"));
    var full = Query{};
    for (0..full.predicates.len) |_| try full.add("x");
    try t.expectError(error.UnsupportedListFilter, full.add("x"));
}

test "container filters accept arrays and sets without broadening other list routes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "?filters={\"name\":[\"app\",\"job\"],\"id\":{\"abc\":true},\"status\":[\"exited\"]}";
    const query = try Query.parseFor(a, path, .containers);
    try t.expect(query.includes("exited", false));
    try t.expect(!query.includes("running", true));
    try t.expectEqual(3, query.extra.len);
    try t.expectEqual(2, query.extra.required.count());
    try t.expectError(error.UnknownField, Query.parse(a, path));
    for ([_]Str{
        "?filters={\"id\":[\"\"]}",
        "?filters={\"name\":{\"app\":false}}",
        "?filters={\"health\":[\"broken\"]}",
        "?filters={\"since\":[\"a\",\"b\"]}",
        "?filters={\"volume\":[\"data\"]}&filters={\"name\":[\"app\"]}",
    }) |invalid| try t.expectError(error.UnsupportedListFilter, Query.parseFor(a, invalid, .containers));
}

test "ContainerList limit includes stopped containers and respects explicit status" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const limited = try Query.parseFor(a, "?limit=2", .containers);
    try t.expectEqual(@as(?usize, 2), limited.limit);
    try t.expect(limited.includes("created", false));
    const path = "?all=1&limit=1&filters={\"status\":[\"exited\"]}";
    const filtered = try Query.parseFor(a, path, .containers);
    try t.expect(filtered.includes("exited", false));
    try t.expect(!filtered.includes("running", true));
    for ([_]Str{ "?limit=", "?limit=-1", "?limit=0", "?limit=x", "?limit=1&limit=2" }) |bad| {
        try t.expectError(error.UnsupportedListFilter, Query.parseFor(a, bad, .containers));
    }
    try t.expectError(error.UnsupportedListFilter, Query.parse(a, "?limit=1"));
    try t.expectError(error.UnsupportedListFilter, Query.parseFor(a, "?limit=1", .networks));
}

test "image labels cannot replace service labels, project metadata or dependency edges" {
    const t = std.testing;
    const identity = try wire.Identity.init(.{
        .project = "trial",
        .service = "app",
        .hash = &@as([64]u8, @splat('c')),
    }, "trial-app-1");
    var stored: Stored = .{};
    defer stored.clear();
    {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const input = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"tier":"service","empty":""}
        , .{});
        const request = Create{
            .destination = &stored,
            .input = input,
            .identity = &identity,
            .source = .{ .directory = "/project", .files = "/project/compose.yaml" },
            .deps = "db:service_started:true",
            .optional_dependencies = .{ 1, 0, 0, 0 },
        };
        try request.save(input);
        try request.inherit(try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"tier":"image","empty":"image","version":"1.2","com.docker.compose.project":"evil",
            \\ "com.docker.compose.project.working_dir":"/evil","com.docker.compose.depends_on":"evil",
            \\ "com.docker.compose.fake":"fake"}
        , .{}));
        const before = stored.json;
        try t.expectError(error.InvalidLabelValue, request.inherit(try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"nested":{}}
        , .{})));
        try t.expectEqualStrings(before, stored.json);
        var oversized: Map = .empty;
        try oversized.put(a, "long", .{ .string = &@as([bytes_max]u8, @splat('a')) });
        try t.expectError(error.LabelsTooLarge, request.inherit(.{ .object = oversized }));
    }
    try t.expect(stored.has_dependencies);
    try t.expectEqual(@as(u32, 1), stored.optional_dependencies.?[0]);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, stored.json, .{});
    defer parsed.deinit();
    const map = parsed.value.object;
    try t.expectEqualStrings("service", map.get("tier").?.string);
    try t.expectEqualStrings("", map.get("empty").?.string);
    try t.expectEqualStrings("trial", map.get("com.docker.compose.project").?.string);
    try t.expectEqualStrings("/project", map.get(wire.ProjectSource.directory_label).?.string);
    try t.expectEqualStrings("db:service_started:true", map.get(dependency.key).?.string);
    try t.expect(!map.contains("com.docker.compose.fake"));
    var query: Query = .{};
    try query.add("version=1.2");
    try t.expect(try query.matches(stored, identity));
}
