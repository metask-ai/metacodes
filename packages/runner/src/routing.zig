const std = @import("std");

const types = @import("metacodes-internal").types;
const platform_term = @import("metacodes-internal").platform.terminal;

pub const configuration = @import("configuration.zig");

const buildProviderHost = configuration.buildProviderHost;

const hostRoot = configuration.hostRoot;

const providerSignInStored = configuration.providerSignInStored;

const route_state_mod = @import("app/route_state.zig");

const state_env_mod = @import("app/state_env.zig");

const startup_view = @import("metacodes-base").app.startup_view;

const presets_mod = @import("app/presets.zig");

pub const StoredDefault = startup_view.StoredDefault;

const model_name = @import("metacodes-internal").api.model_name;

const auth = @import("metacodes-internal").core.auth;

const openrouter_catalog = @import("metacodes-internal").api.openrouter_catalog;

const metask_oauth_mod = @import("metacodes-internal").api.metask_oauth;

const oauth_exchange_mod = @import("metacodes-internal").api.oauth_exchange;

const provider_oauth_mod = @import("metacodes-internal").provider.oauth;

const provider_ids_mod = @import("metacodes-internal").provider.ids;

const provider_registry = @import("metacodes-internal").provider.registry;

const provider_selection = @import("metacodes-internal").provider.selection;

const provider_controls = @import("metacodes-internal").provider.controls;

const model_family = @import("metacodes-internal").provider.model_family;

const provider_config_doc = @import("metacodes-internal").provider.config_doc;

const provider_config_store = @import("metacodes-internal").provider.config_store;

const provider_startup = @import("metacodes-internal").provider.startup;

const provider_profile_mod = @import("metacodes-internal").provider.profile;

const provider_factory = @import("metacodes-internal").api.provider_factory;

const provider_host = @import("metacodes-internal").provider.host;

const api_catalog_fetch = @import("metacodes-internal").api.catalog_fetch;

const util_time = @import("metacodes-internal").util.time;

const models_cache = @import("metacodes-internal").api.models_cache;

const metask_listing = @import("metacodes-internal").api.metask_listing;

/// 据 model 名前缀推断 provider 协议(纯函数,无 env)。gpt*/o1*/o3* → openai,gemini* → gemini,
/// 其余 anthropic。env METACODES_PROVIDER 在 main 里显式覆盖此推断。
/// Resolve `--provider/--channel/--offer` into a concrete route and apply it.
///
/// The registry owns endpoint construction, protocol choice, wire model id, and
/// the auth scheme, so nothing downstream has to re-derive them. A provider,
/// channel, offer, or `--base-url` the profile rejects exits before any request
/// is built rather than silently degrading to another endpoint.
pub fn applyProviderRoute(
    config: *types.Config,
    allocator: std.mem.Allocator,
    profile_name: ?[]const u8,
) void {
    switch (applyStartRoute(config, allocator, profile_name, .from_config)) {
        .bound => {},
        .model_unchosen => |provider| failStartupRoute(allocator, .{ .model_unchosen = provider }),
    }
}

pub const StartRoute = union(enum) {
    bound,
    model_unchosen: provider_ids_mod.Slug,
};

pub const StartListing = struct {
    gateway: []const u8,
    body: []const u8,
    wires: provider_host.Host.MetaskWires,
};

pub const StartKey = enum {
    from_config,
    runtime_descriptor,

    pub fn at(decision: startup_view.Decision) StartKey {
        return if (decision == .named and @import("metacodes-internal").platform.paths.envIsPresent(auth.RUNTIME_API_KEY_FD_ENV)) .runtime_descriptor else .from_config;
    }
};

pub fn applyStartRoute(
    config: *types.Config,
    allocator: std.mem.Allocator,
    profile_name: ?[]const u8,
    start_key: StartKey,
) StartRoute {
    return applyListedStartRoute(config, allocator, profile_name, start_key, null);
}

pub fn applyListedStartRoute(
    config: *types.Config,
    allocator: std.mem.Allocator,
    profile_name: ?[]const u8,
    start_key: StartKey,
    listing: ?StartListing,
) StartRoute {
    return applyListedStartRouteMode(config, allocator, profile_name, start_key, listing, false, false);
}

pub fn applyListedStartRouteStrict(
    config: *types.Config,
    allocator: std.mem.Allocator,
    profile_name: ?[]const u8,
    start_key: StartKey,
    listing: ?StartListing,
    model_from_env: bool,
) StartRoute {
    return applyListedStartRouteMode(config, allocator, profile_name, start_key, listing, true, model_from_env);
}

fn applyListedStartRouteMode(
    config: *types.Config,
    allocator: std.mem.Allocator,
    profile_name: ?[]const u8,
    start_key: StartKey,
    listing: ?StartListing,
    require_listed_model: bool,
    model_from_env: bool,
) StartRoute {
    const startup = @import("metacodes-internal").provider.startup;
    const host = buildProviderHost(allocator) orelse {
        std.debug.print("error: provider registry initialization failed\n", .{});
        platform_term.exitProcess(2);
    };
    defer host.destroy();
    if (listing) |listed| host.ingestMetask(listed.gateway, listed.body, listed.wires) catch |err| {
        @import("metacodes-internal").util.log.warn("catalog", "Metask's model list was not taken at start: {s}", .{@errorName(err)});
    };
    const registry = &host.registry;

    const key_region = switch (start_key) {
        .runtime_descriptor => null,
        .from_config => if (profile_name) |name|
            (if (registry.find(name)) |profile| configuration.storedKeyRegion(allocator, config.*, profile) else null)
        else
            null,
    };
    const outcome = startup.resolve(allocator, registry, .{
        .provider = profile_name,
        .channel = config.provider_channel,
        .offer_id = config.provider_offer,
        .model = if (config.model_explicit) config.model else null,
        .base_url = config.base_url,
        .key_region = key_region,
        .require_listed_model = require_listed_model,
        .model_from_env = model_from_env,
    }) catch {
        std.debug.print("error: out of memory while resolving the provider route\n", .{});
        platform_term.exitProcess(2);
    };
    switch (outcome) {
        .failure => |failure| if (failure == .model_unchosen) return .{ .model_unchosen = failure.model_unchosen },
        .route => {},
    }
    applyStartupOutcome(config, allocator, outcome);
    return .bound;
}

pub fn failNoModelChosen() noreturn {
    std.debug.print("error: This headless run has no chosen model for the Metask sign-in: start with --model <id>, or open metacodes once in a terminal to choose a default model.\n", .{});
    platform_term.exitProcess(2);
}

pub fn failStartupRoute(allocator: std.mem.Allocator, failure: provider_startup.Failure) noreturn {
    const text = failure.message(allocator) catch "provider route resolution failed";
    std.debug.print("error: {s}\n", .{text});
    platform_term.exitProcess(2);
}

pub const ModelSource = enum {
    unset,
    explicit,
    preset,
    stored_default,
    stored_login,
    listed_default,

    pub fn isExplicit(self: ModelSource) bool {
        return self == .explicit or self == .preset;
    }

    pub fn isStored(self: ModelSource) bool {
        return self == .stored_default or self == .stored_login;
    }
};

pub const MetaskSearch = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    session: *?provider_oauth_mod.Session,
    allow_retired_fallback: bool = true,
    model_override: bool = false,
};

pub fn sessionGatewayMatches(session: ?*const provider_oauth_mod.Session, listed_gateway: []const u8) bool {
    const loaded = session orelse return false;
    const tokens = loaded.tokens orelse return false;
    const stored = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse return false;
    const expected = std.mem.trimEnd(u8, stored, "/");
    const actual = std.mem.trimEnd(u8, listed_gateway, "/");
    return expected.len > 0 and std.mem.eql(u8, expected, actual);
}

pub fn requestGatewayMatches(base_url: []const u8, listed_gateway: []const u8) bool {
    var buf: [1024]u8 = undefined;
    const origin = metask_listing.requestGateway(&buf, base_url) orelse return false;
    const expected = std.mem.trimEnd(u8, origin, "/");
    const actual = std.mem.trimEnd(u8, listed_gateway, "/");
    return expected.len > 0 and std.mem.eql(u8, expected, actual);
}

pub const MetaskList = struct {
    gateway: []const u8,
    body: []const u8,
    live: bool = false,
    complete: bool = false,
    previous_kept: ?[]const u8 = null,
};

pub const ModelWarnDedupe = struct {
    warned: std.ArrayList([]const u8) = .empty,

    pub fn first(self: *ModelWarnDedupe, allocator: std.mem.Allocator, model: []const u8) bool {
        for (self.warned.items) |existing| {
            if (std.mem.eql(u8, existing, model)) return false;
        }
        self.warned.append(allocator, model) catch {};
        return true;
    }
};

pub const RetiredReplacement = struct {
    old_model: []const u8,
    new_model: []const u8,
    effort: ?types.ReasoningEffort,
    list: MetaskList,
};

pub const RetiredUnreplaced = struct {
    old_model: []const u8,
    effort: ?types.ReasoningEffort,
    list: MetaskList,
};

pub const MetaskModelStatus = union(enum) {
    listed,
    replaced: struct {
        model: []const u8,
        effort: ?types.ReasoningEffort,
    },
    retired_no_replacement,
};

pub const PinMissing = struct {
    why: []const u8,
    sign_in_again: ?startup_view.SignIn = null,
};

pub const PinLookup = union(enum) {
    found: ?MetaskList,
    retired_replaced: RetiredReplacement,
    retired_unreplaced: RetiredUnreplaced,
    retired_overridden: MetaskList,
    missing: PinMissing,
};

pub const StoredLookup = struct {
    pin: []const u8,
    config_path: []const u8,
    lookup: PinLookup,
};

pub fn selectionReasoningEffort(selection: provider_selection.RuntimeSelection) ?types.ReasoningEffort {
    const val = selection.controls.get("reasoning_effort") orelse return null;
    return switch (val) {
        .text => |t| types.ReasoningEffort.parse(t.slice()),
        else => null,
    };
}

pub const DecodedMetaskSelection = struct {
    model: []const u8,
    effort: ?types.ReasoningEffort,
    protocol: []const u8 = "anthropic_messages",
};

pub fn decodeStoredMetaskSelection(
    allocator: std.mem.Allocator,
    gateway: []const u8,
    previous_kept: ?[]const u8,
    selection: provider_selection.RuntimeSelection,
) ?DecodedMetaskSelection {
    const old_host = buildProviderHost(allocator) orelse return null;
    defer old_host.destroy();
    if (previous_kept) |kept_body| {
        old_host.ingestMetask(gateway, kept_body, .messages_and_chat) catch {};
    }
    const outcome = provider_startup.resolveSelection(allocator, &old_host.registry, selection) catch return null;
    switch (outcome) {
        .route => |resolved| {
            var owned = resolved;
            defer owned.deinit();
            if (!owned.provider_id.eqlText("metask")) return null;
            const model = allocator.dupe(u8, owned.request_model_id) catch return null;
            const protocol = allocator.dupe(u8, owned.protocol_id) catch return null;
            return .{ .model = model, .effort = selectionReasoningEffort(selection), .protocol = protocol };
        },
        .failure => return null,
    }
}

pub fn evaluateMetaskModelOnProfile(
    allocator: std.mem.Allocator,
    profile: provider_profile_mod.ProviderProfile,
    model_id: []const u8,
    stored_effort: ?types.ReasoningEffort,
) MetaskModelStatus {
    var candidates: std.ArrayList(model_family.Candidate) = .empty;
    defer candidates.deinit(allocator);
    for (profile.channels) |channel| {
        for (channel.models) |entry| {
            candidates.append(allocator, .{ .id = entry.request_model_id, .supports_chat = true }) catch return .listed;
        }
    }
    if (candidates.items.len == 0) return .listed;
    if (model_family.isListed(model_id, candidates.items)) return .listed;
    const matched_id = model_family.matchSameFamily(model_id, candidates.items) orelse return .retired_no_replacement;
    var allowed_values: []const []const u8 = &.{};
    var default_str: ?[]const u8 = null;
    outer: for (profile.channels) |channel| {
        for (channel.models) |entry| {
            if (!std.mem.eql(u8, entry.request_model_id, matched_id)) continue;
            if (provider_controls.findSpec(entry.controls, "reasoning_effort")) |spec| {
                allowed_values = spec.allowed_values;
                if (spec.default_value) |dv| {
                    default_str = switch (dv) {
                        .text => |t| t.slice(),
                        else => null,
                    };
                }
            }
            break :outer;
        }
    }
    const prev_effort: ?[]const u8 = if (stored_effort) |e| e.name() else null;
    const resolved_str = model_family.resolveEffort(prev_effort, allowed_values, default_str);
    const resolved_effort = if (resolved_str) |s| types.ReasoningEffort.parse(s) else null;
    const owned_model = allocator.dupe(u8, matched_id) catch return .retired_no_replacement;
    return .{ .replaced = .{ .model = owned_model, .effort = resolved_effort } };
}

