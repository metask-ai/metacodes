//! L2 evidence: the guided API-key login for a provider without OAuth (the
//! GLM Coding Plan) checks the pasted key, stores it in that provider's own
//! file, and the next request on that provider — and only that provider —
//! authenticates with it.
//!
//! Before: `login --provider zai-coding-plan` refused ("declares no OAuth
//! token endpoint"), a Z.AI key could live only in an environment variable,
//! and a `/model` pick of a Z.AI model without one ended in
//! `MissingCredentials`.
//!
//! `/model` takes no key itself (#488): a provider without one is not
//! listed, and the key this login stores makes its routes ones a pick
//! applies.

const std = @import("std");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const startup = @import("metacodes-runner").startup;
const routing = @import("metacodes-runner").routing;
const core = @import("test_core");
const ppaths = @import("platform").paths;

const App = @import("metacodes-runner").app_root.App;
const Slug = core.provider_ids.Slug;
const provider_login = core.api_provider_login;
const key_store = core.provider_api_key_store;
const picker_host = cc.repl_picker_host;

const GOOD_KEY = "plan-key-good";
const MODELS_OK = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5.3\"}]}";
const ANTHROPIC_END_TURN_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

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
    "ZAI_API_KEY",
    "GLM_API_KEY",
    "Z_AI_API_KEY",
    "OPENAI_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "DASHSCOPE_API_KEY",
    "MINIMAX_API_KEY",
    "MOONSHOT_API_KEY",
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_PROVIDER",
    "METACODES_KEY_CHECK_URL",
    "METACODES_CONFIG_FILE",
};

/// A scratch state root as HOME, every key variable cleared, no probe, no KG.
const Case = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [cleared_variables.len + 4]EnvGuard,
    guard_count: usize,

    fn init(self: *Case) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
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

    /// Point the key check at `server` (`METACODES_KEY_CHECK_URL`).
    fn checkAt(self: *Case, server: *harness.MockServer) !void {
        const url = try server.urlOwned(self.arena.allocator());
        const origin = url[0 .. url.len - "/v1/messages".len];
        const check = try std.fmt.allocPrintSentinel(self.arena.allocator(), "{s}/api/coding/paas/v4/models", .{origin}, 0);
        try self.setEnv("METACODES_KEY_CHECK_URL", check.ptr);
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
        try std.testing.expect(parsed.parse_error == null);
        parsed.state_root = self.root;
        return parsed;
    }
};

fn zaiProfile(registry: *core.provider_registry.ProviderRegistry) *const core.provider_profile.ProviderProfile {
    return registry.find("zai-coding-plan").?;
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

fn runKey(case: *Case, io: std.Io, key: []const u8) !void {
    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(std.testing.allocator);
    defer registry.deinit();
    const prepared = try provider_login.prepareApiKey(zaiProfile(&registry), "cn-personal", null, key, .{ .state_root = case.root });
    _ = try prepared.run(std.testing.allocator, io, core.api_oauth_login.stderrNotify(), null);
}

test "L2 key login: a key the check accepts is stored; a refused or unchecked one is not" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var io_runtime = @import("platform").signal.threadedIo(case.arena.allocator(), .{});
    defer io_runtime.deinit();
    const zai = Slug.lit("zai-coding-plan");

    // Refused (401): nothing is stored.
    {
        var server = try harness.MockServer.startWithStatus("{\"error\":{\"message\":\"unauthorized\"}}", 0, "HTTP/1.1 401 Unauthorized");
        defer server.stop();
        try case.checkAt(server);
        try std.testing.expectError(error.KeyRefused, runKey(&case, io_runtime.io(), "  plan-key-bad \n"));
        try std.testing.expectEqualStrings("GET /api/coding/paas/v4/models HTTP/1.1", requestLine(server.lastRequest().?));
        // Surrounding whitespace from a paste is not part of the key.
        try std.testing.expectEqualStrings("Bearer plan-key-bad", headerValue(server.lastRequest().?, "authorization").?);
        try std.testing.expect(try key_store.load(std.testing.allocator, case.root, zai) == null);
    }
    // The check could not be made (500): nothing is stored either.
    {
        var server = try harness.MockServer.startWithStatus("{}", 0, "HTTP/1.1 500 Internal Server Error");
        defer server.stop();
        try case.checkAt(server);
        try std.testing.expectError(error.KeyCheckFailed, runKey(&case, io_runtime.io(), GOOD_KEY));
        try std.testing.expect(try key_store.load(std.testing.allocator, case.root, zai) == null);
    }
    // Accepted (200): stored as the Coding Plan kind, with its page.
    {
        var server = try harness.MockServer.start(MODELS_OK, 0);
        defer server.stop();
        try case.checkAt(server);
        try runKey(&case, io_runtime.io(), GOOD_KEY);
        var stored = (try key_store.load(std.testing.allocator, case.root, zai)).?;
        defer stored.deinit();
        try std.testing.expectEqualStrings(GOOD_KEY, stored.secret);
        try std.testing.expectEqual(core.provider_credential.CredentialKind.zai_coding_plan_api_key, stored.kind);
        try std.testing.expectEqualStrings("cn-personal", stored.page.?);
    }
}

