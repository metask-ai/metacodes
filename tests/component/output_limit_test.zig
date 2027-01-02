const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");
const platform = @import("platform");

const types = cc.types_mod;
const Declaration = cc.api_dialect.DialectDeclaration;

const CHAT_SSE =
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";
const RESPONSES_SSE =
    "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"m\",\"output_index\":0,\"content_index\":0,\"delta\":\"ok\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n";
const GEMINI_SSE =
    "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"ok\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":1,\"candidatesTokenCount\":1}}\n\n";

const HI = [_]types.ApiMessage{
    .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
};
const LIMIT_FIELDS = [_][]const u8{ "max_tokens", "max_completion_tokens", "max_output_tokens", "maxOutputTokens" };
const HOST_LIMIT = 52_000;

const Route = struct {
    kind: types.ProviderKind,
    protocol: types.OpenAIProtocol = .chat_completions,
    dialect: Declaration,
    model: []const u8,

    fn sse(self: Route) []const u8 {
        return switch (self.kind) {
            .gemini => GEMINI_SSE,
            else => switch (self.protocol) {
                .chat_completions => CHAT_SSE,
                .responses => RESPONSES_SSE,
            },
        };
    }
};

const Sent = struct {
    body: []u8,
    budget: u32,
    body_idle_limit_ms: u64,
};

fn send(a: std.mem.Allocator, route: Route, requested: ?u32, host_declares: bool, model_override: ?[]const u8) !Sent {
    var server = try harness.MockServer.startCassette(&.{route.sse()}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var declarations: cc.image_capability.Declarations = if (host_declares)
        try .init(a, &.{.{ .model = route.model, .max_tokens = HOST_LIMIT }})
    else
        .{};
    defer declarations.deinit();
    var owned = try cc.api_provider_factory.makeProviderWithOptions(a, route.kind, .{ .fixed = "key" }, route.model, url, route.protocol, .builtin(), .{
        .dialect = route.dialect,
        .limits = .{ .max_tokens_override = requested },
        .capability_declarations = declarations,
    });
    defer owned.deinit();
    const budget = owned.provider().maxTokensFor(model_override);
    var handle = try owned.provider().sendStream(&HI, "sys", null, null, model_override, null, "");
    defer handle.deinit();
    const registry = switch (owned.client) {
        inline else => |client| &client.abort_registry,
    };
    const idle_limit = registry.slots.items[0].idle_limit_ms;
    while (try handle.next()) |event| switch (event) {
        .text, .thinking => |bytes| a.free(bytes),
        else => {},
    };
    const request = server.lastRequest() orelse return error.NoRequestCaptured;
    return .{ .body = try a.dupe(u8, request.body()), .budget = budget, .body_idle_limit_ms = idle_limit };
}

fn expectNoLimitField(body: []const u8) !void {
    for (LIMIT_FIELDS) |field| try std.testing.expect(std.mem.indexOf(u8, body, field) == null);
}

test "L2 output limit: a user limit on a declared route adds the vendor's field, changes no other byte, and is the local budget" {
    const a = std.testing.allocator;
    const Case = struct { route: Route, added: []const u8 };
    const cases = [_]Case{
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .openai }, .model = "o3" }, .added = ",\"max_completion_tokens\":1234" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .kimi }, .model = "kimi-k3" }, .added = ",\"max_completion_tokens\":1234" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .minimax }, .model = "MiniMax-M3" }, .added = ",\"max_completion_tokens\":1234" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .qwen }, .model = "qwen3.8-max" }, .added = ",\"max_completion_tokens\":1234" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .openrouter }, .model = "deepseek/deepseek-v4-pro" }, .added = ",\"max_completion_tokens\":1234" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-v4-pro" }, .added = ",\"max_tokens\":1234" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .glm }, .model = "glm-5.3" }, .added = ",\"max_tokens\":1234" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .mistral }, .model = "mistral-large" }, .added = ",\"max_tokens\":1234" },
        .{ .route = .{ .kind = .openai, .protocol = .responses, .dialect = .{ .model = .openai }, .model = "gpt-6-astra" }, .added = ",\"max_output_tokens\":1234" },
        .{ .route = .{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "gemini-2.5-pro" }, .added = ",\"generation_config\":{\"maxOutputTokens\":1234}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("model: {s}\n", .{case.route.model});
        const silent = try send(a, case.route, null, true, null);
        defer a.free(silent.body);
        try expectNoLimitField(silent.body);
        try std.testing.expectEqual(@as(u32, HOST_LIMIT), silent.budget);

        const limited = try send(a, case.route, 1234, true, null);
        defer a.free(limited.body);
        try std.testing.expectEqual(@as(u32, 1234), limited.budget);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, limited.body, case.added));
        const stripped = try std.mem.replaceOwned(u8, a, limited.body, case.added, "");
        defer a.free(stripped);
        try std.testing.expectEqualStrings(silent.body, stripped);
    }
}

test "L2 output limit: an undeclared or Metask route sends the same bytes with and without a user limit and keeps its own budget" {
    const a = std.testing.allocator;
    const routes = [_]Route{
        .{ .kind = .openai, .dialect = .{}, .model = "gpt-5" },
        .{ .kind = .openai, .dialect = .{}, .model = "deepseek-chat" },
        .{ .kind = .openai, .dialect = .{ .route = .metask }, .model = "glm-5.3-flash" },
        .{ .kind = .openai, .protocol = .responses, .dialect = .{}, .model = "gpt-5" },
        .{ .kind = .openai, .protocol = .responses, .dialect = .{ .route = .kimi }, .model = "k3" },
        .{ .kind = .gemini, .dialect = .{}, .model = "gemini-2.5-pro" },
    };
    for (routes) |route| {
        errdefer std.debug.print("model: {s}\n", .{route.model});
        const silent = try send(a, route, null, false, null);
        defer a.free(silent.body);
        const limited = try send(a, route, 1234, false, null);
        defer a.free(limited.body);
        try expectNoLimitField(limited.body);
        try std.testing.expectEqualStrings(silent.body, limited.body);
        try std.testing.expectEqual(@as(u32, if (route.kind == .gemini) 8192 else 4096), limited.budget);
        try std.testing.expectEqual(silent.budget, limited.budget);
    }
}

test "L2 output limit: a model entry's declaration covers that model only, in the request and in the budget" {
    const a = std.testing.allocator;
    const route = Route{ .kind = .openai, .protocol = .responses, .dialect = .{ .model = .openai }, .model = "gpt-6-astra" };
    const other = try send(a, route, 1234, false, "house-model");
    defer a.free(other.body);
    try std.testing.expect(std.mem.indexOf(u8, other.body, "\"model\":\"house-model\"") != null);
    try expectNoLimitField(other.body);
    try std.testing.expectEqual(@as(u32, 4096), other.budget);
}

test "L2 output limit: the body idle limit follows a sent limit and ignores one that is not sent" {
    const a = std.testing.allocator;
    const declared = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-v4-pro" };
    const declared_unknown = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-custom" };
    const declared_gemini = Route{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "gemini-2.5-pro" };
    const undeclared = Route{ .kind = .openai, .dialect = .{}, .model = "deepseek-v4-pro" };
    const Case = struct { route: Route, requested: ?u32, scaled_to: u32 };
    for ([_]Case{
        .{ .route = declared, .requested = 12_000, .scaled_to = 12_000 },
        .{ .route = declared, .requested = null, .scaled_to = 4096 },
        .{ .route = declared_unknown, .requested = null, .scaled_to = 4096 },
        .{ .route = declared_gemini, .requested = 12_000, .scaled_to = 12_000 },
        .{ .route = declared_gemini, .requested = null, .scaled_to = 8192 },
        .{ .route = undeclared, .requested = 12_000, .scaled_to = 4096 },
    }) |case| {
        const sent = try send(a, case.route, case.requested, false, null);
        defer a.free(sent.body);
        const want = cc.client_mod.bodyIdleLimitMs(
            cc.client_mod.streamBodyIdleTimeoutMsFromEnv(),
            cc.client_mod.streamIdleTimeoutMsFromEnv(),
            case.scaled_to,
        );
        try std.testing.expectEqual(want, sent.body_idle_limit_ms);
    }
    const official = try sendAt(a, declared, .{ .url = "http://api.deepseek.com" }, .{}, .{}, null);
    defer a.free(official.body);
    try std.testing.expectEqual(cc.client_mod.bodyIdleLimitMs(
        cc.client_mod.streamBodyIdleTimeoutMsFromEnv(),
        cc.client_mod.streamIdleTimeoutMsFromEnv(),
        393_216,
    ), official.body_idle_limit_ms);
}

