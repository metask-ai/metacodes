//! L2 evidence: on the historical Metask API-key route (no `--provider`, no
//! Metask session login) the `/model` picker offers what the session's own
//! gateway answers on `/v1/models`, at the endpoint the session talks to, marks
//! the model it runs, and a pick is sent with the session's key.
//!
//! Before: the picker listed the compiled Claude inventory at the default
//! gateway whatever `--base-url` said, marked nothing, a gateway model fell
//! through to the name-only path, and a stored login key could not
//! authenticate any pick (`MissingCredentials`, then a sign-in prompt).
//!
//! Mock transport only: the gateway is a MockServer cassette answering, in
//! order, the startup `/v1/models` probe and what the case sends next. The
//! account key list is fetched only when a case opens the `/models` key menu
//! (`ensureApiKeyCatalog`), as the REPL does.

const std = @import("std");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const app_mod = @import("metacodes-runner").app_root;
const core = @import("test_core");
const ppaths = @import("platform").paths;

const picker_mod = cc.repl_model_picker;
const App = app_mod.App;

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
const ON_OFF_GATEWAY_MODELS =
    \\{"object":"list","data":[
    \\{"id":"hy4","display_name":"hy4","max_input_tokens":1048576,"max_tokens":65536,"capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"disable":{"supported":true},"efforts":[],"supported":true,"translated":true},"thinking":{"types":{"enabled":{"supported":true},"adaptive":{"supported":false}},"supported":true}}},
    \\{"id":"glm-5.3-flash","display_name":"glm-5.3-flash","max_input_tokens":1048576,"max_tokens":131072,"capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"disable":{"supported":false},"efforts":["low","high","max"],"supported":true,"translated":true},"thinking":{"types":{"enabled":{"supported":true},"adaptive":{"supported":false}},"supported":true}}}
    \\]}
;
const END_TURN_SSE =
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

/// Variables that would move the session off the stored-key API-key route,
/// stop the startup probe, or send the key-list probe elsewhere.
const route_variables = [_][*:0]const u8{
    "METACODES_NO_PROBE",
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_PROVIDER",
    "METACODE_API_KEYS_URL",
};

/// A scratch state root as HOME, the route variables cleared, everything
/// restored at the end.
const Case = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [route_variables.len + 2]EnvGuard,
    guard_count: usize,

    fn init(self: *Case) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
        for (route_variables) |name| try self.setEnv(name, null);
        try self.setEnv("HOME", (try self.arena.allocator().dupeZ(u8, self.root)).ptr);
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

    fn deinit(self: *Case) void {
        var index = self.guard_count;
        while (index > 0) {
            index -= 1;
            self.guards[index].restore();
        }
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// The config `main` hands `App.init` on the historical path: no provider
    /// named, no `--api-key`, no Metask session login.
    fn config(self: *Case, argv: []const [*:0]const u8) !core.types_mod.Config {
        var parsed = cli_args.parse(argv, self.arena.allocator());
        try std.testing.expect(parsed.parse_error == null);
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

/// The Metask offers a freshly refreshed picker snapshot holds, by wire model id.
fn metaskOffers(app: *App, buffer: [][]const u8) ![][]const u8 {
    var listing = try app.listModelOffers();
    defer listing.deinit(app.allocator);
    return metaskIds(listing.page.items, buffer);
}

fn metaskIds(offers: anytype, buffer: [][]const u8) [][]const u8 {
    var len: usize = 0;
    for (offers) |offer| {
        if (!offer.provider_id.eqlText("metask")) continue;
        buffer[len] = offer.request_model_id;
        len += 1;
    }
    return buffer[0..len];
}

fn containsModel(models: []const []const u8, wanted: []const u8) bool {
    for (models) |model| if (std.mem.eql(u8, model, wanted)) return true;
    return false;
}

/// The wire model id of the offer the picker marks current, if any.
fn currentModel(app: *App) !?[]const u8 {
    var listing = try app.listModelOffers();
    defer listing.deinit(app.allocator);
    const current = listing.current orelse return null;
    for (listing.page.items) |offer| {
        if (offer.offer_id.eql(current)) return offer.request_model_id;
    }
    return null;
}

/// Send one turn on whatever route the session is on and return what reached
/// the gateway.
fn waitUntil(app: *App, comptime done: fn (*App) bool) !void {
    var waited_ms: u32 = 0;
    while (!done(app)) : (waited_ms += 5) {
        if (waited_ms > 20_000) return error.WaitTimedOut;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

fn sendOneTurn(app: *App, server: *harness.MockServer) !harness.CapturedRequest {
    const empty: []const core.types_mod.ApiMessage = &.{};
    var response = try app.api_client.sendMessageStream(empty, null, null);
    while (true) {
        const maybe = response.next() catch break;
        const event = maybe orelse break;
        switch (event) {
            .text => |text| app.api_client.allocator.free(text),
            else => {},
        }
        if (response.done) break;
    }
    response.deinit();
    return server.lastRequest() orelse error.NoRequestCaptured;
}

test "L2 metask api-key route: the picker offers the gateway's models at the session's endpoint and marks the one in use" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{ GATEWAY_MODELS, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    try std.testing.expect(config.provider_profile == null and config.api_key == null and !config.metask_oauth_selected);

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    // Leak-checked: the route record, the kept document, and every ingest
    // arena belong to the App and its host.
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    // Exactly the gateway's models, none of the compiled Claude inventory.
    var buffer: [64][]const u8 = undefined;
    const models = try metaskOffers(app, &buffer);
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expect(containsModel(models, "glm-5.3-flash"));
    try std.testing.expect(containsModel(models, "kimi-k3"));
    var listing = try app.listModelOffers();
    defer listing.deinit(app.allocator);
    for (listing.page.items) |offer| {
        if (!offer.provider_id.eqlText("metask")) continue;
        // The endpoint the session already talks to, on its one wire.
        try std.testing.expectEqualStrings(messages_url, offer.endpoint_ref);
        try std.testing.expectEqualStrings("anthropic_messages", offer.protocol);
    }
    // The model the session runs is the marked one.
    try std.testing.expectEqualStrings("glm-5.3-flash", (try currentModel(app)).?);

    // Drive the picker the way the keyboard does: type the model, Enter.
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    cc.repl_picker_host.open(app.modelRoutes(), &ui, .unguarded);
    const picker = &ui.picker;
    for ("kimi") |byte| _ = picker.onKey(.{ .char = byte });
    try std.testing.expectEqual(picker_mod.Stage.list, picker.stage);
    const outcome = picker.onKey(.enter);
    // One wire per model: Enter on the model commits it.
    try std.testing.expect(outcome == .commit);
    const committed = try app.commitModelSelection(try app_mod.ModelRoutes.selection(outcome.commit));
    try std.testing.expect(committed == .committed);
    try std.testing.expectEqualStrings("kimi-k3", app.activeModel());

    const captured = try sendOneTurn(app, server);
    try std.testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /v1/messages "));
    // The stored login key, which no environment variable or flag carries.
    try std.testing.expectEqualStrings("Bearer " ++ SESSION_KEY, headerValue(captured, "authorization").?);
    try std.testing.expectEqualStrings("\"kimi-k3\"", captured.jsonField("model").?);

    // `/model use` resolves the same catalog. Z.AI lists glm-5.3-flash too
    // (four channels); the name means the provider the session is on.
    try std.testing.expect(cc.repl_picker_host.useSelector(app.modelRoutes(), "glm-5.3-flash") == .switched);
    try std.testing.expectEqualStrings("glm-5.3-flash", app.activeModel());
    // A name only another provider serves, on several channels, is still a
    // question rather than a guess.
    const elsewhere = cc.repl_picker_host.useSelector(app.modelRoutes(), "glm-5.3");
    try std.testing.expect(elsewhere == .ambiguous);
    try std.testing.expectEqual(@as(usize, 4), elsewhere.ambiguous.total);
}

test "L2 metask api-key route: a model the gateway only switches on and off is offered Thinking in /model, and the pick reaches the request" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{ ON_OFF_GATEWAY_MODELS, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    var buffer: [64][]const u8 = undefined;
    try std.testing.expect(containsModel(try metaskOffers(app, &buffer), "hy4"));
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    cc.repl_picker_host.open(app.modelRoutes(), &ui, .unguarded);
    const picker = &ui.picker;
    for ("hy4") |byte| _ = picker.onKey(.{ .char = byte });
    const offer = picker.focusedOffer() orelse return error.NoFocusedRoute;
    try std.testing.expectEqualStrings("hy4", offer.request_model_id);
    const spec = picker_mod.firstEnumeration(offer.controls) orelse return error.NoThinkingControl;
    try std.testing.expectEqualStrings("Thinking", spec.label);
    try std.testing.expectEqual(@as(usize, 2), spec.allowed_values.len);
    try std.testing.expect(picker.effectiveValue(spec) == null);
    _ = picker.onKey(.right);
    try std.testing.expectEqualStrings("none", picker.effectiveValue(spec).?);
    _ = picker.onKey(.right);
    try std.testing.expectEqualStrings("medium", picker.effectiveValue(spec).?);
    const outcome = picker.onKey(.enter);
    try std.testing.expect(outcome == .commit);
    try std.testing.expect(try app.commitModelSelection(try app_mod.ModelRoutes.selection(outcome.commit)) == .committed);
    try std.testing.expectEqualStrings("hy4", app.activeModel());

    const captured = try sendOneTurn(app, server);
    try std.testing.expectEqualStrings("\"hy4\"", captured.jsonField("model").?);
    try std.testing.expectEqualStrings("{\"type\":\"adaptive\"}", captured.jsonField("thinking").?);
    try std.testing.expectEqualStrings("{\"effort\":\"medium\"}", captured.jsonField("output_config").?);
}

test "L2 metask api-key route: every page of a paginated /v1/models becomes the inventory" {
    // The gateway's list is Anthropic-shaped (`has_more` + `last_id`); a
    // reader that kept only the first page dropped every model after it.
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const page_one =
        "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5.3-flash\",\"max_tokens\":131072},{\"id\":\"kimi-k3\"}]," ++
        "\"first_id\":\"glm-5.3-flash\",\"last_id\":\"kimi-k3\",\"has_more\":true}";
    const page_two = "{\"object\":\"list\",\"data\":[{\"id\":\"deepseek-v4\"}],\"last_id\":\"deepseek-v4\",\"has_more\":false}";
    const bodies = [_][]const u8{ page_one, page_two };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try std.testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(server.requestAt(0).?));
    try std.testing.expectEqualStrings("GET /v1/models?after_id=kimi-k3&limit=1000 HTTP/1.1", requestLine(server.requestAt(1).?));
    try std.testing.expectEqualStrings("Bearer " ++ SESSION_KEY, headerValue(server.requestAt(1).?, "authorization").?);

    var buffer: [64][]const u8 = undefined;
    const models = try metaskOffers(app, &buffer);
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expect(containsModel(models, "glm-5.3-flash"));
    try std.testing.expect(containsModel(models, "kimi-k3"));
    try std.testing.expect(containsModel(models, "deepseek-v4"));
    // The client catalog (limits, `/models`) holds the second page too.
    try std.testing.expectEqual(@as(usize, 3), app.api_client.catalog.entries.items.len);
}

test "L2 metask api-key route: a /models key switch replaces the inventory and its key authenticates the pick" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    // The session started on the ambient key; the user then picks another one
    // in `/models`. The picked key must win over the environment.
    try case.setEnv("METASK_API_KEY", "ambient-env-key");

    const bodies = [_][]const u8{ GATEWAY_MODELS, KEYS_BODY, DEV_MODELS, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    // A plain API key reaches the account key list only where that endpoint
    // is named (`api_keys.bearerFor`).
    const origin = app_mod.MetaskKeyRoute.gatewayOriginOf(messages_url).?;
    const keys_url = try allocator.dupeZ(u8, try std.fmt.allocPrint(allocator, "{s}/api/v1/keys?page=1&page_size=100", .{origin}));
    try case.setEnv("METACODE_API_KEYS_URL", keys_url.ptr);

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, "ambient-env-key");
    defer app.deinit();

    var buffer: [64][]const u8 = undefined;
    try std.testing.expect(containsModel(try metaskOffers(app, &buffer), "kimi-k3"));

    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    ui.enter(.{ .input = .{ .slash_catalog = .builtin } });
    cc.repl_picker_host.open(app.modelRoutes(), &ui, .unguarded);
    cc.repl_picker_host.onPaste(&ui, "dev-model", .unguarded);
    try std.testing.expect(ui.picker.focusedOffer() == null);

    // Opening the `/models` key menu loads the account's keys, off the input thread.
    const menu = app.sessionInteraction().accounts;
    const source = menu.source;
    try std.testing.expectEqualStrings("kimi-k3", source.reasoning(source.ctx, 1).model_id.?);
    menu.ensureKeys();
    try std.testing.expect(source.status(source.ctx, .keys).loading);
    try std.testing.expect(app.apiKeyCatalogLoading());
    try waitUntil(app, App.takeApiKeyCatalog);
    var dev_index: ?usize = null;
    for (app.api_key_catalog.entries.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.secret, KEY_DEV)) dev_index = index;
    }
    // The host already exists, so the re-probe has to reach it directly.
    try menu.selectKey(dev_index.?);
    var waited: u32 = 0;
    while (app.modelsRefreshRunning()) : (waited += 5) {
        if (waited > 20_000) return error.WaitTimedOut;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(cc.repl_picker_host.pollCatalogs(app.modelRoutes(), &ui, .unguarded));
    try std.testing.expectEqualStrings("dev-model", ui.picker.filter());
    try std.testing.expectEqual(@as(usize, 1), source.status(source.ctx, .models).count);
    try std.testing.expectEqualStrings("dev-model", source.reasoning(source.ctx, 0).model_id.?);
    try std.testing.expect(source.reasoning(source.ctx, 1).model_id == null);
    try std.testing.expect(std.mem.startsWith(u8, requestLine(server.requestAt(1).?), "GET /api/v1/keys?"));
    try std.testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(server.requestAt(2).?));
    try std.testing.expectEqualStrings("Bearer " ++ KEY_DEV, headerValue(server.requestAt(2).?, "authorization").?);

    // A picker left open sees the new list without being reopened.
    try std.testing.expectEqualStrings("dev-model", (ui.picker.focusedOffer() orelse return error.StalePicker).request_model_id);
    const models = metaskIds(ui.picker.snapshot.offers, &buffer);
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("dev-model", models[0]);

    try std.testing.expect(cc.repl_picker_host.useSelector(app.modelRoutes(), "dev-model") == .switched);
    const captured = try sendOneTurn(app, server);
    try std.testing.expectEqualStrings("Bearer " ++ KEY_DEV, headerValue(captured, "authorization").?);
    try std.testing.expectEqualStrings("\"dev-model\"", captured.jsonField("model").?);
}

test "L2 metask api-key route: another provider's /v1/models never becomes Metask's inventory" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{GATEWAY_MODELS};
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-4.6" };
    var config = try case.config(&argv);
    // A named non-Metask provider on the Messages wire probes the same way.
    config.provider_profile = "zai-coding-plan";
    config.resolved_provider_id = "zai-coding-plan";
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(allocator, io_runtime.io(), config, "zai-key");
    defer app.deinit();
    try std.testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(server.requestAt(0).?));

    try std.testing.expect(app.metask_key_route == null);
    var buffer: [64][]const u8 = undefined;
    const models = try metaskOffers(app, &buffer);
    try std.testing.expect(containsModel(models, "claude-sonnet-4-6"));
    try std.testing.expect(!containsModel(models, "glm-5.3-flash"));
    try std.testing.expect(!containsModel(models, "kimi-k3"));
}

