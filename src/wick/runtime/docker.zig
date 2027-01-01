// Docker Engine API v1.52 command routing.
const std = @import("std");
const Str = []const u8;
const schema = @import("../compat/flags.zig");
pub const Command = schema.EngineCommand;

pub fn supports(name: Str) bool {
    return std.meta.stringToEnum(Command, name) != null;
}

// The fixed-buffer fast path handles disposable foreground runs and secrets.
// Other launches, including labelled runs without secrets, use process.zig
// for attachment and terminal handling.
pub fn fastRun(args: []const [:0]const u8, has_labels: bool) bool {
    var remove = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--rm")) {
            remove = true;
        } else if (std.mem.eql(u8, arg, "--secret")) {
            return true;
        } else if (std.mem.eql(u8, arg, "--pull") and i + 1 < args.len) {
            i += 1;
        } else if (std.mem.eql(u8, arg, "--network") and i + 1 < args.len and std.mem.eql(u8, args[i + 1], "none")) {
            i += 1;
        } else if (std.mem.eql(u8, arg, "--network=none")) {
            continue;
        } else return remove and !has_labels and !std.mem.startsWith(u8, arg, "-");
    }
    return true;
}

test "native foreground run preserves option-like command arguments" {
    try std.testing.expect(fastRun(&.{ "--rm", "alpine", "echo", "-d" }, false));
    try std.testing.expect(!fastRun(&.{ "--rm", "-d", "alpine" }, false));
    try std.testing.expect(!fastRun(&.{"alpine"}, false));
    try std.testing.expect(fastRun(&.{ "--rm", "--pull", "never", "alpine" }, false));
    try std.testing.expect(!fastRun(&.{ "--pull", "always", "-d", "alpine" }, false));
    try std.testing.expect(!fastRun(&.{ "--rm", "alpine" }, true));
    try std.testing.expect(fastRun(&.{ "--rm", "--secret", "id=probe,env=PROBE", "alpine" }, true));
    try std.testing.expect(!supports("context"));
}

const registry = @import("registry.zig");
const client = @import("../client.zig");
const fmt = std.fmt.allocPrint;
const eq = std.mem.eql;
const A = std.mem.Allocator;
const c = @import("c");
fn convert(a: A, args: []const [:0]const u8) ![]const Str {
    const list = try a.alloc(Str, args.len);
    for (list, args) |*d, s| d.* = s;
    return list;
}
pub fn config(a: A, env: std.process.Environ, args: []const [:0]const u8) !void {
    return registry.run(a, env, "", try convert(a, args));
}
pub fn pull(path: Str, image: Str, route: Str, env: std.process.Environ) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    return registry.run(arena.allocator(), env, path, &.{ "pull", image, route });
}
pub fn validateName(name: Str) !void {
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return error.InvalidName;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return error.InvalidName;
}
pub fn run(a: A, env: std.process.Environ, invocation: @import("../compat/docker.zig"), metadata: @import("../compat/docker.zig").ProcessMetadata) !void {
    if (invocation.target == .pull) return pullImages(a, env, invocation.args[1..]);
    const path = try socketPath(a, env);
    const list = try convert(a, invocation.args);
    const r = try a.create(client.Response);
    r.* = .{};
    switch (invocation.target) {
        .inspect, .info, .version, .@"container inspect", .@"image inspect", .@"network inspect", .@"volume inspect" => try @import("inspect.zig").run(a, path, r, list),
        .attach => std.process.exit(try @import("process.zig").attach(a, path, invocation.attachment.?, r)),
        .run, .create, .exec => std.process.exit(try @import("process.zig").run(a, env, path, list, r, metadata)),
        inline .ps, .images => |cmd| try status(cmd, a, path, invocation.args[1..]),
        .logs => try logs(a, path, list[1..], r),
        .cp => {
            var names: std.ArrayList([:0]const u8) = .empty;
            const options = try @import("../compat/parser.zig").Docker.parse(
                .cp,
                a,
                invocation.args[1..],
                &names,
            );
            var threaded = std.Io.Threaded.init(a, .{ .environ = env });
            defer threaded.deinit();
            try @import("archive.zig").copy(
                a,
                threaded.io(),
                path,
                try convert(a, names.items),
                r,
                .{ .preserve_owner = options.archive orelse false, .follow_link = options.@"follow-link" orelse false },
            );
        },
        .start => {
            if (invocation.start_attachment) |attachment|
                std.process.exit(try @import("process.zig").startAttached(a, path, attachment, r));
            try startDetached(a, path, invocation.args[1..], r);
        },
        .rm => try removeContainers(a, path, invocation.args[1..], r),
        .wait => try waitContainers(a, path, list[1..], r),
        .stop, .restart, .pause, .unpause, .kill => try lifecycle(a, path, list, r),
        else => try @import("resources.zig").run(a, env, path, list, r),
    }
}

