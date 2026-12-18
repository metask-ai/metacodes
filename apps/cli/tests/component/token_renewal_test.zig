const std = @import("std");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const hosted_run = @import("../helpers/hosted_run.zig");
const core = @import("test_core");
const ppaths = @import("platform").paths;
const net = @import("platform").net;

const App = @import("metacodes-runner").app_root.App;
const Slug = core.provider_ids.Slug;
const ui_request = core.ui_request;
const REFRESH_MARGIN_SECONDS = core.provider_oauth.REFRESH_MARGIN_SECONDS;

const ACCESS_1 = "fake-renewal-access-0001";
const ACCESS_2 = "fake-renewal-access-0002";
const REFRESH_1 = "fake-renewal-refresh-0001";
const REFRESH_2 = "fake-renewal-refresh-0002";
const RELAY_KEY = "fake-renewal-relay-key-0003";

const TOKEN_ANSWER = "{\"access_token\":\"" ++ ACCESS_2 ++ "\",\"refresh_token\":\"" ++ REFRESH_2 ++ "\",\"token_type\":\"Bearer\",\"expires_in\":3600}";
const GATEWAY_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5.3-flash\",\"display_name\":\"glm-5.3-flash\",\"max_tokens\":8192}]}";
const TOKEN_UNAVAILABLE = "{\"error\":\"temporarily_unavailable\"}";
const TOKEN_EXPIRED_BODY = "{\"error\":{\"code\":\"token_expired\",\"message\":\"expired\"}}";

const MESSAGES_FINAL =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const CHAT_FINAL =
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"done\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

const cleared_variables = [_][*:0]const u8{
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METASK_SITE_URL",
    "METACODES_PROVIDER",
    "METACODES_CONFIG_FILE",
    "METACODES_AUTH_FILE",
    "METACODES_OAUTH_DIR",
    "METACODE_API_KEYS_URL",
    "RELAY_TOKEN",
    "CODEX_HOME",
};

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

const Wire = enum { messages, chat_completions };

const Case = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [cleared_variables.len + 4]EnvGuard,
    guard_count: usize,
    io_runtime: std.Io.Threaded,

    fn init(self: *Case) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
        for (cleared_variables) |name| try self.setEnv(name, null);
        try self.setEnv("HOME", (try self.arena.allocator().dupeZ(u8, self.root)).ptr);
        try self.setEnv("METACODES_KG_AUTOSTART", "0");
        try self.setEnv("METACODES_NO_PROBE", "1");
        try self.writeConfig("{}");
        self.io_runtime = @import("platform").signal.threadedIo(self.arena.allocator(), .{});
    }

    fn writeConfig(self: *Case, config_json: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = config_json });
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
        self.io_runtime.deinit();
        var index = self.guard_count;
        while (index > 0) {
            index -= 1;
            self.guards[index].restore();
        }
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn io(self: *Case) std.Io {
        return self.io_runtime.io();
    }

    fn config(self: *Case, argv: []const [*:0]const u8) !core.types_mod.Config {
        var parsed = cli_args.parse(argv, self.arena.allocator());
        try std.testing.expect(parsed.parse_error == null);
        parsed.state_root = self.root;
        return parsed;
    }

    fn storeOAuthLogin(self: *Case, provider: []const u8, outcome: core.provider_oauth.RefreshOutcome) !void {
        var session = try core.provider_oauth.Session.initHome(std.testing.allocator, self.root, try Slug.parse(provider));
        defer session.deinit();
        try session.importOutcome(outcome, core.util_time.nowUnix());
    }

    fn metaskApp(self: *Case, server: *harness.MockServer, wire: Wire) !*App {
        return self.metaskAppWithSite(server, server, wire);
    }

    fn metaskAppWithSite(self: *Case, server: *harness.MockServer, site: *harness.MockServer, wire: Wire) !*App {
        const a = self.arena.allocator();
        const origin = try originOf(a, server);
        try self.setEnv("METASK_SITE_URL", (try a.dupeZ(u8, try originOf(a, site))).ptr);
        try self.storeOAuthLogin("metask", .{
            .access_token = ACCESS_1,
            .refresh_token = REFRESH_1,
            .expires_in_seconds = 3600,
            .gateway_url = origin,
        });
        var route_config = try self.config(&.{ "metacodes", "--provider", "metask", "--permission", "default" });
        route_config.metask_oauth_selected = true;
        route_config.resolved_provider_id = "metask";
        route_config.model = "glm-5.3-flash";
        route_config.model_explicit = true;
        switch (wire) {
            .messages => route_config.base_url = try std.fmt.allocPrint(a, "{s}/v1/messages", .{origin}),
            .chat_completions => {
                route_config.provider_kind = .openai;
                route_config.openai_protocol = .chat_completions;
                route_config.base_url = try std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{origin});
            },
        }
        return App.init(std.testing.allocator, self.io(), route_config, ACCESS_1);
    }

    fn toolCall(self: *Case, wire: Wire) ![]const u8 {
        const a = self.arena.allocator();
        const marker = try std.fs.path.join(a, &.{ self.root, "renewal-marker" });
        const command = try std.fmt.allocPrint(a, "touch {s}", .{marker});
        const arguments = try std.fmt.allocPrint(a, "{{\"command\":\"{s}\",\"description\":\"x\"}}", .{try jsonEscaped(a, command)});
        return self.toolUse(wire, "touch", "Bash", arguments);
    }

    fn toolUse(self: *Case, wire: Wire, id: []const u8, name: []const u8, arguments: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        const embedded = try jsonEscaped(a, arguments);
        return switch (wire) {
            .messages => std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
                "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
                "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{s}\"}}}}\n\n" ++
                "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
                "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
                "data: {{\"type\":\"message_stop\"}}\n\n", .{ id, name, embedded }),
            .chat_completions => std.fmt.allocPrint(a, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"tool_calls\":[{{\"index\":0,\"id\":\"call_{s}\",\"type\":\"function\",\"function\":{{\"name\":\"{s}\",\"arguments\":\"{s}\"}}}}]}},\"finish_reason\":null}}]}}\n\n" ++
                "data: {{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}],\"usage\":{{\"prompt_tokens\":1,\"completion_tokens\":1}}}}\n\n" ++
                "data: [DONE]\n\n", .{ id, name, embedded }),
        };
    }
};

fn jsonEscaped(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |byte| switch (byte) {
        '\\', '"' => {
            try out.append(allocator, '\\');
            try out.append(allocator, byte);
        },
        else => try out.append(allocator, byte),
    };
    return out.items;
}

fn originOf(allocator: std.mem.Allocator, server: *harness.MockServer) ![]u8 {
    const url = try server.urlOwned(allocator);
    return url[0 .. url.len - "/v1/messages".len];
}

fn requestLine(server: *harness.MockServer, index: usize) []const u8 {
    const captured = server.requestAt(index) orelse return "";
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn bearer(server: *harness.MockServer, index: usize) []const u8 {
    const captured = server.requestAt(index) orelse return "";
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "authorization")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " ");
        if (!std.mem.startsWith(u8, value, "Bearer ")) return "";
        return value["Bearer ".len..];
    }
    return "";
}

fn expectRequest(server: *harness.MockServer, index: usize, path: []const u8, token: ?[]const u8) !void {
    const line = requestLine(server, index);
    errdefer std.debug.print("request {d}: {s}\n", .{ index, line });
    try std.testing.expect(std.mem.startsWith(u8, line, "POST "));
    try std.testing.expect(std.mem.startsWith(u8, line["POST ".len..], path));
    if (token) |expected| try std.testing.expectEqualStrings(expected, bearer(server, index));
}

