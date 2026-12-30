//! `ProviderProfile` and `ChannelDescriptor` — the declarative provider
//! extension point (issue #16, delivery slice P0).
//!
//! The rule this module exists to enforce: adding a vendor, region, plan, or
//! account is *data*, not another branch in `main.zig`, `app.zig`, or the
//! client factory. A profile declares identity, channels, protocols, accepted
//! credential kinds, environment aliases, endpoint policy, and its own error
//! classification; the registry and factory consume profiles uniformly.
//!
//! Layering (mirrors the existing `Provider` / `Dialect` split):
//!
//! ```text
//! ProviderProfile   vendor identity, auth kinds, channels, quote/retry hooks
//! Protocol          normalized wire family (already implemented by the clients)
//! Dialect           per-vendor quirks inside one wire family (api/dialect.zig)
//! ```

const std = @import("std");
const ids = @import("ids.zig");
const offer_mod = @import("offer.zig");
const credential = @import("credential.zig");
const controls_mod = @import("controls.zig");

pub const Slug = ids.Slug;
pub const EffectiveLimits = offer_mod.EffectiveLimits;
pub const CapabilityMatrix = offer_mod.CapabilityMatrix;
pub const Quote = offer_mod.Quote;
pub const Usage = offer_mod.Usage;
pub const Availability = offer_mod.Availability;
pub const ControlSpec = controls_mod.ControlSpec;
pub const AuthScheme = credential.AuthScheme;
pub const Vendor = @import("vendor.zig").Vendor;
pub const DialectDeclaration = @import("vendor.zig").Declaration;
pub const RequestProfile = @import("request_profile.zig").RequestProfile;
pub const CredentialKind = credential.CredentialKind;
pub const EnvAlias = credential.EnvAlias;

// ── protocols ────────────────────────────────────────────────────────────────

/// How a transport consumes the channel's URL. The two shapes are a real
/// difference in the existing clients: the Anthropic/OpenAI transports take a
/// complete request URL, while the Gemini transport takes an origin and
/// appends `/v1beta/models/{model}:streamGenerateContent` itself. Declaring the
/// shape keeps endpoint construction honest instead of guessing per vendor.
pub const EndpointShape = enum { absolute_request_url, base_origin };

/// Wire protocol family. `custom` is open by design — the requirement calls for
/// "or future protocol ids" — but a custom protocol must declare its own path
/// and shape, so it can never silently inherit another family's contract.
pub const Protocol = union(enum) {
    anthropic_messages,
    openai_chat,
    openai_responses,
    gemini_generate_content,
    /// Amazon Bedrock Converse (`/model/{modelId}/converse-stream`), framed as
    /// an AWS event stream rather than SSE. Like Gemini, the transport puts
    /// the model into the path itself, so the channel declares an origin.
    bedrock_converse,
    custom: Custom,

    pub const Custom = struct {
        id: []const u8,
        path_suffix: []const u8,
        shape: EndpointShape = .absolute_request_url,
        /// The built-in wire this declarative protocol speaks.
        ///
        /// A relay that serves the OpenAI wire under a different path is a
        /// *path* difference, not a new protocol, and saying so keeps it inside
        /// the declarative schema — no adapter, no code. Null means a genuinely
        /// novel wire format, which has no transport until a reviewed adapter
        /// is registered (P2); that case still fails closed.
        wire: ?Wire = null,
    };

    /// The wire formats a transport exists for.
    pub const Wire = enum {
        anthropic_messages,
        openai_chat,
        openai_responses,
        gemini_generate_content,
        bedrock_converse,

        pub fn parse(text: []const u8) ?Wire {
            inline for (@typeInfo(Wire).@"enum".fields) |field| {
                if (std.mem.eql(u8, text, field.name)) return @field(Wire, field.name);
            }
            return null;
        }
    };

    /// The wire this protocol speaks, if any transport can serve it.
    pub fn wire(self: Protocol) ?Wire {
        return switch (self) {
            .anthropic_messages => .anthropic_messages,
            .openai_chat => .openai_chat,
            .openai_responses => .openai_responses,
            .gemini_generate_content => .gemini_generate_content,
            .bedrock_converse => .bedrock_converse,
            .custom => |value| value.wire,
        };
    }

    pub fn id(self: Protocol) []const u8 {
        return switch (self) {
            .custom => |value| value.id,
            else => @tagName(self),
        };
    }

    pub fn pathSuffix(self: Protocol) []const u8 {
        return switch (self) {
            .anthropic_messages => "/v1/messages",
            .openai_chat => "/chat/completions",
            .openai_responses => "/responses",
            .gemini_generate_content, .bedrock_converse => "",
            .custom => |value| value.path_suffix,
        };
    }

    pub fn shape(self: Protocol) EndpointShape {
        return switch (self) {
            .gemini_generate_content, .bedrock_converse => .base_origin,
            .custom => |value| value.shape,
            else => .absolute_request_url,
        };
    }

    pub fn eql(self: Protocol, other: Protocol) bool {
        return std.mem.eql(u8, self.id(), other.id());
    }

    pub fn parse(text: []const u8) ?Protocol {
        if (std.mem.eql(u8, text, "anthropic_messages")) return .anthropic_messages;
        if (std.mem.eql(u8, text, "openai_chat")) return .openai_chat;
        if (std.mem.eql(u8, text, "openai_responses")) return .openai_responses;
        if (std.mem.eql(u8, text, "gemini_generate_content")) return .gemini_generate_content;
        if (std.mem.eql(u8, text, "bedrock_converse")) return .bedrock_converse;
        return null;
    }
};

// ── endpoint policy ──────────────────────────────────────────────────────────

pub const EndpointError = error{
    InsecureEndpoint,
    ForbiddenEndpointPath,
    MissingRequiredEndpointPath,
    /// The host or path carries percent escapes. An endpoint base is a literal
    /// path; escapes only serve to hide a forbidden fragment from a substring
    /// check while the server still resolves it.
    EncodedEndpointComponent,
    /// The URL embeds userinfo. Credentials travel as a `CredentialRef`, never
    /// inside an endpoint: an endpoint string reaches offer metadata, the
    /// control-plane API, logs, and events, none of which redact it.
    CredentialInEndpoint,
    HostNotAllowed,
    MalformedEndpoint,
    EndpointBufferTooSmall,
    ProtocolNotSupportedByChannel,
};

/// Constraints an explicit `base_url` override must satisfy.
///
/// This is what stops the Coding Plan profile from silently degrading to the
/// general `/api/paas/v4` surface: the override still has to describe the plan
/// endpoint, or it is rejected before any request is built.
pub const EndpointPolicy = struct {
    require_tls: bool = true,
    /// Plaintext loopback stays available so mock-transport tests and local
    /// relays work without weakening the rule for real hosts.
    allow_loopback_plaintext: bool = true,
    forbidden_path_fragments: []const []const u8 = &.{},
    required_path_fragments: []const []const u8 = &.{},
    /// Empty means "any host that satisfies the remaining rules".
    allowed_hosts: []const []const u8 = &.{},

    pub fn validate(self: EndpointPolicy, url: []const u8) EndpointError!void {
        const uri = std.Uri.parse(url) catch return error.MalformedEndpoint;
        const host_component = uri.host orelse return error.MalformedEndpoint;
        var host_buffer: [256]u8 = undefined;
        const host = try literalComponent(host_component, &host_buffer);
        if (host.len == 0) return error.MalformedEndpoint;

        // A `user:password@host` endpoint would put a secret into
        // `ModelOffer.endpoint_ref`, and from there into `model.list`, event
        // payloads, and setup output. Refuse it at the boundary instead of
        // trying to redact it at every consumer.
        if (uri.user != null or uri.password != null) return error.CredentialInEndpoint;

        const is_tls = std.mem.eql(u8, uri.scheme, "https");
        if (!is_tls) {
            if (!std.mem.eql(u8, uri.scheme, "http")) return error.MalformedEndpoint;
            if (self.require_tls and !(self.allow_loopback_plaintext and isLoopback(host)))
                return error.InsecureEndpoint;
        }

        if (self.allowed_hosts.len > 0) {
            var matched = false;
            for (self.allowed_hosts) |allowed| {
                if (std.ascii.eqlIgnoreCase(allowed, host)) matched = true;
            }
            if (!matched) return error.HostNotAllowed;
        }

        var path_buffer: [1024]u8 = undefined;
        const path = try literalComponent(uri.path, &path_buffer);
        for (self.forbidden_path_fragments) |fragment| {
            if (std.mem.indexOf(u8, path, fragment) != null) return error.ForbiddenEndpointPath;
        }
        for (self.required_path_fragments) |fragment| {
            if (std.mem.indexOf(u8, path, fragment) == null) return error.MissingRequiredEndpointPath;
        }
    }

    /// Both the profile-level and route-level policies must pass. Neither can
    /// relax the other; an override has to satisfy the intersection.
    pub fn validateBoth(
        profile_policy: EndpointPolicy,
        route_policy: EndpointPolicy,
        url: []const u8,
    ) EndpointError!void {
        try profile_policy.validate(url);
        try route_policy.validate(url);
    }
};

