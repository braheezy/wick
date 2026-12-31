// zig-yaml c0c8822975b709f2eb1193c6206d8787b6a37ffd, src/Scanner.zig and
// src/event.zig (YAML 1.2.2 §3.1.2). Compose spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 10-fragments.md. Resolve YAML merges before interpolation and file overrides.
const std = @import("std");
const yaml = @import("yaml");
const pages = @import("../images/pages.zig");
const Value = std.json.Value;
const Parser = @This();
const Strings = @import("compose_fields").Strings;
const scalar_yaml = @import("yaml_scalar.zig");

arena: std.mem.Allocator,
scanner: yaml.Scanner,
event: yaml.Event = .stream_start,
budget: *Budget,
plain_bools: std.AutoHashMapUnmanaged([*]const u8, void) = .empty,
plain_ids: std.AutoHashMapUnmanaged([*]const u8, enum { integer, float }) = .empty,
anchors: std.StringHashMapUnmanaged(*?Tagged) = .empty,
tags: ?*Tags,

// Each mapping key owns a distinct arena copy. Its address survives map
// growth and interpolation, so directives cannot collide with user fields.
const Directive = enum { reset, override };
const Tagged = struct { data: Value, directive: ?Directive = null };
pub const Tags = std.AutoHashMapUnmanaged([*]const u8, Directive);
// Shared across files. Aliases copy mutable nodes and borrow immutable scalar
// bytes, but every use still counts toward serialized work and tree depth.
pub const Scalars = std.AutoHashMapUnmanaged([*]const u8, Value);
pub const Budget = struct {
    scalars: ?*Scalars = null,
    list_variables: bool = false,
    documents_left: u8 = 64,
    events: u16 = 8192,
    copies: u16 = 32768,
    bytes: usize = 4 * 1024 * 1024,

    fn charge(self: *Budget, len: usize) !void {
        if (len > self.bytes) return error.AliasExpansionLimit;
        self.bytes -= len;
    }
};

pub const bytes_max = 256 * 1024;
const depth_max = 16;
// The scanner parses the entire document before yielding the first event.
// Cap its temporary grammar tables independently of the model and alias budgets.
const scanner_bytes_max = 32 * 1024 * 1024;

pub const Document = struct { root: Value, tags: Tags = .empty };

// Compose-go v2.17.0 loader/loader.go reads a stream in document order.
// Use scanner boundaries so block scalars can contain literal separators.
pub fn documents(arena: std.mem.Allocator, input: []const u8, budget: *Budget) ![]Document {
    if (input.len > bytes_max) return error.ProjectTooLarge;
    const scratch = try pages.allocPages(scanner_bytes_max);
    defer pages.freePages(scratch);
    var workspace = std.heap.FixedBufferAllocator.init(scratch);
    var self = Parser{
        .arena = arena,
        .budget = budget,
        .tags = null,
        .scanner = yaml.Scanner.initCompleteInput(workspace.allocator(), input),
    };
    defer self.scanner.deinit();
    // Keep aliases as references until Wick charges their expanded nodes and bytes.
    self.scanner.resolve_aliases = false;
    self.scanner.max_depth = depth_max;
    if (try self.next() != .stream_start) return error.InvalidYaml;
    var docs: std.ArrayList(Document) = .empty;
    while (try self.next() != .stream_end) {
        if (self.event != .document_start) return error.InvalidYaml;
        if (budget.documents_left == 0) return error.TooManyDocuments;
        budget.documents_left -= 1;
        self.anchors.clearRetainingCapacity();
        var doc = Document{ .root = .null };
        self.tags = &doc.tags;
        _ = try self.next();
        const root = try self.value(0);
        if (root.directive != null) return error.UnsupportedTag;
        doc.root = root.data;
        if (try self.next() != .document_end) return error.InvalidYaml;
        try @import("merge.zig").promoteWatchAliases(arena, &doc);
        try self.validate(doc.root);
        try docs.append(arena, doc);
    }
    if (docs.items.len == 0) return error.MissingDocument;
    return docs.items;
}

pub fn parse(arena: std.mem.Allocator, input: []const u8, budget: *Budget, tags: ?*Tags) !Value {
    const docs = try documents(arena, input, budget);
    if (docs.len != 1) return error.MultipleDocuments;
    if (tags) |dest| dest.* = docs[0].tags else if (docs[0].tags.count() != 0) return error.UnsupportedTag;
    return docs[0].root;
}

// Validate before interpolation while aliases still retain YAML scalar
// provenance. Environment and label maps permit non-string values.
fn stringFields(self: *const Parser, map: std.json.ObjectMap, fields: []const Strings.Field) !void {
    for (fields) |field| {
        const item = map.get(field.key) orelse continue;
        if (field.scalar) try self.checkString(item, false);
        if (field.list != .none and item == .array) {
            for (item.array.items) |element| try self.checkString(element, field.list == .numbers);
        }
    }
}

