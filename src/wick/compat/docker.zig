// Adapt Docker CLI v29.10.2 Cobra paths to Wick's existing argv handlers.
// The invocation arena owns the canonical argv. Values borrow original argv.
const std = @import("std");
const schema = @import("flags.zig");
const Scanner = @import("parser.zig").Docker;
const Str = []const u8;
const Text = [:0]const u8;
const hosts = @import("../network/extra_hosts.zig");
const kv = @import("../runtime/kv_file.zig");
const RestartPolicy = @import("../container/restart.zig");
const Annotations = @import("../container/Annotations.zig");
const HealthOptions = @import("health_options.zig");
const DNSOptions = @import("dns_options.zig");
const DNSConfig = @import("../network/dns_config.zig").Config;
const HealthConfig = @import("../container/health.zig").Config;
const Exposed = @import("../network/exposed.zig").Set;
const Args = []const Text;
const Invocation = @This();

handler: schema.Handler,
target: schema.Command,
args: Args,
environment: kv.Input = .{},
labels: kv.Input = .{},
annotations: std.json.ObjectMap = .empty,
create_streams: ?CreateStreams = null,
extra_hosts: []const Str = &.{},
restart_policy: RestartPolicy = .{},
stop_timeout_s: ?u8 = null,
healthcheck: ?HealthConfig = null,
exposed: Exposed = .{},
publish_all: bool = false,
dns: DNSConfig = .{},
start_attachment: ?StartAttachment = null,
attachment: ?Attachment = null,
cidfile: Str = "",
quiet_pull: bool = false,
detach_keys: Str = "",
run_sig_proxy: bool = true,

pub const Attachment = struct {
    target: Str,
    interactive: bool,
    keys: Str,
    sig_proxy: bool = false,
};

pub const StartAttachment = struct {
    target: Str,
    interactive: bool,
    keys: Str,
    checkpoint: Str,
    checkpoint_dir: Str,
};

// Docker CLI v29.10.2 container/opts.go validateAttach and parse.
pub const CreateStreams = struct {
    stdin: bool = false,
    stdout: bool = false,
    stderr: bool = false,

    fn add(self: *CreateStreams, value: Str) !void {
        if (std.ascii.eqlIgnoreCase(value, "stdin")) {
            self.stdin = true;
        } else if (std.ascii.eqlIgnoreCase(value, "stdout")) {
            self.stdout = true;
        } else if (std.ascii.eqlIgnoreCase(value, "stderr")) {
            self.stderr = true;
        } else return error.InvalidAttachStream;
    }
};

pub const ProcessMetadata = struct {
    environment: std.ArrayList(Str),
    labels: std.json.ObjectMap,
    annotations: std.json.ObjectMap,
    create_streams: ?CreateStreams,
    extra_hosts: []const Str,
    restart_policy: RestartPolicy,
    stop_timeout_s: ?u8 = null,
    healthcheck: ?HealthConfig = null,
    exposed: Exposed = .{},
    publish_all: bool = false,
    dns: DNSConfig = .{},
    cidfile: Str,
    quiet_pull: bool = false,
    detach_keys: Str,
    run_sig_proxy: bool,
};

pub fn resolveMetadata(self: Invocation, arena: std.mem.Allocator, env: std.process.Environ) !ProcessMetadata {
    return .{
        .environment = try kv.resolve(arena, env, self.environment),
        .labels = try kv.resolveLabels(arena, self.labels),
        .annotations = self.annotations,
        .create_streams = self.create_streams,
        .extra_hosts = self.extra_hosts,
        .restart_policy = self.restart_policy,
        .stop_timeout_s = self.stop_timeout_s,
        .healthcheck = self.healthcheck,
        .exposed = self.exposed,
        .publish_all = self.publish_all,
        .dns = self.dns,
        .cidfile = self.cidfile,
        .quiet_pull = self.quiet_pull,
        .detach_keys = self.detach_keys,
        .run_sig_proxy = self.run_sig_proxy,
    };
}

pub fn parse(arena: std.mem.Allocator, args: Args) !Invocation {
    return parseReporting(arena, args, null);
}

const MetadataOptions = struct {
    environment: kv.Input = .{},
    labels: kv.Input = .{},
    health: HealthOptions = .{},
    dns: DNSOptions = .{},
    exposed: Exposed = .{},
    publish_all: bool = false,
};