test "L2 output limit: the run policy's max_tokens reaches a declared route's request and budget, and clearing it removes both" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const workspace = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var server = try harness.MockServer.startCassette(&.{ CHAT_SSE, CHAT_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .openai,
        .dialect = .{ .route = .deepseek },
        .api_key = "key",
        .model = "deepseek-v4-pro",
        .base_url = url,
        .workspace = .{ .root = workspace },
        .allowed_tools = &.{},
    });
    defer session.destroy() catch unreachable;
    const Ignore = struct {
        fn emit(_: *anyopaque, _: cc.session_id.SessionId, _: u64, _: cc.ui_event.CoreEvent) bool {
            return true;
        }
    };
    var state: u8 = 0;
    const sink: cc.agent_session.EventSink = .{ .ctx = &state, .emit = Ignore.emit };

    try session.setRunPolicy(.{ .request_overrides = .{ .max_tokens = 1234 } });
    try std.testing.expectEqual(@as(u32, 1234), session.provider.provider().maxTokens());
    _ = try session.runText(1, "first", 1, sink);
    const limited = server.requestAt(0) orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("1234", limited.jsonField("max_tokens") orelse "");

    try session.setRunPolicy(.{});
    try std.testing.expectEqual(@as(u32, 4096), session.provider.provider().maxTokens());
    _ = try session.runText(2, "second", 1, sink);
    const cleared = server.requestAt(1) orelse return error.NoRequestCaptured;
    try std.testing.expect(cleared.jsonField("max_tokens") == null);
}

fn usageSse(comptime route: Route, comptime prompt_tokens: []const u8) []const u8 {
    return switch (route.kind) {
        .gemini => "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"ok\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":" ++ prompt_tokens ++ ",\"candidatesTokenCount\":1}}\n\n",
        else => switch (route.protocol) {
            .chat_completions => "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":" ++ prompt_tokens ++ ",\"completion_tokens\":1}}\n\ndata: [DONE]\n\n",
            .responses => "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"m\",\"output_index\":0,\"content_index\":0,\"delta\":\"ok\"}\n\n" ++
                "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"usage\":{\"input_tokens\":" ++ prompt_tokens ++ ",\"output_tokens\":1}}}\n\n",
        },
    };
}

const LoopProbe = struct {
    compactions: u32 = 0,
    gated_output: u64 = 0,
    gated_requests: u32 = 0,

    fn emit(ctx: *anyopaque, _: cc.session_id.SessionId, event: cc.ui_backend.CoreEvent) void {
        const self: *LoopProbe = @ptrCast(@alignCast(ctx));
        switch (event) {
            .auto_compact => self.compactions += 1,
            else => {},
        }
    }

    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }

    fn allows(_: *anyopaque) bool {
        return true;
    }

    fn allowsRequest(ctx: *anyopaque, bound: cc.request_gate.RequestBound) bool {
        const self: *LoopProbe = @ptrCast(@alignCast(ctx));
        self.gated_output = bound.max_output_tokens;
        self.gated_requests += 1;
        return true;
    }

    fn run(self: *LoopProbe, a: std.mem.Allocator, conv: *cc.conversation.Conversation, provider: cc.api_provider.Provider) !cc.agent_loop.RunResult {
        const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = false };
        const perm = cc.permission.createContext(.bypass_permissions, a);
        return cc.agent_loop.run(conv, provider, &.{}, &perm, .{
            .max_turns = 2,
            .colorize = false,
            .auto_compact_keep_recent = 1,
            .request_gate = .{ .ctx = @ptrCast(self), .allows_fn = allows, .allows_request_fn = allowsRequest },
        }, &backend, a);
    }
};

fn expectConversationContinues(comptime route: Route, limit: u32, field: []const u8, model_context: ?*const cc.api_model_context.ModelContext) !void {
    cc.core_context_caps.resetForTest();
    defer cc.core_context_caps.resetForTest();
    errdefer std.debug.print("model: {s} limit: {d}\n", .{ route.model, limit });
    const a = std.testing.allocator;
    const reply = comptime usageSse(route, "20000");
    var server = try harness.MockServer.startCassette(&.{ reply, reply, reply }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try cc.api_provider_factory.makeProviderWithOptions(a, route.kind, .{ .fixed = "key" }, route.model, url, route.protocol, .builtin(), .{
        .dialect = route.dialect,
        .limits = .{ .max_tokens_override = limit, .model_context = model_context },
    });
    defer owned.deinit();
    const provider = owned.provider();
    try std.testing.expectEqual(limit, provider.maxTokens());
    try std.testing.expectEqual(@min(limit, provider.maxInputTokens() / 2), provider.outputReserveFor(null));

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "task " ++ "f" ** 80_000);
    var probe = LoopProbe{};
    const sent = try std.fmt.allocPrint(a, "\"{s}\":{d}", .{ field, limit });
    defer a.free(sent);
    for (0..3) |turn| {
        if (turn > 0) try conv.appendText(.user, "next");
        const result = try probe.run(a, &conv, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        try std.testing.expectEqual(turn + 1, server.requestCount());
        const request = server.requestAt(turn) orelse return error.NoRequestCaptured;
        try std.testing.expect(std.mem.indexOf(u8, request.body(), sent) != null);
        try std.testing.expectEqual(@as(u64, limit), probe.gated_output);
    }
    try std.testing.expectEqual(@as(u32, 3), probe.gated_requests);
    try std.testing.expectEqual(@as(u32, 0), probe.compactions);
}

test "L2 output limit: a limit near, at or past a window no Host declared still sends every turn whole and never compacts for it" {
    const a = std.testing.allocator;
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    const gpt = Route{ .kind = .openai, .protocol = .responses, .dialect = .{ .model = .openai }, .model = "gpt-6-astra" };
    const kimi = Route{ .kind = .openai, .dialect = .{ .route = .kimi }, .model = "kimi-k3.1-pro" };
    const qwen = Route{ .kind = .openai, .dialect = .{ .route = .qwen }, .model = "qwen3.8-max" };
    const deepseek = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-chat" };
    const gemini = Route{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "gemini-2.5-pro" };
    for ([_]u32{ 127_000, 128_000, 131_072 }) |limit| try expectConversationContinues(gpt, limit, "max_output_tokens", &bundled);
    try expectConversationContinues(kimi, 131_072, "max_completion_tokens", &bundled);
    try expectConversationContinues(qwen, 131_072, "max_completion_tokens", &bundled);
    try expectConversationContinues(deepseek, 127_000, "max_tokens", &bundled);
    try expectConversationContinues(gemini, 1_000_000, "maxOutputTokens", &bundled);
    try expectConversationContinues(gemini, 1_048_576, "maxOutputTokens", null);
}

test "L2 output limit: a window the Host declares reserves the whole limit, and one at most half of any window is reserved whole" {
    const a = std.testing.allocator;
    var declarations = try cc.image_capability.Declarations.init(a, &.{.{ .model = "declared-model", .max_input_tokens = 200_000 }});
    defer declarations.deinit();
    const Case = struct { model: []const u8, limit: u32, reserve: u32 };
    for ([_]types.ProviderKind{ .openai, .gemini }) |kind| {
        for ([_]Case{
            .{ .model = "declared-model", .limit = 131_072, .reserve = 131_072 },
            .{ .model = "declared-model", .limit = 200_000, .reserve = 200_000 },
            .{ .model = "other-model", .limit = 64_000, .reserve = 64_000 },
        }) |case| {
            var owned = try cc.api_provider_factory.makeProviderWithOptions(a, kind, .{ .fixed = "key" }, case.model, null, .chat_completions, .builtin(), .{
                .dialect = .{ .route = if (kind == .gemini) .gemini else .deepseek },
                .limits = .{ .max_tokens_override = case.limit },
                .capability_declarations = declarations,
            });
            defer owned.deinit();
            try std.testing.expectEqual(case.limit, owned.provider().maxTokens());
            try std.testing.expectEqual(case.reserve, owned.provider().outputReserveFor(null));
            try std.testing.expectEqual(case.reserve, owned.provider().outputReserveFor(case.model));
        }
    }
}

test "L2 output limit: a server that holds an accurate window rejects once, and the learned limit keeps the session going" {
    cc.core_context_caps.resetForTest();
    defer cc.core_context_caps.resetForTest();
    const a = std.testing.allocator;
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    const route = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-chat" };
    const reject = "{\"error\":{\"message\":\"This model's maximum context length is 128000 tokens. However, you requested 140000 tokens (40000 in the messages, 100000 in the completion). Please reduce the length of the messages or completion.\",\"type\":\"invalid_request_error\"}}";
    const reply = comptime usageSse(route, "500");
    var server = try harness.MockServer.startHttpCassette(
        &.{ reject, reply, reply, reply, reply },
        &.{ "HTTP/1.1 400 Bad Request", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" },
    );
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try cc.api_provider_factory.makeProviderWithOptions(a, route.kind, .{ .fixed = "key" }, route.model, url, route.protocol, .builtin(), .{
        .dialect = route.dialect,
        .limits = .{ .max_tokens_override = 100_000, .model_context = &bundled },
    });
    defer owned.deinit();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "ORIGINAL_TASK");
    try conv.appendText(.assistant, "FIRST_ANSWER " ++ "f" ** 75_000);
    try conv.appendText(.user, "follow-up");
    try conv.appendText(.assistant, "SECOND_ANSWER " ++ "f" ** 75_000);
    try conv.appendText(.user, "current request");
    var probe = LoopProbe{};
    for (0..3) |turn| {
        if (turn > 0) try conv.appendText(.user, "next");
        const result = try probe.run(a, &conv, owned.provider());
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        try std.testing.expectEqual(turn + 3, server.requestCount());
        try std.testing.expectEqual(@as(u32, 1), probe.compactions);
    }
    const learned = cc.core_context_caps.lookup(url, route.model) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 28_000), learned.input_cap);
    const rejected = server.requestAt(0) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, rejected.body(), "SECOND_ANSWER") != null);
    const summary = server.requestAt(1) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, summary.body(), "Summarize this conversation") != null);
    const retried = server.requestAt(2) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, retried.body(), "SECOND_ANSWER") == null);
    try std.testing.expect(std.mem.indexOf(u8, retried.body(), "\"max_tokens\":100000") != null);
}

