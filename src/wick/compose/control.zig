// Docker Compose v5.8.1 cmd/compose and pkg/compose kill, pause, rm, wait.
// Only Wick owner records and validated full IDs authorize mutations.
const std = @import("std");
const c = @import("c");
const plan = @import("plan.zig");
const wire = @import("wire.zig");
const execute = @import("execute.zig");
const client = @import("../client.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const eq = std.mem.eql;

pub const Options = struct {
    signal: u8 = 9,
    dry: bool = false,
    force: bool = false,
    stop: bool = false,
    volumes: bool = false,
    orphans: ?bool = null,
    down: bool = false,

    pub fn parse(self: *Options, arena: Allocator, op: plan.Command, args: []const [:0]const u8, selection: *@import("profiles.zig").Selection, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        const Scanner = @import("../compat/parser.zig").Compose;
        var scanner = Scanner.init(switch (op) {
            .pause => .pause,
            .unpause => .unpause,
            .kill => .kill,
            .rm => .rm,
            .wait => .wait,
            else => unreachable,
        }, args).reportTo(diagnostic);
        while (try scanner.next()) |token| {
            const flag = token.id orelse {
                try selection.targets.put(arena, token.value, .null);
                continue;
            };
            const enabled = eq(u8, token.value, "true");
            switch (flag) {
                .signal => self.signal = try @import("../transport/protocol.zig").Lifecycle.parseSignal(token.value),
                .@"dry-run" => self.dry = enabled,
                .force => self.force = enabled,
                .stop => self.stop = enabled,
                .volumes => self.volumes = enabled,
                .@"remove-orphans" => self.orphans = enabled,
                .@"down-project" => self.down = enabled,
                .all => {}, // Deprecated rm -a has no effect.
                else => return error.NotYetSupported,
            }
        }
    }
};

fn selected(options: execute.Options, services: Map, record: wire.Container) bool {
    const owner = record.owner.?;
    const key = owner.one_off_service orelse owner.service;
    const control = options.commands.control;
    if (options.command == .wait and options.selection.targets.count() == 0) return true;
    if (!services.contains(key)) {
        if (!(control.orphans orelse false) or options.selection.targets.count() != 0)
            return false;
    }
    return switch (options.command) {
        .pause => owner.one_off_service == null and record.state == .running and !record.paused,
        .unpause => owner.one_off_service == null and record.state == .running and record.paused,
        .kill => record.state == .running,
        .rm => owner.one_off_service == null,
        .wait => true,
        else => unreachable,
    };
}

pub fn run(arena: Allocator, options: execute.Options, project: Map, snapshot: wire.Snapshot, engine: *execute.Engine, out: *Writer) !u8 {
    const name = project.get("name").?.string;
    const services = project.get("services").?.object;
    const control = options.commands.control;
    var records: std.ArrayList(wire.Container) = .empty;
    for (snapshot.containers) |record| {
        const owner = record.owner orelse continue;
        if (!eq(u8, name, owner.project) or !selected(options, services, record)) continue;
        try records.append(arena, record);
    }
    if (options.command == .rm) return remove(arena, options, project, snapshot, records.items, engine, out);
    if (options.command == .wait) preferRunning(&records);
    if (records.items.len == 0) {
        if (options.command == .wait) return error.ServiceNotRunning;
        if (options.command == .kill) {
            try std.Io.File.stderr().writeStreamingAll(std.Io.Threaded.global_single_threaded.io(), "No container to kill\n");
        }
        return 0;
    }
    if (options.dry) {
        for (records.items) |record| {
            try out.print("{s} {s}\n", .{ @tagName(options.command), record.name });
        }
        return 0;
    }
    if (options.command == .wait) {
        const code = try waitForExits(arena, engine, records.items, out);
        if (control.down) try downProject(arena, engine, name);
        return code;
    }
    for (records.items) |record| {
        try mutate(engine, record, options.command, control);
    }
    return 0;
}

// Compose 5.8.1 pkg/compose/remove.go stops the selected services before
// prompting. Inspect each original ID again to catch exits and auto-removal.
fn remove(arena: Allocator, options: execute.Options, project: Map, snapshot: wire.Snapshot, records: []wire.Container, engine: *execute.Engine, out: *Writer) !u8 {
    const control = options.commands.control;
    if (control.stop) {
        const steps = try plan.reconcile(arena, project, snapshot, .stop, .{}, null);
        for (steps) |step| {
            std.debug.assert(step.action == .stop);
            if (!options.dry) try execute.mutateStep(engine, step);
        }
    }
    var count: usize = 0;
    for (records) |record| {
        if (options.dry) {
            if (record.state == .running) {
                if (!control.stop) continue;
                try out.print("stop {s}\n", .{record.name});
            }
            try out.print("rm {s}\n", .{record.name});
            continue;
        }
        if (!try stopped(arena, engine, record.id)) continue;
        records[count] = record;
        count += 1;
    }
    if (options.dry) return 0;
    if (count == 0) {
        try client.writeAll(2, "No stopped containers\n");
        return 0;
    }
    const targets = records[0..count];
    if (control.force) {
        try out.writeAll("Going to remove ");
        for (targets, 0..) |record, i| {
            if (i != 0) try out.writeAll(", ");
            try out.writeAll(record.name);
        }
        try out.writeByte('\n');
        try out.flush();
    } else if (!try confirm(targets)) return 0;
    for (targets) |record| try delete(engine, record.id, control.volumes);
    return 0;
}

fn stopped(arena: Allocator, engine: *execute.Engine, id: Str) !bool {
    var buffer: [128]u8 = undefined;
    const route = try std.fmt.bufPrint(&buffer, "/containers/{s}/json", .{id});
    const body = engine.response.request(engine.path, "GET", route, 200) catch |err| {
        if (err == error.RequestRejected and engine.response.status == 404) return false;
        return err;
    };
    const Inspect = struct { State: struct { Running: bool } };
    const info = try std.json.parseFromSliceLeaky(Inspect, arena, body, .{ .ignore_unknown_fields = true });
    return !info.State.Running;
}

// Docker Engine API v1.52 ContainerDelete.v only cleans up anonymous
// storage. Never run Compose down's named-volume cleanup for rm -v.
pub fn delete(engine: *execute.Engine, id: Str, volumes: bool) !void {
    var buffer: [128]u8 = undefined;
    const route = try std.fmt.bufPrint(&buffer, "/containers/{s}{s}", .{ id, if (volumes) "?v=1" else "" });
    _ = try engine.response.request(engine.path, "DELETE", route, 204);
}

fn confirm(records: []const wire.Container) !bool {
    try client.writeAll(2, "Remove these containers?");
    for (records) |record| {
        try client.writeAll(2, " ");
        try client.writeAll(2, record.name);
    }
    try client.writeAll(2, " [y/N] ");
    var buf: [16]u8 = undefined;
    for (&buf, 0..) |*ch, i| {
        const n = c.read(0, ch, 1);
        if (n < 0) return error.ReadFailed;
        if (n == 0 or ch.* == '\n') {
            const answer = std.mem.trim(u8, buf[0..i], " \r\t");
            return std.ascii.eqlIgnoreCase(answer, "yes") or std.ascii.eqlIgnoreCase(answer, "y");
        }
    }
    return false;
}

fn mutate(engine: *execute.Engine, record: wire.Container, op: plan.Command, control: Options) !void {
    var buffer: [128]u8 = undefined;
    const route = switch (op) {
        .pause, .unpause => try std.fmt.bufPrint(&buffer, "/containers/{s}/{s}", .{ record.id, @tagName(op) }),
        .kill => try std.fmt.bufPrint(&buffer, "/containers/{s}/kill?signal={d}", .{ record.id, control.signal }),
        else => unreachable,
    };
    _ = try engine.response.request(engine.path, "POST", route, 204);
}

fn preferRunning(records: *std.ArrayList(wire.Container)) void {
    var count: usize = 0;
    for (records.items) |record| {
        if (record.state != .running) continue;
        records.items[count] = record;
        count += 1;
    }
    if (count != 0) records.items.len = count;
}

// Engine v1.52 ContainerWait sends headers on registration. Open every
// waiter before polling so --parallel cannot serialize container exits.
fn waitForExits(arena: Allocator, engine: *execute.Engine, records: []const wire.Container, out: *Writer) !u8 {
    const fds = try arena.alloc(std.c.pollfd, records.len);
    const replies = try arena.alloc(client.Response, records.len);
    var active: usize = 0;
    defer for (fds) |entry| {
        if (entry.fd >= 0) _ = c.close(entry.fd);
    };
    @memset(fds, .{ .fd = -1, .events = std.c.POLL.IN });
    for (records, replies, fds) |record, *reply, *entry| {
        // Created containers have not run. Wick also supports pre-start
        // waiters for run, which would block here until a future start.
        if (record.state == .created) {
            try out.print("container \"{s}\" exited with status code 0\n", .{record.id});
            try out.flush();
            continue;
        }
        reply.* = .{};
        entry.fd = try reply.post(engine.path, record.id, "/wait?condition=not-running", "", 200);
        active += 1;
    }
    var code: u8 = 0;
    while (active != 0) {
        if (std.c.poll(fds.ptr, @intCast(fds.len), -1) < 0) {
            if (std.c.errno(-1) == .INTR) continue;
            return error.PollFailed;
        }
        for (records, replies, fds) |record, *reply, *entry| {
            if (entry.fd < 0 or entry.revents == 0) continue;
            try reply.finish(entry.fd);
            _ = c.close(entry.fd);
            entry.fd = -1;
            active -= 1;
            const result = try std.json.parseFromSliceLeaky(struct { StatusCode: u8 }, arena, reply.data[0..reply.len], .{ .ignore_unknown_fields = true });
            code = result.StatusCode;
            try out.print("container \"{s}\" exited with status code {d}\n", .{ record.id, code });
            try out.flush();
        }
    }
    return code;
}

// Compose 5.8.1 pkg/compose/wait.go calls Down by name without the
// original project. Recover the full graph and timeouts from the Engine.
fn downProject(arena: Allocator, engine: *execute.Engine, name: Str) !void {
    const snapshot = try engine.read(arena, wire.route);
    const services = try @import("existing.zig").serviceMap(arena, engine, snapshot, .down, name);
    var project: Map = .empty;
    try project.put(arena, "name", .{ .string = name });
    try project.put(arena, "services", .{ .object = services });
    const steps = try plan.reconcile(arena, project, snapshot, .down, .{ .declared = services }, null);
    engine.use_stored_timeout = true;
    engine.hook_services = .empty;
    for (steps) |step| try execute.mutateStep(engine, step);
}