fn socketPath(a: A, env: std.process.Environ) !Str {
    const host = env.getPosix("DOCKER_HOST") orelse try @import("local.zig").manage(a, env, .start);
    if (!std.mem.startsWith(u8, host, "unix:///")) return error.ExpectedWickSocket;
    return host[7..];
}

fn pullImages(a: A, env: std.process.Environ, args: []const [:0]const u8) !void {
    var images: std.ArrayList([:0]const u8) = .empty;
    const options = try @import("../compat/parser.zig").Docker.parse(.pull, a, args, &images);
    const platform = options.platform orelse env.getPosix("DOCKER_DEFAULT_PLATFORM") orelse "";
    const quiet = options.quiet orelse false;
    try @import("../images/image.zig").validatePullPlatform(platform);
    if (images.items.len == 0) return error.MissingImage;
    const path = try socketPath(a, env);
    const response = try a.create(client.Response);
    response.* = .{};
    for (images.items) |image| {
        const progress = @import("../progress/report.zig");
        const task = if (!quiet and progress.rich()) progress.start("image", image, 1) else null;
        const previous = progress.suppress_progress;
        progress.suppress_progress = previous or quiet;
        defer progress.suppress_progress = previous;
        errdefer if (task) |t| t.fail(error.PullFailed);
        try client.pullPlatform(path, image, platform, response, env);
        if (task) |t| t.done() else {
            if (quiet) {
                const ref = try @import("../images/reference.zig").Ref.parseName(image);
                const registry_prefix = if (ref.gitlab()) "" else "docker.io/";
                const label = try fmt(a, "{s}{s}{s}{c}{s}\n", .{
                    registry_prefix,                         ref.prefix(), ref.name,
                    @as(u8, if (ref.pinned()) '@' else ':'), ref.tag,
                });
                try client.writeAll(1, label);
            } else try client.writeAll(1, try fmt(a, "{s}\n", .{image}));
        }
    }
}

// Docker CLI v29.10.2 cli/command/container/{start,stop,restart,kill,pause,unpause,rm,wait}.go.
// Managed requests are sequential so each target can finish its lifecycle
// transition before the next one is admitted. Preserve the first failure
// for the command status and report each failed target.
const TargetFailures = struct {
    first: ?anyerror = null,

    fn record(self: *TargetFailures, name: Str, failure: anyerror, http_status: u16) void {
        if (self.first == null) self.first = failure;
        if (failure == error.RequestRejected) {
            std.log.err("container {s}: HTTP {d}", .{ name, http_status });
        } else {
            std.log.err("container {s}: {s}", .{ name, @errorName(failure) });
        }
    }

    fn finish(self: TargetFailures) !void {
        if (self.first) |failure| return failure;
    }
};

fn removeTarget(name: Str, link: bool) !Str {
    const target = std.mem.trim(u8, name, "/");
    if (link) {
        var parts = std.mem.splitScalar(u8, target, '/');
        while (parts.next()) |part| try validateName(part);
    } else try validateName(target);
    return target;
}

