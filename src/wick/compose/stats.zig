// Compose v5.8.1 cmd/compose/stats.go and stats_projects.go. Engine v1.52 ContainerStats.
// Each refresh borrows identities from a new validated snapshot and discards
// the previous samples. Wick supplies CPU, memory and process counters.
const std = @import("std");
const wire = @import("wire.zig");
const Engine = @import("execute.zig").Engine;
const Options = @import("listing.zig").Options;
const Str = []const u8;
const A = std.mem.Allocator;
const Writer = std.Io.Writer;
const eq = std.mem.eql;

const Cpu = struct {
    cpu_usage: struct { total_usage: u64 = 0, percpu_usage: ?[]const u64 = null } = .{},
    system_cpu_usage: u64 = 0,
    online_cpus: u32 = 0,
};

const Sample = struct {
    id: Str,
    cpu_stats: Cpu = .{},
    precpu_stats: Cpu = .{},
    memory_stats: struct {
        usage: u64 = 0,
        limit: u64 = 0,
        stats: ?struct { total_inactive_file: ?u64 = null, inactive_file: ?u64 = null } = null,
    } = .{},
    pids_stats: struct { current: u64 = 0 } = .{},
    networks: ?std.json.ArrayHashMap(struct { rx_bytes: u64 = 0, tx_bytes: u64 = 0 }) = null,
    blkio_stats: ?struct { io_service_bytes_recursive: ?[]const struct { op: Str, value: u64 } = null } = null,

    fn usage(self: Sample) !Usage {
        const cpu = self.cpu_stats;
        const used = cpu.cpu_usage.total_usage -| self.precpu_stats.cpu_usage.total_usage;
        const total = cpu.system_cpu_usage -| self.precpu_stats.system_cpu_usage;
        const count: usize = if (cpu.online_cpus != 0) cpu.online_cpus else if (cpu.cpu_usage.percpu_usage) |cores| cores.len else 0;
        const mem = self.memory_stats;
        var result = Usage{
            .cpu = percentage(used, total) * @as(f64, @floatFromInt(count)),
            .memory = mem.usage,
            .limit = mem.limit,
            .pids = self.pids_stats.current,
        };
        if (mem.stats) |stats| {
            for ([_]?u64{ stats.total_inactive_file, stats.inactive_file }) |value| {
                const cache = value orelse continue;
                if (cache >= mem.usage) continue;
                result.memory -= cache;
                break;
            }
        }
        if (self.networks) |networks| {
            for (networks.map.values()) |net| try result.net.add(.{ .input = net.rx_bytes, .output = net.tx_bytes });
        }
        if (self.blkio_stats) |block| {
            for (block.io_service_bytes_recursive orelse &.{}) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.op, "read")) try result.block.add(.{ .input = entry.value });
                if (std.ascii.eqlIgnoreCase(entry.op, "write")) try result.block.add(.{ .output = entry.value });
            }
        }
        return result;
    }
};

const Pair = struct {
    input: u64 = 0,
    output: u64 = 0,

    fn add(self: *Pair, other: Pair) !void {
        self.input = try std.math.add(u64, self.input, other.input);
        self.output = try std.math.add(u64, self.output, other.output);
    }

    fn text(self: Pair, a: A) !Str {
        return std.fmt.allocPrint(a, "{s} / {s}", .{ try human(a, self.input), try human(a, self.output) });
    }
};

const Usage = struct {
    cpu: f64 = 0,
    memory: u64 = 0,
    limit: u64 = 0,
    pids: u64 = 0,
    net: Pair = .{},
    block: Pair = .{},

    fn add(self: *Usage, sample: Usage) !void {
        self.cpu += sample.cpu;
        self.memory = try std.math.add(u64, self.memory, sample.memory);
        self.pids = try std.math.add(u64, self.pids, sample.pids);
        try self.net.add(sample.net);
        try self.block.add(sample.block);
    }
};

