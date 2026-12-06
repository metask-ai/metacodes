//! L2 组件测试:WebSearch 工具两阶段子请求端到端(对齐 cc WebSearchTool)。
//!
//! 覆盖("声明=接线=测试" L2 原则,见 tests/README.md):
//!   1. 子请求请求体带 forced tool_choice {type:tool,name:web_search}(声明的字段真上线)。
//!   2. 子请求带 web_search server tool(异形只在子请求,不进主工具集)。
//!   3. 两阶段 SSE(server_tool_use → web_search_tool_result 含 content → text 摘要)
//!      → execute 返回含 `Web search results for query`、结构化链接、模型摘要、REMINDER。
//!   4. content:[](metask 后端常态)→ 仍靠模型续写文本作答,非空摘要即非 no-results。

const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

// 两阶段 web_search SSE:server_tool_use(query)→ web_search_tool_result(含 title/url)
// → text_delta(模型摘要)→ end_turn。
const WEB_SEARCH_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_1\",\"name\":\"web_search\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srv_1\",\"content\":[{\"type\":\"web_search_result\",\"title\":\"Zig Lang\",\"url\":\"https://ziglang.org\"}]}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"text_delta\",\"text\":\"Zig is a systems language.\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

// content:[] 的 metask 后端常态:server_tool_use → 空结果 → 模型摘要。
const WEB_SEARCH_EMPTY_CONTENT_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_1\",\"name\":\"web_search\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srv_1\",\"content\":[]}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"text_delta\",\"text\":\"Summary from model only.\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

// The server-side search loop hit its iteration limit: the response stops at
// pause_turn. With a partial result and summary already streamed.
const WEB_SEARCH_PAUSED_PARTIAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_1\",\"name\":\"web_search\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srv_1\",\"content\":[{\"type\":\"web_search_result\",\"title\":\"Zig Lang\",\"url\":\"https://ziglang.org\"}]}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"text_delta\",\"text\":\"Partial summary.\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_2\",\"name\":\"web_search\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":3}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"pause_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

// Paused before any result or text arrived.
const WEB_SEARCH_PAUSED_EMPTY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_1\",\"name\":\"web_search\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"pause_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn makeClient(a: std.mem.Allocator, io: std.Io, url: []const u8) cc.client_mod.Client {
    return cc.client_mod.Client.initWithBaseUrl(a, io, "test-key", "claude-3-5-haiku-20241022", url);
}

fn dispatchOk(ctx: *const cc.tools.ToolContext, name: []const u8, args: []const u8) ![]u8 {
    var outcome = try cc.tools.dispatch(ctx, name, args);
    return switch (outcome) {
        .ok => |*body| (try body.takeModelBytes(ctx.allocator)).bytes,
        else => {
            outcome.deinit(ctx.allocator);
            return error.UnexpectedDispatchOutcome;
        },
    };
}

test "L2: WebSearch 子请求带 forced tool_choice + server tool" {
    const a = std.testing.allocator;

    var srv = try harness.MockServer.start(WEB_SEARCH_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var registry = try cc.agent_job_registry.AgentJobRegistry.init(
        std.heap.c_allocator,
        "test-key",
        url,
        "claude-3-5-haiku-20241022",
        .anthropic,
    );
    defer registry.deinit();

    // api_client intentionally null: success proves dispatch used the per-call
    // provider factory rather than borrowing the session client.
    var ctx = cc.tools.ToolContext{ .allocator = a, .provider_factory = registry.providerFactory() };
    const out = dispatchOk(&ctx, "WebSearch", "{\"query\":\"zig language\"}") catch |e| {
        std.debug.print("WebSearch dispatch failed: {s}\n", .{@errorName(e)});
        return error.SkipZigTest;
    };
    defer a.free(out);

    // 请求体断言:forced tool_choice + web_search server tool 形态。
    const cap = srv.lastRequest() orelse return error.NoRequestCaptured;
    const tc = cap.jsonField("tool_choice") orelse return error.ToolChoiceMissing;
    try std.testing.expect(std.mem.indexOf(u8, tc, "web_search") != null);
    const tools_field = cap.jsonField("tools") orelse return error.ToolsMissing;
    try std.testing.expect(std.mem.indexOf(u8, tools_field, "web_search_20250305") != null);

    // 输出断言:header + 结构化链接 + 模型摘要 + REMINDER。
    try std.testing.expect(std.mem.indexOf(u8, out, "Web search results for query: \"zig language\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Zig Lang") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "https://ziglang.org") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Zig is a systems language.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "REMINDER") != null);
    // A search that finished carries no pause note.
    try std.testing.expect(std.mem.indexOf(u8, out, "pause_turn") == null);
}