/// A URI component that must be literal.
///
/// Substring policy on a percent-encoded component is not a check at all:
/// `https://open.bigmodel.cn/api%2Fpaas%2Fv4` does not contain the literal
/// `/api/paas/v4`, yet a server that decodes the path routes it there. Rather
/// than guess which side decodes, reject any escape in an endpoint base — a
/// provider endpoint has no legitimate need for one — and run the policy on
/// bytes that are identical on the wire and in the check.
fn literalComponent(component: std.Uri.Component, buffer: []u8) EndpointError![]const u8 {
    const text = component.toRaw(buffer) catch return error.MalformedEndpoint;
    const encoded = switch (component) {
        .raw => |raw| raw,
        .percent_encoded => |value| value,
    };
    if (!std.mem.eql(u8, text, encoded)) return error.EncodedEndpointComponent;
    if (std.mem.indexOfScalar(u8, text, '%') != null) return error.EncodedEndpointComponent;
    return text;
}

fn isLoopback(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.ascii.eqlIgnoreCase(host, "::1") or
        std.ascii.eqlIgnoreCase(host, "[::1]");
}

// ── channels and inventory ───────────────────────────────────────────────────

pub const ProtocolRoute = struct {
    protocol: Protocol,
    /// Overrides the protocol default for channels with a nonstandard path.
    path_suffix: ?[]const u8 = null,
    policy: EndpointPolicy = .{},
    /// The vendor dialect this route speaks — what the vendor behind the wire
    /// expects inside it (`vendor.zig`). Null infers it from the model name,
    /// which is what every route did before routes could say.
    dialect: ?Vendor = null,
    /// What this route's endpoint requires of every request beyond the
    /// dialect (`request_profile.zig`): headers and body fields another
    /// endpoint of the same wire must not get. Null requires nothing more.
    request_profile: ?RequestProfile = null,

    pub fn suffix(self: ProtocolRoute) []const u8 {
        return self.path_suffix orelse self.protocol.pathSuffix();
    }
};

/// A model this profile serves, as declared by the profile (not guessed from
/// the model name). Channel-level narrowing is applied on top when the catalog
/// materializes offers.
pub const ModelEntry = struct {
    request_model_id: []const u8,
    display_name: []const u8,
    canonical_model_id: ?[]const u8 = null,
    upstream_model_id: ?[]const u8 = null,
    model_variant: ?[]const u8 = null,
    limits: EffectiveLimits = .{},
    capabilities: CapabilityMatrix = .{},
    quote: Quote = .unknown,
    availability: Availability = .available,
    /// Controls this model accepts. Provider-declared; the kernel adds none.
    controls: []const ControlSpec = &.{},
    /// Protocol subset this model is reachable through. Empty = every route the
    /// channel exposes.
    protocols: []const Protocol = &.{},
    /// Overrides the route's dialect for this model, for a channel that serves
    /// models of several vendors over one wire (a gateway). Null keeps the
    /// route's.
    dialect: ?Vendor = null,

    pub fn servesProtocol(self: ModelEntry, protocol: Protocol) bool {
        if (self.protocols.len == 0) return true;
        for (self.protocols) |candidate| if (candidate.eql(protocol)) return true;
        return false;
    }
};

/// One endpoint/deployment/region/plan/account binding.
///
/// A channel may expose several protocols; protocol-specific constraints stay
/// on the route, and the resulting offers stay distinct per protocol.
pub const ChannelDescriptor = struct {
    id: Slug,
    display_name: []const u8,
    /// Origin plus any version prefix, without a trailing slash.
    base_url: []const u8,
    routes: []const ProtocolRoute,
    region: ?[]const u8 = null,
    plan: ?[]const u8 = null,
    account: ?[]const u8 = null,
    /// Channel inventory. Empty = inherit the profile-level inventory.
    models: []const ModelEntry = &.{},
    /// Channel-level narrowing applied over each model's own metadata.
    limits: EffectiveLimits = .{},
    capabilities: CapabilityMatrix = .{},
    quote: Quote = .unknown,
    /// Channel-specific control declaration. Non-empty replaces the model's
    /// own list: a channel can genuinely offer a different control surface.
    controls: []const ControlSpec = &.{},

    pub fn route(self: ChannelDescriptor, protocol: Protocol) ?ProtocolRoute {
        for (self.routes) |candidate| if (candidate.protocol.eql(protocol)) return candidate;
        return null;
    }

    /// Build the URL the transport receives for this protocol.
    ///
    /// `override` replaces the channel base only after it satisfies both the
    /// profile and route endpoint policies — the check happens here so no code
    /// path can construct a request URL that skipped validation.
    pub fn endpointFor(
        self: ChannelDescriptor,
        profile_policy: EndpointPolicy,
        protocol: Protocol,
        override: ?[]const u8,
        buffer: []u8,
    ) EndpointError![]const u8 {
        const selected = self.route(protocol) orelse return error.ProtocolNotSupportedByChannel;
        const base_raw = override orelse self.base_url;
        if (override != null)
            try EndpointPolicy.validateBoth(profile_policy, selected.policy, base_raw);
        const suffix = switch (protocol.shape()) {
            .base_origin => "",
            .absolute_request_url => selected.suffix(),
        };
        const tail_start = std.mem.indexOfAny(u8, base_raw, "?#") orelse base_raw.len;
        const tail = base_raw[tail_start..];
        const base = withoutRepeatedVersion(withoutSuffix(std.mem.trimEnd(u8, base_raw[0..tail_start], "/"), suffix), suffix);
        const len = base.len + suffix.len + tail.len;
        if (len > buffer.len) return error.EndpointBufferTooSmall;
        @memcpy(buffer[0..base.len], base);
        @memcpy(buffer[base.len..][0..suffix.len], suffix);
        @memcpy(buffer[base.len + suffix.len ..][0..tail.len], tail);
        return buffer[0..len];
    }

    fn withoutSuffix(base: []const u8, suffix: []const u8) []const u8 {
        if (suffix.len == 0 or !std.mem.startsWith(u8, suffix, "/")) return base;
        if (!std.mem.endsWith(u8, base, suffix)) return base;
        const cut = base.len - suffix.len;
        const scheme_end = std.mem.indexOf(u8, base, "://") orelse return base;
        const authority_start = scheme_end + "://".len;
        const path_start = std.mem.indexOfAnyPos(u8, base, authority_start, "/?#") orelse return base;
        if (base[path_start] != '/' or cut < path_start) return base;
        return base[0..cut];
    }

    fn withoutRepeatedVersion(base: []const u8, suffix: []const u8) []const u8 {
        const version = "/v1";
        if (!std.mem.startsWith(u8, suffix, version ++ "/") or !std.mem.endsWith(u8, base, version)) return base;
        return base[0 .. base.len - version.len];
    }
};

// ── provider-owned hooks ─────────────────────────────────────────────────────