fn expectCatalogFetch(server: *harness.MockServer, index: usize) !void {
    const line = requestLine(server, index);
    errdefer std.debug.print("request {d}: {s}\n", .{ index, line });
    try std.testing.expect(std.mem.startsWith(u8, line, "GET /v1/models"));
}

fn expectTokenRequest(server: *harness.MockServer, index: usize, path: []const u8, refresh_token: []const u8) !void {
    try expectRequest(server, index, path, null);
    const body = server.requestAt(index).?.body();
    try std.testing.expect(std.mem.indexOf(u8, body, refresh_token) != null);
}

fn expectNoTokenSent(server: *harness.MockServer, secret: []const u8) !void {
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.indexOf(u8, captured.raw, secret) != null) {
            std.debug.print("request {d} carried a credential it must not: {s}\n", .{ index, requestLine(server, index) });
            return error.CredentialSent;
        }
    }
}

fn messagesPath(wire: Wire) []const u8 {
    return switch (wire) {
        .messages => "/v1/messages",
        .chat_completions => "/v1/chat/completions",
    };
}

fn finalAnswer(wire: Wire) []const u8 {
    return switch (wire) {
        .messages => MESSAGES_FINAL,
        .chat_completions => CHAT_FINAL,
    };
}

const PermissionWait = struct {
    app: *App,
    seconds_left_after: ?i64,
    asked: usize = 0,

    fn request(
        raw: *anyopaque,
        _: ui_request.SessionId,
        _: std.mem.Allocator,
        req: *const ui_request.UiRequest,
        out: *ui_request.UiResponse,
    ) anyerror!ui_request.RequestOutcome {
        const self: *PermissionWait = @ptrCast(@alignCast(raw));
        if (req.* != .permission) return .unavailable;
        self.asked += 1;
        if (self.seconds_left_after) |seconds_left| leaveSecondsOnToken(self.app, seconds_left);
        out.* = .{ .permission = .deny_once };
        return .answered;
    }

    fn requester(self: *PermissionWait) ui_request.UiRequester {
        return .{ .ctx = @ptrCast(self), .requestFn = request };
    }
};

fn leaveSecondsOnToken(app: *App, seconds_left: i64) void {
    const session = &app.oauth_session.?;
    session.mutex.lock();
    defer session.mutex.unlock();
    session.tokens.?.expires_at = core.util_time.nowUnix() + seconds_left;
}

const RunOutcome = struct {
    stop_reason: core.agent_loop.StopReason,
    failure: ?core.api_model_error.Detail,
};

fn runOneTurn(app: *App, wait: *PermissionWait) !RunOutcome {
    try app.conversation.appendText(.user, "touch the marker");
    var options = hosted_run.buildRunOptions(app, null);
    options.max_turns = 4;
    options.ui_requester = wait.requester();
    var failure: ?core.api_model_error.Detail = null;
    options.model_error_out = &failure;
    app.permission_ctx.ui_requester = wait.requester();
    defer app.permission_ctx.ui_requester = null;
    var render = core.writer_backend.WriterBackend.initNull();
    const backend = render.backend();
    const result = try core.agent_loop.run(
        &app.conversation,
        app.provider(),
        app.tool_defs,
        &app.permission_ctx,
        options,
        &backend,
        app.allocator,
    );
    return .{ .stop_reason = result.stop_reason, .failure = failure };
}

fn expectRenewedBeforeSecondRequest(wire: Wire) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, try case.toolCall(wire), TOKEN_ANSWER, finalAnswer(wire) }, 0);
    defer server.stop();
    const app = try case.metaskApp(server, wire);
    defer app.deinit();

    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS - 30 };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), wait.asked);
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    try expectCatalogFetch(server, 0);
    try expectRequest(server, 1, messagesPath(wire), ACCESS_1);
    try expectTokenRequest(server, 2, "/api/oauth/token", REFRESH_1);
    try expectRequest(server, 3, messagesPath(wire), ACCESS_2);
    try std.testing.expectEqualStrings(ACCESS_2, app.oauth_session.?.tokens.?.access_token);
}

test "L2 token renewal: a Messages request after the token crossed the refresh margin mid-Run is sent with a renewed token" {
    try expectRenewedBeforeSecondRequest(.messages);
}

test "L2 token renewal: a Chat Completions request after the token crossed the refresh margin mid-Run is sent with a renewed token" {
    try expectRenewedBeforeSecondRequest(.chat_completions);
}

fn expectNoRenewalWhileFresh(wire: Wire) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, try case.toolCall(wire), finalAnswer(wire) }, 0);
    defer server.stop();
    const app = try case.metaskApp(server, wire);
    defer app.deinit();

    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS + 30 };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), wait.asked);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try expectCatalogFetch(server, 0);
    try expectRequest(server, 1, messagesPath(wire), ACCESS_1);
    try expectRequest(server, 2, messagesPath(wire), ACCESS_1);
}

test "L2 token renewal: a Messages request with a token outside the refresh margin goes out without a token request" {
    try expectNoRenewalWhileFresh(.messages);
}

test "L2 token renewal: a Chat Completions request with a token outside the refresh margin goes out without a token request" {
    try expectNoRenewalWhileFresh(.chat_completions);
}

test "L2 token renewal: a failed renewal sends the current token, and the gateway's token_expired takes the 401 refresh path as before" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, try case.toolCall(.messages), TOKEN_UNAVAILABLE, TOKEN_EXPIRED_BODY, TOKEN_UNAVAILABLE },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 503 Service Unavailable", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 503 Service Unavailable" },
    );
    defer server.stop();
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();

    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS - 30 };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.api_error, outcome.stop_reason);
    try std.testing.expectEqual(core.api_model_error.Category.authentication, outcome.failure.?.category);
    try std.testing.expectEqual(@as(usize, 5), server.requestCount());
    try expectCatalogFetch(server, 0);
    try expectRequest(server, 1, "/v1/messages", ACCESS_1);
    try expectTokenRequest(server, 2, "/api/oauth/token", REFRESH_1);
    try expectRequest(server, 3, "/v1/messages", ACCESS_1);
    try expectTokenRequest(server, 4, "/api/oauth/token", REFRESH_1);
    try std.testing.expectEqualStrings(ACCESS_1, app.oauth_session.?.tokens.?.access_token);
}

test "L2 token renewal: after another process signs Metask in to another gateway, neither a failed pick, the turn-boundary refresh, the pre-send renewal nor the 401 refresh puts that sign-in's bearer on this route" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, TOKEN_EXPIRED_BODY, TOKEN_EXPIRED_BODY, TOKEN_EXPIRED_BODY },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 401 Unauthorized" },
    );
    defer server.stop();
    var relogged = try harness.MockServer.start(MESSAGES_FINAL, 0);
    defer relogged.stop();
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();
    const relogged_origin = try originOf(case.arena.allocator(), relogged);
    try case.storeOAuthLogin("metask", .{
        .access_token = ACCESS_2,
        .refresh_token = REFRESH_2,
        .expires_in_seconds = 3600,
        .gateway_url = relogged_origin,
    });

    const host = try app.providerHost();
    const codex = for (host.kernel.catalogSnapshot().items()) |*candidate| {
        if (candidate.provider_id.eqlText("chatgpt-codex")) break candidate;
    } else return error.NoOAuthProviderOffer;
    try std.testing.expect(std.meta.isError(app.commitModelSelection(.{
        .offer_id = codex.offer_id,
        .offer_revision = codex.offer_revision,
        .controls = .{},
        .scope = .session,
    })));
    _ = app.refreshRouteCredential() catch false;
    try std.testing.expectEqualStrings(ACCESS_1, app.api_key);

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    _ = try runOneTurn(app, &wait);
    try std.testing.expect(server.requestCount() >= 2);
    try expectCatalogFetch(server, 0);
    try expectRequest(server, 1, "/v1/messages", ACCESS_1);
    try expectNoTokenSent(server, ACCESS_2);
    try expectNoTokenSent(server, REFRESH_2);
    try std.testing.expectEqual(@as(usize, 0), relogged.requestCount());
}