// Docker CLI v29.10.2 container/rm.go and Engine v1.52 ContainerDelete.
fn removeContainers(a: A, path: Str, args: []const [:0]const u8, r: *client.Response) !void {
    var names: std.ArrayList([:0]const u8) = .empty;
    const options = try @import("../compat/parser.zig").Docker.parse(.rm, a, args, &names);
    if (names.items.len == 0) return error.MissingTarget;
    const link = options.link orelse false;
    const force = options.force orelse false;
    const base_query: Str = if (link)
        (if (force) "?force=1&link=1" else "?link=1")
    else if (force) "?force=1" else "";
    const volumes = options.volumes orelse false;
    const query = if (volumes)
        try fmt(a, "{s}{s}v=1", .{ base_query, if (base_query.len == 0) "?" else "&" })
    else
        base_query;
    var failures: TargetFailures = .{};
    for (names.items) |name| {
        const target = removeTarget(name, link) catch |err| {
            failures.record(name, err, 0);
            continue;
        };
        const route = try fmt(a, "/containers/{s}{s}", .{ target, query });
        _ = r.request(path, "DELETE", route, 204) catch |err| {
            if (force and err == error.RequestRejected and r.status == 404) continue;
            failures.record(name, err, r.status);
            continue;
        };
        try client.writeAll(1, try fmt(a, "{s}\n", .{name}));
    }
    try failures.finish();
}

// Docker CLI v29.10.2 container/start.go RunStart and Moby client ContainerStart.
pub fn startAction(a: A, options: struct { checkpoint: Str, checkpoint_dir: Str }) !Str {
    const encode = @import("util.zig").encode;
    if (options.checkpoint.len == 0) {
        if (options.checkpoint_dir.len == 0) return "/start";
        return fmt(a, "/start?checkpoint-dir={s}", .{try encode(a, options.checkpoint_dir)});
    }
    const checkpoint = try encode(a, options.checkpoint);
    if (options.checkpoint_dir.len == 0) {
        return fmt(a, "/start?checkpoint={s}", .{checkpoint});
    }
    return fmt(a, "/start?checkpoint={s}&checkpoint-dir={s}", .{
        checkpoint, try encode(a, options.checkpoint_dir),
    });
}

fn startDetached(a: A, path: Str, args: []const [:0]const u8, r: *client.Response) !void {
    var names: std.ArrayList([:0]const u8) = .empty;
    const options = try @import("../compat/parser.zig").Docker.parse(.start, a, args, &names);
    if (names.items.len == 0) return error.MissingTarget;
    const checkpoint = options.checkpoint orelse "";
    const action = try startAction(a, .{
        .checkpoint = checkpoint,
        // Docker passes default start options when no checkpoint is requested.
        .checkpoint_dir = if (checkpoint.len == 0) "" else options.@"checkpoint-dir" orelse "",
    });
    var failures: TargetFailures = .{};
    for (names.items) |name| {
        validateName(name) catch |err| {
            failures.record(name, err, 0);
            continue;
        };
        const route = try fmt(a, "/containers/{s}{s}", .{ name, action });
        _ = r.request(path, "POST", route, 204) catch |err| blk: {
            // ContainerStart also reports an already running container with 304.
            if (err == error.RequestRejected and r.status == 304) break :blk "";
            failures.record(name, err, r.status);
            continue;
        };
        if (checkpoint.len == 0) try client.writeAll(1, try fmt(a, "{s}\n", .{name}));
    }
    try failures.finish();
}

