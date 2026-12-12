const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

const ANTHROPIC_END_TURN_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const ANTHROPIC_THINKING_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"step-a\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const OPENAI_END_TURN_SSE =
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

const OPENAI_THINKING_SSE =
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"plan-step\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

const METASK_MODELS_JSON =
    \\{"object":"list","data":[
    \\{"id":"hy4-flash","display_name":"HY4 Flash","max_input_tokens":200000,"max_tokens":32768,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},"reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true,"status":"supported"}}}},
    \\{"id":"DeepSeek-V4.1-Flash-1017","display_name":"DeepSeek V4.1 Flash","max_input_tokens":1000000,"max_tokens":131072,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},"reasoning":{"supported":true,"translated":true,"efforts":["low","high","max"],"default_effort":"high","disable":{"supported":true,"status":"supported"}}}},
    \\{"id":"glm-5.3-flash","display_name":"GLM 5.3 Flash","max_input_tokens":1048576,"max_tokens":131072,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},"reasoning":{"supported":true,"translated":true,"efforts":["minimal","low","medium","high","xhigh","max"],"default_effort":"max","disable":{"supported":false,"status":"unsupported"}}}},
    \\{"id":"mimo-v2.6-pro","display_name":"MiMo V2.6 Pro","max_input_tokens":262144,"max_tokens":32768,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},"reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"none","disable":{"supported":true,"status":"supported"}}}},
    \\{"id":"gemini-3.8-flash","display_name":"Gemini 3.8 Flash","max_input_tokens":1000000,"max_tokens":65536,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}}}}
    \\]}
;

const FIVE_MODELS = [_][]const u8{
    "hy4-flash",
    "DeepSeek-V4.1-Flash-1017",
    "glm-5.3-flash",
    "mimo-v2.6-pro",
    "gemini-3.8-flash",
};

const FAKE_KEY = "sk-loopback-test-only";
const STRICT_SKILL = cc.api_capability_activation.STRICT_SKILL_SECTION_MARKER;
const SKILLS_SECTION = [_]cc.prompt_sections.ProfileSection{.{
    .op = .add,
    .id = "host:skills",
    .order = 900,
    .text = cc.api_capability_activation.SKILLS_SECTION_MARKER ++ "\n- verify: bounded review",
}};

const ThinkingCollector = struct {
    allocator: std.mem.Allocator,
    thinking: std.ArrayList(u8) = .empty,

    fn deinit(self: *ThinkingCollector) void {
        self.thinking.deinit(self.allocator);
    }

    fn emit(ctx: *anyopaque, _: cc.session_id.SessionId, _: u64, event: cc.ui_event.CoreEvent) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        switch (event) {
            .thinking_chunk => |chunk| self.thinking.appendSlice(self.allocator, chunk) catch {},
            else => {},
        }
        return true;
    }
};

fn subdir(tmp: *std.testing.TmpDir, name: []const u8, buffer: []u8) ![]const u8 {
    try tmp.dir.createDirPath(std.testing.io, name);
    var sub = try tmp.dir.openDir(std.testing.io, name, .{});
    defer sub.close(std.testing.io);
    const len = try sub.realPath(std.testing.io, buffer);
    for (buffer[0..len]) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return buffer[0..len];
}

fn findMetaskOffer(host: *cc.provider_host.Host, model: []const u8, protocol: []const u8) !*const cc.provider_offer.ModelOffer {
    const snap = host.kernel.catalogSnapshot();
    for (snap.items()) |*offer| {
        if (!offer.provider_id.eqlText("metask")) continue;
        if (!std.mem.eql(u8, offer.request_model_id, model)) continue;
        if (!std.mem.eql(u8, offer.protocol, protocol)) continue;
        return offer;
    }
    return error.OfferNotFound;
}