const Endpoint = union(enum) {
    local,
    url: []const u8,
};

const OfficialHost = struct {
    var live_port: std.atomic.Value(u16) = .init(0);

    fn install(port: u16) void {
        live_port.store(port, .release);
        platform.name_lookup.replaceSystemLookupForTest(resolve);
    }

    fn remove() void {
        platform.name_lookup.replaceSystemLookupForTest(null);
    }

    fn resolve(_: std.Io.net.HostName, io: std.Io, answers: *platform.name_lookup.Answers, _: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
        defer answers.close(io);
        const address: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = live_port.load(.acquire) } };
        answers.putOne(io, .{ .address = address }) catch return;
    }
};

fn sendWithLimits(
    a: std.mem.Allocator,
    route: Route,
    limits: cc.api_model_limits.ModelLimitsSource,
    declarations: cc.image_capability.Declarations,
    model_override: ?[]const u8,
) !Sent {
    return sendAt(a, route, .local, limits, declarations, model_override);
}

fn sendAt(
    a: std.mem.Allocator,
    route: Route,
    endpoint: Endpoint,
    limits: cc.api_model_limits.ModelLimitsSource,
    declarations: cc.image_capability.Declarations,
    model_override: ?[]const u8,
) !Sent {
    var server = try harness.MockServer.startCassette(&.{route.sse()}, 0);
    defer server.stop();
    const url = switch (endpoint) {
        .local => try server.urlOwned(a),
        .url => |text| try a.dupe(u8, text),
    };
    defer a.free(url);
    const official = switch (endpoint) {
        .local => false,
        .url => true,
    };
    if (official) OfficialHost.install(server.port);
    defer if (official) OfficialHost.remove();
    var owned = try cc.api_provider_factory.makeProviderWithOptions(a, route.kind, .{ .fixed = "key" }, route.model, url, route.protocol, .builtin(), .{
        .dialect = route.dialect,
        .limits = limits,
        .capability_declarations = declarations,
    });
    defer owned.deinit();
    const budget = owned.provider().maxTokensFor(model_override);
    var handle = try owned.provider().sendStream(&HI, "sys", null, null, model_override, null, "");
    defer handle.deinit();
    const registry = switch (owned.client) {
        inline else => |client| &client.abort_registry,
    };
    const idle_limit = registry.slots.items[0].idle_limit_ms;
    while (try handle.next()) |event| switch (event) {
        .text, .thinking => |bytes| a.free(bytes),
        else => {},
    };
    const request = server.lastRequest() orelse return error.NoRequestCaptured;
    return .{ .body = try a.dupe(u8, request.body()), .budget = budget, .body_idle_limit_ms = idle_limit };
}

test "L2 output limit: known builtin models with no explicit limit emit and reserve their real limit and window at their official endpoint" {
    const a = std.testing.allocator;
    const Case = struct { route: Route, url: []const u8, window: u32, output: u32, added: []const u8 };
    const cases = [_]Case{
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-v4-pro" }, .url = "http://api.deepseek.com", .window = 1_048_576, .output = 393_216, .added = ",\"max_tokens\":393216" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .kimi }, .model = "kimi-k3.1-pro" }, .url = "http://api.moonshot.cn/v1", .window = 1_048_576, .output = 131_072, .added = ",\"max_completion_tokens\":131072" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .minimax }, .model = "MiniMax-M3" }, .url = "http://api.minimax.cn/v1", .window = 1_000_000, .output = 131_072, .added = ",\"max_completion_tokens\":131072" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .glm }, .model = "glm-5.3" }, .url = "http://open.bigmodel.cn/api/coding/paas/v4", .window = 1_000_000, .output = 128_000, .added = ",\"max_tokens\":128000" },
        .{ .route = .{ .kind = .openai, .protocol = .responses, .dialect = .{ .model = .openai }, .model = "gpt-6-astra" }, .url = "http://api.openai.com/v1", .window = 1_050_000, .output = 128_000, .added = ",\"max_output_tokens\":128000" },
        .{ .route = .{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "gemini-4-argon" }, .url = "http://generativelanguage.googleapis.com", .window = 1_048_576, .output = 65_536, .added = ",\"generation_config\":{\"maxOutputTokens\":65536}" },
        .{ .route = .{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "gemini-3.8-flash" }, .url = "http://generativelanguage.googleapis.com", .window = 1_048_576, .output = 65_536, .added = ",\"generation_config\":{\"maxOutputTokens\":65536}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("model: {s}\n", .{case.route.model});
        const sent = try sendAt(a, case.route, .{ .url = case.url }, .{}, .{}, null);
        defer a.free(sent.body);
        try std.testing.expectEqual(case.output, sent.budget);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, sent.body, case.added));
        var owned = try cc.api_provider_factory.makeProviderWithOptions(a, case.route.kind, .{ .fixed = "key" }, case.route.model, case.url, case.route.protocol, .builtin(), .{
            .dialect = case.route.dialect,
        });
        defer owned.deinit();
        try std.testing.expectEqual(case.window, owned.provider().maxInputTokens());
        try std.testing.expectEqual(case.output, owned.provider().outputReserveFor(null));
    }
}

test "L2 output limit: a builtin model behind another endpoint sends the 0.19.3 bytes on OpenAI Chat, OpenAI Responses, Gemini, and DeepSeek Chat" {
    const a = std.testing.allocator;
    const Case = struct { route: Route, url: []const u8, local_budget: u32, added: []const u8 };
    const cases = [_]Case{
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .kimi }, .model = "kimi-k3.1-pro" }, .url = "http://api.moonshot.cn/v1", .local_budget = 4096, .added = ",\"max_completion_tokens\":131072" },
        .{ .route = .{ .kind = .openai, .protocol = .responses, .dialect = .{ .model = .openai }, .model = "gpt-6-astra" }, .url = "http://api.openai.com/v1", .local_budget = 4096, .added = ",\"max_output_tokens\":128000" },
        .{ .route = .{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "gemini-4-argon" }, .url = "http://generativelanguage.googleapis.com", .local_budget = 8192, .added = ",\"generation_config\":{\"maxOutputTokens\":65536}" },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-v4-pro" }, .url = "http://api.deepseek.com", .local_budget = 4096, .added = ",\"max_tokens\":393216" },
    };
    for (cases) |case| {
        errdefer std.debug.print("model: {s}\n", .{case.route.model});
        const official = try sendAt(a, case.route, .{ .url = case.url }, .{}, .{}, null);
        defer a.free(official.body);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, official.body, case.added));
        const local = try sendAt(a, case.route, .local, .{}, .{}, null);
        defer a.free(local.body);
        try expectNoLimitField(local.body);
        try std.testing.expectEqual(case.local_budget, local.budget);
        const without_limit = try std.mem.replaceOwned(u8, a, official.body, case.added, "");
        defer a.free(without_limit);
        try std.testing.expectEqualStrings(local.body, without_limit);
    }
}