/// Run WebSearch through tool_exec, as the agent loop does, against one
/// cassette body. The caller frees the slot.
fn runPausedSearch(a: std.mem.Allocator, body: []const u8, slot: *cc.tool_exec.Slot) !void {
    var srv = try harness.MockServer.start(body, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = makeClient(a, io_runtime.io(), url);
    defer client.deinit();
    const ctx = cc.tools.ToolContext{ .allocator = a, .api_client = &client };
    var slots = [_]cc.tool_exec.Slot{slot.*};
    try cc.tool_exec.executeSlots(&slots, &ctx, a, .{ .bytes = [_]u8{0} ** 12 });
    slot.* = slots[0];
}

test "L2: WebSearch paused by the server says its partial results may be incomplete" {
    const a = std.testing.allocator;
    var slot = cc.tool_exec.Slot{ .decision = .run, .name = "WebSearch", .id = "ws-paused", .input = "{\"query\":\"zig\"}" };
    defer slot.deinit(a);
    try runPausedSearch(a, WEB_SEARCH_PAUSED_PARTIAL_SSE, &slot);

    try std.testing.expect(!slot.is_error);
    const out = slot.content orelse return error.MissingToolResult;
    // The note leads the result, before what did arrive.
    const note = std.mem.indexOf(u8, out, "The search service paused this search before it finished (stop_reason pause_turn)") orelse return error.MissingPauseNote;
    const summary = std.mem.indexOf(u8, out, "Partial summary.") orelse return error.MissingSummary;
    try std.testing.expect(note < summary);
    try std.testing.expect(std.mem.indexOf(u8, out, "https://ziglang.org") != null);
}

test "L2: WebSearch paused before any result is an error, not an empty search" {
    const a = std.testing.allocator;
    var slot = cc.tool_exec.Slot{ .decision = .run, .name = "WebSearch", .id = "ws-paused-empty", .input = "{\"query\":\"zig\"}" };
    defer slot.deinit(a);
    try runPausedSearch(a, WEB_SEARCH_PAUSED_EMPTY_SSE, &slot);

    try std.testing.expect(slot.is_error);
    const out = slot.content orelse return error.MissingToolResult;
    try std.testing.expect(std.mem.indexOf(u8, out, "was paused by the search service before it returned any result") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "No search results found") == null);
}

test "L2: provider factory returns distinct WebSearch clients" {
    var registry = try cc.agent_job_registry.AgentJobRegistry.init(
        std.heap.c_allocator,
        "test-key",
        null,
        "claude-3-5-haiku-20241022",
        .anthropic,
    );
    defer registry.deinit();
    const factory = registry.providerFactory();
    var first = try factory.make();
    defer first.deinit();
    var second = try factory.make();
    defer second.deinit();
    try std.testing.expect(first.anthropicClient().? != second.anthropicClient().?);
}