fn percentage(n: u64, d: u64) f64 {
    if (d == 0) return 0;
    return @as(f64, @floatFromInt(n)) * 100 / @as(f64, @floatFromInt(d));
}

pub fn human(a: A, bytes: u64) !Str {
    return units(a, bytes, 1000, &.{ "B", "kB", "MB", "GB", "TB", "PB", "EB" });
}

fn size(a: A, bytes: u64) !Str {
    return units(a, bytes, 1024, &.{ "B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" });
}

fn units(a: A, bytes: u64, base: f64, names: []const Str) !Str {
    var value: f64 = @floatFromInt(bytes);
    var i: usize = 0;
    while (value >= base and i + 1 < names.len) : (i += 1) value /= base;
    var buf: [32]u8 = undefined;
    const precision = @as(usize, @intFromBool(base == 1024)) + @as(usize, if (value >= 100) 0 else if (value >= 10) 1 else 2);
    const digits = try std.fmt.bufPrint(&buf, "{d:.[1]}", .{ value, precision -| @as(usize, @intFromBool(value >= 1000)) });
    const text = if (std.mem.findScalar(u8, digits, '.') != null) std.mem.trimEnd(u8, std.mem.trimEnd(u8, digits, "0"), ".") else digits;
    return std.fmt.allocPrint(a, "{s}{s}", .{ text, names[i] });
}

const render = @import("format_row.zig").render;

const Entry = struct {
    project: Str,
    name: Str,
    id: Str,
    usage: Usage,

    fn less(_: void, left: Entry, right: Entry) bool {
        const order = std.mem.order(u8, left.project, right.project);
        return if (order == .eq) std.mem.lessThan(u8, left.name, right.name) else order == .lt;
    }
};

fn sampleUsage(engine: *Engine, id: Str) !Usage {
    // Release variable-size Engine data before requesting the next sample.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const route = try std.fmt.allocPrint(a, "/containers/{s}/stats?stream=false", .{id});
    const bytes = try engine.response.request(engine.path, "GET", route, 200);
    const sample = try std.json.parseFromSliceLeaky(Sample, a, bytes, .{ .ignore_unknown_fields = true });
    if (!eq(u8, sample.id, id)) return error.InvalidStats;
    return sample.usage();
}

fn collect(a: A, options: Options, engine: *Engine, project: Str) ![]Entry {
    const snapshot = try engine.read(a, wire.route);
    const grouped = options.aggregate or options.all_projects;
    var entries: std.ArrayList(Entry) = .empty;
    for (snapshot.containers) |record| {
        const owner = record.owner orelse record.external orelse continue;
        if (!options.all_projects and !eq(u8, owner.project, project)) continue;
        if (!options.all and record.state != .running) continue;
        if (options.services.count() != 0 and !options.services.contains(owner.one_off_service orelse owner.service)) continue;
        const running = record.state == .running and !record.paused and !record.restarting;
        const usage = if (grouped and !running) Usage{} else sampleUsage(engine, record.id) catch |err| blk: {
            if (!grouped or err == error.OutOfMemory or err == error.Overflow) return err;
            break :blk Usage{};
        };
        try entries.append(a, .{ .project = owner.project, .name = record.name, .id = record.id, .usage = usage });
    }
    if (grouped) std.mem.sort(Entry, entries.items, {}, Entry.less);
    return entries.items;
}

fn totals(a: A, out: *Writer, rows: []const Entry, table: bool) !void {
    if (table) try out.writeAll("PROJECT\tCONTAINERS\tCPU %\tMEM USAGE\tNET I/O\tBLOCK I/O\tPIDS\n");
    var start: usize = 0;
    while (start < rows.len) {
        const name = rows[start].project;
        var total = Usage{};
        var end = start;
        while (end < rows.len and eq(u8, rows[end].project, name)) : (end += 1) try total.add(rows[end].usage);
        try render(a, out, if (table) "{{.Project}}\t{{.Containers}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.NetIO}}\t{{.BlockIO}}\t{{.PIDs}}" else "json", .{
            .Project = name,
            .Containers = end - start,
            .CPUPerc = try std.fmt.allocPrint(a, "{d:.2}%", .{total.cpu}),
            .MemUsage = try size(a, total.memory),
            .NetIO = try total.net.text(a),
            .BlockIO = try total.block.text(a),
            .PIDs = total.pids,
        });
        start = end;
    }
}

