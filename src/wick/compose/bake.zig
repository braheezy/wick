// Docker Buildx v0.39.1 bake/bake.go (Group, Target, linked targets)
// and commands/bake.go. Generate one JSON document per solve. The plugin
// owns session transfer, parallel execution, caching and Docker export.
const std = @import("std");
const config = @import("build_config.zig");
const model = @import("model.zig");
const wire = @import("wire.zig");
const Ref = @import("../images/reference.zig").Ref;
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const Options = struct {
    mode: enum { auto, force, never } = .auto,
    builder: ?Str = null,
    directory: Str = ".",
    print: bool = false,
    managed_gateway: bool = false,
    default_platform: Str = "",
    check: bool = false,
    push: bool = false,
    quiet: bool = false,
    sbom: ?Str = null,
    provenance: ?Str = null,
    progress_mode: ?Str = null,
    dry: bool = false,
    dependencies: bool = false,
    pull: bool = false,
    no_cache: bool = false,
    ssh: ?Str = null,
    arguments: Map = .empty,
    names: Map = .empty,

    pub fn parse(self: *Options, arena: Allocator, flags: []const [:0]const u8) !void {
        return self.parseReporting(arena, flags, null);
    }

    pub fn parseReporting(self: *Options, arena: Allocator, flags: []const [:0]const u8, diagnostic: ?*@import("../compat/Diagnostic.zig")) !void {
        var scanner = @import("../compat/parser.zig").Compose.init(.build, flags).reportTo(diagnostic);
        while (try scanner.next()) |token| {
            const arg = token.value;
            const flag = token.id orelse {
                try self.names.put(arena, arg, .null);
                continue;
            };
            switch (flag) {
                .progress => self.progress_mode = token.value,
                .print => self.print = eq(u8, arg, "true"),
                .quiet => self.quiet = eq(u8, arg, "true"),
                .sbom => self.sbom = arg,
                .provenance => self.provenance = arg,
                .check => self.check = eq(u8, arg, "true"),
                .push => self.push = eq(u8, arg, "true"),
                // Compose v5.8.1 build --print ignores this legacy flag.
                // BuildKit owns context transfer.
                .compress => {},
                // Compose v5.8.1 registers this hidden legacy boolean without
                // binding it to build options. The root limit controls Bake.
                .parallel => {},
                // Compose v5.8.1 cmd/compose/build.go registers legacy cleanup flags.
                // BuildKit manages build execution and cleanup for both values.
                .@"force-rm", .@"no-rm" => {},
                // Compose v5.8.1 accepts this classic-builder limit, but Bake ignores it.
                .memory => try validateMemory(arena, arg),
                .@"dry-run" => self.dry = eq(u8, arg, "true"),
                .@"with-dependencies" => self.dependencies = eq(u8, arg, "true"),
                .pull => self.pull = eq(u8, arg, "true"),
                .@"no-cache" => self.no_cache = eq(u8, arg, "true"),
                .builder => self.builder = arg,
                .ssh => self.ssh = arg,
                .@"build-arg" => {
                    const key = std.mem.sliceTo(arg, '=');
                    if (key.len == 0) return error.Usage;
                    try self.arguments.put(arena, key, if (key.len == arg.len) .null else .{ .string = arg[key.len + 1 ..] });
                },
                else => return error.NotYetSupported,
            }
        }
        if (self.ssh) |raw| _ = try @import("ssh.zig").cli(raw);
    }
};

// Docker go-units v0.5.0 size.go, RAMInBytes/parseSize. Only validate
// the spelling here because the classic-builder byte count is unused by Bake.
fn validateMemory(arena: Allocator, raw: Str) !void {
    const split = std.mem.lastIndexOfAny(u8, raw, "0123456789. ") orelse return error.Usage;
    const number_end = if (raw[split] == ' ') split else split + 1;
    try validateMemoryNumber(arena, raw[0..number_end]);

    const unit = raw[split + 1 ..];
    if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "b")) return;
    if (std.mem.indexOfScalar(u8, "kmgtp", std.ascii.toLower(unit[0])) == null)
        return error.Usage;
    const suffix = unit[1..];
    if (suffix.len == 0) return;
    if (std.ascii.eqlIgnoreCase(suffix, "b")) return;
    if (std.ascii.eqlIgnoreCase(suffix, "ib")) return;
    return error.Usage;
}

