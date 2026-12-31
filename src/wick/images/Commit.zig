// Engine API v1.52 POST /commit. OCI image-spec v1.1.1 config.md and
// manifest.md. The guest exports a complete mount-free root as one layer.
const std = @import("std");
const image = @import("image.zig");
const Server = @import("../server.zig");
const Self = @This();
const A = std.mem.Allocator;
const Str = []const u8;
const V = std.json.Value;
const eq = std.mem.eql;
const heap = std.heap.page_allocator;

arena: std.heap.ArenaAllocator,
options: Query,
config: V,

const Query = struct {
    id: Str = "",
    destination: ?image.Ref = null,
    pause: bool = true,
    author: Str = "",
    comment: Str = "",
    changes: std.ArrayList(Str) = .empty,

    fn parse(a: A, path: Str) !Query {
        if (path.len > 8192) return error.RequestTooLarge;
        var opts: Query = .{};
        const raw = std.mem.cutPrefix(u8, path, "/commit?") orelse return error.InvalidCommit;
        var params = std.mem.splitScalar(u8, raw, '&');
        var values: std.json.ObjectMap = .empty;
        while (params.next()) |pair| {
            const key = std.mem.sliceTo(pair, '=');
            if (key.len == pair.len) return error.InvalidCommit;
            const bytes = try a.dupe(u8, pair[key.len + 1 ..]);
            for (bytes) |*ch| if (ch.* == '+') {
                ch.* = ' ';
            };
            const value = std.Uri.percentDecodeInPlace(bytes);
            if (std.mem.findAny(u8, value, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(value)) return error.InvalidCommit;
            if (eq(u8, key, "changes")) {
                if (opts.changes.items.len >= 32) return error.TooManyChanges;
                try opts.changes.append(a, value);
                continue;
            }
            if (values.contains(key)) return error.InvalidCommit;
            try values.put(a, key, .{ .string = value });
            if (eq(u8, key, "container")) opts.id = value else if (eq(u8, key, "author")) opts.author = value else if (eq(u8, key, "comment")) opts.comment = value else if (eq(u8, key, "pause")) {
                if (eq(u8, value, "0") or eq(u8, value, "false")) opts.pause = false else if (!eq(u8, value, "1") and !eq(u8, value, "true")) return error.InvalidCommit;
            } else if (!eq(u8, key, "repo") and !eq(u8, key, "tag")) return error.InvalidCommit;
        }
        if (opts.id.len != 64) return error.InvalidCommit;
        if (values.get("repo")) |repo| {
            const tag = if (values.get("tag")) |tag| tag.string else "latest";
            const ref = try image.Ref.init(repo.string, tag);
            if (ref.pinned()) return error.InvalidReference;
            opts.destination = ref;
        } else if (values.contains("tag")) return error.InvalidCommit;
        return opts;
    }
};

pub fn destroy(self: *Self) void {
    self.arena.deinit();
    heap.destroy(self);
}

pub fn start(server: *Server, fd: i32, req: Server.Request) !void {
    const pool = server.pool orelse return error.RequiresPool;
    if (req.body.len != 0 or server.image_store == null) return error.InvalidCommit;
    const self = try heap.create(Self);
    self.* = .{ .arena = .init(heap), .options = .{}, .config = .null };
    errdefer self.destroy();
    const a = self.arena.allocator();
    self.options = try Query.parse(a, req.path);
    for (pool.all()) |slot| {
        if (slot.state == .empty or !eq(u8, &slot.identity, self.options.id)) continue;
        if (slot.state != .running or slot.detached.restarting) return error.ServiceNotRunning;
        if (slot.detached.control_fd >= 0 or slot.detached.stop_fd >= 0) return error.CommitBusy;
        self.config = try capture(a, slot);
        for (self.options.changes.items) |instruction| try change(a, &self.config, instruction);
        try @import("../copy/Transaction.zig").commit(slot, fd, self, self.options.pause);
        return;
    }
    return error.UnknownContainer;
}

fn capture(a: A, slot: *Server) !V {
    const d = &slot.detached;
    const Command = @import("../container/Command.zig");
    // SAFETY: argv and load initialize the slices serialized below.
    var args: [Command.count_max]Str = undefined;
    var health_args: [33]Str = undefined;
    const parts = d.command.parts(d.command.argv(&args));
    const config = try std.json.Stringify.valueAlloc(a, .{
        .Entrypoint = parts.entrypoint,
        .Cmd = parts.cmd,
        .Env = d.environment,
        .ExposedPorts = if (d.exposed.len != 0) d.exposed else null,
        .WorkingDir = parts.working_dir,
        .Healthcheck = d.probe.load(&health_args),
        .Labels = d.labels.view(d.identity),
        .User = d.user.get(),
        .StopSignal = d.stop_signal.get(),
    }, .{ .emit_null_optional_fields = false });
    return std.json.parseFromSliceLeaky(V, a, config, .{});
}

fn change(a: A, config: *V, line: Str) !void {
    const op = std.mem.sliceTo(line, ' ');
    if (op.len == line.len) return error.InvalidChange;
    const arg = std.mem.trim(u8, line[op.len..], " \t");
    if (arg.len == 0) return error.InvalidChange;
    const matches = std.ascii.eqlIgnoreCase;
    if (matches(op, "CMD") or matches(op, "ENTRYPOINT")) {
        const args = if (arg[0] == '[') try std.json.parseFromSliceLeaky([]const Str, a, arg, .{}) else &[_]Str{ "/bin/sh", "-c", arg };
        var list = std.json.Array.init(a);
        for (args) |item| {
            if (std.mem.findScalar(u8, item, 0) != null) return error.InvalidChange;
            try list.append(.{ .string = item });
        }
        const cmd = matches(op, "CMD");
        if (!cmd) _ = config.object.orderedRemove("Cmd");
        return config.object.put(a, if (cmd) "Cmd" else "Entrypoint", .{ .array = list });
    }
    if (matches(op, "ENV") or matches(op, "LABEL")) return pairChange(a, config, arg, matches(op, "ENV"));
    if (matches(op, "WORKDIR") and arg[0] == '/') return config.object.put(a, "WorkingDir", .{ .string = arg });
    if (matches(op, "STOPSIGNAL")) {
        _ = try @import("../transport/protocol.zig").Lifecycle.parseSignal(arg);
        return config.object.put(a, "StopSignal", .{ .string = arg });
    }
    if (matches(op, "USER")) {
        _ = try @import("../container/identity.zig").Spec.parse(arg);
        return config.object.put(a, "User", .{ .string = arg });
    }
    if (matches(op, "HEALTHCHECK") and matches(arg, "NONE")) {
        return config.object.put(a, "Healthcheck", try std.json.parseFromSliceLeaky(V, a, "{\"Test\":[\"NONE\"]}", .{}));
    }
    return error.UnsupportedChange;
}

fn pairChange(a: A, config: *V, arg: Str, env: bool) !void {
    const key = std.mem.sliceTo(arg, '=');
    if (key.len == 0 or key.len == arg.len or std.mem.findAny(u8, key, " \t") != null) return error.InvalidChange;
    if (!env) {
        var labels = config.object.get("Labels") orelse V.null;
        if (labels == .null) labels = .{ .object = .empty };
        try labels.object.put(a, key, .{ .string = arg[key.len + 1 ..] });
        return config.object.put(a, "Labels", labels);
    }
    var list = std.json.Array.init(a);
    if (config.object.get("Env")) |old| {
        if (old == .array) for (old.array.items) |item| {
            if (!eq(u8, std.mem.sliceTo(item.string, '='), key)) try list.append(item);
        };
    }
    try list.append(.{ .string = arg });
    try config.object.put(a, "Env", .{ .array = list });
}

pub fn publish(self: *Self, store: image.Store, tar: Str) !Str {
    if (tar.len < 1024 or tar.len % 512 != 0 or tar.len > store.budget.layer or
        tar.len > store.budget.archive or !std.mem.allEqual(u8, tar[tar.len - 1024 ..], 0)) return error.InvalidArchive;
    const a = self.arena.allocator();
    const layer = image.hash(tar);
    const descriptor = @import("archive.zig").descriptor;
    const media = "application/vnd.oci.image.";
    const layer_desc = try descriptor(a, tar, layer, media ++ "layer.v1.tar");
    // SAFETY: stamp fills the complete RFC3339 timestamp.
    var buffer: [31]u8 = undefined;
    const created = @import("../engine/timestamp.zig").stamp(@intCast(std.Io.Clock.real.now(store.io).nanoseconds), &buffer)[0..30];
    const config = try std.json.Stringify.valueAlloc(a, .{
        .architecture = "arm64",
        .os = "linux",
        .created = created,
        .author = self.options.author,
        .config = self.config,
        .rootfs = .{ .type = "layers", .diff_ids = &[_]Str{layer_desc.digest} },
        .history = &.{.{ .created = created, .created_by = "compose commit", .author = self.options.author, .comment = self.options.comment }},
    }, .{});
    if (config.len > image.metadata_max) return error.InvalidConfig;
    _ = try std.json.parseFromSliceLeaky(image.Config, a, config, .{ .ignore_unknown_fields = true });
    const key = image.hash(config);
    const m = image.Manifest{
        .schemaVersion = 2,
        .config = try descriptor(a, config, key, media ++ "config.v1+json"),
        .layers = &.{layer_desc},
    };
    const manifest = try std.json.Stringify.valueAlloc(a, m, .{ .emit_null_optional_fields = false });
    const digest = image.hash(manifest);
    const ref = self.options.destination orelse try image.Ref.init("wick-commit", &key);
    try store.putVerified(layer, tar);
    try store.putVerified(key, config);
    try store.putVerified(digest, manifest);
    try store.bind(ref, digest);
    return m.config.digest;
}

test "ImageCommit saves a loadable local snapshot and configuration changes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = image.Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var job = Self{ .arena = .init(t.allocator), .options = .{}, .config = .null };
    defer job.arena.deinit();
    const a = job.arena.allocator();
    const url = "/commit?container=" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ "&repo=docker.io%2Fteam%2Fbackup&tag=v1&author=A+B&comment=test&pause=0&changes=ENV+X%3D1&changes=LABEL+a%3Db";
    job.options = try Query.parse(a, url);
    try t.expect(!job.options.pause);
    try t.expectEqualStrings("A B", job.options.author);
    try t.expectError(error.InvalidCommit, Query.parse(a, url ++ "&pause=1"));
    job.config = try std.json.parseFromSliceLeaky(V, a, "{\"Env\":[\"X=old\",\"KEEP=y\"]}", .{});
    for (job.options.changes.items) |instruction| try change(a, &job.config, instruction);
    try change(a, &job.config, "CMD [\"/bin/echo\",\"test\"]");
    try t.expectError(error.UnsupportedChange, change(a, &job.config, "RUN echo nope"));
    try t.expectError(error.InvalidArchive, job.publish(store, "not an archive"));
    try t.expectError(error.FileNotFound, store.resolve("team/backup:v1"));
    // SAFETY: publish only the prefix initialized by the tar writer.
    var buf: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var tar = std.tar.Writer{ .underlying_writer = &writer };
    try tar.writeFileBytes("example", "snapshot", .{});
    try tar.finishPedantically();
    const id = try job.publish(store, writer.buffered());
    const digest = try store.resolve("team/backup:v1");
    try t.expectEqual(digest, try store.resolve(id));
    const catalog = @import("catalog.zig");
    const manifest = try catalog.manifest(store, a, digest);
    const config = try catalog.metadata(store, a, try image.key(manifest.config.digest));
    const data = try std.json.parseFromSliceLeaky(V, a, config, .{});
    const cfg = data.object.get("config").?.object;
    try t.expectEqualStrings("X=1", cfg.get("Env").?.array.items[1].string);
    try t.expectEqualStrings("b", cfg.get("Labels").?.object.get("a").?.string);
    try t.expectEqualStrings("test", data.object.get("history").?.array.items[0].object.get("comment").?.string);
    var cache: image.Prepared = .{};
    try store.prepare(tmp.dir, digest, &cache);
    try t.expect(cache.matches(digest));
}
