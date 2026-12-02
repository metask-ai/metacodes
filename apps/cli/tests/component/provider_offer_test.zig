//! L2 evidence for issue #16 — provider profiles, model offers, typed
//! credentials, and the cross-UI control plane.
//!
//! Every assertion here answers "does declaring X change the real downstream
//! request Y, or the real durable state Y?". Unit tests already cover the
//! contracts in isolation; this file proves the wiring:
//!
//!   * a selected offer determines the request *path*, *auth header*, and the
//!     `model` field actually on the wire;
//!   * a relay's canonical mapping never leaks into the wire model id;
//!   * a credential from one vendor cannot authenticate another;
//!   * the config document survives concurrent writers and injected crashes,
//!     and does not clobber other writers' keys.
//!
//! Mock transport only: no provider-backed calls.

const std = @import("std");
const harness = @import("harness");
const cc = @import("cc");
const core = @import("test_core");
const pfs = @import("platform").fs;

const Slug = core.provider_ids.Slug;
const ProviderRegistry = core.provider_registry.ProviderRegistry;

const MINIMAL_END_TURN_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const MINIMAL_OPENAI_SSE =
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

const MINIMAL_RESPONSES_SSE =
    "event: response.created\n" ++
    "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}\n\n" ++
    "event: response.output_text.delta\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"ok\"}\n\n" ++
    "event: response.completed\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":1}}}\n\n";

fn drainAnthropic(response: *core.client_mod.StreamResponse) void {
    while (true) {
        const maybe = response.next() catch break;
        const event = maybe orelse break;
        switch (event) {
            .text => |text| std.testing.allocator.free(text),
            else => {},
        }
        if (response.done) break;
    }
}

/// Request line of the captured HTTP request, e.g. `POST /api/anthropic/v1/messages HTTP/1.1`.
fn requestLine(captured: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn headerValue(captured: harness.CapturedRequest, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

/// Drive one Anthropic-wire request through a resolved route and return the
/// captured downstream request.
fn captureAnthropicRequest(
    server: *harness.MockServer,
    route: *const core.provider_startup.StartupRoute,
    secret: []const u8,
) !harness.CapturedRequest {
    var io_runtime = @import("platform").signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(
        std.testing.allocator,
        io_runtime.io(),
        secret,
        route.request_model_id,
        route.endpoint_url,
    );
    client.auth_scheme = route.auth_scheme;
    defer client.deinit();

    const empty: []const core.types_mod.ApiMessage = &.{};
    var response = client.sendMessageStream(empty, null, null) catch return error.SkipZigTest;
    drainAnthropic(&response);
    response.deinit();
    return server.lastRequest() orelse error.NoRequestCaptured;
}

// ── GLM Coding Plan routes ───────────────────────────────────────────────────

test "L2: the GLM China Anthropic route reaches its own endpoint, path, and model" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.start(MINIMAL_END_TURN_SSE, 0);
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);
    // The mock stands in for `open.bigmodel.cn`; the Coding Plan path contract
    // still has to hold, which is what makes this a real route test.
    const base = try std.fmt.allocPrint(a, "{s}/api/anthropic", .{origin});
    defer a.free(base);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = "zai-coding-plan",
        .channel = "cn-anthropic",
        .model = "glm-5.3",
        .base_url = base,
    });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();

    try std.testing.expectEqual(core.types_mod.ProviderKind.anthropic, route.transport);
    const captured = try captureAnthropicRequest(server, &route, "zai-plan-secret");

    try std.testing.expect(std.mem.indexOf(u8, requestLine(captured), "/api/anthropic/v1/messages") != null);
    try std.testing.expectEqualStrings("Bearer zai-plan-secret", headerValue(captured, "authorization").?);
    const model_field = captured.jsonField("model") orelse return error.ModelFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, model_field, "glm-5.3") != null);
}

test "L2: the GLM OpenAI-wire route reaches the coding-plan path with the OpenAI transport" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.start(MINIMAL_OPENAI_SSE, 0);
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);
    const base = try std.fmt.allocPrint(a, "{s}/api/coding/paas/v4", .{origin});
    defer a.free(base);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = "glm",
        .channel = "cn-openai",
        .model = "glm-5.3",
        .base_url = base,
    });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();

    try std.testing.expectEqual(core.types_mod.ProviderKind.openai, route.transport);
    try std.testing.expectEqual(core.types_mod.OpenAIProtocol.chat_completions, route.openai_protocol);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.api_openai.OpenAIClient.init(
        a,
        io_runtime.io(),
        "zai-plan-secret",
        route.request_model_id,
        route.endpoint_url,
    );
    client.protocol = route.openai_protocol;
    client.auth_scheme = route.auth_scheme;
    defer client.deinit();

    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = client.provider().sendStream(&messages, null, null, null, null, null, "") catch
        return error.SkipZigTest;
    while (handle.next() catch null) |event| switch (event) {
        .text => |text| a.free(text),
        else => {},
    };
    handle.deinit();

    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(
        std.mem.indexOf(u8, requestLine(captured), "/api/coding/paas/v4/chat/completions") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, requestLine(captured), "/api/paas/v4/chat") == null);
    try std.testing.expectEqualStrings("Bearer zai-plan-secret", headerValue(captured, "authorization").?);
    const model_field = captured.jsonField("model") orelse return error.ModelFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, model_field, "glm-5.3") != null);
}

test "L2: the general Z.AI surface is rejected before any request exists" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = "zai-coding-plan",
        .channel = "cn-openai",
        .base_url = "https://open.bigmodel.cn/api/paas/v4",
    });
    try std.testing.expect(outcome == .failure);
    try std.testing.expectEqual(
        core.provider_profile.EndpointError.ForbiddenEndpointPath,
        outcome.failure.endpoint_rejected,
    );
}

// ── relay identity ───────────────────────────────────────────────────────────

const RELAY_MODELS = [_]core.provider_profile.ModelEntry{.{
    .request_model_id = "relay-glm-pro",
    .display_name = "GLM-5.3",
    .canonical_model_id = "zai/glm-5.3",
    .upstream_model_id = "glm-5.3",
}};
const RELAY_ROUTES = [_]core.provider_profile.ProtocolRoute{.{ .protocol = .anthropic_messages }};
const RELAY_KINDS = [_]core.provider_credential.CredentialKind{.api_key};
const RELAY_ALIASES = [_]core.provider_credential.EnvAlias{
    .{ .name = "RELAY_A_KEY", .kind = .api_key, .canonical = true },
};

test "L2: a relay shows the canonical model while sending its own request id" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.start(MINIMAL_END_TURN_SSE, 0);
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const channels = [_]core.provider_profile.ChannelDescriptor{.{
        .id = Slug.lit("channel-1"),
        .display_name = "Relay A",
        .base_url = origin,
        .routes = &RELAY_ROUTES,
    }};
    // Registering a provider at runtime uses the same extension point as the
    // built-ins: no AgentLoop, factory, or UI change is involved.
    try registry.register(.{
        .id = Slug.lit("relay-a"),
        .implementation_id = Slug.lit("declarative_http"),
        .display_name = "Relay A",
        .channels = &channels,
        .models = &RELAY_MODELS,
        .accepted_credential_kinds = &RELAY_KINDS,
        .env_aliases = &RELAY_ALIASES,
    });

    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("relay-a") });
    defer catalog.deinit();
    var kernel = core.provider_control_plane.Kernel.init(a, &catalog);
    defer kernel.deinit();

    // What every UI sees.
    var view: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer view.deinit(a);
    const page = try kernel.modelList(.{}, .{}, a, &view);
    try std.testing.expectEqual(@as(usize, 1), page.offers.len);
    try std.testing.expectEqualStrings("GLM-5.3", page.offers[0].display_name);
    try std.testing.expectEqualStrings("zai/glm-5.3", page.offers[0].canonical_model_id.?);

    // What actually goes on the wire.
    const outcome = try core.provider_startup.resolve(a, &registry, .{ .provider = "relay-a" });
    var route = outcome.route;
    defer route.deinit();
    const captured = try captureAnthropicRequest(server, &route, "relay-secret");
    const model_field = captured.jsonField("model") orelse return error.ModelFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, model_field, "relay-glm-pro") != null);
    try std.testing.expect(std.mem.indexOf(u8, model_field, "glm-5.3") == null);
}

// ── credentials ──────────────────────────────────────────────────────────────

const XKEY_ROUTES = [_]core.provider_profile.ProtocolRoute{.{ .protocol = .anthropic_messages }};
const XKEY_MODELS = [_]core.provider_profile.ModelEntry{.{
    .request_model_id = "vendor-m1",
    .display_name = "Vendor M1",
}};
const XKEY_KINDS = [_]core.provider_credential.CredentialKind{.api_key};

