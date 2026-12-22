//! Moonshot Kimi provider profile.
//!
//! Integration notes — the three generations' thinking parameters, reasoning
//! passback, `prompt_cache_key`, and their sources — live in
//! `packages/ai/src/api/dialects/kimi.zig`; this file is the route data.
//!
//! China (`api.moonshot.cn`) and global (`api.moonshot.ai`) are separate
//! accounts with separate keys, each with an OpenAI-chat and an
//! Anthropic-compatible surface. China on the OpenAI wire is the default. The
//! Anthropic surface serves the K3 series only, so K2.7-code is offered on the
//! OpenAI channels alone.
//!
//! The Kimi Code subscription (`api.kimi.com/coding/v1`) is a different account
//! and quota: it is the `kimi-code` profile (`kimi_code.zig`), and
//! `KIMI_API_KEY`, the name Kimi's guides give the subscription key, belongs to
//! it. This profile reads `MOONSHOT_API_KEY` only. Quotes stay `unknown` until a
//! catalog supplies them.

const std = @import("std");
const ids = @import("../ids.zig");
const offer = @import("../offer.zig");
const profile = @import("../profile.zig");
const controls = @import("../controls.zig");

const Slug = ids.Slug;

pub const CN_OPENAI_BASE = "https://api.moonshot.cn/v1";
pub const GLOBAL_OPENAI_BASE = "https://api.moonshot.ai/v1";
pub const CN_ANTHROPIC_BASE = "https://api.moonshot.cn/anthropic";
pub const GLOBAL_ANTHROPIC_BASE = "https://api.moonshot.ai/anthropic";

/// K3 and K3.1 always think; `reasoning_effort` is low / high / max, default
/// max (platform.kimi.ai/docs/api/chat, 2026-11).
const K3_EFFORTS = [_][]const u8{ "low", "high", "max" };

const K3_CONTROLS = [_]controls.ControlSpec{.{
    .id = "reasoning_effort",
    .label = "Reasoning effort",
    .kind = .enumeration,
    .allowed_values = &K3_EFFORTS,
}};

const CAPABILITIES = (offer.CapabilityMatrix{
    .provenance = offer.Provenance.known(.builtin_profile, null),
})
    .with(.tools, .supported)
    .with(.streaming, .supported)
    .with(.reasoning, .supported)
    .with(.reasoning_content, .supported)
    .with(.vision, .supported);

/// The K3 window is 1,048,576 tokens. Output is declared as 131,072, the
/// server default: `max_completion_tokens` is sent only when the user sets a
/// limit, so the default is otherwise the effective cap even though the API
/// accepts up to 1,048,576.
const K3_LIMITS = offer.EffectiveLimits{
    .context_window = 1_048_576,
    .max_output_tokens = 131_072,
    .token_counting = .{ .mode = .provider_reported, .unit = .tokens },
    .provenance = offer.Provenance.known(.builtin_profile, null),
};

/// K2.7-code: 262,144-token window (pricing page: every K2 model). It is closed
/// to accounts registered after 2026-11-01 and is expected to be retired in
/// late December 2026.
const K27_LIMITS = offer.EffectiveLimits{
    .context_window = 262_144,
    .token_counting = .{ .mode = .provider_reported, .unit = .tokens },
    .provenance = offer.Provenance.known(.builtin_profile, null),
};

const MODELS = [_]profile.ModelEntry{
    .{
        .request_model_id = "kimi-k3.1-pro",
        .display_name = "Kimi K3.1 Pro",
        .canonical_model_id = "moonshotai/kimi-k3.1-pro",
        .limits = K3_LIMITS,
        .capabilities = CAPABILITIES,
        .controls = &K3_CONTROLS,
    },
    .{
        .request_model_id = "kimi-k3",
        .display_name = "Kimi K3",
        .canonical_model_id = "moonshotai/kimi-k3",
        .limits = K3_LIMITS,
        .capabilities = CAPABILITIES,
        .controls = &K3_CONTROLS,
    },
    .{
        // Thinking cannot be switched off and has no levels: no control.
        .request_model_id = "kimi-k2.7-code",
        .display_name = "Kimi K2.7 Code",
        .canonical_model_id = "moonshotai/kimi-k2.7-code",
        .limits = K27_LIMITS,
        .capabilities = CAPABILITIES,
        // The Anthropic surface serves the K3 series only.
        .protocols = &OPENAI_ONLY,
    },
};

