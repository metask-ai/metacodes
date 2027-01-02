//! L2 for #485 and #499 part 2: `/login` and `/logout` switch a session
//! between the Metask account and local configuration, and signing out
//! leaves no Metask credential behind.
//!
//! In process, on a real `App`, against MockServers standing in for the
//! Metask gateway and for a relay `config.json` defines (the provider
//! `.env` configures):
//! - `bindMetaskSession` (what `/login` does once the Metask session is
//!   stored and a model and reasoning level are chosen, #527) moves the
//!   session, unbound or not, onto the sign-in: the next turn reaches the
//!   gateway the session names with the session's access token and that
//!   model;
//! - `signOutOfMetask` (`/logout`) removes both Metask sign-ins, moves a
//!   session on Metask to the `.env` provider, and never sends the Metask key
//!   again; with no `.env` provider the session is unbound and nothing is
//!   sent at all;
//! - `forgetProviderKey` (`/logout <provider>`) removes the stored key and
//!   leaves a session that ran on it without a credential;
//! - `adoptProviderLogin` (`/login <provider>` once it stored a key or a
//!   sign-in, #566) moves a session running on that provider onto it, on the
//!   same route, and leaves any other session where it is;
//! - `applyMetaskSession` (`/login`) revokes the session it replaced, once
//!   the new one is stored and bound, and never when it fails (#560).
//!
//! Through the real CLI (`METACODES_TEST_CLI_BIN`):
//! - `metacodes logout` removes both sign-ins and a Metask default, says
//!   which, and the next start falls back to `.env` instead of failing;
//! - `metacodes login --provider metask` revokes the session it replaced
//!   (#560);
//! - a plain start with only the Metask session signs in with it, at the
//!   gateway it names (#499, #527);
//! - a stored default whose provider has no key is passed over with one
//!   warning (level 2), and is used when it has one;
//! - `--provider` naming a provider without a key stops `-p` with its help.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const model_select = @import("../helpers/model_select.zig");
const cli_args = @import("cli_arguments.zig");
const state_env = @import("metacodes-runner").app.state_env;
const presets = @import("metacodes-runner").app.presets;
const core = @import("test_core");
const ppaths = @import("platform").paths;

const testing = std.testing;
const App = @import("metacodes-runner").app_root.App;

const METASK_KEY = "sk-metask-login-key";
const RELAY_KEY = "sk-relay-env-key";
const RELAY_ENV = "HOUSE_RELAY_TOKEN";
const PRESET_KEY = "sk-preset-env-key";
const PRESET_ENV = "PROV_B_TOKEN";

const ANTHROPIC_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
const OPENAI_SSE =
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";
const GATEWAY_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\",\"max_input_tokens\":200000,\"max_tokens\":32000},{\"id\":\"glm-5-air\",\"max_input_tokens\":128000,\"max_tokens\":16000}]}";
/// The access tokens of the Metask sessions `/login` stores (#527).
const SESSION_TOKEN = "at-metask-session-one";
const NEW_SESSION_TOKEN = "at-metask-session-two";

/// Sets (or unsets, with null) one variable and puts the old value back.
const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            testing.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
    }
};

const cleared = [_][*:0]const u8{
    "METASK_API_KEY",      "OPENAI_API_KEY",           "GEMINI_API_KEY",        "GOOGLE_API_KEY",
    "ZAI_API_KEY",         "GLM_API_KEY",              "Z_AI_API_KEY",          "DEEPSEEK_API_KEY",
    "KIMI_API_KEY",        "MOONSHOT_API_KEY",         "KIMI_CODE_API_KEY",     "DASHSCOPE_API_KEY",
    "MINIMAX_API_KEY",     "AWS_BEARER_TOKEN_BEDROCK", "METACODES_PROVIDER",    "METACODES_MODEL",
    "METACODES_BASE_URL",  "METASK_GATEWAY_URL",       "METACODES_CONFIG_FILE", "METACODES_AUTH_FILE",
    "METACODES_OAUTH_DIR", "METASK_SITE_URL",          "OPENROUTER_API_KEY",    RELAY_ENV,
    PRESET_ENV,            "METACODES_PRESET",
};

/// A state root, a working directory and a home; keys cleared, no probe, no
/// TinyKG start, no advisor.
const Case = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    state: []const u8,
    work: []const u8,
    home: []const u8,
    guards: [cleared.len + 6]EnvGuard = undefined,
    count: usize = 0,

    fn init(self: *Case) !void {
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.count = 0;
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = try a.dupe(u8, root_buf[0..try self.tmp.dir.realPath(testing.io, &root_buf)]);
        for ([_][]const u8{ "state", "state/oauth", "work", "home" }) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        self.state = try std.fs.path.join(a, &.{ root, "state" });
        self.work = try std.fs.path.join(a, &.{ root, "work" });
        self.home = try std.fs.path.join(a, &.{ root, "home" });
    }

    fn enter(self: *Case) !void {
        const a = self.arena_state.allocator();
        for (cleared) |name| try self.guard(name, null);
        try self.guard("HOME", (try a.dupeZ(u8, self.home)).ptr);
        try self.guard("METACODES_HOME", (try a.dupeZ(u8, self.state)).ptr);
        try self.guard("METACODES_NO_PROBE", "1");
        try self.guard("METACODES_KG_AUTOSTART", "0");
        try self.guard("METACODES_JEV_URL", "off");
        // Sign-out revokes a stored session at the server (#527): a dead
        // port, never Metask's, unless a case points it at its own mock.
        try self.guard("METASK_SITE_URL", "http://127.0.0.1:9");
    }

    fn guard(self: *Case, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        for (self.guards[0..self.count]) |*existing| {
            if (std.mem.orderZ(u8, existing.name, name) == .eq) {
                if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
                return;
            }
        }
        self.guards[self.count] = try EnvGuard.set(name, value);
        self.count += 1;
    }

    fn deinit(self: *Case) void {
        while (self.count > 0) {
            self.count -= 1;
            self.guards[self.count].restore();
        }
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn arena(self: *Case) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn write(self: *Case, sub_path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn exists(self: *Case, sub_path: []const u8) bool {
        self.tmp.dir.access(testing.io, sub_path, .{}) catch return false;
        return true;
    }

    /// The auth.json `metacodes login` leaves.
    fn writeSignedIn(self: *Case) !void {
        try self.write("state/auth.json", try std.fmt.allocPrint(self.arena(),
            \\{{"api_key":"{s}","oauth":{{"access_token":"at-login","refresh_token":"rt-login","token_type":"Bearer","expires_at":{d}}},"selected_model":"glm-5","reasoning_effort":"low"}}
        , .{ METASK_KEY, core.util_time.nowUnix() + 86_400 }));
        const path = try std.fs.path.joinZ(self.arena(), &.{ self.state, "auth.json" });
        _ = @import("platform").fs.chmod(path.ptr, 0o600);
    }

    /// The Metask session `/login` stores (#527): a token response naming
    /// the gateway at `origin`, imported as `/login` imports it.
    fn tokenJson(self: *Case, origin: []const u8, access: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.arena(),
            \\{{"access_token":"{s}","refresh_token":"mrt-{s}","token_type":"bearer","expires_in":3600,"gateway_url":"{s}","models_url":"{s}/v1/models","scope":"read model:invoke"}}
        , .{ access, access, origin, origin });
    }

    fn storeSession(self: *Case, origin: []const u8, access: []const u8) !void {
        const token_json = try self.tokenJson(origin, access);
        try core.api_provider_login.importTokenResponse(testing.allocator, self.state, core.provider_ids.Slug.lit("metask"), token_json, null, null);
    }
};

fn originOf(a: std.mem.Allocator, server: *harness.MockServer) ![]const u8 {
    const url = try server.urlOwned(a);
    return url[0 .. url.len - "/v1/messages".len];
}

fn relayConfig(a: std.mem.Allocator, origin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-relay": {{
        \\  "display_name": "House relay",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/relay/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "relay-model", "display_name": "Relay model"}}]}}}}}}
    , .{ RELAY_ENV, origin });
}

fn presetRelayConfig(a: std.mem.Allocator, relay_origin: []const u8, preset_origin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-relay": {{
        \\  "display_name": "House relay",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/relay/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "relay-model", "display_name": "Relay model"}}]}},
        \\ "prov-b": {{
        \\  "display_name": "Prov B",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/b/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "b-model", "display_name": "B model"}}]}}}},
        \\ "presets": {{"fast": {{"target": {{"kind": "auto_route", "selector": "b-model"}}, "controls": {{"reasoning_effort": {{"text": "high"}}}}}}}}}}
    , .{ RELAY_ENV, relay_origin, PRESET_ENV, preset_origin });
}

fn envLocalRoute(case: *Case, layer: *const state_env.Loaded) !?App.LocalRoute {
    const a = case.arena();
    var store = try core.provider_config_store.Store.initHome(a, case.state);
    defer store.deinit();
    var document = try store.load();
    defer document.deinit();
    const facts = try presets.gather(a, .{
        .local = layer.get(state_env.preset_variable),
        .config_path = store.path,
        .document = .{ .read = &document },
    });
    return presets.localRoute(&facts, layer.choice(), layer.get(state_env.model_variable));
}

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

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find `{s}` in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("`{s}` must not appear in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

/// No request `server` received carries `secret`.
fn expectNeverSent(server: *harness.MockServer, secret: []const u8) !void {
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.indexOf(u8, captured.raw, secret) != null) {
            std.debug.print("{s} was sent: {s}\n", .{ secret, requestLine(captured) });
            return error.CredentialStillSent;
        }
    }
}

/// The rendered offer id of `provider`'s offer for `model` on `protocol`.
fn offerIdText(app: *App, provider: []const u8, model: []const u8, protocol: []const u8) ![core.provider_ids.OFFER_ID_TEXT_LEN]u8 {
    const host = try app.providerHost();
    for (host.kernel.catalogSnapshot().items()) |offer| {
        if (!offer.provider_id.eqlText(provider)) continue;
        if (!std.mem.eql(u8, offer.request_model_id, model)) continue;
        if (!std.mem.eql(u8, offer.protocol, protocol)) continue;
        return offer.offer_id.render();
    }
    return error.OfferMissing;
}

/// The offer the provider kernel holds in force: what the picker marks and
/// the next-step hints name.
fn currentOffer(app: *App) !?*const core.provider_registry.ModelOffer {
    const host = try app.providerHost();
    const id = host.kernel.currentOfferId() orelse return null;
    return host.kernel.catalogSnapshot().find(id);
}

/// A `/model` pick of a Metask offer is refused for want of a credential:
/// nothing of the signed-out account is offered for it. (The compiled
/// offer's endpoint is Metask's own; a pick that wrongly succeeded is only
/// bound, never sent.)
fn expectMetaskPickRefused(app: *App) !void {
    const offer = try offerIdText(app, "metask", "claude-sonnet-4-6", "anthropic_messages");
    const outcome = model_select.select(app.modelRoutes(), &offer);
    if (outcome != .failed) {
        std.debug.print("a Metask pick after /logout was not refused: {s}\n", .{@tagName(outcome)});
        return error.SignedOutKeyStillOffered;
    }
    try testing.expectEqualStrings("MissingCredentials", outcome.failed);
}

fn sendOneTurn(app: *App) !void {
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = try app.provider().sendStream(&messages, null, null, null, null, null, "");
    defer handle.deinit();
    while (try handle.next()) |event| switch (event) {
        .text => |text| app.allocator.free(text),
        else => {},
    };
}

/// A session started on the Metask sign-in (the historical route, as `main`
/// builds it from auth.json), at `gateway`; `.env` configures the relay.
fn signedInApp(case: *Case, io: std.Io, gateway: []const u8, layer: ?*const state_env.Loaded) !*App {
    return signedInAppFallingBackTo(case, io, gateway, layer, if (layer != null) .{ .provider = .{ .name = "house-relay" } } else null);
}

fn signedInAppFallingBackTo(case: *Case, io: std.Io, gateway: []const u8, layer: ?*const state_env.Loaded, local_route: ?App.LocalRoute) !*App {
    const a = case.arena();
    var config = cli_args.parse(&.{ "metacodes", "--base-url", (try std.fmt.allocPrintSentinel(a, "{s}/v1/messages", .{gateway}, 0)).ptr, "--model", "glm-5" }, a);
    try testing.expect(config.parse_error == null);
    config.state_root = case.state;
    config.credential_env_fallback = if (layer) |loaded| loaded.lookup() else null;
    return App.initWithOptions(testing.allocator, io, config, METASK_KEY, .{
        .route_state = .{ .bound = .metask },
        .local_route = local_route,
    });
}

test "/logout: a session on Metask moves to the .env provider and never sends the Metask key again (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\nMETACODES_PROVIDER=house-relay\n");
    try case.writeSignedIn();
    try case.write("state/oauth/metask.json", "{}");
    var layer = try state_env.load(testing.allocator, case.state, .{
        .keys = &.{.{ .name = RELAY_ENV, .provider = "house-relay" }},
    });
    defer layer.deinit();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const app = try signedInApp(&case, io_runtime.io(), try originOf(a, gateway), &layer);
    defer app.deinit();
    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    try testing.expectEqualStrings("Bearer " ++ METASK_KEY, headerValue(gateway.lastRequest().?, "authorization").?);

    const done = try app.signOutOfMetask();
    try testing.expect(done.removed.browser and done.removed.device);
    try testing.expect(done.session == .switched);
    try testing.expectEqualStrings("House relay", done.session.switched.name);
    try testing.expectEqual(.local_config, done.session.switched.origin);
    try testing.expect(!done.key_in_shell and !done.key_in_local_config);
    try testing.expect(!case.exists("state/auth.json"));
    try testing.expect(!case.exists("state/oauth/metask.json"));
    var line_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("relay-model · from .env", app.bannerModelLine(&line_buf));

    // The next turn goes to the .env provider with its key; the gateway
    // sees nothing more, and nobody sees the Metask key again.
    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    const captured = relay.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /relay/v1/chat/completions "));
    try testing.expectEqualStrings("Bearer " ++ RELAY_KEY, headerValue(captured, "authorization").?);
    try expectNeverSent(relay, METASK_KEY);
    try testing.expect(app.metask_key_route == null);
    // The kernel holds the relay's offer: the switch was a selection commit.
    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(current.provider_id.eqlText("house-relay"));
    // And Metask is not usable any more: its key went with the sign-in.
    try expectMetaskPickRefused(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
}

test "/logout: .env's METACODES_PRESET comes before the file's provider, as at level 6 of a start (#489)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    var preset_relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer preset_relay.stop();
    try case.write("state/config.json", try presetRelayConfig(a, try originOf(a, relay), try originOf(a, preset_relay)));
    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\n" ++ PRESET_ENV ++ "=" ++ PRESET_KEY ++ "\nMETACODES_PROVIDER=house-relay\nMETACODES_PRESET=fast\n");
    try case.writeSignedIn();
    var layer = try state_env.load(testing.allocator, case.state, .{
        .keys = &.{ .{ .name = RELAY_ENV, .provider = "house-relay" }, .{ .name = PRESET_ENV, .provider = "prov-b" } },
    });
    defer layer.deinit();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const local_route = (try envLocalRoute(&case, &layer)) orelse return error.NoLocalRoute;
    try testing.expect(local_route == .preset);
    try testing.expectEqualStrings("fast", local_route.preset.name);
    const app = try signedInAppFallingBackTo(&case, io_runtime.io(), try originOf(a, gateway), &layer, local_route);
    defer app.deinit();
    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());

    const done = try app.signOutOfMetask();
    try testing.expect(done.session == .switched);
    try testing.expectEqualStrings("Prov B", done.session.switched.name);
    try testing.expectEqual(.local_config, done.session.switched.origin);
    var line_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("b-model · from .env", app.bannerModelLine(&line_buf));
    try testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);

    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    const captured = preset_relay.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /b/v1/chat/completions "));
    try testing.expectEqualStrings("Bearer " ++ PRESET_KEY, headerValue(captured, "authorization") orelse "");
    try testing.expectEqualStrings("\"b-model\"", captured.jsonField("model") orelse "");
    try testing.expectEqualStrings("\"high\"", captured.jsonField("reasoning_effort") orelse "");
    try expectNeverSent(preset_relay, METASK_KEY);
    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(current.provider_id.eqlText("prov-b"));
}