fn checkString(self: *const Parser, item: Value, numbers: bool) !void {
    if (item != .string) return;
    if (self.plain_bools.contains(item.string.ptr)) return error.ExpectedString;
    if (!numbers and self.plain_ids.contains(item.string.ptr)) return error.ExpectedString;
}

fn stringRows(self: *const Parser, rows: ?Value, keys: []const Strings.Field) !void {
    const list = rows orelse return;
    if (list != .array) return;
    for (list.array.items) |row| {
        if (row == .object) try self.stringFields(row.object, keys);
    }
}

// Keep type information for whole collection overrides. Values inside
// those collections still follow the normal field-specific conversion.
fn collectionTypes(self: *Parser, map: std.json.ObjectMap, scope: @import("merge.zig").Scope) !void {
    for (map.keys(), map.values()) |key, *item| {
        if (item.* != .string or !scope.collection(key)) continue;
        const text = item.string;
        if (self.plain_bools.contains(text.ptr) or self.plain_ids.contains(text.ptr))
            item.* = try scalar_yaml.resolve(self.arena, text, null);
    }
}

fn externalResource(self: *const Parser, resource: std.json.ObjectMap, strict: bool) !void {
    const external = resource.get("external") orelse return;
    if (external == .string and !self.plain_ids.contains(external.string.ptr)) return;
    if (external != .object) return error.InvalidExternalResource;
    for (external.object.keys(), external.object.values()) |key, item| {
        if (std.mem.eql(u8, key, "name")) {
            if (item != .string) return error.InvalidExternalName;
            try self.checkString(item, false);
        } else if (strict and !std.mem.startsWith(u8, key, "x-")) return error.InvalidExternalResource;
    }
}

fn validate(self: *Parser, result: Value) !void {
    if (self.budget.list_variables or result != .object) return;
    try self.validateDriverOptions(result.object.get("volumes"));
    self.volumeDevices(result.object.get("volumes"));
    try self.validateDriverOptions(result.object.get("networks"));
    try self.ipamOptions(result.object.get("networks"));
    try self.validateDriverOptions(result.object.get("secrets"));
    inline for (.{ "networks", "volumes", "secrets", "configs" }, .{
        &Strings.network, &Strings.volume, &Strings.secret, &Strings.config,
    }) |key, fields| {
        if (result.object.get(key)) |resources| {
            if (resources == .object) for (resources.object.values()) |item| {
                if (item == .object) {
                    try self.externalResource(item.object, std.mem.eql(u8, key, "networks") or std.mem.eql(u8, key, "volumes"));
                    try self.collectionTypes(item.object, .resource);
                    try self.stringFields(item.object, fields);
                }
            };
        }
    }
    for ([_][]const u8{ "services", "jobs" }) |group| {
        const services = result.object.get(group) orelse continue;
        if (services != .object) continue;
        for (services.object.values()) |service| {
            if (service != .object) continue;
            const map = service.object;
            try self.collectionTypes(map, .service);
            try self.stringFields(map, if (std.mem.eql(u8, group, "jobs")) &Strings.job else &Strings.service);
            try self.validateWorkload(map);
        }
    }
}

// compose-go v2.17.0 types.ServiceConfig.StorageOpt and LoggingConfig.Options
// decode into map[string]string. Quoted numbers and booleans stay literal.
fn driverMap(self: *const Parser, opts: ?Value) !void {
    const map = opts orelse return;
    if (map != .object) return;
    for (map.object.values()) |item| {
        try self.checkString(item, true);
        if (item == .string and self.plain_ids.get(item.string.ptr) == .float) return error.ExpectedString;
    }
}

// Compose schema 2109aa20 $defs/env_file. Validate before interpolation
// while quoted and unquoted scalars are still distinguishable.
fn envFiles(self: *const Parser, files: ?Value) !void {
    const list = files orelse return;
    if (list != .array) return;
    for (list.array.items) |item| {
        if (item != .object) continue;
        for ([_][]const u8{ "path", "format" }) |key| {
            const text = item.object.get(key) orelse continue;
            if (text != .string) return error.InvalidEnvFile;
            try self.checkString(text, false);
        }
        if (item.object.get("required")) |required| {
            if (required != .string or self.plain_ids.contains(required.string.ptr)) return error.InvalidEnvFile;
        }
    }
}

