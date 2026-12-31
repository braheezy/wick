// Compose-spec 2109aa20513b6aa60c40c994b7b1496911734187 05-services.md,
// depends_on. Order the operations, without pinning dependent container IDs.
// Everything in a plan borrows the command arena until apply returns.
const std = @import("std");
const wire = @import("wire.zig");
const network = @import("network.zig");
const replicas = @import("replicas.zig");
const model = @import("model.zig");
const publish = @import("../network/publish.zig");
const mounts = @import("../container/mount.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const Command = enum { up, down, start, stop, restart, ps, plan, build, logs, exec, attach, run };
pub const Action = enum { pull, keep, wait, healthy, restart, stop, remove, create, start };
pub const Replacement = enum { forced, pid_peer, image, configuration, unavailable_root };
pub const Step = struct {
    replacement: ?Replacement = null,
    orphan_cleanup: bool = false,
    previous_id: ?Str = null,
    consumers: std.ArrayList(Str) = .empty,
    action: Action,
    service: Str,
    number: u16 = 1,
    id: ?Str = null,
    request: ?Request = null,
    grace_s: u8 = @import("lifecycle.zig").default_s,
};

pub const Request = struct {
    route: Str,
    image: Str,
    body: Str,
    owner: wire.Owner,
    dependencies: []const Str,
    mounts_list: []const mounts.Mount = &.{},
    bindings: []const publish.Binding = &.{},
    secrets: []const @import("../container/secret_source.zig").Source = &.{},
    sensitive_body: ?[]u8 = null,
    pending_mounts: ?*const Pending = null,

    // Anonymous sources are resolved once per replica, before secrets,
    // teardown or concurrent execution. The invocation arena owns both forms.
    pub fn finishMounts(self: *Request, arena: Allocator, list: []const mounts.Mount) !void {
        const pending = self.pending_mounts.?;
        var config = pending.config;
        config.HostConfig.Mounts = list;
        self.body = try config.encode(arena, pending.probe, pending.labels, pending.user, pending.stop_signal);
        self.mounts_list = list;
        self.pending_mounts = null;
    }
};

const Names = std.StringHashMapUnmanaged(void);

const Budget = struct {
    count: usize = 0,
    foreign_network: bool = false,
    legacy_publisher: bool = false,
    hosts: [publish.per_pool]usize = undefined,
    host_count: usize = 0,
    vip: bool = false,
    bound: bool = false,
    reserved: Names = .{},
    aliases: Names = .{},

    fn reserve(self: *Budget, host: usize) !void {
        for (self.hosts[0..self.host_count]) |used| if (host != 0 and host == used) return error.PublisherInUse;
        if (self.host_count == publish.per_pool) return error.TooManyPorts;
        self.hosts[self.host_count] = host;
        self.host_count += 1;
    }
};

// Build a list per service once. Each service consumes its list into a
// reusable, number-indexed table. Holes stay vacant until explicitly filled.
const Inventory = struct {
    declared: ?Map = null,
    command: Command,
    orphans: std.ArrayList(Step) = .empty,
    heads: [model.services_max]?u16 = @splat(null),
    next: [wire.slots]?u16 = undefined,
    by_number: [wire.slots]?*const wire.Container = @splat(null),
    highest: usize = 0,

    // Only validated same-project owners can reach this path. Do not
    // release slots or bindings from the budget without scheduling removal.
    fn orphan(self: *Inventory, arena: Allocator, container: wire.Container, services: Map) !bool {
        const declared = self.declared orelse return false;
        const owner = container.owner.?;
        const selected_one_off = if (owner.one_off_service) |service|
            self.command == .down and services.contains(service)
        else
            false;
        const legacy_down = self.command == .down and owner.one_off_service == null and
            legacyRunAlias(owner.service) and !declared.contains(owner.service);
        if (!selected_one_off and !legacy_down and !isOrphan(container, declared)) return false;
        var step = Step{
            .action = .stop,
            .orphan_cleanup = true,
            .service = owner.service,
            .number = owner.number,
            .id = container.id,
        };
        if (container.state == .running or container.restarting) {
            try self.orphans.append(arena, step);
        }
        step.action = .remove;
        try self.orphans.append(arena, step);
        return true;
    }

    fn index(
        self: *Inventory,
        arena: Allocator,
        snapshot: wire.Snapshot,
        project: Str,
        network_name: Str,
        services: Map,
        temporary: ?Str,
    ) !Budget {
        var budget = Budget{};
        for (snapshot.containers, 0..) |container, i| {
            const own = if (container.owner) |o| eq(u8, o.project, project) else false;
            if (own and try self.orphan(arena, container, services)) continue;
            if (own and container.owner.?.one_off_service == null and
                (temporary == null or !eq(u8, temporary.?, container.owner.?.service)))
            {
                const key = container.owner.?.service;
                if (services.getIndex(key)) |idx| {
                    self.next[i] = self.heads[idx];
                    self.heads[idx] = @intCast(i);
                    continue;
                }
            }
            if (container.private and container.state != .exited) {
                if (container.owner) |owner| {
                    var buffer: [wire.network_max]u8 = undefined;
                    if (!eq(u8, network_name, owner.networkName(&buffer))) {
                        budget.foreign_network = true;
                    }
                    const alias = try std.ascii.allocLowerString(arena, owner.service);
                    try budget.aliases.put(arena, alias, {});
                } else if (snapshot.shared_network != null and eq(u8, snapshot.shared_network.?, network_name)) {
                    if (container.alias.len == 0) return error.InvalidSnapshot;
                    const alias = try std.ascii.allocLowerString(arena, container.alias);
                    try budget.aliases.put(arena, alias, {});
                } else budget.foreign_network = true;
            }
            if (container.name.len != 0) {
                const name = try std.ascii.allocLowerString(arena, container.name);
                try budget.reserved.put(arena, name, {});
            }
            budget.count += 1;
            if (container.state != .exited and !(container.vip and budget.vip)) {
                if (container.vip) budget.vip = true;
                if (container.published and container.bindings.len == 0) budget.legacy_publisher = true;
                for (container.bindings) |b| try budget.reserve(b.key());
            }
            if (container.bound) budget.bound = true;
        }
        return budget;
    }

    fn remaining(self: *const Inventory, arena: Allocator, command: Command, grace_s: u8, wait_existing: bool, startup: *std.ArrayList(Step), teardown: *std.ArrayList(Step)) !void {
        // Unclaimed records are replacements or surplus replicas. Explicit
        // lifecycle commands visit all existing numbers regardless of scale.
        for (self.by_number[0..self.highest]) |item| {
            const old = item orelse continue;
            var step = Step{
                .service = old.owner.?.service,
                .number = old.owner.?.number,
                .id = old.id,
                .grace_s = grace_s,
                .action = .remove,
            };
            if (command == .start or command == .restart) {
                if (old.state == .running) {
                    if (command == .start) {
                        if (!wait_existing) continue;
                        step.action = .keep;
                    } else step.action = .restart;
                } else {
                    if (old.state == .exited and !old.resumable) return error.ContainerNotResumable;
                    step.action = .start;
                }
                try startup.append(arena, step);
                continue;
            }
            if (command != .stop) try teardown.append(arena, step);
            step.action = .stop;
            if (old.state == .running) try teardown.append(arena, step);
        }
    }

    fn select(self: *Inventory, snapshot: wire.Snapshot, idx: usize) !void {
        @memset(self.by_number[0..self.highest], null);
        self.highest = 0;
        var slot = self.heads[idx];
        // Links point strictly back to earlier snapshot entries.
        while (slot) |i| : (slot = self.next[i]) {
            std.debug.assert(self.next[i] == null or self.next[i].? < i);
            const old = &snapshot.containers[i];
            const number = old.owner.?.number;
            if (self.by_number[number - 1] != null) return error.AmbiguousService;
            self.by_number[number - 1] = old;
            self.highest = @max(self.highest, number);
        }
    }
};

// Compose v5.8.1 pkg/compose/containers.go isOrphaned. One-off runs
// carry the original service separately from the unique Wick DNS alias.
pub fn isOrphan(container: wire.Container, declared: Map) bool {
    const owner = container.owner.?;
    if (owner.one_off_service != null) {
        return container.state == .exited and !container.restarting;
    }
    if (declared.contains(owner.service)) return false;
    // Older clients recorded only the generated alias. Preserve ambiguous
    // live aliases during startup to avoid killing an existing run session.
    if (legacyRunAlias(owner.service)) return container.state == .exited and !container.restarting;
    return true;
}

fn legacyRunAlias(service: Str) bool {
    const random = std.mem.cutPrefix(u8, service, "run-") orelse return false;
    if (random.len != 16) return false;
    for (random) |digit| {
        if (!std.ascii.isDigit(digit) and (digit < 'a' or digit > 'f')) return false;
    }
    return true;
}

pub fn validate(arena: Allocator, snapshot: wire.Snapshot) !void {
    if (snapshot.capacity == 0 or snapshot.capacity > wire.slots) return error.InvalidCapacity;
    if (snapshot.containers.len > snapshot.capacity or snapshot.images.len > wire.slots)
        return error.InvalidSnapshot;
    var ids = Names.empty;
    defer ids.deinit(arena);
    try ids.ensureTotalCapacity(arena, @intCast(snapshot.containers.len));
    for (snapshot.containers) |container| {
        if (container.bindings.len > publish.per_service) return error.InvalidSnapshot;
        for (container.bindings) |b| {
            if ((b.host == 0 and container.state == .running) or b.guest == 0) return error.InvalidSnapshot;
        }
        if (container.id.len != 64) return error.InvalidId;
        for (container.id) |byte| if (!std.ascii.isHex(byte)) return error.InvalidId;
        if (container.owner) |owner| {
            _ = try wire.Identity.init(owner, container.name);
            if (container.external != null) return error.InvalidSnapshot;
        } else if (container.external) |external| {
            _ = try wire.Identity.init(external, container.name);
        }
        if (ids.getOrPutAssumeCapacity(container.id).found_existing) return error.DuplicateId;
    }
}

const Barriers = struct {
    checked: [model.services_max]?usize = @splat(null),
    waited: [model.services_max]?usize = @splat(null),

    fn append(
        self: *Barriers,
        arena: Allocator,
        startup: *std.ArrayList(Step),
        services: Map,
        consumer: Str,
        service: Map,
    ) !void {
        const deps = service.get("depends_on") orelse return;
        for (deps.object.keys(), deps.object.values()) |dep, options| {
            const idx = services.getIndex(dep).?;
            if (replicas.count(services.values()[idx].object) == 0)
                return error.DependencyScaledToZero;
            const condition = options.object.get("condition").?.string;
            const action: Action = if (eq(u8, condition, "service_healthy")) .healthy else if (eq(u8, condition, "service_completed_successfully")) .wait else continue;
            // Indices survive reallocations as more services join the same gate.
            const position = if (action == .healthy) &self.checked[idx] else &self.waited[idx];
            if (position.* == null) {
                position.* = startup.items.len;
                try startup.append(arena, .{ .action = action, .service = dep });
            }
            try startup.items[position.*.?].consumers.append(arena, consumer);
        }
    }
};

pub fn build(
    arena: Allocator,
    project: Map,
    snapshot: wire.Snapshot,
    command: Command,
) ![]Step {
    return reconcile(arena, project, snapshot, command, .{}, null);
}

// A live init is essential, even with --no-deps. Resolve before
// BuildKit, pulls or teardown so an invalid edit leaves the stack intact.
fn validatePid(services: Map, service: Map, supported: bool, host_allowed: bool) !void {
    const mode = service.get("pid") orelse return;
    if (eq(u8, mode.string, "private")) return;
    if (eq(u8, mode.string, "host")) {
        if (!host_allowed) return error.HostPidNotGranted;
        return;
    }
    if (!supported) return error.SharedPidNamespaceUnavailable;
    const peer = std.mem.cutPrefix(u8, mode.string, "service:") orelse
        return error.SharedPidNamespaceUnavailable;
    const owner = services.get(peer) orelse return error.PidOwnerRequired;
    if (replicas.count(owner.object) != 1) return error.AmbiguousPidOwner;
    if (owner.object.get("pid")) |parent| {
        if (!eq(u8, parent.string, "private")) return error.NestedPidNamespace;
    }
    const deps = service.get("depends_on") orelse return error.PidOwnerRequired;
    const edge = deps.object.get(peer) orelse return error.PidOwnerRequired;
    if (eq(u8, edge.object.get("condition").?.string, "service_completed_successfully"))
        return error.PidOwnerMustRun;
}

pub const Recreate = struct {
    force: ?Map = null,
    force_dependencies: ?Map = null,
    preserve: bool = false,
    wait_existing: bool = false,
    declared: ?Map = null,
    warn_orphans: ?Map = null,
    remove_one_off: bool = true,
    use_aliases: bool = false,

    // Compose v5.8.1 cmd/compose/create.go and pkg/compose/create.go:
    // no explicit services means all active services are direct targets.
    fn forced(self: Recreate, key: Str) bool {
        if (self.force) |targets| {
            if (targets.count() == 0 or targets.contains(key)) return true;
        }
        if (self.force_dependencies) |targets| {
            return targets.count() != 0 and !targets.contains(key);
        }
        return false;
    }
};

// Engine names are case insensitive. Check the complete desired set before
// stopping any predecessors, including collisions with generated names.
fn checkNames(arena: Allocator, project: Str, services: Map, temporary: ?Str) !void {
    var desired: Names = .empty;
    for (services.keys(), services.values()) |key, value| {
        const custom = value.object.get("container_name");
        if (temporary) |target| {
            if (eq(u8, key, target) and custom == null) continue;
        }
        const count = replicas.count(value.object);
        if (custom != null and count > 1) return error.NamedServiceScale;
        for (0..count) |i| {
            var buf: [64]u8 = undefined;
            const name = if (custom) |v| v.string else try std.fmt.bufPrint(&buf, "{s}-{s}-{d}", .{ project, key, i + 1 });
            const folded = try std.ascii.allocLowerString(arena, name);
            if ((try desired.getOrPut(arena, folded)).found_existing) return error.NameInUse;
        }
    }
}

pub fn reconcile(arena: std.mem.Allocator, project: Map, snapshot: wire.Snapshot, command: Command, policy: Recreate, temporary: ?Str) ![]Step {
    try validate(arena, snapshot);
    const name = project.get("name").?.string;
    const services = project.get("services").?.object;
    const indices = try model.order(services);
    const order = indices[0..services.count()];
    var inventory = Inventory{ .declared = policy.declared, .command = command };
    var budget = try inventory.index(arena, snapshot, name, network.projectName(project), services, temporary);
    var replacing: [model.services_max]bool = @splat(false);
    const starting = command == .up or command == .plan or command == .run;
    if (starting) {
        const host_allowed = wire.hostPidAllowed(snapshot.host_pid, name);
        var needed = budget.count;
        for (services.values()) |service| {
            try validatePid(services, service.object, snapshot.service_pid, host_allowed);
            needed += replicas.count(service.object);
            if (needed > snapshot.capacity) return error.InsufficientServiceSlots;
        }
        try checkNames(arena, name, services, temporary);
    }

    var steps: std.ArrayList(Step) = .empty;
    var teardown: std.ArrayList(Step) = .empty;
    var startup: std.ArrayList(Step) = .empty;
    var barriers = Barriers{};
    for (order) |index| {
        const key = services.keys()[index];
        try inventory.select(snapshot, index);
        const service = services.values()[index].object;
        const lifecycle = @import("lifecycle.zig");
        const grace_s = if (service.get("stop_grace_period")) |v|
            try lifecycle.seconds(v.string[0 .. v.string.len - 1])
        else
            lifecycle.default_s;
        const desired = if (starting) replicas.count(service) else 0;
        if (desired > 0) {
            try barriers.append(arena, &startup, services, key, service);
            const template = try prepare(arena, .{
                .project = project,
                .key = key,
                .service = services.values()[index].object,
                .snapshot = snapshot,
            }, &budget);
            const one_off = temporary != null and eq(u8, temporary.?, key);
            const alias = if (one_off) try uniqueAlias(arena) else try std.ascii.allocLowerString(arena, key);
            const slot = try budget.aliases.getOrPut(arena, alias);
            if (slot.found_existing) return error.DuplicateDNSName;
            const request = template.request;
            const local = for (snapshot.images) |image| {
                if (eq(u8, image.name, request.image)) break image.digest;
            } else return error.MissingImageStatus;
            if (local == null) {
                for (steps.items) |pull| {
                    if (eq(u8, pull.request.?.image, request.image)) break;
                } else {
                    try steps.append(arena, .{
                        .service = key,
                        .action = .pull,
                        .request = request,
                    });
                }
            }
            // A namespace dies with its init. Recreate all joiners when
            // their owner is replaced, even if their own hashes match.
            const pid_peer = if (service.get("pid")) |pid| std.mem.cutPrefix(u8, pid.string, "service:") else null;
            const replace_peer = if (pid_peer) |peer| replacing[services.getIndex(peer).?] else false;
            const first = startup.items.len;
            try template.expand(arena, &startup, &inventory, budget.reserved, .{
                .temporary_alias = if (one_off) alias else null,
                .use_aliases = one_off and policy.use_aliases,
                .auto_remove = one_off and policy.remove_one_off,
                .desired = desired,
                .digest = local,
                .preserve = policy.preserve,
                .peer_changed = replace_peer,
                .force = replace_peer or policy.forced(key),
                .grace_s = grace_s,
            });
            for (startup.items[first..]) |step| {
                if (step.action == .create) replacing[index] = true;
            }
        }
        try inventory.remaining(arena, command, grace_s, policy.wait_existing, &startup, &teardown);
    }
    std.mem.reverse(Step, teardown.items);
    try steps.appendSlice(arena, inventory.orphans.items);
    try steps.appendSlice(arena, teardown.items);
    try steps.appendSlice(arena, startup.items);
    return steps.items;
}

const Input = struct {
    project: Map,
    key: Str,
    service: Map,
    snapshot: wire.Snapshot,
};

fn uniqueAlias(arena: Allocator) !Str {
    var random: [8]u8 = undefined;
    std.c.arc4random_buf(&random, random.len);
    return std.fmt.allocPrint(arena, "run-{s}", .{std.fmt.bytesToHex(random, .lower)});
}

const Security = struct {
    added: @import("../container/capabilities.zig") = .{},
    drop: bool = false,
    fn parse(service: Map, snapshot: wire.Snapshot) !Security {
        var result = Security{};
        if (service.get("cap_add")) |caps| for (caps.array.items) |item| {
            try result.added.add(item.string);
        };
        if (service.get("cap_drop")) |caps| result.drop = caps.array.items.len != 0;
        if ((result.added.mask != 0 or result.drop) and !snapshot.capabilities) return error.CapabilitiesUnavailable;
        return result;
    }
};
const HostConfig = struct {
    security: Security = .{},
    limits: @import("../container/Limits.zig") = .{},
    NetworkMode: Str,
    pid_mode: Str = "",
    PortBindings: ?publish.Ports,
    Mounts: []const mounts.Mount,
    ExtraHosts: []const Str,
    policy: @import("../container/restart.zig"),
    AutoRemove: bool = false,
    ReadonlyRootfs: bool = false,
    private_tmp: bool = false,

    pub fn jsonStringify(self: HostConfig, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        if (self.private_tmp) {
            try writer.objectField("Tmpfs");
            try writer.write(.{ .@"/tmp" = "" });
        }
        if (self.ReadonlyRootfs) {
            try writer.objectField("ReadonlyRootfs");
            try writer.write(true);
        }
        if (self.security.added.mask != 0) {
            try writer.objectField("CapAdd");
            try writer.write(self.security.added);
        }
        if (self.security.drop) {
            try writer.objectField("CapDrop");
            try writer.write(&[_]Str{"ALL"});
        }
        try writer.objectField("NetworkMode");
        try writer.write(self.NetworkMode);
        if (self.pid_mode.len != 0) {
            try writer.objectField("PidMode");
            try writer.write(self.pid_mode);
        }
        if (!self.AutoRemove and self.policy.mode != .no) {
            try writer.objectField("RestartPolicy");
            try writer.write(self.policy.wire());
        }
        // Compose v5.8.1 cmd/compose/run.go permits --rm with --service-ports.
        if (!self.AutoRemove or self.PortBindings != null) {
            try writer.objectField("PortBindings");
            try writer.write(self.PortBindings);
        }
        if (self.limits.parent) |parent| {
            try writer.objectField("CgroupParent");
            try writer.write(parent.get());
        }
        if (self.limits.memory_bytes != 0) {
            try writer.objectField("Memory");
            try writer.write(self.limits.memory_bytes);
        }
        if (self.limits.nano_cpus != 0) {
            try writer.objectField("NanoCpus");
            try writer.write(self.limits.nano_cpus);
        }
        if (self.limits.pids) |count| {
            try writer.objectField("PidsLimit");
            try writer.write(count);
        }
        try writer.objectField("Mounts");
        try writer.write(self.Mounts);
        if (self.ExtraHosts.len != 0) {
            try writer.objectField("ExtraHosts");
            try writer.write(self.ExtraHosts);
        }
        if (self.AutoRemove) {
            try writer.objectField("AutoRemove");
            try writer.write(true);
        }
        try writer.endObject();
    }
};

const Config = struct {
    Image: Str,
    Cmd: Value,
    Entrypoint: Value,
    Env: []const Str,
    WorkingDir: Str,
    HostConfig: HostConfig,
    WickCompose: ?wire.Owner = null,
    WickNetworkAliases: []const Str = &.{},
    Hostname: Str,

    OpenStdin: bool = false,
    Tty: bool = false,
    AttachStdin: bool = false,
    AttachStdout: bool = false,
    AttachStderr: bool = false,
    StdinOnce: bool = false,

    // Omit defaults so existing project hashes remain stable.
    pub fn jsonStringify(self: @This(), writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (@typeInfo(@This()).@"struct".field_names) |field| {
            const omit = (eq(u8, field, "Hostname") and self.Hostname.len == 0) or
                (eq(u8, field, "OpenStdin") and !self.OpenStdin) or
                (eq(u8, field, "Tty") and !self.Tty) or
                (eq(u8, field, "AttachStdin") and !self.AttachStdin) or
                (eq(u8, field, "AttachStdout") and !self.AttachStdout) or
                (eq(u8, field, "AttachStderr") and !self.AttachStderr) or
                (eq(u8, field, "StdinOnce") and !self.StdinOnce) or
                (eq(u8, field, "WickNetworkAliases") and self.WickNetworkAliases.len == 0);
            if (!omit) {
                try writer.objectField(field);
                try writer.write(@field(self, field));
            }
        }
        try writer.endObject();
    }

    // Preserve the original create bytes and hashes for projects
    // without explicit checks. Health settings participate in both.
    fn encode(self: @This(), allocator: Allocator, probe: ?Str, labels: ?Str, user: Str, stop_signal: Str) !Str {
        var body: Str = try std.json.Stringify.valueAlloc(allocator, self, .{});
        if (user.len != 0) {
            const json = try std.json.Stringify.valueAlloc(allocator, user, .{});
            body = try std.fmt.allocPrint(allocator, "{s},\"User\":{s}}}", .{ body[0 .. body.len - 1], json });
        }
        if (stop_signal.len != 0) {
            const json = try std.json.Stringify.valueAlloc(allocator, stop_signal, .{});
            body = try std.fmt.allocPrint(allocator, "{s},\"StopSignal\":{s}}}", .{ body[0 .. body.len - 1], json });
        }
        body = try withLabels(allocator, body, labels);
        const json = probe orelse return body;
        std.debug.assert(body[body.len - 1] == '}');
        return std.fmt.allocPrint(allocator, "{s},\"Healthcheck\":{s}}}", .{ body[0 .. body.len - 1], json });
    }
};

fn withLabels(arena: Allocator, body: Str, labels: ?Str) !Str {
    const json = labels orelse return body;
    std.debug.assert(body[body.len - 1] == '}');
    return std.fmt.allocPrint(arena, "{s},\"Labels\":{s}}}", .{ body[0 .. body.len - 1], json });
}

const Pending = struct {
    config: Config,
    probe: ?Str,
    labels: ?Str,
    user: Str,
    stop_signal: Str,
};

// Build and hash the service once. Only materialize a body for missing
// or changed replicas, sharing immutable settings and secret descriptors.
const Template = struct {
    user: Str,
    stop_signal: Str,
    labels: ?Str,
    request: Request,
    config: Config,
    probe: ?Str,

    const Target = struct {
        desired: u16,
        digest: ?Str,
        temporary_alias: ?Str,
        use_aliases: bool = false,
        auto_remove: bool,
        force: bool,
        peer_changed: bool,
        preserve: bool = false,
        grace_s: u8,
    };

    fn expand(
        self: *const Template,
        arena: Allocator,
        startup: *std.ArrayList(Step),
        inventory: *Inventory,
        reserved: Names,
        target: Target,
    ) !void {
        const key = self.request.owner.service;
        const local = target.digest;
        for (0..target.desired) |i| {
            const number: u16 = @intCast(i + 1);
            var reason: ?Replacement = null;
            if (inventory.by_number[i]) |old| {
                const same = local != null and old.digest != null and
                    eq(u8, local.?, old.digest.?);
                const unchanged = eq(u8, old.owner.?.hash, self.request.owner.hash);
                const resume_old = old.state == .exited and old.resumable;
                if (target.preserve and target.force) return error.PidPeerRequiresRecreate;
                const reusable = old.state == .running or resume_old or old.state == .created;
                if (target.preserve and !reusable) return error.ContainerNotResumable;
                // A prior up --no-start left the matching container ready to start.
                if (target.preserve or (!target.force and same and unchanged and reusable)) {
                    try startup.append(arena, .{
                        .service = key,
                        .number = number,
                        .action = if (old.state == .running) .keep else .start,
                        .request = if (resume_old and !target.preserve) self.request else null,
                        .grace_s = target.grace_s,
                        .id = old.id,
                    });
                    inventory.by_number[i] = null;
                    continue;
                }
                reason = if (target.peer_changed) .pid_peer else if (target.force) .forced else if (!same) .image else if (!unchanged) .configuration else .unavailable_root;
            }
            try startup.append(arena, .{
                .service = key,
                .number = number,
                .action = .create,
                .replacement = reason,
                .previous_id = if (inventory.by_number[i]) |old| old.id else null,
                .request = try self.create(arena, number, reserved, target),
                .grace_s = target.grace_s,
            });
            try startup.append(arena, .{
                .service = key,
                .number = number,
                .action = .start,
            });
        }
    }

    fn create(self: *const Template, arena: Allocator, number: u16, reserved: Names, target: Target) !Request {
        const alias = target.temporary_alias;
        var owner = self.request.owner;
        if (owner.allocation) |req| {
            if (req.ip != 0 and (number != 1 or alias != null)) return error.DuplicateIPAddress;
        }
        owner.number = number;
        if (alias) |key| {
            owner.one_off_service = owner.service;
            owner.service = key;
        }
        var result = self.request;
        var config = self.config;
        config.WickCompose = owner;
        if (alias != null) {
            if (target.use_aliases and !eq(u8, config.HostConfig.NetworkMode, "none") and
                !eq(u8, config.HostConfig.NetworkMode, "host"))
            {
                config.WickNetworkAliases = try std.mem.concat(arena, Str, &.{
                    &.{self.request.owner.service},
                    config.WickNetworkAliases,
                });
            } else config.WickNetworkAliases = &.{};
        }
        var buffer: [64]u8 = undefined;
        result.owner = owner;
        const name = try owner.name(&buffer);
        var folded: [64]u8 = undefined;
        if (reserved.count() != 0 and reserved.contains(std.ascii.lowerString(&folded, name)))
            return error.NameInUse;
        result.route = try std.fmt.allocPrint(arena, "/create?name={s}", .{name});
        config.HostConfig.AutoRemove = target.auto_remove;
        if (alias != null) {
            // Compose v5.8.1 pkg/compose/create.go getCreateConfigs.
            config.AttachStdin = config.OpenStdin;
            config.StdinOnce = config.OpenStdin;
            config.AttachStdout = true;
            config.AttachStderr = true;
        }
        for (result.mounts_list) |entry| {
            if (entry.Source.len != 0) continue;
            const pending = try arena.create(Pending);
            pending.* = .{ .config = config, .probe = self.probe, .labels = self.labels, .user = self.user, .stop_signal = self.stop_signal };
            result.pending_mounts = pending;
            return result;
        }
        result.body = try config.encode(arena, self.probe, self.labels, self.user, self.stop_signal);
        return result;
    }
};

fn pidMode(arena: Allocator, in: Input) !Str {
    const pid = in.service.get("pid") orelse return "";
    if (eq(u8, pid.string, "private") or eq(u8, pid.string, "host")) return pid.string;
    const peer = std.mem.cutPrefix(u8, pid.string, "service:") orelse return error.SharedPidNamespaceUnavailable;
    const target = in.project.get("services").?.object.get(peer) orelse return error.PidOwnerRequired;
    if (target.object.get("container_name")) |custom|
        return std.fmt.allocPrint(arena, "container:{s}", .{custom.string});
    return std.fmt.allocPrint(arena, "container:{s}-{s}-1", .{ in.project.get("name").?.string, peer });
}

// Engine API v1.52 ContainerCreate. Hash the effective request in fixed field
// order, excluding dependency order, project metadata and YAML spelling.
fn processOption(service: Map, key: Str, available: bool, failure: anyerror) !Str {
    const value = service.get(key) orelse return "";
    if (value.string.len != 0 and !available) return failure;
    return value.string;
}

fn restartPolicy(in: Input, volumes: []const mounts.Mount) !@import("../container/restart.zig") {
    const Policy = @import("../container/restart.zig");
    const policy = if (in.service.get("restart")) |v| try Policy.parse(v.string) else Policy{};
    if (policy.mode == .no) return policy;
    if (enabled(in.service, "tty")) return error.RestartRequiresPersistentContainer;
    if (!in.snapshot.restart_policies) return error.RestartPolicyUnavailable;
    for (volumes) |volume| {
        if (eq(u8, volume.Type, "bind") and !in.snapshot.shared_project)
            return error.RestartNeedsLiveProject;
    }
    return policy;
}

fn enabled(service: Map, key: Str) bool {
    const value = service.get(key) orelse return false;
    return value.bool;
}

fn hostname(service: Map) Str {
    const value = service.get("hostname") orelse return "";
    return value.string;
}

fn workingDirectory(service: Map) !Str {
    const value = service.get("working_dir") orelse return "";
    if (value.string.len > 256) return error.InvalidWorkingDirectory;
    return value.string;
}

fn validateCommand(cmd: Value, entry: Value) !void {
    const argc = if (cmd == .array) cmd.array.items.len else 0;
    const prefix = if (entry == .array) entry.array.items.len else 0;
    if (argc + prefix > 32) return error.TooManyArguments;
    if (argc + prefix == 0 and entry != .null) return error.EmptyCommand;
}

fn prepare(arena: Allocator, in: Input, budget: *Budget) !Template {
    const service = in.service;
    const name = in.project.get("name").?.string;
    const image = try model.imageName(arena, in.project, in.key);
    const private = service.contains("networks");
    if (private and budget.foreign_network) return error.NetworkInUse;
    const cwd = try workingDirectory(service);
    const cmd = service.get("command").?;
    const entry = service.get("entrypoint").?;
    try validateCommand(cmd, entry);
    const env = try environmentPairs(arena, service.get("environment"));
    const bindings = try ports(arena, in, budget);
    const volumes = try mount(arena, in, budget);
    const extra_hosts = try network.engineHosts(arena, service);
    if (extra_hosts.len != 0 and !in.snapshot.extra_hosts) return error.ExtraHostsUnavailable;
    if (extra_hosts.len != 0) {
        for (volumes) |v| if (@import("../network/extra_hosts.zig").conflicts(v.Target))
            return error.ExtraHostsMountConflict;
    }
    const attachment = try network.attachment(arena, in.project, service, in.snapshot.multi_bridge);
    const network_name = attachment.primary;
    const mode = try network.mode(in.project, in.snapshot, network_name, service);
    const custom = private and attachment.custom(name);
    try attachment.validate(in.snapshot, custom);
    const user = try processOption(service, "user", in.snapshot.image_users, error.ImageUsersUnavailable);
    const policy = try restartPolicy(in, volumes);
    const pid_mode = try pidMode(arena, in);
    const config = Config{
        .Image = image,
        .Cmd = cmd,
        .Entrypoint = entry,
        .Env = env,
        .WorkingDir = cwd,
        .Hostname = hostname(service),
        .WickNetworkAliases = attachment.aliases,
        .OpenStdin = enabled(service, "stdin_open"),
        .Tty = enabled(service, "tty"),
        .HostConfig = .{
            .ReadonlyRootfs = service.contains("read_only"),
            .private_tmp = service.contains("tmpfs"),
            .limits = try @import("limits.zig").resolve(service),
            .security = try Security.parse(service, in.snapshot),
            .pid_mode = pid_mode,
            .policy = policy,
            .ExtraHosts = extra_hosts,
            .NetworkMode = mode,
            .PortBindings = bindings,
            .Mounts = volumes,
        },
    };
    const probe = if (service.get("healthcheck")) |v|
        try std.json.Stringify.valueAlloc(arena, try @import("healthcheck.zig").config(arena, v.object), .{})
    else
        null;
    const labels = if (service.get("labels")) |value| blk: {
        if (!in.snapshot.container_labels) return error.ContainerLabelsUnavailable;
        break :blk try std.json.Stringify.valueAlloc(arena, value, .{});
    } else null;
    const stop_signal = try processOption(service, "stop_signal", in.snapshot.stop_signals, error.StopSignalsUnavailable);
    const bytes = try config.encode(arena, probe, labels, user, stop_signal);
    if (bytes.len > 8192) return error.ServiceTooLarge;
    var digest: [32]u8 = undefined;
    const runtime = @import("../container/runtime_secrets.zig");
    var grants: [runtime.limit]@import("../container/secret_source.zig").Source = undefined;
    const definitions = in.project.get("secrets") orelse Value{ .object = .empty };
    const inputs = try @import("secrets.zig").runtimeSources(service, definitions.object, &grants);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(bytes);
    attachment.hashInto(&hash, custom);
    const container_name = service.get("container_name");
    if (container_name) |v| {
        hash.update("\x00container_name\x00");
        hash.update(v.string);
    }
    if (inputs.len != 0) {
        if (!in.snapshot.runtime_secrets) return error.RuntimeSecretsUnavailable;
        if (service.contains("secrets")) {
            for (volumes) |v| if (runtime.conflicts(v.Target)) return error.SecretMountConflict;
        }
        // Source descriptors only. Rotation is explicit via --force-recreate.
        hash.update(try std.json.Stringify.valueAlloc(arena, inputs, .{}));
    }
    hash.final(&digest);
    const owner = wire.Owner{
        .container_name = if (container_name) |v| v.string else null,
        .network = if (custom) network_name else "",
        .allocation = attachment.allocation,
        .layout = attachment.layout,
        .membership = attachment.membership,
        .project = name,
        .service = in.key,
        .hash = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower)),
    };
    return .{
        .config = config,
        .user = user,
        .stop_signal = stop_signal,
        .labels = labels,
        .probe = probe,
        .request = .{
            .owner = owner,
            .dependencies = if (service.get("depends_on")) |deps| deps.object.keys() else &.{},
            .mounts_list = volumes,
            .bindings = if (bindings) |p| p.bindings else &.{},
            .secrets = try arena.dupe(@import("../container/secret_source.zig").Source, inputs),
            .image = image,
            .route = "",
            .body = "",
        },
    };
}

