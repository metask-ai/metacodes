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
