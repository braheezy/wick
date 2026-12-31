// Wick control v1. Requests begin with "1 OPC N" and a single ASCII run ID.
// Only fixed operations cross the console. Paths and volume names stay local.
const std = @import("std");

// Fixture run budget. Serial image sessions reuse the digit after exit.
pub const runs_max = 8;
comptime {
    std.debug.assert(runs_max <= 9);
    std.debug.assert(6 + log_chunk * 2 + 2 <= 32); // Header, hex payload, CRLF.
    std.debug.assert(grace_max_s < std.math.maxInt(u8));
}

// Detached streams send at most 12 binary bytes as hex per console frame.
// Each requires a matching ACK before the guest can send the next chunk.
pub const log_chunk = 12;
pub const log_limit = 4096;
pub const grace_max_s = 30;

pub const Mode = enum {
    PUB, // Detached image on the dedicated VM's NAT link.
    NAT, // Foreground image on the same link.
    DET, // Staged image with independent exit and log delivery.
    LOS, // Probe only. Power off after successful image execution, before exit delivery.
    IMG, // Verified image in the private staging export.
    RUN, // Isolated fixture.
    SRC, // Read-only source.
    BAD, // Fail exec after mounting the source.
    BLD, // Source and build volume.
    ERR, // Fail exec after mounting both.
    EDT, // Wait for an atomic edit before building.
    NET, // Build while exchanging UDP with the host-local service.
    LOC, // Same workload using guest loopback.
    WIN, // Windowed host HTTP broker.
    GET, // Host HTTP broker.
    TCP, // Guest TCP loopback control.
    FUL, // Exercise a full build volume.

    pub fn connected(self: Mode) bool {
        return self.host() or self == .LOC or self == .TCP;
    }

    pub fn host(self: Mode) bool {
        return self == .PUB or self == .NAT or self == .NET or self == .GET or self == .WIN;
    }

    pub fn image(self: Mode) bool {
        return switch (self) {
            .IMG, .DET, .PUB, .NAT, .LOS => true,
            else => false,
        };
    }

    pub fn volume(self: Mode) bool {
        return switch (self) {
            .BLD, .ERR, .EDT, .FUL, .NET, .LOC, .GET, .WIN, .TCP => true,
            .PUB, .NAT, .DET, .LOS, .IMG, .RUN, .SRC, .BAD => false,
        };
    }
};

pub const Request = struct {
    mode: Mode,
    id: u8,
    // Image starts append 16 hex digits of host CLOCK_REALTIME nanoseconds.
    // This still fits a single 32-byte console frame with CRLF.
    unix_ns: ?u63 = null,

    pub fn decode(frame: []const u8) !Request {
        if (frame.len != 8 and frame.len != 25) return error.InvalidRequest;
        if (!std.mem.eql(u8, frame[0..2], "1 ") or frame[5] != ' ' or
            frame[frame.len - 1] != '\n') return error.InvalidRequest;
        const mode = std.meta.stringToEnum(Mode, frame[2..5]) orelse return error.InvalidRequest;
        if (!validId(mode, frame[6])) return error.InvalidRequest;
        var request = Request{ .mode = mode, .id = frame[6] };
        if (frame.len == 25) {
            if (!mode.image() or frame[7] != ' ') return error.InvalidRequest;
            for (frame[8..24]) |ch| if (!std.ascii.isHex(ch)) return error.InvalidRequest;
            request.unix_ns = std.fmt.parseInt(u63, frame[8..24], 16) catch return error.InvalidRequest;
        }
        return request;
    }

    fn validId(mode: Mode, byte: u8) bool {
        if (std.ascii.isDigit(byte)) return true;
        if (mode != .DET and mode != .PUB) return false;
        _ = slots.decode(byte, slots.bank_size) catch return false;
        return true;
    }

    pub fn encode(self: Request, output: []u8) !usize {
        std.debug.assert(validId(self.mode, self.id));
        if (self.unix_ns) |ns| {
            std.debug.assert(self.mode.image());
            return (try std.fmt.bufPrint(output, "1 {s} {c} {x:0>16}\n", .{ @tagName(self.mode), self.id, ns })).len;
        }
        return (try std.fmt.bufPrint(output, "1 {s} {c}\n", .{ @tagName(self.mode), self.id })).len;
    }
};

comptime {
    for (std.enums.values(Mode)) |mode| std.debug.assert(@tagName(mode).len == 3);
}

test "Wick v1 operations round trip with fixed framing" {
    for (std.enums.values(Mode)) |mode| {
        var bytes: [8]u8 = undefined;
        const request = Request{ .mode = mode, .id = '3' };
        const len = try request.encode(&bytes);
        try std.testing.expectEqual(request, try Request.decode(bytes[0..len]));
    }
    for ([_][]const u8{ "", "1 BLD 0", "1 XXX 3\n", "2 RUN 1\n", "1 FUL x\n", "1 RUN 11\n" }) |bad| {
        try std.testing.expectError(error.InvalidRequest, Request.decode(bad));
    }
}