pub fn environmentPairs(arena: Allocator, value: ?Value) ![]const Str {
    const map = (value orelse return &.{}).object;
    if (map.count() > 64) return error.TooManyVariables;
    const env = try arena.alloc(Str, map.count());
    for (map.keys(), map.values(), env) |key, v, *entry| {
        if (std.mem.findScalar(u8, key, '=') != null) return error.InvalidEnvironment;
        entry.* = if (v == .null) key else try std.fmt.allocPrint(arena, "{s}={s}", .{ key, v.string });
    }
    std.mem.sort(Str, env, {}, struct {
        fn less(_: void, a: Str, b: Str) bool {
            // Apply removals before additions so a full image environment
            // can trade one variable for another at the 64-entry limit.
            const remove_a = std.mem.findScalar(u8, a, '=') == null;
            const remove_b = std.mem.findScalar(u8, b, '=') == null;
            if (remove_a != remove_b) return remove_a;
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return env;
}

fn ports(arena: Allocator, in: Input, budget: *Budget) !?publish.Ports {
    const values = in.service.get("ports") orelse return null;
    if (!in.snapshot.publish or !in.service.contains("networks")) return error.NoPublisher;
    if (replicas.count(in.service) > 1) return error.PublisherInUse;
    const items = values.array.items;
    if (budget.legacy_publisher) return error.PublisherInUse;
    if (!in.snapshot.multiple_ports and (budget.host_count != 0 or items.len != 1))
        return error.PublisherInUse;
    if (items.len > publish.per_service) return error.TooManyPorts;
    const bindings = try arena.alloc(publish.Binding, items.len);
    for (items, bindings) |item, *binding| {
        const port = item.object;
        const host = try @import("resources.zig").port(port.get("published").?.string);
        const protocol = std.meta.stringToEnum(publish.Protocol, port.get("protocol").?.string) orelse return error.UnsupportedProtocol;
        const ip = if (port.get("host_ip")) |addr| addr.string else "";
        binding.* = .{ .address = try publish.Address.parseIp(ip), .host = host, .guest = @intCast(port.get("target").?.integer), .protocol = protocol };
        try budget.reserve(binding.key());
    }
    return .{ .bindings = bindings };
}

fn observerMount(kind: mounts.Guest, ro: bool, in: Input) !bool {
    if (kind == .socket and !ro) return false;
    const project = in.snapshot.monitor orelse return error.MonitorUnavailable;
    if (!eq(u8, project, in.project.get("name").?.string)) return error.MonitorUnavailable;
    return true;
}

fn mount(arena: Allocator, in: Input, budget: *Budget) ![]const mounts.Mount {
    const values = in.service.get("volumes") orelse return &.{};
    const items = values.array.items;
    if (items.len > mounts.limit) return error.TooManyMounts;
    if (items.len > 1 and !in.snapshot.multiple_mounts) return error.OneMountPerService;
    const result = try arena.alloc(mounts.Mount, items.len);
    var owns_export = false;
    var guest_count: usize = 0;
    for (items, result) |item, *out| {
        const m = item.object;
        // A missing source is a per-replica volume. Hash the logical mount
        // before the executor chooses a name or inherits one by destination.
        const source = if (m.get("source")) |v| v.string else "";
        const ro = m.contains("read_only");
        const bind = eq(u8, m.get("type").?.string, "bind");
        const guest = if (bind) mounts.Guest.parse(source) else null;
        if (guest) |kind| {
            if (try observerMount(kind, ro, in)) guest_count += 1;
            try kind.check(m.get("target").?.string, ro);
        } else if (bind) {
            const path = in.snapshot.export_path orelse return error.NoExport;
            const relative = try mounts.relativeSource(path, source);
            if (!in.snapshot.live_paths and (relative.len != 0 or owns_export)) return error.NoExport;
            if (!ro and !in.snapshot.writable) return error.ReadOnlyProject;
            if (!in.snapshot.shared_project and (budget.bound or replicas.count(in.service) > 1))
                return error.ProjectInUse;
            owns_export = true;
        } else if (!in.snapshot.volumes) return error.NoVolumeDisk;
        const resolved = if (bind or source.len == 0 or m.contains("run_volume"))
            source
        else
            in.project.get("volumes").?.object.get(source).?.object.get("name").?.string;
        const target = m.get("target").?.string;
        const named = mounts.Named{ .name = if (bind or resolved.len == 0) "project" else resolved, .target = target };
        try named.validate();
        out.* = .{
            .Source = resolved,
            .Target = target,
            .ReadOnly = ro,
            .Type = m.get("type").?.string,
        };
        if (bind and @import("sharing.zig").creates(m)) {
            var opts: Map = .empty;
            try opts.put(arena, "CreateMountpoint", .{ .bool = true });
            out.BindOptions = .{ .object = opts };
        }
        if (m.get("volume")) |options| {
            if (options.object.contains("nocopy")) {
                var opts: Map = .empty;
                try opts.put(arena, "NoCopy", .{ .bool = true });
                out.VolumeOptions = .{ .object = opts };
            }
        }
    }
    if (guest_count != 0 and guest_count != items.len) return error.ConflictingMounts;
    if (owns_export) budget.bound = true;
    return result;
}

test "read_only changes the root flag and service hash independently of volume access" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    var default_hash: ?Str = null;
    for ([_]Str{ "", ", read_only: false", ", read_only: true", ", read_only: 'true'" }, 0..) |field, i| {
        const yaml = try std.fmt.allocPrint(arena, "services: {{app: {{image: alpine{s}}}}}", .{field});
        const project = try model.normalize(arena, yaml, .{ .fallback = "test" });
        const steps = try build(arena, project.object, snapshot, .up);
        const request = steps[1].request.?;
        if (i == 0) default_hash = request.owner.hash;
        try std.testing.expectEqual(i < 2, eq(u8, default_hash.?, request.owner.hash));
        try std.testing.expectEqual(i >= 2, std.mem.find(u8, request.body, "\"ReadonlyRootfs\":true") != null);
    }
}

test "stdin_open and tty change the create request only when enabled" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    var defaults: ?Str = null;
    for ([_]Str{ "", ", stdin_open: false, tty: false", ", stdin_open: true, tty: true", ", stdin_open: 'true', tty: 'true'" }, 0..) |field, i| {
        const yaml = try std.fmt.allocPrint(arena, "services: {{app: {{image: alpine{s}}}}}", .{field});
        const project = try model.normalize(arena, yaml, .{ .fallback = "test" });
        const steps = try build(arena, project.object, snapshot, .up);
        const body = steps[1].request.?.body;
        if (i == 0) defaults = body;
        if (i == 1) try t.expectEqualStrings(defaults.?, body);
        try t.expectEqual(i >= 2, std.mem.find(u8, body, "\"OpenStdin\":true") != null);
        try t.expectEqual(i >= 2, std.mem.find(u8, body, "\"Tty\":true") != null);
    }
    try t.expectError(error.InvalidStdinOpen, model.normalize(arena, "services: {app: {image: alpine, stdin_open: invalid}}", .{ .fallback = "test" }));
}

test "plan deduplicates pulls, retains equivalent settings and detects changed image contents" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  web: {image: alpine, depends_on: [db]}
        \\  db: {image: alpine, environment: {B: two, A: one}}
    , .{ .fallback = "test" });
    var images = [_]wire.Image{.{ .name = "alpine", .digest = null }};
    var snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &images,
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    snapshot.capacity = 1;
    try std.testing.expectError(error.InsufficientServiceSlots, build(
        arena,
        project.object,
        snapshot,
        .up,
    ));
    snapshot.capacity = 2;
    const steps = try build(arena, project.object, snapshot, .up);
    try std.testing.expectEqual(5, steps.len);
    try std.testing.expectEqual(Action.pull, steps[0].action);
    try std.testing.expectEqualStrings("db", steps[1].service);
    try std.testing.expectEqualStrings("web", steps[3].service);

    const id: [64]u8 = @splat('a');
    const digest: [64]u8 = @splat('b');
    const db = wire.Container{
        .id = &id,
        .name = "test-db-1",
        .owner = steps[1].request.?.owner,
        .state = .running,
        .digest = &digest,
        .private = true,
        .published = false,
        .bound = false,
    };
    snapshot.containers = &.{db};
    images[0].digest = &digest;
    const reordered = try model.normalize(arena,
        \\services: {db: {environment: [A=one, B=two], image: alpine}}
    , .{ .fallback = "test" });
    const kept = try build(arena, reordered.object, snapshot, .up);
    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqual(Action.keep, kept[0].action);
    // Plain start skips running containers. Start --wait checks their readiness.
    try std.testing.expectEqual(0, (try build(arena, reordered.object, snapshot, .start)).len);
    const waiting = try reconcile(arena, reordered.object, snapshot, .start, .{
        .wait_existing = true,
    }, null);
    try std.testing.expectEqual(1, waiting.len);
    try std.testing.expectEqual(Action.keep, waiting[0].action);
    try std.testing.expectEqualStrings(&id, waiting[0].id.?);
    var stopped = db;
    stopped.state = .exited;
    stopped.resumable = true;
    snapshot.containers = &.{stopped};
    for ([_]Command{ .up, .start, .restart }) |command| {
        const resumed = try build(arena, reordered.object, snapshot, command);
        try std.testing.expectEqual(1, resumed.len);
        try std.testing.expectEqual(Action.start, resumed[0].action);
        try std.testing.expectEqualStrings(&id, resumed[0].id.?);
    }
    snapshot.containers = &.{db};
    images[0].digest = &id;
    const changed = try build(arena, reordered.object, snapshot, .up);
    try std.testing.expectEqual(4, changed.len);
    try std.testing.expectEqual(Action.stop, changed[0].action);
    try std.testing.expectEqualStrings(&id, changed[0].id.?);
    try std.testing.expectEqual(Action.remove, changed[1].action);
    try std.testing.expectEqual(Action.create, changed[2].action);
    try std.testing.expectEqual(Replacement.image, changed[2].replacement.?);
    try std.testing.expectEqual(Action.start, changed[3].action);

    const other = try model.normalize(arena,
        \\services: {db: {image: alpine}}
    , .{ .fallback = "other" });
    try std.testing.expectError(error.NetworkInUse, build(arena, other.object, snapshot, .up));
    try std.testing.expectEqual(0, (try build(arena, other.object, snapshot, .down)).len);
    snapshot.containers = &.{stopped};
    const replacement = try build(arena, other.object, snapshot, .up);
    try std.testing.expectEqual(Action.create, replacement[0].action);
    try std.testing.expectEqual(Action.start, replacement[1].action);
}