test "L2 metask api-key route: a warm start offers the cached gateway models, and the background refresh replaces them" {
    // The interactive REPL answers `/v1/models` from the stored copy and
    // refreshes it on a background thread. Both answers are the route's
    // inventory: a picker fed only by the network probe showed the compiled
    // Claude list on every warm start.
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    // Only the background refresh reaches the gateway.
    const bodies = [_][]const u8{DEV_MODELS};
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    const key = core.models_cache.Key.of(messages_url, .{ .name = "authorization", .value = "Bearer " ++ SESSION_KEY });
    try core.models_cache.store(allocator, case.root, key, messages_url, GATEWAY_MODELS, core.util_time.nowUnix());

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.initWithOptions(std.testing.allocator, io_runtime.io(), config, SESSION_KEY, .{ .models_cache = true });
    defer app.deinit();

    // The stored copy is the inventory before any request has returned.
    var buffer: [64][]const u8 = undefined;
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    cc.repl_picker_host.open(app.modelRoutes(), &ui, .unguarded);
    const warm = metaskIds(ui.picker.snapshot.offers, &buffer);
    try std.testing.expectEqual(@as(usize, 2), warm.len);
    try std.testing.expect(containsModel(warm, "kimi-k3"));
    try std.testing.expectEqualStrings("glm-5.3-flash", (try currentModel(app)).?);

    const refresh = app.models_refresh orelse return error.NoRefresh;
    var waited_ms: u32 = 0;
    while (!refresh.finished()) : (waited_ms += 5) {
        if (waited_ms > 10_000) return error.RefreshTimeout;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(server.requestAt(0).?));

    // Adopted at the REPL's idle point, it reaches a picker left open.
    app.adoptModelCatalogRefresh();
    cc.repl_picker_host.keep(app.modelRoutes(), &ui, .unguarded);
    const refreshed = metaskIds(ui.picker.snapshot.offers, &buffer);
    try std.testing.expectEqual(@as(usize, 1), refreshed.len);
    try std.testing.expectEqualStrings("dev-model", refreshed[0]);
}

