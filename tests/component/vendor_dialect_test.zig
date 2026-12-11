//! L2 evidence: a route's declared vendor dialect (`ProtocolRoute.dialect`,
//! `ModelEntry.dialect`, `custom_providers.*.dialect`) — not the model name —
//! decides what the request body says, on every path a route reaches a
//! transport: the startup route through the client factory, a `/model` switch
//! inside a running App, and the child-agent and teammate registries. A model
//! entry's declaration covers that model only: a child or teammate on another
//! model of the same route is written in that model's own dialect.
//!
//! Also: the DeepSeek dialect's reasoning passback reaches the wire as
//! `reasoning_content` on assistant history, and a dialect that does not
//! declare passback keeps the request bytes free of thinking.
//!
//! Mock transport only: no provider-backed calls.

const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");
const Vendor = core.api_dialect.Vendor;

const OPENAI_END_TURN_SSE =
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";
const ANTHROPIC_END_TURN_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn drain(allocator: std.mem.Allocator, provider: core.api_provider.Provider, messages: []const core.types_mod.ApiMessage) !void {
    return drainAs(allocator, provider, messages, null, null);
}

/// One request with a system prompt and a per-call model, the way a child
/// agent whose definition names another model sends it. `allocator` is the
/// provider's own: registry-built providers allocate events with
/// `std.heap.c_allocator`.
fn drainAs(allocator: std.mem.Allocator, provider: core.api_provider.Provider, messages: []const core.types_mod.ApiMessage, system: ?[]const u8, model_override: ?[]const u8) !void {
    var handle = try provider.sendStream(messages, system, null, null, model_override, null, "");
    defer handle.deinit();
    while (try handle.next()) |event| switch (event) {
        .text, .thinking => |bytes| allocator.free(bytes),
        else => {},
    };
}

const HI = [_]core.types_mod.ApiMessage{
    .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
};

const STRICT_SKILL = core.api_capability_activation.STRICT_SKILL_SECTION_MARKER;
const SKILLS_SYSTEM = "base\n\n" ++ core.api_capability_activation.SKILLS_SECTION_MARKER ++ "\n- verify: bounded review";

test "L2 dialect: on the Metask gateway a child or teammate on glm-5.2 uses the Metask dialect, not GLM inference" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_END_TURN_SSE, ANTHROPIC_END_TURN_SSE, ANTHROPIC_END_TURN_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const origin = url[0 .. url.len - "/v1/messages".len];

    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = "metask",
        .model = "claude-sonnet-4-6",
        .base_url = origin,
    });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqual(Vendor.metask, route.dialect.route.?);
    try std.testing.expect(route.dialect.model == null);

    var jobs = try core.agent_job_registry.AgentJobRegistry.init(a, "metask-key", route.endpoint_url, route.request_model_id, route.transport);
    defer jobs.deinit();
    try jobs.setRoute(.{
        .credential = .{ .fixed = "metask-key" },
        .base_url = route.endpoint_url,
        .model = route.request_model_id,
        .provider_kind = route.transport,
        .openai_protocol = route.openai_protocol,
        .auth_scheme = route.auth_scheme,
        .dialect = route.dialect,
    });
    var child = try jobs.makeProvider();
    defer child.deinit();
    try drainAs(std.heap.c_allocator, child.provider(), &HI, SKILLS_SYSTEM, null);
    const lead_model = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, lead_model, "\"model\":\"claude-sonnet-4-6\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lead_model, STRICT_SKILL) == null);
    try drainAs(std.heap.c_allocator, child.provider(), &HI, SKILLS_SYSTEM, "glm-5.2");
    const child_glm = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, child_glm, "\"model\":\"glm-5.2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, child_glm, STRICT_SKILL) == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var teammates = try core.swarm_teammate.TeammateRegistry.initWithDialectResolver(a, "metask-key", route.endpoint_url, route.request_model_id, route.transport, route.openai_protocol, root, .builtin());
    defer teammates.deinit();
    teammates.auth_scheme = route.auth_scheme;
    teammates.dialect = route.dialect;
    var mate = try teammates.makeProvider("glm-5.2");
    defer mate.deinit();
    try drainAs(std.heap.c_allocator, mate.provider(), &HI, SKILLS_SYSTEM, null);
    const mate_glm = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, mate_glm, "\"model\":\"glm-5.2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mate_glm, STRICT_SKILL) == null);
}