/// Provider-owned error classification. The kernel decides *policy* (what may
/// be retried); the provider decides *facts* (what this status/body means).
pub const ErrorClass = enum {
    unknown,
    transient_overload,
    rate_limited,
    /// Provider confirmed the access token expired before processing.
    auth_expired,
    auth_invalid,
    quota_exceeded,
    permission_denied,
    bad_request,
    /// The request reached a real host but the wrong API surface.
    wrong_endpoint,
    transport,

    /// Only genuine capacity problems are retried as transport failures.
    /// Invalid key, wrong endpoint, quota, and permission errors must not be.
    pub fn isRetryableTransport(self: ErrorClass) bool {
        return switch (self) {
            .transient_overload, .rate_limited, .transport => true,
            .unknown, .auth_expired, .auth_invalid, .quota_exceeded, .permission_denied, .bad_request, .wrong_endpoint => false,
        };
    }

    /// A single replay is allowed only for a provider-confirmed auth expiry
    /// observed before request processing, and only for a replayable body.
    pub fn allowsSingleAuthReplay(self: ErrorClass) bool {
        return self == .auth_expired;
    }
};

pub const ClassifyFn = *const fn (status: u16, body: []const u8) ErrorClass;

/// Provider-owned pricing. Receives normalized usage plus the resolved route
/// identity and returns a quote or `unknown` — never a fabricated zero.
pub const QuoteFn = *const fn (
    request_model_id: []const u8,
    channel_id: Slug,
    usage: Usage,
) Quote;

/// Default classification shared by profiles without a vendor-specific hook.
/// Deliberately conservative: an unrecognized status is `unknown`, which is
/// not retryable.
pub fn defaultClassifyError(status: u16, body: []const u8) ErrorClass {
    _ = body;
    return switch (status) {
        401 => .auth_expired,
        403 => .permission_denied,
        404 => .wrong_endpoint,
        429 => .rate_limited,
        400, 422 => .bad_request,
        408, 500, 502, 503, 504, 507, 520, 522, 524, 529 => .transient_overload,
        else => .unknown,
    };
}

// ── the profile ──────────────────────────────────────────────────────────────

pub const StartChoice = enum { first_offer, named_only };

pub const ProviderProfile = struct {
    /// Configured instance identity. Two instances may share one
    /// implementation while keeping distinct credentials and channels.
    id: Slug,
    /// Registry implementation key, e.g. `openai` reused by `openai-work` and
    /// `openai-personal`.
    implementation_id: Slug,
    display_name: []const u8,
    /// Configuration-only names. They resolve to `id`; they are never a second
    /// identity and never appear in an offer id.
    aliases: []const []const u8 = &.{},
    channels: []const ChannelDescriptor,
    /// Inventory shared by channels that declare no models of their own.
    models: []const ModelEntry = &.{},
    accepted_credential_kinds: []const CredentialKind,
    env_aliases: []const EnvAlias = &.{},
    auth: AuthScheme = .bearer,
    default_channel: ?Slug = null,
    endpoint_policy: EndpointPolicy = .{},
    classify_error: ClassifyFn = defaultClassifyError,
    quote_hook: ?QuoteFn = null,
    /// RFC 6749 token endpoint for this provider's OAuth kinds. Null means the
    /// profile declares no OAuth lifecycle here.
    oauth_token_url: ?[]const u8 = null,
    /// RFC 6749 authorization endpoint, for the loopback-redirect PKCE login
    /// that obtains the *first* token (issue #33). Null means this profile
    /// offers no browser flow, and the only entry point is an out-of-band
    /// token response.
    oauth_authorize_url: ?[]const u8 = null,
    /// RFC 8628 device authorization endpoint. Declared separately because a
    /// headless or SSH session cannot open a browser and a loopback redirect
    /// has nowhere to land; a provider that supports neither keeps both null.
    oauth_device_authorization_url: ?[]const u8 = null,
    /// The host of the loopback redirect URI. The listener is always on the
    /// IPv4 loopback address; what differs is the name the authorization
    /// server sends the browser back to, which must match the client's
    /// registration byte for byte (`localhost` for the Codex client,
    /// `127.0.0.1` for others).
    oauth_redirect_host: []const u8 = "localhost",
    /// The loopback ports the client registered for its redirect, tried in
    /// this order. Empty: any port will do (1456, then 1457, then one the
    /// kernel picks). Otherwise only these, because a redirect to any other
    /// port is refused; all of them taken fails the sign-in with a message
    /// naming them. Nothing is sent to whatever holds one: it may be another
    /// program's own sign-in.
    oauth_callback_ports: []const u16 = &.{},
    /// Parameters the authorization request carries after the standard ones
    /// (`response_type`, `client_id`, `redirect_uri`, `scope`, PKCE, `state`).
    oauth_authorize_params: []const OAuthParam = &.{},
    /// Where signing out revokes the refresh token before the local login is
    /// deleted. Null: nothing to revoke at, and the login is only deleted.
    oauth_revocation: ?OAuthRevocation = null,
    /// How far the vendor stands behind this profile's OAuth sign-in (plan
    /// §3.1). An `unofficial` one is said before the browser opens.
    oauth_support: SupportLevel = .documented,
    /// The registered OAuth client this installation presents. Both the
    /// interactive grant and the refresh grant send it, so a wrong value
    /// surfaces as `invalid_client` on the very first exchange rather than as
    /// a mysterious expiry later. Null means the profile declares none and the
    /// user must supply one.
    oauth_client_id: ?[]const u8 = null,
    /// Space-separated scopes requested at authorization time. Empty omits the
    /// parameter entirely, which is what a provider that scopes by client
    /// registration expects.
    oauth_scope: []const u8 = "",
    /// Where a user of this provider creates an API key, for the guided
    /// `login --provider` setup of a provider without an OAuth grant. Null
    /// means the provider documents no such page.
    api_key_setup: ?ApiKeySetup = null,
    /// A sign-in on the provider's site that hands back an API key of the
    /// user's own account (OpenRouter's PKCE key grant), rather than OAuth
    /// tokens. Null means the provider offers none.
    key_grant: ?KeyGrant = null,
    /// A subscription plan: a coding plan billed by the month rather than by
    /// the token. The vendors license these for a person working in a coding
    /// tool (Kimi Code: personal, interactive use; the GLM Coding Plan: the
    /// tools Zhipu lists), so a start with nobody at the keyboard (`-p`,
    /// `serve`, a resumed suspension, the REPL reading a pipe) says so once
    /// on stderr. It never refuses: the terms are the vendor's to enforce.
    subscription_plan: bool = false,
    start_choice: StartChoice = .first_offer,

    /// The key page for a channel's region, else the first page.
    pub fn defaultKeyPage(self: ProviderProfile, channel_id: ?Slug) ?KeyPage {
        const setup = self.api_key_setup orelse return null;
        if (setup.pages.len == 0) return null;
        if (channel_id) |id| if (self.channel(id)) |descriptor| if (descriptor.region) |region| {
            for (setup.pages) |page| {
                if (page.region) |page_region| if (std.mem.eql(u8, page_region, region)) return page;
            }
        };
        return setup.pages[0];
    }

    pub fn keyPage(self: ProviderProfile, id: []const u8) ?KeyPage {
        const setup = self.api_key_setup orelse return null;
        for (setup.pages) |page| {
            if (page.id.eqlText(id)) return page;
        }
        return null;
    }

    /// Whether a key can authenticate this provider at all: some credential
    /// kind it accepts is not an OAuth token. One that only signs in
    /// (`chatgpt-codex`) takes none, so it has no key page, no key variable
    /// and no `--api-key` to offer.
    pub fn takesApiKey(self: ProviderProfile) bool {
        for (self.accepted_credential_kinds) |kind| {
            if (!kind.isOAuth()) return true;
        }
        return false;
    }

    /// True when this profile can obtain a first token without the user
    /// producing a token response by other means.
    pub fn declaresInteractiveOAuth(self: ProviderProfile) bool {
        return self.oauth_token_url != null and
            (self.oauth_authorize_url != null or self.oauth_device_authorization_url != null);
    }

    pub fn startChoiceFor(self: ProviderProfile, named: ?[]const u8) StartChoice {
        const name = named orelse return self.start_choice;
        if (self.id.eqlText(name) or !self.matchesName(name)) return self.start_choice;
        return .first_offer;
    }

    pub fn matchesName(self: ProviderProfile, name: []const u8) bool {
        if (self.id.eqlText(name)) return true;
        for (self.aliases) |alias| if (std.mem.eql(u8, alias, name)) return true;
        return false;
    }

    pub fn channel(self: ProviderProfile, id: Slug) ?ChannelDescriptor {
        for (self.channels) |candidate| if (candidate.id.eql(id)) return candidate;
        return null;
    }

    pub fn defaultChannel(self: ProviderProfile) ?ChannelDescriptor {
        if (self.default_channel) |id| return self.channel(id);
        if (self.channels.len > 0) return self.channels[0];
        return null;
    }

    pub fn defaultChannelIn(self: ProviderProfile, region: ?[]const u8) ?ChannelDescriptor {
        const default = self.defaultChannel() orelse return null;
        const wanted = region orelse return default;
        if (default.region) |own| if (std.mem.eql(u8, own, wanted)) return default;
        var same_region: ?ChannelDescriptor = null;
        for (self.channels) |candidate| {
            const candidate_region = candidate.region orelse continue;
            if (!std.mem.eql(u8, candidate_region, wanted)) continue;
            if (sameWires(candidate, default)) return candidate;
            if (same_region == null) same_region = candidate;
        }
        return same_region orelse default;
    }

    fn sameWires(left: ChannelDescriptor, right: ChannelDescriptor) bool {
        if (left.routes.len != right.routes.len) return false;
        for (left.routes) |candidate| if (right.route(candidate.protocol) == null) return false;
        return true;
    }

    pub fn keyRegion(self: ProviderProfile, page_id: ?[]const u8) ?[]const u8 {
        const page = self.keyPage(page_id orelse return null) orelse return null;
        return page.region;
    }

    pub fn inventoryFor(self: ProviderProfile, descriptor: ChannelDescriptor) []const ModelEntry {
        return if (descriptor.models.len > 0) descriptor.models else self.models;
    }

    pub fn canonicalEnvAlias(self: ProviderProfile, kind: CredentialKind) ?[]const u8 {
        for (self.env_aliases) |alias| {
            if (alias.kind == kind and alias.canonical) return alias.name;
        }
        for (self.env_aliases) |alias| {
            if (alias.kind == kind) return alias.name;
        }
        return null;
    }

    pub fn quote(self: ProviderProfile, request_model_id: []const u8, channel_id: Slug, usage: Usage) Quote {
        const hook = self.quote_hook orelse return .unknown;
        return hook(request_model_id, channel_id, usage);
    }
};