fn lifecycle(a: A, path: Str, args: []const Str, r: *client.Response) !void {
    // A stop or restart can spend the full managed grace period before
    // the engine replies. Keep the normal response budget for cleanup.
    if (eq(u8, args[0], "stop") or eq(u8, args[0], "restart")) {
        r.receive_timeout_s +|= @import("../transport/protocol.zig").grace_max_s;
    }
    var query: Str = "";
    var signal: ?Str = null;
    var names: std.ArrayList(Str) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(u8, arg, "-s") or eq(u8, arg, "--signal")) {
            i += 1;
            if (i == args.len) return error.MissingValue;
            _ = try @import("../transport/protocol.zig").Lifecycle.parseSignal(args[i]);
            signal = args[i];
            continue;
        }
        if (eq(u8, arg, "-t") or eq(u8, arg, "--time") or eq(u8, arg, "--timeout")) {
            i += 1;
            if (i == args.len) return error.MissingValue;
            query = try fmt(a, "?t={d}", .{try std.fmt.parseInt(u32, args[i], 10)});
            continue;
        }
        try names.append(a, arg);
    }
    if (names.items.len == 0) return error.MissingTarget;
    if (signal) |value| query = try fmt(a, "{s}{c}signal={s}", .{ query, @as(u8, if (query.len == 0) '?' else '&'), value });
    var failures: TargetFailures = .{};
    for (names.items) |name| {
        validateName(name) catch |err| {
            failures.record(name, err, 0);
            continue;
        };
        const route = try fmt(a, "/containers/{s}/{s}{s}", .{ name, args[0], query });
        _ = r.request(path, "POST", route, 204) catch |err| blk: {
            if (err == error.RequestRejected and eq(u8, args[0], "stop") and r.status == 304)
                break :blk "";
            failures.record(name, err, r.status);
            continue;
        };
        try client.writeAll(1, try fmt(a, "{s}\n", .{name}));
    }
    try failures.finish();
}

// Docker CLI v29.10.2 cli/command/container/wait.go runWait.
fn waitContainers(a: A, path: Str, names: []const Str, response: *client.Response) !void {
    if (names.len == 0) return error.MissingTarget;
    // Wait has no client-side deadline. Each response is read and closed
    // before subscribing to the next target, preserving argument order.
    response.receive_timeout_s = 0;
    var failures: TargetFailures = .{};
    for (names) |name| {
        const code = waitContainer(a, path, name, response) catch |err| {
            failures.record(name, err, response.status);
            continue;
        };
        try client.writeAll(1, try fmt(a, "{d}\n", .{code}));
    }
    try failures.finish();
}

fn waitContainer(a: A, path: Str, name: Str, response: *client.Response) !i64 {
    response.status = 0;
    try validateName(name);
    const route = try fmt(a, "/containers/{s}/wait", .{name});
    const body = try response.request(path, "POST", route, 200);
    const result = try std.json.parseFromSliceLeaky(struct { StatusCode: i64 }, a, body, .{
        .ignore_unknown_fields = true,
    });
    return result.StatusCode;
}

fn listTemplate(command: schema.Command, quiet: bool, requested: ?Str) !?Str {
    if (!quiet) return requested;
    const template = requested orelse return null;
    if (template.len == 0) return null;
    if (command == .ps) try client.writeAll(
        2,
        "WARNING: Ignoring custom format, because both --format and --quiet are set.\n",
    );
    return if (eq(u8, template, "table")) null else template;
}

fn status(comptime command: schema.Command, a: A, path: Str, args: []const [:0]const u8) !void {
    var names: std.ArrayList([:0]const u8) = .empty;
    const options = try @import("../compat/parser.zig").Docker.parse(command, a, args, &names);
    if (names.items.len != 0) return error.InvalidListOption;
    const all = options.all orelse false;
    const quiet = options.quiet orelse false;
    const full = options.@"no-trunc" orelse false;
    const template = try listTemplate(command, quiet, options.format);
    var filters: std.json.ObjectMap = .empty;
    for (options.filter.items) |value| {
        const key = std.mem.sliceTo(value, '=');
        if (key.len == 0 or key.len == value.len) return error.InvalidFilter;
        const item = try filters.getOrPut(a, key);
        if (!item.found_existing) item.value_ptr.* = .{ .object = .empty };
        try item.value_ptr.object.put(a, value[key.len + 1 ..], .{ .bool = true });
    }
    const images = command == .images;
    const r = try a.create(client.Response);
    r.* = .{};
    var route: Str = if (images) "/images/json" else if (all) "/containers/json?all=1" else "/containers/json";
    // docker/cli v29.10.2 container/list.go and Moby client/container_list.go
    // send ContainerList.limit only for positive counts.
    var last: i64 = if (images) 0 else options.last orelse -1;
    if (!images) {
        // The latest flag supplies a count only when last retains its default.
        if ((options.latest orelse false) and last == -1) last = 1;
    }
    if (last > 0) {
        route = try fmt(a, "{s}{s}limit={d}", .{ route, if (all) "&" else "?", last });
    }
    const size = if (images) false else options.size orelse
        (!quiet and std.mem.indexOf(u8, template orelse "", "{{.Size}}") != null);
    if (size) {
        const separator = if (std.mem.indexOfScalar(u8, route, '?') != null) "&" else "?";
        route = try fmt(a, "{s}{s}size=1", .{ route, separator });
    }
    if (filters.count() != 0) {
        const json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = filters }, .{});
        var out: std.Io.Writer.Allocating = .init(a);
        const separator = if (std.mem.indexOfScalar(u8, route, '?') != null) "&" else "?";
        try out.writer.print("{s}{s}filters=", .{ route, separator });
        for (json) |ch| try out.writer.print("%{X:0>2}", .{ch});
        route = out.written();
    }
    const data = try r.request(path, "GET", route, 200);
    const show_digests = if (images) options.digests orelse false else false;
    if (images and (quiet or show_digests or
        std.mem.indexOf(u8, template orelse "", "{{.Digest}}") != null))
    {
        return imageDigests(a, data, quiet, full, template, show_digests);
    }
    return renderRows(a, data, images, quiet, full, template, size);
}

