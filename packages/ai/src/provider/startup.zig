//! Startup route resolution (issue #16, delivery slice P0 — CLI/bootstrap).
//!
//! Turns `--provider/--channel/--offer/--model/--base-url` into one concrete
//! route by consulting the provider registry, replacing `main.zig`'s
//! `inferProviderKind` model-name guessing for every session that names a
//! provider. Sessions that name none keep the historical path untouched.
//!
//! The returned route owns its strings, so the registry and catalog used to
//! produce it can be torn down immediately — a process-lifetime catalog is a
//! P1 concern (live refresh), not a bootstrap requirement.
//!
//! `auth_scheme` borrows header-name literals from the profile. Built-in
//! profiles are comptime data and live forever; a runtime-registered profile
//! must outlive the route, which the registry ownership rules already require.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const ids = @import("ids.zig");
const offer_mod = @import("offer.zig");
const profile_mod = @import("profile.zig");
const credential = @import("credential.zig");
const registry_mod = @import("registry.zig");
const selection_mod = @import("selection.zig");

pub const Slug = ids.Slug;
pub const OfferId = ids.OfferId;
pub const ProviderRegistry = registry_mod.ProviderRegistry;
pub const clear_model_env_cmd: []const u8 = if (builtin.os.tag == .windows)
    "Remove-Item Env:METACODES_MODEL"
else
    "unset METACODES_MODEL";

pub const StartupRequest = struct {
    /// Provider id or configuration alias. Null keeps the legacy path.
    provider: ?[]const u8 = null,
    channel: ?[]const u8 = null,
    /// Exact offer id (`offer-…`), which pins a route with no ambiguity.
    offer_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// Explicit `--base-url`; validated against the profile/route policy.
    base_url: ?[]const u8 = null,
    key_region: ?[]const u8 = null,
    require_listed_model: bool = false,
    model_from_env: bool = false,
};

pub const StartupRoute = struct {
    allocator: std.mem.Allocator,
    provider_id: Slug,
    channel_id: Slug,
    offer_id: OfferId,
    transport: types.ProviderKind,
    openai_protocol: types.OpenAIProtocol,
    protocol_id: []const u8,
    /// Owned.
    endpoint_url: []u8,
    /// Owned.
    web_search_url: ?[]u8,
    /// Owned. Exactly what goes on the wire.
    request_model_id: []u8,
    /// Owned. Display identity only.
    display_name: []u8,
    /// Owned. Region and plan of the selected channel, shown in setup output
    /// before any request is sent. Null when the channel declares none.
    region: ?[]u8,
    plan: ?[]u8,
    auth_scheme: credential.AuthScheme,
    /// The vendor dialect the route and the bound model declare; empty infers
    /// it from the model name at the transport.
    dialect: profile_mod.DialectDeclaration,
    limits: offer_mod.EffectiveLimits,
    capabilities: offer_mod.CapabilityMatrix,
    /// True when the model was supplied by the user and is not in the
    /// profile's declared inventory: the route is real, the metadata unknown.
    model_from_user: bool,

    pub fn deinit(self: *StartupRoute) void {
        self.allocator.free(self.endpoint_url);
        if (self.web_search_url) |value| self.allocator.free(value);
        self.allocator.free(self.request_model_id);
        self.allocator.free(self.display_name);
        if (self.region) |value| self.allocator.free(value);
        if (self.plan) |value| self.allocator.free(value);
        self.* = undefined;
    }
};

pub const Failure = union(enum) {
    unknown_provider: []const u8,
    unknown_channel: []const u8,
    unknown_offer: []const u8,
    /// `--offer` and `--channel` name different routes. Silently honouring one
    /// would ignore an explicit user instruction.
    offer_channel_conflict: struct { offer_channel: Slug, requested_channel: Slug },
    /// The model matches several routes; the samples say which.
    ambiguous_model: selection_mod.Ambiguity,
    endpoint_rejected: profile_mod.EndpointError,
    /// The offer's protocol has no built-in transport (a custom protocol needs
    /// a registered adapter). Reported instead of quietly falling back.
    unsupported_protocol: []const u8,
    /// A stored selection no longer resolves against the current catalog.
    unresolved_selection: selection_mod.SelectionTarget,
    incompatible_model: struct {
        provider_id: Slug,
        channel_id: ?Slug,
        model: []const u8,
        from_env: bool = false,
    },
    model_unchosen: Slug,
    no_route,

    /// One line the CLI can print verbatim. Caller frees.
    pub fn message(self: Failure, allocator: std.mem.Allocator) ![]u8 {
        return switch (self) {
            .unknown_provider => |name| std.fmt.allocPrint(
                allocator,
                "unknown provider '{s}'; run with a registered provider id or alias",
                .{name},
            ),
            .unknown_channel => |name| std.fmt.allocPrint(
                allocator,
                "unknown channel '{s}' for the selected provider",
                .{name},
            ),
            .unknown_offer => |name| std.fmt.allocPrint(
                allocator,
                "offer '{s}' is not in the current catalog",
                .{name},
            ),
            .offer_channel_conflict => |conflict| std.fmt.allocPrint(
                allocator,
                "--offer names a route on channel '{s}' but --channel says '{s}'; drop one",
                .{ conflict.offer_channel.slice(), conflict.requested_channel.slice() },
            ),
            .ambiguous_model => |ambiguity| blk: {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try out.appendSlice(allocator, "model matches several routes; select one with --channel or --offer:");
                for (ambiguity.samplesSlice()) |sample| {
                    const text = try std.fmt.allocPrint(allocator, "\n  {s}/{s} [{s}] {s}", .{
                        sample.provider_id.slice(),
                        sample.channel_id.slice(),
                        sample.protocol,
                        &sample.offer_id.render(),
                    });
                    defer allocator.free(text);
                    try out.appendSlice(allocator, text);
                }
                break :blk out.toOwnedSlice(allocator);
            },
            .unsupported_protocol => |protocol| std.fmt.allocPrint(
                allocator,
                "protocol '{s}' has no built-in transport; register an adapter for it",
                .{protocol},
            ),
            .endpoint_rejected => |err| std.fmt.allocPrint(
                allocator,
                "the --base-url override is not valid for this provider route: {s}",
                .{endpointErrorText(err)},
            ),
            .unresolved_selection => |target| switch (target) {
                .pinned_offer => |pin| std.fmt.allocPrint(
                    allocator,
                    "the stored selection pins offer {s}, which the current catalog does not " ++
                        "offer; pass --provider <id> --model <id> to choose another route, or clear " ++
                        "\"global_selection\" in <state root>/config.json",
                    .{&pin.offer_id.render()},
                ),
                .auto_route => |route| std.fmt.allocPrint(
                    allocator,
                    "the stored selection '{s}' matches no route the current catalog allows; " ++
                        "pass --provider <id> --model <id> to choose another route, or clear " ++
                        "\"global_selection\" in <state root>/config.json",
                    .{route.selector.slice()},
                ),
            },
            .incompatible_model => |info| blk: {
                const route_label = if (info.channel_id) |ch|
                    if (!ch.eqlText("default"))
                        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ info.provider_id.slice(), ch.slice() })
                    else
                        try allocator.dupe(u8, info.provider_id.slice())
                else
                    try allocator.dupe(u8, info.provider_id.slice());
                defer allocator.free(route_label);
                break :blk if (info.from_env)
                    std.fmt.allocPrint(
                        allocator,
                        "METACODES_MODEL='{s}' from your shell environment is not available on the stored default route ({s}); run `{s}` to use the stored default (and remove it from your shell startup config if set there), pass --model <id> to override it for this run, pass --provider <id> --model {s} to choose another route, or choose a model with /model",
                        .{ info.model, route_label, clear_model_env_cmd, info.model },
                    )
                else
                    std.fmt.allocPrint(
                        allocator,
                        "model '{s}' is not available on the stored default route ({s}); pass --provider <id> --model {s} to choose another route, or choose a model with /model",
                        .{ info.model, route_label, info.model },
                    );
            },
            .model_unchosen => |provider| std.fmt.allocPrint(
                allocator,
                "no model is chosen for {s} and its model list is not available; pass --model or choose one with /model",
                .{provider.slice()},
            ),
            .no_route => allocator.dupe(u8, "the selected provider exposes no usable route"),
        };
    }
};