test "L2 key login: a 200 that is not the provider's answer stores nothing" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var io_runtime = @import("platform").signal.threadedIo(case.arena.allocator(), .{});
    defer io_runtime.deinit();
    // A captive portal's page, and Z.AI's own 200-with-failure shape.
    for ([_][]const u8{
        "<html><body>Sign in to the network</body></html>",
        "{\"success\":false,\"code\":401,\"msg\":\"token invalid\"}",
    }) |body| {
        var server = try harness.MockServer.start(body, 0);
        defer server.stop();
        try case.checkAt(server);
        try std.testing.expectError(error.KeyCheckFailed, runKey(&case, io_runtime.io(), GOOD_KEY));
        try std.testing.expect(try key_store.load(std.testing.allocator, case.root, Slug.lit("zai-coding-plan")) == null);
    }
}

test "L2 key login: a key never follows a redirect, from the check or any catalog GET" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();

    // The redirect goes to another host name for the same listener's address
    // family: `localhost` is not `127.0.0.1`, so std's client treats it as a
    // different domain.
    var target = try harness.MockServer.start(MODELS_OK, 0);
    defer target.stop();
    const location = try std.fmt.allocPrint(allocator, "location: http://localhost:{d}/api/coding/paas/v4/models\r\n", .{target.port});
    var redirect = try harness.MockServer.startRepeatingStatus("", "HTTP/1.1 302 Found", location);
    defer redirect.stop();
    try case.checkAt(redirect);

    // The key check stops at the redirect: the host that would answer never
    // saw the key, so its answer proves nothing.
    try std.testing.expectError(error.KeyCheckFailed, runKey(&case, io_runtime.io(), GOOD_KEY));
    try std.testing.expectEqual(@as(usize, 0), target.requestCount());
    try std.testing.expect(try key_store.load(std.testing.allocator, case.root, Slug.lit("zai-coding-plan")) == null);

    // Any catalog GET carrying a credential: std's client would re-send the
    // header to whatever host the redirect names.
    const url = try redirect.urlOwned(allocator);
    const models_url = try std.fmt.allocPrint(allocator, "{s}/api/coding/paas/v4/models", .{url[0 .. url.len - "/v1/messages".len]});
    try std.testing.expectError(error.HttpError, core.api_catalog_fetch.fetch(std.testing.allocator, io_runtime.io(), .{ .url = models_url, .bearer = GOOD_KEY }));
    try std.testing.expectEqualStrings("Bearer " ++ GOOD_KEY, headerValue(redirect.lastRequest().?, "authorization").?);
    try std.testing.expectEqual(@as(usize, 0), target.requestCount());

    // A public catalog still follows it.
    const answer = try core.api_catalog_fetch.fetch(std.testing.allocator, io_runtime.io(), .{ .url = models_url });
    defer std.testing.allocator.free(answer.body);
    const followed = target.lastRequest() orelse return error.RedirectNotFollowed;
    try std.testing.expect(headerValue(followed, "authorization") == null);
}