/// One parameter of an authorization request (`oauth_authorize_params`).
pub const OAuthParam = struct {
    name: []const u8,
    value: []const u8,
};

/// RFC 7009 token revocation, as a provider takes it (`oauth_revocation`).
/// The request carries the refresh token, hinted as one, and the client it
/// was issued to.
pub const OAuthRevocation = struct {
    url: []const u8,
    body: Body = .form,

    /// `{"token","token_type_hint","client_id"}` as JSON, or the same three
    /// fields as an HTML form (RFC 7009 §2.1).
    pub const Body = enum { json, form };
};

/// How far a vendor stands behind a way of signing in (plan §3.1).
pub const SupportLevel = enum {
    /// The vendor's documentation says a third-party client may use it.
    documented,
    /// No promise at all: it reuses another client's sign-in, can stop
    /// working at any time, and is said to be so before it starts.
    unofficial,
};

/// What an `unofficial` sign-in says before it starts.
pub const UNOFFICIAL_SIGN_IN_NOTICE = "This sign-in is unofficial and may stop working at any time.";

/// One place a user creates an API key for a provider.
pub const KeyPage = struct {
    /// What the CLI names (`--key-page cn-personal`).
    id: Slug,
    /// What the user reads, e.g. "China · Personal Coding Plan".
    label: []const u8,
    /// The page the key is created on. Null for a provider the user
    /// configured (a relay, a local server): the key comes from whoever runs
    /// it, and is only pasted here.
    url: ?[]const u8,
    /// A GET the provider does not bill, carrying the key where the
    /// provider's requests do (`ProviderProfile.auth`): 200 means it accepts
    /// the key; 401/403, or a status `classify_error` reads as an invalid key
    /// or a denial, that it refuses it. Null: keys are stored unchecked.
    check_url: ?[]const u8 = null,
    /// The wire whose model listing `check_url` is (`model_listing.zig`),
    /// when it is one: an Anthropic listing also needs `anthropic-version`.
    check_wire: ?Protocol.Wire = null,
    /// Matched against `ChannelDescriptor.region` to pick the default page.
    region: ?[]const u8 = null,
};

/// A sign-in that ends in an API key of the user's own account
/// (`ProviderProfile.key_grant`): OpenRouter's PKCE flow. It is not OAuth as
/// the rest of this module knows it — no client id, no token endpoint, no
/// refresh — so it declares where it runs instead of reusing the OAuth fields.
///
/// - The browser goes to `<origin><authorize_path>` with a PKCE challenge
///   (S256) and either a loopback `callback_url` or, for a machine without a
///   browser, none: the page then shows the code to paste back.
/// - `POST <origin><exchange_path>` trades the code and the verifier for the
///   key, which is stored like a pasted one (`api_key_setup.kind`).
/// - `GET <origin><key_info_path>` with the key says its label, spending limit
///   and expiry, and is not billed.
/// - Nothing here can delete the key: `<origin><manage_path><sha256 hex of the
///   key>` is the page its owner deletes it on.
pub const KeyGrant = struct {
    /// `https://<host>`, no path. Every address hangs off it, so one override
    /// moves them all (the api layer reads it, never this kernel).
    origin: []const u8,
    authorize_path: []const u8,
    exchange_path: []const u8,
    key_info_path: []const u8,
    manage_path: []const u8,
    /// What the key is called on the provider's site, prefilled.
    key_label: []const u8,
};

/// The guided API-key setup a profile declares (`ProviderProfile.api_key_setup`).
pub const ApiKeySetup = struct {
    /// The kind a pasted key is stored and resolved as.
    kind: CredentialKind,
    pages: []const KeyPage,
    /// One thing the user must know before creating the key.
    note: ?[]const u8 = null,
};

/// Structural validation performed before a profile is admitted to the
/// registry. Catching these at registration keeps every downstream consumer
/// free of "can this even be routed?" defensive code.
pub const ProfileError = error{
    InvalidKeySetup,
    InvalidKeyGrant,
    /// A redirect host the loopback listener cannot answer for, a port 0
    /// among the registered ones, or a revocation endpoint a refresh token
    /// would reach in the clear.
    InvalidOAuthSignIn,
    NoChannels,
    NoRoutes,
    DuplicateChannelId,
    DuplicateProtocolRoute,
    UnknownDefaultChannel,
    NoCredentialKinds,
    EnvAliasKindNotAccepted,
    NoModelInventory,
    InvalidChannelBaseUrl,
};

