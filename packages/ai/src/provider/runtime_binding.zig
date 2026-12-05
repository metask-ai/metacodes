//! From a resolved `RuntimeSelection` to concrete transport parameters
//! (issue #16, delivery slice P0 — the wiring half).
//!
//! This is where the offer graph stops being metadata and starts being bytes.
//! One call turns a selection into everything the client factory needs:
//! transport kind, wire protocol variant, request URL, the exact
//! `request_model_id`, and a provider-declared auth header — plus the effective
//! limits admission must use.
//!
//! Two rules are enforced here rather than left to call sites:
//!
//! - the wire model id is the offer's `request_model_id`, never its canonical
//!   or upstream name;
//! - the transport is chosen by the offer's protocol, never by a model-name
//!   prefix (`main.zig`'s `inferProviderKind` is the legacy fallback this
//!   replaces).

const std = @import("std");
const types = @import("../types.zig");
const ids = @import("ids.zig");
const offer_mod = @import("offer.zig");
const profile_mod = @import("profile.zig");
const credential = @import("credential.zig");
const registry_mod = @import("registry.zig");
const selection_mod = @import("selection.zig");

pub const Slug = ids.Slug;
pub const OfferId = ids.OfferId;
pub const ModelOffer = offer_mod.ModelOffer;
pub const ProviderRegistry = registry_mod.ProviderRegistry;
pub const OfferCatalog = registry_mod.OfferCatalog;
pub const RuntimeSelection = selection_mod.RuntimeSelection;

pub const BindError = selection_mod.ResolveError ||
    credential.ResolveError ||
    registry_mod.TransportError ||
    error{UnknownProvider};

/// A key that arrived without a declared kind, together with the provider it
/// was given for.
///
/// `--api-key` names no provider: on the historical path it is the Metask key,
/// after `--provider X` it is X's. A profile cannot tell an unlabelled key
/// apart from its own — every API-key profile accepts one — so the owner has
/// to travel with the secret, and `bindOffer` offers it to that provider only.
pub const ScopedSecret = struct {
    provider_id: Slug,
    secret: []const u8,

    fn forProvider(self: ?ScopedSecret, provider_id: Slug) ?[]const u8 {
        const scoped = self orelse return null;
        return if (scoped.provider_id.eql(provider_id)) scoped.secret else null;
    }
};

/// Credential material available to this process, independent of provider.
/// Which of it is *eligible* is decided by the provider profile, so a key for
/// one vendor can never satisfy another.
pub const CredentialSources = struct {
    cli_api_key: ?ScopedSecret = null,
    runtime_fd_secret: ?[]const u8 = null,
    stored_api_key: ?credential.StoredEntry = null,
    stored_oauth: ?credential.StoredEntry = null,
    precedence: credential.AuthPrecedence = .api_key_first,
    env: credential.EnvLookup = credential.EnvLookup.empty(),
    /// The host's layer below `env` (`credential.ResolveInput.env_fallback`).
    env_fallback: credential.EnvLookup = credential.EnvLookup.empty(),
    now_seconds: i64 = 0,
    /// The provider's credential pool. When the offer names a `credential_ref`,
    /// *that* member is used — the reference is part of the route identity, so
    /// resolving to a different account would make the offer id a lie. A
    /// member of another provider's pool is never used.
    pool: []const credential.PoolEntry = &.{},
};

