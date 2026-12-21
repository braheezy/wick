// Standalone build tool for the two kernel build hosts. No Wick VM, profile,
// home directory or Docker endpoint is needed to bootstrap a release.
const std = @import("std");
const Request = @import("buildkit/request.zig");
const control = @import("buildkit/control.zig");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 6) return error.ExpectedKernelInputs;
    const env = init.minimal.environ;
    const endpoint = if (args[1].len != 0) args[1] else env.getPosix("BUILDKIT_HOST") orelse "unix:///run/buildkit/buildkitd.sock";
    var req = Request.init(a, init.io, env, null);
    req.quiet = true;
    try req.local("context", args[2]);
    try req.local("dockerfile", args[2]);
    try req.opt("platform", "linux/arm64");
    if (args[4].len > 0) try req.opt("target", args[4]);
    if (std.mem.eql(u8, args[5], "rebuild")) try req.opt("no-cache", "");
    try req.output(try std.fmt.allocPrint(a, "type=local,dest={s}", .{args[3]}));
    _ = try control.solve(&req, endpoint, "kernel");
}
