// compose-go v2.17.0 paths/context.go and BuildKit v0.26.2
// frontend/dockerui/context.go. Remote inputs belong to the worker.
// Never turn a remote reference into a client filesync grant.
const std = @import("std");

pub fn remote(value: []const u8) bool {
    for ([_][]const u8{ "https://", "http://", "git://", "ssh://", "github.com/", "git@" }) |prefix| {
        if (std.mem.startsWith(u8, value, prefix)) return true;
    }
    return false;
}

// BuildKit v0.26.2 client/llb/source.go Git uses the default session
// SSH ID for SSH transports. Other sources need no signing capability.
pub fn ssh(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "ssh://") or std.mem.startsWith(u8, value, "git@");
}