test "/logout: a preset alone in .env is used with its provider's key from the shell, and one without a key is not replaced by the file's provider (#489)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    var preset_relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer preset_relay.stop();
    try case.write("state/config.json", try presetRelayConfig(a, try originOf(a, relay), try originOf(a, preset_relay)));
    try case.write("state/.env", "METACODES_PRESET=fast\n");
    try case.guard(PRESET_ENV, PRESET_KEY);
    try case.writeSignedIn();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    {
        var layer = try state_env.load(testing.allocator, case.state, .{
            .keys = &.{ .{ .name = RELAY_ENV, .provider = "house-relay" }, .{ .name = PRESET_ENV, .provider = "prov-b" } },
        });
        defer layer.deinit();
        try testing.expect(layer.choice() == .none);
        const local_route = (try envLocalRoute(&case, &layer)) orelse return error.NoLocalRoute;
        try testing.expect(local_route == .preset);
        const app = try signedInAppFallingBackTo(&case, io_runtime.io(), try originOf(a, gateway), &layer, local_route);
        defer app.deinit();
        const done = try app.signOutOfMetask();
        try testing.expect(done.session == .switched);
        try testing.expectEqualStrings("Prov B", done.session.switched.name);
        try testing.expectEqualStrings("fast", done.session.switched.preset orelse return error.NoPreset);
        try testing.expectEqual(.environment, done.session.switched.origin);
        const report = app.statusReport();
        try testing.expectEqualStrings("b-model", report.model);
        const binding = report.binding orelse return error.NoBinding;
        const provider = binding.provider orelse return error.NoProvider;
        try testing.expectEqualStrings("Prov B", provider.name);
        try testing.expectEqualStrings("openai_chat", provider.protocol);
        try testing.expect(std.mem.startsWith(u8, provider.endpoint, try originOf(a, preset_relay)));
        try testing.expectEqualStrings("from shell", binding.credential);
        try testing.expectEqualStrings("high", binding.reasoning orelse return error.NoReasoning);
        app.conversation.setUsageAnchor(1000);
        try testing.expectEqual(@as(usize, 1000), app.contextTokens());
        try app.conversation.appendText(.assistant, "x" ** 400);
        try testing.expectEqual(@as(usize, 1000 + 8 + 12 + 100), app.contextTokens());
        try sendOneTurn(app);
        const captured = preset_relay.lastRequest() orelse return error.NoRequestCaptured;
        try testing.expectEqualStrings("Bearer " ++ PRESET_KEY, headerValue(captured, "authorization") orelse "");
        try testing.expectEqual(@as(usize, 0), gateway.requestCount());
    }

    try case.guard(PRESET_ENV, null);
    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\nMETACODES_PROVIDER=house-relay\nMETACODES_PRESET=fast\n");
    try case.writeSignedIn();
    var layer = try state_env.load(testing.allocator, case.state, .{
        .keys = &.{ .{ .name = RELAY_ENV, .provider = "house-relay" }, .{ .name = PRESET_ENV, .provider = "prov-b" } },
    });
    defer layer.deinit();
    const local_route = (try envLocalRoute(&case, &layer)) orelse return error.NoLocalRoute;
    try testing.expect(local_route == .preset);
    try testing.expectEqualStrings("fast", local_route.preset.name);
    const app = try signedInAppFallingBackTo(&case, io_runtime.io(), try originOf(a, gateway), &layer, local_route);
    defer app.deinit();
    const done = try app.signOutOfMetask();
    try testing.expect(done.session == .missing_key);
    const missing = done.session.missing_key;
    try testing.expectEqualStrings("fast", missing.preset orelse return error.NoPreset);
    try testing.expectEqualStrings("Prov B", missing.name);
    try testing.expect(missing.provider.eqlText("prov-b"));
    try testing.expectEqualStrings(PRESET_ENV, missing.variable orelse return error.NoVariable);
    try testing.expect(app.unbound().? == .signed_out);
    const report = app.statusReport();
    try testing.expectEqualStrings("not set — /login, or configure .env", report.model);
    try testing.expect(report.binding == null);
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    try testing.expectEqual(@as(usize, 1), preset_relay.requestCount());
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
}

test "/logout: with no .env provider the session is unbound and nothing is sent (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.writeSignedIn();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const app = try signedInApp(&case, io_runtime.io(), try originOf(a, gateway), null);
    defer app.deinit();
    const done = try app.signOutOfMetask();
    try testing.expect(done.removed.browser and !done.removed.device);
    try testing.expect(done.session == .unbound);
    try testing.expect(app.unbound().? == .signed_out);
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    try testing.expectError(error.InvalidCredential, app.provider().sendStream(&messages, null, null, null, null, null, ""));
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
    var reminder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer reminder.deinit();
    try app.writeUnboundReminder(&reminder.writer);
    try expectContains(reminder.written(), "No model is set up: you signed out of Metask.\n");
    // No offer is in force, and the old key is offered to no Metask pick.
    try testing.expect((try currentOffer(app)) == null);
    try expectMetaskPickRefused(app);
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
}

test "/login: the stored Metask session becomes the session's route at once, its token on every turn (#485, #527)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    // Unbound, as `main` starts the TUI with nothing configured.
    var config = cli_args.parse(&.{"metacodes"}, a);
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer app.deinit();
    try testing.expect(app.sessionDir() == null);

    const origin = try originOf(a, gateway);
    const applied = app.applyMetaskSession(
        .{ .gateway = origin, .model = "glm-5", .effort = .low, .models_json = GATEWAY_MODELS },
        try case.tokenJson(origin, SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null);
    try testing.expect(applied.storage_error == null);
    try testing.expect(applied.rollback_error == null);
    try testing.expect(app.unbound() == null);
    var line_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("glm-5 · Metask", app.bannerModelLine(&line_buf));
    try testing.expect(app.sessionDir() != null);
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());

    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(current.provider_id.eqlText("metask"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/v1/messages", .{origin}), current.endpoint_ref);

    try sendOneTurn(app);
    const captured = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(captured, "authorization").?);
    try testing.expectEqualStrings("\"glm-5\"", captured.jsonField("model").?);

    // The session started without a credential; after /login, Metask's other
    // models are usable in /model too, with the session's token.
    const offer = try offerIdText(app, "metask", "glm-5-air", "anthropic_messages");
    try testing.expect(model_select.select(app.modelRoutes(), &offer) == .switched);
    try sendOneTurn(app);
    const picked = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(picked, "authorization").?);
    try testing.expectEqualStrings("\"glm-5-air\"", picked.jsonField("model").?);
}

test "a session built without a key offers no empty Metask key: a Metask pick reads METASK_API_KEY from .env (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    try case.write("state/.env", "METASK_API_KEY=sk-metask-from-file\n");
    var layer = try state_env.load(testing.allocator, case.state, .{
        .keys = &.{.{ .name = "METASK_API_KEY", .provider = "metask" }},
    });
    defer layer.deinit();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    // The historical route with an empty key, as a host that has none
    // builds it: the Metask key route is recorded with nothing in it.
    var config = cli_args.parse(&.{ "metacodes", "--base-url", (try std.fmt.allocPrintSentinel(a, "{s}/v1/messages", .{try originOf(a, gateway)}, 0)).ptr }, a);
    config.state_root = case.state;
    config.credential_env_fallback = layer.lookup();
    const app = try App.init(testing.allocator, io_runtime.io(), config, "");
    defer app.deinit();
    try testing.expect(app.metask_key_route != null);
    const host = try app.providerHost();
    try host.ingestMetask(try originOf(a, gateway), GATEWAY_MODELS, .messages);

    const offer = try offerIdText(app, "metask", "glm-5-air", "anthropic_messages");
    const outcome = model_select.select(app.modelRoutes(), &offer);
    if (outcome != .switched) {
        std.debug.print("the pick was not applied: {s}\n", .{if (outcome == .failed) outcome.failed else @tagName(outcome)});
        return error.EmptyKeyBlockedResolution;
    }
    try sendOneTurn(app);
    const captured = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer sk-metask-from-file", headerValue(captured, "authorization").?);
}

test "/login from a key route, then again: each new session replaces the key and the previous token for every later pick (#485, #527)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    // On the Metask API-key route with a key (`main` built it from an older
    // sign-in's auth.json): `/models` and Metask picks would use it.
    const origin = try originOf(a, gateway);
    const app = try signedInApp(&case, io_runtime.io(), origin, null);
    defer app.deinit();
    try testing.expect(app.metask_key_route != null);

    try case.storeSession(origin, SESSION_TOKEN);
    try app.bindMetaskSession(.{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS });
    // The key route is gone with its key: a Metask pick authenticates with
    // the session from here.
    try testing.expect(app.metask_key_route == null);
    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(current.provider_id.eqlText("metask"));
    try testing.expectEqualStrings("glm-5", current.request_model_id);
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(gateway.lastRequest().?, "authorization").?);
    try expectNeverSent(gateway, METASK_KEY);

    // A second /login stores another session: its token, not the first's,
    // goes with the very next request (no pick in between: the route the
    // switch bound must already carry it) and with every later pick.
    try case.storeSession(origin, NEW_SESSION_TOKEN);
    const sent_before = gateway.requestCount();
    try app.bindMetaskSession(.{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS });
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(gateway.lastRequest().?, "authorization").?);
    const offer = try offerIdText(app, "metask", "glm-5-air", "anthropic_messages");
    try testing.expect(model_select.select(app.modelRoutes(), &offer) == .switched);
    try sendOneTurn(app);
    const captured = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(captured, "authorization").?);
    try testing.expectEqualStrings("\"glm-5-air\"", captured.jsonField("model").?);
    for (sent_before..gateway.requestCount()) |index| {
        const later = gateway.requestAt(index) orelse continue;
        if (std.mem.indexOf(u8, later.raw, SESSION_TOKEN) != null) return error.PreviousTokenStillSent;
    }
}

test "a second /login's first request carries its own token to its own gateway, with no pick in between (#527)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var first = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer first.stop();
    var second = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer second.stop();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    var config = cli_args.parse(&.{"metacodes"}, a);
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer app.deinit();

    // The first /login, a pick of another of its models and a turn: the
    // process now holds that session, its token loaded (the pick bound its
    // route through it).
    const first_origin = try originOf(a, first);
    var applied = app.applyMetaskSession(
        .{ .gateway = first_origin, .model = "glm-5", .models_json = GATEWAY_MODELS },
        try case.tokenJson(first_origin, SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null and applied.storage_error == null);
    const air = try offerIdText(app, "metask", "glm-5-air", "anthropic_messages");
    try testing.expect(model_select.select(app.modelRoutes(), &air) == .switched);
    try testing.expect(app.oauth_session != null);
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(first.lastRequest().?, "authorization").?);

    // A second /login, another account at another gateway. The very next
    // request goes there with the new token: the route was bound with it,
    // not with the session object the process held when the switch began.
    const second_origin = try originOf(a, second);
    applied = app.applyMetaskSession(
        .{ .gateway = second_origin, .model = "glm-5", .models_json = GATEWAY_MODELS },
        try case.tokenJson(second_origin, NEW_SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null and applied.storage_error == null);
    try sendOneTurn(app);
    const captured = second.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(captured, "authorization").?);
    try expectNeverSent(second, SESSION_TOKEN);
    try testing.expectEqual(@as(usize, 1), first.requestCount());
}

const GATEWAY_MODELS_CHANGED = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\",\"max_input_tokens\":200000,\"max_tokens\":32000},{\"id\":\"glm-6\",\"max_input_tokens\":256000,\"max_tokens\":64000}]}";

fn modelPickerLists(app: *App, model: []const u8) bool {
    var listing = app.modelRoutes().snapshot(testing.allocator) catch return false;
    defer listing.deinit();
    for (listing.offers) |offer| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, model)) return true;
    }
    return false;
}

test "a second /login takes the list the gateway answers then: /model lists and uses a model added since the first, and no longer lists one taken away" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    var config = cli_args.parse(&.{"metacodes"}, a);
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer app.deinit();

    const origin = try originOf(a, gateway);
    var applied = app.applyMetaskSession(
        .{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS },
        try case.tokenJson(origin, SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null and applied.storage_error == null);
    try testing.expect(modelPickerLists(app, "glm-5-air"));
    try testing.expect(!modelPickerLists(app, "glm-6"));
    try testing.expectError(error.OfferMissing, offerIdText(app, "metask", "glm-6", "anthropic_messages"));

    applied = app.applyMetaskSession(
        .{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS_CHANGED },
        try case.tokenJson(origin, NEW_SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null and applied.storage_error == null);
    try testing.expect(modelPickerLists(app, "glm-6"));
    try testing.expect(!modelPickerLists(app, "glm-5-air"));
    try testing.expectError(error.OfferMissing, offerIdText(app, "metask", "glm-5-air", "anthropic_messages"));

    const added = try offerIdText(app, "metask", "glm-6", "anthropic_messages");
    try testing.expect(model_select.select(app.modelRoutes(), &added) == .switched);
    try sendOneTurn(app);
    const captured = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(captured, "authorization").?);
    try testing.expectEqualStrings("\"glm-6\"", captured.jsonField("model").?);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
}

// ── a sign-in revokes the session it replaced (#560) ────────────────────────

/// A third Metask session's access token.
const THIRD_SESSION_TOKEN = "at-metask-session-three";

/// The fake site's answer to a device-code request: the code is confirmed
/// at once, so the first poll gets the token response.
const DEVICE_GRANT = "{\"device_code\":\"dev-560\",\"user_code\":\"CODE-560\",\"verification_uri\":\"http://127.0.0.1:9/device\",\"expires_in\":60,\"interval\":1}";

const ReplacedOutcome = core.api_metask_oauth.ReplacedOutcome;

/// The refresh token of the Metask session stored now.
fn storedRefreshToken(case: *Case) ![]const u8 {
    var session = try core.provider_oauth.Session.initHome(testing.allocator, case.state, core.provider_ids.Slug.lit("metask"));
    defer session.deinit();
    if (!try session.load()) return error.NoSessionStored;
    return case.arena().dupe(u8, session.tokens.?.refresh_token);
}

/// How many requests `server` received whose request line starts so.
fn countRequests(server: *harness.MockServer, line_prefix: []const u8) usize {
    var count: usize = 0;
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.startsWith(u8, requestLine(captured), line_prefix)) count += 1;
    }
    return count;
}

/// Request `index` is a revocation of the session whose access token is
/// `access`: its refresh token, as the metacodes client, and nothing else.
fn expectRevocationOf(server: *harness.MockServer, index: usize, comptime access: []const u8) !void {
    const captured = server.requestAt(index) orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /api/oauth/revoke "));
    try testing.expectEqualStrings("token=mrt-" ++ access ++ "&token_type_hint=refresh_token&client_id=metacodes", captured.body());
    try expectAbsent(captured.raw, "Bearer");
}