test "L2 dialect: a model-only declaration covers its own model and lets a child or teammate on glm-5.2 keep GLM inference" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_END_TURN_SSE, ANTHROPIC_END_TURN_SSE, ANTHROPIC_END_TURN_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const model_only = core.api_dialect.DialectDeclaration{ .model = .claude };
    var jobs = try core.agent_job_registry.AgentJobRegistry.init(a, "relay-key", url, "claude-sonnet-4-6", .anthropic);
    defer jobs.deinit();
    try jobs.setRoute(.{
        .credential = .{ .fixed = "relay-key" },
        .base_url = url,
        .model = "claude-sonnet-4-6",
        .provider_kind = .anthropic,
        .openai_protocol = .chat_completions,
        .auth_scheme = .bearer,
        .dialect = model_only,
    });
    var child = try jobs.makeProvider();
    defer child.deinit();
    try drainAs(std.heap.c_allocator, child.provider(), &HI, SKILLS_SYSTEM, null);
    const lead_model = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, lead_model, STRICT_SKILL) == null);
    try drainAs(std.heap.c_allocator, child.provider(), &HI, SKILLS_SYSTEM, "glm-5.2");
    const child_glm = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, child_glm, STRICT_SKILL) != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var teammates = try core.swarm_teammate.TeammateRegistry.initWithDialectResolver(a, "relay-key", url, "claude-sonnet-4-6", .anthropic, .chat_completions, root, .builtin());
    defer teammates.deinit();
    teammates.auth_scheme = .bearer;
    teammates.dialect = model_only;
    var mate = try teammates.makeProvider("glm-5.2");
    defer mate.deinit();
    try drainAs(std.heap.c_allocator, mate.provider(), &HI, SKILLS_SYSTEM, null);
    const mate_glm = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, mate_glm, STRICT_SKILL) != null);
}

test "L2 dialect: the startup route of a built-in vendor reaches the factory-built client" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startCassette(&.{OPENAI_END_TURN_SSE}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const origin = url[0 .. url.len - "/v1/messages".len];

    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    // The mock stands in for the China channel; loopback plaintext passes the
    // route policy, which still requires the `/v1` marker.
    const base_url = try std.fmt.allocPrint(a, "{s}/v1", .{origin});
    defer a.free(base_url);
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = "kimi",
        .model = "my-kimi-deployment",
        .base_url = base_url,
    });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqual(Vendor.kimi, route.dialect.route.?);

    var owned = try core.api_provider_factory.makeProviderWithOptions(
        a,
        route.transport,
        .{ .fixed = "kimi-key" },
        route.request_model_id,
        route.endpoint_url,
        route.openai_protocol,
        .builtin(),
        .{ .auth_scheme = route.auth_scheme, .dialect = route.dialect },
    );
    defer owned.deinit();
    try owned.provider().setReasoningEffort(.low);
    try drain(a, owned.provider(), &HI);

    // "my-kimi-deployment" is a K2.7-or-later name to the Kimi dialect: the
    // always-on thinking object, never the OpenAI-native top-level effort.
    const body = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":{\"type\":\"enabled\",\"keep\":\"all\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\"") == null);
}

test "L2 dialect: a declared route reaches the factory-built client even for an unknown model name" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startCassette(&.{OPENAI_END_TURN_SSE}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const origin = url[0 .. url.len - "/v1/messages".len];

    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    // The mock stands in for the Coding Plan's OpenAI channel; loopback
    // plaintext passes the route policy, which still requires `/coding/`.
    const base_url = try std.fmt.allocPrint(a, "{s}/api/coding/paas/v4", .{origin});
    defer a.free(base_url);
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = "zai-coding-plan",
        .channel = "cn-openai",
        .model = "house-deployment",
        .base_url = base_url,
    });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqual(Vendor.glm, route.dialect.route.?);

    var owned = try core.api_provider_factory.makeProviderWithOptions(
        a,
        route.transport,
        .{ .fixed = "zai-key" },
        route.request_model_id,
        route.endpoint_url,
        route.openai_protocol,
        .builtin(),
        .{ .auth_scheme = route.auth_scheme, .dialect = route.dialect },
    );
    defer owned.deinit();
    try owned.provider().setReasoningEffort(.high);
    try drain(a, owned.provider(), &HI);

    // "house-deployment" names no vendor; the route says GLM, so the request
    // carries GLM's thinking switch, not the OpenAI-native top-level effort only.
    const body = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":{\"type\":\"enabled\"},\"clear_thinking\":false,\"reasoning_effort\":\"high\"") != null);
}