test "pool IDs keep fixed launch framing and exclude the volume ACK" {
    const t = std.testing;
    var bytes: [32]u8 = undefined;
    for ([_]Mode{ .DET, .PUB }) |mode| {
        for (0..slots.max) |index| {
            const req = Request{ .mode = mode, .id = slots.id(index), .unix_ns = 1 };
            const len = try req.encode(&bytes);
            try t.expectEqual(25, len);
            try t.expectEqual(req, try Request.decode(bytes[0..len]));
        }
    }
    for ([_][]const u8{ "1 DET V\n", "1 PUB x\n", "1 RUN a\n" }) |bad| {
        try t.expectError(error.InvalidRequest, Request.decode(bad));
    }
}

test "image clock is bounded and cannot extend a fixture command" {
    var bytes: [32]u8 = undefined;
    const request = Request{ .mode = .DET, .id = '2', .unix_ns = 0x123456789abcdef };
    const size = try request.encode(&bytes);
    try std.testing.expectEqualStrings("1 DET 2 0123456789abcdef\n", bytes[0..size]);
    try std.testing.expectEqual(request, try Request.decode(bytes[0..size]));
    for ([_][]const u8{
        "1 RUN 2 0123456789abcdef\n", "1 IMG 1 ffffffffffffffff\n",
        "1 IMG 1 0123456789abcde_\n", "1 IMG 1 0\n",
    }) |bad| try std.testing.expectError(error.InvalidRequest, Request.decode(bad));
}

// Wick v2. One command grants one event. Eight hex digits identify a job
// across slot reuse. Zero is reserved for session-wide messages.
pub const Frame = struct {
    pub const done = "2 D 00000000\n";
    op: enum(u8) {
        hold = 'H',
        build = 'B',
        cancel = 'K',
        next = 'N',
        stop = 'S',
        tick = 'T',
        busy = 'F',
        started = 'A',
        stdout = 'O',
        stderr = 'E',
        exit = 'X',
        drained = 'Z',
        done = 'D',
    },
    id: u32 = 0,
    data: []const u8 = "",

    pub fn decode(line: []const u8) !Frame {
        if (line.len < 12 or line.len > 31 or !std.mem.startsWith(u8, line, "2 ") or
            line[3] != ' ') return error.BadFrame;
        const op = std.enums.fromInt(@FieldType(Frame, "op"), line[2]) orelse return error.BadFrame;
        for (line[4..12]) |c| if (!std.ascii.isHex(c)) return error.BadFrame;
        const id = try std.fmt.parseInt(u32, line[4..12], 16);
        const global = op == .done or op == .tick or op == .next or op == .stop or op == .drained;
        if (global != (id == 0)) return error.BadFrame;
        const payload = op == .stdout or op == .stderr or op == .exit;
        if (!payload and line.len != 12) return error.BadFrame;
        if (payload and (line.len < 14 or line[12] != ' ')) return error.BadFrame;
        const data = if (payload) line[13..] else "";
        for (data) |byte| if (!std.ascii.isPrint(byte)) return error.BadFrame;
        if (op == .exit) {
            for (data) |byte| if (!std.ascii.isDigit(byte)) return error.BadFrame;
            _ = try std.fmt.parseInt(u8, data, 10);
        }
        return .{ .op = op, .id = id, .data = data };
    }

    pub fn encode(self: Frame, out: []u8) !usize {
        const text = try std.fmt.bufPrint(out, "2 {c} {x:0>8}{s}{s}\n", .{
            @backingInt(self.op), self.id, if (self.data.len == 0) "" else " ", self.data,
        });
        _ = try decode(text[0 .. text.len - 1]);
        return text.len;
    }
};

test "v2 correlates generations and bounds payloads" {
    var buf: [32]u8 = undefined;
    const frame = Frame{ .op = .stdout, .id = 0xf00d1234, .data = "hello" };
    const n = try frame.encode(&buf);
    try std.testing.expectEqualStrings("2 O f00d1234 hello\n", buf[0..n]);
    try std.testing.expectEqual(frame.id, (try Frame.decode(buf[0 .. n - 1])).id);
    for ([_][]const u8{
        "2 K 00000000",
        "2 S 00000001",
        "2 A 0000000g",
        "2 K 00000001 x",
        "2 X 00000001 256",
        "2 E 00000001 a\nb",
    }) |line| {
        if (Frame.decode(line)) |_| return error.AcceptedInvalidFrame else |_| {}
    }
}

