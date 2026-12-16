const std = @import("std");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const startup = @import("metacodes-runner").startup;
const core = @import("test_core");

const ppaths = @import("platform").paths;

const testing = std.testing;
const openrouter_login = core.api_openrouter_login;
const key_store = core.provider_api_key_store;
const Slug = core.provider_ids.Slug;
const App = @import("metacodes-runner").app_root.App;

const OPENROUTER = Slug.lit("openrouter");
const KEY = "openrouter-cli-test-key";
const OPENAI_SSE =
    "data: {\"id\":\"gen-1\",\"provider\":\"DeepInfra\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"gen-1\",\"provider\":\"DeepInfra\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

const cleared_variables = [_][*:0]const u8{
    "OPENROUTER_API_KEY",
    "METACODES_OPENROUTER_URL",
    "DEEPSEEK_API_KEY",
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_PROVIDER",
    "METACODES_KEY_CHECK_URL",
    "METACODES_CONFIG_FILE",
    "SSH_CONNECTION",
    "SSH_TTY",
};

/// A scratch state root as HOME, every key variable cleared, no probe, no KG.
const Case = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [cleared_variables.len + 4]EnvGuard,
    guard_count: usize,

    fn init(self: *Case) !void {
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.tmp = testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(testing.io, &self.root_buf)];
        for (cleared_variables) |name| try self.setEnv(name, null);
        try self.setEnv("HOME", (try self.arena.allocator().dupeZ(u8, self.root)).ptr);
        try self.setEnv("METACODES_NO_PROBE", "1");
        try self.setEnv("METACODES_KG_AUTOSTART", "0");
    }

    fn setEnv(self: *Case, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        for (self.guards[0..self.guard_count]) |*guard| {
            if (std.mem.orderZ(u8, guard.name, name) == .eq) {
                if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
                return;
            }
        }
        self.guards[self.guard_count] = try EnvGuard.set(self.arena.allocator(), name, value);
        self.guard_count += 1;
    }

    /// Every OpenRouter address on `server` (`METACODES_OPENROUTER_URL`);
    /// returns the origin.
    fn openRouterAt(self: *Case, server: *harness.MockServer) ![]const u8 {
        const url = try server.urlOwned(self.arena.allocator());
        const origin = url[0 .. url.len - "/v1/messages".len];
        try self.setEnv(openrouter_login.ORIGIN_ENV, (try self.arena.allocator().dupeZ(u8, origin)).ptr);
        return origin;
    }

    fn deinit(self: *Case) void {
        var index = self.guard_count;
        while (index > 0) {
            index -= 1;
            self.guards[index].restore();
        }
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn config(self: *Case, argv: []const [*:0]const u8) !core.types_mod.Config {
        var parsed = cli_args.parse(argv, self.arena.allocator());
        try testing.expect(parsed.parse_error == null);
        parsed.state_root = self.root;
        return parsed;
    }
};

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

test "L2 OpenRouter: logging out removes the key and names the page its owner deletes it on; a new sign-in can name the key the last one left" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    const grant = core.provider_registry.openrouter.KEY_GRANT;
    try key_store.saveWithMeta(testing.allocator, case.root, OPENROUTER, .api_key, KEY, null, .{ .obtained = .browser_sign_in }, 1);

    // Before a new sign-in replaces it: the old key's page.
    const previous = openrouter_login.storedKeyManageUrl(testing.allocator, case.root, OPENROUTER, grant.origin, grant).?;
    defer testing.allocator.free(previous);
    const expected = try openrouter_login.manageUrl(a, grant.origin, grant, KEY);
    try testing.expectEqualStrings(expected, previous);
    try testing.expect(std.mem.startsWith(u8, previous, "https://openrouter.ai/keys/"));
    try testing.expect(std.mem.indexOf(u8, previous, KEY) == null);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const argv = [_][*:0]const u8{"metacodes"};
    const app = try App.init(testing.allocator, io_runtime.io(), try case.config(&argv), "metask-key");
    defer app.deinit();
    const forgotten = try app.forgetProviderKey(OPENROUTER);
    try testing.expect(forgotten.removed);
    try testing.expectEqualStrings(expected, forgotten.manageUrl().?);
    try testing.expect(try key_store.load(testing.allocator, case.root, OPENROUTER) == null);
    // Nothing left to name the second time.
    const again = try app.forgetProviderKey(OPENROUTER);
    try testing.expect(!again.removed and again.manageUrl() == null);
}