/// A session on no route, as `main` starts the TUI with nothing configured.
fn unboundApp(case: *Case, io: std.Io) !*App {
    var config = cli_args.parse(&.{"metacodes"}, case.arena());
    config.state_root = case.state;
    return App.initWithOptions(testing.allocator, io, config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
}

test "a second /login revokes the session it replaced, once, with its refresh token, after the new token response (#560)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    // Metask's site and its gateway at one origin, as at www.metask-ai.com:
    // a turn on the first session; the second sign-in's device code and
    // token response (naming the site, filled in once its port is known);
    // the revocation; a turn on the second session.
    var replies = [_][]const u8{ ANTHROPIC_SSE, DEVICE_GRANT, "", "", ANTHROPIC_SSE };
    var site = try harness.MockServer.startCassette(&replies, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    replies[2] = try case.tokenJson(origin, NEW_SESSION_TOKEN);
    try case.guard("METASK_SITE_URL", (try a.dupeZ(u8, origin)).ptr);
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try unboundApp(&case, io_runtime.io());
    defer app.deinit();

    // The first /login replaces nothing.
    var applied = app.applyMetaskSession(
        .{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS },
        try case.tokenJson(origin, SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null and applied.storage_error == null);
    try testing.expectEqual(ReplacedOutcome.nothing_replaced, applied.replaced);
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(site.lastRequest().?, "authorization").?);

    // The second: its device code and token response, then the switch.
    const token_json = try core.api_metask_oauth.acquireDeviceToken(testing.allocator, io_runtime.io(), origin, false, null);
    defer testing.allocator.free(token_json);
    applied = app.applyMetaskSession(.{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS }, token_json, null);
    try testing.expect(applied.switch_error == null and applied.storage_error == null and applied.rollback_error == null);
    try testing.expectEqual(ReplacedOutcome.revoked, applied.replaced);
    try testing.expectEqualStrings("mrt-" ++ NEW_SESSION_TOKEN, try storedRefreshToken(&case));

    // Revoked after the new token response, with the first session's
    // refresh token and nothing of the second's.
    try testing.expectEqual(@as(usize, 4), site.requestCount());
    try testing.expect(std.mem.startsWith(u8, requestLine(site.requestAt(2).?), "POST /api/oauth/token "));
    try expectRevocationOf(site, 3, SESSION_TOKEN);
    try expectAbsent(site.requestAt(3).?.raw, NEW_SESSION_TOKEN);

    // The next turn carries the second session's token: the revocation
    // ended the first one only.
    try sendOneTurn(app);
    const turn = site.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(turn, "authorization").?);
    try testing.expectEqual(@as(usize, 1), countRequests(site, "POST /api/oauth/revoke "));
}

test "a /login that is not stored or cannot bind sends no revocation: the previous session stays stored and working (#560)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    // The site and its gateway: any request gets a turn's answer.
    var site = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try case.guard("METASK_SITE_URL", (try a.dupeZ(u8, origin)).ptr);
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try unboundApp(&case, io_runtime.io());
    defer app.deinit();
    var applied = app.applyMetaskSession(
        .{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS },
        try case.tokenJson(origin, SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null and applied.storage_error == null);

    // Not stored: the token response names no gateway.
    const unusable = "{\"access_token\":\"" ++ NEW_SESSION_TOKEN ++ "\",\"refresh_token\":\"mrt-" ++ NEW_SESSION_TOKEN ++ "\",\"token_type\":\"bearer\",\"expires_in\":3600}";
    applied = app.applyMetaskSession(.{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS }, unusable, null);
    try testing.expect(applied.storage_error != null);
    try testing.expectEqual(ReplacedOutcome.nothing_replaced, applied.replaced);

    // Stored, but no route to bind (a model the gateway does not list), so
    // rolled back.
    applied = app.applyMetaskSession(
        .{ .gateway = origin, .model = "glm-7", .models_json = GATEWAY_MODELS },
        try case.tokenJson(origin, NEW_SESSION_TOKEN),
        null,
    );
    try testing.expectEqual(@as(?anyerror, error.OfferUnavailable), applied.switch_error);
    try testing.expect(applied.rollback_error == null);
    try testing.expectEqual(ReplacedOutcome.nothing_replaced, applied.replaced);

    // Nothing reached the site; the first session is the one stored, and works.
    try testing.expectEqual(@as(usize, 0), site.requestCount());
    try testing.expectEqualStrings("mrt-" ++ SESSION_TOKEN, try storedRefreshToken(&case));
    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(site.lastRequest().?, "authorization").?);
}

test "a revocation that is refused or not answered in time leaves the /login done (#560)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    // The site refuses the first revocation, answers the second only when
    // released, then serves the turn.
    var site = try harness.MockServer.startHttpCassette(
        &.{ "{\"error\":\"server_error\"}", "", ANTHROPIC_SSE },
        &.{ "HTTP/1.1 500 Internal Server Error", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" },
    );
    defer site.stop();
    const origin = try originOf(a, site);
    try case.guard("METASK_SITE_URL", (try a.dupeZ(u8, origin)).ptr);
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try unboundApp(&case, io_runtime.io());
    defer app.deinit();
    const choice: App.MetaskSession = .{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS };
    var applied = app.applyMetaskSession(choice, try case.tokenJson(origin, SESSION_TOKEN), null);
    try testing.expectEqual(ReplacedOutcome.nothing_replaced, applied.replaced);

    // Refused: the sign-in stands.
    applied = app.applyMetaskSession(choice, try case.tokenJson(origin, NEW_SESSION_TOKEN), null);
    try testing.expect(applied.switch_error == null and applied.storage_error == null and applied.rollback_error == null);
    try testing.expectEqual(ReplacedOutcome.failed, applied.replaced);
    try testing.expectEqualStrings("mrt-" ++ NEW_SESSION_TOKEN, try storedRefreshToken(&case));
    try expectRevocationOf(site, 0, SESSION_TOKEN);

    // Not answered: the sign-in stands once the bound is up.
    site.gateResponseAt(1);
    applied = app.applyMetaskSession(choice, try case.tokenJson(origin, THIRD_SESSION_TOKEN), null);
    try testing.expect(applied.switch_error == null and applied.storage_error == null and applied.rollback_error == null);
    try testing.expectEqual(ReplacedOutcome.timed_out, applied.replaced);
    site.releaseGatedResponse();
    try testing.expectEqualStrings("mrt-" ++ THIRD_SESSION_TOKEN, try storedRefreshToken(&case));
    try expectRevocationOf(site, 1, NEW_SESSION_TOKEN);
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ THIRD_SESSION_TOKEN, headerValue(site.lastRequest().?, "authorization").?);
}

/// A `/v1/models` answer of another account: no glm-5-air.
const OTHER_GATEWAY_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\",\"max_input_tokens\":200000,\"max_tokens\":32000},{\"id\":\"glm-6\",\"max_input_tokens\":200000,\"max_tokens\":32000}]}";

test "/login that cannot move the session leaves the previous route and models working, and frees nothing in use (#485, #527)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var second_gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer second_gateway.stop();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const origin = try originOf(a, gateway);
    try case.writeSignedIn();
    const app = try signedInApp(&case, io_runtime.io(), origin, null);
    defer app.deinit();
    // Signed in once: on the session, with its models.
    try case.storeSession(origin, SESSION_TOKEN);
    try app.bindMetaskSession(.{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS });
    const messages_url = try std.fmt.allocPrint(a, "{s}/v1/messages", .{origin});

    // The real /login order: the second token response reaches the durable
    // import before its missing offer makes the route switch fail. It names
    // another gateway, so sending B on the old route would also cross origins.
    const second_origin = try originOf(a, second_gateway);
    const applied = app.applyMetaskSession(.{
        .gateway = second_origin,
        .model = "glm-5-air",
        .models_json = OTHER_GATEWAY_MODELS,
    }, try case.tokenJson(second_origin, NEW_SESSION_TOKEN), null);
    try testing.expectEqual(@as(?anyerror, error.OfferUnavailable), applied.switch_error);
    try testing.expect(applied.storage_error == null);
    try testing.expect(applied.rollback_error == null);

    // Everything is as before: the offer in force, the first sign-in's
    // models (glm-5-air is the first sign-in's), and the session's token.
    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expectEqualStrings("glm-5", current.request_model_id);
    try testing.expectEqualStrings(messages_url, current.endpoint_ref);
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(gateway.lastRequest().?, "authorization").?);
    try testing.expectEqual(@as(usize, 0), second_gateway.requestCount());
    const offer = try offerIdText(app, "metask", "glm-5-air", "anthropic_messages");
    try testing.expect(model_select.select(app.modelRoutes(), &offer) == .switched);
    try sendOneTurn(app);
    const picked = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(picked, "authorization").?);
    try testing.expectEqualStrings("\"glm-5-air\"", picked.jsonField("model").?);
    try expectNeverSent(gateway, METASK_KEY);
    // The durable half rolled back too: a restart cannot pick up session B,
    // and the previous auth.json (including its key) is intact.
    var stored_session = try core.provider_oauth.Session.initHome(testing.allocator, case.state, core.provider_ids.Slug.lit("metask"));
    defer stored_session.deinit();
    try testing.expect(try stored_session.load());
    try testing.expectEqualStrings(SESSION_TOKEN, stored_session.tokens.?.access_token);
    var restored_auth = try core.core_auth.loadDefault(testing.allocator, case.state);
    defer restored_auth.deinit(testing.allocator);
    try testing.expectEqualStrings("glm-5", restored_auth.selected_model.?);
    try testing.expectEqualStrings(METASK_KEY, restored_auth.api_key.?);
    // The testing allocator checks the rest at `app.deinit`: nothing the
    // failed sign-in allocated leaks, and nothing is freed twice.
}

test "/login that cannot bind a first session keeps the default and stores no partial sign-in (#485, #527)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try storeDefault(&case, "house-relay", "relay-model");
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    var config = cli_args.parse(&.{"metacodes"}, a);
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer app.deinit();
    const origin = try originOf(a, gateway);
    // A model the gateway does not list: the switch fails.
    const applied = app.applyMetaskSession(
        .{ .gateway = origin, .model = "glm-7", .models_json = GATEWAY_MODELS },
        try case.tokenJson(origin, NEW_SESSION_TOKEN),
        null,
    );
    try testing.expectEqual(@as(?anyerror, error.OfferUnavailable), applied.switch_error);
    try testing.expect(!applied.default_forgotten);
    try testing.expect(applied.default_error == null);
    try testing.expect(applied.rollback_error == null);
    try testing.expect(app.unbound() != null);
    try testing.expect(!case.exists("state/oauth/metask.json"));
    try testing.expect(!case.exists("state/auth.json"));
    var store = try core.provider_config_store.Store.initHome(a, case.state);
    defer store.deinit();
    var document = try store.load();
    defer document.deinit();
    try testing.expect(document.global_selection != null);
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
}

test "/logout with .env configuring Metask: the session goes on with .env's key only, never the session signed out of (#485, #527)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    const file_key = "sk-metask-from-the-env-file";
    try case.write("state/.env", "METASK_API_KEY=" ++ file_key ++ "\n");
    var layer = try state_env.load(testing.allocator, case.state, .{
        .keys = &.{.{ .name = "METASK_API_KEY", .provider = "metask" }},
    });
    defer layer.deinit();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    // Started on the historical route; `.env` holds only a Metask key, so it
    // configures Metask.
    var config = cli_args.parse(&.{ "metacodes", "--base-url", (try std.fmt.allocPrintSentinel(a, "{s}/v1/messages", .{try originOf(a, gateway)}, 0)).ptr, "--model", "glm-5" }, a);
    config.state_root = case.state;
    config.credential_env_fallback = layer.lookup();
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, METASK_KEY, .{
        .route_state = .{ .bound = .metask },
        .local_route = .{ .provider = .{ .name = "metask" } },
    });
    defer app.deinit();
    try case.storeSession(try originOf(a, gateway), SESSION_TOKEN);
    try app.bindMetaskSession(.{ .gateway = try originOf(a, gateway), .model = "glm-5", .models_json = GATEWAY_MODELS });
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(gateway.lastRequest().?, "authorization").?);

    // A Metask key in the shell too: it is not what `.env` configures.
    const shell_key = "sk-metask-from-the-shell";
    try case.guard("METASK_API_KEY", shell_key);
    const done = try app.signOutOfMetask();
    try testing.expect(done.session == .switched);
    try testing.expectEqualStrings("Metask", done.session.switched.name);
    try testing.expectEqual(.local_config, done.session.switched.origin);
    try testing.expect(done.key_in_shell and done.key_in_local_config);

    const signed_out_at = gateway.requestCount();
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ file_key, headerValue(gateway.lastRequest().?, "authorization").?);
    // Another of the account's models: still `.env`'s key.
    const offer = try offerIdText(app, "metask", "glm-5-air", "anthropic_messages");
    try testing.expect(model_select.select(app.modelRoutes(), &offer) == .switched);
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ file_key, headerValue(gateway.lastRequest().?, "authorization").?);
    for (signed_out_at..gateway.requestCount()) |index| {
        const captured = gateway.requestAt(index) orelse continue;
        for ([_][]const u8{ SESSION_TOKEN, METASK_KEY, shell_key }) |secret| {
            if (std.mem.indexOf(u8, captured.raw, secret) != null) {
                std.debug.print("{s} was sent after /logout: {s}\n", .{ secret, requestLine(captured) });
                return error.CredentialStillSent;
            }
        }
    }
}

test "/logout says where the .env provider's key came from: the shell's, ahead of the file (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    // `.env` names the relay; its key is in the shell only.
    try case.write("state/.env", "METACODES_PROVIDER=house-relay\n");
    try case.guard(RELAY_ENV, RELAY_KEY);
    var layer = try state_env.load(testing.allocator, case.state, .{
        .keys = &.{.{ .name = RELAY_ENV, .provider = "house-relay" }},
    });
    defer layer.deinit();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const app = try signedInApp(&case, io_runtime.io(), try originOf(a, gateway), &layer);
    defer app.deinit();
    const done = try app.signOutOfMetask();
    try testing.expect(done.session == .switched);
    try testing.expectEqualStrings("House relay", done.session.switched.name);
    try testing.expectEqual(.environment, done.session.switched.origin);
    try testing.expectEqualStrings("from shell", done.session.switched.origin.label().?);
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ RELAY_KEY, headerValue(relay.lastRequest().?, "authorization").?);
}

test "/logout forgets a Metask default in the kernel too, at the store's revision (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    try case.writeSignedIn();
    try storeDefault(&case, "metask", "claude-sonnet-4-6");
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const app = try signedInApp(&case, io_runtime.io(), try originOf(a, gateway), null);
    defer app.deinit();
    const host = try app.providerHost();
    const done = try app.signOutOfMetask();
    try testing.expect(done.default_cleared);
    var store = try core.provider_config_store.Store.initHome(a, case.state);
    defer store.deinit();
    var document = try store.load();
    defer document.deinit();
    try testing.expect(document.global_selection == null);
    // The kernel mirrors the store's revision: a client that compares
    // against it sees no conflict that is not there.
    try testing.expectEqual(document.config_revision.value(), host.kernel.config_revision.value());
}

