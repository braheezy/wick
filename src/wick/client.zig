// Wick's local subset of Docker Engine API v1.52 ContainerCreate,
// ContainerAttach (non-TTY multiplexed stream), ContainerWait and
// ContainerStart. Wick sends close-delimited replies and upgrades attach.
const std = @import("std");
const c = @import("c");
const report = @import("progress/report.zig");
const Str = []const u8;
const Diagnostic = @import("compat/Diagnostic.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    var arg_memory: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&arg_memory);
    const args = init.args.toSlice(fixed.allocator()) catch std.process.exit(125);
    dispatch(init.environ, args) catch |err| {
        const reason = switch (err) {
            error.UnverifiedWickHelper => "could not verify the running helper against its log in ~/.wick. Check the PID and log files before restarting.",
            error.WickContextConflict => "context 'wick' points elsewhere. Run 'wick context inspect wick' to check its endpoint.",
            else => @errorName(err),
        };
        std.debug.print("wick: {s}\n", .{reason});
        std.process.exit(1);
    };
}

fn dispatch(env: std.process.Environ, original: []const [:0]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const help = @import("cli/help.zig");
    var args = original[1..];
    const mode = try help.parseColor(&args);
    if (try help.show(mode, a, env, args)) |bytes| return writeAll(1, bytes);
    // The project location borrows normalized keys until the error is drawn.
    var diagnostic = Diagnostic{ .compose = std.mem.eql(u8, args[0], "compose") };
    invoke(a, env, args, mode, &diagnostic) catch |err| {
        if (!diagnostic.compose and !Diagnostic.isCompatibilityError(err)) return err;
        if (!diagnostic.show(err, mode, env)) return err;
        std.process.exit(1);
    };
}

