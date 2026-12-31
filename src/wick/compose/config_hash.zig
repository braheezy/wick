// Docker Compose v5.8.1 cmd/compose/config.go and pkg/compose/hash.go.
// ServiceHash encodes a service with orchestration-only fields cleared.
// The legacy service field order and nested JSON tags are observable in the digest.
// Nested types follow compose-go v2.17.0 types/{types,develop,healthcheck,envfile}.go.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub fn render(arena: Allocator, services: Map, requested: Str, out: *std.Io.Writer) !void {
    var selected: Map = .empty;
    var names = std.mem.splitScalar(u8, requested, ',');
    var budget = @import("service_pattern.zig"){};
    while (names.next()) |name| {
        if (services.count() == 0 and std.mem.eql(u8, name, "*")) continue;
        try budget.add(arena, &selected, services, name);
    }
    const sorted = try sortedKeys(arena, selected);
    for (sorted) |name| {
        const hash = try digest(arena, services.get(name).?);
        try out.print("{s} {s}\n", .{ name, &std.fmt.bytesToHex(hash, .lower) });
    }
}

pub fn sortedKeys(arena: Allocator, map: Map) ![]Str {
    const keys = try arena.dupe(Str, map.keys());
    std.mem.sort(Str, keys, {}, struct {
        fn less(_: void, a: Str, b: Str) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return keys;
}

const Shape = enum {
    service,
    provider,
    mapping,
    networks,
    network,
    devices,
    device,
    ports,
    port,
    volumes,
    volume,
    bind,
    volume_options,
    tmpfs_options,
    ulimits,
    ulimit,
    secrets,
    secret,
    health,
    env_files,
    env_file,
    develop,
    watch,
    trigger,
    init_hooks,
    hook,

    fn fields(self: Shape) Str {
        return switch (self) {
            .service => "develop annotations attach cap_add cap_drop cgroup_parent cgroup cpu_period cpu_quota cpu_rt_period cpu_rt_runtime cpus cpuset cpu_shares command configs container_name device_cgroup_rules devices dns dns_opt dns_search domainname entrypoint" ++
                " environment env_file expose external_links extra_hosts group_add healthcheck hostname provider image init ipc isolation labels" ++
                " label_file links logging mem_limit mem_reservation memswap_limit mem_swappiness mac_address network_mode networks oom_kill_disable oom_score_adj pid pids_limit platform ports privileged" ++
                " read_only restart secrets security_opt shm_size stdin_open stop_grace_period stop_signal storage_opt sysctls tmpfs tty" ++
                " ulimits use_api_socket user userns_mode uts volumes volumes_from working_dir pre_start post_start pre_stop pull_refresh_after umask per_replica",
            .provider => "type options",
            .network => "aliases driver_opts gw_priority interface_name ipv4_address" ++
                " ipv6_address link_local_ips mac_address priority use_service_name_alias",
            .device => "source target permissions",
            .port => "name mode host_ip target published protocol app_protocol",
            .volume => "type source target read_only consistency bind volume tmpfs image",
            .bind => "selinux propagation create_host_path recursive",
            .volume_options => "labels nocopy subpath",
            .tmpfs_options => "size mode",
            .secret => "source target uid gid mode",
            .health => "test timeout interval retries start_period start_interval disable",
            .env_file => "path required format",
            .develop => "watch",
            .trigger => "path action target exec include ignore initial_sync",
            .ulimit => "soft hard",
            .hook => "command user privileged working_dir environment",
            else => "",
        };
    }

    fn child(self: Shape, key: Str) Shape {
        if (self == .networks) return .network;
        if (self == .ulimits) return .ulimit;
        if (self == .service and std.mem.eql(u8, key, "ulimits")) return .ulimits;
        if (self == .volume) {
            if (std.mem.eql(u8, key, "volume")) return .volume_options;
            if (std.mem.eql(u8, key, "tmpfs")) return .tmpfs_options;
        }
        const shapes = std.StaticStringMap(Shape).initComptime(.{
            .{ "provider", .provider },
            .{ "devices", .devices },
            .{ "networks", .networks },
            .{ "ports", .ports },
            .{ "volumes", .volumes },
            .{ "bind", .bind },
            .{ "secrets", .secrets },
            .{ "healthcheck", .health },
            .{ "env_file", .env_files },
            .{ "develop", .develop },
            .{ "watch", .watch },
            .{ "pre_start", .init_hooks },
            .{ "post_start", .hook },
            .{ "pre_stop", .hook },
            .{ "exec", .hook },
            .{ "configs", .secrets },
        });
        if (self == .mapping) return .mapping;
        return shapes.get(key) orelse .mapping;
    }

    fn element(self: Shape) Shape {
        return switch (self) {
            .devices => .device,
            .ports => .port,
            .volumes => .volume,
            .secrets => .secret,
            .env_files => .env_file,
            .watch => .trigger,
            .init_hooks => .service,
            .hook => .hook,
            else => .mapping,
        };
    }
};

fn project(arena: Allocator, value: Value, shape: Shape, depth: u8) !Value {
    if (depth == 32) return error.TooDeep;
    switch (value) {
        .object => |object| {
            var result: Map = .empty;
            const fields = shape.fields();
            if (fields.len == 0) {
                for (try sortedKeys(arena, object)) |key| {
                    try result.put(arena, key, try project(
                        arena,
                        object.get(key).?,
                        shape.child(key),
                        depth + 1,
                    ));
                }
            } else {
                var keys = std.mem.splitScalar(u8, fields, ' ');
                while (keys.next()) |key| {
                    const item = object.get(key) orelse continue;
                    if (omit(shape, key, item)) continue;
                    const child = try project(arena, item, shape.child(key), depth + 1);
                    try result.put(arena, key, child);
                }
            }
            return .{ .object = result };
        },
        .array => |array| {
            var result = std.json.Array.init(arena);
            for (array.items) |item| {
                try result.append(try project(arena, item, shape.element(), depth + 1));
            }
            return .{ .array = result };
        },
        // Compose's CPUS is a float32 and Go emits its shortest decimal spelling.
        .float => |number| return .{
            .number_string = try cpuNumber(arena, @floatCast(number)),
        },
        else => return value,
    }
}

// The normalized model retains some explicit zero values. Go's omitempty
// preserves pointer-backed values and empty command overrides.
fn omit(shape: Shape, key: Str, value: Value) bool {
    const eq = std.mem.eql;
    if (eq(u8, key, "command") or eq(u8, key, "entrypoint")) return false;
    if (shape == .service and (eq(u8, key, "mem_limit") or eq(u8, key, "mem_reservation"))) return eq(u8, value.string, "0");
    if (shape == .service and (eq(u8, key, "attach") or eq(u8, key, "umask") or eq(u8, key, "init"))) return false;
    if (shape == .health and eq(u8, key, "retries")) return false;
    if (shape == .secret and eq(u8, key, "mode")) return false;
    if (shape == .network and eq(u8, key, "use_service_name_alias")) return false;
    if (shape == .bind and eq(u8, key, "create_host_path")) return value.bool;
    if (shape == .env_file and eq(u8, key, "required")) return value.bool;
    return switch (value) {
        .null => true,
        .bool => !value.bool,
        .integer => value.integer == 0,
        .float => value.float == 0,
        .string => value.string.len == 0,
        .array => value.array.items.len == 0,
        // Empty structs may represent non-null pointers.
        .object, .number_string => false,
    };
}

fn cpuNumber(arena: Allocator, number: f32) !Str {
    if (@abs(number) < 1e-6) return std.fmt.allocPrint(arena, "{e}", .{number});
    return std.fmt.allocPrint(arena, "{d}", .{number});
}

fn digest(arena: Allocator, service: Value) ![32]u8 {
    const projected = try project(arena, service, .service, 0);
    const json = try std.json.Stringify.valueAlloc(arena, projected, .{});
    // Go encoding/json escapes HTML characters and the two JS line separators.
    var hash = Sha256.init(.{});
    var index: usize = 0;
    while (index < json.len) : (index += 1) {
        switch (json[index]) {
            '<' => hash.update("\\u003c"),
            '>' => hash.update("\\u003e"),
            '&' => hash.update("\\u0026"),
            0xe2 => {
                if (std.mem.startsWith(u8, json[index..], "\u{2028}")) {
                    hash.update("\\u2028");
                    index += 2;
                } else if (std.mem.startsWith(u8, json[index..], "\u{2029}")) {
                    hash.update("\\u2029");
                    index += 2;
                } else hash.update(json[index..][0..1]);
            },
            else => hash.update(json[index..][0..1]),
        }
    }
    return hash.finalResult();
}