pub fn evaluateMetaskModel(
    allocator: std.mem.Allocator,
    gateway: []const u8,
    body: []const u8,
    wires: provider_host.Host.MetaskWires,
    model_id: []const u8,
    stored_effort: ?types.ReasoningEffort,
) MetaskModelStatus {
    const host = provider_host.Host.create(allocator) catch return .listed;
    defer host.destroy();
    host.ingestMetask(gateway, body, wires) catch return .listed;
    const profile = host.metaskProfile() orelse return .listed;
    return evaluateMetaskModelOnProfile(allocator, profile, model_id, stored_effort);
}

pub fn applyStoredDefault(config: *types.Config, allocator: std.mem.Allocator, metask: ?MetaskSearch, command_name: configuration.CommandName) bool {
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const stored = lookUpStoredDefault(scratch, config.*, metask, command_name) orelse return applyStoredSelection(config, allocator, null);
    return switch (stored.lookup) {
        .found => |list| applyStoredSelection(config, allocator, list),
        .retired_overridden => |list| switch (applyStoredSelectionWithModel(config, allocator, list, .from_config, config.base_url, false, false)) {
            .none => false,
            else => true,
        },
        .retired_replaced, .retired_unreplaced => failUnavailableDefault(scratch, .{ .pin = stored.pin, .why = "Metask's model list does not have it" }, stored.config_path, metask != null, null, command_name),
        .missing => |missing| failUnavailableDefault(scratch, .{ .pin = stored.pin, .why = missing.why, .sign_in_again = missing.sign_in_again }, stored.config_path, metask != null, null, command_name),
    };
}

pub fn lookUpStoredDefault(allocator: std.mem.Allocator, config: types.Config, metask: ?MetaskSearch, command_name: configuration.CommandName) ?StoredLookup {
    var store = provider_config_store.Store.initHome(allocator, config.state_root) catch return null;
    defer store.deinit();
    var document = store.load() catch return null;
    defer document.deinit();
    const selection = document.global_selection orelse return null;
    return .{
        .pin = storedPin(allocator, selection.target) catch "it",
        .config_path = allocator.dupe(u8, store.path) catch "config.json",
        .lookup = lookUpPin(allocator, config, selection, metask, command_name),
    };
}

const PinOutlook = startup_view.PinOutlook;

pub fn storedPinOutlook(arena: std.mem.Allocator, config: types.Config, metask_session: bool, command_name: configuration.CommandName) PinOutlook {
    var store = provider_config_store.Store.initHome(arena, config.state_root) catch return .unavailable;
    defer store.deinit();
    var document = store.load() catch return .unavailable;
    defer document.deinit();
    const selection = document.global_selection orelse return .unavailable;
    const host = buildProviderHost(arena) orelse return .unavailable;
    defer host.destroy();
    if (metask_session) if (keptMetaskList(arena, config.state_root)) |list| {
        host.ingestMetask(list.gateway, list.body, .messages_and_chat) catch {};
        if (routeLabel(arena, host, selection)) |label| return .{ .kept = label };
    };
    const openrouter = !@import("metacodes-internal").platform.paths.envIsPresent("METACODES_NO_PROBE") and
        openrouter_catalog.keptAge(arena, config.state_root) == .none and openRouterKeyPresent(arena, config, command_name);
    if (!metask_session and !openrouter) return .unavailable;
    return .{ .looks_up = .{ .metask = metask_session, .openrouter = openrouter } };
}

pub fn keptMetaskList(arena: std.mem.Allocator, state_root: []const u8) ?MetaskList {
    var session = provider_oauth_mod.Session.initHome(arena, state_root, provider_ids_mod.Slug.lit("metask")) catch return null;
    defer session.deinit();
    if (!(session.load() catch false)) return null;
    const tokens = session.tokens orelse return null;
    const stored_gateway = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse return null;
    const gateway = arena.dupe(u8, stored_gateway) catch return null;
    return .{ .gateway = gateway, .body = metask_listing.kept(arena, state_root, .{ .session = .{ .gateway = gateway, .bearer = "" } }) orelse return null };
}

pub fn routeLabel(arena: std.mem.Allocator, host: *provider_host.Host, selection: provider_selection.RuntimeSelection) ?[]const u8 {
    const outcome = provider_startup.resolveSelection(arena, &host.registry, selection) catch return null;
    const route = switch (outcome) {
        .route => |value| value,
        .failure => return null,
    };
    const provider_name = if (host.registry.findById(route.provider_id)) |profile| profile.display_name else route.provider_id.slice();
    return std.fmt.allocPrint(arena, "{s} · {s}", .{ provider_name, route.request_model_id }) catch null;
}

pub fn openRouterKeyPresent(arena: std.mem.Allocator, config: types.Config, command_name: configuration.CommandName) bool {
    const credential = configuration.resolveProviderScopedCredentialReporting(arena, config, "openrouter", .keys_only, command_name) catch return false;
    std.crypto.secureZero(u8, credential.secret);
    arena.free(credential.secret);
    return true;
}

pub fn metaskGatewayDefault(allocator: std.mem.Allocator, io: std.Io, state_root: []const u8) ?[]const u8 {
    var store = provider_config_store.Store.initHome(allocator, state_root) catch return null;
    defer store.deinit();
    var document = store.load() catch return null;
    defer document.deinit();
    const selection = document.global_selection orelse return null;
    const host = buildProviderHost(allocator) orelse return null;
    defer host.destroy();
    if (!unresolvedIn(allocator, host, selection)) return null;
    if (keptMetaskList(allocator, state_root)) |list| if (host.ingestMetask(list.gateway, list.body, .messages_and_chat)) |_| {
        if (!unresolvedIn(allocator, host, selection)) return storedPin(allocator, selection.target) catch null;
    } else |_| {};
    var session: ?provider_oauth_mod.Session = null;
    defer if (session) |*value| value.deinit();
    return switch (lookInMetask(allocator, host, state_root, selection, .{ .io = io, .gpa = allocator, .session = &session })) {
        .found => storedPin(allocator, selection.target) catch null,
        .retired_replaced, .retired_unreplaced, .retired_overridden, .missing, .no_session => null,
    };
}

pub fn forgetStoredDefault(allocator: std.mem.Allocator, state_root: []const u8, pin: []const u8) bool {
    var store = provider_config_store.Store.initHome(allocator, state_root) catch return false;
    defer store.deinit();
    var document = store.load() catch return false;
    defer document.deinit();
    const selection = document.global_selection orelse return false;
    if (!std.mem.eql(u8, storedPin(allocator, selection.target) catch return false, pin)) return false;
    const outcome = provider_config_store.clearGlobalSelection(&store, null) catch return false;
    return outcome.cleared;
}

pub fn lookUpPin(allocator: std.mem.Allocator, config: types.Config, selection: provider_selection.RuntimeSelection, metask: ?MetaskSearch, command_name: configuration.CommandName) PinLookup {
    const host = buildProviderHost(allocator) orelse return .{ .found = null };
    defer host.destroy();
    if (!unresolvedIn(allocator, host, selection)) return .{ .found = null };
    var looked: std.ArrayList([]const u8) = .empty;
    var sign_in_again: ?startup_view.SignIn = null;
    if (metask) |search| {
        var effective = search;
        if (config.base_url != null) effective.allow_retired_fallback = false;
        switch (lookInMetask(allocator, host, config.state_root, selection, effective)) {
            .found => |list| return .{ .found = list },
            .retired_replaced => |rep| return .{ .retired_replaced = rep },
            .retired_unreplaced => |unrep| return .{ .retired_unreplaced = unrep },
            .retired_overridden => |list| return .{ .retired_overridden = list },
            .missing => |missing| {
                looked.append(allocator, missing.why) catch {};
                sign_in_again = missing.sign_in_again;
            },
            .no_session => {},
        }
    }
    switch (fetchMissingOpenRouterListing(allocator, config, command_name)) {
        .skipped => {},
        .kept => {
            _ = openrouter_catalog.adoptKept(host, allocator, config.state_root);
            if (!unresolvedIn(allocator, host, selection)) return .{ .found = null };
            looked.append(allocator, "OpenRouter's model list does not have it") catch {};
        },
        .failed => |failure| if (failure == .refused) {
            looked.append(allocator, "OpenRouter refused its key when its model list was requested") catch {};
            sign_in_again = sign_in_again orelse .openrouter;
        } else {
            looked.append(allocator, std.fmt.allocPrint(allocator, "OpenRouter's model list could not be downloaded ({s})", .{missingListingWords(failure)}) catch "OpenRouter's model list could not be downloaded") catch {};
        },
        .timed_out => looked.append(allocator, std.fmt.comptimePrint("OpenRouter's model list could not be downloaded (no answer within {d} s)", .{MISSING_LISTING_WAIT_MS / 1000})) catch {},
    }
    if (looked.items.len == 0) return .{ .missing = .{ .why = "no model list on this machine has it" } };
    return .{ .missing = .{ .why = std.mem.join(allocator, "; ", looked.items) catch looked.items[0], .sign_in_again = sign_in_again } };
}

pub fn unresolvedIn(allocator: std.mem.Allocator, host: *provider_host.Host, selection: provider_selection.RuntimeSelection) bool {
    const outcome = provider_startup.resolveSelection(allocator, &host.registry, selection) catch return false;
    switch (outcome) {
        .route => |route| {
            var owned = route;
            owned.deinit();
            return false;
        },
        .failure => |failure| return failure == .unresolved_selection,
    }
}

pub const MetaskLookup = union(enum) {
    found: MetaskList,
    retired_replaced: RetiredReplacement,
    retired_unreplaced: RetiredUnreplaced,
    retired_overridden: MetaskList,
    missing: PinMissing,
    no_session,
};

pub fn lookInMetask(allocator: std.mem.Allocator, host: *provider_host.Host, state_root: []const u8, selection: provider_selection.RuntimeSelection, search: MetaskSearch) MetaskLookup {
    const session = loadStartupMetask(search.session, search.gpa, state_root) catch return .no_session;
    const tokens = session.tokens orelse return .no_session;
    const stored_gateway = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse
        return .{ .missing = .{ .why = "the Metask session names no model gateway", .sign_in_again = .metask } };
    const gateway = allocator.dupe(u8, stored_gateway) catch return .{ .missing = .{ .why = "out of memory" } };
    const url = metask_listing.modelsUrl(allocator, gateway) catch return .{ .missing = .{ .why = "out of memory" } };
    const unfetched: PinMissing = switch (fetchCurrentMetaskList(allocator, session, search.io, url)) {
        .body => |body| listed: {
            host.ingestMetask(gateway, body, .messages_and_chat) catch break :listed .{ .why = "its answer was not a model list" };
            if (unresolvedIn(allocator, host, selection)) {
                if (search.model_override) {
                    const old_kept = metask_listing.kept(allocator, state_root, .{ .session = .{ .gateway = gateway, .bearer = "" } });
                    if (decodeStoredMetaskSelection(allocator, gateway, old_kept, selection) != null) {
                        return .{ .retired_overridden = .{ .gateway = gateway, .body = body, .live = true, .complete = true, .previous_kept = old_kept } };
                    }
                }
                if (search.allow_retired_fallback) {
                    const old_kept = metask_listing.kept(allocator, state_root, .{ .session = .{ .gateway = gateway, .bearer = "" } });
                    if (decodeStoredMetaskSelection(allocator, gateway, old_kept, selection)) |decoded| {
                        if (host.metaskProfile()) |profile| {
                            switch (evaluateMetaskModelOnProfile(allocator, profile, decoded.model, decoded.effort)) {
                                .replaced => |rep| return .{ .retired_replaced = .{
                                    .old_model = decoded.model,
                                    .new_model = rep.model,
                                    .effort = rep.effort,
                                    .list = .{ .gateway = gateway, .body = body, .live = true, .complete = true, .previous_kept = old_kept },
                                } },
                                .retired_no_replacement => return .{ .retired_unreplaced = .{
                                    .old_model = decoded.model,
                                    .effort = decoded.effort,
                                    .list = .{ .gateway = gateway, .body = body, .live = true, .complete = true, .previous_kept = old_kept },
                                } },
                                .listed => {},
                            }
                        }
                    }
                }
                return .{ .missing = .{ .why = "Metask's model list does not have it" } };
            }
            return .{ .found = .{ .gateway = gateway, .body = body, .live = true, .complete = true } };
        },
        .truncated => |body| listed: {
            host.ingestMetask(gateway, body, .messages_and_chat) catch break :listed .{ .why = "its answer was not a model list" };
            if (!unresolvedIn(allocator, host, selection)) {
                return .{ .found = .{ .gateway = gateway, .body = body, .live = true, .complete = false } };
            }
            break :listed .{ .why = "Metask's model list was incomplete" };
        },
        .failed => |missing| missing,
    };
    const kept = metask_listing.kept(allocator, state_root, .{ .session = .{ .gateway = gateway, .bearer = "" } }) orelse return .{ .missing = .{
        .why = std.fmt.allocPrint(allocator, "Metask's model list could not be fetched ({s}), and none is kept on this machine", .{unfetched.why}) catch unfetched.why,
        .sign_in_again = unfetched.sign_in_again,
    } };
    const kept_lacks = if (host.ingestMetask(gateway, kept, .messages_and_chat)) |_| unresolvedIn(allocator, host, selection) else |_| true;
    if (!kept_lacks) return .{ .found = .{ .gateway = gateway, .body = kept, .live = false, .complete = false } };
    return .{ .missing = .{
        .why = std.fmt.allocPrint(allocator, "Metask's model list could not be fetched ({s}), and the copy kept on this machine does not have it", .{unfetched.why}) catch unfetched.why,
        .sign_in_again = unfetched.sign_in_again,
    } };
}