test "L2 output limit: an endpoint that only looks like an official host sends no builtin limit, and official spellings do" {
    const a = std.testing.allocator;
    const route = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-v4-pro" };
    const official = [_][]const u8{
        "http://api.deepseek.com",
        "http://API.DeepSeek.COM./",
        "http://api.deepseek.com:443/v1",
    };
    for (official) |url| {
        errdefer std.debug.print("url: {s}\n", .{url});
        const sent = try sendAt(a, route, .{ .url = url }, .{}, .{}, null);
        defer a.free(sent.body);
        try std.testing.expectEqual(@as(u32, 393_216), sent.budget);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, sent.body, ",\"max_tokens\":393216"));
    }
    const look_alike = [_][]const u8{
        "http://api.deepseek.com.evil.com",
        "http://api.deepseek.com.evil.com./v1",
        "http://evil-api.deepseek.com",
        "http://api.deepseek.co",
        "http://my-gateway.example/v1",
    };
    for (look_alike) |url| {
        errdefer std.debug.print("url: {s}\n", .{url});
        const sent = try sendAt(a, route, .{ .url = url }, .{}, .{}, null);
        defer a.free(sent.body);
        try expectNoLimitField(sent.body);
        try std.testing.expectEqual(@as(u32, 4096), sent.budget);
    }
}

test "L2 output limit: an explicit limit on an official endpoint is sent as given and is the budget" {
    const a = std.testing.allocator;
    const route = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-v4-pro" };
    const sent = try sendAt(a, route, .{ .url = "http://api.deepseek.com" }, .{ .max_tokens_override = 1234 }, .{}, null);
    defer a.free(sent.body);
    try std.testing.expectEqual(@as(u32, 1234), sent.budget);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, sent.body, ",\"max_tokens\":1234"));
    try std.testing.expect(std.mem.indexOf(u8, sent.body, "393216") == null);
}

fn windowAt(a: std.mem.Allocator, route: Route, url: []const u8, limits: cc.api_model_limits.ModelLimitsSource, declarations: cc.image_capability.Declarations) !u32 {
    var owned = try cc.api_provider_factory.makeProviderWithOptions(a, route.kind, .{ .fixed = "key" }, route.model, url, route.protocol, .builtin(), .{
        .dialect = route.dialect,
        .limits = limits,
        .capability_declarations = declarations,
    });
    defer owned.deinit();
    return owned.provider().maxInputTokens();
}

test "L2 output limit: a builtin model at a non-official endpoint keeps the 0.19.3 window and sends no output limit" {
    const a = std.testing.allocator;
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    const cases = [_]Route{
        .{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-flash" },
        .{ .kind = .openai, .dialect = .{ .route = .qwen }, .model = "qwen3.8-max" },
        .{ .kind = .openai, .dialect = .{ .route = .qwen }, .model = "qwen3.8-flash" },
        .{ .kind = .openai, .protocol = .responses, .dialect = .{ .model = .openai }, .model = "gpt-6-astra" },
    };
    for (cases) |route| {
        errdefer std.debug.print("model: {s}\n", .{route.model});
        try std.testing.expectEqual(@as(u32, 128_000), try windowAt(a, route, "http://127.0.0.1:9/v1", .{ .model_context = &bundled }, .{}));
        const sent = try sendAt(a, route, .local, .{ .model_context = &bundled }, .{}, null);
        defer a.free(sent.body);
        try expectNoLimitField(sent.body);
        try std.testing.expectEqual(@as(u32, 4096), sent.budget);
    }
}

test "L2 output limit: Qwen 3.8 at its official endpoint has the 1M window and sends no output limit" {
    const a = std.testing.allocator;
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    const Case = struct { model: []const u8, url: []const u8 };
    const cases = [_]Case{
        .{ .model = "qwen3.8-max", .url = "http://dashscope.aliyuncs.com/compatible-mode/v1" },
        .{ .model = "qwen3.8-flash", .url = "http://dashscope-intl.aliyuncs.com/compatible-mode/v1" },
    };
    for (cases) |case| {
        errdefer std.debug.print("model: {s}\n", .{case.model});
        const route = Route{ .kind = .openai, .dialect = .{ .route = .qwen }, .model = case.model };
        try std.testing.expectEqual(@as(u32, 1_000_000), try windowAt(a, route, case.url, .{ .model_context = &bundled }, .{}));
        const sent = try sendAt(a, route, .{ .url = case.url }, .{ .model_context = &bundled }, .{}, null);
        defer a.free(sent.body);
        try expectNoLimitField(sent.body);
        try std.testing.expectEqual(@as(u32, 4096), sent.budget);
    }
}

test "L2 output limit: the official window of the built-in table is 1M for DeepSeek Flash and GPT-6 Astra" {
    const a = std.testing.allocator;
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    const flash = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-flash" };
    try std.testing.expectEqual(@as(u32, 1_048_576), try windowAt(a, flash, "https://api.deepseek.com", .{ .model_context = &bundled }, .{}));
    const astra = Route{ .kind = .openai, .protocol = .responses, .dialect = .{ .model = .openai }, .model = "gpt-6-astra" };
    try std.testing.expectEqual(@as(u32, 1_050_000), try windowAt(a, astra, "https://api.openai.com/v1", .{ .model_context = &bundled }, .{}));
}

test "L2 output limit: at a non-official endpoint a window the user, the service, or the Host declares still wins" {
    const a = std.testing.allocator;
    const route = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-flash" };
    const url = "http://127.0.0.1:9/v1";

    var user = cc.api_model_context.ModelContext.init(a);
    defer user.deinit();
    user.parse("[models]\n\"deepseek-flash\" = 200000\n");
    try std.testing.expectEqual(@as(u32, 200_000), try windowAt(a, route, url, .{ .model_context = &user }, .{}));

    var catalog = cc.api_catalog.Catalog.init(a);
    defer catalog.deinit();
    try catalog.loadFromModelsListJson("{\"data\":[{\"id\":\"deepseek-flash\",\"max_input_tokens\":500000}]}");
    try std.testing.expectEqual(@as(u32, 500_000), try windowAt(a, route, url, .{ .catalog = &catalog }, .{}));

    var declarations = try cc.image_capability.Declarations.init(a, &.{.{ .model = "deepseek-flash", .max_input_tokens = 300_000 }});
    defer declarations.deinit();
    try std.testing.expectEqual(@as(u32, 300_000), try windowAt(a, route, url, .{}, declarations));
}

test "L2 output limit: catalog limits emit min(output, window / 2) and update window on OpenAI Chat, Responses, and Gemini" {
    const a = std.testing.allocator;
    const Case = struct { route: Route, json: []const u8, window: u32, output: u32, added: []const u8 };
    const cases = [_]Case{
        .{
            .route = .{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "proxy-wide" },
            .json = "{\"data\":[{\"id\":\"proxy-wide\",\"max_tokens\":128000,\"max_input_tokens\":1000000}]}",
            .window = 1_000_000,
            .output = 128_000,
            .added = ",\"max_tokens\":128000",
        },
        .{
            .route = .{ .kind = .openai, .dialect = .{ .route = .openai }, .model = "proxy-tight" },
            .json = "{\"data\":[{\"id\":\"proxy-tight\",\"max_tokens\":128000,\"max_input_tokens\":128000}]}",
            .window = 128_000,
            .output = 64_000,
            .added = ",\"max_completion_tokens\":64000",
        },
        .{
            .route = .{ .kind = .openai, .dialect = .{ .route = .openai }, .model = "proxy-no-window" },
            .json = "{\"data\":[{\"id\":\"proxy-no-window\",\"max_tokens\":128000}]}",
            .window = 128_000,
            .output = 64_000,
            .added = ",\"max_completion_tokens\":64000",
        },
        .{
            .route = .{ .kind = .openai, .protocol = .responses, .dialect = .{ .route = .openai }, .model = "proxy-resp" },
            .json = "{\"data\":[{\"id\":\"proxy-resp\",\"max_tokens\":128000,\"max_input_tokens\":128000}]}",
            .window = 128_000,
            .output = 64_000,
            .added = ",\"max_output_tokens\":64000",
        },
        .{
            .route = .{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "proxy-gem" },
            .json = "{\"data\":[{\"id\":\"proxy-gem\",\"max_tokens\":200000,\"max_input_tokens\":200000}]}",
            .window = 200_000,
            .output = 100_000,
            .added = ",\"generation_config\":{\"maxOutputTokens\":100000}",
        },
        .{
            .route = .{ .kind = .openai, .dialect = .{ .route = .qwen }, .model = "qwen3.8-max" },
            .json = "{\"data\":[{\"id\":\"qwen3.8-max\",\"max_tokens\":131072,\"max_input_tokens\":1000000}]}",
            .window = 1_000_000,
            .output = 131_072,
            .added = ",\"max_completion_tokens\":131072",
        },
    };
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    for (cases) |case| {
        errdefer std.debug.print("model: {s}\n", .{case.route.model});
        var catalog = cc.api_catalog.Catalog.init(a);
        defer catalog.deinit();
        try catalog.loadFromModelsListJson(case.json);
        const sent = try sendWithLimits(a, case.route, .{ .catalog = &catalog, .model_context = &bundled }, .{}, null);
        defer a.free(sent.body);
        try std.testing.expectEqual(case.output, sent.budget);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, sent.body, case.added));
        var owned = try cc.api_provider_factory.makeProviderWithOptions(a, case.route.kind, .{ .fixed = "key" }, case.route.model, null, case.route.protocol, .builtin(), .{
            .dialect = case.route.dialect,
            .limits = .{ .catalog = &catalog, .model_context = &bundled },
        });
        defer owned.deinit();
        try std.testing.expectEqual(case.window, owned.provider().maxInputTokens());
        try std.testing.expectEqual(case.output, owned.provider().outputReserveFor(null));
        const pressure = cc.core_context_pressure.ContextPressure.fromModel(owned.provider().maxInputTokens(), owned.provider().outputReserveFor(null), null, 1_000);
        try std.testing.expect(!pressure.isAtBlockingLimit());
        try std.testing.expect(pressure.effective_context_window >= case.window / 2);
    }
}