pub fn validateProfile(profile: ProviderProfile) ProfileError!void {
    if (profile.channels.len == 0) return error.NoChannels;
    if (profile.accepted_credential_kinds.len == 0) return error.NoCredentialKinds;

    for (profile.env_aliases) |alias| {
        var accepted = false;
        for (profile.accepted_credential_kinds) |kind| {
            if (kind == alias.kind) accepted = true;
        }
        if (!accepted) return error.EnvAliasKindNotAccepted;
    }

    for (profile.channels, 0..) |descriptor, index| {
        if (descriptor.routes.len == 0) return error.NoRoutes;
        for (profile.channels[index + 1 ..]) |other| {
            if (descriptor.id.eql(other.id)) return error.DuplicateChannelId;
        }
        for (descriptor.routes, 0..) |current, route_index| {
            for (descriptor.routes[route_index + 1 ..]) |other| {
                if (current.protocol.eql(other.protocol)) return error.DuplicateProtocolRoute;
            }
        }
        // The declared base must satisfy the profile policy *and* every route
        // policy on this channel. Validating only the profile level would let a
        // profile ship a base its own overrides would be rejected for — the
        // declaration and the enforcement would disagree.
        for (descriptor.routes) |route| {
            EndpointPolicy.validateBoth(
                profile.endpoint_policy,
                route.policy,
                descriptor.base_url,
            ) catch return error.InvalidChannelBaseUrl;
        }
        if (profile.inventoryFor(descriptor).len == 0) return error.NoModelInventory;
    }

    if (profile.default_channel) |id| {
        if (profile.channel(id) == null) return error.UnknownDefaultChannel;
    }

    // The listener is on 127.0.0.1 (`net.listenLoopback`): a redirect to any
    // other name would never reach it.
    if (!std.mem.eql(u8, profile.oauth_redirect_host, "localhost") and
        !std.mem.eql(u8, profile.oauth_redirect_host, "127.0.0.1")) return error.InvalidOAuthSignIn;
    for (profile.oauth_callback_ports) |port| if (port == 0) return error.InvalidOAuthSignIn;
    if (profile.oauth_revocation) |revocation| {
        if (!std.mem.startsWith(u8, revocation.url, "https://")) return error.InvalidOAuthSignIn;
    }

    if (profile.api_key_setup) |setup| {
        var accepted = false;
        for (profile.accepted_credential_kinds) |kind| {
            if (kind == setup.kind) accepted = true;
        }
        if (!accepted or setup.pages.len == 0) return error.InvalidKeySetup;
        for (setup.pages, 0..) |page, index| {
            // A page a user is sent to over plain HTTP could be anyone's.
            if (page.url) |url| if (!std.mem.startsWith(u8, url, "https://")) return error.InvalidKeySetup;
            // A check carries the key, so it goes only where the provider's
            // own requests may: https, or plain HTTP that the endpoint policy
            // admits (a loopback server, where a key grant's development
            // origin moves it, `Host.rebaseOrigin`; or a definition that
            // turned TLS off for its own endpoint) — the key travels there
            // with every request anyway.
            if (page.check_url) |url| if (!std.mem.startsWith(u8, url, "https://")) {
                profile.endpoint_policy.validate(url) catch return error.InvalidKeySetup;
            };
            for (setup.pages[index + 1 ..]) |other| {
                if (page.id.eql(other.id)) return error.InvalidKeySetup;
            }
        }
    }

    if (profile.key_grant) |grant| {
        // The key it hands back is stored as the key setup's kind, so a grant
        // without one would store a key nothing resolves. Its exchange carries
        // the code and the verifier, and its answer the key: https only.
        if (profile.api_key_setup == null) return error.InvalidKeyGrant;
        if (!std.mem.startsWith(u8, grant.origin, "https://")) return error.InvalidKeyGrant;
        if (std.mem.indexOfScalar(u8, grant.origin["https://".len..], '/') != null) return error.InvalidKeyGrant;
        for ([_][]const u8{ grant.authorize_path, grant.exchange_path, grant.key_info_path, grant.manage_path }) |path| {
            if (!std.mem.startsWith(u8, path, "/")) return error.InvalidKeyGrant;
        }
        if (grant.key_label.len == 0) return error.InvalidKeyGrant;
    }
}

// ── tests ────────────────────────────────────────────────────────────────────

const TEST_MODELS = [_]ModelEntry{.{ .request_model_id = "m", .display_name = "M" }};

fn testProfile(channels: []const ChannelDescriptor, policy: EndpointPolicy) ProviderProfile {
    return .{
        .id = Slug.lit("test"),
        .implementation_id = Slug.lit("test"),
        .display_name = "Test",
        .channels = channels,
        .models = &TEST_MODELS,
        .accepted_credential_kinds = &.{.api_key},
        .endpoint_policy = policy,
    };
}

test "endpoint construction appends the protocol path to the channel base" {
    const routes = [_]ProtocolRoute{
        .{ .protocol = .openai_chat },
        .{ .protocol = .anthropic_messages },
    };
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("cn"),
        .display_name = "China",
        .base_url = "https://open.bigmodel.cn/api/coding/paas/v4",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{});
    var buffer: [256]u8 = undefined;
    const url = try channels[0].endpointFor(profile.endpoint_policy, .openai_chat, null, &buffer);
    try std.testing.expectEqualStrings(
        "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions",
        url,
    );
}

test "base-origin protocols receive the origin unchanged" {
    const routes = [_]ProtocolRoute{.{ .protocol = .gemini_generate_content }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://generativelanguage.googleapis.com/",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{});
    var buffer: [256]u8 = undefined;
    const url = try channels[0].endpointFor(profile.endpoint_policy, .gemini_generate_content, null, &buffer);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com", url);
}

test "a protocol the channel does not route is rejected, not defaulted" {
    const routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://example.test/v1",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{});
    var buffer: [256]u8 = undefined;
    try std.testing.expectError(
        error.ProtocolNotSupportedByChannel,
        channels[0].endpointFor(profile.endpoint_policy, .anthropic_messages, null, &buffer),
    );
}

test "endpoint policy rejects a forbidden fallback surface in an override" {
    const forbidden = [_][]const u8{"/api/paas/v4"};
    const required = [_][]const u8{"/coding/"};
    const routes = [_]ProtocolRoute{.{
        .protocol = .openai_chat,
        .policy = .{ .required_path_fragments = &required },
    }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("cn-openai"),
        .display_name = "China",
        .base_url = "https://open.bigmodel.cn/api/coding/paas/v4",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{ .forbidden_path_fragments = &forbidden });
    var buffer: [256]u8 = undefined;

    try std.testing.expectError(error.ForbiddenEndpointPath, channels[0].endpointFor(
        profile.endpoint_policy,
        .openai_chat,
        "https://open.bigmodel.cn/api/paas/v4",
        &buffer,
    ));
    try std.testing.expectError(error.MissingRequiredEndpointPath, channels[0].endpointFor(
        profile.endpoint_policy,
        .openai_chat,
        "https://open.bigmodel.cn/api/other/v4",
        &buffer,
    ));
    const accepted = try channels[0].endpointFor(
        profile.endpoint_policy,
        .openai_chat,
        "https://proxy.internal/api/coding/paas/v4",
        &buffer,
    );
    try std.testing.expectEqualStrings("https://proxy.internal/api/coding/paas/v4/chat/completions", accepted);
}

test "endpoint policy requires TLS except on loopback" {
    const routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://example.test/v1",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{});
    var buffer: [256]u8 = undefined;
    try std.testing.expectError(error.InsecureEndpoint, channels[0].endpointFor(
        profile.endpoint_policy,
        .openai_chat,
        "http://public.example/v1",
        &buffer,
    ));
    const loopback = try channels[0].endpointFor(
        profile.endpoint_policy,
        .openai_chat,
        "http://127.0.0.1:8123/v1",
        &buffer,
    );
    try std.testing.expectEqualStrings("http://127.0.0.1:8123/v1/chat/completions", loopback);
}

test "a Messages base ending in /v1 drops it before the route appends /v1/messages, as providers add stores it" {
    const routes = [_]ProtocolRoute{.{ .protocol = .anthropic_messages }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://relay.example/anthropic/v1/",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{});
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "https://relay.example/anthropic/v1/messages",
        try channels[0].endpointFor(profile.endpoint_policy, .anthropic_messages, null, &buffer),
    );
    for ([_][]const u8{ "http://127.0.0.1:8123/v1", "http://127.0.0.1:8123/v1/", "http://127.0.0.1:8123" }) |override| {
        try std.testing.expectEqualStrings(
            "http://127.0.0.1:8123/v1/messages",
            try channels[0].endpointFor(profile.endpoint_policy, .anthropic_messages, override, &buffer),
        );
    }
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/relay/v12/v1/messages",
        try channels[0].endpointFor(profile.endpoint_policy, .anthropic_messages, "http://127.0.0.1:8123/relay/v12", &buffer),
    );
    const declared = [_]ProtocolRoute{.{ .protocol = .{ .custom = .{ .id = "relay_anthropic", .path_suffix = "/v1/messages", .wire = .anthropic_messages } } }};
    const declared_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "http://127.0.0.1:8123/relay/v1",
        .routes = &declared,
    }};
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/relay/v1/messages",
        try declared_channels[0].endpointFor(profile.endpoint_policy, declared[0].protocol, null, &buffer),
    );
    const own_suffix = [_]ProtocolRoute{.{ .protocol = .{ .custom = .{ .id = "relay_messages", .path_suffix = "/messages", .wire = .anthropic_messages } } }};
    const own_suffix_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "http://127.0.0.1:8123/relay/v1",
        .routes = &own_suffix,
    }};
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/relay/v1/messages",
        try own_suffix_channels[0].endpointFor(profile.endpoint_policy, own_suffix[0].protocol, null, &buffer),
    );
    const chat = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const openai = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://relay.example/v1",
        .routes = &chat,
    }};
    try std.testing.expectEqualStrings(
        "https://relay.example/v1/chat/completions",
        try openai[0].endpointFor(profile.endpoint_policy, .openai_chat, null, &buffer),
    );
}