// compose-go v2.17.0 types.ServiceNetworkConfig decodes priorities
// from YAML numbers only. Raw config retains the original numeric value.
fn networkMembers(self: *const Parser, networks: ?Value) !void {
    const members = networks orelse return;
    if (members != .object) return;
    for (members.object.values()) |member| {
        if (member == .null) continue;
        if (member != .object) return error.UnsupportedNetworkAttachmentOptions;
        for (member.object.keys(), member.object.values()) |key, *v| {
            if (std.mem.startsWith(u8, key, "x-")) continue;
            const field = std.meta.stringToEnum(@import("compose_fields").ServiceNetwork, key) orelse
                return error.UnsupportedNetworkAttachmentOptions;
            switch (field) {
                .interface_name, .ipv4_address, .ipv6_address, .mac_address => {
                    if (v.* != .string) return error.ExpectedString;
                    try self.checkString(v.*, false);
                },
                .aliases, .link_local_ips => {
                    if (v.* != .array) return error.ExpectedSequence;
                    for (v.array.items) |item| try self.checkString(item, false);
                },
                .priority, .gw_priority => try self.networkPriority(v),
                .driver_opts => _ = try @import("network_addresses.zig").options(v.*),
                .use_service_name_alias => if (v.* != .string or self.plain_ids.contains(v.string.ptr))
                    return error.InvalidNetworkBoolean,
            }
        }
    }
}

fn networkPriority(self: *const Parser, v: *Value) !void {
    if (v.* != .string) return error.InvalidNetworkPriority;
    const kind = self.plain_ids.get(v.string.ptr) orelse return error.InvalidNetworkPriority;
    if (kind == .integer or self.budget.scalars != null) return;
    try self.truncateNumber(v, error.InvalidNetworkPriority);
}

// compose-go v2.17.0 types.ContainerSpec decodes these YAML numbers
// into signed integer fields. Quoted decimals keep string parsing rules.
fn truncateNumber(self: *const Parser, v: *Value, comptime invalid: anyerror) !void {
    const n = std.fmt.parseFloat(f64, v.string) catch return invalid;
    if (!std.math.isFinite(n) or n < -0x1p63 or n >= 0x1p63) return invalid;
    v.* = .{ .string = try std.fmt.allocPrint(self.arena, "{d}", .{@as(i64, @intFromFloat(n))}) };
}

// compose-spec $defs/extra_hosts. A mapping contains strings or
// arrays of strings. Preserve scalar provenance before interpolation.
fn extraHosts(self: *const Parser, input: ?Value) !void {
    const entries = input orelse return;
    if (entries != .object) return;
    for (entries.object.keys(), entries.object.values()) |name, entry| {
        if (name.len == 0) return error.InvalidHostName;
        const addresses: []const Value = if (entry == .array) entry.array.items else &.{entry};
        for (addresses) |address| {
            if (address != .string) return error.InvalidHostAddress;
            try self.checkString(address, false);
        }
    }
}

fn validateContainer(self: *Parser, map: std.json.ObjectMap) !void {
    try self.stringFields(map, &Strings.container_spec);
    try self.envFiles(map.get("env_file"));
    try self.validateDriverOptions(map.get("networks"));
    try self.networkMembers(map.get("networks"));
    try self.extraHosts(map.get("extra_hosts"));
    if (self.budget.scalars == null) {
        for ([_][]const u8{ "cpu_shares", "cpu_period", "cpu_quota", "cpu_rt_period", "cpu_rt_runtime", "pids_limit" }) |field| {
            const v = map.getPtr(field) orelse continue;
            if (v.* == .string and self.plain_ids.get(v.string.ptr) == .float)
                try self.truncateNumber(v, error.InvalidLimits);
        }
    }
    try self.driverMap(map.get("storage_opt"));
    if (map.get("logging")) |logging| {
        if (logging == .object) {
            if (logging.object.get("driver")) |driver| try self.checkString(driver, false);
            try self.driverMap(logging.object.get("options"));
        }
    }
    try self.stringRows(map.get("volumes"), &Strings.mount);
    try self.grantNumbers(map, "configs");
    try self.grantNumbers(map, "secrets");
    if (map.get("healthcheck")) |health| {
        if (health == .object) {
            try self.stringFields(health.object, &Strings.healthcheck);
            try self.healthRetries(health.object);
        }
    }
}

// compose-go v2.17.0 types.HealthCheckConfig decodes YAML numbers
// into an unsigned retry count. Quoted values follow decimal parsing.
fn healthRetries(self: *const Parser, check: std.json.ObjectMap) !void {
    if (self.budget.scalars != null) return;
    const retries = check.getPtr("retries") orelse return;
    if (retries.* != .string or self.plain_ids.get(retries.string.ptr) != .float) return;
    const n = std.fmt.parseFloat(f64, retries.string) catch return error.InvalidHealthNumber;
    if (!std.math.isFinite(n) or n < 0 or n >= 0x1p63) return error.InvalidHealthNumber;
    retries.* = .{ .string = try std.fmt.allocPrint(self.arena, "{d}", .{@as(i64, @intFromFloat(n))}) };
}