test "L2 Metask dialect: /v1/messages unchosen omits reasoning and .none unconditionally sends disabled without catalog" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const workspace = try subdir(&tmp, "ws", &ws_buf);

    var responses: [FIVE_MODELS.len * 3][]const u8 = undefined;
    @memset(&responses, ANTHROPIC_END_TURN_SSE);
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();
    const messages_url = try server.urlOwned(a);
    defer a.free(messages_url);
    const origin = messages_url[0 .. messages_url.len - "/v1/messages".len];

    const host = try cc.provider_host.Host.create(a);
    defer host.destroy();
    try host.ingestMetask(origin, METASK_MODELS_JSON, .messages_and_chat);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;

    var sink_state = ThinkingCollector{ .allocator = a };
    defer sink_state.deinit();
    const sink: cc.agent_session.EventSink = .{ .ctx = &sink_state, .emit = ThinkingCollector.emit };

    var req_idx: usize = 0;
    var run_id: u64 = 1;
    for (FIVE_MODELS) |model| {
        const offer = try findMetaskOffer(host, model, "anthropic_messages");
        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .dialect = offer.dialect,
            .api_key = FAKE_KEY,
            .model = model,
            .base_url = offer.endpoint_ref,
            .workspace = .{ .root = workspace },
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        _ = try session.runText(run_id, "unchosen", 1, sink);
        run_id += 1;
        const unchosen = server.requestAt(req_idx) orelse return error.NoRequestCaptured;
        req_idx += 1;
        try std.testing.expect(unchosen.jsonField("output_config") == null);
        try std.testing.expect(unchosen.jsonField("thinking") == null);
        try std.testing.expect(unchosen.jsonField("reasoning_effort") == null);

        try session.setReasoningEffort(.none);
        _ = try session.runText(run_id, "disable", 1, sink);
        run_id += 1;
        const disabled = server.requestAt(req_idx) orelse return error.NoRequestCaptured;
        req_idx += 1;
        try std.testing.expectEqualStrings("{\"type\":\"disabled\"}", disabled.jsonField("thinking") orelse "");
        try std.testing.expect(disabled.jsonField("output_config") == null);
        try std.testing.expect(disabled.jsonField("reasoning_effort") == null);

        try session.setReasoningEffort(null);
        _ = try session.runText(run_id, "cleared", 1, sink);
        run_id += 1;
        const cleared = server.requestAt(req_idx) orelse return error.NoRequestCaptured;
        req_idx += 1;
        try std.testing.expect(cleared.jsonField("output_config") == null);
        try std.testing.expect(cleared.jsonField("thinking") == null);
        try std.testing.expect(cleared.jsonField("reasoning_effort") == null);
    }
}

test "L2 Metask dialect: /v1/messages glm-5.3-flash emits minimal/medium/xhigh/max verbatim without glm53 clamping or STRICT_SKILL_SECTION_MARKER" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const workspace = try subdir(&tmp, "ws", &ws_buf);

    const levels = [_]cc.types_mod.ReasoningEffort{ .minimal, .low, .medium, .high, .xhigh, .max };
    var responses: [levels.len][]const u8 = undefined;
    @memset(&responses, ANTHROPIC_END_TURN_SSE);
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();
    const messages_url = try server.urlOwned(a);
    defer a.free(messages_url);
    const origin = messages_url[0 .. messages_url.len - "/v1/messages".len];

    const host = try cc.provider_host.Host.create(a);
    defer host.destroy();
    try host.ingestMetask(origin, METASK_MODELS_JSON, .messages_and_chat);

    const offer = try findMetaskOffer(host, "glm-5.3-flash", "anthropic_messages");
    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .dialect = offer.dialect,
        .api_key = FAKE_KEY,
        .model = "glm-5.3-flash",
        .base_url = offer.endpoint_ref,
        .workspace = .{ .root = workspace },
        .allowed_tools = &.{},
        .prompt_profile = .{ .sections = &SKILLS_SECTION },
    });
    defer session.destroy() catch unreachable;

    var sink_state = ThinkingCollector{ .allocator = a };
    defer sink_state.deinit();
    const sink: cc.agent_session.EventSink = .{ .ctx = &sink_state, .emit = ThinkingCollector.emit };

    for (levels, 0..) |effort, i| {
        try session.setReasoningEffort(effort);
        _ = try session.runText(i + 1, "turn", 1, sink);
        const captured = server.requestAt(i) orelse return error.NoRequestCaptured;
        const body = captured.body();
        var want_buf: [64]u8 = undefined;
        const want_output = try std.fmt.bufPrint(&want_buf, "{{\"effort\":\"{s}\"}}", .{effort.name()});
        try std.testing.expectEqualStrings(want_output, captured.jsonField("output_config") orelse "");
        try std.testing.expectEqualStrings("{\"type\":\"adaptive\"}", captured.jsonField("thinking") orelse "");
        try std.testing.expect(std.mem.indexOf(u8, body, STRICT_SKILL) == null);
        try std.testing.expect(captured.jsonField("tool_choice") == null);
        try std.testing.expect(captured.jsonField("enable_thinking") == null);
        try std.testing.expect(captured.jsonField("reasoning_split") == null);
    }
}