test "L2 metask api-key route: with no gateway answer the compiled inventory stays and the running model is marked" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    try case.setEnv("METACODES_NO_PROBE", "1");

    const argv = [_][*:0]const u8{ "metacodes", "--model", "claude-sonnet-4-6" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try std.testing.expect(app.metask_key_route != null);
    try std.testing.expect(app.metask_key_route.?.models_json == null);
    var buffer: [64][]const u8 = undefined;
    const models = try metaskOffers(app, &buffer);
    try std.testing.expectEqual(@as(usize, 6), models.len);
    try std.testing.expect(containsModel(models, "claude-opus-4-6"));
    // The default gateway's compiled offer is the route this session runs.
    try std.testing.expectEqualStrings("claude-sonnet-4-6", (try currentModel(app)).?);
}

test "L2 metask api-key route: a pick for every future session stays current when the gateway's models arrive later" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    try case.setEnv("METACODES_NO_PROBE", "1");
    try case.setEnv("DEEPSEEK_API_KEY", "fake-deepseek-key");
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const argv = [_][*:0]const u8{ "metacodes", "--model", "claude-sonnet-4-6" };

    const started_on = blk: {
        const probe = try App.init(allocator, io_runtime.io(), try case.config(&argv), SESSION_KEY);
        defer probe.deinit();
        const host = try probe.providerHost();
        break :blk (host.kernel.currentOfferId() orelse return error.NoStartupRoute).render();
    };
    var config = try case.config(&argv);
    config.selected_offer_id = &started_on;
    const app = try App.init(allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();
    const host = try app.providerHost();
    try std.testing.expect(host.kernel.currentOfferId().?.eql(try core.provider_ids.OfferId.parse(&started_on)));

    const deepseek = for (host.kernel.catalogSnapshot().items()) |*candidate| {
        if (candidate.provider_id.eqlText("deepseek") and std.mem.eql(u8, candidate.request_model_id, "deepseek-v4-pro")) break candidate;
    } else return error.OfferMissing;
    const deepseek_offer = deepseek.offer_id;
    try std.testing.expect(try app.commitModelSelection(.{
        .offer_id = deepseek.offer_id,
        .offer_revision = deepseek.offer_revision,
        .controls = .{},
        .scope = .global,
    }) == .committed);
    try std.testing.expect(host.kernel.currentOfferId().?.eql(deepseek_offer));

    const gateway = app.metask_key_route.?.gateway_origin;
    app.adoptMetaskKeyModels(try std.fmt.allocPrint(allocator, "{s}/v1/messages", .{gateway}), "{\"object\":\"list\",\"data\":[{\"id\":\"claude-sonnet-4-6\",\"max_tokens\":8192}]}");
    try std.testing.expect(host.kernel.currentOfferId().?.eql(deepseek_offer));
    try std.testing.expectEqualStrings("deepseek-v4-pro", (try currentModel(app)).?);
}

test "L2 metask api-key route: a --base-url session with no gateway answer marks no compiled offer" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    try case.setEnv("METACODES_NO_PROBE", "1");

    // The compiled offers point at the default gateway; this session talks to
    // another one, so none of them is the route it runs.
    const argv = [_][*:0]const u8{ "metacodes", "--base-url", "http://127.0.0.1:9/v1/messages", "--model", "claude-sonnet-4-6" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    var buffer: [64][]const u8 = undefined;
    try std.testing.expect(containsModel(try metaskOffers(app, &buffer), "claude-sonnet-4-6"));
    try std.testing.expect(try currentModel(app) == null);
}