// Go's strconv.ParseFloat requires a binary exponent for hexadecimal floats
// and allows one underscore immediately after the hexadecimal prefix.
fn validateMemoryNumber(arena: Allocator, number: Str) !void {
    if (number.len == 0) return error.Usage;
    const sign_len: usize = if (number[0] == '+' or number[0] == '-') 1 else 0;
    const unsigned = number[sign_len..];
    var normalized = number;
    if (std.ascii.startsWithIgnoreCase(unsigned, "0x")) {
        if (std.mem.indexOfAny(u8, unsigned, "pP") == null) return error.Usage;
        if (std.ascii.startsWithIgnoreCase(unsigned, "0x_")) {
            if (unsigned.len < 4 or !std.ascii.isHex(unsigned[3])) return error.Usage;
            normalized = try std.mem.concat(arena, u8, &.{
                number[0 .. sign_len + 2],
                unsigned[3..],
            });
        }
    }
    const amount = std.fmt.parseFloat(f64, normalized) catch return error.Usage;
    if (amount < 0) return error.Usage;
    if (std.math.isFinite(amount)) return;
    // The upstream byte parser also accepts explicit non-finite literals
    // before a space separator. No numeric conversion is needed for Bake.
    if (std.ascii.eqlIgnoreCase(number, "nan")) return;
    if (std.ascii.eqlIgnoreCase(unsigned, "inf")) return;
    if (std.ascii.eqlIgnoreCase(unsigned, "infinity")) return;
    return error.Usage;
}

pub const Selection = struct {
    for_start: bool = false,
    selected: [model.services_max]bool = @splat(false),

    // An explicit build traverses runtime dependencies only on request.
    // Linked build contexts are always part of the same solve.
    pub fn explicit(services: Map, options: Options) !Selection {
        var result = Selection{};
        if (options.names.count() == 0) {
            @memset(result.selected[0..services.count()], true);
        }
        for (options.names.keys()) |name| {
            const i = services.getIndex(name) orelse return error.UnknownService;
            result.selected[i] = true;
        }
        result.expand(services, options.dependencies);
        return result;
    }

    pub fn startup(services: Map, images: []const wire.Image, options: Options) !Selection {
        return startupFor(services, services, images, options);
    }

    pub fn startupFor(services: Map, runtime: Map, images: []const wire.Image, options: Options) !Selection {
        if (runtime.count() != images.len) return error.MissingImageStatus;
        var result = Selection{ .for_start = true };
        for (runtime.keys(), runtime.values(), images) |key, service, image| {
            const i = services.getIndex(key).?;
            if (@import("replicas.zig").count(service.object) == 0) continue;
            const policy = if (service.object.get("pull_policy")) |p| p.string else "missing";
            const missing = image.digest == null;
            const allowed = !model.neverPull(service.object);
            if (service.object.contains("build")) {
                result.selected[i] = switch (options.mode) {
                    .force => true,
                    .never => false,
                    .auto => eq(u8, policy, "build") or (allowed and missing),
                };
                if (missing and !result.selected[i]) return error.BuildRequired;
            } else if (missing and !allowed) return error.MissingImage;
        }
        result.expand(services, false);
        return result;
    }

    fn expand(self: *Selection, services: Map, runtime: bool) void {
        for (0..services.count()) |_| {
            var changed = false;
            for (services.values(), 0..) |item, i| {
                if (!self.selected[i]) continue;
                if (runtime) {
                    if (item.object.get("depends_on")) |deps| {
                        for (deps.object.keys()) |key| {
                            const j = services.getIndex(key) orelse continue;
                            if (!self.selected[j]) changed = true;
                            self.selected[j] = true;
                        }
                    }
                }
                for (config.contexts(item.object).values()) |ctx| {
                    const key = config.dependency(ctx) orelse continue;
                    const j = services.getIndex(key).?;
                    if (!self.selected[j]) changed = true;
                    self.selected[j] = true;
                }
            }
            if (!changed) break;
        }
        for (services.values(), 0..) |item, i| {
            if (!item.object.contains("build")) self.selected[i] = false;
        }
    }

    pub fn any(self: *const Selection) bool {
        return std.mem.findScalar(bool, &self.selected, true) != null;
    }

    pub fn describe(self: *const Selection, services: Map, out: *std.Io.Writer) !void {
        for (services.keys(), 0..) |name, i| {
            if (self.selected[i]) try out.print("build {s}\n", .{name});
        }
    }
};

// Compose v5.8.1 internal/build/bake.go: toBakeAttest and bakeArgs.
fn attestTarget(arena: Allocator, target: *Map, build: Map) !void {
    var values = std.json.Array.init(arena);
    for ([_]Str{ "provenance", "sbom" }) |kind| {
        const original = if (build.get(kind)) |value| value.string else "";
        if (try yamlAttest(arena, kind, original)) |descriptor| {
            try values.append(.{ .string = descriptor });
        }
    }
    if (values.items.len != 0) try target.put(arena, "attest", .{ .array = values });
}

