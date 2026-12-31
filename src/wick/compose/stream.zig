// Docker Engine v1.52 ContainerLogs, ExecCreate/Start/Inspect,
// ContainerAttach/Wait and the non-TTY multiplexed stream format.
const std = @import("std");
const c = @import("c");
const client = @import("../client.zig");
const wire = @import("wire.zig");
const Options = @import("commands.zig").Options;
const Str = []const u8;
const Allocator = std.mem.Allocator;

// A read may split the header or body anywhere. Never allocate from the
// declared frame size. Prefix each logical log line, even across packets.
const progress = @import("../progress/report.zig");
const ExitEvents = @import("ExitEvents.zig");
const Filter = @import("LogFilter.zig");
const Menu = @import("Menu.zig");
const Watch = @import("watch.zig").Interactive;
const Terminal = @import("../runtime/terminal.zig");
pub const Decoder = struct {
    raw: bool = false,
    visible: bool = true,
    capture: ?*hooks.Output = null,
    header: [8]u8 = undefined,
    used: usize = 0,
    remaining: u32 = 0,
    prefixes: [2]Str = .{ "", "" },
    source: ?LogSource = null,
    filter: ?*const Filter = null,
    service: Str = "",
    followed_id: [64]u8 = @splat(0),
    showing: [2]bool = .{ true, true },
    line_start: [2]bool = .{ true, true },

    pub fn feed(self: *Decoder, bytes: Str) !void {
        if (self.raw) return self.output(1, bytes);
        var rest = bytes;
        while (rest.len != 0) {
            if (self.remaining == 0) {
                const n = @min(rest.len, 8 - self.used);
                @memcpy(self.header[self.used..][0..n], rest[0..n]);
                self.used += n;
                rest = rest[n..];
                if (self.used < 8) return;
                self.used = 0;
                if (self.header[0] != 1 and self.header[0] != 2) return error.InvalidFrame;
                if (std.mem.readInt(u24, self.header[1..4], .big) != 0) return error.InvalidFrame;
                self.remaining = std.mem.readInt(u32, self.header[4..8], .big);
                continue;
            }
            const n = @min(rest.len, self.remaining);
            try self.output(self.header[0], rest[0..n]);
            self.remaining -= @intCast(n);
            rest = rest[n..];
        }
    }

    fn output(self: *Decoder, fd: u8, data: Str) !void {
        if (self.capture) |tail| {
            tail.append(fd, data);
            if (!tail.forward) return;
        }
        if (!self.visible) return;
        if (self.source) |src| return progress.log(src.service, src.number, fd, data);
        const prefix = self.prefixes[fd - 1];
        if (prefix.len == 0 and self.filter == null) return client.writeAll(fd, data);
        var rest = data;
        while (rest.len > 0) {
            if (self.line_start[fd - 1]) {
                if (self.filter) |filter| self.showing[fd - 1] = filter.visible(self.service);
                if (self.showing[fd - 1] and prefix.len != 0) try client.writeAll(fd, prefix);
            }
            const end = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
            if (self.showing[fd - 1]) try client.writeAll(fd, rest[0..end]);
            self.line_start[fd - 1] = rest[end - 1] == '\n';
            rest = rest[end..];
        }
    }

    pub fn finish(self: *const Decoder) !void {
        if (self.remaining != 0 or self.used != 0) return error.TruncatedFrame;
    }
};