fn endpointErrorText(err: profile_mod.EndpointError) []const u8 {
    return switch (err) {
        error.MalformedEndpoint => "the URL format is invalid; use a complete http:// or https:// URL with a host name",
        error.EndpointBufferTooSmall => "the URL is too long; shorten the endpoint URL",
        error.InsecureEndpoint => "plain http:// is only allowed for loopback hosts (127.0.0.1, ::1, localhost); use https://",
        error.CredentialInEndpoint => "do not embed a username or password in the URL; pass credentials via --api-key or an environment variable",
        error.EncodedEndpointComponent => "percent-encoded characters in the host or path are not allowed; write the literal endpoint URL",
        error.HostNotAllowed => "this host is not allowed for the selected provider route; check --provider/--channel or use a custom provider",
        error.ForbiddenEndpointPath => "this URL path is not allowed for the selected provider route; check the provider's endpoint path or --channel",
        error.MissingRequiredEndpointPath => "the URL is missing a path segment required by the selected provider route; check the endpoint path or --channel",
        error.ProtocolNotSupportedByChannel => "the selected channel does not serve this protocol; choose another --channel or --provider",
    };
}

pub const Outcome = union(enum) {
    route: StartupRoute,
    failure: Failure,
};

pub const ResolveError = error{OutOfMemory};

const OwnError = ResolveError || error{UnsupportedProtocolTransport};

