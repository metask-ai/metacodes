//! WebSearch:普通函数工具(对齐 cc WebSearchTool / mecode WebSearchHandler)。
//!
//! 根因背景:把 Anthropic server-tool 异形对象 `{"type":"web_search_...","name":"web_search"}`
//! 直接放进主请求 tools 数组,会毒化 OpenAI-compat 后端(metask/MiniMax)的 function-calling
//! 解析,模型退回 Bash(二分实证)。解法(对齐 cc/mecode):WebSearch 是普通函数工具,
//! 真正搜索在**隔离子请求**里用 server tool 完成——异形只出现在那个单工具子请求,不污染
//! 主对话工具集。子 agent 被异形毒化无所谓(它只干搜索这一件事)。
//!
//! 两阶段交互(对齐 cc makeOutputFromSearchResponse):子请求里模型发 server_tool_use →
//! 后端回 web_search_tool_result(结构化结果块)→ 模型据此续写文本摘要。本 execute 收集:
//!   - .web_search_result 事件的 content_json → title/url 链接(结构化结果)
//!   - .text 事件 → 模型续写摘要
//! 按 cc mapToolResultToToolResultBlockParam 格式化:query 头 + 摘要 + Links + REMINDER。
//! 注:metask 后端常 content:[](不透传结果数组),此时结果全靠模型续写文本。
//!
//! tool_choice 强制 web_search(对齐 cc 弱模型路径):保证模型必发搜索而非闲聊。

const std = @import("std");
const common = @import("metacodes-guard").tools.common;
const types = @import("metacodes-ai").types;
const json_mod = @import("metacodes-ai").json;
const api_stream = @import("metacodes-ai").api.stream;
const admission = @import("metacodes-ai").api.web_search_admission;
const ToolContext = @import("context.zig").ToolContext;
const request_gate = @import("../core/request_gate.zig");
const agent_loop = @import("../core/agent_loop.zig");
const RetryReporter = @import("metacodes-ai").RetryReporter;

/// 子请求建连重试上限(< 主对话 defaultMaxRetries=10:工具内快速失败优于长时间钉死)。
/// LOCKSTEP:WorkBuddy 审计按这个预算给 websearch 失败记录设上界
/// (launch_gate.py `websearch_failures > 3 * websearch_dispatches`)——改这里
/// 必须同步改审计,否则重试耗尽的付费 trial 会在 commit 期被误杀。
const WEB_SEARCH_MAX_RETRIES: u32 = 3;