// The optional v1 J/M suffix contains space-prefixed printable arguments.
// Nine fixed bytes plus the suffix (including optional D) fit in 25 bytes.
pub const InlineExec = struct {
    const capacity = 15;
    bytes: [capacity]u8 = @splat(0),
    len: u8 = 0,

    // Pool v1 J/M suffix "+" selects staged JSON with a separate stdin pipe.
    // Inline argument lists always start with a space.
    stdin: bool = false,
    // D before the J/M suffix discards exec output in the guest.
    detached: bool = false,
    // J/M T and I stage terminal argv and carry rows/columns in hex.
    tty: bool = false,
    size: u32 = 24 << 16 | 80,

    pub fn setSize(self: *InlineExec, size: u32) void {
        std.debug.assert(self.tty);
        self.size = size;
        _ = std.fmt.bufPrint(&self.bytes, "{c}{x:0>8}", .{ @as(u8, if (self.stdin) 'I' else 'T'), size }) catch unreachable;
    }

    pub fn suffix(self: *const InlineExec) []const u8 {
        if (self.tty) return self.bytes[0..9];
        if (self.stdin) return "+";
        return self.bytes[0..self.len];
    }

    // Called only after ExecConfig.validate. Fall back without truncation.
    pub fn pack(config: ExecConfig) InlineExec {
        if (config.Tty) {
            var tty_exec = InlineExec{ .tty = true, .stdin = config.AttachStdin };
            tty_exec.setSize(tty_exec.size);
            return tty_exec;
        }
        if (config.AttachStdin) return .{ .stdin = true };
        if (config.User.len != 0 or config.Privileged) return .{};
        if (config.WorkingDir.len != 0 or (config.Env != null and config.Env.?.len != 0)) return .{};
        var result: InlineExec = .{};
        for (config.Cmd) |arg| {
            if (arg.len == 0 or arg.len >= capacity - result.len) return .{};
            for (arg) |c| if (c < '!' or c > '~') return .{};
            result.bytes[result.len] = ' ';
            result.len += 1;
            @memcpy(result.bytes[result.len..][0..arg.len], arg);
            result.len += @intCast(arg.len);
        }
        return result;
    }

    pub fn decode(data: []const u8) !InlineExec {
        const detached = data.len != 0 and data[0] == 'D';
        var result = try decodeArgs(data[@intFromBool(detached)..]);
        result.detached = detached;
        return result;
    }

    fn decodeArgs(data: []const u8) !InlineExec {
        if (data.len == 9 and (data[0] == 'T' or data[0] == 'I')) {
            var bytes: [4]u8 = undefined;
            _ = std.fmt.hexToBytes(&bytes, data[1..]) catch return error.BadServiceCommand;
            const size = std.mem.readInt(u32, &bytes, .big);
            if (size >> 16 == 0 or size & 0xffff == 0) return error.BadServiceCommand;
            var result_tty = InlineExec{ .tty = true, .stdin = data[0] == 'I' };
            result_tty.setSize(size);
            return result_tty;
        }
        if (data.len == 0) return .{};
        if (std.mem.eql(u8, data, "+")) return .{ .stdin = true };
        if (data.len > capacity or data[0] != ' ') return error.BadServiceCommand;
        var space = false;
        for (data) |c| {
            if (c < ' ' or c > '~' or (space and c == ' ')) return error.BadServiceCommand;
            space = c == ' ';
        }
        if (space) return error.BadServiceCommand;
        var result: InlineExec = .{ .len = @intCast(data.len) };
        @memcpy(result.bytes[0..data.len], data);
        return result;
    }

    pub const Args = [(capacity / 2)][]const u8;
    pub fn unpack(self: *const InlineExec, args: *Args) ExecConfig {
        std.debug.assert(self.len > 1);
        var it = std.mem.splitScalar(u8, self.suffix()[1..], ' ');
        var count: usize = 0;
        while (it.next()) |arg| {
            args[count] = arg;
            count += 1;
        }
        return .{ .Cmd = args[0..count], .AttachStdout = true, .AttachStderr = true };
    }
};

test "inline exec preserves argument boundaries or stages the entire request" {
    const t = std.testing;
    var config: ExecConfig = .{ .Cmd = &.{ "echo", "123456789" }, .AttachStdout = true, .AttachStderr = true };
    const packed_args = InlineExec.pack(config);
    const decoded = try InlineExec.decode(packed_args.suffix());
    var args: InlineExec.Args = undefined;
    const copy = decoded.unpack(&args);
    try copy.validate();
    for (config.Cmd, copy.Cmd) |a, b| try t.expectEqualStrings(a, b);
    config.WorkingDir = "/tmp";
    try t.expectEqual(0, InlineExec.pack(config).len);
    config.WorkingDir = "";
    config.Env = &.{"K=v"};
    try t.expectEqual(0, InlineExec.pack(config).len);
    config.Env = null;
    config.AttachStdin = true;
    const interactive = InlineExec.pack(config);
    try t.expectEqual(0, interactive.len);
    try t.expect((try InlineExec.decode(interactive.suffix())).stdin);
    config.AttachStdin = false;
    config.Privileged = true;
    try t.expectEqual(0, InlineExec.pack(config).len);
    try config.validate();
    config.Privileged = false;
    for ([_][]const u8{ "", "a b", "a\n", "1234567890" }) |arg| {
        config.Cmd = &.{ "echo", arg };
        try t.expectEqual(0, InlineExec.pack(config).len);
    }
    for ([_][]const u8{ "x", " ", " a ", " a  b", " a\n", " 123456789012345" }) |bad|
        try t.expectError(error.BadServiceCommand, InlineExec.decode(bad));
}