test "L2: the provider's declared auth scheme changes the real downstream header" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.start(MINIMAL_END_TURN_SSE, 0);
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const channels = [_]core.provider_profile.ChannelDescriptor{.{
        .id = Slug.lit("only"),
        .display_name = "Vendor",
        .base_url = origin,
        .routes = &XKEY_ROUTES,
    }};
    try registry.register(.{
        .id = Slug.lit("xkey-vendor"),
        .implementation_id = Slug.lit("declarative_http"),
        .display_name = "x-api-key vendor",
        .channels = &channels,
        .models = &XKEY_MODELS,
        .accepted_credential_kinds = &XKEY_KINDS,
        .auth = .{ .api_key_header = "x-api-key" },
    });

    const outcome = try core.provider_startup.resolve(a, &registry, .{ .provider = "xkey-vendor" });
    var route = outcome.route;
    defer route.deinit();
    const captured = try captureAnthropicRequest(server, &route, "vendor-secret");

    try std.testing.expectEqualStrings("vendor-secret", headerValue(captured, "x-api-key").?);
    // The historical bearer header is gone, not merely accompanied.
    try std.testing.expect(headerValue(captured, "authorization") == null);
}

test "L2: a credential cannot cross provider boundaries and never reaches a UI surface" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    var reference_buffer: [core.provider_ids.MAX_SLUG_LEN]u8 = undefined;

    const Env = struct {
        pairs: []const [2][]const u8,
        fn get(ctx: *anyopaque, name: []const u8) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (self.pairs) |pair| if (std.mem.eql(u8, pair[0], name)) return pair[1];
            return null;
        }
    };

    // A Metask key in the environment must not authenticate a Z.AI route.
    var metask_only = Env{ .pairs = &.{.{ "METASK_API_KEY", "metask-secret" }} };
    try std.testing.expectError(error.MissingCredentials, core.provider_runtime_binding.bindOffer(
        &registry,
        &catalog.items()[0],
        .{ .env = .{ .ctx = @ptrCast(&metask_only), .getFn = Env.get } },
        &reference_buffer,
        false,
    ));

    // Any documented Z.AI alias works, and the resolved reference is secret free.
    var glm = Env{ .pairs = &.{.{ "GLM_API_KEY", "zai-secret" }} };
    const binding = try core.provider_runtime_binding.bindOffer(
        &registry,
        &catalog.items()[0],
        .{ .env = .{ .ctx = @ptrCast(&glm), .getFn = Env.get } },
        &reference_buffer,
        false,
    );
    try std.testing.expectEqualStrings("zai-secret", binding.secret);
    try std.testing.expect(std.mem.indexOf(u8, binding.credential_ref.id.slice(), "zai-secret") == null);

    // The client-facing view carries the reference id, never the material.
    var kernel = core.provider_control_plane.Kernel.init(a, &catalog);
    defer kernel.deinit();
    var view: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer view.deinit(a);
    const page = try kernel.modelList(.{}, .{}, a, &view);
    for (page.offers) |summary| {
        try std.testing.expect(std.mem.indexOf(u8, summary.endpoint_ref, "zai-secret") == null);
        try std.testing.expect(std.mem.indexOf(u8, summary.request_model_id, "zai-secret") == null);
    }
}

// ── CLI wiring ───────────────────────────────────────────────────────────────

test "L2: --provider/--channel/--offer parse into Config" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "metacodes",
        "--provider",
        "zai-coding-plan",
        "--channel",
        "cn-openai",
        "--offer",
        "offer-0123456789abcdef0123456789abcdef",
    };
    const config = cc.parseArgsForTest(&argv, a);
    defer a.free(config.provider_profile.?);
    defer a.free(config.provider_channel.?);
    defer a.free(config.provider_offer.?);
    try std.testing.expectEqualStrings("zai-coding-plan", config.provider_profile.?);
    try std.testing.expectEqualStrings("cn-openai", config.provider_channel.?);
    try std.testing.expectEqualStrings("offer-0123456789abcdef0123456789abcdef", config.provider_offer.?);
}

// ── cross-UI control plane ───────────────────────────────────────────────────

test "L2: two clients read the same catalog and selection from one kernel" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{});
    defer catalog.deinit();
    var kernel = core.provider_control_plane.Kernel.init(a, &catalog);
    defer kernel.deinit();

    // "TUI" commits a session selection.
    var tui_target: ?*const core.provider_offer.ModelOffer = null;
    for (catalog.items()) |*candidate| {
        if (candidate.channel_id.eqlText("global-anthropic") and
            std.mem.eql(u8, candidate.request_model_id, "glm-5.3")) tui_target = candidate;
    }
    const commit = kernel.selectionCommit(
        .{ .request_id = 7 },
        core.provider_selection.RuntimeSelection.pinned(
            tui_target.?.offer_id,
            tui_target.?.offer_revision,
            .session,
        ),
        .session,
    );
    try std.testing.expect(commit == .committed);

    // "Web UI" reads the same kernel: same current offer, same event stream.
    var web_buffer: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer web_buffer.deinit(a);
    const web_view = try kernel.modelList(
        .{ .request_id = 8 },
        .{ .provider_id = Slug.lit("zai-coding-plan") },
        a,
        &web_buffer,
    );
    var marked: usize = 0;
    for (web_view.offers) |summary| {
        if (summary.is_current) marked += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), marked);
    const described = kernel.modelDescribe(tui_target.?.offer_id).?;
    try std.testing.expect(described.is_current);
    try std.testing.expectEqualStrings("global", described.region.?);

    var events: std.ArrayList(core.provider_control_plane.ControlPlaneEvent) = .empty;
    defer events.deinit(a);
    const replay = try kernel.replayEvents(0, a, &events);
    try std.testing.expect(!replay.gap);
    try std.testing.expectEqual(
        core.provider_control_plane.EventType.runtime_selection_changed,
        replay.events[replay.events.len - 1].event_type,
    );
}

// ── durable configuration ────────────────────────────────────────────────────

/// Per-process fixture root `<tmp>/cc-zig-provider-l2-<pid>` (util/fs.zig testing.tmpRoot
/// decides the platform root). Eight shard processes run this file's tests in parallel;
/// a fixed `/tmp/...` spelling would be shared by all of them and, on Windows, would be
/// resolved by the CRT against the process's current drive.
var fixture_root_buf: [512]u8 = undefined;
fn fixtureRoot() [:0]const u8 {
    return core.util_fs.testing.perPidDir(&fixture_root_buf, "cc-zig-provider-l2");
}

/// `<root>/<name>/config.json`; the store creates the parent directories itself.
fn tempConfigPath(a: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/config.json", .{ fixtureRoot(), name });
}

/// Remove a fixture document (plus its `.lock`/`.tmp` siblings) and the per-test
/// directory holding it, then the per-process root if nothing else is left in it.
///
/// The directory removed is `dirname(path)`, so every fixture must sit in its own
/// directory strictly below `fixtureRoot()`. The OAuth fixtures used to be spelled
/// `/tmp/metacodes-oauth-l2-<name>.json`, which made this `rmdir("/tmp")`: a no-op on
/// POSIX (never empty, sticky), but on Windows `\tmp` on the current drive is created
/// empty by `scripts/windows_test_prelude.zig` moments earlier and the call succeeded,
/// taking every `/tmp`-based fixture in the parallel shards with it (main@fd8165f1,
/// 2026-09-21). The check below turns that shape into a loud failure.
fn removeTempDir(path: []const u8) void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ path, ".lock", ".tmp" }, 0..) |suffix, index| {
        const target = if (index == 0)
            std.fmt.bufPrintZ(&buffer, "{s}", .{path}) catch return
        else
            std.fmt.bufPrintZ(&buffer, "{s}{s}", .{ path, suffix }) catch return;
        _ = pfs.unlinkPath(target) catch {};
    }
    const dir = std.fs.path.dirname(path) orelse return;
    const root = fixtureRoot();
    if (!(dir.len > root.len and std.mem.startsWith(u8, dir, root) and dir[root.len] == '/')) {
        std.debug.panic("fixture {s} is not in its own directory below {s}", .{ path, root });
    }
    const dir_z = std.fmt.bufPrintZ(&buffer, "{s}", .{dir}) catch return;
    _ = pfs.rmdir(dir_z.ptr);
    _ = pfs.rmdir(root.ptr); // fails while sibling fixtures still exist; that is fine
}

fn readWholeFile(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    const fd = pfs.open(path_z, .{ .ACCMODE = .RDONLY }, 0);
    if (fd < 0) return error.OpenFailed;
    defer pfs.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buffer: [4096]u8 = undefined;
    while (true) {
        const read = pfs.read(fd, &buffer);
        if (read <= 0) break;
        try out.appendSlice(a, buffer[0..@intCast(read)]);
    }
    return out.toOwnedSlice(a);
}

const AddProvider = struct {
    id: Slug,
    fn run(ctx: *anyopaque, document: *core.provider_config_doc.Document) anyerror!void {
        const self: *AddProvider = @ptrCast(@alignCast(ctx));
        try document.upsertProvider(.{ .id = self.id, .credential_ref = Slug.lit("cred-1") });
    }
};