pub fn parseReporting(arena: std.mem.Allocator, args: Args, diagnostic: ?*@import("Diagnostic.zig")) !Invocation {
    const matched = try Scanner.resolve(.global, args, diagnostic);
    if (matched.handler == .unsupported) try Scanner.reject(matched, diagnostic);
    const target = schema.tables[@backingInt(matched.command)].target;
    // Buildx accepts a superset of the legacy Docker build options.
    if (matched.handler == .build) return .{ .handler = .build, .target = target, .args = args[args.len - matched.rest.len - 1 ..] };
    var argv: std.ArrayList(Text) = .empty;
    try appendCommand(arena, &argv, target);

    var scanner = Scanner.init(matched.command, matched.rest).reportTo(diagnostic);
    var pull_index: ?usize = null;
    var cidfile: Str = "";
    var quiet_pull = false;
    var process_keys: Str = "";
    var run_sig_proxy = true;
    var metadata = MetadataOptions{};
    var annotations: std.json.ObjectMap = .empty;
    var create_streams: ?CreateStreams = null;
    var extra_hosts: std.ArrayList(Str) = .empty;
    var restart_text: Str = "no";
    var stop_timeout_s: ?i64 = null;
    var auto_remove = false;
    var tty = false;
    var detached = false;
    while (try scanner.next()) |token| {
        if (token.id) |id| {
            if (try collectMetadata(arena, target, id, token.value, &metadata)) continue;
            if (id == .annotation) {
                try Annotations.append(arena, &annotations, token.value);
                continue;
            }
            if (try collectCreateStream(target, id, token.value, &create_streams, &detached))
                continue;
            if (id == .@"add-host") {
                try appendHost(arena, &extra_hosts, token.value);
                continue;
            }
            if ((target == .exec or target == .run) and id == .@"detach-keys") {
                process_keys = token.value;
                continue;
            }
            if (target == .run and id == .@"sig-proxy") {
                run_sig_proxy = std.mem.eql(u8, token.value, "true");
                continue;
            }
            if (id == .quiet and (target == .run or target == .create)) {
                quiet_pull = std.mem.eql(u8, token.value, "true");
                continue;
            }
            if (id == .cidfile) {
                cidfile = token.value;
                continue;
            }
            if (id == .@"stop-timeout") {
                stop_timeout_s = try @import("../container/stop_timeout.zig").decimal(token.value);
                continue;
            }
            if (id == .restart) {
                restart_text = token.value;
                continue;
            }
            if (id == .rm) auto_remove = true;
            if (id == .tty) tty = std.mem.eql(u8, token.value, "true");
            try appendFlag(arena, &argv, &pull_index, .{
                .target = target,
                .id = id,
                .boolean = token.boolean,
                .value = token.value,
            });
        } else {
            // Never reinterpret a literal after -- as a handler flag.
            if (token.value.len > 1 and token.value[0] == '-') return error.Usage;
            try argv.append(arena, token.value);
            if (!scanner.table.interspersed) {
                try argv.appendSlice(arena, scanner.rest);
                break;
            }
        }
    }
    try validateCreateOptions(annotations, pull_index, argv.items, .{ .detached = detached, .streams = create_streams });
    const restart_policy = try parseRestartPolicy(restart_text, .{
        .auto_remove = auto_remove,
        .tty = tty,
    });
    if (extra_hosts.items.len != 0) {
        // The engine checks whether the chosen network provides a gateway.
        var scratch: [hosts.bytes_max]u8 = undefined;
        _ = try hosts.render(extra_hosts.items, true, &scratch);
    }
    return .{
        .handler = matched.handler,
        .target = target,
        .args = argv.items,
        .environment = metadata.environment,
        .labels = metadata.labels,
        .annotations = annotations,
        .create_streams = create_streams,
        .extra_hosts = extra_hosts.items,
        .restart_policy = restart_policy,
        .stop_timeout_s = if (stop_timeout_s) |seconds|
            try @import("../container/stop_timeout.zig").validate(seconds)
        else
            null,
        .healthcheck = try metadata.health.config(arena),
        .exposed = metadata.exposed,
        .publish_all = metadata.publish_all,
        .dns = try metadata.dns.config(),
        .cidfile = cidfile,
        .quiet_pull = quiet_pull,
        .run_sig_proxy = run_sig_proxy,
        .detach_keys = if (target == .exec or target == .run)
            try @import("../runtime/detach_keys.zig").parse(arena, process_keys)
        else
            "",
        .start_attachment = try startAttachment(arena, target, argv.items[1..]),
        .attachment = try attachmentOptions(arena, target, argv.items[1..]),
    };
}

fn appendFlag(
    arena: std.mem.Allocator,
    argv: *std.ArrayList(Text),
    pull_index: *?usize,
    option: struct { target: schema.Command, id: schema.Flag, boolean: bool, value: Text },
) !void {
    const id = option.id;
    const value = option.value;
    if (id == .pull and (option.target == .run or option.target == .create)) {
        if (pull_index.*) |index| {
            argv.items[index] = value;
            return;
        }
        pull_index.* = argv.items.len + 1;
    }
    if (id == .@"blkio-weight") {
        _ = @import("../container/Limits.zig").blkioWeight(value) catch return error.Usage;
    }
    if (option.boolean and std.mem.eql(u8, value, "false")) {
        try argv.append(arena, try std.fmt.allocPrintSentinel(
            arena,
            "--{s}=false",
            .{@tagName(id)},
            0,
        ));
        return;
    }
    try argv.append(arena, try std.fmt.allocPrintSentinel(arena, "--{s}", .{@tagName(id)}, 0));
    if (!option.boolean) try argv.append(arena, value);
}

fn parseRestartPolicy(text: Str, options: struct { auto_remove: bool, tty: bool }) !RestartPolicy {
    const policy = try RestartPolicy.parseDocker(text);
    if (policy.mode != .no and (options.auto_remove or options.tty))
        return error.RestartRequiresPersistentContainer;
    return policy;
}

fn appendCommand(arena: std.mem.Allocator, argv: *std.ArrayList(Text), target: schema.Command) !void {
    const path = @tagName(target);
    if (std.mem.findScalar(u8, path, ' ')) |space| {
        try argv.append(arena, try arena.dupeSentinel(u8, path[0..space], 0));
        try argv.append(arena, path[space + 1 ..]);
    } else try argv.append(arena, path);
}