test "L2 token renewal: a failed renewal leaves a token the gateway still accepts in use" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, try case.toolCall(.messages), TOKEN_UNAVAILABLE, MESSAGES_FINAL },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 503 Service Unavailable", "HTTP/1.1 200 OK" },
    );
    defer server.stop();
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();

    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS - 30 };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    try expectCatalogFetch(server, 0);
    try expectRequest(server, 1, "/v1/messages", ACCESS_1);
    try expectTokenRequest(server, 2, "/api/oauth/token", REFRESH_1);
    try expectRequest(server, 3, "/v1/messages", ACCESS_1);
}

test "L2 token renewal: a credential the client carries that is not the sign-in's token is never swapped for it" {
    const picked_key = "fake-renewal-picked-key-0004";
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, try case.toolCall(.messages), MESSAGES_FINAL, TOKEN_ANSWER }, 0);
    defer server.stop();
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();
    try std.testing.expect(app.oauth_renewal_route.load(.acquire) != null);
    app.api_client.credential = .{ .fixed = picked_key };
    leaveSecondsOnToken(app, REFRESH_MARGIN_SECONDS - 30);

    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS - 60 };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try expectCatalogFetch(server, 0);
    try expectRequest(server, 1, "/v1/messages", picked_key);
    try expectRequest(server, 2, "/v1/messages", picked_key);
    try std.testing.expectEqualStrings(ACCESS_1, app.oauth_session.?.tokens.?.access_token);
}

fn relayDefinition(allocator: std.mem.Allocator, origin: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{"custom_providers": {{"relay": {{"display_name": "relay", "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "RELAY_TOKEN", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/relay", "protocol": "anthropic_messages"}}],
        \\  "models": [{{"request_model_id": "relay-model", "display_name": "relay-model"}}]}}}}}}
    , .{origin});
}

test "L2 token renewal: a route on an API key never renews or sends the sign-in's token" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var metask = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, TOKEN_ANSWER }, 0);
    defer metask.stop();
    var relay = try harness.MockServer.startCassette(&.{ try case.toolCall(.messages), MESSAGES_FINAL }, 0);
    defer relay.stop();
    try case.writeConfig(try relayDefinition(case.arena.allocator(), try originOf(case.arena.allocator(), relay)));
    try case.setEnv("RELAY_TOKEN", RELAY_KEY);
    const app = try case.metaskApp(metask, .messages);
    defer app.deinit();
    try std.testing.expect(app.oauth_renewal_route.load(.acquire) != null);

    try std.testing.expect(cc.repl_picker_host.useSelector(app.modelRoutes(), "relay-model") == .switched);
    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS - 30 };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), wait.asked);
    try expectNoTokenSent(relay, ACCESS_1);
    try expectNoTokenSent(relay, ACCESS_2);
    try std.testing.expectEqual(@as(usize, 2), relay.requestCount());
    try expectRequest(relay, 0, "/relay/v1/messages", RELAY_KEY);
    try expectRequest(relay, 1, "/relay/v1/messages", RELAY_KEY);
    try std.testing.expectEqual(@as(usize, 1), metask.requestCount());
    try expectCatalogFetch(metask, 0);
    try std.testing.expectEqualStrings(ACCESS_1, app.oauth_session.?.tokens.?.access_token);
    try std.testing.expect(app.oauth_renewal_route.load(.acquire) == null);
}

fn houseOAuthDefinition(allocator: std.mem.Allocator, channel_origin: []const u8, token_origin: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{"custom_providers": {{"house-oauth": {{"display_name": "House OAuth", "credential_kinds": ["openai_oauth"],
        \\  "oauth": {{"token_url": "{s}/token", "client_id": "metacodes-test"}},
        \\  "channels": [{{"id": "primary", "base_url": "{s}/oauth", "protocol": "anthropic_messages"}}],
        \\  "models": [{{"request_model_id": "oauth-model", "display_name": "OAuth model"}}]}}}}}}
    , .{ token_origin, channel_origin });
}

fn offerIdText(app: *App, provider: []const u8, model: []const u8) ![core.provider_ids.OFFER_ID_TEXT_LEN]u8 {
    const host = try app.providerHost();
    for (host.kernel.catalogSnapshot().items()) |offer| {
        if (!offer.provider_id.eqlText(provider)) continue;
        if (!std.mem.eql(u8, offer.request_model_id, model)) continue;
        if (!std.mem.eql(u8, offer.protocol, "anthropic_messages")) continue;
        if (offer.credential_ref != null) continue;
        return offer.offer_id.render();
    }
    return error.OfferMissing;
}

fn commitForSession(app: *App, provider: []const u8, model: []const u8) !void {
    const rendered = try offerIdText(app, provider, model);
    const host = try app.providerHost();
    const offer = host.kernel.catalogSnapshot().find(try core.provider_ids.OfferId.parse(&rendered)) orelse return error.OfferMissing;
    const outcome = try app.commitModelSelection(.{
        .offer_id = offer.offer_id,
        .offer_revision = offer.offer_revision,
        .controls = .{},
        .scope = .session,
    });
    if (outcome != .committed) return error.CommitRefused;
}

test "L2 token renewal: a provider's own OAuth sign-in is renewed before a request that would carry it past the margin" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startCassette(&.{ try case.toolCall(.messages), TOKEN_ANSWER, MESSAGES_FINAL }, 0);
    defer server.stop();
    const a = case.arena.allocator();
    const origin = try originOf(a, server);
    try case.writeConfig(try houseOAuthDefinition(a, origin, origin));
    try case.storeOAuthLogin("house-oauth", .{
        .access_token = ACCESS_1,
        .refresh_token = REFRESH_1,
        .expires_in_seconds = 3600,
    });

    var route_config = try case.config(&.{ "metacodes", "--provider", "house-oauth", "--permission", "default" });
    route_config.resolved_provider_id = "house-oauth";
    route_config.provider_kind = .anthropic;
    route_config.base_url = try std.fmt.allocPrint(a, "{s}/oauth/v1/messages", .{origin});
    route_config.model = "oauth-model";
    route_config.model_explicit = true;
    const app = try App.initWithOptions(std.testing.allocator, case.io(), route_config, ACCESS_1, .{ .route_state = .{ .bound = .sign_in } });
    defer app.deinit();
    _ = try app.providerHost();
    _ = try app.refreshRouteCredential();
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expectEqualStrings(ACCESS_1, app.api_key);

    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS - 30 };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), wait.asked);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try expectRequest(server, 0, "/oauth/v1/messages", ACCESS_1);
    try expectTokenRequest(server, 1, "/token", REFRESH_1);
    try expectRequest(server, 2, "/oauth/v1/messages", ACCESS_2);
}

