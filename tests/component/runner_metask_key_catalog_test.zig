const std = @import("std");
const harness = @import("harness");
const runner = @import("test_runner");
const core = @import("test_core");
const ppaths = @import("platform").paths;

const testing = std.testing;
const App = runner.app_module.App;

const SESSION_KEY = "stored-session-key";
const KEY_PROD = "KEY_PROD_1234";
const KEY_DEV = "KEY_DEV_5678";

const KEYS_BODY =
    "{\"code\":0,\"data\":{\"items\":[" ++
    "{\"id\":1,\"name\":\"Prod key\",\"key\":\"" ++ KEY_PROD ++ "\",\"status\":\"active\"}," ++
    "{\"id\":2,\"name\":\"Dev key\",\"key\":\"" ++ KEY_DEV ++ "\",\"status\":\"active\"}]}}";
const GATEWAY_MODELS =
    "{\"object\":\"list\",\"data\":[" ++
    "{\"id\":\"glm-5.3-flash\",\"display_name\":\"glm-5.3-flash\",\"max_input_tokens\":1048576,\"max_tokens\":131072," ++
    "\"capabilities\":{\"thinking\":{\"supported\":true},\"image_input\":{\"supported\":true}}}," ++
    "{\"id\":\"kimi-k3\",\"display_name\":\"Kimi K3\",\"max_input_tokens\":262144,\"max_tokens\":32768}" ++
    "]}";
const DEV_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"dev-model\",\"max_tokens\":8192}]}";
const LEVELS_GATEWAY_MODELS =
    "{\"object\":\"list\",\"data\":[" ++
    "{\"id\":\"glm-5.3-flash\",\"display_name\":\"glm-5.3-flash\",\"max_input_tokens\":1048576,\"max_tokens\":131072," ++
    "\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}," ++
    "\"reasoning\":{\"disable\":{\"supported\":false},\"efforts\":[\"low\",\"high\",\"max\"],\"supported\":true,\"translated\":true}," ++
    "\"thinking\":{\"types\":{\"enabled\":{\"supported\":true},\"adaptive\":{\"supported\":false}},\"supported\":true}}}," ++
    "{\"id\":\"kimi-k3\",\"display_name\":\"Kimi K3\",\"max_input_tokens\":262144,\"max_tokens\":32768}" ++
    "]}";
const END_TURN_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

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

const route_variables = [_][*:0]const u8{
    "METACODES_NO_PROBE",
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_PROVIDER",
    "METACODES_MODEL",
    "METACODES_BASE_URL",
    "METACODE_API_KEYS_URL",
};