fn drain(fds: []std.c.pollfd, decoders: []Decoder, filter: ?*Filter, watch: ?*WatchFollow, events: ?*ExitEvents) !void {
    const sockets = fds.len - @as(usize, @intFromBool(filter != null)) - 2 * @as(usize, @intFromBool(watch != null));
    const event_index = sockets - @as(usize, @intFromBool(events != null));
    var active = decoders.len;
    var buffer: [32768]u8 = undefined;
    const controls = sockets + @as(usize, @intFromBool(filter != null));
    while (active != 0 or events != null or (watch != null and watch.?.controller.prepared != null)) {
        // If all logs have closed, give the independent events stream time
        // to deliver its final exit notification before treating it as lost.
        const exited = if (events) |e| e.code != null else false;
        const finished = if (events) |e| active == 0 and e.allSucceeded() else false;
        const timeout_ms: i32 = if (exited or finished) 0 else if (active == 0 and events != null) 5000 else -1;
        if (watch) |watcher| fds[controls + 1].fd = watcher.controller.pollFd();
        const ready = std.c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
        if (ready < 0) {
            if (std.c.errno(-1) == .INTR) continue;
            return error.PollFailed;
        }
        if (ready == 0 and finished) return;
        if (ready == 0 and !exited) return error.MissingExitEvent;
        if (event_index > decoders.len and fds[decoders.len].revents != 0) return error.Cancelled;
        if (filter) |input| {
            if (fds[sockets].revents != 0) try input.read(&fds[sockets]);
        }
        if (watch) |watcher| {
            if (try watcher.input(fds[controls..][0..2])) {
                active += try watcher.refresh(fds[0..decoders.len], decoders, events);
            }
        }
        for (fds[0..decoders.len], decoders) |*entry, *decoder| {
            if (entry.revents == 0 or entry.fd < 0) continue;
            const count = c.read(entry.fd, &buffer, buffer.len);
            if (count < 0) return error.ReadFailed;
            if (count == 0) {
                try decoder.finish();
                _ = c.close(entry.fd);
                entry.fd = -1;
                active -= 1;
            } else try decoder.feed(buffer[0..@intCast(count)]);
        }
        if (events) |e| {
            if (e.code == null and fds[event_index].revents != 0) try e.read(fds[event_index].fd);
            if (e.code != null) return;
        }
    }
}

pub const LogSource = struct {
    id: Str,
    service: Str,
    number: u16,
    live_only: bool = false,
    abort_selected: bool = true,
    visible: bool = true,
    completed: bool = false,
};
const Live = struct { since: u64, cancel: i32, events: *ExitEvents, watch: ?*Watch = null };

pub fn logs(arena: Allocator, path: Str, response: *client.Response, records: []const wire.Container, opts: Options) !void {
    const sources = try arena.alloc(LogSource, records.len);
    for (records, sources) |record, *source| {
        const owner = record.owner.?;
        source.* = .{ .id = record.id, .service = owner.service, .number = owner.number };
    }
    const exit_code = try follow(arena, path, response, sources, opts, null);
    std.debug.assert(exit_code == null);
}

fn pollEntries(arena: Allocator, sockets: usize, filter: bool, menu: bool, watching: bool) ![]std.c.pollfd {
    const monitor = watching or menu;
    const controls = sockets + @as(usize, @intFromBool(filter));
    const fds = try arena.alloc(std.c.pollfd, controls + @as(usize, @intFromBool(monitor)) * 2);
    if (filter) {
        fds[sockets] = .{ .fd = 0, .events = std.c.POLL.IN };
        try Filter.intro();
    }
    if (monitor) {
        fds[controls] = .{ .fd = if (menu) 0 else -1, .events = std.c.POLL.IN };
        fds[controls + 1] = .{ .fd = -1, .events = std.c.POLL.IN };
        if (menu) try Menu.intro(watching);
    }
    return fds;
}