// v1 J carries the run ID and two hex digits naming an ExecCreate.
// Lowercase o/e/x replies echo both tags. Each is acknowledged like a log.
pub const exec_max = 8192;
pub const exec_chunk = 10;
comptime {
    std.debug.assert(9 + exec_chunk * 2 + 2 <= 32);
}

// Only dispatched commands advance the wire serial. Zero means no command.
pub fn nextSerial(last: u8) u8 {
    return if (last == 255) 1 else last + 1;
}

pub fn execPath(run: u8, serial: u8, slot: u16) [12]u8 {
    var path: [12]u8 = undefined;
    _ = std.fmt.bufPrint(&path, "exec-{x:0>2}{x:0>2}-{x:0>2}", .{ slot / slots.bank_size, run, serial }) catch unreachable;
    return path;
}

// Docker Engine API v1.52 ExecConfig. Revalidate in the guest.
pub const ExecConfig = struct {
    Cmd: []const []const u8,
    WorkingDir: []const u8 = "",
    Env: ?[]const []const u8 = null,
    User: []const u8 = "",
    Privileged: bool = false,
    AttachStdin: bool = false,
    AttachStdout: bool = false,
    AttachStderr: bool = false,
    Tty: bool = false,
    Detach: bool = false,

    pub fn validate(self: ExecConfig) !void {
        if (self.Cmd.len == 0 or self.Cmd.len > 32 or self.Cmd[0].len == 0 or
            self.Detach or self.AttachStdout != self.AttachStderr) return error.UnsupportedExec;
        if (self.User.len != 0) _ = try @import("../container/identity.zig").execSpec(self.User);
        if (self.WorkingDir.len != 0 and self.WorkingDir[0] != '/') return error.InvalidDirectory;
        if (std.mem.indexOfScalar(u8, self.WorkingDir, 0) != null) return error.InvalidDirectory;
        for (self.Cmd) |arg| {
            if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
        }
        const env = self.Env orelse return;
        if (env.len > 64) return error.InvalidEnvironment;
        for (env) |entry| {
            const key = std.mem.sliceTo(entry, '=');
            // Moby v28.5.1 daemon/exec.go ContainerExecCreate uses
            // container/env.go ReplaceOrAppendEnvValues: a bare key unsets.
            if (key.len == 0 or std.mem.indexOfScalar(u8, entry, 0) != null)
                return error.InvalidEnvironment;
        }
    }
};

// The seven-byte legacy greetings always mean two slots. A space and
// decimal capacity before LF select a different bounded service pool.
const slots = @import("slots.zig");

// Wick pool v1. Each suffix selects one pinned service by bank and ID.
// The tag encodes a nonempty subset of PID, network and IPC joins.
pub const NamespaceJoin = enum(u8) {
    pid = 'P',
    network = 'N',
    pid_network = 'Q',
    ipc = 'I',
    pid_ipc = 'J',
    network_ipc = 'B',
    pid_network_ipc = 'A',

    pub const Flags = packed struct(u3) {
        pid: bool,
        network: bool,
        ipc: bool,
    };

    const tags = [_]NamespaceJoin{ .pid, .network, .pid_network, .ipc, .pid_ipc, .network_ipc, .pid_network_ipc };

    pub fn encode(flags: Flags) NamespaceJoin {
        const bits: u3 = @bitCast(flags);
        std.debug.assert(bits != 0);
        return tags[bits - 1];
    }

    fn decode(tag: u8) !Flags {
        for (tags, 1..) |kind, bits| {
            if (@backingInt(kind) == tag) return @bitCast(@as(u3, @intCast(bits)));
        }
        return error.BadServiceCommand;
    }
};