// compose-go v2.17.0 loader/interpolate.go casts service limits only.
// Build limits must already be YAML integers for typed decoding.
fn buildLimits(self: *const Parser, rules: Value) !void {
    if (self.budget.scalars != null or rules != .object) return;
    for (rules.object.values()) |item| {
        if (item == .object) {
            for (item.object.values()) |limit| {
                if (limit != .string or self.plain_ids.get(limit.string.ptr) != .integer) return error.InvalidUlimit;
            }
        } else if (item != .string or self.plain_ids.get(item.string.ptr) != .integer) return error.InvalidUlimit;
    }
}

// compose-go v2.17.0 override/uncity.go portIndexer distinguishes
// integer publications from quoted strings until ServicePortConfig decoding.
fn publishedPorts(self: *const Parser, rows: ?Value) !void {
    const list = rows orelse return;
    if (list != .array) return;
    for (list.array.items) |row| {
        if (row == .string) {
            if (self.plain_ids.get(row.string.ptr)) |kind| {
                if (kind != .integer) return error.InvalidPort;
                _ = try @import("resources.zig").port(row.string);
            }
        }
        if (row != .object) continue;
        const publication = row.object.getPtr("published") orelse continue;
        if (publication.* != .string) continue;
        const text = publication.string;
        if (self.plain_bools.contains(text.ptr)) return error.InvalidPort;
        const kind = self.plain_ids.get(text.ptr) orelse continue;
        if (kind != .integer) {
            if (self.budget.scalars != null) continue;
            return error.InvalidPort;
        }
        publication.* = .{ .number_string = text };
    }
}

fn validateWorkload(self: *Parser, map: std.json.ObjectMap) !void {
    try self.validateContainer(map);
    try self.stringFields(map, &Strings.workload_spec);
    try self.stringRows(map.get("ports"), &Strings.port);
    try self.publishedPorts(map.get("ports"));
    try self.stringRows(map.get("post_start"), &Strings.service_hook);
    try self.stringRows(map.get("pre_stop"), &Strings.service_hook);
    if (map.get("extends")) |base| {
        if (base == .object) try self.stringFields(base.object, &Strings.extends);
    }
    if (map.get("develop")) |develop| {
        if (develop == .object) try self.stringRows(develop.object.get("watch"), &Strings.watch);
    }
    if (map.get("pre_start")) |hooks| {
        if (hooks == .array) for (hooks.array.items) |hook| {
            if (hook != .object) continue;
            try self.stringFields(hook.object, &Strings.pre_start_hook);
            try self.validateContainer(hook.object);
        };
    }
    if (map.get("use_api_socket")) |socket| {
        if (socket == .string and !self.plain_bools.contains(socket.string.ptr))
            return error.InvalidApiSocket;
    }
    try self.providerType(map);
    const build = map.get("build") orelse return;
    if (build != .object) return;
    try self.collectionTypes(build.object, .build);
    try self.stringFields(build.object, &Strings.build);
    try self.extraHosts(build.object.get("extra_hosts"));
    if (build.object.get("ulimits")) |rules| try self.buildLimits(rules);
    try self.grantNumbers(build.object, "secrets");
    for ([_][]const u8{ "sbom", "provenance" }) |key| {
        const field = build.object.get(key) orelse continue;
        if (field == .string and self.plain_ids.contains(field.string.ptr)) return error.ExpectedString;
    }
}

fn grantNumbers(self: *Parser, map: std.json.ObjectMap, key: []const u8) !void {
    const list = map.get(key) orelse return;
    if (list != .array) return;
    for (list.array.items) |item| {
        if (item != .object) continue;
        try self.stringFields(item.object, &Strings.grant);
        if (self.budget.scalars != null) continue;
        const mode = item.object.getPtr("mode") orelse continue;
        if (mode.* == .string and self.plain_ids.contains(mode.string.ptr))
            mode.* = try @import("grant.zig").normalized(self.arena, mode.string, true, false);
    }
}

fn next(self: *Parser) !yaml.EventType {
    if (self.budget.events == 0) return error.TooManyEvents;
    self.budget.events -= 1;
    self.event = self.scanner.next() catch |err| return switch (err) {
        error.OutOfMemory => error.YamlWorkspaceLimit,
        error.NestingTooDeep => error.TooDeep,
        error.UndefinedAlias => error.UnknownAlias,
        error.RecursiveAlias => error.RecursiveAlias,
        else => error.InvalidYaml,
    };
    return std.meta.activeTag(self.event);
}