// Wick pool v1 extends ContainerLogs for native up. Start from this
// invocation's timestamp so a resumed root never replays an earlier run.
pub fn follow(
    arena: Allocator,
    path: Str,
    response: *client.Response,
    sources: []const LogSource,
    opts: Options,
    live: ?Live,
) !?u8 {
    var filter = Filter{ .sources = sources };
    const input = if (opts.log_filter) &filter else null;
    const controller = if (live) |session| session.watch else null;
    const watching = controller != null and controller.?.enabled();
    if (sources.len == 0 and !watching) return null;
    const mode = if (live) |session| session.events.mode else .none;
    const abort = mode != .none;
    if (abort) {
        // An explicitly selected service with zero replicas has no exit to observe.
        for (sources) |source| {
            if (source.abort_selected) break;
        } else return null;
    }
    const menu = if (controller != null and controller.?.config.menu and !opts.log_filter) Menu.open() catch null else null;
    defer if (menu) |terminal| terminal.close();
    const monitor = watching or menu != null;
    const sockets = sources.len + @as(usize, @intFromBool(live != null)) + @as(usize, @intFromBool(abort));
    const fds = try pollEntries(arena, sockets, opts.log_filter, menu != null, watching);
    const decoders = try arena.alloc(Decoder, sources.len);
    var opened: usize = 0;
    defer for (fds[0..opened]) |entry| {
        if (entry.fd >= 0) _ = c.close(entry.fd);
    };
    if (live) |session| {
        fds[sources.len] = .{ .fd = session.cancel, .events = std.c.POLL.IN };
    }
    const since_ns = if (live) |session| session.since else opts.since_ns;
    const second = std.time.ns_per_s;
    const since_query = if (since_ns) |ns| try std.fmt.allocPrint(arena, "&since={d}.{d:0>9}{s}", .{
        ns / second, ns % second, if (live != null) "&wick_retries=1" else "",
    }) else "";
    const until_query = if (opts.until_ns) |ns| try std.fmt.allocPrint(
        arena,
        "&until={d}.{d:0>9}",
        .{ ns / second, ns % second },
    ) else "";
    var width: usize = 0;
    for (sources) |s| {
        if (s.visible) width = @max(width, s.service.len + 1 + std.fmt.count("{d}", .{s.number}));
    }
    for (sources, fds[0..sources.len], decoders) |source, *entry, *decoder| {
        const route = try std.fmt.allocPrint(
            arena,
            "/containers/{s}/logs?stdout=1&stderr=1&follow={}&timestamps={}&tail={s}{s}{s}{s}",
            .{ source.id, opts.follow, opts.timestamps, opts.tail, since_query, until_query, if (source.live_only) "&wick_live=1" else "" },
        );
        entry.* = .{ .fd = try response.open(path, "GET", route, "", 200), .events = std.c.POLL.IN };
        opened += 1;
        decoder.* = .{ .raw = response.raw, .filter = input, .service = source.service, .visible = source.visible };
        if (source.visible and progress.json()) {
            decoder.source = source;
        } else if (source.visible and opts.prefix) {
            const styles = opts.log_styles;
            const stdout = try progress.prefix(arena, source.service, source.number, width, styles[0]);
            const stderr = if (styles[0] == styles[1]) stdout else try progress.prefix(arena, source.service, source.number, width, styles[1]);
            decoder.prefixes = .{ stdout, stderr };
        }
        if (monitor) @memcpy(&decoder.followed_id, source.id);
        try decoder.feed(response.data[0..response.len]);
    }
    const events = if (abort) live.?.events else null;
    if (events) |subscription| {
        subscription.fd = try subscription.open(path, response, live.?.since);
        fds[sockets - 1] = .{ .fd = subscription.fd, .events = std.c.POLL.IN };
    }
    var watcher = if (monitor) WatchFollow{
        .controller = live.?.watch.?,
        .sources = sources,
        .path = path,
        .response = response,
        .options = opts,
        .since_query = since_query,
        .until_query = until_query,
    } else null;
    try drain(fds, decoders, input, if (watcher) |*state| state else null, events);
    if (events) |subscription| {
        if (!subscription.awaitingSource()) subscription.close();
        return subscription.code;
    }
    return null;
}

