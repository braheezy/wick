// Apply command requirements to the merged Compose model. Always check
// schema keys, even when this command does not consume the field's value.
const std = @import("std");
const fields = @import("compose_fields");
const Map = std.json.ObjectMap;
const Diagnostic = @import("model.zig").Diagnostic;

pub const Scope = enum {
    launch,
    config,
    inspect,
    lifecycle,
    remove_volumes,
    build,
    pull,
    images,
    volumes,
    networks,

    pub fn needsImage(self: Scope) bool {
        return switch (self) {
            .launch, .config, .build, .pull, .images => true,
            else => false,
        };
    }

    fn projectField(self: Scope, field: fields.Project) bool {
        return switch (field) {
            .name, .services, .version => true,
            .volumes => self == .remove_volumes or self == .volumes,
            .networks => self == .networks,
            .secrets => self == .build,
            else => false,
        };
    }

    fn serviceField(self: Scope, field: fields.Service, dependencies: bool) bool {
        if (field == .profiles) return true;
        return switch (self) {
            .launch, .config => unreachable,
            .inspect => false,
            .lifecycle, .remove_volumes => field == .depends_on or field == .stop_grace_period or
                field == .pid or (self == .remove_volumes and field == .volumes),
            .build, .pull, .images => field == .image or field == .build or
                (self != .images and field == .platform) or
                (self == .pull and field == .pull_policy) or
                (dependencies and field == .depends_on),
            .volumes => field == .volumes,
            .networks => field == .networks or field == .network_mode,
        };
    }

    pub fn project(self: Scope, doc: *Map, dependencies: bool, diagnostic: *Diagnostic) !void {
        if (self == .launch or self == .config) return;
        var i = doc.count();
        while (i > 0) {
            i -= 1;
            const key = doc.keys()[i];
            if (std.mem.startsWith(u8, key, "x-")) continue;
            diagnostic.field = key;
            const field = std.meta.stringToEnum(fields.Project, key) orelse return error.UnknownProjectField;
            if (!self.projectField(field)) doc.orderedRemoveAt(i);
        }
        const services = doc.get("services") orelse return error.MissingServices;
        if (services != .object) return error.ExpectedServices;
        for (services.object.keys(), services.object.values()) |key, *item| {
            diagnostic.* = .{ .service = key };
            if (item.* != .object) return error.ExpectedService;
            try self.service(&item.object, dependencies, diagnostic);
        }
        diagnostic.* = .{};
    }

    fn service(self: Scope, map: *Map, dependencies: bool, diagnostic: *Diagnostic) !void {
        var i = map.count();
        while (i > 0) {
            i -= 1;
            const key = map.keys()[i];
            if (std.mem.startsWith(u8, key, "x-")) {
                map.orderedRemoveAt(i);
                continue;
            }
            diagnostic.field = key;
            const field = std.meta.stringToEnum(fields.Service, key) orelse return error.UnknownServiceField;
            if (!self.serviceField(field, dependencies)) map.orderedRemoveAt(i);
        }
    }
};