test "orphan cleanup frees capacity only for verified owners in the current project" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena, "services: {web: {image: alpine}}", .{ .fallback = "test" });
    const policy = Recreate{ .declared = project.object.get("services").?.object };
    const id = &@as([64]u8, @splat('a'));
    var old = wire.Container{
        .id = id,
        .name = "test-old-1",
        .owner = .{ .project = "test", .service = "old", .hash = id },
        .state = .running,
        .digest = id,
        .private = false,
        .published = false,
        .bound = false,
    };
    const snapshot = wire.Snapshot{
        .capacity = 1,
        .containers = (&old)[0..1],
        .images = &.{.{ .name = "alpine", .digest = id }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    try t.expectError(error.InsufficientServiceSlots, build(arena, project.object, snapshot, .up));
    const steps = try reconcile(arena, project.object, snapshot, .up, policy, null);
    try t.expectEqual(4, steps.len);
    try t.expectEqual(Action.stop, steps[0].action);
    try t.expectEqual(Action.remove, steps[1].action);
    try t.expectEqualStrings(id, steps[1].id.?);
    try t.expectEqual(Action.create, steps[2].action);
    old.owner.?.project = "other";
    old.name = "other-old-1";
    try t.expectEqual(0, (try reconcile(arena, project.object, snapshot, .down, policy, null)).len);
    old.owner = null;
    old.name = "test-old-1";
    try t.expectEqual(0, (try reconcile(arena, project.object, snapshot, .down, policy, null)).len);
}

test "reject invalid capabilities and untrusted IDs before any mutations" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = true,
        .export_path = "/safe",
        .writable = false,
    };
    const cases = [_]struct { Str, anyerror }{
        .{ "scale: 2, ports: ['127.0.0.1:8080:80']", error.PublisherInUse },
        .{ "restart: always", error.RestartPolicyUnavailable },
        .{ "stop_signal: SIGINT", error.StopSignalsUnavailable },
        .{ "user: '1234:5678'", error.ImageUsersUnavailable },
        .{ "scale: 2, volumes: ['/safe:/data:ro']", error.ProjectInUse },
        .{ "volumes: ['/safe:/data']", error.ReadOnlyProject },
        .{ "volumes: ['/other:/data:ro']", error.NoExport },
        .{ "volumes: ['/var/run/docker.sock:/wrong']", error.InvalidVolumeTarget },
        .{ "volumes: ['/var/run/docker.sock:/var/run/docker.sock:ro']", error.MonitorUnavailable },
        .{ "volumes: ['/safe:/../data:ro']", error.InvalidVolumeTarget },
    };
    for (cases) |case| {
        const yaml = try std.fmt.allocPrint(arena, "services: {{app: {{image: alpine, {s}}}}}", .{
            case[0],
        });
        const project = try model.normalize(arena, yaml, .{ .fallback = "test" });
        try std.testing.expectError(case[1], build(arena, project.object, snapshot, .up));
    }
    var bad = snapshot;
    bad.containers = &.{.{
        .name = "x",
        .id = "x/stop",
        .owner = null,
        .digest = null,
        .state = .created,
        .private = false,
        .published = false,
        .bound = false,
    }};
    try std.testing.expectError(error.InvalidId, validate(arena, bad));
}