test "L2 OpenRouter: the stored key starts an OpenRouter session and reaches its requests, and no other provider's" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    try key_store.saveWithMeta(testing.allocator, case.root, OPENROUTER, .api_key, KEY, null, .{ .obtained = .browser_sign_in }, 1);

    const argv = [_][*:0]const u8{ "metacodes", "--provider", "openrouter" };
    const config = try case.config(&argv);
    const secret = (try startup.resolveProviderScopedCredential(testing.allocator, config, "openrouter")).secret;
    defer testing.allocator.free(secret);
    try testing.expectEqualStrings(KEY, secret);
    // ...and not for another provider.
    try testing.expectError(error.MissingCredentials, startup.resolveProviderScopedCredential(testing.allocator, config, "deepseek"));

    // `--provider openrouter` the way a start resolves it, with the override
    // moving the route onto the mock: OpenRouter's router channel and model,
    // OpenRouter's dialect, the stored key.
    var server = try harness.MockServer.start(OPENAI_SSE, 0);
    defer server.stop();
    const origin = try case.openRouterAt(server);
    const host = try core.provider_host.Host.create(testing.allocator);
    defer host.destroy();
    openrouter_login.applyOriginOverride(host);
    const outcome = try core.provider_startup.resolve(testing.allocator, &host.registry, .{ .provider = "openrouter" });
    var route = switch (outcome) {
        .route => |value| value,
        .failure => return error.RouteNotResolved,
    };
    defer route.deinit();
    try testing.expect(route.channel_id.eqlText("auto"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/api/v1/chat/completions", .{origin}), route.endpoint_url);
    try testing.expectEqualStrings("openrouter/auto", route.request_model_id);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.api_openai.OpenAIClient.init(testing.allocator, io_runtime.io(), secret, route.request_model_id, route.endpoint_url);
    defer client.deinit();
    client.protocol = route.openai_protocol;
    client.auth_scheme = route.auth_scheme;
    client.declared_dialect = route.dialect;
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = try client.provider().sendStream(&messages, null, null, null, null, null, "");
    while (try handle.next()) |event| switch (event) {
        .text, .thinking, .reasoning_item, .web_search_query => |bytes| testing.allocator.free(bytes),
        else => {},
    };
    handle.deinit();
    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("POST /api/v1/chat/completions HTTP/1.1", requestLine(captured));
    try testing.expectEqualStrings("Bearer " ++ KEY, headerValue(captured, "authorization").?);
    try testing.expectEqualStrings("\"openrouter/auto\"", captured.jsonField("model").?);
}

// ── the account's models in /model ─────────────────────────────────────────

const LISTING =
    \\{"data": [
    \\  {"id": "deepseek/deepseek-v4.1-flash", "name": "DeepSeek: DeepSeek V4.1 Flash", "context_length": 1048576,
    \\   "top_provider": {"max_completion_tokens": 65536},
    \\   "pricing": {"prompt": "0.0000001", "completion": "0.0000004"},
    \\   "supported_parameters": ["tools", "reasoning"], "endpoints": ["/api/v1/chat/completions"]},
    \\  {"id": "moonshotai/kimi-k3", "name": "MoonshotAI: Kimi K3",
    \\   "pricing": {"prompt": "0.0000006", "completion": "0.0000025"},
    \\   "supported_parameters": ["tools"], "endpoints": ["/api/v1/chat/completions"]},
    \\  {"id": "openai/gpt-6.2-sol:batch", "supported_parameters": ["tools"], "endpoints": ["/api/v1/batches"]},
    \\  {"id": "some/no-tools", "supported_parameters": ["temperature"], "endpoints": ["/api/v1/chat/completions"]}
    \\]}
;

fn openRouterOffers(host: *core.provider_host.Host) usize {
    var count: usize = 0;
    for (host.kernel.catalogSnapshot().items()) |item| {
        if (item.provider_id.eqlText("openrouter")) count += 1;
    }
    return count;
}

const PinnedDefault = struct {
    offer_id: core.provider_ids.OfferId,
    revision: core.provider_ids.OfferRevision,
};

fn pinOpenRouterDefault(case: *Case, io: std.Io, model: []const u8) !PinnedDefault {
    const a = case.arena.allocator();
    const host = try core.provider_host.Host.create(testing.allocator);
    defer host.destroy();
    openrouter_login.applyOriginOverride(host);
    _ = try core.api_openrouter_catalog.refresh(testing.allocator, io, case.root, KEY, host);
    var found: ?PinnedDefault = null;
    for (host.kernel.catalogSnapshot().items()) |item| {
        if (item.provider_id.eqlText("openrouter") and std.mem.eql(u8, item.request_model_id, model))
            found = .{ .offer_id = item.offer_id, .revision = item.offer_revision };
    }
    const pinned = found orelse return error.ModelNotListed;
    const config_path = try std.fs.path.join(a, &.{ case.root, "config.json" });
    var store = try core.provider_config_store.Store.initPath(testing.allocator, config_path);
    defer store.deinit();
    _ = try core.provider_config_store.setGlobalSelection(
        &store,
        core.provider_selection.RuntimeSelection.pinned(pinned.offer_id, pinned.revision, .global),
        null,
        "openrouter-default",
    );
    return pinned;
}

fn dropKeptListing(case: *Case) !void {
    const models = try std.fs.path.join(case.arena.allocator(), &.{ case.root, "cache", "models" });
    try std.Io.Dir.cwd().deleteTree(testing.io, models);
    try testing.expectEqual(core.api_openrouter_catalog.Kept.none, core.api_openrouter_catalog.keptAge(testing.allocator, case.root));
}

test "L2 OpenRouter: a stored default on an OpenRouter model starts with no listing kept: the start downloads the listing first" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    try case.setEnv("METACODES_NO_PROBE", null);
    var server = try harness.MockServer.startCassette(&.{ LISTING, LISTING }, 0);
    defer server.stop();
    _ = try case.openRouterAt(server);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    try key_store.saveWithMeta(testing.allocator, case.root, OPENROUTER, .api_key, KEY, null, .{ .obtained = .browser_sign_in }, 1);
    const pinned = try pinOpenRouterDefault(&case, io_runtime.io(), "deepseek/deepseek-v4.1-flash");
    try dropKeptListing(&case);

    const argv = [_][*:0]const u8{"metacodes"};
    var config = try case.config(&argv);
    try testing.expect(startup.applyStoredDefault(&config, a, null));

    try testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", config.model);
    try testing.expectEqualStrings("openrouter", config.resolved_provider_id.?);
    try testing.expectEqualStrings(&pinned.offer_id.render(), config.selected_offer_id.?);
    try testing.expectEqual(@as(usize, 2), server.requestCount());
    const fetched = server.lastRequest().?;
    try testing.expectEqualStrings("GET /api/v1/models/user HTTP/1.1", requestLine(fetched));
    try testing.expectEqualStrings("Bearer " ++ KEY, headerValue(fetched, "authorization").?);
    try testing.expect(core.api_openrouter_catalog.keptAge(testing.allocator, case.root) == .fresh);
}