// Wick pool v1 DET/PUB suffix after the stream digit. H selects
// the guest's initial namespace. P names a private owner by bank and ID.
// S and L are mutually exclusive PIPE grants for secrets and launch JSON.
pub const StartOptions = struct {
    host_network: bool = false,
    extraction: bool = false,
    mode: @import("stream_wire.zig").Mode = .none,
    packet: enum { none, secrets, settings } = .none,
    pid: union(enum) { private, host, service: u16 } = .private,
    network_peer: ?u16 = null,
    ipc_peer: ?u16 = null,
    shareable_shm: ?u32 = null,

    // Pool v1 has three printable bytes left after the settings marker.
    // Encode a 4 KiB page count minus one as 2 + 6 + 6 bits.
    pub fn shareable(bytes: u32) [3]u8 {
        std.debug.assert(bytes >= 4096 and bytes <= 64 << 20 and bytes % 4096 == 0);
        const pages = bytes / 4096 - 1;
        return .{ @intCast('a' + (pages >> 12)), @intCast('0' + ((pages >> 6) & 63)), @intCast('0' + (pages & 63)) };
    }

    pub fn decode(bytes: []const u8, count: usize, allow_host: bool) !StartOptions {
        var result = StartOptions{};
        if (bytes.len != 0) result.packet = switch (bytes[0]) {
            'S' => .secrets,
            'L' => .settings,
            else => .none,
        };
        const tail = bytes[@intFromBool(result.packet != .none)..];
        if (tail.len == 0) return result;
        if (std.mem.eql(u8, tail, "H") and allow_host) {
            result.pid = .host;
        } else if (tail.len == 3 and tail[0] >= 'a' and tail[0] <= 'd') {
            for (tail[1..]) |c| if (c < '0' or c > '0' + 63) return error.BadServiceCommand;
            const pages = (@as(u32, tail[0] - 'a') << 12) | (@as(u32, tail[1] - '0') << 6) | (tail[2] - '0');
            result.shareable_shm = (pages + 1) * 4096;
        } else if (tail.len == 3) {
            const flags = try NamespaceJoin.decode(tail[0]);
            const peer = try slots.resolve(tail[1], tail[2], count);
            if (flags.ipc) result.ipc_peer = peer;
            if (flags.network) result.network_peer = peer;
            if (flags.pid) result.pid = .{ .service = peer };
        } else return error.BadServiceCommand;
        return result;
    }
};

test "service namespace tags select only the requested joins" {
    const t = std.testing;
    for ("PNQIJBA", 1..) |tag, mask| {
        const suffix = [_]u8{ 'L', tag, ' ', '2' };
        const options = try StartOptions.decode(&suffix, 2, false);
        try t.expectEqual(mask & 1 != 0, options.pid == .service);
        if (options.pid == .service) try t.expectEqual(1, options.pid.service);
        try t.expectEqual(mask & 2 != 0, options.network_peer == 1);
        try t.expectEqual(mask & 4 != 0, options.ipc_peer == 1);
        try t.expectEqual(tag, @backingInt(NamespaceJoin.encode(.{
            .pid = options.pid == .service,
            .network = options.network_peer != null,
            .ipc = options.ipc_peer != null,
        })));
    }
    try t.expectError(error.BadServiceCommand, StartOptions.decode("Z 2", 2, false));
}

test "guest host PID requires negotiated support and a distinct suffix" {
    const t = std.testing;
    const start = try StartOptions.decode("SH", 3, true);
    try t.expect(start.packet == .secrets and start.pid == .host);
    const joined = try StartOptions.decode("LN 2", 3, false);
    try t.expect(joined.packet == .settings and joined.pid == .private and joined.network_peer == 1);
    try t.expectError(error.BadServiceCommand, StartOptions.decode("N 2P 1", 3, true));
    const launch = try StartOptions.decode("LP 2", 3, false);
    try t.expect(launch.packet == .settings and launch.pid.service == 1);
    try t.expect((try StartOptions.decode("", 3, true)).pid == .private);
    try t.expectEqual(1, (try StartOptions.decode("SP 2", 3, true)).pid.service);
    try t.expectError(error.BadServiceCommand, StartOptions.decode("H", 3, false));
    for ([_][]const u8{ "SHH", "PH", "HS", "P 1H", "HH", "SS", "LS", "SL", "LL", "HL" }) |suffix| {
        try t.expectError(error.BadServiceCommand, StartOptions.decode(suffix, 3, true));
    }
}