fn value(self: *Parser, depth: u8) anyerror!Tagged {
    if (depth >= depth_max) return error.TooDeep;
    const anchor = switch (self.event) {
        .mapping_start, .sequence_start => |collection| collection.anchor,
        .scalar => |data| data.anchor,
        .alias => |alias| {
            const target = self.anchors.get(alias.name) orelse return error.UnknownAlias;
            const source = target.* orelse return error.RecursiveAlias;
            return .{
                .data = try copy(self.arena, self.budget, self.tags, source.data, depth),
                .directive = source.directive,
            };
        },
        else => return error.InvalidYaml,
    };
    // YAML 1.2.2 §3.2.2.2. The latest declaration wins, even inside
    // a collection still being parsed. Keep each binding stable across
    // nested declarations and table growth.
    const binding = if (anchor) |name| try self.bindAnchor(name) else null;
    const tag = switch (self.event) {
        .mapping_start, .sequence_start => |collection| collection.tag,
        .scalar => |data| data.tag,
        else => unreachable,
    };
    const directive = if (tag) |text| try self.directiveFor(text) else null;
    const data = try self.node(depth, tag);
    const result = Tagged{ .data = data, .directive = directive };
    if (binding) |slot| slot.* = result;
    return result;
}

fn directiveFor(self: *const Parser, text: []const u8) !?Directive {
    if (std.mem.eql(u8, text, "!reset")) return .reset;
    if (std.mem.eql(u8, text, "!override")) return .override;
    const name = scalar_yaml.tagName(text);
    if (self.event == .scalar and name.len != 0) return null;
    if (self.event == .mapping_start and std.mem.eql(u8, name, "map")) return null;
    if (self.event == .sequence_start and std.mem.eql(u8, name, "seq")) return null;
    return error.UnsupportedTag;
}

fn resolvedScalar(self: *Parser, tag: ?[]const u8) !Value {
    const text = try self.scalar();
    const name = if (tag) |raw| scalar_yaml.tagName(raw) else null;
    if (name) |kind| {
        if (kind.len == 0 or std.mem.eql(u8, kind, "str")) return .{ .string = text };
    } else if (self.event.scalar.style != .plain) return .{ .string = text };
    const typed = try scalar_yaml.resolve(self.arena, text, name);
    if (typed == .null or typed == .string) return typed;
    const canonical = try scalar_yaml.render(self.arena, typed);
    if (typed == .bool) {
        try self.plain_bools.put(self.arena, canonical.ptr, {});
    } else try self.plain_ids.put(self.arena, canonical.ptr, if (typed == .integer) .integer else .float);
    if (self.budget.scalars) |values| try values.put(self.arena, canonical.ptr, typed);
    return .{ .string = canonical };
}

fn node(self: *Parser, depth: u8, tag: ?[]const u8) anyerror!Value {
    const arena = self.arena;
    switch (self.event) {
        .mapping_start => return self.mapping(depth),
        .sequence_start => {
            var list = std.json.Array.init(arena);
            while (try self.next() != .sequence_end) {
                // loader/reset.go resolveContainer omits reset items and
                // retains override items. Neither addresses a base list index.
                const item = try self.value(depth + 1);
                if (item.directive != .reset) try list.append(item.data);
            }
            return .{ .array = list };
        },
        .scalar => return self.resolvedScalar(tag),
        else => return error.InvalidYaml,
    }
}

fn scalar(self: *Parser) ![]const u8 {
    const text = self.event.scalar.value;
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidScalar;
    return self.arena.dupe(u8, text);
}

fn bindAnchor(self: *Parser, name: []const u8) !*?Tagged {
    const slot = try self.arena.create(?Tagged);
    slot.* = null;
    try self.anchors.put(self.arena, name, slot);
    return slot;
}

fn mappingKey(self: *Parser) ![]const u8 {
    if (self.event == .alias) {
        const slot = self.anchors.get(self.event.alias.name) orelse return error.UnknownAlias;
        const target = slot.* orelse return error.RecursiveAlias;
        if (target.directive != null or target.data != .string) return error.UnsupportedKey;
        if (self.budget.copies == 0) return error.AliasExpansionLimit;
        self.budget.copies -= 1;
        try self.budget.charge(target.data.string.len);
        return self.arena.dupe(u8, target.data.string);
    }
    if (self.event != .scalar) return error.ExpectedKey;
    const data = self.event.scalar;
    if (data.tag) |tag| {
        if (!std.mem.eql(u8, scalar_yaml.tagName(tag), "str")) return error.UnsupportedKey;
    }
    const field = try self.scalar();
    if (data.anchor) |name| {
        const slot = try self.bindAnchor(name);
        slot.* = .{ .data = .{ .string = field }, .directive = null };
    }
    return field;
}