const headers = .{ .ID = "CONTAINER ID", .Container = "CONTAINER", .Name = "NAME", .CPUPerc = "CPU %", .MemUsage = "MEM USAGE / LIMIT", .MemPerc = "MEM %", .NetIO = "NET I/O", .BlockIO = "BLOCK I/O", .PIDs = "PIDS" };

fn frame(a: A, options: Options, engine: *Engine, project: Str, out: *Writer) !void {
    const rows = try collect(a, options, engine, project);
    const table = eq(u8, options.format, "table") or options.format.len == 0;
    if (options.aggregate) return totals(a, out, rows, table);
    if (table) {
        try out.writeAll(if (options.all_projects) "PROJECT" else "CONTAINER ID");
        try out.writeAll("\tNAME\tCPU %\tMEM USAGE / LIMIT\tMEM %\tNET I/O\tBLOCK I/O\tPIDS\n");
    } else if (std.mem.startsWith(u8, options.format, "table ")) try @import("format_row.zig").write(a, out, options.format, headers, .{ .header = true });
    const columns = "{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.NetIO}}\t{{.BlockIO}}\t{{.PIDs}}";
    for (rows) |row| {
        const u = row.usage;
        const cpu = try std.fmt.allocPrint(a, "{d:.2}%", .{u.cpu});
        const memory = try std.fmt.allocPrint(a, "{s} / {s}", .{ try size(a, u.memory), try size(a, u.limit) });
        const percent = try std.fmt.allocPrint(a, "{d:.2}%", .{percentage(u.memory, u.limit)});
        const net = try u.net.text(a);
        const block = try u.block.text(a);
        if (options.all_projects) {
            try render(a, out, if (table) "{{.Project}}\t" ++ columns else "json", .{
                .Project = row.project,
                .Name = row.name,
                .CPUPerc = cpu,
                .MemUsage = memory,
                .MemPerc = percent,
                .NetIO = net,
                .BlockIO = block,
                .PIDs = u.pids,
            });
        } else {
            try render(a, out, if (table) "{{.ID}}\t" ++ columns else options.format, .{
                .BlockIO = block,
                .CPUPerc = cpu,
                .Container = row.id,
                .ID = if (options.full) row.id else row.id[0..12],
                .MemPerc = percent,
                .MemUsage = memory,
                .Name = row.name,
                .NetIO = net,
                .PIDs = try std.fmt.allocPrint(a, "{d}", .{u.pids}),
            });
        }
    }
}

pub fn run(options: Options, engine: *Engine, project: Str, out: *Writer) !void {
    while (true) {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        try frame(scratch.allocator(), options, engine, project, out);
        try out.flush();
        if (options.once) return;
        try std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(1000), .awake);
    }
}

test "Compose stats subtract cache once and sum counters before formatting" {
    const t = std.testing;
    var sample = Sample{ .id = "demo", .memory_stats = .{ .usage = 4000, .stats = .{ .total_inactive_file = 500, .inactive_file = 100 } } };
    try t.expectEqual(3500, (try sample.usage()).memory);
    sample.memory_stats.stats.?.total_inactive_file = 5000;
    try t.expectEqual(3900, (try sample.usage()).memory);
    var usage = Usage{ .net = .{ .input = 750 } };
    try usage.add(.{ .net = .{ .input = 850, .output = 2000 } });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("1.6kB / 2kB", try usage.net.text(arena.allocator()));
    try t.expectError(error.Overflow, usage.add(.{ .net = .{ .input = std.math.maxInt(u64) } }));
}
