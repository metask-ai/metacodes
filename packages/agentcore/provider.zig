const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const catalog_mod = @import("catalog.zig");
const time = @import("metacodes-base").util.time;
const ai = @import("metacodes-ai");
const admin = ai.provider.custom_admin;
const custom_provider = ai.provider.custom_provider;
const config_store = ai.provider.config_store;
const config_doc = ai.provider.config_doc;
const provider_host = ai.provider.host;
const profile_mod = ai.provider.profile;
const api_key_store = ai.provider.api_key_store;
const model_listing = ai.provider.model_listing;
const selection_mod = ai.provider.selection;
const registry_mod = ai.provider.registry;
const controls_mod = ai.provider.controls;
const model_probe = ai.api.model_probe;
const dialect_registry = ai.api.dialects.registry;
const ProviderKind = ai.api.model_adapter.ProviderKind;

pub const RefusalKind = enum {
    revision_conflict,
    lock_busy,
    write_failed,
    config_unreadable,
    unknown_provider,
    invalid_id,
    builtin_id,
    no_models,
    definition_unreadable,
    rejected,
    config_invalid,
    exists,
    not_found,
    nothing_to_replace,
    invalid_display_name,
    unknown_dialect,
    invalid_auth,
    key_env,
    unknown_protocol,
    duplicate_protocol,
    missing_address,
    invalid_base_url,
    missing_protocol,
    no_channels,
    too_many_channels,
    key_would_move,
    too_many_models,
    not_defined,
    not_configured,
    config_unavailable,
    missing_model,
    unknown_model,
    invalid_effort,
    selection_rejected,
};

comptime {
    const protocol = @import("metask_agentcore_protocol");
    const Kind = protocol.ProviderRefusalKind;
    if (protocol.MAX_PROVIDER_CHANNELS != custom_provider.MAX_CHANNELS or protocol.MAX_PROVIDER_MODELS != custom_provider.MAX_MODELS)
        @compileError("provider limits must match the SDK");
    for (std.meta.fields(RefusalKind)) |field| {
        if (!@hasField(Kind, field.name)) @compileError("kernel refusal missing from SDK: " ++ field.name);
    }
    for (std.meta.fields(Kind)) |field| {
        if (!@hasField(RefusalKind, field.name)) @compileError("SDK refusal missing from kernel: " ++ field.name);
    }
}

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;
const Slug = admin.Slug;
const Wire = admin.Wire;
const Vendor = profile_mod.Vendor;
const ConfigRevision = config_store.ConfigRevision;
const ProviderProfile = profile_mod.ProviderProfile;

const EFFORT_CONTROL = "reasoning_effort";

const NameRequest = struct {
    provider: []const u8,
};

const ChannelRequest = struct {
    protocol: []const u8,
    base_url: ?[]const u8 = null,
};

const ModelRequest = struct {
    id: []const u8,
    display_name: ?[]const u8 = null,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

const AddRequest = struct {
    id: []const u8,
    replace: bool = false,
    dry_run: bool = false,
    display_name: ?[]const u8 = null,
    subscription_plan: bool = false,
    auth: ?[]const u8 = null,
    key_env: ?[]const u8 = null,
    dialect: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    channels: []const ChannelRequest = &.{},
    models: []const ModelRequest = &.{},
    expected_revision: ?u64 = null,
};

const RemoveRequest = struct {
    provider: []const u8,
    expected_revision: ?u64 = null,
    credentials_only: bool = false,
    require_definition: bool = false,
};

const DefaultRequest = struct {
    provider: ?[]const u8,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    expected_revision: ?u64 = null,
};

const ProbeRequest = struct {
    provider: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    channels: []const ChannelRequest = &.{},
    auth: ?[]const u8 = null,
};

pub const Field = struct { key: []const u8, value: ?[]const u8 };

pub fn reject(failure: *Failure, code: u32, message: []const u8, kind: []const u8, fields: []const Field) Error {
    failure.* = .{ .status = code, .message = message };
    var out = Writer.init();
    defer out.deinit();
    writeRejection(&out, kind, fields) catch return error.Refused;
    failure.result = out.finish() catch null;
    return error.Refused;
}

fn writeRejection(out: *Writer, kind: []const u8, fields: []const Field) !void {
    try out.raw("{\"error\":");
    try out.string(kind);
    for (fields) |field| {
        try out.raw(",");
        try out.string(field.key);
        try out.raw(":");
        try out.optionalString(field.value);
    }
    try out.raw("}");
}

pub fn invalid(failure: *Failure, kind: []const u8, fields: []const Field) Error {
    return reject(failure, wire.STATUS_INVALID_ARGUMENT, kind, kind, fields);
}

fn rejectProvider(failure: *Failure, code: u32, message: []const u8, kind: RefusalKind, fields: []const Field) Error {
    return reject(failure, code, message, @tagName(kind), fields);
}

fn invalidProvider(failure: *Failure, kind: RefusalKind, fields: []const Field) Error {
    return rejectProvider(failure, wire.STATUS_INVALID_ARGUMENT, @tagName(kind), kind, fields);
}

pub fn parse(comptime T: type, arena: std.mem.Allocator, bytes: []const u8, failure: *Failure) Error!T {
    return json_depth.parseFromSliceLeaky(T, arena, if (bytes.len == 0) "{}" else bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        else => auth.refuse(failure, wire.STATUS_INVALID_ARGUMENT, "request_json is not a valid request object for this call"),
    };
}

fn revisionOf(value: ?u64) ?ConfigRevision {
    return if (value) |number| @enumFromInt(number) else null;
}

fn openStore(failure: *Failure, root: []const u8) Error!config_store.Store {
    return config_store.Store.initHome(allocator, root) catch
        auth.refuse(failure, wire.STATUS_CORE_ERROR, "the configuration cannot be opened");
}

pub fn storeFailure(failure: *Failure, err: anyerror, path: []const u8) Error {
    return switch (err) {
        error.RevisionConflict => rejectProvider(failure, wire.STATUS_CONFIG_CONFLICT, "config.json changed since expected_revision", .revision_conflict, &.{.{ .key = "path", .value = path }}),
        error.LockBusy => rejectProvider(failure, wire.STATUS_BUSY, "another writer holds config.json", .lock_busy, &.{.{ .key = "path", .value = path }}),
        error.OutOfMemory => auth.outOfMemory(failure),
        else => rejectProvider(failure, wire.STATUS_CORE_ERROR, "config.json was not written", .write_failed, &.{ .{ .key = "path", .value = path }, .{ .key = "cause", .value = @errorName(err) } }),
    };
}

fn nonEmptyEnv(arena: std.mem.Allocator, name: []const u8) bool {
    const name_z = arena.dupeZ(u8, name) catch return false;
    const value = std.c.getenv(name_z) orelse return false;
    return std.mem.span(value).len > 0;
}

fn envValue(arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
    const name_z = arena.dupeZ(u8, name) catch return null;
    const value = std.mem.span(std.c.getenv(name_z) orelse return null);
    if (value.len == 0) return null;
    return value;
}

const Loaded = struct {
    root: []const u8,
    store: config_store.Store,
    text: []u8,
    host: *provider_host.Host,
    definitions: ?custom_provider.Definitions,
    definitions_error: ?anyerror,
    document: ?config_doc.Document,

    fn init(failure: *Failure) Error!Loaded {
        const root = try auth.resolvedRoot(failure);
        var store = try openStore(failure, root);
        errdefer store.deinit();
        const text = store.readText() catch |err|
            return rejectProvider(failure, wire.STATUS_CORE_ERROR, "config.json cannot be read", .config_unreadable, &.{ .{ .key = "path", .value = store.path }, .{ .key = "cause", .value = @errorName(err) } });
        errdefer allocator.free(text);
        const host = (try catalog_mod.build(failure, root, .{ .remembered = false })).host;
        var definitions_error: ?anyerror = null;
        const definitions = custom_provider.parseLenient(allocator, text) catch |err| blk: {
            definitions_error = err;
            break :blk null;
        };
        return .{
            .root = root,
            .store = store,
            .text = text,
            .host = host,
            .definitions = definitions,
            .definitions_error = definitions_error,
            .document = store.load() catch null,
        };
    }

    fn deinit(self: *Loaded) void {
        if (self.document) |*document| document.deinit();
        if (self.definitions) |*definitions| definitions.deinit();
        self.host.destroy();
        allocator.free(self.text);
        self.store.deinit();
    }

    fn isCustom(self: *const Loaded, id: Slug) bool {
        const definitions = self.definitions orelse return false;
        for (definitions.profiles()) |profile| if (profile.id.eql(id)) return true;
        return false;
    }

    fn revision(self: *const Loaded) ?u64 {
        const document = self.document orelse return null;
        return document.config_revision.value();
    }
};

pub fn list(failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded = try Loaded.init(failure);
    defer loaded.deinit();
    var out = Writer.init();
    defer out.deinit();
    writeList(&out, arena, &loaded) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeList(out: *Writer, arena: std.mem.Allocator, loaded: *Loaded) !void {
    try auth.writeHostNotices(out, loaded.host);
    try writeConfigHead(out, loaded);
    try out.raw(",\"default\":");
    try writeDefault(out, loaded);
    try out.raw(",\"providers\":[");
    for (loaded.host.registry.profiles.items, 0..) |*profile, index| {
        if (index > 0) try out.raw(",");
        try writeProfile(out, arena, loaded, profile);
    }
    try out.raw("],\"leftovers\":[");
    const defined: []const ProviderProfile = if (loaded.definitions) |*definitions| definitions.profiles() else &.{};
    for (try admin.leftovers(arena, loaded.root, defined), 0..) |entry, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"id\":");
        try out.string(entry.id);
        try out.raw(",\"key_path\":");
        try out.optionalString(entry.key);
        try out.raw(",\"login_path\":");
        try out.optionalString(entry.login);
        try out.raw("}");
    }
    try out.raw("]}");
}

