const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const catalog_mod = @import("catalog.zig");
const platform = @import("platform");
const time = @import("metacodes-base").util.time;
const ai = @import("metacodes-ai");
const provider_host = ai.provider.host;
const control_plane = ai.provider.control_plane;
const selection_mod = ai.provider.selection;
const registry_mod = ai.provider.registry;
const controls_mod = ai.provider.controls;
const offer_mod = ai.provider.offer;
const ids = ai.provider.ids;
const selection_credentials = ai.api.selection_credentials;
const runtime_binding = ai.provider.runtime_binding;
const provider_oauth = ai.provider.oauth;
const oauth_exchange = ai.api.oauth_exchange;
const credential = ai.provider.credential;
const session_route = @import("session_route.zig");
const model_tiers = ai.api.model_tiers;
const codex_usage = ai.api.codex_usage;
const types = ai.types;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;
const ModelOffer = offer_mod.ModelOffer;
const Slug = ids.Slug;

const EFFORT_CONTROL = "reasoning_effort";

const ListRequest = struct {
    provider: ?[]const u8 = null,
    search: ?[]const u8 = null,
    protocol: ?[]const u8 = null,
    capability: ?[]const u8 = null,
    offset: usize = 0,
    limit: usize = 0,
    refresh: bool = false,
};

const ValidateRequest = struct {
    provider: []const u8,
    model: ?[]const u8 = null,
    offer_id: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};

const ResolveRequest = struct {
    input: []const u8,
    provider: ?[]const u8 = null,
};

const QuotaRequest = struct {
    status: u16,
    body: []const u8,
    offset_minutes: ?i32 = null,
};

const Catalog = struct {
    root: []const u8,
    host: *provider_host.Host,
    refresh: catalog_mod.Refresh,

    fn init(failure: *Failure, refresh: bool) Error!Catalog {
        const root = try auth.resolvedRoot(failure);
        const built = try catalog_mod.build(failure, root, refresh);
        return .{ .root = root, .host = built.host, .refresh = built.refresh };
    }

    fn deinit(self: *Catalog) void {
        self.host.destroy();
    }

    fn defaultOffer(self: *Catalog) ?*const ModelOffer {
        const chosen = self.host.kernel.effectiveSelection() orelse return null;
        const resolution = selection_mod.resolve(self.host.kernel.catalogSnapshot(), chosen) catch return null;
        return resolution.primary();
    }
};

pub fn listOffers(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ListRequest, arena, request_json, failure);
    const capability: ?offer_mod.Capability = if (request.capability) |name|
        std.meta.stringToEnum(offer_mod.Capability, name) orelse return provider.invalid(failure, "unknown_capability", &.{.{ .key = "capability", .value = name }})
    else
        null;
    var catalog = try Catalog.init(failure, request.refresh);
    defer catalog.deinit();
    const provider_id: ?Slug = if (request.provider) |name|
        (catalog.host.registry.find(name) orelse return provider.invalid(failure, "unknown_provider", &.{.{ .key = "provider", .value = name }})).id
    else
        null;
    var offers: std.ArrayList(control_plane.OfferSummary) = .empty;
    const page = catalog.host.kernel.modelList(.{}, .{
        .provider_id = provider_id,
        .search = request.search,
        .protocol = request.protocol,
        .requires_capability = capability,
        .offset = request.offset,
        .limit = request.limit,
    }, arena, &offers) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        else => auth.refuse(failure, wire.STATUS_CORE_ERROR, "the model catalog cannot be read"),
    };
    var out = Writer.init();
    defer out.deinit();
    writeList(&out, &catalog, page) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeList(out: *Writer, catalog: *Catalog, page: control_plane.ListPage) !void {
    try auth.writeHostNotices(out, catalog.host);
    try out.raw("\"catalog_revision\":");
    try out.number(@intFromEnum(page.meta.catalog_revision));
    try out.raw(",\"refresh\":");
    switch (catalog.refresh) {
        .not_asked => try out.raw("null"),
        .listed => try out.raw("{\"provider\":\"metask\",\"outcome\":\"listed\",\"reason\":null}"),
        .not_signed_in => try out.raw("{\"provider\":\"metask\",\"outcome\":\"not_signed_in\",\"reason\":null}"),
        .failed => |reason| {
            try out.raw("{\"provider\":\"metask\",\"outcome\":\"failed\",\"reason\":");
            try out.string(reason);
            try out.raw("}");
        },
    }
    try out.raw(",\"total\":");
    try out.number(page.total);
    try out.raw(",\"truncated\":");
    try out.boolean(page.truncated);
    try out.raw(",\"offers\":[");
    const stored = catalog.defaultOffer();
    for (page.offers, 0..) |*summary, index| {
        if (index > 0) try out.raw(",");
        const is_default = if (stored) |offer| offer.offer_id.eql(summary.offer_id) else false;
        try writeOffer(out, summary, is_default);
    }
    try out.raw("]}");
}

