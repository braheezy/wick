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

pub const Command = enum { up, down, start, stop, restart, kill, pause, unpause, rm, wait, ps, events, top, cp, commit, @"export", port, images, plan, build, logs, exec, attach, run };
pub const Action = enum { pull, keep, wait, healthy, restart, stop, remove, create, start };
pub const Replacement = enum { forced, pid_peer, network_peer, ipc_peer, image, configuration, unavailable_root };
pub const Step = struct {
    start_bindings: []const publish.Binding = &.{},
    start_hints: publish.Hints = @splat(0),
    replacement: ?Replacement = null,
    cleanup: enum { none, service, orphan } = .none,
    hook_service: ?Str = null,
    remove_anonymous: bool = false,
    previous_id: ?Str = null,
    optional: bool = false,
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
    shared_volumes: []const @import("volumes_from.zig").Origin = &.{},
    bindings: []const publish.Binding = &.{},
    port_hints: publish.Hints = @splat(0),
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
    link_local: std.AutoHashMapUnmanaged(u64, void) = .empty,

    legacy_publisher: bool = false,
    hosts: [publish.per_pool]usize = undefined,
    host_count: usize = 0,
    vip: bool = false,
    bound: bool = false,
    reserved: Names = .{},
    aliases: Names = .{},

    fn reserveLocal(self: *Budget, a: Allocator, local: @import("../network/LinkLocal.zig")) !void {
        for (local.ips) |ip| {
            if (ip == 0) break;
            const key = (@as(u64, local.lane) << 32) | ip;
            const slot = try self.link_local.getOrPut(a, key);
            if (slot.found_existing) return error.DuplicateIPAddress;
        }
    }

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
    runs: [model.services_max]?u16 = @splat(null),
    next: [wire.slots]?u16 = undefined,
    by_number: [wire.slots]?*const wire.Container = @splat(null),
    highest: usize = 0,

    // Only validated same-project owners can reach this path. Do not
    // release slots or bindings from the budget without scheduling removal.
    fn orphan(self: *Inventory, arena: Allocator, container: wire.Container, services: Map, index_in_snapshot: usize) !bool {
        const declared = self.declared orelse return false;
        const owner = container.owner.?;
        // Compose 5.8.1 pkg/compose/down.go groups selected one-offs with
        // their service. Keep them separate from numbered replicas.
        if (self.command == .down) {
            if (owner.one_off_service) |service| {
                if (services.getIndex(service)) |index_service| {
                    self.next[index_in_snapshot] = self.runs[index_service];
                    self.runs[index_service] = @intCast(index_in_snapshot);
                    return true;
                }
            }
        }
        const legacy_down = self.command == .down and owner.one_off_service == null and
            legacyRunAlias(owner.service) and !declared.contains(owner.service);
        if (!legacy_down and !isOrphan(container, declared)) return false;
        var step = Step{
            .action = .stop,
            .cleanup = .orphan,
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
            if (own and try self.orphan(arena, container, services, i)) continue;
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
                    const alias = try std.ascii.allocLowerString(arena, if (container.alias.len != 0) container.alias else owner.service);
                    try budget.aliases.put(arena, alias, {});
                } else if (eq(u8, container.joined_project, project) or
                    (snapshot.shared_network != null and eq(u8, snapshot.shared_network.?, network_name)))
                {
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
                for (container.bindings) |b| try budget.reserve(if (b.host == 0) 0 else b.key());
            }
            if (container.bound) budget.bound = true;
        }
        return budget;
    }

    fn appendTeardown(self: *const Inventory, arena: Allocator, steps: *std.ArrayList(Step), teardown: []Step) !void {
        std.mem.reverse(Step, teardown);
        // Startup needs the freed slots first. Down removes orphans last.
        if (self.command != .down) try steps.appendSlice(arena, self.orphans.items);
        try steps.appendSlice(arena, teardown);
        if (self.command == .down) try steps.appendSlice(arena, self.orphans.items);
    }

    fn teardownRuns(self: *const Inventory, arena: Allocator, snapshot: wire.Snapshot, index_service: usize, grace_s: u8, teardown: *std.ArrayList(Step)) !void {
        var slot = self.runs[index_service];
        while (slot) |i| : (slot = self.next[i]) {
            std.debug.assert(self.next[i] == null or self.next[i].? < i);
            const record = snapshot.containers[i];
            const owner = record.owner.?;
            var step = Step{
                .action = .remove,
                .service = owner.service,
                .hook_service = owner.one_off_service.?,
                .id = record.id,
                .grace_s = grace_s,
                .cleanup = .service,
            };
            try teardown.append(arena, step);
            step.action = .stop;
            if (record.state == .running or record.restarting) try teardown.append(arena, step);
        }
    }

    fn remaining(self: *const Inventory, arena: Allocator, command: Command, grace_s: u8, wait_existing: bool, startup: *std.ArrayList(Step), teardown: *std.ArrayList(Step)) !void {
        // Unclaimed records are replacements or surplus replicas. Explicit
        // lifecycle commands visit all existing numbers regardless of scale.
        for (self.by_number[0..self.highest]) |item| {
            const old = item orelse continue;
            var step = Step{
                .service = old.owner.?.service,
                .cleanup = if (command == .down) .service else .none,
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
                    step.start_bindings = old.bindings;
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
            if (b.range) |span| {
                if (b.host != 0 or span.first == 0 or span.last <= span.first) return error.InvalidSnapshot;
            }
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

// Compose v5.8.1 pkg/compose/reconcile.go planServiceStart evaluates
// conditions even when all replicas are already running. Retain only the
// running providers needed by those waits for a plain start.
fn observedProviders(services: Map, snapshot: wire.Snapshot, name: Str) ![model.services_max]bool {
    // reconcile.go observedAnyContainer includes project orphans. A
    // service with no replicas is a no-op if the project already exists.
    const exists = for (snapshot.containers) |container| {
        const owner = container.owner orelse continue;
        if (owner.one_off_service == null and eq(u8, owner.project, name)) break true;
    } else false;
    var providers: [model.services_max]bool = @splat(false);
    for (services.values()) |service| {
        if (!exists and replicas.count(service.object) > 0) return error.NoContainerToStart;
        const deps = service.object.get("depends_on") orelse continue;
        for (deps.object.keys(), deps.object.values()) |key, edge| {
            if (eq(u8, edge.object.get("condition").?.string, "service_started")) continue;
            const index = services.getIndex(key) orelse continue;
            providers[index] = true;
        }
    }
    return providers;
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
        command: Command,
    ) !void {
        const deps = service.get("depends_on") orelse return;
        for (deps.object.keys(), deps.object.values()) |dep, options| {
            // Compose v5.8.1 restart.go prepareRestartProject retains
            // only edges that explicitly propagate restarts.
            if (command == .restart and !options.object.contains("restart")) continue;
            const required = options.object.get("required").?.bool;
            const idx = services.getIndex(dep) orelse {
                if (!required) continue;
                return error.UndefinedDependency;
            };
            // Compose v5.8.1 dependency_wait.go shouldWaitForDependency.
            if (replicas.count(services.values()[idx].object) == 0) continue;
            const condition = options.object.get("condition").?.string;
            const action: Action = if (eq(u8, condition, "service_healthy")) .healthy else if (eq(u8, condition, "service_completed_successfully")) .wait else continue;
            // Indices survive reallocations as more services join the same gate.
            const position = if (action == .healthy) &self.checked[idx] else &self.waited[idx];
            if (position.* == null) {
                position.* = startup.items.len;
                try startup.append(arena, .{ .action = action, .service = dep, .optional = !required });
            }
            if (required) startup.items[position.*.?].optional = false;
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
fn explicitTarget(service: Map, field: Str) ?Str {
    const value = service.get(field) orelse return null;
    return std.mem.cutPrefix(u8, value.string, "container:");
}

fn validatePid(services: Map, service: Map, supported: bool, host_allowed: bool) !void {
    const mode = service.get("pid") orelse return;
    if (eq(u8, mode.string, "private")) return;
    if (eq(u8, mode.string, "host")) {
        if (!host_allowed) return error.HostPidNotGranted;
        if (networkPeer(service) != null or explicitTarget(service, "network_mode") != null) return error.ConflictingNamespaces;
        if (service.get("ipc")) |ipc| {
            if (!eq(u8, ipc.string, "private")) return error.ConflictingNamespaces;
        }
        return;
    }
    if (!supported) return error.SharedPidNamespaceUnavailable;
    if (explicitTarget(service, "pid") != null) return;
    const peer = std.mem.cutPrefix(u8, mode.string, "service:") orelse
        return error.SharedPidNamespaceUnavailable;
    if (networkPeer(service)) |net_target| {
        if (!eq(u8, net_target, peer)) return error.ConflictingNamespaces;
    }
    if (service.get("ipc")) |mode_ipc| {
        if (explicitTarget(service, "ipc") == null and !eq(u8, mode_ipc.string, "private") and !eq(u8, mode_ipc.string, mode.string)) return error.ConflictingNamespaces;
    }
    const owner = services.get(peer) orelse return error.PidOwnerRequired;
    if (replicas.count(owner.object) == 0 or owner.object.contains("provider")) return error.PidOwnerRequired;
    if (owner.object.get("pid")) |parent| {
        if (!eq(u8, parent.string, "private")) return error.NestedPidNamespace;
    }
    const deps = service.get("depends_on") orelse return error.PidOwnerRequired;
    const edge = deps.object.get(peer) orelse return error.PidOwnerRequired;
    if (eq(u8, edge.object.get("condition").?.string, "service_completed_successfully"))
        return error.PidOwnerMustRun;
}

fn peerReason(service: Map, replaced: bool) ?Replacement {
    if (!replaced) return null;
    if (ipcPeer(service) != null) return .ipc_peer;
    return if (networkPeer(service) != null) .network_peer else .pid_peer;
}

fn namespacePeer(service: Map) ?Str {
    if (ipcPeer(service)) |peer| return peer;
    if (networkPeer(service)) |peer| return peer;
    const pid = service.get("pid") orelse return null;
    return std.mem.cutPrefix(u8, pid.string, "service:");
}

fn networkPeer(service: Map) ?Str {
    const mode = service.get("network_mode") orelse return null;
    return std.mem.cutPrefix(u8, mode.string, "service:");
}

fn ipcPeer(service: Map) ?Str {
    const mode = service.get("ipc") orelse return null;
    return std.mem.cutPrefix(u8, mode.string, "service:");
}

fn validateSlots(a: std.mem.Allocator, services: Map, snapshot: wire.Snapshot, name: Str, occupied: usize, providers: ?Map) !void {
    const host_allowed = wire.hostPidAllowed(snapshot.host_pid, name);
    var needed = occupied;
    for (services.values()) |service| {
        var spec = service.object;
        // Only the runner is planned. Its peers are checked against the
        // selected project and must already be running in the snapshot.
        if (providers != null) {
            if (namespacePeer(spec)) |peer| {
                spec = try spec.clone(a);
                try model.implicitDependency(a, &spec, peer, true);
            }
        }
        const owners = providers orelse services;
        if (replicas.count(spec) != 0) try @import("volumes_from.zig").validateProviders(spec, owners);
        try validatePid(owners, spec, snapshot.service_pid, host_allowed);
        try validateIpc(owners, spec, snapshot.service_ipc);
        try validateNetworkPeer(owners, spec, snapshot.service_network);
        needed += replicas.count(service.object);
        if (needed > snapshot.capacity) return error.InsufficientServiceSlots;
    }
}

fn validateIpc(services: Map, service: Map, supported: bool) !void {
    const mode = service.get("ipc") orelse return;
    if (eq(u8, mode.string, "private")) return;
    if (!supported) return error.SharedIpcUnavailable;
    if (explicitTarget(service, "ipc") != null) {
        if (service.contains("shm_size")) return error.ConflictingSharedMemory;
        return;
    }

    if (networkPeer(service)) |target| {
        if (!eq(u8, target, ipcPeer(service) orelse return error.ConflictingNamespaces))
            return error.ConflictingNamespaces;
    }
    const peer = ipcPeer(service) orelse return;
    if (service.contains("shm_size")) return error.ConflictingSharedMemory;
    const target = services.get(peer) orelse return error.IpcOwnerRequired;
    const ipc = target.object.get("ipc") orelse return error.IpcOwnerRequired;
    if (!eq(u8, ipc.string, "shareable") or replicas.count(target.object) == 0 or target.object.contains("provider"))
        return error.IpcOwnerRequired;
    const deps = service.get("depends_on") orelse return error.IpcOwnerRequired;
    const edge = deps.object.get(peer) orelse return error.IpcOwnerRequired;
    if (eq(u8, edge.object.get("condition").?.string, "service_completed_successfully")) return error.IpcOwnerMustRun;
}

fn validateNetworkPeer(services: Map, service: Map, supported: bool) !void {
    if (networkPeer(service) == null and explicitTarget(service, "network_mode") == null) return;
    if (!supported) return error.SharedNetworkNamespaceUnavailable;
    for ([_]Str{ "networks", "ports", "links", "dns", "dns_search", "dns_opt", "extra_hosts", "mac_address", "hostname", "sysctls" }) |key| {
        if (service.contains(key)) return error.ConflictingNetworks;
    }
    const peer = networkPeer(service) orelse return;
    const owner = services.get(peer) orelse return error.NetworkOwnerRequired;
    if (replicas.count(owner.object) == 0 or owner.object.contains("provider")) return error.NetworkOwnerRequired;
    if (owner.object.get("pid")) |pid| {
        if (!eq(u8, pid.string, "private")) return error.ConflictingNamespaces;
    }
    if (owner.object.get("network_mode")) |mode| {
        if (!eq(u8, mode.string, "none")) return error.NestedNetworkNamespace;
    }

    const deps = service.get("depends_on") orelse return error.NetworkOwnerRequired;
    const edge = deps.object.get(peer) orelse return error.NetworkOwnerRequired;
    if (eq(u8, edge.object.get("condition").?.string, "service_completed_successfully")) return error.NetworkOwnerMustRun;
}

pub const Recreate = struct {
    force: ?Map = null,
    force_dependencies: ?Map = null,
    preserve: bool = false,
    wait_existing: bool = false,
    declared: ?Map = null,
    warn_orphans: ?Map = null,
    remove_one_off: bool = true,
    hook_providers: ?Map = null,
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
fn checkNames(arena: Allocator, project: Str, sep: u8, services: Map, temporary: ?Str) !void {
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
            const name = if (custom) |v| v.string else try wire.replicaName(&buf, project, sep, key, i + 1);
            const folded = try std.ascii.allocLowerString(arena, name);
            if ((try desired.getOrPut(arena, folded)).found_existing) return error.NameInUse;
        }
    }
}

fn restartAfterChange(service: Map, services: Map, changed: []const bool) bool {
    const deps = service.get("depends_on") orelse return false;
    for (deps.object.keys(), deps.object.values()) |name, edge| {
        if (!edge.object.contains("restart")) continue;
        const index = services.getIndex(name) orelse continue;
        if (changed[index]) return true;
    }
    return false;
}

fn markReplacements(steps: []Step, propagate: bool) bool {
    var changed = false;
    for (steps) |*step| {
        if (propagate and step.action == .keep) step.action = .restart;
        // Compose v5.8.1 pkg/compose/reconcile.go marks recreations,
        // not scale-up. Repairing a missing primary restores the dependency.
        if (step.action == .restart) changed = true;
        if (step.action == .create and (step.number == 1 or step.previous_id != null)) changed = true;
    }
    return changed;
}

const ReplicaChanges = struct {
    any: [model.services_max]bool = @splat(false),
    first_created: [model.services_max]bool = @splat(false),
    namespace_changed: [model.services_max]bool = @splat(false),

    fn record(self: *ReplicaChanges, index: usize, steps: []Step, propagate: bool) void {
        // Template.expand emits replica 1 first. A restart replaces its
        // namespaces but keeps storage. Later replicas affect restart edges.
        self.any[index] = markReplacements(steps, propagate);
        self.first_created[index] = steps[0].action == .create;
        self.namespace_changed[index] = self.first_created[index] or steps[0].action == .restart;
    }

    fn replacesPeer(self: *const ReplicaChanges, service: Map, services: Map, policy: Recreate) bool {
        if (policy.hook_providers != null) return false;
        const peer = namespacePeer(service) orelse return false;
        return self.namespace_changed[services.getIndex(peer).?];
    }
};

pub fn reconcile(arena: std.mem.Allocator, project: Map, snapshot: wire.Snapshot, command: Command, policy: Recreate, temporary: ?Str) ![]Step {
    try validate(arena, snapshot);
    const name = project.get("name").?.string;
    const services = project.get("services").?.object;
    const indices = try model.order(services);
    const order = indices[0..services.count()];
    var inventory = Inventory{ .declared = policy.declared, .command = command };
    var budget = try inventory.index(arena, snapshot, name, network.projectName(project), services, temporary);
    var changes = ReplicaChanges{};
    const starting = command == .up or command == .plan or command == .run;
    if (starting) {
        try validateSlots(arena, services, snapshot, name, budget.count, policy.hook_providers);
        try checkNames(arena, name, model.separator(project), services, temporary);
    }

    var steps: std.ArrayList(Step) = .empty;
    var teardown: std.ArrayList(Step) = .empty;
    var startup: std.ArrayList(Step) = .empty;
    var barriers = Barriers{};
    const providers = if (command == .start) try observedProviders(services, snapshot, name) else @as([model.services_max]bool, @splat(false));
    for (order) |index| {
        const key = services.keys()[index];
        try inventory.select(snapshot, index);
        const service = services.values()[index].object;
        const lifecycle = @import("lifecycle.zig");
        const stop_timeout: ?u8 = if (service.get("stop_grace_period")) |v|
            try lifecycle.grace(v.string)
        else
            null;
        const grace_s = stop_timeout orelse lifecycle.default_s;
        const desired = if (starting) replicas.count(service) else 0;
        if (desired > 0 or command == .start or command == .restart)
            try barriers.append(arena, &startup, services, key, service, command);
        if (desired > 0) {
            const template = try prepare(arena, .{
                .stop_timeout = stop_timeout,
                .project = project,
                .hook = policy.hook_providers != null,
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
            const replace_peer = changes.replacesPeer(service, services, policy);
            const replace_volumes = try @import("volumes_from.zig").changed(template.request.shared_volumes, services, &changes.first_created, policy.hook_providers);
            const first = startup.items.len;
            try template.expand(arena, &startup, &inventory, budget.reserved, .{
                .temporary_alias = if (one_off) alias else null,
                .use_aliases = one_off and policy.use_aliases,
                .auto_remove = one_off and policy.remove_one_off,
                .desired = desired,
                .digest = local,
                .preserve = policy.preserve,
                .peer_changed = peerReason(service, replace_peer),
                .force = replace_peer or replace_volumes or policy.forced(key),
                .grace_s = grace_s,
            });
            const propagate = !policy.preserve and restartAfterChange(service, services, &changes.any);
            changes.record(index, startup.items[first..], propagate);
        }
        try inventory.teardownRuns(arena, snapshot, index, grace_s, &teardown);
        try inventory.remaining(arena, command, grace_s, policy.wait_existing or providers[index], &startup, &teardown);
    }
    try inventory.appendTeardown(arena, &steps, teardown.items);
    try steps.appendSlice(arena, startup.items);
    return steps.items;
}

const Input = struct {
    stop_timeout: ?u8,
    hook: bool = false,
    project: Map,
    key: Str,
    service: Map,
    snapshot: wire.Snapshot,

    fn linkContext(in: Input) @import("links.zig").Context {
        return .{
            .project = in.project,
            .service = in.service,
            .available = in.snapshot.service_links,
            .containers = if (in.hook) &.{} else in.snapshot.containers,
        };
    }
};

fn uniqueAlias(arena: Allocator) !Str {
    var random: [8]u8 = undefined;
    std.c.arc4random_buf(&random, random.len);
    return std.fmt.allocPrint(arena, "run-{s}", .{std.fmt.bytesToHex(random, .lower)});
}

const Security = struct {
    groups: ?Value = null,
    container_init: ?bool = null,
    sysctls: ?Value = null,
    private_uts: bool = false,
    devices: ?Value = null,
    rules: ?Value = null,
    cgroup_mode: ?Value = null,
    guest_userns: bool = false,
    no_new_privileges: bool = false,
    added: @import("../container/capabilities.zig") = .{},
    dropped: @import("../container/capabilities.zig").Drops = .{},
    fn parse(service: Map, snapshot: wire.Snapshot) !Security {
        if (service.contains("privileged")) return error.UnsupportedServiceField;
        if (!snapshot.task_limits and (service.contains("cpuset") or service.contains("oom_score_adj") or service.contains("memswap_limit")))
            return error.UnsupportedLimits;
        var result = Security{
            .sysctls = try networkSysctls(service, snapshot.network_sysctls),
            .private_uts = service.contains("uts"),
            .devices = service.get("devices"),
            .rules = service.get("device_cgroup_rules"),
            .cgroup_mode = service.get("cgroup"),
            .guest_userns = service.contains("userns_mode"),
            .no_new_privileges = service.contains("security_opt"),
        };
        if (service.get("init")) |setting| {
            if (setting.bool and !snapshot.container_init) return error.ContainerInitUnavailable;
            if (setting.bool) {
                if (service.get("pid")) |pid| {
                    if (!eq(u8, pid.string, "private")) return error.InitRequiresPrivatePid;
                }
            }
            result.container_init = setting.bool;
        }
        if (service.get("group_add")) |groups| {
            if (groups.array.items.len != 0) {
                if (!snapshot.supplementary_groups) return error.SupplementaryGroupsUnavailable;
                if (service.get("pid")) |pid| {
                    if (!eq(u8, pid.string, "private")) return error.SharedPidIdentity;
                }
                result.groups = groups;
            }
        }
        if (service.get("cap_add")) |caps| for (caps.array.items) |item| {
            try result.added.add(item.string);
        };
        if (service.get("cap_drop")) |caps| for (caps.array.items) |item| {
            try result.dropped.add(item.string);
        };
        if (result.added.mask & result.dropped.low() != 0) return error.ConflictingCapabilities;
        if (result.dropped.named != 0 and !snapshot.named_capability_drops) return error.CapabilitiesUnavailable;
        if ((result.added.mask != 0 or !result.dropped.empty()) and !snapshot.capabilities) return error.CapabilitiesUnavailable;
        return result;
    }
};
const HostConfig = struct {
    Annotations: ?Value = null,
    security: Security = .{},
    cpuset: Str = "",
    limits: @import("../container/Limits.zig") = .{},
    process_limits: @import("../container/ProcessLimits.zig") = .{},
    NetworkMode: Str,
    ipc_mode: Str = "",
    pid_mode: Str = "",
    PortBindings: ?publish.Ports,
    Mounts: []const mounts.Mount,
    VolumesFrom: []const Str = &.{},
    ExtraHosts: []const Str,
    Links: []const Str = &.{},
    resolver: @import("../network/resolv.zig").Config = .{},
    logging: ?@import("../container/LogConfig.zig") = null,
    policy: @import("../container/restart.zig"),
    AutoRemove: bool = false,
    ReadonlyRootfs: bool = false,
    private_tmp: bool = false,
    mount_limits: @import("../container/MountLimits.zig") = .{},

    // Preserve the existing service hash when no image mounts are requested.
    fn writeMount(writer: *std.json.Stringify, entry: mounts.Mount) !void {
        try writer.beginObject();
        inline for (@typeInfo(mounts.Mount).@"struct".field_names) |field| {
            if ((!eq(u8, field, "WickPrivate") or entry.WickPrivate) and
                (!eq(u8, field, "WickLaterSources") or entry.WickLaterSources != 0) and
                (!eq(u8, field, "ImageOptions") or entry.ImageOptions != null))
            {
                try writer.objectField(field);
                try writer.write(@field(entry, field));
            }
        }
        try writer.endObject();
    }

    fn writeIsolation(self: HostConfig, writer: *std.json.Stringify) !void {
        if (self.security.devices) |list| try @import("devices.zig").write(writer, list);
        if (self.security.rules) |rules| {
            try writer.objectField("DeviceCgroupRules");
            try writer.write(rules);
        }
        if (self.security.cgroup_mode) |mode| {
            try writer.objectField("CgroupnsMode");
            try writer.write(mode.string);
        }
        if (self.security.guest_userns) {
            try writer.objectField("UsernsMode");
            try writer.write("host");
        }
        if (self.ipc_mode.len != 0) {
            try writer.objectField("IpcMode");
            try writer.write(self.ipc_mode);
        }
        if (self.security.container_init) |enabled_init| {
            try writer.objectField("Init");
            try writer.write(enabled_init);
        }
        if (self.security.groups) |groups| {
            try writer.objectField("GroupAdd");
            try writer.write(groups);
        }
        if (self.security.private_uts) {
            try writer.objectField("UTSMode");
            try writer.write("private");
        }
        if (self.security.no_new_privileges) {
            try writer.objectField("SecurityOpt");
            try writer.write(&[_]Str{"no-new-privileges=true"});
        }
        try @import("memory_mounts.zig").write(writer, self.mount_limits, self.private_tmp);
        if (self.ReadonlyRootfs) {
            try writer.objectField("ReadonlyRootfs");
            try writer.write(true);
        }
        if (self.security.added.mask != 0) {
            try writer.objectField("CapAdd");
            try writer.write(self.security.added);
        }
        if (!self.security.dropped.empty()) {
            try writer.objectField("CapDrop");
            try writer.write(self.security.dropped);
        }
    }

    fn writeResolver(self: HostConfig, writer: *std.json.Stringify) !void {
        if (self.Links.len != 0) {
            try writer.objectField("Links");
            try writer.write(self.Links);
        }
        if (self.resolver.servers.len != 0) {
            try writer.objectField("Dns");
            try writer.write(self.resolver.servers);
        }
        if (self.resolver.search.len != 0) {
            try writer.objectField("DnsSearch");
            try writer.write(self.resolver.search);
        }
        if (self.resolver.options.len != 0) {
            try writer.objectField("DnsOptions");
            try writer.write(self.resolver.options);
        }
    }

    fn writeLimits(self: HostConfig, writer: *std.json.Stringify) !void {
        if (self.limits.parent) |parent| {
            try writer.objectField("CgroupParent");
            try writer.write(parent.get());
        }
        if (self.limits.reservation_bytes != 0) {
            try writer.objectField("MemoryReservation");
            try writer.write(self.limits.reservation_bytes);
        }
        if (self.limits.cpu_zero) {
            try writer.objectField("CpusetCpus");
            try writer.write(self.cpuset);
        }
        if (self.limits.oom_score != 0) {
            try writer.objectField("OomScoreAdj");
            try writer.write(self.limits.oom_score);
        }
        if (self.limits.memory_swap != 0) {
            try writer.objectField("MemorySwap");
            try writer.write(self.limits.memory_swap);
        }
        if (self.limits.cpu_shares != 0) {
            try writer.objectField("CpuShares");
            try writer.write(self.limits.cpu_shares);
        }
        if (self.limits.memory_bytes != 0) {
            try writer.objectField("Memory");
            try writer.write(self.limits.memory_bytes);
        }
        if (self.limits.cpu_period_us != 0) {
            try writer.objectField("CpuPeriod");
            try writer.write(self.limits.cpu_period_us);
        }
        if (self.limits.cpu_quota_us != 0) {
            try writer.objectField("CpuQuota");
            try writer.write(self.limits.cpu_quota_us);
        }
        if (self.limits.nano_cpus != 0) {
            try writer.objectField("NanoCpus");
            try writer.write(self.limits.nano_cpus);
        }
        if (self.limits.pids) |count| {
            try writer.objectField("PidsLimit");
            try writer.write(count);
        }
    }

    pub fn jsonStringify(self: HostConfig, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        if (self.Annotations) |annotations| {
            try writer.objectField("Annotations");
            try writer.write(annotations);
        }
        try self.writeIsolation(writer);
        if (self.security.sysctls) |map| {
            try writer.objectField("Sysctls");
            try writer.write(map);
        }
        if (self.process_limits.mask) |mask| {
            try writer.objectField("Umask");
            try writer.write(mask);
        }
        if (self.process_limits.count != 0) {
            try writer.objectField("Ulimits");
            try writer.write(self.process_limits.slice());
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
        try self.writeLimits(writer);
        try self.writeResolver(writer);
        if (self.logging) |config| {
            try writer.objectField("LogConfig");
            try writer.write(config);
        }
        if (self.VolumesFrom.len != 0) {
            try writer.objectField("VolumesFrom");
            try writer.write(self.VolumesFrom);
        }
        try writer.objectField("Mounts");
        try writer.beginArray();
        for (self.Mounts) |mount_spec| try writeMount(writer, mount_spec);
        try writer.endArray();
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
    StopTimeout: ?u8 = null,
    Image: Str,
    Cmd: Value,
    Entrypoint: Value,
    Env: []const Str,
    WorkingDir: Str,
    HostConfig: HostConfig,
    ExposedPorts: @import("../network/Exposed.zig") = .{},
    WickConfigs: []const @import("../container/ConfigFile.zig") = &.{},
    WickCompose: ?wire.Owner = null,
    WickBindingDefaults: ?@import("../network/publish.zig").Defaults = null,
    WickNetworkLabels: ?@import("../network/NetworkLabels.zig").Wire = null,
    WickAuxAddresses: ?@import("../network/Auxiliary.zig").Wire = null,
    WickDependsOn: ?Str = null,
    WickOptionalDependencies: ?@import("dependency_label.zig").Mask = null,
    WickMacAddresses: []const Str = &.{},
    WickGatewayLane: ?u3 = null,
    WickGatewayPriorities: ?[8]i64 = null,
    WickLinkLocal: ?@import("../network/LinkLocal.zig") = null,
    WickInterfaces: []const Str = &.{},
    WickNetworkAliases: []const Str = &.{},
    WickDisableServiceAlias: bool = false,
    Hostname: Str,
    Domainname: Str = "",

    OpenStdin: bool = false,
    Tty: bool = false,
    AttachStdin: bool = false,
    AttachStdout: bool = false,
    AttachStderr: bool = false,
    StdinOnce: bool = false,

    // Omit defaults so existing project hashes remain stable.
    fn omitNetworkField(self: *const @This(), comptime field: []const u8) bool {
        return (eq(u8, field, "WickBindingDefaults") and self.WickBindingDefaults == null) or
            (eq(u8, field, "WickNetworkLabels") and self.WickNetworkLabels == null) or
            (eq(u8, field, "WickAuxAddresses") and self.WickAuxAddresses == null) or
            (eq(u8, field, "WickDependsOn") and self.WickDependsOn == null) or
            (eq(u8, field, "WickMacAddresses") and self.WickMacAddresses.len == 0) or
            (eq(u8, field, "WickGatewayPriorities") and self.WickGatewayPriorities == null) or
            (eq(u8, field, "WickGatewayLane") and self.WickGatewayLane == null) or
            (eq(u8, field, "WickLinkLocal") and self.WickLinkLocal == null) or
            (eq(u8, field, "WickInterfaces") and self.WickInterfaces.len == 0);
    }

    pub fn jsonStringify(self: @This(), writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (@typeInfo(@This()).@"struct".field_names) |field| {
            const omit = (eq(u8, field, "ExposedPorts") and self.ExposedPorts.len == 0) or
                (eq(u8, field, "StopTimeout") and self.StopTimeout == null) or
                (eq(u8, field, "WickOptionalDependencies") and self.WickOptionalDependencies == null) or
                self.omitNetworkField(field) or
                (eq(u8, field, "WickConfigs") and self.WickConfigs.len == 0) or
                (eq(u8, field, "Hostname") and self.Hostname.len == 0) or
                (eq(u8, field, "Domainname") and self.Domainname.len == 0) or
                (eq(u8, field, "OpenStdin") and !self.OpenStdin) or
                (eq(u8, field, "Tty") and !self.Tty) or
                (eq(u8, field, "AttachStdin") and !self.AttachStdin) or
                (eq(u8, field, "AttachStdout") and !self.AttachStdout) or
                (eq(u8, field, "AttachStderr") and !self.AttachStderr) or
                (eq(u8, field, "StdinOnce") and !self.StdinOnce) or
                (eq(u8, field, "WickDisableServiceAlias") and !self.WickDisableServiceAlias) or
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
    links: @import("links.zig").Context,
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
        peer_changed: ?Replacement,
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
                        .start_bindings = old.bindings,
                        .request = if (resume_old and !target.preserve) self.request else null,
                        .grace_s = target.grace_s,
                        .id = old.id,
                    });
                    inventory.by_number[i] = null;
                    continue;
                }
                reason = target.peer_changed orelse if (target.force) .forced else if (!same) .image else if (!unchanged) .configuration else .unavailable_root;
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
        // A run or pre_start alias changes DNS identity only. The Engine
        // checks live endpoint reservations when admitting the new owner.
        if (self.config.WickMacAddresses.len != 0 and number != 1) return error.DuplicateMacAddress;
        if (self.config.WickLinkLocal != null and number != 1) return error.DuplicateIPAddress;
        if (owner.allocation) |req| {
            if (req.ip != 0 and number != 1) return error.DuplicateIPAddress;
        }
        for (owner.allocations) |entry| {
            const req = entry orelse continue;
            if (req.ip != 0 and number != 1) return error.DuplicateIPAddress;
        }
        owner.number = number;
        if (alias) |key| {
            owner.one_off_service = owner.service;
            owner.service = key;
        }
        var result = self.request;
        var config = self.config;
        config.WickCompose = owner;
        if (alias != null or number != 1)
            config.HostConfig.Links = try self.links.plan(arena, number, owner.one_off_service);
        if (alias != null) {
            if (target.use_aliases and !eq(u8, config.HostConfig.NetworkMode, "none") and
                !eq(u8, config.HostConfig.NetworkMode, "host") and !std.mem.startsWith(u8, config.HostConfig.NetworkMode, "container:"))
            {
                if (!config.WickDisableServiceAlias) config.WickNetworkAliases = try std.mem.concat(arena, Str, &.{
                    &.{self.request.owner.service},
                    config.WickNetworkAliases,
                });
            } else config.WickNetworkAliases = &.{};
            // Keep the unique run alias even when the service alias is disabled.
            config.WickDisableServiceAlias = false;
        }
        var buffer: [64]u8 = undefined;
        result.owner = owner;
        const name = try owner.name(&buffer);
        if (config.WickDisableServiceAlias and !@import("../network/discovery.zig").validName(name))
            return error.InvalidDNSContainerName;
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

fn ipcMode(arena: Allocator, in: Input) !Str {
    if (ipcPeer(in.service)) |peer| return containerMode(arena, in, peer);
    return if (in.service.get("ipc")) |mode| mode.string else "";
}

fn pidMode(arena: Allocator, in: Input) !Str {
    const pid = in.service.get("pid") orelse return "";
    if (eq(u8, pid.string, "private") or eq(u8, pid.string, "host")) return pid.string;
    if (explicitTarget(in.service, "pid") != null) return pid.string;
    const peer = std.mem.cutPrefix(u8, pid.string, "service:") orelse return error.SharedPidNamespaceUnavailable;
    return containerMode(arena, in, peer);
}

// Compose v5.8.1 pkg/compose/pre_start.go resolveHookServiceReferences.
// Use the live name, including custom names. The Engine checks project
// membership again and pins the full ID when creating the runner.
fn hookTarget(containers: []const wire.Container, project: Str, peer: Str) !Str {
    var target: ?Str = null;
    for (containers) |container| {
        const owner = container.owner orelse continue;
        if (owner.one_off_service != null or !eq(u8, owner.project, project) or !eq(u8, owner.service, peer)) continue;
        if (owner.number != 1) continue;
        if (target != null) return error.AmbiguousNamespaceOwner;
        if (container.state != .running or container.restarting or container.paused) return error.NamespaceOwnerRequired;
        target = container.name;
    }
    return target orelse error.NamespaceOwnerRequired;
}

// Compose v5.8.1 pkg/compose/service_containers.go resolveServiceReferences
// uses the first canonical name. Managed service replicas start at 1.
fn containerMode(arena: Allocator, in: Input, peer: Str) !Str {
    if (in.hook) {
        const name = try hookTarget(in.snapshot.containers, in.project.get("name").?.string, peer);
        return std.fmt.allocPrint(arena, "container:{s}", .{name});
    }
    const target = in.project.get("services").?.object.get(peer) orelse return error.NamespaceOwnerRequired;
    if (target.object.get("container_name")) |custom|
        return std.fmt.allocPrint(arena, "container:{s}", .{custom.string});
    const sep = model.separator(in.project);
    return std.fmt.allocPrint(arena, "container:{s}{c}{s}{c}1", .{ in.project.get("name").?.string, sep, peer, sep });
}

// Engine API v1.52 ContainerCreate. Hash the effective request in fixed field
// order, excluding dependency order, project metadata and YAML spelling.
fn networkSysctls(service: Map, supported: bool) !?Value {
    const map = service.get("sysctls") orelse return null;
    if (!supported) return error.UnsupportedSysctls;
    return map;
}

fn processOption(service: Map, key: Str, available: bool, failure: anyerror) !Str {
    const value = service.get(key) orelse return "";
    if (value.string.len != 0 and !available) return failure;
    return value.string;
}

fn restartPolicy(in: Input, volumes: []const mounts.Mount) !@import("../container/restart.zig") {
    const Policy = @import("../container/restart.zig");
    const policy = if (in.service.get("restart")) |v| try @import("lifecycle.zig").restart(v.string) else Policy{};
    if (policy.mode == .no) return policy;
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

fn serviceText(service: Map, key: Str) Str {
    const value = service.get(key) orelse return "";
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

fn serviceLabels(arena: Allocator, in: Input) !?Str {
    if (in.service.contains("labels") and !in.snapshot.container_labels) return error.ContainerLabelsUnavailable;
    if (in.service.contains("annotations") and !in.snapshot.container_annotations) return error.ContainerAnnotationsUnavailable;
    const labels = in.service.get("labels") orelse return null;
    return try std.json.Stringify.valueAlloc(arena, labels, .{});
}

fn checkedHosts(arena: Allocator, in: Input, volumes: []const mounts.Mount) ![]const Str {
    const extra_hosts = try network.engineHosts(arena, in.service);
    if (extra_hosts.len != 0 and !in.snapshot.extra_hosts) return error.ExtraHostsUnavailable;
    if (extra_hosts.len != 0) {
        for (volumes) |v| if (@import("../network/extra_hosts.zig").conflicts(v.Target))
            return error.ExtraHostsMountConflict;
    }
    return extra_hosts;
}

fn serviceProbe(arena: Allocator, service: Map) !?Str {
    const value = service.get("healthcheck") orelse return null;
    const probe = try @import("healthcheck.zig").config(arena, value.object);
    return try std.json.Stringify.valueAlloc(arena, probe, .{});
}

const CheckedNetwork = struct {
    attachment: network.Attachment,
    aliases: network.AliasPlan,
    mode: Str,
    custom: bool,
    macs: []const Str,
    interfaces: []const Str,
    local: ?@import("../network/LinkLocal.zig"),
};

fn checkedNetwork(arena: Allocator, in: Input, budget: *Budget) !CheckedNetwork {
    if (in.service.contains("networks") and budget.foreign_network) return error.NetworkInUse;
    const attachment = try network.attachment(arena, in.project, in.service, in.snapshot.multi_bridge);
    const name = in.project.get("name").?.string;
    const mode = if (networkPeer(in.service)) |peer|
        try containerMode(arena, in, peer)
    else
        try network.mode(in.project, in.snapshot, attachment.primary, in.service);
    const custom = in.service.contains("networks") and attachment.custom(name);
    try attachment.validate(in.snapshot, custom);
    const macs = try network.macAddresses(arena, in.project, in.service, in.snapshot.network_interfaces);
    const interfaces = try network.interfaceNames(arena, in.project, in.service, attachment, in.snapshot.network_interfaces);
    const local = try network.linkLocal(in.project, in.service, attachment, interfaces, in.snapshot.link_local_ips);
    if (local) |ips| try budget.reserveLocal(arena, ips);
    const aliases = try network.aliasPlan(arena, in.project, in.service, in.key, attachment.membership, in.snapshot);
    return .{ .attachment = attachment, .aliases = aliases, .mode = mode, .custom = custom, .interfaces = interfaces, .macs = macs, .local = local };
}

fn validateNetworkCaps(service: Map, attachment: network.Attachment, security: Security) !void {
    if ((attachment.internal == attachment.membership or networkPeer(service) != null or explicitTarget(service, "network_mode") != null) and security.added.mask & (1 << std.os.linux.CAP.NET_ADMIN) != 0)
        return error.InvalidCapabilities;
}

fn serviceOwner(arena: Allocator, checked: CheckedNetwork, name: Str, key: Str, container_name: ?Str, compatibility: bool, digest: [32]u8) !wire.Owner {
    const attachment = checked.attachment;
    return wire.Owner{
        .compatibility = compatibility,
        .container_name = container_name,
        .network = if (checked.custom) attachment.primary else "",
        .allocation = attachment.allocation,
        .allocations = attachment.allocations,
        .layout = attachment.layout,
        .membership = attachment.membership,
        .internal = attachment.internal,
        .attachable = attachment.attachable,
        .project = name,
        .service = key,
        .hash = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower)),
    };
}

fn projectMetadata(arena: Allocator, in: Input, attachment: network.Attachment, config: *Config, hash: *std.crypto.hash.sha2.Sha256) !void {
    if (in.snapshot.network_binding_defaults and in.snapshot.shared_network == null) {
        config.WickBindingDefaults = try network.bindingDefaults(in.project, in.service);
        if (config.WickBindingDefaults) |defaults| {
            hash.update("\x00binding_defaults\x00");
            hash.update(try std.json.Stringify.valueAlloc(arena, defaults, .{}));
        }
    }
    if (in.snapshot.network_labels and in.snapshot.shared_network == null) {
        config.WickNetworkLabels = try network.networkLabels(arena, in.project, in.service);
        if (config.WickNetworkLabels) |labels| {
            hash.update("\x00network_labels\x00");
            hash.update(try std.json.Stringify.valueAlloc(arena, labels, .{}));
        }
    }
    config.WickAuxAddresses = try auxiliaryMetadata(arena, in, attachment, hash);
    config.WickDependsOn = try dependencyMetadata(arena, in, config, hash);
    if (in.service.get("pre_start")) |hooks| {
        hash.update("\x00pre_start\x00");
        hash.update(try std.json.Stringify.valueAlloc(arena, hooks, .{}));
    }
}

fn auxiliaryMetadata(arena: Allocator, in: Input, attachment: network.Attachment, hash: *std.crypto.hash.sha2.Sha256) !?@import("../network/Auxiliary.zig").Wire {
    if (!in.snapshot.auxiliary_addresses) return null;
    const addresses = try network.auxiliaryAddresses(arena, in.project, attachment) orelse return null;
    const encoded = try std.json.Stringify.valueAlloc(arena, addresses, .{});
    if (encoded.len > @import("../network/Auxiliary.zig").bytes_max) return error.InvalidAuxAddresses;
    hash.update("\x00aux_addresses\x00");
    hash.update(encoded);
    return addresses;
}

fn dependencyMetadata(arena: Allocator, in: Input, config: *Config, hash: *std.crypto.hash.sha2.Sha256) !?Str {
    if (!in.snapshot.dependency_labels) return null;
    const deps = try @import("dependency_label.zig").encode(arena, in.service);
    if (deps.len != 0) {
        hash.update("\x00depends_on\x00");
        hash.update(deps);
        if (in.snapshot.optional_dependencies) {
            config.WickOptionalDependencies = @import("dependency_label.zig").optional(in.service, deps);
            if (config.WickOptionalDependencies) |mask| {
                hash.update("\x00optional_dependencies\x00");
                hash.update(try std.json.Stringify.valueAlloc(arena, mask, .{}));
            }
        }
    }
    return deps;
}

fn validateSecretMounts(in: Input, volumes: []const mounts.Mount) !void {
    if (!in.snapshot.runtime_secrets) return error.RuntimeSecretsUnavailable;
    if (!in.service.contains("secrets")) return;
    for (volumes) |v| if (@import("../container/runtime_secrets.zig").conflicts(v.Target)) return error.SecretMountConflict;
}

// Engine v1.52 HostConfig namespace modes. Pin explicit references
// before hashing so reuse of a name cannot silently retarget a sidecar.
fn namespaceContainer(in: Input, target: Str) !wire.Container {
    var found: ?wire.Container = null;
    for (in.snapshot.containers) |item| {
        const matches = if (wire.reservedName(target))
            std.mem.startsWith(u8, item.id, target)
        else
            eq(u8, item.name, target);
        if (!matches) continue;
        if (found != null) return error.AmbiguousNamespaceOwner;
        found = item;
    }
    const item = found orelse return error.NamespaceOwnerRequired;
    const owner = item.owner orelse return error.NamespaceOwnerRequired;
    if (!eq(u8, owner.project, in.project.get("name").?.string) or owner.one_off_service != null or
        eq(u8, owner.service, in.key) or item.state == .exited or item.restarting) return error.NamespaceOwnerRequired;
    return item;
}

fn pinNamespaces(a: Allocator, in: Input, host: *HostConfig) !void {
    const ref = explicitTarget(in.service, "pid") orelse explicitTarget(in.service, "ipc") orelse
        explicitTarget(in.service, "network_mode") orelse return;
    if (!in.snapshot.container_namespaces) return error.UnsupportedNamespace;
    const owner = try namespaceContainer(in, ref);
    const mode = try std.fmt.allocPrint(a, "container:{s}", .{owner.id});
    for ([_]*Str{ &host.pid_mode, &host.ipc_mode, &host.NetworkMode }) |field| {
        const target = std.mem.cutPrefix(u8, field.*, "container:") orelse continue;
        const joined = try namespaceContainer(in, target);
        if (!eq(u8, joined.id, owner.id)) return error.ConflictingNamespaces;
        field.* = mode;
    }
    if (eq(u8, host.ipc_mode, "shareable")) return error.ConflictingNamespaces;
}

fn prepare(arena: Allocator, in: Input, budget: *Budget) !Template {
    const service = in.service;
    const name = in.project.get("name").?.string;
    const image = try model.imageName(arena, in.project, in.key);
    const checked = try checkedNetwork(arena, in, budget);
    const cwd = try workingDirectory(service);
    const cmd = service.get("command").?;
    const entry = service.get("entrypoint").?;
    try validateCommand(cmd, entry);
    const env = try environmentPairs(arena, service.get("environment"));
    const bindings = try ports(arena, in, budget, checked.attachment);
    const declared = try mount(arena, in, budget);
    const volumes = try withApiSocket(arena, in, declared);
    const extra_hosts = try checkedHosts(arena, in, volumes);
    const attachment = checked.attachment;
    const user = try processOption(service, "user", in.snapshot.image_users, error.ImageUsersUnavailable);
    const pid_mode = try pidMode(arena, in);
    const links = in.linkContext();
    var config = Config{
        .ExposedPorts = try @import("../network/Exposed.zig").fromService(service, bindings),
        .StopTimeout = in.stop_timeout,
        .Image = image,
        .Cmd = cmd,
        .Entrypoint = entry,
        .Env = env,
        .WorkingDir = cwd,
        .Hostname = serviceText(service, "hostname"),
        .Domainname = serviceText(service, "domainname"),
        .WickConfigs = try @import("configs.zig").files(arena, in.project, service, volumes, in.snapshot.inline_configs),
        .WickMacAddresses = checked.macs,
        .WickLinkLocal = checked.local,
        .WickGatewayLane = attachment.gateway_lane,
        .WickGatewayPriorities = network.gatewayPriorities(in.project, service),
        .WickInterfaces = checked.interfaces,
        .WickNetworkAliases = checked.aliases.names,
        .WickDisableServiceAlias = checked.aliases.disable,
        .OpenStdin = enabled(service, "stdin_open"),
        .Tty = enabled(service, "tty"),
        .HostConfig = .{
            .Annotations = service.get("annotations"),
            .ReadonlyRootfs = service.contains("read_only"),
            .private_tmp = service.contains("tmpfs"),
            .mount_limits = try @import("memory_mounts.zig").limitsFor(service, in.snapshot),
            .cpuset = if (service.get("cpuset")) |v| v.string else "",
            .limits = try @import("limits.zig").resolve(service),
            .process_limits = try @import("limits.zig").process(service, in.snapshot.process_limits),
            .security = try Security.parse(service, in.snapshot),
            .pid_mode = pid_mode,
            .ipc_mode = try ipcMode(arena, in),
            .policy = try restartPolicy(in, volumes),
            .ExtraHosts = extra_hosts,
            .Links = try links.plan(arena, 1, null),
            .logging = try @import("logging.zig").plan(service, in.snapshot.log_config),
            .resolver = try @import("resolver.zig").plan(arena, service, in.snapshot.resolver_settings, volumes),
            .NetworkMode = checked.mode,
            .PortBindings = bindings,
            .Mounts = volumes,
            .VolumesFrom = try @import("volumes_from.zig").pinned(arena, service, name, in.snapshot),
        },
    };
    try pinNamespaces(arena, in, &config.HostConfig);
    try validateNetworkCaps(service, attachment, config.HostConfig.security);
    const probe = try serviceProbe(arena, service);
    const labels = try serviceLabels(arena, in);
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
    try projectMetadata(arena, in, attachment, &config, &hash);
    attachment.hashInto(&hash, checked.custom);
    const shared_volumes = try @import("volumes_from.zig").origins(arena, service, &hash);
    const container_name = service.get("container_name");
    if (container_name) |v| {
        hash.update("\x00container_name\x00");
        hash.update(v.string);
    }
    if (inputs.len != 0) {
        try validateSecretMounts(in, volumes);
        // Source descriptors only. Rotation is explicit via --force-recreate.
        hash.update(try std.json.Stringify.valueAlloc(arena, inputs, .{}));
    }
    const compatibility = model.separator(in.project) == '_';
    if (compatibility and container_name == null) hash.update("\x00compatibility");
    hash.final(&digest);
    // Labels belong to the volume. They never invalidate a container hash.
    try @import("resources.zig").attachVolumeLabels(arena, in.project, service, volumes[0..declared.len], in.snapshot.volume_labels);
    const owner = try serviceOwner(arena, checked, name, in.key, if (container_name) |v| v.string else null, compatibility, digest);
    return .{
        .config = config,
        .links = links,
        .user = user,
        .stop_signal = stop_signal,
        .labels = labels,
        .probe = probe,
        .request = .{
            .owner = owner,
            .dependencies = if (service.get("depends_on")) |deps| deps.object.keys() else &.{},
            .mounts_list = volumes,
            .shared_volumes = shared_volumes,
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

// A config-only model can contain zero (omitted) or uint32 targets.
// Check transport limits before narrowing or reserving any host port.
fn publishRequest(port: Map, default_ip: Str) !publish.Binding {
    const target = port.get("target") orelse return error.InvalidPort;
    const guest = std.math.cast(u16, target.integer) orelse return error.InvalidPort;
    if (guest == 0) return error.InvalidPort;
    const mode = port.get("mode") orelse return error.UnsupportedPortMode;
    if (!eq(u8, mode.string, "host") and !eq(u8, mode.string, "ingress")) return error.UnsupportedPortMode;
    const proto = port.get("protocol") orelse return error.UnsupportedProtocol;
    const protocol = std.meta.stringToEnum(publish.Protocol, proto.string) orelse return error.UnsupportedProtocol;
    const ip = if (port.get("host_ip")) |addr| addr.string else default_ip;
    const base = publish.Binding{ .address = try publish.Address.parseIp(ip), .host = 0, .guest = guest, .protocol = protocol };
    return base.requested(if (port.get("published")) |value| value.string else "");
}

fn ports(arena: Allocator, in: Input, budget: *Budget, link: network.Attachment) !?publish.Ports {
    const values = in.service.get("ports") orelse return null;
    if (link.internal == link.membership) return error.InternalNetworkPublish;
    if (!in.snapshot.publish or !in.service.contains("networks")) return error.NoPublisher;
    const count = replicas.count(in.service);
    const items = values.array.items;
    if (budget.legacy_publisher) return error.PublisherInUse;
    if (!in.snapshot.multiple_ports and (budget.host_count != 0 or items.len != 1 or count != 1))
        return error.PublisherInUse;
    if (items.len > publish.per_service) return error.TooManyPorts;
    const default_ip = try network.bindingAddress(in.project, link);
    const bindings = try arena.alloc(publish.Binding, items.len);
    for (items, bindings) |item, *binding| {
        binding.* = try publishRequest(item.object, default_ip);
        if (count > 1 and binding.host != 0) return error.PublisherInUse;
        if (binding.range) |span| if (span.count() < count) return error.PublisherInUse;
        for (0..count) |_| try budget.reserve(if (binding.host == 0) 0 else binding.key());
    }
    return .{ .bindings = bindings };
}

fn observerMount(kind: mounts.Guest, ro: bool, in: Input) !bool {
    if (kind == .socket and !ro) return false;
    const project = in.snapshot.monitor orelse return error.MonitorUnavailable;
    if (!eq(u8, project, in.project.get("name").?.string)) return error.MonitorUnavailable;
    return true;
}

fn volumeOptions(arena: Allocator, project: Map, item: Map, snapshot: wire.Snapshot) !?Value {
    var options: Map = .empty;
    if (item.get("volume")) |value| {
        if (!item.contains("source")) {
            if (value.object.get("labels")) |labels| {
                if (!snapshot.anonymous_labels) return error.VolumeLabelsUnavailable;
                try options.put(arena, "Labels", labels);
            }
        }
        if (value.object.get("subpath")) |path| {
            if (!snapshot.volume_subpath) return error.VolumeSubpathUnavailable;
            try options.put(arena, "Subpath", path);
        }
        if (value.object.contains("nocopy")) try options.put(arena, "NoCopy", .{ .bool = true });
    }
    if (@import("resources.zig").externalVolume(project, item) != null)
        try options.put(arena, "WickExternal", .{ .bool = true });
    if (options.count() == 0) return null;
    return .{ .object = options };
}

// Compose spec 2109aa20 05-services.md use_api_socket. Add the grant
// after volumes_from expansion so it cannot propagate to another service.
fn withApiSocket(arena: Allocator, in: Input, declared: []mounts.Mount) ![]mounts.Mount {
    if (!enabled(in.service, "use_api_socket")) return declared;
    if (!in.snapshot.api_socket) return error.DockerControlSocketUnavailable;
    const path = mounts.Guest.socket.path();
    var existing = false;
    for (declared) |m| {
        if (eq(u8, m.Type, "bind") and mounts.Guest.parse(m.Source) != null) {
            if (m.ReadOnly or mounts.Guest.parse(m.Source) != .socket) return error.ConflictingMounts;
            existing = true;
            continue;
        }
        if (socketOverlap(m.Target, path) or socketOverlap(m.Target, "/run/docker.sock"))
            return error.ConflictingMounts;
    }
    if (existing) return declared;
    if (declared.len >= mounts.limit) return error.TooManyMounts;
    if (declared.len != 0 and !in.snapshot.multiple_mounts) return error.OneMountPerService;
    const result = try arena.alloc(mounts.Mount, declared.len + 1);
    @memcpy(result[0..declared.len], declared);
    result[declared.len] = .{ .Type = "bind", .Source = path, .Target = path };
    return result;
}

fn socketOverlap(target: Str, path: Str) bool {
    if (eq(u8, target, path)) return true;
    if (std.mem.cutPrefix(u8, path, target)) |rest| return rest.len > 0 and rest[0] == '/';
    if (std.mem.cutPrefix(u8, target, path)) |rest| return rest.len > 0 and rest[0] == '/';
    return false;
}

fn mount(arena: Allocator, in: Input, budget: *Budget) ![]mounts.Mount {
    const values = in.service.get("volumes") orelse return &.{};
    const items = values.array.items;
    if (items.len > mounts.limit) return error.TooManyMounts;
    if (items.len > 1 and !in.snapshot.multiple_mounts) return error.OneMountPerService;
    const result = try arena.alloc(mounts.Mount, items.len);
    var owns_export = false;
    var guest_count: usize = 0;
    for (items, result) |item, *out| {
        const m = item.object;
        const later: u8 = @intCast(@import("volumes_from.zig").laterContainers(m));
        if (@import("image_mounts.zig").matches(item)) {
            out.* = try @import("image_mounts.zig").request(m, in.snapshot.image_mounts);
            out.WickLaterSources = later;
            continue;
        }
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
            .WickLaterSources = later,
            .WickPrivate = bind and @import("volumes_from.zig").configTarget(in.service, target),
            .ReadOnly = ro,
            .Type = m.get("type").?.string,
        };
        if (bind and @import("sharing.zig").creates(m)) {
            var opts: Map = .empty;
            try opts.put(arena, "CreateMountpoint", .{ .bool = true });
            out.BindOptions = .{ .object = opts };
        }
        if (!bind) out.VolumeOptions = try volumeOptions(arena, in.project, m, in.snapshot);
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
        .restart_policies = true,
    };
    var defaults: ?Str = null;
    for ([_]Str{ "", ", stdin_open: false, tty: false", ", stdin_open: true, tty: true", ", stdin_open: 'true', tty: 'true'" }, 0..) |field, i| {
        const yaml = try std.fmt.allocPrint(arena, "services: {{app: {{image: alpine, restart: unless-stopped{s}}}}}", .{field});
        const project = try model.normalize(arena, yaml, .{ .fallback = "test" });
        const steps = try build(arena, project.object, snapshot, .up);
        const body = steps[1].request.?.body;
        try t.expect(std.mem.find(u8, body, "\"RestartPolicy\":{\"Name\":\"unless-stopped\"") != null);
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
        .{ "use_api_socket: true", error.DockerControlSocketUnavailable },
        .{ "restart: always", error.RestartPolicyUnavailable },
        .{ "restart: any", error.RestartPolicyUnavailable },
        .{ "restart: unknown", error.InvalidRestartPolicy },
        .{ "restart: 'on-failure:-2'", error.InvalidRestartPolicy },
        .{ "stop_signal: SIGINT", error.StopSignalsUnavailable },
        .{ "user: '1234:5678'", error.ImageUsersUnavailable },
        .{ "scale: 2, volumes: ['/safe:/data:ro']", error.ProjectInUse },
        .{ "volumes: ['/safe:/data']", error.ReadOnlyProject },
        .{ "volumes: ['/other:/data:ro']", error.NoExport },
        .{ "volumes: ['/var/run/docker.sock:/wrong']", error.InvalidVolumeTarget },
        .{ "volumes: ['/var/run/docker.sock:/var/run/docker.sock:ro']", error.MonitorUnavailable },
        .{ "volumes: ['/safe:/app/../proc/data:ro']", error.InvalidVolumeTarget },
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
        \\  api: {image: alpine, depends_on: {job: {condition: service_completed_successfully, required: false}}}
        \\  job: {image: alpine, stop_grace_period: 3s999ms}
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
    try t.expect(!steps[3].optional);
    try t.expectEqual(2, steps[3].consumers.items.len);
    try t.expectEqualStrings(steps[4].service, steps[3].consumers.items[0]);
    try t.expectEqualStrings(steps[6].service, steps[3].consumers.items[1]);
    try t.expectEqual(3, steps[1].grace_s);
    try t.expect(std.mem.find(u8, steps[1].request.?.body, "\"StopTimeout\":3") != null);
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
    const payload = try std.json.parseFromSliceLeaky(Value, arena, actions[0].request.?.body, .{});
    const targets = payload.object.get("ExposedPorts").?.object;
    try t.expect(targets.count() == 2 and targets.contains("3306/tcp") and targets.contains("33060/tcp"));
    const oversized = try model.normalize(arena, db ++ "['1-65535']}}", .{ .fallback = "test" });
    try t.expectError(error.TooManyExposedPorts, build(arena, oversized.object, snapshot, .up));
    try t.expectError(error.InvalidPort, model.normalize(arena, db ++ "[3306, 65536]}}", .{ .fallback = "test" }));
    try t.expectError(error.InvalidPort, model.normalize(arena, db ++ "['90-80']}}", .{ .fallback = "test" }));
}

test "Compose config preserves portable targets and launch checks the local range" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const yaml = "services: {web: {image: alpine, ports: [{target: 0}, {target: 65536}, {target: '+0080', x-note: demo}]}}";
    const project = try model.normalize(a, yaml, .{ .fallback = "demo", .scope = .config });
    const entries = project.object.get("services").?.object.get("web").?.object.get("ports").?.array.items;
    try std.testing.expect(!entries[0].object.contains("target"));
    try std.testing.expectError(error.InvalidPort, publishRequest(entries[0].object, ""));
    try std.testing.expectError(error.InvalidPort, publishRequest(entries[1].object, ""));
    const binding = try publishRequest(entries[2].object, "127.0.0.1");
    try std.testing.expectEqual(80, binding.guest);
    try std.testing.expectEqual(.loopback, binding.address);
    try std.testing.expectError(error.InvalidPort, model.normalize(a, yaml, .{ .fallback = "demo" }));
}

test "short and long ports default to wildcard and reserve hosts independently of targets" {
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
    const yaml = "services: {web: {image: alpine, ports: ['8000:80',{target: 81, published: 8001, mode: host, name: web, app_protocol: http}]}, api: {image: alpine, ports: [";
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
    const mixed = try model.normalize(arena, "services: {api: {image: alpine, ports: [{target: 80, published: 8000}, {target: 80, published: '8000'}]}}", .{ .fallback = "test" });
    try t.expectError(error.PublisherInUse, build(arena, mixed.object, snapshot, .up));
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
        "services: {app: {image: alpine, labels: [tier=api, flag], annotations: [a=x=y, flag], devices: [/dev/null], device_cgroup_rules: ['c 1:3 rwm'], cgroup: host, userns_mode: host, ipc: private, uts: private, security_opt: [no-new-privileges:true]}}",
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
    try t.expectError(error.ContainerAnnotationsUnavailable, build(arena, project.object, snapshot, .up));
    snapshot.container_annotations = true;
    for ([_]Command{ .up, .run }) |command| {
        const temporary: ?Str = if (command == .run) "app" else null;
        const steps = try reconcile(arena, project.object, snapshot, command, .{}, temporary);
        const req = steps[1].request.?;
        const decoded = try std.json.parseFromSliceLeaky(Value, arena, req.body, .{});
        const host = decoded.object.get("HostConfig").?.object;
        try t.expectEqualStrings("private", host.get("IpcMode").?.string);
        const parsed = try std.json.parseFromValueLeaky(@import("../container/mount.zig").HostConfig, arena, .{ .object = host }, .{ .ignore_unknown_fields = true });
        try t.expectEqual(@as(usize, 1), parsed.Devices.?.len);
        try t.expectEqualStrings("c 1:3 rwm", parsed.DeviceCgroupRules.?[0]);
        try t.expect(@import("../container/devices.zig").accepts(parsed, true));
        try t.expectEqualStrings("host", host.get("CgroupnsMode").?.string);
        try t.expectEqualStrings("host", host.get("UsernsMode").?.string);
        try t.expectEqualStrings("private", host.get("UTSMode").?.string);
        try t.expectEqualStrings("no-new-privileges=true", host.get("SecurityOpt").?.array.items[0].string);
        const annotations = host.get("Annotations").?.object;
        try t.expectEqualStrings("x=y", annotations.get("a").?.string);
        try t.expectEqualStrings("", annotations.get("flag").?.string);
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
        const labels = try std.json.Stringify.valueAlloc(arena, identity, .{});
        const metadata = try std.json.parseFromSliceLeaky(Value, arena, labels, .{});
        try t.expectEqualStrings("app", metadata.object.get("com.docker.compose.service").?.string);
        try t.expectEqualStrings("True", metadata.object.get("com.docker.compose.oneoff").?.string);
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
        .{ "db: {image: x, scale: 0}, app: {image: x, pid: 'service:db'}", error.PidOwnerRequired },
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
        \\  app: {image: alpine, mac_address: "02:42:ac:11:00:02", networks: {cache: {interface_name: cache0}, storage: {link_local_ips: [169.254.5.6], interface_name: data0, mac_address: "02:42:ac:11:00:03"}}}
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
    try t.expectError(error.MacAddressUnavailable, build(arena, project.object, snapshot, .up));
    snapshot.network_interfaces = true;
    try t.expectError(error.LinkLocalUnavailable, build(arena, project.object, snapshot, .up));
    snapshot.link_local_ips = true;
    const steps = try build(arena, project.object, snapshot, .up);
    var found: usize = 0;
    for (steps) |step| {
        if (step.action != .create) continue;
        var owner = step.request.?.owner;
        try owner.validateLayout();
        if (eq(u8, owner.service, "app")) {
            const body = try std.json.parseFromSliceLeaky(struct {
                WickLinkLocal: @import("../network/LinkLocal.zig"),
                WickInterfaces: [2]Str,
                WickMacAddresses: [2]Str,
            }, arena, step.request.?.body, .{ .ignore_unknown_fields = true });
            try t.expectEqual(1, body.WickLinkLocal.lane);
            try t.expectEqual(0xa9fe0506, body.WickLinkLocal.ips[0]);
            try t.expectEqualStrings("cache0", body.WickInterfaces[0]);
            try t.expectEqualStrings("data0", body.WickInterfaces[1]);
            try t.expectEqualStrings("02:42:ac:11:00:02", body.WickMacAddresses[0]);
            try t.expectEqualStrings("02:42:ac:11:00:03", body.WickMacAddresses[1]);
        }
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
    const project = try model.normalize(arena, "services: {api_worker.dev: {image: alpine, networks: {default: {aliases: [web, api.local.test]}}}}", .{ .fallback = "demo" });
    const snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    for ([_]bool{ false, true }) |use_aliases| {
        const steps = try reconcile(arena, project.object, snapshot, .run, .{ .use_aliases = use_aliases }, "api_worker.dev");
        const req = steps[1].request.?;
        const decoded = try std.json.parseFromSliceLeaky(struct {
            WickNetworkAliases: []const Str = &.{},
        }, arena, req.body, .{ .ignore_unknown_fields = true });
        const expected: []const Str = if (use_aliases) &.{ "api_worker.dev", "web", "api.local.test" } else &.{};
        try t.expectEqual(expected.len, decoded.WickNetworkAliases.len);
        for (expected, decoded.WickNetworkAliases) |want, actual| try t.expectEqualStrings(want, actual);
        try t.expect(std.mem.startsWith(u8, req.owner.service, "run-"));
    }
}

test "service alias opt-out retains explicit DNS aliases across create and run" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena, "services: {app: {image: alpine, networks: {default: {aliases: [web], use_service_name_alias: false}}}}", .{ .fallback = "demo" });
    var snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    try t.expectError(error.ServiceAliasControlUnavailable, reconcile(arena, project.object, snapshot, .up, .{}, null));
    snapshot.service_alias_control = true;
    for ([_]Command{ .up, .run }) |cmd| {
        const steps = try reconcile(arena, project.object, snapshot, cmd, .{ .use_aliases = true }, if (cmd == .run) "app" else null);
        const decoded = try std.json.parseFromSliceLeaky(struct {
            WickDisableServiceAlias: bool = false,
            WickNetworkAliases: []const Str,
        }, arena, steps[1].request.?.body, .{ .ignore_unknown_fields = true });
        try t.expectEqual(cmd == .up, decoded.WickDisableServiceAlias);
        try t.expectEqual(1, decoded.WickNetworkAliases.len);
        try t.expectEqualStrings("web", decoded.WickNetworkAliases[0]);
    }
}

test "optional dependencies and dependent restarts respect active profiles" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const yaml =
        \\services:
        \\  web: {image: alpine, depends_on: {db: {condition: service_healthy, required: false, restart: true}}}
        \\  db: {image: alpine, depends_on: {cache: {condition: service_started, required: false}}}
        \\  cache: {image: alpine, profiles: [dev]}
    ;
    const Selection = @import("profiles.zig").Selection;
    var startup = Selection{ .mode = .startup };
    const project = try model.normalize(arena, yaml, .{ .fallback = "demo", .selection = &startup });
    const digest: [64]u8 = @splat('b');
    var snapshot = wire.Snapshot{
        .capacity = 2,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = &digest }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    const initial = try build(arena, project.object, snapshot, .up);
    try t.expectEqual(Action.healthy, initial[2].action);
    try t.expect(initial[2].optional);
    const id: [64]u8 = @splat('a');
    snapshot.containers = &.{.{
        .id = &id,
        .name = "demo-web-1",
        .owner = initial[3].request.?.owner,
        .state = .running,
        .digest = &digest,
        .private = true,
        .published = false,
        .bound = false,
    }};
    const repaired = try build(arena, project.object, snapshot, .up);
    try t.expectEqual(Action.restart, repaired[3].action);
    for ([_]bool{ true, false }) |propagate| {
        var selection = Selection{ .mode = .lifecycle, .restart_dependents = true, .dependencies = propagate };
        try selection.targets.put(arena, "db", .null);
        const result = try model.normalize(arena, yaml, .{ .fallback = "demo", .selection = &selection, .scope = .lifecycle });
        const services = result.object.get("services").?.object;
        try t.expectEqual(propagate, services.contains("web"));
        try t.expect(!services.contains("cache"));
    }
}

test "API socket is explicit, idempotent and cannot elevate observer mounts" {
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
        .api_socket = true,
        .monitor = "demo",
    };
    for ([_]Str{
        "use_api_socket: false",
        "use_api_socket: true",
        "use_api_socket: true, volumes: ['/var/run/docker.sock:/var/run/docker.sock']",
        "use_api_socket: true, volumes: ['/var/run/docker.sock:/var/run/docker.sock:ro']",
        "use_api_socket: true, volumes: ['/proc:/host/proc:ro']",
    }, 0..) |fields, index| {
        const yaml = try std.fmt.allocPrint(arena, "services: {{app: {{image: alpine, {s}}}}}", .{fields});
        const project = try model.normalize(arena, yaml, .{ .fallback = "demo" });
        if (index >= 3) {
            try t.expectError(error.ConflictingMounts, build(arena, project.object, snapshot, .up));
            continue;
        }
        const steps = try build(arena, project.object, snapshot, .up);
        const list = steps[1].request.?.mounts_list;
        try t.expectEqual(@as(usize, @intFromBool(index != 0)), list.len);
        if (list.len != 0) {
            try t.expectEqualStrings("/var/run/docker.sock", list[0].Target);
            try t.expectEqualStrings(list[0].Target, list[0].Source);
            try t.expect(!list[0].ReadOnly);
        }
    }
}

test "link-local addresses may repeat only on separate bridges" {
    var budget: Budget = .{};
    defer budget.link_local.deinit(std.testing.allocator);
    var local: @import("../network/LinkLocal.zig") = .{ .lane = 0 };
    local.ips[0] = 0xa9fe0506;
    try budget.reserveLocal(std.testing.allocator, local);
    try std.testing.expectError(error.DuplicateIPAddress, budget.reserveLocal(std.testing.allocator, local));
    local.lane = 1;
    try budget.reserveLocal(std.testing.allocator, local);
}

test "alias scope follows the final bridge order and one-off opt-in" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const project = try model.normalize(a,
        \\services:
        \\  app:
        \\    image: alpine
        \\    networks:
        \\      cache: {aliases: [front, both], use_service_name_alias: false}
        \\      storage: {aliases: [back, both], gw_priority: 1}
        \\networks: {cache: {}, storage: {}}
    , .{ .fallback = "trial" });
    var snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
        .multi_bridge = true,
        .named_networks = true,
        .service_alias_control = true,
    };
    try t.expectError(error.ServiceGatewayUnavailable, reconcile(a, project.object, snapshot, .up, .{}, null));
    snapshot.service_gateway = true;
    try t.expectError(error.ScopedAliasesUnavailable, reconcile(a, project.object, snapshot, .up, .{}, null));
    snapshot.scoped_aliases = true;
    for ([_]Command{ .up, .run, .run }, [_]bool{ true, true, false }) |cmd, use| {
        const steps = try reconcile(a, project.object, snapshot, cmd, .{ .use_aliases = use }, if (cmd == .run) "app" else null);
        const decoded = try std.json.parseFromSliceLeaky(struct {
            WickGatewayLane: u3,
            WickDisableServiceAlias: bool = false,
            WickNetworkAliases: []const Str = &.{},
        }, a, steps[1].request.?.body, .{ .ignore_unknown_fields = true });
        try t.expectEqual(1, decoded.WickGatewayLane);
        try t.expectEqual(cmd == .up, decoded.WickDisableServiceAlias);
        const expected: []const Str = if (use) &.{ "01:front", "both", "02:back", "02:app" } else &.{};
        try t.expectEqual(expected.len, decoded.WickNetworkAliases.len);
        for (expected, decoded.WickNetworkAliases) |want, actual| try t.expectEqualStrings(want, actual);
    }
}

test "one-off addresses survive alias selection but cannot be scaled" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const snapshot = wire.Snapshot{
        .capacity = 4,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
        .ipv4_ipam = true,
        .network_interfaces = true,
        .link_local_ips = true,
    };
    const yaml =
        \\networks: {default: {ipam: {config: [{subnet: 172.28.0.0/24}]}}}
        \\services:
        \\  db:
        \\    image: alpine
        \\    networks: {default: {ipv4_address: 172.28.0.7, link_local_ips: [169.254.5.6], mac_address: "02:42:ac:11:00:07"}}
    ;
    const base = try model.normalize(a, yaml, .{ .fallback = "trial" });
    for ([_]bool{ false, true }) |aliases| {
        const steps = try reconcile(a, base.object, snapshot, .run, .{ .use_aliases = aliases }, "db");
        const req = steps[1].request.?;
        try t.expectEqualStrings("db", req.owner.one_off_service.?);
        try t.expectEqual(0xac1c0007, req.owner.allocation.?.ip);
        const parsed = try std.json.parseFromSliceLeaky(struct {
            WickLinkLocal: @import("../network/LinkLocal.zig"),
            WickMacAddresses: [1]Str,
        }, a, req.body, .{ .ignore_unknown_fields = true });
        try t.expectEqual(0xa9fe0506, parsed.WickLinkLocal.ips[0]);
        try t.expectEqualStrings("02:42:ac:11:00:07", parsed.WickMacAddresses[0]);
    }
    const scaled = try model.normalize(a, yaml ++ "\n    scale: 2", .{ .fallback = "trial" });
    try t.expectError(error.DuplicateMacAddress, build(a, scaled.object, snapshot, .up));
}

test "internal bridge admission requires engine support and rejects publishing and route administration" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var snapshot = wire.Snapshot{
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = true,
        .export_path = null,
        .writable = false,
    };
    const source = "networks: {default: {internal: true}}\nservices:\n  db:\n    image: alpine\n";
    const base = try model.normalize(a, source, .{ .fallback = "trial" });
    try t.expectError(error.InternalNetworkUnavailable, build(a, base.object, snapshot, .up));
    snapshot.internal_networks = true;
    snapshot.capabilities = true;
    const steps = try build(a, base.object, snapshot, .up);
    try t.expect(steps[1].request.?.owner.internalOnly());
    const run = try reconcile(a, base.object, snapshot, .run, .{}, "db");
    try t.expect(run[1].request.?.owner.internalOnly());
    const published = try model.normalize(a, source ++ "    ports: ['8000:80']", .{ .fallback = "trial" });
    try t.expectError(error.InternalNetworkPublish, build(a, published.object, snapshot, .up));
    const privileged = try model.normalize(a, source ++ "    cap_add: [NET_ADMIN]", .{ .fallback = "trial" });
    try t.expectError(error.InvalidCapabilities, build(a, privileged.object, snapshot, .up));
}

test "standalone bridge members survive Compose reconciliation and orphan removal" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const project = try model.normalize(a,
        \\networks: {default: {attachable: true}}
        \\services: {api: {image: alpine}}
    , .{ .fallback = "demo" });
    var snapshot = wire.Snapshot{
        .containers = &.{.{ .id = &@as([64]u8, @splat('a')), .name = "debug", .state = .running, .owner = null, .joined_project = "demo", .digest = null, .private = true, .alias = "debug", .published = false, .bound = false }},
        .capacity = 2,
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = true,
        .export_path = null,
        .writable = false,
    };
    try t.expectError(error.AttachableNetworkUnavailable, build(a, project.object, snapshot, .up));
    snapshot.attachable_networks = true;
    const steps = try build(a, project.object, snapshot, .up);
    try t.expectEqual(1, steps[1].request.?.owner.attachable);
    const down = try reconcile(a, project.object, snapshot, .down, .{ .declared = project.object.get("services").?.object }, null);
    for (down) |step| try t.expect(step.action != .remove and step.action != .stop);
}

test "init namespaces require one live service peer in this project" {
    const t = std.testing;
    var peer = wire.Container{
        .name = "custom",
        .id = &@as([64]u8, @splat('a')),
        .owner = .{ .project = "demo", .service = "db", .hash = &@as([64]u8, @splat('b')) },
        .state = .running,
        .digest = null,
        .private = true,
        .published = false,
        .bound = false,
    };
    var second = peer;
    second.owner.?.number = 2;
    second.name = "demo-db-2";
    try t.expectEqualStrings("custom", try hookTarget(&.{ second, peer }, "demo", "db"));
    try t.expectError(error.NamespaceOwnerRequired, hookTarget(&.{second}, "demo", "db"));
    try t.expectError(error.AmbiguousNamespaceOwner, hookTarget(&.{ peer, peer }, "demo", "db"));
    try t.expectError(error.NamespaceOwnerRequired, hookTarget(&.{peer}, "other", "db"));
    peer.state = .exited;
    try t.expectError(error.NamespaceOwnerRequired, hookTarget(&.{peer}, "demo", "db"));
    peer.state = .running;
    peer.restarting = true;
    try t.expectError(error.NamespaceOwnerRequired, hookTarget(&.{peer}, "demo", "db"));
    peer.restarting = false;
    peer.paused = true;
    try t.expectError(error.NamespaceOwnerRequired, hookTarget(&.{peer}, "demo", "db"));
    peer.paused = false;
    peer.owner.?.one_off_service = "db";
    try t.expectError(error.NamespaceOwnerRequired, hookTarget(&.{peer}, "demo", "db"));
}

test "network sidecars resolve the owner container before startup and require negotiated support" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  side: {image: alpine, network_mode: service:web}
        \\  web: {image: alpine, container_name: frontend}
    , .{ .fallback = "trial" });
    var images = [_]wire.Image{.{ .name = "alpine", .digest = null }};
    var snapshot = wire.Snapshot{
        .capacity = 2,
        .containers = &.{},
        .images = &images,
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    try t.expectError(error.SharedNetworkNamespaceUnavailable, build(arena, project.object, snapshot, .up));
    snapshot.service_network = true;
    const steps = try build(arena, project.object, snapshot, .up);
    var started = false;
    for (steps) |step| {
        if (step.action == .start) started = true;
        if (step.action != .create or !eq(u8, step.request.?.owner.service, "side")) continue;
        try t.expect(started);
        const body = try std.json.parseFromSliceLeaky(struct {
            HostConfig: struct { NetworkMode: Str, PidMode: Str = "" },
        }, arena, step.request.?.body, .{ .ignore_unknown_fields = true });
        try t.expectEqualStrings("container:frontend", body.HostConfig.NetworkMode);
        try t.expectEqualStrings("", body.HostConfig.PidMode);
        return;
    }
    return error.MissingSidecar;
}

test "IPC sidecars plan one shareable owner before creating any joiner" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  reader: {image: alpine, ipc: service:db}
        \\  db: {image: alpine, ipc: shareable}
    , .{ .fallback = "trial" });
    var images = [_]wire.Image{.{ .name = "alpine", .digest = null }};
    var snapshot = wire.Snapshot{
        .capacity = 2,
        .containers = &.{},
        .images = &images,
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    try t.expectError(error.SharedIpcUnavailable, build(arena, project.object, snapshot, .up));
    snapshot.service_ipc = true;
    const steps = try build(arena, project.object, snapshot, .up);
    var index: usize = 0;
    for (steps) |step| {
        if (step.action != .create) continue;
        const body = try std.json.parseFromSliceLeaky(struct {
            HostConfig: struct { IpcMode: Str },
        }, arena, step.request.?.body, .{ .ignore_unknown_fields = true });
        try t.expectEqualStrings(if (index == 0) "shareable" else "container:trial-db-1", body.HostConfig.IpcMode);
        index += 1;
    }
    try t.expectEqual(2, index);
    var services = project.object.get("services").?.object;
    services.getPtr("db").?.object.getPtr("ipc").?.* = .{ .string = "private" };
    try t.expectError(error.IpcOwnerRequired, build(arena, project.object, snapshot, .up));
}

test "dynamic TCP and UDP bindings reserve capacity per replica without fixing host ports" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const digest: [64]u8 = @splat('d');
    const snapshot = wire.Snapshot{
        .capacity = 32,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = &digest }},
        .volumes = false,
        .publish = true,
        .multiple_ports = true,
        .export_path = null,
        .writable = false,
    };
    const yaml = "services: {web: {image: alpine, ports: [80, '127.0.0.1::53/udp', '5000-5020:8080', '123/udp'], scale: ";
    const project = try model.normalize(arena, yaml ++ "2}}", .{ .fallback = "demo" });
    const actions = try build(arena, project.object, snapshot, .up);
    try t.expectEqual(4, actions.len);
    for (actions) |action| {
        if (action.action != .create) continue;
        const request = action.request.?;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, request.body, .{});
        const map = value.object.get("HostConfig").?.object.get("PortBindings").?;
        const parsed = try publish.parse(.{ .NetworkMode = "wick", .PortBindings = map }, true);
        try t.expectEqualSlices(publish.Binding, request.bindings, parsed.slice());
        try t.expectEqual(0, parsed.entries[0].host);
        try t.expectEqual(.loopback, parsed.entries[1].address);
        try t.expectEqual(5020, parsed.entries[2].range.?.last);
    }
    const excess = try model.normalize(arena, yaml ++ "9}}", .{ .fallback = "demo" });
    try t.expectError(error.TooManyPorts, build(arena, excess.object, snapshot, .up));
    const narrow = try model.normalize(arena, "services: {web: {image: alpine, ports: ['8000-8001:80'], scale: 3}}", .{ .fallback = "demo" });
    try t.expectError(error.PublisherInUse, build(arena, narrow.object, snapshot, .up));
}