test "endpointFor adds the route suffix to the path and keeps the query and fragment after it" {
    var buffer: [256]u8 = undefined;
    const chat_routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const chat_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://relay.example/v1",
        .routes = &chat_routes,
    }};
    const chat_profile = testProfile(&chat_channels, .{});
    for ([_]struct { override: []const u8, want: []const u8 }{
        .{ .override = "http://127.0.0.1:8123/openai/deployments/d?api-version=2024-10-21", .want = "http://127.0.0.1:8123/openai/deployments/d/chat/completions?api-version=2024-10-21" },
        .{ .override = "http://127.0.0.1:8123/openai/deployments/d/chat/completions?api-version=2024-10-21", .want = "http://127.0.0.1:8123/openai/deployments/d/chat/completions?api-version=2024-10-21" },
        .{ .override = "http://127.0.0.1:8123/openai/deployments/d?api-version=2024-10-21&user=a", .want = "http://127.0.0.1:8123/openai/deployments/d/chat/completions?api-version=2024-10-21&user=a" },
        .{ .override = "http://127.0.0.1:8123/openai/deployments/d?user=a&api-version=2024-10-21", .want = "http://127.0.0.1:8123/openai/deployments/d/chat/completions?user=a&api-version=2024-10-21" },
        .{ .override = "http://127.0.0.1:8123/openai/deployments/d/?api-version=2024-10-21", .want = "http://127.0.0.1:8123/openai/deployments/d/chat/completions?api-version=2024-10-21" },
        .{ .override = "http://127.0.0.1:8123/openai/deployments/d/chat/completions/?api-version=2024-10-21", .want = "http://127.0.0.1:8123/openai/deployments/d/chat/completions?api-version=2024-10-21" },
        .{ .override = "http://127.0.0.1:8123/v1?api-version=2024-10-21", .want = "http://127.0.0.1:8123/v1/chat/completions?api-version=2024-10-21" },
        .{ .override = "http://127.0.0.1:8123/v1/?api-version=2024-10-21#top", .want = "http://127.0.0.1:8123/v1/chat/completions?api-version=2024-10-21#top" },
        .{ .override = "http://127.0.0.1:8123/v1#top", .want = "http://127.0.0.1:8123/v1/chat/completions#top" },
        .{ .override = "http://127.0.0.1:8123?api-version=2024-10-21", .want = "http://127.0.0.1:8123/chat/completions?api-version=2024-10-21" },
    }) |case| {
        try std.testing.expectEqualStrings(
            case.want,
            try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, case.override, &buffer),
        );
    }

    const messages_routes = [_]ProtocolRoute{.{ .protocol = .anthropic_messages }};
    const messages_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("anthropic"),
        .display_name = "Anthropic",
        .base_url = "https://relay.example/anthropic",
        .routes = &messages_routes,
    }};
    const messages_profile = testProfile(&messages_channels, .{});
    for ([_][]const u8{
        "http://127.0.0.1:8123/anthropic?api-version=1",
        "http://127.0.0.1:8123/anthropic/?api-version=1",
        "http://127.0.0.1:8123/anthropic/v1?api-version=1",
        "http://127.0.0.1:8123/anthropic/v1/?api-version=1",
        "http://127.0.0.1:8123/anthropic/v1/messages?api-version=1",
    }) |override| {
        try std.testing.expectEqualStrings(
            "http://127.0.0.1:8123/anthropic/v1/messages?api-version=1",
            try messages_channels[0].endpointFor(messages_profile.endpoint_policy, .anthropic_messages, override, &buffer),
        );
    }

    var small: [50]u8 = undefined;
    try std.testing.expectError(
        error.EndpointBufferTooSmall,
        chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, "http://127.0.0.1:8123/v1?api-version=2024-10-21", &small),
    );
}

test "endpointFor strips the route's own suffix for every protocol, leaving other suffixes alone" {
    var buffer: [256]u8 = undefined;
    const chat_routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const chat_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://api.deepseek.com",
        .routes = &chat_routes,
    }};
    const chat_profile = testProfile(&chat_channels, .{});
    for ([_][]const u8{
        "https://api.deepseek.com",
        "https://api.deepseek.com/",
        "https://api.deepseek.com/chat/completions",
        "https://api.deepseek.com/chat/completions/",
    }) |override| {
        try std.testing.expectEqualStrings(
            "https://api.deepseek.com/chat/completions",
            try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, override, &buffer),
        );
    }
    for ([_][]const u8{
        "http://127.0.0.1:8123/v1",
        "http://127.0.0.1:8123/v1/chat/completions",
        "http://127.0.0.1:8123/v1/chat/completions/",
    }) |override| {
        try std.testing.expectEqualStrings(
            "http://127.0.0.1:8123/v1/chat/completions",
            try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, override, &buffer),
        );
    }
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/v1/responses/chat/completions",
        try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, "http://127.0.0.1:8123/v1/responses", &buffer),
    );
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/v1/mychat/completions/chat/completions",
        try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, "http://127.0.0.1:8123/v1/mychat/completions", &buffer),
    );
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/v1/chat/completions/chat/completions",
        try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, "http://127.0.0.1:8123/v1/chat/completions/chat/completions", &buffer),
    );
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/v1/CHAT/COMPLETIONS/chat/completions",
        try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, "http://127.0.0.1:8123/v1/CHAT/COMPLETIONS", &buffer),
    );
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/v1/chat/completions?api-version=2024-01",
        try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, "http://127.0.0.1:8123/v1/chat/completions?api-version=2024-01", &buffer),
    );
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/v1/chat/completions?next=/chat/completions",
        try chat_channels[0].endpointFor(chat_profile.endpoint_policy, .openai_chat, "http://127.0.0.1:8123/v1?next=/chat/completions", &buffer),
    );

    const responses_routes = [_]ProtocolRoute{.{ .protocol = .openai_responses }};
    const responses_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://api.openai.com/v1",
        .routes = &responses_routes,
    }};
    const responses_profile = testProfile(&responses_channels, .{});
    for ([_][]const u8{
        "http://127.0.0.1:8123/v1",
        "http://127.0.0.1:8123/v1/responses",
        "http://127.0.0.1:8123/v1/responses/",
    }) |override| {
        try std.testing.expectEqualStrings(
            "http://127.0.0.1:8123/v1/responses",
            try responses_channels[0].endpointFor(responses_profile.endpoint_policy, .openai_responses, override, &buffer),
        );
    }
    try std.testing.expectEqualStrings(
        "https://responses/responses",
        try responses_channels[0].endpointFor(responses_profile.endpoint_policy, .openai_responses, "https://responses", &buffer),
    );

    const messages_routes = [_]ProtocolRoute{.{ .protocol = .anthropic_messages }};
    const messages_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("anthropic"),
        .display_name = "Anthropic",
        .base_url = "https://api.deepseek.com/anthropic",
        .routes = &messages_routes,
    }};
    const messages_profile = testProfile(&messages_channels, .{});
    for ([_][]const u8{
        "http://127.0.0.1:8123/anthropic",
        "http://127.0.0.1:8123/anthropic/v1",
        "http://127.0.0.1:8123/anthropic/v1/messages",
        "http://127.0.0.1:8123/anthropic/v1/messages/",
        "http://127.0.0.1:8123/anthropic/v1/v1/messages",
    }) |override| {
        try std.testing.expectEqualStrings(
            "http://127.0.0.1:8123/anthropic/v1/messages",
            try messages_channels[0].endpointFor(messages_profile.endpoint_policy, .anthropic_messages, override, &buffer),
        );
    }

    const custom_routes = [_]ProtocolRoute{.{ .protocol = .{ .custom = .{ .id = "relay_openai", .path_suffix = "/completions", .wire = .openai_chat } } }};
    const custom_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "http://127.0.0.1:8123/relay/v1",
        .routes = &custom_routes,
    }};
    const custom_profile = testProfile(&custom_channels, .{});
    for ([_][]const u8{
        "http://127.0.0.1:8123/relay/v1",
        "http://127.0.0.1:8123/relay/v1/completions",
        "http://127.0.0.1:8123/relay/v1/completions/",
    }) |override| {
        try std.testing.expectEqualStrings(
            "http://127.0.0.1:8123/relay/v1/completions",
            try custom_channels[0].endpointFor(custom_profile.endpoint_policy, custom_routes[0].protocol, override, &buffer),
        );
    }

    const bare_suffix_routes = [_]ProtocolRoute{.{ .protocol = .{ .custom = .{ .id = "bare_openai", .path_suffix = "completions", .wire = .openai_chat } } }};
    const bare_suffix_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "http://127.0.0.1:8123/relay/v1",
        .routes = &bare_suffix_routes,
    }};
    const bare_suffix_profile = testProfile(&bare_suffix_channels, .{});
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123/relay/v1/mycompletionscompletions",
        try bare_suffix_channels[0].endpointFor(bare_suffix_profile.endpoint_policy, bare_suffix_routes[0].protocol, "http://127.0.0.1:8123/relay/v1/mycompletions", &buffer),
    );

    const gemini_routes = [_]ProtocolRoute{.{ .protocol = .gemini_generate_content }};
    const gemini_channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://generativelanguage.googleapis.com",
        .routes = &gemini_routes,
    }};
    const gemini_profile = testProfile(&gemini_channels, .{});
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8123",
        try gemini_channels[0].endpointFor(gemini_profile.endpoint_policy, .gemini_generate_content, "http://127.0.0.1:8123/", &buffer),
    );
}

