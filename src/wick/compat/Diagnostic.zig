// One invocation borrows a canonical path and flag names from the schema.
// Spellings and project locations borrow argv or the invocation arena.
const std = @import("std");
const help = @import("../cli/help.zig");
const Str = []const u8;
const Diagnostic = @This();
const Kind = enum { arguments, command, unknown_command, flag, unknown_flag, missing, boolean, negative };

pub const Location = struct {
    job: bool = false,
    service: ?Str = null,
    field: ?Str = null,
    index: ?usize = null,

    fn render(self: Location, out: *std.Io.Writer) !void {
        if (self.service == null and self.field == null) return;
        try out.writeAll("\n       At ");
        if (self.service) |name| try out.print("{s}.{s}", .{ if (self.job) "jobs" else "services", spelling(name) });
        if (self.field) |field| {
            if (self.service != null) try out.writeByte('.');
            try out.writeAll(spelling(field));
        }
        if (self.index) |index| try out.print("[{d}]", .{index});
    }
};

file: ?Str = null,
bind_path: ?Str = null,
host_ip: []const u8 = "127.0.0.1",
host_port: ?u16 = null,
location: Location = .{},
reason: ?anyerror = null,
compose: bool = false,
path: Str = "",
kind: Kind = .arguments,
name: Str = "",
short: u8 = 0,

pub fn record(self: *Diagnostic, kind: Kind, name: Str, short: u8) void {
    self.kind = kind;
    self.name = name;
    self.short = short;
}

// Never echo values, control sequences or arbitrary positional arguments.
fn spelling(raw: Str) Str {
    if (raw.len == 0 or raw.len > 64) return "<invalid>";
    for (raw) |ch| switch (ch) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.' => {},
        else => return "<invalid>",
    };
    return raw;
}

fn flag(self: Diagnostic, out: *std.Io.Writer) !void {
    if (self.short != 0) try out.print("-{c} (", .{self.short});
    try out.print("--{s}", .{self.name});
    if (self.short != 0) try out.writeByte(')');
}

fn helpPath(self: Diagnostic) Str {
    const catalog = @import("../cli/catalog.zig");
    const rows: []const catalog.Row = if (self.compose) &catalog.compose else &catalog.root;
    const name = std.mem.sliceTo(self.path, ' ');
    for (rows) |row| {
        if (row.summary.len != 0 and std.mem.eql(u8, row.name, name)) return name;
    }
    return "";
}

// Zig error tags are static. Split their words without printing argument
// values or maintaining a second catalogue of Compose features.
fn words(out: *std.Io.Writer, name: Str) !void {
    for (name, 0..) |byte, i| {
        const upper = std.ascii.isUpper(byte);
        const next_lower = i + 1 < name.len and std.ascii.isLower(name[i + 1]);
        const prev_upper = i > 0 and std.ascii.isUpper(name[i - 1]);
        if (i > 0 and upper and (!prev_upper or next_lower)) try out.writeByte(' ');
        const acronym = upper and !next_lower and (prev_upper or i + 1 < name.len);
        try out.writeByte(if (acronym) byte else std.ascii.toLower(byte));
    }
}

fn unsupportedFeature(err: anyerror) ?Str {
    const name = @errorName(err);
    return std.mem.cutPrefix(u8, name, "Unsupported") orelse std.mem.cutSuffix(u8, name, "Unsupported");
}

pub fn isCompatibilityError(err: anyerror) bool {
    return err == error.Usage or err == error.NotYetSupported or unsupportedFeature(err) != null;
}

fn networkFailure(err: anyerror) ?Str {
    return switch (err) {
        error.InvalidSubnet => " needs an aligned IPv4 subnet with a prefix from /8 to /30.",
        error.DuplicateIPAddress => " cannot assign the same IPv4 address to multiple containers.",
        error.ConflictingNetworkDefinition => " found conflicting settings for the same network across the selected containers.",
        error.NetworkOverlap => " cannot use a subnet overlapping loopback or Wick’s internal networks.",
        error.InvalidGateway => " needs a usable gateway address within the subnet.",
        error.AddressOutsidePool => " needs a service IPv4 address inside the subnet, excluding the network, gateway and broadcast addresses.",
        error.StaticAddressNeedsSubnet => " needs a network with an IPv4 subnet to assign a static address.",
        error.UnsupportedIPAM => " supports one IPv4 subnet per bridge with the default IPAM driver and no driver options.",
        error.NetworkInUse => " cannot join the requested network while an incompatible network is in use.",
        else => null,
    };
}

