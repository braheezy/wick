// Compose spec 2109aa20 05-services.md links and external_links.
// Compose 5.8.1 pkg/compose/service_containers.go getLinks and compose-go v2.17.0
// loader/normalize.go. Internal references also imply a startup edge.
const std = @import("std");
const dns = @import("../network/discovery.zig");
const model = @import("model.zig");
const wire = @import("wire.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const Reference = struct {
    target: Str,
    alias: Str,

    fn parse(item: Value) !Reference {
        if (item != .string) return error.InvalidLink;
        var parts = std.mem.splitScalar(u8, item.string, ':');
        const target = parts.first();
        const alias = parts.next() orelse target;
        if (parts.next() != null or !dns.validTarget(target) or !dns.validName(alias)) return error.InvalidLink;
        return .{ .target = target, .alias = alias };
    }
};

// compose-go v2.17.0 loader/normalize.go addLinksDependencies strips
// an alias only for a single colon. DNS validation belongs to launch.
pub fn dependency(text: Str) Str {
    const target = std.mem.sliceTo(text, ':');
    if (target.len == text.len) return text;
    return if (std.mem.findScalar(u8, text[target.len + 1 ..], ':') == null) target else text;
}

pub fn normalize(arena: Allocator, service: *Map, diagnostic: *model.Diagnostic, behavior: model.LoadBehavior) !void {
    for ([_]Str{ "links", "external_links" }, 0..) |key, index| {
        const list = service.get(key) orelse continue;
        diagnostic.field = key;
        if (list != .array) return error.InvalidLink;
        var unique: Map = .empty;
        for (list.array.items) |item| {
            if (item != .string) return error.InvalidLink;
            if (behavior.launch) {
                const ref = try Reference.parse(item);
                if (index == 0 and !dns.validName(ref.target)) return error.InvalidLink;
            }
            if (index != 0 and unique.contains(item.string)) return error.InvalidLink;
            try unique.put(arena, item.string, item);
            if (behavior.launch and unique.count() > dns.link_max) return error.TooManyLinks;
            if (behavior.normalize_defaults and index == 0) try model.implicitDependency(arena, service, dependency(item.string), true);
        }
        if (unique.count() == 0) {
            _ = service.orderedRemove(key);
        } else {
            const items = &service.getPtr(key).?.array;
            items.clearRetainingCapacity();
            try items.appendSlice(unique.values());
        }
    }
}

fn add(arena: Allocator, result: *std.ArrayList(Str), target: Str, alias: Str) !void {
    if (!dns.validTarget(target) or !dns.validName(alias)) return error.InvalidLink;
    for (result.items) |pair| {
        const colon = std.mem.findScalar(u8, pair, ':').?;
        if (std.mem.eql(u8, pair[0..colon], target) and std.mem.eql(u8, pair[colon + 1 ..], alias)) return;
    }
    if (result.items.len >= dns.link_max) return error.TooManyLinks;
    try result.append(arena, try std.fmt.allocPrint(arena, "{s}:{s}", .{ target, alias }));
}

fn internal(arena: Allocator, result: *std.ArrayList(Str), project: Map, ref: Reference, number: i32) !void {
    const services = project.get("services").?.object;
    const target = services.get(ref.target) orelse return error.UndefinedDependency;
    const count = @import("replicas.zig").count(target.object);
    const custom = target.object.get("container_name");
    const sep = model.separator(project);
    const suffix = if (number < 0) "-1" else try std.fmt.allocPrint(arena, "{d}", .{@as(u16, @intCast(number))});
    const short = try std.fmt.allocPrint(arena, "{s}{c}{s}", .{ ref.target, sep, suffix });
    const full = try std.fmt.allocPrint(arena, "{s}{c}{s}", .{ project.get("name").?.string, sep, short });
    for (0..count) |i| {
        var buffer: [64]u8 = @splat(0);
        const name = if (custom) |v| v.string else try wire.replicaName(&buffer, project.get("name").?.string, model.separator(project), ref.target, i + 1);
        try add(arena, result, name, ref.alias);
        if (dns.validName(short)) try add(arena, result, name, short);
        if (dns.validName(full)) try add(arena, result, name, full);
    }
}

pub const Context = struct {
    project: Map,
    service: Map,
    available: bool,
    containers: []const wire.Container = &.{},

    // Compose run passes -1 as its create number. Its existing service
    // containers also get private aliases, even without explicit links.
    pub fn plan(self: Context, arena: Allocator, number: u16, run: ?Str) ![]const Str {
        const declared = self.service.contains("links") or self.service.contains("external_links");
        if (!self.available or !self.service.contains("networks")) {
            if (declared) return error.UnsupportedLink;
            return &.{};
        }
        var result: std.ArrayList(Str) = .empty;
        if (self.service.get("links")) |list| {
            for (list.array.items) |item| {
                try internal(arena, &result, self.project, try Reference.parse(item), if (run != null) -1 else number);
            }
        }
        if (run) |key| try self.siblings(arena, &result, key);
        if (self.service.get("external_links")) |list| {
            for (list.array.items) |item| {
                const ref = try Reference.parse(item);
                try add(arena, &result, ref.target, ref.alias);
            }
        }
        return result.items;
    }

    fn siblings(self: Context, arena: Allocator, result: *std.ArrayList(Str), key: Str) !void {
        const project = self.project.get("name").?.string;
        const prefix = try std.fmt.allocPrint(arena, "{s}{c}", .{ project, model.separator(self.project) });
        for (self.containers) |container| {
            const owner = container.owner orelse continue;
            if (owner.one_off_service != null or !std.mem.eql(u8, owner.project, project) or !std.mem.eql(u8, owner.service, key)) continue;
            const name = container.name;
            const short = std.mem.cutPrefix(u8, name, prefix) orelse name;
            try add(arena, result, name, key);
            if (dns.validName(short)) try add(arena, result, name, short);
            if (dns.validName(name)) try add(arena, result, name, name);
        }
    }
};

test "links follow replica names and external links add no dependency" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var project = try model.normalize(arena,
        \\services:
        \\  app: {image: alpine, dns: 192.0.2.53, links: [db:sql], external_links: [prod_cache:kv]}
        \\  db: {image: alpine, scale: 2}
    , .{ .fallback = "demo" });
    const app = project.object.get("services").?.object.get("app").?.object;
    const deps = app.get("depends_on").?.object;
    try t.expectEqual(1, deps.count());
    try t.expect(deps.get("db").?.object.get("restart").?.bool);
    var ctx = Context{ .project = project.object, .service = app, .available = false };
    try t.expectError(error.UnsupportedLink, ctx.plan(arena, 1, null));
    ctx.available = true;
    const links = try ctx.plan(arena, 2, null);
    try t.expectEqual(7, links.len);
    try t.expectEqualStrings("demo-db-1:sql", links[0]);
    try t.expectEqualStrings("demo-db-1:db-2", links[1]);
    try t.expectEqualStrings("demo-db-1:demo-db-2", links[2]);
    try t.expectEqualStrings("demo-db-2:sql", links[3]);
    try t.expectEqualStrings("prod_cache:kv", links[6]);
    const once = try ctx.plan(arena, 1, "app");
    try t.expectEqualStrings("demo-db-1:db--1", once[1]);
    try t.expectEqualStrings("demo-db-2:demo-db--1", once[5]);
    try project.object.put(arena, model.compatibility_key, .{ .bool = true });
    ctx.project = project.object;
    const legacy = try ctx.plan(arena, 1, null);
    try t.expectEqualStrings("demo_db_2:db_1", legacy[4]);
}
