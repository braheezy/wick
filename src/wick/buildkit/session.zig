// BuildKit v0.26.2 session/session.go and session/grpchijack/dial.go.
// Peer-initiated RPCs share one event loop. Each stream owns its handles,
// metadata and pending bytes. Reset, failure and disconnect release them here.
const std = @import("std");
const u = @import("../runtime/util.zig");
const Str = u.Str;
const A = u.A;
const eq = u.eq;
const p = @import("proto.zig");
const t = p.tags;
const H2 = @import("http2.zig");
const H = H2.Hpack;
const Files = @import("files.zig");
const Output = @import("output.zig");
const Content = @import("content.zig");
const Request = @import("request.zig");
const Registry = @import("../runtime/registry.zig");
const Session = @This();
const health = "/grpc.health.v1.Health/Check";
const methods = [_]Str{ health, t.FileSync.DiffCopy, t.FileSend.DiffCopy, t.Auth.Credentials, t.Secrets.GetSecret, t.Content.Info, t.Content.Read, t.Content.Write };
const Agent = @import("agent.zig");
const Call = struct {
    agent: ?Agent = null,
    rpc: H2.Rpc = .{},
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator),
    method: Str = "",
    files: ?Files = null,
    output: ?Output = null,
    content: ?Content = null,
    response: ?Str = null,
    fn reset(call: *Call) void {
        if (call.agent) |*ag| ag.deinit();
        if (call.files) |*f| f.deinit();
        if (call.output) |*o| o.deinit();
        if (call.content) |*s| s.deinit();
        call.rpc.deinit();
        call.arena.deinit();
        call.* = .{};
    }
};
req: *Request,
calls: [32]Call = @splat(.{}),
h: H2 = .{},
preface: usize = 0,
last_id: u32 = 0,
scratch: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator),