const Case = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    guards: [route_variables.len + 4]EnvGuard = undefined,
    count: usize = 0,

    fn init(self: *Case) !void {
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.count = 0;
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try self.arena().dupe(u8, root_buf[0..try self.tmp.dir.realPath(testing.io, &root_buf)]);
        for (route_variables) |name| try self.guard(name, null);
        try self.guard("HOME", (try self.arena().dupeZ(u8, self.root)).ptr);
        try self.guard("METACODES_KG_AUTOSTART", "0");
        try self.guard("METACODES_JEV_URL", "off");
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

    fn config(self: *Case, messages_url: [:0]const u8) !core.types_mod.Config {
        var parsed = runner.startup.parseArgsForTest(&.{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" }, self.arena(), noHelp);
        try testing.expect(parsed.parse_error == null);
        parsed.state_root = self.root;
        return parsed;
    }

    fn nameKeysEndpoint(self: *Case, messages_url: []const u8) !void {
        const origin = runner.app_module.MetaskKeyRoute.gatewayOriginOf(messages_url) orelse return error.NoGatewayOrigin;
        const keys_url = try std.fmt.allocPrintSentinel(self.arena(), "{s}/api/v1/keys?page=1&page_size=100", .{origin}, 0);
        try self.guard("METACODE_API_KEYS_URL", keys_url.ptr);
    }

    fn storeBrowserSignIn(self: *Case) !void {
        const path = try std.fs.path.join(self.arena(), &.{ self.root, "auth.json" });
        var creds = core.core_auth.StoredCredentials{ .oauth = .{
            .access_token = try testing.allocator.dupe(u8, "browser-access-token"),
            .refresh_token = try testing.allocator.dupe(u8, "browser-refresh-token"),
            .expires_at = core.util_time.nowUnix() + 3600,
        } };
        defer creds.deinit(testing.allocator);
        try core.core_auth.saveToPath(testing.allocator, path, creds);
    }
};

fn noHelp() void {}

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

fn waitUntil(app: *App, comptime done: fn (*App) bool) !void {
    var waited_ms: u32 = 0;
    while (!done(app)) : (waited_ms += 5) {
        if (waited_ms > 20_000) return error.WaitTimedOut;
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

fn waitForRequests(server: *harness.MockServer, count: usize) !void {
    var waited_ms: u32 = 0;
    while (server.requestAt(count - 1) == null) : (waited_ms += 5) {
        if (waited_ms > 10_000) return error.WaitTimedOut;
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

fn metaskModels(app: *App, buffer: [][]const u8) ![][]const u8 {
    var listing = try app.listModelOffers();
    defer listing.deinit(app.allocator);
    var len: usize = 0;
    for (listing.page.items) |offer| {
        if (!offer.provider_id.eqlText("metask")) continue;
        buffer[len] = offer.request_model_id;
        len += 1;
    }
    return buffer[0..len];
}

fn pickMetaskModel(app: *App, model: []const u8) !void {
    const host = try app.providerHost();
    const offer = for (host.kernel.catalogSnapshot().items()) |*candidate| {
        if (candidate.provider_id.eqlText("metask") and std.mem.eql(u8, candidate.request_model_id, model)) break candidate;
    } else return error.OfferMissing;
    const outcome = try app.commitModelSelection(.{
        .offer_id = offer.offer_id,
        .offer_revision = offer.offer_revision,
        .controls = .{},
        .scope = .session,
    });
    try testing.expect(outcome == .committed);
}

fn sendOneTurn(app: *App, server: *harness.MockServer) !harness.CapturedRequest {
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = try app.provider().sendStream(&messages, null, null, null, null, null, "");
    defer handle.deinit();
    while (try handle.next()) |event| switch (event) {
        .text => |text| app.allocator.free(text),
        else => {},
    };
    return server.lastRequest() orelse error.NoRequestCaptured;
}

test "runner startup catalog: a cold start waits for a /v1/models that never answers only for the startup wait, then goes on" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var server = try harness.MockServer.startCassetteSilentFrom(&.{GATEWAY_MODELS}, 0);
    defer server.stop();
    const messages_url = try a.dupeZ(u8, try server.urlOwned(a));
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const started = core.util_time.nowMs();
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), try case.config(messages_url), SESSION_KEY, .{ .models_cache = true });
    defer app.deinit();
    const waited = core.util_time.nowMs() - started;

    try testing.expect(waited >= core.models_cache.STARTUP_WAIT_MS - 100);
    try testing.expect(waited < core.models_cache.STARTUP_WAIT_MS + 3_000);
    try testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(server.requestAt(0) orelse return error.NoRequestCaptured));
    try testing.expect(app.modelsRefreshRunning());
    try testing.expectEqual(@as(usize, 0), app.api_client.catalog.entries.items.len);
    try testing.expectEqualStrings("glm-5.3-flash", app.activeModel());
}

test "runner key menu: opening it returns at once while the account key list never answers" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var server = try harness.MockServer.startCassetteSilentFrom(&.{ GATEWAY_MODELS, KEYS_BODY }, 1);
    defer server.stop();
    const messages_url = try a.dupeZ(u8, try server.urlOwned(a));
    try case.nameKeysEndpoint(messages_url);
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(testing.allocator, io_runtime.io(), try case.config(messages_url), SESSION_KEY);
    defer app.deinit();

    const started = core.util_time.nowMs();
    app.ensureApiKeyCatalog();
    try testing.expect(core.util_time.nowMs() - started < 1_000);
    try testing.expect(app.apiKeyCatalogLoading());
    try waitForRequests(server, 2);
    try testing.expect(std.mem.startsWith(u8, requestLine(server.requestAt(1) orelse return error.NoRequestCaptured), "GET /api/v1/keys?"));
    try testing.expectEqualStrings("Bearer " ++ SESSION_KEY, headerValue(server.requestAt(1) orelse return error.NoRequestCaptured, "authorization") orelse "");
    try testing.expect(!app.takeApiKeyCatalog());
    try testing.expect(app.apiKeyCatalogLoading());
    try testing.expectEqual(@as(usize, 0), app.api_key_catalog.entries.items.len);
}

test "runner key menu: picking another account key lists that key's models and sends the turn with that key and model, without thinking" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    try case.guard("METASK_API_KEY", "ambient-env-key");
    var server = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, KEYS_BODY, DEV_MODELS, END_TURN_SSE }, 0);
    defer server.stop();
    const messages_url = try a.dupeZ(u8, try server.urlOwned(a));
    try case.nameKeysEndpoint(messages_url);
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(testing.allocator, io_runtime.io(), try case.config(messages_url), "ambient-env-key");
    defer app.deinit();

    app.ensureApiKeyCatalog();
    try testing.expect(app.apiKeyCatalogLoading());
    try waitUntil(app, App.takeApiKeyCatalog);
    var dev_index: ?usize = null;
    for (app.api_key_catalog.entries.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.secret, KEY_DEV)) dev_index = index;
    }
    try app.selectApiKeyForModels(dev_index orelse return error.DevKeyNotListed);
    try waitUntil(app, App.takeModelsRefresh);
    try testing.expect(std.mem.startsWith(u8, requestLine(server.requestAt(1) orelse return error.NoRequestCaptured), "GET /api/v1/keys?"));
    try testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(server.requestAt(2) orelse return error.NoRequestCaptured));
    try testing.expectEqualStrings("Bearer " ++ KEY_DEV, headerValue(server.requestAt(2) orelse return error.NoRequestCaptured, "authorization") orelse "");

    var buffer: [64][]const u8 = undefined;
    const models = try metaskModels(app, &buffer);
    var lists_dev_model = false;
    for (models) |model| {
        if (std.mem.eql(u8, model, "dev-model")) lists_dev_model = true;
        if (std.mem.eql(u8, model, "kimi-k3")) return error.PreviousKeyModelStillListed;
    }
    try testing.expect(lists_dev_model);

    try pickMetaskModel(app, "dev-model");
    const captured = try sendOneTurn(app, server);
    try testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ KEY_DEV, headerValue(captured, "authorization") orelse "");
    try testing.expectEqualStrings("\"dev-model\"", captured.jsonField("model") orelse "");
    try testing.expect(captured.jsonField("thinking") == null);
    try testing.expect(captured.jsonField("output_config") == null);
}