// Explicit entries win regardless of their position. Among merged mappings,
// the first one wins. A merge replaces whole values, never nested fields.
fn mapping(self: *Parser, depth: u8) !Value {
    var map: std.json.ObjectMap = .empty;
    var merge: ?Value = null;
    while (try self.next() != .mapping_end) {
        const field = try self.mappingKey();
        const inherit = self.event == .scalar and self.event.scalar.tag == null and self.event.scalar.style == .plain and std.mem.eql(u8, field, "<<");
        _ = try self.next();
        if (inherit) {
            if (merge != null) return error.DuplicateKey;
            const source = try self.value(depth + 1);
            if (source.directive != null) return error.UnsupportedTag;
            merge = source.data;
        } else {
            if (map.contains(field)) return error.DuplicateKey;
            const item = try self.value(depth + 1);
            if (item.directive) |directive| {
                if (field.len == 0) return error.EmptyKey;
                try self.tags.?.put(self.arena, field.ptr, directive);
            }
            // Reset payloads cannot trigger interpolation or file reads.
            try map.putNoClobber(self.arena, field, if (item.directive == .reset) .null else item.data);
        }
    }
    if (merge) |source| {
        const sources: []const Value = if (source == .array) source.array.items else &.{source};
        for (sources) |item| {
            if (item != .object) return error.ExpectedMergeMapping;
            for (item.object.keys(), item.object.values()) |field, entry| {
                if (!map.contains(field)) try map.putNoClobber(self.arena, field, entry);
            }
        }
    }
    return .{ .object = map };
}

// Normalization mutates maps and arrays in place. Sharing those objects
// would interpolate a literal dollar twice or leak overrides into siblings.
pub fn duplicate(arena: std.mem.Allocator, budget: *Budget, source: Value) !Value {
    return copy(arena, budget, null, source, 2);
}

fn copy(
    arena: std.mem.Allocator,
    budget: *Budget,
    directives: ?*Tags,
    source: Value,
    depth: u8,
) anyerror!Value {
    if (depth >= depth_max) return error.TooDeep;
    if (budget.copies == 0) return error.AliasExpansionLimit;
    budget.copies -= 1;
    switch (source) {
        .object => |object| {
            var result: std.json.ObjectMap = .empty;
            for (object.keys(), object.values()) |field, entry| {
                try budget.charge(field.len);
                var key = field;
                if (directives) |tags| {
                    if (tags.get(field.ptr)) |tag| {
                        key = try arena.dupe(u8, field);
                        try tags.put(arena, key.ptr, tag);
                    }
                }
                const item = try copy(arena, budget, directives, entry, depth + 1);
                try result.putNoClobber(arena, key, item);
            }
            return .{ .object = result };
        },
        .array => |array| {
            var result = std.json.Array.init(arena);
            for (array.items) |entry| try result.append(try copy(arena, budget, directives, entry, depth + 1));
            return .{ .array = result };
        },
        .string, .number_string => |text| try budget.charge(text.len),
        .null, .bool, .integer, .float => {},
    }
    return source;
}

test "alias expansion charges nested nodes, keys and repeated scalar bytes" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var nodes = Budget{ .copies = 7 };
    const nested = "a: &a [x, y]\nb: &b [*a, *a]\nc: *b";
    try std.testing.expectError(error.AliasExpansionLimit, parse(arena, nested, &nodes, null));
    var bytes = Budget{ .bytes = 7 };
    const repeated = "a: &a {key: value}\nb: *a";
    try std.testing.expectError(error.AliasExpansionLimit, parse(arena, repeated, &bytes, null));
    var depth = Budget{};
    const deep = "a: &a [[[[[[[[x]]]]]]]]\nb: [[[[[[[[*a]]]]]]]]";
    try std.testing.expectError(error.TooDeep, parse(arena, deep, &depth, null));
}

test "anchors are local to a document and merge keys must be plain scalars" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var budget = Budget{};
    const first = try parse(arena, "value: &v {'<<': literal}", &budget, null);
    const fields = first.object.get("value").?.object;
    try std.testing.expectEqualStrings("literal", fields.get("<<").?.string);
    try std.testing.expectError(error.UnknownAlias, parse(arena, "copy: *v", &budget, null));
    for ([_]struct { []const u8, anyerror }{
        .{ "&v a: x\n*v : y", error.DuplicateKey },
        .{ "a: &v [x]\n*v : y", error.UnsupportedKey },
        .{ "a: &a {<<: *a}", error.RecursiveAlias },
        .{ "a: {<<: {}, <<: {}}", error.DuplicateKey },
        .{ "a: {<<: [x]}", error.ExpectedMergeMapping },
    }) |case| {
        try std.testing.expectError(case[1], parse(arena, case[0], &budget, null));
    }
}