test "L2 key login: a stored key starts a Z.AI session and reaches its requests, and no other provider's" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    try key_store.save(std.testing.allocator, case.root, Slug.lit("zai-coding-plan"), .zai_coding_plan_api_key, GOOD_KEY, "cn-personal", 1);

    // Startup: no variable holds a key; the store answers for Z.AI.
    {
        const argv = [_][*:0]const u8{ "metacodes", "--provider", "zai-coding-plan" };
        const config = try case.config(&argv);
        const secret = (try startup.resolveProviderScopedCredential(std.testing.allocator, config, "zai-coding-plan")).secret;
        defer std.testing.allocator.free(secret);
        try std.testing.expectEqualStrings(GOOD_KEY, secret);
        // ...and not for OpenAI.
        try std.testing.expectError(error.MissingCredentials, startup.resolveProviderScopedCredential(std.testing.allocator, config, "openai"));
    }

    // A session on the Z.AI route sends it.
    var server = try harness.MockServer.start(ANTHROPIC_END_TURN_SSE, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    const argv = [_][*:0]const u8{ "metacodes", "--provider", "zai-coding-plan", "--model", "glm-5.3", "--base-url", messages_url.ptr };
    const config = try case.config(&argv);
    const secret = (try startup.resolveProviderScopedCredential(std.testing.allocator, config, "zai-coding-plan")).secret;
    defer std.testing.allocator.free(secret);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, secret);
    defer app.deinit();
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = try app.provider().sendStream(&messages, null, null, null, null, null, "");
    while (try handle.next()) |event| switch (event) {
        .text => |text| app.allocator.free(text),
        else => {},
    };
    handle.deinit();
    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("POST /v1/messages HTTP/1.1", requestLine(captured));
    try std.testing.expectEqualStrings("Bearer " ++ GOOD_KEY, headerValue(captured, "authorization").?);
}

test "L2 key login (#488): /model takes no key and does not list a provider without one; the key /login stored makes its routes applicable" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    // Any request the picker made would land here.
    var check = try harness.MockServer.start(MODELS_OK, 0);
    defer check.stop();
    try case.checkAt(check);

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const argv = [_][*:0]const u8{"metacodes"};
    const app = try App.init(std.testing.allocator, io_runtime.io(), try case.config(&argv), "metask-key");
    defer app.deinit();
    var rows = cc.repl_model_picker.Picker.RowBuffer.init(std.testing.allocator);
    defer rows.deinit();

    // No key: the plan is not listed, so typing its name finds nothing, and
    // Enter neither commits nor shows a setup. No key stage, no worker, no
    // request.
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    const picker = &ui.picker;
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    for ("zai-coding-plan") |byte| _ = picker_host.onKey(app.modelRoutes(), &ui, .{ .char = byte }, .unguarded);
    try std.testing.expectEqual(@as(usize, 0), (try picker.rows(&rows)).len);
    for ([_]picker_host.Key{ .enter, .right }) |key| {
        try std.testing.expectEqual(picker_host.Result.ignored, picker_host.onKey(app.modelRoutes(), &ui, key, .unguarded));
    }
    try std.testing.expectEqual(cc.repl_model_picker.Stage.list, picker.stage);
    try std.testing.expect(picker.setup == null);
    const env_path = try std.fs.path.join(allocator, &.{ case.root, ".env" });
    try std.testing.expectEqualStrings(env_path, picker.localConfigPath());
    try std.testing.expectEqual(@as(usize, 0), check.requestCount());
    try std.testing.expect(try key_store.load(std.testing.allocator, case.root, Slug.lit("zai-coding-plan")) == null);
    // The session stays on the route it started on.
    try std.testing.expectEqualStrings("metask-key", app.api_key);
    picker_host.close(&ui, .unguarded);

    // The key `/login zai-coding-plan` would store: the next /model lists
    // the plan, and a pick applies its route with that key.
    try key_store.save(std.testing.allocator, case.root, Slug.lit("zai-coding-plan"), .zai_coding_plan_api_key, GOOD_KEY, null, 1);
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    for ("zai-coding-plan") |byte| _ = picker_host.onKey(app.modelRoutes(), &ui, .{ .char = byte }, .unguarded);
    const configured = try picker.rows(&rows);
    try std.testing.expect(configured.len > 1);
    try std.testing.expect(picker.snapshot.offers[configured[0].heading.offer_index].provider_id.eqlText("zai-coding-plan"));
    try std.testing.expect(configured[1] == .model);
    try std.testing.expect(picker.snapshot.offers[configured[1].model.offer_index].provider_id.eqlText("zai-coding-plan"));
    // The cursor is on GLM-5.3, listed first; Enter applies its preferred
    // route, the first (cn-anthropic).
    const focused = picker.focusedOffer() orelse return error.NoFocusedOffer;
    try std.testing.expectEqualStrings("glm-5.3", focused.request_model_id);
    try std.testing.expectEqual(picker_host.Result.committed, picker_host.onKey(app.modelRoutes(), &ui, .enter, .unguarded));
    try std.testing.expectEqualStrings("glm-5.3", app.activeModel());
    try std.testing.expectEqualStrings(GOOD_KEY, app.api_key);
    // Another provider bills the session from here, and the notice says so.
    try std.testing.expect(std.mem.indexOf(u8, picker.notice(), "from now on billed to your Z.AI GLM Coding Plan account") != null);
    try std.testing.expectEqual(@as(usize, 0), check.requestCount());
}