test "L2 token renewal: a pick bound with a provider's own OAuth sign-in renews it before a request, without waiting for a turn boundary" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var house = try harness.MockServer.startCassette(&.{ try case.toolCall(.messages), MESSAGES_FINAL }, 0);
    defer house.stop();
    var token = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer token.stop();
    const a = case.arena.allocator();
    try case.writeConfig(try houseOAuthDefinition(a, try originOf(a, house), try originOf(a, token)));
    try case.storeOAuthLogin("house-oauth", .{
        .access_token = ACCESS_1,
        .refresh_token = REFRESH_1,
        .expires_in_seconds = 3600,
    });

    const route_config = try case.config(&.{ "metacodes", "--base-url", "http://127.0.0.1:9/v1/messages", "--model", "claude-sonnet-4-6", "--permission", "default" });
    const app = try App.init(std.testing.allocator, case.io(), route_config, RELAY_KEY);
    defer app.deinit();
    try commitForSession(app, "house-oauth", "oauth-model");
    try std.testing.expect(app.oauth_renewal_route.load(.acquire) != null);
    try std.testing.expectEqual(@as(usize, 0), token.requestCount());

    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS - 30 };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), wait.asked);
    try std.testing.expectEqual(@as(usize, 1), token.requestCount());
    try expectTokenRequest(token, 0, "/token", REFRESH_1);
    try std.testing.expect(house.requestCount() >= 2);
    try expectRequest(house, house.requestCount() - 2, "/oauth/v1/messages", ACCESS_1);
    try expectRequest(house, house.requestCount() - 1, "/oauth/v1/messages", ACCESS_2);
}

const HOUSE_ACCESS = "fake-renewal-house-access-0005";
const HOUSE_REFRESH = "fake-renewal-house-refresh-0005";

const InFlightRequest = struct {
    app: *App,
    failure: ?anyerror = null,

    fn run(self: *InFlightRequest) void {
        self.send() catch |err| {
            self.failure = err;
        };
    }

    fn send(self: *InFlightRequest) !void {
        const messages = [_]core.types_mod.ApiMessage{
            .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
        };
        var handle = try self.app.provider().sendStream(&messages, null, null, null, null, null, "");
        defer handle.deinit();
        while (try handle.next()) |event| switch (event) {
            .text => |text| self.app.allocator.free(text),
            else => {},
        };
    }
};

const ProviderSwitch = struct {
    app: *App,
    profile: *const core.provider_profile.ProviderProfile,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn run(self: *ProviderSwitch) void {
        defer self.done.store(true, .release);
        const token = self.app.oauthAccessToken(self.profile, core.util_time.nowUnix()) catch |err| {
            self.failure = err;
            return;
        };
        if (token) |bytes| {
            std.crypto.secureZero(u8, bytes);
            std.testing.allocator.free(bytes);
        } else self.failure = error.NoHouseToken;
    }
};

fn storedAccessToken(case: *Case, provider: []const u8) ![]u8 {
    var session = try core.provider_oauth.Session.initHome(std.testing.allocator, case.root, try Slug.parse(provider));
    defer session.deinit();
    if (!try session.load()) return error.NoStoredLogin;
    return case.arena.allocator().dupe(u8, session.tokens.?.access_token);
}

test "L2 token renewal: switching the process's sign-in while a renewal is in flight waits for it, and each sign-in keeps its own tokens" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, TOKEN_ANSWER, MESSAGES_FINAL }, 0);
    defer server.stop();
    try case.writeConfig(try houseOAuthDefinition(case.arena.allocator(), "http://127.0.0.1:9", "http://127.0.0.1:9"));
    try case.storeOAuthLogin("house-oauth", .{
        .access_token = HOUSE_ACCESS,
        .refresh_token = HOUSE_REFRESH,
        .expires_in_seconds = 3600,
    });
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();
    const host = try app.providerHost();
    const house = host.registry.findById(Slug.lit("house-oauth")) orelse return error.NoHouseProfile;
    leaveSecondsOnToken(app, REFRESH_MARGIN_SECONDS - 30);

    server.gateResponseAt(1);
    var request = InFlightRequest{ .app = app };
    const sender = try std.Thread.spawn(.{}, InFlightRequest.run, .{&request});
    var sender_joined = false;
    defer if (!sender_joined) {
        server.releaseGatedResponse();
        sender.join();
    };
    try server.waitUntilResponseGated();
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try expectCatalogFetch(server, 0);
    try expectTokenRequest(server, 1, "/api/oauth/token", REFRESH_1);

    var change = ProviderSwitch{ .app = app, .profile = house };
    const switcher = try std.Thread.spawn(.{}, ProviderSwitch.run, .{&change});
    const switched_while_renewing = waitWithin(&change.done, 1500);
    server.releaseGatedResponse();
    sender.join();
    sender_joined = true;
    switcher.join();

    if (request.failure) |err| return err;
    if (change.failure) |err| return err;
    try std.testing.expectEqualStrings(HOUSE_ACCESS, try storedAccessToken(&case, "house-oauth"));
    try std.testing.expectEqualStrings(ACCESS_2, try storedAccessToken(&case, "metask"));
    try std.testing.expect(app.oauth_session_provider.?.eqlText("house-oauth"));
    try std.testing.expectEqualStrings(HOUSE_ACCESS, app.oauth_session.?.tokens.?.access_token);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try expectTokenRequest(server, 1, "/api/oauth/token", REFRESH_1);
    try expectRequest(server, 2, "/v1/messages", ACCESS_2);
    try std.testing.expect(!switched_while_renewing);
}

const EXCHANGE_DEADLINE_MS: u32 = 600;
const HANG_LIMIT_MS: i64 = 15_000;

const SilentSite = struct {
    server: *harness.MockServer,
    stopped: bool = false,

    fn start() !SilentSite {
        return .{ .server = try harness.MockServer.startCassetteSilent(&.{TOKEN_ANSWER}, 0, 0) };
    }

    fn stop(self: *SilentSite) void {
        if (self.stopped) return;
        self.stopped = true;
        self.server.stop();
    }
};

const UnacceptedListener = struct {
    listener: net.Listener,
    closed: bool = false,

    fn open() !UnacceptedListener {
        return .{ .listener = try net.listenLoopback(0, 4) };
    }

    fn stop(self: *UnacceptedListener) void {
        if (self.closed) return;
        self.closed = true;
        net.closeSocket(self.listener.sock);
    }
};

fn waitWithin(done: *const std.atomic.Value(bool), limit_ms: i64) bool {
    const started = core.util_time.nowMs();
    while (!done.load(.acquire)) {
        if (core.util_time.nowMs() - started >= limit_ms) return false;
        core.util_time.sleepMs(10);
    }
    return true;
}

const TurnInThread = struct {
    app: *App,
    wait: *PermissionWait,
    outcome: ?RunOutcome = null,
    failure: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *TurnInThread) void {
        defer self.done.store(true, .release);
        self.outcome = runOneTurn(self.app, self.wait) catch |err| {
            self.failure = err;
            return;
        };
    }
};

fn runTurnAgainstSilentSite(app: *App, site: anytype) !RunOutcome {
    var wait = PermissionWait{ .app = app, .seconds_left_after = REFRESH_MARGIN_SECONDS - 30 };
    var turn = TurnInThread{ .app = app, .wait = &wait };
    const started = core.util_time.nowMs();
    const runner = try std.Thread.spawn(.{}, TurnInThread.run, .{&turn});
    const gave_up = waitWithin(&turn.done, HANG_LIMIT_MS);
    if (!gave_up) site.stop();
    runner.join();
    const elapsed = core.util_time.nowMs() - started;
    if (!gave_up) {
        std.debug.print("the renewal was still waiting for the token endpoint after {d} ms\n", .{HANG_LIMIT_MS});
        return error.ExchangeNeverGaveUp;
    }
    if (turn.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), wait.asked);
    try std.testing.expect(elapsed >= EXCHANGE_DEADLINE_MS);
    return turn.outcome.?;
}