test "Compose owns decoded scalars and retains plain style through aliases" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var budget = Budget{};
    const input = try arena.dupe(u8, "\xef\xbb\xbf---\r\nuid: &id '1001'\r\n" ++
        "services: {app: {user: *id}}\r\n" ++
        "literal: |-\r\n  a\r\n  b\r\nfolded: >-\r\n  a\r\n  b\r\n" ++
        "quoted: 'null'\r\nempty: ~\r\nunicode: \"\\u2603\"\r\n");
    const doc = (try parse(arena, input, &budget, null)).object;
    @memset(input, 0);
    const app = doc.get("services").?.object.get("app").?.object;
    try t.expectEqualStrings("1001", app.get("user").?.string);
    try t.expectEqualStrings("a\nb", doc.get("literal").?.string);
    try t.expectEqualStrings("a b", doc.get("folded").?.string);
    try t.expectEqualStrings("null", doc.get("quoted").?.string);
    try t.expect(doc.get("empty").? == .null);
    try t.expectEqualStrings("☃", doc.get("unicode").?.string);
    const numeric = "uid: &id 1001\nservices: {app: {user: *id}}";
    try t.expectError(error.ExpectedString, parse(arena, numeric, &budget, null));
}

test "invalid streams and excessive nesting fail before model expansion" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var budget = Budget{};
    try t.expectError(error.MissingDocument, parse(arena, "# empty\n", &budget, null));
    try t.expectError(error.InvalidYaml, parse(arena, "key: \xff", &budget, null));
    try t.expectError(error.InvalidScalar, parse(arena, "key: \"\\0\"", &budget, null));
    const deep = try arena.alloc(u8, bytes_max);
    @memset(deep, '[');
    try t.expectError(error.TooDeep, parse(arena, deep, &budget, null));
    try t.expectEqual((Budget{}).copies, budget.copies);
}

// compose-go v2.17.0 paths/resolve.go maybeUnixPath only resolves strings.
// Retain numeric devices through include and merge until typed decoding.
fn volumeDevices(self: *const Parser, resources: ?Value) void {
    const entries = resources orelse return;
    if (entries != .object or self.budget.scalars != null) return;
    for (entries.object.values()) |entry| {
        if (entry != .object) continue;
        const opts = entry.object.get("driver_opts") orelse continue;
        if (opts != .object) continue;
        const device = opts.object.getPtr("device") orelse continue;
        if (device.* != .string) continue;
        const text = device.string;
        if (self.plain_ids.contains(text.ptr)) device.* = .{ .number_string = text };
    }
}

fn validateDriverOptions(self: *const Parser, resources: ?Value) !void {
    const entries = resources orelse return;
    if (entries != .object) return;
    for (entries.object.values()) |entry| {
        if (entry != .object) continue;
        const options = entry.object.get("driver_opts") orelse continue;
        if (options != .object) continue;
        for (options.object.values()) |option| {
            if (option == .string and self.plain_bools.contains(option.string.ptr)) return error.InvalidResourceMetadata;
        }
    }
}

fn providerType(self: *const Parser, service: std.json.ObjectMap) !void {
    const provider = service.get("provider") orelse return;
    if (provider != .object) return;
    const kind = provider.object.get("type") orelse return;
    if (kind != .string or self.plain_ids.contains(kind.string.ptr) or self.plain_bools.contains(kind.string.ptr)) return error.InvalidProvider;
}

// Compose spec 2109aa20, 06-networks.md ipam. Validate structure
// before interpolation, including config --no-interpolate.
fn addressMap(self: *const Parser, entries: Value) !void {
    if (entries != .object) return error.InvalidIPAMOptions;
    for (entries.object.values()) |entry| {
        if (entry != .string) return error.InvalidIPAMOptions;
        try self.checkString(entry, false);
    }
}

fn poolStrings(self: *const Parser, config: Value) !void {
    if (config != .array) return error.UnsupportedIPAM;
    for (config.array.items) |row| {
        if (row != .object) return error.InvalidSubnet;
        for (row.object.keys(), row.object.values()) |key, v| {
            if (std.mem.startsWith(u8, key, "x-")) continue;
            if (std.mem.eql(u8, key, "aux_addresses")) {
                try self.addressMap(v);
                continue;
            }
            if (!std.mem.eql(u8, key, "subnet") and !std.mem.eql(u8, key, "gateway") and
                !std.mem.eql(u8, key, "ip_range")) return error.UnsupportedIPAM;
            if (v != .string) return error.InvalidSubnet;
            try self.checkString(v, false);
        }
    }
}