test "L2 Metask dialect: /v1/chat/completions sends unified reasoning_effort across all five models without family dialect overrides" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const workspace = try subdir(&tmp, "ws", &ws_buf);

    const glm_levels = [_]cc.types_mod.ReasoningEffort{ .minimal, .medium, .xhigh, .max };
    var responses: [FIVE_MODELS.len * 3 + glm_levels.len][]const u8 = undefined;
    @memset(&responses, OPENAI_END_TURN_SSE);
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();
    const messages_url = try server.urlOwned(a);
    defer a.free(messages_url);
    const origin = messages_url[0 .. messages_url.len - "/v1/messages".len];

    const host = try cc.provider_host.Host.create(a);
    defer host.destroy();
    try host.ingestMetask(origin, METASK_MODELS_JSON, .messages_and_chat);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;

    var sink_state = ThinkingCollector{ .allocator = a };
    defer sink_state.deinit();
    const sink: cc.agent_session.EventSink = .{ .ctx = &sink_state, .emit = ThinkingCollector.emit };

    var req_idx: usize = 0;
    var run_id: u64 = 1;
    for (FIVE_MODELS) |model| {
        const offer = try findMetaskOffer(host, model, "openai_chat");
        const session = try runtime.createSession(.{
            .provider_kind = .openai,
            .openai_protocol = .chat_completions,
            .dialect = offer.dialect,
            .api_key = FAKE_KEY,
            .model = model,
            .base_url = offer.endpoint_ref,
            .workspace = .{ .root = workspace },
            .allowed_tools = &.{},
            .prompt_profile = .{ .sections = &SKILLS_SECTION },
        });
        defer session.destroy() catch unreachable;

        _ = try session.runText(run_id, "unchosen", 1, sink);
        run_id += 1;
        const unchosen = server.requestAt(req_idx) orelse return error.NoRequestCaptured;
        req_idx += 1;
        try std.testing.expect(unchosen.jsonField("reasoning_effort") == null);
        try std.testing.expect(unchosen.jsonField("thinking") == null);
        try std.testing.expect(unchosen.jsonField("enable_thinking") == null);
        try std.testing.expect(unchosen.jsonField("reasoning_split") == null);
        try std.testing.expect(unchosen.jsonField("clear_thinking") == null);
        try std.testing.expect(unchosen.jsonField("output_config") == null);
        try std.testing.expect(std.mem.indexOf(u8, unchosen.body(), STRICT_SKILL) == null);

        try session.setReasoningEffort(.none);
        _ = try session.runText(run_id, "disable", 1, sink);
        run_id += 1;
        const disabled = server.requestAt(req_idx) orelse return error.NoRequestCaptured;
        req_idx += 1;
        try std.testing.expectEqualStrings("\"none\"", disabled.jsonField("reasoning_effort") orelse "");
        try std.testing.expect(disabled.jsonField("thinking") == null);
        try std.testing.expect(disabled.jsonField("enable_thinking") == null);
        try std.testing.expect(disabled.jsonField("reasoning_split") == null);
        try std.testing.expect(disabled.jsonField("clear_thinking") == null);

        try session.setReasoningEffort(null);
        _ = try session.runText(run_id, "cleared", 1, sink);
        run_id += 1;
        const cleared = server.requestAt(req_idx) orelse return error.NoRequestCaptured;
        req_idx += 1;
        try std.testing.expect(cleared.jsonField("reasoning_effort") == null);
        try std.testing.expect(cleared.jsonField("thinking") == null);
    }

    const glm_offer = try findMetaskOffer(host, "glm-5.3-flash", "openai_chat");
    const glm_session = try runtime.createSession(.{
        .provider_kind = .openai,
        .openai_protocol = .chat_completions,
        .dialect = glm_offer.dialect,
        .api_key = FAKE_KEY,
        .model = "glm-5.3-flash",
        .base_url = glm_offer.endpoint_ref,
        .workspace = .{ .root = workspace },
        .allowed_tools = &.{},
        .prompt_profile = .{ .sections = &SKILLS_SECTION },
        .reasoning_effort = .high,
    });
    defer glm_session.destroy() catch unreachable;
    try glm_session.setRunPolicy(.{ .request_overrides = .{ .temperature = 0.25, .top_p = 0.8 } });

    for (glm_levels) |effort| {
        try glm_session.setReasoningEffort(effort);
        _ = try glm_session.runText(run_id, "level", 1, sink);
        run_id += 1;
        const captured = server.requestAt(req_idx) orelse return error.NoRequestCaptured;
        req_idx += 1;
        var want_buf: [32]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "\"{s}\"", .{effort.name()});
        try std.testing.expectEqualStrings(want, captured.jsonField("reasoning_effort") orelse "");
        try std.testing.expect(captured.jsonField("thinking") == null);
        try std.testing.expect(captured.jsonField("clear_thinking") == null);
        try std.testing.expect(captured.jsonField("enable_thinking") == null);
        try std.testing.expect(captured.jsonField("reasoning_split") == null);
        try std.testing.expect(captured.jsonField("temperature") != null);
        try std.testing.expect(captured.jsonField("top_p") != null);
        try std.testing.expect(std.mem.indexOf(u8, captured.body(), STRICT_SKILL) == null);
    }
}