/// Everything the client factory needs, and nothing it does not.
///
/// `secret` is borrowed from the caller-owned credential material for the
/// duration of request setup; it is never copied into durable state.
pub const RuntimeBinding = struct {
    offer_id: OfferId,
    offer_revision: ids.OfferRevision,
    provider_id: Slug,
    channel_id: Slug,
    protocol: profile_mod.Protocol,
    transport: types.ProviderKind,
    /// Only meaningful when `transport == .openai`; the route decides it.
    openai_protocol: types.OpenAIProtocol,
    /// The vendor dialect the route and the bound model declare; empty infers
    /// it from the model name at the transport.
    dialect: profile_mod.DialectDeclaration,
    endpoint_url: []const u8,
    web_search_url: ?[]const u8 = null,
    /// The exact string the request body (or URL) must carry.
    request_model_id: []const u8,
    /// Grouping identity for display; never sent on the wire.
    canonical_model_id: ?[]const u8,
    auth_scheme: credential.AuthScheme,
    credential_ref: credential.CredentialRef,
    secret: []const u8,
    limits: offer_mod.EffectiveLimits,
    capabilities: offer_mod.CapabilityMatrix,
    classify_error: profile_mod.ClassifyFn,
    revision_changed: bool,

    /// Token admission against the *channel's* effective limits, before any
    /// network I/O.
    pub fn admit(
        self: RuntimeBinding,
        request: offer_mod.AdmissionRequest,
        policy: offer_mod.AdmissionPolicy,
    ) offer_mod.Admission {
        return self.limits.admit(request, policy);
    }

    /// Provider-owned retry classification for a failed response.
    pub fn classify(self: RuntimeBinding, status: u16, body: []const u8) profile_mod.ErrorClass {
        return self.classify_error(status, body);
    }
};

pub fn bind(
    registry: *const ProviderRegistry,
    catalog: *const OfferCatalog,
    selection: RuntimeSelection,
    sources: CredentialSources,
    ref_id_buffer: []u8,
) BindError!RuntimeBinding {
    const resolution = try selection_mod.resolve(catalog, selection);
    const offer = resolution.primary();
    var binding = try bindOffer(registry, offer, sources, ref_id_buffer, resolution.revision_changed);
    binding.web_search_url = catalog.webSearchEndpoint(offer, offer.request_model_id);
    return binding;
}

pub fn bindOffer(
    registry: *const ProviderRegistry,
    offer: *const ModelOffer,
    sources: CredentialSources,
    ref_id_buffer: []u8,
    revision_changed: bool,
) BindError!RuntimeBinding {
    const profile = registry.findById(offer.provider_id) orelse return error.UnknownProvider;
    // The wire the catalog recorded, not a re-parse of the protocol *id*: a
    // declarative custom protocol has its own id and a real wire.
    const wire = offer.wire orelse return error.UnsupportedProtocolTransport;
    const protocol: profile_mod.Protocol = switch (wire) {
        .anthropic_messages => .anthropic_messages,
        .openai_chat => .openai_chat,
        .openai_responses => .openai_responses,
        .gemini_generate_content => .gemini_generate_content,
        .bedrock_converse => .bedrock_converse,
    };
    const transport = try registry_mod.transportKindFor(protocol);
    const openai_protocol = switch (transport) {
        .openai => try registry_mod.openAiProtocolFor(protocol),
        else => types.OpenAIProtocol.chat_completions,
    };

    // An offer that names a credential must use that one. Anything else would
    // make the offer id — which the credential participates in — identify a
    // route the request does not take.
    const pinned_credential: ?credential.StoredEntry = blk: {
        const wanted = offer.credential_ref orelse break :blk null;
        for (sources.pool) |member| {
            if (!member.provider_id.eql(profile.id)) continue;
            if (!member.id.eql(wanted)) continue;
            break :blk .{
                .id = member.id,
                .kind = member.kind,
                .secret = member.secret,
                .status = member.status,
                .account_or_plan = member.account_or_plan,
                .expires_at = member.expires_at,
                .cooldown_until = member.cooldown_until,
            };
        }
        // The account the route names has no member here: its variable is
        // unset, say. Any other credential — another account's, the
        // provider's own variable, a stored key — would bill an account the
        // offer does not name, so the route has none.
        return error.MissingCredentials;
    };

    const resolved_credential = try credential.resolve(.{
        .provider_id = profile.id,
        .accepted_kinds = profile.accepted_credential_kinds,
        .env_aliases = profile.env_aliases,
        .explicit = pinned_credential,
        .runtime_fd_secret = sources.runtime_fd_secret,
        .cli_api_key = ScopedSecret.forProvider(sources.cli_api_key, profile.id),
        .stored_api_key = sources.stored_api_key,
        .stored_oauth = sources.stored_oauth,
        .precedence = sources.precedence,
        .env = sources.env,
        .env_fallback = sources.env_fallback,
        .now_seconds = sources.now_seconds,
        .pool = sources.pool,
    }, ref_id_buffer);

    return .{
        .offer_id = offer.offer_id,
        .offer_revision = offer.offer_revision,
        .provider_id = offer.provider_id,
        .channel_id = offer.channel_id,
        .protocol = protocol,
        .transport = transport,
        .openai_protocol = openai_protocol,
        .dialect = offer.dialect,
        .endpoint_url = offer.endpoint_ref,
        .request_model_id = offer.request_model_id,
        .canonical_model_id = offer.canonical_model_id,
        .auth_scheme = profile.auth,
        .credential_ref = resolved_credential.ref,
        .secret = resolved_credential.secret,
        .limits = offer.limits,
        .capabilities = offer.capabilities,
        .classify_error = profile.classify_error,
        .revision_changed = revision_changed,
    };
}