fn invoke(a: std.mem.Allocator, env: std.process.Environ, argv: []const [:0]const u8, mode: @import("cli/help.zig").Color, diagnostic: *Diagnostic) !void {
    const local = @import("runtime/local.zig");
    const docker = @import("runtime/docker.zig");
    var args = argv;
    if (diagnostic.compose) {
        const host = env.getPosix("DOCKER_HOST") orelse "";
        const code = try composeCommand(a, args[1..], host, env, mode, diagnostic);
        std.process.exit(code);
    }
    const command = args[0];
    if (std.mem.eql(u8, command, "buildx")) {
        diagnostic.path = "buildx";
        return @import("builder/buildx.zig").cli(a, env, args[1..]);
    }
    if (std.mem.eql(u8, command, "engine")) return engineCommand(a, env, args[1..], mode);
    if (args.len == 2 and std.mem.eql(u8, args[0], "docker") and std.mem.eql(u8, args[1], "setup")) {
        _ = try local.manage(a, env, .setup);
        return;
    }
    const invocation = try @import("compat/docker.zig").parseReporting(a, args, diagnostic);
    args = invocation.args;
    const progress = try commandProgress(a, invocation);
    if (progress) report.begin(.auto, "wick", env, mode);
    defer if (progress) report.finish();
    const metadata = try invocation.resolveMetadata(a, env);
    switch (invocation.handler) {
        .offline => return docker.config(a, env, args),
        .engine => if (!std.mem.eql(u8, args[0], "run") or !docker.fastRun(args[1..], metadata.labels.count() != 0))
            return docker.run(a, env, invocation, metadata),
        .build => {},
        .unsupported => return error.NotYetSupported,
    }
    const host = env.getPosix("DOCKER_HOST") orelse if (args.len >= 2 and (std.mem.eql(u8, args[0], "run") or std.mem.eql(u8, args[0], "build"))) try local.manage(a, env, .start) else "";
    if (std.mem.eql(u8, args[0], "build")) {
        buildCommand(args[1..], host, env) catch |err| {
            if (Diagnostic.isCompatibilityError(err)) return err;
            report.finish();
            std.debug.print("wick build: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        return;
    }
    if (!std.mem.startsWith(u8, host, "unix:///") or args.len < 3 or args.len > 69 or
        !std.mem.eql(u8, args[0], "run"))
    {
        std.debug.print("usage: wick run --rm [--network none] [--secret id=NAME,src=FILE|env=VAR[,type=env,target=NAME]] IMAGE [COMMAND...]\n", .{});
        std.process.exit(125);
    }
    const code = run(host, args[1..], env, metadata) catch |err| {
        if (Diagnostic.isCompatibilityError(err)) return err;
        std.debug.print("wick run: {s}\n", .{@errorName(err)});
        std.process.exit(125);
    };
    std.process.exit(code);
}

fn engineCommand(a: std.mem.Allocator, env: std.process.Environ, args: []const [:0]const u8, mode: @import("cli/help.zig").Color) !void {
    const local = @import("runtime/local.zig");
    if (args.len == 0) return error.InvalidEngineCommand;
    if (std.mem.eql(u8, args[0], "provision")) {
        var threaded = std.Io.Threaded.init(a, .{ .environ = env });
        defer threaded.deinit();
        return @import("builder/provision.zig").run(threaded.io(), args[1..]);
    }
    const cmd = std.meta.stringToEnum(local.Command, args[0]) orelse return error.InvalidEngineCommand;
    if (cmd == .setup or cmd == .builder) return error.InvalidEngineCommand;
    if (cmd != .start and cmd != .restart and cmd != .config and cmd != .autostart and args.len != 1)
        return error.InvalidArguments;
    const progress = cmd == .start or cmd == .restart;
    if (progress) report.begin(.auto, "wick", env, mode);
    defer if (progress) report.finish();
    _ = try local.command(a, env, cmd, args[1..]);
}

fn buildCommand(args: []const [:0]const u8, host: Str, environ: std.process.Environ) !void {
    try @import("compose/execute.zig").verifyEngine(host);
    const builder = @import("builder/buildx.zig"){ .host = host, .environ = environ };
    try builder.build(args);
}

fn composeCommand(a: std.mem.Allocator, args: []const [:0]const u8, host: Str, environ: std.process.Environ, colors: @import("cli/help.zig").Color, diagnostic: *Diagnostic) !u8 {
    var output: std.Io.Writer.Allocating = .init(a);
    var code: u8 = 0;
    try @import("compose/cli.zig").run(a, args, host, environ, &output.writer, &code, colors, diagnostic);
    try report.check();
    try writeAll(1, output.written());
    return code;
}

fn createRun(host: Str, argv: []const [:0]const u8, environ: std.process.Environ, response: *Response, metadata: @import("compat/docker.zig").ProcessMetadata) ![64]u8 {
    const runtime = @import("container/runtime_secrets.zig");
    const path = host["unix://".len..];
    var packet = runtime.Packet{};
    defer runtime.wipe(packet.bytes[0..packet.len]);
    var remove = false;
    var isolated = false;
    var policy: @import("runtime/pull_policy.zig").Policy = .missing;
    var count: usize = 0;
    var i: usize = 0;
    while (i < argv.len) {
        const arg = argv[i];
        if (!remove and std.mem.eql(u8, arg, "--rm")) {
            remove = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--pull")) {
            i += 1;
            if (i == argv.len) return error.Usage;
            policy = try @import("runtime/pull_policy.zig").Policy.parse(argv[i]);
            i += 1;
            continue;
        }
        if (!isolated and std.mem.eql(u8, arg, "--network") and i + 1 < argv.len and std.mem.eql(u8, argv[i + 1], "none")) {
            isolated = true;
            i += 2;
            continue;
        }
        if (!isolated and std.mem.eql(u8, arg, "--network=none")) {
            isolated = true;
            i += 1;
            continue;
        }
        const spec = if (std.mem.eql(u8, arg, "--secret")) blk: {
            i += 1;
            if (i == argv.len) return error.MissingSecret;
            break :blk argv[i];
        } else if (std.mem.startsWith(u8, arg, "--secret=")) arg[9..] else break;
        if (count == runtime.limit) return error.TooManySecrets;
        count += 1;
        const source = try @import("container/secret_source.zig").parse(spec);
        try source.append(&packet, environ);
        i += 1;
    }
    if (!remove or i == argv.len or argv.len - i > 33 or std.mem.startsWith(u8, argv[i], "-")) return error.InvalidArguments;
    const image = argv[i];
    const args = argv[i + 1 ..];
    var encoded: [runtime.encoded_max]u8 = undefined;
    defer if (packet.len != 0) runtime.wipe(&encoded);
    if (packet.len != 0 and !try @import("compose/execute.zig").supportsSecrets(host)) return error.RuntimeSecretsUnavailable;
    var storage: [30000]u8 = undefined;
    defer if (packet.len != 0) runtime.wipe(&storage);
    var body = std.Io.Writer.fixed(&storage);
    try std.json.Stringify.value(.{
        .Image = image,
        .WickSecrets = if (packet.len == 0) null else try packet.encode(&encoded),
        .Cmd = args,
        .StopTimeout = metadata.stop_timeout_s,
        .Healthcheck = metadata.healthcheck,
        .ExposedPorts = metadata.exposed,
        .Env = metadata.environment.items,
        .Labels = std.json.Value{ .object = metadata.labels },
        .AttachStdout = true,
        .AttachStderr = true,
        .HostConfig = .{
            .NetworkMode = if (isolated) @as(Str, "none") else "default",
            .AutoRemove = true,
            .PublishAllPorts = metadata.publish_all,
            .ExtraHosts = metadata.extra_hosts,
            .Dns = metadata.dns.nameservers,
            .DnsSearch = metadata.dns.search,
            .DnsOptions = metadata.dns.options,
            .RestartPolicy = metadata.restart_policy.wire(),
        },
    }, .{}, &body);
    return createWithPull(path, .{
        .route = "/create",
        .body = body.buffered(),
        .image = image,
        .policy = policy,
        .cidfile = metadata.cidfile,
        .quiet_pull = metadata.quiet_pull,
    }, response, environ);
}

const CreateOptions = struct {
    route: Str,
    body: Str,
    image: Str,
    policy: @import("runtime/pull_policy.zig").Policy,
    cidfile: Str,
    quiet_pull: bool = false,
};

// Docker CLI v29.10.2 cli/command/container/create.go, CID file lifecycle.
pub fn createWithPull(
    path: Str,
    options: CreateOptions,
    response: *Response,
    env: std.process.Environ,
) ![64]u8 {
    if (options.cidfile.len == 0) return createWithPullInternal(path, options, response, env);
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.createFile(io, options.cidfile, .{ .exclusive = true });
    errdefer cwd.deleteFile(io, options.cidfile) catch |err| {
        std.log.warn("could not remove CID file {s} ({t})", .{ options.cidfile, err });
    };
    defer file.close(io);
    const id = try createWithPullInternal(path, options, response, env);
    try file.writeStreamingAll(io, &id);
    return id;
}

// Retry only a rejected image transfer. Never repeat an ambiguous container create.
fn createWithPullInternal(
    path: Str,
    options: CreateOptions,
    response: *Response,
    env: std.process.Environ,
) ![64]u8 {
    for (0..200) |_| {
        if (options.policy != .always) {
            if (createLocal(path, options.route, options.body, response)) |id| {
                return id;
            } else |err| {
                if (err != error.MissingImage or options.policy == .never) return err;
                if (!options.quiet_pull) {
                    try missingImageNotice(options.image);
                }
            }
        }
        const progress = @import("progress/pull.zig");
        const previous = progress.stderr_progress;
        progress.stderr_progress = !options.quiet_pull;
        defer progress.stderr_progress = previous;
        pull(path, options.image, response, env) catch |err| {
            if (err != error.ImageTransferBusy) return err;
            _ = c.poll(null, 0, 100);
            continue;
        };
        return createLocal(path, options.route, options.body, response);
    }
    return error.ImageTransferBusy;
}

// Docker CLI v29.10.2 cli/command/container/create.go uses the familiar
// reference, including the default tag, before an implicit pull.
fn missingImageNotice(image: Str) !void {
    var label_buffer: [193]u8 = @splat(0);
    const label = if (@import("images/reference.zig").Ref.parseName(image)) |ref|
        try ref.label(&label_buffer)
    else |_|
        image;
    try report.diagnostic(2, "Unable to find image '");
    try report.diagnostic(2, label);
    try report.diagnostic(2, "' locally\n");
}

fn run(host: Str, argv: []const [:0]const u8, environ: std.process.Environ, metadata: @import("compat/docker.zig").ProcessMetadata) !u8 {
    const path = host["unix://".len..];
    // This single-shot command exits after run. Keep both bounded replies
    // in demand-zero storage so a short run touches only the pages it reads.
    const Replies = struct {
        var buffers: [2]Response = @splat(.{ .data = @splat(0), .receive_timeout_s = 0 });
    };
    const response = &Replies.buffers[0];
    const wait = &Replies.buffers[1];
    response.receive_timeout_s = Response.default_timeout_s;
    wait.receive_timeout_s = Response.default_timeout_s;
    const id = try createRun(host, argv, environ, response, metadata);
    const attach = try response.post(path, &id, "/attach?stream=1&stdout=1&stderr=1", "", 101);
    defer _ = c.close(attach);
    if (response.len != 0) return error.EarlyOutput;
    const waiter = try wait.post(path, &id, "/wait?condition=removed", "", 200);
    defer _ = c.close(waiter);
    const start = try response.post(path, &id, "/start", "", 204);
    _ = c.close(start);
    response.len = 0;
    try response.finish(attach);
    try wait.finish(waiter);
    try streams(response.data[0..response.len]);
    const result = try std.json.parseFromSlice(struct { StatusCode: u8 }, std.heap.page_allocator, wait.data[0..wait.len], .{});
    defer result.deinit();
    return result.value.StatusCode;
}

pub fn createLocal(path: Str, route: Str, body: Str, response: *Response) ![64]u8 {
    const fd = try response.post(path, "", route, body, 201);
    defer _ = c.close(fd);
    try response.finish(fd);
    const result = try std.json.parseFromSlice(struct {
        Id: Str,
        Warnings: ?[]const Str = null,
    }, std.heap.page_allocator, response.data[0..response.len], .{ .ignore_unknown_fields = true });
    defer result.deinit();
    const id = try parseId(result.value.Id);
    for (result.value.Warnings orelse &.{}) |warning| {
        try writeAll(2, "WARNING: ");
        try writeAll(2, warning);
        try writeAll(2, "\n");
    }
    return id;
}

fn parseId(id: Str) ![64]u8 {
    if (id.len != 64) return error.InvalidId;
    for (id) |byte| if (!std.ascii.isHex(byte)) return error.InvalidId;
    return id[0..64].*;
}

pub fn pull(path: Str, image: Str, response: *Response, env: std.process.Environ) !void {
    return pullPlatform(path, image, "", response, env);
}

pub fn pullPlatform(path: Str, image: Str, platform: Str, response: *Response, env: std.process.Environ) !void {
    const images = @import("images/image.zig");
    try images.validatePullPlatform(platform);
    const ref = try images.Ref.parseName(image);
    var buf: [256]u8 = undefined;
    const route = if (platform.len == 0)
        try std.fmt.bufPrint(&buf, "/images/create?fromImage={s}&tag={s}", .{ ref.name, ref.tag })
    else
        try std.fmt.bufPrint(&buf, "/images/create?fromImage={s}&platform={s}&tag={s}", .{ ref.name, platform, ref.tag });
    if (ref.gitlab()) return @import("runtime/docker.zig").pull(path, image, route, env);
    const fd = response.post(path, "", route, "", 200) catch |err| {
        if (err == error.RegistryLoginRequired) return @import("runtime/docker.zig").pull(path, image, route, env);
        return err;
    };
    defer _ = c.close(fd);
    try response.pullStream(fd, image);
}

fn streams(bytes: Str) !void {
    var rest = bytes;
    while (rest.len != 0) {
        if (rest.len < 8 or !std.mem.eql(u8, rest[1..4], "\x00\x00\x00")) return error.InvalidFrame;
        const fd: i32 = switch (rest[0]) {
            1 => 1,
            2 => 2,
            else => return error.InvalidFrame,
        };
        const n = std.mem.readInt(u32, rest[4..8], .big);
        rest = rest[8..];
        if (n > rest.len) return error.InvalidFrame;
        try writeAll(fd, rest[0..n]);
        rest = rest[n..];
    }
}

pub fn writeAll(fd: i32, bytes: Str) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

fn parseStatus(head: Str) !u16 {
    if (head.len < 13 or !std.mem.startsWith(u8, head, "HTTP/1.1 ") or head[12] != ' ')
        return error.BadResponse;
    for (head[9..12]) |digit| if (!std.ascii.isDigit(digit)) return error.BadResponse;
    return std.fmt.parseInt(u16, head[9..12], 10);
}

test "reject malformed status lines, path injection and truncated attach frames" {
    const t = std.testing;
    try t.expectEqual(201, try parseStatus("HTTP/1.1 201 Created"));
    for ([_]Str{ "HTTP/1.1", "HTTP/1.1 2010 Created", "HTTP/1.1 +01 OK" }) |line|
        try t.expectError(error.BadResponse, parseStatus(line));
    var id: [64]u8 = @splat('a');
    _ = try parseId(&id);
    id[2] = '/';
    try t.expectError(error.InvalidId, parseId(&id));
    try t.expectError(error.InvalidId, parseId("short"));
    for ([_]Str{ "\x01", "\x01\x00\x00\x00\xff\xff\xff\xff", "\x03\x00\x00\x00\x00\x00\x00\x00" }) |frame|
        try t.expectError(error.InvalidFrame, streams(frame));
}

const Extraction = @import("transport/extraction.zig");
const Probe = @import("transport/probe.zig");

test "interim extraction messages preserve a coalesced final status and reject early EOF" {
    const t = std.testing;
    const response = try t.allocator.create(Response);
    defer t.allocator.destroy(response);
    response.* = .{ .extraction = .{ .action = "extract", .name = "db", .phase = .progress } };
    const samples = Extraction.header ++ "000000000000000000000100\r\n\r\n" ++
        Extraction.header ++ "000000000100000000000100\r\n\r\n";
    for ([_]Str{ "", "HTTP/1.1 409 Conflict\r\n\r\nlate failure", "HTTP/1.1 204 No Content\r\n\r\n" }) |last| {
        var pair: [2]i32 = @splat(-1);
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
        defer _ = c.close(pair[0]);
        try writeAll(pair[1], samples[0..10]);
        try writeAll(pair[1], samples[10..]);
        try writeAll(pair[1], last);
        _ = c.close(pair[1]);
        if (last.len == 0) {
            try t.expectError(error.TruncatedResponse, response.readHead(pair[0]));
        } else {
            _ = try response.readHead(pair[0]);
            try response.finish(pair[0]);
            try t.expectEqualStrings(last, response.data[0..response.len]);
        }
    }
}

test "readiness deadline survives interim probe messages and bounds a silent read" {
    const t = std.testing;
    const response = try t.allocator.create(Response);
    defer t.allocator.destroy(response);
    var pair: [2]i32 = @splat(-1);
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer _ = c.close(pair[0]);
    defer if (pair[1] >= 0) {
        _ = c.close(pair[1]);
    };
    const now_ns = c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW);
    response.* = .{
        .health = .{ .action = "ready", .name = "db" },
        .deadline_ns = now_ns + std.time.ns_per_s / 20,
    };
    const sample = Probe.header ++
        "{\"failures\":1,\"retries\":3,\"exit_code\":1}\r\n\r\n";
    try writeAll(pair[1], sample);
    try t.expectError(error.RequestTimeout, response.readHead(pair[0]));
    try t.expect(c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW) >= response.deadline_ns.?);
    // A later service shares the expired deadline, even if a reply is buffered.
    try writeAll(pair[1], "HTTP/1.1 204 No Content\r\n\r\n");
    try t.expectError(error.RequestTimeout, response.readHead(pair[0]));
    response.deadline_ns = c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW) + std.time.ns_per_s;
    _ = c.close(pair[1]);
    pair[1] = -1;
    _ = try response.readHead(pair[0]);
    try response.finish(pair[0]);
}

