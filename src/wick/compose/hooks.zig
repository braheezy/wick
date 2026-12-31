// Compose spec 2109aa20, 05-services.md post_start and pre_stop.
// All hooks use the same non-interactive ExecConfig as watch sync+exec.
const u = @import("../runtime/util.zig");
const A = u.A;
const V = u.V;
const Str = u.Str;

pub fn command(a: A, spec: V) !@import("commands.zig").Options {
    var result: @import("commands.zig").Options = .{};
    if (u.get(spec, "privileged") != null) return error.PrivilegedExecUnsupported;
    const cmd = u.get(spec, "command") orelse return error.MissingWatchCommand;
    if (cmd != .array or cmd.array.items.len == 0) return error.MissingWatchCommand;
    const argv = try a.alloc(Str, cmd.array.items.len);
    for (argv, cmd.array.items) |*arg, v| arg.* = try u.str(v);
    result.argv = argv;
    result.user = u.field(spec, "user") catch "";
    result.directory = u.field(spec, "working_dir") catch "";
    if (u.get(spec, "environment")) |env| {
        for (env.object.keys(), env.object.values()) |key, v| {
            if (v == .null) continue;
            try result.env.append(a, try u.fmt(a, "{s}={s}", .{ key, try u.str(v) }));
        }
    }
    const config = @import("../transport/protocol.zig").ExecConfig{
        .Cmd = argv,
        .User = result.user,
        .WorkingDir = result.directory,
        .Env = result.env.items,
        .AttachStdout = true,
        .AttachStderr = true,
    };
    try config.validate();
    return result;
}

const std = @import("std");
const Engine = @import("execute.zig").Engine;
const Response = @import("../client.zig").Response;

// Compose v5.8.1 pkg/compose/hook.go keeps separate stdout/stderr tails.
// Bound each stream even if the hook never emits a newline.
pub const Output = struct {
    forward: bool = false,
    streams: [2]Tail = .{ .{}, .{} },

    const Tail = struct {
        bytes: [2048]u8 = @splat(0),
        len: usize = 0,

        fn text(self: *const Tail) Str {
            var lines = std.mem.splitBackwardsScalar(u8, self.bytes[0..self.len], '\n');
            var end = self.len;
            var start = self.len;
            var count: usize = 0;
            while (lines.next()) |line| {
                const offset = end - line.len;
                end = offset -| 1;
                if (std.mem.trim(u8, line, " \r\t").len == 0) continue;
                start = offset;
                count += 1;
                if (count == 10) break;
            }
            return std.mem.trim(u8, self.bytes[start..self.len], " \r\n\t");
        }
    };

    pub fn append(self: *Output, fd: u8, data: Str) void {
        const tail = &self.streams[fd - 1];
        const n = @min(data.len, tail.bytes.len);
        const keep = @min(tail.len, tail.bytes.len - n);
        std.mem.copyForwards(u8, tail.bytes[0..keep], tail.bytes[tail.len - keep .. tail.len]);
        @memcpy(tail.bytes[keep..][0..n], data[data.len - n ..]);
        tail.len = keep + n;
    }

    fn message(self: *const Output) Str {
        const err = self.streams[1].text();
        return if (err.len > 0) err else self.streams[0].text();
    }
};

pub fn run(engine: *Engine, service: Str, id: Str, phase: Str) !void {
    const hooks = Phase.init(engine, service, phase) orelse return;
    try hooks.apply(&engine.response, id, -1);
}

pub const Phase = struct {
    service: Str,
    path: Str,
    name: Str,
    specs: []const V,
    forward: bool,

    pub fn init(engine: *Engine, service: Str, name: Str) ?Phase {
        const definition = engine.hook_services.get(service) orelse return null;
        const hooks = definition.object.get(name) orelse return null;
        if (hooks.array.items.len == 0) return null;
        return .{
            .service = service,
            .path = engine.path,
            .name = name,
            .specs = hooks.array.items,
            .forward = engine.forward_hooks,
        };
    }

    pub fn apply(self: Phase, response: *Response, id: Str, cancel: i32) !void {
        for (self.specs) |spec| {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const arena = scratch.allocator();
            const opts = try command(arena, spec);
            var output = Output{ .forward = self.forward };
            const code = try @import("stream.zig").executeWith(arena, self.path, response, id, opts, .{
                .output = &output,
                .cancel = cancel,
            });
            if (code != 0) {
                std.log.err("{s} {s} exited with {d} {s}", .{ self.service, self.name, code, output.message() });
                return error.LifecycleHookFailed;
            }
        }
    }
};

test "hook diagnostics favor stderr and limit retained output" {
    var out = Output{};
    out.append(1, "hidden\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n");
    try std.testing.expectEqualStrings("1\n2\n3\n4\n5\n6\n7\n8\n9\n10", out.message());
    const data: [4096]u8 = @splat(120);
    out.append(2, &data);
    out.append(2, "tail");
    try std.testing.expectEqual(2048, out.message().len);
    try std.testing.expect(std.mem.endsWith(u8, out.message(), "tail"));
}