fn writeOffer(out: *Writer, offer: *const control_plane.OfferSummary, is_default: bool) !void {
    const rendered = offer.offer_id.render();
    try out.raw("{\"offer_id\":");
    try out.string(&rendered);
    try out.raw(",\"offer_revision\":");
    try out.number(offer.offer_revision);
    try out.raw(",\"provider\":");
    try out.string(offer.provider_id.slice());
    try out.raw(",\"channel\":");
    try out.string(offer.channel_id.slice());
    try out.raw(",\"model\":");
    try out.string(offer.request_model_id);
    try out.raw(",\"display_name\":");
    try out.string(offer.display_name);
    try out.raw(",\"canonical_model\":");
    try out.optionalString(offer.canonical_model_id);
    try out.raw(",\"upstream_model\":");
    try out.optionalString(offer.upstream_model_id);
    try out.raw(",\"protocol\":");
    try out.string(offer.protocol);
    try out.raw(",\"endpoint\":");
    try out.string(offer.endpoint_ref);
    try out.raw(",\"region\":");
    try out.optionalString(offer.region);
    try out.raw(",\"plan\":");
    try out.optionalString(offer.plan);
    try out.raw(",\"availability\":");
    try out.string(@tagName(offer.availability));
    try out.raw(",\"health\":");
    try out.string(@tagName(offer.health.status));
    try out.raw(",\"default\":");
    try out.boolean(is_default);
    try out.raw(",\"limits\":{\"context_window\":");
    try out.optionalNumber(offer.limits.context_window);
    try out.raw(",\"max_input_tokens\":");
    try out.optionalNumber(offer.limits.max_input_tokens);
    try out.raw(",\"max_output_tokens\":");
    try out.optionalNumber(offer.limits.max_output_tokens);
    try out.raw("},\"capabilities\":{");
    inline for (@typeInfo(offer_mod.Capability).@"enum".fields, 0..) |field, index| {
        if (index > 0) try out.raw(",");
        try out.string(field.name);
        try out.raw(":");
        try out.string(@tagName(offer.capabilities.get(@field(offer_mod.Capability, field.name))));
    }
    try out.raw("},\"price\":");
    try writePrice(out, offer.quote);
    try out.raw(",\"controls\":[");
    for (offer.controls, 0..) |control, index| {
        if (index > 0) try out.raw(",");
        try writeControl(out, control);
    }
    try out.raw("]}");
}

fn writePrice(out: *Writer, quote: offer_mod.Quote) !void {
    const priced = quote.priced() orelse return out.raw("null");
    try out.raw("{\"currency\":");
    try out.string(&priced.currency.code);
    try out.raw(",\"unit\":");
    try out.string(@tagName(priced.billing_unit));
    try out.raw(",\"input_micros\":");
    try out.optionalNumber(priced.input_price_micros);
    try out.raw(",\"output_micros\":");
    try out.optionalNumber(priced.output_price_micros);
    try out.raw(",\"cached_input_micros\":");
    try out.optionalNumber(priced.cached_input_price_micros);
    try out.raw(",\"cache_write_micros\":");
    try out.optionalNumber(priced.cache_write_price_micros);
    try out.raw(",\"estimated\":");
    try out.boolean(priced.estimated);
    try out.raw("}");
}

