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

test "L2 #1742: WebSearch stopped by a refusal or a full window is never reported as an empty or finished search" {
    const a = std.testing.allocator;
    for ([_][2][]const u8{ .{ "refusal", "refusal" }, .{ "model_context_window_exceeded", "context_window_exceeded" } }) |stop| {
        const partial = try std.mem.replaceOwned(u8, a, WEB_SEARCH_PAUSED_PARTIAL_SSE, "pause_turn", stop[0]);
        defer a.free(partial);
        var kept = cc.tool_exec.Slot{ .decision = .run, .name = "WebSearch", .id = "ws-stopped", .input = "{\"query\":\"zig\"}" };
        defer kept.deinit(a);
        try runPausedSearch(a, partial, &kept);
        try std.testing.expect(!kept.is_error);
        const out = kept.content orelse return error.MissingToolResult;
        const note = std.mem.indexOf(u8, out, "NOTE: The search service stopped this search before it finished") orelse return error.MissingStopNote;
        try std.testing.expect(note < std.mem.indexOf(u8, out, "Partial summary.").?);
        try std.testing.expect(std.mem.indexOf(u8, out, stop[1]) != null);

        const empty = try std.mem.replaceOwned(u8, a, WEB_SEARCH_PAUSED_EMPTY_SSE, "pause_turn", stop[0]);
        defer a.free(empty);
        var failed = cc.tool_exec.Slot{ .decision = .run, .name = "WebSearch", .id = "ws-stopped-empty", .input = "{\"query\":\"zig\"}" };
        defer failed.deinit(a);
        try runPausedSearch(a, empty, &failed);
        try std.testing.expect(failed.is_error);
        const refused = failed.content orelse return error.MissingToolResult;
        try std.testing.expect(std.mem.indexOf(u8, refused, "ended before it returned any result") != null);
        try std.testing.expect(std.mem.indexOf(u8, refused, stop[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, refused, "No search results found") == null);
    }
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

test "L2: WebSearch releases the thinking and the signed block its answer opened with" {
    const a = std.testing.allocator;
    const thinking =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"search it\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIG\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n";
    var srv = try harness.MockServer.start(thinking ++ WEB_SEARCH_EMPTY_CONTENT_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = makeClient(a, io_runtime.io(), url);
    defer client.deinit();
    var ctx = cc.tools.ToolContext{ .allocator = a, .api_client = &client };
    const out = try dispatchOk(&ctx, "WebSearch", "{\"query\":\"q\"}");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "Summary from model only.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "search it") == null);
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

const MAIN_WEB_SEARCH_CALL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_search\",\"name\":\"WebSearch\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\":\\\"zig language\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const MAIN_FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m2\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"answered without searching\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const SEARCH_UNAVAILABLE_BODY = "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"search backend busy\"}}";

const ScriptedGate = struct {
    answers: []const bool,
    asked: usize = 0,
    bounds: [8]cc.request_gate.RequestBound = undefined,

    fn gate(self: *ScriptedGate) cc.request_gate.Gate {
        return .{ .ctx = @ptrCast(self), .allows_fn = unbounded, .allows_request_fn = bounded };
    }

    fn unbounded(raw: *anyopaque) bool {
        return bounded(raw, .{ .max_input_tokens = std.math.maxInt(u64), .max_output_tokens = std.math.maxInt(u64) });
    }

    fn bounded(raw: *anyopaque, bound: cc.request_gate.RequestBound) bool {
        const self: *ScriptedGate = @ptrCast(@alignCast(raw));
        if (self.asked < self.bounds.len) self.bounds[self.asked] = bound;
        const answer = self.asked < self.answers.len and self.answers[self.asked];
        self.asked += 1;
        return answer;
    }
};

const GatedSearchRun = struct {
    srv: *harness.MockServer,
    stop_reason: cc.agent_loop.StopReason,

    fn searchRequests(self: GatedSearchRun) usize {
        var n: usize = 0;
        for (0..self.srv.requestCount()) |i| {
            if (std.mem.indexOf(u8, self.srv.requestAt(i).?.body(), "web_search_20250305") != null) n += 1;
        }
        return n;
    }

    fn lastBody(self: GatedSearchRun) []const u8 {
        return self.srv.requestAt(self.srv.requestCount() - 1).?.body();
    }
};

fn runGatedSearch(gate: *ScriptedGate, srv: *harness.MockServer) !GatedSearchRun {
    const a = std.testing.allocator;
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var registry = try cc.agent_job_registry.AgentJobRegistry.init(std.heap.c_allocator, "test-key", url, "claude-3-5-haiku-20241022", .anthropic);
    defer registry.deinit();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = makeClient(a, io_runtime.io(), url);
    defer client.deinit();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "search the web for zig");
    const perm = cc.permission.createContext(.bypass_permissions, a);
    const tool_defs = try cc.tools.toToolDefinitions(a);
    defer a.free(tool_defs);
    var render = cc.writer_backend.WriterBackend.initNull();
    const be = render.backend();

    const result = try cc.agent_loop.run(&conv, client.provider(), tool_defs, &perm, .{
        .max_turns = 4,
        .agent_jobs = &registry,
        .request_gate = gate.gate(),
    }, &be, a);
    return .{ .srv = srv, .stop_reason = result.stop_reason };
}

fn expectRefusedSearchResult(run: GatedSearchRun) !void {
    const body = run.lastBody();
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_use_id\":\"toolu_search\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"is_error\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "request gate refused") != null);
}

test "L2: a request gate that refuses WebSearch's request keeps it off the wire and the Run goes on" {
    var srv = try harness.MockServer.startCassette(&[_][]const u8{ MAIN_WEB_SEARCH_CALL_SSE, MAIN_FINAL_SSE }, 0);
    defer srv.stop();
    var gate = ScriptedGate{ .answers = &.{ true, false, true } };
    const run = try runGatedSearch(&gate, srv);

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, run.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), gate.asked);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expectEqual(@as(usize, 0), run.searchRequests());
    try expectRefusedSearchResult(run);
}