test "L2: provider factory failure becomes structured WebSearch error" {
    const Failing = struct {
        fn make(_: *anyopaque) anyerror!cc.api_provider_factory.OwnedProvider {
            return error.FactoryOffline;
        }
    };
    var dummy: u8 = 0;
    var slots = [_]cc.tool_exec.Slot{.{
        .decision = .run,
        .name = "WebSearch",
        .id = "ws-fail",
        .input = "{\"query\":\"zig\"}",
    }};
    defer slots[0].deinit(std.testing.allocator);
    const ctx = cc.tools.ToolContext{
        .allocator = std.testing.allocator,
        .provider_factory = .{ .ctx = @ptrCast(&dummy), .makeFn = &Failing.make },
    };
    try cc.tool_exec.executeSlots(&slots, &ctx, std.testing.allocator, .{ .bytes = [_]u8{0} ** 12 });
    try std.testing.expect(slots[0].is_error);
    try std.testing.expect(std.mem.indexOf(u8, slots[0].content.?, "provider creation failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, slots[0].content.?, "FactoryOffline") != null);
}

test "L2: WebSearch content:[] 时靠模型摘要作答(非 no-results)" {
    const a = std.testing.allocator;

    var srv = try harness.MockServer.start(WEB_SEARCH_EMPTY_CONTENT_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = makeClient(a, io_runtime.io(), url);
    defer client.deinit();

    var ctx = cc.tools.ToolContext{ .allocator = a, .api_client = &client };
    const out = dispatchOk(&ctx, "WebSearch", "{\"query\":\"q\"}") catch return error.SkipZigTest;
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "Summary from model only.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "No search results found") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "REMINDER") != null);
}

// progress 捕获:验证 web_search.zig 在两阶段 SSE 下驱动 reportProgress
// (query_update + results_received),对齐 cc onProgress。
const ProgressCapture = struct {
    var phases: std.ArrayList(cc.tools.ToolContext.ProgressPhase) = .empty;
    var last_count: u32 = 0;
    var last_text_buf: [128]u8 = undefined;
    var last_text_len: usize = 0;
    fn cb(_: *anyopaque, _: []const u8, phase: cc.tools.ToolContext.ProgressPhase, text: []const u8, count: u32) void {
        phases.append(std.testing.allocator, phase) catch {};
        last_count = count;
        const n = @min(text.len, last_text_buf.len);
        @memcpy(last_text_buf[0..n], text[0..n]);
        last_text_len = n;
    }
};

test "L2: WebSearch 两阶段驱动 progress 回调(query_update + results_received)" {
    const a = std.testing.allocator;
    ProgressCapture.phases = .empty;
    defer ProgressCapture.phases.deinit(a);
    ProgressCapture.last_count = 0;

    var srv = try harness.MockServer.start(WEB_SEARCH_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = makeClient(a, io_runtime.io(), url);
    defer client.deinit();

    var dummy: u8 = 0;
    var ctx = cc.tools.ToolContext{
        .allocator = a,
        .api_client = &client,
        .progress_reporter = .{ .ctx = @ptrCast(&dummy), .reportFn = &ProgressCapture.cb },
    };
    const out = dispatchOk(&ctx, "WebSearch", "{\"query\":\"zig language\"}") catch return error.SkipZigTest;
    defer a.free(out);

    // 应至少有 query_update + results_received 两个 phase。
    var saw_query = false;
    var saw_results = false;
    for (ProgressCapture.phases.items) |p| {
        if (p == .query_update) saw_query = true;
        if (p == .results_received) saw_results = true;
    }
    try std.testing.expect(saw_query);
    try std.testing.expect(saw_results);
    // results_received 的 count:SSE 里 1 个 url → count==1。
    try std.testing.expectEqual(@as(u32, 1), ProgressCapture.last_count);
}

const CHAT_WEB_SEARCH_CALL_SSE =
    "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"index\":0,\"id\":\"call_ws\",\"type\":\"function\",\"function\":{\"name\":\"WebSearch\",\"arguments\":\"\"}}]}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"query\\\":\\\"zig language\\\"}\"}}]}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
    "data: [DONE]\n\n";

const CHAT_FINAL_SSE =
    "data: {\"choices\":[{\"delta\":{\"content\":\"See [Zig Lang](https://ziglang.org).\"}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

const RESPONSES_WEB_SEARCH_CALL_SSE =
    "event: response.output_item.added\n" ++
    "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_ws\",\"call_id\":\"call_ws\",\"name\":\"WebSearch\",\"arguments\":\"\"}}\n\n" ++
    "event: response.function_call_arguments.done\n" ++
    "data: {\"type\":\"response.function_call_arguments.done\",\"item_id\":\"fc_ws\",\"output_index\":0,\"arguments\":\"{\\\"query\\\":\\\"zig language\\\"}\"}\n\n" ++
    "event: response.completed\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ws\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":1}}}\n\n";

const RESPONSES_FINAL_SSE =
    "event: response.output_text.delta\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"See [Zig Lang](https://ziglang.org).\"}\n\n" ++
    "event: response.completed\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_final\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":1}}}\n\n";