// ── tests ────────────────────────────────────────────────────────────────────

const TestEnv = struct {
    pairs: []const [2][]const u8,

    fn lookup(self: *TestEnv) credential.EnvLookup {
        const Impl = struct {
            fn get(ctx: *anyopaque, name: []const u8) ?[]const u8 {
                const env: *TestEnv = @ptrCast(@alignCast(ctx));
                for (env.pairs) |pair| if (std.mem.eql(u8, pair[0], name)) return pair[1];
                return null;
            }
        };
        return .{ .ctx = @ptrCast(self), .getFn = Impl.get };
    }
};

fn offerFor(catalog: *const OfferCatalog, channel: []const u8, model: []const u8) *const ModelOffer {
    for (catalog.items()) |*candidate| {
        if (candidate.channel_id.eqlText(channel) and
            std.mem.eql(u8, candidate.request_model_id, model)) return candidate;
    }
    unreachable;
}

test "the GLM Anthropic route binds to the Anthropic transport and endpoint" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    var env = TestEnv{ .pairs = &.{.{ "GLM_API_KEY", "zai-secret" }} };
    var buffer: [ids.MAX_SLUG_LEN]u8 = undefined;

    const binding = try bindOffer(
        &registry,
        offerFor(&catalog, "cn-anthropic", "glm-5.3"),
        .{ .env = env.lookup() },
        &buffer,
        false,
    );
    try std.testing.expectEqual(types.ProviderKind.anthropic, binding.transport);
    try std.testing.expectEqualStrings(
        "https://open.bigmodel.cn/api/anthropic/v1/messages",
        binding.endpoint_url,
    );
    try std.testing.expectEqualStrings("glm-5.3", binding.request_model_id);
    try std.testing.expectEqualStrings("zai-secret", binding.secret);
    try std.testing.expectEqual(
        credential.CredentialKind.zai_coding_plan_api_key,
        binding.credential_ref.kind,
    );
}

test "the GLM OpenAI route binds to the OpenAI transport and chat protocol" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    var env = TestEnv{ .pairs = &.{.{ "ZAI_API_KEY", "zai-secret" }} };
    var buffer: [ids.MAX_SLUG_LEN]u8 = undefined;

    const binding = try bindOffer(
        &registry,
        offerFor(&catalog, "global-openai", "glm-5.3"),
        .{ .env = env.lookup() },
        &buffer,
        false,
    );
    try std.testing.expectEqual(types.ProviderKind.openai, binding.transport);
    try std.testing.expectEqual(types.OpenAIProtocol.chat_completions, binding.openai_protocol);
    try std.testing.expectEqualStrings(
        "https://api.z.ai/api/coding/paas/v4/chat/completions",
        binding.endpoint_url,
    );
}

