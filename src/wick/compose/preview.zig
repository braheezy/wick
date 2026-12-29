// A plan borrows normalized service data until stdout is flushed. Never serialize
// a request, build document or full service: those may contain credentials.
const std = @import("std");
const plan = @import("plan.zig");
const wire = @import("wire.zig");
const bake = @import("bake.zig");
const model = @import("model.zig");
const startup_pull = @import("startup_pull.zig");
const Map = std.json.ObjectMap;
const Str = []const u8;
const Writer = std.Io.Writer;
const Arena = std.mem.Allocator;

pub const Options = struct {
    const Format = enum { text, json };
    format: ?Format = null,
    offline: bool = false,
    color: bool = false,
    terminal: bool = false,

    pub fn setFormat(self: *Options, value: Str) !void {
        if (self.format != null) return error.Usage;
        self.format = std.meta.stringToEnum(Format, value) orelse return error.Usage;
    }
};

// Only used on the read-only preview path. No host grants are assumed.
pub fn emptySnapshot(arena: Arena, project: Map) !wire.Snapshot {
    const names = project.get("services").?.object.keys();
    const images = try arena.alloc(wire.Image, names.len);
    for (names, images) |name, *image| {
        image.* = .{ .name = try model.imageName(arena, project, name), .digest = null };
    }
    return .{
        .images = images,
        .containers = &.{},
        .capacity = wire.slots,
        .volumes = true,
        .publish = true,
        .export_path = "",
        .writable = true,
        .shared_project = true,
        .multiple_mounts = true,
        .live_paths = true,
        .multiple_ports = true,
        .named_networks = true,
        .multi_bridge = true,
        .ipv4_ipam = true,
        .service_vip = true,
        .extra_hosts = true,
        .restart_policies = true,
        .service_pid = true,
        .image_users = true,
        .stop_signals = true,
        .capabilities = true,
        .container_labels = true,
        .runtime_secrets = true,
    };
}

pub fn run(
    arena: Arena,
    build_project: Map,
    project: Map,
    snapshot: wire.Snapshot,
    options: @import("execute.zig").Options,
    out: *Writer,
) !void {
    std.debug.assert(options.command == .plan and options.dry);
    const steps = try plan.reconcile(arena, project, snapshot, .plan, options.policy, null);
    const all = build_project.get("services").?.object;
    const services = project.get("services").?.object;
    const refresh = try startup_pull.jobs(
        arena,
        services,
        snapshot.images,
        options.builds,
        options.commands.pull_policy,
    );
    if (refresh.len != 0) {
        if (options.preview.format != .json) return startup_pull.describe(refresh, out);
        const images = try arena.alloc(Str, refresh.len);
        for (images, refresh) |*image, job| image.* = job.image;
        const view = View{
            .project = project.get("name").?.string,
            .offline = options.preview.offline,
            .builds = &.{},
            .pulls = images,
            .steps = &.{},
            .services = services,
            .images = snapshot.images,
        };
        return view.json(arena, out);
    }
    const selection = try bake.Selection.startupFor(all, services, snapshot.images, options.builds);
    var builds: std.ArrayList(Str) = .empty;
    if (selection.any()) {
        _ = try bake.document(arena, build_project, selection, options.builds);
        for (all.keys(), 0..) |name, i| {
            if (selection.selected[i]) try builds.append(arena, name);
        }
    }
    // A build can change image digests. Do not predict replacement decisions.
    const actions: []const plan.Step = if (selection.any()) &.{} else steps;
    const view = View{
        .project = project.get("name").?.string,
        .offline = options.preview.offline,
        .builds = builds.items,
        .steps = actions,
        .services = services,
        .images = snapshot.images,
    };
    if (options.preview.format == .json) return view.json(arena, out);
    if (options.preview.terminal) return view.terminal(out, options.preview.color);
    if (selection.any()) {
        try selection.describe(all, out);
        return out.writeAll("replan after build\n");
    }
    return @import("execute.zig").describe(actions, out);
}

