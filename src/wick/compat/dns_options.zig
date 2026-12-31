// Docker CLI v29.10.2 opts/opts.go ValidateIPAddress and ValidateDNSSearch,
// and cli/command/container/opts.go repeatable DNS flags.
const std = @import("std");
const dns = @import("../network/dns_config.zig");
const Flag = @import("flags.zig").Flag;
const Str = []const u8;
const Options = @This();

nameservers: std.ArrayList(Str) = .empty,
search: std.ArrayList(Str) = .empty,
options: std.ArrayList(Str) = .empty,

pub fn collect(self: *Options, arena: std.mem.Allocator, id: Flag, value: Str) !bool {
    switch (id) {
        .dns => {
            const address = std.mem.trim(u8, value, " \t\r\n");
            try dns.validateNameserver(address);
            if (self.nameservers.items.len == dns.nameservers_max) return error.TooManyDNSSettings;
            try self.nameservers.append(arena, address);
        },
        .@"dns-search" => {
            const domain = std.mem.trim(u8, value, " ");
            try dns.validateSearch(domain);
            if (self.search.items.len == dns.search_max) return error.TooManyDNSSettings;
            try self.search.append(arena, domain);
        },
        .@"dns-opt", .@"dns-option" => {
            try dns.validateOption(value);
            if (self.options.items.len == dns.options_max) return error.TooManyDNSSettings;
            try self.options.append(arena, value);
        },
        else => return false,
    }
    return true;
}

pub fn config(self: Options) !dns.Config {
    const result = dns.Config{
        .nameservers = self.nameservers.items,
        .search = self.search.items,
        .options = self.options.items,
    };
    try result.validate();
    return result;
}