fn ipamOptions(self: *const Parser, networks: ?Value) !void {
    const defs = networks orelse return;
    if (defs != .object) return;
    for (defs.object.values()) |network| {
        if (network != .object) continue;
        const ipam = network.object.get("ipam") orelse continue;
        if (ipam != .object) return error.UnsupportedIPAM;
        for (ipam.object.keys(), ipam.object.values()) |key, v| {
            if (std.mem.eql(u8, key, "driver")) {
                if (v != .string) return error.UnsupportedIPAM;
                try self.checkString(v, false);
            } else if (std.mem.eql(u8, key, "config")) {
                try self.poolStrings(v);
            } else if (std.mem.eql(u8, key, "options")) {
                try self.addressMap(v);
            } else if (!std.mem.startsWith(u8, key, "x-")) return error.UnsupportedIPAM;
        }
    }
}

test "document limits and anchor scope are shared across a YAML input stream" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var budget = Budget{ .documents_left = 2 };
    const docs = try documents(a, "a: &v [!reset old, !!str null]\n---\nb: &v [!override true, two]\n", &budget);
    try t.expectEqual(2, docs.len);
    try t.expectEqualStrings("null", docs[0].root.object.get("a").?.array.items[0].string);
    try t.expectEqualStrings("true", docs[1].root.object.get("b").?.array.items[0].string);
    try t.expectError(error.TooManyDocuments, documents(a, "x: y", &budget));
    budget = .{};
    try t.expectError(error.UnknownAlias, documents(a, "a: &v one\n---\nb: *v", &budget));
}

test "aliases follow the most recent anchor declaration including nested rebindings" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var budget = Budget{};
    const doc = try parse(storage.allocator(), "a: &v x\nb: *v\nc: &v {&v y: z}\n*v : *v", &budget, null);
    try std.testing.expectEqualStrings("x", doc.object.get("b").?.string);
    try std.testing.expectEqualStrings("y", doc.object.get("y").?.string);
}

test "typed YAML uses scalar provenance for aliased grants and service users" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var budget = Budget{};
    const doc = try parse(a, "x-enable: &v !!bool 'TRUE'\nservices: {app: {use_api_socket: *v, user: !!str 0012}}", &budget, null);
    const app = doc.object.get("services").?.object.get("app").?.object;
    try t.expectEqualStrings("true", app.get("use_api_socket").?.string);
    try t.expectEqualStrings("0012", app.get("user").?.string);
    try t.expectError(error.InvalidApiSocket, parse(a, "services: {app: {use_api_socket: !!str true}}", &budget, null));
    try t.expectError(error.ExpectedString, parse(a, "services: {app: {user: !!int '0x10'}}", &budget, null));
    try t.expectError(error.ExpectedString, parse(a, "x-id: &id 0\nservices: {app: {cpuset: *id}}", &budget, null));
    try t.expectError(error.ExpectedString, parse(a, "services: {app: {cpuset: false}}", &budget, null));
    _ = try parse(a, "services: {app: {cpuset: !!str 0}}", &budget, null);
    try t.expectError(error.InvalidScalar, parse(a, "a: !!int '2.5'", &budget, null));
    try t.expectError(error.UnsupportedTag, parse(a, "a: !!map [1]", &budget, null));
}

test "raw config checks string-only grant properties without coercing numeric modes" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var scalars: Scalars = .empty;
    var budget = Budget{ .scalars = &scalars };
    const a = storage.allocator();
    try t.expectError(error.ExpectedString, parse(a, "services: {web: {configs: [{source: 123}]}}", &budget, null));
    _ = try parse(a, "services: {web: {configs: [{source: '123', mode: 0444}]}}", &budget, null);
}

test "schema lists distinguish arguments, numeric groups and environment maps" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var budget = Budget{};
    const a = storage.allocator();
    _ = try parse(a,
        \\x-num: &num 12
        \\services:
        \\  app:
        \\    group_add: [*num]
        \\    expose: [80]
        \\    environment: {COUNT: *num, ACTIVE: true}
        \\    labels: {count: *num}
        \\    command: [sleep, !!str 12]
    , &budget, null);
    try t.expectError(error.ExpectedString, parse(a, "services: {web: {command: [sleep, 12]}}", &budget, null));
    try t.expectError(error.ExpectedString, parse(a, "services: {web: {group_add: [false]}}", &budget, null));
    try t.expectError(error.ExpectedString, parse(a, "jobs: {web: {entrypoint: [true]}}", &budget, null));
}