/// Resolve one startup route.
///
/// Order of specificity: an explicit `--offer` pins exactly; otherwise the
/// provider (plus optional channel) narrows the catalog and the model selects
/// within it. A model the profile does not declare still routes — with unknown
/// metadata — because proxies legitimately accept private model names.
pub fn resolve(
    allocator: std.mem.Allocator,
    registry: *const ProviderRegistry,
    request: StartupRequest,
) ResolveError!Outcome {
    const provider_name = request.provider orelse {
        // An offer id already names its route. Demanding `--provider` beside it
        // would make a persisted pin — which stores only the offer — unusable
        // on its own, so the owner is looked up and the normal path re-entered
        // with every other flag (including `--base-url`) still validated.
        const text = request.offer_id orelse return .{ .failure = .no_route };
        var owner = (try ownerOfOffer(allocator, registry, text)) orelse
            return .{ .failure = .{ .unknown_offer = text } };
        var narrowed = request;
        narrowed.provider = owner.slice();
        return resolve(allocator, registry, narrowed);
    };
    const profile = registry.find(provider_name) orelse
        return .{ .failure = .{ .unknown_provider = provider_name } };
    const default_channel = profile.defaultChannelIn(if (request.channel == null and request.base_url == null) request.key_region else null);

    var channel_filter: ?Slug = null;
    if (request.channel) |name| {
        const parsed = Slug.parse(name) catch
            return .{ .failure = .{ .unknown_channel = name } };
        if (profile.channel(parsed) == null)
            return .{ .failure = .{ .unknown_channel = name } };
        channel_filter = parsed;
    }

    var overrides: [1]registry_mod.EndpointOverride = undefined;
    var override_slice: []const registry_mod.EndpointOverride = &.{};
    if (request.base_url) |url| {
        // With no channel named, the override belongs to one channel: the one
        // whose routes can serve it. Applied to every channel, a URL that fits
        // one wire failed the whole catalog on another wire's path rule (Z.AI's
        // `.../api/anthropic` refused for lacking the OpenAI wire's `/coding/`).
        if (channel_filter == null and profile.channels.len > 1) {
            channel_filter = switch (overrideChannel(profile, url)) {
                .channel => |id| id,
                .rejected => |err| return .{ .failure = .{ .endpoint_rejected = err } },
            };
        }
        overrides[0] = .{
            .provider_id = profile.id,
            .channel_id = channel_filter,
            .base_url = url,
        };
        override_slice = overrides[0..1];
    }

    var catalog = registry.buildCatalog(allocator, .{
        .only_provider = profile.id,
        .endpoint_overrides = override_slice,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IncomparableTokenUnits => return .{ .failure = .no_route },
        else => return .{ .failure = .{ .endpoint_rejected = @errorCast(err) } },
    };
    defer catalog.deinit();

    if (request.offer_id) |text| {
        const parsed = OfferId.parse(text) catch
            return .{ .failure = .{ .unknown_offer = text } };
        const found = catalog.find(parsed) orelse
            return .{ .failure = .{ .unknown_offer = text } };
        if (channel_filter) |wanted| {
            if (!found.channel_id.eql(wanted)) return .{ .failure = .{ .offer_channel_conflict = .{
                .offer_channel = found.channel_id,
                .requested_channel = wanted,
            } } };
        }
        return ownOrFail(allocator, &catalog, profile, found, false);
    }

    if (request.model) |model| {
        var matches: usize = 0;
        var only: ?*const offer_mod.ModelOffer = null;
        var ambiguity = selection_mod.Ambiguity{ .match_count = 0 };
        for (catalog.items()) |*candidate| {
            if (channel_filter) |wanted| {
                if (!candidate.channel_id.eql(wanted)) continue;
            }
            if (!registry_mod.matchesSelector(candidate.*, model)) continue;
            matches += 1;
            ambiguity.match_count +|= 1;
            if (ambiguity.sample_len < selection_mod.MAX_AMBIGUITY_SAMPLES) {
                ambiguity.samples[ambiguity.sample_len] = .{
                    .offer_id = candidate.offer_id,
                    .provider_id = candidate.provider_id,
                    .channel_id = candidate.channel_id,
                    .protocol = candidate.protocol,
                };
                ambiguity.sample_len += 1;
            }
            if (only == null) only = candidate;
        }
        if (matches == 1) return ownOrFail(allocator, &catalog, profile, only.?, false);
        if (matches > 1) {
            // A listed model on several channels takes the profile's declared
            // default channel: the rule a bare `--provider` and an unlisted
            // model already follow. Only a choice the default channel cannot
            // settle (two wires there) is still reported instead of guessed.
            if (channel_filter == null) {
                if (onDefaultChannel(&catalog, default_channel, model)) |chosen| return ownOrFail(allocator, &catalog, profile, chosen, false);
            }
            if (metaskMessagesOffer(&catalog, profile, model, channel_filter)) |chosen| return ownOrFail(allocator, &catalog, profile, chosen, false);
            return .{ .failure = .{ .ambiguous_model = ambiguity } };
        }
        if (request.require_listed_model) {
            return .{ .failure = .{ .incompatible_model = .{
                .provider_id = profile.id,
                .channel_id = channel_filter orelse if (default_channel) |descriptor| descriptor.id else null,
                .model = model,
                .from_env = request.model_from_env,
            } } };
        }
        // Unlisted model: keep the user's exact string on a declared channel.
        const base = baseOffer(&catalog, default_channel, channel_filter) orelse
            return .{ .failure = .no_route };
        const owned = try ownOrFail(allocator, &catalog, profile, base, true);
        if (owned == .failure) return owned;
        var route = owned.route;
        if (route.web_search_url) |value| allocator.free(value);
        route.web_search_url = null;
        allocator.free(route.request_model_id);
        route.request_model_id = try allocator.dupe(u8, model);
        allocator.free(route.display_name);
        route.display_name = try allocator.dupe(u8, model);
        route.limits = .{};
        route.capabilities = .{};
        return .{ .route = route };
    }

    const start_choice = profile.startChoiceFor(provider_name);
    const base = startOffer(&catalog, start_choice, default_channel, channel_filter) orelse
        return .{ .failure = if (start_choice == .named_only) .{ .model_unchosen = profile.id } else .no_route };
    return ownOrFail(allocator, &catalog, profile, base, false);
}

/// Which profile declares `text`. Built without endpoint overrides on purpose:
/// an override is scoped to a provider, and this lookup is what discovers which
/// provider that is.
fn ownerOfOffer(
    allocator: std.mem.Allocator,
    registry: *const ProviderRegistry,
    text: []const u8,
) ResolveError!?Slug {
    const parsed = OfferId.parse(text) catch return null;
    var catalog = registry.buildCatalog(allocator, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer catalog.deinit();
    const found = catalog.find(parsed) orelse return null;
    return found.provider_id;
}

/// Resolve a persisted or client-supplied `RuntimeSelection` into a startup
/// route. Unlike `resolve`, this consults every provider: a stored selection
/// carries its own route identity and no separate provider flag.
///
/// A pin that no longer resolves is reported, never remapped onto a similar
/// offer — a selection is a user instruction, and quietly substituting another
/// vendor for it is the failure mode the offer model exists to prevent.
pub fn resolveSelection(
    allocator: std.mem.Allocator,
    registry: *const ProviderRegistry,
    selection: selection_mod.RuntimeSelection,
) ResolveError!Outcome {
    var catalog = registry.buildCatalog(allocator, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IncomparableTokenUnits => return .{ .failure = .no_route },
        else => return .{ .failure = .{ .endpoint_rejected = @errorCast(err) } },
    };
    defer catalog.deinit();

    const resolution = selection_mod.resolve(&catalog, selection) catch
        return .{ .failure = .{ .unresolved_selection = selection.target } };
    const chosen = resolution.primary();
    const profile = registry.findById(chosen.provider_id) orelse
        return .{ .failure = .no_route };
    return ownOrFail(allocator, &catalog, profile, chosen, false);
}

fn wireProtocol(wire: profile_mod.Protocol.Wire) profile_mod.Protocol {
    return switch (wire) {
        .anthropic_messages => .anthropic_messages,
        .openai_chat => .openai_chat,
        .openai_responses => .openai_responses,
        .gemini_generate_content => .gemini_generate_content,
        .bedrock_converse => .bedrock_converse,
    };
}

fn ownOrFail(
    allocator: std.mem.Allocator,
    catalog: *const registry_mod.OfferCatalog,
    profile: *const profile_mod.ProviderProfile,
    offer: *const offer_mod.ModelOffer,
    model_from_user: bool,
) ResolveError!Outcome {
    const route = own(allocator, profile, offer, catalog.webSearchEndpoint(offer, offer.request_model_id), model_from_user) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedProtocolTransport => return .{
            .failure = .{ .unsupported_protocol = offer.protocol },
        },
    };
    return .{ .route = route };
}

fn metaskMessagesOffer(
    catalog: *const registry_mod.OfferCatalog,
    profile: *const profile_mod.ProviderProfile,
    model: []const u8,
    channel_filter: ?Slug,
) ?*const offer_mod.ModelOffer {
    if (!profile.id.eqlText("metask")) return null;
    var found: ?*const offer_mod.ModelOffer = null;
    for (catalog.items()) |*candidate| {
        if (channel_filter) |wanted| if (!candidate.channel_id.eql(wanted)) continue;
        if (!registry_mod.matchesSelector(candidate.*, model)) continue;
        if (!std.mem.eql(u8, candidate.protocol, "anthropic_messages")) continue;
        if (found != null) return null;
        found = candidate;
    }
    return found;
}

/// The one offer for `model` on the profile's default channel, or null when
/// that channel has none or several (a wire choice).
fn onDefaultChannel(
    catalog: *const registry_mod.OfferCatalog,
    default_channel: ?profile_mod.ChannelDescriptor,
    model: []const u8,
) ?*const offer_mod.ModelOffer {
    const default = default_channel orelse return null;
    var found: ?*const offer_mod.ModelOffer = null;
    for (catalog.items()) |*candidate| {
        if (!candidate.channel_id.eql(default.id)) continue;
        if (!registry_mod.matchesSelector(candidate.*, model)) continue;
        if (found != null) return null;
        found = candidate;
    }
    return found;
}

const OverrideFit = union(enum) {
    channel: Slug,
    rejected: profile_mod.EndpointError,
};

/// The channel an unscoped `--base-url` belongs to: the default channel when
/// every one of its routes accepts the URL, else the first channel (in
/// declaration order) whose routes all do. When none does, the default
/// channel's own refusal, which names the rule the URL broke.
fn overrideChannel(profile: *const profile_mod.ProviderProfile, url: []const u8) OverrideFit {
    const default = profile.defaultChannel();
    var first_fit: ?Slug = null;
    var refusal: ?profile_mod.EndpointError = null;
    for (profile.channels) |channel| {
        const is_default = if (default) |d| d.id.eql(channel.id) else false;
        if (overrideRefusal(profile, channel, url)) |err| {
            if (is_default or refusal == null) refusal = err;
            continue;
        }
        if (is_default) return .{ .channel = channel.id };
        if (first_fit == null) first_fit = channel.id;
    }
    if (first_fit) |id| return .{ .channel = id };
    return .{ .rejected = refusal orelse error.MissingRequiredEndpointPath };
}

fn overrideRefusal(
    profile: *const profile_mod.ProviderProfile,
    channel: profile_mod.ChannelDescriptor,
    url: []const u8,
) ?profile_mod.EndpointError {
    for (channel.routes) |route| {
        var buffer: [1024]u8 = undefined;
        _ = channel.endpointFor(profile.endpoint_policy, route.protocol, url, &buffer) catch |err| return err;
    }
    return null;
}

fn startOffer(
    catalog: *const registry_mod.OfferCatalog,
    start_choice: profile_mod.StartChoice,
    default_channel: ?profile_mod.ChannelDescriptor,
    channel_filter: ?Slug,
) ?*const offer_mod.ModelOffer {
    return switch (start_choice) {
        .first_offer => baseOffer(catalog, default_channel, channel_filter),
        .named_only => null,
    };
}

fn baseOffer(
    catalog: *const registry_mod.OfferCatalog,
    default_channel: ?profile_mod.ChannelDescriptor,
    channel_filter: ?Slug,
) ?*const offer_mod.ModelOffer {
    const wanted = channel_filter orelse
        (if (default_channel) |descriptor| descriptor.id else null);
    if (wanted) |id| {
        for (catalog.items()) |*candidate| {
            if (candidate.channel_id.eql(id)) return candidate;
        }
    }
    if (catalog.items().len == 0) return null;
    return &catalog.items()[0];
}

fn own(
    allocator: std.mem.Allocator,
    profile: *const profile_mod.ProviderProfile,
    offer: *const offer_mod.ModelOffer,
    web_search_endpoint: ?[]const u8,
    model_from_user: bool,
) OwnError!StartupRoute {
    // No silent fallback: a protocol without a built-in transport must surface
    // as an error, not quietly become the Anthropic wire.
    //
    // The wire comes from the offer, not from re-parsing its protocol *id*: a
    // declarative custom protocol has its own id and a real wire, and parsing
    // the id would report "no transport" for a route that has one.
    const wire = offer.wire orelse return error.UnsupportedProtocolTransport;
    const protocol = wireProtocol(wire);
    const transport = try registry_mod.transportKindFor(protocol);
    const openai_protocol = switch (transport) {
        .openai => try registry_mod.openAiProtocolFor(protocol),
        else => types.OpenAIProtocol.chat_completions,
    };

    const endpoint = try allocator.dupe(u8, offer.endpoint_ref);
    errdefer allocator.free(endpoint);
    const web_search_url = if (web_search_endpoint) |value| try allocator.dupe(u8, value) else null;
    errdefer if (web_search_url) |value| allocator.free(value);
    const model = try allocator.dupe(u8, offer.request_model_id);
    errdefer allocator.free(model);
    const display = try allocator.dupe(u8, offer.display_name);
    errdefer allocator.free(display);
    const region = if (offer.region) |value| try allocator.dupe(u8, value) else null;
    errdefer if (region) |value| allocator.free(value);
    const plan = if (offer.plan) |value| try allocator.dupe(u8, value) else null;

    return .{
        .allocator = allocator,
        .provider_id = offer.provider_id,
        .channel_id = offer.channel_id,
        .offer_id = offer.offer_id,
        .transport = transport,
        .openai_protocol = openai_protocol,
        .protocol_id = offer.protocol,
        .endpoint_url = endpoint,
        .web_search_url = web_search_url,
        .request_model_id = model,
        .display_name = display,
        .region = region,
        .plan = plan,
        .auth_scheme = profile.auth,
        .dialect = offer.dialect,
        .limits = offer.limits,
        .capabilities = offer.capabilities,
        .model_from_user = model_from_user,
    };
}

// ── tests ────────────────────────────────────────────────────────────────────

test "naming a provider selects its default channel without model-name guessing" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const outcome = try resolve(a, &registry, .{ .provider = "zai-coding-plan" });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expect(route.channel_id.eqlText("cn-anthropic"));
    try std.testing.expectEqual(types.ProviderKind.anthropic, route.transport);
    try std.testing.expectEqualStrings(
        "https://open.bigmodel.cn/api/anthropic/v1/messages",
        route.endpoint_url,
    );
}