test "scalar commands and long dependencies reconcile like equivalent lists" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const scalar = try model.normalize(arena,
        \\services:
        \\  api:
        \\    image: alpine
        \\    command: >-
        \\      'echo "$$MESSAGE"'
        \\    entrypoint: sh -ec
        \\    depends_on: {db: {condition: service_started, restart: false}}
        \\  db: {image: alpine, command: sleep 30}
    , .{ .fallback = "demo" });
    const list = try model.normalize(arena,
        \\services:
        \\  api:
        \\    image: alpine
        \\    command: ['echo "$$MESSAGE"']
        \\    entrypoint: [sh, -ec]
        \\    depends_on: [db]
        \\  db: {image: alpine, command: [sleep, "30"]}
    , .{ .fallback = "demo" });
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const first = try build(arena, scalar.object, snapshot, .up);
    const second = try build(arena, list.object, snapshot, .up);
    try std.testing.expectEqualStrings("db", first[1].service);
    try std.testing.expectEqualStrings(first[1].request.?.body, second[1].request.?.body);
    const api = first[3].request.?;
    try std.testing.expectEqualStrings("db", api.dependencies[0]);
    try std.testing.expectEqualStrings(api.body, second[3].request.?.body);
    const request = try std.json.parseFromSliceLeaky(Value, arena, api.body, .{});
    try std.testing.expectEqualStrings("echo \"$MESSAGE\"", request.object.get("Cmd").?.array.items[0].string);
}