test "a named provider without its key starts unbound: no offer is marked current, in the picker or /providers (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    // The offer `--provider house-relay` resolves to, which `main` records
    // for the session (`config.selected_offer_id`).
    const named = blk: {
        var config = cli_args.parse(&.{"metacodes"}, a);
        config.state_root = case.state;
        const probe = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
        defer probe.deinit();
        break :blk try offerIdText(probe, "house-relay", "relay-model", "openai_chat");
    };
    var config = cli_args.parse(&.{ "metacodes", "--provider", "house-relay" }, a);
    config.state_root = case.state;
    config.selected_offer_id = &named;
    // No key for it: `main` opens the TUI unbound (第十节第 3 条).
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{
        .route_state = .{ .unbound = .{ .missing_credential = core.provider_ids.Slug.lit("house-relay") } },
    });
    defer app.deinit();
    const host = try app.providerHost();
    try testing.expect(host.kernel.currentOfferId() == null);
    // `/providers` marks what `model.list` calls current.
    var page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer page.deinit(testing.allocator);
    const listed = try host.kernel.modelList(.{}, .{}, testing.allocator, &page);
    for (listed.offers) |summary| try testing.expect(!summary.is_current);
    const described = host.kernel.modelDescribe(try core.provider_ids.OfferId.parse(&named)) orelse return error.OfferMissing;
    try testing.expect(!described.is_current);
    // The picker marks the kernel's current offer.
    var listing = try app.modelRoutes().snapshot(testing.allocator);
    defer listing.deinit();
    try testing.expect(listing.current == null);
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
}

test "/logout <provider>: the stored key goes, and a session that ran on it holds none (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try core.provider_api_key_store.save(testing.allocator, case.state, core.provider_ids.Slug.lit("house-relay"), .api_key, RELAY_KEY, null, core.util_time.nowUnix());
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    var config = cli_args.parse(&.{"metacodes"}, a);
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer app.deinit();
    try testing.expect(model_select.select(app.modelRoutes(), "relay-model") == .switched);
    var line_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("relay-model · saved key", app.bannerModelLine(&line_buf));

    const result = try app.forgetProviderKey(core.provider_ids.Slug.lit("house-relay"));
    try testing.expect(result.removed and result.unbound);
    try testing.expect(!case.exists("state/keys/house-relay.json"));
    try testing.expect(app.unbound().? == .missing_credential);
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    try testing.expectError(error.InvalidCredential, app.provider().sendStream(&messages, null, null, null, null, null, ""));
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    var reminder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer reminder.deinit();
    try app.writeUnboundReminder(&reminder.writer);
    try expectContains(reminder.written(), "No model is set up: House relay has no key.\n  Put " ++ RELAY_ENV ++ " in your shell, or in ");
}

// ── /login <provider> while a session runs on it (#566) ─────────────────────

const HOUSE = core.provider_ids.Slug.lit("house-relay");
const SPARE = core.provider_ids.Slug.lit("spare-relay");
const OAUTH_RELAY = core.provider_ids.Slug.lit("oauth-relay");
/// The keys `/login house-relay` stores, one after the other.
const SAVED_KEY = "sk-relay-saved-one";
const NEW_SAVED_KEY = "sk-relay-saved-two";
const SPARE_KEY = "sk-spare-saved";

/// `relayConfig`'s provider, and a second one, `spare-relay`, at `spare`.
fn twoRelaysConfig(a: std.mem.Allocator, origin: []const u8, spare: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"custom_providers": {{
        \\ "house-relay": {{
        \\  "display_name": "House relay",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/relay/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "relay-model", "display_name": "Relay model"}}]}},
        \\ "spare-relay": {{
        \\  "display_name": "Spare relay",
        \\  "credential_kinds": ["api_key"],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/spare/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "spare-model", "display_name": "Spare model"}}]}}}}}}
    , .{ RELAY_ENV, origin, spare });
}

/// A provider that signs in (`openai_oauth`), at `origin`. Its token
/// endpoint is a dead port: nothing here refreshes, so the token a request
/// carries is one a login stored.
fn oauthRelayConfig(a: std.mem.Allocator, origin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"oauth-relay": {{
        \\  "display_name": "OAuth relay",
        \\  "credential_kinds": ["openai_oauth"],
        \\  "oauth": {{"token_url": "http://127.0.0.1:9/token", "client_id": "relay-cli"}},
        \\  "channels": [{{"id": "primary", "base_url": "{s}/oauth/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "oauth-model", "display_name": "OAuth model"}}]}}}}}}
    , .{origin});
}

/// Store `key` for `provider` as `/login <provider>` stores a pasted key:
/// the step the dialog's worker runs (`ApiKeyPrepared.run`). A configured
/// provider has no key page, so the case builds what `prepareApiKey` hands
/// the worker; the check before storing is `provider_key_login_test`'s.
fn storeKeyAsLogin(case: *Case, io: std.Io, provider: core.provider_ids.Slug, key: []const u8) !void {
    const prepared: core.api_provider_login.ApiKeyPrepared = .{
        .options = .{ .state_root = case.state },
        .provider_id = provider,
        .provider_label = provider.slice(),
        .kind = .api_key,
        .page = .{ .id = core.provider_ids.Slug.lit("keys"), .label = "Keys", .url = "https://keys.invalid/" },
        .secret = key,
        .check = false,
    };
    _ = try prepared.run(testing.allocator, io, core.api_oauth_login.stderrNotify(), null);
}

/// Store a sign-in to `oauth-relay` as `/login oauth-relay` stores one: the
/// import its grant ends in.
fn storeRelaySignIn(case: *Case, access: []const u8) !void {
    const token_json = try std.fmt.allocPrint(case.arena(),
        \\{{"access_token":"{s}","refresh_token":"rt-{s}","token_type":"bearer","expires_in":3600}}
    , .{ access, access });
    try core.api_provider_login.importTokenResponse(testing.allocator, case.state, OAUTH_RELAY, token_json, "relay-cli", null);
}

/// A session started on no route, put on `model` the way a `/model` pick
/// puts it.
fn sessionOn(case: *Case, io: std.Io, model: []const u8) !*App {
    var config = cli_args.parse(&.{"metacodes"}, case.arena());
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io, config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    errdefer app.deinit();
    try testing.expect(model_select.select(app.modelRoutes(), model) == .switched);
    return app;
}

test "/login <provider> stores a new key while the session runs on its saved key: the next turn sends the new key, on the same route (#566)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    try storeKeyAsLogin(&case, io_runtime.io(), HOUSE, SAVED_KEY);
    const app = try sessionOn(&case, io_runtime.io(), "relay-model");
    defer app.deinit();
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ SAVED_KEY, headerValue(relay.lastRequest().?, "authorization").?);

    // The provider stopped taking that key (deleted on its site, say):
    // `/login house-relay` stores another, and the session goes on with it.
    try storeKeyAsLogin(&case, io_runtime.io(), HOUSE, NEW_SAVED_KEY);
    try testing.expect(app.adoptProviderLogin(HOUSE.slice()));
    try sendOneTurn(app);
    const captured = relay.lastRequest().?;
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /relay/v1/chat/completions "));
    try testing.expectEqualStrings("Bearer " ++ NEW_SAVED_KEY, headerValue(captured, "authorization").?);
    try testing.expectEqual(@as(usize, 2), relay.requestCount());
    // Only the key moved: the route, its model and the pick's scope stay.
    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(current.provider_id.eqlText("house-relay"));
    try testing.expectEqualStrings("relay-model", current.request_model_id);
    const host = try app.providerHost();
    try testing.expectEqual(core.provider_selection.Scope.session, host.kernel.effectiveSelection().?.scope);
    var line_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("relay-model · saved key", app.bannerModelLine(&line_buf));
}

test "/login <provider> for a provider the session is not on leaves the session as it is (#566)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    var spare = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer spare.stop();
    try case.write("state/config.json", try twoRelaysConfig(a, try originOf(a, relay), try originOf(a, spare)));
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    try storeKeyAsLogin(&case, io_runtime.io(), HOUSE, SAVED_KEY);
    const app = try sessionOn(&case, io_runtime.io(), "relay-model");
    defer app.deinit();
    const bound = app.api_key;

    try storeKeyAsLogin(&case, io_runtime.io(), SPARE, SPARE_KEY);
    try testing.expect(!app.adoptProviderLogin(SPARE.slice()));
    // Not bound again: the session holds the very bytes it held, not a copy.
    try testing.expect(app.api_key.ptr == bound.ptr);
    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(current.provider_id.eqlText("house-relay"));
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ SAVED_KEY, headerValue(relay.lastRequest().?, "authorization").?);
    try testing.expectEqual(@as(usize, 0), spare.requestCount());
    try expectNeverSent(relay, SPARE_KEY);
}

test "/login <provider> signs in again while the session runs on its sign-in: the session sends the new token, not the one the process held (#566)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try oauthRelayConfig(a, try originOf(a, relay)));
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    try storeRelaySignIn(&case, "at-relay-one");
    const app = try sessionOn(&case, io_runtime.io(), "oauth-model");
    defer app.deinit();
    var line_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("oauth-model · signed in", app.bannerModelLine(&line_buf));
    // Each turn starts as the REPL starts it, with the token refresh.
    _ = try app.refreshRouteCredential();
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer at-relay-one", headerValue(relay.lastRequest().?, "authorization").?);

    // `/login oauth-relay` again (another account, say). The process held
    // the first login's tokens; the session moves onto the new one at once,
    // and the turn's refresh keeps it there.
    try storeRelaySignIn(&case, "at-relay-two");
    try testing.expect(app.adoptProviderLogin(OAUTH_RELAY.slice()));
    try testing.expectEqualStrings("at-relay-two", app.api_key);
    try testing.expect(!(try app.refreshRouteCredential()));
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer at-relay-two", headerValue(relay.lastRequest().?, "authorization").?);
    try testing.expectEqualStrings("oauth-model · signed in", app.bannerModelLine(&line_buf));
}

test "/login <provider> leaves a session running elsewhere where it is, though the stored default is on that provider (#566)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try storeDefault(&case, "house-relay", "relay-model");
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    // The default had no key at the start, so the session went on the
    // Metask sign-in; the kernel still names the default as current.
    const app = try signedInApp(&case, io_runtime.io(), try originOf(a, gateway), null);
    defer app.deinit();
    const named = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(named.provider_id.eqlText("house-relay"));

    // A key for the default: the session does not move onto it.
    try storeKeyAsLogin(&case, io_runtime.io(), HOUSE, SAVED_KEY);
    try testing.expect(!app.adoptProviderLogin(HOUSE.slice()));
    try testing.expectEqualStrings(METASK_KEY, app.api_key);
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ METASK_KEY, headerValue(gateway.lastRequest().?, "authorization").?);
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
}

// ── through the real CLI ─────────────────────────────────────────────────────

const Run = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,
};

test "/logout revokes the Metask session at the server first, as the metacodes client, and sends no token anywhere else (#527)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    // The authorization server: answers the revocation with 200.
    var site = try harness.MockServer.startCassette(&.{""}, 0);
    defer site.stop();
    try case.guard("METASK_SITE_URL", (try a.dupeZ(u8, try originOf(a, site))).ptr);
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    var config = cli_args.parse(&.{"metacodes"}, a);
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer app.deinit();
    const origin = try originOf(a, gateway);
    try case.storeSession(origin, SESSION_TOKEN);
    try app.bindMetaskSession(.{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS });

    const done = try app.signOutOfMetask();
    try testing.expectEqual(core.api_metask_oauth.RevokeOutcome.revoked, done.revoke);
    try testing.expect(done.removed.device);
    try testing.expect(!case.exists("state/oauth/metask.json"));
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    const revoke = site.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(revoke), "POST /api/oauth/revoke "));
    try expectContains(revoke.raw, "token=mrt-" ++ SESSION_TOKEN ++ "&token_type_hint=refresh_token&client_id=metacodes");
    // The access token goes nowhere at sign-out; the gateway heard nothing.
    try expectAbsent(revoke.raw, "Bearer");
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
}

test "metacodes login --provider metask without a terminal revokes the session it replaced, after the new token response, and says so (#560)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    // Two sign-ins at the site (and gateway): each a device code and a token
    // response (filled in once the port is known), then the revocation, the
    // second one refused.
    var replies = [_][]const u8{ DEVICE_GRANT, "", GATEWAY_MODELS, "", "", DEVICE_GRANT, "", GATEWAY_MODELS, "", "{\"error\":\"server_error\"}" };
    const ok = "HTTP/1.1 200 OK";
    var site = try harness.MockServer.startHttpCassette(&replies, &.{ ok, ok, ok, ok, ok, ok, ok, ok, ok, "HTTP/1.1 500 Internal Server Error" });
    defer site.stop();
    const origin = try originOf(a, site);
    replies[1] = try case.tokenJson(origin, NEW_SESSION_TOKEN);
    replies[6] = try case.tokenJson(origin, THIRD_SESSION_TOKEN);
    try case.storeSession(origin, SESSION_TOKEN);
    const site_env = try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{origin});
    const secrets = [_][]const u8{ SESSION_TOKEN, NEW_SESSION_TOKEN, THIRD_SESSION_TOKEN, "mrt-" };

    const out = try runCli(&case, cli, &.{site_env}, &.{ "login", "--provider", "metask", "--no-browser", "--reauth" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "Stored Metask OAuth session. No secret was printed.\nMetask revoked the previous sign-in.\n");
    try testing.expectEqualStrings("mrt-" ++ NEW_SESSION_TOKEN, try storedRefreshToken(&case));
    try testing.expectEqual(@as(usize, 5), site.requestCount());
    try testing.expect(std.mem.startsWith(u8, requestLine(site.requestAt(1).?), "POST /api/oauth/token "));
    try expectRevocationOf(site, 4, SESSION_TOKEN);
    for (secrets) |secret| try expectAbsent(out.stderr, secret);

    // Refused: the sign-in is stored all the same, and the run says what
    // stays valid, in sign-out's words.
    const refused = try runCli(&case, cli, &.{site_env}, &.{ "login", "--provider", "metask", "--no-browser", "--reauth" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ refused.exit_code, refused.stderr });
    try testing.expectEqual(@as(i32, 0), refused.exit_code);
    try expectContains(refused.stderr, "warning: Metask could not revoke the previous sign-in; it stays valid there until it expires.\n");
    try testing.expectEqualStrings("mrt-" ++ THIRD_SESSION_TOKEN, try storedRefreshToken(&case));
    try testing.expectEqual(@as(usize, 10), site.requestCount());
    try expectRevocationOf(site, 9, NEW_SESSION_TOKEN);
    for (secrets) |secret| try expectAbsent(refused.stderr, secret);
}