test "L2 token renewal: a Metask renewal whose token endpoint accepts and never answers gives up at the deadline, and the request goes out with the current token" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, try case.toolCall(.messages), MESSAGES_FINAL }, 0);
    defer gateway.stop();
    var site = try SilentSite.start();
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site.server, .messages);
    defer app.deinit();
    app.oauth_exchange_timeout_ms = EXCHANGE_DEADLINE_MS;

    const outcome = try runTurnAgainstSilentSite(app, &site);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), site.server.requestCount());
    try expectTokenRequest(site.server, 0, "/api/oauth/token", REFRESH_1);
    try std.testing.expectEqual(@as(usize, 3), gateway.requestCount());
    try expectCatalogFetch(gateway, 0);
    try expectRequest(gateway, 1, "/v1/messages", ACCESS_1);
    try expectRequest(gateway, 2, "/v1/messages", ACCESS_1);
    try std.testing.expectEqualStrings(ACCESS_1, app.oauth_session.?.tokens.?.access_token);
    try std.testing.expectEqualStrings(ACCESS_1, try storedAccessToken(&case, "metask"));
}

test "L2 token renewal: a provider's own OAuth renewal whose token endpoint accepts and never answers gives up at the deadline, and the request goes out with the current token" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var house = try harness.MockServer.startCassette(&.{ try case.toolCall(.messages), MESSAGES_FINAL }, 0);
    defer house.stop();
    var site = try SilentSite.start();
    defer site.stop();
    const a = case.arena.allocator();
    try case.writeConfig(try houseOAuthDefinition(a, try originOf(a, house), try originOf(a, site.server)));
    try case.storeOAuthLogin("house-oauth", .{
        .access_token = ACCESS_1,
        .refresh_token = REFRESH_1,
        .expires_in_seconds = 3600,
    });
    var route_config = try case.config(&.{ "metacodes", "--provider", "house-oauth", "--permission", "default" });
    route_config.resolved_provider_id = "house-oauth";
    route_config.provider_kind = .anthropic;
    route_config.base_url = try std.fmt.allocPrint(a, "{s}/oauth/v1/messages", .{try originOf(a, house)});
    route_config.model = "oauth-model";
    route_config.model_explicit = true;
    const app = try App.initWithOptions(std.testing.allocator, case.io(), route_config, ACCESS_1, .{ .route_state = .{ .bound = .sign_in } });
    defer app.deinit();
    _ = try app.providerHost();
    _ = try app.refreshRouteCredential();
    app.oauth_exchange_timeout_ms = EXCHANGE_DEADLINE_MS;

    const outcome = try runTurnAgainstSilentSite(app, &site);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), site.server.requestCount());
    try expectTokenRequest(site.server, 0, "/token", REFRESH_1);
    try std.testing.expectEqual(@as(usize, 2), house.requestCount());
    try expectRequest(house, 0, "/oauth/v1/messages", ACCESS_1);
    try expectRequest(house, 1, "/oauth/v1/messages", ACCESS_1);
    try std.testing.expectEqualStrings(ACCESS_1, try storedAccessToken(&case, "house-oauth"));
}

test "L2 token renewal: a token endpoint that never finishes the TLS handshake ends the renewal at the deadline" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, try case.toolCall(.messages), MESSAGES_FINAL }, 0);
    defer gateway.stop();
    var site = try UnacceptedListener.open();
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, gateway, .messages);
    defer app.deinit();
    const tls_site = try std.fmt.allocPrintSentinel(case.arena.allocator(), "https://127.0.0.1:{d}", .{site.listener.port}, 0);
    try case.setEnv("METASK_SITE_URL", tls_site.ptr);
    app.oauth_exchange_timeout_ms = EXCHANGE_DEADLINE_MS;

    const outcome = try runTurnAgainstSilentSite(app, &site);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), gateway.requestCount());
    try expectRequest(gateway, 1, "/v1/messages", ACCESS_1);
    try expectRequest(gateway, 2, "/v1/messages", ACCESS_1);
    try std.testing.expectEqualStrings(ACCESS_1, try storedAccessToken(&case, "metask"));
    try std.testing.expect(net.pollReadable(site.listener.sock, 5_000));
    const conn = net.acceptConn(site.listener.sock) orelse return error.NoHandshakeConnection;
    defer net.closeSocket(conn);
    var hello: [16]u8 = undefined;
    try std.testing.expect(net.recv(conn, &hello) > 0);
    try std.testing.expectEqual(@as(u8, 0x16), hello[0]);
}

test "L2 token renewal: switching the process's sign-in while a renewal waits on a silent token endpoint completes once the renewal gives up at the deadline" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, MESSAGES_FINAL }, 0);
    defer gateway.stop();
    var site = try SilentSite.start();
    defer site.stop();
    try case.writeConfig(try houseOAuthDefinition(case.arena.allocator(), "http://127.0.0.1:9", "http://127.0.0.1:9"));
    try case.storeOAuthLogin("house-oauth", .{
        .access_token = HOUSE_ACCESS,
        .refresh_token = HOUSE_REFRESH,
        .expires_in_seconds = 3600,
    });
    const app = try case.metaskAppWithSite(gateway, site.server, .messages);
    defer app.deinit();
    app.oauth_exchange_timeout_ms = EXCHANGE_DEADLINE_MS;
    const host = try app.providerHost();
    const house = host.registry.findById(Slug.lit("house-oauth")) orelse return error.NoHouseProfile;
    leaveSecondsOnToken(app, REFRESH_MARGIN_SECONDS - 30);

    const started = core.util_time.nowMs();
    var request = InFlightRequest{ .app = app };
    const sender = try std.Thread.spawn(.{}, InFlightRequest.run, .{&request});
    var sender_joined = false;
    defer if (!sender_joined) {
        site.stop();
        sender.join();
    };
    try waitUntil("the renewal's token request", RequestsReached{ .server = site.server, .count = 1 });

    var change = ProviderSwitch{ .app = app, .profile = house };
    const switcher = try std.Thread.spawn(.{}, ProviderSwitch.run, .{&change});
    const switched = waitWithin(&change.done, HANG_LIMIT_MS);
    const switch_elapsed = core.util_time.nowMs() - started;
    if (!switched) site.stop();
    switcher.join();
    sender.join();
    sender_joined = true;
    if (!switched) {
        std.debug.print("the switch was still waiting for the renewal after {d} ms\n", .{HANG_LIMIT_MS});
        return error.SwitchNeverCompleted;
    }

    if (request.failure) |err| return err;
    if (change.failure) |err| return err;
    try std.testing.expect(switch_elapsed >= EXCHANGE_DEADLINE_MS);
    try std.testing.expect(app.oauth_session_provider.?.eqlText("house-oauth"));
    try std.testing.expectEqualStrings(HOUSE_ACCESS, app.oauth_session.?.tokens.?.access_token);
    try std.testing.expectEqualStrings(HOUSE_ACCESS, try storedAccessToken(&case, "house-oauth"));
    try std.testing.expectEqualStrings(ACCESS_1, try storedAccessToken(&case, "metask"));
    try std.testing.expectEqual(@as(usize, 1), site.server.requestCount());
    try expectTokenRequest(site.server, 0, "/api/oauth/token", REFRESH_1);
    try std.testing.expectEqual(@as(usize, 2), gateway.requestCount());
    try expectRequest(gateway, 1, "/v1/messages", ACCESS_1);
}

const GLOB_ARGUMENTS = "{\"pattern\":\"*.none\"}";
const FOREGROUND_TASK = "{\"subagent_type\":\"general-purpose\",\"description\":\"glob\",\"prompt\":\"glob\"}";
const BACKGROUND_TASK = "{\"subagent_type\":\"general-purpose\",\"description\":\"glob\",\"prompt\":\"glob\",\"run_in_background\":true}";
const TEAMMATE_TASK = "{\"subagent_type\":\"general-purpose\",\"prompt\":\"glob\",\"name\":\"helper\"}";