test "a shared completion barrier separates a job from both consumers" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  api: {image: alpine, depends_on: {job: {condition: service_completed_successfully}}}
        \\  job: {image: alpine, stop_grace_period: 3000ms}
        \\  web: {image: alpine, depends_on: {job: {condition: service_completed_successfully}}}
    , .{ .fallback = "test" });
    const snapshot = wire.Snapshot{
        .capacity = 3,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const steps = try build(arena, project.object, snapshot, .up);
    const expected = [_]Action{ .pull, .create, .start, .wait, .create, .start, .create, .start };
    try t.expectEqual(expected.len, steps.len);
    for (steps, expected) |step, action| try t.expectEqual(action, step.action);
    try t.expectEqualStrings("job", steps[3].service);
    try t.expectEqual(2, steps[3].consumers.items.len);
    try t.expectEqualStrings(steps[4].service, steps[3].consumers.items[0]);
    try t.expectEqualStrings(steps[6].service, steps[3].consumers.items[1]);
    try t.expectEqual(3, steps[1].grace_s);
    try t.expectEqual(10, steps[4].grace_s);
}

test "replica planning fills holes, rejects collisions and removes highest numbers first" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  api: {image: alpine, scale: 3}
    , .{ .fallback = "test" });
    const digest: [64]u8 = @splat('d');
    var snapshot = wire.Snapshot{
        .capacity = 4,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = &digest }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const initial = try build(arena, project.object, snapshot, .up);
    try t.expectEqual(6, initial.len);
    var rows: [2]wire.Container = undefined;
    for (&rows, [_]usize{ 3, 1 }) |*row, number| {
        const request = initial[(number - 1) * 2].request.?;
        try t.expectEqual(number, request.owner.number);
        try t.expectEqualStrings(initial[0].request.?.owner.hash, request.owner.hash);
        row.* = .{
            .name = request.route["/create?name=".len..],
            .id = try std.fmt.allocPrint(arena, "{d:0>64}", .{number}),
            .digest = &digest,
            .private = true,
            .bound = false,
            .published = false,
            .state = .running,
            .owner = request.owner,
        };
    }
    snapshot.containers = &rows;
    const repair = try build(arena, project.object, snapshot, .up);
    try t.expectEqual(4, repair.len);
    try t.expectEqual(Action.keep, repair[0].action);
    try t.expectEqual(Action.create, repair[1].action);
    try t.expectEqual(2, repair[1].number);
    try t.expectEqual(Action.keep, repair[3].action);
    try t.expectEqual(3, repair[3].number);
    const down = try build(arena, project.object, snapshot, .down);
    try t.expectEqualStrings(rows[0].id, down[0].id.?);
    try t.expectEqualStrings(rows[1].id, down[2].id.?);
    rows[0].owner.?.number = 0;
    try t.expectError(error.InvalidReplicaNumber, validate(arena, snapshot));
    rows[0].owner = null;
    rows[0].private = false;
    rows[0].name = "Test-API-2";
    try t.expectError(error.NameInUse, build(arena, project.object, snapshot, .up));
}