fn yamlAttest(arena: Allocator, kind: Str, raw: Str) !?Str {
    if (raw.len == 0) return null;
    const suffix = if (eq(u8, raw, "true")) "" else if (eq(u8, raw, "false"))
        ",disabled=true"
    else
        try std.fmt.allocPrint(arena, ",{s}", .{raw});
    return try std.fmt.allocPrint(arena, "type={s}{s}", .{ kind, suffix });
}

fn targetName(arena: Allocator, services: Map, i: usize) !Str {
    const id = try std.fmt.allocPrint(arena, "svc-{d}-{s}", .{ i, services.keys()[i] });
    std.mem.replaceScalar(u8, id, '.', '-');
    return id;
}

// Compose v5.8.1 build --print. Allocate identifiers in name order so
// links to later targets also see the final collision suffix.
fn documentNames(a: Allocator, services: Map, selection: Selection, preview: bool) ![model.services_max]Str {
    var result: [model.services_max]Str = @splat("");
    var keys: [model.services_max]Str = @splat("");
    var count: usize = 0;
    for (services.keys(), 0..) |name, i| {
        if (!selection.selected[i]) continue;
        if (!preview) {
            result[i] = try targetName(a, services, i);
            continue;
        }
        keys[count] = name;
        count += 1;
    }
    std.mem.sort(Str, keys[0..count], {}, struct {
        fn less(_: void, l: Str, r: Str) bool {
            return std.mem.lessThan(u8, l, r);
        }
    }.less);
    var taken: Map = .empty;
    for (keys[0..count]) |name| {
        const storage = try a.alloc(u8, name.len + count);
        @memcpy(storage[0..name.len], name);
        std.mem.replaceScalar(u8, storage[0..name.len], '.', '_');
        @memset(storage[name.len..], '_');
        var n = name.len;
        while (taken.contains(storage[0..n])) n += 1;
        result[services.getIndex(name).?] = storage[0..n];
        try taken.putNoClobber(a, storage[0..n], .null);
    }
    return result;
}

fn addTag(arena: Allocator, tags: *std.json.Array, seen: *Map, name: Str, push: bool, implicit_preview: bool) !void {
    // Compose v5.8.1 can print a derived name even when it cannot be
    // loaded into the image store (for example, a project ending in "_").
    const canonical = Ref.buildTag(arena, name, push) catch |err| switch (err) {
        error.InvalidReference => if (implicit_preview) name else return err,
        else => return err,
    };
    if (seen.contains(canonical)) return error.DuplicateBuildTag;
    try seen.putNoClobber(arena, canonical, .null);
    try tags.append(.{ .string = name });
}

fn buildSecrets(arena: Allocator, target: *Map, project: Map, build: Map) !void {
    if (build.get("secrets")) |grants| {
        const secrets = try @import("secrets.zig").descriptors(arena, project, grants);
        if (secrets.array.items.len != 0) try target.put(arena, "secret", secrets);
    }
}

// Compose 5.8.1 internal/build/bake.go adds implicit grants after
// explicit entries. The managed builder cannot authorize elevated solves.
fn buildEntitlements(arena: Allocator, target: *Map, build: Map, preview: bool) !void {
    var grants = std.json.Array.init(arena);
    if (build.get("entitlements")) |items| try grants.appendSlice(items.array.items);
    if (build.get("privileged")) |flag| {
        if (flag.bool) try imply(&grants, "security.insecure");
    }
    if (build.get("network")) |mode| {
        if (eq(u8, mode.string, "host")) try imply(&grants, "network.host");
    }
    if (grants.items.len == 0) return;
    if (!preview) return error.UnsupportedBuildEntitlements;
    try target.put(arena, "entitlements", .{ .array = grants });
}

fn imply(grants: *std.json.Array, name: Str) !void {
    for (grants.items) |item| {
        if (eq(u8, item.string, name)) return;
    }
    try grants.append(.{ .string = name });
}

// Compose v5.8.1 build --print and BuildKit solves share these labels.
// Copy before overriding reserved keys so config and service hashes stay stable.
fn buildLabels(a: Allocator, project: Map, name: Str, build: Map) !Value {
    const Scope = @import("image_scope.zig");
    var labels: Map = .empty;
    if (build.get("labels")) |input| {
        for (input.object.keys(), input.object.values()) |key, value| try labels.put(a, key, value);
    }
    try labels.put(a, Scope.project_label, project.get("name").?);
    try labels.put(a, Scope.service_label, .{ .string = name });
    try labels.put(a, Scope.version_label, .{ .string = "5.8.1" });
    return .{ .object = labels };
}