test "an alias reaches the same profile as its id" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try resolve(a, &registry, .{ .provider = "glm-coding-plan" });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expect(route.provider_id.eqlText("zai-coding-plan"));
}

test "a channel plus model pins one route across protocols" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const outcome = try resolve(a, &registry, .{
        .provider = "zai",
        .channel = "global-openai",
        .model = "glm-5.3",
    });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqual(types.ProviderKind.openai, route.transport);
    try std.testing.expectEqual(types.OpenAIProtocol.chat_completions, route.openai_protocol);
    try std.testing.expectEqualStrings(
        "https://api.z.ai/api/coding/paas/v4/chat/completions",
        route.endpoint_url,
    );
    try std.testing.expectEqualStrings("glm-5.3", route.request_model_id);
}

test "a listed model on several channels resolves on the profile's default channel" {
    // Z.AI declares every model on four channels. Naming one used to stop the
    // start with "model matches several routes", while an unlisted model or a
    // bare --provider already took the declared default channel.
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try resolve(a, &registry, .{ .provider = "zai", .model = "glm-5.3" });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqualStrings("cn-anthropic", route.channel_id.slice());
    try std.testing.expectEqualStrings("https://open.bigmodel.cn/api/anthropic/v1/messages", route.endpoint_url);
    try std.testing.expectEqualStrings("glm-5.3", route.request_model_id);
}