test "L2 OpenRouter: a start downloads a missing listing only with no probe barred, a key set and nothing kept, and says why it failed" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    try case.setEnv("METACODES_NO_PROBE", null);
    var listing_server = try harness.MockServer.start(LISTING, 0);
    defer listing_server.stop();
    _ = try case.openRouterAt(listing_server);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    _ = try pinOpenRouterDefault(&case, io_runtime.io(), "deepseek/deepseek-v4.1-flash");
    const argv = [_][*:0]const u8{"metacodes"};
    const config = try case.config(&argv);

    try key_store.saveWithMeta(testing.allocator, case.root, OPENROUTER, .api_key, KEY, null, .{ .obtained = .browser_sign_in }, 1);
    try testing.expect(startup.fetchMissingOpenRouterListing(a, config) == .skipped);
    try testing.expectEqual(@as(usize, 1), listing_server.requestCount());

    try dropKeptListing(&case);
    try case.setEnv("METACODES_NO_PROBE", "1");
    try testing.expect(startup.fetchMissingOpenRouterListing(a, config) == .skipped);
    try case.setEnv("METACODES_NO_PROBE", null);

    _ = try key_store.remove(testing.allocator, case.root, OPENROUTER);
    try testing.expect(startup.fetchMissingOpenRouterListing(a, config) == .skipped);
    try key_store.saveWithMeta(testing.allocator, case.root, OPENROUTER, .api_key, KEY, null, .{ .obtained = .browser_sign_in }, 1);
    try testing.expectEqual(@as(usize, 1), listing_server.requestCount());

    const answers = [_]struct { status: []const u8, failure: core.api_openrouter_catalog.Failure }{
        .{ .status = "HTTP/1.1 500 Internal Server Error", .failure = .server_error },
        .{ .status = "HTTP/1.1 401 Unauthorized", .failure = .refused },
    };
    for (answers) |answer| {
        var refusing = try harness.MockServer.startRepeatingStatus("{\"error\":{\"message\":\"no\"}}", answer.status, "");
        defer refusing.stop();
        _ = try case.openRouterAt(refusing);
        const outcome = startup.fetchMissingOpenRouterListing(a, config);
        try testing.expect(outcome == .failed);
        try testing.expectEqual(answer.failure, outcome.failed);
        try testing.expect(core.api_openrouter_catalog.keptAge(testing.allocator, case.root) == .none);
    }
}