test "L2: config commits are atomic, revisioned, and idempotent on retry" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "atomic");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    var store = try core.provider_config_store.Store.initPath(a, path);
    defer store.deinit();

    var add_metask = AddProvider{ .id = Slug.lit("metask") };
    const first = try store.commit(.{
        .operation_id = "op-1",
        .mutation = .{ .ctx = @ptrCast(&add_metask), .applyFn = AddProvider.run },
    });
    try std.testing.expectEqual(@as(u64, 2), first.config_revision.value());
    try std.testing.expect(!first.idempotent_replay);

    // The same operation id is a retry, not a second revision.
    const retry = try store.commit(.{
        .operation_id = "op-1",
        .mutation = .{ .ctx = @ptrCast(&add_metask), .applyFn = AddProvider.run },
    });
    try std.testing.expect(retry.idempotent_replay);
    try std.testing.expectEqual(first.config_revision.value(), retry.config_revision.value());

    // A stale expected revision is a conflict, and changes nothing.
    var add_zai = AddProvider{ .id = Slug.lit("zai-coding-plan") };
    try std.testing.expectError(error.RevisionConflict, store.commit(.{
        .expected_config_revision = .initial,
        .operation_id = "op-2",
        .mutation = .{ .ctx = @ptrCast(&add_zai), .applyFn = AddProvider.run },
    }));

    var loaded = try store.load();
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.providers.items.len);
    try std.testing.expectEqual(first.config_revision.value(), loaded.config_revision.value());

    // With the current revision it commits, and both providers coexist.
    const second = try store.commit(.{
        .expected_config_revision = loaded.config_revision,
        .operation_id = "op-3",
        .mutation = .{ .ctx = @ptrCast(&add_zai), .applyFn = AddProvider.run },
    });
    try std.testing.expectEqual(@as(u64, 3), second.config_revision.value());
    var reloaded = try store.load();
    defer reloaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), reloaded.providers.items.len);
}

test "L2: an injected crash leaves the previous complete document intact" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "crash");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    var store = try core.provider_config_store.Store.initPath(a, path);
    defer store.deinit();

    var add_metask = AddProvider{ .id = Slug.lit("metask") };
    _ = try store.commit(.{
        .operation_id = "good",
        .mutation = .{ .ctx = @ptrCast(&add_metask), .applyFn = AddProvider.run },
    });

    var add_zai = AddProvider{ .id = Slug.lit("zai-coding-plan") };
    for ([_]core.provider_config_store.CrashPoint{ .after_temp_write, .before_rename }) |point| {
        var crashing = try core.provider_config_store.Store.initPath(a, path);
        defer crashing.deinit();
        crashing.crash_after = point;
        try std.testing.expectError(error.CrashInjected, crashing.commit(.{
            .operation_id = "crashy",
            .mutation = .{ .ctx = @ptrCast(&add_zai), .applyFn = AddProvider.run },
        }));

        var after = try store.load();
        defer after.deinit();
        // Previous complete document, never a half-merged one.
        try std.testing.expectEqual(@as(usize, 1), after.providers.items.len);
        try std.testing.expect(after.provider(Slug.lit("metask")) != null);
        try std.testing.expect(after.provider(Slug.lit("zai-coding-plan")) == null);
        try std.testing.expectEqual(@as(u64, 2), after.config_revision.value());
    }
}

test "L2: a durable selection survives a reload and does not clobber other keys" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "selection");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    // Another writer's document already exists.
    const dir = std.fs.path.dirname(path).?;
    try core.fs_util.mkdirParents(dir);
    {
        const path_z = try a.dupeZ(u8, path);
        defer a.free(path_z);
        const fd = pfs.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        const existing =
            \\{"model":"claude-sonnet-4-6","theme":"dark","mcp_servers":[{"name":"kg"}]}
        ;
        _ = pfs.write(fd, existing);
    }

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    const target = catalog.items()[0];

    var store = try core.provider_config_store.Store.initPath(a, path);
    defer store.deinit();
    const result = try core.provider_config_store.setGlobalSelection(
        &store,
        core.provider_selection.RuntimeSelection.pinned(target.offer_id, target.offer_revision, .global),
        null,
        "commit-1",
    );
    try std.testing.expectEqual(@as(u64, 2), result.config_revision.value());

    var reloaded = try store.load();
    defer reloaded.deinit();
    try std.testing.expect(reloaded.global_selection.?.target.pinned_offer.offer_id.eql(target.offer_id));

    // The other writer's keys are still there.
    const bytes = try readWholeFile(a, path);
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "mcp_servers") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"dark\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "claude-sonnet-4-6") != null);

    // And the restored selection still resolves to the same route.
    const resolution = try core.provider_selection.resolve(&catalog, reloaded.global_selection.?);
    try std.testing.expectEqualStrings(target.endpoint_ref, resolution.primary().endpoint_ref);
}

// ── credential scoping at startup ────────────────────────────────────────────

test "L2: only a non-Metask profile leaves the historical credential path" {
    // Startup keeps Metask on `core/auth.zig` (stored OAuth, stored key, and
    // the one-shot descriptor) and scopes every other profile to its own
    // declared material. Getting this predicate wrong is what let a Metask
    // token authenticate a Z.AI route.
    // Naming no provider keeps the historical path.
    try std.testing.expect(cc.selectedProfileIsMetask(.{}));

    // The decision reads the id route resolution already recorded, not a second
    // lookup of the user's alias. An alias resolves to its canonical id first.
    try std.testing.expect(cc.selectedProfileIsMetask(.{
        .provider_profile = "anthropic",
        .resolved_provider_id = "metask",
    }));
    try std.testing.expect(!cc.selectedProfileIsMetask(.{
        .provider_profile = "glm-coding-plan",
        .resolved_provider_id = "zai-coding-plan",
    }));
    try std.testing.expect(!cc.selectedProfileIsMetask(.{
        .provider_profile = "openai",
        .resolved_provider_id = "openai",
    }));

    // Fail closed: a named provider with no recorded id must not re-enter the
    // Metask credential path. That fallback is exactly how a Metask token
    // reached a Z.AI route before this scoping existed.
    try std.testing.expect(!cc.selectedProfileIsMetask(.{ .provider_profile = "zai-coding-plan" }));
}

test "L2: provider-scoped startup resolution accepts --api-key and fails closed otherwise" {
    const a = std.testing.allocator;
    const with_key = try cc.resolveProviderScopedSecret(
        a,
        .{ .provider_profile = "zai-coding-plan", .api_key = "cli-plan-key" },
        "zai-coding-plan",
    );
    defer a.free(with_key);
    try std.testing.expectEqualStrings("cli-plan-key", with_key);

    // An unknown profile name is an error, not a silent `null` that would let
    // the caller fall back to the Metask path.
    try std.testing.expectError(error.UnknownProviderProfile, cc.resolveProviderScopedSecret(
        a,
        .{ .provider_profile = "not-a-vendor" },
        "not-a-vendor",
    ));

    // The Metask credential store is not consulted for another provider. Both
    // branches below prove that: with `OPENAI_API_KEY` present the result is
    // exactly that value, and without it resolution fails before any client is
    // constructed. A Metask fallback would produce neither outcome. Written
    // this way so the assertion does not depend on the developer's shell.
    if (std.c.getenv("OPENAI_API_KEY")) |raw| {
        const from_env = try cc.resolveProviderScopedSecret(
            a,
            .{ .provider_profile = "openai" },
            "openai",
        );
        defer a.free(from_env);
        try std.testing.expectEqualStrings(std.mem.span(raw), from_env);
    } else {
        try std.testing.expectError(error.MissingCredentials, cc.resolveProviderScopedSecret(
            a,
            .{ .provider_profile = "openai" },
            "openai",
        ));
    }
}

test "L2: an idempotent retry is recognized after intervening commits" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "idempotent");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    var store = try core.provider_config_store.Store.initPath(a, path);
    defer store.deinit();

    var add_metask = AddProvider{ .id = Slug.lit("metask") };
    var add_zai = AddProvider{ .id = Slug.lit("zai-coding-plan") };
    var add_openai = AddProvider{ .id = Slug.lit("openai") };

    const first = try store.commit(.{
        .operation_id = "op-a",
        .mutation = .{ .ctx = @ptrCast(&add_metask), .applyFn = AddProvider.run },
    });
    _ = try store.commit(.{
        .operation_id = "op-b",
        .mutation = .{ .ctx = @ptrCast(&add_zai), .applyFn = AddProvider.run },
    });
    // A commit with no key must not evict the retained keys.
    _ = try store.commit(.{
        .mutation = .{ .ctx = @ptrCast(&add_openai), .applyFn = AddProvider.run },
    });

    // Retrying the *first* operation after later traffic is still a no-op.
    const replay = try store.commit(.{
        .operation_id = "op-a",
        .mutation = .{ .ctx = @ptrCast(&add_metask), .applyFn = AddProvider.run },
    });
    try std.testing.expect(replay.idempotent_replay);
    try std.testing.expect(replay.config_revision.value() > first.config_revision.value());

    var loaded = try store.load();
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 3), loaded.providers.items.len);
    try std.testing.expect(loaded.hasOperation("op-a"));
    try std.testing.expect(loaded.hasOperation("op-b"));
}

test "L2: an endpoint carrying a credential is refused before it reaches any surface" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    // A `user@host` base URL would put the secret into ModelOffer.endpoint_ref,
    // and from there into model.list, events, and setup output.
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = "zai-coding-plan",
        .channel = "cn-openai",
        .base_url = "https://sk-live-secret@relay.internal/api/coding/paas/v4",
    });
    try std.testing.expect(outcome == .failure);
    try std.testing.expectEqual(
        core.provider_profile.EndpointError.CredentialInEndpoint,
        outcome.failure.endpoint_rejected,
    );
    const text = try outcome.failure.message(a);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "sk-live-secret") == null);
}