test "a model with two wires on the default channel is still reported, not guessed" {
    const a = std.testing.allocator;
    var registry = ProviderRegistry.init(a);
    defer registry.deinit();
    const models = [_]profile_mod.ModelEntry{.{ .request_model_id = "dual", .display_name = "Dual" }};
    const routes = [_]profile_mod.ProtocolRoute{ .{ .protocol = .openai_chat }, .{ .protocol = .openai_responses } };
    const channels = [_]profile_mod.ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Two wires",
        .base_url = "https://two-wires.example/v1",
        .routes = &routes,
    }};
    try registry.register(.{
        .id = Slug.lit("two-wires"),
        .implementation_id = Slug.lit("two-wires"),
        .display_name = "Two wires",
        .channels = &channels,
        .models = &models,
        .accepted_credential_kinds = &.{.api_key},
        .auth = .bearer,
        .default_channel = Slug.lit("default"),
    });
    const outcome = try resolve(a, &registry, .{ .provider = "two-wires", .model = "dual" });
    try std.testing.expect(outcome == .failure);
    try std.testing.expectEqual(@as(u16, 2), outcome.failure.ambiguous_model.match_count);
    const text = try outcome.failure.message(a);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "--channel") != null);
}

test "an unscoped --base-url goes to the channel whose routes accept it" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    // Anthropic-wire URL: the default channel (cn-anthropic) takes it. This
    // used to fail the whole catalog on cn-openai's `/coding/` rule.
    {
        const outcome = try resolve(a, &registry, .{ .provider = "zai", .base_url = "https://relay.internal/api/anthropic" });
        var route = outcome.route;
        defer route.deinit();
        try std.testing.expectEqualStrings("cn-anthropic", route.channel_id.slice());
        try std.testing.expectEqualStrings("https://relay.internal/api/anthropic/v1/messages", route.endpoint_url);
    }
    // OpenAI-wire URL: the default channel refuses it, the first channel
    // whose route accepts it (cn-openai) takes it, with the named model.
    {
        const outcome = try resolve(a, &registry, .{
            .provider = "zai",
            .model = "glm-5.3",
            .base_url = "https://relay.internal/api/coding/paas/v4",
        });
        var route = outcome.route;
        defer route.deinit();
        try std.testing.expectEqualStrings("cn-openai", route.channel_id.slice());
        try std.testing.expectEqualStrings("https://relay.internal/api/coding/paas/v4/chat/completions", route.endpoint_url);
    }
    // No channel accepts the general Z.AI surface: still refused.
    {
        const outcome = try resolve(a, &registry, .{ .provider = "zai", .base_url = "https://open.bigmodel.cn/api/paas/v4" });
        try std.testing.expect(outcome == .failure);
        try std.testing.expect(outcome.failure == .endpoint_rejected);
    }
}

test "an explicit offer id pins without any ambiguity" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    const wanted = catalog.items()[3];
    const rendered = wanted.offer_id.render();

    const outcome = try resolve(a, &registry, .{ .provider = "zai", .offer_id = &rendered });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expect(route.offer_id.eql(wanted.offer_id));
    try std.testing.expectEqualStrings(wanted.endpoint_ref, route.endpoint_url);
}