pub const MetaskListFetch = union(enum) {
    body: []u8,
    truncated: []u8,
    failed: PinMissing,
};

pub fn fetchCurrentMetaskList(allocator: std.mem.Allocator, session: *provider_oauth_mod.Session, io: std.Io, url: []const u8) MetaskListFetch {
    const bearer = resolveMetaskBearer(session, io) catch |err| return .{ .failed = sessionMiss(err) };
    defer provider_oauth_mod.secureFree(session.allocator, bearer);
    var fetched = fetchMetaskListing(allocator, io, url, bearer);
    if (fetched == .refused) {
        var site_buf: [1024]u8 = undefined;
        const token_url = metask_oauth_mod.tokenUrl(metask_oauth_mod.siteUrl(), &site_buf) catch
            return .{ .failed = .{ .why = "the Metask sign-in was refused", .sign_in_again = .metask } };
        var exchange = oauth_exchange_mod.MetaskHttpExchange{ .allocator = session.allocator, .io = io, .token_url = token_url };
        const renewed = session.refreshIfStale(util_time.nowUnix(), exchange.exchange(), bearer) catch |err| return .{ .failed = sessionMiss(err) };
        defer provider_oauth_mod.secureFree(session.allocator, renewed);
        fetched = fetchMetaskListing(allocator, io, url, renewed);
    }
    return switch (fetched) {
        .body => |body| .{ .body = body },
        .truncated => |body| .{ .truncated = body },
        .refused => .{ .failed = .{ .why = "the Metask sign-in was refused", .sign_in_again = .metask } },
        .failed => |reason| .{ .failed = .{ .why = reason } },
    };
}

pub fn failUnavailableDefault(allocator: std.mem.Allocator, unavailable: StoredDefault.Unavailable, config_path: []const u8, metask_session: bool, env_model: ?[]const u8, command_name: configuration.CommandName) noreturn {
    const command = command_name(allocator);
    if (env_model) |model| {
        const clear_cmd = provider_startup.clear_model_env_cmd;
        std.debug.print("error: METACODES_MODEL='{s}' from your shell environment cannot be applied because the default model stored with /model ({s}) cannot be used: {s}.\n", .{ model, unavailable.pin, unavailable.why });
        if (unavailable.sign_in_again) |sign_in| {
            std.debug.print("Run `{s}` to clear it (and remove it from your shell startup config if set there), sign in again with `{s} login{s}`, pass --provider <id> --model {s} to choose another route, or remove \"global_selection\" from {s}\n", .{ clear_cmd, command, sign_in.loginArguments(), model, config_path });
        } else if (metask_session) {
            std.debug.print("Run `{s}` to clear it (and remove it from your shell startup config if set there), pass --provider <id> --model {s} to choose another route (`{s} --provider metask --model {s}` starts on your Metask sign-in without it), choose another default with /model in `{s}`, or remove \"global_selection\" from {s}\n", .{ clear_cmd, model, command, model, command, config_path });
        } else {
            std.debug.print("Run `{s}` to clear it (and remove it from your shell startup config if set there), pass --provider <id> --model {s} to choose another route, choose another default with /model in `{s}`, or remove \"global_selection\" from {s}\n", .{ clear_cmd, model, command, config_path });
        }
        platform_term.exitProcess(2);
    }
    std.debug.print("error: the default model stored with /model ({s}) cannot be used: {s}.\n", .{ unavailable.pin, unavailable.why });
    if (unavailable.sign_in_again) |sign_in| {
        std.debug.print("Sign in again with `{s} login{s}`, pass --provider <id> --model <id> to choose another route, or remove \"global_selection\" from {s}\n", .{ command, sign_in.loginArguments(), config_path });
    } else if (metask_session) {
        std.debug.print("Pass --provider <id> --model <id> to choose another route (`{s} --provider metask --model <id>` starts on your Metask sign-in without it), choose another default with /model in `{s}`, or remove \"global_selection\" from {s}\n", .{ command, command, config_path });
    } else {
        std.debug.print("Pass --provider <id> --model <id> to choose another route, choose another default with /model in `{s}`, or remove \"global_selection\" from {s}\n", .{ command, config_path });
    }
    platform_term.exitProcess(2);
}

pub fn unavailableDefaultAlert(arena: std.mem.Allocator, unavailable: StoredDefault.Unavailable, instead: ?RouteInstead) ?[]const u8 {
    const next = if (unavailable.sign_in_again) |sign_in|
        std.fmt.allocPrint(arena, "sign in again with {s}, or choose another default with /model", .{sign_in.slashCommand()}) catch return null
    else
        "choose another default with /model";
    const route = instead orelse return std.fmt.allocPrint(arena, "The default model stored with /model ({s}) cannot be used: {s}; {s}.", .{ unavailable.pin, unavailable.why, next }) catch null;
    var buf: [256]u8 = undefined;
    const line = route_state_mod.modelLine(&buf, .{ .bound = route.origin }, route.model);
    return std.fmt.allocPrint(arena, "The default model stored with /model ({s}) cannot be used: {s}. This session uses {s}; {s}.", .{ unavailable.pin, unavailable.why, line, next }) catch null;
}

pub const renewal_failed_alert = "The Metask sign-in could not be renewed: Metask cannot be reached or did not answer. Requests fail until it can be renewed.";

pub const PresetOutcome = union(enum) {
    none,
    applied,
    unavailable: UnavailablePreset,
};

pub const UnavailablePreset = struct {
    name: []const u8,
    config_path: []const u8,
    pin: []const u8,
    why: []const u8,
    sign_in_again: ?startup_view.SignIn = null,
};

pub fn presetUnresolved(outcome: anytype) bool {
    return switch (outcome) {
        .refused => |why| switch (why) {
            .unresolved => |failure| failure == .unresolved_selection,
            else => false,
        },
        .applied => false,
    };
}

pub fn failUnavailablePreset(allocator: std.mem.Allocator, unavailable: UnavailablePreset, command_name: configuration.CommandName) noreturn {
    std.debug.print("error: the preset {s} in {s} names {s}, which cannot be used: {s}.\n", .{ unavailable.name, unavailable.config_path, unavailable.pin, unavailable.why });
    if (unavailable.sign_in_again) |sign_in| {
        std.debug.print("Sign in again with `{s} login{s}`, edit or remove the preset there, or pass --provider <id> --model <id>\n", .{ command_name(allocator), sign_in.loginArguments() });
    } else {
        std.debug.print("Edit or remove the preset there, or pass --provider <id> --model <id>\n", .{});
    }
    platform_term.exitProcess(2);
}

pub fn unavailablePresetAlert(arena: std.mem.Allocator, unavailable: UnavailablePreset) ?[]const u8 {
    const sign_in = if (unavailable.sign_in_again) |provider|
        std.fmt.allocPrint(arena, "sign in again with {s}, ", .{provider.slashCommand()}) catch return null
    else
        "";
    return std.fmt.allocPrint(arena, "The preset {s} ({s}) cannot be used: {s}; {s}choose a model with /model, or edit the preset in {s}.", .{
        unavailable.name, unavailable.pin, unavailable.why, sign_in, unavailable.config_path,
    }) catch null;
}

pub fn applyStoredSelection(config: *types.Config, allocator: std.mem.Allocator, list: ?MetaskList) bool {
    var store = provider_config_store.Store.initHome(allocator, config.state_root) catch return false;
    defer store.deinit();

    var document = store.load() catch |err| {
        // Unreadable is not "absent": say so rather than quietly ignoring a
        // selection that may well be in there.
        std.debug.print(
            "warning: <state root>/config.json could not be read ({s}); " ++
                "any stored provider selection is being ignored\n",
            .{@errorName(err)},
        );
        return false;
    };
    defer document.deinit();
    const selection = document.global_selection orelse return false;

    const host = buildProviderHost(allocator) orelse {
        std.debug.print("error: provider registry initialization failed\n", .{});
        platform_term.exitProcess(2);
    };
    defer host.destroy();
    if (list) |found| host.ingestMetask(found.gateway, found.body, .messages_and_chat) catch {};
    if (unresolvedIn(allocator, host, selection)) _ = openrouter_catalog.adoptKept(host, allocator, config.state_root);
    applyStartupOutcome(config, allocator, resolveStoredSelection(allocator, host, selection));
    return true;
}

pub const StoredOverrideOutcome = union(enum) {
    none,
    bound,
    pending_metask: struct {
        stored_model: []const u8,
        stored_effort: ?types.ReasoningEffort,
    },
};

pub fn applyStoredSelectionWithModel(
    config: *types.Config,
    allocator: std.mem.Allocator,
    list: ?MetaskList,
    start_key: StartKey,
    requested_base_url: ?[]const u8,
    metask_waits_for_list: bool,
    model_from_env: bool,
) StoredOverrideOutcome {
    var store = provider_config_store.Store.initHome(allocator, config.state_root) catch return .none;
    defer store.deinit();

    var document = store.load() catch |err| {
        std.debug.print(
            "warning: <state root>/config.json could not be read ({s}); " ++
                "any stored provider selection is being ignored\n",
            .{@errorName(err)},
        );
        return .none;
    };
    defer document.deinit();
    const selection = document.global_selection orelse return .none;

    const host = buildProviderHost(allocator) orelse {
        std.debug.print("error: provider registry initialization failed\n", .{});
        platform_term.exitProcess(2);
    };
    defer host.destroy();
    if (list) |found| host.ingestMetask(found.gateway, found.body, .messages_and_chat) catch {};
    if (unresolvedIn(allocator, host, selection)) _ = openrouter_catalog.adoptKept(host, allocator, config.state_root);

    const requested_model = config.model;
    const stored_outcome = resolveStoredSelection(allocator, host, selection);
    var stored_route = switch (stored_outcome) {
        .failure => |failure| {
            if (model_from_env and failure == .unresolved_selection) {
                const text = failure.message(allocator) catch "provider route resolution failed";
                std.debug.print("error: METACODES_MODEL='{s}' from your shell environment cannot be applied: {s}; run `{s}` to clear it (and remove it from your shell startup config if set there), or pass --provider <id> --model {s}\n", .{ requested_model, text, provider_startup.clear_model_env_cmd, requested_model });
                platform_term.exitProcess(2);
            }
            failStartupRoute(allocator, failure);
        },
        .route => |route| route,
    };
    defer stored_route.deinit();

    const stored_effort = selectionReasoningEffort(selection);
    const stored_model = stored_route.request_model_id;
    const provider = allocator.dupe(u8, stored_route.provider_id.slice()) catch {
        std.debug.print("error: out of memory while resolving the stored provider selection\n", .{});
        platform_term.exitProcess(2);
    };
    const channel = config.provider_channel orelse (allocator.dupe(u8, stored_route.channel_id.slice()) catch {
        std.debug.print("error: out of memory while resolving the stored provider selection\n", .{});
        platform_term.exitProcess(2);
    });
    config.provider_profile = provider;
    config.provider_channel = channel;

    if (stored_route.provider_id.eqlText("metask")) {
        if (requested_base_url) |base_url| {
            const normalized = providerBaseUrl(allocator, "metask", base_url);
            config.base_url = allocator.dupe(u8, normalized) catch {
                std.debug.print("error: out of memory while resolving the stored provider selection\n", .{});
                platform_term.exitProcess(2);
            };
        } else if (list) |found| if (config.base_url == null) {
            config.base_url = found.gateway;
        };
        if (list == null and metask_waits_for_list) {
            config.resolved_provider_id = allocator.dupe(u8, "metask") catch {
                std.debug.print("error: out of memory while resolving the stored provider selection\n", .{});
                platform_term.exitProcess(2);
            };
            if (config.reasoning_effort == null and std.mem.eql(u8, requested_model, stored_model)) {
                config.reasoning_effort = stored_effort;
            }
            return .{ .pending_metask = .{
                .stored_model = allocator.dupe(u8, stored_model) catch {
                    std.debug.print("error: out of memory while resolving the stored provider selection\n", .{});
                    platform_term.exitProcess(2);
                },
                .stored_effort = stored_effort,
            } };
        }
        const resolved = provider_startup.resolve(allocator, &host.registry, .{
            .provider = provider,
            .channel = channel,
            .model = config.model,
            .base_url = config.base_url,
            .require_listed_model = true,
            .model_from_env = model_from_env,
        }) catch {
            std.debug.print("error: out of memory while resolving the provider route\n", .{});
            platform_term.exitProcess(2);
        };
        applyStartupOutcome(config, allocator, resolved);
        if (config.reasoning_effort == null and (std.mem.eql(u8, requested_model, stored_model) or std.mem.eql(u8, config.model, stored_model))) {
            config.reasoning_effort = stored_effort;
        }
        return .bound;
    }

    if (stored_route.provider_id.eqlText("openrouter")) {
        _ = openrouter_catalog.adoptKept(host, allocator, config.state_root);
    }
    const key_region = switch (start_key) {
        .runtime_descriptor => null,
        .from_config => if (host.registry.find(provider)) |profile| configuration.storedKeyRegion(allocator, config.*, profile) else null,
    };
    const resolved = provider_startup.resolve(allocator, &host.registry, .{
        .provider = provider,
        .channel = channel,
        .model = config.model,
        .base_url = config.base_url,
        .key_region = key_region,
        .require_listed_model = true,
        .model_from_env = model_from_env,
    }) catch {
        std.debug.print("error: out of memory while resolving the provider route\n", .{});
        platform_term.exitProcess(2);
    };
    applyStartupOutcome(config, allocator, resolved);
    if (config.reasoning_effort == null and (std.mem.eql(u8, requested_model, stored_model) or std.mem.eql(u8, config.model, stored_model))) {
        config.reasoning_effort = stored_effort;
    }
    return .bound;
}