fn childToolContext(app: *App) core.tool_context.ToolContext {
    return .{
        .allocator = app.allocator,
        .session_id = app.session_id.asSlice(),
        .session = app.session_id,
        .api_client = &app.api_client,
        .provider = app.provider(),
        .tool_defs = app.tool_defs,
        .permission_ctx = &app.permission_ctx,
        .agents = &app.agents,
        .agent_jobs = &app.agent_jobs.?,
        .swarm = &app.swarm,
        .parent_model = app.config.model,
        .cwd_abs = app.cwdAbs(),
        .project_dir = app.cwdAbs(),
        .home_dir = app.homeDir(),
        .state_root = app.stateRoot(),
    };
}

fn waitUntil(comptime what: []const u8, done: anytype) !void {
    const started = core.util_time.nowMs();
    while (!done.check()) {
        if (core.util_time.nowMs() - started >= 20_000) {
            std.debug.print("timed out waiting for {s}\n", .{what});
            return error.Timeout;
        }
        core.util_time.sleepMs(10);
    }
}

const AgentJobsSettled = struct {
    app: *App,
    fn check(self: AgentJobsSettled) bool {
        return self.app.agent_jobs.?.runningCount() == 0;
    }
};

const RequestsReached = struct {
    server: *harness.MockServer,
    count: usize,
    fn check(self: RequestsReached) bool {
        return self.server.requestCount() >= self.count;
    }
};

fn reportAgentJob(app: *App, id: []const u8) void {
    const entry = app.agent_jobs.?.get(id) orelse return;
    entry.lockPublic();
    defer entry.unlockPublic();
    std.debug.print("job {s}: status={s} stop_reason={s} err={s}\n", .{
        id,
        @tagName(entry.status),
        if (entry.stop_reason) |reason| @tagName(reason) else "-",
        entry.err_name orelse "-",
    });
}

fn agentJobId(out: []const u8) ![]const u8 {
    const key = "\"agent_job_id\":\"";
    const start = (std.mem.indexOf(u8, out, key) orelse return error.NoJobId) + key.len;
    const end = std.mem.indexOfScalarPos(u8, out, start, '"') orelse return error.NoJobId;
    return out[start..end];
}

const MarginCrossing = struct {
    app: *App,
    server: *harness.MockServer,
    seconds_left: ?i64,
    failure: ?anyerror = null,

    fn run(self: *MarginCrossing) void {
        self.server.waitUntilResponseGated() catch |err| {
            self.failure = err;
        };
        if (self.failure == null) if (self.seconds_left) |seconds_left| leaveSecondsOnToken(self.app, seconds_left);
        self.server.releaseGatedResponse();
    }
};

fn runTurnWhileChildWaits(app: *App, gateway: *harness.MockServer, child_request: usize, seconds_left: ?i64) !RunOutcome {
    gateway.gateResponseAt(child_request);
    var crossing = MarginCrossing{ .app = app, .server = gateway, .seconds_left = seconds_left };
    const mover = try std.Thread.spawn(.{}, MarginCrossing.run, .{&crossing});
    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = runOneTurn(app, &wait);
    gateway.releaseGatedResponse();
    mover.join();
    if (crossing.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 0), wait.asked);
    return outcome;
}

fn expectSubagentRenewal(wire: Wire) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{
        GATEWAY_MODELS,
        try case.toolUse(wire, "task", "Task", FOREGROUND_TASK),
        try case.toolUse(wire, "glob", "Glob", GLOB_ARGUMENTS),
        finalAnswer(wire),
        finalAnswer(wire),
    }, 0);
    defer gateway.stop();
    var site = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site, wire);
    defer app.deinit();

    const outcome = try runTurnWhileChildWaits(app, gateway, 2, REFRESH_MARGIN_SECONDS - 30);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), site.requestCount());
    try expectTokenRequest(site, 0, "/api/oauth/token", REFRESH_1);
    try std.testing.expectEqual(@as(usize, 5), gateway.requestCount());
    try expectCatalogFetch(gateway, 0);
    try expectRequest(gateway, 1, messagesPath(wire), ACCESS_1);
    try expectRequest(gateway, 2, messagesPath(wire), ACCESS_1);
    try expectRequest(gateway, 3, messagesPath(wire), ACCESS_2);
    try expectRequest(gateway, 4, messagesPath(wire), ACCESS_2);
    try std.testing.expectEqualStrings(ACCESS_2, app.oauth_session.?.tokens.?.access_token);
}

test "L2 token renewal: a subagent's Messages request after the token crossed the refresh margin is sent with a renewed token" {
    try expectSubagentRenewal(.messages);
}

test "L2 token renewal: a subagent's Chat Completions request after the token crossed the refresh margin is sent with a renewed token" {
    try expectSubagentRenewal(.chat_completions);
}

test "L2 token renewal: a subagent's request with a token outside the refresh margin goes out without a token request" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{
        GATEWAY_MODELS,
        try case.toolUse(.messages, "task", "Task", FOREGROUND_TASK),
        try case.toolUse(.messages, "glob", "Glob", GLOB_ARGUMENTS),
        MESSAGES_FINAL,
        MESSAGES_FINAL,
    }, 0);
    defer gateway.stop();
    var site = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site, .messages);
    defer app.deinit();

    const outcome = try runTurnWhileChildWaits(app, gateway, 2, REFRESH_MARGIN_SECONDS + 30);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 0), site.requestCount());
    try std.testing.expectEqual(@as(usize, 5), gateway.requestCount());
    for (1..5) |index| try expectRequest(gateway, index, "/v1/messages", ACCESS_1);
}

test "L2 token renewal: a subagent's 401 token_expired is refreshed and replayed with the sign-in's next token" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, try case.toolUse(.messages, "task", "Task", FOREGROUND_TASK), TOKEN_EXPIRED_BODY, MESSAGES_FINAL, MESSAGES_FINAL },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" },
    );
    defer gateway.stop();
    var site = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site, .messages);
    defer app.deinit();

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), site.requestCount());
    try expectTokenRequest(site, 0, "/api/oauth/token", REFRESH_1);
    try std.testing.expectEqual(@as(usize, 5), gateway.requestCount());
    try expectRequest(gateway, 1, "/v1/messages", ACCESS_1);
    try expectRequest(gateway, 2, "/v1/messages", ACCESS_1);
    try expectRequest(gateway, 3, "/v1/messages", ACCESS_2);
    try expectRequest(gateway, 4, "/v1/messages", ACCESS_2);
}

test "L2 token renewal: a background subagent's request after a turn-boundary token refresh carries the renewed token" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{
        GATEWAY_MODELS,
        try case.toolUse(.messages, "glob", "Glob", GLOB_ARGUMENTS),
        MESSAGES_FINAL,
    }, 0);
    defer gateway.stop();
    var site = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site, .messages);
    defer app.deinit();
    _ = try app.providerHost();
    try std.testing.expectEqual(@as(usize, 1), gateway.requestCount());

    gateway.gateResponseAt(1);
    var gate_open = false;
    defer if (!gate_open) gateway.releaseGatedResponse();
    var ctx = childToolContext(app);
    const out = try core.agent_tool.execute(&ctx, BACKGROUND_TASK);
    defer app.allocator.free(out);
    const job = try agentJobId(out);
    try gateway.waitUntilResponseGated();

    leaveSecondsOnToken(app, REFRESH_MARGIN_SECONDS - 30);
    try std.testing.expect(try app.refreshRouteCredential());
    gateway.releaseGatedResponse();
    gate_open = true;
    try waitUntil("the background subagent", AgentJobsSettled{ .app = app });
    errdefer reportAgentJob(app, job);

    try std.testing.expectEqual(@as(usize, 1), site.requestCount());
    try expectTokenRequest(site, 0, "/api/oauth/token", REFRESH_1);
    try std.testing.expectEqual(@as(usize, 3), gateway.requestCount());
    try expectCatalogFetch(gateway, 0);
    try expectRequest(gateway, 1, "/v1/messages", ACCESS_1);
    try expectRequest(gateway, 2, "/v1/messages", ACCESS_2);
}