test "L2 output limit: unknown models, Qwen 3.8 away from its official endpoint, window-only catalog entries, and undeclared or refusing routes omit output limits" {
    const a = std.testing.allocator;
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    var window_only = cc.api_catalog.Catalog.init(a);
    defer window_only.deinit();
    try window_only.loadFromModelsListJson("{\"data\":[{\"id\":\"window-only-model\",\"max_input_tokens\":500000}]}");
    var full_catalog = cc.api_catalog.Catalog.init(a);
    defer full_catalog.deinit();
    try full_catalog.loadFromModelsListJson("{\"data\":[{\"id\":\"gpt-6-astra\",\"max_tokens\":128000,\"max_input_tokens\":1050000},{\"id\":\"deepseek-v4-pro\",\"max_tokens\":393216,\"max_input_tokens\":1048576}]}");

    const OmittedCase = struct { route: Route, catalog: ?*const cc.api_catalog.Catalog, expected_window: u32, expected_output: u32 };
    const cases = [_]OmittedCase{
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .openai }, .model = "o3" }, .catalog = null, .expected_window = 200_000, .expected_output = 4096 },
        .{ .route = .{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "gemini-2.5-pro" }, .catalog = null, .expected_window = 1_000_000, .expected_output = 8192 },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .qwen }, .model = "qwen3.8-max" }, .catalog = null, .expected_window = 128_000, .expected_output = 4096 },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "window-only-model" }, .catalog = &window_only, .expected_window = 500_000, .expected_output = 4096 },
        .{ .route = .{ .kind = .openai, .dialect = .{}, .model = "deepseek-v4-pro" }, .catalog = &full_catalog, .expected_window = 1_048_576, .expected_output = 4096 },
        .{ .route = .{ .kind = .openai, .protocol = .responses, .dialect = .{ .route = .openai, .request_profile = .chatgpt_codex }, .model = "gpt-6-astra" }, .catalog = &full_catalog, .expected_window = 1_050_000, .expected_output = 4096 },
        .{ .route = .{ .kind = .openai, .dialect = .{ .route = .metask }, .model = "deepseek-v4-pro" }, .catalog = &full_catalog, .expected_window = 1_048_576, .expected_output = 4096 },
    };
    for (cases) |case| {
        errdefer std.debug.print("model: {s}\n", .{case.route.model});
        const sent = try sendWithLimits(a, case.route, .{ .catalog = case.catalog, .model_context = &bundled }, .{}, null);
        defer a.free(sent.body);
        try expectNoLimitField(sent.body);
        try std.testing.expectEqual(case.expected_output, sent.budget);
        var owned = try cc.api_provider_factory.makeProviderWithOptions(a, case.route.kind, .{ .fixed = "key" }, case.route.model, null, case.route.protocol, .builtin(), .{
            .dialect = case.route.dialect,
            .limits = .{ .catalog = case.catalog, .model_context = &bundled },
        });
        defer owned.deinit();
        try std.testing.expectEqual(case.expected_window, owned.provider().maxInputTokens());
    }
}

test "L2 output limit: builtin profile limit does not override a matching host declaration and host declaration stays unsent" {
    const a = std.testing.allocator;
    var declarations = try cc.image_capability.Declarations.init(a, &.{.{ .model = "deepseek-v4-pro", .max_tokens = HOST_LIMIT, .max_input_tokens = 300_000 }});
    defer declarations.deinit();
    const route = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-v4-pro" };
    const sent = try sendWithLimits(a, route, .{}, declarations, null);
    defer a.free(sent.body);
    try expectNoLimitField(sent.body);
    try std.testing.expectEqual(@as(u32, HOST_LIMIT), sent.budget);
}

const CutWire = enum { anthropic, chat, responses, bedrock };

const Call = struct { name: []const u8, arguments: []const u8 };

fn bedrockFrames(arena: std.mem.Allocator, events: []const [2][]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (events) |event| try out.appendSlice(arena, try cc.api_aws_event_stream.encodeEvent(arena, event[0], event[1]));
    return out.items;
}

fn quoted(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, text, .{});
}

fn cutReply(arena: std.mem.Allocator, wire: CutWire, calls: []const Call) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var frames: std.ArrayList([2][]const u8) = .empty;
    if (wire == .anthropic) try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n");
    if (wire == .bedrock) try frames.append(arena, .{ "messageStart", "{\"role\":\"assistant\"}" });
    for (calls, 0..) |call, index| {
        const arguments = try quoted(arena, call.arguments);
        switch (wire) {
            .anthropic => try w.print("data: {{\"type\":\"content_block_start\",\"index\":{0d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"call_{0d}\",\"name\":\"{1s}\",\"input\":{{}}}}}}\n\n" ++
                "data: {{\"type\":\"content_block_delta\",\"index\":{0d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{2s}}}}}\n\ndata: {{\"type\":\"content_block_stop\",\"index\":{0d}}}\n\n", .{ index, call.name, arguments }),
            .chat => try w.print("data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":{0d},\"id\":\"call_{0d}\",\"type\":\"function\",\"function\":{{\"name\":\"{1s}\",\"arguments\":{2s}}}}}]}}}}]}}\n\n", .{ index, call.name, arguments }),
            .responses => try w.print("data: {{\"type\":\"response.output_item.added\",\"output_index\":{0d},\"item\":{{\"type\":\"function_call\",\"id\":\"fc_{0d}\",\"call_id\":\"call_{0d}\",\"name\":\"{1s}\",\"arguments\":\"\"}}}}\n\n" ++
                "data: {{\"type\":\"response.function_call_arguments.delta\",\"output_index\":{0d},\"delta\":{2s}}}\n\n", .{ index, call.name, arguments }),
            .bedrock => {
                try frames.append(arena, .{ "contentBlockStart", try std.fmt.allocPrint(arena, "{{\"contentBlockIndex\":{0d},\"start\":{{\"toolUse\":{{\"toolUseId\":\"call_{0d}\",\"name\":\"{1s}\"}}}}}}", .{ index, call.name }) });
                try frames.append(arena, .{ "contentBlockDelta", try std.fmt.allocPrint(arena, "{{\"contentBlockIndex\":{d},\"delta\":{{\"toolUse\":{{\"input\":{s}}}}}}}", .{ index, arguments }) });
                try frames.append(arena, .{ "contentBlockStop", try std.fmt.allocPrint(arena, "{{\"contentBlockIndex\":{d}}}", .{index}) });
            },
        }
    }
    switch (wire) {
        .anthropic => try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":4}}\n\ndata: {\"type\":\"message_stop\"}\n\n"),
        .chat => try w.writeAll("data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n"),
        .responses => try w.writeAll("data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"r\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}\n\n"),
        .bedrock => {
            try frames.append(arena, .{ "messageStop", "{\"stopReason\":\"max_tokens\"}" });
            try frames.append(arena, .{ "metadata", "{\"usage\":{\"inputTokens\":3,\"outputTokens\":1}}" });
            return bedrockFrames(arena, frames.items);
        },
    }
    return out.written();
}