pub fn execute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const allocator = ctx.allocator;
    const query = common.extractJsonArg(args, "query") orelse return error.MissingQuery;
    if (query.len == 0) return error.EmptyQuery;
    var lease = admission.acquire(ctx.abort) catch return error.Aborted;
    defer lease.release();

    // Parallel-safe path: every invocation owns its HTTP client, IO runtime,
    // and allocator. Legacy embedders without a factory retain the shared
    // client path, but tool_exec keeps that path serial.
    var owned_provider = if (ctx.provider_factory) |factory| factory.make() catch |err| {
        setDetail(ctx, allocator, "web search provider creation failed: {s}", .{@errorName(err)});
        return error.WebSearchUnavailable;
    } else null;
    defer if (owned_provider) |owned| owned.deinit();
    const client = if (owned_provider) |*owned|
        owned.webSearchClient() orelse {
            setDetail(ctx, allocator, "web search requires a route whose provider also serves the model over Anthropic Messages", .{});
            return error.WebSearchUnavailable;
        }
    else
        ctx.api_client orelse return error.WebSearchUnavailable;

    // 隔离子请求:只带 web_search server tool(异形形态只在此处出现,不进主工具集)。
    const tools_one = [_]json_mod.ToolDefinition{.{
        .name = "web_search",
        .description = "",
        .input_schema = .{ .type = "object", .properties = null, .required = &.{} },
        .server_type = "web_search_20250305",
    }};
    // prompt + system 对齐 cc WebSearchTool.call:
    //   user = "Perform a web search for the query: <query>"
    //   system = "You are an assistant for performing a web search tool use"
    const search_prompt = try std.fmt.allocPrint(allocator, "Perform a web search for the query: {s}", .{query});
    defer allocator.free(search_prompt);
    const sys_prompt = "You are an assistant for performing a web search tool use";
    const msgs = [_]types.ApiMessage{.{ .role = .user, .content = &.{.{ .text = search_prompt }} }};

    // tool_choice 强制 web_search(对齐 cc 弱模型路径):保证模型必发搜索。
    const tc = json_mod.ToolChoice{ .type = "tool", .name = "web_search" };

    // retry 版:主对话有建连重试兜底,WebSearch 子请求原走无重试版,恰是最易撞瞬态网络错的路径。
    // 次数按语义配比例:主对话 10 次(唯一的路,必须兜);子请求 3 次(网络真挂时快速失败让模型
    // 换路子,不钉死工具调用两分钟)。
    var admission_gate = AttemptGate{ .gate = ctx.request_gate };
    if (ctx.request_gate != null) {
        const search_provider = client.provider();
        admission_gate.bound = .{
            .max_input_tokens = agent_loop.serializedRequestInputTokenReserve(allocator, search_provider, &msgs, sys_prompt, &tools_one, null) catch std.math.maxInt(u64),
            .max_output_tokens = search_provider.maxTokensFor(null),
        };
    }
    if (!admission_gate.admits()) return refused(ctx, allocator, query);
    var stream = client.sendMessageStreamFullRetry(&msgs, sys_prompt, &tools_one, ctx.abort, null, tc, WEB_SEARCH_MAX_RETRIES, 0, admission_gate.reporter()) catch |err| {
        if (admission_gate.refused) return refused(ctx, allocator, query);
        setDetail(ctx, allocator, "web search request failed: {s}", .{@errorName(err)});
        return error.WebSearchFailed;
    };
    defer stream.deinit();
    // Stream events are owned by the client's allocator. With a per-call
    // provider that is c_allocator, while the final tool result belongs to the
    // job allocator; freeing event payloads through ctx.allocator is invalid.
    const stream_allocator = stream.allocator;
    stream.user_query = query; // 让 UI 装饰显示真实 query

    // 收集:模型续写摘要(model_text)+ 结构化结果链接(links)。
    var model_text: std.ArrayList(u8) = .empty;
    defer model_text.deinit(allocator);
    var links: std.ArrayList(u8) = .empty;
    defer links.deinit(allocator);

    while (true) {
        const ev = stream.next() catch |err| {
            setDetail(ctx, allocator, "web search stream error: {s}", .{@errorName(err)});
            return error.WebSearchFailed;
        };
        const e = ev orelse break;
        switch (e) {
            .text => |t| {
                defer stream_allocator.free(t);
                try model_text.appendSlice(allocator, t);
            },
            .web_search_query => |q| {
                defer stream_allocator.free(q);
                // 对齐 cc query_update:刷新 TUI 第二行 `Searching: <query>`。
                ctx.reportProgress(.query_update, q, 0);
            },
            .web_search_result => |w| {
                defer stream_allocator.free(w.ui_text); // 子请求不显示 UI 装饰
                defer stream_allocator.free(w.content_json);
                // content_json 是原始结果数组(metask 常 "[]")。渲染成 `- title — url` 行。
                const rendered = try api_stream.renderWebSearchResults(allocator, w.content_json);
                defer allocator.free(rendered);
                try links.appendSlice(allocator, rendered);
                // 对齐 cc search_results_received:刷新第二行 `Found N results`。
                // count = content_json 里 "url" 字段数(metask content:[] → 0)。
                const count = countOccurrences(w.content_json, "\"url\"");
                ctx.reportProgress(.results_received, query, @intCast(count));
            },
            .thinking, .reasoning_item => |bytes| stream_allocator.free(bytes),
            // 子请求只带 server tool,不会有 client tool_use;usage/done 无需处理。
            .tool_use_start, .usage, .done => {},
        }
    }

    const text = std.mem.trim(u8, model_text.items, " \t\r\n");
    const link_text = std.mem.trim(u8, links.items, " \t\r\n");
    // pause_turn:服务端工具采样循环到了迭代上限,这次搜索没做完(响应可能停在一个没有
    // 结果块的 server_tool_use 上)。协议的续跑方式是把原响应原样回送,而这个子请求不保留
    // 原始 server 块,做不到原样——那就如实交代没做完,绝不把半截结果、更不能把空结果当成
    // 一次完整的搜索交给模型。
    const stop_reason = stream.stopReason();
    const paused = stop_reason == .pause_turn;
    // 空结果(模型既没续写摘要、后端也没透传结果)→ 对齐 cc/mecode no_results。
    if (text.len == 0 and link_text.len == 0) {
        if (paused) {
            setDetail(ctx, allocator, "web search for \"{s}\" was paused by the search service before it returned any result (stop_reason pause_turn); this is not an empty result. Retry the search or narrow the query.", .{query});
            return error.WebSearchIncomplete;
        }
        if (stop_reason.isAbnormalTerminal()) {
            setDetail(ctx, allocator, "web search for \"{s}\" ended before it returned any result (stop_reason {s}); this is not an empty result. Rephrase the query or continue without this search.", .{ query, @tagName(stop_reason) });
            return error.WebSearchIncomplete;
        }
        return try std.fmt.allocPrint(allocator, "No search results found for: {s}", .{query});
    }

    // 输出格式对齐 cc mapToolResultToToolResultBlockParam:
    //   Web search results for query: "<q>"
    //   <模型摘要>
    //   <结构化链接行>
    //   REMINDER: ...markdown hyperlinks.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.print("Web search results for query: \"{s}\"\n\n", .{query});
    if (paused) {
        try out.writer.writeAll(PAUSED_NOTE ++ "\n\n");
    } else if (stop_reason.isAbnormalTerminal()) {
        try out.writer.print("NOTE: The search service stopped this search before it finished (stop_reason {s}), so the results below may be incomplete.\n\n", .{@tagName(stop_reason)});
    }
    if (text.len > 0) try out.writer.print("{s}\n\n", .{text});
    if (link_text.len > 0) try out.writer.print("{s}\n\n", .{link_text});
    try out.writer.writeAll("REMINDER: You MUST include the sources above in your response to the user using markdown hyperlinks.");
    return try out.toOwnedSlice();
}