const Service = struct {
    name: Str,
    image: Str,
    cached_digest: ?Str,
    replicas: u16,
    depends_on: std.json.Value,
    ports: []const std.json.Value,
    networks: []const Str,
    mount_targets: []const Str,

    fn init(arena: Arena, name: Str, service: Map, image: wire.Image) !Service {
        const volumes = if (service.get("volumes")) |v| v.array.items else &.{};
        const targets = try arena.alloc(Str, volumes.len);
        for (volumes, targets) |volume, *target| target.* = volume.object.get("target").?.string;
        return .{
            .name = name,
            .image = image.name,
            .cached_digest = image.digest,
            .replicas = @import("replicas.zig").count(service),
            .depends_on = service.get("depends_on") orelse .{ .object = .empty },
            .ports = if (service.get("ports")) |v| v.array.items else &.{},
            .networks = if (service.get("networks")) |v| v.object.keys() else &.{},
            .mount_targets = targets,
        };
    }
};

const Action = struct {
    action: plan.Action,
    service: Str,
    replica: ?u16,
    replacement: ?plan.Replacement,
    previous_id: ?Str,
    container_id: ?Str,
    consumers: []const Str,
};

const View = struct {
    project: Str,
    offline: bool,
    builds: []const Str,
    pulls: []const Str = &.{},
    steps: []const plan.Step,
    services: Map,
    images: []const wire.Image,

    fn json(self: View, arena: Arena, out: *Writer) !void {
        const services = try arena.alloc(Service, self.services.count());
        for (services, self.services.keys(), self.services.values(), self.images) |*row, key, svc, image| {
            row.* = try Service.init(arena, key, svc.object, image);
        }
        const steps = try arena.alloc(Action, self.steps.len);
        for (steps, self.steps) |*row, step| {
            row.* = .{
                .action = step.action,
                .service = step.service,
                .replica = switch (step.action) {
                    .pull, .wait, .healthy => null,
                    else => step.number,
                },
                .replacement = step.replacement,
                .previous_id = step.previous_id,
                .container_id = step.id,
                .consumers = step.consumers.items,
            };
        }
        try std.json.Stringify.value(.{
            .version = 1,
            .project = self.project,
            .offline = self.offline,
            .services = services,
            .builds = self.builds,
            .pulls = self.pulls,
            .replan_after_pull = self.pulls.len != 0,
            .replan_after_build = self.builds.len != 0,
            .steps = steps,
        }, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    }

    fn terminal(self: View, out: *Writer, styled: bool) !void {
        const reset = if (styled) "\x1b[0m" else "";
        try out.print("{s}◆ {s}{s}  startup plan", .{ if (styled) "\x1b[1m" else "", self.project, reset });
        if (self.offline) try out.writeAll(" · offline, empty engine");
        try out.writeByte('\n');
        for (self.builds) |name| {
            try out.print("  {s}build       {s} {s}\n", .{ if (styled) "\x1b[35m" else "", reset, name });
        }
        if (self.builds.len != 0) return out.writeAll("  Replan after building to check which containers need replacing.\n");
        if (self.steps.len == 0) return out.writeAll("  No actions.\n");
        for (self.steps) |step| {
            const label = switch (step.action) {
                .healthy => "wait healthy",
                .wait => "wait exit 0",
                else => @tagName(step.action),
            };
            try out.print("  {s}{s:<12}{s} {s}", .{ if (styled) color(step.action) else "", label, reset, step.service });
            if (step.number != 1) try out.print("[{d}]", .{step.number});
            try details(out, step, styled);
            try out.writeByte('\n');
        }
    }
};

fn details(out: *Writer, step: plan.Step, styled: bool) !void {
    if (step.action == .pull) {
        if (styled) try out.writeAll("\x1b[2m");
        try out.print("  {s}", .{step.request.?.image});
        if (styled) try out.writeAll("\x1b[0m");
    }
    if (step.action == .create) {
        for (step.request.?.bindings) |binding| {
            try out.print("  {s}:{d} → {d}/{s}", .{
                binding.address.text(), binding.host, binding.guest, @tagName(binding.protocol),
            });
        }
    }
    if (step.replacement) |reason| {
        const why = switch (reason) {
            .forced => "requested",
            .image => "image changed",
            .configuration => "configuration changed",
            .pid_peer => "PID namespace changed",
            .unavailable_root => "cannot resume",
        };
        try out.print("  (replace: {s})", .{why});
    }
    for (step.consumers.items, 0..) |name, i| {
        try out.writeAll(if (i == 0) "  → " else ", ");
        try out.writeAll(name);
    }
}

fn color(action: plan.Action) Str {
    return switch (action) {
        .pull => "\x1b[35m",
        .create => "\x1b[36m",
        .start, .restart => "\x1b[32m",
        .stop, .remove => "\x1b[31m",
        .healthy, .wait => "\x1b[33m",
        .keep => "\x1b[2m",
    };
}