pub fn deinit(s: *Session) void {
    for (&s.calls) |*call| call.reset();
    s.h.deinit();
    s.scratch.deinit();
}
pub fn headers(a: A, id: Str, ssh: bool) !Str {
    var h = H.Encode{ .a = a };
    try h.add("x-docker-expose-session-uuid", id);
    try h.add("x-docker-expose-session-sharedkey", "");
    for (methods) |path| try h.add("x-docker-expose-session-grpc-method", path);
    if (ssh) {
        try h.add("x-docker-expose-session-grpc-method", t.SSH.CheckAgent);
        try h.add("x-docker-expose-session-grpc-method", t.SSH.ForwardAgent);
    }
    return h.bytes.items;
}
fn temp(s: *Session) A {
    _ = s.scratch.reset(.retain_capacity);
    return s.scratch.allocator();
}
fn find(s: *Session, id: u32) ?*Call {
    for (&s.calls) |*call| if (call.rpc.id == id) return call;
    return null;
}
fn begin(s: *Session, f: H2.Frame) !void {
    if (f.id % 2 == 0 or f.id <= s.last_id) return error.InvalidSessionStream;
    s.last_id = f.id;
    const call = s.find(0) orelse return error.TooManyStreams;
    call.rpc = .{ .id = f.id, .credit = s.h.initial };
    const a = call.arena.allocator();
    const h = try s.h.table.decode(a, f.data);
    const path = h.get(":path") orelse return error.MissingRpcPath;
    call.method = path;
    var response = H.Encode{ .a = a };
    try response.add(":status", "200");
    try response.add("content-type", "application/grpc");
    try s.h.frame(1, 4, f.id, response.bytes.items);
    if (eq(u8, path, t.FileSync.DiffCopy)) {
        const name = h.get("dir-name") orelse return error.MissingContextName;
        const base = s.req.locals.get(name) orelse return error.UnknownBuildContext;
        call.files = try Files.init(a, s.req.io, base, h);
    } else if (eq(u8, path, t.FileSend.DiffCopy)) {
        const id = try std.fmt.parseInt(usize, h.get("buildkit-attachable-exporter-id") orelse "0", 10);
        if (id >= s.req.outputs.items.len) return error.UnknownOutput;
        const target = s.req.outputs.items[id] orelse return error.UnexpectedOutput;
        call.output = try Output.init(a, s.req.io, target);
    } else if (u.is(path, t.Content.Read, t.Content.Info) or eq(u8, path, t.Content.Write)) {
        const id = h.get("buildkit-attachable-store-id") orelse return error.UnknownStore;
        const base = s.req.stores.get(id) orelse return error.UnknownStore;
        const write = eq(u8, path, t.Content.Write);
        if (write and !s.req.writable.contains(id)) return error.ReadOnlyStore;
        call.content = Content.init(s.req.io, base, write) catch |err| switch (err) {
            error.FileNotFound => {
                call.response = "5";
                return;
            },
            else => return err,
        };
    } else if (eq(u8, path, t.SSH.ForwardAgent)) {
        const id = h.get("buildkit.ssh.id") orelse "default";
        const socket = s.req.agents.get(id) orelse {
            call.response = "5";
            return;
        };
        call.agent = try Agent.init(socket);
    } else if (!u.is(path, t.Auth.Credentials, t.Secrets.GetSecret) and !u.is(path, health, t.SSH.CheckAgent)) {
        call.response = "12";
    }
}
fn message(s: *Session, call: *Call, data: Str) !void {
    const r = &call.rpc;
    const a = s.temp();
    if (call.agent) |*agent| {
        try agent.receive(a, r, data);
    } else if (eq(u8, call.method, t.SSH.CheckAgent)) {
        const id = try p.get(data, t.CheckAgentRequest.ID);
        if (!s.req.agents.contains(if (id.len == 0) "default" else id)) {
            call.response = "5";
            return;
        }
        try r.send("");
        call.response = "0";
    } else if (call.files) |*files| {
        if (try files.packet(r, data)) call.response = "0";
    } else if (call.output) |*out| {
        if (try out.receive(r, data)) call.response = "0";
    } else if (call.content) |*store| {
        if (eq(u8, call.method, t.Content.Write)) {
            if (try store.write(r, a, call.arena.allocator(), data)) call.response = "0";
        } else {
            const done = store.open(r, a, data, eq(u8, call.method, t.Content.Info)) catch |err| switch (err) {
                error.FileNotFound => {
                    call.response = "5";
                    return;
                },
                else => return err,
            };
            if (done) call.response = "0";
        }
    } else if (eq(u8, call.method, health)) {
        try r.send("\x08\x01");
        call.response = "0";
    } else {
        var msg = p.Encode{ .a = a };
        if (eq(u8, call.method, t.Secrets.GetSecret)) {
            const id = try p.get(data, t.GetSecretRequest.ID);
            const secret = s.req.secrets.get(id) orelse {
                call.response = "5";
                return;
            };
            try msg.put(t.GetSecretResponse.data, secret);
        } else if (eq(u8, call.method, t.Auth.Credentials)) {
            const host = try p.get(data, t.CredentialsRequest.Host);
            if (host.len == 0 or host.len > 255 or std.mem.indexOfAny(u8, host, "/\r\n\x00") != null) return error.InvalidRegistry;
            const cfg = try Registry.load(a, s.req.io, s.req.env);
            const creds = try cfg.credentials(if (u.is(host, "registry-1.docker.io", "docker.io")) Registry.hub else host);
            try msg.put(t.CredentialsResponse.Username, creds.username);
            try msg.put(t.CredentialsResponse.Secret, creds.password);
        } else return error.UnknownRpc;
        try r.send(msg.data());
        call.response = "0";
    }
}
fn handle(s: *Session, raw: H2.Frame) !void {
    const f = try s.h.handle(raw, &s.calls) orelse return;
    if (f.kind == 1) try s.begin(f);
    const call = s.find(f.id) orelse {
        if (f.id > s.last_id) return error.InvalidSessionStream;
        return;
    };
    if (f.kind == 3) {
        call.reset();
        return;
    }
    if (f.kind == 0) {
        try call.rpc.receive(&s.h, f.data);
        while (try call.rpc.message()) |data| {
            if (call.response == null) try s.message(call, data);
            H2.discard(&call.rpc.rx, data.len + 5);
        }
    }
    if (f.flags & 1 != 0) {
        if (call.agent != null) call.response = "0";
        if (call.rpc.rx.items.len != 0) return error.PartialMessage;
        if (call.output) |*out| {
            try out.close();
            call.response = "0";
        }
        if (call.files != null and call.response == null) return error.IncompleteContext;
    }
}
pub fn receive(s: *Session, data: Str) !void {
    var bytes = try p.get(data, t.BytesMessage.data);
    if (s.preface < H2.preface.len) {
        const n = @min(bytes.len, H2.preface.len - s.preface);
        if (!eq(u8, bytes[0..n], H2.preface[s.preface..][0..n])) return error.InvalidPreface;
        s.preface += n;
        bytes = bytes[n..];
        if (s.preface == H2.preface.len) try s.h.start(false);
    }
    try s.h.feed(bytes);
    while (try s.h.next()) |frame| {
        try s.handle(frame);
        s.h.finish(frame);
    }
}
fn produce(s: *Session, call: *Call) !void {
    if (call.response != null or call.rpc.tx.items.len != 0 or call.rpc.credit <= 0 or s.h.credit <= 0) return;
    if (call.files) |*files| {
        for (0..128) |_| {
            if (!try files.produce(&call.rpc, s.temp()) or call.rpc.tx.items.len >= 32768) break;
        }
    } else if (call.content) |*store| {
        if (store.file != null and try store.produce(&call.rpc, s.temp())) call.response = "0";
    }
}
pub fn pump(s: *Session, outer: *H2.Rpc) !bool {
    if (outer.tx.items.len > 131072) return false;
    for (&s.calls) |*call| {
        if (call.rpc.id == 0) continue;
        try s.produce(call);
        try call.rpc.flush(&s.h);
        if (call.response) |status| {
            if (call.rpc.tx.items.len != 0) continue;
            var trail = H.Encode{ .a = s.temp() };
            try trail.add("grpc-status", status);
            try s.h.frame(1, 5, call.rpc.id, trail.bytes.items);
            call.reset();
        }
    }
    const bytes = s.h.output.items;
    if (bytes.len == 0) return false;
    var i: usize = 0;
    while (i < bytes.len) : (i += 32768) {
        var msg = p.Encode{ .a = s.temp() };
        try msg.put(t.BytesMessage.data, bytes[i..@min(bytes.len, i + 32768)]);
        try outer.send(msg.data());
    }
    s.h.output.clearRetainingCapacity();
    return true;
}