test "one service can consume the entire pool with one pull and one settings hash" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const yaml = try std.fmt.allocPrint(arena, "services: {{worker: {{image: alpine, scale: {d}}}}}", .{wire.slots});
    const project = try model.normalize(arena, yaml, .{ .fallback = "test" });
    const snapshot = wire.Snapshot{
        .capacity = wire.slots,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const steps = try build(arena, project.object, snapshot, .up);
    try t.expectEqual(2 * wire.slots + 1, steps.len);
    try t.expectEqual(Action.pull, steps[0].action);
    const last = steps[steps.len - 2].request.?;
    try t.expectEqual(wire.slots, last.owner.number);
    try t.expectEqualStrings(steps[1].request.?.owner.hash, last.owner.hash);
}

test "reject deploy VIP before planning a published endpoint" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const api = "services: {api: {image: alpine, deploy: {replicas: 2, endpoint_mode: vip}, expose: ['80/tcp']}}";
    try std.testing.expectError(error.UnsupportedServiceField, model.normalize(storage.allocator(), api, .{ .fallback = "test" }));
}

test "exposed ports are independent of host publishing" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const digest: [64]u8 = @splat('d');
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = &digest }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const db = "services: {db: {image: alpine, expose: ";
    const project = try model.normalize(arena, db ++ "[3306, 33060]}}", .{ .fallback = "test" });
    const actions = try build(arena, project.object, snapshot, .up);
    try t.expectEqual(0, actions[0].request.?.bindings.len);
    try t.expectError(error.InvalidPort, model.normalize(arena, db ++ "[3306, 65536]}}", .{ .fallback = "test" }));
    try t.expectError(error.InvalidPort, model.normalize(arena, db ++ "['90-80']}}", .{ .fallback = "test" }));
}