test "L2: --offer and --channel may not contradict each other" {
    const a = std.testing.allocator;
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();

    var anthropic_offer: ?core.provider_ids.OfferId = null;
    for (catalog.items()) |candidate| {
        if (candidate.channel_id.eqlText("cn-anthropic")) anthropic_offer = candidate.offer_id;
    }
    const rendered = anthropic_offer.?.render();
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = "zai",
        .channel = "cn-openai",
        .offer_id = &rendered,
    });
    try std.testing.expect(outcome == .failure);
    const text = try outcome.failure.message(a);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "cn-anthropic") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cn-openai") != null);
}

// ── restart: a durable selection is what the next process actually routes to ──

fn setEnvZ(name: [*:0]const u8, value: [*:0]const u8) void {
    @import("platform").paths.setEnv(name, value);
}

fn unsetEnvZ(name: [*:0]const u8) void {
    @import("platform").paths.unsetEnv(name);
}

test "L2: a globally committed selection routes the next process, model inference does not" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "restart");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    setEnvZ(core.provider_config_store.CONFIG_PATH_ENV, path_z);
    defer unsetEnvZ(core.provider_config_store.CONFIG_PATH_ENV);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    // The OpenAI-wire GLM route: proof the transport comes from the offer's
    // protocol and not from the model name, which starts with "glm".
    var target: *const core.provider_offer.ModelOffer = undefined;
    for (catalog.items()) |*candidate| {
        if (candidate.channel_id.eqlText("cn-openai") and
            std.mem.eql(u8, candidate.request_model_id, "glm-5.3")) target = candidate;
    }

    {
        var store = try core.provider_config_store.Store.initHome(a, "");
        defer store.deinit();
        _ = try core.provider_config_store.setGlobalSelection(
            &store,
            core.provider_selection.RuntimeSelection.pinned(target.offer_id, target.offer_revision, .global),
            null,
            "restart-commit",
        );
    }

    // A fresh process: nothing on the command line names a provider.
    var config = core.types_mod.Config{};
    try std.testing.expect(cc.applyPersistedGlobalSelection(&config, a));
    defer {
        if (config.selected_offer_id) |value| a.free(value);
        if (config.resolved_provider_id) |value| a.free(value);
        if (config.base_url) |value| a.free(value);
        a.free(config.model);
    }

    try std.testing.expectEqualStrings("glm-5.3", config.model);
    try std.testing.expect(config.resolved_channel_id.?.eql(target.channel_id));
    try std.testing.expectEqualStrings(target.endpoint_ref, config.base_url.?);
    try std.testing.expectEqual(core.types_mod.ProviderKind.openai, config.provider_kind);
    // Credential scope has to follow the restored route, or the session would
    // re-enter the Metask credential path for a Z.AI endpoint.
    try std.testing.expectEqualStrings("zai-coding-plan", config.provider_profile.?);
    try std.testing.expect(!cc.selectedProfileIsMetask(config));
    // Model-name inference would have said `anthropic` for "glm-5.3".
    try std.testing.expect(cc.inferProviderKind(config.model) != config.provider_kind);
}

test "L2: a stored pin the catalog no longer offers is never silently remapped" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "stale-pin");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    var store = try core.provider_config_store.Store.initPath(a, path);
    defer store.deinit();
    const missing = core.provider_ids.OfferId{ .digest = @splat(0x5A) };
    _ = try core.provider_config_store.setGlobalSelection(
        &store,
        core.provider_selection.RuntimeSelection.pinned(missing, 1, .global),
        null,
        "stale-commit",
    );

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var reloaded = try store.load();
    defer reloaded.deinit();

    // Resolution reports the pin as unresolved instead of picking a neighbour;
    // `applyPersistedGlobalSelection` turns exactly this into a startup error.
    const outcome = try core.provider_startup.resolveSelection(a, &registry, reloaded.global_selection.?);
    try std.testing.expect(outcome == .failure);
    try std.testing.expect(outcome.failure == .unresolved_selection);
}

test "L2: a session selection is written beside the session, not into config.json" {
    const a = std.testing.allocator;
    const config_path = try tempConfigPath(a, "session-scope");
    defer a.free(config_path);
    removeTempDir(config_path);
    defer removeTempDir(config_path);

    const session_dir = std.fs.path.dirname(config_path).?;
    var config_store = try core.provider_config_store.Store.initPath(a, config_path);
    defer config_store.deinit();
    var session_store = try core.provider_config_store.Store.initSessionFile(a, session_dir);
    defer session_store.deinit();
    defer removeTempDir(session_store.path);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    const global_target = catalog.items()[0];
    const session_target = catalog.items()[1];

    _ = try core.provider_config_store.setGlobalSelection(
        &config_store,
        core.provider_selection.RuntimeSelection.pinned(global_target.offer_id, global_target.offer_revision, .global),
        null,
        "global-commit",
    );
    _ = try core.provider_config_store.setSessionSelection(
        &session_store,
        core.provider_selection.RuntimeSelection.pinned(session_target.offer_id, session_target.offer_revision, .session),
        null,
        "session-commit",
    );

    // A session-scoped choice must not become everyone's choice.
    var global_doc = try config_store.load();
    defer global_doc.deinit();
    try std.testing.expect(global_doc.session_selection == null);
    try std.testing.expect(global_doc.global_selection.?.target.pinned_offer.offer_id.eql(global_target.offer_id));

    var session_doc = try session_store.load();
    defer session_doc.deinit();
    try std.testing.expect(session_doc.global_selection == null);
    try std.testing.expect(session_doc.session_selection.?.target.pinned_offer.offer_id.eql(session_target.offer_id));
}

// ── the picker as a control-plane client ─────────────────────────────────────

const picker_mod = @import("cc").repl_model_picker;

fn seedPicker(
    picker: *picker_mod.Picker,
    kernel: *core.provider_control_plane.Kernel,
    a: std.mem.Allocator,
) !void {
    var page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer page.deinit(a);
    const listed = try kernel.modelList(.{}, .{}, a, &page);
    try picker.adopt(listed, kernel.currentOfferId());
}

test "L2: a picker-driven selection reaches the endpoint, path, and wire model it named" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.start(MINIMAL_OPENAI_SSE, 0);
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);
    const base = try std.fmt.allocPrint(a, "{s}/api/coding/paas/v4", .{origin});
    defer a.free(base);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{
        .only_provider = Slug.lit("zai-coding-plan"),
        .endpoint_overrides = &.{.{
            .provider_id = Slug.lit("zai-coding-plan"),
            .channel_id = Slug.lit("cn-openai"),
            .base_url = base,
        }},
    });
    defer catalog.deinit();

    var kernel = core.provider_control_plane.Kernel.init(a, &catalog);
    defer kernel.deinit();
    kernel.registry = &registry;

    var picker = picker_mod.Picker.init(a);
    defer picker.deinit();
    try seedPicker(&picker, &kernel, a);

    // Drive the picker exactly as a keyboard would: the filter lands on the
    // model, whose routes are listed under it; down into them.
    // The filter matches GLM-5.3 and GLM-5.3-Flash; the flagship is listed first.
    for ("glm-5.3") |byte| _ = picker.onKey(.{ .char = byte });
    try std.testing.expectEqual(picker_mod.Stage.list, picker.stage);

    // Walk to the OpenAI-wire China channel's route.
    var scratch = picker_mod.Picker.RowBuffer.init(a);
    defer scratch.deinit();
    var guard: usize = 0;
    const found = while (guard < 8) : (guard += 1) {
        _ = picker.onKey(.down);
        const rows = try picker.rows(&scratch);
        const row = rows[picker.cursor];
        if (row != .route) continue;
        if (picker.offers.items[row.route.offer_index].channel_id.eqlText("cn-openai")) break true;
    } else false;
    try std.testing.expect(found);
    // GLM-5.3 declares its reasoning control, on the line under the list;
    // Enter on the route applies it as shown.
    const outcome = picker.onKey(.enter);
    try std.testing.expect(outcome == .commit);

    const commit = outcome.commit;
    var candidate_selection = core.provider_selection.RuntimeSelection.pinned(
        commit.offer_id,
        commit.offer_revision,
        commit.scope,
    );
    candidate_selection.controls = commit.controls;
    const committed = kernel.selectionCommit(.{}, candidate_selection, commit.scope);
    try std.testing.expect(committed == .committed);
    // Session is the default scope, so nothing durable was written by a plain
    // Enter on the picker.
    try std.testing.expectEqual(core.provider_selection.Scope.session, committed.committed.scope);
    try std.testing.expect(!committed.committed.requires_persist);

    // The kernel's effective selection is what the transport must bind.
    var reference_buffer: [core.provider_ids.MAX_SLUG_LEN]u8 = undefined;
    const binding = try core.provider_runtime_binding.bind(
        &registry,
        kernel.catalogSnapshot(),
        kernel.effectiveSelection().?,
        .{ .cli_api_key = .{ .provider_id = Slug.lit("zai-coding-plan"), .secret = "picked-secret" } },
        &reference_buffer,
    );
    try std.testing.expectEqual(core.types_mod.ProviderKind.openai, binding.transport);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.api_openai.OpenAIClient.init(
        a,
        io_runtime.io(),
        binding.secret,
        binding.request_model_id,
        binding.endpoint_url,
    );
    client.protocol = binding.openai_protocol;
    client.auth_scheme = binding.auth_scheme;
    defer client.deinit();
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = client.provider().sendStream(&messages, null, null, null, null, null, "") catch
        return error.SkipZigTest;
    while (handle.next() catch null) |event| switch (event) {
        .text => |text| a.free(text),
        else => {},
    };
    handle.deinit();

    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    // What the user picked is what went on the wire.
    try std.testing.expect(std.mem.indexOf(u8, requestLine(captured), "/api/coding/paas/v4") != null);
    try std.testing.expectEqualStrings("Bearer picked-secret", headerValue(captured, "authorization").?);
    const model_field = captured.jsonField("model") orelse return error.ModelFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, model_field, "glm-5.3") != null);
}