fn expectTeammateRequests(seconds_left: i64, token_requests: usize, second_token: []const u8) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{
        GATEWAY_MODELS,
        try case.toolUse(.messages, "glob", "Glob", GLOB_ARGUMENTS),
        MESSAGES_FINAL,
    }, 0);
    defer gateway.stop();
    var site = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site, .messages);
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), gateway.requestCount());

    gateway.gateResponseAt(1);
    var gate_open = false;
    defer if (!gate_open) gateway.releaseGatedResponse();
    var ctx = childToolContext(app);
    app.allocator.free(try core.swarm_tools.executeTeamCreate(&ctx, "{\"name\":\"renewal\"}"));
    app.allocator.free(try core.agent_tool.execute(&ctx, TEAMMATE_TASK));
    try gateway.waitUntilResponseGated();
    leaveSecondsOnToken(app, seconds_left);
    gateway.releaseGatedResponse();
    gate_open = true;
    try waitUntil("the teammate's second request", RequestsReached{ .server = gateway, .count = 3 });

    try std.testing.expectEqual(token_requests, site.requestCount());
    if (token_requests == 1) try expectTokenRequest(site, 0, "/api/oauth/token", REFRESH_1);
    try std.testing.expectEqual(@as(usize, 3), gateway.requestCount());
    try expectRequest(gateway, 1, "/v1/messages", ACCESS_1);
    try expectRequest(gateway, 2, "/v1/messages", second_token);
}

test "L2 token renewal: a teammate's request after the token crossed the refresh margin is sent with a renewed token" {
    try expectTeammateRequests(REFRESH_MARGIN_SECONDS - 30, 1, ACCESS_2);
}

test "L2 token renewal: a teammate's request with a token outside the refresh margin goes out without a token request" {
    try expectTeammateRequests(REFRESH_MARGIN_SECONDS + 30, 0, ACCESS_1);
}

test "L2 token renewal: a turn-boundary refresh moves the team's key to the renewed token for the teammates spawned next" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{GATEWAY_MODELS}, 0);
    defer gateway.stop();
    var site = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site, .messages);
    defer app.deinit();
    _ = try app.providerHost();
    var ctx = childToolContext(app);
    app.allocator.free(try core.swarm_tools.executeTeamCreate(&ctx, "{\"name\":\"renewal\"}"));
    try std.testing.expectEqualStrings(ACCESS_1, app.swarm.teammates.?.api_key);

    leaveSecondsOnToken(app, REFRESH_MARGIN_SECONDS - 30);
    try std.testing.expect(try app.refreshRouteCredential());

    try std.testing.expectEqualStrings(ACCESS_2, app.swarm.teammates.?.api_key);
}

test "L2 token renewal: a teammate spawned after a turn-boundary refresh sends the renewed token (#1580)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, MESSAGES_FINAL }, 0);
    defer gateway.stop();
    var site = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site, .messages);
    defer app.deinit();
    _ = try app.providerHost();
    var ctx = childToolContext(app);
    app.allocator.free(try core.swarm_tools.executeTeamCreate(&ctx, "{\"name\":\"renewal\"}"));

    leaveSecondsOnToken(app, REFRESH_MARGIN_SECONDS - 30);
    try std.testing.expect(try app.refreshRouteCredential());
    app.allocator.free(try core.agent_tool.execute(&ctx, TEAMMATE_TASK));
    try waitUntil("the teammate's request", RequestsReached{ .server = gateway, .count = 2 });

    try std.testing.expectEqual(@as(usize, 1), site.requestCount());
    try expectRequest(gateway, 1, "/v1/messages", ACCESS_2);
}

test "L2 token renewal: a subagent on an API-key route never renews or sends the sign-in's token" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var metask = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, TOKEN_ANSWER }, 0);
    defer metask.stop();
    var relay = try harness.MockServer.startHttpCassette(
        &.{ try case.toolUse(.messages, "task", "Task", FOREGROUND_TASK), TOKEN_EXPIRED_BODY, MESSAGES_FINAL },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" },
    );
    defer relay.stop();
    try case.writeConfig(try relayDefinition(case.arena.allocator(), try originOf(case.arena.allocator(), relay)));
    try case.setEnv("RELAY_TOKEN", RELAY_KEY);
    const app = try case.metaskApp(metask, .messages);
    defer app.deinit();

    try std.testing.expect(cc.repl_picker_host.useSelector(app.modelRoutes(), "relay-model") == .switched);
    leaveSecondsOnToken(app, REFRESH_MARGIN_SECONDS - 30);
    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    _ = try runOneTurn(app, &wait);

    try expectNoTokenSent(relay, ACCESS_1);
    try expectNoTokenSent(relay, ACCESS_2);
    try std.testing.expectEqual(@as(usize, 3), relay.requestCount());
    for (0..3) |index| try expectRequest(relay, index, "/relay/v1/messages", RELAY_KEY);
    try std.testing.expectEqual(@as(usize, 1), metask.requestCount());
    try std.testing.expectEqualStrings(ACCESS_1, app.oauth_session.?.tokens.?.access_token);
}

const REVOKED_BODY = "{\"error\":{\"type\":\"invalid_api_key\",\"code\":\"invalid_api_key\",\"message\":\"authorization revoked, sign in again\"}}";
const INVALID_TOKEN_BODY = "{\"error\":{\"type\":\"invalid_token\",\"code\":\"invalid_token\",\"message\":\"invalid access token\"}}";
const GRANT_REVOKED = "{\"error\":\"invalid_grant\",\"error_description\":\"authorization revoked\"}";

fn lastRetryAttempt(app: *App, wire: Wire) u32 {
    return switch (wire) {
        .messages => app.api_client.last_retry_attempt,
        .chat_completions => app.openai_client.?.last_retry_attempt,
    };
}

fn storeSignInMadeElsewhere(case: *Case, gateway: []const u8) !void {
    try case.storeOAuthLogin("metask", .{
        .access_token = ACCESS_2,
        .refresh_token = REFRESH_2,
        .expires_in_seconds = 3600,
        .gateway_url = gateway,
    });
}

fn expectFollowsSignInMadeElsewhere(wire: Wire) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, REVOKED_BODY, finalAnswer(wire) },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" },
    );
    defer server.stop();
    const app = try case.metaskApp(server, wire);
    defer app.deinit();
    try storeSignInMadeElsewhere(&case, try originOf(case.arena.allocator(), server));

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try expectCatalogFetch(server, 0);
    try expectRequest(server, 1, messagesPath(wire), ACCESS_1);
    try expectRequest(server, 2, messagesPath(wire), ACCESS_2);
    try std.testing.expectEqual(@as(u32, 1), lastRetryAttempt(app, wire));
    try std.testing.expectEqualStrings(ACCESS_2, app.oauth_session.?.tokens.?.access_token);
}

test "L2 shared sign-in: a Messages request the gateway rejects as revoked is sent again once with the sign-in another process stored, and no token is exchanged" {
    try expectFollowsSignInMadeElsewhere(.messages);
}