fn writeConfigHead(out: *Writer, loaded: *const Loaded) !void {
    try out.raw("\"state_root\":");
    try out.string(loaded.root);
    try out.raw(",\"config_path\":");
    try out.string(loaded.store.path);
    try out.raw(",\"config_revision\":");
    try out.optionalNumber(loaded.revision());
    try out.raw(",\"custom_providers_error\":");
    try out.optionalString(if (loaded.definitions_error) |err| @errorName(err) else null);
}

fn writeDefault(out: *Writer, loaded: *Loaded) !void {
    const document = loaded.document orelse return out.raw("null");
    const chosen = document.global_selection orelse return out.raw("null");
    try writeSelection(out, loaded.host, chosen);
}

fn writeSelection(out: *Writer, host: *provider_host.Host, chosen: selection_mod.RuntimeSelection) !void {
    var provider: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    if (selection_mod.resolve(host.kernel.catalogSnapshot(), chosen)) |resolution| {
        const offer = resolution.primary();
        provider = offer.provider_id.slice();
        model = offer.request_model_id;
    } else |_| {}
    try out.raw("{\"provider\":");
    try out.optionalString(provider);
    try out.raw(",\"model\":");
    try out.optionalString(model);
    try out.raw(",\"effort\":");
    const effort: ?[]const u8 = if (chosen.controls.get(EFFORT_CONTROL)) |value| switch (value) {
        .text => |text| text.slice(),
        else => null,
    } else null;
    try out.optionalString(effort);
    try out.raw(",\"resolved\":");
    try out.boolean(provider != null);
    try out.raw("}");
}