test "a private model name still routes, with metadata left unknown" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try resolve(a, &registry, .{
        .provider = "zai",
        .channel = "cn-openai",
        .model = "glm-internal-preview",
    });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqualStrings("glm-internal-preview", route.request_model_id);
    try std.testing.expect(route.model_from_user);
    // Unknown metadata stays unknown, so admission fails closed rather than
    // inheriting another model's limits.
    try std.testing.expectEqual(@as(?u32, null), route.limits.context_window);
    try std.testing.expectEqual(offer_mod.Tri.unknown, route.capabilities.get(.tools));
}

test "a base-url override is validated against the profile before use" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const rejected = try resolve(a, &registry, .{
        .provider = "zai",
        .channel = "cn-openai",
        .base_url = "https://open.bigmodel.cn/api/paas/v4",
    });
    try std.testing.expect(rejected == .failure);
    try std.testing.expectEqual(
        profile_mod.EndpointError.ForbiddenEndpointPath,
        rejected.failure.endpoint_rejected,
    );

    const accepted = try resolve(a, &registry, .{
        .provider = "zai",
        .channel = "cn-openai",
        .base_url = "https://relay.internal/api/coding/paas/v4",
    });
    var route = accepted.route;
    defer route.deinit();
    try std.testing.expectEqualStrings(
        "https://relay.internal/api/coding/paas/v4/chat/completions",
        route.endpoint_url,
    );
}

test "unknown provider and channel names fail with actionable messages" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const bad_provider = try resolve(a, &registry, .{ .provider = "not-a-vendor" });
    try std.testing.expect(bad_provider == .failure);
    const provider_text = try bad_provider.failure.message(a);
    defer a.free(provider_text);
    try std.testing.expect(std.mem.indexOf(u8, provider_text, "not-a-vendor") != null);

    const bad_channel = try resolve(a, &registry, .{ .provider = "zai", .channel = "eu-openai" });
    try std.testing.expect(bad_channel == .failure);
    const channel_text = try bad_channel.failure.message(a);
    defer a.free(channel_text);
    try std.testing.expect(std.mem.indexOf(u8, channel_text, "eu-openai") != null);
}

test "the route outlives the catalog it was resolved from" {
    const a = std.testing.allocator;
    var route: StartupRoute = undefined;
    {
        var registry = try ProviderRegistry.initWithBuiltins(a);
        defer registry.deinit();
        const outcome = try resolve(a, &registry, .{ .provider = "metask", .model = "claude-opus-4-6" });
        route = outcome.route;
    }
    defer route.deinit();
    try std.testing.expectEqualStrings("https://www.metask-ai.com/v1/messages", route.endpoint_url);
}

test "Metask with no model chosen binds none of its compiled entries and says the model is unchosen" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try resolve(a, &registry, .{ .provider = "metask" });
    try std.testing.expect(outcome == .failure);
    try std.testing.expect(outcome.failure.model_unchosen.eqlText("metask"));
    const text = try outcome.failure.message(a);
    defer a.free(text);
    try std.testing.expectEqualStrings(
        "no model is chosen for metask and its model list is not available; pass --model or choose one with /model",
        text,
    );
}

test "the anthropic alias with no model chosen binds Metask's first compiled entry, on its default endpoint and on a --base-url" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    for ([_]?[]const u8{ null, "https://relay.example.com" }) |base_url| {
        const outcome = try resolve(a, &registry, .{ .provider = "anthropic", .base_url = base_url });
        try std.testing.expect(outcome == .route);
        var route = outcome.route;
        defer route.deinit();
        try std.testing.expectEqualStrings("claude-opus-4-6", route.request_model_id);
        try std.testing.expect(route.provider_id.eqlText("metask"));
        try std.testing.expect(!route.model_from_user);
    }
}

test "a model named on Metask that no list has still routes on its default channel" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try resolve(a, &registry, .{ .provider = "metask", .model = "glm-5" });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqualStrings("glm-5", route.request_model_id);
    try std.testing.expectEqualStrings("https://www.metask-ai.com/v1/messages", route.endpoint_url);
    try std.testing.expect(route.model_from_user);
}

test "a provider whose profile supplies a start default still binds its first offer without a model" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("deepseek") });
    defer catalog.deinit();
    const outcome = try resolve(a, &registry, .{ .provider = "deepseek" });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expect(!route.model_from_user);
    try std.testing.expectEqualStrings(catalog.items()[0].request_model_id, route.request_model_id);
}

test "a protocol with no built-in transport fails instead of falling back" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const models = [_]profile_mod.ModelEntry{.{
        .request_model_id = "vendor-m1",
        .display_name = "Vendor M1",
    }};
    const routes = [_]profile_mod.ProtocolRoute{.{
        .protocol = .{ .custom = .{ .id = "vendor_v2", .path_suffix = "/v2/generate" } },
    }};
    const channels = [_]profile_mod.ChannelDescriptor{.{
        .id = Slug.lit("only"),
        .display_name = "Vendor",
        .base_url = "https://vendor.test/api",
        .routes = &routes,
    }};
    const kinds = [_]credential.CredentialKind{.api_key};
    try registry.register(.{
        .id = Slug.lit("novel-wire"),
        .implementation_id = Slug.lit("declarative_http"),
        .display_name = "Novel wire vendor",
        .channels = &channels,
        .models = &models,
        .accepted_credential_kinds = &kinds,
    });

    const outcome = try resolve(a, &registry, .{ .provider = "novel-wire" });
    try std.testing.expect(outcome == .failure);
    try std.testing.expectEqualStrings("vendor_v2", outcome.failure.unsupported_protocol);
    const text = try outcome.failure.message(a);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "no built-in transport") != null);
}

test "a resolved route carries the region and plan setup output must show" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try resolve(a, &registry, .{
        .provider = "zai-coding-plan",
        .channel = "global-openai",
    });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqualStrings("global", route.region.?);
    try std.testing.expectEqualStrings("coding", route.plan.?);
    try std.testing.expectEqualStrings("openai_chat", route.protocol_id);

    // Providers without a region declare none rather than inventing one.
    const metask = try resolve(a, &registry, .{ .provider = "metask", .model = "claude-opus-4-6" });
    var plain = metask.route;
    defer plain.deinit();
    try std.testing.expect(plain.region == null);
    try std.testing.expect(plain.plan == null);
}