// Keep the other log streams open across a watch rebuild. New IDs are
// supplied only by this client's successful reconciliation.
const WatchFollow = struct {
    controller: *Watch,
    sources: []const LogSource,
    path: Str,
    response: *client.Response,
    options: Options,
    since_query: Str,
    until_query: Str,

    fn input(self: *WatchFollow, fds: []std.c.pollfd) !bool {
        var changed = false;
        if (fds[1].revents != 0) {
            try self.controller.process();
            changed = true;
        }
        if (@import("Signals.zig").stopping.load(.acquire)) return error.Cancelled;
        if (fds[0].revents != 0) {
            switch (try Menu.read(&fds[0])) {
                .none => {},
                .detach => return error.MenuDetached,
                .redraw => try Menu.intro(self.controller.enabled()),
                .watch => {
                    try self.controller.toggle();
                    try Menu.intro(self.controller.enabled());
                    changed = true;
                },
            }
        }
        if (@import("Signals.zig").stopping.load(.acquire)) return error.Cancelled;
        return changed;
    }

    fn refresh(self: *WatchFollow, fds: []std.c.pollfd, decoders: []Decoder, events: ?*ExitEvents) !usize {
        var reopened: usize = 0;
        for (self.sources, fds, decoders, 0..) |source, *entry, *decoder, index| {
            if (std.mem.eql(u8, source.id, &decoder.followed_id)) continue;
            if (entry.fd >= 0) {
                _ = c.close(entry.fd);
                entry.fd = -1;
            } else reopened += 1;
            var route_buffer: [512]u8 = undefined;
            const route = try std.fmt.bufPrint(&route_buffer, "/containers/{s}/logs?stdout=1&stderr=1&follow={}&timestamps={}&tail={s}{s}{s}{s}", .{ source.id, self.options.follow, self.options.timestamps, self.options.tail, self.since_query, self.until_query, if (source.live_only) "&wick_live=1" else "" });
            entry.* = .{ .fd = try self.response.open(self.path, "GET", route, "", 200), .events = std.c.POLL.IN };
            decoder.used = 0;
            decoder.remaining = 0;
            decoder.line_start = .{ true, true };
            @memcpy(&decoder.followed_id, source.id);
            if (events) |state| state.succeeded.unset(index);
            try decoder.feed(self.response.data[0..self.response.len]);
        }
        return reopened;
    }
};

// Keep a single outstanding stdin chunk. A command can write more than the
// socket capacity before consuming input, so service both directions together.
pub fn duplex(fd: i32, decoder: *Decoder, tty: ?Terminal, stdin: bool, response: *client.Response) !void {
    return duplexWithDetach(fd, decoder, tty, stdin, response, "");
}

const DetachKeys = @import("../runtime/detach_keys.zig");

pub fn duplexWithDetach(
    fd: i32,
    decoder: *Decoder,
    tty: ?Terminal,
    stdin: bool,
    response: *client.Response,
    keys: Str,
) !void {
    return duplexPoll(fd, decoder, tty, stdin, response, keys, -1);
}