// Only print bounded Wick error identifiers. Arbitrary daemon responses may
// contain secrets or terminal control sequences.
fn rejectionReason(body: Str) ?Str {
    const message = std.mem.cutPrefix(u8, body, "{\"message\":\"request rejected: ") orelse return null;
    const code = std.mem.cutSuffix(u8, message, "\"}") orelse return null;
    if (code.len == 0 or code.len > 128) return null;
    for (code) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return null;
    return code;
}

test "create rejection only exposes the engine error identifier" {
    try std.testing.expectEqualStrings("RootIdentity", rejectionReason("{\"message\":\"request rejected: RootIdentity\"}").?);
    try std.testing.expect(rejectionReason("{\"message\":\"request rejected: bad\x1b[2J\"}") == null);
    try std.testing.expect(rejectionReason("{\"message\":\"sensitive value\"}") == null);
}

pub const Response = struct {
    const default_timeout_s = 20;
    extraction: ?report.Event = null,
    health: ?report.Event = null,

    status: u16 = 0,
    archive_directory: bool = false,
    archive_link: [@import("copy/wire.zig").path_max]u8 = @splat(0),
    archive_link_len: usize = 0,
    raw: bool = false,
    receive_timeout_s: u16 = default_timeout_s,
    deadline_ns: ?u64 = null,
    data: [@import("compose/wire.zig").snapshot_max + 1024]u8 = undefined,
    len: usize = 0,

    // A read may end midway through a 102 header or contain several
    // samples and the final response. Preserve any buffered body.
    fn readHead(self: *Response, fd: i32) !usize {
        var sequence = Extraction{};
        var retries: u32 = 0;
        self.len = 0;
        while (true) {
            const end = std.mem.indexOf(u8, self.data[0..self.len], "\r\n\r\n") orelse {
                if (!try self.read(fd)) return error.TruncatedResponse;
                continue;
            };
            const head = self.data[0..end];
            if (self.health) |*event| {
                if (!std.mem.startsWith(u8, head, Probe.header)) return end;
                if (retries > std.math.maxInt(u16) or event.probe != null) return error.BadHealthMessage;
                const sample = try Probe.decode(head[Probe.header.len..]);
                if (sample.retrying()) {
                    var update = event.*;
                    update.phase = .progress;
                    update.probe = sample;
                    report.emit(update);
                    retries += 1;
                } else event.probe = sample;
            } else {
                var event = self.extraction orelse return end;
                if (!std.mem.startsWith(u8, head, Extraction.header)) return end;
                try sequence.accept(head[Extraction.header.len..]);
                event.current = sequence.current;
                event.total = sequence.total;
                report.emit(event);
            }
            self.len -= end + 4;
            std.mem.copyForwards(u8, self.data[0..self.len], self.data[end + 4 ..][0..self.len]);
        }
    }

    fn read(self: *Response, fd: i32) !bool {
        if (self.len == self.data.len) return error.ResponseTooLarge;
        const space = self.data[self.len..];
        if (self.deadline_ns) |deadline| try receiveDeadline(fd, deadline);
        const n = c.read(fd, space.ptr, space.len);
        if (n < 0 and std.c._errno().* == c.EAGAIN) return error.RequestTimeout;
        if (n < 0) return error.ReadFailed;
        self.len += @intCast(n);
        return n != 0;
    }

    fn receiveDeadline(fd: i32, deadline_ns: u64) !void {
        var event = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        // Recompute after each interim response. A closed peer also wakes poll,
        // allowing read to consume the final response and EOF normally.
        while (true) {
            const now_ns = c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW);
            if (now_ns >= deadline_ns) return error.RequestTimeout;
            const remaining_ms = @divFloor(deadline_ns - now_ns - 1, std.time.ns_per_ms) + 1;
            const timeout_ms: i32 = @intCast(@min(remaining_ms, std.math.maxInt(i32)));
            const result = c.poll(&event, 1, timeout_ms);
            if (result > 0) return;
            if (result < 0) return error.ReadFailed;
        }
    }

    pub fn pullStream(self: *Response, fd: i32, image: Str) !void {
        var decoder = @import("progress/pull.zig"){ .image = image };
        while (true) {
            try decoder.feed(self.data[0..self.len]);
            self.len = 0;
            if (!try self.read(fd)) break;
        }
        try decoder.finish();
    }

    fn createRejection(self: *Response, fd: i32, offset: usize) void {
        self.finish(fd) catch return;
        const reason = rejectionReason(self.data[offset..self.len]) orelse return;
        std.log.err("container create rejected by engine: {s}", .{reason});
    }

    pub fn finish(self: *Response, fd: i32) !void {
        while (try self.read(fd)) {}
    }

    pub fn post(self: *Response, path: Str, id: Str, action: Str, body: Str, expected: u16) !i32 {
        const base: Str = if (std.mem.startsWith(u8, action, "/images/")) "" else "/containers";
        const separator: Str = if (id.len == 0) "" else "/";
        var buffer: [384]u8 = undefined;
        const route = try std.fmt.bufPrint(&buffer, "{s}{s}{s}{s}", .{
            base, separator, id, action,
        });
        return self.open(path, "POST", route, body, expected);
    }

    pub fn request(self: *Response, path: Str, method: Str, route: Str, expected: u16) !Str {
        const fd = try self.open(path, method, route, "", expected);
        defer _ = c.close(fd);
        try self.finish(fd);
        return self.data[0..self.len];
    }

    pub fn open(self: *Response, path: Str, method: Str, route: Str, body: Str, expected: u16) !i32 {
        return self.openWith(path, method, route, body, expected, .{});
    }
    fn checkStatus(self: *Response, fd: i32, end: usize, route: Str, expected: u16) !void {
        const status = self.status;
        if (status == 400 and expected == 201 and std.mem.startsWith(u8, route, "/containers/create"))
            self.createRejection(fd, end + 4);
        if (status == 500 and self.extraction != null) {
            try self.finish(fd);
            if (std.mem.eql(u8, self.data[end + 4 .. self.len], @import("transport/extraction.zig").setup_failure))
                return error.ContainerSetupFailed;
        }
        if (status == 404 and expected == 201) return error.MissingImage;
        if (status == 401 and std.mem.startsWith(u8, route, "/images/create?")) return error.RegistryLoginRequired;
        if (status == 409 and std.mem.startsWith(u8, route, "/images/create?")) {
            try self.finish(fd);
            if (std.mem.eql(u8, self.data[end + 4 .. self.len], "{\"message\":\"image transfer busy\"}")) return error.ImageTransferBusy;
        }
        if (if (expected == 0) status < 200 or status >= 300 else status != expected) return error.RequestRejected;
    }

    pub fn openWith(self: *Response, path: Str, method: Str, route: Str, body: Str, expected: u16, options: struct { tar: bool = false, auth: Str = "", archive: ?*std.Io.Reader = null }) !i32 {
        self.status = 0;
        for (route) |byte| if (byte <= 32 or byte == 127) return error.InvalidRoute;
        var address = std.mem.zeroes(c.struct_sockaddr_un);
        if (path.len >= address.sun_path.len) return error.PathTooLong;
        address.sun_family = c.AF_UNIX;
        address.sun_len = @sizeOf(@TypeOf(address));
        @memcpy(address.sun_path[0..path.len], path);
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        // Registry pulls have a progress watchdog. Preparing and mounting
        // a large disk-backed root can also outlast a metadata RPC.
        const image_work = std.mem.startsWith(u8, route, "/images/create?") or
            std.mem.startsWith(u8, route, "/containers/create") or
            (std.mem.startsWith(u8, route, "/containers/") and
                std.mem.endsWith(u8, std.mem.sliceTo(route, '?'), "/start"));
        for ([_]i32{ c.SO_RCVTIMEO, c.SO_SNDTIMEO }) |option| {
            if (option == c.SO_RCVTIMEO and image_work) continue;
            const timeout = c.struct_timeval{ .tv_sec = if (option == c.SO_RCVTIMEO) self.receive_timeout_s else 20, .tv_usec = 0 };
            if (c.setsockopt(fd, c.SOL_SOCKET, option, &timeout, @sizeOf(@TypeOf(timeout))) != 0)
                return error.SocketFailed;
        }
        if (c.connect(fd, @ptrCast(&address), address.sun_len) != 0) return error.ConnectionFailed;
        const connection: Str = if (expected == 101) "Upgrade\r\nUpgrade: tcp" else "close";
        var header: [@import("compose/wire.zig").query_max + 8704]u8 = undefined;
        const extension: Str = if (self.health != null)
            Probe.request ++ "\r\n"
        else if (self.extraction != null)
            Extraction.request ++ "\r\n"
        else if (std.mem.startsWith(u8, route, "/images/create?") and report.rich())
            "X-Wick-Pull: aggregate\r\n"
        else
            "";
        const auth = options.auth;
        if (std.mem.indexOfAny(u8, auth, "\r\n") != null) return error.InvalidAuth;
        var length: [48]u8 = undefined;
        const framing = if (options.archive != null) "Transfer-Encoding: chunked" else try std.fmt.bufPrint(&length, "Content-Length: {d}", .{body.len});
        const message = try std.fmt.bufPrint(
            &header,
            "{s} /v1.52{s} HTTP/1.1\r\nHost: localhost\r\nConnection: {s}\r\n" ++
                "{s}{s}{s}{s}Content-Type: application/{s}\r\n{s}\r\n\r\n",
            .{ method, route, connection, extension, if (auth.len == 0) "" else "X-Registry-Auth: ", auth, if (auth.len == 0) "" else "\r\n", if (options.tar) "x-tar" else "json", framing },
        );
        try writeAll(fd, message);
        if (options.archive) |reader| try sendArchive(fd, body, reader) else try writeAll(fd, body);
        const end = try self.readHead(fd);
        const status = try parseStatus(self.data[0..end]);
        self.status = status;
        self.raw = std.mem.indexOf(u8, self.data[0..end], "application/vnd.docker.raw-stream") != null;
        try self.checkStatus(fd, end, route, expected);
        if (std.mem.eql(u8, method, "HEAD")) try @import("runtime/archive.zig").pathStat(self.data[0..end], self);
        self.len -= end + 4;
        std.mem.copyForwards(u8, self.data[0..self.len], self.data[end + 4 ..][0..self.len]);
        return fd;
    }
};