fn collectCreateStream(
    target: schema.Command,
    id: schema.Flag,
    value: Str,
    streams: *?CreateStreams,
    detached: *bool,
) !bool {
    if (target == .run and id == .detach) detached.* = !std.mem.eql(u8, value, "false");
    if ((target != .create and target != .run) or id != .attach) return false;
    if (streams.* == null) streams.* = .{};
    try streams.*.?.add(value);
    return true;
}

fn validateCreateOptions(
    annotations: std.json.ObjectMap,
    pull_index: ?usize,
    argv: Args,
    attachment: struct { detached: bool, streams: ?CreateStreams },
) !void {
    if (attachment.detached and attachment.streams != null) return error.ConflictingAttachAndDetach;
    try Annotations.validate(annotations);
    if (pull_index) |index| {
        _ = try @import("../runtime/pull_policy.zig").Policy.parse(argv[index]);
    }
}

fn attachmentOptions(arena: std.mem.Allocator, target: schema.Command, args: Args) !?Attachment {
    if (target != .attach) return null;
    var names: std.ArrayList(Text) = .empty;
    const options = try Scanner.parse(.attach, arena, args, &names);
    if (names.items.len != 1) return error.ExpectedContainer;
    return .{
        .target = names.items[0],
        .interactive = !(options.@"no-stdin" orelse false),
        .sig_proxy = options.@"sig-proxy" orelse true,
        .keys = try @import("../runtime/detach_keys.zig").parse(
            arena,
            options.@"detach-keys" orelse "",
        ),
    };
}

// Docker CLI v29.10.2 cli/command/container/start.go RunStart.
// Either attachment flag requires exactly one target, and -i also
// attaches stdout and stderr.
fn startAttachment(arena: std.mem.Allocator, target: schema.Command, args: Args) !?StartAttachment {
    if (target != .start) return null;
    var names: std.ArrayList(Text) = .empty;
    const options = try Scanner.parse(.start, arena, args, &names);
    const interactive = options.interactive orelse false;
    const checkpoint = options.checkpoint orelse "";
    if (checkpoint.len != 0 and names.items.len != 1) return error.ExpectedContainer;
    const keys = try @import("../runtime/detach_keys.zig").parse(arena, options.@"detach-keys" orelse "");
    if (!interactive and !(options.attach orelse false)) return null;
    if (names.items.len != 1) return error.ExpectedContainer;
    return .{
        .target = names.items[0],
        .interactive = interactive,
        .keys = keys,
        .checkpoint = checkpoint,
        .checkpoint_dir = options.@"checkpoint-dir" orelse "",
    };
}

fn collectMetadata(
    arena: std.mem.Allocator,
    target: schema.Command,
    id: schema.Flag,
    value: Str,
    options: *MetadataOptions,
) !bool {
    const environment = &options.environment;
    const labels = &options.labels;
    if (id == .env or id == .@"env-file") {
        if (id == .env) {
            try environment.flags.append(arena, value);
        } else {
            try environment.files.append(arena, value);
        }
        return true;
    }
    if ((target == .run or target == .create) and (id == .label or id == .@"label-file")) {
        if (id == .label) {
            try labels.flags.append(arena, value);
        } else {
            try labels.files.append(arena, value);
        }
        return true;
    }
    if (id == .expose) {
        try options.exposed.addSpec(value);
        return true;
    }
    if (id == .@"publish-all") {
        options.publish_all = std.mem.eql(u8, value, "true");
        return true;
    }
    if (try options.dns.collect(arena, id, value)) return true;
    return options.health.collect(id, value);
}

// Docker CLI v29.10.2 opts/hosts.go ValidateExtraHost: normalize the
// separator and strip address brackets while preserving the supplied IP spelling.
fn appendHost(arena: std.mem.Allocator, entries: *std.ArrayList(Str), value: Str) !void {
    if (entries.items.len == hosts.count_max) return error.TooManyExtraHosts;
    const entry = try hosts.Entry.parse(value);
    if (std.mem.endsWith(u8, value, "[host-gateway]")) return error.InvalidHostAddress;
    try entries.append(arena, try std.fmt.allocPrint(arena, "{s}:{s}", .{ entry.name, entry.address }));
}

test "Docker aliases canonicalize before handler dispatch" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Text{ "ls", "list", "ps" }) |alias| {
        const result = try parse(arena.allocator(), &.{ "container", alias, "-aq", "-fstatus=running" });
        try t.expectEqual(.ps, result.target);
        try t.expectEqualStrings("ps", result.args[0]);
        try t.expectEqualStrings("--all", result.args[1]);
        try t.expectEqualStrings("--quiet", result.args[2]);
        try t.expectEqualStrings("--filter", result.args[3]);
        try t.expectEqualStrings("status=running", result.args[4]);
    }
    const image = try parse(arena.allocator(), &.{ "image", "remove", "-f", "old" });
    try t.expectEqual(.rmi, image.target);
    const ctx = try parse(arena.allocator(), &.{ "context", "list" });
    try t.expectEqual(.offline, ctx.handler);
    try t.expectEqualStrings("ls", ctx.args[1]);
}

test "Docker process arguments never enter the host flag scanner" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try parse(arena.allocator(), &.{
        "container", "run", "-it", "--name=demo", "alpine", "echo", "--gpus", "--", "-d",
    });
    const expected: Args = &.{ "run", "--interactive", "--tty", "--name", "demo", "alpine", "echo", "--gpus", "--", "-d" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |a, b| try t.expectEqualStrings(a, b);
}