// Docker CLI v29.10.2 cli/command/formatter/image.go, imageFormatTaggedAndDigest.
// A tag and a digest pair only within a repository. The config ID is independent.
const DigestRow = struct {
    id: Str,
    repository: Str = "<none>",
    tag: Str = "<none>",
    digest: Str = "<none>",

    fn write(row: DigestRow, out: *std.Io.Writer, pattern: Str) !void {
        var rest = pattern;
        while (std.mem.indexOf(u8, rest, "{{")) |start| {
            try out.writeAll(rest[0..start]);
            rest = rest[start..];
            const fields = [_]Str{ "{{.Repository}}", "{{.Tag}}", "{{.Digest}}", "{{.ID}}" };
            for (fields, [_]Str{ row.repository, row.tag, row.digest, row.id }) |field, value| {
                if (std.mem.cutPrefix(u8, rest, field)) |tail| {
                    try out.writeAll(value);
                    rest = tail;
                    break;
                }
            } else return error.UnsupportedFormat;
        }
        try out.writeAll(rest);
        try out.writeByte('\n');
    }
};

fn imageDigests(
    a: A,
    data: Str,
    quiet: bool,
    full: bool,
    template: ?Str,
    show_digests: bool,
) !void {
    const Summary = struct {
        Id: Str,
        RepoTags: ?[]const Str = null,
        RepoDigests: ?[]const Str = null,
    };
    const rows = try std.json.parseFromSliceLeaky([]Summary, a, data, .{
        .ignore_unknown_fields = true,
    });
    const pattern = template orelse if (quiet)
        "{{.ID}}"
    else
        "{{.Repository}}  {{.Tag}}  {{.Digest}}  {{.ID}}";
    var out = std.Io.Writer.fixed(try a.alloc(u8, 1024 * 1024));
    if (!quiet and template == null) try out.writeAll("REPOSITORY  TAG  DIGEST  IMAGE ID\n");
    for (rows) |row| {
        const raw = std.mem.cutPrefix(u8, row.Id, "sha256:") orelse row.Id;
        const id = if (full) row.Id else raw[0..@min(raw.len, 12)];
        const tags = row.RepoTags orelse &.{};
        const digests = row.RepoDigests orelse &.{};
        if (tags.len > 512 or digests.len > 512) return error.TooManyImages;
        var matched: [512]bool = @splat(false);
        var line = DigestRow{ .id = id };
        if (tags.len + digests.len == 0) try line.write(&out, pattern);
        for (tags) |tag| {
            const colon = std.mem.lastIndexOfScalar(u8, tag, ':') orelse
                return error.InvalidReference;
            line = .{ .id = id, .repository = tag[0..colon], .tag = tag[colon + 1 ..] };
            var found = false;
            for (digests, 0..) |digest, i| {
                const repo = std.mem.sliceTo(digest, '@');
                if (!eq(u8, repo, line.repository) or repo.len == digest.len) continue;
                line.digest = digest[repo.len + 1 ..];
                try line.write(&out, pattern);
                matched[i] = true;
                found = true;
            }
            if (!found) try line.write(&out, pattern);
        }
        for (digests, matched[0..digests.len]) |digest, used| {
            if (used) continue;
            const repo = std.mem.sliceTo(digest, '@');
            if (repo.len == digest.len) return error.InvalidReference;
            line = .{
                .id = id,
                .repository = repo,
                .digest = if (show_digests) digest[repo.len + 1 ..] else "",
            };
            try line.write(&out, pattern);
        }
    }
    try client.writeAll(1, out.buffered());
}

