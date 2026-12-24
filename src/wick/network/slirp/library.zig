// libslirp v4.9.8 meson.build, Darwin sources and libslirp-version.h.in.
// No migration API (state.c, stream.c, vmstate.c). Keep this private to Wick.
const std = @import("std");
const Build = std.Build;

pub const Network = struct {
    library: *Build.Step.Compile,
    include: Build.LazyPath,
    license: Build.LazyPath,
};

pub fn build(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Network {
    const upstream = b.dependency("libslirp", .{});
    const tool = b.addExecutable(.{
        .name = "prepare-slirp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wick/network/slirp/prepare.zig"),
            .target = b.graph.host,
        }),
    });
    const prepare = b.addRunArtifact(tool);
    prepare.addDirectoryArg2(upstream.path(""), .{});
    prepare.addFileInput(upstream.path("meson.build"));
    const output = prepare.addOutputDirectoryArg2("slirp", .{});

    const module = b.createModule(.{
        .root_source_file = b.path("src/wick/network/slirp/compat.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addIncludePath(b.path("src/wick/network/slirp"));
    module.addIncludePath(output);
    const flags = &.{ "-std=gnu99", "-DBUILDING_LIBSLIRP", "-fno-strict-aliasing" };
    module.addCSourceFiles(.{
        .root = output,
        .flags = flags,
        .files = &.{
            "arp_table.c",  "bootp.c",     "cksum.c",     "dhcpv6.c",     "dnssearch.c",
            "if.c",         "ip6_icmp.c",  "ip6_input.c", "ip6_output.c", "ip_icmp.c",
            "ip_input.c",   "ip_output.c", "mbuf.c",      "misc.c",       "ncsi.c",
            "ndp_table.c",  "sbuf.c",      "slirp.c",     "socket.c",     "tcp_input.c",
            "tcp_output.c", "tcp_subr.c",  "tcp_timer.c", "tftp.c",       "udp.c",
            "udp6.c",       "util.c",      "version.c",
        },
    });
    return .{
        .library = b.addLibrary(.{ .name = "slirp", .linkage = .static, .root_module = module }),
        .include = output,
        .license = output.path(b, "LICENSE.libslirp"),
    };
}