test "scaled namespace joins follow replica one through creates, one-offs and replacement" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const project = try model.normalize(a,
        \\services:
        \\  db: {image: alpine, ipc: shareable, scale: 2}
        \\  side: {image: alpine, pid: service:db, ipc: service:db, network_mode: service:db}
    , .{ .fallback = "demo" });
    const digest = &@as([64]u8, @splat('a'));
    var snapshot = wire.Snapshot{
        .capacity = 4,
        .containers = &.{},
        .images = &.{.{ .name = "alpine", .digest = digest }},
        .service_pid = true,
        .service_ipc = true,
        .service_network = true,
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
    };
    var retained: [3]wire.Container = undefined;
    for ([_]Command{ .run, .up }) |command| {
        const steps = try reconcile(a, project.object, snapshot, command, .{}, if (command == .run) "side" else null);
        var count: usize = 0;
        for (steps) |step| {
            if (step.action != .create) continue;
            const req = step.request.?;
            if (eq(u8, step.service, "side")) {
                const body = try std.json.parseFromSliceLeaky(Value, a, req.body, .{});
                const host = body.object.get("HostConfig").?.object;
                for ([_]Str{ "PidMode", "IpcMode", "NetworkMode" }) |key|
                    try t.expectEqualStrings("container:demo-db-1", host.get(key).?.string);
            }
            const id = try a.alloc(u8, 64);
            @memset(id, 'b' + @as(u8, @intCast(count)));
            retained[count] = .{
                .id = id,
                .name = req.route["/create?name=".len..],
                .owner = req.owner,
                .state = .running,
                .digest = digest,
                .private = true,
                .published = false,
                .bound = false,
            };
            count += 1;
        }
        try t.expectEqual(3, count);
    }
    for (0..2) |missing| {
        const remaining = [_]wire.Container{ retained[1 - missing], retained[2] };
        snapshot.containers = &remaining;
        const steps = try build(a, project.object, snapshot, .up);
        var found = false;
        for (steps) |step| {
            if (!eq(u8, step.service, "side")) continue;
            if (step.action != .create and step.action != .keep) continue;
            try t.expectEqual(if (missing == 0) Action.create else Action.keep, step.action);
            found = true;
        }
        try t.expect(found);
    }
}