test "Docker env file flags are collected only before the process target" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try parse(arena.allocator(), &.{ "container", "exec", "--env-file=first", "-e", "A=x", "--env-file", "second", "app", "echo", "--env-file", "guest" });
    try t.expectEqual(2, result.environment.files.items.len);
    try t.expectEqualStrings("first", result.environment.files.items[0]);
    try t.expectEqualStrings("second", result.environment.files.items[1]);
    try t.expectEqualStrings("A=x", result.environment.flags.items[0]);
    const expected: Args = &.{ "exec", "app", "echo", "--env-file", "guest" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
}

test "Docker container create forwards block IO weight before the image" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try parse(arena.allocator(), &.{
        "container", "create", "--blkio-weight=500", "alpine", "--blkio-weight=guest",
    });
    const expected: Args = &.{ "create", "--blkio-weight", "500", "alpine", "--blkio-weight=guest" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
    try t.expectError(error.NotYetSupported, parse(arena.allocator(), &.{
        "container", "run", "--blkio-weight=500", "alpine",
    }));
    for ([_]Text{ "-1", "65536", "bad" }) |bad| {
        try t.expectError(error.Usage, parse(arena.allocator(), &.{
            "container", "create", "--blkio-weight", bad, "alpine",
        }));
    }
}

test "container create forwards a cgroup parent and preserves guest arguments" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try parse(arena.allocator(), &.{
        "container", "create", "--cgroup-parent=/team/build", "alpine", "--cgroup-parent=guest",
    });
    const expected: Args = &.{ "create", "--cgroup-parent", "/team/build", "alpine", "--cgroup-parent=guest" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
    for ([_]Args{ &.{"run"}, &.{ "container", "run" }, &.{"create"} }) |command| {
        const args = try std.mem.concat(arena.allocator(), Text, &.{
            command, &.{ "--cgroup-parent=team", "alpine", "--cgroup-parent=guest" },
        });
        const routed = try parse(arena.allocator(), args);
        try t.expectEqualStrings("--cgroup-parent", routed.args[1]);
        try t.expectEqualStrings("team", routed.args[2]);
        try t.expectEqualStrings("--cgroup-parent=guest", routed.args[4]);
    }
}

test "Docker build aliases route build options to the shared BuildKit client" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Args{ &.{"build"}, &.{ "image", "build" }, &.{ "builder", "build" } }) |command| {
        const args = try std.mem.concat(arena.allocator(), Text, &.{
            command, &.{ "--cgroup-parent=/ci/build", "--ssh", "default", "." },
        });
        const routed = try parse(arena.allocator(), args);
        try t.expectEqual(.build, routed.handler);
        try t.expectEqualStrings("--cgroup-parent=/ci/build", routed.args[1]);
        try t.expectEqualStrings("--ssh", routed.args[2]);
        try t.expectEqualStrings("default", routed.args[3]);
        try t.expectEqualStrings(".", routed.args[4]);
    }
}

test "Docker run and create validate pull policy before engine startup" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Text{ "missing", "always", "never" }) |policy| {
        const result = try parse(arena.allocator(), &.{ "container", "run", "--pull", policy, "alpine", "--pull=guest" });
        try t.expectEqual(.run, result.target);
        try t.expectEqualStrings(policy, result.args[2]);
        try t.expectEqualStrings("--pull=guest", result.args[4]);
    }
    const repeated = try parse(arena.allocator(), &.{ "create", "--pull=bad", "--pull=", "alpine" });
    try t.expectEqual(4, repeated.args.len);
    try t.expectEqualStrings("", repeated.args[2]);
    for ([_]Args{
        &.{ "run", "--pull=bad", "alpine" },
        &.{ "create", "--pull=Always", "alpine" },
    }) |args| try t.expectError(error.Usage, parse(arena.allocator(), args));
}

test "unregistered commands fail before engine startup and reject invalid syntax" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Args{
        &.{ "run", "--gpus", "all", "alpine" },
        &.{ "swarm", "init" },
        &.{ "stack", "up", "--compose-file", "demo.yml", "demo" },
        &.{ "container", "update", "--memory=128m", "app" },
        &.{ "push", "demo" },
        &.{ "--host", "tcp://example", "ps" },
    }) |args| try t.expectError(error.NotYetSupported, parse(arena.allocator(), args));
    for ([_]Args{
        &.{"unknown"},
        &.{ "network", "bogus" },
        &.{ "context", "ls", "--bogus" },
        &.{ "swarm", "init", "--advertise-addr" },
        &.{ "rm", "--", "--force" },
    }) |args| try t.expectError(error.Usage, parse(arena.allocator(), args));
}

test "Docker diagnostics identify nested commands and rejected flags without values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Diagnostic = @import("Diagnostic.zig");
    for ([_]Args{
        &.{ "container", "update", "--memory=128m", "private" },
        &.{ "run", "--gpus=private", "alpine" },
        &.{ "--host", "private", "ps" },
    }, [_][]const u8{
        "wick container update is not supported yet",
        "wick run does not yet support --gpus",
        "wick does not yet support --host",
    }) |args, expected| {
        var diagnostic = Diagnostic{};
        try t.expectError(error.NotYetSupported, parseReporting(arena.allocator(), args, &diagnostic));
        var buffer: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        try diagnostic.render(&out, false, true);
        try t.expect(std.mem.find(u8, out.buffered(), expected) != null);
        try t.expect(std.mem.find(u8, out.buffered(), "private") == null);
    }
}

