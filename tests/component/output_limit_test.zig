const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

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
    const declared_gemini = Route{ .kind = .gemini, .dialect = .{ .route = .gemini }, .model = "gemini-2.5-pro" };
    const undeclared = Route{ .kind = .openai, .dialect = .{}, .model = "deepseek-v4-pro" };
    const Case = struct { route: Route, requested: ?u32, scaled_to: u32 };
    for ([_]Case{
        .{ .route = declared, .requested = 12_000, .scaled_to = 12_000 },
        .{ .route = declared, .requested = null, .scaled_to = 4096 },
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
    try expectNoLimitField(cleared.body());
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
        const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(self), .emit = emit, .poll = poll };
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
    try std.testing.expectEqual(provider.maxInputTokens() / 2, provider.outputReserveFor(null));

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