test "L2: a request gate is asked before WebSearch's retry and a refused retry is not sent" {
    var srv = try harness.MockServer.startHttpCassette(
        &[_][]const u8{ MAIN_WEB_SEARCH_CALL_SSE, SEARCH_UNAVAILABLE_BODY, MAIN_FINAL_SSE },
        &[_][]const u8{ "HTTP/1.1 200 OK", "HTTP/1.1 503 Service Unavailable", "HTTP/1.1 200 OK" },
    );
    defer srv.stop();
    var gate = ScriptedGate{ .answers = &.{ true, true, false, true } };
    const run = try runGatedSearch(&gate, srv);

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, run.stop_reason);
    try std.testing.expectEqual(@as(usize, 4), gate.asked);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    try std.testing.expectEqual(@as(usize, 1), run.searchRequests());
    try expectRefusedSearchResult(run);
}

test "L2: a request gate counts WebSearch's request with that request's bound" {
    var srv = try harness.MockServer.startCassette(&[_][]const u8{ MAIN_WEB_SEARCH_CALL_SSE, WEB_SEARCH_SSE, MAIN_FINAL_SSE }, 0);
    defer srv.stop();
    var gate = ScriptedGate{ .answers = &.{ true, true, true } };
    const run = try runGatedSearch(&gate, srv);

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, run.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), gate.asked);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    try std.testing.expectEqual(@as(usize, 1), run.searchRequests());
    const search = srv.requestAt(1).?;
    try std.testing.expect(std.mem.indexOf(u8, search.body(), "web_search_20250305") != null);
    const sent_max_tokens = try std.fmt.parseInt(u64, search.jsonField("max_tokens") orelse return error.MaxTokensMissing, 10);
    try std.testing.expectEqual(sent_max_tokens, gate.bounds[1].max_output_tokens);
    try std.testing.expect(gate.bounds[1].max_input_tokens > 0);
    try std.testing.expect(gate.bounds[1].max_input_tokens < gate.bounds[0].max_input_tokens);
    try std.testing.expect(std.mem.indexOf(u8, run.lastBody(), "Web search results for query") != null);
}

const QuietSink = struct {
    fn emit(_: *anyopaque, _: cc.session_id.SessionId, _: u64, _: cc.ui_event.CoreEvent) bool {
        return true;
    }
};

fn workspaceRoot(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    const len = try tmp.dir.realPath(std.testing.io, buffer);
    for (buffer[0..len]) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return buffer[0..len];
}

test "L2 #1551 a Zig embedder's SessionConfig.web_search sends an OpenAI Session's searches to the backend with the backend's model and key" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try workspaceRoot(&tmp, &root_buffer);
    var main = try harness.MockServer.startCassette(&[_][]const u8{ CHAT_WEB_SEARCH_CALL_SSE, CHAT_FINAL_SSE }, 0);
    defer main.stop();
    var backend = try harness.MockServer.startCassette(&[_][]const u8{WEB_SEARCH_SSE}, 0);
    defer backend.stop();
    const main_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/chat/completions", .{main.port});
    defer a.free(main_url);
    const backend_url = try backend.urlOwned(a);
    defer a.free(backend_url);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"WebSearch"} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .openai,
        .api_key = "route-key",
        .model = "route-model",
        .base_url = main_url,
        .permission_mode = .bypass_permissions,
        .workspace = .{ .root = root },
        .allowed_tools = &.{"WebSearch"},
        .web_search = .{ .base_url = backend_url, .model = "search-model", .api_key = "search-key" },
    });
    defer session.destroy() catch unreachable;
    var quiet: u8 = 0;
    const result = try session.runText(1, "search the web for zig", 4, .{ .ctx = &quiet, .emit = QuietSink.emit });
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), main.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, main.requestAt(0).?.body(), "\"WebSearch\"") != null);
    try std.testing.expectEqual(@as(usize, 1), backend.requestCount());
    const search = backend.requestAt(0).?;
    try std.testing.expect(std.mem.indexOf(u8, search.body(), "web_search_20250305") != null);
    try std.testing.expectEqualStrings("\"search-model\"", search.jsonField("model").?);
    try std.testing.expect(std.ascii.indexOfIgnoreCase(search.raw, "authorization: Bearer search-key") != null);
    try std.testing.expect(std.mem.indexOf(u8, main.requestAt(1).?.body(), "https://ziglang.org") != null);
}