fn writeProfile(out: *Writer, arena: std.mem.Allocator, loaded: *const Loaded, profile: *const ProviderProfile) !void {
    try out.raw("{\"id\":");
    try out.string(profile.id.slice());
    try out.raw(",\"display_name\":");
    try out.string(profile.display_name);
    try out.raw(",\"custom\":");
    try out.boolean(loaded.isCustom(profile.id));
    try out.raw(",\"enabled\":");
    const entry = if (loaded.document) |*document| document.provider(profile.id) else null;
    try out.boolean(if (entry) |found| found.enabled else true);
    try out.raw(",\"subscription_plan\":");
    try out.boolean(profile.subscription_plan);
    try out.raw(",\"aliases\":[");
    for (profile.aliases, 0..) |alias, index| {
        if (index > 0) try out.raw(",");
        try out.string(alias);
    }
    try out.raw("],\"auth\":");
    try writeAuth(out, profile.auth);
    try out.raw(",\"credential_kinds\":[");
    for (profile.accepted_credential_kinds, 0..) |kind, index| {
        if (index > 0) try out.raw(",");
        try out.string(kind.id());
    }
    try out.raw("],\"channels\":[");
    for (profile.channels, 0..) |channel, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"id\":");
        try out.string(channel.id.slice());
        try out.raw(",\"display_name\":");
        try out.string(channel.display_name);
        try out.raw(",\"base_url\":");
        try out.string(channel.base_url);
        try out.raw(",\"routes\":[");
        for (channel.routes, 0..) |route, route_index| {
            if (route_index > 0) try out.raw(",");
            try out.raw("{\"protocol\":");
            try out.string(route.protocol.id());
            try out.raw(",\"wire\":");
            try out.optionalString(if (route.protocol.wire()) |found| @tagName(found) else null);
            try out.raw(",\"dialect\":");
            try out.optionalString(if (route.dialect) |vendor| vendor.name() else null);
            try out.raw("}");
        }
        try out.raw("]}");
    }
    try out.raw("],\"models\":[");
    for (profile.models, 0..) |model, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"id\":");
        try out.string(model.request_model_id);
        try out.raw(",\"display_name\":");
        try out.string(model.display_name);
        try out.raw(",\"dialect\":");
        try out.optionalString(if (model.dialect) |vendor| vendor.name() else null);
        try out.raw("}");
    }
    try out.raw("],\"key\":{\"env\":[");
    for (profile.env_aliases, 0..) |alias, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"name\":");
        try out.string(alias.name);
        try out.raw(",\"kind\":");
        try out.string(alias.kind.id());
        try out.raw(",\"set\":");
        try out.boolean(nonEmptyEnv(arena, alias.name));
        try out.raw("}");
    }
    try out.raw("],\"stored_path\":");
    const key_at = try admin.keyPath(arena, loaded.root, profile.id);
    try out.optionalString(if (try admin.fileExists(arena, key_at)) key_at else null);
    try out.raw("},\"login_path\":");
    const login_at = try admin.loginPath(arena, loaded.root, profile.id);
    try out.optionalString(if (try admin.fileExists(arena, login_at)) login_at else null);
    try out.raw("}");
}

fn writeAuth(out: *Writer, scheme: admin.AuthScheme) !void {
    try out.raw("{\"scheme\":");
    switch (scheme) {
        .bearer => try out.raw("\"bearer\",\"header\":null,\"prefix\":null,\"adapter\":null"),
        .api_key_header => |name| {
            try out.raw("\"header\",\"header\":");
            try out.string(name);
            try out.raw(",\"prefix\":null,\"adapter\":null");
        },
        .custom_header => |custom| {
            try out.raw("\"header\",\"header\":");
            try out.string(custom.name);
            try out.raw(",\"prefix\":");
            try out.string(custom.value_prefix);
            try out.raw(",\"adapter\":null");
        },
        .signed_adapter => |adapter| {
            try out.raw("\"signed\",\"header\":null,\"prefix\":null,\"adapter\":");
            try out.string(adapter);
        },
    }
    try out.raw("}");
}