const OPENAI_ONLY = [_]profile.Protocol{.openai_chat};

const OPENAI_REQUIRED = [_][]const u8{"/v1"};
const ANTHROPIC_REQUIRED = [_][]const u8{"/anthropic"};

const OPENAI_ROUTES = [_]profile.ProtocolRoute{.{
    .protocol = .openai_chat,
    .policy = .{ .required_path_fragments = &OPENAI_REQUIRED },
    .dialect = .kimi,
}};

const ANTHROPIC_ROUTES = [_]profile.ProtocolRoute{.{
    .protocol = .anthropic_messages,
    .policy = .{ .required_path_fragments = &ANTHROPIC_REQUIRED },
    .dialect = .kimi,
}};

const CHANNELS = [_]profile.ChannelDescriptor{
    .{
        .id = Slug.lit("cn-openai"),
        .display_name = "Kimi · China · OpenAI wire",
        .base_url = CN_OPENAI_BASE,
        .routes = &OPENAI_ROUTES,
        .region = "cn",
    },
    .{
        .id = Slug.lit("global-openai"),
        .display_name = "Kimi · Global · OpenAI wire",
        .base_url = GLOBAL_OPENAI_BASE,
        .routes = &OPENAI_ROUTES,
        .region = "global",
    },
    .{
        .id = Slug.lit("cn-anthropic"),
        .display_name = "Kimi · China · Anthropic wire",
        .base_url = CN_ANTHROPIC_BASE,
        .routes = &ANTHROPIC_ROUTES,
        .region = "cn",
    },
    .{
        .id = Slug.lit("global-anthropic"),
        .display_name = "Kimi · Global · Anthropic wire",
        .base_url = GLOBAL_ANTHROPIC_BASE,
        .routes = &ANTHROPIC_ROUTES,
        .region = "global",
    },
};

const CREDENTIAL_KINDS = [_]profile.CredentialKind{.api_key};

/// `MOONSHOT_API_KEY` is what the vendor's documentation uses. `KIMI_API_KEY`
/// is not read here: Kimi's guides name the Kimi Code subscription key that
/// way, and a subscription key sent to this platform reaches another account.
const ENV_ALIASES = [_]profile.EnvAlias{
    .{ .name = "MOONSHOT_API_KEY", .kind = .api_key, .canonical = true },
};

/// Where an open-platform key is created, one page per platform (opened
/// 2026-11-17: `platform.moonshot.cn/console/api-keys` and
/// `platform.moonshot.ai/console/api-keys` now lead to these; the global one
/// answered this machine with a Cloudflare block). Each page checks against
/// its own platform's model listing: 401 without a valid key
/// (`invalid_authentication_error`, 2026-11-17), and not a model call.
const KEY_PAGES = [_]profile.KeyPage{
    .{
        .id = Slug.lit("cn"),
        .label = "China · Kimi API Platform",
        .url = "https://platform.kimi.com/console/api-keys",
        .check_url = CN_OPENAI_BASE ++ "/models",
        .region = "cn",
    },
    .{
        .id = Slug.lit("global"),
        .label = "Global · Kimi API Platform",
        .url = "https://platform.kimi.ai/console/api-keys",
        .check_url = GLOBAL_OPENAI_BASE ++ "/models",
        .region = "global",
    },
};

/// The note mirrors Kimi Code's: the two accounts' keys look alike and
/// neither works on the other's endpoint.
const KEY_SETUP = profile.ApiKeySetup{
    .kind = .api_key,
    .pages = &KEY_PAGES,
    .note = "Create the key on the Kimi API Platform. A Kimi Code membership key does not work here: it signs in with /login kimi-code. If the Global page says \"Sorry, you have been blocked\", Kimi's site is refusing that network or browser: create the key from another one, choose the Global plan below and paste it here or set MOONSHOT_API_KEY to it, then start with `metacodes --provider kimi --channel global-openai`.",
};