/// 搜索被服务端暂停(stop_reason pause_turn)但已有部分结果时,置于结果最前的说明。
const PAUSED_NOTE = "NOTE: The search service paused this search before it finished (stop_reason pause_turn), so the results below may be incomplete. Search again, or narrow the query, if they do not cover the question.";

const AttemptGate = struct {
    gate: ?request_gate.Gate,
    bound: request_gate.RequestBound = .{ .max_input_tokens = std.math.maxInt(u64), .max_output_tokens = std.math.maxInt(u64) },
    refused: bool = false,

    fn admits(self: *AttemptGate) bool {
        const gate = self.gate orelse return true;
        if (gate.allowsRequest(self.bound)) return true;
        self.refused = true;
        return false;
    }

    fn reporter(self: *AttemptGate) ?RetryReporter {
        if (self.gate == null) return null;
        return .{ .state = @ptrCast(self), .failedFn = failed, .beforeAttemptFn = beforeAttempt };
    }

    fn failed(_: *anyopaque, _: u32, _: u32, _: u64, _: []const u8) bool {
        return true;
    }

    fn beforeAttempt(state: *anyopaque, _: u32, _: u32) bool {
        const self: *AttemptGate = @ptrCast(@alignCast(state));
        return self.admits();
    }
};

fn refused(ctx: *const ToolContext, allocator: std.mem.Allocator, query: []const u8) error{RequestBudgetDenied} {
    setDetail(ctx, allocator, "web search for \"{s}\" was not sent: the run's request gate refused this provider request. Answer without searching, or end the turn.", .{query});
    return error.RequestBudgetDenied;
}

fn setDetail(ctx: *const ToolContext, allocator: std.mem.Allocator, comptime fmt: []const u8, a: anytype) void {
    const slot = ctx.error_detail orelse return;
    slot.* = std.fmt.allocPrint(allocator, fmt, a) catch null;
}

/// 数 needle 在 haystack 中出现次数(用于从 content 数组数结果条数)。
fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var n: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |i| : (pos = i + needle.len) n += 1;
    return n;
}