test "runner /effort: a route offers the reasoning levels its catalog entry declares, and none on a model that takes no level" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var server = try harness.MockServer.startCassette(&.{ LEVELS_GATEWAY_MODELS, END_TURN_SSE }, 0);
    defer server.stop();
    const messages_url = try a.dupeZ(u8, try server.urlOwned(a));
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(testing.allocator, io_runtime.io(), try case.config(messages_url), SESSION_KEY);
    defer app.deinit();

    const declared = app.routeReasoningLevels() orelse return error.NoRouteLevels;
    try testing.expect(declared.eql(.initMany(&.{ .low, .high, .max })));

    try pickMetaskModel(app, "kimi-k3");
    const none = app.routeReasoningLevels() orelse return error.NoRouteLevels;
    try testing.expectEqual(@as(usize, 0), none.count());
    const captured = try sendOneTurn(app, server);
    try testing.expectEqualStrings("\"kimi-k3\"", captured.jsonField("model") orelse "");
    try testing.expect(captured.jsonField("thinking") == null);
    try testing.expect(captured.jsonField("output_config") == null);
}

test "runner /effort: a route with no catalog entry declares no levels of its own" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.guard("METACODES_NO_PROBE", "1");
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--base-url", "http://127.0.0.1:9/v1/messages", "--model", "claude-sonnet-4-6" }, case.arena(), noHelp);
    try testing.expect(config.parse_error == null);
    config.state_root = case.root;
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try testing.expect(app.routeReasoningLevels() == null);
}