fn finalReply(arena: std.mem.Allocator, wire: CutWire) ![]const u8 {
    return switch (wire) {
        .anthropic => "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":4}}\n\ndata: {\"type\":\"message_stop\"}\n\n",
        .chat => CHAT_SSE,
        .responses => RESPONSES_SSE,
        .bedrock => bedrockFrames(arena, &.{
            .{ "messageStart", "{\"role\":\"assistant\"}" },
            .{ "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"ok\"}}" },
            .{ "contentBlockStop", "{\"contentBlockIndex\":0}" },
            .{ "messageStop", "{\"stopReason\":\"end_turn\"}" },
        }),
    };
}

const CutRun = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8 = "",
    server: *harness.MockServer = undefined,
    stop_reason: cc.agent_loop.StopReason = undefined,
    detail: ?cc.api_model_error.Detail = null,
    conversation: cc.conversation.Conversation,
    offered: []const cc.json_mod.ToolDefinition = &.{},

    fn init(self: *CutRun) !void {
        self.* = .{ .arena_state = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}), .conversation = .init(std.testing.allocator) };
        const arena = self.arena_state.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real = root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)];
        const escaped = try quoted(arena, real);
        self.root = escaped[1 .. escaped.len - 1];
    }

    fn deinit(self: *CutRun) void {
        self.conversation.deinit();
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn write(self: *CutRun, name: []const u8, comptime tail: []const u8) !Call {
        return .{ .name = "Write", .arguments = try std.fmt.allocPrint(self.arena_state.allocator(), "{{\"file_path\":\"{s}/{s}\"{s}", .{ self.root, name, tail }) };
    }

    fn exists(self: *CutRun, name: []const u8) bool {
        self.tmp.dir.access(std.testing.io, name, .{}) catch return false;
        return true;
    }

    fn go(self: *CutRun, wire: CutWire, replies: []const []const u8, max_turns: u32) !void {
        const a = std.testing.allocator;
        const arena = self.arena_state.allocator();
        self.server = try harness.MockServer.startCassette(replies, 0);
        const url = try self.server.urlOwned(arena);
        const base = if (wire == .bedrock) url[0..std.mem.indexOf(u8, url, "/v1/").?] else url;
        const kind: types.ProviderKind = switch (wire) {
            .anthropic => .anthropic,
            .chat, .responses => .openai,
            .bedrock => .bedrock,
        };
        const model = if (wire == .bedrock) "us.anthropic.claude-sonnet-4-6" else "test-model";
        var owned = try cc.api_provider_factory.makeProviderWithOptions(a, kind, .{ .fixed = "key" }, model, base, if (wire == .responses) .responses else .chat_completions, .builtin(), .{});
        defer owned.deinit();
        try self.conversation.appendText(.user, "write the report");
        var render = cc.writer_backend.WriterBackend.initNull();
        const perm = cc.permission.createContext(.bypass_permissions, a);
        const result = try cc.agent_loop.run(&self.conversation, owned.provider(), self.offered, &perm, .{ .max_turns = max_turns, .colorize = false, .model_error_out = &self.detail }, &render.backend(), a);
        self.stop_reason = result.stop_reason;
    }

    fn toolResults(self: *CutRun) ![]const cc.message.ToolResult {
        var out: std.ArrayList(cc.message.ToolResult) = .empty;
        for (self.conversation.messages.items) |message| for (message.blocks) |block| switch (block) {
            .tool_result => |result| try out.append(self.arena_state.allocator(), result),
            .tool_use => |call| {
                var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, call.input, .{});
                parsed.deinit();
            },
            else => {},
        };
        return out.items;
    }
};

const CUT_TAILS = [_][]const u8{ ",\"content\":\"the first half of a long", ",\"content\":\"whole text, missing only the brace\"" };

test "L2 output limit: a tool call the limit cut off does not run and the model is told why, while its complete sibling runs, on every wire" {
    inline for (std.meta.tags(CutWire)) |wire| inline for (CUT_TAILS) |tail| {
        errdefer std.debug.print("wire: {s} tail: {s}\n", .{ @tagName(wire), tail });
        var case: CutRun = undefined;
        try case.init();
        defer case.deinit();
        const arena = case.arena_state.allocator();
        const calls = [_]Call{ try case.write("whole.txt", ",\"content\":\"complete\"}"), try case.write("cut.txt", tail) };
        try case.go(wire, &.{ try cutReply(arena, wire, &calls), try finalReply(arena, wire) }, 4);
        defer case.server.stop();

        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, case.stop_reason);
        try std.testing.expect(case.exists("whole.txt"));
        try std.testing.expect(!case.exists("cut.txt"));
        const results = try case.toolResults();
        try std.testing.expectEqual(@as(usize, 2), results.len);
        try std.testing.expect(!results[0].is_error);
        try std.testing.expect(results[1].is_error);
        const told = "the response reached the output token limit before the arguments of this call were complete, so it did not run";
        try std.testing.expect(std.mem.indexOf(u8, results[1].content, told) != null);
        const second = case.server.requestAt(1) orelse return error.NoRequestCaptured;
        try std.testing.expect(std.mem.indexOf(u8, second.body(), told) != null);
    };
}

test "L2 output limit: a command whose timeout the limit cut short does not run" {
    var case: CutRun = undefined;
    try case.init();
    defer case.deinit();
    const arena = case.arena_state.allocator();
    const whole = Call{ .name = "Bash", .arguments = "{\"command\":\"echo WHOLE_RAN\",\"timeout\":60000}" };
    const cut = Call{ .name = "Bash", .arguments = "{\"command\":\"echo CUT_RAN\",\"timeout\":600" };
    try case.go(.anthropic, &.{ try cutReply(arena, .anthropic, &.{ whole, cut }), try finalReply(arena, .anthropic) }, 4);
    defer case.server.stop();
    const results = try case.toolResults();
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expect(std.mem.indexOf(u8, results[0].content, "WHOLE_RAN") != null);
    try std.testing.expect(std.mem.indexOf(u8, results[1].content, "CUT_RAN") == null);
    try std.testing.expect(std.mem.indexOf(u8, results[1].content, "ToolArgumentsTruncated") != null);
}

test "L2 output limit: a last call that lost all its arguments does not run, and a tool that takes none does, on every wire" {
    inline for (std.meta.tags(CutWire)) |wire| inline for (.{ .{ "Write", true }, .{ "TaskList", false } }) |last| {
        errdefer std.debug.print("wire: {s} last: {s}\n", .{ @tagName(wire), last[0] });
        var case: CutRun = undefined;
        try case.init();
        defer case.deinit();
        const arena = case.arena_state.allocator();
        const calls = [_]Call{ try case.write("whole.txt", ",\"content\":\"complete\"}"), .{ .name = last[0], .arguments = "" } };
        case.offered = try cc.tools.toToolDefinitions(arena);
        try case.go(wire, &.{ try cutReply(arena, wire, &calls), try finalReply(arena, wire) }, 4);
        defer case.server.stop();
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, case.stop_reason);
        try std.testing.expect(case.exists("whole.txt"));
        const results = try case.toolResults();
        try std.testing.expectEqual(@as(usize, 2), results.len);
        errdefer std.debug.print("result: {s}\n", .{results[1].content});
        try std.testing.expectEqual(last[1], std.mem.indexOf(u8, results[1].content, "ToolArgumentsTruncated") != null);
    };
}