test "an offer id alone resolves without naming its provider" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    const wanted = catalog.items()[2];
    const rendered = wanted.offer_id.render();

    // A persisted pin stores the offer and nothing else; requiring a provider
    // flag beside it would make restoring that pin impossible.
    const outcome = try resolve(a, &registry, .{ .offer_id = &rendered });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expect(route.offer_id.eql(wanted.offer_id));
    try std.testing.expect(route.provider_id.eqlText("zai-coding-plan"));
}

test "an offer id alone still validates a base-url override against its owner" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    const rendered = catalog.items()[0].offer_id.render();

    // Discovering the owner must not lose the policy that owner declares.
    const outcome = try resolve(a, &registry, .{
        .offer_id = &rendered,
        .base_url = "https://open.bigmodel.cn/api/paas/v4",
    });
    try std.testing.expect(outcome == .failure);
    try std.testing.expect(outcome.failure == .endpoint_rejected);
}

test "an unknown offer id with no provider names the offer, not the provider" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try resolve(a, &registry, .{
        .offer_id = "offer-00000000000000000000000000000000",
    });
    try std.testing.expect(outcome.failure == .unknown_offer);
}

test "a stored pinned selection resolves across every provider" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    const wanted = catalog.items()[1];

    const selection = selection_mod.RuntimeSelection.pinned(
        wanted.offer_id,
        wanted.offer_revision,
        .global,
    );
    const outcome = try resolveSelection(a, &registry, selection);
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expect(route.offer_id.eql(wanted.offer_id));
    try std.testing.expectEqualStrings(wanted.request_model_id, route.request_model_id);
}

test "a stored pin the catalog no longer offers fails instead of remapping" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const missing = ids.OfferId{ .digest = @splat(0xAB) };
    const selection = selection_mod.RuntimeSelection.pinned(missing, 1, .global);
    const outcome = try resolveSelection(a, &registry, selection);
    try std.testing.expect(outcome == .failure);
    try std.testing.expect(outcome.failure == .unresolved_selection);

    // The message must name the pin and the way out, not just "failed".
    const text = try outcome.failure.message(a);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, &missing.render()) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global_selection") != null);
}

test "a stored auto selection resolves through the route policy" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const selection = try selection_mod.RuntimeSelection.auto("glm-5.3", .{}, .global);
    const outcome = try resolveSelection(a, &registry, selection);
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqualStrings("glm-5.3", route.request_model_id);
    try std.testing.expect(route.provider_id.eqlText("zai-coding-plan"));
}

test "an OpenAI route takes its channel's Messages endpoint for web search only when the model is served there" {
    const a = std.testing.allocator;
    var registry = ProviderRegistry.init(a);
    defer registry.deinit();
    const chat_only = [_]profile_mod.Protocol{.openai_chat};
    const models = [_]profile_mod.ModelEntry{
        .{ .request_model_id = "both-wires", .display_name = "Both" },
        .{ .request_model_id = "chat-only", .display_name = "Chat only", .protocols = &chat_only },
    };
    const routes = [_]profile_mod.ProtocolRoute{
        .{ .protocol = .anthropic_messages },
        .{ .protocol = .openai_chat, .path_suffix = "/v1/chat/completions" },
        .{ .protocol = .openai_responses, .path_suffix = "/v1/responses" },
    };
    const channels = [_]profile_mod.ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Gateway",
        .base_url = "https://gateway.example",
        .routes = &routes,
    }};
    try registry.register(.{
        .id = Slug.lit("gateway"),
        .implementation_id = Slug.lit("gateway"),
        .display_name = "Gateway",
        .channels = &channels,
        .models = &models,
        .accepted_credential_kinds = &.{.api_key},
        .auth = .bearer,
        .default_channel = Slug.lit("default"),
    });
    var catalog = try registry.buildCatalog(a, .{});
    defer catalog.deinit();

    var checked: usize = 0;
    for (catalog.items()) |*offer| {
        const rendered = offer.offer_id.render();
        const outcome = try resolve(a, &registry, .{ .offer_id = &rendered });
        var route = outcome.route;
        defer route.deinit();
        const wire = offer.wire.?;
        if (wire != .anthropic_messages and std.mem.eql(u8, offer.request_model_id, "both-wires")) {
            try std.testing.expectEqualStrings("https://gateway.example/v1/messages", route.web_search_url.?);
        } else {
            try std.testing.expect(route.web_search_url == null);
        }
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), checked);
}

test "a relay's OpenAI channel finds its Messages channel whether or not the default port is written" {
    const a = std.testing.allocator;
    var registry = ProviderRegistry.init(a);
    defer registry.deinit();
    const models = [_]profile_mod.ModelEntry{.{ .request_model_id = "relay-model", .display_name = "Relay model" }};
    const chat = [_]profile_mod.ProtocolRoute{.{ .protocol = .openai_chat }};
    const messages = [_]profile_mod.ProtocolRoute{.{ .protocol = .anthropic_messages }};
    const channels = [_]profile_mod.ChannelDescriptor{
        .{ .id = Slug.lit("openai"), .display_name = "OpenAI", .base_url = "https://relay.example/v1", .routes = &chat },
        .{ .id = Slug.lit("anthropic"), .display_name = "Anthropic", .base_url = "https://relay.example:443/anthropic", .routes = &messages },
    };
    try registry.register(.{
        .id = Slug.lit("relay"),
        .implementation_id = Slug.lit("relay"),
        .display_name = "Relay",
        .channels = &channels,
        .models = &models,
        .accepted_credential_kinds = &.{.api_key},
        .auth = .bearer,
        .default_channel = Slug.lit("openai"),
    });

    const outcome = try resolve(a, &registry, .{ .provider = "relay", .channel = "openai", .model = "relay-model" });
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqualStrings("https://relay.example:443/anthropic/v1/messages", route.web_search_url.?);
}