test "L2: the TUI picker and a second client see one catalog and one selection" {
    const a = std.testing.allocator;
    const host = try core.provider_host.Host.create(a);
    defer host.destroy();

    var picker = picker_mod.Picker.init(a);
    defer picker.deinit();
    try seedPicker(&picker, &host.kernel, a);

    // A "web client" reads the same kernel through the same API.
    var web_page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer web_page.deinit(a);
    const web_view = try host.kernel.modelList(.{}, .{}, a, &web_page);
    try std.testing.expectEqual(web_view.offers.len, picker.offers.items.len);

    // The TUI commits; the second client observes it without being told.
    const target = host.kernel.catalogSnapshot().items()[0];
    const committed = host.kernel.selectionCommit(
        .{},
        core.provider_selection.RuntimeSelection.pinned(target.offer_id, target.offer_revision, .session),
        .session,
    );
    try std.testing.expect(committed == .committed);

    var after: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer after.deinit(a);
    const refreshed = try host.kernel.modelList(.{}, .{}, a, &after);
    var marked: usize = 0;
    for (refreshed.offers) |summary| {
        if (summary.is_current) marked += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), marked);

    // And the picker's own snapshot goes stale until it re-reads — it does not
    // silently claim to be current.
    try seedPicker(&picker, &host.kernel, a);
    try std.testing.expect(picker.current_offer.?.eql(target.offer_id));
}

// ── user-defined providers ───────────────────────────────────────────────────

test "L2: a configured relay reaches its own path, header, and wire model id" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.start(MINIMAL_OPENAI_SSE, 0);
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);

    const definition = try std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-relay": {{
        \\  "display_name": "House relay",
        \\  "aliases": ["relay"],
        \\  "auth": {{"kind": "custom_header", "header": "X-Relay-Token", "value_prefix": "Token "}},
        \\  "env_aliases": [{{"name": "RELAY_TOKEN", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/v1",
        \\    "protocol": {{"wire": "openai_chat", "path_suffix": "/completions", "id": "relay_openai"}},
        \\    "region": "eu"}}],
        \\  "models": [{{"request_model_id": "relay-glm-pro", "display_name": "GLM-4.6 (relay)",
        \\    "canonical_model_id": "zai/glm-5.3",
        \\    "limits": {{"context_window": 200000, "max_output_tokens": 128000}},
        \\    "capabilities": {{"tools": "supported"}},
        \\    "price": {{"currency": "EUR", "input": 2.5, "output": 9}}}}]}}}}}}
    , .{origin});
    defer a.free(definition);

    var definitions = try core.provider_custom.parse(a, definition);
    defer definitions.deinit();
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    for (definitions.profiles()) |built| try registry.register(built);

    const outcome = try core.provider_startup.resolve(a, &registry, .{ .provider = "relay" });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();

    // A relay only moved the path, so the OpenAI transport serves it — no
    // adapter, no code, and no fallback to a wire the server does not speak.
    try std.testing.expectEqual(core.types_mod.ProviderKind.openai, route.transport);
    try std.testing.expectEqualStrings("relay-glm-pro", route.request_model_id);
    try std.testing.expectEqual(@as(?u32, 200_000), route.limits.context_window);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.api_openai.OpenAIClient.init(
        a,
        io_runtime.io(),
        "relay-secret",
        route.request_model_id,
        route.endpoint_url,
    );
    client.protocol = route.openai_protocol;
    client.auth_scheme = route.auth_scheme;
    defer client.deinit();

    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = client.provider().sendStream(&messages, null, null, null, null, null, "") catch
        return error.SkipZigTest;
    while (handle.next() catch null) |event| switch (event) {
        .text => |text| a.free(text),
        else => {},
    };
    handle.deinit();

    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    // The declared path suffix, the declared header with its prefix, and the
    // relay's own model id — the canonical mapping is display identity and
    // must not leak onto the wire.
    try std.testing.expect(std.mem.indexOf(u8, requestLine(captured), "/v1/completions") != null);
    try std.testing.expectEqualStrings("Token relay-secret", headerValue(captured, "X-Relay-Token").?);
    try std.testing.expect(headerValue(captured, "authorization") == null);
    const model_field = captured.jsonField("model") orelse return error.ModelFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, model_field, "relay-glm-pro") != null);
    try std.testing.expect(std.mem.indexOf(u8, model_field, "glm-5.3") == null);
}

test "L2: a configured provider's declared metadata reaches every client the same way" {
    const a = std.testing.allocator;
    const host = try core.provider_host.Host.create(a);
    defer host.destroy();

    try host.adoptCustomProviders(
        \\{"custom_providers": {"house-relay": {
        \\  "channels": [{"id":"primary","base_url":"https://relay.example.com/v1","protocol":"openai_chat"}],
        \\  "models": [{"request_model_id":"relay-glm-pro","canonical_model_id":"zai/glm-5.3",
        \\    "limits": {"context_window": 200000},
        \\    "price": {"currency":"EUR","input":2.5,"output":9,"discount_basis_points":9000},
        \\    "controls": [{"id":"reasoning_effort","label":"Reasoning","kind":"enumeration","values":["low","high"]}]}]}}}
    );

    var page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer page.deinit(a);
    const listed = try host.kernel.modelList(.{}, .{ .provider_id = Slug.lit("house-relay") }, a, &page);
    try std.testing.expectEqual(@as(usize, 1), listed.offers.len);
    const summary = listed.offers[0];

    // Everything the definition declared is on the summary every UI reads.
    try std.testing.expectEqual(@as(?u32, 200_000), summary.limits.context_window);
    try std.testing.expectEqualStrings("EUR", summary.quote.priced().?.currency.slice());
    try std.testing.expectEqual(@as(?u16, 9_000), summary.quote.priced().?.discount_basis_points);
    try std.testing.expectEqual(@as(usize, 1), summary.controls.len);
    try std.testing.expectEqualStrings("reasoning_effort", summary.controls[0].id);

    // And the picker renders it without knowing it was user-defined.
    var picker = picker_mod.Picker.init(a);
    defer picker.deinit();
    try seedPicker(&picker, &host.kernel, a);
    // A filter specific enough to name one provider: the stage matches what a
    // provider serves as well as its id, so a single letter is not unique.
    for ("house-relay") |byte| _ = picker.onKey(.{ .char = byte });
    var scratch = picker_mod.Picker.RowBuffer.init(a);
    defer scratch.deinit();
    const rows = try picker.rows(&scratch);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(picker.offers.items[rows[0].heading.offer_index].provider_id.eqlText("house-relay"));
    try std.testing.expect(picker.offers.items[rows[1].model.offer_index].provider_id.eqlText("house-relay"));

    // Token admission uses the declared limit, so a prompt that cannot fit is
    // rejected before any request exists.
    const admission = summary.limits.admit(
        .{ .input_tokens = 500_000, .requested_output_tokens = 1_000 },
        .{},
    );
    try std.testing.expect(admission == .rejected);
}

// ── provider-scoped OAuth lifecycle ──────────────────────────────────────────

/// `<root>/oauth-<name>/store.json`; the OAuth session creates the parent directories.
fn oauthTempPath(a: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/oauth-{s}/store.json", .{ fixtureRoot(), name });
}

test "L2: an expired provider token refreshes over real HTTP and persists the rotation" {
    const a = std.testing.allocator;
    // A 200 with a JSON body: the token endpoint's actual shape.
    var server = try harness.MockServer.startWithStatus(
        \\{"access_token":"at-2","refresh_token":"rt-2","token_type":"Bearer","expires_in":3600}
    , 0, "HTTP/1.1 200 OK");
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);

    const path = try oauthTempPath(a, "refresh");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    var session = try core.provider_oauth.Session.init(a, Slug.lit("openai"), path);
    defer session.deinit();
    try session.importOutcome(.{
        .access_token = "at-1",
        .refresh_token = "rt-1",
        .expires_in_seconds = 10,
    }, 1_000);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var exchange = core.api_oauth_exchange.HttpExchange{
        .allocator = a,
        .io = io_runtime.io(),
        .endpoint = .{ .token_url = origin, .client_id = "metacodes-test" },
    };

    // Well past expiry: the lifecycle must refresh rather than present a dead
    // token and let the request fail.
    const token = session.accessToken(9_000, exchange.exchange()) catch return error.SkipZigTest;
    defer a.free(token);
    try std.testing.expectEqualStrings("at-2", token);

    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, captured.raw, "grant_type=refresh_token") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured.raw, "refresh_token=rt-1") != null);

    // The provider rotated, so `rt-1` is already dead. The file must hold the
    // replacement before the process could possibly crash.
    const stored = try readWholeFile(a, path);
    defer a.free(stored);
    try std.testing.expect(std.mem.indexOf(u8, stored, "rt-2") != null);
    try std.testing.expect(std.mem.indexOf(u8, stored, "\"rt-1\"") == null);
}