/// One request on a built-in vendor's Anthropic channel, through the startup
/// route and the factory-built client, with `effort` set; returns the body.
fn anthropicChannelBody(a: std.mem.Allocator, server: *harness.MockServer, provider: []const u8, channel: []const u8, path: []const u8, model: []const u8, effort: core.types_mod.ReasoningEffort) ![]u8 {
    const url = try server.urlOwned(a);
    defer a.free(url);
    const origin = url[0 .. url.len - "/v1/messages".len];
    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    // The mock stands in for the channel; loopback plaintext passes the route
    // policy, which still requires the channel's path marker.
    const base_url = try std.fmt.allocPrint(a, "{s}{s}", .{ origin, path });
    defer a.free(base_url);
    const outcome = try core.provider_startup.resolve(a, &registry, .{
        .provider = provider,
        .channel = channel,
        .model = model,
        .base_url = base_url,
    });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqual(core.types_mod.ProviderKind.anthropic, route.transport);
    var owned = try core.api_provider_factory.makeProviderWithOptions(
        a,
        route.transport,
        .{ .fixed = "vendor-key" },
        route.request_model_id,
        route.endpoint_url,
        route.openai_protocol,
        .builtin(),
        .{ .auth_scheme = route.auth_scheme, .dialect = route.dialect },
    );
    defer owned.deinit();
    try owned.provider().setReasoningEffort(effort);
    try drain(a, owned.provider(), &HI);
    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, captured.raw, path) != null);
    return a.dupe(u8, captured.body());
}