const MetaskListingFetch = union(enum) {
    body: []u8,
    truncated: []u8,
    refused,
    failed: []const u8,
};

pub fn fetchMetaskListing(allocator: std.mem.Allocator, io: std.Io, url: []const u8, bearer: []const u8) MetaskListingFetch {
    const fetched = api_catalog_fetch.fetchModelPages(allocator, io, .{
        .url = url,
        .bearer = bearer,
        .timeout_ms = models_cache.STARTUP_WAIT_MS,
    }) catch |err| return switch (err) {
        error.Unauthorized => .refused,
        error.RateLimited => .{ .failed = "rate limited" },
        error.TimedOut => .{ .failed = std.fmt.comptimePrint("no answer within {d} s", .{models_cache.STARTUP_WAIT_MS / 1000}) },
        error.HttpError => .{ .failed = "server error" },
        error.TooLarge => .{ .failed = "the list is too large" },
        else => .{ .failed = "no connection" },
    };
    return if (fetched.complete) .{ .body = fetched.body } else .{ .truncated = fetched.body };
}

pub fn sessionMiss(err: MetaskSessionError) PinMissing {
    return switch (err) {
        error.NoSession, error.NoTokens => .{ .why = "the Metask session holds no token", .sign_in_again = .metask },
        error.RefreshRejected => .{ .why = "the Metask sign-in has expired", .sign_in_again = .metask },
        error.GatewayChanged => .{ .why = "Metask's model gateway changed; start again to use the saved session" },
        error.RefreshFailed => .{ .why = "no connection while renewing the Metask session" },
        error.Aborted => .{ .why = "renewing the Metask session was cancelled" },
        error.MalformedTokenResponse => .{ .why = "Metask's answer to renewing the session was not understood" },
        error.OutOfMemory, error.PersistFailed, error.NoHome, error.PathTooLong => .{ .why = "the renewed Metask session could not be saved" },
    };
}

pub fn resolveStoredSelection(
    allocator: std.mem.Allocator,
    host: *provider_host.Host,
    selection: provider_selection.RuntimeSelection,
) provider_startup.Outcome {
    return provider_startup.resolveSelection(allocator, &host.registry, selection) catch {
        std.debug.print("error: out of memory while resolving the stored provider selection\n", .{});
        platform_term.exitProcess(2);
    };
}

pub const MissingListing = union(enum) {
    skipped,
    kept,
    failed: openrouter_catalog.Failure,
    timed_out,
};

pub const MISSING_LISTING_WAIT_MS: u64 = 30_000;

pub fn fetchMissingOpenRouterListing(allocator: std.mem.Allocator, config: types.Config, command_name: configuration.CommandName) MissingListing {
    if (@import("metacodes-internal").platform.paths.envIsPresent("METACODES_NO_PROBE")) return .skipped;
    if (openrouter_catalog.keptAge(allocator, config.state_root) != .none) return .skipped;
    const credential = configuration.resolveProviderScopedCredentialReporting(allocator, config, "openrouter", .keys_only, command_name) catch return .skipped;
    defer {
        std.crypto.secureZero(u8, credential.secret);
        allocator.free(credential.secret);
    }
    std.debug.print("Downloading OpenRouter's model list for the stored default model…\n", .{});
    const refresh = openrouter_catalog.Refresh.start(credential.secret, config.state_root, .{}) catch return .{ .failed = .other };
    defer refresh.release();
    var waited_ms: u64 = 0;
    while (!refresh.finished()) {
        if (waited_ms >= MISSING_LISTING_WAIT_MS) {
            refresh.supersede();
            return .timed_out;
        }
        util_time.sleepMs(100);
        waited_ms += 100;
    }
    return if (refresh.kept()) .kept else .{ .failed = refresh.failureReason() };
}

pub fn missingListingWords(failure: openrouter_catalog.Failure) []const u8 {
    return switch (failure) {
        .connection => "no connection",
        .interrupted => "answer cut off",
        .refused => "key refused",
        .busy => "rate limited",
        .server_error => "server error",
        .not_a_list => "not a model list",
        .too_large => "list too large",
        .other => "unexpected error",
    };
}

/// Whether the default stored by `/model` can serve this start: its route
/// resolves and its provider has a credential (`storedDefaultOn`). Nothing is
/// printed and nothing sent; the strings live in `arena`.
pub fn storedDefault(arena: std.mem.Allocator, config: types.Config, metask_key_present: bool, command_name: configuration.CommandName) StoredDefault {
    var store = provider_config_store.Store.initHome(arena, hostRoot()) catch return .none;
    defer store.deinit();
    var document = store.load() catch return .unreadable;
    defer document.deinit();
    const selection = document.global_selection orelse return .none;
    const host = buildProviderHost(arena) orelse return .{ .usable = .{} };
    defer host.destroy();
    return storedDefaultOn(arena, config, metask_key_present, &host.registry, selection, command_name);
}

/// `storedDefault` once the stored selection is read, judged against
/// `registry`. A Metask default needs a Metask device-code session or a Metask
/// key (`metask_key_present`, the historical path's own sign-in): that is what
/// a named Metask route authenticates with. Another provider's needs a key, or
/// its own sign-in, which counts by being stored (`providerSignInStored`), the
/// way the Metask session does: refreshing it here would send a request from
/// `login status` and pass the default over whenever the refresh failed. A
/// start refreshes it when it uses it. Pub for the component test that gives
/// the provider a token endpoint of its own.
pub fn storedDefaultOn(
    arena: std.mem.Allocator,
    config: types.Config,
    metask_key_present: bool,
    registry: *const provider_registry.ProviderRegistry,
    selection: provider_selection.RuntimeSelection,
    command_name: configuration.CommandName,
) StoredDefault {
    const outcome = provider_startup.resolveSelection(arena, registry, selection) catch return .{ .usable = .{} };
    const route = switch (outcome) {
        .failure => |failure| return switch (failure) {
            .unresolved_selection => |target| .{ .unresolved = storedPin(arena, target) catch return .{ .usable = .{} } },
            else => .{ .usable = .{} },
        },
        .route => |value| value,
    };
    const provider_name = if (registry.findById(route.provider_id)) |profile| profile.display_name else route.provider_id.slice();
    const label = std.fmt.allocPrint(arena, "{s} · {s}", .{ provider_name, route.request_model_id }) catch return .{ .usable = .{} };
    const usable: StoredDefault.Usable = .{
        .label = label,
        .provider = arena.dupe(u8, route.provider_id.slice()) catch null,
    };
    if (route.provider_id.eqlText("metask")) {
        if (metask_key_present) return .{ .usable = usable };
        // The browser sign-in's key serves a stored Metask default too
        // (`browserSignInKey`), the way it serves the historical path.
        if (browserSignInKey(arena, config.state_root)) |key| {
            std.crypto.secureZero(u8, key);
            arena.free(key);
            return .{ .usable = usable };
        }
        var session = provider_oauth_mod.Session.initHome(arena, config.state_root, provider_ids_mod.Slug.lit("metask")) catch
            return .{ .lacks_credential = label };
        defer session.deinit();
        return if (session.load() catch false) .{ .usable = usable } else .{ .lacks_credential = label };
    }
    const profile = registry.findById(route.provider_id) orelse return .{ .usable = usable };
    if (configuration.resolveProfileCredential(arena, config, profile, .keys_only, command_name)) |found| {
        std.crypto.secureZero(u8, found.secret);
        arena.free(found.secret);
        return .{ .usable = usable };
    } else |err| if (err != error.MissingCredentials) return .{ .usable = usable };
    return if (providerSignInStored(arena, config.state_root, profile)) .{ .usable = usable } else .{ .lacks_credential = label };
}

pub fn baseUrlFollowsFlag(final: ?[]const u8, flag: ?[]const u8) bool {
    const url = final orelse return false;
    const base = metaskEndpointBase(flag orelse return false);
    if (base.len == 0 or !std.mem.startsWith(u8, url, base)) return false;
    return url.len == base.len or url[base.len] == '/';
}

test "providerBaseUrl strips chat/completions for Metask and its alias anthropic and leaves Messages suffixes to endpointFor" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", providerBaseUrl(a, "metask", "http://127.0.0.1:9/v1/messages"));
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", try metask_listing.keyMessagesUrl(&buf, providerBaseUrl(a, "metask", "http://127.0.0.1:9/v1/messages")));
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages/", providerBaseUrl(a, "Metask", "http://127.0.0.1:9/v1/messages/"));
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", try metask_listing.keyMessagesUrl(&buf, providerBaseUrl(a, "Metask", "http://127.0.0.1:9/v1/messages/")));
    const double_messages = providerBaseUrl(a, "metask", "http://127.0.0.1:9/v1/messages/v1/messages");
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages/v1/messages", double_messages);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages/v1/messages", try metask_listing.keyMessagesUrl(&buf, double_messages));
    try std.testing.expectEqualStrings("http://127.0.0.1:9", providerBaseUrl(a, "metask", "http://127.0.0.1:9/v1/chat/completions"));
    try std.testing.expectEqualStrings("http://127.0.0.1:9", providerBaseUrl(a, "anthropic", "http://127.0.0.1:9/v1/chat/completions/"));
    try std.testing.expectEqualStrings("http://127.0.0.1:9", providerBaseUrl(a, "metask", "http://127.0.0.1:9"));
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", try metask_listing.keyMessagesUrl(&buf, providerBaseUrl(a, "anthropic", "http://127.0.0.1:9/v1/messages")));
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", try metask_listing.keyMessagesUrl(&buf, providerBaseUrl(a, "anthropic", "http://127.0.0.1:9/v1/messages/")));
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", providerBaseUrl(a, "deepseek", "http://127.0.0.1:9/v1/chat/completions"));
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", providerBaseUrl(a, null, "http://127.0.0.1:9/v1/messages"));
}

test "baseUrlFollowsFlag: an endpoint built from --base-url follows it, another provider's endpoint does not" {
    try std.testing.expect(baseUrlFollowsFlag("https://relay.example/v1", "https://relay.example/v1"));
    try std.testing.expect(baseUrlFollowsFlag("https://relay.example/v1/messages", "https://relay.example/v1/"));
    try std.testing.expect(baseUrlFollowsFlag("https://relay.example", "https://relay.example/v1/messages"));
    try std.testing.expect(!baseUrlFollowsFlag("https://api.provider-p.example/v1/messages", "https://relay.example"));
    try std.testing.expect(!baseUrlFollowsFlag("https://relay.example.evil/v1", "https://relay.example"));
    try std.testing.expect(!baseUrlFollowsFlag(null, "https://relay.example"));
    try std.testing.expect(!baseUrlFollowsFlag("https://relay.example", null));
}

fn testCommandName(_: std.mem.Allocator) []const u8 {
    return "metacodes";
}

test "applyMetaskWire switches Metask's alias anthropic to the chat/completions endpoint when requested" {
    const a = std.testing.allocator;
    var config = types.Config{
        .provider_profile = "anthropic",
        .provider_kind = .anthropic,
        .openai_protocol = .chat_completions,
        .openai_protocol_explicit = true,
        .base_url = try a.dupe(u8, "http://127.0.0.1:9/v1/messages"),
    };
    defer if (config.base_url) |url| a.free(url);
    try applyMetaskWire(&config, a, testCommandName);
    try std.testing.expectEqual(types.ProviderKind.openai, config.provider_kind);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", config.base_url.?);

    var responses_config = types.Config{
        .provider_profile = "anthropic",
        .provider_kind = .anthropic,
        .openai_protocol = .responses,
        .openai_protocol_explicit = true,
        .base_url = try a.dupe(u8, "http://127.0.0.1:9/v1/messages"),
    };
    defer if (responses_config.base_url) |url| a.free(url);
    try applyMetaskWire(&responses_config, a, testCommandName);
    try std.testing.expectEqual(types.ProviderKind.anthropic, responses_config.provider_kind);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", responses_config.base_url.?);
}

