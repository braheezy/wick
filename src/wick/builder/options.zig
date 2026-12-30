// Buildx v0.39.1 commands/{build,bake}.go local solve flags.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Str = u.Str;
const List = std.ArrayList(Str);
const Options = @This();
load: bool = false,
push: bool = false,
print: bool = false,
@"no-cache": bool = false,
pull: bool = false,
quiet: bool = false,
platform: ?Str = null,
builder: ?Str = null,
@"metadata-file": ?Str = null,
target: ?Str = null,
progress: ?Str = null,
jobs: ?Str = null,
network: ?Str = null,
@"cgroup-parent": ?Str = null,
file: ?Str = null,
sbom: ?Str = null,
provenance: ?Str = null,
attest: List = .empty,
set: List = .empty,
secret: List = .empty,
@"cache-from": List = .empty,
@"cache-to": List = .empty,
@"build-arg": List = .empty,
label: List = .empty,
@"build-context": List = .empty,
ssh: List = .empty,
tag: List = .empty,
output: List = .empty,
names: List = .empty,

pub fn parse(a: u.A, argv: []const Str) !Options {
    var opts = Options{};
    var args = u.Args{ .list = argv };
    while (args.list.len > 0) {
        const arg = try args.next();
        if (!std.mem.startsWith(u8, arg, "-")) {
            try opts.names.append(a, arg);
            continue;
        }
        const key = u.key(arg);
        const name = std.mem.cutPrefix(u8, key, "--") orelse alias(key) orelse return error.InvalidBuildOption;
        matched: {
            inline for (@typeInfo(Options).@"struct".field_names) |field| {
                if (!comptime std.mem.eql(u8, field, "names")) {
                    if (std.mem.eql(u8, name, field)) {
                        const dest = &@field(opts, field);
                        switch (@TypeOf(dest.*)) {
                            bool => {
                                if (arg.len == key.len) {
                                    dest.* = true;
                                } else if (std.mem.eql(u8, field, "quiet")) {
                                    const value = arg[key.len + 1 ..];
                                    if (!u.is(value, "true", "false")) return error.InvalidBuildOption;
                                    dest.* = u.eq(u8, value, "true");
                                } else return error.InvalidBuildOption;
                            },
                            ?Str => dest.* = try args.value(arg),
                            List => try dest.append(a, try args.value(arg)),
                            else => unreachable,
                        }
                        break :matched;
                    }
                }
            }
            return error.InvalidBuildOption;
        }
    }
    // Buildx v0.39.1 commands/build.go permits quiet with auto or quiet display.
    if (opts.quiet) {
        if (opts.progress) |mode| {
            if (!u.is(mode, "auto", "quiet")) return error.InvalidBuildOption;
        }
    }
    return opts;
}
fn alias(key: Str) ?Str {
    if (key.len != 2) return null;
    return switch (key[1]) {
        'f' => "file",
        't' => "tag",
        'o' => "output",
        'q' => "quiet",
        else => null,
    };
}

test "build arguments retain repeated options and embedded equals signs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts = try parse(a, &.{ "-t", "first", "--tag=second", "--build-arg=KEY=a=b", "." });
    try std.testing.expectEqual(2, opts.tag.items.len);
    try std.testing.expectEqualStrings("second", opts.tag.items[1]);
    try std.testing.expectEqualStrings("KEY=a=b", opts.@"build-arg".items[0]);
    try std.testing.expectError(error.MissingValue, parse(a, &.{"--file"}));
    try std.testing.expectError(error.InvalidBuildOption, parse(a, &.{"--names=x"}));
    try std.testing.expect((try parse(a, &.{ "--quiet=false", "-q", "." })).quiet);
    try std.testing.expect(!(try parse(a, &.{ "-q", "--quiet=false", "." })).quiet);
    try std.testing.expectError(error.InvalidBuildOption, parse(a, &.{"--quiet=invalid"}));
    try std.testing.expect((try parse(a, &.{ "-q", "--progress=auto", "." })).quiet);
    try std.testing.expect((try parse(a, &.{ "-q", "--progress=quiet", "." })).quiet);
    try std.testing.expectError(error.InvalidBuildOption, parse(a, &.{ "-q", "--progress=plain", "." }));
}

test "Bake preview respects option boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts = try parse(a, &.{ "--file=test.hcl", "--push", "--print" });
    try std.testing.expect(opts.print and opts.push);
    try std.testing.expect(!(try parse(a, &.{ "-f", "--print" })).print);
    try std.testing.expectError(error.InvalidBuildOption, parse(a, &.{"--print=false"}));
}