// Compose v5.8.1 internal/build/bake.go prepareBakeBuild. Bake parses
// HCL JSON, so the Dockerfile and argument values need one escape layer.
fn literal(a: Allocator, value: Value) !Value {
    if (value != .string) return error.ExpectedBuildString;
    if (std.mem.find(u8, value.string, "${") == null) return value;
    return .{ .string = try std.mem.replaceOwned(u8, a, value.string, "${", "$${") };
}

fn checkTemplates(bytes: Str) !void {
    if (std.mem.find(u8, bytes, "%{") != null) return error.UnsupportedInterpolation;
    var rest = bytes;
    while (std.mem.find(u8, rest, "${")) |i| {
        if (i == 0 or rest[i - 1] != '$') return error.UnsupportedInterpolation;
        rest = rest[i + 2 ..];
    }
}

// Compose v5.8.1 internal/build/bake.go prepareBakeBuild.
// An unresolved CLI name masks a YAML default. NAME= remains explicit.
fn buildArgs(a: Allocator, target: *Map, build: Map, overrides: Map) !void {
    var args: Map = .empty;
    if (build.get("args")) |defaults| {
        for (defaults.object.keys(), defaults.object.values()) |key, value| {
            if (value != .null and !overrides.contains(key)) try args.put(a, key, try literal(a, value));
        }
    }
    for (overrides.keys(), overrides.values()) |key, value| {
        if (value != .null) try args.put(a, key, try literal(a, value));
    }
    if (args.count() != 0) try target.put(a, "args", .{ .object = args });
}

fn buildFields(arena: Allocator, target: *Map, project: Map, name: Str, build: Map) !void {
    try target.put(arena, "labels", try buildLabels(arena, project, name, build));
    for ([_]Str{ "context", "dockerfile", "target", "network" }) |key| {
        if (build.get(key)) |value| try target.put(arena, key, value);
    }
    if (build.get("dockerfile_inline")) |inline_file| {
        try target.put(arena, "dockerfile-inline", try literal(arena, inline_file));
    }
}

// Compose v5.8.1 internal/build/bake.go. Explicit builds keep the
// platform list. Startup must export one runnable image to the Engine.
fn outputSettings(a: Allocator, target: *Map, service: Map, build: Map, opts: Options, startup: bool) !void {
    if (opts.print) {
        if (target.getPtr("dockerfile")) |file| {
            const context = target.get("context").?.string;
            if (!config.remote(context)) file.string = try std.fs.path.resolveAlloc(a, &.{ context, file.string });
        }
    }
    var platforms = std.json.Array.init(a);
    if (build.get("platforms")) |list| {
        try platforms.appendSlice(list.array.items);
    } else if (service.get("platform")) |item| try platforms.append(item);
    if (opts.default_platform.len != 0) {
        if (platforms.items.len == 0) try platforms.append(.{ .string = opts.default_platform });
        for (platforms.items) |item| {
            if (eq(u8, item.string, opts.default_platform)) break;
        } else return error.PlatformMismatch;
    }
    if (platforms.items.len == 0 and !opts.print) try platforms.append(.{ .string = "linux/arm64" });
    if (startup) {
        const chosen = try startupPlatform(platforms.items, service, opts.default_platform);
        platforms.clearRetainingCapacity();
        try platforms.append(chosen);
    }
    if (!opts.print) for (platforms.items) |item| {
        if (!config.nativePlatform(item.string) and !eq(u8, item.string, "linux/amd64")) return error.UnsupportedPlatform;
    };
    if (platforms.items.len != 0) try target.put(a, "platforms", .{ .array = platforms });
}

fn startupPlatform(items: []const Value, service: Map, fallback: Str) !Value {
    const preferred = if (service.get("platform")) |value| value.string else fallback;
    for (items) |item| {
        if (preferred.len != 0 and !eq(u8, item.string, preferred)) continue;
        if (config.nativePlatform(item.string)) return item;
    }
    return error.UnsupportedPlatform;
}

fn buildContexts(arena: Allocator, target: *Map, inputs: Map, services: Map, ids: []const Str) !void {
    var contexts: Map = .empty;
    for (inputs.keys(), inputs.values()) |key, v| {
        const path = if (config.dependency(v)) |dep| blk: {
            const j = services.getIndex(dep).?;
            std.debug.assert(ids[j].len != 0);
            const linked = ids[j];
            break :blk try std.fmt.allocPrint(arena, "target:{s}", .{linked});
        } else v.string;
        try contexts.put(arena, key, .{ .string = path });
    }
    if (contexts.count() != 0) try target.put(arena, "contexts", .{ .object = contexts });
}