test {
    _ = @import("buildkit/RegistryRetry.zig");
    _ = @import("buildkit/filter.zig");
    _ = @import("buildkit/request.zig");
    _ = @import("buildkit/lint.zig");
    _ = @import("buildkit/session.zig");
    _ = @import("buildkit/content.zig");
    _ = @import("buildkit/proto.zig");
    _ = @import("buildkit/http2.zig");
    _ = @import("buildkit/hpack.zig");
    _ = @import("builder/hcl.zig");
    _ = @import("builder/plan.zig");
    _ = @import("builder/options.zig");
    _ = @import("builder/solve.zig");
    _ = @import("compat/docker.zig");
    _ = @import("compat/parser.zig");
    _ = @import("runtime/manifests.zig");
    _ = @import("runtime/process.zig");
    _ = @import("copy/files.zig");
    _ = @import("copy/ownership.zig");
    _ = @import("runtime/disk.zig");
    _ = @import("runtime/engine_log.zig");
    _ = @import("builder/provision.zig");
    _ = @import("monitor/api.zig");
    _ = @import("monitor/metadata.zig");
    _ = @import("container/secret_source.zig");
    _ = @import("container/runtime_secrets.zig");
    _ = @import("progress/build.zig");
    _ = @import("progress/report.zig");
    _ = @import("progress/terminal.zig");
    _ = @import("progress/pull.zig");
    _ = @import("compose/model.zig");
    _ = @import("compose/develop.zig");
    _ = @import("compose/watch_tree.zig");
    _ = @import("compose/watch_sync.zig");
    _ = @import("compose/anonymous.zig");
    _ = @import("compose/plan.zig");
    _ = @import("compose/execute.zig");
    _ = @import("compose/startup_resources.zig");
    _ = @import("compose/cli.zig");
    _ = @import("compose/commands.zig");
    _ = @import("compose/stream.zig");
    _ = @import("compose/bake.zig");
    _ = @import("compose/build_config.zig");
}