test "L2 metask api-key route: a cold start waits for a /v1/models that never answers only for the startup wait" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{GATEWAY_MODELS};
    var server = try harness.MockServer.startCassetteSilentFrom(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const started = core.util_time.nowMs();
    const app = try App.initWithOptions(std.testing.allocator, io_runtime.io(), config, SESSION_KEY, .{ .models_cache = true });
    defer app.deinit();
    const waited = core.util_time.nowMs() - started;

    try std.testing.expect(waited >= core.models_cache.STARTUP_WAIT_MS - 100);
    try std.testing.expect(waited < core.models_cache.STARTUP_WAIT_MS + 3_000);
    try std.testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(server.requestAt(0).?));
    try std.testing.expect(app.modelsRefreshRunning());
    try std.testing.expectEqual(@as(usize, 0), app.api_client.catalog.entries.items.len);
}

test "L2 metask api-key route: opening the key menu returns at once while the account key list never answers" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{ GATEWAY_MODELS, KEYS_BODY };
    var server = try harness.MockServer.startCassetteSilentFrom(&bodies, 1);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    const origin = app_mod.MetaskKeyRoute.gatewayOriginOf(messages_url).?;
    const keys_url = try allocator.dupeZ(u8, try std.fmt.allocPrint(allocator, "{s}/api/v1/keys?page=1&page_size=100", .{origin}));
    try case.setEnv("METACODE_API_KEYS_URL", keys_url.ptr);

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    const started = core.util_time.nowMs();
    app.ensureApiKeyCatalog();
    try std.testing.expect(core.util_time.nowMs() - started < 1_000);
    try std.testing.expect(app.apiKeyCatalogLoading());
    try waitForRequests(server, 2);
    try std.testing.expect(std.mem.startsWith(u8, requestLine(server.requestAt(1).?), "GET /api/v1/keys?"));
    try std.testing.expect(!app.takeApiKeyCatalog());
    try std.testing.expect(app.apiKeyCatalogLoading());
    try std.testing.expectEqual(@as(usize, 0), app.api_key_catalog.entries.items.len);
}

test "L2 metask api-key route: a key pick returns at once while that key's /v1/models never answers" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{ GATEWAY_MODELS, KEYS_BODY, DEV_MODELS };
    var server = try harness.MockServer.startCassetteSilentFrom(&bodies, 2);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    const origin = app_mod.MetaskKeyRoute.gatewayOriginOf(messages_url).?;
    const keys_url = try allocator.dupeZ(u8, try std.fmt.allocPrint(allocator, "{s}/api/v1/keys?page=1&page_size=100", .{origin}));
    try case.setEnv("METACODE_API_KEYS_URL", keys_url.ptr);

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();
    app.ensureApiKeyCatalog();
    try waitUntil(app, App.takeApiKeyCatalog);

    const started = core.util_time.nowMs();
    try app.selectApiKeyForModels(1);
    try std.testing.expect(core.util_time.nowMs() - started < 1_000);
    try std.testing.expect(app.modelsRefreshRunning());
    try waitForRequests(server, 3);
    try std.testing.expectEqualStrings("Bearer " ++ KEY_DEV, headerValue(server.requestAt(2).?, "authorization").?);
    try std.testing.expect(!app.takeModelsRefresh());
}

test "L2 catalog transports: a server that accepts and never answers ends each GET at its deadline" {
    var server = try harness.MockServer.startCassetteSilentFrom(&.{ GATEWAY_MODELS, GATEWAY_MODELS, KEYS_BODY }, 0);
    defer server.stop();
    const allocator = std.testing.allocator;
    const messages_url = try server.urlOwned(allocator);
    defer allocator.free(messages_url);
    const origin = app_mod.MetaskKeyRoute.gatewayOriginOf(messages_url).?;
    const models_url = try std.fmt.allocPrint(allocator, "{s}/v1/models", .{origin});
    defer allocator.free(models_url);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const io = io_runtime.io();
    const limit_ms: u32 = 300;

    var started = core.util_time.nowMs();
    try std.testing.expectError(error.TimedOut, core.api_catalog_fetch.fetchAnswer(allocator, io, .{ .url = models_url, .bearer = SESSION_KEY, .timeout_ms = limit_ms }));
    try expectEndedNear(started, limit_ms);

    var http_client = std.http.Client{ .allocator = allocator, .io = io };
    defer http_client.deinit();
    var status: u16 = 0;
    started = core.util_time.nowMs();
    try std.testing.expectError(error.TimedOut, core.client_mod.getModelsList(allocator, &http_client, messages_url, .{ .header = .{ .name = "authorization", .value = "Bearer " ++ SESSION_KEY } }, &status, limit_ms));
    try expectEndedNear(started, limit_ms);

    started = core.util_time.nowMs();
    try std.testing.expectError(error.TimedOut, core.api_api_keys.fetchList(allocator, io, models_url, SESSION_KEY, limit_ms));
    try expectEndedNear(started, limit_ms);
}

fn expectEndedNear(started: i64, limit_ms: u32) !void {
    const waited = core.util_time.nowMs() - started;
    try std.testing.expect(waited >= limit_ms - 50);
    try std.testing.expect(waited < limit_ms + 3_000);
}

fn waitForRequests(server: *harness.MockServer, count: usize) !void {
    var waited_ms: u32 = 0;
    while (server.requestAt(count - 1) == null) : (waited_ms += 5) {
        if (waited_ms > 10_000) return error.WaitTimedOut;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

test "L2 metask api-key route: /effort takes only the levels the route declares, in the TUI and the web/daemon service alike" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{ON_OFF_GATEWAY_MODELS};
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    const levels = app.routeReasoningLevels() orelse return error.NoRouteLevels;
    try std.testing.expect(levels.eql(.initMany(&.{ .low, .high, .max })));

    const before = app.config.reasoning_effort;
    var svc = cc.session_service.SessionService.init(app.sessionCommands());
    try std.testing.expect(!svc.setReasoningEffort(.medium).ok);
    try std.testing.expectEqual(before, app.config.reasoning_effort);
    const refused = cc.session_service.configOutcome(&svc, allocator, cc.session_intent.parse("/effort medium"));
    try std.testing.expectEqual(cc.session_service.CommandOutcome.Kind.err, refused.kind);
    try std.testing.expectEqual(before, app.config.reasoning_effort);

    const accepted = cc.session_service.configOutcome(&svc, allocator, cc.session_intent.parse("/effort max"));
    try std.testing.expectEqual(cc.session_service.CommandOutcome.Kind.reasoning_changed, accepted.kind);
    try std.testing.expectEqual(core.types_mod.ReasoningEffort.max, app.config.reasoning_effort.?);
    try std.testing.expect(svc.setReasoningEffort(.low).ok);
    try std.testing.expectEqual(core.types_mod.ReasoningEffort.low, app.config.reasoning_effort.?);
}

test "L2 metask api-key route: /effort on a model that takes no level is refused, and the next request carries none" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{ GATEWAY_MODELS, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "kimi-k3" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    const levels = app.routeReasoningLevels() orelse return error.NoRouteLevels;
    try std.testing.expectEqual(@as(usize, 0), levels.count());

    var svc = cc.session_service.SessionService.init(app.sessionCommands());
    try std.testing.expect(!svc.setReasoningEffort(.high).ok);
    const refused = cc.session_service.configOutcome(&svc, allocator, cc.session_intent.parse("/effort high"));
    try std.testing.expectEqual(cc.session_service.CommandOutcome.Kind.err, refused.kind);

    const captured = try sendOneTurn(app, server);
    try std.testing.expectEqualStrings("\"kimi-k3\"", captured.jsonField("model").?);
    try std.testing.expect(captured.jsonField("thinking") == null);
    try std.testing.expect(captured.jsonField("output_config") == null);
}

test "L2 metask api-key route: /effort with no catalog entry for the route takes any level, as before" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    try case.setEnv("METACODES_NO_PROBE", "1");

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", "http://127.0.0.1:9/v1/messages", "--model", "claude-sonnet-4-6" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try std.testing.expect(app.routeReasoningLevels() == null);
    var svc = cc.session_service.SessionService.init(app.sessionCommands());
    try std.testing.expect(svc.setReasoningEffort(.high).ok);
    try std.testing.expectEqual(core.types_mod.ReasoningEffort.high, app.config.reasoning_effort.?);
}

