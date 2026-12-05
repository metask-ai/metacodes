const std = @import("std");
const harness = @import("harness");
const runner = @import("test_runner");
const core = @import("test_core");
const ppaths = @import("platform").paths;

const testing = std.testing;
const App = runner.app_module.App;

const METASK_KEY = "sk-metask-login-key";
const RELAY_KEY = "sk-relay-env-key";
const RELAY_ENV = "HOUSE_RELAY_TOKEN";
const PRESET_KEY = "sk-preset-env-key";
const PRESET_ENV = "PROV_B_TOKEN";
const SESSION_TOKEN = "at-metask-session-one";
const NEW_SESSION_TOKEN = "at-metask-session-two";
const SHELL_PLACEHOLDER = "sk-shell-placeholder";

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

const Case = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    state: []const u8,
    home: []const u8,
    guards: [cleared.len + 8]EnvGuard = undefined,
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
        for ([_][]const u8{ "state", "state/oauth", "home" }) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        self.state = try std.fs.path.join(a, &.{ root, "state" });
        self.home = try std.fs.path.join(a, &.{ root, "home" });
        for (cleared) |name| try self.guard(name, null);
        try self.guard("HOME", (try a.dupeZ(u8, self.home)).ptr);
        try self.guard("METACODES_HOME", (try a.dupeZ(u8, self.state)).ptr);
        try self.guard("METACODES_NO_PROBE", "1");
        try self.guard("METACODES_KG_AUTOSTART", "0");
        try self.guard("METACODES_JEV_URL", "off");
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

    fn writeSignedIn(self: *Case) !void {
        try self.write("state/auth.json", try std.fmt.allocPrint(self.arena(),
            \\{{"api_key":"{s}","oauth":{{"access_token":"at-login","refresh_token":"rt-login","token_type":"Bearer","expires_at":{d}}},"selected_model":"glm-5","reasoning_effort":"low"}}
        , .{ METASK_KEY, core.util_time.nowUnix() + 86_400 }));
        const path = try std.fs.path.joinZ(self.arena(), &.{ self.state, "auth.json" });
        _ = @import("platform").fs.chmod(path.ptr, 0o600);
    }

    fn tokenJson(self: *Case, origin: []const u8, access: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.arena(),
            \\{{"access_token":"{s}","refresh_token":"mrt-{s}","token_type":"bearer","expires_in":3600,"gateway_url":"{s}","models_url":"{s}/v1/models","scope":"read model:invoke"}}
        , .{ access, access, origin, origin });
    }

    fn sessionDirectories(self: *Case) !usize {
        const projects = try std.fs.path.join(self.arena(), &.{ self.state, "projects" });
        var dir = std.Io.Dir.openDirAbsolute(testing.io, projects, .{ .iterate = true }) catch return 0;
        defer dir.close(testing.io);
        var found: usize = 0;
        var it = dir.iterate();
        while (try it.next(testing.io)) |project| {
            var sub = try dir.openDir(testing.io, project.name, .{ .iterate = true });
            defer sub.close(testing.io);
            var entries = sub.iterate();
            while (try entries.next(testing.io)) |entry| {
                if (!std.mem.eql(u8, entry.name, "memory")) found += 1;
            }
        }
        return found;
    }
};

fn noHelp() void {}

fn parseArgs(a: std.mem.Allocator, argv: []const [*:0]const u8) !core.types_mod.Config {
    const config = runner.startup.parseArgsForTest(argv, a, noHelp);
    try testing.expect(config.parse_error == null);
    return config;
}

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

fn envLocalRoute(case: *Case, layer: *const runner.app_state_env.Loaded) !?App.LocalRoute {
    const a = case.arena();
    var store = try core.provider_config_store.Store.initHome(a, case.state);
    defer store.deinit();
    var document = try store.load();
    defer document.deinit();
    const facts = try runner.app_presets.gather(a, .{
        .local = layer.get(runner.app_state_env.preset_variable),
        .config_path = store.path,
        .document = .{ .read = &document },
    });
    return runner.app_presets.localRoute(&facts, layer.choice(), layer.get(runner.app_state_env.model_variable));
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

fn expectNeverSent(server: *harness.MockServer, secret: []const u8) !void {
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.indexOf(u8, captured.raw, secret) != null) {
            std.debug.print("{s} was sent: {s}\n", .{ secret, requestLine(captured) });
            return error.CredentialStillSent;
        }
    }
}

fn findOffer(app: *App, provider: []const u8, model: []const u8) !*const core.provider_registry.ModelOffer {
    const host = try app.providerHost();
    for (host.kernel.catalogSnapshot().items()) |*offer| {
        if (offer.provider_id.eqlText(provider) and std.mem.eql(u8, offer.request_model_id, model)) return offer;
    }
    return error.OfferMissing;
}