test "short ports default to wildcard and reserve hosts independently of targets" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const digest: [64]u8 = @splat('d');
    var snapshot = wire.Snapshot{
        .capacity = 4,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = &digest }},
        .volumes = false,
        .publish = true,
        .export_path = null,
        .writable = false,
    };
    const yaml = "services: {web: {image: alpine, ports: ['8000:80','8001:81']}, api: {image: alpine, ports: [";
    const project = try model.normalize(arena, yaml ++ "'8002:80']}}", .{ .fallback = "test" });
    try t.expectError(error.PublisherInUse, build(arena, project.object, snapshot, .up));
    snapshot.multiple_ports = true;
    const actions = try build(arena, project.object, snapshot, .up);
    try t.expectEqual(4, actions.len);
    for ([_]usize{ 0, 2 }) |i| {
        const body = actions[i].request.?.body;
        try t.expect(std.mem.indexOf(u8, body, "\"HostIp\":\"0.0.0.0\"") != null);
    }
    const conflict = try model.normalize(arena, yaml ++ "'127.0.0.1:8001:80']}}", .{ .fallback = "test" });
    try t.expectError(error.PublisherInUse, build(arena, conflict.object, snapshot, .up));
    var budget = Budget{};
    for (0..publish.per_pool) |i| try budget.reserve(@intCast(1 + i));
    try t.expectError(error.TooManyPorts, budget.reserve(65535));
}