test "Docker label files and flags respect the image boundary" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try parse(arena.allocator(), &.{ "container", "create", "-l", "x=explicit", "--label-file=first", "--label-file", "second", "alpine", "echo", "--label-file", "guest" });
    try t.expectEqual(2, result.labels.files.items.len);
    try t.expectEqualStrings("first", result.labels.files.items[0]);
    try t.expectEqualStrings("second", result.labels.files.items[1]);
    try t.expectEqualStrings("x=explicit", result.labels.flags.items[0]);
    const expected: Args = &.{ "create", "alpine", "echo", "--label-file", "guest" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
}

test "Docker add-host normalizes addresses and keeps guest arguments" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try parse(a, &.{ "container", "run", "--add-host", "v4=[192.0.2.1]", "--add-host=v6:[0:0:0:0:0:0:0:1]", "--add-host", "v4:192.0.2.2", "--add-host", "gateway=host-gateway", "alpine", "echo", "--add-host", "guest" });
    const expected_hosts: []const Str = &.{ "v4:192.0.2.1", "v6:0:0:0:0:0:0:0:1", "v4:192.0.2.2", "gateway:host-gateway" };
    try t.expectEqual(expected_hosts.len, result.extra_hosts.len);
    for (expected_hosts, result.extra_hosts) |left, right| try t.expectEqualStrings(left, right);
    const expected: Args = &.{ "run", "alpine", "echo", "--add-host", "guest" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
    try t.expectError(error.InvalidHostName, parse(a, &.{ "create", "--add-host", "a\nb:127.0.0.1", "alpine" }));
    try t.expectError(error.InvalidHostAddress, parse(a, &.{ "create", "--add-host", "a:[host-gateway]", "alpine" }));
}

test "Docker restart policy uses the final flag and validates before engine startup" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try parse(a, &.{ "container", "create", "--restart=invalid", "--restart", "on-failure:3", "alpine", "echo", "--restart=guest" });
    try t.expectEqual(RestartPolicy{ .mode = .@"on-failure", .limit = 3 }, result.restart_policy);
    const expected: Args = &.{ "create", "alpine", "echo", "--restart=guest" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
    try t.expectEqual(RestartPolicy{}, (try parse(a, &.{ "run", "--restart=always", "--restart=", "--rm", "alpine" })).restart_policy);
    try t.expectError(error.InvalidRestartPolicy, parse(a, &.{ "run", "--restart=always:2", "alpine" }));
    try t.expectError(error.RestartRequiresPersistentContainer, parse(a, &.{ "run", "--rm", "--restart=always", "alpine" }));
    try t.expectError(error.RestartRequiresPersistentContainer, parse(a, &.{ "create", "-t", "--restart=unless-stopped", "alpine" }));
    const no_terminal = try parse(a, &.{
        "create", "-t", "--tty=false", "--restart=unless-stopped", "alpine",
    });
    try t.expectEqual(RestartPolicy{ .mode = .@"unless-stopped" }, no_terminal.restart_policy);
}

test "Docker start attachment flags require one target across aliases" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const attached = try parse(a, &.{ "container", "start", "demo", "-ai" });
    try t.expectEqualStrings("demo", attached.start_attachment.?.target);
    try t.expect(attached.start_attachment.?.interactive);
    const output = try parse(a, &.{ "start", "--attach", "demo" });
    try t.expect(!output.start_attachment.?.interactive);
    const input = try parse(a, &.{ "start", "-i", "demo" });
    try t.expect(input.start_attachment.?.interactive);
    try t.expect((try parse(a, &.{ "start", "first", "second" })).start_attachment == null);
    try t.expectError(error.ExpectedContainer, parse(a, &.{ "start", "-a", "first", "second" }));
    try t.expectError(error.ExpectedContainer, parse(a, &.{ "start", "-i" }));
}

test "Docker checkpoint starts allow exactly one container and final flag wins" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const attached = try parse(a, &.{
        "container", "start", "--checkpoint=first", "demo", "-a", "--checkpoint", "final",
    });
    try t.expectEqualStrings("final", attached.start_attachment.?.checkpoint);
    try t.expectError(error.ExpectedContainer, parse(a, &.{
        "start", "--checkpoint=saved", "first", "second",
    }));
    try t.expectError(error.ExpectedContainer, parse(a, &.{ "start", "--checkpoint=saved" }));
    const normal = try parse(a, &.{
        "start", "--checkpoint=saved", "--checkpoint=", "first", "second",
    });
    try t.expect(normal.start_attachment == null);
    const directory = try parse(a, &.{
        "container",        "start",  "-a", "--checkpoint-dir=old", "demo",
        "--checkpoint-dir", "custom",
    });
    try t.expectEqualStrings("", directory.start_attachment.?.checkpoint);
    try t.expectEqualStrings("custom", directory.start_attachment.?.checkpoint_dir);
    const cleared = try parse(a, &.{
        "start", "-i", "--checkpoint-dir=custom", "demo", "--checkpoint-dir=",
    });
    try t.expectEqualStrings("", cleared.start_attachment.?.checkpoint_dir);
    const multiple = try parse(a, &.{
        "start", "--checkpoint-dir=custom", "first", "second",
    });
    try t.expect(multiple.start_attachment == null);
    try t.expectError(error.ExpectedContainer, parse(a, &.{
        "start", "--checkpoint-dir=custom", "--checkpoint=saved", "first", "second",
    }));
}