test "L2 output limit: a Gemini call that arrives whole runs even when the turn ends on the limit" {
    const a = std.testing.allocator;
    var case: CutRun = undefined;
    try case.init();
    defer case.deinit();
    const arena = case.arena_state.allocator();
    const call = try case.write("whole.txt", ",\"content\":\"complete\"}");
    const reply = try std.fmt.allocPrint(arena, "data: {{\"candidates\":[{{\"content\":{{\"role\":\"model\",\"parts\":[{{\"functionCall\":{{\"name\":\"Write\",\"args\":{s}}}}}]}},\"finishReason\":\"MAX_TOKENS\"}}]}}\n\n", .{call.arguments});
    var server = try harness.MockServer.startCassette(&.{ reply, GEMINI_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    var owned = try cc.api_provider_factory.makeProviderWithOptions(a, .gemini, .{ .fixed = "key" }, "gemini-2.5-pro", url, .chat_completions, .builtin(), .{});
    defer owned.deinit();
    try case.conversation.appendText(.user, "write the report");
    var render = cc.writer_backend.WriterBackend.initNull();
    const perm = cc.permission.createContext(.bypass_permissions, a);
    const result = try cc.agent_loop.run(&case.conversation, owned.provider(), &.{}, &perm, .{ .max_turns = 4, .colorize = false }, &render.backend(), a);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expect(case.exists("whole.txt"));
}

test "L2 output limit: tool calls cut off turn after turn stop the run after three retries and say why" {
    inline for (std.meta.tags(CutWire)) |wire| {
        errdefer std.debug.print("wire: {s}\n", .{@tagName(wire)});
        var case: CutRun = undefined;
        try case.init();
        defer case.deinit();
        const arena = case.arena_state.allocator();
        const cut = try cutReply(arena, wire, &.{try case.write("cut.txt", CUT_TAILS[0])});
        try case.go(wire, &.{ cut, cut, cut, cut, cut, cut, cut, cut }, 8);
        defer case.server.stop();
        try std.testing.expectEqual(@as(usize, 4), case.server.requestCount());
        try std.testing.expectEqual(cc.agent_loop.StopReason.max_tokens_exhausted, case.stop_reason);
        const detail = case.detail orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(cc.api_model_error.Category.output_limit, detail.category);
        try std.testing.expect(std.mem.indexOf(u8, detail.view().message, "tool calls") != null);
        const results = try case.toolResults();
        try std.testing.expectEqual(@as(usize, 4), results.len);
    }
}

test "L2 output limit: a turn that is not cut off starts the count of cut tool calls again" {
    var case: CutRun = undefined;
    try case.init();
    defer case.deinit();
    const arena = case.arena_state.allocator();
    const cut = try cutReply(arena, .chat, &.{try case.write("cut.txt", CUT_TAILS[0])});
    const whole = try cutReply(arena, .chat, &.{try case.write("whole.txt", ",\"content\":\"complete\"}")});
    try case.go(.chat, &.{ cut, cut, cut, whole, cut, cut, cut, try finalReply(arena, .chat) }, 10);
    defer case.server.stop();
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, case.stop_reason);
    try std.testing.expectEqual(@as(usize, 8), case.server.requestCount());
}

const CAPPED = Route{ .kind = .openai, .dialect = .{ .route = .deepseek }, .model = "deepseek-chat" };
const CAPPED_REJECT = "{\"error\":{\"message\":\"This model's maximum context length is 128000 tokens. However, you requested 140000 tokens (40000 in the messages, 100000 in the completion). Please reduce the length of the messages or completion.\",\"type\":\"invalid_request_error\"}}";
const ANTHROPIC_WORDING_REJECT = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"input length and `max_tokens` exceed context limit: 40000 + 100000 > 128000, decrease input length or `max_tokens` and try again\"}}";
const UNNUMBERED_REJECT = "{\"error\":{\"message\":\"context length exceeded\",\"type\":\"invalid_request_error\"}}";
const BAD_REQUEST = "HTTP/1.1 400 Bad Request";
const OK = "HTTP/1.1 200 OK";

const CappedRun = struct {
    stop_reason: cc.agent_loop.StopReason,
    compactions: u32,
    detail: ?cc.api_model_error.Detail,

    fn go(url: []const u8, limit: ?u32, model_context: *const cc.api_model_context.ModelContext, conv: *cc.conversation.Conversation, system: ?[]const u8) !CappedRun {
        const a = std.testing.allocator;
        var owned = try cc.api_provider_factory.makeProviderWithOptions(a, CAPPED.kind, .{ .fixed = "key" }, CAPPED.model, url, CAPPED.protocol, .builtin(), .{
            .dialect = CAPPED.dialect,
            .limits = .{ .max_tokens_override = limit, .model_context = model_context },
        });
        defer owned.deinit();
        var probe = LoopProbe{};
        const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&probe), .emit = LoopProbe.emit, .poll = LoopProbe.poll, .supports_async_wait_notice = false };
        const perm = cc.permission.createContext(.bypass_permissions, a);
        var detail: ?cc.api_model_error.Detail = null;
        const result = try cc.agent_loop.run(conv, owned.provider(), &.{}, &perm, .{
            .max_turns = 2,
            .colorize = false,
            .auto_compact_keep_recent = 1,
            .system_prompt = system,
            .model_error_out = &detail,
        }, &backend, a);
        return .{ .stop_reason = result.stop_reason, .compactions = probe.compactions, .detail = detail };
    }
};

fn longConversation(conv: *cc.conversation.Conversation) !void {
    try conv.appendText(.user, "ORIGINAL_TASK");
    try conv.appendText(.assistant, "FIRST_ANSWER " ++ "f" ** 75_000);
    try conv.appendText(.user, "follow-up");
    try conv.appendText(.assistant, "SECOND_ANSWER " ++ "f" ** 75_000);
    try conv.appendText(.user, "current request");
}

test "L2 output limit: what a large limit taught about the window no longer holds once the limit is lowered or gone" {
    const a = std.testing.allocator;
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    const reply = comptime usageSse(CAPPED, "500");
    for ([_][]const u8{ CAPPED_REJECT, ANTHROPIC_WORDING_REJECT, UNNUMBERED_REJECT }) |reject| for ([_]?u32{ null, 8_000 }) |later| {
        errdefer std.debug.print("reject: {s} later: {?d}\n", .{ reject, later });
        cc.core_context_caps.resetForTest();
        defer cc.core_context_caps.resetForTest();
        var server = try harness.MockServer.startHttpCassette(&.{ reject, reply, reply, reply }, &.{ BAD_REQUEST, OK, OK, OK });
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        {
            var conv = cc.conversation.Conversation.init(a);
            defer conv.deinit();
            try longConversation(&conv);
            const limited = try CappedRun.go(url, 100_000, &bundled, &conv, null);
            try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, limited.stop_reason);
            try std.testing.expectEqual(@as(u32, 1), limited.compactions);
            try std.testing.expectEqual(@as(usize, 3), server.requestCount());
        }
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try longConversation(&conv);
        const free = try CappedRun.go(url, later, &bundled, &conv, null);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, free.stop_reason);
        try std.testing.expectEqual(@as(u32, 0), free.compactions);
        try std.testing.expectEqual(@as(usize, 4), server.requestCount());
        const sent = server.requestAt(3) orelse return error.NoRequestCaptured;
        try std.testing.expect(std.mem.indexOf(u8, sent.body(), "FIRST_ANSWER") != null);
    };
}