test "runner /models: a Metask key route has an account key list only once a key endpoint is named or a browser sign-in is stored" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var server = try harness.MockServer.startCassette(&.{GATEWAY_MODELS}, 0);
    defer server.stop();
    const messages_url = try a.dupeZ(u8, try server.urlOwned(a));
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(testing.allocator, io_runtime.io(), try case.config(messages_url), SESSION_KEY);
    defer app.deinit();

    try testing.expect(app.onMetaskKeyRoute());
    try testing.expect(!app.hasAccountKeyList());
    try case.guard("METACODE_API_KEYS_URL", "http://127.0.0.1:9/api/v1/keys");
    try testing.expect(app.hasAccountKeyList());
    try case.guard("METACODE_API_KEYS_URL", null);
    try testing.expect(!app.hasAccountKeyList());
    try case.storeBrowserSignIn();
    try testing.expect(app.hasAccountKeyList());
    try testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "runner /models: with the startup probe off a stored browser sign-in has no account key list to offer" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try case.storeBrowserSignIn();
    try case.guard("METACODES_NO_PROBE", "1");
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(testing.allocator, io_runtime.io(), try case.config("http://127.0.0.1:9/v1/messages"), SESSION_KEY);
    defer app.deinit();

    try testing.expect(app.onMetaskKeyRoute());
    try testing.expect(!app.hasAccountKeyList());
}

test "runner /model #1560: the Metask key route offers chat-only models on /v1/chat/completions and prefers /v1/messages for both-wire models" {
    const models =
        \\{"object":"list","data":[
        \\{"id":"glm-5.3-flash","capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}}}},
        \\{"id":"GLM-5.3-Flash-Nice","capabilities":{"endpoints":{"messages":{"supported":false},"chat_completions":{"supported":true}}}},
        \\{"id":"wan3.0-video","capabilities":{"endpoints":{"messages":{"supported":false},"chat_completions":{"supported":false},"videos":{"supported":true}}}}
        \\]}
    ;
    const chat_sse =
        "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var server = try harness.MockServer.startCassette(&.{ models, END_TURN_SSE, chat_sse }, 0);
    defer server.stop();
    const messages_url = try a.dupeZ(u8, try server.urlOwned(a));
    const origin = runner.app_module.MetaskKeyRoute.gatewayOriginOf(messages_url) orelse return error.NoGatewayOrigin;
    const chat_url = try std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{origin});
    var io_runtime = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(testing.allocator, io_runtime.io(), try case.config(messages_url), SESSION_KEY);
    defer app.deinit();

    var listing = try app.listModelOffers();
    defer listing.deinit(app.allocator);
    var both_count: usize = 0;
    var chat_only_count: usize = 0;
    for (listing.page.items) |offer| {
        if (!offer.provider_id.eqlText("metask")) continue;
        try testing.expect(!std.mem.eql(u8, offer.request_model_id, "wan3.0-video"));
        if (std.mem.eql(u8, offer.request_model_id, "glm-5.3-flash")) {
            both_count += 1;
        } else if (std.mem.eql(u8, offer.request_model_id, "GLM-5.3-Flash-Nice")) {
            chat_only_count += 1;
            try testing.expectEqualStrings("openai_chat", offer.protocol);
            try testing.expectEqualStrings(chat_url, offer.endpoint_ref);
        }
    }
    try testing.expectEqual(@as(usize, 2), both_count);
    try testing.expectEqual(@as(usize, 1), chat_only_count);

    var candidates: [8][core.provider_ids.OFFER_ID_TEXT_LEN]u8 = undefined;
    const both_outcome = try app.useModelSelector("glm-5.3-flash", &candidates);
    try testing.expect(both_outcome == .result and both_outcome.result == .committed);
    const messages_turn = try sendOneTurn(app, server);
    try testing.expect(std.mem.startsWith(u8, requestLine(messages_turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_KEY, headerValue(messages_turn, "authorization") orelse "");

    const chat_outcome = try app.useModelSelector("GLM-5.3-Flash-Nice", &candidates);
    try testing.expect(chat_outcome == .result and chat_outcome.result == .committed);
    const chat_turn = try sendOneTurn(app, server);
    try testing.expect(std.mem.startsWith(u8, requestLine(chat_turn), "POST /v1/chat/completions "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_KEY, headerValue(chat_turn, "authorization") orelse "");
    try testing.expectEqualStrings("\"GLM-5.3-Flash-Nice\"", chat_turn.jsonField("model") orelse "");

    var messages_posts: usize = 0;
    var chat_posts: usize = 0;
    for (0..server.requestCount()) |index| {
        const req = server.requestAt(index) orelse continue;
        const line = requestLine(req);
        if (std.mem.startsWith(u8, line, "POST /v1/messages ")) messages_posts += 1;
        if (std.mem.startsWith(u8, line, "POST /v1/chat/completions ")) chat_posts += 1;
    }
    try testing.expectEqual(@as(usize, 1), messages_posts);
    try testing.expectEqual(@as(usize, 1), chat_posts);
}