fn pickOffer(app: *App, provider: []const u8, model: []const u8) !void {
    const offer = try findOffer(app, provider, model);
    const outcome = try app.commitModelSelection(.{
        .offer_id = offer.offer_id,
        .offer_revision = offer.offer_revision,
        .controls = .{},
        .scope = .session,
    });
    try testing.expect(outcome == .committed);
}

fn expectMetaskPickRefused(app: *App) !void {
    try testing.expectError(error.MissingCredentials, pickOffer(app, "metask", "claude-sonnet-4-6"));
}

fn currentOffer(app: *App) !?*const core.provider_registry.ModelOffer {
    const host = try app.providerHost();
    const id = host.kernel.currentOfferId() orelse return null;
    return host.kernel.catalogSnapshot().find(id);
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

fn unboundApp(case: *Case, io: std.Io, argv: []const [*:0]const u8) !*App {
    var config = try parseArgs(case.arena(), argv);
    config.state_root = case.state;
    return App.initWithOptions(testing.allocator, io, config, "", .{
        .models_cache = true,
        .route_state = .{ .unbound = .nothing_configured },
    });
}

fn signedInApp(case: *Case, io: std.Io, gateway: []const u8, layer: ?*const runner.app_state_env.Loaded, local_route: ?App.LocalRoute) !*App {
    const a = case.arena();
    const messages_url = try std.fmt.allocPrintSentinel(a, "{s}/v1/messages", .{gateway}, 0);
    var config = try parseArgs(a, &.{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5" });
    config.state_root = case.state;
    config.credential_env_fallback = if (layer) |loaded| loaded.lookup() else null;
    return App.initWithOptions(testing.allocator, io, config, METASK_KEY, .{
        .route_state = .{ .bound = .metask },
        .local_route = local_route,
    });
}

test "runner unbound App: init sends nothing, opens no session directory, and a request is refused before it leaves" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.guard("DEEPSEEK_API_KEY", SHELL_PLACEHOLDER);
    var server = try harness.MockServer.startRepeatingStatus("{\"data\":[]}", "HTTP/1.1 200 OK", "");
    defer server.stop();
    const a = case.arena();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const base_url = try a.dupeZ(u8, try server.urlOwned(a));

    const app = try unboundApp(&case, io_runtime.io(), &.{ "metacodes", "--base-url", base_url.ptr });
    defer app.deinit();
    try testing.expectEqual(@as(usize, 0), server.requestCount());
    try testing.expect(app.sessionDir() == null);
    try testing.expectEqual(@as(usize, 0), try case.sessionDirectories());
    try testing.expect((app.unbound() orelse return error.SessionStillBound) == .nothing_configured);

    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    try testing.expectError(error.InvalidCredential, app.provider().sendStream(&messages, null, null, null, null, null, ""));
    app.clearConversation();
    try testing.expect(app.sessionDir() == null);
    try testing.expectEqual(@as(usize, 0), try case.sessionDirectories());
    try testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "runner /login: an unbound session takes the stored Metask sign-in at once, its access token and chosen model on every turn" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    var config = try parseArgs(a, &.{"metacodes"});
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
    try testing.expect(app.sessionDir() != null);
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(current.provider_id.eqlText("metask"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/v1/messages", .{origin}), current.endpoint_ref);

    try sendOneTurn(app);
    const captured = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(captured, "authorization") orelse "");
    try testing.expectEqualStrings("\"glm-5\"", captured.jsonField("model") orelse "");

    try pickOffer(app, "metask", "glm-5-air");
    try sendOneTurn(app);
    const picked = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(picked, "authorization") orelse "");
    try testing.expectEqualStrings("\"glm-5-air\"", picked.jsonField("model") orelse "");
}

test "runner /login: a second sign-in's very next request carries its own token to its own gateway" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var first = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer first.stop();
    var second = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer second.stop();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    var config = try parseArgs(a, &.{"metacodes"});
    config.state_root = case.state;
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer app.deinit();

    const first_origin = try originOf(a, first);
    var applied = app.applyMetaskSession(
        .{ .gateway = first_origin, .model = "glm-5", .models_json = GATEWAY_MODELS },
        try case.tokenJson(first_origin, SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null and applied.storage_error == null);
    try pickOffer(app, "metask", "glm-5-air");
    try sendOneTurn(app);
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(first.lastRequest() orelse return error.NoRequestCaptured, "authorization") orelse "");

    const second_origin = try originOf(a, second);
    applied = app.applyMetaskSession(
        .{ .gateway = second_origin, .model = "glm-5", .models_json = GATEWAY_MODELS },
        try case.tokenJson(second_origin, NEW_SESSION_TOKEN),
        null,
    );
    try testing.expect(applied.switch_error == null and applied.storage_error == null);
    try sendOneTurn(app);
    const captured = second.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer " ++ NEW_SESSION_TOKEN, headerValue(captured, "authorization") orelse "");
    try testing.expectEqualStrings("\"glm-5\"", captured.jsonField("model") orelse "");
    try expectNeverSent(second, SESSION_TOKEN);
    try testing.expectEqual(@as(usize, 1), first.requestCount());
}

test "runner /logout: a session on Metask moves to the .env provider with its key and never sends the Metask key again" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\nMETACODES_PROVIDER=house-relay\n");
    try case.writeSignedIn();
    try case.write("state/oauth/metask.json", "{}");
    var layer = try runner.app_state_env.load(testing.allocator, case.state, .{
        .keys = &.{.{ .name = RELAY_ENV, .provider = "house-relay" }},
    });
    defer layer.deinit();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const app = try signedInApp(&case, io_runtime.io(), try originOf(a, gateway), &layer, .{ .provider = .{ .name = "house-relay" } });
    defer app.deinit();
    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    try testing.expectEqualStrings("Bearer " ++ METASK_KEY, headerValue(gateway.lastRequest() orelse return error.NoRequestCaptured, "authorization") orelse "");

    const done = try app.signOutOfMetask();
    try testing.expect(done.removed.browser and done.removed.device);
    try testing.expect(done.session == .switched);
    try testing.expectEqualStrings("House relay", done.session.switched.name);
    try testing.expectEqual(runner.app_route_state.CredentialOrigin.local_config, done.session.switched.origin);
    try testing.expect(!case.exists("state/auth.json"));
    try testing.expect(!case.exists("state/oauth/metask.json"));

    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    const captured = relay.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /relay/v1/chat/completions "));
    try testing.expectEqualStrings("Bearer " ++ RELAY_KEY, headerValue(captured, "authorization") orelse "");
    try testing.expectEqualStrings("\"relay-model\"", captured.jsonField("model") orelse "");
    try expectNeverSent(relay, METASK_KEY);
    try testing.expect(app.metask_key_route == null);
    const current = (try currentOffer(app)) orelse return error.NoCurrentOffer;
    try testing.expect(current.provider_id.eqlText("house-relay"));
    try expectMetaskPickRefused(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
}

test "runner /logout: the .env preset comes before the file's provider, with its key, model and reasoning effort" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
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
    var layer = try runner.app_state_env.load(testing.allocator, case.state, .{
        .keys = &.{ .{ .name = RELAY_ENV, .provider = "house-relay" }, .{ .name = PRESET_ENV, .provider = "prov-b" } },
    });
    defer layer.deinit();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const local_route = (try envLocalRoute(&case, &layer)) orelse return error.NoLocalRoute;
    try testing.expect(local_route == .preset);
    const app = try signedInApp(&case, io_runtime.io(), try originOf(a, gateway), &layer, local_route);
    defer app.deinit();
    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());

    const done = try app.signOutOfMetask();
    try testing.expect(done.session == .switched);
    try testing.expectEqualStrings("Prov B", done.session.switched.name);
    try testing.expectEqual(runner.app_route_state.CredentialOrigin.local_config, done.session.switched.origin);

    try sendOneTurn(app);
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    const captured = preset_relay.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /b/v1/chat/completions "));
    try testing.expectEqualStrings("Bearer " ++ PRESET_KEY, headerValue(captured, "authorization") orelse "");
    try testing.expectEqualStrings("\"b-model\"", captured.jsonField("model") orelse "");
    try testing.expectEqualStrings("\"high\"", captured.jsonField("reasoning_effort") orelse "");
    try expectNeverSent(preset_relay, METASK_KEY);
}

test "runner /logout: with nothing in .env to fall back to the session is unbound and nothing more is sent" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.writeSignedIn();
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const app = try signedInApp(&case, io_runtime.io(), try originOf(a, gateway), null, null);
    defer app.deinit();
    const done = try app.signOutOfMetask();
    try testing.expect(done.removed.browser and !done.removed.device);
    try testing.expect(done.session == .unbound);
    try testing.expect((app.unbound() orelse return error.SessionStillBound) == .signed_out);
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    try testing.expectError(error.InvalidCredential, app.provider().sendStream(&messages, null, null, null, null, null, ""));
    try testing.expect((try currentOffer(app)) == null);
    try expectMetaskPickRefused(app);
    var reminder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer reminder.deinit();
    try app.writeUnboundReminder(&reminder.writer);
    try expectContains(reminder.written(), "No model is set up: you signed out of Metask.\n");
    try testing.expectEqual(@as(usize, 0), gateway.requestCount());
}