test "endpoint policy can pin allowed hosts" {
    const hosts = [_][]const u8{"api.z.ai"};
    const routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("global"),
        .display_name = "Global",
        .base_url = "https://api.z.ai/api/coding/paas/v4",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{ .allowed_hosts = &hosts });
    var buffer: [256]u8 = undefined;
    try std.testing.expectError(error.HostNotAllowed, channels[0].endpointFor(
        profile.endpoint_policy,
        .openai_chat,
        "https://evil.test/api/coding/paas/v4",
        &buffer,
    ));
}

test "profile validation rejects structurally impossible profiles" {
    const routes = [_]ProtocolRoute{ .{ .protocol = .openai_chat }, .{ .protocol = .openai_chat } };
    const dup_routes = [_]ChannelDescriptor{.{
        .id = Slug.lit("a"),
        .display_name = "A",
        .base_url = "https://example.test/v1",
        .routes = &routes,
    }};
    try std.testing.expectError(error.DuplicateProtocolRoute, validateProfile(testProfile(&dup_routes, .{})));

    const one_route = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const dup_channels = [_]ChannelDescriptor{
        .{ .id = Slug.lit("a"), .display_name = "A", .base_url = "https://example.test/v1", .routes = &one_route },
        .{ .id = Slug.lit("a"), .display_name = "A2", .base_url = "https://example.test/v2", .routes = &one_route },
    };
    try std.testing.expectError(error.DuplicateChannelId, validateProfile(testProfile(&dup_channels, .{})));

    var no_models = testProfile(dup_channels[0..1], .{});
    no_models.models = &.{};
    try std.testing.expectError(error.NoModelInventory, validateProfile(no_models));

    var bad_default = testProfile(dup_channels[0..1], .{});
    bad_default.default_channel = Slug.lit("missing");
    try std.testing.expectError(error.UnknownDefaultChannel, validateProfile(bad_default));

    var stray_alias = testProfile(dup_channels[0..1], .{});
    const aliases = [_]EnvAlias{.{ .name = "X", .kind = .metask_oauth }};
    stray_alias.env_aliases = &aliases;
    try std.testing.expectError(error.EnvAliasKindNotAccepted, validateProfile(stray_alias));
}

test "error classes separate capacity problems from auth and quota" {
    try std.testing.expect(ErrorClass.transient_overload.isRetryableTransport());
    try std.testing.expect(ErrorClass.rate_limited.isRetryableTransport());
    try std.testing.expect(!ErrorClass.auth_invalid.isRetryableTransport());
    try std.testing.expect(!ErrorClass.quota_exceeded.isRetryableTransport());
    try std.testing.expect(!ErrorClass.permission_denied.isRetryableTransport());
    try std.testing.expect(!ErrorClass.wrong_endpoint.isRetryableTransport());
    try std.testing.expect(!ErrorClass.unknown.isRetryableTransport());
    try std.testing.expect(ErrorClass.auth_expired.allowsSingleAuthReplay());
    try std.testing.expect(!ErrorClass.auth_invalid.allowsSingleAuthReplay());
}

test "protocol ids and path suffixes are explicit, never inferred" {
    try std.testing.expectEqualStrings("openai_chat", (Protocol{ .openai_chat = {} }).id());
    try std.testing.expectEqualStrings("/v1/messages", (Protocol{ .anthropic_messages = {} }).pathSuffix());
    try std.testing.expectEqualStrings("/responses", (Protocol{ .openai_responses = {} }).pathSuffix());
    try std.testing.expectEqual(EndpointShape.base_origin, (Protocol{ .gemini_generate_content = {} }).shape());
    const custom = Protocol{ .custom = .{ .id = "vendor_v2", .path_suffix = "/v2/generate" } };
    try std.testing.expectEqualStrings("vendor_v2", custom.id());
    try std.testing.expect(!custom.eql(.openai_chat));
    try std.testing.expect(Protocol.parse("vendor_v2") == null);
}

test "aliases resolve to the profile id without becoming a second identity" {
    const routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("cn-openai"),
        .display_name = "China",
        .base_url = "https://example.test/v1",
        .routes = &routes,
    }};
    var profile = testProfile(&channels, .{});
    const aliases = [_][]const u8{"glm-coding-plan"};
    profile.aliases = &aliases;
    try std.testing.expect(profile.matchesName("test"));
    try std.testing.expect(profile.matchesName("glm-coding-plan"));
    try std.testing.expect(!profile.matchesName("glm"));
}

test "a percent-encoded path cannot smuggle a forbidden fragment past the policy" {
    const forbidden = [_][]const u8{"/api/paas/v4"};
    const routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("cn-openai"),
        .display_name = "China",
        .base_url = "https://open.bigmodel.cn/api/coding/paas/v4",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{ .forbidden_path_fragments = &forbidden });
    var buffer: [256]u8 = undefined;

    // Encoded separators do not contain the literal fragment, but a server that
    // decodes the path routes it to exactly the forbidden surface.
    for ([_][]const u8{
        "https://open.bigmodel.cn/api%2Fpaas%2Fv4",
        "https://open.bigmodel.cn/api%2fpaas%2fv4",
        "https://open.bigmodel.cn/%61pi/paas/v4",
    }) |smuggled| {
        try std.testing.expectError(error.EncodedEndpointComponent, channels[0].endpointFor(
            profile.endpoint_policy,
            .openai_chat,
            smuggled,
            &buffer,
        ));
    }

    // An encoded host is refused for the same reason.
    try std.testing.expectError(error.EncodedEndpointComponent, channels[0].endpointFor(
        profile.endpoint_policy,
        .openai_chat,
        "https://open%2Ebigmodel%2Ecn/api/coding/paas/v4",
        &buffer,
    ));
}

test "loopback detection is case insensitive" {
    const routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("default"),
        .display_name = "Default",
        .base_url = "https://example.test/v1",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{});
    var buffer: [256]u8 = undefined;
    const url = try channels[0].endpointFor(
        profile.endpoint_policy,
        .openai_chat,
        "http://LocalHost:8123/v1",
        &buffer,
    );
    try std.testing.expectEqualStrings("http://LocalHost:8123/v1/chat/completions", url);
}