test "L2 Metask dialect: thinking stream parsing and multi-turn history replay remain intact on both wires" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const workspace = try subdir(&tmp, "ws", &ws_buf);

    var server = try harness.MockServer.startCassette(&.{
        ANTHROPIC_THINKING_SSE,
        ANTHROPIC_END_TURN_SSE,
        OPENAI_THINKING_SSE,
        OPENAI_END_TURN_SSE,
    }, 0);
    defer server.stop();
    const messages_url = try server.urlOwned(a);
    defer a.free(messages_url);
    const origin = messages_url[0 .. messages_url.len - "/v1/messages".len];

    const host = try cc.provider_host.Host.create(a);
    defer host.destroy();
    try host.ingestMetask(origin, METASK_MODELS_JSON, .messages_and_chat);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;

    {
        const offer = try findMetaskOffer(host, "hy4-flash", "anthropic_messages");
        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .dialect = offer.dialect,
            .api_key = FAKE_KEY,
            .model = "hy4-flash",
            .base_url = offer.endpoint_ref,
            .workspace = .{ .root = workspace },
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;
        var collector = ThinkingCollector{ .allocator = a };
        defer collector.deinit();
        const sink: cc.agent_session.EventSink = .{ .ctx = &collector, .emit = ThinkingCollector.emit };
        _ = try session.runText(1, "first", 1, sink);
        try std.testing.expectEqualStrings("step-a", collector.thinking.items);
        _ = try session.runText(2, "second", 1, sink);
        const second = server.requestAt(1) orelse return error.NoRequestCaptured;
        try std.testing.expect(std.mem.indexOf(u8, second.body(), "\"type\":\"thinking\"") == null);
    }

    {
        const offer = try findMetaskOffer(host, "DeepSeek-V4.1-Flash-1017", "openai_chat");
        const session = try runtime.createSession(.{
            .provider_kind = .openai,
            .openai_protocol = .chat_completions,
            .dialect = offer.dialect,
            .api_key = FAKE_KEY,
            .model = "DeepSeek-V4.1-Flash-1017",
            .base_url = offer.endpoint_ref,
            .workspace = .{ .root = workspace },
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;
        var collector = ThinkingCollector{ .allocator = a };
        defer collector.deinit();
        const sink: cc.agent_session.EventSink = .{ .ctx = &collector, .emit = ThinkingCollector.emit };
        _ = try session.runText(3, "first", 1, sink);
        try std.testing.expectEqualStrings("plan-step", collector.thinking.items);
        _ = try session.runText(4, "second", 1, sink);
        const second = server.requestAt(3) orelse return error.NoRequestCaptured;
        try std.testing.expect(std.mem.indexOf(u8, second.body(), "\"reasoning_content\":\"plan-step\"") != null);
    }
}

test "L2 Metask dialect: compiled fallback Claude profile uses .metask and sends .none and .xhigh verbatim" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const workspace = try subdir(&tmp, "ws", &ws_buf);

    var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_END_TURN_SSE, ANTHROPIC_END_TURN_SSE }, 0);
    defer server.stop();
    const messages_url = try server.urlOwned(a);
    defer a.free(messages_url);
    const origin = messages_url[0 .. messages_url.len - "/v1/messages".len];

    var registry = try cc.provider_registry.ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try cc.provider_startup.resolve(a, &registry, .{
        .provider = "metask",
        .model = "claude-sonnet-4-6",
        .base_url = origin,
    });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqual(cc.api_dialect.Vendor.metask, route.dialect.route.?);
    try std.testing.expect(route.dialect.model == null);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = route.transport,
        .dialect = route.dialect,
        .api_key = FAKE_KEY,
        .model = route.request_model_id,
        .base_url = route.endpoint_url,
        .workspace = .{ .root = workspace },
        .allowed_tools = &.{},
    });
    defer session.destroy() catch unreachable;
    var collector = ThinkingCollector{ .allocator = a };
    defer collector.deinit();
    const sink: cc.agent_session.EventSink = .{ .ctx = &collector, .emit = ThinkingCollector.emit };

    try session.setReasoningEffort(.none);
    _ = try session.runText(1, "off", 1, sink);
    const off_req = server.requestAt(0) orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("{\"type\":\"disabled\"}", off_req.jsonField("thinking") orelse "");
    try std.testing.expect(off_req.jsonField("output_config") == null);

    try session.setReasoningEffort(.xhigh);
    _ = try session.runText(2, "xhigh", 1, sink);
    const xhigh_req = server.requestAt(1) orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("{\"effort\":\"xhigh\"}", xhigh_req.jsonField("output_config") orelse "");
    try std.testing.expectEqualStrings("{\"type\":\"adaptive\"}", xhigh_req.jsonField("thinking") orelse "");
}