test "metacodes login without a terminal keeps a stored Metask sign-in, also with its access token expired, and --reauth signs in again (#1053)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var replies = [_][]const u8{ DEVICE_GRANT, "", GATEWAY_MODELS, "", "" };
    var site = try harness.MockServer.startHttpCassette(&replies, &.{ "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" });
    defer site.stop();
    const origin = try originOf(a, site);
    replies[1] = try case.tokenJson(origin, NEW_SESSION_TOKEN);
    const site_env = try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{origin});
    const secrets = [_][]const u8{ SESSION_TOKEN, NEW_SESSION_TOKEN, "mrt-" };

    var session = try core.provider_oauth.Session.initHome(testing.allocator, case.state, core.provider_ids.Slug.lit("metask"));
    defer session.deinit();
    try session.importOutcome(.{
        .access_token = SESSION_TOKEN,
        .refresh_token = "mrt-" ++ SESSION_TOKEN,
        .expires_in_seconds = 600,
        .gateway_url = origin,
        .models_url = try std.fmt.allocPrint(a, "{s}/v1/models", .{origin}),
    }, 0);

    const kept_runs = [_][]const []const u8{
        &.{ "login", "--provider", "metask", "--no-browser" },
        &.{"login"},
        &.{ "login", "--no-browser" },
    };
    for (kept_runs) |args| {
        const kept = try runCli(&case, cli, &.{site_env}, args);
        errdefer std.debug.print("{s}: exit {d}; stderr:\n{s}\n", .{ args[args.len - 1], kept.exit_code, kept.stderr });
        try testing.expectEqual(@as(i32, 0), kept.exit_code);
        try expectContains(kept.stderr, "A Metask sign-in is already stored here;");
        try expectContains(kept.stderr, "The next start renews its access token with the stored refresh token when it has expired.\n");
        try expectContains(kept.stderr, "login --reauth` signs in again, also when the stored one no longer works");
        try expectAbsent(kept.stderr, "Stored Metask OAuth session");
        for (secrets) |secret| try expectAbsent(kept.stderr, secret);
        try testing.expectEqual(@as(usize, 0), site.requestCount());
        try testing.expectEqualStrings("mrt-" ++ SESSION_TOKEN, try storedRefreshToken(&case));
    }

    const again = try runCli(&case, cli, &.{site_env}, &.{ "login", "--provider", "metask", "--no-browser", "--reauth" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ again.exit_code, again.stderr });
    try testing.expectEqual(@as(i32, 0), again.exit_code);
    try expectContains(again.stderr, "Stored Metask OAuth session. No secret was printed.\n");
    try expectAbsent(again.stderr, "already stored here");
    try testing.expectEqual(@as(usize, 5), site.requestCount());
    try testing.expect(std.mem.startsWith(u8, requestLine(site.requestAt(0).?), "POST /api/oauth/device"));
    try testing.expect(std.mem.startsWith(u8, requestLine(site.requestAt(1).?), "POST /api/oauth/token "));
    try expectRevocationOf(site, 4, SESSION_TOKEN);
    try testing.expectEqualStrings("mrt-" ++ NEW_SESSION_TOKEN, try storedRefreshToken(&case));
}

test "metacodes login without a terminal and with no stored sign-in still signs in (#1053)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var replies = [_][]const u8{ DEVICE_GRANT, "", GATEWAY_MODELS, "" };
    var site = try harness.MockServer.startHttpCassette(&replies, &.{ "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" });
    defer site.stop();
    const origin = try originOf(a, site);
    replies[1] = try case.tokenJson(origin, NEW_SESSION_TOKEN);
    const site_env = try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{origin});

    const out = try runCli(&case, cli, &.{site_env}, &.{ "login", "--provider", "metask", "--no-browser" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "Stored Metask OAuth session. No secret was printed.\n");
    try expectAbsent(out.stderr, "already stored here");
    try testing.expectEqual(@as(usize, 4), site.requestCount());
    try testing.expectEqualStrings("mrt-" ++ NEW_SESSION_TOKEN, try storedRefreshToken(&case));
}

test "metacodes login without a terminal, a provider and a stored sign-in stops at the terminal check and contacts nobody (#1053)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var replies = [_][]const u8{DEVICE_GRANT};
    var site = try harness.MockServer.startHttpCassette(&replies, &.{"HTTP/1.1 200 OK"});
    defer site.stop();
    const site_env = try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{try originOf(a, site)});

    const runs = [_][]const []const u8{ &.{"login"}, &.{ "login", "--no-browser" } };
    for (runs) |args| {
        const out = try runCli(&case, cli, &.{site_env}, args);
        errdefer std.debug.print("{s}: exit {d}; stderr:\n{s}\n", .{ args[args.len - 1], out.exit_code, out.stderr });
        try testing.expectEqual(@as(i32, 1), out.exit_code);
        try expectContains(out.stderr, "Login setup needs an interactive terminal");
        try expectAbsent(out.stderr, "already stored here");
        try testing.expectEqual(@as(usize, 0), site.requestCount());
    }
}

test "metacodes login --reauth goes only with the Metask sign-in in the browser or with a code (#1053)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const runs = [_][]const []const u8{
        &.{ "login", "--provider", "deepseek", "--reauth" },
        &.{ "login", "--api-key", "sk-reauth-1053", "--reauth" },
        &.{ "login", "--provider", "metask", "--oauth-token-json", "token.json", "--reauth" },
        &.{ "login", "--provider", "metask", "--api-key-stdin", "--reauth" },
    };
    for (runs) |args| {
        const out = try runCli(&case, cli, &.{}, args);
        errdefer std.debug.print("{s}: exit {d}; stderr:\n{s}\n", .{ args[2], out.exit_code, out.stderr });
        try testing.expectEqual(@as(i32, 2), out.exit_code);
        try expectContains(out.stderr, "error: --reauth goes with the Metask sign-in in the browser or with a code: login --reauth, or login --provider metask --reauth\n");
        try expectAbsent(out.stderr, "sk-reauth-1053");
    }
    try testing.expect(!case.exists("state/auth.json"));
    try testing.expect(!case.exists("state/oauth/metask.json"));
    try testing.expect(!case.exists("state/keys/deepseek.json"));
}

test "metacodes login --provider metask --oauth-token-json revokes the session it replaced, not the same session imported again (#560)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    // The site answers the one revocation.
    var site = try harness.MockServer.startCassette(&.{""}, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try case.storeSession(origin, SESSION_TOKEN);
    try case.write("work/token.json", try case.tokenJson(origin, NEW_SESSION_TOKEN));
    const site_env = try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{origin});
    const args = [_][]const u8{ "login", "--provider", "metask", "--oauth-token-json", try std.fs.path.join(a, &.{ case.work, "token.json" }) };

    const out = try runCli(&case, cli, &.{site_env}, &args);
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "Stored an OAuth login for provider 'metask'. No secret was printed.\nMetask revoked the previous sign-in.\n");
    try testing.expectEqualStrings("mrt-" ++ NEW_SESSION_TOKEN, try storedRefreshToken(&case));
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    try expectRevocationOf(site, 0, SESSION_TOKEN);

    // The same token response again: the session stored is that one, and
    // revoking it would end it. Nothing is sent, and nothing said.
    const again = try runCli(&case, cli, &.{site_env}, &args);
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ again.exit_code, again.stderr });
    try testing.expectEqual(@as(i32, 0), again.exit_code);
    try expectAbsent(again.stderr, "revoke");
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    try testing.expectEqualStrings("mrt-" ++ NEW_SESSION_TOKEN, try storedRefreshToken(&case));
}

const Probes = enum { barred, allowed };

fn runCli(case: *Case, cli: []const u8, env: []const []const u8, args: []const []const u8) !Run {
    return runCliWith(case, cli, .barred, env, args);
}

fn runCliWith(case: *Case, cli: []const u8, probes: Probes, env: []const []const u8, args: []const []const u8) !Run {
    const a = case.arena();
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    const base = [_][]const u8{
        "/usr/bin/env",
        try std.fmt.allocPrint(a, "HOME={s}", .{case.home}),
        "PATH=/usr/bin:/bin",
        "METACODES_KG_AUTOSTART=0",
        "METACODES_JEV_URL=off",
        // Sign-out revokes a stored session at the server (#527): a dead
        // port, never Metask's, unless a case points it at its own mock.
        "METASK_SITE_URL=http://127.0.0.1:9",
        switch (probes) {
            .barred => "METACODES_NO_PROBE=1",
            .allowed => "METACODES_NO_UPDATE_CHECK=1",
        },
    };
    for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    for (env) |assignment| try argv.append(a, (try a.dupeZ(u8, assignment)).ptr);
    for ([_][]const u8{ cli, "--state-dir", case.state }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv.append(a, null);
    const out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, case.work);
    return .{ .exit_code = out.exit_code, .stdout = out.stdout, .stderr = out.stderr };
}

fn cliPath(case: *Case) !?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return null;
    return try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), case.arena());
}

/// Store `config.json`'s `global_selection` on `provider`'s offer for `model`
/// (what `/model`'s "every future session" commits), resolved in an App
/// built on this state root.
fn storeDefault(case: *Case, provider: []const u8, model: []const u8) !void {
    const a = case.arena();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    var config = cli_args.parse(&.{"metacodes"}, a);
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer app.deinit();
    const host = try app.providerHost();
    const offer = for (host.kernel.catalogSnapshot().items()) |*candidate| {
        if (candidate.provider_id.eqlText(provider) and std.mem.eql(u8, candidate.request_model_id, model)) break candidate;
    } else return error.OfferMissing;
    var store = try core.provider_config_store.Store.initHome(a, case.state);
    defer store.deinit();
    _ = try core.provider_config_store.setGlobalSelection(&store, core.provider_selection.RuntimeSelection.pinned(offer.offer_id, offer.offer_revision, .global), null, null);
}

test "metacodes logout removes both Metask sign-ins and a Metask default, says which, and the next start falls back (#499, #485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try case.writeSignedIn();
    try case.write("state/oauth/metask.json", "{\"access_token\":\"at-device\",\"refresh_token\":\"rt-device\"}");
    try storeDefault(&case, "metask", "claude-sonnet-4-6");

    const out = try runCli(&case, cli, &.{}, &.{"logout"});
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqualStrings("Logged out of Metask.\n", out.stderr);
    try expectAbsent(out.stderr, case.state);
    for ([_][]const u8{ METASK_KEY, "at-device", "rt-device", "at-login", "rt-login" }) |secret| try expectAbsent(out.stderr, secret);
    try testing.expect(!case.exists("state/auth.json"));
    try testing.expect(!case.exists("state/oauth/metask.json"));
    var store = try core.provider_config_store.Store.initHome(a, case.state);
    defer store.deinit();
    var document = try store.load();
    defer document.deinit();
    try testing.expect(document.global_selection == null);

    // The next plain start: no Metask credential, no stored default, the
    // .env provider decides.
    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\n");
    const next = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("next start exit {d}; stderr:\n{s}\n", .{ next.exit_code, next.stderr });
    try testing.expectEqual(@as(i32, 0), next.exit_code);
    const captured = relay.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ RELAY_KEY, headerValue(captured, "authorization").?);

    // Nothing left: says so.
    const again = try runCli(&case, cli, &.{}, &.{ "logout", "--provider", "metask" });
    try testing.expectEqualStrings("Not signed in to Metask.\n", again.stderr);
}

test "metacodes logout warns when Metask refuses the revocation, and says the sign-in stays valid there" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var replies = [_][]const u8{""};
    var site = try harness.MockServer.startHttpCassette(&replies, &.{"HTTP/1.1 500 Internal Server Error"});
    defer site.stop();
    const origin = try originOf(a, site);
    try case.storeSession(origin, SESSION_TOKEN);

    const out = try runCli(&case, cli, &.{try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{origin})}, &.{"logout"});
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqualStrings("Logged out of Metask.\nwarning: Metask could not revoke it; it stays valid there until it expires.\n", out.stderr);
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    try expectAbsent(out.stderr, SESSION_TOKEN);
    try expectAbsent(out.stderr, case.state);
}

test "metacodes logout --provider removes a stored key and says so in one line, with no path" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try core.provider_api_key_store.save(testing.allocator, case.state, core.provider_ids.Slug.lit("house-relay"), .api_key, RELAY_KEY, null, core.util_time.nowUnix());

    const out = try runCli(&case, cli, &.{}, &.{ "logout", "--provider", "house-relay" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqualStrings("Logged out of House relay.\n", out.stderr);
    try expectAbsent(out.stderr, case.state);
    try expectAbsent(out.stderr, RELAY_KEY);
    try testing.expect(!case.exists("state/keys/house-relay.json"));
}

test "metacodes logout warns when Metask does not answer the revocation in time, and the sign-in is still removed" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var replies = [_][]const u8{""};
    var site = try harness.MockServer.startCassetteSilent(&replies, 0, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try case.storeSession(origin, SESSION_TOKEN);

    const out = try runCli(&case, cli, &.{try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{origin})}, &.{"logout"});
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqualStrings("Logged out of Metask.\nwarning: Metask did not answer the revocation in time; it may stay valid there until it expires.\n", out.stderr);
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    try testing.expect(!case.exists("state/oauth/metask.json"));
    try expectAbsent(out.stderr, SESSION_TOKEN);
}

test "metacodes logout says the default model could not be checked, and still signs out" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var site = try harness.MockServer.startCassette(&.{""}, 0);
    defer site.stop();
    try case.storeSession(try originOf(a, site), SESSION_TOKEN);
    try storeDefault(&case, "metask", "claude-sonnet-4-6");
    try case.tmp.dir.createDirPath(testing.io, "state/config.json.tmp");

    const out = try runCli(&case, cli, &.{try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{try originOf(a, site)})}, &.{"logout"});
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "Logged out of Metask.\n");
    try expectContains(out.stderr, "warning: the stored default could not be checked (");
    try expectAbsent(out.stderr, case.state);
    try testing.expect(!case.exists("state/oauth/metask.json"));
}

test "metacodes logout names a METASK_API_KEY that still signs a start in, from the shell or .env, and never its value" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    try case.write("state/.env", "METASK_API_KEY=" ++ METASK_KEY ++ "\n");

    const from_file = try runCli(&case, cli, &.{}, &.{"logout"});
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ from_file.exit_code, from_file.stderr });
    try testing.expectEqual(@as(i32, 0), from_file.exit_code);
    try testing.expectEqualStrings("Not signed in to Metask.\nwarning: METASK_API_KEY is still set in .env; remove it there to stay signed out.\n", from_file.stderr);
    try expectAbsent(from_file.stderr, METASK_KEY);
    try expectAbsent(from_file.stderr, case.state);

    try case.write("state/.env", "");
    const from_shell = try runCli(&case, cli, &.{"METASK_API_KEY=" ++ METASK_KEY}, &.{"logout"});
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ from_shell.exit_code, from_shell.stderr });
    try testing.expectEqual(@as(i32, 0), from_shell.exit_code);
    try testing.expectEqualStrings("Not signed in to Metask.\nwarning: METASK_API_KEY is still set in your shell; a start signs in with it until you unset it.\n", from_shell.stderr);
    try expectAbsent(from_shell.stderr, METASK_KEY);
}

test "metacodes login status says which level decides a plain start and what each holds, never a secret" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    const secrets = [_][]const u8{ RELAY_KEY, SESSION_TOKEN, METASK_KEY, "at-login", "rt-login" };

    // Nothing set up: level 7.
    var out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "This start uses no provider: nothing is set up.");
    try expectContains(out.stderr, "Level 7 of 7 decided; the first that applies wins:");
    try expectContains(out.stderr, "> 7 nothing");
    try expectContains(out.stderr, "No secret was printed.");

    // `.env` configures a provider: level 6, named by the file.
    try case.write("state/config.json", try relayConfig(a, "http://127.0.0.1:9"));
    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\nMETACODES_PROVIDER=house-relay\n");
    out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    try expectContains(out.stderr, "This start uses House relay from ");
    try expectContains(out.stderr, "Level 6 of 7 decided");
    try expectContains(out.stderr, "; " ++ RELAY_ENV ++ ", METACODES_PROVIDER; configures House relay\n");
    for (secrets) |secret| try expectAbsent(out.stderr, secret);

    // The Metask session outranks it: level 5, with the model it chose.
    try case.storeSession("http://127.0.0.1:9", SESSION_TOKEN);
    try case.write("state/auth.json", "{\"selected_model\":\"glm-5\",\"reasoning_effort\":\"low\"}");
    out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    try expectContains(out.stderr, "This start uses Metask, signed in · glm-5 · reasoning low.");
    try expectContains(out.stderr, "> 5 Metask sign-in: the session (");
    try expectContains(out.stderr, "auth.json: model glm-5, reasoning low\n");
    for (secrets) |secret| try expectAbsent(out.stderr, secret);

    // A key in auth.json is the historical path's, ahead of the session.
    try case.writeSignedIn();
    out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    try expectContains(out.stderr, "This start uses Metask with the key in auth.json · glm-5 · reasoning low.");
    try expectContains(out.stderr, "; a key; an older browser sign-in\n");
    for (secrets) |secret| try expectAbsent(out.stderr, secret);

    // A default stored with /model whose provider has its key: level 4.
    try storeDefault(&case, "house-relay", "relay-model");
    out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    try expectContains(out.stderr, "This start uses the default stored with /model: House relay · relay-model.");
    try expectContains(out.stderr, "> 4 stored default: House relay · relay-model\n");

    // The shell names a provider: level 1, and the stored default is not consulted.
    out = try runCli(&case, cli, &.{"METACODES_PROVIDER=house-relay"}, &.{ "login", "status" });
    try expectContains(out.stderr, "This start uses the provider the shell names: METACODES_PROVIDER=house-relay.");
    try expectContains(out.stderr, "> 1 named at start: METACODES_PROVIDER=house-relay in the shell");
    try expectContains(out.stderr, "  4 stored default: not consulted, level 1 names a provider");

    // A key only in the shell chooses nothing, and is named, not printed.
    out = try runCli(&case, cli, &.{"DEEPSEEK_API_KEY=sk-shell-only-deepseek"}, &.{ "login", "status" });
    try expectContains(out.stderr, "Keys in the shell choose no provider: DEEPSEEK_API_KEY (DeepSeek).");
    try expectAbsent(out.stderr, "sk-shell-only-deepseek");
}