pub fn document(arena: Allocator, project: Map, selection: Selection, opts: Options) !Str {
    const services = project.get("services").?.object;
    var targets: Map = .empty;
    var names = std.json.Array.init(arena);
    var seen: Map = .empty;
    const ids = try documentNames(arena, services, selection, opts.print);
    for (services.keys(), services.values(), 0..) |name, service, i| {
        if (!selection.selected[i]) continue;
        const id = ids[i];
        try names.append(.{ .string = id });
        const build = service.object.get("build").?.object;
        var target: Map = .empty;
        try buildEntitlements(arena, &target, build, opts.print);
        try attestTarget(arena, &target, build);
        const push = opts.push and service.object.contains("image");
        try buildFields(arena, &target, project, name, build);
        try outputSettings(arena, &target, service.object, build, opts, selection.for_start);
        try buildOutput(arena, &target, opts, push);
        try buildSecrets(arena, &target, project, build);
        try @import("ssh.zig").addTarget(arena, &target, build.get("ssh"), opts.ssh);
        var tags = std.json.Array.init(arena);
        try addTag(arena, &tags, &seen, try model.imageName(arena, project, name), push, (opts.print or opts.dry) and !service.object.contains("image"));
        if (build.get("tags")) |extra| {
            for (extra.array.items) |tag| try addTag(arena, &tags, &seen, tag.string, push, false);
        }
        try target.put(arena, "tags", .{ .array = tags });
        try @import("build_options.zig").bake(arena, &target, build, if (opts.print) .preview else if (opts.managed_gateway) .managed else .external);
        if (opts.no_cache or build.contains("no_cache")) {
            try target.put(arena, "no-cache", .{ .bool = true });
        }
        if (opts.pull or build.contains("pull")) try target.put(arena, "pull", .{ .bool = true });
        try buildArgs(arena, &target, build, opts.arguments);
        try buildContexts(arena, &target, config.contexts(service.object), services, &ids);
        try targets.putNoClobber(arena, id, .{ .object = target });
    }
    if (!opts.print and !opts.check and !selection.for_start)
        try @import("linked_platforms.zig").expand(arena, services, &ids, &targets);
    const bytes = try std.json.Stringify.valueAlloc(arena, .{
        .group = .{ .default = .{ .targets = Value{ .array = names } } },
        .target = Value{ .object = targets },
    }, .{ .whitespace = .indent_2 });
    // Bake accepts HCL JSON. Never let literal inputs become HCL expressions.
    try checkTemplates(bytes);
    return bytes;
}

// Compose v5.8.1 internal/build/bake.go selects registry output only
// for services with an explicit image. Build tags alone do not enable a push.
fn buildOutput(arena: Allocator, target: *Map, opts: Options, push: bool) !void {
    if (opts.check) return target.put(arena, "call", .{ .string = "lint" });
    const items: []const Value = if (target.get("platforms")) |list| list.array.items else &.{};
    // Foreign images cannot be loaded by the ARM64-only runtime.
    const foreign = items.len == 1 and !config.nativePlatform(items[0].string);
    const exporter = if (items.len > 1 or (foreign and !opts.print and !push))
        (if (push) "type=image,push=true" else "type=image,push=false")
    else if (push)
        "type=registry"
    else
        "type=docker";
    var outputs = std.json.Array.init(arena);
    try outputs.append(.{ .string = exporter });
    try target.put(arena, "output", .{ .array = outputs });
}

// Buildx v0.39.1 rejects --jobs below the target count for linked
// targets. Merge overlapping context graphs, then batch independent
// components. Ids are dense in first-service order, independent of YAML
// traversal through a diamond. No layer crosses a process boundary here.
const Groups = struct {
    ids: [model.services_max]usize = undefined,
    count: usize = 0,
    linked: bool = false,

    fn init(services: Map, selection: Selection) Groups {
        var result = Groups{};
        const ids = result.ids[0..services.count()];
        for (ids, 0..) |*id, i| id.* = i;
        for (services.values(), 0..) |service, i| {
            if (!selection.selected[i]) continue;
            for (config.contexts(service.object).values()) |ctx| {
                const name = config.dependency(ctx) orelse continue;
                const j = services.getIndex(name).?;
                std.debug.assert(selection.selected[j]);
                const from = ids[j];
                if (ids[i] == from) continue;
                result.linked = true;
                for (ids) |*id| {
                    if (id.* == from) id.* = ids[i];
                }
            }
        }
        var dense: [model.services_max]?usize = @splat(null);
        for (ids, 0..) |*id, i| {
            if (!selection.selected[i]) continue;
            if (dense[id.*] == null) {
                dense[id.*] = result.count;
                result.count += 1;
            }
            id.* = dense[id.*].?;
        }
        return result;
    }
};

