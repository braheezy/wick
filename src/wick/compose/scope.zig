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
    service_names,
    lifecycle,
    start_existing,
    remove_volumes,
    remove_images,
    remove_images_volumes,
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

    fn removesImages(self: Scope) bool {
        return self == .remove_images or self == .remove_images_volumes;
    }

    fn removesVolumes(self: Scope) bool {
        return self == .remove_volumes or self == .remove_images_volumes;
    }

    fn projectField(self: Scope, field: fields.Project) bool {
        return switch (field) {
            .name, .services, .version => true,
            .jobs => self == .images,
            .volumes => self.removesVolumes() or self == .volumes,
            .networks => self == .networks,
            .secrets => self == .build,
            else => false,
        };
    }

    fn serviceField(self: Scope, field: fields.Service, dependencies: bool) bool {
        if (field == .profiles) return true;
        if (field == .provider) return self == .images or self == .networks or self == .build;
        return switch (self) {
            .launch, .config => unreachable,
            .inspect => false,
            .service_names => field == .depends_on or field == .links or field == .volumes_from or field == .pid,
            .start_existing, .lifecycle, .remove_volumes, .remove_images, .remove_images_volumes => field == .depends_on or field == .links or field == .volumes_from or (self == .start_existing and field == .scale) or field == .post_start or field == .pre_stop or field == .stop_grace_period or field == .pid or
                (self.removesVolumes() and field == .volumes) or
                (self.removesImages() and field == .image),
            .build, .pull, .images => field == .image or field == .build or
                (self == .images and field == .pre_start) or
                (self != .images and field == .platform) or
                (self == .pull and field == .pull_policy) or
                ((self != .images or dependencies) and (field == .depends_on or field == .links or field == .volumes_from or field == .pid)),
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

    fn lifecycleEdges(self: Scope) bool {
        return switch (self) {
            .start_existing, .lifecycle, .remove_volumes, .remove_images, .remove_images_volumes => true,
            else => false,
        };
    }

    fn service(self: Scope, map: *Map, dependencies: bool, diagnostic: *Diagnostic) !void {
        if (self.removesImages() and !map.contains("image")) {
            const build = map.get("build") orelse return error.MissingImage;
            // Only the presence of a build definition is needed for its default tag.
            if (build != .string and build != .object) return error.ExpectedBuild;
        }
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
            // Only service namespace joins imply ordering. An unrelated
            // network driver should never prevent stopping a container.
            if (field == .network_mode or field == .ipc) {
                const value = map.values()[i];
                if ((self.lifecycleEdges() or self == .build or self == .pull) and value == .string and std.mem.startsWith(u8, value.string, "service:")) continue;
            }
            if (!self.serviceField(field, dependencies)) map.orderedRemoveAt(i);
        }
    }
};