test "Docker attach keys use the final flag and remain scoped to attach" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const attach = try parse(a, &.{
        "container",  "attach", "--detach-keys=a", "demo", "--detach-keys", "ctrl-b,c",
        "--no-stdin",
    });
    try t.expectEqualStrings("demo", attach.attachment.?.target);
    try t.expectEqualStrings("\x02c", attach.attachment.?.keys);
    try t.expect(!attach.attachment.?.interactive);
    try t.expectError(error.InvalidDetachKeys, parse(a, &.{
        "attach", "--detach-keys=a,", "demo",
    }));
    try t.expectError(error.ExpectedContainer, parse(a, &.{ "attach", "one", "two" }));
    try t.expectEqualStrings("a", (try parse(a, &.{ "run", "--detach-keys=a", "alpine" })).detach_keys);
    try t.expectEqualStrings("\x01", (try parse(a, &.{ "container", "start", "-ai", "--detach-keys=ctrl-a", "demo" })).start_attachment.?.keys);
    try t.expectError(error.InvalidDetachKeys, parse(a, &.{ "start", "--detach-keys=a,", "demo" }));
}

test "Docker attach signal proxy defaults on and the final boolean wins" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    try t.expect((try parse(a, &.{ "attach", "demo" })).attachment.?.sig_proxy);
    try t.expect((try parse(a, &.{
        "container", "attach", "--sig-proxy", "demo",
    })).attachment.?.sig_proxy);
    try t.expect(!(try parse(a, &.{
        "container", "attach", "demo", "--sig-proxy=false",
    })).attachment.?.sig_proxy);
    try t.expect(!(try parse(a, &.{
        "attach", "--sig-proxy", "demo", "--sig-proxy=false",
    })).attachment.?.sig_proxy);
    try t.expect((try parse(a, &.{
        "attach", "--sig-proxy=false", "demo", "--sig-proxy",
    })).attachment.?.sig_proxy);
    try t.expect((try parse(a, &.{
        "attach", "--sig-proxy=false", "demo", "--sig-proxy=true",
    })).attachment.?.sig_proxy);
    try t.expectError(error.Usage, parse(a, &.{ "attach", "--sig-proxy=invalid", "demo" }));
    try t.expect((try parse(a, &.{ "run", "alpine" })).run_sig_proxy);
    try t.expect((try parse(a, &.{ "run", "--sig-proxy", "alpine" })).run_sig_proxy);
    try t.expect(!(try parse(a, &.{
        "container", "run", "--sig-proxy=false", "alpine",
    })).run_sig_proxy);
}

// The path belongs to the client and must never be forwarded as process argv.
test "Docker run collects only the last host cidfile flag" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try parse(arena.allocator(), &.{
        "container", "run",    "--cidfile=first", "--cidfile",       "second",
        "--rm",      "alpine", "echo",            "--cidfile=guest",
    });
    try t.expectEqualStrings("second", result.cidfile);
    const expected: Args = &.{ "run", "--rm", "alpine", "echo", "--cidfile=guest" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
    const empty = try parse(arena.allocator(), &.{ "run", "--cidfile=", "alpine" });
    try t.expectEqualStrings("", empty.cidfile);
    try t.expectError(error.NotYetSupported, parse(arena.allocator(), &.{
        "create", "--cidfile=other", "alpine",
    }));
}

test "Docker container exec normalizes detach and preserves guest flags" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try parse(arena.allocator(), &.{
        "container", "exec", "-d", "--detach=false", "app", "echo", "--detach",
    });
    const expected: Args = &.{ "exec", "--detach", "--detach=false", "app", "echo", "--detach" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
}

test "Docker create parses annotations as a last-value-wins map before the image" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try parse(a, &.{
        "container",                "create",             "--annotation", "a=first",
        "--annotation=a=last=part", "--annotation",       "bare",         "--annotation",
        "empty=",                   "--annotation",       "comma=a,b",    "alpine",
        "echo",                     "--annotation=guest",
    });
    try t.expectEqual(.create, result.target);
    try t.expectEqual(4, result.annotations.count());
    try t.expectEqualStrings("last=part", result.annotations.get("a").?.string);
    try t.expectEqualStrings("", result.annotations.get("bare").?.string);
    try t.expectEqualStrings("", result.annotations.get("empty").?.string);
    try t.expectEqualStrings("a,b", result.annotations.get("comma").?.string);
    try t.expectEqualStrings("--annotation=guest", result.args[3]);
    const alias = try parse(a, &.{ "create", "--annotation", "=value", "alpine" });
    try t.expectEqualStrings("value", alias.annotations.get("").?.string);
    try t.expectError(error.Usage, parse(a, &.{ "create", "--annotation" }));
    const large: [Annotations.bytes_max + 1:0]u8 = @splat('x');
    try t.expectError(error.AnnotationsTooLarge, parse(a, &.{
        "create", "--annotation", &large, "alpine",
    }));
}