test "L2 H6: switching to a different model clears stale effort before persisting auth.json and bindMetaskSession clears null effort" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const catalog_json =
        \\{"object":"list","data":[
        \\ {"id":"hy4-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true}}}},
        \\ {"id":"mimo-v2.6-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"medium","disable":{"supported":false}}}}
        \\]}
    ;
    const bodies = [_][]const u8{ catalog_json, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    const gateway_origin = messages_url[0 .. messages_url.len - "/v1/messages".len];

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "hy4-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try app.setReasoningEffort(.high);
    try std.testing.expectEqual(core.types_mod.ReasoningEffort.high, app.config.reasoning_effort.?);

    var svc = cc.session_service.SessionService.init(app.sessionCommands());
    const switched = svc.setModel(allocator, "mimo-v2.6-flash");
    try std.testing.expect(switched.ok);
    try std.testing.expect(app.config.reasoning_effort == null);

    var stored = try core.core_auth.loadDefault(allocator, case.root);
    defer stored.deinit(allocator);
    try std.testing.expectEqualStrings("mimo-v2.6-flash", stored.selected_model.?);
    try std.testing.expect(stored.reasoning_effort == null);

    try app.setReasoningEffort(.high);
    try std.testing.expectEqual(core.types_mod.ReasoningEffort.high, app.config.reasoning_effort.?);
    const token_json = try std.fmt.allocPrint(allocator,
        \\{{"access_token":"at-h6","refresh_token":"rt-h6","token_type":"bearer","expires_in":3600,"gateway_url":"{s}","models_url":"{s}/v1/models","scope":"read model:invoke"}}
    , .{ gateway_origin, gateway_origin });
    try core.api_provider_login.importTokenResponse(std.testing.allocator, case.root, core.provider_ids.Slug.lit("metask"), token_json, null, null);
    try app.bindMetaskSession(.{
        .gateway = gateway_origin,
        .model = "mimo-v2.6-flash",
        .effort = null,
        .models_json = catalog_json,
    });
    try std.testing.expect(app.config.reasoning_effort == null);
    try std.testing.expect(app.provider().reasoningEffort() == null);
}

fn pickerEffort(app: *App, index: usize, selected: usize) cc.repl_loop.ModelsPickerEffort {
    const catalog = app.accountCatalog();
    return cc.repl_loop.modelsPickerEffort(catalog.reasoning(catalog.ctx, index), selected);
}

test "L2 Finding 2A: refused /model use does not apply staged effort or mutate auth.json" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const catalog_json =
        \\{"object":"list","data":[
        \\ {"id":"hy4-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true}}}}
        \\]}
    ;
    const bodies = [_][]const u8{ catalog_json, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "hy4-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try app.setReasoningEffort(.high);
    app.persistLoginSelection();
    var svc = cc.session_service.SessionService.init(app.sessionCommands());
    var pending = pickerEffort(app, 0, 1);

    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use nonexistent-model", &pending);

    try std.testing.expectEqualStrings("hy4-flash", app.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);
    var stored = try core.core_auth.loadDefault(allocator, case.root);
    defer stored.deinit(allocator);
    try std.testing.expectEqualStrings("hy4-flash", stored.selected_model.?);
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), stored.reasoning_effort);

    pending = pickerEffort(app, 1, 0);
    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use deepseek-v4-pro", &pending);
    try std.testing.expectEqualStrings("hy4-flash", app.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);
    try std.testing.expectEqual(cc.repl_loop.ModelsPickerEffort.none, pending);
}

test "L2 Finding 2B: zero-choice /models pick keeps active effort intact when switch is refused or fails" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const catalog_json =
        \\{"object":"list","data":[
        \\ {"id":"hy4-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true}}}},
        \\ {"id":"mimo-v2.6-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"medium","disable":{"supported":false}}}}
        \\]}
    ;
    const bodies = [_][]const u8{ catalog_json, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "hy4-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try app.setReasoningEffort(.high);
    app.persistLoginSelection();
    var svc = cc.session_service.SessionService.init(app.sessionCommands());
    var pending = pickerEffort(app, 1, 0);
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);

    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use nonexistent-model", &pending);

    try std.testing.expectEqualStrings("hy4-flash", app.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);
    var stored = try core.core_auth.loadDefault(allocator, case.root);
    defer stored.deinit(allocator);
    try std.testing.expectEqualStrings("hy4-flash", stored.selected_model.?);
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), stored.reasoning_effort);

    pending = pickerEffort(app, 1, 0);
    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use deepseek-v4-pro", &pending);
    try std.testing.expectEqualStrings("hy4-flash", app.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);
    try std.testing.expectEqual(cc.repl_loop.ModelsPickerEffort.none, pending);
}

test "L2 Finding 2 stale flag: empty /model use consumes staged effort before returning" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const catalog_json =
        \\{"object":"list","data":[
        \\ {"id":"hy4-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true}}}}
        \\]}
    ;
    const bodies = [_][]const u8{ catalog_json, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "hy4-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try app.setReasoningEffort(.high);
    app.persistLoginSelection();
    var svc = cc.session_service.SessionService.init(app.sessionCommands());
    var pending = pickerEffort(app, 0, 1);

    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use ", &pending);
    try std.testing.expectEqual(cc.repl_loop.ModelsPickerEffort.none, pending);
    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use hy4-flash", &pending);

    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);
}