test "session refuses ungranted contexts, secrets and writable OCI inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var req = Request.init(a, std.testing.io, .empty, null);
    try req.layout("base", "layout");
    var s = Session{ .req = &req };
    defer s.deinit();
    var h = H.Encode{ .a = a };
    try h.add(":path", t.FileSync.DiffCopy);
    try h.add("dir-name", "/etc");
    try std.testing.expectError(error.UnknownBuildContext, s.begin(.{ .id = 1, .kind = 1, .flags = 4, .data = h.bytes.items }));
    h.bytes.clearRetainingCapacity();
    try h.add(":path", t.Content.Write);
    try h.add("buildkit-attachable-store-id", "oci:base");
    try std.testing.expectError(error.ReadOnlyStore, s.begin(.{ .id = 3, .kind = 1, .flags = 4, .data = h.bytes.items }));
    h.bytes.clearRetainingCapacity();
    try h.add(":path", t.Secrets.GetSecret);
    try s.begin(.{ .id = 5, .kind = 1, .flags = 4, .data = h.bytes.items });
    const call = s.find(5).?;
    try s.message(call, "\x0a\x03key");
    try std.testing.expectEqualStrings("5", call.response.?);
    try std.testing.expectEqual(0, call.rpc.tx.items.len);
    try s.handle(.{ .id = 5, .kind = 3, .flags = 0, .data = "\x00\x00\x00\x08" });
    try std.testing.expect(s.find(5) == null);
}