fn duplexPoll(
    fd: i32,
    decoder: *Decoder,
    tty: ?Terminal,
    stdin: bool,
    response: *client.Response,
    keys: Str,
    cancel: i32,
) !void {
    // Darwin can block a large AF_UNIX send after POLLOUT even with
    // MSG_DONTWAIT. Set O_NONBLOCK on this dedicated upgraded descriptor.
    const flags = c.fcntl(fd, c.F_GETFL);
    if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0)
        return error.Nonblocking;
    const yes: c_int = 1;
    if (stdin and c.setsockopt(fd, c.SOL_SOCKET, c.SO_NOSIGPIPE, &yes, @sizeOf(c_int)) != 0)
        return error.SocketFailed;
    var input: [32768 + DetachKeys.count_max]u8 = undefined;
    var retained: usize = 0;
    var detached = false;
    var suffix: Str = "";
    var half_closed = false;
    var output: [32768]u8 = undefined;
    var pending: Str = "";
    var eof = !stdin;
    while (true) {
        var polls = [_]std.c.pollfd{
            .{ .fd = fd, .events = std.c.POLL.IN },
            .{ .fd = if (eof or detached or pending.len != 0) -1 else 0, .events = std.c.POLL.IN },
            .{ .fd = if (tty) |t| t.pipe[0] else -1, .events = std.c.POLL.IN },
            .{ .fd = cancel, .events = std.c.POLL.IN },
        };
        if (pending.len != 0) polls[0].events |= std.c.POLL.OUT;
        const ready = std.c.poll(&polls, polls.len, -1);
        if (ready < 0) {
            if (std.c.errno(-1) == .INTR) continue;
            return error.PollFailed;
        }
        if (polls[3].revents != 0) return error.Cancelled;
        if (polls[2].revents != 0) try tty.?.resize(response);
        if (polls[0].revents & ~@as(i16, std.c.POLL.OUT) != 0) {
            const n = c.read(fd, &output, output.len);
            if (n < 0 and (std.c._errno().* == c.EAGAIN or std.c._errno().* == c.EINTR)) continue;
            if (n < 0) return error.ReadFailed;
            if (n == 0) return decoder.finish();
            try decoder.feed(output[0..@intCast(n)]);
        }
        if (polls[1].revents != 0) {
            std.debug.assert(retained <= DetachKeys.count_max);
            const n = c.read(0, input[retained..].ptr, 32768);
            if (n < 0) return error.ReadFailed;
            if (n == 0) {
                eof = true;
                pending = input[0..retained];
                retained = 0;
            } else {
                const result = DetachKeys.scan(keys, input[0 .. retained + @as(usize, @intCast(n))]);
                pending = input[0..result.send];
                retained = result.retain;
                suffix = input[result.send..][0..retained];
                detached = result.detached;
            }
        }
        if (pending.len != 0 and polls[0].revents & std.c.POLL.OUT != 0) {
            const n = c.send(fd, pending.ptr, pending.len, c.MSG_DONTWAIT);
            if (n < 0) {
                if (std.c._errno().* == c.EAGAIN or std.c._errno().* == c.EINTR) continue;
                if (std.c._errno().* != c.EPIPE) return error.WriteFailed;
                eof = true;
                half_closed = true;
                retained = 0;
                pending = "";
            } else pending = pending[@intCast(n)..];
        }
        if (pending.len == 0) {
            if (detached) return error.Detached;
            if (retained != 0) {
                // The retained suffix is always at the end of the last read.
                // Move it only after all earlier bytes have been sent.
                std.mem.copyForwards(u8, input[0..retained], suffix);
                suffix = input[0..retained];
            }
            if (eof and stdin and !half_closed) {
                if (c.shutdown(fd, c.SHUT_WR) != 0 and std.c._errno().* != c.ENOTCONN)
                    return error.Shutdown;
                half_closed = true;
            }
        }
    }
}

pub fn exec(arena: Allocator, path: Str, response: *client.Response, id: Str, opts: Options) !u8 {
    const tty = opts.terminal(.exec);
    // Compose v5.8.1 cmd/compose/exec.go defaults Interactive to true.
    return execute(arena, path, response, id, opts, opts.interactive, tty, opts.detach);
}

pub fn execute(arena: Allocator, path: Str, response: *client.Response, id: Str, opts: Options, stdin: bool, tty: bool, detached: bool) !u8 {
    return executeWith(arena, path, response, id, opts, .{ .stdin = stdin, .tty = tty, .detached = detached });
}

const hooks = @import("hooks.zig");
const ExecStream = struct {
    stdin: bool = false,
    tty: bool = false,
    detached: bool = false,
    output: ?*hooks.Output = null,
    cancel: i32 = -1,
};

