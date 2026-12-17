// Only execute plans against Wick's pool endpoint. Container mutations use
// Engine v1.52 ContainerCreate/Start/Stop/Delete and full IDs from this session.
const std = @import("std");
const client = @import("../client.zig");
const plan = @import("plan.zig");
const wire = @import("wire.zig");
const Str = []const u8;

const Options = struct {
    host: Str,
    command: plan.Command,
    dry: bool,
};

pub fn run(
    arena: std.mem.Allocator,
    project: std.json.ObjectMap,
    options: Options,
    out: *std.Io.Writer,
) !void {
    if (!std.mem.startsWith(u8, options.host, "unix:///")) return error.ExpectedWickSocket;
    var engine = Engine{ .path = options.host["unix://".len..] };
    var storage: [wire.query_max]u8 = undefined;
    var query = std.Io.Writer.fixed(&storage);
    if (options.command == .up or options.command == .plan) {
        const services = project.get("services").?.object;
        if (services.count() > wire.slots) return error.InsufficientServiceSlots;
        try query.writeAll(wire.images_query);
        for (services.values(), 0..) |service, i| {
            const image = service.object.get("image").?.string;
            _ = try @import("../image.zig").Ref.parseName(image);
            if (i != 0) try query.writeByte(',');
            try query.writeAll(image);
        }
    } else try query.writeAll(wire.route);
    const data = try engine.response.request(engine.path, "GET", query.buffered(), 200);
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, data, .{
        .allocate = .alloc_always,
    });
    if (options.command == .ps) {
        try plan.validate(snapshot);
        try out.writeAll("NAME\tSERVICE\tSTATE\n");
        for (snapshot.containers) |record| {
            const owner = record.owner orelse continue;
            if (!std.mem.eql(u8, owner.project, project.get("name").?.string)) continue;
            try out.print("{s}\t{s}\t{s}\n", .{
                record.name, owner.service, @tagName(record.state),
            });
        }
        return;
    }
    const steps = try plan.build(arena, project, snapshot, options.command);
    for (steps) |step| try out.print("{s} {s}\n", .{ @tagName(step.action), step.service });
    if (!options.dry) try apply(steps, &engine);
}

const Engine = struct {
    path: Str,
    response: client.Response = .{},

    fn pull(self: *Engine, image: Str) !void {
        try client.pull(self.path, image, &self.response);
    }

    fn create(self: *Engine, req: plan.Request) ![64]u8 {
        return client.create(self.path, req.image, req.route, req.body, &self.response);
    }

    fn mutate(self: *Engine, action: plan.Action, id: Str) !void {
        var buffer: [128]u8 = undefined;
        const suffix: Str = switch (action) {
            .start => "/start",
            .stop => "/stop?t=2",
            .remove => "",
            else => unreachable,
        };
        const method: Str = if (action == .remove) "DELETE" else "POST";
        const path = try std.fmt.bufPrint(&buffer, "/containers/{s}{s}", .{ id, suffix });
        _ = try self.response.request(self.path, method, path, 204);
    }
};

// Roll back only IDs returned by this invocation. A failed start can leave
// a created, running or exited container, so still attempt removal after stop.
fn apply(steps: []const plan.Step, engine: anytype) !void {
    var created: [wire.slots][64]u8 = undefined;
    var count: usize = 0;
    errdefer {
        while (count != 0) {
            count -= 1;
            const id = &created[count];
            engine.mutate(.stop, id) catch |err| {
                if (err != error.RequestRejected) std.log.warn("rollback stop: {t}", .{err});
            };
            engine.mutate(.remove, id) catch |err| {
                std.log.warn("rollback remove {s}: {t}", .{ id, err });
            };
        }
    }
    for (steps) |step| {
        errdefer std.debug.print("{s} {s} failed\n", .{ @tagName(step.action), step.service });
        switch (step.action) {
            .pull => try engine.pull(step.request.?.image),
            .keep => {},
            .stop, .remove => try engine.mutate(step.action, step.id.?),
            .create => {
                std.debug.assert(count < created.len);
                created[count] = try engine.create(step.request.?);
                count += 1;
            },
            .start => {
                std.debug.assert(count != 0);
                try engine.mutate(.start, &created[count - 1]);
            },
        }
    }
}