pub const Solve = struct {
    eager: ?*@import("eager.zig") = null,
    environ: std.process.Environ,
    host: Str,
    opts: Options,
    limit: u8,

    pub fn run(
        self: Solve,
        arena: Allocator,
        project: Map,
        selection: Selection,
        bytes: Str,
    ) !void {
        const services = project.get("services").?.object;
        try @import("secrets.zig").preflight(project, &selection.selected, self.environ);
        const groups = Groups.init(services, selection);
        std.debug.assert(self.limit > 0 and groups.count > 0);
        if (!groups.linked or groups.count <= self.limit) {
            return self.invoke(bytes, !groups.linked, &.{});
        }
        var failed_check = false;
        var start: usize = 0;
        while (start < groups.count) : (start += self.limit) {
            var targets: std.ArrayList(Str) = .empty;
            for (0..services.count()) |i| {
                if (!selection.selected[i]) continue;
                const group = groups.ids[i];
                if (group >= start and group < start + self.limit) {
                    try targets.append(arena, try targetName(arena, services, i));
                }
            }
            std.debug.assert(targets.items.len > 0);
            self.invoke(bytes, false, targets.items) catch |err| {
                if (!self.opts.check or err != error.BuildCheckFailed) return err;
                failed_check = true;
            };
        }
        if (failed_check) return error.BuildCheckFailed;
    }

    fn invoke(self: Solve, bytes: Str, jobs_flag: bool, targets: []const Str) !void {
        const builder = @import("../builder/buildx.zig"){
            .eager = self.eager,
            .check = self.opts.check,
            .environ = self.environ,
            .host = self.host,
            .builder = self.opts.builder,
            .directory = self.opts.directory,
        };
        var buf: [4]u8 = undefined;
        const base = [_]Str{ "--file", "-" };
        var argv: [base.len + 7 + model.services_max]Str = undefined;
        @memcpy(argv[0..base.len], &base);
        var count: usize = base.len;
        if (self.opts.quiet) {
            argv[count] = "--quiet";
            count += 1;
        }
        if (jobs_flag) {
            argv[count] = "--jobs";
            argv[count + 1] = try std.fmt.bufPrint(&buf, "{d}", .{self.limit});
            count += 2;
        }
        const attest_flags = [_]Str{ "--sbom", "--provenance" };
        const attest_values = [_]?Str{ self.opts.sbom, self.opts.provenance };
        for (attest_flags, attest_values) |flag, raw| {
            const value = raw orelse continue;
            if (value.len == 0) continue;
            argv[count] = flag;
            argv[count + 1] = value;
            count += 2;
        }
        @memcpy(argv[count..][0..targets.len], targets);
        try builder.run(.bake, argv[0 .. count + targets.len], bytes);
    }
};

// Linked build inputs always travel together. A runtime dependency enters
// the build graph only with --with-dependencies, even in reverse file order.
test "selected Bake graph preserves explicit args and resolves target links" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = (try model.normalize(arena,
        \\services:
        \\  api:
        \\    build:
        \\      context: ../src
        \\      args: {MODE: old}
        \\      tags: [demo:second]
        \\      cache_from: [demo:cache]
        \\      cache_to: [type=inline]
        \\      no_cache_filter: runner
        \\      extra_hosts: [mirror=127.0.0.1]
        \\      shm_size: 64m
        \\      ulimits: {nofile: {soft: 128, hard: 256}, core: 0, fsize: {soft: 0, hard: 20}}
        \\      additional_contexts: [foundation=service:base, assets=./assets]
        \\    depends_on: [db]
        \\  db: {image: test/db, build: .}
        \\  base: {build: {dockerfile_inline: "FROM scratch"}}
    , .{ .fallback = "demo", .directory = "/work/project" })).object;
    const services = project.get("services").?.object;
    var opts = Options{};
    try opts.parse(arena, &.{ "api", "--build-arg", "MODE=a=b", "--no-cache", "--pull" });
    const chosen = try Selection.explicit(services, opts);
    try t.expectEqualSlices(bool, &.{ true, false, true }, chosen.selected[0..3]);
    const bytes = try document(arena, project, chosen, opts);
    const result = try std.json.parseFromSliceLeaky(Value, arena, bytes, .{});
    const targets = result.object.get("target").?.object;
    try t.expectEqual(2, targets.count());
    const api = targets.get("svc-0-api").?.object;
    const labels = api.get("labels").?.object;
    try t.expectEqualStrings("demo", labels.get("com.docker.compose.project").?.string);
    try t.expectEqualStrings("api", labels.get("com.docker.compose.service").?.string);
    try t.expectEqualStrings("5.8.1", labels.get("com.docker.compose.version").?.string);
    try t.expectEqualStrings("/work/src", api.get("context").?.string);
    try t.expectEqualStrings("a=b", api.get("args").?.object.get("MODE").?.string);
    try t.expectEqualStrings("demo-api", api.get("tags").?.array.items[0].string);
    try t.expectEqualStrings("demo:second", api.get("tags").?.array.items[1].string);
    try t.expectEqualStrings("runner", api.get("no-cache-filter").?.array.items[0].string);
    try t.expectEqualStrings("demo:cache", api.get("cache-from").?.array.items[0].string);
    try t.expectEqualStrings("type=inline", api.get("cache-to").?.array.items[0].string);
    try t.expectEqualStrings("67108864", api.get("shm-size").?.string);
    try t.expectEqualStrings("127.0.0.1", api.get("extra-hosts").?.object.get("mirror").?.string);
    try t.expectEqualStrings("nofile=128:256", api.get("ulimits").?.array.items[0].string);
    try t.expectEqualStrings("core=0:0", api.get("ulimits").?.array.items[1].string);
    try t.expectEqualStrings("fsize=0:20", api.get("ulimits").?.array.items[2].string);
    try t.expect(api.get("no-cache").?.bool and api.get("pull").?.bool);
    const ctx = api.get("contexts").?.object;
    try t.expectEqualStrings("target:svc-2-base", ctx.get("foundation").?.string);
    try t.expectEqualStrings("/work/project/assets", ctx.get("assets").?.string);
    opts.dependencies = true;
    const all = try Selection.explicit(services, opts);
    try t.expect(all.selected[1]);
    const groups = Groups.init(services, all);
    try t.expectEqual(2, groups.count);
    try t.expectEqualSlices(usize, &.{ 0, 1, 0 }, groups.ids[0..3]);
    try opts.parse(arena, &.{"unknown"});
    try t.expectError(error.UnknownService, Selection.explicit(services, opts));
}