test "a relay's OpenAI channel searches through the Messages channel on its own origin, never another host" {
    const a = std.testing.allocator;
    var registry = ProviderRegistry.init(a);
    defer registry.deinit();
    const models = [_]profile_mod.ModelEntry{.{ .request_model_id = "relay-model", .display_name = "Relay model" }};
    const chat = [_]profile_mod.ProtocolRoute{.{ .protocol = .openai_chat }};
    const messages = [_]profile_mod.ProtocolRoute{.{ .protocol = .anthropic_messages }};
    const channels = [_]profile_mod.ChannelDescriptor{
        .{ .id = Slug.lit("cn-openai"), .display_name = "CN OpenAI", .base_url = "https://relay.example/v1", .region = "cn", .routes = &chat },
        .{ .id = Slug.lit("intl-anthropic"), .display_name = "Intl Anthropic", .base_url = "https://intl.relay.example", .region = "intl", .routes = &messages },
        .{ .id = Slug.lit("cn-anthropic"), .display_name = "CN Anthropic", .base_url = "https://relay.example", .region = "cn", .routes = &messages },
        .{ .id = Slug.lit("intl-openai"), .display_name = "Intl OpenAI", .base_url = "https://intl.relay.example/v1", .region = "intl", .routes = &chat },
    };
    try registry.register(.{
        .id = Slug.lit("relay"),
        .implementation_id = Slug.lit("relay"),
        .display_name = "Relay",
        .channels = &channels,
        .models = &models,
        .accepted_credential_kinds = &.{.api_key},
        .auth = .bearer,
        .default_channel = Slug.lit("cn-openai"),
    });

    const cases = [_]struct { channel: []const u8, search: []const u8 }{
        .{ .channel = "cn-openai", .search = "https://relay.example/v1/messages" },
        .{ .channel = "intl-openai", .search = "https://intl.relay.example/v1/messages" },
    };
    for (cases) |case| {
        const outcome = try resolve(a, &registry, .{ .provider = "relay", .channel = case.channel, .model = "relay-model" });
        var route = outcome.route;
        defer route.deinit();
        try std.testing.expectEqualStrings(case.search, route.web_search_url.?);
    }

    const overridden = try resolve(a, &registry, .{ .provider = "relay", .channel = "cn-openai", .model = "relay-model", .base_url = "http://127.0.0.1:9/v1" });
    var route = overridden.route;
    defer route.deinit();
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", route.endpoint_url);
    try std.testing.expect(route.web_search_url == null);
}

test "require_listed_model refuses models outside the provider or channel and suggests --provider <id> --model <id>" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const ok = try resolve(a, &registry, .{
        .provider = "zai-coding-plan",
        .channel = "global-openai",
        .model = "glm-5.3-flash",
        .require_listed_model = true,
    });
    var route = ok.route;
    defer route.deinit();
    try std.testing.expectEqualStrings("global-openai", route.channel_id.slice());
    try std.testing.expectEqualStrings("glm-5.3-flash", route.request_model_id);

    const bad = try resolve(a, &registry, .{
        .provider = "zai-coding-plan",
        .channel = "global-openai",
        .model = "gpt-6.1-sol",
        .require_listed_model = true,
    });
    try std.testing.expect(bad == .failure);
    try std.testing.expect(bad.failure == .incompatible_model);
    const msg = try bad.failure.message(a);
    defer a.free(msg);
    try std.testing.expect(std.mem.indexOf(u8, msg, "gpt-6.1-sol") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "zai-coding-plan/global-openai") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "--provider <id> --model gpt-6.1-sol") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "METACODES_MODEL") == null);

    const bad_env = try resolve(a, &registry, .{
        .provider = "zai-coding-plan",
        .channel = "global-openai",
        .model = "gpt-6.1-sol",
        .require_listed_model = true,
        .model_from_env = true,
    });
    try std.testing.expect(bad_env == .failure);
    try std.testing.expect(bad_env.failure == .incompatible_model);
    const env_msg = try bad_env.failure.message(a);
    defer a.free(env_msg);
    const clear_cmd = if (@import("builtin").os.tag == .windows) "Remove-Item Env:METACODES_MODEL" else "unset METACODES_MODEL";
    try std.testing.expect(std.mem.indexOf(u8, env_msg, "METACODES_MODEL='gpt-6.1-sol'") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_msg, clear_cmd) != null);
    try std.testing.expect(std.mem.indexOf(u8, env_msg, "shell startup config") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_msg, "--model <id>") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_msg, "--provider <id> --model gpt-6.1-sol") != null);
}

test "endpoint_rejected failure messages explain the URL problem without raw Zig error names or embedded credentials" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const creds_rejected = try resolve(a, &registry, .{
        .provider = "anthropic",
        .base_url = "https://urluser:urlsecret@relay.example.com",
    });
    try std.testing.expect(creds_rejected == .failure);
    const creds_msg = try creds_rejected.failure.message(a);
    defer a.free(creds_msg);
    try std.testing.expect(std.mem.indexOf(u8, creds_msg, "urluser") == null);
    try std.testing.expect(std.mem.indexOf(u8, creds_msg, "urlsecret") == null);
    try std.testing.expect(std.mem.indexOf(u8, creds_msg, "CredentialInEndpoint") == null);

    const all_errors = [_]profile_mod.EndpointError{
        error.InsecureEndpoint,
        error.ForbiddenEndpointPath,
        error.MissingRequiredEndpointPath,
        error.EncodedEndpointComponent,
        error.CredentialInEndpoint,
        error.HostNotAllowed,
        error.MalformedEndpoint,
        error.EndpointBufferTooSmall,
        error.ProtocolNotSupportedByChannel,
    };
    for (all_errors) |err| {
        const fail: Failure = .{ .endpoint_rejected = err };
        const msg = try fail.message(a);
        defer a.free(msg);
        try std.testing.expect(std.mem.indexOf(u8, msg, @errorName(err)) == null);
        try std.testing.expect(std.mem.indexOf(u8, msg, "--base-url") != null);
    }
}