fn writeControl(out: *Writer, control: controls_mod.ControlSpec) !void {
    try out.raw("{\"id\":");
    try out.string(control.id);
    try out.raw(",\"label\":");
    try out.string(control.label);
    try out.raw(",\"kind\":");
    try out.string(@tagName(control.kind));
    try out.raw(",\"values\":[");
    for (control.allowed_values, 0..) |value, index| {
        if (index > 0) try out.raw(",");
        try out.string(value);
    }
    try out.raw("],\"min\":");
    try out.optionalNumber(if (control.range) |range| range.min else null);
    try out.raw(",\"max\":");
    try out.optionalNumber(if (control.range) |range| range.max else null);
    try out.raw(",\"default\":");
    try writeValue(out, control.default_value);
    try out.raw(",\"confirmation_required\":");
    try out.boolean(control.confirmation_required);
    try out.raw(",\"warning\":");
    try out.optionalString(control.cost_latency_warning);
    try out.raw("}");
}

fn writeValue(out: *Writer, value: ?controls_mod.Value) !void {
    const found = value orelse return out.raw("null");
    switch (found) {
        .text => |text| try out.string(text.slice()),
        .number => |number| try out.number(number),
        .boolean => |flag| try out.boolean(flag),
        .object => |json| try out.raw(json.slice()),
    }
}

pub fn validateSelection(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ValidateRequest, arena, request_json, failure);
    var catalog = try Catalog.init(failure, false);
    defer catalog.deinit();
    const profile = catalog.host.registry.find(request.provider) orelse
        return provider.invalid(failure, "unknown_provider", &.{.{ .key = "provider", .value = request.provider }});
    var out = Writer.init();
    defer out.deinit();
    if (request.model == null and request.offer_id == null) return provider.invalid(failure, "missing_model", &.{});
    const found = if (request.offer_id) |offer_id|
        provider.findOfferById(catalog.host, profile.id, offer_id)
    else
        provider.findOffer(catalog.host, profile.id, request.model.?);
    const offer = found orelse {
        writeVerdict(&out, null, false, if (request.offer_id != null) "unknown_offer" else "unknown_model", null, null) catch return auth.outOfMemory(failure);
        return out.finish() catch auth.outOfMemory(failure);
    };
    var candidate = selection_mod.RuntimeSelection.pinned(offer.offer_id, offer.offer_revision, .session);
    if (request.effort) |effort| {
        const value = controls_mod.Value.fromText(effort) catch return provider.invalid(failure, "invalid_effort", &.{.{ .key = "effort", .value = effort }});
        candidate.controls.set(EFFORT_CONTROL, value) catch return provider.invalid(failure, "invalid_effort", &.{.{ .key = "effort", .value = effort }});
    }
    const summary = control_plane.OfferSummary.from(offer, false);
    switch (catalog.host.kernel.selectionValidate(candidate)) {
        .ok => |accepted| writeVerdict(&out, &summary, true, null, null, &accepted) catch return auth.outOfMemory(failure),
        .unavailable => |err| writeVerdict(&out, &summary, false, @errorName(err), null, null) catch return auth.outOfMemory(failure),
        .control_rejected => |rejection| writeVerdict(&out, &summary, false, @tagName(rejection.reason), rejection.control_id.slice(), null) catch return auth.outOfMemory(failure),
    }
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeVerdict(
    out: *Writer,
    offer: ?*const control_plane.OfferSummary,
    valid: bool,
    reason: ?[]const u8,
    control: ?[]const u8,
    accepted: ?*const control_plane.ValidationOutcome.Accepted,
) !void {
    try out.raw("{\"valid\":");
    try out.boolean(valid);
    try out.raw(",\"reason\":");
    try out.optionalString(reason);
    try out.raw(",\"control\":");
    try out.optionalString(control);
    try out.raw(",\"offer\":");
    if (offer) |found| try writeOffer(out, found, false) else try out.raw("null");
    try out.raw(",\"effective_controls\":{");
    if (accepted) |value| for (value.effective_controls.items(), 0..) |entry, index| {
        if (index > 0) try out.raw(",");
        try out.string(entry.id.slice());
        try out.raw(":");
        try writeValue(out, entry.value);
    };
    try out.raw("},\"cleared\":[");
    if (accepted) |value| for (value.clearedSlice(), 0..) |id, index| {
        if (index > 0) try out.raw(",");
        try out.string(id.slice());
    };
    try out.raw("],\"warnings\":[");
    if (accepted) |value| for (value.warningsSlice(), 0..) |warning, index| {
        if (index > 0) try out.raw(",");
        try out.string(warning);
    };
    try out.raw("],\"requires_confirmation\":");
    try out.boolean(if (accepted) |value| value.requires_confirmation else false);
    try out.raw("}");
}