test "L2 Metask dialect: non-Metask direct providers keep their existing dialects unchanged" {
    const a = std.testing.allocator;
    var registry = try cc.provider_registry.ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const Case = struct {
        provider: []const u8,
        channel: ?[]const u8,
        model: []const u8,
        vendor: cc.api_dialect.Vendor,
    };
    const cases = [_]Case{
        .{ .provider = "zai-coding-plan", .channel = "cn-anthropic", .model = "glm-5.3-flash", .vendor = .glm },
        .{ .provider = "zai-coding-plan", .channel = "cn-openai", .model = "glm-5.3-flash", .vendor = .glm },
        .{ .provider = "deepseek", .channel = "default", .model = "deepseek-v4-pro", .vendor = .deepseek },
        .{ .provider = "kimi", .channel = "cn-openai", .model = "kimi-k3", .vendor = .kimi },
        .{ .provider = "qwen", .channel = "cn-anthropic", .model = "qwen3.8-max", .vendor = .qwen },
        .{ .provider = "minimax", .channel = "global-anthropic", .model = "MiniMax-M3.1-Flash", .vendor = .minimax },
        .{ .provider = "openai", .channel = "default", .model = "gpt-6-astra", .vendor = .openai },
        .{ .provider = "openrouter", .channel = "auto", .model = "openrouter/auto", .vendor = .openrouter },
    };
    for (cases) |c| {
        const outcome = try cc.provider_startup.resolve(a, &registry, .{
            .provider = c.provider,
            .channel = c.channel,
            .model = c.model,
        });
        try std.testing.expect(outcome == .route);
        var route = outcome.route;
        defer route.deinit();
        try std.testing.expectEqual(c.vendor, route.dialect.bound().?);
    }
}

fn sendAnthropicTurn(client: *cc.client_mod.Client, server: *harness.MockServer, index: usize) !harness.CapturedRequest {
    const messages = [_]cc.types_mod.ApiMessage{.{
        .role = .user,
        .content = &[_]cc.types_mod.ApiContent{.{ .text = "ping" }},
    }};
    var resp = try client.sendMessageStream(&messages, null, null);
    defer resp.deinit();
    while (true) {
        const maybe = resp.next() catch break;
        const event = maybe orelse break;
        switch (event) {
            .text => |t| client.allocator.free(t),
            else => {},
        }
        if (resp.done) break;
    }
    return server.requestAt(index) orelse error.NoRequestCaptured;
}

fn sendOpenAIChatTurn(client: *cc.api_openai.OpenAIClient, server: *harness.MockServer, index: usize) !harness.CapturedRequest {
    const messages = [_]cc.types_mod.ApiMessage{.{
        .role = .user,
        .content = &[_]cc.types_mod.ApiContent{.{ .text = "ping" }},
    }};
    var resp = try client.provider().sendStream(&messages, null, null, null, null, null, "");
    defer resp.deinit();
    while (true) {
        const maybe = resp.next() catch break;
        const event = maybe orelse break;
        switch (event) {
            .text => |t| client.allocator.free(t),
            .done => break,
            else => {},
        }
    }
    return server.requestAt(index) orelse error.NoRequestCaptured;
}