test "L2 Finding 2 confirmed switch: staged effort pick and zero-choice clear apply and persist auth.json" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const catalog_json =
        \\{"object":"list","data":[
        \\ {"id":"hy4-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true}}}},
        \\ {"id":"mimo-v2.6-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"medium","disable":{"supported":false}}}}
        \\]}
    ;
    const bodies = [_][]const u8{ catalog_json, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "hy4-flash" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, SESSION_KEY);
    defer app.deinit();

    try app.setReasoningEffort(.high);
    app.persistLoginSelection();
    var svc = cc.session_service.SessionService.init(app.sessionCommands());
    var pending = pickerEffort(app, 0, 2);
    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use hy4-flash", &pending);
    try std.testing.expectEqualStrings("hy4-flash", app.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .low), app.config.reasoning_effort);
    {
        var stored = try core.core_auth.loadDefault(allocator, case.root);
        defer stored.deinit(allocator);
        try std.testing.expectEqualStrings("hy4-flash", stored.selected_model.?);
        try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .low), stored.reasoning_effort);
    }

    pending = pickerEffort(app, 1, 0);
    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use mimo-v2.6-flash", &pending);
    try std.testing.expectEqualStrings("mimo-v2.6-flash", app.activeModel());
    try std.testing.expect(app.config.reasoning_effort == null);
    {
        var stored = try core.core_auth.loadDefault(allocator, case.root);
        defer stored.deinit(allocator);
        try std.testing.expectEqualStrings("mimo-v2.6-flash", stored.selected_model.?);
        try std.testing.expect(stored.reasoning_effort == null);
    }

    try app.api_client.catalog.loadFromModelsListJson(
        \\{"object":"list","data":[{"id":"proxy-only-model","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"disable":{"supported":true}}}}]}
    );
    pending = pickerEffort(app, 0, 2);
    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use proxy-only-model", &pending);
    try std.testing.expectEqualStrings("proxy-only-model", app.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .low), app.config.reasoning_effort);
    {
        var stored = try core.core_auth.loadDefault(allocator, case.root);
        defer stored.deinit(allocator);
        try std.testing.expectEqualStrings("proxy-only-model", stored.selected_model.?);
        try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .low), stored.reasoning_effort);
    }

    try app.api_client.catalog.loadFromModelsListJson(
        \\{"object":"list","data":[{"id":"high"},{"id":"proxy-only-model"}]}
    );
    app.model_tiers_table = try core.model_tiers.parseTableFromConfig(app.allocator,
        \\{"model_tiers":{"anthropic":{"low":{"model":"high"},"high":{"model":"proxy-only-model"}}}}
    );
    try cc.repl_loop.handleModel(app.modelRoutes(), &svc, allocator, "use low", &pending);
    try std.testing.expectEqualStrings("high", app.activeModel());
    var stored = try core.core_auth.loadDefault(allocator, case.root);
    defer stored.deinit(allocator);
    try std.testing.expectEqualStrings("high", stored.selected_model.?);
}

fn sendOneTurnWithSkills(app: *App, server: *harness.MockServer) !harness.CapturedRequest {
    const messages = [_]core.types_mod.ApiMessage{.{
        .role = .user,
        .content = &[_]core.types_mod.ApiContent{.{ .text = "verify this" }},
    }};
    const system = core.api_capability_activation.SKILLS_SECTION_MARKER ++ "\n- verify: bounded review";
    const tools = [_]core.json_mod.ToolDefinition{.{
        .name = "Skill",
        .description = "Invoke a skill",
        .input_schema = .{},
    }};
    var response = try app.api_client.sendMessageStream(&messages, system, &tools);
    defer response.deinit();
    while (true) {
        const maybe = response.next() catch break;
        const event = maybe orelse break;
        switch (event) {
            .text => |text| app.api_client.allocator.free(text),
            else => {},
        }
        if (response.done) break;
    }
    return server.lastRequest() orelse error.NoRequestCaptured;
}

test "L2 metask api-key route: App.init binds metask dialect before any /model commit for glm-5.3-flash and offline none" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    try case.setEnv("METACODES_NO_PROBE", "1");

    const bodies = [_][]const u8{ END_TURN_SSE, END_TURN_SSE, END_TURN_SSE, END_TURN_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "glm-5.3-flash" };
    const config = try case.config(&argv);
    try std.testing.expect(config.provider_profile == null and config.api_key == null and !config.metask_oauth_selected);

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, "sk-loopback-test-only");
    defer app.deinit();

    try std.testing.expectEqual(@as(?core.api_dialect.Vendor, .metask), app.config.dialect.route);
    try std.testing.expectEqual(@as(?core.api_dialect.Vendor, .metask), app.api_client.declared_dialect.route);
    try std.testing.expectEqual(@as(?core.api_dialect.Vendor, .metask), app.agent_jobs.?.dialect.route);
    try std.testing.expectEqual(@as(?core.api_dialect.Vendor, .metask), app.swarm.dialect.route);
    const abi_route = try cc.session_open.route(app.sessionRoute());
    try std.testing.expectEqualStrings("metask", abi_route.dialect.?.route.?);

    const levels = [_]core.types_mod.ReasoningEffort{ .minimal, .medium, .xhigh };
    const strict_marker = core.api_capability_activation.STRICT_SKILL_SECTION_MARKER;
    for (levels) |effort| {
        app.api_client.reasoning_effort = effort;
        const captured = try sendOneTurnWithSkills(app, server);
        var want_buf: [64]u8 = undefined;
        const want_output = try std.fmt.bufPrint(&want_buf, "{{\"effort\":\"{s}\"}}", .{effort.name()});
        try std.testing.expectEqualStrings(want_output, captured.jsonField("output_config") orelse "");
        try std.testing.expectEqualStrings("{\"type\":\"adaptive\"}", captured.jsonField("thinking") orelse "");
        try std.testing.expect(std.mem.indexOf(u8, captured.body(), strict_marker) == null);
        try std.testing.expect(captured.jsonField("tool_choice") == null);
    }

    try std.testing.expectEqual(@as(usize, 0), app.api_client.catalog.entries.items.len);
    app.api_client.reasoning_effort = .none;
    const disabled = try sendOneTurnWithSkills(app, server);
    try std.testing.expectEqualStrings("{\"type\":\"disabled\"}", disabled.jsonField("thinking") orelse "");
    try std.testing.expect(disabled.jsonField("output_config") == null);
    try std.testing.expect(std.mem.indexOf(u8, disabled.body(), strict_marker) == null);
}

test "L2 metask api-key route: App.initWithOptions does not bind metask dialect for unbound, named non-Metask, or non-Messages routes" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    try case.setEnv("METACODES_NO_PROBE", "1");

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();

    const unbound_argv = [_][*:0]const u8{ "metacodes", "--base-url", "http://127.0.0.1:9/v1/messages", "--model", "glm-5.3-flash" };
    const unbound_cfg = try case.config(&unbound_argv);
    const unbound_app = try App.initWithOptions(std.testing.allocator, io_runtime.io(), unbound_cfg, "", .{ .route_state = .{ .unbound = .nothing_configured } });
    defer unbound_app.deinit();
    try std.testing.expect(unbound_app.config.dialect.bound() == null);
    try std.testing.expect(unbound_app.api_client.declared_dialect.bound() == null);
    unbound_app.config.auth_scheme = .{ .api_key_header = "x" ** 250 };
    const placeholder = try cc.session_open.route(unbound_app.sessionRoute());
    try std.testing.expectEqualStrings("unbound", placeholder.model);
    try std.testing.expectEqualStrings("none", placeholder.api_key);
    try std.testing.expect(placeholder.auth_scheme.text() == null and placeholder.dialect == null);

    var zai_cfg = try case.config(&unbound_argv);
    zai_cfg.provider_profile = "zai-coding-plan";
    zai_cfg.resolved_provider_id = "zai-coding-plan";
    const zai_app = try App.init(std.testing.allocator, io_runtime.io(), zai_cfg, "sk-loopback-test-only");
    defer zai_app.deinit();
    try std.testing.expect(zai_app.config.dialect.bound() == null);
    try std.testing.expect(zai_app.api_client.declared_dialect.bound() == null);

    const custom_argv = [_][*:0]const u8{ "metacodes", "--base-url", "http://127.0.0.1:9/custom", "--model", "glm-5.3-flash" };
    const custom_cfg = try case.config(&custom_argv);
    const custom_app = try App.init(std.testing.allocator, io_runtime.io(), custom_cfg, "sk-loopback-test-only");
    defer custom_app.deinit();
    try std.testing.expect(custom_app.config.dialect.bound() == null);
    try std.testing.expect(custom_app.api_client.declared_dialect.bound() == null);
}