pub fn resolveSelection(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ResolveRequest, arena, request_json, failure);
    const input = std.mem.trim(u8, request.input, " \t");
    if (input.len == 0) return provider.invalid(failure, "empty_input", &.{});
    var catalog = try Catalog.init(failure, false);
    defer catalog.deinit();
    const profile = if (request.provider) |name|
        catalog.host.registry.find(name) orelse return provider.invalid(failure, "unknown_provider", &.{.{ .key = "provider", .value = name }})
    else
        null;

    var tier_table = model_tiers.loadFromHome(allocator, catalog.root) catch null;
    defer if (tier_table) |*table| table.deinit();
    const kind = if (profile) |found| kindOf(found) else null;
    const tiers: ?*const model_tiers.ProviderTiers = if (tier_table) |*table| (if (kind) |value| table.forKind(value) else null) else null;
    const tier = model_tiers.Tier.parse(input);
    const named = model_tiers.resolveName(tiers, input);

    var matches: std.ArrayList(*const ModelOffer) = .empty;
    if (ids.OfferId.parse(input)) |offer_id| {
        if (catalog.host.kernel.catalogSnapshot().find(offer_id)) |offer| {
            const in_scope = if (profile) |found| offer.provider_id.eql(found.id) else true;
            if (in_scope) try provider.append(*const ModelOffer, arena, &matches, offer, failure);
        }
    } else |_| if (named.model) |model| {
        const wanted_provider, const wanted_model = splitQualified(catalog.host, model, profile);
        for (catalog.host.kernel.catalogSnapshot().items()) |*offer| {
            if (wanted_provider) |id| if (!offer.provider_id.eqlText(id)) continue;
            if (profile) |found| if (!offer.provider_id.eql(found.id)) continue;
            if (!registry_mod.matchesSelector(offer.*, wanted_model)) continue;
            try provider.append(*const ModelOffer, arena, &matches, offer, failure);
        }
    }

    var out = Writer.init();
    defer out.deinit();
    writeResolution(&out, input, tier, named, matches.items) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn splitQualified(host: *provider_host.Host, model: []const u8, profile: ?*const ai.provider.profile.ProviderProfile) struct { ?[]const u8, []const u8 } {
    if (profile != null) return .{ null, model };
    const slash = std.mem.indexOfScalar(u8, model, '/') orelse return .{ null, model };
    const named = host.registry.find(model[0..slash]) orelse return .{ null, model };
    return .{ named.id.slice(), model[slash + 1 ..] };
}