const ListPort = @import("../network/publish.zig").ListPort;

// Docker CLI v29.10.2 cli/command/formatter/container.go DisplayablePorts.
const PortGroup = struct {
    ip: Str,
    kind: Str,
    first: u16,
    last: u16,
};

fn lessPort(_: void, left: ListPort, right: ListPort) bool {
    if (left.PrivatePort != right.PrivatePort) return left.PrivatePort < right.PrivatePort;
    const left_ip = if (left.PublicPort == 0) "" else left.IP;
    const right_ip = if (right.PublicPort == 0) "" else right.IP;
    const order = std.mem.order(u8, left_ip, right_ip);
    if (order != .eq) return order == .lt;
    if (left.PublicPort != right.PublicPort) return left.PublicPort < right.PublicPort;
    return std.mem.order(u8, left.Type, right.Type) == .lt;
}

fn portSeparator(out: *std.Io.Writer, emitted: *bool) !void {
    if (emitted.*) try out.writeAll(", ");
    emitted.* = true;
}

fn writePortRange(out: *std.Io.Writer, group: PortGroup) !void {
    try out.print("{d}", .{group.first});
    if (group.first != group.last) try out.print("-{d}", .{group.last});
}

fn writePortGroup(out: *std.Io.Writer, group: PortGroup, emitted: *bool) !void {
    try portSeparator(out, emitted);
    if (group.ip.len != 0) {
        try out.print("{s}:", .{group.ip});
        try writePortRange(out, group);
        try out.writeAll("->");
    }
    try writePortRange(out, group);
    try out.print("/{s}", .{group.kind});
}

fn formatPorts(a: A, out: *std.Io.Writer, ports: []const ListPort) !void {
    const ordered = try a.dupe(ListPort, ports);
    defer a.free(ordered);
    std.mem.sort(ListPort, ordered, {}, lessPort);
    const groups = try a.alloc(PortGroup, ports.len);
    defer a.free(groups);
    var count: usize = 0;
    var emitted = false;
    for (ordered) |port| {
        if (port.PublicPort != 0 and port.PublicPort != port.PrivatePort) continue;
        const ip = if (port.PublicPort == 0) "" else port.IP;
        const group = PortGroup{
            .ip = ip,
            .kind = port.Type,
            .first = port.PrivatePort,
            .last = port.PrivatePort,
        };
        for (groups[0..count]) |*previous| {
            if (!eq(u8, previous.ip, ip) or !eq(u8, previous.kind, port.Type)) continue;
            if (@as(u32, previous.last) + 1 == port.PrivatePort) {
                previous.last = port.PrivatePort;
            } else {
                try writePortGroup(out, previous.*, &emitted);
                previous.* = group;
            }
            break;
        } else {
            groups[count] = group;
            count += 1;
        }
    }
    for (groups[0..count]) |group| try writePortGroup(out, group, &emitted);
    for (ordered) |port| {
        if (port.PublicPort == 0 or port.PublicPort == port.PrivatePort) continue;
        try portSeparator(out, &emitted);
        try out.print("{s}:{d}->{d}/{s}", .{ port.IP, port.PublicPort, port.PrivatePort, port.Type });
    }
}