const CONFORMANCE_TABLE2_MODELS =
    \\{"object":"list","data":[
    \\ {"id":"hy4-flash","max_input_tokens":1048576,"max_tokens":65536,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":true,"efforts":["minimal","low","medium","high","xhigh","max"],"default_effort":"high","disable":{"supported":true,"status":"supported"}}}},
    \\ {"id":"glm-5.3-flash","max_input_tokens":1048576,"max_tokens":131072,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":true,"efforts":["low","high","max"],"default_effort":"max","disable":{"supported":false,"status":"unsupported"}}}},
    \\ {"id":"mimo-v2.6-flash","max_input_tokens":1048576,"max_tokens":65536,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"medium","disable":{"supported":false}}}},
    \\ {"id":"minimax-untranslated","max_input_tokens":1048576,"max_tokens":65536,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":false,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true}}}},
    \\ {"id":"gemini-3.8-flash","max_input_tokens":1048576,"max_tokens":65536,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}}}}
    \\]}
;

const OPENAI_END_TURN_SSE_T2 =
    "data: {\"id\":\"chatcmpl_1\",\"object\":\"chat.completion.chunk\",\"model\":\"x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl_1\",\"object\":\"chat.completion.chunk\",\"model\":\"x\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn writeAuthJson(case: *Case, json_body: []const u8) !void {
    try case.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = json_body });
}

fn sendProviderTurn(app: *App, server: *harness.MockServer) !harness.CapturedRequest {
    const messages = [_]core.types_mod.ApiMessage{.{
        .role = .user,
        .content = &[_]core.types_mod.ApiContent{.{ .text = "ping" }},
    }};
    var resp = try app.provider().sendStream(&messages, null, null, null, null, null, "");
    defer resp.deinit();
    while (true) {
        const maybe = resp.next() catch break;
        const event = maybe orelse break;
        switch (event) {
            .text => |t| app.allocator.free(t),
            .done => break,
            else => {},
        }
    }
    return server.lastRequest() orelse error.NoRequestCaptured;
}

test "L2 Metask conformance Table 2: applyStoredLoginSelection does not bleed effort across explicit --model and suppresses legacy C5/C7" {
    const routing = @import("metacodes-runner").routing;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const stored_cases = [_]struct {
        auth_json: []const u8,
        explicit_model: ?[*:0]const u8,
        want_thinking: ?[]const u8,
        want_output: ?[]const u8,
    }{
        .{ .auth_json = "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"none\"}", .explicit_model = "glm-5.3-flash", .want_thinking = null, .want_output = null },
        .{ .auth_json = "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"xhigh\"}", .explicit_model = "glm-5.3-flash", .want_thinking = null, .want_output = null },
        .{ .auth_json = "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"none\"}", .explicit_model = "gemini-3.8-flash", .want_thinking = null, .want_output = null },
        .{ .auth_json = "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"none\"}", .explicit_model = "hy4-flash", .want_thinking = "{\"type\":\"disabled\"}", .want_output = null },
        .{ .auth_json = "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"xhigh\"}", .explicit_model = "hy4-flash", .want_thinking = "{\"type\":\"adaptive\"}", .want_output = "{\"effort\":\"xhigh\"}" },
        .{ .auth_json = "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"none\"}", .explicit_model = null, .want_thinking = "{\"type\":\"disabled\"}", .want_output = null },
        .{ .auth_json = "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"xhigh\"}", .explicit_model = null, .want_thinking = "{\"type\":\"adaptive\"}", .want_output = "{\"effort\":\"xhigh\"}" },
        .{ .auth_json = "{\"selected_model\":\"mimo-v2.6-flash\",\"reasoning_effort\":\"none\"}", .explicit_model = null, .want_thinking = null, .want_output = null },
        .{ .auth_json = "{\"selected_model\":\"minimax-untranslated\",\"reasoning_effort\":\"none\"}", .explicit_model = null, .want_thinking = null, .want_output = null },
    };

    var bodies: [stored_cases.len * 2][]const u8 = undefined;
    for (0..stored_cases.len) |i| {
        bodies[i * 2] = CONFORMANCE_TABLE2_MODELS;
        bodies[i * 2 + 1] = END_TURN_SSE;
    }
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();

    for (stored_cases) |sc| {
        try writeAuthJson(&case, sc.auth_json);
        var cfg = if (sc.explicit_model) |model_z|
            try case.config(&.{ "metacodes", "--base-url", messages_url.ptr, "--model", model_z })
        else
            try case.config(&.{ "metacodes", "--base-url", messages_url.ptr });
        try routing.applyStoredLoginSelection(allocator, &cfg);
        const app = try App.init(std.testing.allocator, io_runtime.io(), cfg, "sk-loopback-test-only");
        defer app.deinit();
        const req = try sendOneTurnWithSkills(app, server);
        if (sc.want_thinking) |want| {
            try std.testing.expectEqualStrings(want, req.jsonField("thinking") orelse "");
        } else {
            try std.testing.expect(req.jsonField("thinking") == null);
        }
        if (sc.want_output) |want| {
            try std.testing.expectEqualStrings(want, req.jsonField("output_config") orelse "");
        } else {
            try std.testing.expect(req.jsonField("output_config") == null);
        }
        try std.testing.expect(std.mem.indexOf(u8, req.body(), core.api_capability_activation.STRICT_SKILL_SECTION_MARKER) == null);
    }
}