fn kindOf(profile: *const ai.provider.profile.ProviderProfile) ?types.ProviderKind {
    for (profile.channels) |channel| {
        const channel_wire = channel.routes[0].protocol.wire() orelse continue;
        return switch (channel_wire) {
            .anthropic_messages => .anthropic,
            .openai_chat, .openai_responses => .openai,
            .gemini_generate_content => .gemini,
            .bedrock_converse => .bedrock,
        };
    }
    return null;
}

fn writeResolution(out: *Writer, input: []const u8, tier: ?model_tiers.Tier, named: model_tiers.Resolved, matches: []const *const ModelOffer) !void {
    try out.raw("{\"input\":");
    try out.string(input);
    try out.raw(",\"tier\":");
    try out.optionalString(if (tier) |value| @tagName(value) else null);
    try out.raw(",\"model\":");
    try out.optionalString(named.model);
    try out.raw(",\"effort\":");
    try out.optionalString(if (named.effort) |effort| @tagName(effort) else null);
    try out.raw(",\"resolved\":");
    if (matches.len == 1) {
        const summary = control_plane.OfferSummary.from(matches[0], false);
        try writeOffer(out, &summary, false);
    } else try out.raw("null");
    try out.raw(",\"ambiguous\":");
    try out.boolean(matches.len > 1);
    try out.raw(",\"matches\":[");
    for (matches, 0..) |offer, index| {
        if (index > 0) try out.raw(",");
        const summary = control_plane.OfferSummary.from(offer, false);
        try writeOffer(out, &summary, false);
    }
    try out.raw("]}");
}