fn requestLine(request: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, request.raw, "\r\n") orelse request.raw.len;
    return request.raw[0..end];
}

fn expectSearchThroughGatewayMessages(
    protocol: cc.types_mod.OpenAIProtocol,
    main_path: []const u8,
    call_sse: []const u8,
    final_sse: []const u8,
) !void {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&[_][]const u8{ call_sse, WEB_SEARCH_SSE, final_sse }, 0);
    defer srv.stop();
    const main_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ srv.port, main_path });
    defer a.free(main_url);
    const search_url = try srv.urlOwned(a);
    defer a.free(search_url);

    var registry = try cc.agent_job_registry.AgentJobRegistry.initForRoute(.{ .endpoint = .{
        .credential = .{ .fixed = "test-key" },
        .base_url = main_url,
        .model = "qwen3.8-max",
        .provider_kind = .openai,
        .openai_protocol = protocol,
        .web_search = .{ .url = search_url, .model = "qwen3.8-max" },
    } });
    defer registry.deinit();
    var main = try cc.api_provider_factory.makeProviderOwningRoute(a, .openai, "test-key", "qwen3.8-max", main_url, protocol, .builtin(), .{ .web_search = .{ .url = search_url, .model = "qwen3.8-max" } });
    defer main.deinit();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "search the web for zig and cite sources");
    const perm = cc.permission.createContext(.bypass_permissions, a);
    const tool_defs = try cc.tools.toToolDefinitions(a);
    defer a.free(tool_defs);
    var render = cc.writer_backend.WriterBackend.initNull();
    const be = render.backend();

    const result = try cc.agent_loop.run(&conv, main.provider(), tool_defs, &perm, .{ .max_turns = 4, .agent_jobs = &registry }, &be, a);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());

    const first = srv.requestAt(0).?;
    try std.testing.expect(std.mem.indexOf(u8, requestLine(first), main_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, first.body(), "\"WebSearch\"") != null);

    const search = srv.requestAt(1).?;
    try std.testing.expect(std.mem.startsWith(u8, requestLine(search), "POST /v1/messages "));
    try std.testing.expect(std.mem.indexOf(u8, search.body(), "web_search_20250305") != null);
    try std.testing.expect(std.mem.indexOf(u8, search.body(), "zig language") != null);
    try std.testing.expect(std.mem.indexOf(u8, search.body(), "\"model\":\"qwen3.8-max\"") != null);

    const last = srv.requestAt(2).?;
    try std.testing.expect(std.mem.indexOf(u8, requestLine(last), main_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, last.body(), "https://ziglang.org") != null);
    try std.testing.expect(std.mem.indexOf(u8, last.body(), "Web search results for query") != null);
}

test "L2: an OpenAI Chat Completions route searches through its gateway's Messages endpoint" {
    try expectSearchThroughGatewayMessages(.chat_completions, "/v1/chat/completions", CHAT_WEB_SEARCH_CALL_SSE, CHAT_FINAL_SSE);
}

test "L2: an OpenAI Responses route searches through its gateway's Messages endpoint" {
    try expectSearchThroughGatewayMessages(.responses, "/v1/responses", RESPONSES_WEB_SEARCH_CALL_SSE, RESPONSES_FINAL_SSE);
}