pub const PoolMode = enum {
    PAIR,
    PIPE,
    PAGE,
    SYNC,

    pub fn encode(self: PoolMode, output: *[32]u8, count: usize) usize {
        std.debug.assert(count > 0 and count <= slots.max);
        @memcpy(output[0..2], "1 ");
        @memcpy(output[2..6], @tagName(self));
        if (count == slots.legacy) {
            output[6] = '\n';
            return 7;
        }
        const tail = std.fmt.bufPrint(output[6..], " {d}\n", .{count}) catch unreachable;
        return 6 + tail.len;
    }

    // Wick pool v1. Only a VM with a dedicated orphan reaper can
    // accept host-PID starts. Preserve the original greeting otherwise.
    pub fn encodePool(self: PoolMode, output: *[32]u8, count: usize, host_pid: bool) usize {
        if (!host_pid) return self.encode(output, count);
        std.debug.assert(count > 0 and count <= slots.max);
        const bytes = std.fmt.bufPrint(output, "1 {s} {d} H\n", .{ @tagName(self), count }) catch unreachable;
        return bytes.len;
    }

    pub const Greeting = struct { mode: PoolMode, count: u16, host_pid: bool = false };

    pub fn decode(frame: []const u8) !?Greeting {
        if (frame.len < 6 or !std.mem.startsWith(u8, frame, "1 ")) return null;
        const mode = std.meta.stringToEnum(PoolMode, frame[2..6]) orelse return null;
        if (frame.len == 7 and frame[6] == '\n') return .{ .mode = mode, .count = slots.legacy };
        const host_pid = std.mem.endsWith(u8, frame, " H\n");
        const len = if (host_pid) frame.len - 2 else frame.len;
        if (len < 9 or len > 12) return error.BadGreeting;
        if (frame[6] != ' ' or frame[frame.len - 1] != '\n') return error.BadGreeting;
        return .{ .mode = mode, .count = try slots.capacity(frame[7 .. len - 1]), .host_pid = host_pid };
    }
};

test "pool greetings preserve legacy wire bytes and reject unsupported capacities" {
    var output: [32]u8 = undefined;
    const t = std.testing;
    for ([_]PoolMode{ .PAIR, .PIPE, .PAGE, .SYNC }) |mode| {
        for (1..slots.max + 1) |count| {
            const len = mode.encode(&output, count);
            const decoded = (try PoolMode.decode(output[0..len])).?;
            try t.expectEqual(count, decoded.count);
            try t.expectEqual(mode, decoded.mode);
            try t.expect(!decoded.host_pid);
            const extended = mode.encodePool(&output, count, true);
            const granted = (try PoolMode.decode(output[0..extended])).?;
            try t.expectEqual(count, granted.count);
            try t.expectEqual(mode, granted.mode);
            try t.expect(granted.host_pid);
        }
    }
    try t.expectError(error.InvalidSlotCount, PoolMode.decode("1 PAIR 0\n"));
    try t.expectError(error.InvalidSlotCount, PoolMode.decode("1 PAIR 01\n"));
    try t.expect(try PoolMode.decode("1 STOP\n") == null);
}

// Pool stats fit one 32-byte console record, including CRLF. Memory is
// charged in pages. Reject counters outside the wire range instead of wrapping.
pub const Sample = struct {
    cpu_us: u48,
    memory_kib: u32,
    pids: u16,

    pub fn encode(self: Sample) [24]u8 {
        var bytes: [12]u8 = undefined;
        std.mem.writeInt(u48, bytes[0..6], self.cpu_us, .big);
        std.mem.writeInt(u32, bytes[6..10], self.memory_kib, .big);
        std.mem.writeInt(u16, bytes[10..12], self.pids, .big);
        return std.fmt.bytesToHex(bytes, .lower);
    }

    pub fn decode(data: []const u8) !Sample {
        if (data.len != 24) return error.BadGuestFrame;
        var bytes: [12]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, data) catch return error.BadGuestFrame;
        return .{
            .cpu_us = std.mem.readInt(u48, bytes[0..6], .big),
            .memory_kib = std.mem.readInt(u32, bytes[6..10], .big),
            .pids = std.mem.readInt(u16, bytes[10..12], .big),
        };
    }
};

test "pool stats counters have fixed widths and strict framing" {
    const sample = Sample{ .cpu_us = 0x123456789abc, .memory_kib = 4096, .pids = 17 };
    const frame = sample.encode();
    try std.testing.expectEqualStrings("123456789abc000010000011", &frame);
    try std.testing.expectEqual(sample, try Sample.decode(&frame));
    try std.testing.expectError(error.BadGuestFrame, Sample.decode(frame[1..]));
    try std.testing.expectError(error.BadGuestFrame, Sample.decode("123456789abc00001000001z"));
}