test "explicit namespace targets pin a named replica and short ID without service dependencies" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try model.normalize(a,
        \\services:
        \\  side: {image: alpine, pid: container:demo-db-2, ipc: container:aaaaaaaaaaaa, network_mode: container:demo-db-2}
    , .{ .fallback = "demo" });
    const side = project.object.get("services").?.object.get("side").?.object;
    try t.expect(!side.contains("depends_on"));
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var rows: [2]wire.Container = @splat(.{
        .name = "demo-db-2",
        .id = id,
        .owner = .{ .project = "demo", .service = "db", .number = 2, .hash = id },
        .state = .running,
        .digest = null,
        .private = true,
        .published = false,
        .bound = false,
    });
    var snapshot = wire.Snapshot{
        .capacity = 3,
        .containers = rows[0..1],
        .images = &.{.{ .name = "alpine", .digest = null }},
        .volumes = false,
        .publish = false,
        .export_path = null,
        .writable = false,
        .service_pid = true,
        .service_ipc = true,
        .service_network = true,
    };
    try t.expectError(error.UnsupportedNamespace, build(a, project.object, snapshot, .up));
    snapshot.container_namespaces = true;
    const steps = try build(a, project.object, snapshot, .up);
    var found = false;
    for (steps) |step| {
        if (step.action != .create) continue;
        const body = try std.json.parseFromSliceLeaky(Value, a, step.request.?.body, .{});
        const host = body.object.get("HostConfig").?.object;
        for ([_]Str{ "PidMode", "IpcMode", "NetworkMode" }) |key| try t.expectEqualStrings("container:" ++ id, host.get(key).?.string);
        found = true;
    }
    try t.expect(found);
    rows[0].id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    try t.expectError(error.NamespaceOwnerRequired, build(a, project.object, snapshot, .up));
    rows[0].id = id;
    rows[0].owner.?.project = "elsewhere";
    rows[0].name = "elsewhere-db-2";
    try t.expectError(error.NamespaceOwnerRequired, build(a, project.object, snapshot, .up));
    rows[0] = rows[1];
    rows[1].id = "aaaaaaaaaaaabbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    rows[1].name = "demo-db-1";
    rows[1].owner.?.number = 1;
    snapshot.containers = &rows;
    try t.expectError(error.AmbiguousNamespaceOwner, build(a, project.object, snapshot, .up));
}