pub fn storedPin(arena: std.mem.Allocator, target: provider_selection.SelectionTarget) ![]const u8 {
    return switch (target) {
        .pinned_offer => |pin| std.fmt.allocPrint(arena, "offer {s}", .{&pin.offer_id.render()}),
        .auto_route => |route| std.fmt.allocPrint(arena, "'{s}'", .{route.selector.slice()}),
    };
}

/// `METACODES_AUTH_PRECEDENCE`, which applies when `--auth-precedence` was not
/// given. A start applies it before the startup order; `login status` (#537)
/// does too, so both judge an empty `METASK_API_KEY` the same way under
/// `oauth-first`.
pub fn applyAuthPrecedenceEnv(config: *types.Config) void {
    if (config.auth_precedence_explicit) return;
    var buf: [64]u8 = undefined;
    if (switch (@import("metacodes-internal").platform.paths.envRaw("METACODES_AUTH_PRECEDENCE", &buf)) {
        .value => |v| v,
        else => null,
    }) |c| {
        if (auth.parsePrecedence(c)) |p| config.auth_precedence = p;
    }
}

/// What the startup order reads (`startup_view.Facts`), for `config` as the
/// start holds it once its flags and the environment are applied (level 1),
/// `local`, the install's `.env`, and `presets`, what `presetFacts` read.
/// Reads files, sends nothing, changes nothing: a start applies the
/// decision, `login status` shows it.
pub fn startupFacts(allocator: std.mem.Allocator, config: types.Config, local: *const state_env_mod.Loaded, local_metask_key: ?[]const u8, presets: *const presets_mod.Facts, command_name: configuration.CommandName) startup_view.Facts {
    return startupFactsWithSignIn(allocator, config, local, local_metask_key, presets, command_name, .{
        .key = metaskSignInPresent(allocator, config, local_metask_key),
        .session = metaskSessionStored(allocator, config.state_root),
    });
}

pub fn startupFactsWithSignIn(allocator: std.mem.Allocator, config: types.Config, local: *const state_env_mod.Loaded, local_metask_key: ?[]const u8, presets: *const presets_mod.Facts, command_name: configuration.CommandName, sign_in: struct { key: bool, session: bool }) startup_view.Facts {
    const named = config.provider_profile != null or config.provider_offer != null;
    // A level above the stored default decides: the default is not judged.
    const above_default = named or presets.named == .found or presets.directory_preset == .found;
    const metask_key_requested = config.api_key != null or
        (config.auth_precedence == .api_key_first and (@import("metacodes-internal").platform.paths.envIsPresent("METASK_API_KEY") or local_metask_key != null));
    return .{
        .named = named,
        .preset = presets.named,
        .directory_preset = presets.directory_preset,
        .stored_default = if (above_default or !presets.global_default) .none else storedDefault(allocator, config, metask_key_requested, command_name),
        .metask_key = sign_in.key,
        .metask_key_requested = metask_key_requested,
        .metask_session = sign_in.session,
        .local_preset = presets.local_preset,
        .local = local.choice(),
        .global_default = presets.global_default,
        .metask_key_handed = config.api_key != null or @import("metacodes-internal").platform.paths.envIsPresent(auth.RUNTIME_API_KEY_FD_ENV),
    };
}

pub const StartupInputs = struct {
    presets: presets_mod.Facts,
    local_metask_key: ?[]const u8,
    model_from_env: bool = false,
};

pub fn prepareStartup(arena: std.mem.Allocator, config: *types.Config, local: *const state_env_mod.Loaded, purpose: enum { run, status }) StartupInputs {
    config.credential_env_fallback = local.lookup();
    if (config.provider_profile == null) {
        if (switch (@import("metacodes-internal").platform.paths.envInterned(state_env_mod.provider_variable)) {
            .value => |v| v,
            .table_full => |last| last,
            .unset => null,
        }) |c| config.provider_profile = c;
    }
    var model_from_env = false;
    if (!config.model_explicit) if (nonEmptyEnv(state_env_mod.model_variable)) |model| {
        config.model = model;
        config.model_explicit = true;
        model_from_env = true;
    };
    const presets = presetFacts(arena, config.*, local, purpose == .status);
    return .{
        .presets = presets,
        .local_metask_key = localSignInKey(arena, local, &presets),
        .model_from_env = model_from_env,
    };
}

/// Levels 2, 3 and 6 of the startup order (#489): the preset `--preset` (or
/// `METACODES_PRESET` in the shell) names, the one the working directory
/// remembers, and `METACODES_PRESET` in `local`, each judged against
/// config.json (`packages/runner/src/app/presets.zig`). `with_routes` names each found
/// preset's route (`login status`), which builds the provider runtime once
/// more. Reads files, sends nothing; everything is in `arena`.
pub fn presetFacts(arena: std.mem.Allocator, config: types.Config, local: *const state_env_mod.Loaded, with_routes: bool) presets_mod.Facts {
    var inputs: presets_mod.Inputs = .{
        .flag = config.preset,
        .local = local.get(state_env_mod.preset_variable),
        .cwd = @import("metacodes-internal").util.fs.getCwd(arena) catch null,
    };
    var store = provider_config_store.Store.initHome(arena, hostRoot()) catch
        return presets_mod.gather(arena, inputs) catch presetFactsOutOfMemory();
    defer store.deinit();
    inputs.config_path = store.path;
    var loaded = store.load();
    defer if (loaded) |*document| document.deinit() else |_| {};
    if (loaded) |*document| {
        inputs.document = .{ .read = document };
    } else |err| {
        inputs.document = .{ .unreadable = @errorName(err) };
        if (store.readText() catch null) |text| {
            defer arena.free(text);
            inputs.unreadable_global_default = provider_config_doc.globalDefaultIn(arena, text);
        }
    }
    const host: ?*provider_host.Host = if (with_routes and inputs.document == .read) buildProviderHost(arena) else null;
    defer if (host) |value| value.destroy();
    if (host) |value| inputs.registry = &value.registry;
    var facts = presets_mod.gather(arena, inputs) catch presetFactsOutOfMemory();
    facts.config_path = arena.dupe(u8, store.path) catch presetFactsOutOfMemory();
    return facts;
}

pub fn presetFactsOutOfMemory() noreturn {
    std.debug.print("error: out of memory while reading the presets\n", .{});
    platform_term.exitProcess(2);
}

pub fn unchosenDirectoryError(arena: std.mem.Allocator, facts: *const presets_mod.Facts) []const u8 {
    const directory = if (facts.directory.len > 0) facts.directory else "the working directory";
    const config_path = if (facts.config_path.len > 0) facts.config_path else "config.json";
    if (facts.unreadable) |why| return std.fmt.allocPrint(arena, "error: {s} cannot be read ({s}), so no preset can be looked up, and it sets \"global_default\": false, so nothing is chosen for this directory.\n" ++
        "Name one for this run with --provider <id> or --offer <id>, or correct {s}.\n", .{ config_path, why, config_path }) catch
        "error: nothing is chosen for this directory (global_default is false in config.json)\n";
    const listed = if (facts.defined.len == 0) "" else std.fmt.allocPrint(arena, " (presets: {s})", .{std.mem.join(arena, ", ", facts.defined) catch ""}) catch "";
    return std.fmt.allocPrint(arena, "error: {s} remembers no preset, and {s} sets \"global_default\": false, so nothing is chosen for this directory.\n" ++
        "Name one for this run with --preset <name>{s}, --provider <id> or --offer <id>, or remember a preset for it under directory_presets.\n", .{ directory, config_path, listed }) catch
        "error: nothing is chosen for this directory (global_default is false in config.json)\n";
}

/// Levels 2, 3 and 6 (#489): the preset that decided names the route the
/// way `--provider`, `--channel`, `--model` (or `--offer`) and
/// `--reasoning-effort` would; a flag the start was given keeps its field.
pub fn applyDecidedPreset(
    config: *types.Config,
    allocator: std.mem.Allocator,
    local: *const state_env_mod.Loaded,
    facts: *const presets_mod.Facts,
    decision: startup_view.Decision,
    metask: ?MetaskSearch,
    command_name: configuration.CommandName,
) PresetOutcome {
    const found = facts.decided(decision) orelse return .none;
    const selection = facts.selection(found.name) orelse return .none;
    // `.env`'s METACODES_MODEL is `--model` for the file's own choice.
    if (decision == .local_preset and !config.model_explicit) if (local.get(state_env_mod.model_variable)) |model| {
        config.model = model;
        config.model_explicit = true;
    };
    const host = buildProviderHost(allocator) orelse {
        std.debug.print("error: provider registry initialization failed\n", .{});
        platform_term.exitProcess(2);
    };
    defer host.destroy();
    var outcome = presets_mod.apply(allocator, &host.registry, selection.*, config) catch presetFactsOutOfMemory();
    if (presetUnresolved(outcome)) switch (lookUpPin(allocator, config.*, selection.*, metask, command_name)) {
        .found => |list| {
            if (list) |listed| {
                host.ingestMetask(listed.gateway, listed.body, .messages_and_chat) catch {};
            } else {
                _ = openrouter_catalog.adoptKept(host, allocator, config.state_root);
            }
            outcome = presets_mod.apply(allocator, &host.registry, selection.*, config) catch presetFactsOutOfMemory();
        },
        .retired_replaced, .retired_unreplaced, .retired_overridden => return .{ .unavailable = .{
            .name = found.name,
            .config_path = facts.config_path,
            .pin = storedPin(allocator, selection.target) catch "it",
            .why = "Metask's model list does not have it",
            .sign_in_again = null,
        } },
        .missing => |missing| return .{ .unavailable = .{
            .name = found.name,
            .config_path = facts.config_path,
            .pin = storedPin(allocator, selection.target) catch "it",
            .why = missing.why,
            .sign_in_again = missing.sign_in_again,
        } },
    };
    switch (outcome) {
        .refused => |why| {
            std.debug.print("error: {s}\n", .{why.message(allocator, found.name, facts.config_path) catch "the preset cannot be applied"});
            platform_term.exitProcess(2);
        },
        .applied => |applied| @import("metacodes-internal").util.log.info("config", "preset {s}: provider {s}", .{ found.name, applied.provider }),
    }
    return .applied;
}

/// The API key a browser sign-in (`metacodes login`, `/login`) stored in
/// `auth.json`, owned by `arena`; null when there is none. It authenticates a
/// stored Metask default as it authenticates the historical path (#485):
/// a `/model` "every future session" pick of a Metask route, made while
/// signed in in the browser, must not need the device-code session that a
/// named Metask route otherwise reads.
pub fn browserSignInKey(arena: std.mem.Allocator, state_root: []const u8) ?[]u8 {
    var stored = auth.loadDefault(arena, state_root) catch return null;
    defer stored.deinit(arena);
    // The key as it is sent: blanks around it in the file are not part of it.
    const key = std.mem.trim(u8, stored.api_key orelse return null, " \t\r\n");
    if (key.len == 0) return null;
    return arena.dupe(u8, key) catch null;
}

/// What this start uses instead of a passed-over default, for the notice.
pub const RouteInstead = struct {
    model: []const u8,
    origin: route_state_mod.CredentialOrigin,
};

/// `The default model, DeepSeek · deepseek-v4-pro, has no key or sign-in;
/// this session uses glm-5 · Metask.` (#485, 第四节第 2 级). `instead` is
/// null when nothing else is set up either. In `arena`.
pub fn skippedDefaultNotice(arena: std.mem.Allocator, label: []const u8, instead: ?RouteInstead) ?[]const u8 {
    const route = instead orelse return std.fmt.allocPrint(arena, "The default model, {s}, has no key or sign-in, and nothing else is set up.", .{label}) catch null;
    var buf: [256]u8 = undefined;
    const line = route_state_mod.modelLine(&buf, .{ .bound = route.origin }, route.model);
    return std.fmt.allocPrint(arena, "The default model, {s}, has no key or sign-in; this session uses {s}.", .{ label, line }) catch null;
}

/// Level 5 of the startup order: a Metask sign-in the historical path would
/// use — `--api-key`, a runtime key descriptor, `METASK_API_KEY` (the
/// environment's, or `file_key` from `.env`), or a login stored in
/// `auth.json`. A stored login that cannot be read counts, so the run says
/// why rather than quietly using another provider. The Metask session
/// (`metaskSessionStored`) is level 5 too, after these (#499, #527).
pub fn metaskSignInPresent(allocator: std.mem.Allocator, config: types.Config, file_key: ?[]const u8) bool {
    if (config.api_key != null) return true;
    if (@import("metacodes-internal").platform.paths.envIsPresent(auth.RUNTIME_API_KEY_FD_ENV)) return true;
    if (file_key != null or nonEmptyEnv(auth.METASK_API_KEY_ENV) != null) return true;
    const path = auth.authFilePath(allocator, config.state_root) catch return false;
    defer allocator.free(path);
    var stored = auth.loadFromPath(allocator, path) catch |err| return err != error.NotFound;
    defer stored.deinit(allocator);
    return stored.api_key != null or stored.oauth != null;
}