pub fn describe(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try parse(NameRequest, arena, request_json, failure);
    var loaded = try Loaded.init(failure);
    defer loaded.deinit();
    const profile = loaded.host.registry.find(request.provider) orelse
        return invalidProvider(failure, .unknown_provider, &.{.{ .key = "provider", .value = request.provider }});
    var out = Writer.init();
    defer out.deinit();
    writeDescription(&out, arena, &loaded, profile) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeDescription(out: *Writer, arena: std.mem.Allocator, loaded: *Loaded, profile: *const ProviderProfile) !void {
    try auth.writeHostNotices(out, loaded.host);
    try writeConfigHead(out, loaded);
    try out.raw(",\"provider\":");
    try writeProfile(out, arena, loaded, profile);
    try out.raw("}");
}

const Prepared = struct {
    existing: ?[]const u8,
    channels: []const custom_provider.DraftChannel,
    models: []const custom_provider.DraftModel,
    auth: ?admin.AuthScheme,
    sent_with: admin.AuthScheme,
    probe_target: ?ProbeTarget,
    stored_key: bool,
};

const ProbeTarget = struct { channel: []const u8, base_url: []const u8, wire: Wire };

pub fn addCustom(request_json: []const u8, api_key: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try parse(AddRequest, arena, request_json, failure);
    const id = Slug.parse(request.id) catch return invalidProvider(failure, .invalid_id, &.{.{ .key = "id", .value = request.id }});
    if (admin.builtinNamed(request.id)) |builtin|
        return invalidProvider(failure, .builtin_id, &.{ .{ .key = "id", .value = request.id }, .{ .key = "builtin", .value = builtin } });
    const root = try auth.resolvedRoot(failure);
    var file = try openStore(failure, root);
    defer file.deinit();
    const text = file.readText() catch |err|
        return rejectProvider(failure, wire.STATUS_CORE_ERROR, "config.json cannot be read", .config_unreadable, &.{ .{ .key = "path", .value = file.path }, .{ .key = "cause", .value = @errorName(err) } });
    defer allocator.free(text);
    const prepared = try prepare(arena, root, &file, text, id, request, failure);

    if (request.dry_run) {
        var out = Writer.init();
        defer out.deinit();
        writeDryRun(&out, &file, request, prepared) catch return auth.outOfMemory(failure);
        return out.finish() catch auth.outOfMemory(failure);
    }
    if (prepared.existing == null and prepared.models.len == 0)
        return invalidProvider(failure, .no_models, &.{});

    const entry_json = if (prepared.existing) |current|
        custom_provider.patchEntry(allocator, current, .{
            .display_name = request.display_name,
            .subscription_plan = if (request.subscription_plan) true else null,
            .auth = prepared.auth,
            .key_env = request.key_env,
            .channels = if (prepared.channels.len > 0) prepared.channels else null,
            .dialect = if (request.dialect) |name| Vendor.parse(name) else null,
            .models = if (prepared.models.len > 0) prepared.models else null,
        }) catch |err| return switch (err) {
            error.OutOfMemory => auth.outOfMemory(failure),
            error.InvalidDocument => rejectProvider(failure, wire.STATUS_CORE_ERROR, "the definition in config.json cannot be read", .definition_unreadable, &.{.{ .key = "path", .value = file.path }}),
        }
    else
        custom_provider.renderDraft(allocator, .{
            .display_name = request.display_name,
            .subscription_plan = request.subscription_plan,
            .auth = prepared.auth,
            .key_env = request.key_env,
            .channels = prepared.channels,
            .models = prepared.models,
        }) catch return auth.outOfMemory(failure);
    defer allocator.free(entry_json);

    var check = admin.Check.init(allocator, text, .must_load);
    const written = config_store.putCustomProviderExpecting(&file, id, entry_json, check.validator(), revisionOf(request.expected_revision)) catch |err| {
        if (err == error.Rejected) return rejectedWrite(failure, file.path, check);
        return storeFailure(failure, err, file.path);
    };

    var key_error: ?anyerror = null;
    var key_stored = false;
    if (api_key.len > 0) {
        if (api_key_store.save(allocator, root, id, .api_key, api_key, null, time.nowUnix())) {
            key_stored = true;
        } else |err| key_error = err;
    }
    var out = Writer.init();
    defer out.deinit();
    writeAdded(&out, arena, root, &file, request, prepared, written.config_revision, key_stored, key_error) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn rejectedWrite(failure: *Failure, path: []const u8, check: admin.Check) Error {
    const found = check.failed orelse return rejectProvider(failure, wire.STATUS_INVALID_ARGUMENT, "the result did not check out", .rejected, &.{ .{ .key = "path", .value = path }, .{ .key = "stage", .value = null }, .{ .key = "cause", .value = null } });
    return rejectProvider(failure, wire.STATUS_INVALID_ARGUMENT, "with this change part of config.json would not load", .rejected, &.{
        .{ .key = "path", .value = path },
        .{ .key = "stage", .value = found.stage },
        .{ .key = "cause", .value = @errorName(found.err) },
    });
}

fn prepare(arena: std.mem.Allocator, root: []const u8, file: *const config_store.Store, text: []const u8, id: Slug, request: AddRequest, failure: *Failure) Error!Prepared {
    const section = admin.customSection(arena, text) catch
        return rejectProvider(failure, wire.STATUS_INVALID_STATE, "config.json is not a JSON object with a custom_providers object", .config_invalid, &.{ .{ .key = "path", .value = file.path }, .{ .key = "cause", .value = "InvalidDocument" } });
    const existing: ?[]const u8 = if (section) |object| admin.entryText(arena, object, request.id) else null;
    if (existing != null and !request.replace) return invalidProvider(failure, .exists, &.{ .{ .key = "id", .value = request.id }, .{ .key = "path", .value = file.path } });
    if (existing == null and request.replace) return invalidProvider(failure, .not_found, &.{ .{ .key = "id", .value = request.id }, .{ .key = "path", .value = file.path } });
    if (request.replace and !request.dry_run and request.display_name == null and request.auth == null and request.key_env == null and
        request.channels.len == 0 and request.dialect == null and request.models.len == 0 and !request.subscription_plan)
        return invalidProvider(failure, .nothing_to_replace, &.{});
    if (request.display_name) |name| {
        const trimmed = std.mem.trim(u8, name, " \t");
        if (trimmed.len == 0 or trimmed.len > admin.MAX_DISPLAY_NAME_LEN) return invalidProvider(failure, .invalid_display_name, &.{});
    }
    const dialect: ?Vendor = if (request.dialect) |name|
        Vendor.parse(name) orelse return invalidProvider(failure, .unknown_dialect, &.{.{ .key = "dialect", .value = name }})
    else
        null;
    const requested_auth: ?admin.AuthScheme = if (request.auth) |text_auth|
        admin.parseAuth(text_auth) orelse return invalidProvider(failure, .invalid_auth, &.{.{ .key = "auth", .value = text_auth }})
    else
        null;

    const host = admin.buildHost(allocator, file) orelse
        return auth.refuse(failure, wire.STATUS_CORE_ERROR, "the provider registry could not be built");
    defer host.destroy();
    if (request.key_env) |name| if (admin.keyEnvProblem(arena, host, name, request.id)) |problem| {
        return switch (problem) {
            .shared => |shared| invalidProvider(failure, .key_env, &.{ .{ .key = "name", .value = name }, .{ .key = "problem", .value = "shared" }, .{ .key = "provider", .value = shared.provider }, .{ .key = "suggestion", .value = shared.suggestion } }),
            else => invalidProvider(failure, .key_env, &.{ .{ .key = "name", .value = name }, .{ .key = "problem", .value = @tagName(problem) }, .{ .key = "provider", .value = null }, .{ .key = "suggestion", .value = null } }),
        };
    };

    var channels: std.ArrayList(custom_provider.DraftChannel) = .empty;
    var wires: std.ArrayList(Wire) = .empty;
    var urls: std.ArrayList([]const u8) = .empty;
    for (request.channels) |channel| {
        const channel_wire = Wire.parse(channel.protocol) orelse return invalidProvider(failure, .unknown_protocol, &.{.{ .key = "protocol", .value = channel.protocol }});
        for (wires.items) |earlier| if (earlier == channel_wire) return invalidProvider(failure, .duplicate_protocol, &.{.{ .key = "protocol", .value = channel.protocol }});
        const typed = channel.base_url orelse request.base_url orelse return invalidProvider(failure, .missing_address, &.{.{ .key = "protocol", .value = channel.protocol }});
        if (admin.baseUrlProblem(typed)) |problem| return invalidProvider(failure, .invalid_base_url, &.{ .{ .key = "base_url", .value = typed }, .{ .key = "problem", .value = @tagName(problem) } });
        const base = try dupe(arena, model_listing.channelBase(typed, channel_wire), failure);
        try append(custom_provider.DraftChannel, arena, &channels, .{ .id = admin.channelIdFor(channel_wire), .base_url = base, .wire = channel_wire, .dialect = dialect }, failure);
        try append(Wire, arena, &wires, channel_wire, failure);
        try append([]const u8, arena, &urls, base, failure);
    }
    if (request.base_url != null and request.channels.len == 0) return invalidProvider(failure, .missing_protocol, &.{});
    if (existing == null and channels.items.len == 0) return invalidProvider(failure, .no_channels, &.{});
    if (channels.items.len > custom_provider.MAX_CHANNELS) return invalidProvider(failure, .too_many_channels, &.{});

    const existing_profile = if (existing != null) host.registry.find(request.id) else null;
    const chosen_auth: ?admin.AuthScheme = requested_auth orelse if (existing == null) admin.defaultAuthFor(wires.items) else null;
    const sent_with = chosen_auth orelse if (existing_profile) |profile| (admin.copyAuth(arena, profile.auth) catch return auth.outOfMemory(failure)) else .bearer;

    const stored_key = admin.fileExists(arena, admin.keyPath(arena, root, id) catch return auth.outOfMemory(failure)) catch return auth.outOfMemory(failure);
    if (existing) |current| if (channels.items.len > 0 and stored_key) {
        if (admin.newOrigin(admin.storedOrigins(arena, current), urls.items)) |origin| {
            const key_at = admin.keyPath(arena, root, id) catch return auth.outOfMemory(failure);
            return invalidProvider(failure, .key_would_move, &.{ .{ .key = "origin", .value = origin }, .{ .key = "key_path", .value = key_at } });
        }
    };

    var models: std.ArrayList(custom_provider.DraftModel) = .empty;
    for (request.models) |model| {
        const trimmed = std.mem.trim(u8, model.id, " \t");
        if (trimmed.len == 0) continue;
        const seen = for (models.items) |earlier| {
            if (std.mem.eql(u8, earlier.request_model_id, trimmed)) break true;
        } else false;
        if (seen) continue;
        try append(custom_provider.DraftModel, arena, &models, .{
            .request_model_id = trimmed,
            .display_name = model.display_name,
            .context_window = model.context_window,
            .max_output_tokens = model.max_output_tokens,
        }, failure);
    }
    if (models.items.len > custom_provider.MAX_MODELS) return invalidProvider(failure, .too_many_models, &.{});

    return .{
        .existing = existing,
        .channels = channels.items,
        .models = models.items,
        .auth = chosen_auth,
        .sent_with = sent_with,
        .probe_target = try probeTargetFor(arena, channels.items, existing_profile, failure),
        .stored_key = stored_key,
    };
}

fn probeTargetFor(arena: std.mem.Allocator, channels: []const custom_provider.DraftChannel, existing: ?*const ProviderProfile, failure: *Failure) Error!?ProbeTarget {
    for (channels) |channel| {
        if (channel.wire == .bedrock_converse) continue;
        return .{ .channel = channel.id, .base_url = channel.base_url, .wire = channel.wire };
    }
    if (channels.len > 0) return null;
    const profile = existing orelse return null;
    for (profile.channels) |channel| {
        const channel_wire = channel.routes[0].protocol.wire() orelse continue;
        if (channel_wire == .bedrock_converse) continue;
        return .{
            .channel = try dupe(arena, channel.id.slice(), failure),
            .base_url = try dupe(arena, channel.base_url, failure),
            .wire = channel_wire,
        };
    }
    return null;
}

pub fn dupe(arena: std.mem.Allocator, bytes: []const u8, failure: *Failure) Error![]const u8 {
    return arena.dupe(u8, bytes) catch auth.outOfMemory(failure);
}

pub fn append(comptime T: type, arena: std.mem.Allocator, items: *std.ArrayList(T), value: T, failure: *Failure) Error!void {
    items.append(arena, value) catch return auth.outOfMemory(failure);
}

fn writeDryRun(out: *Writer, file: *const config_store.Store, request: AddRequest, prepared: Prepared) !void {
    try out.raw("{\"dry_run\":true,\"id\":");
    try out.string(request.id);
    try out.raw(",\"config_path\":");
    try out.string(file.path);
    try out.raw(",\"existing\":");
    try out.boolean(prepared.existing != null);
    try out.raw(",\"stored_key\":");
    try out.boolean(prepared.stored_key);
    try out.raw(",\"auth\":");
    try writeAuth(out, prepared.sent_with);
    try out.raw(",\"probe_target\":");
    if (prepared.probe_target) |target| {
        try out.raw("{\"channel\":");
        try out.string(target.channel);
        try out.raw(",\"protocol\":");
        try out.string(@tagName(target.wire));
        try out.raw(",\"base_url\":");
        try out.string(target.base_url);
        try out.raw("}");
    } else try out.raw("null");
    try writeChannels(out, prepared.channels);
    try out.raw(",\"models\":");
    try out.number(prepared.models.len);
    try out.raw(",\"max_models\":");
    try out.number(custom_provider.MAX_MODELS);
    try out.raw(",\"inferred_dialects\":[");
    const kind: ?ProviderKind = if (prepared.channels.len > 0) providerKindOf(prepared.channels[0].wire) else null;
    for (prepared.models, 0..) |model, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"model\":");
        try out.string(model.request_model_id);
        try out.raw(",\"dialect\":");
        const vendor = if (kind) |found| dialect_registry.infer(found, model.request_model_id) else null;
        try out.optionalString(if (vendor) |found| found.name() else null);
        try out.raw("}");
    }
    try out.raw("]}");
}