pub fn executeWith(arena: Allocator, path: Str, response: *client.Response, id: Str, opts: Options, stream: ExecStream) !u8 {
    const stdin = stream.stdin;
    const tty = stream.tty;
    const detached = stream.detached;
    if (!detached) try Terminal.validateInput(tty, stdin);
    const config = @import("../transport/protocol.zig").ExecConfig{
        .Cmd = opts.argv,
        .User = opts.user,
        .Privileged = opts.privileged,
        .AttachStdin = stdin and !detached,
        .Tty = tty,
        .WorkingDir = opts.directory,
        .Env = opts.env.items,
        .AttachStdout = !detached,
        .AttachStderr = !detached,
    };
    try config.validate();
    const body = try std.json.Stringify.valueAlloc(arena, config, .{});
    const create = try std.fmt.allocPrint(arena, "/{s}/exec", .{id});
    const key = try client.createLocal(path, create, body, response);
    const start = try std.fmt.allocPrint(arena, "/exec/{s}/start", .{&key});
    if (detached) {
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .Detach = true, .Tty = tty }, .{});
        const fd = try response.open(path, "POST", start, payload, 200);
        defer _ = c.close(fd);
        try response.finish(fd);
        return 0;
    }
    const route_prefix = try std.fmt.allocPrint(arena, "/exec/{s}", .{&key});
    const term = if (tty) try Terminal.init(path, route_prefix, stdin) else null;
    defer if (term) |t| t.deinit();
    const payload = if (tty) try std.json.Stringify.valueAlloc(arena, .{ .Tty = true, .ConsoleSize = Terminal.size() }, .{}) else "{}";
    const fd = try response.open(path, "POST", start, payload, 101);
    defer _ = c.close(fd);
    var decoder = Decoder{ .raw = tty, .capture = stream.output };
    try decoder.feed(response.data[0..response.len]);
    const keys = if (tty and stdin) opts.detach_keys else "";
    try duplexPoll(fd, &decoder, term, stdin, response, keys, stream.cancel);
    const route = try std.fmt.allocPrint(arena, "/exec/{s}/json", .{&key});
    const status = try response.request(path, "GET", route, 200);
    const result = try std.json.parseFromSliceLeaky(struct { Running: bool, ExitCode: u8 }, arena, status, .{ .ignore_unknown_fields = true });
    if (result.Running) return error.ExecStillRunning;
    return result.ExitCode;
}

// The one-shot CLI installs handlers only around the foreground container.
// Wake poll through a nonblocking pipe. Cleanup stays on the main thread.
var wake_fd: std.atomic.Value(i32) = .init(-1);
var interrupted: std.atomic.Value(u8) = .init(0);

fn interrupt(signal: std.posix.SIG) callconv(.c) void {
    const fd = wake_fd.load(.acquire);
    if (fd < 0) return;
    interrupted.store(if (signal == .INT) 130 else 143, .release);
    _ = c.write(fd, "x", 1);
}

const AttachedOptions = struct {
    stdin: bool,
    tty: bool,
    remove: bool,
    started: *bool,
    hooks: ?hooks.Phase,
};

// Compose v5.8.1 pkg/compose/run.go runs post_start concurrently with
// the attachment. A hook can depend on stdin or a full output pipe draining.
// The parent joins before releasing the borrowed project, ID and cancel pipe.
const RunHooks = struct {
    phase: ?hooks.Phase,
    id: Str,
    cancel: i32,
    failure: ?anyerror = null,

    fn worker(self: *RunHooks) void {
        const response = std.heap.page_allocator.create(client.Response) catch |err| {
            self.failure = err;
            return;
        };
        defer std.heap.page_allocator.destroy(response);
        response.* = .{};
        self.phase.?.apply(response, self.id, self.cancel) catch |err| {
            self.failure = err;
        };
    }
};

pub fn run(
    arena: Allocator,
    path: Str,
    response: *client.Response,
    req: @import("plan.zig").Request,
    options: AttachedOptions,
) !u8 {
    const pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (pipe) |fd| {
        _ = c.close(fd);
    };
    interrupted.store(0, .release);
    wake_fd.store(pipe[1], .release);
    defer wake_fd.store(-1, .release);
    const posix = std.posix;
    const act: posix.Sigaction = .{ .handler = .{ .handler = interrupt }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART };
    var old_int: posix.Sigaction = undefined;
    var old_term: posix.Sigaction = undefined;
    posix.sigaction(.INT, &act, &old_int);
    defer posix.sigaction(.INT, &old_int, null);
    posix.sigaction(.TERM, &act, &old_term);
    defer posix.sigaction(.TERM, &old_term, null);
    var old_pipe: posix.Sigaction = undefined;
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.PIPE, &ignore, &old_pipe);
    defer posix.sigaction(.PIPE, &old_pipe, null);
    const id = try client.createLocal(path, req.route, req.body, response);
    return attached(arena, path, response, &id, pipe[0], options) catch |err| {
        var buf: [128]u8 = undefined;
        const code = interrupted.load(.acquire);
        // Retained jobs survive broken output streams. Forward a terminal
        // signal to the exact started container without deleting its logs.
        if (options.started.* and !options.remove) {
            if (code == 0) return err;
            const signal = try std.fmt.bufPrint(&buf, "/containers/{s}/kill?signal={d}", .{ &id, code - 128 });
            _ = response.request(path, "POST", signal, 204) catch |failure| {
                std.log.warn("one-off signal {s} failed with {t}", .{ &id, failure });
            };
            return code;
        }
        const route = try std.fmt.bufPrint(&buf, "/containers/{s}?force=1", .{&id});
        _ = response.request(path, "DELETE", route, 204) catch |failure| {
            std.log.warn("one-off cleanup {s} failed with {t}", .{ &id, failure });
        };
        if (code != 0) return code;
        return err;
    };
}

