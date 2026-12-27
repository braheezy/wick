const std = @import("std");
const mounts = @import("../container/mount.zig");
const Diagnostic = @import("../compat/Diagnostic.zig");
const wire = @import("wire.zig");
const execute = @import("execute.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;

pub fn creates(item: Map) bool {
    const bind = item.get("bind") orelse return false;
    const flag = bind.object.get("create_host_path") orelse return true;
    return flag.bool;
}

pub fn report(diagnostic: ?*Diagnostic, service: Str, index: usize, source: Str) void {
    const d = diagnostic orelse return;
    d.location = .{ .service = service, .field = "volumes", .index = index };
    d.bind_path = source;
}

// Validate only the selected services. The engine repeats all checks
// for every client and pins each source independently at container start.
pub fn prepare(services: Map, options: execute.Options, snapshot: wire.Snapshot) !void {
    if (options.command != .up and options.command != .run and options.command != .plan) return;
    for (services.keys(), services.values()) |name, service| {
        const volumes = service.object.get("volumes") orelse continue;
        for (volumes.array.items, 0..) |entry, index| {
            const item = entry.object;
            if (!std.mem.eql(u8, item.get("type").?.string, "bind")) continue;
            const source = item.get("source").?.string;
            if (mounts.Guest.parse(source) != null) continue;
            errdefer report(options.diagnostic, name, index, source);
            if (snapshot.bind_home) |home| {
                const paths = @import("../container/shared_paths.zig");
                if (try paths.local(home, source)) continue;
                _ = try paths.inspect(home, source, if (creates(item)) .preview else .existing);
            }
            const root = snapshot.export_path orelse return error.AutomaticSharingUnavailable;
            _ = try mounts.relativeSource(root, source);
            if (!item.contains("read_only") and !snapshot.writable) return error.ReadOnlyProject;
        }
    }
}
