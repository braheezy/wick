// Docker Compose v5.8.1 ls and volumes, Engine API v1.52 VolumeList.
// Project membership comes from validated owner records and volume labels.
const std = @import("std");
const wire = @import("wire.zig");
const Engine = @import("execute.zig").Engine;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const Writer = std.Io.Writer;
const eq = std.mem.eql;

pub fn parse(arena: Allocator, command: @import("../compat/compose/flags.zig").Handler, args: []const [:0]const u8, diagnostic: ?*@import("../compat/Diagnostic.zig")) !Options {
    const projects = command == .ls;
    var options = Options{ .projects = projects, .stats = command == .stats };
    const Scanner = @import("../compat/parser.zig").Compose;
    var scanner = Scanner.init(if (projects) .ls else if (options.stats) .stats else .volumes, args).reportTo(diagnostic);
    while (try scanner.next()) |token| {
        const value = token.value;
        const flag = token.id orelse {
            // Compose 5.8.1 cmd/compose/stats.go accepts at most one
            // service argument, even if the same name is repeated.
            if (projects or (options.stats and options.services.count() != 0)) return error.Usage;
            try options.services.put(arena, value, .null);
            continue;
        };
        switch (flag) {
            .all => options.all = eq(u8, value, "true"),
            .aggregate => options.aggregate = eq(u8, value, "true"),
            .@"all-projects" => options.all_projects = eq(u8, value, "true"),
            .@"no-stream" => options.once = eq(u8, value, "true"),
            .@"no-trunc" => options.full = eq(u8, value, "true"),
            .quiet => options.quiet = eq(u8, value, "true"),
            .format => options.format = value,
            .filter => {
                // Docker CLI v29.10.1 opts.FilterOpt.Set trims both fields.
                if (value.len == 0) continue;
                const sep = std.mem.indexOfScalar(u8, value, '=') orelse return error.UnsupportedFilter;
                const key = std.mem.trim(u8, value[0..sep], &std.ascii.whitespace);
                if (!std.ascii.eqlIgnoreCase(key, "name")) return error.UnsupportedFilter;
                const pattern = std.mem.trim(u8, value[sep + 1 ..], &std.ascii.whitespace);
                try options.filters.append(arena, pattern);
            },
            .@"dry-run" => {},
            else => return error.NotYetSupported,
        }
    }
    if (projects and !eq(u8, options.format, "table") and !eq(u8, options.format, "json")) return error.UnsupportedFormat;
    if (options.aggregate or options.all_projects) {
        if (options.services.count() != 0) return error.ProjectStatsWithService;
        if (options.format.len == 0 or std.ascii.eqlIgnoreCase(options.format, "table")) {
            options.format = "table";
        } else if (std.ascii.eqlIgnoreCase(options.format, "json")) {
            options.format = "json";
        } else return error.UnsupportedFormat;
    } else if (!projects) options.format = try @import("format_row.zig").pattern(arena, options.format);
    return options;
}