/// A provider of the user's own on the OpenAI wire, at `origin`.
fn relayConfig(a: std.mem.Allocator, origin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-relay": {{
        \\  "display_name": "House relay",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "HOUSE_RELAY_TOKEN", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/relay/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "relay-model", "display_name": "Relay model"}}]}}}}}}
    , .{origin});
}

fn sendHi(app: *App) !void {
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = try app.provider().sendStream(&messages, null, null, null, null, null, "");
    while (try handle.next()) |event| switch (event) {
        .text, .thinking, .reasoning_item, .web_search_query => |bytes| app.allocator.free(bytes),
        else => {},
    };
    handle.deinit();
}

/// Pick, in `/model`, the first offer whose name contains `typed`, of
/// `provider`, for this session.
fn pick(app: *App, typed: []const u8, provider: []const u8) !void {
    const picker_host = cc.repl_picker_host;
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    for (typed) |byte| _ = picker_host.onKey(app.modelRoutes(), &ui, .{ .char = byte }, .unguarded);
    const focused = ui.picker.focusedOffer() orelse return error.NothingToPick;
    try testing.expect(focused.provider_id.eqlText(provider));
    try testing.expectEqual(picker_host.Result.committed, picker_host.onKey(app.modelRoutes(), &ui, .enter, .unguarded));
}

test "L2 OpenRouter: /model lists the account's models; switching to and from them takes each provider's own key and no other" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    // OpenRouter's mock answers the listing, then the chats.
    var openrouter = try harness.MockServer.startCassette(&.{ LISTING, OPENAI_SSE, OPENAI_SSE }, 0);
    defer openrouter.stop();
    _ = try case.openRouterAt(openrouter);
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    const relay_url = try relay.urlOwned(a);
    try case.tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = try relayConfig(a, relay_url[0 .. relay_url.len - "/v1/messages".len]) });
    // Both keys stored, each in its provider's own file: a lookup that did not
    // keep to the provider being bound would hand one the other's.
    try key_store.save(testing.allocator, case.root, Slug.lit("house-relay"), .api_key, "relay-key-77", null, 1);
    try key_store.saveWithMeta(testing.allocator, case.root, OPENROUTER, .api_key, KEY, null, .{ .obtained = .browser_sign_in }, 1);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const argv = [_][*:0]const u8{"metacodes"};
    const app = try App.init(testing.allocator, io_runtime.io(), try case.config(&argv), "metask-key");
    defer app.deinit();

    // What `/login openrouter` does once the key is stored.
    try testing.expectEqual(@as(?usize, 2), try app.refreshOpenRouterListing());
    try testing.expectEqualStrings("GET /api/v1/models/user HTTP/1.1", requestLine(openrouter.requestAt(0).?));

    // Pick an OpenRouter model: its route, its key.
    try pick(app, "deepseek-v4.1", "openrouter");
    try testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", app.activeModel());
    try testing.expectEqualStrings(KEY, app.api_key);
    try sendHi(app);
    const chat = openrouter.lastRequest().?;
    try testing.expectEqualStrings("POST /api/v1/chat/completions HTTP/1.1", requestLine(chat));
    try testing.expectEqualStrings("Bearer " ++ KEY, headerValue(chat, "authorization") orelse "");
    try testing.expectEqualStrings("\"deepseek/deepseek-v4.1-flash\"", chat.jsonField("model").?);
    // Who is calling, as OpenRouter's app attribution asks: the project's
    // address, its name, a terminal coding agent. Nothing about the user.
    try testing.expectEqualStrings("https://github.com/metask-ai/metacodes", headerValue(chat, "http-referer") orelse "");
    try testing.expectEqualStrings("metacodes", headerValue(chat, "x-openrouter-title") orelse "");
    try testing.expectEqualStrings("cli-agent", headerValue(chat, "x-openrouter-categories") orelse "");
    try testing.expect(headerValue(chat, "x-openrouter-app-visibility") == null);
    try testing.expectEqualStrings("metacodes/" ++ core.VERSION, headerValue(chat, "user-agent") orelse "");

    // Away to the user's relay: its key, and OpenRouter's stays behind.
    try pick(app, "relay-model", "house-relay");
    try testing.expectEqualStrings("relay-key-77", app.api_key);
    try sendHi(app);
    try testing.expectEqual(@as(usize, 1), relay.requestCount());
    try testing.expectEqualStrings("Bearer relay-key-77", headerValue(relay.lastRequest().?, "authorization") orelse "");
    // OpenRouter's attribution is OpenRouter's: another provider gets none.
    try testing.expect(headerValue(relay.lastRequest().?, "http-referer") == null);
    try testing.expect(headerValue(relay.lastRequest().?, "x-openrouter-title") == null);

    // And back: OpenRouter's key again, never the relay's.
    try pick(app, "kimi-k3", "openrouter");
    try testing.expectEqualStrings(KEY, app.api_key);
    try sendHi(app);
    try testing.expectEqual(@as(usize, 3), openrouter.requestCount());
    for (0..openrouter.requestCount()) |index| {
        const seen = openrouter.requestAt(index).?;
        try testing.expect(std.mem.indexOf(u8, seen.raw, "relay-key-77") == null);
        try testing.expect(std.mem.indexOf(u8, seen.raw, "metask-key") == null);
    }
    for (0..relay.requestCount()) |index| {
        const seen = relay.requestAt(index).?;
        try testing.expect(std.mem.indexOf(u8, seen.raw, KEY) == null);
        try testing.expect(std.mem.indexOf(u8, seen.raw, "metask-key") == null);
    }
}