test "login status reads METACODES_AUTH_PRECEDENCE as the start does: under oauth-first an empty METASK_API_KEY leaves the session in charge (#537)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    // The gateway: its `/v1/models` (read at the start with the session's
    // token), then the turn.
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway), SESSION_TOKEN);
    try case.write("state/auth.json", "{\"selected_model\":\"glm-5\",\"reasoning_effort\":\"low\"}");
    // `METASK_API_KEY=` is set but empty: under the default api_key_first it
    // asks for the historical path; under oauth-first it does not.
    const oauth_first = [_][]const u8{ "METACODES_AUTH_PRECEDENCE=oauth-first", "METASK_API_KEY=" };

    const status = try runCli(&case, cli, &oauth_first, &.{ "login", "status" });
    errdefer std.debug.print("status exit {d}; stderr:\n{s}\n", .{ status.exit_code, status.stderr });
    try expectContains(status.stderr, "This start uses Metask, signed in · glm-5 · reasoning low.");
    try expectContains(status.stderr, "> 5 Metask sign-in: the session (");
    try expectContains(status.stderr, "METACODES_AUTH_PRECEDENCE=oauth-first");
    try expectAbsent(status.stderr, SESSION_TOKEN);

    // And a plain start does sign in with it.
    const out = try runCli(&case, cli, &oauth_first, &.{ "-p", "hi" });
    errdefer std.debug.print("start exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization").?);

    // Under the default, the same empty variable sets the session aside, and
    // both say there is nothing to start with.
    const default_status = try runCli(&case, cli, &.{"METASK_API_KEY="}, &.{ "login", "status" });
    try expectContains(default_status.stderr, "Level 7 of 7 decided");
    const sent = gateway.requestCount();
    const default_start = try runCli(&case, cli, &.{"METASK_API_KEY="}, &.{ "-p", "hi" });
    try testing.expect(default_start.exit_code != 0);
    try testing.expectEqual(sent, gateway.requestCount());
}

test "login status reports an invalid provider configuration once without a selected provider" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    try case.write("state/config.json", "{");
    const out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "part of <state root>/config.json did not apply"));
}

test "login status reports the selected provider's stored key and shell precedence without printing either key" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    try core.provider_api_key_store.saveWithMeta(testing.allocator, case.state, core.provider_ids.Slug.lit("openrouter"), .api_key, SAVED_KEY, null, .{
        .obtained = .pasted,
        .described = true,
        .limit_usd = 5,
    }, 86400);
    try case.write("state/.env", "OPENROUTER_API_KEY=" ++ RELAY_KEY ++ "\n");
    const local = try runCli(&case, cli, &.{"METACODES_PROVIDER=openrouter"}, &.{ "login", "--status" });
    try testing.expectEqual(@as(i32, 0), local.exit_code);
    try expectContains(local.stderr, "OPENROUTER_API_KEY in ");
    try expectContains(local.stderr, ".env is used before it");
    try expectAbsent(local.stderr, SAVED_KEY);
    try expectAbsent(local.stderr, RELAY_KEY);

    const env: []const []const u8 = &.{ "METACODES_PROVIDER=openrouter", "OPENROUTER_API_KEY=" ++ RELAY_KEY };
    const out = try runCli(&case, cli, env, &.{ "login", "status" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "openrouter.json, pasted on 1970-01-02 · spending limit $5.00 · never expires");
    try expectContains(out.stderr, "OPENROUTER_API_KEY in the shell is used before it");
    try expectAbsent(out.stderr, SAVED_KEY);
    try expectAbsent(out.stderr, RELAY_KEY);

    try case.write("state/keys/openrouter.json", "{");
    const unreadable = try runCli(&case, cli, env, &.{ "login", "status" });
    try expectContains(unreadable.stderr, "its stored key cannot be read (InvalidKeyFile)");
    try expectAbsent(unreadable.stderr, RELAY_KEY);
}

test "login status does not call the /model default's own shell key one that chooses no provider" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    // DeepSeek is the stored default and its key is in the shell. That key is
    // the default's own credential, so only OpenAI's key chooses no provider.
    try storeDefault(&case, "deepseek", "deepseek-v4-pro");
    const out = try runCli(&case, cli, &.{ "DEEPSEEK_API_KEY=sk-shell-deepseek", "OPENAI_API_KEY=sk-shell-openai" }, &.{ "login", "status" });
    try expectContains(out.stderr, "This start uses the default stored with /model: DeepSeek · deepseek-v4-pro.");
    try expectContains(out.stderr, "Keys in the shell choose no provider: OPENAI_API_KEY (OpenAI).");
    try expectAbsent(out.stderr, "DEEPSEEK_API_KEY (DeepSeek)");
    for ([_][]const u8{ "sk-shell-deepseek", "sk-shell-openai" }) |secret| try expectAbsent(out.stderr, secret);
}

test "a plain start with only the Metask session signs in with it, at the gateway it names, ahead of .env (#499, #527)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    // The gateway: its `/v1/models` (read at the start with the session's
    // token), then the turn.
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    // `.env` configures another provider: level 4, below the sign-in.
    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\nMETACODES_PROVIDER=house-relay\n");
    try case.storeSession(try originOf(a, gateway), SESSION_TOKEN);
    // The model `/login` chose, as it records it.
    try case.write("state/auth.json", "{\"selected_model\":\"glm-5\",\"reasoning_effort\":\"low\"}");

    const out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization").?);
    try testing.expectEqualStrings("\"glm-5\"", turn.jsonField("model").?);
    try expectAbsent(out.stderr, SESSION_TOKEN);
}

test "a saved Metask selection falls back to its API key endpoint after refresh rejection" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var issuer = try harness.MockServer.startRepeatingStatus("{\"error\":\"invalid_grant\"}", "HTTP/1.1 400 Bad Request", "");
    defer issuer.stop();
    const model = "claude-sonnet-4-6";
    const models = "{\"data\":[{\"id\":\"" ++ model ++ "\"}]}";
    var oauth_gateway = try harness.MockServer.startCassette(&.{ models, ANTHROPIC_SSE, models, ANTHROPIC_SSE }, 0);
    defer oauth_gateway.stop();
    var key_gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, OPENAI_SSE }, 0);
    defer key_gateway.stop();
    var session = try core.provider_oauth.Session.initHome(testing.allocator, case.state, core.provider_ids.Slug.lit("metask"));
    defer session.deinit();
    try session.importOutcome(.{
        .access_token = SESSION_TOKEN,
        .refresh_token = "mrt-expired",
        .expires_in_seconds = 60,
        .gateway_url = try originOf(a, oauth_gateway),
    }, 0);
    try case.writeSignedIn();
    try storeDefault(&case, "metask", model);
    var store = try core.provider_config_store.Store.initHome(a, case.state);
    defer store.deinit();
    var doc = try store.load();
    defer doc.deinit();
    _ = try core.provider_config_store.setPreset(&store, "work", doc.global_selection.?, null, null);
    const env = [_][]const u8{
        try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{try originOf(a, issuer)}),
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try key_gateway.urlOwned(a)}),
    };
    const starts = [_]struct { args: []const []const u8, request: []const u8 }{
        .{ .args = &.{ "-p", "hi" }, .request = "POST /v1/messages " },
        .{ .args = &.{ "--preset", "work", "--openai-protocol", "chat", "-p", "hi" }, .request = "POST /v1/chat/completions " },
    };
    for (starts, 0..) |start, index| {
        const out = try runCli(&case, cli, &env, start.args);
        try testing.expectEqual(@as(i32, 0), out.exit_code);
        try testing.expectEqual(index + 1, issuer.requestCount());
        try testing.expect(std.mem.startsWith(u8, requestLine(issuer.requestAt(index).?), "POST /api/oauth/token "));
        try testing.expectEqual(@as(usize, 0), oauth_gateway.requestCount());
        try testing.expectEqual(index + 1, key_gateway.requestCount());
        const turn = key_gateway.requestAt(index).?;
        try testing.expect(std.mem.startsWith(u8, requestLine(turn), start.request));
        try testing.expectEqualStrings("Bearer " ++ METASK_KEY, headerValue(turn, "authorization").?);
        try testing.expectEqualStrings("\"" ++ model ++ "\"", turn.jsonField("model").?);
    }
    try case.storeSession(try originOf(a, oauth_gateway), NEW_SESSION_TOKEN);
    const live_starts = [_][]const []const u8{ &.{ "-p", "hi" }, &.{ "--preset", "work", "-p", "hi" } };
    for (live_starts, 0..) |args, index| {
        const out = try runCli(&case, cli, env[0..1], args);
        try testing.expectEqual(@as(i32, 0), out.exit_code);
        const catalog = oauth_gateway.requestAt(index * 2) orelse return error.NoRequestCaptured;
        const turn = oauth_gateway.requestAt(index * 2 + 1) orelse return error.NoRequestCaptured;
        try testing.expect(std.mem.startsWith(u8, requestLine(catalog), "GET /v1/models "));
        try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
        try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(catalog, "authorization").?);
        try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(turn, "authorization").?);
    }
    try testing.expectEqual(@as(usize, 2), issuer.requestCount());
    try testing.expectEqual(@as(usize, 2), key_gateway.requestCount());
    try expectNeverSent(oauth_gateway, METASK_KEY);
    try expectNeverSent(issuer, METASK_KEY);
    try expectNeverSent(key_gateway, SESSION_TOKEN);
}

test "a stored default without a credential is passed over with one warning, and used once it has one (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try storeDefault(&case, "house-relay", "relay-model");
    try case.writeSignedIn();
    const base_url = try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}/v1/messages", .{try originOf(a, gateway)});

    // No relay key anywhere: the default is passed over for the Metask
    // sign-in (level 3), and the run says so once.
    const skipped = try runCli(&case, cli, &.{base_url}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ skipped.exit_code, skipped.stderr });
    try testing.expectEqual(@as(i32, 0), skipped.exit_code);
    try expectContains(skipped.stderr, "warning: The default model, House relay · relay-model, has no key or sign-in; this session uses glm-5 · Metask.");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, skipped.stderr, "The default model"));
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    try testing.expectEqualStrings("Bearer " ++ METASK_KEY, headerValue(gateway.lastRequest().?, "authorization").?);

    // With its key, the default is what the start uses, without a word.
    const used = try runCli(&case, cli, &.{ base_url, RELAY_ENV ++ "=" ++ RELAY_KEY }, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ used.exit_code, used.stderr });
    try testing.expectEqual(@as(i32, 0), used.exit_code);
    try expectAbsent(used.stderr, "The default model");
    try testing.expectEqualStrings("Bearer " ++ RELAY_KEY, headerValue(relay.lastRequest().?, "authorization").?);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
}

fn gatewayOffer(a: std.mem.Allocator, origin: []const u8, model: []const u8) !core.provider_ids.OfferId {
    return core.provider_ids.OfferId.derive(.{
        .provider_id = core.provider_ids.Slug.lit("metask"),
        .channel_id = core.provider_ids.Slug.lit("default"),
        .protocol = "anthropic_messages",
        .endpoint_url = try std.fmt.allocPrint(a, "{s}/v1/messages", .{origin}),
        .request_model_id = model,
    });
}

fn pinGatewayModel(case: *Case, origin: []const u8, model: []const u8) ![]const u8 {
    const a = case.arena();
    const pinned = try gatewayOffer(a, origin, model);
    var store = try core.provider_config_store.Store.initHome(a, case.state);
    defer store.deinit();
    _ = try core.provider_config_store.setGlobalSelection(&store, core.provider_selection.RuntimeSelection.pinned(pinned, 1, .global), null, null);
    return std.fmt.allocPrint(a, "offer {s}", .{&pinned.render()});
}

fn storedSelection(case: *Case) !bool {
    var store = try core.provider_config_store.Store.initHome(case.arena(), case.state);
    defer store.deinit();
    var document = try store.load();
    defer document.deinit();
    return document.global_selection != null;
}

fn storeStaleSession(case: *Case, origin: []const u8, access: []const u8) !void {
    try case.write("state/oauth/metask.json", try std.fmt.allocPrint(case.arena(),
        \\{{"schema_version":1,"access_token":"{s}","refresh_token":"mrt-{s}","token_type":"bearer","expires_at":{d},"scope":"read model:invoke","gateway_url":"{s}","models_url":"{s}/v1/models"}}
    , .{ access, access, core.util_time.nowUnix() - 600, origin, origin }));
    const path = try std.fs.path.joinZ(case.arena(), &.{ case.state, "oauth", "metask.json" });
    _ = @import("platform").fs.chmod(path.ptr, 0o600);
}

test "a stored default on a model only the Metask gateway lists is found in the list the start fetches with the session, and runs there" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const pin = try pinGatewayModel(&case, origin, "glm-5-air");
    try case.storeSession(origin, SESSION_TOKEN);

    var out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "This start looks for the default stored with /model ({s}) in Metask's model list; if it is not there, the TUI passes it over and says why in red, and -p and the rest stop.\n", .{pin}));
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "> 4 stored default: {s}, which no model list on this machine has: a start looks for it in Metask's model list; the TUI passes it over if it is not there, -p and the rest stop\n", .{pin}));
    try expectAbsent(out.stderr, "stored default: set");
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());

    out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());
    for (0..2) |index| {
        const listing = gateway.requestAt(index).?;
        try testing.expect(std.mem.startsWith(u8, requestLine(listing), "GET /v1/models"));
        try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(listing, "authorization").?);
    }
    const turn = gateway.requestAt(2).?;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization").?);
    try testing.expectEqualStrings("\"glm-5-air\"", turn.jsonField("model").?);
    try expectContains(try case.tmp.dir.readFileAlloc(testing.io, "state/config.json", a, .limited(1 << 20)), "global_selection");

    out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "This start uses the default stored with /model: Metask · glm-5-air, from the copy of Metask's model list kept on this machine; a start checks the current list first.\n");
    try expectContains(out.stderr, "> 4 stored default: Metask · glm-5-air, in the copy of Metask's model list kept on this machine; a start checks the current list first\n");
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());
}