test "profile validation proves each channel base satisfies its own route policy" {
    // A channel whose declared base does not satisfy its route's required
    // fragment is a profile bug: overrides would be rejected for a URL shape
    // the profile itself ships.
    const required = [_][]const u8{"/coding/"};
    const routes = [_]ProtocolRoute{.{
        .protocol = .openai_chat,
        .policy = .{ .required_path_fragments = &required },
    }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("bad"),
        .display_name = "Bad",
        .base_url = "https://vendor.test/api/paas/v4",
        .routes = &routes,
    }};
    try std.testing.expectError(
        error.InvalidChannelBaseUrl,
        validateProfile(testProfile(&channels, .{})),
    );
}

test "an endpoint may not carry credentials in its userinfo" {
    const routes = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]ChannelDescriptor{.{
        .id = Slug.lit("relay"),
        .display_name = "Relay",
        .base_url = "https://relay.internal/v1",
        .routes = &routes,
    }};
    const profile = testProfile(&channels, .{});
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{
        "https://sk-secret-key@relay.internal/v1",
        "https://user:sk-secret@relay.internal/v1",
        "http://tok@127.0.0.1:8123/v1",
    }) |with_credential| {
        try std.testing.expectError(error.CredentialInEndpoint, channels[0].endpointFor(
            profile.endpoint_policy,
            .openai_chat,
            with_credential,
            &buffer,
        ));
    }
    // The declared bases of every built-in profile are checked the same way by
    // `validateProfile`, so a profile cannot ship one either.
}

test "a key setup is admitted only with an accepted kind and https pages of distinct ids" {
    const one_route = [_]ProtocolRoute{.{ .protocol = .openai_chat }};
    const channels = [_]ChannelDescriptor{
        .{ .id = Slug.lit("cn"), .display_name = "China", .base_url = "https://example.test/v1", .routes = &one_route, .region = "cn" },
    };
    const good_pages = [_]KeyPage{
        .{ .id = Slug.lit("global"), .label = "Global", .url = "https://example.test/global/keys", .region = "global" },
        .{ .id = Slug.lit("cn"), .label = "China", .url = "https://example.test/cn/keys", .check_url = "https://example.test/v1/models", .region = "cn" },
    };
    var profile = testProfile(&channels, .{});
    profile.api_key_setup = .{ .kind = .api_key, .pages = &good_pages };
    try validateProfile(profile);
    // The default page follows the channel's region, else the first page.
    try std.testing.expectEqualStrings("cn", profile.defaultKeyPage(Slug.lit("cn")).?.id.slice());
    try std.testing.expectEqualStrings("global", profile.defaultKeyPage(null).?.id.slice());
    try std.testing.expectEqualStrings("global", profile.keyPage("global").?.id.slice());
    try std.testing.expect(profile.keyPage("missing") == null);

    profile.api_key_setup = .{ .kind = .zai_coding_plan_api_key, .pages = &good_pages };
    try std.testing.expectError(error.InvalidKeySetup, validateProfile(profile));
    profile.api_key_setup = .{ .kind = .api_key, .pages = &.{} };
    try std.testing.expectError(error.InvalidKeySetup, validateProfile(profile));
    const plain_page = [_]KeyPage{.{ .id = Slug.lit("a"), .label = "A", .url = "http://example.test/keys" }};
    profile.api_key_setup = .{ .kind = .api_key, .pages = &plain_page };
    try std.testing.expectError(error.InvalidKeySetup, validateProfile(profile));
    const plain_check = [_]KeyPage{.{ .id = Slug.lit("a"), .label = "A", .url = "https://example.test/keys", .check_url = "http://example.test/models" }};
    profile.api_key_setup = .{ .kind = .api_key, .pages = &plain_check };
    try std.testing.expectError(error.InvalidKeySetup, validateProfile(profile));
    const twice = [_]KeyPage{
        .{ .id = Slug.lit("a"), .label = "A", .url = "https://example.test/a" },
        .{ .id = Slug.lit("a"), .label = "A again", .url = "https://example.test/b" },
    };
    profile.api_key_setup = .{ .kind = .api_key, .pages = &twice };
    try std.testing.expectError(error.InvalidKeySetup, validateProfile(profile));

    // A configured provider's setup: no page to send anyone to, and a check
    // on the loopback server its requests go to — plain HTTP the endpoint
    // policy admits there, and nowhere else.
    const local = [_]KeyPage{.{ .id = Slug.lit("key"), .label = "Local", .url = null, .check_url = "http://127.0.0.1:8000/v1/models", .check_wire = .openai_chat }};
    profile.api_key_setup = .{ .kind = .api_key, .pages = &local };
    try validateProfile(profile);
    for ([_][]const u8{ "http://relay.example.test/v1/models", "http://user:pw@127.0.0.1:8000/v1/models", "http://127.0.0.1:8000/v1%2fmodels" }) |check| {
        const refused = [_]KeyPage{.{ .id = Slug.lit("key"), .label = "Local", .url = null, .check_url = check }};
        profile.api_key_setup = .{ .kind = .api_key, .pages = &refused };
        try std.testing.expectError(error.InvalidKeySetup, validateProfile(profile));
    }
    // A definition that turned TLS off for its own endpoint may check there.
    profile.endpoint_policy = .{ .require_tls = false };
    const docker = [_]KeyPage{.{ .id = Slug.lit("key"), .label = "Docker", .url = null, .check_url = "http://host.docker.internal:3456/v1/models" }};
    profile.api_key_setup = .{ .kind = .api_key, .pages = &docker };
    try validateProfile(profile);
}

test "a sign-in's redirect host, ports and revocation are checked at registration" {
    const one_route = [_]ProtocolRoute{.{ .protocol = .openai_responses }};
    const channels = [_]ChannelDescriptor{
        .{ .id = Slug.lit("default"), .display_name = "Default", .base_url = "https://example.test/v1", .routes = &one_route },
    };
    var profile = testProfile(&channels, .{});
    profile.oauth_redirect_host = "127.0.0.1";
    profile.oauth_callback_ports = &.{ 1455, 1457 };
    profile.oauth_revocation = .{ .url = "https://auth.example.test/oauth/revoke", .body = .json };
    try validateProfile(profile);
    // The listener is on 127.0.0.1: a redirect to any other name never reaches it.
    profile.oauth_redirect_host = "[::1]";
    try std.testing.expectError(error.InvalidOAuthSignIn, validateProfile(profile));
    profile.oauth_redirect_host = "example.test";
    try std.testing.expectError(error.InvalidOAuthSignIn, validateProfile(profile));
    profile.oauth_redirect_host = "localhost";
    // Port 0 is "any port", which a registered redirect cannot be.
    profile.oauth_callback_ports = &.{ 1455, 0 };
    try std.testing.expectError(error.InvalidOAuthSignIn, validateProfile(profile));
    profile.oauth_callback_ports = &.{1455};
    // A refresh token is never sent in the clear.
    profile.oauth_revocation = .{ .url = "http://auth.example.test/oauth/revoke" };
    try std.testing.expectError(error.InvalidOAuthSignIn, validateProfile(profile));
}

test "defaultClassifyError marks transient gateway and timeout statuses retryable" {
    for ([_]u16{ 408, 500, 502, 503, 504, 507, 520, 522, 524, 529 }) |status| {
        const class = defaultClassifyError(status, "");
        try std.testing.expectEqual(ErrorClass.transient_overload, class);
        try std.testing.expect(class.isRetryableTransport());
    }
    for ([_]u16{ 409, 501 }) |status| {
        const class = defaultClassifyError(status, "");
        try std.testing.expectEqual(ErrorClass.unknown, class);
        try std.testing.expect(!class.isRetryableTransport());
    }
    try std.testing.expectEqual(ErrorClass.rate_limited, defaultClassifyError(429, ""));
    try std.testing.expectEqual(ErrorClass.bad_request, defaultClassifyError(400, ""));
    try std.testing.expect(!defaultClassifyError(400, "").isRetryableTransport());
}