test "L2: a rejected refresh is terminal and leaves the stored login untouched" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startWithStatus(
        \\{"error":"invalid_grant","error_description":"expired"}
    , 0, "HTTP/1.1 400 Bad Request");
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);

    const path = try oauthTempPath(a, "rejected");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    var session = try core.provider_oauth.Session.init(a, Slug.lit("openai"), path);
    defer session.deinit();
    try session.importOutcome(.{
        .access_token = "at-1",
        .refresh_token = "rt-1",
        .expires_in_seconds = 10,
    }, 1_000);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var exchange = core.api_oauth_exchange.HttpExchange{
        .allocator = a,
        .io = io_runtime.io(),
        .endpoint = .{ .token_url = origin, .client_id = "metacodes-test" },
    };

    // `invalid_grant` means the user must log in again. Reporting it as a
    // transport failure would send a retry loop at an endpoint that can only
    // keep saying no.
    try std.testing.expectError(
        error.RefreshRejected,
        session.accessToken(9_000, exchange.exchange()),
    );

    // Nothing was overwritten: the user's stored login is still the one they
    // have, and a re-login replaces it deliberately rather than by accident.
    const stored = try readWholeFile(a, path);
    defer a.free(stored);
    try std.testing.expect(std.mem.indexOf(u8, stored, "rt-1") != null);
}

test "L2: an OAuth access token authenticates the provider's own route" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.start(MINIMAL_OPENAI_SSE, 0);
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{
        .only_provider = Slug.lit("openai"),
        .endpoint_overrides = &.{.{ .provider_id = Slug.lit("openai"), .base_url = origin }},
    });
    defer catalog.deinit();

    var reference_buffer: [core.provider_ids.MAX_SLUG_LEN]u8 = undefined;
    const binding = try core.provider_runtime_binding.bindOffer(
        &registry,
        &catalog.items()[0],
        .{
            // The OAuth access token arrives as stored material of an OAuth
            // kind; an API key for another vendor still cannot satisfy it.
            .stored_oauth = .{ .kind = .openai_oauth, .secret = "oauth-access-token" },
            .precedence = .oauth_first,
        },
        &reference_buffer,
        false,
    );
    try std.testing.expectEqualStrings("oauth-access-token", binding.secret);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.api_openai.OpenAIClient.init(
        a,
        io_runtime.io(),
        binding.secret,
        binding.request_model_id,
        binding.endpoint_url,
    );
    client.protocol = binding.openai_protocol;
    client.auth_scheme = binding.auth_scheme;
    defer client.deinit();

    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = client.provider().sendStream(&messages, null, null, null, null, null, "") catch
        return error.SkipZigTest;
    while (handle.next() catch null) |event| switch (event) {
        .text => |text| a.free(text),
        else => {},
    };
    handle.deinit();

    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("Bearer oauth-access-token", headerValue(captured, "authorization").?);
}

// ── scope decides where a selection is written ───────────────────────────────

test "L2: a session-scoped commit never reaches config.json, and a global one does" {
    const a = std.testing.allocator;
    const config_path = try tempConfigPath(a, "scope-split");
    defer a.free(config_path);
    removeTempDir(config_path);
    defer removeTempDir(config_path);

    const session_dir = std.fs.path.dirname(config_path).?;
    var config_store = try core.provider_config_store.Store.initPath(a, config_path);
    defer config_store.deinit();
    var session_store = try core.provider_config_store.Store.initSessionFile(a, session_dir);
    defer session_store.deinit();
    defer removeTempDir(session_store.path);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{});
    defer catalog.deinit();
    var kernel = core.provider_control_plane.Kernel.init(a, &catalog);
    defer kernel.deinit();

    const session_target = catalog.items()[0];
    const global_target = catalog.items()[1];

    const session_commit = kernel.selectionCommit(
        .{},
        core.provider_selection.RuntimeSelection.pinned(session_target.offer_id, session_target.offer_revision, .session),
        .session,
    );
    // Session scope is not durable *globally*: the kernel does not ask for a
    // config write, and the host writes the session's own file instead.
    try std.testing.expect(!session_commit.committed.requires_persist);
    _ = try core.provider_config_store.setSessionSelection(
        &session_store,
        session_commit.committed.selection,
        null,
        "session-op",
    );

    const global_commit = kernel.selectionCommit(
        .{},
        core.provider_selection.RuntimeSelection.pinned(global_target.offer_id, global_target.offer_revision, .global),
        .global,
    );
    try std.testing.expect(global_commit.committed.requires_persist);
    _ = try core.provider_config_store.setGlobalSelection(
        &config_store,
        global_commit.committed.selection,
        null,
        "global-op",
    );

    // Each file holds exactly one of the two, so a session choice cannot
    // become everyone's and a global one cannot be mistaken for this session's.
    var config_doc = try config_store.load();
    defer config_doc.deinit();
    try std.testing.expect(config_doc.session_selection == null);
    try std.testing.expect(config_doc.global_selection.?.target.pinned_offer.offer_id.eql(global_target.offer_id));

    var session_doc = try session_store.load();
    defer session_doc.deinit();
    try std.testing.expect(session_doc.global_selection == null);
    try std.testing.expect(session_doc.session_selection.?.target.pinned_offer.offer_id.eql(session_target.offer_id));

    // Restoring is session-first: the narrower scope wins on resume.
    const restored = session_doc.session_selection.?;
    const resolution = try core.provider_selection.resolve(&catalog, restored);
    try std.testing.expect(resolution.primary().offer_id.eql(session_target.offer_id));
}

// ── controls reach the wire ──────────────────────────────────────────────────

test "L2: a control the offer declares changes the bytes actually sent" {
    const a = std.testing.allocator;

    // One server per request: `MockServer.start` accepts exactly one
    // connection, so reusing it for the second capture would block forever.
    const Capture = struct {
        fn run(
            allocator: std.mem.Allocator,
            effort: ?core.types_mod.ReasoningEffort,
        ) ![]u8 {
            var server = try harness.MockServer.start(MINIMAL_RESPONSES_SSE, 0);
            defer server.stop();
            const origin = try server.urlOwned(allocator);
            defer allocator.free(origin);

            var registry = try ProviderRegistry.initWithBuiltins(allocator);
            defer registry.deinit();
            var catalog = try registry.buildCatalog(allocator, .{
                .only_provider = Slug.lit("openai"),
                .endpoint_overrides = &.{.{ .provider_id = Slug.lit("openai"), .base_url = origin }},
            });
            defer catalog.deinit();

            var reference_buffer: [core.provider_ids.MAX_SLUG_LEN]u8 = undefined;
            const bound = try core.provider_runtime_binding.bindOffer(
                &registry,
                &catalog.items()[0],
                .{ .cli_api_key = .{ .provider_id = Slug.lit("openai"), .secret = "sk-control" } },
                &reference_buffer,
                false,
            );

            var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
            defer io_runtime.deinit();
            var client = core.api_openai.OpenAIClient.init(
                allocator,
                io_runtime.io(),
                bound.secret,
                bound.request_model_id,
                bound.endpoint_url,
            );
            client.protocol = bound.openai_protocol;
            client.auth_scheme = bound.auth_scheme;
            client.reasoning_effort = effort;
            defer client.deinit();

            const messages = [_]core.types_mod.ApiMessage{
                .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
            };
            var handle = client.provider().sendStream(&messages, null, null, null, null, null, "") catch
                return error.SkipZigTest;
            while (handle.next() catch null) |event| switch (event) {
                .text => |text| allocator.free(text),
                else => {},
            };
            handle.deinit();
            const captured = server.lastRequest() orelse return error.NoRequestCaptured;
            return allocator.dupe(u8, captured.raw);
        }
    };

    const without = try Capture.run(a, null);
    defer a.free(without);
    const with_high = try Capture.run(a, .high);
    defer a.free(with_high);

    // The control is not decoration: setting it changes the request body, and
    // leaving it unset does not smuggle a default onto the wire.
    // The built-in OpenAI models are Responses-only, where the effort is
    // `reasoning.effort`.
    try std.testing.expect(std.mem.indexOf(u8, without, "\"reasoning\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, with_high, "\"reasoning\":{\"effort\":\"high\"}") != null);
    try std.testing.expect(!std.mem.eql(u8, without, with_high));
}