fn attached(
    arena: Allocator,
    path: Str,
    response: *client.Response,
    id: Str,
    cancel: i32,
    options: AttachedOptions,
) !u8 {
    const prefix = try std.fmt.allocPrint(arena, "/containers/{s}", .{id});
    const term = if (options.tty) try Terminal.init(path, prefix, options.stdin) else null;
    defer if (term) |terminal| terminal.deinit();
    const route = if (options.stdin)
        "/attach?stream=1&stdin=1&stdout=1&stderr=1"
    else
        "/attach?stream=1&stdout=1&stderr=1";
    const fd = try response.post(path, id, route, "", 101);
    defer _ = c.close(fd);
    if (response.len != 0) return error.EarlyOutput;
    const wait = try arena.create(client.Response);
    wait.* = .{};
    // Engine API v1.52 ContainerWait. Register before start so even a
    // short-lived retained process reports its actual exit code.
    const condition = if (options.remove) "/wait?condition=removed" else "/wait?condition=next-exit";
    const waiter = try wait.post(path, id, condition, "", 200);
    defer _ = c.close(waiter);
    if (interrupted.load(.acquire) != 0) return error.Cancelled;
    const start = try response.post(path, id, "/start", "", 204);
    _ = c.close(start);
    options.started.* = true;
    if (term) |terminal| terminal.resize(response) catch |err| {
        if (err != error.RequestRejected) return err;
    };
    var decoder: Decoder = .{ .raw = options.tty };
    var job = RunHooks{ .phase = options.hooks, .id = id, .cancel = cancel };
    {
        const thread = if (options.hooks != null) try std.Thread.spawn(.{}, RunHooks.worker, .{&job}) else null;
        defer if (thread) |worker| worker.join();
        errdefer if (thread != null) {
            _ = c.write(wake_fd.load(.acquire), "x", 1);
        };
        try duplexPoll(fd, &decoder, term, options.stdin, response, "", cancel);
    }
    try wait.finish(waiter);
    const result = try std.json.parseFromSliceLeaky(
        struct { StatusCode: u8 },
        arena,
        wait.data[0..wait.len],
        .{},
    );
    if (result.StatusCode == 0) {
        if (job.failure) |err| return err;
    }
    return result.StatusCode;
}

test "multiplex parser bounds partial headers and never allocates from a frame length" {
    const t = std.testing;
    var decoder: Decoder = .{};
    const empty = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0 };
    for (0..8) |split| {
        try decoder.feed(empty[0..split]);
        if (split != 0) try t.expectError(error.TruncatedFrame, decoder.finish());
        try decoder.feed(empty[split..]);
        try decoder.finish();
    }
    try t.expectError(error.InvalidFrame, decoder.feed(&.{ 3, 0, 0, 0, 0, 0, 0, 0 }));
    try t.expectError(error.InvalidFrame, decoder.feed(&.{ 1, 1, 0, 0, 0, 0, 0, 0 }));
    try decoder.feed(&.{ 2, 0, 0, 0, 255, 255, 255, 255 });
    try t.expectError(error.TruncatedFrame, decoder.finish());
}
