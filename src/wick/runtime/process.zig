// Docker Engine API v1.52 ContainerCreate, ContainerAttach, ContainerWait and ExecCreate.
const std = @import("std");
const c = @import("c");
const u = @import("util.zig");
const client = @import("../client.zig");
const stream = @import("../compose/stream.zig");
const Terminal = @import("terminal.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const Options = @This();
const Limits = @import("../container/Limits.zig");
const CreateStreams = @import("../compat/docker.zig").CreateStreams;
const eq = std.mem.eql;
opts: @import("../compose/commands.zig").Options = .{},
tty: bool = false,
stdin: bool = false,
stdout: bool = true,
stderr: bool = true,
detach: bool = false,
detach_keys: Str = "",
sig_proxy: bool = false,
remove: bool = false,
pull_policy: @import("pull_policy.zig").Policy = .missing,
name: Str = "",
network: Str = "default",
address: ?Str = null,
aliases: std.ArrayList(Str) = .empty,
entry: ?[]const Str = null,
binds: std.ArrayList(Str) = .empty,
mounts: std.ArrayList(@import("../container/mount.zig").Mount) = .empty,
ports: std.json.ObjectMap = .empty,
exposed: @import("../network/Exposed.zig") = .{},
labels: std.json.ObjectMap = .empty,
pid: Str = "",
privileged: bool = false,
resources: @import("../container/mount.zig").HostConfig = .{ .NetworkMode = "default" },
hostname: Str = "",
stop_signal: Str = "",
added: @import("../container/capabilities.zig") = .{},
drops: @import("../container/capabilities.zig").Drops = .{},
extra: @import("create_options.zig") = .{},

fn publish(o: *Options, a: A, value: Str) !void {
    var parts = std.mem.splitBackwardsScalar(u8, value, ':');
    const port = parts.first();
    const host = parts.next() orelse "";
    const ip = parts.next() orelse "";
    if (parts.next() != null) return error.InvalidPort;
    const key = if (std.mem.findScalar(u8, port, '/') == null) try fmt(a, "{s}/tcp", .{port}) else port;
    try o.exposed.addSpec(key);
    const entry = try u.parse(a, try u.json(a, .{ .HostIp = ip, .HostPort = host }));
    const slot = try o.ports.getOrPut(a, key);
    if (!slot.found_existing) slot.value_ptr.* = .{ .array = std.json.Array.init(a) };
    try slot.value_ptr.array.append(entry);
}

fn flag(o: *Options, key: Str, exec: bool) bool {
    if (!exec and (eq(u8, key, "--init") or eq(u8, key, "--init=false"))) {
        o.resources.Init = eq(u8, key, "--init");
        return true;
    }
    if (eq(u8, key, "--tty")) {
        o.tty = true;
    } else if (eq(u8, key, "--tty=false")) {
        o.tty = false;
    } else if (eq(u8, key, "--interactive")) {
        o.stdin = true;
    } else if (eq(u8, key, "--interactive=false")) {
        o.stdin = false;
    } else if (eq(u8, key, "--detach")) {
        o.detach = true;
    } else if (eq(u8, key, "--detach=false")) {
        o.detach = false;
    } else if (!exec and eq(u8, key, "--rm")) {
        o.remove = true;
    } else if (!exec and eq(u8, key, "--read-only")) {
        o.resources.ReadonlyRootfs = true;
    } else if (!exec and eq(u8, key, "--read-only=false")) {
        o.resources.ReadonlyRootfs = false;
    } else if (eq(u8, key, "--privileged")) {
        o.privileged = true;
    } else if (exec and eq(u8, key, "--privileged=false")) {
        o.privileged = false;
    } else {
        if (key.len < 2 or std.mem.indexOfNone(u8, key[1..], "itd") != null) return false;
        for (key[1..]) |ch| switch (ch) {
            't' => o.tty = true,
            'i' => o.stdin = true,
            'd' => o.detach = true,
            else => unreachable,
        };
    }
    return true;
}

fn option(o: *Options, a: A, key: Str, value: Str, exec: bool) !void {
    if (eq(u8, key, "-u") or eq(u8, key, "--user")) {
        o.opts.user = value;
    } else if (eq(u8, key, "-w") or eq(u8, key, "--workdir")) {
        o.opts.directory = value;
    } else if (exec) {
        return error.InvalidExecOption;
    } else if (eq(u8, key, "--network-alias") or eq(u8, key, "--net-alias")) {
        try o.appendAlias(a, value);
    } else try o.createOption(a, key, value);
}

fn networking(o: *const Options, a: A) !?std.json.Value {
    if (o.address == null and o.aliases.items.len == 0) return null;
    if (o.aliases.items.len != 0) {
        for ([_]Str{ "", "default", "bridge", "host", "none", "wick-local" }) |reserved| {
            if (eq(u8, o.network, reserved)) return error.UnsupportedAlias;
        }
        if (std.mem.startsWith(u8, o.network, "container:")) return error.UnsupportedAlias;
    }
    const ipam: ?struct { IPv4Address: Str } = if (o.address) |ip| .{ .IPv4Address = ip } else null;
    const endpoint = .{ .IPAMConfig = ipam, .Aliases = if (o.aliases.items.len == 0) null else o.aliases.items };
    var endpoints: std.json.Value = .{ .object = .empty };
    try u.put(a, &endpoints, o.network, try u.parse(a, try u.json(a, endpoint)));
    var cfg: std.json.Value = .{ .object = .empty };
    try u.put(a, &cfg, "EndpointsConfig", endpoints);
    return cfg;
}

fn appendAlias(o: *Options, a: A, value: Str) !void {
    const dns = @import("../network/discovery.zig");
    if (!dns.valid(value)) return error.InvalidAlias;
    if (o.aliases.items.len == dns.aliases_max) return error.TooManyAliases;
    try o.aliases.append(a, value);
}

fn createOption(o: *Options, a: A, key: Str, value: Str) !void {
    if (eq(u8, key, "--name")) {
        o.name = value;
    } else if (eq(u8, key, "--pull")) {
        o.pull_policy = try @import("pull_policy.zig").Policy.parse(value);
    } else if (eq(u8, key, "--network") or eq(u8, key, "--net")) {
        o.network = value;
    } else if (eq(u8, key, "--ip")) {
        if (o.address != null) return error.DuplicateIPAddress;
        _ = try @import("../network/ipam.zig").parse(value);
        o.address = value;
    } else if (eq(u8, key, "--blkio-weight")) {
        o.resources.BlkioWeight = try Limits.blkioWeight(value);
    } else if (eq(u8, key, "--cgroup-parent")) {
        o.resources.CgroupParent = value;
    } else if (eq(u8, key, "--memory")) {
        o.resources.Memory = @intCast(try Limits.memory(value));
    } else if (eq(u8, key, "--cpus")) {
        o.resources.NanoCpus = @intCast(try Limits.cpus(value));
    } else if (eq(u8, key, "--pids-limit")) {
        o.resources.PidsLimit = try Limits.pidLimit(value);
    } else if (eq(u8, key, "-h") or eq(u8, key, "--hostname")) {
        try @import("../network/extra_hosts.zig").validateHostname(value);
        o.hostname = value;
    } else if (eq(u8, key, "--cap-add")) {
        try o.added.add(value);
    } else if (eq(u8, key, "--cap-drop")) {
        try o.drops.add(value);
    } else if (eq(u8, key, "--stop-signal")) {
        _ = try @import("../transport/protocol.zig").Lifecycle.parseSignal(value);
        o.stop_signal = value;
    } else if (eq(u8, key, "--entrypoint")) {
        o.entry = try a.dupe(Str, &.{value});
    } else if (eq(u8, key, "--mount")) {
        try o.mounts.append(a, try parseMount(a, value));
    } else if (eq(u8, key, "-v") or eq(u8, key, "--volume")) {
        try o.binds.append(a, value);
    } else if (eq(u8, key, "-p") or eq(u8, key, "--publish")) {
        try o.publish(a, value);
    } else if (eq(u8, key, "--pid")) {
        o.pid = value;
    } else if (eq(u8, key, "--platform")) {
        if (!eq(u8, value, "linux/arm64")) return error.InvalidRunOption;
    } else try o.extra.option(a, &o.resources, key, value);
}

// docker/cli v29.10.2 opts/mount.go, bind and named volume options.
fn parseMount(a: A, spec: Str) !@import("../container/mount.zig").Mount {
    var result = @import("../container/mount.zig").Mount{ .Type = "volume", .Source = "", .Target = "" };
    var parts = std.mem.splitScalar(u8, spec, ',');
    while (parts.next()) |part| {
        const key = std.mem.sliceTo(part, '=');
        const value = if (key.len == part.len) "" else part[key.len + 1 ..];
        if (eq(u8, key, "type")) {
            result.Type = value;
        } else if (eq(u8, key, "source") or eq(u8, key, "src")) {
            result.Source = value;
        } else if (eq(u8, key, "target") or eq(u8, key, "dst") or eq(u8, key, "destination")) {
            result.Target = value;
        } else if (eq(u8, part, "readonly") or eq(u8, part, "ro")) {
            result.ReadOnly = true;
        } else if (eq(u8, part, "bind-create-src")) {
            result.BindOptions = try u.parse(a, "{\"CreateMountpoint\":true}");
        } else return error.UnsupportedMount;
    }
    if (result.Target.len == 0 or result.Source.len == 0) return error.UnsupportedMount;
    if (!eq(u8, result.Type, "bind") and !eq(u8, result.Type, "volume")) return error.UnsupportedMount;
    if (result.BindOptions != null and !eq(u8, result.Type, "bind")) return error.UnsupportedMount;
    return result;
}

pub fn attach(
    a: A,
    path: Str,
    attachment: @import("../compat/docker.zig").Attachment,
    r: *client.Response,
) !u8 {
    return attachContainer(a, path, attachment, r, null) catch |err| {
        if (err != error.Detached) return err;
        // Docker CLI v29.10.2 attach reports the escape after restoring the TTY.
        try client.writeAll(2, "read escape sequence\n");
        return 1;
    };
}

pub fn startAttached(a: A, path: Str, attachment: @import("../compat/docker.zig").StartAttachment, r: *client.Response) !u8 {
    return attachContainer(a, path, .{
        .target = attachment.target,
        .interactive = attachment.interactive,
        .keys = attachment.keys,
        .sig_proxy = true,
    }, r, try @import("docker.zig").startAction(a, .{
        .checkpoint = attachment.checkpoint,
        .checkpoint_dir = attachment.checkpoint_dir,
    })) catch |err| {
        if (err == error.Detached) return 0;
        return err;
    };
}

fn attachContainer(
    a: A,
    path: Str,
    attachment: @import("../compat/docker.zig").Attachment,
    r: *client.Response,
    start: ?Str,
) !u8 {
    const name = attachment.target;
    try @import("docker.zig").validateName(name);
    const route = try fmt(a, "/containers/{s}/json", .{name});
    const Config = struct { Tty: bool, OpenStdin: bool };
    const HostConfig = struct { AutoRemove: bool };
    const data = try r.request(path, "GET", route, 200);
    const obj = try std.json.parseFromSliceLeaky(struct {
        Id: Str,
        Config: Config,
        HostConfig: HostConfig,
        State: ?struct { Running: bool = false, Paused: bool = false, Restarting: bool = false } = null,
    }, a, data, .{ .ignore_unknown_fields = true });
    if (start == null) {
        if (obj.State) |state| {
            if (!state.Running or state.Paused or state.Restarting) return error.ContainerNotRunning;
        }
    }
    try @import("docker.zig").validateName(obj.Id);
    const id = try a.dupe(u8, obj.Id);
    const options = Options{
        .tty = obj.Config.Tty,
        .stdin = obj.Config.OpenStdin and attachment.interactive,
        .detach_keys = attachment.keys,
        .sig_proxy = attachment.sig_proxy and !obj.Config.Tty,
        .remove = obj.HostConfig.AutoRemove,
    };
    return options.foreground(a, path, id, r, start);
}

pub fn run(a: A, env: std.process.Environ, path: Str, args: []const Str, r: *client.Response, metadata: @import("../compat/docker.zig").ProcessMetadata) !u8 {
    var o = Options{ .exposed = metadata.exposed };
    o.opts.env = metadata.environment;
    o.opts.detach_keys = metadata.detach_keys;
    o.detach_keys = metadata.detach_keys;
    o.sig_proxy = metadata.run_sig_proxy;
    o.labels = metadata.labels;
    const exec = eq(u8, args[0], "exec");
    const create = eq(u8, args[0], "create");
    var i: usize = 1;
    while (i < args.len and std.mem.startsWith(u8, args[i], "-")) : (i += 1) {
        const arg = args[i];
        if (eq(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (o.flag(arg, exec)) continue;
        const key = std.mem.sliceTo(arg, '=');
        const value = if (key.len < arg.len) arg[key.len + 1 ..] else blk: {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            break :blk args[i];
        };
        try o.option(a, key, value, exec);
    }
    if (i >= args.len) return error.MissingTarget;
    const target = args[i];
    o.opts.argv = args[i + 1 ..];
    if (exec) {
        o.opts.privileged = o.privileged;
        try @import("docker.zig").validateName(target);
        return stream.execute(a, path, r, target, o.opts, o.stdin, o.tty, o.detach) catch |err| {
            if (err != error.Detached) return err;
            try client.writeAll(2, "read escape sequence\n");
            return 1;
        };
    }
    if (o.name.len != 0) try @import("docker.zig").validateName(o.name);
    try o.extra.finish(&o.resources);
    const route = if (o.name.len == 0) "/create" else try fmt(a, "/create?name={s}", .{o.name});
    var selected: CreateStreams = metadata.create_streams orelse .{
        .stdout = !o.detach,
        .stderr = !o.detach,
    };
    selected.stdin = selected.stdin or (o.stdin and !o.detach);
    if (!create and !o.detach) try Terminal.validateInput(o.tty, selected.stdin);
    const caps = @import("../container/capabilities.zig");
    var adds: [caps.supported_count]Str = @splat("");
    var drops: caps.Drops.Buffer = @splat("");
    var host = o.resources;
    host.NetworkMode = o.network;
    host.ExtraHosts = metadata.extra_hosts;
    host.Dns = metadata.dns.nameservers;
    host.DnsSearch = metadata.dns.search;
    host.DnsOptions = metadata.dns.options;
    host.RestartPolicy = metadata.restart_policy.wire();
    host.CapAdd = o.added.values(&adds);
    host.CapDrop = o.drops.values(&drops);
    // Docker CLI v29.10.2 opts/capabilities.go normalizes named capabilities.
    for (adds[0..host.CapAdd.?.len]) |*name| name.* = try fmt(a, "CAP_{s}", .{name.*});
    for (drops[0..host.CapDrop.?.len]) |*name| {
        if (!eq(u8, name.*, "ALL")) name.* = try fmt(a, "CAP_{s}", .{name.*});
    }
    host.Annotations = .{ .object = metadata.annotations };
    host.AutoRemove = o.remove;
    host.Binds = o.binds.items;
    host.Mounts = o.mounts.items;
    host.PortBindings = .{ .object = o.ports };
    host.PublishAllPorts = metadata.publish_all;
    host.PidMode = o.pid;
    host.Privileged = o.privileged;
    const body = try std.json.Stringify.valueAlloc(a, .{
        .NetworkingConfig = try o.networking(a),
        .Image = target,
        .Cmd = o.opts.argv,
        .User = o.opts.user,
        .Hostname = o.hostname,
        .StopSignal = o.stop_signal,
        .StopTimeout = metadata.stop_timeout_s,
        .Healthcheck = metadata.healthcheck,
        .ExposedPorts = o.exposed,
        .WorkingDir = o.opts.directory,
        .Env = o.opts.env.items,
        .Entrypoint = o.entry,
        .Labels = std.json.Value{ .object = o.labels },
        .AttachStdin = selected.stdin,
        .OpenStdin = o.stdin,
        .Tty = o.tty,
        .AttachStdout = selected.stdout,
        .AttachStderr = selected.stderr,
        .StdinOnce = o.stdin and selected.stdin,
        .Domainname = o.extra.domain,
        .HostConfig = host,
    }, .{});
    const id = try client.createWithPull(path, .{
        .route = route,
        .body = body,
        .image = target,
        .policy = o.pull_policy,
        .quiet_pull = metadata.quiet_pull,
        .cidfile = metadata.cidfile,
    }, r, env);
    if (!create and !o.detach) {
        o.stdin = selected.stdin;
        o.stdout = selected.stdout;
        o.stderr = selected.stderr;
        return o.foreground(a, path, &id, r, "/start") catch |err| {
            if (err == error.Detached) return 0;
            return err;
        };
    }
    if (!create) {
        const proxy = if (o.sig_proxy) try @import("signal_proxy.zig").init(a, path, &id) else null;
        defer if (proxy) |p| p.deinit();
        _ = c.close(try r.post(path, &id, "/start", "", 204));
    }
    try client.writeAll(1, try fmt(a, "{s}\n", .{&id}));
    return 0;
}

pub fn foreground(o: Options, a: A, path: Str, id: Str, r: *client.Response, start: ?Str) !u8 {
    const prefix = try fmt(a, "/containers/{s}", .{id});
    const proxy = if (o.sig_proxy)
        try @import("signal_proxy.zig").init(a, path, id)
    else
        null;
    defer if (proxy) |p| p.deinit();
    const term = if (o.tty) try Terminal.init(path, prefix, o.stdin) else null;
    defer if (term) |t| t.deinit();
    const route = try fmt(a, "/attach?stream=1{s}{s}{s}", .{
        if (o.stdin) "&stdin=1" else "",
        if (o.stdout) "&stdout=1" else "",
        if (o.stderr) "&stderr=1" else "",
    });
    const fd = try r.post(path, id, route, "", 101);
    defer _ = c.close(fd);
    var decoder = stream.Decoder{ .raw = o.tty };
    try decoder.feed(r.data[0..r.len]);
    const wait = try a.create(client.Response);
    wait.* = .{};
    const condition = if (o.remove)
        "/wait?condition=removed"
    else if (start != null)
        "/wait?condition=next-exit"
    else
        "/wait?condition=not-running";
    const waiter = try wait.post(path, id, condition, "", 200);
    defer _ = c.close(waiter);
    if (start) |action| {
        const start_route = try fmt(a, "{s}{s}", .{ prefix, action });
        if (r.open(path, "POST", start_route, "", 204)) |started| {
            _ = c.close(started);
        } else |err| {
            // Another client may have started the slot after attachment.
            if (r.status != 304) return err;
        }
    }
    if (term) |t| t.resize(r) catch |err| {
        if (err != error.RequestRejected) return err;
    };
    const keys = if (o.tty and o.stdin) o.detach_keys else "";
    try stream.duplexWithDetach(fd, &decoder, term, o.stdin, r, keys);
    try wait.finish(waiter);
    return (try std.json.parseFromSliceLeaky(struct { StatusCode: u8 }, a, wait.data[0..wait.len], .{ .ignore_unknown_fields = true })).StatusCode;
}

test "create parses the unsigned 16-bit block IO weight" {
    const t = std.testing;
    var options = Options{};
    for ([_][]const u8{ "0", "10", "1000", "65535" }, [_]u16{ 0, 10, 1000, 65535 }) |raw, weight| {
        try options.createOption(t.allocator, "--blkio-weight", raw);
        try t.expectEqual(weight, options.resources.BlkioWeight);
    }
    for ([_][]const u8{ "-1", "65536", "1.5", "bad", "" }) |raw| {
        try t.expectError(error.InvalidLimits, options.createOption(t.allocator, "--blkio-weight", raw));
    }
}