test "L2 Metask dialect: catalog untranslated or unsupported models omit reasoning fields on both wires while translated and unknown keep disable" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();

    const catalog_json =
        \\{"object":"list","data":[
        \\ {"id":"gemini-3.8-flash","max_tokens":65536,"capabilities":{"reasoning":{"supported":true,"translated":false,"disable":{"supported":true},"efforts":["low","high"]}}},
        \\ {"id":"non-reasoning-model","max_tokens":16384,"capabilities":{"reasoning":{"supported":false,"translated":true,"efforts":[]}}},
        \\ {"id":"hy4-flash","max_tokens":65536,"capabilities":{"reasoning":{"supported":true,"translated":true,"disable":{"supported":true},"efforts":["low","high"]}}}
        \\]}
    ;

    var msg_responses = [_][]const u8{ANTHROPIC_END_TURN_SSE} ** 6;
    var msg_server = try harness.MockServer.startCassette(&msg_responses, 0);
    defer msg_server.stop();
    const msg_url = try msg_server.urlOwned(a);
    defer a.free(msg_url);

    var msg_client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), FAKE_KEY, "gemini-3.8-flash", msg_url);
    defer msg_client.deinit();
    msg_client.declared_dialect = .{ .route = .metask };
    try msg_client.catalog.loadFromModelsListJson(catalog_json);

    const suppressed_cases = [_]struct { model: []const u8, effort: cc.types_mod.ReasoningEffort }{
        .{ .model = "gemini-3.8-flash", .effort = .none },
        .{ .model = "gemini-3.8-flash", .effort = .high },
        .{ .model = "non-reasoning-model", .effort = .none },
        .{ .model = "non-reasoning-model", .effort = .high },
    };
    for (suppressed_cases, 0..) |case, idx| {
        msg_client.model = case.model;
        msg_client.reasoning_effort = case.effort;
        const req = try sendAnthropicTurn(&msg_client, msg_server, idx);
        try std.testing.expect(req.jsonField("thinking") == null);
        try std.testing.expect(req.jsonField("output_config") == null);
    }

    msg_client.model = "hy4-flash";
    msg_client.reasoning_effort = .none;
    const translated_msg = try sendAnthropicTurn(&msg_client, msg_server, 4);
    try std.testing.expectEqualStrings("{\"type\":\"disabled\"}", translated_msg.jsonField("thinking") orelse "");
    try std.testing.expect(translated_msg.jsonField("output_config") == null);

    msg_client.model = "unlisted-model";
    msg_client.reasoning_effort = .none;
    const unknown_msg = try sendAnthropicTurn(&msg_client, msg_server, 5);
    try std.testing.expectEqualStrings("{\"type\":\"disabled\"}", unknown_msg.jsonField("thinking") orelse "");
    try std.testing.expect(unknown_msg.jsonField("output_config") == null);

    var chat_responses = [_][]const u8{OPENAI_END_TURN_SSE} ** 6;
    var chat_server = try harness.MockServer.startCassette(&chat_responses, 0);
    defer chat_server.stop();
    const chat_msg_url = try chat_server.urlOwned(a);
    defer a.free(chat_msg_url);
    const origin = chat_msg_url[0 .. chat_msg_url.len - "/v1/messages".len];
    const chat_url = try std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{origin});
    defer a.free(chat_url);

    var chat_client = cc.api_openai.OpenAIClient.init(a, io_rt.io(), FAKE_KEY, "gemini-3.8-flash", chat_url);
    defer chat_client.deinit();
    chat_client.declared_dialect = .{ .route = .metask };
    chat_client.catalog = try msg_client.catalog.clone(a);

    for (suppressed_cases, 0..) |case, idx| {
        chat_client.model = case.model;
        try chat_client.provider().setReasoningEffort(case.effort);
        const req = try sendOpenAIChatTurn(&chat_client, chat_server, idx);
        try std.testing.expect(req.jsonField("reasoning_effort") == null);
    }

    chat_client.model = "hy4-flash";
    try chat_client.provider().setReasoningEffort(.none);
    const translated_chat = try sendOpenAIChatTurn(&chat_client, chat_server, 4);
    try std.testing.expectEqualStrings("\"none\"", translated_chat.jsonField("reasoning_effort") orelse "");

    var no_cat_client = cc.api_openai.OpenAIClient.init(a, io_rt.io(), FAKE_KEY, "unlisted-model", chat_url);
    defer no_cat_client.deinit();
    no_cat_client.declared_dialect = .{ .route = .metask };
    try no_cat_client.provider().setReasoningEffort(.none);
    const unknown_chat = try sendOpenAIChatTurn(&no_cat_client, chat_server, 5);
    try std.testing.expectEqualStrings("\"none\"", unknown_chat.jsonField("reasoning_effort") orelse "");
}