test "the wire model id is the request id, never the canonical one" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();

    const models = [_]profile_mod.ModelEntry{.{
        .request_model_id = "relay-glm-pro",
        .display_name = "GLM-5.3 (relay-a)",
        .canonical_model_id = "zai/glm-5.3",
        .upstream_model_id = "glm-5.3",
    }};
    const routes = [_]profile_mod.ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]profile_mod.ChannelDescriptor{.{
        .id = Slug.lit("channel-1"),
        .display_name = "Relay A",
        .base_url = "https://relay.test/v1",
        .routes = &routes,
    }};
    const kinds = [_]credential.CredentialKind{.api_key};
    const aliases = [_]credential.EnvAlias{.{ .name = "RELAY_A_KEY", .kind = .api_key, .canonical = true }};
    try registry.register(.{
        .id = Slug.lit("relay-a"),
        .implementation_id = Slug.lit("declarative_http"),
        .display_name = "Relay A",
        .channels = &channels,
        .models = &models,
        .accepted_credential_kinds = &kinds,
        .env_aliases = &aliases,
    });

    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("relay-a") });
    defer catalog.deinit();
    var env = TestEnv{ .pairs = &.{.{ "RELAY_A_KEY", "relay-secret" }} };
    var buffer: [ids.MAX_SLUG_LEN]u8 = undefined;

    const binding = try bindOffer(&registry, &catalog.items()[0], .{ .env = env.lookup() }, &buffer, false);
    try std.testing.expectEqualStrings("relay-glm-pro", binding.request_model_id);
    try std.testing.expectEqualStrings("zai/glm-5.3", binding.canonical_model_id.?);
}

test "binding fails before I/O when no eligible credential exists" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    var buffer: [ids.MAX_SLUG_LEN]u8 = undefined;

    // Only a Metask key is present; it is not eligible for this provider.
    var env = TestEnv{ .pairs = &.{.{ "METASK_API_KEY", "metask-secret" }} };
    try std.testing.expectError(error.MissingCredentials, bindOffer(
        &registry,
        offerFor(&catalog, "cn-anthropic", "glm-5.3"),
        .{ .env = env.lookup() },
        &buffer,
        false,
    ));

    // Conflicting aliases are also a pre-flight failure.
    var conflicting = TestEnv{ .pairs = &.{
        .{ "GLM_API_KEY", "one" },
        .{ "ZAI_API_KEY", "two" },
    } };
    try std.testing.expectError(error.AmbiguousCredentialAliases, bindOffer(
        &registry,
        offerFor(&catalog, "cn-anthropic", "glm-5.3"),
        .{ .env = conflicting.lookup() },
        &buffer,
        false,
    ));
}

test "the host's layer below the environment reaches binding, behind the environment" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    var buffer: [ids.MAX_SLUG_LEN]u8 = undefined;
    const offer = offerFor(&catalog, "cn-anthropic", "glm-5.3");

    var empty = TestEnv{ .pairs = &.{} };
    var file = TestEnv{ .pairs = &.{.{ "ZAI_API_KEY", "file-secret" }} };
    const from_file = try bindOffer(&registry, offer, .{ .env = empty.lookup(), .env_fallback = file.lookup() }, &buffer, false);
    try std.testing.expectEqualStrings("file-secret", from_file.secret);

    // Another alias of the same provider in the environment wins, and the
    // differing value below it is not a conflict.
    var env = TestEnv{ .pairs = &.{.{ "GLM_API_KEY", "env-secret" }} };
    const from_env = try bindOffer(&registry, offer, .{ .env = env.lookup(), .env_fallback = file.lookup() }, &buffer, false);
    try std.testing.expectEqualStrings("env-secret", from_env.secret);
}

test "a command-line key binds only the provider it was given for" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    var buffer: [ids.MAX_SLUG_LEN]u8 = undefined;
    const offer = offerFor(&catalog, "cn-anthropic", "glm-5.3");

    // `--api-key` on the historical path is the Metask key. Z.AI accepts an
    // unlabelled API key, so only the owner keeps it out.
    const metask_key = ScopedSecret{ .provider_id = Slug.lit("metask"), .secret = "metask-secret" };
    try std.testing.expectError(error.MissingCredentials, bindOffer(
        &registry,
        offer,
        .{ .cli_api_key = metask_key },
        &buffer,
        false,
    ));

    // Nor does it outrank Z.AI's own key: the provider's alias answers.
    var env = TestEnv{ .pairs = &.{.{ "ZAI_API_KEY", "zai-secret" }} };
    const from_env = try bindOffer(&registry, offer, .{ .cli_api_key = metask_key, .env = env.lookup() }, &buffer, false);
    try std.testing.expectEqualStrings("zai-secret", from_env.secret);
    try std.testing.expectEqual(credential.CredentialSource.env, from_env.credential_ref.source);

    // `--provider zai-coding-plan --api-key`: the key is Z.AI's, and it still
    // comes first within that provider.
    const zai_key = ScopedSecret{ .provider_id = Slug.lit("zai-coding-plan"), .secret = "zai-cli" };
    const from_flag = try bindOffer(&registry, offer, .{ .cli_api_key = zai_key, .env = env.lookup() }, &buffer, false);
    try std.testing.expectEqualStrings("zai-cli", from_flag.secret);
    try std.testing.expectEqual(credential.CredentialSource.cli, from_flag.credential_ref.source);
}