test "L2 key login: /model lists only the region a stored key was made for; a key of unknown region keeps both" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    var check = try harness.MockServer.start(MODELS_OK, 0);
    defer check.stop();
    try case.checkAt(check);

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const argv = [_][*:0]const u8{"metacodes"};
    const app = try App.init(std.testing.allocator, io_runtime.io(), try case.config(&argv), "metask-key");
    defer app.deinit();

    const Want = struct { page: ?[]const u8, cn: bool, global: bool };
    for ([_]Want{
        .{ .page = "global-personal", .cn = false, .global = true },
        .{ .page = "cn-team", .cn = true, .global = false },
        .{ .page = null, .cn = true, .global = true },
    }) |want| {
        try key_store.save(std.testing.allocator, case.root, Slug.lit("zai-coding-plan"), .zai_coding_plan_api_key, GOOD_KEY, want.page, 1);
        var listing = try app.listModelOffers();
        defer listing.deinit(std.testing.allocator);
        var cn = false;
        var global = false;
        for (listing.page.items, listing.ready.items) |offer, ready| {
            if (!ready or !offer.provider_id.eqlText("zai-coding-plan")) continue;
            const region = offer.region orelse continue;
            if (std.mem.eql(u8, region, "cn")) cn = true;
            if (std.mem.eql(u8, region, "global")) global = true;
        }
        try std.testing.expectEqual(want.cn, cn);
        try std.testing.expectEqual(want.global, global);
    }

    try key_store.save(std.testing.allocator, case.root, Slug.lit("zai-coding-plan"), .zai_coding_plan_api_key, GOOD_KEY, "global-team", 1);
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    for ("glm-5.3") |byte| _ = picker_host.onKey(app.modelRoutes(), &ui, .{ .char = byte }, .unguarded);
    try std.testing.expectEqual(picker_host.Result.committed, picker_host.onKey(app.modelRoutes(), &ui, .enter, .unguarded));
    try std.testing.expectEqualStrings(GOOD_KEY, app.api_key);
    try std.testing.expect(std.mem.indexOf(u8, app.api_client.base_url, "z.ai") != null);
    try std.testing.expectEqual(@as(usize, 0), check.requestCount());
}

const KIMI_GLOBAL_KEY = "sk-kimi-global-test";
const KIMI_CHAT_SSE =
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