pub fn loadStartupMetask(slot: *?provider_oauth_mod.Session, allocator: std.mem.Allocator, state_root: []const u8) !*provider_oauth_mod.Session {
    if (slot.* == null) {
        var session = try provider_oauth_mod.Session.initHome(allocator, state_root, provider_ids_mod.Slug.lit("metask"));
        errdefer session.deinit();
        _ = try session.load();
        slot.* = session;
    }
    return &slot.*.?;
}

pub fn providerBaseUrl(allocator: std.mem.Allocator, profile_name: ?[]const u8, base_url: []const u8) []const u8 {
    const name = profile_name orelse return base_url;
    if (!providerIsMetask(allocator, name)) return base_url;
    const url = std.mem.trimEnd(u8, base_url, "/");
    const chat_suffix = "/v1/chat/completions";
    if (std.mem.endsWith(u8, url, chat_suffix)) return url[0 .. url.len - chat_suffix.len];
    return base_url;
}

pub fn metaskEndpointBase(endpoint: []const u8) []const u8 {
    const url = std.mem.trimEnd(u8, endpoint, "/");
    for ([_][]const u8{ "/v1/messages", "/v1/chat/completions" }) |suffix| {
        if (std.mem.endsWith(u8, url, suffix)) return url[0 .. url.len - suffix.len];
    }
    return url;
}

pub fn applyMetaskWire(config: *types.Config, allocator: std.mem.Allocator, command_name: configuration.CommandName) !void {
    const name = config.provider_profile orelse return;
    if (!config.openai_protocol_explicit or config.openai_protocol != .chat_completions or !providerIsMetask(allocator, name)) return;
    const current = config.base_url orelse {
        std.debug.print("error: Metask gateway route has no endpoint; run `{s} login --provider metask`\n", .{command_name(allocator)});
        platform_term.exitProcess(2);
    };
    const origin = metask_listing.gatewayOrigin(current) orelse current;
    config.base_url = try std.fmt.allocPrint(allocator, "{s}/v1/chat/completions", .{origin});
    allocator.free(current);
    config.provider_kind = .openai;
}

pub fn startupMetaskGateway(allocator: std.mem.Allocator, session: *const provider_oauth_mod.Session, command_name: configuration.CommandName) !?[]const u8 {
    const stored = if (session.tokens) |tokens| tokens.gateway_url orelse "" else null;
    return metask_oauth_mod.modelGateway(stored) catch |err| {
        std.debug.print("error: Metask requires a valid gateway origin from the stored session or METASK_GATEWAY_URL; run `{s} login --provider metask`\n", .{command_name(allocator)});
        return err;
    };
}

/// Whether `<state root>/oauth/metask.json` holds a Metask session a start
/// can use (#499, #527): what the browser sign-in and the device code store.
pub fn metaskSessionStored(allocator: std.mem.Allocator, state_root: []const u8) bool {
    var session = provider_oauth_mod.Session.initHome(allocator, state_root, provider_ids_mod.Slug.lit("metask")) catch return false;
    defer session.deinit();
    return session.load() catch false;
}

/// Whether the registry this run builds knows `name` as a provider id or
/// alias. Unknown here means route resolution would refuse it too.
pub fn providerKnown(allocator: std.mem.Allocator, name: []const u8) bool {
    const host = buildProviderHost(allocator) orelse return true;
    defer host.destroy();
    return host.registry.find(name) != null;
}

/// `name`'s display name in the registry this run builds (`name` itself when
/// it names no provider there); in `arena`.
pub fn providerDisplayName(arena: std.mem.Allocator, name: []const u8) []const u8 {
    const host = buildProviderHost(arena) orelse return name;
    defer host.destroy();
    const profile = host.registry.find(name) orelse return name;
    return arena.dupe(u8, profile.display_name) catch name;
}

/// `name`'s display name when it is a subscription plan in the registry this
/// run builds (`ProviderProfile.subscription_plan`), else null; in `arena`.
pub fn subscriptionPlanName(arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
    const host = buildProviderHost(arena) orelse return null;
    defer host.destroy();
    const profile = host.registry.find(name) orelse return null;
    if (!profile.subscription_plan) return null;
    return arena.dupe(u8, profile.display_name) catch null;
}

/// Whether `name` (a provider id or alias, as `--provider` takes it) is
/// Metask in the registry this run builds.
pub fn providerIsMetask(allocator: std.mem.Allocator, name: []const u8) bool {
    const host = buildProviderHost(allocator) orelse return std.ascii.eqlIgnoreCase(name, "metask");
    defer host.destroy();
    const profile = host.registry.find(name) orelse return false;
    return profile.id.eqlText("metask");
}

pub fn shadowedLocalNotice(arena: std.mem.Allocator, local: presets_mod.LocalRoute) ?[]const u8 {
    switch (local) {
        .provider => |chosen| {
            if (providerIsMetask(arena, chosen.name)) return null;
            const name = providerDisplayName(arena, chosen.name);
            return std.fmt.allocPrint(arena, ".env configures {s}; the default is Metask. To use {s}: /model, or /logout", .{ name, name }) catch null;
        },
        .preset => |preset| {
            const route_label: []const u8 = label: {
                const host = buildProviderHost(arena) orelse break :label "";
                defer host.destroy();
                const resolved = (presets_mod.resolveLocal(arena, &host.registry, local) catch null) orelse break :label "";
                if (resolved.providerId().eqlText("metask")) return null;
                const route = switch (resolved) {
                    .resolved => |found| found.route,
                    .model_unchosen => break :label "",
                };
                if (route.provider_id.eqlText("metask")) return null;
                const provider_name = if (host.registry.findById(route.provider_id)) |profile| profile.display_name else route.provider_id.slice();
                break :label std.fmt.allocPrint(arena, " ({s} · {s})", .{ provider_name, route.request_model_id }) catch "";
            };
            return std.fmt.allocPrint(arena, ".env configures the preset {s}{s}; the default is Metask. To use it: /model, or /logout", .{ preset.name, route_label }) catch null;
        },
    }
}

/// `METASK_API_KEY` in `<state root>/.env`, for the historical path: it
/// counts as the environment variable only while the file chooses nothing
/// but Metask (#486, #748): its METACODES_PRESET when config.json defines it,
/// else its METACODES_PROVIDER. A file that says METACODES_PROVIDER=deepseek,
/// or names a DeepSeek preset, chose DeepSeek; a Metask key beside it is there
/// for when Metask is chosen (`--provider metask`, `/model`), and must not
/// sign the start in, take the legacy route, or outrank auth.json.
pub fn localSignInKey(allocator: std.mem.Allocator, local: *const state_env_mod.Loaded, presets: *const presets_mod.Facts) ?[]const u8 {
    const key = local.get(auth.METASK_API_KEY_ENV) orelse return null;
    switch (presets.local_preset) {
        .none => {},
        .found => |found| return if (localPresetOnMetask(allocator, presets, found.name)) key else null,
        .unknown => if (local.get(state_env_mod.provider_variable) == null) return null,
    }
    const named = local.get(state_env_mod.provider_variable) orelse return key;
    return if (providerIsMetask(allocator, named)) key else null;
}

pub fn localPresetOnMetask(allocator: std.mem.Allocator, presets: *const presets_mod.Facts, name: []const u8) bool {
    const selection = presets.selection(name) orelse return false;
    const host = buildProviderHost(allocator) orelse return false;
    defer host.destroy();
    const resolved = (presets_mod.resolveLocal(allocator, &host.registry, .{ .preset = .{ .name = name, .selection = selection.* } }) catch return false) orelse return false;
    return resolved.providerId().eqlText("metask");
}

/// An environment variable's value, with an empty one treated as unset.
pub fn nonEmptyEnv(name: [*:0]const u8) ?[]const u8 {
    const value = switch (@import("metacodes-internal").platform.paths.envInterned(std.mem.span(name))) {
        .value => |v| v,
        .table_full => |last| last orelse return null,
        .unset => return null,
    };
    return if (value.len == 0) null else value;
}

pub fn applyStartupOutcome(
    config: *types.Config,
    allocator: std.mem.Allocator,
    outcome: provider_startup.Outcome,
) void {
    switch (outcome) {
        .failure => |failure| failStartupRoute(allocator, failure),
        .route => |resolved| {
            var route = resolved;
            config.provider_kind = route.transport;
            if (!config.openai_protocol_explicit) config.openai_protocol = route.openai_protocol;
            // Ownership of the two strings transfers into Config; the display
            // name is not consumed here.
            config.base_url = route.endpoint_url;
            if (route.web_search_url) |url| {
                if (allocator.dupe(u8, route.request_model_id)) |model| {
                    config.web_search = .{ .url = url, .model = model };
                } else |_| allocator.free(url);
            }
            config.model = route.request_model_id;
            // The route *is* the model decision, so a stored Metask selection
            // must not overwrite it later in startup.
            config.model_explicit = true;
            config.auth_scheme = route.auth_scheme;
            config.dialect = route.dialect;
            const rendered = route.offer_id.render();
            config.selected_offer_id = allocator.dupe(u8, &rendered) catch null;
            config.resolved_provider_id = allocator.dupe(u8, route.provider_id.slice()) catch null;
            config.resolved_channel_id = route.channel_id;
            // A stored selection names no provider on the command line, so the
            // credential scope has to come from the route itself. Without this
            // the session would fall back to the Metask credential path for a
            // route that is not Metask.
            if (config.provider_profile == null) {
                config.provider_profile = config.resolved_provider_id;
            }
            alignOpenAiEndpoint(config, allocator);
            const protocol_id = sentProtocolId(route.protocol_id, route.transport, route.openai_protocol, config.openai_protocol);
            // Setup/doctor visibility: the selected region, protocol, and
            // endpoint are shown before any request is sent. The endpoint is a
            // channel base URL and carries no credential; the credential itself
            // is never printed or logged.
            @import("metacodes-internal").util.log.info(
                "provider",
                "route provider={s} channel={s} protocol={s} region={s} model={s} endpoint={s} offer={s}",
                .{
                    route.provider_id.slice(),
                    route.channel_id.slice(),
                    protocol_id,
                    route.region orelse "-",
                    route.request_model_id,
                    config.base_url orelse route.endpoint_url,
                    &rendered,
                },
            );
            if (config.verbose) {
                std.debug.print(
                    "provider route: {s}/{s} [{s}] region={s} model={s}\n  endpoint {s}\n  offer    {s}\n",
                    .{
                        route.provider_id.slice(),
                        route.channel_id.slice(),
                        protocol_id,
                        route.region orelse "-",
                        route.request_model_id,
                        config.base_url orelse route.endpoint_url,
                        &rendered,
                    },
                );
            }
            // Only `endpoint_url` and `request_model_id` transfer into Config;
            // everything else this route owns is consumed by the summary above
            // and freed here.
            allocator.free(route.display_name);
            if (route.region) |value| allocator.free(value);
            if (route.plan) |value| allocator.free(value);
        },
    }
}

pub const ExplicitProtocolStart = struct {
    requested_base_url: ?[]const u8,
    channel_named: bool,
};

pub fn applyExplicitOpenAiProtocol(config: *types.Config, allocator: std.mem.Allocator, start: ExplicitProtocolStart) ?[]const u8 {
    if (!config.openai_protocol_explicit or config.provider_kind == .openai) return null;
    const provider = config.resolved_provider_id orelse {
        if (config.provider_profile != null or config.provider_offer != null) return null;
        refuseWithoutOpenAiRoute(config.openai_protocol, provider_factory.routeEndpoint(config.provider_kind, config.openai_protocol, config.base_url), config.provider_kind);
    };
    if (providerIsMetask(allocator, provider)) return null;
    const host = buildProviderHost(allocator) orelse {
        std.debug.print("error: provider registry initialization failed\n", .{});
        platform_term.exitProcess(2);
    };
    defer host.destroy();
    const profile = host.registry.find(provider) orelse return null;
    const protocol = @tagName(config.openai_protocol);
    const spoken = wireName(config.provider_kind);
    const channel = openAiChannel(profile, config.openai_protocol) orelse
        refuseWithoutOpenAiRoute(config.openai_protocol, profile.display_name, config.provider_kind);
    if (start.channel_named) {
        std.debug.print("error: --channel or --offer chose the {s} route of {s}, and the OpenAI protocol {s} (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route. Drop one of them, or choose its OpenAI route: --channel {s}\n", .{ spoken, profile.display_name, protocol, channel.id.slice() });
        platform_term.exitProcess(2);
    }
    const outcome = provider_startup.resolve(allocator, &host.registry, .{
        .provider = provider,
        .channel = channel.id.slice(),
        .model = config.model,
        .base_url = start.requested_base_url,
    }) catch {
        std.debug.print("error: out of memory while resolving the provider route\n", .{});
        platform_term.exitProcess(2);
    };
    config.web_search = null;
    config.provider_offer = null;
    config.provider_channel = allocator.dupe(u8, channel.id.slice()) catch {
        std.debug.print("error: out of memory while resolving the provider route\n", .{});
        platform_term.exitProcess(2);
    };
    applyStartupOutcome(config, allocator, outcome);
    alignOpenAiEndpoint(config, allocator);
    return std.fmt.allocPrint(allocator, "the OpenAI protocol {s} moves {s} from its {s} route to its OpenAI route: {s}", .{ protocol, profile.display_name, spoken, config.base_url orelse "" }) catch null;
}