test "a stored default on a gateway model runs on the copy of Metask's list kept on this machine when the current list cannot be fetched" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    const ok = "HTTP/1.1 200 OK";
    const unavailable = "HTTP/1.1 503 Service Unavailable";
    const busy = "{\"error\":\"unavailable\"}";
    var gateway = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, GATEWAY_MODELS, ANTHROPIC_SSE, busy, busy, ANTHROPIC_SSE },
        &.{ ok, ok, ok, unavailable, unavailable, ok },
    );
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    _ = try pinGatewayModel(&case, origin, "glm-5-air");
    try case.storeSession(origin, SESSION_TOKEN);

    var out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());

    out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectAbsent(out.stderr, "cannot be used");
    try testing.expectEqual(@as(usize, 6), gateway.requestCount());
    for (3..5) |index| try testing.expect(std.mem.startsWith(u8, requestLine(gateway.requestAt(index).?), "GET /v1/models"));
    const turn = gateway.requestAt(5).?;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization").?);
    try testing.expectEqualStrings("\"glm-5-air\"", turn.jsonField("model").?);
}

test "a stored default Metask's list does not have, or that no list on this machine has, stops -p and says what to do" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{GATEWAY_MODELS}, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const pin = try pinGatewayModel(&case, origin, "glm-6-gone");
    const config_path = try std.fs.path.join(a, &.{ case.state, "config.json" });
    const stored = try case.tmp.dir.readFileAlloc(testing.io, "state/config.json", a, .limited(1 << 20));
    try case.storeSession(origin, SESSION_TOKEN);

    var out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 2), out.exit_code);
    try testing.expectEqualStrings("", out.stdout);
    try testing.expectEqualStrings(stored, try case.tmp.dir.readFileAlloc(testing.io, "state/config.json", a, .limited(1 << 20)));
    const ways_out = try std.fmt.allocPrint(a, "`, or remove \"global_selection\" from {s}\n", .{config_path});
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "error: the default model stored with /model ({s}) cannot be used: Metask's model list does not have it.\nPass --provider <id> --model <id> to choose another route (`", .{pin}));
    try expectContains(out.stderr, " --provider metask --model <id>` starts on your Metask sign-in without it), choose another default with /model in `");
    try expectContains(out.stderr, ways_out);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    try testing.expect(std.mem.startsWith(u8, requestLine(gateway.requestAt(0).?), "GET /v1/models"));

    try case.storeSession("http://127.0.0.1:9", NEW_SESSION_TOKEN);
    out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), out.exit_code);
    try testing.expectEqualStrings("", out.stdout);
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "error: the default model stored with /model ({s}) cannot be used: Metask's model list could not be fetched (no connection), and none is kept on this machine.\nPass --provider <id> --model <id> to choose another route (`", .{pin}));
    try expectContains(out.stderr, ways_out);
    try testing.expectEqualStrings(stored, try case.tmp.dir.readFileAlloc(testing.io, "state/config.json", a, .limited(1 << 20)));

    try case.tmp.dir.deleteFile(testing.io, "state/oauth/metask.json");
    out = try runCli(&case, cli, &.{}, &.{ "login", "status" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "The default stored with /model ({s}) is in no model list on this machine: the TUI passes it over and says why in red; -p and the rest stop.\n", .{pin}));
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "  4 stored default: {s}: no model list on this machine has it; the TUI passes it over and says why in red, -p and the rest stop\n", .{pin}));
    out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), out.exit_code);
    try testing.expectEqualStrings("", out.stdout);
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "error: the default model stored with /model ({s}) cannot be used: no model list on this machine has it.\nPass --provider <id> --model <id> to choose another route, choose another default with /model in `", .{pin}));
    try expectContains(out.stderr, ways_out);
    try expectAbsent(out.stderr, "which the current catalog does not offer");
    try testing.expectEqualStrings(stored, try case.tmp.dir.readFileAlloc(testing.io, "state/config.json", a, .limited(1 << 20)));
}

test "a gateway that refuses the session for its list gets the session renewed once, as a request would, and the start goes on" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startHttpCassette(
        &.{ "{\"error\":\"unauthorized\"}", GATEWAY_MODELS, GATEWAY_MODELS, ANTHROPIC_SSE },
        &.{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" },
    );
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    _ = try pinGatewayModel(&case, origin, "glm-5-air");
    try case.storeSession(origin, SESSION_TOKEN);
    var issuer = try harness.MockServer.startRepeatingStatus(try case.tokenJson(origin, NEW_SESSION_TOKEN), "HTTP/1.1 200 OK", "");
    defer issuer.stop();
    const site = try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{try originOf(a, issuer)});

    const out = try runCli(&case, cli, &.{site}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 1), issuer.requestCount());
    try testing.expect(std.mem.startsWith(u8, requestLine(issuer.requestAt(0).?), "POST /api/oauth/token "));
    try testing.expectEqual(@as(usize, 4), gateway.requestCount());
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(gateway.requestAt(0).?, "authorization").?);
    for (1..4) |index| try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(gateway.requestAt(index).?, "authorization").?);
    try testing.expect(std.mem.startsWith(u8, requestLine(gateway.requestAt(3).?), "POST /v1/messages "));
    try testing.expectEqualStrings("\"glm-5-air\"", gateway.requestAt(3).?.jsonField("model").?);
}

test "a refused list whose sign-in cannot be renewed stops and says to sign in again" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startHttpCassette(&.{"{\"error\":\"unauthorized\"}"}, &.{"HTTP/1.1 401 Unauthorized"});
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const pin = try pinGatewayModel(&case, origin, "glm-5-air");
    const config_path = try std.fs.path.join(a, &.{ case.state, "config.json" });
    try case.storeSession(origin, SESSION_TOKEN);
    var issuer = try harness.MockServer.startRepeatingStatus("{\"error\":\"invalid_grant\"}", "HTTP/1.1 400 Bad Request", "");
    defer issuer.stop();
    const site = try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{try originOf(a, issuer)});

    const out = try runCli(&case, cli, &.{site}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 2), out.exit_code);
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "error: the default model stored with /model ({s}) cannot be used: Metask's model list could not be fetched (the Metask sign-in has expired), and none is kept on this machine.\nSign in again with `", .{pin}));
    try expectContains(out.stderr, try std.fmt.allocPrint(a, " login`, pass --provider <id> --model <id> to choose another route, or remove \"global_selection\" from {s}\n", .{config_path}));
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    try testing.expectEqual(@as(usize, 1), issuer.requestCount());
}

test "a start asked for the Metask key path does not fetch Metask's list with the session for a stored default" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{GATEWAY_MODELS}, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const pin = try pinGatewayModel(&case, origin, "glm-5-air");
    try case.storeSession(origin, SESSION_TOKEN);
    const stops = try std.fmt.allocPrint(a, "error: the default model stored with /model ({s}) cannot be used: no model list on this machine has it.\nPass --provider <id> --model <id> to choose another route, choose another default with /model in `", .{pin});

    const starts = [_]struct { env: []const []const u8, args: []const []const u8 }{
        .{ .env = &.{"METASK_API_KEY=" ++ METASK_KEY}, .args = &.{ "-p", "hi" } },
        .{ .env = &.{}, .args = &.{ "--api-key", METASK_KEY, "-p", "hi" } },
    };
    for (starts) |start| {
        const out = try runCli(&case, cli, start.env, start.args);
        errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
        try testing.expectEqual(@as(i32, 2), out.exit_code);
        try expectContains(out.stderr, stops);
    }
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
}

test "a preset that pins a gateway model runs on it, and one Metask's list does not have stops -p and says what to do" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, GATEWAY_MODELS, ANTHROPIC_SSE, GATEWAY_MODELS }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const air = try gatewayOffer(a, origin, "glm-5-air");
    const gone = try gatewayOffer(a, origin, "glm-6-gone");
    try case.write("state/config.json", try std.fmt.allocPrint(a,
        \\{{"presets": {{"work": {{"target": {{"kind": "pinned_offer", "offer_id": "{s}", "offer_revision": 1}}}},
        \\ "gone": {{"target": {{"kind": "pinned_offer", "offer_id": "{s}", "offer_revision": 1}}}}}}}}
    , .{ &air.render(), &gone.render() }));
    const config_path = try std.fs.path.join(a, &.{ case.state, "config.json" });
    try case.storeSession(origin, SESSION_TOKEN);

    var out = try runCli(&case, cli, &.{"METACODES_PRESET=work"}, &.{ "login", "status" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "This start uses the preset work (METACODES_PRESET in the shell), whose route is not among the built-in models: a start looks for it in the model lists it can fetch; the TUI opens without a model if it is not there, -p and the rest stop.\n");
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());

    out = try runCli(&case, cli, &.{}, &.{ "--preset", "work", "-p", "hi" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());
    const turn = gateway.requestAt(2).?;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization").?);
    try testing.expectEqualStrings("\"glm-5-air\"", turn.jsonField("model").?);

    out = try runCli(&case, cli, &.{}, &.{ "--preset", "gone", "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), out.exit_code);
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "error: the preset gone in {s} names offer {s}, which cannot be used: Metask's model list does not have it.\nEdit or remove the preset there, or pass --provider <id> --model <id>\n", .{ config_path, &gone.render() }));
    try testing.expectEqual(@as(usize, 4), gateway.requestCount());
}

test "a gateway default Metask's list has starts at once with an OpenRouter key and no OpenRouter list kept, downloading nothing" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var openrouter = try harness.MockServer.startCassetteSilentFrom(&.{""}, 0);
    defer openrouter.stop();
    const origin = try originOf(a, gateway);
    _ = try pinGatewayModel(&case, origin, "glm-5-air");
    try case.storeSession(origin, SESSION_TOKEN);
    const env = [_][]const u8{ "OPENROUTER_API_KEY=sk-or-never-sent", try std.fmt.allocPrint(a, "METACODES_OPENROUTER_URL={s}", .{try originOf(a, openrouter)}) };

    const out = try runCliWith(&case, cli, .allowed, &env, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectAbsent(out.stderr, "Downloading OpenRouter's model list");
    try testing.expectEqual(@as(usize, 0), openrouter.requestCount());
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());
    try testing.expectEqualStrings("\"glm-5-air\"", gateway.requestAt(2).?.jsonField("model").?);
}

test "metacodes logout forgets a default on a gateway model by the list kept on this machine, and the next start falls back" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    const origin = try originOf(a, gateway);
    _ = try pinGatewayModel(&case, origin, "glm-5-air");
    try case.storeSession(origin, SESSION_TOKEN);
    var out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());

    out = try runCli(&case, cli, &.{}, &.{"logout"});
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "Logged out of Metask.\n");
    try expectAbsent(out.stderr, "Forgot");
    try testing.expect(!try storedSelection(&case));
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());

    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\n");
    out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqualStrings("Bearer " ++ RELAY_KEY, headerValue(relay.lastRequest() orelse return error.NoRequestCaptured, "authorization").?);
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());
}

test "metacodes logout with no list kept fetches Metask's list before it revokes the sign-in, to forget a default on a gateway model" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var site = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, "" }, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    _ = try pinGatewayModel(&case, origin, "glm-5-air");
    try case.storeSession(origin, SESSION_TOKEN);

    const out = try runCli(&case, cli, &.{try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{origin})}, &.{"logout"});
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqualStrings("Logged out of Metask.\n", out.stderr);
    try testing.expect(!try storedSelection(&case));
    try testing.expectEqual(@as(usize, 2), site.requestCount());
    const listing = site.requestAt(0).?;
    try testing.expect(std.mem.startsWith(u8, requestLine(listing), "GET /v1/models"));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(listing, "authorization").?);
    try testing.expect(std.mem.startsWith(u8, requestLine(site.requestAt(1).?), "POST /api/oauth/revoke "));
}

test "-p on a Metask sign-in that cannot be renewed, for want of a connection or an answer, stops and says what to do" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{GATEWAY_MODELS}, 0);
    defer gateway.stop();
    try storeStaleSession(&case, try originOf(a, gateway), SESSION_TOKEN);
    try case.write("state/auth.json", "{\"selected_model\":\"glm-5\"}");
    const stops = "error: the Metask sign-in could not be renewed: Metask cannot be reached or did not answer. Check the connection and start again, or pass --provider <id> --model <id> to use another provider.\n";

    var out = try runCli(&case, cli, &.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 2), out.exit_code);
    try expectContains(out.stderr, stops);
    try expectAbsent(out.stderr, "RefreshFailed");

    var issuer = try harness.MockServer.startRepeatingStatus("{\"error\":\"server_error\"}", "HTTP/1.1 503 Service Unavailable", "");
    defer issuer.stop();
    out = try runCli(&case, cli, &.{try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{try originOf(a, issuer)})}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), out.exit_code);
    try expectContains(out.stderr, stops);
    try testing.expect(issuer.requestCount() >= 1);
    try testing.expect(std.mem.startsWith(u8, requestLine(issuer.requestAt(0).?), "POST /api/oauth/token "));
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
}

test "--provider naming a provider without a key stops -p with its help, sending nothing (#485)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    // A Metask sign-in is there; it is not used in the named provider's place.
    try case.writeSignedIn();
    const run = try runCli(&case, cli, &.{}, &.{ "--provider", "house-relay", "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    try testing.expect(run.exit_code != 0);
    try expectContains(run.stderr, "Authentication required for provider 'house-relay'.");
    try expectContains(run.stderr, "export " ++ RELAY_ENV ++ "=...");
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
}

const REVOKED_401 = "{\"error\":{\"type\":\"invalid_api_key\",\"code\":\"invalid_api_key\",\"message\":\"authorization revoked, sign in again\"}}";
const TOKEN_EXPIRED_401 = "{\"error\":{\"type\":\"token_expired\",\"code\":\"token_expired\",\"message\":\"access token expired\"}}";

test "a /login in another process revokes the sign-in this session runs on; its next request follows the stored sign-in and is sent again once (#560)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var site = try harness.MockServer.startHttpCassette(
        &.{ ANTHROPIC_SSE, "", REVOKED_401, ANTHROPIC_SSE },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" },
    );
    defer site.stop();
    const origin = try originOf(a, site);
    try case.guard("METASK_SITE_URL", (try a.dupeZ(u8, origin)).ptr);
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const choice: App.MetaskSession = .{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS };

    const running = try unboundApp(&case, io_runtime.io());
    defer running.deinit();
    try case.storeSession(origin, SESSION_TOKEN);
    try running.bindMetaskSession(choice);
    try sendOneTurn(running);

    const other = try unboundApp(&case, io_runtime.io());
    defer other.deinit();
    const applied = other.applyMetaskSession(choice, try case.tokenJson(origin, NEW_SESSION_TOKEN), null);
    try testing.expectEqual(ReplacedOutcome.revoked, applied.replaced);
    try expectRevocationOf(site, 1, SESSION_TOKEN);

    try sendOneTurn(running);
    try testing.expectEqual(@as(usize, 4), site.requestCount());
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(site.requestAt(2).?, "authorization").?);
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(site.requestAt(3).?, "authorization").?);
    try testing.expectEqual(@as(usize, 0), countRequests(site, "POST /api/oauth/token "));
    try testing.expectEqual(@as(u32, 1), running.api_client.last_retry_attempt);
    try testing.expectEqualStrings("mrt-" ++ NEW_SESSION_TOKEN, try storedRefreshToken(&case));
}

