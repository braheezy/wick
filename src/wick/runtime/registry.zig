// Docker CLI 29.10.2 cli/config, cli/context/store, credential helper protocol.
const std = @import("std");
const c = @import("c");
const u = @import("util.zig");
const Str = u.Str;
const A = u.A;
const V = u.V;
const eq = u.eq;
const fmt = u.fmt;
const client = @import("../client.zig");
const Config = @This();
pub const hub = "https://index.docker.io/v1/";
const hub_names = [_]Str{ hub, "docker.io", "index.docker.io", "registry-1.docker.io" };
const limit = 4 << 20;
a: A,
io: std.Io,
root: Str,
file: Str,
doc: V,

pub fn run(a: A, env: std.process.Environ, path: Str, args: []const Str) !void {
    var threaded = std.Io.Threaded.init(a, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    var cfg = try load(a, io, env);
    const cmd = args[0];
    if (eq(u8, cmd, "context")) return cfg.context(env, args[1..]);
    if (eq(u8, cmd, "imagetools")) return @import("manifests.zig").run(cfg, args[1..]);
    if (eq(u8, cmd, "pull")) return cfg.pull(path, args[1], args[2]);
    return cfg.login(args[1..], eq(u8, cmd, "logout"));
}
pub fn load(a: A, io: std.Io, env: std.process.Environ) !Config {
    const root = env.getPosix("DOCKER_CONFIG") orelse try fmt(a, "{s}/.docker", .{env.getPosix("HOME") orelse return error.MissingHome});
    const file = try fmt(a, "{s}/config.json", .{root});
    const raw = u.read(a, io, file, limit) catch |err| switch (err) {
        error.FileNotFound => "{}",
        else => return err,
    };
    const cfg = Config{ .a = a, .io = io, .root = root, .file = file, .doc = try u.parse(a, raw) };
    if (cfg.doc != .object) return error.InvalidConfig;
    return cfg;
}
fn save(cfg: Config) !void {
    _ = try u.cwd.createDirPathStatus(cfg.io, cfg.root, .fromMode(0o700));
    try u.write(cfg.io, cfg.file, try u.json(cfg.a, cfg.doc), true);
}
// Docker CLI v29.10.2 cli/command/context/list.go and cli/command/formatter/context.go.
const ContextRow = struct {
    Current: bool,
    Description: Str = "",
    DockerEndpoint: Str = "",
    Error: Str = "",
    Name: Str,

    fn lessThan(_: void, left: ContextRow, right: ContextRow) bool {
        return std.mem.lessThan(u8, left.Name, right.Name);
    }
};

fn contextRows(cfg: Config, base: Str, current: Str, host: Str) ![]ContextRow {
    const a = cfg.a;
    var rows: std.ArrayList(ContextRow) = .empty;
    try rows.append(a, .{
        .Current = eq(u8, current, "default"),
        .Description = "Current DOCKER_HOST based configuration",
        .DockerEndpoint = host,
        .Name = "default",
    });
    const dir = u.cwd.openDir(cfg.io, base, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return rows.items,
        else => return err,
    };
    defer dir.close(cfg.io);
    var it = dir.iterate();
    for (0..1024) |_| {
        const entry = try it.next(cfg.io) orelse return rows.items;
        if (entry.kind != .directory or entry.name.len != 64) continue;
        const path = try fmt(a, "{s}/{s}/meta.json", .{ base, entry.name });
        const data = u.read(a, cfg.io, path, limit) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const doc = try u.parse(a, data);
        const label = try u.field(doc, "Name");
        const metadata = u.get(doc, "Metadata") orelse V.null;
        const endpoints = u.get(doc, "Endpoints") orelse V.null;
        const docker = u.get(endpoints, "docker") orelse V.null;
        try rows.append(a, .{
            .Current = eq(u8, current, label),
            .Description = u.field(metadata, "Description") catch "",
            .DockerEndpoint = u.field(docker, "Host") catch "",
            .Name = label,
        });
    }
    return error.TooManyContexts;
}

fn renderContextTable(a: A, lines: []const Str) !void {
    var widths: [64]usize = @splat(0);
    for (lines) |line| {
        var cells = std.mem.splitScalar(u8, line, '\t');
        var column: usize = 0;
        while (cells.next()) |cell| : (column += 1) {
            if (column == widths.len) return error.UnsupportedFormat;
            widths[column] = @max(widths[column], cell.len);
        }
    }
    var out: std.Io.Writer.Allocating = .init(a);
    for (lines) |line| {
        var cells = std.mem.splitScalar(u8, line, '\t');
        var column: usize = 0;
        while (cells.next()) |cell| : (column += 1) {
            try out.writer.writeAll(cell);
            if (cells.peek() != null) {
                try out.writer.splatByteAll(' ', widths[column] - cell.len + 3);
            }
        }
        try out.writer.writeByte('\n');
    }
    try client.writeAll(1, out.written());
}

fn renderContextLine(a: A, value: V, template: Str) !Str {
    var out: std.Io.Writer.Allocating = .init(a);
    try @import("inspect.zig").render(&out.writer, value, template);
    return out.written();
}

fn renderContexts(a: A, rows: []ContextRow, pattern: Str) !void {
    std.mem.sort(ContextRow, rows, {}, ContextRow.lessThan);
    const expanded = try std.mem.replaceOwned(u8, a, pattern, "\\t", "\t");
    const template = try std.mem.replaceOwned(u8, a, expanded, "\\n", "\n");
    const table = std.mem.cutPrefix(u8, template, "table ");
    var lines: std.ArrayList(Str) = .empty;
    if (table) |body| {
        const header = try u.parse(a, try u.json(a, .{
            .Name = "NAME",
            .Current = "<no value>",
            .Description = "DESCRIPTION",
            .DockerEndpoint = "DOCKER ENDPOINT",
            .Error = "ERROR",
        }));
        try lines.append(a, try renderContextLine(a, header, body));
    }
    for (rows) |row| {
        const value = try u.parse(a, try u.json(a, row));
        try lines.append(a, try renderContextLine(a, value, table orelse template));
    }
    if (table != null) return renderContextTable(a, lines.items);
    for (lines.items) |line| try u.line(a, line);
}

fn listContexts(cfg: Config, base: Str, current: Str, env: std.process.Environ, args: *u.Args) !void {
    var pattern: ?Str = null;
    var quiet = false;
    while (args.list.len != 0) {
        const arg = try args.next();
        if (eq(u8, u.key(arg), "--format")) {
            pattern = try args.value(arg);
        } else if (eq(u8, u.key(arg), "--quiet")) {
            quiet = !eq(u8, arg, "--quiet=false");
        } else return error.InvalidArguments;
    }
    const raw_host = env.getPosix("DOCKER_HOST") orelse "";
    const host = if (raw_host.len == 0) "unix:///var/run/docker.sock" else raw_host;
    const context_override: Str = env.getPosix("DOCKER_CONTEXT") orelse "";
    var selected = current;
    if (pattern != null) {
        if (context_override.len == 0) {
            const configured = u.field(cfg.doc, "currentContext") catch "";
            selected = if (configured.len == 0) "default" else configured;
        }
        if (raw_host.len != 0) {
            selected = "default";
            try client.writeAll(2, "Warning: DOCKER_HOST environment variable overrides the active context. " ++
                "To use a context, either set the global --context flag, or unset DOCKER_HOST environment variable.\n");
        }
    }
    const rows = try cfg.contextRows(base, selected, host);
    if (quiet) return renderContexts(cfg.a, rows, "{{.Name}}");
    if (pattern) |value| {
        if (value.len != 0) return renderContexts(cfg.a, rows, value);
        for (rows) |*row| {
            if (row.Current) row.Name = try fmt(cfg.a, "{s} *", .{row.Name});
        }
        return renderContexts(cfg.a, rows, "table {{.Name}}\t{{.Description}}\t{{.DockerEndpoint}}\t{{.Error}}");
    }
    for (rows) |row| {
        const name = if (row.Current) try fmt(cfg.a, "{s} *", .{row.Name}) else row.Name;
        try u.line(cfg.a, name);
    }
}
// Docker CLI v29.10.2 cli/context/store stores endpoints under the hashed name.
// Never redirect a named context for another daemon to the managed worker.
pub fn matchesEngine(cfg: Config, name: Str, host: Str) !bool {
    const path = try fmt(cfg.a, "{s}/contexts/meta/{s}/meta.json", .{ cfg.root, &u.hash(name) });
    const data = u.read(cfg.a, cfg.io, path, limit) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    const doc = try u.parse(cfg.a, data);
    if (!eq(u8, try u.field(doc, "Name"), name)) return error.InvalidContext;
    const endpoints = u.get(doc, "Endpoints") orelse return error.InvalidContext;
    const docker = u.get(endpoints, "docker") orelse return error.InvalidContext;
    return eq(u8, try u.field(docker, "Host"), host);
}

// Docker CLI v29.10.2 cli/command/context/create.go copies source metadata,
// retaining its description unless a nonempty override was supplied.
fn cloneContext(cfg: Config, env: std.process.Environ, options: struct {
    source: Str,
    name: Str,
    description: Str,
}) !V {
    const a = cfg.a;
    const source = options.source;
    var doc: V = .null;
    if (eq(u8, source, "default")) {
        // Wick supports local socket contexts. Reject TLS material rather than
        // creating a clone with weaker authentication than the source.
        for ([_]Str{ "DOCKER_TLS_VERIFY", "DOCKER_TLS", "DOCKER_CERT_PATH" }) |key| {
            if (env.getPosix(key)) |value| {
                if (value.len != 0) return error.UnsupportedContextTLS;
            }
        }
        const host = env.getPosix("DOCKER_HOST") orelse "";
        doc = try u.parse(a, try u.json(a, .{
            .Name = source,
            .Metadata = .{ .Description = "Current DOCKER_HOST based configuration" },
            .Endpoints = .{ .docker = .{
                .Host = if (host.len == 0) "unix:///var/run/docker.sock" else host,
                .SkipTLSVerify = false,
            } },
        }));
    } else {
        const hash = u.hash(source);
        const meta = try fmt(a, "{s}/contexts/meta/{s}/meta.json", .{ cfg.root, &hash });
        doc = try u.parse(a, try u.read(a, cfg.io, meta, limit));
        if (!eq(u8, try u.field(doc, "Name"), source)) return error.InvalidContext;
        const endpoints = u.get(doc, "Endpoints") orelse return error.InvalidContext;
        const docker = u.get(endpoints, "docker") orelse return error.InvalidContext;
        if ((try u.field(docker, "Host")).len == 0) return error.InvalidContext;
        try cfg.rejectContextTLS(source);
    }
    try cfg.rejectContextTLS(options.name);
    try u.put(a, &doc, "Name", .{ .string = options.name });
    if (options.description.len != 0) {
        var metadata = u.get(doc, "Metadata") orelse V{ .object = .empty };
        if (metadata == .null) metadata = .{ .object = .empty };
        try u.put(a, &metadata, "Description", .{ .string = options.description });
        try u.put(a, &doc, "Metadata", metadata);
    }
    return doc;
}

fn rejectContextTLS(cfg: Config, name: Str) !void {
    const tls = try fmt(cfg.a, "{s}/contexts/tls/{s}", .{ cfg.root, &u.hash(name) });
    if (u.cwd.statFile(cfg.io, tls, .{ .follow_symlinks = false })) |_| {
        return error.UnsupportedContextTLS;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
}

fn createContext(cfg: Config, env: std.process.Environ, options: struct {
    name: Str,
    current: Str,
    folder: Str,
    meta: Str,
    from: ?Str,
    host: ?Str,
    description: Str,
}) !void {
    const a = cfg.a;
    const data = if (options.from != null and options.host == null) blk: {
        const env_context = env.getPosix("DOCKER_CONTEXT") orelse "";
        const env_host = env.getPosix("DOCKER_HOST") orelse "";
        const effective = if (env_context.len == 0 and env_host.len != 0)
            "default"
        else if (env_context.len == 0)
            u.field(cfg.doc, "currentContext") catch "default"
        else
            options.current;
        const from = options.from.?;
        const source = if (from.len != 0)
            from
        else if (effective.len != 0)
            effective
        else
            "default";
        break :blk try u.json(a, try cfg.cloneContext(env, .{
            .source = source,
            .name = options.name,
            .description = options.description,
        }));
    } else blk: {
        if (options.from) |source| {
            if (source.len != 0) return error.ConflictingContextFlags;
        }
        const host = options.host orelse "host=unix:///var/run/docker.sock";
        const endpoint = std.mem.cutPrefix(u8, host, "host=") orelse return error.InvalidHost;
        break :blk try u.json(a, .{
            .Name = options.name,
            .Metadata = .{ .Description = options.description },
            .Endpoints = .{ .docker = .{ .Host = endpoint, .SkipTLSVerify = false } },
        });
    };
    _ = try u.cwd.createDirPathStatus(cfg.io, options.folder, .fromMode(0o700));
    try u.write(cfg.io, options.meta, data, false);
}

// Docker CLI v29.10.2 cli/command/context/inspect.go uses an array for
// empty and json formats, and applies other templates to each context.
fn inspectContexts(cfg: Config, current: Str, argv: []const Str) !void {
    const a = cfg.a;
    var args = u.Args{ .list = argv };
    var names: std.ArrayList(Str) = .empty;
    var pattern: Str = "";
    while (args.list.len != 0) {
        const arg = try args.next();
        if (eq(u8, u.key(arg), "--format")) {
            pattern = try args.value(arg);
        } else {
            try names.append(a, arg);
        }
    }
    if (names.items.len == 0) try names.append(a, current);
    const array = pattern.len == 0 or eq(u8, pattern, "json");
    var output: std.Io.Writer.Allocating = .init(a);
    const out = &output.writer;
    if (array) try out.writeByte('[');
    for (names.items, 0..) |name, index| {
        const data = try cfg.contextData(name);
        if (index != 0) try out.writeByte(if (array) ',' else '\n');
        if (pattern.len == 0) {
            try out.writeAll(data);
        } else {
            const value = try u.parse(a, data);
            try @import("inspect.zig").render(out, value, pattern);
        }
    }
    if (array) try out.writeByte(']');
    try out.writeByte('\n');
    try client.writeAll(1, output.written());
}

fn contextData(cfg: Config, name: Str) !Str {
    try @import("docker.zig").validateName(name);
    if (eq(u8, name, "default")) {
        return u.json(cfg.a, .{
            .Name = name,
            .Endpoints = .{ .docker = .{ .Host = "unix:///var/run/docker.sock" } },
        });
    }
    const meta = try fmt(cfg.a, "{s}/contexts/meta/{s}/meta.json", .{ cfg.root, &u.hash(name) });
    return u.read(cfg.a, cfg.io, meta, limit);
}

fn context(cfg: *Config, env: std.process.Environ, argv: []const Str) !void {
    const a = cfg.a;
    var args = u.Args{ .list = argv };
    const action = args.next() catch "ls";
    const base = try fmt(a, "{s}/contexts/meta", .{cfg.root});
    const active = env.getPosix("DOCKER_CONTEXT") orelse (u.field(cfg.doc, "currentContext") catch "default");
    const current = if (active.len == 0) "default" else active;
    if (eq(u8, action, "rm")) return cfg.removeContexts(env, base, args.list);
    if (eq(u8, action, "show")) return u.line(a, current);
    if (u.is(action, "ls", "list")) return cfg.listContexts(base, current, env, &args);
    if (eq(u8, action, "inspect")) return cfg.inspectContexts(current, args.list);
    var host: ?Str = null;
    var from: ?Str = null;
    var description: Str = "";
    var selected: ?Str = null;
    while (args.list.len != 0) {
        const arg = try args.next();
        if (eq(u8, u.key(arg), "--docker")) {
            host = try args.value(arg);
        } else if (eq(u8, u.key(arg), "--description")) {
            description = try args.value(arg);
        } else if (eq(u8, u.key(arg), "--from")) {
            if (!eq(u8, action, "create")) return error.InvalidContext;
            from = try args.value(arg);
        } else if (selected == null) selected = arg else return error.InvalidContext;
    }
    const name = selected orelse current;
    try @import("docker.zig").validateName(name);
    const folder = try fmt(a, "{s}/{s}", .{ base, &u.hash(name) });
    const meta = try fmt(a, "{s}/meta.json", .{folder});
    const default = eq(u8, name, "default");
    if (eq(u8, action, "create") and !default) {
        if (selected == null) return error.InvalidContext;
        try cfg.createContext(env, .{
            .name = name,
            .current = current,
            .folder = folder,
            .meta = meta,
            .from = from,
            .host = host,
            .description = description,
        });
    } else if (eq(u8, action, "use")) {
        if (!default) try u.cwd.access(cfg.io, meta, .{});
        try u.put(a, &cfg.doc, "currentContext", .{ .string = name });
        try cfg.save();
    } else return error.InvalidContext;
    try u.line(a, name);
}

// Docker CLI v29.10.2 cli/command/context/remove.go and cli/context/store/store.go.
fn removeContexts(cfg: *Config, env: std.process.Environ, base: Str, argv: []const Str) !void {
    var force = false;
    var count: usize = 0;
    for (argv) |arg| {
        if (eq(u8, arg, "--force")) {
            force = true;
        } else if (eq(u8, arg, "--force=false")) {
            force = false;
        } else {
            count += 1;
        }
    }
    if (count == 0) return error.InvalidArguments;

    // The pinned CLI resolves the current context once for the entire removal.
    const host = env.getPosix("DOCKER_HOST") orelse "";
    const override = env.getPosix("DOCKER_CONTEXT") orelse "";
    const saved = u.field(cfg.doc, "currentContext") catch "";
    const current = if (host.len != 0)
        "default"
    else if (override.len != 0)
        override
    else if (saved.len != 0)
        saved
    else
        "default";
    var failure: ?anyerror = null;
    for (argv) |name| {
        if (u.is(name, "--force", "--force=false")) continue;
        cfg.removeContext(base, name, .{
            .force = force,
            .active = eq(u8, name, current),
        }) catch |err| {
            try client.writeAll(2, try fmt(cfg.a, "wick: context {s}: {t}\n", .{ name, err }));
            failure = err;
            continue;
        };
        try u.line(cfg.a, name);
    }
    if (failure) |err| return err;
}

fn removeContext(cfg: *Config, base: Str, name: Str, options: struct {
    force: bool,
    active: bool,
}) !void {
    if (eq(u8, name, "default")) return error.InvalidContext;
    if (options.active) {
        if (!options.force) return error.ContextInUse;
        // Persist the fallback before removing a selected context.
        _ = cfg.doc.object.orderedRemove("currentContext");
        try cfg.save();
    }
    const hash = u.hash(name);
    const metadata = try fmt(cfg.a, "{s}/{s}", .{ base, &hash });
    const tls = try fmt(cfg.a, "{s}/contexts/tls/{s}", .{ cfg.root, &hash });
    if (!options.force) try u.cwd.access(cfg.io, metadata, .{});
    // The hashed paths also contain TLS material and auxiliary context files.
    try u.cwd.deleteTree(cfg.io, metadata);
    try u.cwd.deleteTree(cfg.io, tls);
}

fn helper(cfg: Config, server: Str, action: Str, input: Str) !?Str {
    const helpers = u.get(cfg.doc, "credHelpers") orelse V.null;
    const name = u.field(helpers, server) catch (u.field(cfg.doc, "credsStore") catch return null);
    if (name.len == 0) return null;
    try @import("docker.zig").validateName(name);
    const program = try fmt(cfg.a, "docker-credential-{s}", .{name});
    var child = try std.process.spawn(cfg.io, .{ .argv = &.{ program, action }, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(cfg.io);
    try child.stdin.?.writeStreamingAll(cfg.io, input);
    child.stdin.?.close(cfg.io);
    child.stdin = null;
    var buf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(cfg.io, &buf);
    const result = try reader.interface.allocRemaining(cfg.a, .limited(32768));
    if (!(try child.wait(cfg.io)).success()) {
        if (eq(u8, action, "get") and std.mem.indexOf(u8, result, "credentials not found") != null) return null;
        return error.CredentialHelperFailed;
    }
    return result;
}
pub const Credentials = struct { username: Str = "", password: Str = "" };
pub fn credentials(cfg: Config, server: Str) !Credentials {
    if (try cfg.helper(server, "get", server)) |raw| {
        const value = try u.parse(cfg.a, raw);
        return .{ .username = try u.field(value, "Username"), .password = try u.field(value, "Secret") };
    }
    const auths = u.get(cfg.doc, "auths") orelse return .{};
    const names: []const Str = if (eq(u8, server, hub)) &hub_names else &.{server};
    for (names) |key| {
        const entry = u.get(auths, key) orelse continue;
        const auth = u.field(entry, "auth") catch continue;
        if (auth.len == 0) continue;
        if (auth.len > 16384) return error.InvalidAuth;
        const dec = std.base64.standard.Decoder;
        const raw = try cfg.a.alloc(u8, try dec.calcSizeForSlice(auth));
        try dec.decode(raw, auth);
        const pos = std.mem.findScalar(u8, raw, ':') orelse return error.InvalidAuth;
        return .{ .username = raw[0..pos], .password = raw[pos + 1 ..] };
    }
    return .{};
}
pub fn encode(a: A, creds: Credentials) !Str {
    const data = try fmt(a, "{s}:{s}", .{ creds.username, creds.password });
    const enc = std.base64.standard.Encoder;
    return enc.encode(try a.alloc(u8, enc.calcSize(data.len)), data);
}
pub fn authHeader(cfg: Config, ref: @import("../images/reference.zig").Ref) !Str {
    const server: Str = if (ref.gitlab()) "registry.gitlab.com" else hub;
    const creds = try cfg.credentials(server);
    const data = try u.json(cfg.a, .{ .username = creds.username, .password = creds.password, .serveraddress = server });
    const enc = std.base64.url_safe.Encoder;
    return enc.encode(try cfg.a.alloc(u8, enc.calcSize(data.len)), data);
}

fn pull(cfg: Config, path: Str, image: Str, route: Str) !void {
    const ref = try @import("../images/reference.zig").Ref.parseName(image);
    const header = try cfg.authHeader(ref);
    var r = client.Response{ .receive_timeout_s = 300 };
    const fd = try r.openWith(path, "POST", route, "", 200, .{ .auth = header });
    defer _ = c.close(fd);
    try r.pullStream(fd, image);
}
fn prompt(a: A, secret: bool) !Str {
    var attr = std.mem.zeroes(c.struct_termios);
    const tty = c.tcgetattr(0, &attr) == 0;
    if (secret and !tty) return error.UsePasswordStdin;
    if (tty) try client.writeAll(2, if (secret) "Password: " else "Username: ");
    if (secret) {
        var hidden = attr;
        hidden.c_lflag &= ~@as(@TypeOf(hidden.c_lflag), c.ECHO);
        if (c.tcsetattr(0, c.TCSANOW, &hidden) != 0) return error.TerminalMode;
    }
    defer if (secret) {
        if (c.tcsetattr(0, c.TCSANOW, &attr) != 0) std.log.warn("could not restore terminal echo", .{});
        _ = c.write(2, "\n", 1);
    };
    const data = try a.alloc(u8, 8193);
    for (data, 0..) |*ch, i| {
        const n = c.read(0, ch, 1);
        if (n < 0) return error.ReadFailed;
        if (n == 0 or ch.* == '\n') return std.mem.trimEnd(u8, data[0..i], "\r");
    }
    return error.ValueTooLong;
}
fn login(cfg: *Config, argv: []const Str, logout: bool) !void {
    var args = u.Args{ .list = argv };
    var user: ?Str = null;
    var pass: ?Str = null;
    var stdin = false;
    var endpoint: ?Str = null;
    while (args.list.len != 0) {
        const arg = try args.next();
        if (u.is(u.key(arg), "-u", "--username")) {
            user = try args.value(arg);
        } else if (u.is(u.key(arg), "-p", "--password")) {
            pass = try args.value(arg);
        } else if (eq(u8, arg, "--password-stdin")) {
            stdin = true;
        } else if (endpoint == null and !std.mem.startsWith(u8, arg, "-")) {
            endpoint = arg;
        } else return error.InvalidArguments;
    }
    var server = endpoint orelse hub;
    for (hub_names) |alias| if (eq(u8, alias, server)) {
        server = hub;
        break;
    };
    const auths = try cfg.doc.object.getOrPut(cfg.a, "auths");
    if (!auths.found_existing) auths.value_ptr.* = .{ .object = .empty };
    if (auths.value_ptr.* != .object) return error.InvalidConfig;
    if (logout) {
        _ = try cfg.helper(server, "erase", server);
        _ = auths.value_ptr.object.orderedRemove(server);
    } else {
        if (stdin and (pass != null or user == null)) return error.ExpectedUsername;
        const creds = Credentials{ .username = user orelse try prompt(cfg.a, false), .password = pass orelse try prompt(cfg.a, !stdin) };
        if (creds.username.len == 0 or creds.password.len == 0 or std.mem.findScalar(u8, creds.username, ':') != null) return error.InvalidCredentials;
        _ = try @import("manifests.zig").request(cfg.*, server, "/v2/", creds, null);
        const record = try u.json(cfg.a, .{ .ServerURL = server, .Username = creds.username, .Secret = creds.password });
        var entry = V{ .object = .empty };
        if (try cfg.helper(server, "store", record) == null) {
            try client.writeAll(2, "Warning: storing credentials unencrypted in config.json\n");
            try u.put(cfg.a, &entry, "auth", .{ .string = try encode(cfg.a, creds) });
        }
        try u.put(cfg.a, auths.value_ptr, server, entry);
    }
    try cfg.save();
    try u.line(cfg.a, if (logout) "Credentials removed" else "Login Succeeded");
}