fn refuseWithoutOpenAiRoute(protocol: types.OpenAIProtocol, holder: []const u8, kind: types.ProviderKind) noreturn {
    std.debug.print("error: the OpenAI protocol {s} (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route, and {s} has none: its route speaks {s}. Drop the protocol, or choose a provider with an OpenAI route.\n", .{ @tagName(protocol), holder, wireName(kind) });
    platform_term.exitProcess(2);
}

fn openAiChannel(profile: *const provider_profile_mod.ProviderProfile, protocol: types.OpenAIProtocol) ?provider_profile_mod.ChannelDescriptor {
    const wanted: provider_profile_mod.Protocol.Wire = switch (protocol) {
        .chat_completions => .openai_chat,
        .responses => .openai_responses,
    };
    var any_openai: ?provider_profile_mod.ChannelDescriptor = null;
    for (profile.channels) |channel| for (channel.routes) |route| {
        const wire = route.protocol.wire() orelse continue;
        if (wire == wanted) return channel;
        if ((wire == .openai_chat or wire == .openai_responses) and any_openai == null) any_openai = channel;
    };
    return any_openai;
}

fn wireName(kind: types.ProviderKind) []const u8 {
    return switch (kind) {
        .anthropic => "Anthropic Messages",
        .gemini => "Gemini",
        .bedrock => "Bedrock Converse",
        .openai => "OpenAI",
    };
}

pub fn alignOpenAiEndpoint(config: *types.Config, allocator: std.mem.Allocator) void {
    if (!config.openai_protocol_explicit or config.provider_kind != .openai) return;
    const provider = config.resolved_provider_id orelse return;
    if (std.ascii.eqlIgnoreCase(provider, "metask")) return;
    const endpoint = config.base_url orelse return;
    const aligned = openAiWireEndpoint(allocator, endpoint, config.openai_protocol) catch {
        std.debug.print("error: out of memory while resolving the provider route\n", .{});
        platform_term.exitProcess(2);
    };
    config.base_url = aligned orelse return;
}

fn sentProtocolId(
    route_protocol_id: []const u8,
    transport: types.ProviderKind,
    route_protocol: types.OpenAIProtocol,
    sent_protocol: types.OpenAIProtocol,
) []const u8 {
    if (transport != .openai or sent_protocol == route_protocol) return route_protocol_id;
    return switch (sent_protocol) {
        .chat_completions => "openai_chat",
        .responses => "openai_responses",
    };
}

fn openAiWireEndpoint(allocator: std.mem.Allocator, endpoint: []const u8, protocol: types.OpenAIProtocol) !?[]const u8 {
    const tail_start = std.mem.indexOfAny(u8, endpoint, "?#") orelse endpoint.len;
    const url = std.mem.trimEnd(u8, endpoint[0..tail_start], "/");
    const tail = endpoint[tail_start..];
    const path: []const u8 = switch (protocol) {
        .chat_completions => "/chat/completions",
        .responses => "/responses",
    };
    if (std.mem.endsWith(u8, url, path)) return null;
    for ([_][]const u8{ "/chat/completions", "/responses" }) |suffix| {
        if (std.mem.endsWith(u8, url, suffix)) return try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ url[0 .. url.len - suffix.len], path, tail });
    }
    return null;
}

test "openAiWireEndpoint swaps the wire path in front of the query and fragment and leaves an address without one as before" {
    const a = std.testing.allocator;
    for ([_]struct { endpoint: []const u8, protocol: types.OpenAIProtocol, want: ?[]const u8 }{
        .{ .endpoint = "https://r.example/v1/chat/completions", .protocol = .responses, .want = "https://r.example/v1/responses" },
        .{ .endpoint = "https://r.example/v1/chat/completions/", .protocol = .responses, .want = "https://r.example/v1/responses" },
        .{ .endpoint = "https://r.example/v1/responses", .protocol = .chat_completions, .want = "https://r.example/v1/chat/completions" },
        .{ .endpoint = "https://r.example/v1/responses", .protocol = .responses, .want = null },
        .{ .endpoint = "https://r.example/v1", .protocol = .responses, .want = null },
        .{ .endpoint = "https://r.example/openai/deployments/d/chat/completions?api-version=2024-10-21", .protocol = .responses, .want = "https://r.example/openai/deployments/d/responses?api-version=2024-10-21" },
        .{ .endpoint = "https://r.example/openai/deployments/d/responses?api-version=2024-10-21", .protocol = .chat_completions, .want = "https://r.example/openai/deployments/d/chat/completions?api-version=2024-10-21" },
        .{ .endpoint = "https://r.example/openai/deployments/d/chat/completions?api-version=2024-10-21&user=a", .protocol = .responses, .want = "https://r.example/openai/deployments/d/responses?api-version=2024-10-21&user=a" },
        .{ .endpoint = "https://r.example/openai/deployments/d/chat/completions?user=a&api-version=2024-10-21", .protocol = .responses, .want = "https://r.example/openai/deployments/d/responses?user=a&api-version=2024-10-21" },
        .{ .endpoint = "https://r.example/openai/deployments/d/chat/completions/?api-version=2024-10-21", .protocol = .responses, .want = "https://r.example/openai/deployments/d/responses?api-version=2024-10-21" },
        .{ .endpoint = "https://r.example/v1/chat/completions?api-version=2024-10-21#top", .protocol = .responses, .want = "https://r.example/v1/responses?api-version=2024-10-21#top" },
        .{ .endpoint = "https://r.example/v1/responses?api-version=2024-10-21", .protocol = .responses, .want = null },
        .{ .endpoint = "https://r.example/v1?next=/chat/completions", .protocol = .responses, .want = null },
    }) |case| {
        const got = try openAiWireEndpoint(a, case.endpoint, case.protocol);
        defer if (got) |value| a.free(value);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, got orelse return error.TestExpectedEndpoint);
        } else try std.testing.expect(got == null);
    }
}

test "sentProtocolId names the OpenAI wire the request uses when an explicit protocol moved it off the route's own" {
    try std.testing.expectEqualStrings("openai_responses", sentProtocolId("openai_chat", .openai, .chat_completions, .responses));
    try std.testing.expectEqualStrings("openai_chat", sentProtocolId("openai_responses", .openai, .responses, .chat_completions));
    try std.testing.expectEqualStrings("relay_openai", sentProtocolId("relay_openai", .openai, .chat_completions, .chat_completions));
    try std.testing.expectEqualStrings("anthropic_messages", sentProtocolId("anthropic_messages", .anthropic, .chat_completions, .responses));
}

pub fn inferProviderKind(model: []const u8) types.ProviderKind {
    if (model_name.startsWithIgnoreCase(model, "gpt") or
        model_name.startsWithIgnoreCase(model, "o1") or
        model_name.startsWithIgnoreCase(model, "o3"))
    {
        return .openai;
    }
    if (model_name.startsWithIgnoreCase(model, "gemini")) return .gemini;
    return .anthropic;
}

test "inferProviderKind:model 前缀选 provider 协议" {
    try std.testing.expectEqual(types.ProviderKind.openai, inferProviderKind("gpt-4o"));
    try std.testing.expectEqual(types.ProviderKind.openai, inferProviderKind("gpt-4o-mini"));
    try std.testing.expectEqual(types.ProviderKind.openai, inferProviderKind("o1-preview"));
    try std.testing.expectEqual(types.ProviderKind.openai, inferProviderKind("o3-mini"));
    try std.testing.expectEqual(types.ProviderKind.gemini, inferProviderKind("gemini-2.5-flash"));
    try std.testing.expectEqual(types.ProviderKind.gemini, inferProviderKind("gemini-2.5-pro"));
    try std.testing.expectEqual(types.ProviderKind.anthropic, inferProviderKind("claude-sonnet-4-20250514"));
    try std.testing.expectEqual(types.ProviderKind.anthropic, inferProviderKind("claude-opus-4-1"));
}

fn storedLoginRouteIsMetask(config: types.Config) bool {
    if (config.provider_profile) |name| {
        if (config.resolved_provider_id) |resolved| return std.mem.eql(u8, resolved, "metask");
        return std.ascii.eqlIgnoreCase(name, "metask");
    }
    if (config.metask_oauth_selected) return true;
    return config.provider_kind == .anthropic;
}

pub fn applyStoredLoginSelection(allocator: std.mem.Allocator, config: *types.Config) !void {
    _ = try applyStoredLoginSelectionSource(allocator, config);
}

pub fn applyStoredLoginSelectionSource(allocator: std.mem.Allocator, config: *types.Config) !bool {
    if (!storedLoginRouteIsMetask(config.*)) return false;
    var stored = auth.loadDefault(allocator, config.state_root) catch |err| switch (err) {
        error.NotFound, error.NoHome => return false,
        else => return err,
    };
    defer stored.deinit(allocator);
    var applied_from_stored = false;
    if (!config.model_explicit) {
        if (stored.selected_model) |m| {
            config.model = try allocator.dupe(u8, m);
            config.model_explicit = true;
            applied_from_stored = true;
        }
    }
    if (config.reasoning_effort == null and config.provider_offer == null) {
        if (stored.selected_model) |m| {
            if (std.mem.eql(u8, config.model, m)) {
                config.reasoning_effort = stored.reasoning_effort;
            }
        }
    }
    return applied_from_stored;
}

pub const MetaskSessionError = provider_oauth_mod.OAuthError || error{NoSession};

pub fn resolveMetaskBearer(session: *provider_oauth_mod.Session, io: std.Io) MetaskSessionError![]u8 {
    if (session.tokens == null) return error.NoSession;
    return oauth_exchange_mod.metaskAccessToken(session, io, @import("metacodes-internal").util.time.nowUnix(), oauth_exchange_mod.EXCHANGE_TIMEOUT_MS);
}

/// `--check-providers`: validate the configuration and print every route it
/// produces, without any network I/O. This is the dry run — it answers "would
/// this definition work?" before a request is ever built.
pub fn checkProviders(allocator: std.mem.Allocator) u8 {
    // Built the same way a session builds it, so the dry run cannot describe a
    // different set of routes than the one a session will actually get.
    const host = provider_host.Host.create(allocator) catch {
        std.debug.print("error: provider registry initialization failed\n", .{});
        return 2;
    };
    defer host.destroy();

    var status: u8 = 0;
    var store = provider_config_store.Store.initHome(allocator, hostRoot()) catch null;
    defer if (store) |*value| value.deinit();

    if (store) |*value| {
        if (value.readText()) |text| {
            defer allocator.free(text);
            // Reported individually rather than swallowed: the whole point of a
            // dry run is to say which definition is wrong.
            host.adoptCustomProvidersLenient(text) catch |err| {
                std.debug.print("custom_providers: INVALID ({s})\n", .{@errorName(err)});
                status = 2;
            };
            for (host.skippedCustomProviders()) |skipped| {
                std.debug.print("custom_providers.{s}: INVALID ({s})\n", .{ skipped.name, @errorName(skipped.err) });
                status = 2;
            }
            host.ingestConfiguredCatalogs(text) catch |err| {
                std.debug.print("provider_catalogs: NOT INGESTED ({s})\n", .{@errorName(err)});
                status = 2;
            };
            var shadowed_buf: [256]u8 = undefined;
            if (host.shadowedNotice(&shadowed_buf)) |notice| std.debug.print("note: {s}\n", .{notice});
            if (value.load()) |loaded| {
                var document = loaded;
                defer document.deinit();
                host.applyProviderConfiguration(&document) catch |err| {
                    std.debug.print("providers: NOT APPLIED ({s})\n", .{@errorName(err)});
                    status = 2;
                };
            } else |err| {
                std.debug.print("config: unparseable ({s})\n", .{@errorName(err)});
                status = 2;
            }
        } else |err| {
            std.debug.print("config: unreadable ({s})\n", .{@errorName(err)});
            status = 2;
        }
    }

    const catalog = host.kernel.catalogSnapshot();
    for (catalog.items()) |item| {
        const rendered = item.offer_id.render();
        std.debug.print("{s}/{s} [{s}] model={s}\n  endpoint {s}\n  offer    {s}\n", .{
            item.provider_id.slice(),
            item.channel_id.slice(),
            item.protocol,
            item.request_model_id,
            item.endpoint_ref,
            &rendered,
        });
        if (item.limits.context_window) |window| {
            std.debug.print("  context  {d}\n", .{window});
        } else {
            std.debug.print("  context  unknown (admission fails closed)\n", .{});
        }
        if (item.quote.priced()) |price| {
            std.debug.print("  price    {s} {s}{s}\n", .{
                price.currency.slice(),
                switch (price.billing_unit) {
                    .per_million_tokens => "per 1M tokens",
                    .per_thousand_tokens => "per 1K tokens",
                    .per_token => "per token",
                    .per_request => "per request",
                    .provider_defined => "provider-defined unit",
                },
                if (price.estimated) " (estimated)" else "",
            });
        } else {
            std.debug.print("  price    unknown\n", .{});
        }
    }
    std.debug.print("{d} route(s); no request was made.\n", .{catalog.items().len});
    return status;
}