// Derive progress from parsed flags so a flag-looking value or a later explicit
// false does not change the display unexpectedly.
fn commandProgress(a: std.mem.Allocator, invocation: @import("compat/docker.zig")) !bool {
    if (invocation.target == .pull) {
        var images: std.ArrayList([:0]const u8) = .empty;
        const opts = try @import("compat/parser.zig").Docker.parse(
            .pull,
            a,
            invocation.args[1..],
            &images,
        );
        return !(opts.quiet orelse false);
    }
    if (invocation.handler == .build) {
        const args = try a.alloc(Str, invocation.args.len - 1);
        for (args, invocation.args[1..]) |*dest, arg| dest.* = arg;
        const opts = try @import("builder/options.zig").parse(a, args);
        return !opts.quiet and opts.progress == null;
    }
    return false;
}

// Docker Engine v1.52 ImageLoad, RFC 9112 §7.1 chunked transfer coding.
fn sendArchive(fd: i32, prefix: Str, reader: *std.Io.Reader) !void {
    var buffer: [65536]u8 = undefined;
    var header: [24]u8 = undefined;
    if (prefix.len != 0) {
        try writeAll(fd, try std.fmt.bufPrint(&header, "{x}\r\n", .{prefix.len}));
        try writeAll(fd, prefix);
        try writeAll(fd, "\r\n");
    }
    while (true) {
        const n = try reader.readSliceShort(&buffer);
        try writeAll(fd, try std.fmt.bufPrint(&header, "{x}\r\n", .{n}));
        try writeAll(fd, buffer[0..n]);
        try writeAll(fd, "\r\n");
        if (n == 0) return;
    }
}