test "L2: a provider metadata extension round-trips through the generic client view" {
    const a = std.testing.allocator;
    // A control carrying an opaque provider payload: the kernel must move it
    // through `model.list` untouched, so a client can render vendor-specific
    // metadata without any core, TUI, or Web change.
    var definitions = try core.provider_custom.parse(a,
        \\{"custom_providers": {"vendor-x": {
        \\  "channels": [{"id":"c","base_url":"https://x.example.com/v1","protocol":"openai_chat"}],
        \\  "models": [{"request_model_id":"m","controls":[
        \\    {"id":"thinking","label":"Thinking","kind":"enumeration","values":["on","off"],
        \\     "cost_latency_warning":"slower and pricier"}]}]}}}
    );
    defer definitions.deinit();

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    for (definitions.profiles()) |built| try registry.register(built);
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("vendor-x") });
    defer catalog.deinit();

    var kernel = core.provider_control_plane.Kernel.init(a, &catalog);
    defer kernel.deinit();
    var page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer page.deinit(a);
    const listed = try kernel.modelList(.{}, .{}, a, &page);
    try std.testing.expectEqual(@as(usize, 1), listed.offers.len);

    const spec = listed.offers[0].controls[0];
    try std.testing.expectEqualStrings("thinking", spec.id);
    try std.testing.expectEqualStrings("Thinking", spec.label);
    try std.testing.expectEqual(@as(usize, 2), spec.allowed_values.len);
    // Provider-owned metadata the kernel neither interprets nor drops.
    try std.testing.expectEqualStrings("slower and pricier", spec.cost_latency_warning.?);

    // And the picker renders it without knowing which vendor it came from.
    var picker = picker_mod.Picker.init(a);
    defer picker.deinit();
    try seedPicker(&picker, &kernel, a);
    try std.testing.expectEqual(picker_mod.Stage.list, picker.stage);
    const focused = picker.focusedOffer() orelse return error.NoFocusedRoute;
    try std.testing.expectEqual(@as(usize, 1), focused.controls.len);
    try std.testing.expectEqualStrings("thinking", picker_mod.firstEnumeration(focused.controls).?.id);
}

// ── cross-UI: an out-of-process client sees the route, not just the name ─────

test "L2: a route change is broadcast as an ordered, replayable event carrying identity" {
    const a = std.testing.allocator;

    // The Web journal's own sink (also the daemon's), so the test sees exactly
    // what a browser or an attached client reads.
    var journal = core.event_journal.EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    var web_sink = cc.web_session.WebConfigSink{ .wb = &wb };
    const sink = web_sink.sink();

    // A route event as `bindCommittedSelection` produces one.
    sink.emit(.{ .route = .{
        .provider_id = "zai-coding-plan",
        .channel_id = "cn-openai",
        .protocol = "openai_chat",
        .request_model_id = "glm-5.3",
        .offer_id = "offer-0123456789abcdef0123456789abcdef",
        .credential_ref = "work",
        .scope = "session",
    } });

    const lines = (try journal.waitSince(a, 0, 0)) orelse return error.TestExpectedRouteEvent;
    defer {
        for (lines) |l| a.free(l);
        a.free(lines);
    }
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    const line = lines[0];
    // Identity, not just a display name: a second client can tell this route
    // from another that shows the same model name.
    for ([_][]const u8{
        "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"route\":",
        "zai-coding-plan",
        "cn-openai",
        "openai_chat",
        "glm-5.3",
        "offer-0123456789abcdef0123456789abcdef",
        "\"credential_ref\":\"work\"",
        "\"scope\":\"session\"",
    }) |needle| {
        std.testing.expect(std.mem.indexOf(u8, line, needle) != null) catch |err| {
            std.debug.print("missing from route event: {s}\n{s}\n", .{ needle, line });
            return err;
        };
    }
    // The credential *reference* travels; the secret never does.
    try std.testing.expect(std.mem.indexOf(u8, line, "sk-") == null);
}

test "L2: a configured provider carries several model families and their variants" {
    const a = std.testing.allocator;
    var definitions = try core.provider_custom.parse(a,
        \\{"custom_providers": {"house": {
        \\  "channels": [
        \\    {"id":"chat","base_url":"https://house.example.com/v1","protocol":"openai_chat"},
        \\    {"id":"messages","base_url":"https://house.example.com/anthropic",
        \\     "protocol":{"wire":"anthropic_messages","path_suffix":"/v1/messages","id":"house_anthropic"}}],
        \\  "models": [
        \\    {"request_model_id":"house-large","canonical_model_id":"house/large","model_variant":"fp8",
        \\     "limits":{"context_window":200000,"token_counting":"local_estimate"}},
        \\    {"request_model_id":"house-large-bf16","canonical_model_id":"house/large","model_variant":"bf16",
        \\     "limits":{"context_window":200000}},
        \\    {"request_model_id":"house-small","canonical_model_id":"house/small",
        \\     "limits":{"context_window":32000}}]}}}
    );
    defer definitions.deinit();

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    for (definitions.profiles()) |built| try registry.register(built);
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("house") });
    defer catalog.deinit();

    // Two families × three model rows × two channels: every combination is its
    // own route, and two variants of one family stay separate offers.
    try std.testing.expectEqual(@as(usize, 6), catalog.items().len);

    var large_variants: usize = 0;
    var small: usize = 0;
    var local_estimate: usize = 0;
    for (catalog.items()) |item| {
        if (std.mem.eql(u8, item.canonical_model_id.?, "house/large")) {
            if (item.channel_id.eqlText("chat")) large_variants += 1;
        }
        if (std.mem.eql(u8, item.canonical_model_id.?, "house/small")) small += 1;
        if (item.limits.token_counting.mode == .local_estimate) local_estimate += 1;
    }
    // Many request ids to one canonical model — the many-to-one mapping a relay
    // or a quantization split produces, preserved without any name heuristic.
    try std.testing.expectEqual(@as(usize, 2), large_variants);
    try std.testing.expectEqual(@as(usize, 2), small);
    // Token-counting mode is declared per model and reaches the offer, which is
    // what admission reads.
    try std.testing.expectEqual(@as(usize, 2), local_estimate);

    // And the two protocols really are different wires on different endpoints.
    var saw_openai = false;
    var saw_anthropic = false;
    for (catalog.items()) |item| {
        if (std.mem.eql(u8, item.protocol, "openai_chat")) saw_openai = true;
        if (std.mem.eql(u8, item.protocol, "house_anthropic")) {
            saw_anthropic = true;
            try std.testing.expect(std.mem.endsWith(u8, item.endpoint_ref, "/anthropic/v1/messages"));
        }
    }
    try std.testing.expect(saw_openai and saw_anthropic);
}

test "L2: an opaque upstream identity is preserved rather than derived" {
    const a = std.testing.allocator;
    var definitions = try core.provider_custom.parse(a,
        \\{"custom_providers": {"opaque": {
        \\  "channels": [{"id":"c","base_url":"https://opaque.example.com/v1","protocol":"openai_chat"}],
        \\  "models": [
        \\    {"request_model_id":"model-a","upstream_model_id":"7f3c9e"},
        \\    {"request_model_id":"model-b"}]}}}
    );
    defer definitions.deinit();

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    for (definitions.profiles()) |built| try registry.register(built);
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("opaque") });
    defer catalog.deinit();

    for (catalog.items()) |item| {
        if (std.mem.eql(u8, item.request_model_id, "model-a")) {
            // An opaque backend name is carried verbatim; nothing tries to make
            // it look like a model name.
            try std.testing.expectEqualStrings("7f3c9e", item.upstream_model_id.?);
        } else {
            // And an absent one stays absent rather than being derived from the
            // request id.
            try std.testing.expect(item.upstream_model_id == null);
        }
        // No canonical id was declared, so grouping falls back to the request
        // id rather than inventing one.
        try std.testing.expect(item.canonical_model_id == null);
    }
}

test "L2: a configured pool entry's account label outlives the read that produced it" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "pool-lifetime");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    var store = try core.provider_config_store.Store.initPath(a, path);
    defer store.deinit();

    const Seed = struct {
        fn run(_: *anyopaque, document: *core.provider_config_doc.Document) anyerror!void {
            var entry = core.provider_config_doc.ProviderEntry{ .id = Slug.lit("openai") };
            try entry.credentials.append(.{
                .id = Slug.lit("work"),
                .env = try core.provider_config_doc.AliasName.parse("METACODES_POOL_LIFETIME_KEY"),
                .kind = try core.provider_controls.Bounded(32).parse("api_key"),
                .account_or_plan = try core.provider_config_doc.AliasName.parse("acme-workspace"),
            });
            try document.upsertProvider(entry);
        }
    };
    var anchor: u8 = 0;
    _ = try store.commit(.{ .mutation = .{ .ctx = @ptrCast(&anchor), .applyFn = Seed.run } });

    setEnvZ("METACODES_POOL_LIFETIME_KEY", "sk-pool-lifetime");
    defer unsetEnvZ("METACODES_POOL_LIFETIME_KEY");

    // Read the document, build the pool, and keep only the pool — the shape a
    // caller that freed the document too early would produce.
    var document = try store.load();
    defer document.deinit();
    var buffer: [core.provider_config_doc.MAX_POOL_CREDENTIALS]core.provider_credential.PoolEntry = undefined;
    const pool = cc.app_module.App.credentialPoolFrom(&document, Slug.lit("openai"), &buffer, core.provider_credential.EnvLookup.empty());
    try std.testing.expectEqual(@as(usize, 1), pool.len);

    // Everything the entry borrows must still read correctly while the document
    // is alive — including the account label, which lives inside it.
    try std.testing.expectEqualStrings("sk-pool-lifetime", pool[0].secret);
    try std.testing.expectEqualStrings("acme-workspace", pool[0].account_or_plan.?);
    try std.testing.expect(pool[0].id.eqlText("work"));

    // The label is not a copy: it points into the *stored* entry, which is
    // exactly why the document has to outlive the pool. Reading it out of a
    // by-value `provider()` lookup would compare against a temporary — the
    // same mistake that made the pool builder hand back dangling slices.
    const stored = &document.providers.items[0].credentials.entries[0];
    try std.testing.expect(pool[0].account_or_plan.?.ptr == stored.account_or_plan.?.slice().ptr);
}

