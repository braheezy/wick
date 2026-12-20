// Buildx v0.39.1 commands/{create,use,rm,inspect}.go and store/store.go.
// A profile is a remote Buildx instance pointing at Wick's shared worker.
const std = @import("std");
const Str = []const u8;
const eq = std.mem.eql;
pub const Command = enum { create, inspect, use, ls, rm, build, bake };
pub const native = "wick-native";

fn valid(name: Str) bool {
    if (name.len == 0 or name.len > 128 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    }
    return !eq(u8, name, "default");
}

pub fn exists(a: std.mem.Allocator, home: Str, name: Str) !bool {
    if (!valid(name)) return false;
    const c = @import("c");
    const path = try std.fmt.allocPrintSentinel(a, "{s}/.wick/buildx/instances/{s}", .{ home, name }, 0);
    return c.access(path.ptr, c.F_OK) == 0;
}

// Buildx leaves current pointing at the old name after rm. Restore the
// native selection on the next invocation, including pre-profile installs.
pub fn selected(io: std.Io, a: std.mem.Allocator, home: Str, host: Str) !bool {
    var buf: [4096]u8 = undefined;
    const path = try std.fmt.allocPrint(a, "{s}/.wick/buildx/current", .{home});
    const raw = std.Io.Dir.cwd().readFile(io, path, &buf) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    const current = try std.json.parseFromSliceLeaky(struct { Key: Str, Name: Str }, a, raw, .{ .ignore_unknown_fields = true });
    if (!eq(u8, current.Key, host)) return false;
    return exists(a, home, current.Name);
}

pub const Create = struct {
    name: Str,
    use: bool = false,
    bootstrap: bool = false,
    container: bool = false,

    pub fn parse(args: []const Str) !Create {
        var name: ?Str = null;
        var driver: ?Str = null;
        var result = Create{ .name = "" };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(u8, arg, "--use")) {
                result.use = true;
            } else if (eq(u8, arg, "--bootstrap")) {
                result.bootstrap = true;
            } else if (eq(u8, arg, "--name") or eq(u8, arg, "--driver")) {
                i += 1;
                if (i == args.len) return error.MissingBuilderValue;
                const slot = if (eq(u8, arg, "--name")) &name else &driver;
                if (slot.* != null) return error.DuplicateBuilderOption;
                slot.* = args[i];
            } else if (std.mem.startsWith(u8, arg, "--driver=") and driver == null) {
                driver = arg[9..];
            } else if (std.mem.startsWith(u8, arg, "--name=") and name == null) {
                name = arg[7..];
            } else if (valid(arg) and name == null) {
                name = arg;
            } else return error.UnsupportedBuilderOption;
        }
        result.name = name orelse return error.ExpectedBuilderName;
        if (!valid(result.name) or eq(u8, result.name, native)) return error.InvalidBuilder;
        if (driver) |d| {
            result.container = eq(u8, d, "docker-container");
            if (!result.container and !eq(u8, d, "remote")) return error.UnsupportedBuilderDriver;
        }
        return result;
    }

    pub fn arguments(self: Create, a: std.mem.Allocator, home: Str) ![]const Str {
        if (try exists(a, home, self.name)) return error.BuilderAlreadyExists;
        if (self.container) try @import("../client.zig").writeAll(2, "wick: docker-container uses the shared Wick BuildKit VM (remote driver, shared cache)\n");
        const args = try a.alloc(Str, 7);
        const prefix = [_]Str{ "--name", self.name, "--driver", "remote" };
        @memcpy(args[0..prefix.len], &prefix);
        var n: usize = prefix.len;
        if (self.use) {
            args[n] = "--use";
            n += 1;
        }
        if (self.bootstrap) {
            args[n] = "--bootstrap";
            n += 1;
        }
        args[n] = try std.fmt.allocPrint(a, "unix://{s}/.wick/buildkit.sock", .{home});
        return args[0 .. n + 1];
    }
};

pub fn validate(command: Command, args: []const Str) !void {
    switch (command) {
        .create => _ = try Create.parse(args),
        .rm, .use => {
            if (args.len != 1 or !valid(args[0])) return error.ExpectedBuilderName;
            if (command == .rm and eq(u8, args[0], native)) return error.ProtectedBuilder;
        },
        else => {},
    }
}

test "local profiles never accept external endpoints or replace the native instance" {
    const t = std.testing;
    const profile = try Create.parse(&.{ "ci", "--use", "--driver", "docker-container" });
    try t.expect(profile.container and profile.use);
    try t.expectEqualStrings("ci", profile.name);
    try t.expectError(error.InvalidBuilder, Create.parse(&.{"--name=../other"}));
    try t.expectError(error.UnsupportedBuilderOption, Create.parse(&.{ "ci", "tcp://other" }));
    try t.expectError(error.InvalidBuilder, Create.parse(&.{native}));
    try t.expectError(error.ProtectedBuilder, validate(.rm, &.{native}));
}