test "build policies distinguish missing images, forced rebuilds and no-build" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try model.normalize(arena,
        \\services:
        \\  api: {build: .}
        \\  db: {build: ., pull_policy: build}
        \\  worker: {image: alpine}
    , .{ .fallback = "demo" });
    const services = project.object.get("services").?.object;
    var images = [_]wire.Image{
        .{ .name = "demo-api", .digest = "abc" },
        .{ .name = "demo-db", .digest = "def" },
        .{ .name = "alpine", .digest = null },
    };
    const auto = try Selection.startup(services, &images, .{});
    try t.expectEqualSlices(bool, &.{ false, true, false }, auto.selected[0..3]);
    const force = try Selection.startup(services, &images, .{ .mode = .force });
    try t.expectEqualSlices(bool, &.{ true, true, false }, force.selected[0..3]);
    const skip = try Selection.startup(services, &images, .{ .mode = .never });
    try t.expect(!skip.any());
    images[0].digest = null;
    const disabled = Options{ .mode = .never };
    try t.expectError(error.BuildRequired, Selection.startup(services, &images, disabled));
    try t.expectError(error.MissingImageStatus, Selection.startup(services, &.{}, .{}));
}

test "two selected targets cannot overwrite the same canonical tag" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = (try model.normalize(arena,
        \\services:
        \\  a: {build: .}
        \\  b: {build: {tags: ['docker.io/library/demo-a:latest']}}
    , .{ .fallback = "demo" })).object;
    const all = try Selection.explicit(project.get("services").?.object, .{});
    try std.testing.expectError(error.DuplicateBuildTag, document(arena, project, all, .{}));
}

test "build check boolean preserves selection and can be disabled" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var opts = Options{};
    try opts.parse(arena, &.{ "api", "--check", "--with-dependencies" });
    try std.testing.expect(opts.check and opts.dependencies);
    try std.testing.expect(opts.names.contains("api"));
    try opts.parse(arena, &.{"--check=false"});
    try std.testing.expect(!opts.check);
    try std.testing.expectError(error.Usage, opts.parse(arena, &.{"--check=invalid"}));
}