test "Docker run annotations use the create metadata path and preserve guest arguments" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Args{ &.{ "container", "run" }, &.{"run"} }) |command| {
        const args = try std.mem.concat(a, Text, &.{ command, &.{
            "--annotation",        "a=first",      "--annotation=a=last=part", "--annotation", "bare",
            "--annotation=empty=", "--annotation", "comma=a,b",                "alpine",       "echo",
            "--annotation=guest",
        } });
        const result = try parse(a, args);
        try t.expectEqual(.run, result.target);
        try t.expectEqual(4, result.annotations.count());
        try t.expectEqualStrings("last=part", result.annotations.get("a").?.string);
        try t.expectEqualStrings("", result.annotations.get("bare").?.string);
        try t.expectEqualStrings("", result.annotations.get("empty").?.string);
        try t.expectEqualStrings("a,b", result.annotations.get("comma").?.string);
        const expected: Args = &.{ "run", "alpine", "echo", "--annotation=guest" };
        try t.expectEqual(expected.len, result.args.len);
        for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
    }
    try t.expectError(error.Usage, parse(a, &.{ "run", "--annotation" }));
    const large: [Annotations.bytes_max + 1:0]u8 = @splat('x');
    try t.expectError(error.AnnotationsTooLarge, parse(a, &.{
        "container", "run", "--annotation", &large, "alpine",
    }));
}

test "Docker exec detach keys use the final option and preserve command arguments" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try parse(a, &.{
        "container", "exec", "--detach-keys=invalid", "-it", "--detach-keys", "ctrl-a,b",
        "app",       "echo", "--detach-keys=guest",
    });
    try t.expectEqualStrings("\x01b", result.detach_keys);
    const expected: Args = &.{
        "exec", "--interactive", "--tty", "app", "echo", "--detach-keys=guest",
    };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
    const defaults = try parse(a, &.{ "exec", "--detach-keys=", "app", "echo" });
    try t.expectEqualStrings("\x10\x11", defaults.detach_keys);
    try t.expectError(error.InvalidDetachKeys, parse(a, &.{
        "exec", "--detach-keys=a,", "app", "echo",
    }));
}

test "Docker create collects explicit streams before the image" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try parse(a, &.{
        "container", "create", "-iaSTDERR",      "--attach=stdin", "-astderr",
        "alpine",    "echo",   "--attach=guest",
    });
    try t.expectEqual(CreateStreams{ .stdin = true, .stderr = true }, result.create_streams.?);
    const expected: Args = &.{ "create", "--interactive", "alpine", "echo", "--attach=guest" };
    try t.expectEqual(expected.len, result.args.len);
    for (expected, result.args) |left, right| try t.expectEqualStrings(left, right);
    try t.expect((try parse(a, &.{ "create", "alpine" })).create_streams == null);
    for ([_]Text{ "", "stdout,stderr", "invalid", " stdout" }) |invalid| {
        try t.expectError(error.InvalidAttachStream, parse(a, &.{
            "create", "--attach", invalid, "alpine",
        }));
    }
    const run = try parse(a, &.{ "container", "run", "-a", "stdout", "alpine", "-a" });
    try t.expectEqual(CreateStreams{ .stdout = true }, run.create_streams.?);
    try t.expectEqualStrings("-a", run.args[2]);
    try t.expectError(error.ConflictingAttachAndDetach, parse(a, &.{
        "run", "-d", "-a", "stdin", "alpine",
    }));
    try t.expectError(error.ConflictingAttachAndDetach, parse(a, &.{
        "run", "-a", "stderr", "--detach", "alpine",
    }));
    const foreground = try parse(a, &.{
        "run", "-d", "--detach=false", "-a", "stderr", "alpine",
    });
    try t.expectEqual(CreateStreams{ .stderr = true }, foreground.create_streams.?);
}

test "container inspect size accepts the pinned boolean spellings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Text{ "--size", "-s", "--size=true" }) |flag| {
        const invocation = try parse(arena.allocator(), &.{ "container", "inspect", "demo", flag });
        try t.expectEqual(.@"container inspect", invocation.target);
        try t.expectEqualStrings("--size", invocation.args[3]);
    }
    const disabled = try parse(arena.allocator(), &.{ "container", "inspect", "--size=false", "demo" });
    try t.expectEqualStrings("--size=false", disabled.args[2]);
}

test "all Docker build paths delegate attestation options to the shared builder" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Args{ &.{"build"}, &.{ "image", "build" }, &.{ "builder", "build" } }) |command| {
        const args = try std.mem.concat(a, Text, &.{
            command, &.{ "--sbom=false", "--provenance", "mode=max", "." },
        });
        const routed = try parse(a, args);
        try t.expectEqual(.build, routed.handler);
        try t.expectEqualStrings("--sbom=false", routed.args[1]);
        try t.expectEqualStrings("--provenance", routed.args[2]);
        try t.expectEqualStrings("mode=max", routed.args[3]);
    }
}