fn appWithOpenRouterKey(case: *Case, io: std.Io) !*App {
    try key_store.saveWithMeta(testing.allocator, case.root, OPENROUTER, .api_key, KEY, null, .{ .obtained = .browser_sign_in }, 1);
    const argv = [_][*:0]const u8{"metacodes"};
    const app = try App.init(testing.allocator, io, try case.config(&argv), "metask-key");
    app.openrouter_retry_pause_ms = 20;
    return app;
}

fn waitForFetch(app: *App) !App.OpenRouterChange {
    const deadline = core.util_time.nowMs() + 10_000;
    while (core.util_time.nowMs() < deadline) {
        const change = app.takeOpenRouterRefresh(core.util_time.nowMs());
        if (app.openrouter_refresh == null) return change;
        core.util_time.sleepMs(10);
    }
    return error.FetchNeverFinished;
}

test "L2 OpenRouter: a sign-in's list downloads in the background; /model says so, and fills in with the filter kept (#572)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    var server = try harness.MockServer.start(LISTING, 0);
    defer server.stop();
    _ = try case.openRouterAt(server);
    server.gateNextResponse();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try appWithOpenRouterKey(&case, io_runtime.io());
    defer app.deinit();

    try app.startOpenRouterRefresh(true);
    try server.waitUntilResponseGated();
    const picker_host = cc.repl_picker_host;
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    const waiting = ui.picker.shownListNote() orelse return error.NoLineAboutTheList;
    try testing.expect(waiting.state == .downloading);
    try testing.expectEqualStrings("OpenRouter", waiting.name());
    for ("kimi-k3") |byte| _ = picker_host.onKey(app.modelRoutes(), &ui, .{ .char = byte }, .unguarded);
    try testing.expect(ui.picker.focusedOffer() == null);
    try testing.expect(!app.takeOpenRouterRefresh(core.util_time.nowMs()).listed);
    try testing.expect(!picker_host.renote(app.modelRoutes(), &ui, .unguarded));

    server.releaseGatedResponse();
    try testing.expect((try waitForFetch(app)).listed);
    picker_host.relist(app.modelRoutes(), &ui, .unguarded);
    try testing.expectEqualStrings("kimi-k3", ui.picker.filter());
    try testing.expectEqualStrings("moonshotai/kimi-k3", ui.picker.focusedOffer().?.request_model_id);
    try testing.expect(ui.picker.shownListNote() == null);
    try testing.expectEqual(@as(usize, 1), server.requestCount());
    try testing.expectEqualStrings("GET /api/v1/models/user HTTP/1.1", requestLine(server.lastRequest().?));
    try testing.expectEqualStrings("Bearer " ++ KEY, headerValue(server.lastRequest().?, "authorization").?);
    const later = try core.provider_host.Host.create(testing.allocator);
    defer later.destroy();
    openrouter_login.applyOriginOverride(later);
    try testing.expectEqual(core.api_openrouter_catalog.Kept.fresh, core.api_openrouter_catalog.adoptKept(later, testing.allocator, case.root));
}