test "two processes on one Metask sign-in refresh one after the other: its refresh token is presented once, and the second adopts what the first stored" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.enter();
    const a = case.arena();
    var bodies = [_][]const u8{ TOKEN_EXPIRED_401, "", ANTHROPIC_SSE, TOKEN_EXPIRED_401, ANTHROPIC_SSE };
    var site = try harness.MockServer.startHttpCassette(
        &bodies,
        &.{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" },
    );
    defer site.stop();
    const origin = try originOf(a, site);
    bodies[1] = try case.tokenJson(origin, NEW_SESSION_TOKEN);
    try case.guard("METASK_SITE_URL", (try a.dupeZ(u8, origin)).ptr);
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const choice: App.MetaskSession = .{ .gateway = origin, .model = "glm-5", .models_json = GATEWAY_MODELS };

    try case.storeSession(origin, SESSION_TOKEN);
    const first = try unboundApp(&case, io_runtime.io());
    defer first.deinit();
    try first.bindMetaskSession(choice);
    const second = try unboundApp(&case, io_runtime.io());
    defer second.deinit();
    try second.bindMetaskSession(choice);

    try sendOneTurn(first);
    try sendOneTurn(second);
    try testing.expectEqual(@as(usize, 5), site.requestCount());
    try testing.expectEqual(@as(usize, 1), countRequests(site, "POST /api/oauth/token "));
    try testing.expect(std.mem.indexOf(u8, site.requestAt(1).?.body(), "mrt-" ++ SESSION_TOKEN) != null);
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(site.requestAt(2).?, "authorization").?);
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(site.requestAt(3).?, "authorization").?);
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(site.requestAt(4).?, "authorization").?);
}

fn runnerPath(case: *Case) !?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    const raw_runner = std.c.getenv("METACODES_TEST_RUNNER_BIN") orelse return null;
    return try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_runner), case.arena());
}

const NO_MODEL_STOPS = "error: This headless run has no chosen model for the Metask sign-in: start with --model <id>, or open metacodes once in a terminal to choose a default model.\n";

test "-p and metacodes-runner on a Metask sign-in with no model chosen stop before any request and say how to choose one" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    const runner = (try runnerPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{GATEWAY_MODELS}, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway), SESSION_TOKEN);

    for ([_][]const u8{ cli, runner }) |bin| {
        const out = try runCli(&case, bin, &.{}, &.{ "-p", "hi" });
        errdefer std.debug.print("{s}: exit {d}; stderr:\n{s}\n", .{ bin, out.exit_code, out.stderr });
        try testing.expectEqual(@as(i32, 2), out.exit_code);
        try expectContains(out.stderr, NO_MODEL_STOPS);
        try expectAbsent(out.stderr, SESSION_TOKEN);
    }
    const merged = try runCli(&case, cli, &.{}, &.{ "runner", "-p", "hi" });
    errdefer std.debug.print("metacodes runner: exit {d}; stderr:\n{s}\n", .{ merged.exit_code, merged.stderr });
    try testing.expectEqual(@as(i32, 2), merged.exit_code);
    try expectContains(merged.stderr, NO_MODEL_STOPS);
    try expectAbsent(merged.stderr, SESSION_TOKEN);
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
}

test "-p with --model on a Metask sign-in with no model chosen runs on that model" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway), SESSION_TOKEN);

    const out = try runCli(&case, cli, &.{}, &.{ "-p", "hi", "--model", "glm-5" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectAbsent(out.stderr, "No model was chosen");
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("\"glm-5\"", turn.jsonField("model").?);
}

test "metacodes login --provider metask --no-browser stores the sign-in and names the model step, with no model prompt" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var replies = [_][]const u8{ DEVICE_GRANT, "", GATEWAY_MODELS, "" };
    var site = try harness.MockServer.startHttpCassette(&replies, &.{ "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" });
    defer site.stop();
    const origin = try originOf(a, site);
    replies[1] = try case.tokenJson(origin, NEW_SESSION_TOKEN);
    const site_env = try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{origin});

    const out = try runCli(&case, cli, &.{site_env}, &.{ "login", "--provider", "metask", "--no-browser" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try expectContains(out.stderr, "Stored Metask OAuth session. No secret was printed.\n");
    try expectContains(out.stderr, "open metacodes once in a terminal to choose a default model.\n");
    try expectAbsent(out.stderr, "Select model");
    try expectAbsent(out.stderr, "choose one with /model");
    try testing.expect(std.mem.indexOf(u8, try storedAuthJson(&case), "selected_model") == null);
}

fn storedAuthJson(case: *Case) ![]const u8 {
    return case.tmp.dir.readFileAlloc(testing.io, "state/auth.json", case.arena(), .limited(1 << 20)) catch "";
}

test "legacy kernel env vars do not block version or offline -p and doctor warns without failing strict" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway), SESSION_TOKEN);
    try case.write("state/auth.json", "{\"selected_model\":\"glm-5\",\"reasoning_effort\":\"low\"}");
    const legacy_env = [_][]const u8{
        "METACODES_FORMAL_KERNEL_PATH=/tmp/old-formal",
        "METACODES_PROJECT_KERNEL_PATH=/tmp/old-project",
    };

    const ver = try runCli(&case, cli, &legacy_env, &.{"--version"});
    errdefer std.debug.print("version exit {d}; stderr:\n{s}\n", .{ ver.exit_code, ver.stderr });
    try testing.expectEqual(@as(i32, 0), ver.exit_code);

    const turn = try runCli(&case, cli, &legacy_env, &.{ "-p", "hi" });
    errdefer std.debug.print("headless exit {d}; stderr:\n{s}\n", .{ turn.exit_code, turn.stderr });
    try testing.expectEqual(@as(i32, 0), turn.exit_code);
    try testing.expect(gateway.requestCount() >= 1);

    const pinned_rg = if (std.c.getenv("METACODES_TEST_PINNED_RG")) |v| std.mem.span(v) else null;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    for ([_][]const u8{
        "/usr/bin/env",
        try std.fmt.allocPrint(a, "HOME={s}", .{case.home}),
        "PATH=/usr/bin:/bin",
        "METACODES_KG_AUTOSTART=0",
        "METACODES_JEV_URL=off",
        "METACODES_NO_PROBE=1",
        legacy_env[0],
        legacy_env[1],
    }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    if (pinned_rg) |rg_path| {
        try argv.append(a, (try std.fmt.allocPrintSentinel(a, "RG_BIN={s}", .{rg_path}, 0)).ptr);
    }
    for ([_][]const u8{
        cli,
        "--state-dir",
        case.state,
        "doctor",
        "--json",
        "--strict",
    }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv.append(a, null);
    const doctor_out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, case.work);
    errdefer std.debug.print("doctor exit {d}; stdout:\n{s}\nstderr:\n{s}\n", .{ doctor_out.exit_code, doctor_out.stdout, doctor_out.stderr });
    try testing.expectEqual(@as(i32, 0), doctor_out.exit_code);
    try expectContains(doctor_out.stdout, "\"warning\":\"ignored legacy env METACODES_FORMAL_KERNEL_PATH; use METACODES_LEAN_KERNEL_*\"");
}

test "standalone doctor --strict fails when pinned kernel is missing, corrupt, or mismatched" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    const pinned_rg = if (std.c.getenv("METACODES_TEST_PINNED_RG")) |v| std.mem.span(v) else null;

    const corrupt_bytes = "not-a-real-lean-kernel";
    try case.write("work/corrupt-kernel", corrupt_bytes);
    const corrupt_path = try std.fs.path.join(a, &.{ case.work, "corrupt-kernel" });
    var corrupt_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(corrupt_bytes, &corrupt_hash, .{});
    const corrupt_hex = std.fmt.bytesToHex(corrupt_hash, .lower);
    const wrong_hex = if (corrupt_hex[0] == '0') "1" ++ corrupt_hex[1..] else "0" ++ corrupt_hex[1..];
    const missing_path = try std.fs.path.join(a, &.{ case.work, "missing-kernel" });

    const cases = [_]struct { path: []const u8, sha: []const u8 }{
        .{ .path = missing_path, .sha = corrupt_hex[0..] },
        .{ .path = corrupt_path, .sha = corrupt_hex[0..] },
        .{ .path = corrupt_path, .sha = wrong_hex[0..] },
    };
    for (cases) |c| {
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        for ([_][]const u8{
            "/usr/bin/env",
            try std.fmt.allocPrint(a, "HOME={s}", .{case.home}),
            "PATH=/usr/bin:/bin",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            try std.fmt.allocPrint(a, "METACODES_LEAN_KERNEL_PATH={s}", .{c.path}),
            try std.fmt.allocPrint(a, "METACODES_LEAN_KERNEL_SHA256={s}", .{c.sha}),
        }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        if (pinned_rg) |rg_path| {
            try argv.append(a, (try std.fmt.allocPrintSentinel(a, "RG_BIN={s}", .{rg_path}, 0)).ptr);
        }
        for ([_][]const u8{
            cli,
            "--state-dir",
            case.state,
            "doctor",
            "--json",
            "--strict",
        }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, null);
        const doctor_out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, case.work);
        errdefer std.debug.print("doctor exit {d}; stdout:\n{s}\nstderr:\n{s}\n", .{ doctor_out.exit_code, doctor_out.stdout, doctor_out.stderr });
        try testing.expect(doctor_out.exit_code != 0);
        try expectContains(doctor_out.stdout, "\"name\":\"formal_kernel\"");
        try expectContains(doctor_out.stdout, "\"name\":\"project_kernel\"");
        try expectContains(doctor_out.stdout, "\"state\":\"env_override\"");
    }
}

test "standalone lean status, install without pin, and remove work offline and keep project-rules" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const shared_cli = (try cliPath(&case)) orelse return error.SkipZigTest;
    try case.enter();
    const a = case.arena();
    const exe_name = if (builtin.os.tag == .windows) "metacodes.exe" else "metacodes";
    const isolated_bin_dir = try std.fs.path.join(a, &.{ case.work, "isolated", "bin" });
    try std.Io.Dir.cwd().createDirPath(testing.io, isolated_bin_dir);
    const cli = try std.fs.path.join(a, &.{ isolated_bin_dir, exe_name });
    try std.Io.Dir.cwd().copyFile(shared_cli, std.Io.Dir.cwd(), cli, testing.io, .{});
    if (builtin.os.tag != .windows) {
        const cli_z = try a.dupeZ(u8, cli);
        _ = @import("metacodes-internal").platform.fs.chmod(cli_z.ptr, 0o755);
    }
    const rules_file = try std.fs.path.join(a, &.{ case.state, "project-rules", "active.json" });
    try case.tmp.dir.createDirPath(testing.io, "state/project-rules");
    try case.write("state/project-rules/active.json", "{\"keep\":true}");

    const runCmd = struct {
        fn call(allocator: std.mem.Allocator, c: *Case, bin: []const u8, sub: []const []const u8) !core.tools_common.SpawnOut {
            var argv: std.ArrayList(?[*:0]const u8) = .empty;
            for ([_][]const u8{
                "/usr/bin/env",
                try std.fmt.allocPrint(allocator, "HOME={s}", .{c.home}),
                "PATH=/usr/bin:/bin",
                "TTY_SKIP_MODEL=1",
                "METACODES_KG_AUTOSTART=0",
                "METACODES_JEV_URL=off",
                "METACODES_NO_PROBE=1",
                bin,
                "--state-dir",
                c.state,
            }) |arg| try argv.append(allocator, (try allocator.dupeZ(u8, arg)).ptr);
            for (sub) |arg| try argv.append(allocator, (try allocator.dupeZ(u8, arg)).ptr);
            try argv.append(allocator, null);
            return core.tools_common.spawnCaptureWithStderrTimed(argv.items, allocator, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, c.work);
        }
    }.call;

    const pinned_rg = if (std.c.getenv("METACODES_TEST_PINNED_RG")) |v| std.mem.span(v) else null;
    const pinned_kg = if (std.c.getenv("METACODES_TEST_TINYKG_BIN")) |v| std.mem.span(v) else null;
    const runDoctor = struct {
        fn call(allocator: std.mem.Allocator, c: *Case, bin: []const u8, rg: ?[]const u8, kg: ?[]const u8) !core.tools_common.SpawnOut {
            var argv: std.ArrayList(?[*:0]const u8) = .empty;
            for ([_][]const u8{
                "/usr/bin/env",
                try std.fmt.allocPrint(allocator, "HOME={s}", .{c.home}),
                "PATH=/usr/bin:/bin",
                "TTY_SKIP_MODEL=1",
                "METACODES_KG_AUTOSTART=0",
                "METACODES_JEV_URL=off",
                "METACODES_NO_PROBE=1",
            }) |arg| try argv.append(allocator, (try allocator.dupeZ(u8, arg)).ptr);
            if (rg) |rg_path| {
                try argv.append(allocator, (try std.fmt.allocPrintSentinel(allocator, "RG_BIN={s}", .{rg_path}, 0)).ptr);
            }
            if (kg) |kg_path| {
                try argv.append(allocator, (try std.fmt.allocPrintSentinel(allocator, "METACODES_KG_BIN={s}", .{kg_path}, 0)).ptr);
            }
            for ([_][]const u8{ bin, "--state-dir", c.state, "doctor", "--json", "--strict" }) |arg| {
                try argv.append(allocator, (try allocator.dupeZ(u8, arg)).ptr);
            }
            try argv.append(allocator, null);
            return core.tools_common.spawnCaptureWithStderrTimed(argv.items, allocator, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, c.work);
        }
    }.call;

    const absent_status = try runCmd(a, &case, cli, &.{ "lean", "status", "--json" });
    try testing.expectEqual(@as(i32, 0), absent_status.exit_code);
    try expectContains(absent_status.stdout, "\"state\":\"not_installed\"");
    try expectContains(absent_status.stdout, "\"auto_download\":true");

    const absent_doctor = try runDoctor(a, &case, cli, pinned_rg, pinned_kg);
    errdefer std.debug.print("absent doctor exit {d}; stdout:\n{s}\nstderr:\n{s}\n", .{ absent_doctor.exit_code, absent_doctor.stdout, absent_doctor.stderr });
    try testing.expectEqual(@as(i32, 0), absent_doctor.exit_code);
    try expectContains(absent_doctor.stdout, "\"state\":\"not_installed\"");

    try case.write("state/config.json", "{\"lean_kernel\":{\"auto_download\":false}}");

    const status_out = try runCmd(a, &case, cli, &.{ "lean", "status", "--json" });
    try testing.expectEqual(@as(i32, 0), status_out.exit_code);
    try expectContains(status_out.stdout, "\"state\":\"disabled_by_config\"");
    try expectContains(status_out.stdout, "\"auto_download\":false");

    const install_out = try runCmd(a, &case, cli, &.{ "lean", "install" });
    try testing.expectEqual(@as(i32, 1), install_out.exit_code);
    try expectContains(install_out.stderr, "pin");

    const remove_out = try runCmd(a, &case, cli, &.{ "lean", "remove" });
    try testing.expectEqual(@as(i32, 0), remove_out.exit_code);
    try expectContains(remove_out.stdout, "preserved: projects/<hash>/project-rules");

    const kept = try std.Io.Dir.cwd().readFileAlloc(testing.io, rules_file, a, .limited(256));
    try testing.expectEqualStrings("{\"keep\":true}", kept);

    const doctor_out = try runDoctor(a, &case, cli, pinned_rg, pinned_kg);
    errdefer std.debug.print("doctor exit {d}; stdout:\n{s}\nstderr:\n{s}\n", .{ doctor_out.exit_code, doctor_out.stdout, doctor_out.stderr });
    try testing.expectEqual(@as(i32, 0), doctor_out.exit_code);
    try expectContains(doctor_out.stdout, "\"state\":\"disabled_by_config\"");
}