pub fn usageQuota(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(QuotaRequest, arena, request_json, failure);
    const now = time.nowUnix();
    const offset = request.offset_minutes orelse if (platform.timezone.local(now)) |zone| zone.offset_minutes else 0;
    var out = Writer.init();
    defer out.deinit();
    writeQuota(&out, arena, request, now, offset) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeQuota(out: *Writer, arena: std.mem.Allocator, request: QuotaRequest, now: i64, offset: i32) !void {
    const refusal = codex_usage.parse(arena, request.status, request.body);
    try out.raw("{\"refusal\":");
    try out.optionalString(if (refusal) |value| @tagName(value) else null);
    const resets_at: ?i64 = if (refusal) |value| switch (value) {
        .limit_reached => |limit| limit.resets_at,
        .not_included => null,
    } else null;
    try out.raw(",\"resets_at\":");
    try out.optionalNumber(resets_at);
    const wait_ms = if (refusal) |value| codex_usage.waitMs(value, now) else null;
    try out.raw(",\"wait_ms\":");
    try out.optionalNumber(wait_ms);
    var buffer: [256]u8 = undefined;
    const summary: ?codex_usage.Summary = if (refusal) |value| codex_usage.summarize(value, now, offset, &buffer) else null;
    try out.raw(",\"kind\":");
    try out.optionalString(if (summary) |value| value.kind else null);
    try out.raw(",\"detail\":");
    try out.optionalString(if (summary) |value| value.detail else null);
    try out.raw("}");
}

const BindRequest = struct {
    offer_id: []const u8,
    offer_revision: ids.OfferRevision,
};

const OAuthOutcome = struct {
    token: ?[]u8 = null,
    failure: ?anyerror = null,

    fn deinit(self: *OAuthOutcome) void {
        if (self.token) |token| provider_oauth.secureFree(allocator, token);
    }
};

fn oauthToken(root: []const u8, built: *const ai.provider.profile.ProviderProfile, now: i64) OAuthOutcome {
    if (!selection_credentials.servesOAuth(built)) return .{};
    var session = provider_oauth.Session.initHome(allocator, root, built.id) catch return .{};
    defer session.deinit();
    const loaded = session.load() catch |err| return .{ .failure = err };
    if (!loaded) return .{};
    const token = selection_credentials.exchangeAccessToken(&session, built, allocator, auth.processIo(), now, oauth_exchange.EXCHANGE_TIMEOUT_MS) catch |err| return .{ .failure = err };
    return .{ .token = token };
}

pub fn bindSelection(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(BindRequest, arena, request_json, failure);
    var catalog = try Catalog.init(failure, false);
    defer catalog.deinit();
    const offer_id = ids.OfferId.parse(request.offer_id) catch
        return provider.invalid(failure, "unknown_offer", &.{.{ .key = "offer_id", .value = request.offer_id }});
    const offer = catalog.host.kernel.catalogSnapshot().find(offer_id) orelse
        return provider.invalid(failure, "unknown_offer", &.{.{ .key = "offer_id", .value = request.offer_id }});
    if (offer.offer_revision != request.offer_revision)
        return provider.reject(failure, wire.STATUS_CONFIG_CONFLICT, "the offer changed since it was listed", "stale_offer", &.{.{ .key = "offer_id", .value = request.offer_id }});
    const now = time.nowUnix();
    const profile = catalog.host.registry.findById(offer.provider_id);
    var oauth: OAuthOutcome = if (profile) |built| oauthToken(catalog.root, built, now) else .{};
    defer oauth.deinit();
    var pool: selection_credentials.CredentialPool = .{};
    pool.load(allocator, catalog.root, offer.provider_id, credential.EnvLookup.empty());
    defer pool.deinit();
    var stored = selection_credentials.StoredKey.load(allocator, catalog.root, offer.provider_id, oauth.token == null, .quiet);
    defer stored.deinit();
    const oauth_entry: ?credential.StoredEntry = if (oauth.token) |token| .{ .kind = selection_credentials.oauthKindOf(profile.?), .secret = token } else null;
    const sources = selection_credentials.sources(&pool, &stored, oauth_entry, .{ .now_seconds = now });
    var reference_buffer: [ids.MAX_SLUG_LEN]u8 = undefined;
    const binding = runtime_binding.bindOffer(&catalog.host.registry, offer, sources, &reference_buffer, false) catch |err| return switch (err) {
        error.MissingCredentials => if (oauth.failure) |cause|
            provider.reject(failure, wire.STATUS_INVALID_STATE, "the provider's sign-in has lapsed; sign in again", "oauth_login_invalid", &.{ .{ .key = "provider", .value = offer.provider_id.slice() }, .{ .key = "cause", .value = @errorName(cause) } })
        else
            provider.reject(failure, wire.STATUS_INVALID_STATE, "no credential is available for the offer's provider", "no_credential", &.{.{ .key = "provider", .value = offer.provider_id.slice() }}),
        else => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the offer cannot be bound to a route", "unbindable_offer", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
    const provider_code: u32 = switch (binding.transport) {
        .anthropic => wire.PROVIDER_ANTHROPIC,
        .openai => wire.PROVIDER_OPENAI,
        .gemini => wire.PROVIDER_GEMINI,
        .bedrock => return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the offer cannot be bound to a route", "unbindable_offer", &.{.{ .key = "cause", .value = "UnsupportedProtocolTransport" }}),
    };
    const protocol_code: u32 = if (binding.transport == .openai and binding.openai_protocol == .responses) wire.OPENAI_PROTOCOL_RESPONSES else wire.PROTOCOL_DEFAULT;
    const scheme = session_route.formatAuthScheme(arena, binding.auth_scheme) catch return auth.outOfMemory(failure);
    var out = Writer.init();
    defer out.deinit();
    const escaped_max = 6 * (binding.secret.len + binding.endpoint_url.len + binding.request_model_id.len + scheme.len);
    out.reserve(512 + escaped_max) catch return auth.outOfMemory(failure);
    session_route.writeRouteWithKey(&out, .{
        .provider_kind_code = provider_code,
        .protocol_kind_code = protocol_code,
        .base_url = binding.endpoint_url,
        .api_key = binding.secret,
        .model = binding.request_model_id,
        .auth_scheme = scheme,
        .dialect = binding.dialect,
    }) catch {
        out.wipe();
        return auth.outOfMemory(failure);
    };
    return out.finishWiped() catch auth.outOfMemory(failure);
}