fn providerKindOf(channel_wire: Wire) ProviderKind {
    return switch (channel_wire) {
        .anthropic_messages => .anthropic,
        .openai_chat, .openai_responses => .openai,
        .gemini_generate_content => .gemini,
        .bedrock_converse => .bedrock,
    };
}

fn writeChannels(out: *Writer, channels: []const custom_provider.DraftChannel) !void {
    try out.raw(",\"channels\":[");
    for (channels, 0..) |channel, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"id\":");
        try out.string(channel.id);
        try out.raw(",\"protocol\":");
        try out.string(@tagName(channel.wire));
        try out.raw(",\"base_url\":");
        try out.string(channel.base_url);
        try out.raw("}");
    }
    try out.raw("]");
}

fn writeAdded(
    out: *Writer,
    arena: std.mem.Allocator,
    root: []const u8,
    file: *const config_store.Store,
    request: AddRequest,
    prepared: Prepared,
    revision: ConfigRevision,
    key_stored: bool,
    key_error: ?anyerror,
) !void {
    try out.raw("{\"dry_run\":false,\"id\":");
    try out.string(request.id);
    try out.raw(",\"replaced\":");
    try out.boolean(prepared.existing != null);
    try out.raw(",\"config_path\":");
    try out.string(file.path);
    try out.raw(",\"config_revision\":");
    try out.number(revision.value());
    try writeChannels(out, prepared.channels);
    try out.raw(",\"models\":");
    try out.number(prepared.models.len);
    try out.raw(",\"key_stored\":");
    try out.boolean(key_stored);
    try out.raw(",\"key_error\":");
    try out.optionalString(if (key_error) |err| @errorName(err) else null);
    try out.raw(",\"key_path\":");
    try out.optionalString(try admin.keyPath(arena, root, Slug.parse(request.id) catch unreachable));
    try out.raw(",\"had_stored_key\":");
    try out.boolean(prepared.stored_key);
    try out.raw("}");
}