pub const PROFILE = profile.ProviderProfile{
    .id = Slug.lit("kimi"),
    .implementation_id = Slug.lit("kimi"),
    .display_name = "Moonshot Kimi",
    .aliases = &.{"moonshot"},
    .channels = &CHANNELS,
    .models = &MODELS,
    .accepted_credential_kinds = &CREDENTIAL_KINDS,
    .env_aliases = &ENV_ALIASES,
    .auth = .bearer,
    .default_channel = Slug.lit("cn-openai"),
    .api_key_setup = KEY_SETUP,
};

test "kimi profile: each platform's key page checks against that platform's model listing" {
    try profile.validateProfile(PROFILE);
    const default = PROFILE.defaultKeyPage(PROFILE.default_channel).?;
    try std.testing.expectEqualStrings("https://platform.kimi.com/console/api-keys", default.url.?);
    try std.testing.expectEqualStrings("https://api.moonshot.cn/v1/models", default.check_url.?);
    const global = PROFILE.defaultKeyPage(Slug.lit("global-openai")).?;
    try std.testing.expectEqualStrings("https://api.moonshot.ai/v1/models", global.check_url.?);
    // A key stored here is the open platform's, never Kimi Code's kind.
    try std.testing.expectEqual(profile.CredentialKind.api_key, PROFILE.api_key_setup.?.kind);
    for (CHANNELS) |channel| {
        try std.testing.expectEqualStrings(channel.region.?, PROFILE.defaultKeyPage(channel.id).?.region.?);
    }
}

test "kimi profile: the key note says what to do when the Global page blocks the user" {
    const note = PROFILE.api_key_setup.?.note.?;
    try std.testing.expect(std.mem.indexOf(u8, note, "Sorry, you have been blocked") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "paste it here") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "choose the Global plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, PROFILE.keyPage("global").?.label, "Global") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, PROFILE.canonicalEnvAlias(.api_key).?) != null);
    const start = "`metacodes --provider kimi --channel ";
    const named = note[(std.mem.indexOf(u8, note, start) orelse return error.NoStartCommand) + start.len ..];
    const channel_id = named[0 .. std.mem.indexOfScalar(u8, named, '`') orelse return error.NoStartCommand];
    const channel = for (CHANNELS) |candidate| {
        if (candidate.id.eqlText(channel_id)) break candidate;
    } else return error.UnknownChannel;
    try std.testing.expectEqualStrings("global", channel.region.?);
    try std.testing.expect(!channel.id.eql(PROFILE.default_channel.?));
}

test "kimi profile: four channels, every route declares the Kimi dialect" {
    try profile.validateProfile(PROFILE);
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "https://api.moonshot.cn/v1/chat/completions",
        try CHANNELS[0].endpointFor(PROFILE.endpoint_policy, .openai_chat, null, &buffer),
    );
    try std.testing.expectEqualStrings(
        "https://api.moonshot.ai/anthropic/v1/messages",
        try CHANNELS[3].endpointFor(PROFILE.endpoint_policy, .anthropic_messages, null, &buffer),
    );
    // An override cannot cross protocols: the Anthropic route needs its marker.
    try std.testing.expectError(
        error.MissingRequiredEndpointPath,
        CHANNELS[2].endpointFor(PROFILE.endpoint_policy, .anthropic_messages, "https://api.moonshot.cn/v1", &buffer),
    );
    for (CHANNELS) |channel| for (channel.routes) |route| {
        try std.testing.expectEqual(profile.Vendor.kimi, route.dialect.?);
    };
    // K2.7-code is not offered where the Anthropic surface cannot serve it.
    try std.testing.expect(MODELS[2].servesProtocol(.openai_chat));
    try std.testing.expect(!MODELS[2].servesProtocol(.anthropic_messages));
    try std.testing.expect(MODELS[0].servesProtocol(.anthropic_messages));
}

test "kimi profile: only MOONSHOT_API_KEY; KIMI_API_KEY is the Kimi Code subscription's" {
    try std.testing.expectEqual(@as(usize, 1), PROFILE.env_aliases.len);
    try std.testing.expectEqualStrings("MOONSHOT_API_KEY", PROFILE.canonicalEnvAlias(.api_key).?);
    for (PROFILE.env_aliases) |alias| {
        try std.testing.expect(!std.mem.eql(u8, alias.name, "KIMI_API_KEY"));
    }
}