test "ps ports group exposed ranges before dynamic host mappings" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try formatPorts(a, &out.writer, &.{});
    try std.testing.expectEqualStrings("", out.written());
    try formatPorts(a, &out.writer, &.{
        .{ .PublicPort = 51001, .PrivatePort = 8080 },
        .{ .PrivatePort = 53, .Type = "udp" },
        .{ .PrivatePort = 82 },
        .{ .PrivatePort = 80 },
        .{ .PrivatePort = 81 },
    });
    try std.testing.expectEqualStrings("53/udp, 80-82/tcp, 127.0.0.1:51001->8080/tcp", out.written());
}

fn renderRows(a: A, data: Str, images: bool, quiet: bool, full: bool, template: ?Str, size: bool) !void {
    const Row = struct {
        Id: Str,
        Names: []const Str = &.{},
        Image: Str = "",
        Status: Str = "",
        State: Str = "",
        RepoTags: ?[]const Str = null,
        Ports: ?[]const ListPort = null,
        SizeRw: i64 = 0,
        SizeRootFs: i64 = 0,
    };
    const rows = try std.json.parseFromSliceLeaky([]Row, a, data, .{ .ignore_unknown_fields = true });
    var out: std.Io.Writer.Allocating = .init(a);
    if (!quiet and template == null) try out.writer.writeAll(if (images) "IMAGE ID      REPOSITORY:TAG\n" else if (size) "CONTAINER ID  IMAGE  STATUS  PORTS  NAMES  SIZE\n" else "CONTAINER ID  IMAGE  STATUS  PORTS  NAMES\n");
    for (rows) |row| {
        const id = if (!full and std.mem.startsWith(u8, row.Id, "sha256:")) row.Id[7..] else row.Id;
        const short = if (full) id else id[0..@min(id.len, 12)];
        if (template) |pattern| {
            const name = if (row.Names.len == 0) "" else std.mem.trimStart(u8, row.Names[0], "/");
            const fields = [_]Str{ "{{.ID}}", "{{.Names}}", "{{.Image}}", "{{.State}}", "{{.Status}}" };
            var text = pattern;
            for (fields, [_]Str{ short, name, row.Image, row.State, row.Status }) |token, value| {
                text = try std.mem.replaceOwned(u8, a, text, token, value);
            }
            if (!images and std.mem.indexOf(u8, pattern, "{{.Ports}}") != null) {
                var ports: std.Io.Writer.Allocating = .init(a);
                defer ports.deinit();
                try formatPorts(a, &ports.writer, row.Ports orelse &.{});
                text = try std.mem.replaceOwned(u8, a, text, "{{.Ports}}", ports.written());
            }
            if (!images and std.mem.indexOf(u8, pattern, "{{.Size}}") != null) {
                text = try std.mem.replaceOwned(u8, a, text, "{{.Size}}", try listSize(a, row.SizeRw, row.SizeRootFs));
            }
            if (std.mem.indexOf(u8, text, "{{") != null) return error.UnsupportedFormat;
            try out.writer.print("{s}\n", .{text});
            continue;
        }
        try out.writer.writeAll(short);
        if (!quiet) {
            if (images) {
                for (row.RepoTags orelse &.{}) |tag| try out.writer.print("  {s}", .{tag});
            } else {
                try out.writer.print("  {s}  {s}  ", .{ row.Image, row.Status });
                try formatPorts(a, &out.writer, row.Ports orelse &.{});
                try out.writer.print("  {s}", .{if (row.Names.len == 0) "" else std.mem.trimStart(u8, row.Names[0], "/")});
            }
        }
        if (!quiet and size) try out.writer.print("  {s}", .{try listSize(a, row.SizeRw, row.SizeRootFs)});
        try out.writer.writeByte('\n');
    }
    try client.writeAll(1, out.written());
}