test "admission uses the bound channel limits and the provider classifier" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    var env = TestEnv{ .pairs = &.{.{ "ZAI_API_KEY", "zai-secret" }} };
    var buffer: [ids.MAX_SLUG_LEN]u8 = undefined;

    const bound = try bindOffer(
        &registry,
        offerFor(&catalog, "cn-anthropic", "glm-5.3"),
        .{ .env = env.lookup() },
        &buffer,
        false,
    );
    const too_large = bound.admit(.{ .input_tokens = 1_100_000, .requested_output_tokens = 10 }, .{});
    try std.testing.expect(!too_large.isAdmitted());
    const fits = bound.admit(.{ .input_tokens = 1_000, .requested_output_tokens = 1_000 }, .{});
    try std.testing.expect(fits.isAdmitted());

    // The same route with unknown limits fails closed.
    var unknown = offerFor(&catalog, "cn-anthropic", "glm-5.3").*;
    unknown.limits = .{};
    const unbounded = try bindOffer(
        &registry,
        &unknown,
        .{ .env = env.lookup() },
        &buffer,
        false,
    );
    try std.testing.expect(!unbounded.admit(.{ .input_tokens = 1, .requested_output_tokens = 1 }, .{}).isAdmitted());

    // Classification comes from the profile, not from a shared default.
    try std.testing.expectEqual(profile_mod.ErrorClass.quota_exceeded, bound.classify(429, "quota exhausted"));
    try std.testing.expect(!bound.classify(429, "quota exhausted").isRetryableTransport());
    try std.testing.expect(bound.classify(429, "slow down").isRetryableTransport());
}

test "a pinned selection binds end to end" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("metask") });
    defer catalog.deinit();
    var env = TestEnv{ .pairs = &.{.{ "METASK_API_KEY", "metask-secret" }} };
    var buffer: [ids.MAX_SLUG_LEN]u8 = undefined;

    const target = offerFor(&catalog, "default", "claude-sonnet-4-6");
    const binding = try bind(
        &registry,
        &catalog,
        RuntimeSelection.pinned(target.offer_id, target.offer_revision, .session),
        .{ .env = env.lookup() },
        &buffer,
    );
    try std.testing.expectEqual(types.ProviderKind.anthropic, binding.transport);
    try std.testing.expectEqualStrings("https://napi.metask-ai.com/v1/messages", binding.endpoint_url);
    try std.testing.expectEqualStrings("claude-sonnet-4-6", binding.request_model_id);
    try std.testing.expect(binding.auth_scheme == .bearer);
}

test "the gemini profile's declared auth scheme matches what its transport sends" {
    // The Gemini transport hard-codes `x-goog-api-key` because the protocol
    // fixes it. This pins the profile declaration to that fact so the two
    // cannot drift apart silently.
    var buffer: [64]u8 = undefined;
    const materialized = try credential.materialize(
        registry_mod.gemini.PROFILE.auth,
        "gk-secret",
        &buffer,
    );
    try std.testing.expectEqualStrings("x-goog-api-key", materialized.name);
    try std.testing.expectEqualStrings("gk-secret", materialized.value);
}