test "L2 OpenRouter: a dropped connection is tried once more; failing again, /model says why and Ctrl+R fetches again (#572)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    var server = try harness.MockServer.startFlaky(LISTING, 3);
    defer server.stop();
    _ = try case.openRouterAt(server);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try appWithOpenRouterKey(&case, io_runtime.io());
    defer app.deinit();

    try app.startOpenRouterRefresh(true);
    try testing.expect(!(try waitForFetch(app)).listed);
    try testing.expectEqual(@as(usize, 2), server.requestCount());
    const picker_host = cc.repl_picker_host;
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    const failed = ui.picker.shownListNote() orelse return error.NoLineAboutTheList;
    try testing.expect(failed.state == .failed and failed.state.failed == .connection);
    try testing.expect(failed.retryable());

    try testing.expectEqual(picker_host.Result.redraw, picker_host.onKey(app.modelRoutes(), &ui, .retry, .unguarded));
    try testing.expect(ui.picker.shownListNote().?.state == .downloading);
    try testing.expect((try waitForFetch(app)).listed);
    picker_host.relist(app.modelRoutes(), &ui, .unguarded);
    try testing.expect(ui.picker.shownListNote() == null);
    try testing.expectEqual(@as(usize, 4), server.requestCount());
    try testing.expectEqual(@as(usize, 2), openRouterOffers(try app.providerHost()));
}

test "L2 OpenRouter: a refused key is not tried again, and /model says to sign in again, not Ctrl+R (#572)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    var server = try harness.MockServer.startWithStatus(
        \\{"error":{"code":401,"message":"User not found."}}
    , 0, "HTTP/1.1 401 Unauthorized");
    defer server.stop();
    _ = try case.openRouterAt(server);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try appWithOpenRouterKey(&case, io_runtime.io());
    defer app.deinit();

    try app.startOpenRouterRefresh(true);
    try testing.expect(!(try waitForFetch(app)).listed);
    try testing.expectEqual(@as(usize, 1), server.requestCount());
    const picker_host = cc.repl_picker_host;
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    const refused = ui.picker.shownListNote() orelse return error.NoLineAboutTheList;
    try testing.expect(refused.state == .failed and refused.state.failed == .refused);
    try testing.expectEqual(picker_host.Result.ignored, picker_host.onKey(app.modelRoutes(), &ui, .retry, .unguarded));
    try testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 OpenRouter: a fetch that only updates a kept list says nothing in /model, and a newer fetch supersedes it (#572)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    var server = try harness.MockServer.startCassette(&.{ LISTING, LISTING }, 0);
    defer server.stop();
    _ = try case.openRouterAt(server);
    server.gateResponseAt(0);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try appWithOpenRouterKey(&case, io_runtime.io());
    defer app.deinit();

    try app.startOpenRouterRefresh(false);
    try server.waitUntilResponseGated();
    try testing.expect(app.openRouterListNote(core.util_time.nowMs()) == null);
    try app.startOpenRouterRefresh(true);
    try testing.expect(app.openRouterListNote(core.util_time.nowMs()).?.state == .downloading);
    server.releaseGatedResponse();
    try testing.expect((try waitForFetch(app)).listed);
    try testing.expect(app.openRouterListNote(core.util_time.nowMs()) == null);
}

test "L2 OpenRouter: a fetch with no new byte for a minute is said to have stalled, and still taken when it comes (#572)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    var server = try harness.MockServer.start(LISTING, 0);
    defer server.stop();
    _ = try case.openRouterAt(server);
    server.gateNextResponse();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try appWithOpenRouterKey(&case, io_runtime.io());
    defer app.deinit();

    try app.startOpenRouterRefresh(true);
    try server.waitUntilResponseGated();
    const started = core.util_time.nowMs();
    try testing.expect(app.openRouterListNote(started).?.state == .downloading);
    const later = started + App.OPENROUTER_STALL_MS + 1;
    _ = app.takeOpenRouterRefresh(later);
    const stalled = app.modelRoutes().listNote(later, .current).?;
    try testing.expect(stalled.state == .failed and stalled.state.failed == .stalled);
    try testing.expect(stalled.retryable());
    server.releaseGatedResponse();
    try testing.expect((try waitForFetch(app)).listed);
    try testing.expect(app.openRouterListNote(core.util_time.nowMs()) == null);
}