// Docker CLI v29.10.2 cli/command/formatter/container.go uses decimal units
// with three significant digits for both the writable and virtual sizes.
pub fn decimalBytes(a: A, bytes: i64) !Str {
    if (bytes < 0) return fmt(a, "{d}B", .{bytes});
    const units = [_]Str{ "B", "kB", "MB", "GB", "TB", "PB", "EB" };
    var value: f64 = @floatFromInt(bytes);
    var index: usize = 0;
    while (index + 1 < units.len and value >= 1000) : (index += 1) value /= 1000;
    if (index == 0) return fmt(a, "{d}B", .{bytes});
    const number = if (value >= 100)
        try fmt(a, "{d:.0}", .{value})
    else if (value >= 10)
        try fmt(a, "{d:.1}", .{value})
    else
        try fmt(a, "{d:.2}", .{value});
    // Go general-format switches to exponent notation at three digits.
    if (eq(u8, number, "1000")) return fmt(a, "1e+03{s}", .{units[index]});
    const trimmed = if (std.mem.indexOfScalar(u8, number, '.') != null)
        std.mem.trimEnd(u8, std.mem.trimEnd(u8, number, "0"), ".")
    else
        number;
    return fmt(a, "{s}{s}", .{ trimmed, units[index] });
}

fn listSize(a: A, writable: i64, root: i64) !Str {
    const written = try decimalBytes(a, writable);
    if (root <= 0) return written;
    return fmt(a, "{s} (virtual {s})", .{ written, try decimalBytes(a, root) });
}

fn logs(a: A, path: Str, args: []const Str, r: *client.Response) !void {
    var name: Str = "";
    var query: Str = "stdout=1&stderr=1";
    var details = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(u8, arg, "-f") or eq(u8, arg, "--follow")) {
            query = try fmt(a, "{s}&follow=1", .{query});
            continue;
        }
        if (eq(u8, arg, "-t") or eq(u8, arg, "--timestamps")) {
            query = try fmt(a, "{s}&timestamps=1", .{query});
            continue;
        }
        if (eq(u8, arg, "--details") or eq(u8, arg, "--details=false")) {
            details = eq(u8, arg, "--details");
            continue;
        }
        const k = std.mem.sliceTo(arg, '=');
        if (eq(u8, k, "--tail") or eq(u8, k, "--since") or eq(u8, k, "--until")) {
            const v = if (arg.len > k.len) arg[k.len + 1 ..] else blk: {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                break :blk args[i];
            };
            query = try fmt(a, "{s}&{s}={s}", .{ query, k[2..], if (eq(u8, k, "--tail")) v else try instant(a, v) });
            continue;
        }
        try validateName(arg);
        if (name.len != 0) return error.InvalidName;
        name = arg;
    }
    if (name.len == 0) return error.MissingTarget;
    // Docker CLI v29.10.2 cli/command/container/logs.go forwards ShowDetails.
    if (details) query = try fmt(a, "{s}&details=1", .{query});
    const route = try fmt(a, "/containers/{s}/logs?{s}", .{ name, query });
    const fd = try r.open(path, "GET", route, "", 200);
    defer _ = c.close(fd);
    const stream = @import("../compose/stream.zig");
    var decoder = stream.Decoder{ .raw = r.raw };
    try decoder.feed(r.data[0..r.len]);
    try stream.duplex(fd, &decoder, null, false, r);
}

pub fn instant(a: A, v: Str) !Str {
    if (v.len == 0) return error.MissingValue;
    if (v.len == 20 and v[19] == 'Z') {
        var tm = std.mem.zeroes(c.struct_tm);
        const end = c.strptime((try std.fmt.allocPrintSentinel(a, "{s}", .{v}, 0)).ptr, "%Y-%m-%dT%H:%M:%SZ", &tm);
        if (end == null or end[0] != 0) return error.InvalidTime;
        return fmt(a, "{d}", .{c.timegm(&tm)});
    }
    const scale: u64 = switch (v[v.len - 1]) {
        'm' => 60,
        's' => 1,
        'h' => 3600,
        else => return v,
    };
    const seconds = try std.math.mul(u64, scale, try std.fmt.parseInt(u64, v[0 .. v.len - 1], 10));
    return fmt(a, "{d}", .{c.clock_gettime_nsec_np(c.CLOCK_REALTIME) / std.time.ns_per_s -| seconds});
}