test "an offer that names a credential binds that one, not the pool's favourite" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const bindings = [_]registry_mod.CredentialBinding{
        .{ .provider_id = Slug.lit("openai"), .credential_ref = Slug.lit("work") },
        .{ .provider_id = Slug.lit("openai"), .credential_ref = Slug.lit("personal") },
    };
    var catalog = try registry.buildCatalog(a, .{
        .only_provider = Slug.lit("openai"),
        .credential_bindings = &bindings,
    });
    defer catalog.deinit();

    const pool = [_]credential.PoolEntry{
        .{ .provider_id = Slug.lit("openai"), .id = Slug.lit("work"), .kind = .api_key, .secret = "sk-work", .priority = 0 },
        .{ .provider_id = Slug.lit("openai"), .id = Slug.lit("personal"), .kind = .api_key, .secret = "sk-personal", .priority = 1 },
    };

    var found_personal = false;
    var reference_buffer: [ids.MAX_SLUG_LEN]u8 = undefined;
    for (catalog.items()) |*item| {
        const ref = item.credential_ref orelse continue;
        if (!ref.eqlText("personal")) continue;
        found_personal = true;
        const binding = try bindOffer(&registry, item, .{ .pool = &pool }, &reference_buffer, false);
        // `work` has the better priority, so a pool-order pick would take it —
        // and the offer id, which the credential participates in, would then
        // identify a route the request does not take.
        try std.testing.expectEqualStrings("sk-personal", binding.secret);
        try std.testing.expect(binding.credential_ref.id.eqlText("personal"));
    }
    try std.testing.expect(found_personal);
}

test "an offer with no credential binding still uses ordinary resolution" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("openai") });
    defer catalog.deinit();

    const pool = [_]credential.PoolEntry{
        .{ .provider_id = Slug.lit("openai"), .id = Slug.lit("work"), .kind = .api_key, .secret = "sk-work", .priority = 0 },
    };
    var reference_buffer: [ids.MAX_SLUG_LEN]u8 = undefined;
    const binding = try bindOffer(&registry, &catalog.items()[0], .{ .pool = &pool }, &reference_buffer, false);
    try std.testing.expectEqualStrings("sk-work", binding.secret);
}

test "another provider's pool member never binds, whatever kind it is" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    // Both providers name an account `work`; only OpenAI's is in the pool.
    const bindings = [_]registry_mod.CredentialBinding{
        .{ .provider_id = Slug.lit("deepseek"), .credential_ref = Slug.lit("work") },
    };
    var bound = try registry.buildCatalog(a, .{
        .only_provider = Slug.lit("deepseek"),
        .credential_bindings = &bindings,
    });
    defer bound.deinit();
    var unbound = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("deepseek") });
    defer unbound.deinit();
    const pool = [_]credential.PoolEntry{
        .{ .provider_id = Slug.lit("openai"), .id = Slug.lit("work"), .kind = .api_key, .secret = "sk-openai-work" },
    };
    var reference_buffer: [ids.MAX_SLUG_LEN]u8 = undefined;

    // DeepSeek accepts an API key, so the kind alone let OpenAI's key through:
    // to a DeepSeek route that names `work`, and to one that names no account.
    try std.testing.expectError(error.MissingCredentials, bindOffer(&registry, &bound.items()[0], .{ .pool = &pool }, &reference_buffer, false));
    try std.testing.expectError(error.MissingCredentials, bindOffer(&registry, &unbound.items()[0], .{ .pool = &pool }, &reference_buffer, false));
}

test "a route that names an account binds that account or nothing" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const bindings = [_]registry_mod.CredentialBinding{
        .{ .provider_id = Slug.lit("openai"), .credential_ref = Slug.lit("work") },
        .{ .provider_id = Slug.lit("openai"), .credential_ref = Slug.lit("personal") },
    };
    var catalog = try registry.buildCatalog(a, .{
        .only_provider = Slug.lit("openai"),
        .credential_bindings = &bindings,
    });
    defer catalog.deinit();
    // `work`'s variable is unset, so the pool holds only `personal`; the
    // provider's own variable is set as well.
    const pool = [_]credential.PoolEntry{
        .{ .provider_id = Slug.lit("openai"), .id = Slug.lit("personal"), .kind = .api_key, .secret = "sk-personal" },
    };
    var env = TestEnv{ .pairs = &.{.{ "OPENAI_API_KEY", "sk-default" }} };
    var reference_buffer: [ids.MAX_SLUG_LEN]u8 = undefined;

    var found_work = false;
    for (catalog.items()) |*item| {
        const ref = item.credential_ref orelse continue;
        if (!ref.eqlText("work")) continue;
        found_work = true;
        // Neither the other account nor the default key stands in for it.
        try std.testing.expectError(error.MissingCredentials, bindOffer(&registry, item, .{ .pool = &pool, .env = env.lookup() }, &reference_buffer, false));
    }
    try std.testing.expect(found_work);
}