test "service labels require capable engines and enter regular and one-off requests" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(
        arena,
        "services: {app: {image: alpine, labels: [tier=api, flag]}}",
        .{ .fallback = "demo" },
    );
    var snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    try t.expectError(error.ContainerLabelsUnavailable, build(arena, project.object, snapshot, .up));
    snapshot.container_labels = true;
    for ([_]Command{ .up, .run }) |command| {
        const temporary: ?Str = if (command == .run) "app" else null;
        const steps = try reconcile(arena, project.object, snapshot, command, .{}, temporary);
        const req = steps[1].request.?;
        const decoded = try std.json.parseFromSliceLeaky(Value, arena, req.body, .{});
        const labels = decoded.object.get("Labels").?.object;
        try t.expectEqualStrings("api", labels.get("tier").?.string);
        try t.expectEqualStrings("", labels.get("flag").?.string);
    }
}

test "one-off alias is independent of the auto-remove policy" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(
        arena,
        "services: {app: {image: alpine}}",
        .{ .fallback = "demo" },
    );
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    for ([_]bool{ false, true }) |remove| {
        const steps = try reconcile(
            arena,
            project.object,
            snapshot,
            .run,
            .{ .remove_one_off = remove },
            "app",
        );
        const req = steps[1].request.?;
        try t.expect(std.mem.startsWith(u8, req.owner.service, "run-"));
        try t.expectEqualStrings("app", req.owner.one_off_service.?);
        var name: [64]u8 = undefined;
        const identity = try wire.Identity.init(req.owner, try req.owner.name(&name));
        try t.expectEqualStrings("app", identity.get().?.one_off_service.?);
        const decoded = try std.json.parseFromSliceLeaky(Value, arena, req.body, .{});
        const host = decoded.object.get("HostConfig").?.object;
        try t.expectEqual(remove, if (host.get("AutoRemove")) |value| value.bool else false);
    }
}

test "shared PID requests cannot silently start private workloads" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const snapshot = wire.Snapshot{
        .capacity = 2,
        .containers = &.{},
        .images = &.{
            .{ .name = "alpine", .digest = null },
            .{ .name = "alpine", .digest = null },
        },
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    inline for (.{ "host", "service:db" }) |mode| {
        const project = try model.normalize(arena, "services: {db: {image: alpine}, app: {image: alpine, pid: '" ++ mode ++ "'}}", .{ .fallback = "demo" });
        for ([_]Command{ .plan, .up, .run }) |command| {
            const temporary: ?Str = if (command == .run) "app" else null;
            const failure = if (eq(u8, mode, "host")) error.HostPidNotGranted else error.SharedPidNamespaceUnavailable;
            try std.testing.expectError(failure, reconcile(arena, project.object, snapshot, command, .{}, temporary));
        }
    }
}

test "PID sharing requires one live private namespace owner before mutation" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const cases = [_]struct { Str, anyerror }{
        .{ "app: {image: x, pid: host}", error.HostPidNotGranted },
        .{ "db: {image: x, scale: 2}, app: {image: x, pid: 'service:db'}", error.AmbiguousPidOwner },
        .{ "db: {image: x, pid: 'service:base'}, base: {image: x}, app: {image: x, pid: 'service:db'}", error.NestedPidNamespace },
        .{ "db: {image: x}, app: {image: x, pid: 'service:db', depends_on: {db: {condition: service_completed_successfully}}}", error.PidOwnerMustRun },
    };
    for (cases) |case| {
        const yaml = try std.fmt.allocPrint(arena, "services: {{{s}}}", .{case[0]});
        const project = try model.normalize(arena, yaml, .{ .fallback = "trial" });
        const services = project.object.get("services").?.object;
        try std.testing.expectError(case[1], validatePid(services, services.get("app").?.object, true, false));
    }
}

test "multi-bridge planning requires engine support and retains per-service membership" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  app: {image: alpine, networks: [cache, storage]}
        \\  redis: {image: alpine, networks: [cache]}
        \\  db: {image: alpine, networks: {storage: {}}}
        \\networks: {cache: {}, storage: {}}
    , .{ .fallback = "trial" });
    var images = [_]wire.Image{.{ .name = "alpine", .digest = null }};
    var snapshot = wire.Snapshot{
        .capacity = 3,
        .containers = &.{},
        .images = &images,
        .named_networks = true,
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    try t.expectError(error.MultipleBridgeNetworksUnsupported, build(arena, project.object, snapshot, .up));
    snapshot.multi_bridge = true;
    const steps = try build(arena, project.object, snapshot, .up);
    var found: usize = 0;
    for (steps) |step| {
        if (step.action != .create) continue;
        var owner = step.request.?.owner;
        try owner.validateLayout();
        try t.expectEqualStrings("trial_cache,trial_storage", owner.layout);
        const expected: u8 = if (eq(u8, owner.service, "app")) 3 else if (eq(u8, owner.service, "redis")) 1 else 2;
        try t.expectEqual(expected, owner.membership);
        owner.membership = 4;
        try t.expectError(error.InvalidNetworkName, owner.validateLayout());
        found += 1;
    }
    try t.expectEqual(3, found);
}

test "always-recreate-deps replaces implicit replicas within the selected closure" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const input =
        \\services:
        \\  app: {image: alpine, depends_on: [dep]}
        \\  dep: {image: alpine, scale: 2, depends_on: [db]}
        \\  db: {image: alpine}
        \\  unrelated: {image: alpine}
    ;
    const all = try model.normalize(arena, input, .{ .fallback = "test" });
    const digest = &@as([64]u8, @splat('a'));
    var snapshot = wire.Snapshot{
        .capacity = 5,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = digest }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const initial = try build(arena, all.object, snapshot, .up);
    var containers: std.ArrayList(wire.Container) = .empty;
    for (initial) |step| {
        if (step.action != .create) continue;
        const owner = step.request.?.owner;
        const name = step.request.?.route["/create?name=".len..];
        const id = try arena.alloc(u8, 64);
        @memset(id, 'b' + @as(u8, @intCast(containers.items.len)));
        try containers.append(arena, .{
            .id = id,
            .name = name,
            .owner = owner,
            .state = .running,
            .digest = digest,
            .private = true,
            .published = false,
            .bound = false,
        });
    }
    try t.expectEqual(5, containers.items.len);
    snapshot.containers = containers.items;
    const cases = [_]struct { targets: []const Str, force: bool, count: usize, deps: bool = true }{
        .{ .targets = &.{}, .force = false, .count = 0 },
        .{ .targets = &.{"app"}, .force = false, .count = 3 },
        .{ .targets = &.{"app"}, .force = true, .count = 4 },
        .{ .targets = &.{ "app", "dep" }, .force = false, .count = 1 },
        .{ .targets = &.{"app"}, .force = false, .count = 0, .deps = false },
    };
    for (cases) |case| {
        var selection: @import("profiles.zig").Selection = .{
            .mode = .startup,
            .dependencies = case.deps,
        };
        for (case.targets) |key| try selection.targets.put(arena, key, .null);
        const selected = try model.normalize(arena, input, .{
            .fallback = "test",
            .selection = &selection,
        });
        const steps = try reconcile(arena, selected.object, snapshot, .up, .{
            .force = if (case.force) selection.targets else null,
            .force_dependencies = selection.targets,
        }, null);
        var count: usize = 0;
        for (steps) |step| {
            if (step.action != .create) continue;
            try t.expectEqual(Replacement.forced, step.replacement.?);
            try t.expect(!eq(u8, step.service, "unrelated"));
            try t.expect(case.force or !selection.targets.contains(step.service));
            count += 1;
        }
        try t.expectEqual(case.count, count);
    }
}

test "one-off alias visibility is opt-in while service aliases remain configured" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena, "services: {app: {image: alpine, networks: {default: {aliases: [web, api]}}}}", .{ .fallback = "demo" });
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    for ([_]bool{ false, true }) |use_aliases| {
        const steps = try reconcile(arena, project.object, snapshot, .run, .{ .use_aliases = use_aliases }, "app");
        const req = steps[1].request.?;
        const decoded = try std.json.parseFromSliceLeaky(struct {
            WickNetworkAliases: []const Str = &.{},
        }, arena, req.body, .{ .ignore_unknown_fields = true });
        const expected: []const Str = if (use_aliases) &.{ "app", "web", "api" } else &.{};
        try t.expectEqual(expected.len, decoded.WickNetworkAliases.len);
        for (expected, decoded.WickNetworkAliases) |want, actual| try t.expectEqualStrings(want, actual);
        try t.expect(std.mem.startsWith(u8, req.owner.service, "run-"));
    }
}