test "L2 output limit: a limit that fills the window ends the run with that reason, keeps the history, and stops mattering once it is lowered" {
    const a = std.testing.allocator;
    cc.core_context_caps.resetForTest();
    defer cc.core_context_caps.resetForTest();
    var bundled = cc.api_model_context.ModelContext.init(a);
    defer bundled.deinit();
    bundled.parse(cc.api_model_context.BUNDLED);
    const reject = "{\"error\":{\"message\":\"This model's maximum context length is 128000 tokens. However, you requested 139000 tokens (12000 in the messages, 127000 in the completion). Please reduce the length of the messages or completion.\",\"type\":\"invalid_request_error\"}}";
    const reply = comptime usageSse(CAPPED, "12000");
    var server = try harness.MockServer.startHttpCassette(&.{ reject, reply, reply, reply, reply, reply }, &.{ BAD_REQUEST, OK, OK, OK, OK, OK });
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const system = "s" ** 40_000;
    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "ORIGINAL_TASK");
    try conv.appendText(.assistant, "FIRST_ANSWER " ++ "f" ** 4_000);
    try conv.appendText(.user, "current request");
    for (0..2) |attempt| {
        if (attempt > 0) try conv.appendText(.user, "try again");
        const crowded = try CappedRun.go(url, 127_000, &bundled, &conv, system);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, crowded.stop_reason);
        try std.testing.expectEqual(@as(u32, 0), crowded.compactions);
        try std.testing.expectEqual(@as(usize, 0), conv.compact_boundary);
        const detail = crowded.detail orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(cc.api_model_error.Category.context_window, detail.category);
        const message = detail.view().message;
        for ([_][]const u8{ "output limit", "127000", "128000", "--max-tokens", "max_tokens" }) |part| {
            errdefer std.debug.print("attempt {d} message: {s}\n", .{ attempt, message });
            try std.testing.expect(std.mem.indexOf(u8, message, part) != null);
        }
        if (attempt == 0) try std.testing.expect(std.mem.indexOf(u8, message, "However, you requested 139000 tokens") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());

    try conv.appendText(.user, "without the limit");
    const free = try CappedRun.go(url, null, &bundled, &conv, system);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, free.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
}

const WindowRoute = struct {
    name: []const u8,
    kind: types.ProviderKind,
    dialect: Declaration = .{},
    model: []const u8,
    declared_window: ?u32 = null,

    const messages = WindowRoute{ .name = "messages", .kind = .anthropic, .model = "claude-sonnet-4-6" };
    const bedrock = WindowRoute{ .name = "bedrock", .kind = .bedrock, .model = "us.anthropic.claude-sonnet-4-6" };
    const declared = WindowRoute{ .name = "host window", .kind = .openai, .dialect = CAPPED.dialect, .model = "deepseek-v4-pro", .declared_window = 200_000 };

    fn reply(self: WindowRoute, arena: std.mem.Allocator) ![]const u8 {
        return finalReply(arena, switch (self.kind) {
            .anthropic => .anthropic,
            .bedrock => .bedrock,
            else => .chat,
        });
    }

    fn run(self: WindowRoute, url: []const u8, limit: ?u32, prompt: []const u8) !CappedRun {
        const a = std.testing.allocator;
        var declarations: cc.image_capability.Declarations = if (self.declared_window) |window|
            try .init(a, &.{.{ .model = self.model, .max_input_tokens = window }})
        else
            .{};
        defer declarations.deinit();
        const base = if (self.kind == .bedrock) url[0..std.mem.indexOf(u8, url, "/v1/").?] else url;
        var owned = try cc.api_provider_factory.makeProviderWithOptions(a, self.kind, .{ .fixed = "key" }, self.model, base, .chat_completions, .builtin(), .{
            .dialect = self.dialect,
            .limits = .{ .max_tokens_override = limit },
            .capability_declarations = declarations,
        });
        defer owned.deinit();
        try std.testing.expectEqual(@as(u32, 200_000), owned.provider().maxInputTokens());
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, prompt);
        var probe = LoopProbe{};
        const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&probe), .emit = LoopProbe.emit, .poll = LoopProbe.poll, .supports_async_wait_notice = false };
        const perm = cc.permission.createContext(.bypass_permissions, a);
        var detail: ?cc.api_model_error.Detail = null;
        const result = try cc.agent_loop.run(&conv, owned.provider(), &.{}, &perm, .{ .max_turns = 2, .colorize = false, .system_prompt = "s" ** 40_000, .model_error_out = &detail }, &backend, a);
        return .{ .stop_reason = result.stop_reason, .compactions = probe.compactions, .detail = detail };
    }
};

fn failureMessage(run: *const CappedRun) ![]const u8 {
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, run.stop_reason);
    try std.testing.expectEqual(@as(u32, 0), run.compactions);
    if (run.detail) |*detail| return detail.view().message;
    return error.TestUnexpectedResult;
}

const BLAMES_OUTPUT_LIMIT = "The output limit of ";

fn expectOutputLimitNotBlamed(stated: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]WindowRoute{ .messages, .bedrock }) |route| {
        errdefer std.debug.print("route: {s} stated: {s}\n", .{ route.name, stated });
        cc.core_context_caps.resetForTest();
        defer cc.core_context_caps.resetForTest();
        const refusal = if (route.kind == .bedrock)
            try std.fmt.allocPrint(arena, "{{\"message\":\"{s}\"}}", .{stated})
        else
            try std.fmt.allocPrint(arena, "{{\"type\":\"error\",\"error\":{{\"type\":\"invalid_request_error\",\"message\":\"{s}\"}}}}", .{stated});
        const ok = try route.reply(arena);
        var server = try harness.MockServer.startHttpCassette(&.{ refusal, ok, ok }, &.{ BAD_REQUEST, OK, OK });
        defer server.stop();
        const url = try server.urlOwned(arena);

        const refused = try route.run(url, null, "hi");
        errdefer std.debug.print("message: {s}\n", .{if (refused.detail) |*detail| detail.view().message else "none"});
        try std.testing.expectEqualStrings(stated, try failureMessage(&refused));
        const next = try route.run(url, null, "hello again");
        errdefer std.debug.print("next: {s}\n", .{if (next.detail) |*detail| detail.view().message else "none"});
        try std.testing.expect(std.mem.indexOf(u8, try failureMessage(&next), BLAMES_OUTPUT_LIMIT) == null);
    }
}

test "L2 output limit: a refusal without numbers is not blamed on an output limit that leaves room" {
    try expectOutputLimitNotBlamed("prompt is too long");
}

test "L2 output limit: a refusal that states an input limit is not blamed on the output limit" {
    try expectOutputLimitNotBlamed("prompt is too long: 12000 tokens > 8000 maximum");
}

test "L2 output limit: a limit that fills the window is sent once, blamed once refused with or without numbers, and works once lowered, on every route that reserves it whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const words = [_][]const u8{ "prompt is too long", "input length and max_tokens exceed context limit: 12000 + 199000 > 200000" };
    for ([_]WindowRoute{ .messages, .bedrock, .declared }) |route| for (words) |stated| {
        errdefer std.debug.print("route: {s} stated: {s}\n", .{ route.name, stated });
        cc.core_context_caps.resetForTest();
        defer cc.core_context_caps.resetForTest();
        const refusal = if (route.kind == .bedrock)
            try std.fmt.allocPrint(arena, "{{\"message\":\"{s}\"}}", .{stated})
        else
            try std.fmt.allocPrint(arena, "{{\"type\":\"error\",\"error\":{{\"type\":\"invalid_request_error\",\"message\":\"{s}\"}}}}", .{stated});
        const ok = try route.reply(arena);
        var server = try harness.MockServer.startHttpCassette(&.{ refusal, ok, ok }, &.{ BAD_REQUEST, OK, OK });
        defer server.stop();
        const url = try server.urlOwned(arena);

        const refused = try route.run(url, 199_000, "hi");
        const first = try failureMessage(&refused);
        errdefer std.debug.print("message: {s}\n", .{first});
        try std.testing.expect(std.mem.startsWith(u8, first, BLAMES_OUTPUT_LIMIT ++ "199000 tokens leaves only 1000 of the model's 200000-token context window"));
        try std.testing.expect(std.mem.endsWith(u8, first, stated));
        try std.testing.expect(std.mem.indexOf(u8, server.requestAt(0).?.body(), "199000") != null);
        const again = try route.run(url, 199_000, "hello again");
        try std.testing.expect(std.mem.startsWith(u8, try failureMessage(&again), BLAMES_OUTPUT_LIMIT));
        try std.testing.expectEqual(@as(usize, 1), server.requestCount());
        const lowered = try route.run(url, 8_000, "hello again");
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, lowered.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    };
}