test "L2 shared sign-in: a Chat Completions request the gateway rejects as revoked is sent again once with the sign-in another process stored, and no token is exchanged" {
    try expectFollowsSignInMadeElsewhere(.chat_completions);
}

test "L2 shared sign-in: a token the gateway calls invalid is refreshed once and the request sent again with the new token" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, INVALID_TOKEN_BODY, TOKEN_ANSWER, MESSAGES_FINAL },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" },
    );
    defer server.stop();
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    try expectRequest(server, 1, "/v1/messages", ACCESS_1);
    try expectTokenRequest(server, 2, "/api/oauth/token", REFRESH_1);
    try expectRequest(server, 3, "/v1/messages", ACCESS_2);
}

test "L2 shared sign-in: when the stored sign-in is the revoked one, its refresh is refused and the request is not sent again" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, REVOKED_BODY, GRANT_REVOKED },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 400 Bad Request" },
    );
    defer server.stop();
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.api_error, outcome.stop_reason);
    try std.testing.expectEqual(core.api_model_error.Category.authentication, outcome.failure.?.category);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try expectRequest(server, 1, "/v1/messages", ACCESS_1);
    try expectTokenRequest(server, 2, "/api/oauth/token", REFRESH_1);
    try std.testing.expectEqual(@as(u32, 0), app.api_client.last_retry_attempt);
}

test "L2 shared sign-in: after a sign-out elsewhere removed the stored sign-in, a revoked token is neither refreshed nor sent again" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, REVOKED_BODY },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized" },
    );
    defer server.stop();
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();
    try std.testing.expect(try core.provider_oauth.Session.removeStored(std.testing.allocator, case.root, Slug.lit("metask")));

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.api_error, outcome.stop_reason);
    try std.testing.expectEqual(core.api_model_error.Category.authentication, outcome.failure.?.category);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try expectRequest(server, 1, "/v1/messages", ACCESS_1);
}

test "L2 shared sign-in: a sign-in stored elsewhere for another gateway is not adopted, and its token reaches neither gateway" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, REVOKED_BODY },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized" },
    );
    defer server.stop();
    var elsewhere = try harness.MockServer.startCassette(&.{MESSAGES_FINAL}, 0);
    defer elsewhere.stop();
    const app = try case.metaskApp(server, .messages);
    defer app.deinit();
    try storeSignInMadeElsewhere(&case, try originOf(case.arena.allocator(), elsewhere));

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.api_error, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try expectRequest(server, 1, "/v1/messages", ACCESS_1);
    try expectNoTokenSent(server, ACCESS_2);
    try expectNoTokenSent(server, REFRESH_2);
    try std.testing.expectEqual(@as(usize, 0), elsewhere.requestCount());
}

test "L2 shared sign-in: a route on an API key that the gateway rejects is not switched to the stored sign-in" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var metask = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, TOKEN_ANSWER }, 0);
    defer metask.stop();
    var relay = try harness.MockServer.startHttpCassette(&.{ REVOKED_BODY, MESSAGES_FINAL }, &.{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" });
    defer relay.stop();
    try case.writeConfig(try relayDefinition(case.arena.allocator(), try originOf(case.arena.allocator(), relay)));
    try case.setEnv("RELAY_TOKEN", RELAY_KEY);
    const app = try case.metaskApp(metask, .messages);
    defer app.deinit();
    try std.testing.expect(cc.repl_picker_host.useSelector(app.modelRoutes(), "relay-model") == .switched);
    try storeSignInMadeElsewhere(&case, try originOf(case.arena.allocator(), metask));

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.api_error, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), relay.requestCount());
    try expectRequest(relay, 0, "/relay/v1/messages", RELAY_KEY);
    try expectNoTokenSent(relay, ACCESS_1);
    try expectNoTokenSent(relay, ACCESS_2);
    try std.testing.expectEqual(@as(usize, 1), metask.requestCount());
    try expectCatalogFetch(metask, 0);
}

fn houseOAuthApp(case: *Case, origin: []const u8) !*App {
    const a = case.arena.allocator();
    var route_config = try case.config(&.{ "metacodes", "--provider", "house-oauth", "--permission", "default" });
    route_config.resolved_provider_id = "house-oauth";
    route_config.provider_kind = .anthropic;
    route_config.base_url = try std.fmt.allocPrint(a, "{s}/oauth/v1/messages", .{origin});
    route_config.model = "oauth-model";
    route_config.model_explicit = true;
    const app = try App.initWithOptions(std.testing.allocator, case.io(), route_config, ACCESS_1, .{ .route_state = .{ .bound = .sign_in } });
    errdefer app.deinit();
    _ = try app.providerHost();
    _ = try app.refreshRouteCredential();
    return app;
}

test "L2 shared sign-in: two processes on a provider's own OAuth sign-in renew it once; the second adopts the token the first stored" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startCassette(&.{ TOKEN_ANSWER, MESSAGES_FINAL, MESSAGES_FINAL }, 0);
    defer server.stop();
    const a = case.arena.allocator();
    const origin = try originOf(a, server);
    try case.writeConfig(try houseOAuthDefinition(a, origin, origin));
    try case.storeOAuthLogin("house-oauth", .{
        .access_token = ACCESS_1,
        .refresh_token = REFRESH_1,
        .expires_in_seconds = 3600,
    });
    const first = try houseOAuthApp(&case, origin);
    defer first.deinit();
    const second = try houseOAuthApp(&case, origin);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());

    leaveSecondsOnToken(first, REFRESH_MARGIN_SECONDS - 30);
    var first_wait = PermissionWait{ .app = first, .seconds_left_after = null };
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, (try runOneTurn(first, &first_wait)).stop_reason);
    leaveSecondsOnToken(second, REFRESH_MARGIN_SECONDS - 30);
    var second_wait = PermissionWait{ .app = second, .seconds_left_after = null };
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, (try runOneTurn(second, &second_wait)).stop_reason);

    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try expectTokenRequest(server, 0, "/token", REFRESH_1);
    try expectRequest(server, 1, "/oauth/v1/messages", ACCESS_2);
    try expectRequest(server, 2, "/oauth/v1/messages", ACCESS_2);
    try std.testing.expectEqualStrings(REFRESH_2, second.oauth_session.?.tokens.?.refresh_token);
}

test "L2 shared sign-in: a subagent's request the gateway rejects as revoked is sent again with the sign-in another process stored, and the session's next request carries it too" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try harness.MockServer.startHttpCassette(
        &.{ GATEWAY_MODELS, try case.toolUse(.messages, "task", "Task", FOREGROUND_TASK), REVOKED_BODY, MESSAGES_FINAL, MESSAGES_FINAL },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" },
    );
    defer gateway.stop();
    var site = try harness.MockServer.startCassette(&.{TOKEN_ANSWER}, 0);
    defer site.stop();
    const app = try case.metaskAppWithSite(gateway, site, .messages);
    defer app.deinit();
    try storeSignInMadeElsewhere(&case, try originOf(case.arena.allocator(), gateway));

    var wait = PermissionWait{ .app = app, .seconds_left_after = null };
    const outcome = try runOneTurn(app, &wait);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 0), site.requestCount());
    try std.testing.expectEqual(@as(usize, 5), gateway.requestCount());
    try expectRequest(gateway, 1, "/v1/messages", ACCESS_1);
    try expectRequest(gateway, 2, "/v1/messages", ACCESS_1);
    try expectRequest(gateway, 3, "/v1/messages", ACCESS_2);
    try expectRequest(gateway, 4, "/v1/messages", ACCESS_2);
    try std.testing.expectEqualStrings(ACCESS_2, app.oauth_session.?.tokens.?.access_token);
}