pub const Options = struct {
    projects: bool,
    stats: bool,
    aggregate: bool = false,
    all_projects: bool = false,
    once: bool = false,
    full: bool = false,
    all: bool = false,
    quiet: bool = false,
    format: Str = "table",
    filters: std.ArrayList(Str) = .empty,
    services: Map = .empty,

    pub fn run(self: Options, arena: Allocator, environ: std.process.Environ, host: Str, project: Str, out: *Writer) !void {
        if (!self.projects and !self.all_projects and project.len == 0) return error.InvalidProjectName;
        const engine = try arena.create(Engine);
        const socket = if (environ.getPosix("DOCKER_HOST") == null)
            try @import("../runtime/local.zig").manage(arena, environ, .start)
        else
            host;
        try engine.init(socket, environ);
        if (self.stats) return @import("stats.zig").run(self, engine, project, out);
        const snapshot = try engine.read(arena, wire.route);
        if (self.projects) return self.listProjects(arena, engine, snapshot, out);
        try self.listVolumes(arena, engine, snapshot, project, out);
    }

    fn matches(self: Options, name: Str) bool {
        for (self.filters.items) |pattern| {
            if (@import("project_filter.zig").matches(pattern, name)) return true;
        }
        return self.filters.items.len == 0;
    }

    fn listProjects(self: Options, arena: Allocator, engine: *Engine, snapshot: wire.Snapshot, out: *Writer) !void {
        const Group = struct { counts: Counts = .{}, files: Str = "" };
        var projects: std.StringArrayHashMapUnmanaged(Group) = .empty;
        const details = if (snapshot.container_list and !self.quiet and snapshot.containers.len != 0)
            try @import("ps.zig").read(arena, engine.path, &engine.response, null)
        else
            null;
        for (snapshot.containers) |record| {
            const owner = record.owner orelse record.external orelse continue;
            if (!self.all and record.state != .running) continue;
            const entry = try projects.getOrPut(arena, owner.project);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            entry.value_ptr.counts.add(record);
            if (entry.value_ptr.files.len != 0) continue;
            const info = (details orelse continue).get(record.id) orelse continue;
            const labels = info.Labels orelse continue;
            if (labels != .object) continue;
            const files = labels.object.get(wire.ProjectSource.files_label) orelse continue;
            if (files == .string and wire.ProjectSource.valid(files.string)) entry.value_ptr.files = files.string;
        }
        var selected: std.ArrayList(Str) = .empty;
        for (projects.keys()) |name| {
            if (self.matches(name)) try selected.append(arena, name);
        }
        const names = selected.items;
        std.mem.sort(Str, names, {}, less);
        const Row = struct { Name: Str, Status: Str, ConfigFiles: Str = "" };
        const rows = try arena.alloc(Row, names.len);
        for (names, rows) |name, *row| {
            const group = projects.get(name).?;
            row.* = .{ .Name = name, .Status = try group.counts.describe(arena), .ConfigFiles = group.files };
        }
        if (self.quiet) {
            for (names) |name| try out.print("{s}\n", .{name});
        } else if (eq(u8, self.format, "json")) {
            try std.json.Stringify.value(rows, .{}, out);
            try out.writeByte('\n');
        } else {
            try out.writeAll("NAME\tSTATUS\tCONFIG FILES\n");
            for (rows) |row| try out.print("{s}\t{s}\t{s}\n", .{ row.Name, row.Status, row.ConfigFiles });
        }
    }

    // Engine API v1.52 ContainerInspect. The startup resource snapshot
    // only covers native Compose owners. External labels are read-only.
    fn externalMounts(arena: Allocator, engine: *Engine, id: Str, names: *Map) !void {
        const route = try std.fmt.allocPrint(arena, "/containers/{s}/json", .{id});
        const data = engine.response.request(engine.path, "GET", route, 200) catch |err| {
            if (err == error.RequestRejected and engine.response.status == 404) return;
            return err;
        };
        const Mount = struct { Type: Str, Name: Str = "" };
        const Inspect = struct { Id: Str, State: struct { Running: bool }, Mounts: ?[]const Mount = null };
        const row = try std.json.parseFromSliceLeaky(Inspect, arena, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        if (!eq(u8, id, row.Id)) return error.InvalidSnapshot;
        if (!row.State.Running) return;
        const list = row.Mounts orelse return;
        if (list.len > @import("../container/mount.zig").limit) return error.InvalidSnapshot;
        for (list) |mount| {
            if (eq(u8, mount.Type, "volume") and mount.Name.len != 0) try names.put(arena, mount.Name, .null);
        }
    }

    fn mounted(self: Options, arena: Allocator, engine: *Engine, snapshot: wire.Snapshot, project: Str) !Map {
        var names: Map = .empty;
        const bytes = try engine.response.request(engine.path, "GET", wire.resources_query, 200);
        const view = try @import("startup_resources.zig").decode(arena, bytes);
        for (snapshot.containers) |record| {
            const owner = record.owner orelse record.external orelse continue;
            if (!eq(u8, owner.project, project) or record.state != .running) continue;
            if (!self.services.contains(owner.one_off_service orelse owner.service)) continue;
            if (record.owner == null) {
                try externalMounts(arena, engine, record.id, &names);
                continue;
            }
            const active = view.get(record.id) orelse continue;
            if (active.state == .created or active.state == .exited) continue;
            for (active.volumes) |volume| try names.put(arena, volume.name, .null);
        }
        return names;
    }

    fn listVolumes(self: Options, arena: Allocator, engine: *Engine, snapshot: wire.Snapshot, project: Str, out: *Writer) !void {
        const by_service = self.services.count() != 0;
        const names = if (by_service) try self.mounted(arena, engine, snapshot, project) else Map.empty;
        const bytes = try engine.response.request(engine.path, "GET", "/volumes", 200);
        const response = try std.json.parseFromSliceLeaky(struct { Volumes: ?[]const Volume }, arena, bytes, .{ .ignore_unknown_fields = true });
        const table = self.format.len == 0 or eq(u8, self.format, "table");
        if (!self.quiet and std.mem.startsWith(u8, self.format, "table ")) {
            try @import("format_row.zig").write(arena, out, self.format, .{
                .Name = "VOLUME NAME",
                .Driver = "DRIVER",
                .Scope = "SCOPE",
                .Mountpoint = "MOUNTPOINT",
                .Labels = "LABELS",
                .Availability = "AVAILABILITY",
                .Group = "GROUP",
                .Links = "LINKS",
                .Size = "SIZE",
                .Status = "STATUS",
            }, .{ .header = true });
        }
        if (table and !self.quiet) try out.writeAll("DRIVER\tVOLUME NAME\n");
        for (response.Volumes orelse &.{}) |volume| {
            if (by_service and !names.contains(volume.Name)) continue;
            const labels = volume.Labels orelse continue;
            if (labels != .object) return error.InvalidSnapshot;
            const owner = labels.object.get("com.docker.compose.project") orelse continue;
            if (owner != .string or !eq(u8, owner.string, project)) continue;
            if (self.quiet) {
                try out.print("{s}\n", .{volume.Name});
            } else if (table) {
                try out.print("{s}\t{s}\n", .{ volume.Driver, volume.Name });
            } else try volume.render(arena, labels.object, self.format, out);
        }
    }
};

fn less(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}

const Counts = struct {
    created: usize = 0,
    exited: usize = 0,
    paused: usize = 0,
    restarting: usize = 0,
    running: usize = 0,

    fn add(self: *Counts, record: wire.Container) void {
        if (record.restarting) {
            self.restarting += 1;
        } else if (record.paused) {
            self.paused += 1;
        } else switch (record.state) {
            .running => self.running += 1,
            .created => self.created += 1,
            .exited => self.exited += 1,
        }
    }

    fn describe(self: Counts, arena: Allocator) !Str {
        var result = Writer.Allocating.init(arena);
        inline for (@typeInfo(Counts).@"struct".field_names) |state| {
            const count = @field(self, state);
            if (count != 0) {
                if (result.writer.end != 0) try result.writer.writeAll(", ");
                try result.writer.print("{s}({d})", .{ state, count });
            }
        }
        return result.written();
    }
};

const Volume = struct {
    Name: Str,
    Driver: Str,
    Labels: ?Value = null,
    Scope: Str,
    Mountpoint: Str,

    fn render(self: Volume, arena: Allocator, labels: Map, format: Str, out: *Writer) !void {
        var pairs = Writer.Allocating.init(arena);
        const keys = try arena.dupe(Str, labels.keys());
        std.mem.sort(Str, keys, {}, less);
        for (keys, 0..) |key, i| {
            const value = labels.get(key).?;
            if (value != .string) return error.InvalidSnapshot;
            if (i != 0) try pairs.writer.writeByte(',');
            try pairs.writer.print("{s}={s}", .{ key, value.string });
        }
        var view: Map = .empty;
        inline for (.{ "Driver", "Name", "Scope", "Mountpoint" }) |field| try view.put(arena, field, .{ .string = @field(self, field) });
        for ([_]Str{ "Availability", "Group", "Links", "Size", "Status" }) |field| try view.put(arena, field, .{ .string = "N/A" });
        try view.put(arena, "Labels", .{ .string = pairs.written() });
        const template = if (eq(u8, format, "raw")) "name: {{.Name}}\ndriver: {{.Driver}}\n" else format;
        try @import("format_row.zig").write(arena, out, template, Value{ .object = view }, .{ .labels = labels });
    }
};
