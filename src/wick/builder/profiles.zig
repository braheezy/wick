// Buildx v0.39.1 commands/{create,use,rm,inspect}.go and store/store.go.
// Each profile selects Wick's shared BuildKit worker.
const std = @import("std");
const Str = []const u8;
const eq = std.mem.eql;
pub const Command = enum { create, inspect, use, ls, rm, build, bake };
pub const native = "wick-native";

// Buildx v0.39.1 commands/{build,bake}.go register these command aliases.
pub fn canonicalCommand(name: [:0]const u8) [:0]const u8 {
    if (eq(u8, name, "b")) return "build";
    if (eq(u8, name, "f")) return "bake";
    return name;
}

pub fn valid(name: Str) bool {
    if (name.len == 0 or name.len > 128 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    }
    return !eq(u8, name, "default");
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