fn kimiNoteStart(allocator: std.mem.Allocator) ![]const [*:0]const u8 {
    const note = core.provider_registry.kimi.PROFILE.api_key_setup.?.note.?;
    const open = std.mem.indexOf(u8, note, "`metacodes ") orelse return error.NoStartCommand;
    const command = note[open + 1 ..];
    var words = std.mem.tokenizeScalar(u8, command[0 .. std.mem.indexOfScalar(u8, command, '`') orelse return error.NoStartCommand], ' ');
    var argv: std.ArrayList([*:0]const u8) = .empty;
    while (words.next()) |word| try argv.append(allocator, (try allocator.dupeZ(u8, word)).ptr);
    return argv.items;
}

fn kimiStart(case: *Case, io: std.Io, argv: []const [*:0]const u8) !*App {
    const arena = case.arena.allocator();
    var config = try case.config(argv);
    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(std.testing.allocator);
    defer registry.deinit();
    const outcome = try core.provider_startup.resolve(arena, &registry, .{
        .provider = config.provider_profile,
        .channel = config.provider_channel,
        .model = if (config.model_explicit) config.model else null,
        .base_url = config.base_url,
    });
    if (outcome == .failure) return error.RouteNotResolved;
    routing.applyStartupOutcome(&config, arena, outcome);
    const secret = (try startup.resolveProviderScopedCredential(arena, config, config.provider_profile.?)).secret;
    return App.init(std.testing.allocator, io, config, secret);
}

test "L2 key login (#1028): the start the Kimi key note names takes a Global key to the Global endpoint, stored or in MOONSHOT_API_KEY" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const start = try kimiNoteStart(allocator);

    try key_store.save(std.testing.allocator, case.root, Slug.lit("kimi"), .api_key, KIMI_GLOBAL_KEY, "global", 1);
    {
        const app = try kimiStart(&case, io_runtime.io(), start);
        defer app.deinit();
        try std.testing.expect(app.config.resolved_channel_id.?.eqlText("global-openai"));
        try std.testing.expectEqualStrings("https://api.moonshot.ai/v1/chat/completions", app.openai_client.?.base_url.?);
        try std.testing.expectEqualStrings(KIMI_GLOBAL_KEY, app.api_key);
    }
    {
        const bare = [_][*:0]const u8{ "metacodes", "--provider", "kimi" };
        const app = try kimiStart(&case, io_runtime.io(), &bare);
        defer app.deinit();
        try std.testing.expect(app.config.resolved_channel_id.?.eqlText("cn-openai"));
        try std.testing.expectEqualStrings("https://api.moonshot.cn/v1/chat/completions", app.openai_client.?.base_url.?);
    }

    var server = try harness.MockServer.start(KIMI_CHAT_SSE, 0);
    defer server.stop();
    const url = try server.urlOwned(allocator);
    const base = try std.fmt.allocPrintSentinel(allocator, "{s}/v1", .{url[0 .. url.len - "/v1/messages".len]}, 0);
    var mocked: std.ArrayList([*:0]const u8) = .empty;
    try mocked.appendSlice(allocator, start);
    try mocked.appendSlice(allocator, &.{ "--base-url", base.ptr });

    try std.testing.expect(try key_store.remove(std.testing.allocator, case.root, Slug.lit("kimi")));
    try case.setEnv("MOONSHOT_API_KEY", KIMI_GLOBAL_KEY);
    {
        const app = try kimiStart(&case, io_runtime.io(), start);
        defer app.deinit();
        try std.testing.expect(app.config.resolved_channel_id.?.eqlText("global-openai"));
        try std.testing.expectEqualStrings("https://api.moonshot.ai/v1/chat/completions", app.openai_client.?.base_url.?);
    }
    const app = try kimiStart(&case, io_runtime.io(), mocked.items);
    defer app.deinit();
    try std.testing.expect(app.config.resolved_channel_id.?.eqlText("global-openai"));
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = try app.provider().sendStream(&messages, null, null, null, null, null, "");
    while (try handle.next()) |event| switch (event) {
        .text, .thinking, .reasoning_item, .web_search_query => |bytes| app.allocator.free(bytes),
        else => {},
    };
    handle.deinit();
    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("POST /v1/chat/completions HTTP/1.1", requestLine(captured));
    try std.testing.expectEqualStrings("Bearer " ++ KIMI_GLOBAL_KEY, headerValue(captured, "authorization").?);
}
