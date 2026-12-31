// Compose v5.8.1 internal/images/prune.go ImageBelongsToKnownService.
// The project and service labels describe image selection only.
const std = @import("std");
const limits = @import("names.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Scope = @This();

pub const guard = "?wick-id=";
pub const route = "/wick/images/prune";
pub const project_label = "com.docker.compose.project";
pub const service_label = "com.docker.compose.service";
pub const version_label = "com.docker.compose.version";

project: Str,
selected: []const Str,
// Only sent for --remove-orphans. Includes inactive and untargeted services.
declared: ?[]const Str = null,

pub fn init(project: Map, selected: Map, declared: ?Map) Scope {
    return .{
        .project = project.get("name").?.string,
        .selected = selected.keys(),
        .declared = if (declared) |all| all.keys() else null,
    };
}

pub fn validate(self: Scope) !void {
    try limits.validateProjectName(self.project);
    try check(self.selected);
    if (self.declared) |all| try check(all);
}

fn check(names: []const Str) !void {
    if (names.len > limits.services_max) return error.TooManyServices;
    for (names) |name| try limits.validateServiceName(name);
}

fn contains(names: []const Str, service: Str) bool {
    for (names) |name| if (std.mem.eql(u8, name, service)) return true;
    return false;
}

pub fn matches(self: Scope, labels: std.json.Value) bool {
    if (labels != .object) return false;
    const project = labels.object.get(project_label) orelse return false;
    if (project != .string or !std.mem.eql(u8, self.project, project.string)) return false;
    const service = labels.object.get(service_label) orelse return false;
    if (service != .string) return false;
    limits.validateServiceName(service.string) catch return false;
    if (contains(self.selected, service.string)) return true;
    return !contains(self.declared orelse return false, service.string);
}