test "L2 dialect: Qwen's Anthropic channel sends enabled/disabled and its own effort words, never adaptive" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_END_TURN_SSE, ANTHROPIC_END_TURN_SSE }, 0);
    defer server.stop();
    const high = try anthropicChannelBody(a, server, "qwen", "cn-anthropic", "/apps/anthropic", "qwen3.8-max", .high);
    defer a.free(high);
    try std.testing.expect(std.mem.indexOf(u8, high, "\"output_config\":{\"effort\":\"xhigh\"},\"thinking\":{\"type\":\"enabled\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, high, "adaptive") == null);
    const off = try anthropicChannelBody(a, server, "qwen", "intl-anthropic", "/apps/anthropic", "qwen3.8-flash", .none);
    defer a.free(off);
    try std.testing.expect(std.mem.indexOf(u8, off, "\"thinking\":{\"type\":\"disabled\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, off, "output_config") == null);
}

test "L2 dialect: Kimi's Anthropic channel sends only output_config.effort in K3 words" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startCassette(&.{ANTHROPIC_END_TURN_SSE}, 0);
    defer server.stop();
    // Neutral `medium` has no Kimi word on this wire: K3's `high`.
    const body = try anthropicChannelBody(a, server, "kimi", "cn-anthropic", "/anthropic", "kimi-k3.1-pro", .medium);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"output_config\":{\"effort\":\"high\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "medium") == null);
}

test "L2 dialect: MiniMax's Anthropic channel keeps M3 thinking on by default and gives M3.1 its effort" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_END_TURN_SSE, ANTHROPIC_END_TURN_SSE }, 0);
    defer server.stop();
    const m31 = try anthropicChannelBody(a, server, "minimax", "global-anthropic", "/anthropic", "MiniMax-M3.1-Flash", .xhigh);
    defer a.free(m31);
    try std.testing.expect(std.mem.indexOf(u8, m31, "\"output_config\":{\"effort\":\"xhigh\"},\"thinking\":{\"type\":\"adaptive\"}") != null);
    // M3 does not think on this wire unless asked: `high` sends adaptive and no
    // effort (M3 does not honour it).
    const m3 = try anthropicChannelBody(a, server, "minimax", "cn-anthropic", "/anthropic", "MiniMax-M3", .high);
    defer a.free(m3);
    try std.testing.expect(std.mem.indexOf(u8, m3, "\"thinking\":{\"type\":\"adaptive\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, m3, "output_config") == null);
}

test "L2 dialect: Kimi K3 and K2.7-code leave a temperature/top_p override out; other models still send it" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    inline for (.{ .{ "kimi-k3", false }, .{ "kimi-k2.7-code", false }, .{ "kimi-k2.6", true }, .{ "gpt-4o", true } }) |case| {
        var server = try harness.MockServer.startCassette(&.{OPENAI_END_TURN_SSE}, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var client = core.api_openai.OpenAIClient.init(a, io_rt.io(), "key", case[0], url);
        defer client.deinit();
        client.overrides.temperature = 0.2;
        client.overrides.top_p = 0.5;
        try drain(a, client.provider(), &HI);
        const body = (server.lastRequest() orelse return error.NoRequestCaptured).body();
        try std.testing.expectEqual(case[1], std.mem.indexOf(u8, body, "\"temperature\":") != null);
        try std.testing.expectEqual(case[1], std.mem.indexOf(u8, body, "\"top_p\":") != null);
    }
}

fn historyWithThinking(conv: *core.conversation.Conversation, a: std.mem.Allocator) !void {
    try conv.appendText(.user, "list the files");
    const assistant = try a.alloc(core.core_message.Block, 2);
    assistant[0] = .{ .thinking = try a.dupe(u8, "plan: call Glob first") };
    assistant[1] = .{ .tool_use = .{ .id = try a.dupe(u8, "call_1"), .name = try a.dupe(u8, "Glob"), .input = try a.dupe(u8, "{\"pattern\":\"*\"}") } };
    try conv.append(.{ .role = .assistant, .blocks = assistant });
    const result = try a.alloc(core.core_message.Block, 1);
    result[0] = .{ .tool_result = .{ .tool_use_id = try a.dupe(u8, "call_1"), .content = try a.dupe(u8, "a.txt"), .is_error = false } };
    try conv.append(.{ .role = .user, .blocks = result });
}

fn runOneTurn(conv: *core.conversation.Conversation, provider: core.api_provider.Provider, a: std.mem.Allocator) !void {
    const perm = core.permission.createContext(.bypass_permissions, a);
    var render = core.writer_backend.WriterBackend.initNull();
    const be = render.backend();
    const result = try core.agent_loop.run(conv, provider, &.{}, &perm, .{
        .max_turns = 1,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);
}

test "L2 dialect: DeepSeek gets the assistant's thinking back as reasoning_content, OpenAI does not" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();

    inline for (.{ .{ Vendor.deepseek, true }, .{ Vendor.openai, false } }) |case| {
        var server = try harness.MockServer.startCassette(&.{OPENAI_END_TURN_SSE}, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var client = core.api_openai.OpenAIClient.init(a, io_rt.io(), "key", "house-model", url);
        defer client.deinit();
        client.declared_dialect = .{ .route = case[0] };

        var conv = core.conversation.Conversation.init(a);
        defer conv.deinit();
        try historyWithThinking(&conv, a);
        try runOneTurn(&conv, client.provider(), a);

        const body = (server.lastRequest() orelse return error.NoRequestCaptured).body();
        const echoed = std.mem.indexOf(u8, body, "\"reasoning_content\":\"plan: call Glob first\"") != null;
        try std.testing.expectEqual(case[1], echoed);
        // Whichever dialect, the thinking never leaks into visible content.
        try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"plan: call Glob first\"") == null);
    }
}

test "L2 dialect: Claude never receives an unsigned thinking block; DeepSeek's Anthropic wire does" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();

    inline for (.{ .{ @as(?Vendor, null), "claude-sonnet-4-6", false }, .{ @as(?Vendor, .deepseek), "deepseek-v4-pro", true } }) |case| {
        var server = try harness.MockServer.startCassette(&.{ANTHROPIC_END_TURN_SSE}, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var client = core.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "key", case[1], url);
        defer client.deinit();
        client.declared_dialect = .{ .route = case[0] };

        var conv = core.conversation.Conversation.init(a);
        defer conv.deinit();
        try historyWithThinking(&conv, a);
        try runOneTurn(&conv, client.provider(), a);

        const body = (server.lastRequest() orelse return error.NoRequestCaptured).body();
        const echoed = std.mem.indexOf(u8, body, "{\"type\":\"thinking\",\"thinking\":\"plan: call Glob first\"}") != null;
        try std.testing.expectEqual(case[2], echoed);
    }
}
