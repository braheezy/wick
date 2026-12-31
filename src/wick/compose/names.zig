// Shared by Compose model loading and the engine image cleanup request.
const std = @import("std");
const Str = []const u8;

pub const services_max = 128;

pub fn validateProjectName(name: Str) !void {
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return error.InvalidProjectName;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and
            byte != '-' and byte != '_') return error.InvalidProjectName;
    }
}

pub fn validateServiceName(key: Str) !void {
    if (key.len == 0) return error.InvalidServiceName;
    for (key) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') {
            return error.InvalidServiceName;
        }
    }
}