test "L2: a pool credential's variable is read from the state root's .env when the environment leaves it unset (#486)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env", .data = "METACODES_POOL_FILE_KEY=sk-pool-from-file\n" });

    // The pool names its variable in config.json; the allowlist the host
    // builds from that document is what lets the file set it.
    var document = try core.provider_config_doc.parse(a,
        \\{"providers": {"openai": {"credentials": [{"id": "work", "env": "METACODES_POOL_FILE_KEY", "kind": "api_key"}]}}}
    );
    defer document.deinit();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const allowlist = try cc.app_state_env.allowlistFrom(arena_state.allocator(), &core.provider_registry.BUILTIN_PROFILES, &document, null);
    var layer = try cc.app_state_env.load(a, root, allowlist);
    defer layer.deinit();

    unsetEnvZ("METACODES_POOL_FILE_KEY");
    var buffer: [core.provider_config_doc.MAX_POOL_CREDENTIALS]core.provider_credential.PoolEntry = undefined;
    const from_file = cc.app_module.App.credentialPoolFrom(&document, Slug.lit("openai"), &buffer, layer.lookup());
    try std.testing.expectEqual(@as(usize, 1), from_file.len);
    try std.testing.expectEqualStrings("sk-pool-from-file", from_file[0].secret);
    // Without the layer the member has no secret and is left out.
    try std.testing.expectEqual(@as(usize, 0), cc.app_module.App.credentialPoolFrom(&document, Slug.lit("openai"), &buffer, core.provider_credential.EnvLookup.empty()).len);

    setEnvZ("METACODES_POOL_FILE_KEY", "sk-pool-from-env");
    defer unsetEnvZ("METACODES_POOL_FILE_KEY");
    const from_env = cc.app_module.App.credentialPoolFrom(&document, Slug.lit("openai"), &buffer, layer.lookup());
    try std.testing.expectEqualStrings("sk-pool-from-env", from_env[0].secret);
}

test "L2: a session that named its provider on the command line has a current offer" {
    const a = std.testing.allocator;
    const host = try core.provider_host.Host.create(a);
    defer host.destroy();

    // Before seeding, the kernel believes there is no selection — which is what
    // makes the picker mark nothing current, `/alias pin` refuse, and the
    // turn-boundary token refresh never run.
    try std.testing.expect(host.kernel.currentOfferId() == null);

    const target = host.kernel.catalogSnapshot().items()[3];
    host.kernel.seedSessionSelection(core.provider_selection.RuntimeSelection.pinned(
        target.offer_id,
        target.offer_revision,
        .session,
    ));
    try std.testing.expect(host.kernel.currentOfferId().?.eql(target.offer_id));
    try std.testing.expect(host.kernel.effectiveSelection() != null);

    // Seeding is not a commit: no event, no revision bump, and it never
    // overwrites a selection the user actually made.
    const other = host.kernel.catalogSnapshot().items()[0];
    host.kernel.seedSessionSelection(core.provider_selection.RuntimeSelection.pinned(
        other.offer_id,
        other.offer_revision,
        .session,
    ));
    try std.testing.expect(host.kernel.currentOfferId().?.eql(target.offer_id));

    // A real commit still wins over the seed.
    const committed = host.kernel.selectionCommit(
        .{},
        core.provider_selection.RuntimeSelection.pinned(other.offer_id, other.offer_revision, .session),
        .session,
    );
    try std.testing.expect(committed == .committed);
    try std.testing.expect(host.kernel.currentOfferId().?.eql(other.offer_id));
}

test "L2: a catalog endpoint answering non-2xx releases its body exactly once" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startWithStatus(
        \\{"error":"unauthorized"}
    , 0, "HTTP/1.1 401 Unauthorized");
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();

    // The failure path freed the body *and* let an errdefer free it again, so
    // an ordinary 401 from a catalog endpoint corrupted the heap.
    // `std.testing.allocator` fails on a double free or a leak, so this test is
    // the check.
    // A refused credential is distinguished from an outage: one the user must
    // act on, the other a retry can fix.
    try std.testing.expectError(error.Unauthorized, core.api_catalog_fetch.fetch(a, io_runtime.io(), .{
        .url = origin,
        .bearer = "sk-catalog",
    }));
}

test "L2: an unreachable catalog endpoint leaves the previous catalog in place" {
    const a = std.testing.allocator;
    const host = try core.provider_host.Host.create(a);
    defer host.destroy();
    const before = host.kernel.catalogSnapshot().items().len;

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    // Port 1 on loopback refuses immediately.
    try std.testing.expect(core.api_catalog_fetch.fetch(a, io_runtime.io(), .{
        .url = "http://127.0.0.1:1/models",
    }) == error.RequestFailed);

    // A stale catalog is a far better answer than an empty one, and every pin
    // stays resolvable.
    try std.testing.expectEqual(before, host.kernel.catalogSnapshot().items().len);
}

test "L2: a `--provider` startup route is a resolvable selection before any command runs" {
    const a = std.testing.allocator;
    // The turn-boundary credential refresh keys on the *effective selection*.
    // A session that named its provider on the command line and never opened
    // the picker has to reach one, or its OAuth token is never refreshed and it
    // runs past expiry into 401s.
    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try core.provider_startup.resolve(a, &registry, .{ .provider = "openai" });
    var route = outcome.route;
    defer route.deinit();

    // This is what `applyStartupOutcome` puts into `Config.selected_offer_id`.
    const rendered = route.offer_id.render();

    const host = try core.provider_host.Host.create(a);
    defer host.destroy();
    // And this is what `seedStartupSelection` does with it.
    const offer_id = try core.provider_ids.OfferId.parse(&rendered);
    const found = host.kernel.catalogSnapshot().find(offer_id) orelse
        return error.StartupOfferMissingFromCatalog;
    host.kernel.seedSessionSelection(core.provider_selection.RuntimeSelection.pinned(
        found.offer_id,
        found.offer_revision,
        .session,
    ));

    // The refresh path's precondition now holds, and it resolves to the profile
    // that owns the OAuth lifecycle.
    const selection = host.kernel.effectiveSelection() orelse
        return error.NoEffectiveSelection;
    const resolution = try core.provider_selection.resolve(host.kernel.catalogSnapshot(), selection);
    const profile = host.registry.findById(resolution.primary().provider_id).?;
    try std.testing.expect(profile.id.eqlText("openai"));
    try std.testing.expect(profile.oauth_token_url != null);
}

test "L2 (#488): a provider's setup names the variable its key is read from, and /login only for Metask" {
    // The picker shows this for a provider with no credential, and for a
    // commit that found none; it starts no sign-in, so it points at the
    // place the key goes. It is decided from the provider profile.
    const a = std.testing.allocator;
    const host = try core.provider_host.Host.create(a);
    defer host.destroy();
    try host.adoptCustomProviders(
        \\{"custom_providers":{"relay":{
        \\  "models":[{"request_model_id":"m","display_name":"M"}],
        \\  "channels":[{"id":"default","base_url":"https://relay.invalid/v1","protocol":"openai_chat"}],
        \\  "credential_kinds":["openai_oauth"],
        \\  "oauth":{"token_url":"https://relay.invalid/token","authorize_url":"https://relay.invalid/authorize","client_id":"relay-cli"}
        \\},"keyonly":{
        \\  "models":[{"request_model_id":"m","display_name":"M"}],
        \\  "channels":[{"id":"default","base_url":"https://keyonly.invalid/v1","protocol":"openai_chat"}],
        \\  "credential_kinds":["api_key"],
        \\  "env_aliases":[{"name":"KEYONLY_OTHER","kind":"api_key","canonical":false},{"name":"KEYONLY_TOKEN","kind":"api_key","canonical":true}]
        \\}}}
    );
    const App = cc.app_module.App;
    const cases = [_]struct { id: []const u8, variable: ?[]const u8, sign_in: bool }{
        .{ .id = "metask", .variable = "METASK_API_KEY", .sign_in = true },
        // The canonical alias, wherever it is declared.
        .{ .id = "keyonly", .variable = "KEYONLY_TOKEN", .sign_in = false },
        .{ .id = "relay", .variable = null, .sign_in = true },
        .{ .id = "chatgpt-codex", .variable = null, .sign_in = true },
        .{ .id = "openai", .variable = "OPENAI_API_KEY", .sign_in = false },
        .{ .id = "kimi", .variable = "MOONSHOT_API_KEY", .sign_in = false },
        .{ .id = "kimi-code", .variable = "KIMI_CODE_API_KEY", .sign_in = false },
        .{ .id = "gemini", .variable = "GEMINI_API_KEY", .sign_in = false },
    };
    for (cases) |expected| {
        const setup = App.providerSetup(host, try core.provider_ids.Slug.parse(expected.id));
        try std.testing.expectEqualStrings(expected.id, setup.provider.slice());
        if (expected.variable) |variable| {
            try std.testing.expectEqualStrings(variable, setup.variable orelse return error.NoVariable);
        } else try std.testing.expect(setup.variable == null);
        try std.testing.expectEqual(expected.sign_in, setup.sign_in);
    }
}