pub fn removeCustom(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try parse(RemoveRequest, arena, request_json, failure);
    const id = Slug.parse(request.provider) catch return invalidProvider(failure, .invalid_id, &.{.{ .key = "id", .value = request.provider }});
    if (admin.builtinNamed(request.provider)) |builtin|
        return invalidProvider(failure, .builtin_id, &.{ .{ .key = "id", .value = request.provider }, .{ .key = "builtin", .value = builtin } });
    const root = try auth.resolvedRoot(failure);
    var file = try openStore(failure, root);
    defer file.deinit();
    if (request.require_definition and !definedInFile(arena, &file, request.provider))
        return invalidProvider(failure, .not_defined, &.{.{ .key = "id", .value = request.provider }});
    const removed = if (request.credentials_only)
        try forgetCredentialsOnly(arena, root, id, request.provider, failure)
    else
        admin.removeProvider(allocator, root, id, revisionOf(request.expected_revision)) catch |err| return switch (err) {
            error.NotConfigured => invalidProvider(failure, .not_configured, &.{.{ .key = "id", .value = request.provider }}),
            error.Rejected => rejectProvider(failure, wire.STATUS_INVALID_ARGUMENT, "without it part of config.json would not load", .rejected, &.{ .{ .key = "path", .value = file.path }, .{ .key = "stage", .value = null }, .{ .key = "cause", .value = null } }),
            error.ConfigUnavailable => rejectProvider(failure, wire.STATUS_CORE_ERROR, "config.json cannot be read or written", .config_unavailable, &.{.{ .key = "path", .value = file.path }}),
            else => storeFailure(failure, err, file.path),
        };
    var out = Writer.init();
    defer out.deinit();
    writeRemoval(&out, arena, root, file.path, id, removed) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn definedInFile(arena: std.mem.Allocator, file: *const config_store.Store, id: []const u8) bool {
    const text = file.readText() catch return false;
    defer allocator.free(text);
    const section = (admin.customSection(arena, text) catch return false) orelse return false;
    return section.get(id) != null;
}

fn forgetCredentialsOnly(arena: std.mem.Allocator, root: []const u8, id: Slug, name: []const u8, failure: *Failure) Error!admin.Removal {
    const stored_key = admin.fileExists(arena, admin.keyPath(arena, root, id) catch return auth.outOfMemory(failure)) catch return auth.outOfMemory(failure);
    const stored_login = admin.fileExists(arena, admin.loginPath(arena, root, id) catch return auth.outOfMemory(failure)) catch return auth.outOfMemory(failure);
    if (!stored_key and !stored_login) return invalidProvider(failure, .not_configured, &.{.{ .key = "id", .value = name }});
    const forgotten = admin.forgetCredentials(allocator, root, id, stored_key);
    return .{ .key = forgotten.key, .key_left = forgotten.key_left, .login = forgotten.login, .login_left = forgotten.login_left };
}

fn writeRemoval(out: *Writer, arena: std.mem.Allocator, root: []const u8, path: []const u8, id: Slug, removed: admin.Removal) !void {
    try out.raw("{\"provider\":");
    try out.string(id.slice());
    try out.raw(",\"config_path\":");
    try out.string(path);
    try out.raw(",\"config_revision\":");
    try out.optionalNumber(if (removed.revision) |revision| revision.value() else null);
    try out.raw(",\"definition\":");
    try out.boolean(removed.definition);
    try out.raw(",\"settings\":");
    try out.boolean(removed.settings);
    try out.raw(",\"default_forgotten\":");
    try out.boolean(removed.default_forgotten);
    try out.raw(",\"key\":{\"path\":");
    try out.optionalString(try admin.keyPath(arena, root, id));
    try out.raw(",\"removed\":");
    try out.boolean(removed.key);
    try out.raw(",\"left\":");
    try out.boolean(removed.key_left);
    try out.raw("},\"login\":{\"path\":");
    try out.optionalString(try admin.loginPath(arena, root, id));
    try out.raw(",\"removed\":");
    try out.boolean(removed.login);
    try out.raw(",\"left\":");
    try out.boolean(removed.login_left);
    try out.raw("}}");
}

pub fn setDefault(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try parse(DefaultRequest, arena, request_json, failure);
    const root = try auth.resolvedRoot(failure);
    var file = try openStore(failure, root);
    defer file.deinit();
    const expected = revisionOf(request.expected_revision);
    const provider_name = request.provider orelse {
        const outcome = config_store.clearGlobalSelectionExpecting(&file, expected) catch |err| return storeFailure(failure, err, file.path);
        var out = Writer.init();
        defer out.deinit();
        writeCleared(&out, file.path, outcome) catch return auth.outOfMemory(failure);
        return out.finish() catch auth.outOfMemory(failure);
    };
    const model = request.model orelse return invalidProvider(failure, .missing_model, &.{});
    const host = (try catalog_mod.build(failure, root, .{ .remembered = false })).host;
    defer host.destroy();
    const profile = host.registry.find(provider_name) orelse
        return invalidProvider(failure, .unknown_provider, &.{.{ .key = "provider", .value = provider_name }});
    const offer = findOffer(host, profile.id, model) orelse
        return invalidProvider(failure, .unknown_model, &.{ .{ .key = "provider", .value = profile.id.slice() }, .{ .key = "model", .value = model } });
    var candidate = selection_mod.RuntimeSelection.pinned(offer.offer_id, offer.offer_revision, .global);
    if (request.effort) |effort| {
        const value = controls_mod.Value.fromText(effort) catch return invalidProvider(failure, .invalid_effort, &.{.{ .key = "effort", .value = effort }});
        candidate.controls.set(EFFORT_CONTROL, value) catch return invalidProvider(failure, .invalid_effort, &.{.{ .key = "effort", .value = effort }});
    }
    const accepted = switch (host.kernel.selectionCommit(.{}, candidate, .global)) {
        .committed => |committed| committed.selection,
        .rejected => |outcome| return invalidProvider(failure, .selection_rejected, &.{ .{ .key = "provider", .value = profile.id.slice() }, .{ .key = "model", .value = model }, .{ .key = "reason", .value = @tagName(outcome) } }),
        .conflict => return rejectProvider(failure, wire.STATUS_CONFIG_CONFLICT, "the provider catalog changed", .revision_conflict, &.{.{ .key = "path", .value = file.path }}),
    };
    const written = config_store.setGlobalSelection(&file, accepted, expected, null) catch |err| return storeFailure(failure, err, file.path);
    var out = Writer.init();
    defer out.deinit();
    writeChosen(&out, file.path, host, accepted, written.config_revision) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn findOffer(host: *provider_host.Host, id: Slug, model: []const u8) ?*const ai.provider.offer.ModelOffer {
    for (host.kernel.catalogSnapshot().items()) |*offer| {
        if (!offer.provider_id.eql(id)) continue;
        if (registry_mod.matchesSelector(offer.*, model)) return offer;
    }
    return null;
}

fn writeCleared(out: *Writer, path: []const u8, outcome: config_store.Clearing) !void {
    try out.raw("{\"config_path\":");
    try out.string(path);
    try out.raw(",\"config_revision\":");
    try out.number(outcome.result.config_revision.value());
    try out.raw(",\"cleared\":");
    try out.boolean(outcome.cleared);
    try out.raw(",\"default\":null}");
}

fn writeChosen(out: *Writer, path: []const u8, host: *provider_host.Host, chosen: selection_mod.RuntimeSelection, revision: ConfigRevision) !void {
    try out.raw("{\"config_path\":");
    try out.string(path);
    try out.raw(",\"config_revision\":");
    try out.number(revision.value());
    try out.raw(",\"cleared\":false,\"default\":");
    try writeSelection(out, host, chosen);
    try out.raw("}");
}

const Target = struct { label: []const u8, base_url: []const u8, wire: Wire };

const Key = struct { secret: []const u8, from: []const u8 };

pub fn probe(request_json: []const u8, api_key: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try parse(ProbeRequest, arena, request_json, failure);
    const root = try auth.resolvedRoot(failure);
    const requested_auth: ?admin.AuthScheme = if (request.auth) |text_auth|
        admin.parseAuth(text_auth) orelse return invalidProvider(failure, .invalid_auth, &.{.{ .key = "auth", .value = text_auth }})
    else
        null;

    var targets: std.ArrayList(Target) = .empty;
    var wires: std.ArrayList(Wire) = .empty;
    var urls: std.ArrayList([]const u8) = .empty;
    for (request.channels) |channel| {
        const channel_wire = Wire.parse(channel.protocol) orelse return invalidProvider(failure, .unknown_protocol, &.{.{ .key = "protocol", .value = channel.protocol }});
        const typed = channel.base_url orelse request.base_url orelse return invalidProvider(failure, .missing_address, &.{.{ .key = "protocol", .value = channel.protocol }});
        if (admin.baseUrlProblem(typed)) |problem| return invalidProvider(failure, .invalid_base_url, &.{ .{ .key = "base_url", .value = typed }, .{ .key = "problem", .value = @tagName(problem) } });
        try append(Target, arena, &targets, .{ .label = @tagName(channel_wire), .base_url = typed, .wire = channel_wire }, failure);
        try append(Wire, arena, &wires, channel_wire, failure);
        try append([]const u8, arena, &urls, try dupe(arena, model_listing.channelBase(typed, channel_wire), failure), failure);
    }
    if (request.base_url != null and request.channels.len == 0) return invalidProvider(failure, .missing_protocol, &.{});

    var key: ?Key = if (api_key.len > 0) .{ .secret = api_key, .from = "given" } else null;
    var sent_with: admin.AuthScheme = requested_auth orelse admin.defaultAuthFor(wires.items) orelse .bearer;
    if (request.provider) |name| {
        if (admin.builtinNamed(name)) |builtin|
            return invalidProvider(failure, .builtin_id, &.{ .{ .key = "id", .value = name }, .{ .key = "builtin", .value = builtin } });
        const host = try auth.createHost(failure, root);
        defer host.destroy();
        const profile = host.registry.find(name) orelse
            return invalidProvider(failure, .unknown_provider, &.{.{ .key = "provider", .value = name }});
        if (requested_auth == null) sent_with = admin.copyAuth(arena, profile.auth) catch return auth.outOfMemory(failure);
        if (key == null) key = try resolveKey(arena, root, profile, failure);
        if (targets.items.len == 0) {
            for (profile.channels) |channel| {
                const channel_wire = channel.routes[0].protocol.wire() orelse continue;
                try append(Target, arena, &targets, .{
                    .label = std.fmt.allocPrint(arena, "{s}/{s}", .{ profile.id.slice(), channel.id.slice() }) catch return auth.outOfMemory(failure),
                    .base_url = try dupe(arena, channel.base_url, failure),
                    .wire = channel_wire,
                }, failure);
            }
        } else if (key != null and api_key.len == 0) {
            var known: std.ArrayList([]const u8) = .empty;
            for (profile.channels) |channel| try append([]const u8, arena, &known, admin.originOf(channel.base_url), failure);
            if (admin.newOrigin(known.items, urls.items)) |origin|
                return invalidProvider(failure, .key_would_move, &.{ .{ .key = "origin", .value = origin }, .{ .key = "key_path", .value = null } });
        }
    } else if (targets.items.len == 0) return invalidProvider(failure, .no_channels, &.{});

    var out = Writer.init();
    defer out.deinit();
    writeProbe(&out, arena, targets.items, key, sent_with) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn resolveKey(arena: std.mem.Allocator, root: []const u8, profile: *const ProviderProfile, failure: *Failure) Error!?Key {
    for (profile.env_aliases) |alias| {
        if (alias.kind != .api_key) continue;
        if (envValue(arena, alias.name)) |value| return .{
            .secret = value,
            .from = std.fmt.allocPrint(arena, "env:{s}", .{alias.name}) catch return auth.outOfMemory(failure),
        };
    }
    var stored = (api_key_store.load(allocator, root, profile.id) catch return null) orelse return null;
    defer stored.deinit();
    return .{ .secret = try dupe(arena, stored.secret, failure), .from = "stored" };
}

fn writeProbe(out: *Writer, arena: std.mem.Allocator, targets: []const Target, key: ?Key, sent_with: admin.AuthScheme) !void {
    try out.raw("{\"auth\":");
    try writeAuth(out, sent_with);
    try out.raw(",\"key_from\":");
    try out.optionalString(if (key) |found| found.from else null);
    try out.raw(",\"results\":[");
    var asked: std.ArrayList([]const u8) = .empty;
    var first = true;
    for (targets) |target| {
        const url = try model_listing.listingUrl(arena, target.base_url, target.wire);
        if (url) |listing_url| {
            const repeat = for (asked.items) |earlier| {
                if (std.mem.eql(u8, earlier, listing_url)) break true;
            } else false;
            if (repeat) continue;
            try asked.append(arena, listing_url);
        }
        if (!first) try out.raw(",");
        first = false;
        const result = try model_probe.probe(arena, auth.processIo(), .{
            .base_url = target.base_url,
            .wire = target.wire,
            .secret = if (key) |found| found.secret else null,
            .auth = sent_with,
        });
        try writeProbeResult(out, target, result);
    }
    try out.raw("]}");
}

fn writeProbeResult(out: *Writer, target: Target, result: model_probe.Probe) !void {
    try out.raw("{\"label\":");
    try out.string(target.label);
    try out.raw(",\"protocol\":");
    try out.string(@tagName(target.wire));
    try out.raw(",\"base_url\":");
    try out.string(target.base_url);
    try out.raw(",\"url\":");
    try out.optionalString(result.url);
    try out.raw(",\"outcome\":");
    try out.string(@tagName(result.outcome));
    try out.raw(",\"status\":");
    try out.optionalNumber(switch (result.outcome) {
        .refused, .status => |code| @as(?u16, code),
        else => null,
    });
    try out.raw(",\"cause\":");
    try out.optionalString(switch (result.outcome) {
        .unreadable => |err| @errorName(err),
        .failed => |err| @errorName(err),
        else => null,
    });
    try out.raw(",\"models\":[");
    var dropped: usize = 0;
    switch (result.outcome) {
        .listed => |listing| {
            dropped = listing.dropped;
            for (listing.models, 0..) |entry, index| {
                if (index > 0) try out.raw(",");
                try out.raw("{\"id\":");
                try out.string(entry.id);
                try out.raw(",\"name\":");
                try out.optionalString(entry.name);
                try out.raw(",\"context_window\":");
                try out.optionalNumber(entry.context_window);
                try out.raw(",\"max_output_tokens\":");
                try out.optionalNumber(entry.max_output_tokens);
                try out.raw("}");
            }
        },
        else => {},
    }
    try out.raw("],\"dropped\":");
    try out.number(dropped);
    try out.raw("}");
}

test "a Host request nested 300 levels deep is an invalid argument, not a crash" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try json_depth.nested(arena, "{\"entry\":", 300, "}");
    var failure: Failure = .{ .status = 0, .message = "" };
    try std.testing.expectError(error.Refused, parse(struct { entry: ?std.json.Value = null }, arena, deep, &failure));
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, failure.status);
    failure = .{ .status = 0, .message = "" };
    try std.testing.expectError(error.Refused, auth.parseRequest(struct { entry: ?std.json.Value = null }, arena, deep, &failure));
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, failure.status);
    const fits = try json_depth.nested(arena, "{\"entry\":", json_depth.max_depth - 1, "}");
    const parsed = try parse(struct { entry: ?std.json.Value = null }, arena, fits, &failure);
    try std.testing.expect(parsed.entry.? == .array);
}