// Wick control v1, L request and l result. Signal numbers follow Linux
// 6.12.121 include/uapi/asm-generic/signal.h on arm64, never Darwin.
pub const Lifecycle = struct {
    pub const pause = 32;
    pub const unpause = 33;
    pub const restart = 64;
    pub const signals = [_][]const u8{
        "",     "HUP",   "INT",  "QUIT", "ILL",  "TRAP", "ABRT", "BUS",    "FPE",
        "KILL", "USR1",  "SEGV", "USR2", "PIPE", "ALRM", "TERM", "STKFLT", "CHLD",
        "CONT", "STOP",  "TSTP", "TTIN", "TTOU", "URG",  "XCPU", "XFSZ",   "VTALRM",
        "PROF", "WINCH", "IO",   "PWR",  "SYS",
    };

    // K (stop) and L (restart) carry an optional Linux signal suffix.
    // Keep the original frame for the default SIGTERM.
    pub const Command = struct {
        code: u8,
        sig: u8 = 15,

        pub fn pack(self: Command) u16 {
            return self.code | (@as(u16, if (self.sig == 15) 0 else self.sig) << 8);
        }

        pub fn frame(word: u16, output: []u8, op: u8, id: u8) ![]const u8 {
            const code = (word & 255) - @as(u16, @intFromBool(op == 'K'));
            const sig = word >> 8;
            if (sig == 0) return std.fmt.bufPrint(output, "1 {c} {c} {d}\n", .{ op, id, code });
            return std.fmt.bufPrint(output, "1 {c} {c} {d}:{d}\n", .{ op, id, code, sig });
        }

        pub fn parse(bytes: []const u8) !Command {
            var parts = std.mem.splitScalar(u8, bytes, ':');
            const number = parts.first();
            if (number.len == 0 or number.len > 2) return error.BadServiceCommand;
            for (number) |c| if (!std.ascii.isDigit(c)) return error.BadServiceCommand;
            const code = try std.fmt.parseInt(u8, number, 10);
            const sig = if (parts.next()) |value| try parseSignal(value) else 15;
            if (parts.next() != null) return error.BadServiceCommand;
            return .{ .code = code, .sig = sig };
        }
    };

    pub fn valid(code: u8) bool {
        return (code > 0 and code <= unpause) or (code >= restart and code <= restart + grace_max_s);
    }

    // Engine v1.52 ContainerCreate Config.StopSignal overrides OCI
    // image-spec v1.1.1 config.md StopSignal. Inspect retains the spelling.
    pub const StoredSignal = struct {
        bytes: [32]u8 = @splat(0),
        len: u8 = 0,
        number: u8 = 15,

        pub fn set(self: *StoredSignal, explicit: []const u8, image: ?[]const u8) !void {
            const value = if (explicit.len != 0) explicit else image orelse "";
            if (value.len > self.bytes.len) return error.UnsupportedSignal;
            self.number = if (value.len == 0) 15 else try parseSignal(value);
            self.len = @intCast(value.len);
            @memcpy(self.bytes[0..value.len], value);
        }

        pub fn get(self: *const StoredSignal) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn signal(query: []const u8) !u8 {
        if (query.len == 0) return 9;
        if (!std.mem.startsWith(u8, query, "?signal=")) return error.UnsupportedSignal;
        return parseSignal(query["?signal=".len..]);
    }

    pub fn parseSignal(value: []const u8) !u8 {
        if (value.len == 0) return error.UnsupportedSignal;
        if (std.ascii.isDigit(value[0])) {
            for (value) |c| if (!std.ascii.isDigit(c)) return error.UnsupportedSignal;
            const n = std.fmt.parseInt(u8, value, 10) catch return error.UnsupportedSignal;
            if (n == 0 or n >= signals.len) return error.UnsupportedSignal;
            return n;
        }
        const name = if (std.ascii.startsWithIgnoreCase(value, "SIG")) value[3..] else value;
        for (signals[1..], 1..) |candidate, i| {
            if (std.ascii.eqlIgnoreCase(candidate, name)) return @intCast(i);
        }
        return error.UnsupportedSignal;
    }
};

test "terminal exec stages argv and preserves dimensions and stdin" {
    for ([_]bool{ true, false }) |stdin| {
        var request = InlineExec.pack(.{ .Cmd = &.{"sh"}, .Tty = true, .AttachStdin = stdin, .AttachStdout = true, .AttachStderr = true });
        request.setSize(31 << 16 | 97);
        const decoded = try InlineExec.decode(request.suffix());
        try std.testing.expect(decoded.tty and decoded.stdin == stdin and decoded.len == 0);
        try std.testing.expectEqual(request.size, decoded.size);
    }
    for ([_][]const u8{ "I00000061", "T001f0000", "I001f006g", "T001f006", "X001f0061" }) |bad|
        try std.testing.expectError(error.BadServiceCommand, InlineExec.decode(bad));
}

test "stop signal precedence, Linux numbers and lifecycle wire frames" {
    const t = std.testing;
    var signal: Lifecycle.StoredSignal = .{};
    try signal.set("", null);
    try t.expectEqual(15, signal.number);
    try signal.set("", "SIGQUIT");
    try t.expectEqual(3, signal.number);
    try signal.set("usr1", "SIGQUIT");
    try t.expectEqual(10, signal.number);
    try t.expectEqualStrings("usr1", signal.get());
    try t.expectError(error.UnsupportedSignal, signal.set("0", "SIGQUIT"));
    var buf: [32]u8 = undefined;
    const command = Lifecycle.Command{ .code = 31, .sig = signal.number };
    try t.expectEqualStrings("1 K 2 30:10\n", try Lifecycle.Command.frame(command.pack(), &buf, 'K', '2'));
    const restart = Lifecycle.Command{ .code = Lifecycle.restart + 30, .sig = 12 };
    const frame = try Lifecycle.Command.frame(restart.pack(), &buf, 'L', '2');
    try t.expectEqualStrings("1 L 2 94:12\n", frame);
    try t.expectEqual(restart, try Lifecycle.Command.parse(frame[6 .. frame.len - 1]));
    try t.expectEqual(15, (try Lifecycle.Command.parse("10")).sig);
    try t.expectError(error.BadServiceCommand, Lifecycle.Command.parse("10:2:3"));
    try t.expectError(error.UnsupportedSignal, Lifecycle.Command.parse("10:0"));
}

test "detached exec suffix preserves staged and inline command modes" {
    const t = std.testing;
    const inline_args = try InlineExec.decode("D echo ok");
    try t.expect(inline_args.detached);
    try t.expectEqualStrings(" echo ok", inline_args.suffix());
    var args: InlineExec.Args = undefined;
    try t.expectEqualStrings("ok", inline_args.unpack(&args).Cmd[1]);
    const staged = try InlineExec.decode("D");
    try t.expect(staged.detached and staged.len == 0);
    const tty = try InlineExec.decode("DT00180050");
    try t.expect(tty.detached and tty.tty and !tty.stdin);
    try t.expectError(error.BadServiceCommand, InlineExec.decode("DD"));
    try (ExecConfig{ .Cmd = &.{"true"} }).validate();
    try t.expectError(error.UnsupportedExec, (ExecConfig{
        .Cmd = &.{"true"},
        .AttachStdout = true,
    }).validate());
}

test "pool IPC suffix retains all supported page counts and rejects malformed frames" {
    const t = std.testing;
    var size: u32 = 4096;
    while (size <= 64 << 20) : (size += 4096) {
        const payload = StartOptions.shareable(size);
        const decoded = try StartOptions.decode(&payload, 2, false);
        try t.expectEqual(size, decoded.shareable_shm.?);
        try t.expect(decoded.pid == .private and decoded.ipc_peer == null);
    }
    const both = try StartOptions.decode("LB 2", 2, false);
    try t.expect(both.ipc_peer == 1 and both.network_peer == 1 and both.pid == .private);
    const joined = try StartOptions.decode("LI 2", 2, false);
    try t.expect(joined.ipc_peer == 1 and joined.packet == .settings and joined.pid == .private);
    for ([_][]const u8{ "a0", "a/0", "e00", "dp0", "I 2N 1" }) |suffix| {
        try t.expectError(error.BadServiceCommand, StartOptions.decode(suffix, 2, false));
    }
}

// Optional final-sample prefixes. A tag and two big-endian byte counts
// fit the same console record as Sample without narrowing Linux counters.
pub const Meter = struct {
    kind: enum(u8) { network = 'N', block = 'B', cache = 'M' },
    input: u64 = 0,
    output: u64 = 0,

    pub fn encode(self: Meter) [23]u8 {
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], self.input, .big);
        std.mem.writeInt(u64, bytes[8..16], self.output, .big);
        var result: [23]u8 = undefined;
        result[0] = @backingInt(self.kind);
        _ = std.base64.standard_no_pad.Encoder.encode(result[1..], &bytes);
        return result;
    }

    pub fn decode(data: []const u8) !Meter {
        if (data.len != 23) return error.BadGuestFrame;
        var bytes: [16]u8 = undefined;
        std.base64.standard_no_pad.Decoder.decode(&bytes, data[1..]) catch return error.BadGuestFrame;
        const value = Meter{
            .kind = switch (data[0]) {
                'N' => .network,
                'B' => .block,
                'M' => .cache,
                else => return error.BadGuestFrame,
            },
            .input = std.mem.readInt(u64, bytes[0..8], .big),
            .output = std.mem.readInt(u64, bytes[8..16], .big),
        };
        if (value.kind == .cache and value.output != 0) return error.BadGuestFrame;
        if (!std.mem.eql(u8, data, &value.encode())) return error.BadGuestFrame;
        return value;
    }
};

test "stats extensions preserve full width and reject invalid encodings" {
    const meter = Meter{ .kind = .network, .input = std.math.maxInt(u64), .output = 42 };
    var wire = meter.encode();
    try std.testing.expectEqual(meter, try Meter.decode(&wire));
    wire[0] = 'M';
    try std.testing.expectError(error.BadGuestFrame, Meter.decode(&wire));
    wire[1] = '!';
    try std.testing.expectError(error.BadGuestFrame, Meter.decode(&wire));
}
