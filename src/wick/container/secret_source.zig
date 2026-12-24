// Resolve only explicit client-side grants. The engine never opens a
// client-specified secret path or inherits a variable from its environment.
const std = @import("std");
const runtime = @import("runtime_secrets.zig");
const Str = []const u8;

pub const Source = struct {
    entry: runtime.Entry,
    file: ?Str = null,
    environment: ?Str = null,

    pub fn append(self: Source, packet: *runtime.Packet, environ: std.process.Environ) !void {
        var entry = self.entry;
        if (self.environment) |name| {
            try runtime.variable(name);
            entry.value = environ.getPosix(name) orelse return error.MissingSecretEnvironment;
            return packet.append(entry);
        }
        const path = self.file orelse return error.MissingSecretSource;
        const io = std.Io.Threaded.global_single_threaded.io();
        const dir = std.Io.Dir.cwd();
        if ((try dir.statFile(io, path, .{})).kind != .file) return error.InvalidSecretFile;
        const file = try dir.openFile(io, path, .{});
        defer file.close(io);
        if ((try file.stat(io)).kind != .file) return error.InvalidSecretFile;
        var buf: [runtime.maximum + 1]u8 = undefined;
        defer runtime.wipe(&buf);
        entry.value = buf[0..try file.readPositionalAll(io, &buf, 0)];
        try packet.append(entry);
    }
};

pub fn filename(target: Str) Str {
    const prefix = "/run/secrets/";
    return if (std.mem.startsWith(u8, target, prefix)) target[prefix.len..] else target;
}

pub fn parse(arg: Str) !Source {
    var fields = std.mem.splitScalar(u8, arg, ',');
    var source = Source{ .entry = .{ .target = "" } };
    var id: ?Str = null;
    const Key = enum { id, src, source, env, type, target, uid, gid, mode };
    var seen: std.EnumSet(Key) = .empty;
    while (fields.next()) |field| {
        const pos = std.mem.findScalar(u8, field, '=') orelse return error.InvalidSecretOption;
        const key = std.meta.stringToEnum(Key, field[0..pos]) orelse return error.InvalidSecretOption;
        const value = field[pos + 1 ..];
        if (value.len == 0 or seen.contains(key)) return error.InvalidSecretOption;
        seen.insert(key);
        switch (key) {
            .id => id = value,
            .src, .source => source.file = value,
            .env => source.environment = value,
            .type => {
                if (std.mem.eql(u8, value, "env")) source.entry.env = true else if (!std.mem.eql(u8, value, "mount")) return error.InvalidSecretType;
            },
            .target => source.entry.target = value,
            .uid => source.entry.uid = try std.fmt.parseInt(u32, value, 10),
            .gid => source.entry.gid = try std.fmt.parseInt(u32, value, 10),
            .mode => source.entry.mode = try std.fmt.parseInt(u9, value, 8),
        }
    }
    if ((seen.contains(.src) and seen.contains(.source)) or
        (source.file != null) == (source.environment != null)) return error.InvalidSecretSource;
    if (!seen.contains(.target)) source.entry.target = id orelse source.environment orelse return error.MissingSecretTarget;
    if (!source.entry.env) source.entry.target = filename(source.entry.target);
    try source.entry.validate();
    return source;
}

test "runtime source and destination are independent" {
    const env = try parse("id=api,src=key,type=env,target=API_KEY");
    try std.testing.expect(env.entry.env);
    try std.testing.expectEqualStrings("API_KEY", env.entry.target);
    const file = try parse("id=api,env=HOST_TOKEN,mode=0400,target=/run/secrets/key");
    try std.testing.expectEqualStrings("key", file.entry.target);
    try std.testing.expectEqual(0o400, file.entry.mode);
    try std.testing.expectError(error.InvalidSecretSource, parse("id=api,src=a,env=B"));
    try std.testing.expectError(error.InvalidSecretTarget, parse("id=../key,src=a"));
}