fn failure(out: *std.Io.Writer, err: anyerror) !void {
    const reason: ?Str = switch (err) {
        error.ConflictingTerminalFlags => " --tty and --no-tty cannot be used together.",
        error.ExpectedTerminal => " the input device is not a TTY.",
        error.TtyRequiresAnsi => " cannot use tty progress with ANSI disabled. Use --progress=plain or enable ANSI.",
        error.PlainWithAnsi => " cannot use plain progress with forced ANSI. Use --progress=tty or disable forced ANSI.",
        error.WaitInDryRun => " wait is not supported in dry-run mode.",
        error.InteractiveExecInDryRun => " cannot perform interactive exec in dry-run mode.",
        error.InteractiveAttachInDryRun => " cannot perform interactive attach in dry-run mode.",
        error.UnsupportedTmpfs => " supports only a private /tmp without mount options.",
        error.UnsupportedPullPlatform => " supports only linux/arm64 and linux/arm64/v8 pulls.",
        error.InvalidReadOnly => " requires read_only to be true or false.",
        error.InvalidStdinOpen => " requires stdin_open to be true or false.",
        error.InvalidAttach => " requires attach to be true or false.",
        error.InvalidDisableEnvFile => " requires COMPOSE_DISABLE_ENV_FILE to be a boolean such as true or false.",
        error.InvalidBuildRetries => " requires WICK_BUILD_RETRIES to be an integer from 0 to 5.",
        error.RegistryManifestUnavailable => " could not fetch the base image manifest. The registry returned a server error.",
        error.InvalidVolumeTarget => " cannot mount at this container path. Use an absolute path outside /proc with no empty, '.' or '..' components below the root.",
        error.PortPermissionDenied => " cannot publish this port because macOS denied permission. Choose a host port above 1023 and keep the container port unchanged.",
        error.PortAlreadyInUse => " cannot publish this port because the host address is already in use. Choose another host port or stop the listener.",
        error.NamedServiceScale => " cannot scale a service with container_name above one replica. Remove container_name or set the replica count to one.",
        error.NameInUse => " cannot use a container name already taken by another container or service.",
        error.ReservedContainerName => " cannot use a container ID as a name. Choose a name other than 12 or 64 hexadecimal characters.",
        error.InvalidContainerName => " needs a container name of 2 to 64 characters. Start with a letter or digit and use only letters, digits, dots, underscores or hyphens.",
        error.DockerControlSocketUnavailable => " needs a managed engine with stream support to mount /var/run/docker.sock for engine control.",
        error.MonitorUnavailable => " cannot mount guest monitoring resources. This engine has no read-only monitoring grant for this project.",
        error.ReadOnlyMonitor => " requires read-only guest monitoring mounts. Use :ro on the mount.",
        error.ContainerSetupFailed => " failed before the container command could start. Check wick compose logs for the affected service.",
        error.NoExport => " cannot access the Mac bind mount. Share its directory with --project-ro or --project-rw when starting the engine.",
        error.AutomaticSharingUnavailable => " needs a shared Mac directory. Start the updated local Wick engine to enable automatic sharing.",
        error.OutsideSharedDirectories => " cannot share this Mac path. Use a path under your home directory, /Volumes or /tmp, or start the engine with an explicit project directory.",
        error.InvalidBindSource => " cannot open this Mac path. Check that it exists and is a directory or regular file without symlinks.",
        error.PrivateRuntimeDirectory => " cannot mount Wick’s private files or a directory containing them. Choose a narrower Mac path.",
        error.ReadOnlyProject => " needs write access to a read-only Mac directory. Mark the mount read-only or share the directory with --project-rw.",
        else => networkFailure(err),
    };
    if (reason) |message| return out.writeAll(message);
    if (unsupportedFeature(err)) |label| {
        try out.writeAll(" does not yet support ");
        if (std.mem.endsWith(u8, label, "Field")) try out.writeAll("this ");
        if (label.len == 0) try out.writeAll("this operation") else try words(out, label);
        try out.writeByte('.');
    } else {
        try out.writeAll(" failed (");
        try words(out, @errorName(err));
        try out.writeAll(").");
    }
}

pub fn render(self: Diagnostic, out: *std.Io.Writer, color: bool, unsupported: bool) !void {
    const root: Str = if (self.compose) "wick compose" else "wick";
    const bold: Str = if (color) "\x1b[1m" else "";
    const reset: Str = if (color) "\x1b[0m" else "";
    const red: Str = if (color) "\x1b[31;1m" else "";
    try out.print("{s}error{s}  {s}{s}", .{ red, reset, bold, root });
    if (self.path.len != 0) try out.print(" {s}", .{self.path});
    try out.writeAll(reset);
    if (self.reason) |err| {
        try failure(out, err);
    } else switch (self.kind) {
        .command => try out.writeAll(" is not supported yet."),
        .unknown_command => try out.print(" has no command named '{s}'.", .{spelling(self.name)}),
        .unknown_flag => {
            const short = [_]u8{ '-', self.short };
            try out.print(" has no flag named '{s}'.", .{spelling(if (self.short == 0) self.name else &short)});
        },
        .arguments => try out.writeAll(if (unsupported) " does not support this combination of options." else " received invalid arguments."),
        .flag, .negative => {
            try out.writeAll(" does not yet support ");
            try self.flag(out);
            try out.writeAll(if (self.kind == .negative) " set to false." else ".");
        },
        .missing, .boolean => {
            try out.writeAll(" requires ");
            try out.writeAll(if (self.kind == .boolean) "true or false for " else "a value for ");
            try self.flag(out);
            try out.writeByte('.');
        },
    }
    if (self.file) |path| {
        try out.print("\n       File {f}", .{std.zig.fmtString(path[0..@min(path.len, 160)])});
        if (path.len > 160) try out.writeAll("...");
    }
    if (self.bind_path) |path| {
        try out.print("\n       Mac path {f}", .{std.zig.fmtString(path[0..@min(path.len, 256)])});
        if (path.len > 256) try out.writeAll("...");
    }
    if (self.host_port) |port| try out.print("\n       Host address {s}:{d}", .{ self.host_ip, port });
    try self.location.render(out);
    const topic = self.helpPath();
    try out.print("\n       See {s}wick{s}", .{
        bold, if (self.compose) @as(Str, " compose") else "",
    });
    if (topic.len != 0) try out.print(" {s}", .{topic});
    try out.print(" --help{s}\n", .{reset});
}

pub fn show(self: Diagnostic, err: anyerror, mode: help.Color, env: std.process.Environ) bool {
    var message = self;
    if (err != error.Usage and err != error.NotYetSupported) message.reason = err;
    const color = help.useColor(mode, env, 2);
    var buffer: [1024]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    message.render(&output, color, err == error.NotYetSupported) catch return false;
    @import("../client.zig").writeAll(2, output.buffered()) catch return false;
    return true;
}