test "provider list sees a runtime wide-char OPENAI_API_KEY" {
    const platform_paths = @import("platform").paths;
    const state_root = @import("metacodes-base").util.state_root;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];

    const saved_home = try platform_paths.envUtf8(a, state_root.env_variable);
    defer {
        defer if (saved_home) |v| a.free(v);
        platform_paths.setEnvUtf8(state_root.env_variable, saved_home) catch {};
        if (saved_home == null) platform_paths.unsetEnv(state_root.env_variable);
    }
    const saved_key = try platform_paths.envUtf8(a, "OPENAI_API_KEY");
    defer {
        defer if (saved_key) |v| {
            std.crypto.secureZero(u8, v[0..v.len]);
            a.free(v);
        };
        platform_paths.setEnvUtf8("OPENAI_API_KEY", saved_key) catch {};
        if (saved_key == null) platform_paths.unsetEnv("OPENAI_API_KEY");
    }

    state_root.resetForTest();
    defer state_root.resetForTest();
    try platform_paths.setEnvUtf8(state_root.env_variable, root);
    platform_paths.unsetEnv("OPENAI_API_KEY");
    try platform_paths.setEnvUtf8("OPENAI_API_KEY", "sk-test-runtime-openai-key");

    var failure: Failure = .{ .status = 0, .message = "" };
    const json_bytes = try list(&failure);
    defer allocator.free(json_bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.TestUnexpectedResult;
    const providers_val = parsed.value.object.get("providers") orelse return error.TestUnexpectedResult;
    if (providers_val != .array) return error.TestUnexpectedResult;

    var saw_openai_key_set = false;
    for (providers_val.array.items) |provider_item| {
        if (provider_item != .object) continue;
        const id_val = provider_item.object.get("id") orelse continue;
        if (id_val != .string or !std.mem.eql(u8, id_val.string, "openai")) continue;
        const key_val = provider_item.object.get("key") orelse return error.TestUnexpectedResult;
        if (key_val != .object) return error.TestUnexpectedResult;
        const env_val = key_val.object.get("env") orelse return error.TestUnexpectedResult;
        if (env_val != .array) return error.TestUnexpectedResult;
        for (env_val.array.items) |env_item| {
            if (env_item != .object) continue;
            const name_val = env_item.object.get("name") orelse continue;
            if (name_val != .string or !std.mem.eql(u8, name_val.string, "OPENAI_API_KEY")) continue;
            const set_val = env_item.object.get("set") orelse return error.TestUnexpectedResult;
            if (set_val != .bool) return error.TestUnexpectedResult;
            saw_openai_key_set = set_val.bool;
        }
    }
    try std.testing.expect(saw_openai_key_set);
}

test "provider envValue returns exact UTF-8 bytes for a runtime non-ASCII value" {
    const platform_paths = @import("platform").paths;
    const a = std.testing.allocator;
    const name = "METACODES_TEST_PROVIDER_UTF8_ENV";
    const expected = "键值-中文-测试";

    const saved = try platform_paths.envUtf8(a, name);
    defer {
        defer if (saved) |v| a.free(v);
        platform_paths.setEnvUtf8(name, saved) catch {};
        if (saved == null) platform_paths.unsetEnv(name);
    }

    platform_paths.unsetEnv(name);
    try platform_paths.setEnvUtf8(name, expected);

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const got = envValue(arena_state.allocator(), name) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.eql(u8, got, expected));
}