test "applyStoredLoginSelection keeps stored effort only when active model matches selected_model without provider_offer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "auth.json",
        .data = "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"high\"}",
    });

    var different_explicit_cfg = types.Config{
        .state_root = root,
        .model = "gemini-3.8-flash",
        .model_explicit = true,
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(std.testing.allocator, &different_explicit_cfg);
    try std.testing.expectEqualStrings("gemini-3.8-flash", different_explicit_cfg.model);
    try std.testing.expect(different_explicit_cfg.reasoning_effort == null);

    var same_model_explicit_cfg = types.Config{
        .state_root = root,
        .model = "hy4-flash",
        .model_explicit = true,
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(std.testing.allocator, &same_model_explicit_cfg);
    try std.testing.expectEqualStrings("hy4-flash", same_model_explicit_cfg.model);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .high), same_model_explicit_cfg.reasoning_effort);

    var pinned_offer_cfg = types.Config{
        .state_root = root,
        .model = "hy4-flash",
        .model_explicit = true,
        .provider_offer = "offer-pinned",
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(std.testing.allocator, &pinned_offer_cfg);
    try std.testing.expectEqualStrings("hy4-flash", pinned_offer_cfg.model);
    try std.testing.expect(pinned_offer_cfg.reasoning_effort == null);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var default_cfg = types.Config{
        .state_root = root,
        .model_explicit = false,
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(arena_state.allocator(), &default_cfg);
    try std.testing.expect(default_cfg.model_explicit);
    try std.testing.expectEqualStrings("hy4-flash", default_cfg.model);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .high), default_cfg.reasoning_effort);
}

test "applyStoredLoginSelection skips inferred non-Metask routes and requires byte-exact model match" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "auth.json",
        .data = "{\"selected_model\":\"gpt-5.3-codex\",\"reasoning_effort\":\"max\"}",
    });

    var direct_openai_cfg = types.Config{
        .state_root = root,
        .provider_kind = .openai,
        .model = "gpt-5.3-codex",
        .model_explicit = true,
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(std.testing.allocator, &direct_openai_cfg);
    try std.testing.expect(direct_openai_cfg.reasoning_effort == null);

    var metask_chat_cfg = types.Config{
        .state_root = root,
        .provider_profile = "metask",
        .resolved_provider_id = "metask",
        .provider_kind = .openai,
        .model = "gpt-5.3-codex",
        .model_explicit = true,
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(std.testing.allocator, &metask_chat_cfg);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .max), metask_chat_cfg.reasoning_effort);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "auth.json",
        .data = "{\"selected_model\":\"gemini-2.5-pro\",\"reasoning_effort\":\"max\"}",
    });
    var direct_gemini_cfg = types.Config{
        .state_root = root,
        .provider_kind = .gemini,
        .model = "gemini-2.5-pro",
        .model_explicit = true,
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(std.testing.allocator, &direct_gemini_cfg);
    try std.testing.expect(direct_gemini_cfg.reasoning_effort == null);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "auth.json",
        .data = "{\"selected_model\":\"DeepSeek-V4.1-Flash-1017\",\"reasoning_effort\":\"max\"}",
    });
    var wrong_case_cfg = types.Config{
        .state_root = root,
        .provider_kind = .anthropic,
        .model = "deepseek-v4.1-flash-1017",
        .model_explicit = true,
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(std.testing.allocator, &wrong_case_cfg);
    try std.testing.expect(wrong_case_cfg.reasoning_effort == null);

    var exact_case_cfg = types.Config{
        .state_root = root,
        .provider_kind = .anthropic,
        .model = "DeepSeek-V4.1-Flash-1017",
        .model_explicit = true,
        .reasoning_effort = null,
    };
    try applyStoredLoginSelection(std.testing.allocator, &exact_case_cfg);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .max), exact_case_cfg.reasoning_effort);
}

test "applyStoredLoginSelectionSource distinguishes stored auth selection from explicit model" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "auth.json",
        .data = "{\"selected_model\":\"DeepSeek-V4.1-Flash-1017\",\"reasoning_effort\":\"high\"}",
    });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var stored_cfg = types.Config{
        .state_root = root,
        .model_explicit = false,
        .reasoning_effort = null,
    };
    const from_stored = try applyStoredLoginSelectionSource(arena_state.allocator(), &stored_cfg);
    try std.testing.expect(from_stored);
    try std.testing.expect(stored_cfg.model_explicit);
    try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1017", stored_cfg.model);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .high), stored_cfg.reasoning_effort);

    var explicit_cfg = types.Config{
        .state_root = root,
        .model = "DeepSeek-V4.1-Flash-1017",
        .model_explicit = true,
        .reasoning_effort = null,
    };
    const from_explicit = try applyStoredLoginSelectionSource(arena_state.allocator(), &explicit_cfg);
    try std.testing.expect(!from_explicit);
    try std.testing.expect(explicit_cfg.model_explicit);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .high), explicit_cfg.reasoning_effort);

    try std.testing.expect(ModelSource.explicit.isExplicit());
    try std.testing.expect(ModelSource.preset.isExplicit());
    try std.testing.expect(!ModelSource.stored_login.isExplicit());
    try std.testing.expect(!ModelSource.stored_default.isExplicit());
    try std.testing.expect(ModelSource.stored_login.isStored());
    try std.testing.expect(ModelSource.stored_default.isStored());
    try std.testing.expect(!ModelSource.explicit.isStored());
    try std.testing.expect(!ModelSource.listed_default.isStored());
}

test "evaluateMetaskModel handles same-family replacement, effort preserve/fallback, version non-replacement, and dedupe" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const gw = "http://127.0.0.1:9000";

    const live_with_effort =
        "{\"object\":\"list\",\"data\":[{" ++
        "\"id\":\"DeepSeek-V4.1-Flash-1214\"," ++
        "\"capabilities\":{\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\"],\"default_effort\":\"medium\"}}" ++
        "},{" ++
        "\"id\":\"claude-haiku-4-5\"" ++
        "},{" ++
        "\"id\":\"glm-5.4\"" ++
        "}]}";

    switch (evaluateMetaskModel(a, gw, live_with_effort, .messages_and_chat, "DeepSeek-V4.1-Flash-1017", .high)) {
        .replaced => |rep| {
            try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", rep.model);
            try std.testing.expectEqual(@as(?types.ReasoningEffort, .high), rep.effort);
        },
        else => return error.TestUnexpectedResult,
    }

    switch (evaluateMetaskModel(a, gw, live_with_effort, .messages_and_chat, "DeepSeek-V4.1-Flash-1017", .xhigh)) {
        .replaced => |rep| {
            try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", rep.model);
            try std.testing.expectEqual(@as(?types.ReasoningEffort, .medium), rep.effort);
        },
        else => return error.TestUnexpectedResult,
    }

    switch (evaluateMetaskModel(a, gw, live_with_effort, .messages_and_chat, "claude-haiku-4-5-20251001", .high)) {
        .replaced => |rep| {
            try std.testing.expectEqualStrings("claude-haiku-4-5", rep.model);
            try std.testing.expectEqual(@as(?types.ReasoningEffort, null), rep.effort);
        },
        else => return error.TestUnexpectedResult,
    }

    try std.testing.expectEqual(
        MetaskModelStatus.retired_no_replacement,
        evaluateMetaskModel(a, gw, live_with_effort, .messages_and_chat, "glm-5.3", .high),
    );
    try std.testing.expectEqual(
        MetaskModelStatus.listed,
        evaluateMetaskModel(a, gw, live_with_effort, .messages_and_chat, "DeepSeek-V4.1-Flash-1214", .high),
    );

    var dedupe: ModelWarnDedupe = .{};
    try std.testing.expect(dedupe.first(a, "glm-5.3"));
    try std.testing.expect(!dedupe.first(a, "glm-5.3"));
    try std.testing.expect(dedupe.first(a, "DeepSeek-V4.1-Flash-1017"));
}

test "lookInMetask resolves retired global_selection via kept cache and ignores truncated pagination" {
    const net = @import("metacodes-internal").platform.net;
    const Server = struct {
        listener: net.Socket,
        answers: []const []const u8,

        fn run(self: *@This()) void {
            for (self.answers) |reply| {
                const conn = net.acceptConn(self.listener) orelse return;
                defer net.closeSocket(conn);
                var req_buf: [2048]u8 = undefined;
                var total: usize = 0;
                while (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") == null and total < req_buf.len) {
                    const n = net.recv(conn, req_buf[total..]);
                    if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
                    if (n <= 0) break;
                    total += @intCast(n);
                }
                var sent: usize = 0;
                while (sent < reply.len) {
                    const n = net.send(conn, reply[sent..]);
                    if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
                    if (n <= 0) break;
                    sent += @intCast(n);
                }
            }
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_kept = "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1017\"}]}";
    const live_replaced =
        "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1214\"," ++
        "\"capabilities\":{\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\"],\"default_effort\":\"medium\"}}}]}";
    const live_no_family = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5.4\"}]}";
    const page_one_trunc = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5.4\"}],\"has_more\":true,\"last_id\":\"glm-5.4\"}";

    const ok_replaced = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ live_replaced.len, live_replaced });
    const ok_no_family = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ live_no_family.len, live_no_family });
    const ok_trunc = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ page_one_trunc.len, page_one_trunc });
    const err_500 = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

    const bound = try net.listenLoopback(0, 8);
    defer net.closeSocket(bound.sock);
    var server = Server{ .listener = bound.sock, .answers = &.{ ok_replaced, ok_no_family, ok_trunc, err_500 } };
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer thread.join();
    errdefer for (server.answers) |_| {
        if (net.connectLoopback(bound.port)) |conn| net.closeSocket(conn) else |_| {}
    };

    const gw = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{bound.port});
    const token_json = try std.fmt.allocPrint(
        a,
        "{{\"access_token\":\"at-look\",\"refresh_token\":\"rt-look\",\"token_type\":\"bearer\",\"expires_in\":3600,\"gateway_url\":\"{s}\",\"models_url\":\"{s}/v1/models\"}}",
        .{ gw, gw },
    );
    try @import("metacodes-internal").api.provider_login.importTokenResponse(std.testing.allocator, root, provider_ids_mod.Slug.lit("metask"), token_json, null, null);
    metask_listing.keep(std.testing.allocator, root, .{ .session = .{ .gateway = gw, .bearer = "" } }, old_kept);

    const seed_host = buildProviderHost(a) orelse return error.TestUnexpectedResult;
    defer seed_host.destroy();
    try seed_host.ingestMetask(gw, old_kept, .messages_and_chat);
    const old_offer = for (seed_host.kernel.catalogSnapshot().items()) |*offer| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, "DeepSeek-V4.1-Flash-1017")) break offer;
    } else return error.TestUnexpectedResult;
    var selection = provider_selection.RuntimeSelection.pinned(old_offer.offer_id, old_offer.offer_revision, .global);
    try selection.controls.set("reasoning_effort", try provider_controls.Value.fromText("xhigh"));

    var io_rt = @import("metacodes-internal").platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();
    var session_slot: ?provider_oauth_mod.Session = null;
    defer if (session_slot) |*s| s.deinit();
    const search: MetaskSearch = .{ .io = io_rt.io(), .gpa = std.testing.allocator, .session = &session_slot };

    {
        const host = buildProviderHost(a) orelse return error.TestUnexpectedResult;
        defer host.destroy();
        switch (lookInMetask(a, host, root, selection, search)) {
            .retired_replaced => |rep| {
                try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1017", rep.old_model);
                try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", rep.new_model);
                try std.testing.expectEqual(@as(?types.ReasoningEffort, .medium), rep.effort);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    {
        const host = buildProviderHost(a) orelse return error.TestUnexpectedResult;
        defer host.destroy();
        switch (lookInMetask(a, host, root, selection, search)) {
            .retired_unreplaced => |unrep| {
                try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1017", unrep.old_model);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    {
        const host = buildProviderHost(a) orelse return error.TestUnexpectedResult;
        defer host.destroy();
        switch (lookInMetask(a, host, root, selection, search)) {
            .found => |list| {
                try std.testing.expect(!list.live);
                try std.testing.expect(!list.complete);
            },
            else => return error.TestUnexpectedResult,
        }
    }
}