// Docker CLI v29.10.2 opts.go distinguishes an omitted timeout and explicit zero.
test "run and create retain stop timeout metadata through alias routing" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const omitted = try parse(a, &.{ "run", "--rm", "alpine", "--stop-timeout=guest" });
    try t.expectEqual(@as(?u8, null), omitted.stop_timeout_s);
    try t.expectEqualStrings("--stop-timeout=guest", omitted.args[3]);
    const explicit = try parse(a, &.{ "container", "run", "--stop-timeout=0", "--rm", "alpine" });
    try t.expectEqual(@as(?u8, 0), explicit.stop_timeout_s);
    try t.expectEqualStrings("--rm", explicit.args[1]);
    const created = try parse(a, &.{ "container", "create", "--stop-timeout", "2", "--stop-timeout=30", "alpine" });
    try t.expectEqual(@as(?u8, 30), created.stop_timeout_s);
    const last = try parse(a, &.{ "create", "--stop-timeout=31", "--stop-timeout=2", "alpine" });
    try t.expectEqual(@as(?u8, 2), last.stop_timeout_s);
    for ([_]Text{ "-1", "31", "1_0", "garbage", "" }) |value| {
        try t.expectError(error.UnsupportedTimeout, parse(a, &.{ "create", "--stop-timeout", value, "alpine" }));
    }
}

// Docker CLI health options use the create metadata path in both aliases.
test "health flags retain shell command and nanosecond configuration" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = try parse(a, &.{
        "container",                     "run",              "--rm",             "--health-cmd",       "test -f /tmp/ready",
        "--health-interval=1s500ms",     "--health-timeout", ".5s",              "--health-retries=2", "--health-start-period=2s",
        "--health-start-interval=100ms", "alpine",           "--no-healthcheck",
    });
    const cfg = run.healthcheck.?;
    try t.expectEqualStrings("CMD-SHELL", cfg.Test.?[0]);
    try t.expectEqualStrings("test -f /tmp/ready", cfg.Test.?[1]);
    try t.expectEqual(1500 * std.time.ns_per_ms, cfg.Interval);
    try t.expectEqual(500 * std.time.ns_per_ms, cfg.Timeout);
    try t.expectEqual(2 * std.time.ns_per_s, cfg.StartPeriod);
    try t.expectEqual(100 * std.time.ns_per_ms, cfg.StartInterval);
    try t.expectEqual(2, cfg.Retries);
    try t.expectEqualStrings("--no-healthcheck", run.args[3]);

    const disabled = try parse(a, &.{ "container", "create", "--no-healthcheck", "alpine" });
    try t.expectEqualStrings("NONE", disabled.healthcheck.?.Test.?[0]);
    const enabled = try parse(a, &.{
        "create",              "--no-healthcheck=true", "--no-healthcheck=false",
        "--health-cmd=exit 0", "--health-interval=2s",  "--health-interval=3s",
        "alpine",
    });
    try t.expectEqual(3 * std.time.ns_per_s, enabled.healthcheck.?.Interval);
    try t.expect((try parse(a, &.{ "run", "--no-healthcheck=false", "alpine" })).healthcheck == null);
    try t.expectError(error.ConflictingHealthcheck, parse(a, &.{
        "create", "--no-healthcheck", "--health-cmd=exit 0", "alpine",
    }));
    for ([_]Text{ "-1s", "1ns", "25h", "garbage" }) |raw| {
        try t.expectError(error.InvalidHealthDuration, parse(a, &.{
            "create", "--health-timeout", raw, "alpine",
        }));
    }
    try t.expectError(error.InvalidHealthNumber, parse(a, &.{
        "create", "--health-retries=65536", "alpine",
    }));
}

test "Docker exposure and publish-all aliases preserve guest arguments" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try parse(a, &.{
        "container", "run",    "-P",            "--expose=80-82", "--expose", "53/udp",
        "--rm",      "alpine", "--publish-all",
    });
    try t.expect(result.publish_all);
    try t.expectEqual(4, result.exposed.len);
    try t.expectEqualStrings("--publish-all", result.args[3]);
    const create = try parse(a, &.{
        "container", "create", "-P", "--publish-all=false", "--expose=123/sctp", "alpine",
    });
    try t.expect(!create.publish_all);
    try t.expectEqual(1, create.exposed.len);
    try t.expectError(error.TooManyExposedPorts, parse(a, &.{ "run", "--expose=1-65535", "alpine" }));
}

test "Docker DNS flags preserve order and route both option spellings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const invocation = try parse(a, &.{
        "container",             "run",          "--rm", "--dns",             " 127.0.0.1 ",  "--dns=192.0.2.1",
        "--dns-search=lab.test", "--dns-search", ".",    "--dns-opt=ndots:1", "--dns-option", "timeout:2",
        "alpine",                "--dns=guest",
    });
    try t.expectEqual(2, invocation.dns.nameservers.len);
    try t.expectEqualStrings("127.0.0.1", invocation.dns.nameservers[0]);
    try t.expectEqualStrings("192.0.2.1", invocation.dns.nameservers[1]);
    try t.expectEqualStrings(".", invocation.dns.search[1]);
    try t.expectEqualStrings("ndots:1", invocation.dns.options[0]);
    try t.expectEqualStrings("timeout:2", invocation.dns.options[1]);
    try t.expectEqualStrings("--dns=guest", invocation.args[3]);
    const created = try parse(a, &.{ "container", "create", "--dns-option=rotate", "alpine" });
    try t.expectEqualStrings("rotate", created.dns.options[0]);
    try t.expectError(error.InvalidDNSOption, parse(a, &.{
        "create", "--dns-opt", "rotate\nnameserver 192.0.2.1", "alpine",
    }));
    try t.expectError(error.InvalidDNSServer, parse(a, &.{ "create", "--dns=::1", "alpine" }));
}