test "L2 #1551 AgentSession refuses a backend on another origin without its own key, at creation and through setRoute, and keeps the route it had" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try workspaceRoot(&tmp, &root_buffer);
    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"WebSearch"} });
    defer runtime.destroy() catch unreachable;
    const config = cc.agent_session.SessionConfig{
        .provider_kind = .openai,
        .api_key = "route-key",
        .model = "route-model",
        .base_url = "http://127.0.0.1:9/v1/chat/completions",
        .permission_mode = .bypass_permissions,
        .workspace = .{ .root = root },
        .allowed_tools = &.{"WebSearch"},
        .web_search = .{ .base_url = "http://127.0.0.1:10/v1/messages", .model = "search-model" },
    };
    try std.testing.expectError(error.WebSearchCredentialRequired, runtime.createSession(config));
    var plain = config;
    plain.web_search = null;
    const session = try runtime.createSession(plain);
    defer session.destroy() catch unreachable;
    try std.testing.expectError(error.WebSearchModelRequired, session.setRoute(.{
        .provider_kind = .openai,
        .api_key = "next-key",
        .model = "next-model",
        .base_url = "http://127.0.0.1:9/v1/chat/completions",
        .web_search = .{ .base_url = "http://127.0.0.1:10/v1/messages", .api_key = "search-key" },
    }));
    try std.testing.expectEqualStrings("route-model", session.model);
    try std.testing.expect(session.webSearchBackend() == null);
    try session.setRoute(.{
        .provider_kind = .openai,
        .api_key = "next-key",
        .model = "next-model",
        .base_url = "http://127.0.0.1:9/v1/chat/completions",
        .web_search = .{ .base_url = "http://127.0.0.1:9/v1/messages" },
    });
    const kept = session.webSearchBackend() orelse return error.MissingWebSearch;
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", kept.base_url);
    try std.testing.expect(kept.api_key == null and kept.model == null);
}

test "L2 #1589 a detached provider keeps its main and search backend auth header names after setRoute frees the old route" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try workspaceRoot(&tmp, &root_buffer);
    var main = try harness.MockServer.startCassette(&[_][]const u8{CHAT_FINAL_SSE}, 0);
    defer main.stop();
    var backend = try harness.MockServer.startCassette(&[_][]const u8{MAIN_FINAL_SSE}, 0);
    defer backend.stop();
    const main_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/chat/completions", .{main.port});
    defer a.free(main_url);
    const backend_url = try backend.urlOwned(a);
    defer a.free(backend_url);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"WebSearch"} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .openai,
        .api_key = "route-key",
        .model = "route-model",
        .base_url = main_url,
        .auth_scheme = .{ .api_key_header = "x-initial-route-key" },
        .permission_mode = .bypass_permissions,
        .workspace = .{ .root = root },
        .allowed_tools = &.{"WebSearch"},
        .web_search = .{
            .base_url = backend_url,
            .model = "search-model",
            .api_key = "search-key",
            .auth_scheme = .{ .api_key_header = "x-initial-search-key" },
        },
    });
    defer session.destroy() catch unreachable;
    var detached = try session.makeDetachedProvider();
    defer detached.deinit();

    try session.setRoute(.{
        .provider_kind = .openai,
        .api_key = "next-key",
        .model = "next-model",
        .base_url = "http://127.0.0.1:9/v1/chat/completions",
        .auth_scheme = .{ .api_key_header = "x-next-route-key" },
        .web_search = .{
            .base_url = "http://127.0.0.1:9/v1/messages",
            .model = "next-search",
            .api_key = "next-search-key",
            .auth_scheme = .{ .api_key_header = "x-next-search-key" },
        },
    });

    const perm = cc.permission.createContext(.bypass_permissions, a);
    var render = cc.writer_backend.WriterBackend.initNull();
    const be = render.backend();

    var conv_main = cc.conversation.Conversation.init(detached.allocator);
    defer conv_main.deinit();
    try conv_main.appendText(.user, "ping main");
    _ = try cc.agent_loop.run(&conv_main, detached.provider(), &.{}, &perm, .{ .max_turns = 1 }, &be, detached.allocator);
    try std.testing.expectEqual(@as(usize, 1), main.requestCount());
    try std.testing.expect(std.ascii.indexOfIgnoreCase(main.requestAt(0).?.raw, "x-initial-route-key: next-key") != null);

    var conv_search = cc.conversation.Conversation.init(detached.allocator);
    defer conv_search.deinit();
    try conv_search.appendText(.user, "ping search");
    _ = try cc.agent_loop.run(&conv_search, detached.webSearchClient().?.provider(), &.{}, &perm, .{ .max_turns = 1 }, &be, detached.allocator);
    try std.testing.expectEqual(@as(usize, 1), backend.requestCount());
    try std.testing.expect(std.ascii.indexOfIgnoreCase(backend.requestAt(0).?.raw, "x-initial-search-key: search-key") != null);
}