test "Compose runtime attestation overrides replace YAML per type" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = (try model.normalize(arena,
        \\services:
        \\  api:
        \\    image: localhost:5019/test/image:attested
        \\    build: {sbom: true, provenance: mode=max}
    , .{ .fallback = "demo" })).object;
    var opts = Options{};
    try opts.parse(arena, &.{ "--sbom=false", "--push", "api" });
    const selected = try Selection.explicit(project.get("services").?.object, opts);
    const bytes = try document(arena, project, selected, opts);
    const builder_opts = try @import("../builder/options.zig").parse(arena, &.{
        "--sbom=false",
    });
    const build_plan = @import("../builder/plan.zig");
    const evaluated = try build_plan.evaluate(arena, .empty, bytes, builder_opts);
    const target = evaluated.object.get("target").?.object.get("svc-0-api").?.object;
    const values = target.get("attest").?.array.items;
    try std.testing.expectEqualStrings("provenance", values[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("max", values[0].object.get("mode").?.string);
    try std.testing.expectEqualStrings("sbom", values[1].object.get("type").?.string);
    try std.testing.expect(values[1].object.get("disabled").?.bool);
    const output = target.get("output").?.array.items[0].object;
    try std.testing.expectEqualStrings("registry", output.get("type").?.string);
}

test "Compose build prints explicit and implicit entitlements without allowing elevated solves" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = (try model.normalize(arena,
        \\services:
        \\  api:
        \\    build: {network: host, privileged: true, entitlements: [device, security.insecure]}
        \\  regular: {build: .}
    , .{ .fallback = "demo" })).object;
    const services = project.get("services").?.object;
    const all = try Selection.explicit(services, .{});
    const bytes = try document(arena, project, all, .{ .print = true });
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, bytes, .{});
    const targets = parsed.object.get("target").?.object;
    const grants = targets.get("api").?.object.get("entitlements").?.array.items;
    try std.testing.expectEqual(3, grants.len);
    for (grants, [_]Str{ "device", "security.insecure", "network.host" }) |grant, name| try std.testing.expectEqualStrings(name, grant.string);
    try std.testing.expectError(error.UnsupportedBuildEntitlements, document(arena, project, all, .{}));
    var opts = Options{};
    try opts.parse(arena, &.{"regular"});
    _ = try document(arena, project, try Selection.explicit(services, opts), opts);
}

test "platform choice keeps explicit builds separate from native startup" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var target: Map = .empty;
    const project = try model.normalize(a, "services: {app: {build: {context: ., platforms: [linux/amd64, linux/arm64]}}}", .{ .fallback = "demo" });
    const app = project.object.get("services").?.object.get("app").?.object;
    const build = app.get("build").?.object;
    try outputSettings(a, &target, app, build, .{}, true);
    try t.expectEqual(1, target.get("platforms").?.array.items.len);
    try t.expectEqualStrings("linux/arm64", target.get("platforms").?.array.items[0].string);
    try t.expectError(error.UnsupportedPlatform, outputSettings(a, &target, app, build, .{ .default_platform = "linux/amd64" }, true));
    try t.expectError(error.PlatformMismatch, outputSettings(a, &target, app, build, .{ .default_platform = "linux/s390x" }, false));
    try outputSettings(a, &target, .empty, .empty, .{ .default_platform = "linux/amd64" }, false);
    try t.expectEqualStrings("linux/amd64", target.get("platforms").?.array.items[0].string);
    try buildOutput(a, &target, .{}, false);
    try t.expectEqualStrings("type=image,push=false", target.get("output").?.array.items[0].string);
}

test "implicit build platforms propagate through a diamond without publishing intermediate variants" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const project = (try model.normalize(a,
        \\services:
        \\  root: {image: example/root, build: {context: ., cache_to: [type=inline]}}
        \\  left: {build: {context: ., additional_contexts: [src=service:root]}}
        \\  right: {build: {context: ., additional_contexts: [src=service:root]}}
        \\  pinned: {build: {context: ., platforms: [linux/arm64]}}
        \\  app:
        \\    build:
        \\      context: .
        \\      platforms: [linux/amd64, linux/arm64]
        \\      additional_contexts: [one=service:left, two=service:right, fixed=service:pinned]
    , .{ .fallback = "demo" })).object;
    const opts = Options{ .push = true };
    const selection = try Selection.explicit(project.get("services").?.object, opts);
    const bytes = try document(a, project, selection, opts);
    const result = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
    const targets = result.object.get("target").?.object;
    try t.expectEqual(8, targets.count());
    try t.expectEqual(5, result.object.get("group").?.object.get("default").?.object.get("targets").?.array.items.len);
    const root = targets.get("input-both-svc-0-root").?.object;
    for ([_]Str{ "tags", "output", "cache-to", "attest" }) |key| try t.expect(!root.contains(key));
    try t.expectEqualStrings("type=registry", targets.get("svc-0-root").?.object.get("output").?.array.items[0].string);
    for ([_]Str{ "input-both-svc-1-left", "input-both-svc-2-right" }) |key| {
        const inputs = targets.get(key).?.object.get("contexts").?.object;
        try t.expectEqualStrings("target:input-both-svc-0-root", inputs.get("src").?.string);
    }
    const app = targets.get("svc-4-app").?.object.get("contexts").?.object;
    try t.expectEqualStrings("target:svc-3-pinned", app.get("fixed").?.string);
}