test "L2 Metask conformance Table 2 + S1-A: E1 to E2 lazy openai_client syncs catalog and switch without effort clears reasoning" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{
        CONFORMANCE_TABLE2_MODELS,
        END_TURN_SSE,
        END_TURN_SSE,
        OPENAI_END_TURN_SSE_T2,
        OPENAI_END_TURN_SSE_T2,
        OPENAI_END_TURN_SSE_T2,
    };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    const origin = app_mod.MetaskKeyRoute.gatewayOriginOf(messages_url).?;

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", messages_url.ptr, "--model", "hy4-flash" };
    const cfg = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), cfg, "sk-loopback-test-only");
    defer app.deinit();

    const host = try app.providerHost();
    try host.ingestMetask(origin, CONFORMANCE_TABLE2_MODELS, .messages_and_chat);

    const findOffer = struct {
        fn find(h: anytype, model_id: []const u8, protocol: []const u8) !@TypeOf(h.kernel.catalogSnapshot().items()[0]) {
            for (h.kernel.catalogSnapshot().items()) |offer| {
                if (offer.provider_id.eqlText("metask") and
                    std.mem.eql(u8, offer.request_model_id, model_id) and
                    std.mem.eql(u8, offer.protocol, protocol))
                {
                    return offer;
                }
            }
            return error.OfferNotFound;
        }
    }.find;

    try app.setReasoningEffort(.low);
    const c2_msg = try findOffer(host, "glm-5.3-flash", "anthropic_messages");
    try std.testing.expect(try app.commitModelSelection(.{ .offer_id = c2_msg.offer_id, .offer_revision = c2_msg.offer_revision, .controls = .{}, .scope = .session }) == .committed);
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, null), app.config.reasoning_effort);
    const s1a_from_low = try sendOneTurnWithSkills(app, server);
    try std.testing.expect(s1a_from_low.jsonField("thinking") == null);
    try std.testing.expect(s1a_from_low.jsonField("output_config") == null);

    try app.setReasoningEffort(.none);
    const c1_msg = try findOffer(host, "hy4-flash", "anthropic_messages");
    try std.testing.expect(try app.commitModelSelection(.{ .offer_id = c1_msg.offer_id, .offer_revision = c1_msg.offer_revision, .controls = .{}, .scope = .session }) == .committed);
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, null), app.config.reasoning_effort);
    const s1a_from_none = try sendOneTurnWithSkills(app, server);
    try std.testing.expect(s1a_from_none.jsonField("thinking") == null);
    try std.testing.expect(s1a_from_none.jsonField("output_config") == null);

    try std.testing.expect(app.openai_client == null);
    const c2_chat = try findOffer(host, "glm-5.3-flash", "openai_chat");
    try std.testing.expect(try app.commitModelSelection(.{ .offer_id = c2_chat.offer_id, .offer_revision = c2_chat.offer_revision, .controls = .{}, .scope = .session }) == .committed);
    try app.setReasoningEffort(.high);
    const chat_c2 = try sendProviderTurn(app, server);
    try std.testing.expectEqualStrings("\"high\"", chat_c2.jsonField("reasoning_effort") orelse "");

    const c7_chat = try findOffer(host, "minimax-untranslated", "openai_chat");
    try std.testing.expect(try app.commitModelSelection(.{ .offer_id = c7_chat.offer_id, .offer_revision = c7_chat.offer_revision, .controls = .{}, .scope = .session }) == .committed);
    try app.setReasoningEffort(.high);
    const chat_c7 = try sendProviderTurn(app, server);
    try std.testing.expect(chat_c7.jsonField("reasoning_effort") == null);

    const c8_chat = try findOffer(host, "gemini-3.8-flash", "openai_chat");
    try std.testing.expect(try app.commitModelSelection(.{ .offer_id = c8_chat.offer_id, .offer_revision = c8_chat.offer_revision, .controls = .{}, .scope = .session }) == .committed);
    try app.setReasoningEffort(.high);
    const chat_c8 = try sendProviderTurn(app, server);
    try std.testing.expect(chat_c8.jsonField("reasoning_effort") == null);
}

test "L2 H4: Metask API-key -p on /v1/chat/completions probes catalog, suppresses C5-C8, formats C1, and preserves offline S4 pass-through" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();

    const bodies = [_][]const u8{
        CONFORMANCE_TABLE2_MODELS,
        OPENAI_END_TURN_SSE_T2,
        OPENAI_END_TURN_SSE_T2,
        OPENAI_END_TURN_SSE_T2,
        OPENAI_END_TURN_SSE_T2,
        OPENAI_END_TURN_SSE_T2,
    };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const messages_url = try allocator.dupeZ(u8, try server.urlOwned(allocator));
    const origin = app_mod.MetaskKeyRoute.gatewayOriginOf(messages_url).?;
    const chat_url = try std.fmt.allocPrintSentinel(allocator, "{s}/v1/chat/completions", .{origin}, 0);

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", chat_url.ptr, "--model", "mimo-v2.6-flash" };
    var cfg = try case.config(&argv);
    cfg.provider_kind = .openai;
    cfg.provider_profile = "metask";
    cfg.dialect = .{ .route = .metask };
    cfg.reasoning_effort = .high;
    try std.testing.expect(!cfg.metask_oauth_selected);

    const app = try App.init(std.testing.allocator, io_runtime.io(), cfg, "sk-loopback-test-only");
    defer app.deinit();

    try std.testing.expect(app.openai_client != null);
    try std.testing.expect(app.openai_client.?.catalog != null);
    try std.testing.expect(app.openai_client.?.catalog.?.entries.items.len > 0);

    const chat_forbidden = [_][]const u8{ "reasoning", "thinking", "enable_thinking", "reasoning_split", "chat_template_kwargs", "clear_thinking" };

    const c5_req = try sendProviderTurn(app, server);
    try std.testing.expect(c5_req.jsonField("reasoning_effort") == null);
    for (chat_forbidden) |key| try std.testing.expect(c5_req.jsonField(key) == null);

    try app.switchModel("minimax-untranslated");
    try app.setReasoningEffort(.high);
    const c7_req = try sendProviderTurn(app, server);
    try std.testing.expect(c7_req.jsonField("reasoning_effort") == null);
    for (chat_forbidden) |key| try std.testing.expect(c7_req.jsonField(key) == null);

    try app.switchModel("gemini-3.8-flash");
    try app.setReasoningEffort(.none);
    const c8_req = try sendProviderTurn(app, server);
    try std.testing.expect(c8_req.jsonField("reasoning_effort") == null);
    for (chat_forbidden) |key| try std.testing.expect(c8_req.jsonField(key) == null);

    try app.switchModel("hy4-flash");
    try app.setReasoningEffort(.xhigh);
    const c1_xhigh = try sendProviderTurn(app, server);
    try std.testing.expectEqualStrings("\"xhigh\"", c1_xhigh.jsonField("reasoning_effort") orelse "");

    try app.setReasoningEffort(.none);
    const c1_none = try sendProviderTurn(app, server);
    try std.testing.expectEqualStrings("\"none\"", c1_none.jsonField("reasoning_effort") orelse "");

    try case.setEnv("METACODES_NO_PROBE", "1");
    const offline_bodies = [_][]const u8{OPENAI_END_TURN_SSE_T2};
    var offline_server = try harness.MockServer.startCassette(&offline_bodies, 0);
    defer offline_server.stop();
    const offline_msg_url = try allocator.dupeZ(u8, try offline_server.urlOwned(allocator));
    const offline_origin = app_mod.MetaskKeyRoute.gatewayOriginOf(offline_msg_url).?;
    const offline_chat_url = try std.fmt.allocPrintSentinel(allocator, "{s}/v1/chat/completions", .{offline_origin}, 0);

    const offline_argv = [_][*:0]const u8{ "metacodes", "--base-url", offline_chat_url.ptr, "--model", "mimo-v2.6-flash" };
    var offline_cfg = try case.config(&offline_argv);
    offline_cfg.provider_kind = .openai;
    offline_cfg.provider_profile = "metask";
    offline_cfg.dialect = .{ .route = .metask };
    offline_cfg.reasoning_effort = .high;

    const offline_app = try App.init(std.testing.allocator, io_runtime.io(), offline_cfg, "sk-loopback-test-only");
    defer offline_app.deinit();
    try std.testing.expect(offline_app.openai_client.?.catalog == null);
    const s4_req = try sendProviderTurn(offline_app, offline_server);
    try std.testing.expectEqualStrings("\"high\"", s4_req.jsonField("reasoning_effort") orelse "");
}
