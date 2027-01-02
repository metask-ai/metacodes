//! 流中途错误的名字约定 L2(api/stream.zig `midStreamReadError`):四条 wire 上
//!   - `RequestFailed` **只**表示连接在流中途断了;
//!   - 服务端在流里声明的失败一律是 `ApiError`(Anthropic 错误帧、OpenAI chat 兼容端与 Gemini 的
//!     顶层 `error` 对象、Responses 的 `response.failed`),并写"API error frame"现场;过载除外,它是
//!     `ServiceUnavailable`,与 HTTP 503/529 同名;
//! 以及它对 agent_loop 每个请求自带的那次重发(`STREAM_RETRIES_PER_REQUEST`,#461)的后果,TUI 默认(不配重试):
//!   ① 服务端报错、零可见输出 → 不重发,api_error(答复不能被重发盖掉);
//!   ② 断连、零可见输出 → 句柄上是 RequestFailed;run 同轮重发一次 → end_turn;
//!   ③ 断连、已流出可见文本 → 同样重发一次(半截以 discarded 撤回)→ end_turn。
//!   ⑤ 过载、零可见输出 → 按 provider 的重试次数和退避重发,用完后 api_error,现场写明重试次数。
//!
//! 2026-10-24 之前:Responses 的 `response.failed` 也报 RequestFailed,与 Anthropic 的断连同名,
//! 所以零产出重发只敢覆盖 stall 与没收尾的流;OpenAI chat / Gemini 的错误 chunk 被当空 chunk
//! 跳过,随后变成"没收尾",服务端的答复反而会被重发。MockServer 的 mid-stream cut 发正文的
//! 前一半后断开连接,不发终止 chunk——两种 cassette 的切点位置由 comptime 断言钉住。

const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

const Wire = enum { anthropic, openai_chat, openai_responses, gemini };
const ALL_WIRES = [_]Wire{ .anthropic, .openai_chat, .openai_responses, .gemini };

// ── cassettes ────────────────────────────────────────────────────────────────

const ANTHROPIC_START = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n";
const ANTHROPIC_PING = "event: ping\ndata: {\"type\": \"ping\"}\n\n";
const ANTHROPIC_TEXT =
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"answer\"}}\n\n";
const ANTHROPIC_END =
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
const ANTHROPIC_ERROR = "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"model not found\"}}\n\n";

const CHAT_TEXT = "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"answer\"},\"finish_reason\":null}]}\n\n";
const CHAT_END = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++ "data: [DONE]\n\n";
/// OpenRouter 等兼容端在流中途报错的形状。
const CHAT_ERROR = "data: {\"error\":{\"message\":\"model not found\",\"code\":404}}\n\n";

const RESPONSES_TEXT =
    "event: response.output_text.delta\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"answer\"}\n\n";
const RESPONSES_END =
    "event: response.completed\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":2}}}\n\n";
const RESPONSES_ERROR =
    "event: response.failed\n" ++
    "data: {\"type\":\"response.failed\",\"response\":{\"id\":\"resp_2\",\"status\":\"failed\",\"error\":{\"code\":\"model_not_found\",\"message\":\"model not found\"}}}\n\n";

const GEMINI_TEXT = "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"answer\"}]}}]}\n\n";
const GEMINI_END = "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\".\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":1,\"candidatesTokenCount\":2}}\n\n";
const GEMINI_ERROR = "data: {\"error\":{\"code\":404,\"message\":\"model not found\",\"status\":\"NOT_FOUND\"}}\n\n";

const COMMENT = ": keepalive\n\n";

fn repeat(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

/// 不可见的填充:保活行。放在可见文本前面,前一半的切点落在它里面;放在后面,切点落在文本之后。
fn padding(comptime wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => repeat(ANTHROPIC_PING, 24),
        .openai_chat, .openai_responses, .gemini => repeat(COMMENT, 48),
    };
}

/// 流的开头:Anthropic 的 message_start 不可见,其余 wire 没有。
fn opening(comptime wire: Wire) []const u8 {
    return if (wire == .anthropic) ANTHROPIC_START else "";
}

fn visibleText(comptime wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => ANTHROPIC_TEXT,
        .openai_chat => CHAT_TEXT,
        .openai_responses => RESPONSES_TEXT,
        .gemini => GEMINI_TEXT,
    };
}

fn ending(comptime wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => ANTHROPIC_END,
        .openai_chat => CHAT_END,
        .openai_responses => RESPONSES_END,
        .gemini => GEMINI_END,
    };
}

fn serverError(comptime wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => ANTHROPIC_ERROR,
        .openai_chat => CHAT_ERROR,
        .openai_responses => RESPONSES_ERROR,
        .gemini => GEMINI_ERROR,
    };
}

fn complete(comptime wire: Wire) []const u8 {
    return comptime opening(wire) ++ visibleText(wire) ++ ending(wire);
}

/// 服务端报错之前没有任何可见输出。
fn errorBeforeText(comptime wire: Wire) []const u8 {
    return comptime opening(wire) ++ serverError(wire);
}

/// 前一半全是不可见内容:切点落在填充里,文本从未到达。
fn dropBeforeText(comptime wire: Wire) []const u8 {
    const body = comptime opening(wire) ++ padding(wire) ++ visibleText(wire) ++ ending(wire);
    comptime {
        @setEvalBranchQuota(200_000);
        const text_at = std.mem.indexOf(u8, body, visibleText(wire)).?;
        if (text_at < body.len / 2) @compileError("dropBeforeText: the cut must land before the visible text");
    }
    return body;
}

/// 文本在前一半里流完,切点落在其后的填充里,停止报告从未到达。
fn dropAfterText(comptime wire: Wire) []const u8 {
    const body = comptime opening(wire) ++ visibleText(wire) ++ padding(wire) ++ ending(wire);
    comptime {
        @setEvalBranchQuota(200_000);
        const text_end = std.mem.indexOf(u8, body, visibleText(wire)).? + visibleText(wire).len;
        if (text_end > body.len / 2) @compileError("dropAfterText: the cut must land after the visible text");
        if (std.mem.indexOf(u8, body, ending(wire)).? < body.len / 2) @compileError("dropAfterText: the stop report must be cut off");
    }
    return body;
}

// ── driver ───────────────────────────────────────────────────────────────────

fn clearLastError() void {
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    _ = cc.api_last_error.take(&buf);
}

fn withProvider(
    comptime wire: Wire,
    a: std.mem.Allocator,
    url: []const u8,
    comptime body: fn (std.mem.Allocator, cc.api_provider.Provider) anyerror!void,
) !void {
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();
    switch (wire) {
        .anthropic => {
            var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
            defer client.deinit();
            try body(a, client.provider());
        },
        .openai_chat, .openai_responses => {
            var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", url);
            defer client.deinit();
            if (wire == .openai_responses) client.protocol = .responses;
            try body(a, client.provider());
        },
        .gemini => {
            var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", url);
            defer client.deinit();
            try body(a, client.provider());
        },
    }
}

fn runOneTurn(a: std.mem.Allocator, provider: cc.api_provider.Provider) !cc.agent_loop.RunResult {
    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};
    var render = cc.writer_backend.WriterBackend.initNull();
    const be = render.backend();
    // TUI 默认:max_stream_turn_retries = 0。
    return cc.agent_loop.run(&conv, provider, defs, &perm, .{
        .max_turns = 1,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
}

/// 只读句柄,直到它报错或结束;返回它报的错(null = 正常结束)。
fn drainError(provider: cc.api_provider.Provider) !?anyerror {
    const msgs = [_]cc.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = try provider.sendStream(&msgs, null, null, null, null, null, "");
    defer handle.deinit();
    while (true) {
        // As a value, not as this function's error: the test compares it.
        const ev = handle.next() catch |err| return @as(?anyerror, err);
        const event = ev orelse return null;
        freeEvent(std.testing.allocator, event);
    }
}

/// Owned payloads go back to the allocator the client used (same contract as agent_loop).
fn freeEvent(a: std.mem.Allocator, event: cc.api_stream.StreamEvent) void {
    switch (event) {
        .text, .thinking, .web_search_query, .reasoning_item => |bytes| a.free(bytes),
        .tool_use_start => |tu| {
            a.free(tu.id);
            a.free(tu.name);
            a.free(tu.input_json);
        },
        .web_search_result => |w| {
            a.free(w.ui_text);
            a.free(w.content_json);
        },
        .usage, .done => {},
    }
}

// ── ① server-declared error before any output: ApiError, not re-sent ─────────

const ServerError = struct {
    fn run(a: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        clearLastError();
        const result = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
        var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const detail = cc.api_last_error.take(&buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.startsWith(u8, detail, "API error frame: "));
        try std.testing.expect(std.mem.indexOf(u8, detail, "model not found") != null);
    }
    fn handle(_: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        try std.testing.expectEqual(@as(?anyerror, error.ApiError), try drainError(provider));
        clearLastError();
    }
};

fn serverErrorNotResent(comptime wire: Wire) !void {
    const a = std.testing.allocator;
    // If it were re-sent, the second response would answer and the Run would end end_turn.
    const bodies = [_][]const u8{ errorBeforeText(wire), complete(wire) };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    try withProvider(wire, a, url, ServerError.run);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());

    var srv_handle = try harness.MockServer.startCassette(&[_][]const u8{errorBeforeText(wire)}, 0);
    defer srv_handle.stop();
    const url_handle = try srv_handle.urlOwned(a);
    defer a.free(url_handle);
    try withProvider(wire, a, url_handle, ServerError.handle);
}

test "L2 stream errors ①: a server-declared error before any output is ApiError on every wire and is not re-sent" {
    inline for (ALL_WIRES) |wire| serverErrorNotResent(wire) catch |err| {
        std.debug.print("wire {s} failed\n", .{@tagName(wire)});
        return err;
    };
}

// ── ② dropped connection before any output: RequestFailed, re-sent once ──────

const DropBefore = struct {
    fn handle(_: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        try std.testing.expectEqual(@as(?anyerror, error.RequestFailed), try drainError(provider));
        clearLastError();
    }
    fn run(a: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        clearLastError();
        const result = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        clearLastError();
    }
};

fn dropBeforeResent(comptime wire: Wire) !void {
    const a = std.testing.allocator;
    {
        var srv = try harness.MockServer.startCassetteMidStreamCut(&[_][]const u8{dropBeforeText(wire)}, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        try withProvider(wire, a, url, DropBefore.handle);
    }
    const bodies = [_][]const u8{ dropBeforeText(wire), complete(wire) };
    var srv = try harness.MockServer.startCassetteMidStreamCut(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    try withProvider(wire, a, url, DropBefore.run);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
}

test "L2 stream errors ②: a connection dropped before any output is RequestFailed on every wire and is re-sent once" {
    inline for (ALL_WIRES) |wire| dropBeforeResent(wire) catch |err| {
        std.debug.print("wire {s} failed\n", .{@tagName(wire)});
        return err;
    };
}

// ── ③ dropped connection after visible text: re-sent once (#461) ─────────────

const DropAfter = struct {
    fn run(a: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        clearLastError();
        const result = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        clearLastError();
    }
};

fn dropAfterResent(comptime wire: Wire) !void {
    const a = std.testing.allocator;
    const bodies = [_][]const u8{ dropAfterText(wire), complete(wire) };
    var srv = try harness.MockServer.startCassetteMidStreamCut(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    try withProvider(wire, a, url, DropAfter.run);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
}

test "L2 stream errors ③: a connection dropped after visible text is re-sent once on every wire (#461)" {
    inline for (ALL_WIRES) |wire| dropAfterResent(wire) catch |err| {
        std.debug.print("wire {s} failed\n", .{@tagName(wire)});
        return err;
    };
}

// ── ④ a local failure keeps its name and is not re-sent ──────────────────────

test "L2 stream errors ④: an over-long SSE line is StreamTooLong, not RequestFailed, and is not re-sent" {
    const a = std.testing.allocator;
    // message_start, then one data line past the 16 MiB line cap: the client gives up on it
    // locally. A re-send would hit the same wall; calling it a dropped connection would lie.
    const line_len = cc.api_stream.MAX_SSE_LINE_BYTES + 2;
    const prefix = ANTHROPIC_START ++ "data: ";
    const huge = try a.alloc(u8, prefix.len + line_len + 2);
    defer a.free(huge);
    @memcpy(huge[0..prefix.len], prefix);
    @memset(huge[prefix.len..][0..line_len], 'x');
    @memcpy(huge[huge.len - 2 ..], "\n\n");

    const bodies = [_][]const u8{ huge, complete(.anthropic) };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    try std.testing.expectEqual(@as(?anyerror, error.StreamTooLong), try drainError(client.provider()));
    clearLastError();
    // The cassette repeats its last body once exhausted, so serve the huge line again.
    const bodies_run = [_][]const u8{ huge, complete(.anthropic) };
    var srv_run = try harness.MockServer.startCassette(&bodies_run, 0);
    defer srv_run.stop();
    const url_run = try srv_run.urlOwned(a);
    defer a.free(url_run);
    var client_run = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url_run);
    defer client_run.deinit();
    const result = try runOneTurn(a, client_run.provider());
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), srv_run.requestCount());
    clearLastError();
}

// ── ⑤ an overloaded frame: ServiceUnavailable, re-sent under the provider's retry policy ──

const ANTHROPIC_OVERLOADED = "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n";
const CHAT_OVERLOADED = "data: {\"error\":{\"message\":\"Provider overloaded\",\"code\":529}}\n\n";
const RESPONSES_OVERLOADED =
    "event: response.failed\n" ++
    "data: {\"type\":\"response.failed\",\"response\":{\"id\":\"resp_2\",\"status\":\"failed\",\"error\":{\"code\":\"server_is_overloaded\",\"message\":\"Our servers are currently overloaded.\"}}}\n\n";
const GEMINI_OVERLOADED = "data: {\"error\":{\"code\":503,\"message\":\"The model is overloaded. Please try again later.\",\"status\":\"UNAVAILABLE\"}}\n\n";

fn overloadedBeforeText(comptime wire: Wire) []const u8 {
    return comptime opening(wire) ++ switch (wire) {
        .anthropic => ANTHROPIC_OVERLOADED,
        .openai_chat => CHAT_OVERLOADED,
        .openai_responses => RESPONSES_OVERLOADED,
        .gemini => GEMINI_OVERLOADED,
    };
}

const MaxRetries = struct {
    previous: ?[:0]u8,

    fn set(value: [*:0]const u8) !MaxRetries {
        const previous = if (std.c.getenv("CLAUDE_CODE_MAX_RETRIES")) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        @import("platform").paths.setEnv("CLAUDE_CODE_MAX_RETRIES", value);
        return .{ .previous = previous };
    }

    fn restore(self: *MaxRetries) void {
        if (self.previous) |previous| {
            @import("platform").paths.setEnv("CLAUDE_CODE_MAX_RETRIES", previous.ptr);
            std.testing.allocator.free(previous);
        } else {
            @import("platform").paths.unsetEnv("CLAUDE_CODE_MAX_RETRIES");
        }
    }
};

const Overloaded = struct {
    fn handle(_: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        try std.testing.expectEqual(@as(?anyerror, error.ServiceUnavailable), try drainError(provider));
        clearLastError();
    }
    fn recovers(a: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        clearLastError();
        const result = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        clearLastError();
    }
    fn exhausts(a: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        clearLastError();
        const result = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
        var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const detail = cc.api_last_error.take(&buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.startsWith(u8, detail, "API error frame (gave up after 2 attempts): "));
        try std.testing.expect(std.mem.indexOf(u8, detail, "overloaded") != null);
    }
};

fn overloadedResent(comptime wire: Wire) !void {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("2");
    defer retries.restore();
    {
        var srv = try harness.MockServer.startCassette(&[_][]const u8{overloadedBeforeText(wire)}, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        try withProvider(wire, a, url, Overloaded.handle);
    }
    {
        const bodies = [_][]const u8{ overloadedBeforeText(wire), complete(wire) };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        try withProvider(wire, a, url, Overloaded.recovers);
        try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    }
    const bodies = [_][]const u8{ overloadedBeforeText(wire), overloadedBeforeText(wire), complete(wire) };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    try withProvider(wire, a, url, Overloaded.exhausts);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
}

test "L2 stream errors ⑤: an overloaded frame is ServiceUnavailable on every wire, re-sent until the provider's attempts run out" {
    inline for (ALL_WIRES) |wire| overloadedResent(wire) catch |err| {
        std.debug.print("wire {s} failed\n", .{@tagName(wire)});
        return err;
    };
}

fn runOneTurnWith(a: std.mem.Allocator, provider: cc.api_provider.Provider, be: *const cc.ui_backend.UiBackend, max_stream_turn_retries: u8, abort: ?*cc.util_abort.AbortSignal) !cc.agent_loop.RunResult {
    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};
    return cc.agent_loop.run(&conv, provider, defs, &perm, .{
        .max_turns = 1,
        .auto_compact_threshold = std.math.maxInt(usize),
        .max_stream_turn_retries = max_stream_turn_retries,
        .abort = abort,
    }, be, a);
}

const HEADLESS_STREAM_RETRIES = 2;

const RetryNotices = struct {
    delays: [8]u64 = undefined,
    attempts: [8]u32 = undefined,
    maxes: [8]u32 = undefined,
    len: usize = 0,
    abort_on_notice: ?*cc.util_abort.AbortSignal = null,

    fn emit(ctx: *anyopaque, _: cc.session_id.SessionId, ev: cc.ui_event.CoreEvent) void {
        const self: *RetryNotices = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .retry_notice => |r| {
                if (self.len < self.delays.len) {
                    self.delays[self.len] = r.delay_ms;
                    self.attempts[self.len] = r.attempt;
                    self.maxes[self.len] = r.max;
                    self.len += 1;
                }
                if (self.abort_on_notice) |signal| signal.abort(.user_interrupt);
            },
            else => {},
        }
    }

    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }

    fn backend(self: *RetryNotices) cc.ui_backend.UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = false };
    }
};

fn anthropicRun(url: []const u8, notices: *RetryNotices, max_stream_turn_retries: u8, abort: ?*cc.util_abort.AbortSignal) !cc.agent_loop.RunResult {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    const be = notices.backend();
    return runOneTurnWith(a, client.provider(), &be, max_stream_turn_retries, abort);
}

test "L2 stream errors ⑤: exhausted overload retries do not fall through to the headless Run allowance" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("2");
    defer retries.restore();
    const overloaded = overloadedBeforeText(.anthropic);
    const bodies = [_][]const u8{ overloaded, overloaded, overloaded, overloaded, complete(.anthropic) };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    clearLastError();
    var notices = RetryNotices{};
    const result = try anthropicRun(url, &notices, HEADLESS_STREAM_RETRIES, null);
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const detail = cc.api_last_error.take(&buf) orelse return error.TestExpectedLastError;
    try std.testing.expect(std.mem.startsWith(u8, detail, "API error frame (gave up after 2 attempts): "));
}

test "L2 stream errors ⑤: an overload after a tool call started before execution is re-sent" {
    const a = std.testing.allocator;
    const tool_then_overload = ANTHROPIC_START ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Glob\",\"input\":{}}}\n\n" ++
        ANTHROPIC_OVERLOADED;
    const bodies = [_][]const u8{ tool_then_overload, complete(.anthropic) };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    clearLastError();
    var notices = RetryNotices{};
    const result = try anthropicRun(url, &notices, HEADLESS_STREAM_RETRIES, null);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    clearLastError();
}

test "L2 stream errors ⑤: an HTTP 529 and an in-stream overload share one attempt limit" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("2");
    defer retries.restore();
    const bodies = [_][]const u8{
        "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
        overloadedBeforeText(.anthropic),
        complete(.anthropic),
    };
    var srv = try harness.MockServer.startHttpCassette(&bodies, &.{ "HTTP/1.1 529 Overloaded", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" });
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    clearLastError();
    var notices = RetryNotices{};
    const result = try anthropicRun(url, &notices, 0, null);
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const detail = cc.api_last_error.take(&buf) orelse return error.TestExpectedLastError;
    try std.testing.expect(std.mem.startsWith(u8, detail, "API error frame (gave up after 2 attempts): "));
}

test "L2 stream errors ⑤: an in-stream overload waits the Retry-After of its response head" {
    const a = std.testing.allocator;
    const bodies = [_][]const u8{ overloadedBeforeText(.anthropic), complete(.anthropic) };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    srv.extra_response_headers = "retry-after: 30\r\n";
    const url = try srv.urlOwned(a);
    defer a.free(url);
    clearLastError();
    var signal = cc.util_abort.AbortSignal.init();
    var notices = RetryNotices{ .abort_on_notice = &signal };
    const result = try anthropicRun(url, &notices, 0, &signal);
    try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), notices.len);
    try std.testing.expectEqual(@as(u64, 30_000), notices.delays[0]);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    clearLastError();
}

test "L2 stream errors ⑤: a gateway frame that reports an upstream 503 is re-sent with backoff, outside the Run allowance" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("3");
    defer retries.restore();
    const gateway_503 = comptime opening(.anthropic) ++
        "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Backend returned 503\",\"upstream_status\":503," ++
        "\"upstream_body\":\"{\\\"type\\\":\\\"error\\\",\\\"error\\\":{\\\"type\\\":\\\"api_error\\\",\\\"message\\\":\\\"no compatible upstream endpoint is available\\\"}}\"}}\n\n";
    const bodies = [_][]const u8{ gateway_503, gateway_503, complete(.anthropic) };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    clearLastError();
    var notices = RetryNotices{};
    const result = try anthropicRun(url, &notices, 0, null);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    try std.testing.expectEqual(@as(usize, 2), notices.len);
    try std.testing.expect(notices.delays[0] >= 500 and notices.delays[0] <= 625);
    try std.testing.expect(notices.delays[1] >= 1000 and notices.delays[1] <= 1250);
    clearLastError();
}

test "L2 stream errors ⑤: an HTTP 529 after an in-stream overload continues the attempt count and the backoff" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("3");
    defer retries.restore();
    const bodies = [_][]const u8{
        overloadedBeforeText(.anthropic),
        "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
        complete(.anthropic),
    };
    var srv = try harness.MockServer.startHttpCassette(&bodies, &.{ "HTTP/1.1 200 OK", "HTTP/1.1 529 Overloaded", "HTTP/1.1 200 OK" });
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    clearLastError();
    var notices = RetryNotices{};
    const result = try anthropicRun(url, &notices, 0, null);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    try std.testing.expectEqual(@as(usize, 2), notices.len);
    try std.testing.expectEqual(@as(u32, 1), notices.attempts[0]);
    try std.testing.expectEqual(@as(u32, 3), notices.maxes[0]);
    try std.testing.expect(notices.delays[0] >= 500 and notices.delays[0] <= 625);
    try std.testing.expectEqual(@as(u32, 2), notices.attempts[1]);
    try std.testing.expectEqual(@as(u32, 3), notices.maxes[1]);
    try std.testing.expect(notices.delays[1] >= 1000 and notices.delays[1] <= 1250);
    clearLastError();
}

const HalfAnswer = struct {
    fn run(a: std.mem.Allocator, provider: cc.api_provider.Provider) anyerror!void {
        clearLastError();
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        var render = cc.writer_backend.WriterBackend.initNull();
        const be = render.backend();
        const result = try cc.agent_loop.run(&conv, provider, defs, &perm, .{
            .max_turns = 1,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), conv.len());
        try std.testing.expectEqual(cc.types_mod.MessageRole.user, conv.messages.items[0].role);
        clearLastError();
    }
};

test "L2 stream errors: a half answer GLM ends with sensitive or network_error stays out of the conversation" {
    const a = std.testing.allocator;
    inline for (.{ "sensitive", "network_error" }) |reason| {
        errdefer std.debug.print("finish_reason {s} failed\n", .{reason});
        const half = CHAT_TEXT ++ "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"" ++ reason ++ "\"}]}\n\ndata: [DONE]\n\n";
        var srv = try harness.MockServer.startCassette(&[_][]const u8{ half, complete(.openai_chat) }, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        try withProvider(.openai_chat, a, url, HalfAnswer.run);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    }
}

const PortalWire = enum { anthropic, openai_chat, openai_responses, gemini, bedrock };
const ALL_PORTAL_WIRES = [_]PortalWire{ .anthropic, .openai_chat, .openai_responses, .gemini, .bedrock };

fn be16(v: usize) [2]u8 {
    return .{ @intCast((v >> 8) & 0xff), @intCast(v & 0xff) };
}

fn be32(v: usize) [4]u8 {
    return .{
        @intCast((v >> 24) & 0xff),
        @intCast((v >> 16) & 0xff),
        @intCast((v >> 8) & 0xff),
        @intCast(v & 0xff),
    };
}

fn awsHeader(comptime name: []const u8, comptime value: []const u8) [1 + name.len + 3 + value.len]u8 {
    return [_]u8{name.len} ++ name[0..name.len].* ++ [_]u8{7} ++ be16(value.len) ++ value[0..value.len].*;
}

fn awsEventLen(comptime event_type: []const u8, comptime json: []const u8) usize {
    return 16 + awsHeader(":event-type", event_type).len + awsHeader(":content-type", "application/json").len + awsHeader(":message-type", "event").len + json.len;
}

fn awsEvent(comptime event_type: []const u8, comptime json: []const u8) *const [awsEventLen(event_type, json)]u8 {
    const frame = comptime blk: {
        @setEvalBranchQuota(200_000);
        const headers = awsHeader(":event-type", event_type) ++ awsHeader(":content-type", "application/json") ++ awsHeader(":message-type", "event");
        const total = awsEventLen(event_type, json);
        const lengths = be32(total) ++ be32(headers.len);
        const head = lengths ++ be32(std.hash.Crc32.hash(&lengths)) ++ headers ++ json[0..json.len].*;
        break :blk head ++ be32(std.hash.Crc32.hash(&head));
    };
    return &frame;
}

const BEDROCK_COMPLETE =
    awsEvent("messageStart", "{\"role\":\"assistant\"}").* ++
    awsEvent("contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"answer\"}}").* ++
    awsEvent("messageStop", "{\"stopReason\":\"end_turn\"}").* ++
    awsEvent("metadata", "{\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}").*;

const RawHttpResponse = struct {
    status_line: []const u8 = "HTTP/1.1 200 OK",
    content_type: ?[]const u8 = "text/html; charset=utf-8",
    body: []const u8 = "",
    chunked: bool = false,
    chunk_size: usize = 0,
    chunk_delay_ms: u32 = 0,
    hold_silent: bool = false,
};

const RawHttpServer = struct {
    const pnet = @import("platform").net;
    const psync = @import("platform").sync;

    listener: pnet.Listener,
    response: RawHttpResponse,
    stop_flag: std.atomic.Value(bool) = .init(false),
    requests: std.atomic.Value(usize) = .init(0),
    thread: std.Thread = undefined,

    fn start(allocator: std.mem.Allocator, response: RawHttpResponse) !*RawHttpServer {
        const listener = try pnet.listenLoopback(0, 16);
        errdefer pnet.closeSocket(listener.sock);
        const self = try allocator.create(RawHttpServer);
        errdefer allocator.destroy(self);
        self.* = .{
            .listener = listener,
            .response = response,
        };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    fn stop(self: *RawHttpServer, allocator: std.mem.Allocator) void {
        self.stop_flag.store(true, .release);
        pnet.shutdownSocket(self.listener.sock);
        self.thread.join();
        pnet.closeSocket(self.listener.sock);
        allocator.destroy(self);
    }

    fn requestCount(self: *const RawHttpServer) usize {
        return self.requests.load(.acquire);
    }

    fn urlOwned(self: *const RawHttpServer, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.listener.port});
    }

    fn sendAll(sock: pnet.Socket, bytes: []const u8) bool {
        var off: usize = 0;
        while (off < bytes.len) {
            const n = pnet.send(sock, bytes[off..]);
            if (n <= 0) return false;
            off += @intCast(n);
        }
        return true;
    }

    fn readRequest(conn: pnet.Socket) void {
        var buf: [16 * 1024]u8 = undefined;
        var total: usize = 0;
        var head_end: ?usize = null;
        var content_len: usize = 0;
        while (total < buf.len and head_end == null) {
            const n = pnet.recv(conn, buf[total..]);
            if (n <= 0) return;
            total += @intCast(n);
            if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n")) |idx| {
                head_end = idx + 4;
                var lines = std.mem.splitSequence(u8, buf[0..idx], "\r\n");
                while (lines.next()) |line| {
                    const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-length")) {
                        content_len = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
                    }
                }
            }
        }
        const he = head_end orelse return;
        var unread = content_len -| (total - he);
        var discard: [4096]u8 = undefined;
        while (unread > 0) {
            const n = pnet.recv(conn, discard[0..@min(unread, discard.len)]);
            if (n <= 0) return;
            unread -= @intCast(n);
        }
    }

    fn serveLoop(self: *RawHttpServer) void {
        while (!self.stop_flag.load(.acquire)) {
            if (!pnet.pollReadable(self.listener.sock, 10)) continue;
            if (self.stop_flag.load(.acquire)) break;
            const conn = pnet.acceptConn(self.listener.sock) orelse continue;
            defer pnet.closeSocket(conn);
            readRequest(conn);
            _ = self.requests.fetchAdd(1, .acq_rel);

            var hdr_buf: [512]u8 = undefined;
            var fbs: std.Io.Writer = .fixed(&hdr_buf);
            fbs.print("{s}\r\n", .{self.response.status_line}) catch continue;
            if (self.response.content_type) |ct| {
                fbs.print("content-type: {s}\r\n", .{ct}) catch continue;
            }
            if (self.response.chunked or self.response.hold_silent) {
                fbs.writeAll("transfer-encoding: chunked\r\n") catch continue;
            } else {
                fbs.print("content-length: {d}\r\n", .{self.response.body.len}) catch continue;
            }
            fbs.writeAll("connection: close\r\n\r\n") catch continue;
            if (!sendAll(conn, fbs.buffered())) continue;

            if (self.response.hold_silent) {
                var probe: [16]u8 = undefined;
                while (!self.stop_flag.load(.acquire)) {
                    if (pnet.pollReadable(conn, 10)) {
                        const got = pnet.recv(conn, &probe);
                        if (got <= 0) break;
                    }
                }
                continue;
            }

            if (self.response.chunked) {
                const step = if (self.response.chunk_size > 0) self.response.chunk_size else self.response.body.len;
                var pos: usize = 0;
                while (pos < self.response.body.len) {
                    const end = @min(pos + step, self.response.body.len);
                    var len_buf: [32]u8 = undefined;
                    const len_hdr = std.fmt.bufPrint(&len_buf, "{x}\r\n", .{end - pos}) catch break;
                    if (!sendAll(conn, len_hdr)) break;
                    if (!sendAll(conn, self.response.body[pos..end])) break;
                    if (!sendAll(conn, "\r\n")) break;
                    pos = end;
                    if (self.response.chunk_delay_ms > 0) psync.sleepMs(self.response.chunk_delay_ms);
                }
                _ = sendAll(conn, "0\r\n\r\n");
            } else {
                _ = sendAll(conn, self.response.body);
            }
        }
    }
};

fn runPortalTurn(
    a: std.mem.Allocator,
    wire: PortalWire,
    url: []const u8,
    detail_out: *?cc.api_model_error.Detail,
) !cc.agent_loop.RunResult {
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};
    var render = cc.writer_backend.WriterBackend.initNull();
    const be = render.backend();

    switch (wire) {
        .anthropic => {
            var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
            defer client.deinit();
            return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 1,
                .auto_compact_threshold = std.math.maxInt(usize),
                .model_error_out = detail_out,
            }, &be, a);
        },
        .openai_chat, .openai_responses => {
            var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", url);
            defer client.deinit();
            if (wire == .openai_responses) client.protocol = .responses;
            return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 1,
                .auto_compact_threshold = std.math.maxInt(usize),
                .model_error_out = detail_out,
            }, &be, a);
        },
        .gemini => {
            var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", url);
            defer client.deinit();
            return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 1,
                .auto_compact_threshold = std.math.maxInt(usize),
                .model_error_out = detail_out,
            }, &be, a);
        },
        .bedrock => {
            var client = cc.api_bedrock.BedrockClient.init(a, io, "k", "anthropic.claude-3", url);
            defer client.deinit();
            return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 1,
                .auto_compact_threshold = std.math.maxInt(usize),
                .model_error_out = detail_out,
            }, &be, a);
        },
    }
}

fn expectUnexpectedHtml(detail_opt: ?cc.api_model_error.Detail) !void {
    const detail = detail_opt orelse return error.TestUnexpectedResult;
    const view = detail.view();
    try std.testing.expectEqualStrings("unexpected_html", @tagName(view.category));
    try std.testing.expectEqual(cc.api_model_error.Retry.not_retryable, view.retry);
    try std.testing.expectEqual(@as(?u16, 200), view.http_status);
    const code = view.code orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("html_response", code);
}

test "L2 200 text/html captive portal sends 1 request and reports unexpected_html on all four clients and Anthropic non-streaming" {
    const a = std.testing.allocator;
    const portal_cases = [_]RawHttpResponse{
        .{
            .content_type = "text/html; charset=utf-8",
            .body = "<!DOCTYPE html><html><body>Wi-Fi Sign In</body></html>",
        },
        .{
            .content_type = "text/plain",
            .body = "<!-- captive portal --><html><body>Sign In</body></html>",
        },
    };

    for (portal_cases) |resp| {
        inline for (ALL_PORTAL_WIRES) |wire| {
            var srv = try RawHttpServer.start(a, resp);
            defer srv.stop(a);
            const url = try srv.urlOwned(a);
            defer a.free(url);
            clearLastError();
            var captured: ?cc.api_model_error.Detail = null;
            const res = try runPortalTurn(a, wire, url, &captured);
            try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
            try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
            try expectUnexpectedHtml(captured);
            clearLastError();
        }
    }

    {
        var srv = try RawHttpServer.start(a, .{
            .content_type = "text/plain",
            .body = "<html>",
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurn(a, .bedrock, url, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try expectUnexpectedHtml(captured);
        clearLastError();
    }

    {
        var srv = try RawHttpServer.start(a, .{
            .content_type = "text/html; charset=utf-8",
            .body = "<!DOCTYPE html><html><body>Login Required</body></html>",
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        var capture: cc.api_model_error.Capture = .{};
        const scope = cc.api_model_error.Scope.enter(&capture);
        defer scope.exit();
        cc.api_model_error.beginRequest();
        cc.api_model_error.noteAttempt();
        clearLastError();
        const msgs = [_]cc.types_mod.ApiMessage{
            .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = "hi" }} },
        };
        const send_res = client.sendMessage(&msgs, null, null);
        if (send_res) |resp| {
            if (resp.content.len > 0) a.free(resp.content);
            if (resp.stop_reason) |sr| a.free(sr);
            if (resp.tool_calls.len > 0) {
                for (resp.tool_calls) |tc| {
                    a.free(tc.id);
                    a.free(tc.name);
                    a.free(tc.input);
                }
                a.free(resp.tool_calls);
            }
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqualStrings("UnexpectedHtmlResponse", @errorName(err));
        }
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        var detail: cc.api_model_error.Detail = .{};
        capture.finish(&detail);
        try expectUnexpectedHtml(detail);
        clearLastError();
    }
}

test "L2 200 text/html with valid slow 1-3 byte SSE chunks and Bedrock 12-byte CRC frame pass through" {
    const a = std.testing.allocator;
    const sse_wires = [_]PortalWire{ .anthropic, .openai_chat, .gemini };
    inline for (sse_wires) |wire| {
        const body = switch (wire) {
            .anthropic => complete(.anthropic),
            .openai_chat => complete(.openai_chat),
            .gemini => complete(.gemini),
            else => unreachable,
        };
        var srv = try RawHttpServer.start(a, .{
            .content_type = "text/html",
            .body = body,
            .chunked = true,
            .chunk_size = 2,
            .chunk_delay_ms = 1,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurn(a, wire, url, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        clearLastError();
    }

    {
        var srv = try RawHttpServer.start(a, .{
            .content_type = "text/html",
            .body = &BEDROCK_COMPLETE,
            .chunked = true,
            .chunk_size = 3,
            .chunk_delay_ms = 1,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurn(a, .bedrock, url, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        clearLastError();
    }
}

test "L2 non-streaming Client.sendMessage replays valid slow 2-byte JSON chunks across text/html, missing Content-Type, and application/json and unregisters abort_registry slot" {
    const a = std.testing.allocator;
    const nonstream_json =
        "{\"id\":\"msg_nonstream_01\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-3-5-haiku-20241022\"," ++
        "\"content\":[{\"type\":\"text\",\"text\":\"compacted non-stream replay ok\"}],\"stop_reason\":\"end_turn\"," ++
        "\"usage\":{\"input_tokens\":4,\"output_tokens\":6}}";
    const content_types = [_]?[]const u8{
        "text/html; charset=utf-8",
        null,
        "application/json",
    };

    for (content_types) |ct| {
        var srv = try RawHttpServer.start(a, .{
            .content_type = ct,
            .body = nonstream_json,
            .chunked = true,
            .chunk_size = 2,
            .chunk_delay_ms = 1,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        clearLastError();

        const msgs = [_]cc.types_mod.ApiMessage{
            .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = "summarize" }} },
        };
        const resp = try client.sendMessage(&msgs, null, null);
        defer {
            if (resp.content.len > 0) a.free(resp.content);
            if (resp.tool_calls.len > 0) {
                for (resp.tool_calls) |tc| {
                    a.free(tc.id);
                    a.free(tc.name);
                    a.free(tc.input);
                }
                a.free(resp.tool_calls);
            }
        }

        try std.testing.expectEqual(@as(usize, 0), client.abort_registry.slots.items.len);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"compacted non-stream replay ok\"}]", resp.content);
        const sr = resp.stop_reason orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("end_turn", sr);
        clearLastError();
    }
}

test "L2 standard streaming content-type does 0-byte preread and body stall still reports StreamStalled" {
    const a = std.testing.allocator;
    {
        var srv = try RawHttpServer.start(a, .{
            .content_type = "text/event-stream; charset=utf-8",
            .hold_silent = true,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 250;
        client.stream_body_idle_timeout_ms = 250;
        const msgs = [_]cc.types_mod.ApiMessage{
            .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = "hi" }} },
        };
        var handle = try client.provider().sendStream(&msgs, null, null, null, null, null, "");
        defer handle.deinit();
        try std.testing.expectError(error.StreamStalled, handle.next());
        clearLastError();
    }
    {
        var srv = try RawHttpServer.start(a, .{
            .content_type = "application/vnd.amazon.eventstream",
            .hold_silent = true,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = cc.api_bedrock.BedrockClient.init(a, io_rt.io(), "k", "anthropic.claude-3", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 250;
        client.stream_body_idle_timeout_ms = 250;
        const msgs = [_]cc.types_mod.ApiMessage{
            .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = "hi" }} },
        };
        var handle = try client.provider().sendStream(&msgs, null, null, null, null, null, "");
        defer handle.deinit();
        try std.testing.expectError(error.StreamStalled, handle.next());
        clearLastError();
    }
}

fn viewSyntheticMessage(view: cc.api_model_error.Detail.View) !bool {
    if (comptime @hasField(cc.api_model_error.Detail.View, "synthetic_message")) {
        return view.synthetic_message;
    } else {
        return error.TestUnexpectedResult;
    }
}

fn viewElapsedMs(view: cc.api_model_error.Detail.View) !u64 {
    if (comptime @hasField(cc.api_model_error.Detail.View, "elapsed_ms")) {
        return view.elapsed_ms;
    } else {
        return error.TestUnexpectedResult;
    }
}

test "L2 HTTP 408/502/503/504 synthetic_message distinguishes upstream prose from kernel fallback" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("1");
    defer retries.restore();

    const cases = [_]struct {
        status_line: []const u8,
        content_type: []const u8,
        body: []const u8,
        expected_cat: cc.api_model_error.Category,
        expected_synthetic: bool,
    }{
        .{ .status_line = "HTTP/1.1 408 Request Timeout", .content_type = "text/plain", .body = "", .expected_cat = .timeout, .expected_synthetic = true },
        .{ .status_line = "HTTP/1.1 502 Bad Gateway", .content_type = "text/html", .body = "<html><body>502 Bad Gateway</body></html>", .expected_cat = .server_error, .expected_synthetic = true },
        .{ .status_line = "HTTP/1.1 503 Service Unavailable", .content_type = "application/json", .body = "{\"error\":{\"code\":\"overloaded\"}}", .expected_cat = .overloaded, .expected_synthetic = true },
        .{ .status_line = "HTTP/1.1 504 Gateway Timeout", .content_type = "application/json", .body = "{\"error\":{\"code\":504}}", .expected_cat = .timeout, .expected_synthetic = true },
        .{ .status_line = "HTTP/1.1 408 Request Timeout", .content_type = "application/json", .body = "{\"error\":{\"message\":\"upstream timed out\"}}", .expected_cat = .timeout, .expected_synthetic = false },
        .{ .status_line = "HTTP/1.1 504 Gateway Timeout", .content_type = "text/plain", .body = "upstream connect timeout", .expected_cat = .timeout, .expected_synthetic = false },
    };

    for (cases) |c| {
        var srv = try RawHttpServer.start(a, .{
            .status_line = c.status_line,
            .content_type = c.content_type,
            .body = c.body,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurn(a, .anthropic, url, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        const detail = captured orelse return error.TestUnexpectedResult;
        const view = detail.view();
        try std.testing.expectEqual(c.expected_cat, view.category);
        try std.testing.expectEqual(c.expected_synthetic, try viewSyntheticMessage(view));
        clearLastError();
    }

    {
        var srv = try RawHttpServer.start(a, .{
            .content_type = "text/html; charset=utf-8",
            .body = "<!DOCTYPE html><html><body>Login</body></html>",
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurn(a, .anthropic, url, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        const detail = captured orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(true, try viewSyntheticMessage(detail.view()));
        clearLastError();
    }
}

test "L2 in-stream upstream_status 408/504 and flat type error including truncated JSON classify accurately" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("1");
    defer retries.restore();

    const stream_cases = [_]struct {
        frame: []const u8,
        expected_synthetic: bool,
    }{
        .{
            .frame = ANTHROPIC_START ++ "event: error\ndata: {\"type\":\"error\",\"error\":{\"upstream_status\":408,\"message\":\"gateway read timeout\"}}\n\n",
            .expected_synthetic = false,
        },
        .{
            .frame = ANTHROPIC_START ++ "event: error\ndata: {\"type\":\"error\",\"error\":{\"upstream_status\":504}}\n\n",
            .expected_synthetic = true,
        },
    };

    for (stream_cases) |sc| {
        var srv = try RawHttpServer.start(a, .{
            .content_type = "text/event-stream",
            .body = sc.frame,
            .chunked = true,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurn(a, .anthropic, url, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        const detail = captured orelse return error.TestUnexpectedResult;
        const view = detail.view();
        try std.testing.expectEqual(cc.api_model_error.Category.timeout, view.category);
        try std.testing.expectEqual(cc.api_model_error.Retry.retryable, view.retry);
        try std.testing.expectEqual(sc.expected_synthetic, try viewSyntheticMessage(view));
        clearLastError();
    }

    const flat_cases = [_][]const u8{
        "{\"type\":\"error\",\"message\":\"upstream timeout\"}",
        "{\"type\":\"error\",\"message\":\"upstream timeout\",\"extra\":\"truncated",
    };
    for (flat_cases) |body| {
        var srv = try RawHttpServer.start(a, .{
            .status_line = "HTTP/1.1 504 Gateway Timeout",
            .content_type = "application/json",
            .body = body,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurn(a, .anthropic, url, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        const detail = captured orelse return error.TestUnexpectedResult;
        const view = detail.view();
        try std.testing.expectEqual(cc.api_model_error.Category.timeout, view.category);
        try std.testing.expectEqual(cc.api_model_error.Retry.retryable, view.retry);
        try std.testing.expect(view.type == null);
        try std.testing.expect(view.code == null);
        try std.testing.expectEqual(false, try viewSyntheticMessage(view));
        clearLastError();
    }
}

test "L2 terminal codes for endpoint_redirect, response_head_timeout, response_body_timeout and awake elapsed_ms" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("1");
    defer retries.restore();

    {
        var srv = try harness.MockServer.startRepeatingStatus(
            "",
            "HTTP/1.1 302 Found",
            "location: http://127.0.0.1/redirected\r\n",
        );
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurn(a, .anthropic, url, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        const detail = captured orelse return error.TestUnexpectedResult;
        const view = detail.view();
        try std.testing.expectEqual(cc.api_model_error.Category.invalid_request, view.category);
        const code = view.code orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("endpoint_redirect", code);
        try std.testing.expectEqual(true, try viewSyntheticMessage(view));
        clearLastError();
    }

    {
        var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{complete(.anthropic)}, 0, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 120;
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        var render = cc.writer_backend.WriterBackend.initNull();
        const be = render.backend();
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .auto_compact_threshold = std.math.maxInt(usize),
            .model_error_out = &captured,
        }, &be, a);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        const detail = captured orelse return error.TestUnexpectedResult;
        const view = detail.view();
        try std.testing.expectEqual(cc.api_model_error.Category.timeout, view.category);
        const code = view.code orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("response_head_timeout", code);
        try std.testing.expectEqual(true, try viewSyntheticMessage(view));
        try std.testing.expect((try viewElapsedMs(view)) >= 80);
        clearLastError();
    }

    {
        var srv = try RawHttpServer.start(a, .{
            .content_type = "text/event-stream",
            .hold_silent = true,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 150;
        client.stream_body_idle_timeout_ms = 150;
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        var render = cc.writer_backend.WriterBackend.initNull();
        const be = render.backend();
        clearLastError();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .auto_compact_threshold = std.math.maxInt(usize),
            .model_error_out = &captured,
        }, &be, a);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        const detail = captured orelse return error.TestUnexpectedResult;
        const view = detail.view();
        try std.testing.expectEqual(cc.api_model_error.Category.timeout, view.category);
        const code = view.code orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("response_body_timeout", code);
        try std.testing.expectEqual(true, try viewSyntheticMessage(view));
        try std.testing.expect((try viewElapsedMs(view)) >= 100);
        clearLastError();
    }
}

fn runPortalTurnConfigured(
    a: std.mem.Allocator,
    wire: PortalWire,
    url: []const u8,
    retry_base_ms: u64,
    head_idle_ms: u64,
    body_idle_ms: ?u64,
    wait_tuning: ?cc.api_provider.WaitTuning,
    be: *const cc.ui_backend.UiBackend,
    detail_out: *?cc.api_model_error.Detail,
) !cc.agent_loop.RunResult {
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};

    switch (wire) {
        .anthropic => {
            var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
            defer client.deinit();
            client.retry_base_ms = retry_base_ms;
            client.stream_idle_timeout_ms = head_idle_ms;
            client.stream_body_idle_timeout_ms = body_idle_ms;
            if (wait_tuning) |wt| client.abort_registry.wait_tuning = wt;
            return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 1,
                .auto_compact_threshold = std.math.maxInt(usize),
                .model_error_out = detail_out,
            }, be, a);
        },
        .openai_chat, .openai_responses => {
            var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", url);
            defer client.deinit();
            if (wire == .openai_responses) client.protocol = .responses;
            client.retry_base_ms = retry_base_ms;
            client.stream_idle_timeout_ms = head_idle_ms;
            client.stream_body_idle_timeout_ms = body_idle_ms;
            if (wait_tuning) |wt| client.abort_registry.wait_tuning = wt;
            return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 1,
                .auto_compact_threshold = std.math.maxInt(usize),
                .model_error_out = detail_out,
            }, be, a);
        },
        .gemini => {
            var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", url);
            defer client.deinit();
            client.retry_base_ms = retry_base_ms;
            client.stream_idle_timeout_ms = head_idle_ms;
            client.stream_body_idle_timeout_ms = body_idle_ms;
            if (wait_tuning) |wt| client.abort_registry.wait_tuning = wt;
            return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 1,
                .auto_compact_threshold = std.math.maxInt(usize),
                .model_error_out = detail_out,
            }, be, a);
        },
        .bedrock => {
            var client = cc.api_bedrock.BedrockClient.init(a, io, "k", "anthropic.claude-3", url);
            defer client.deinit();
            client.retry_base_ms = retry_base_ms;
            client.stream_idle_timeout_ms = head_idle_ms;
            client.stream_body_idle_timeout_ms = body_idle_ms;
            if (wait_tuning) |wt| client.abort_registry.wait_tuning = wt;
            return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 1,
                .auto_compact_threshold = std.math.maxInt(usize),
                .model_error_out = detail_out,
            }, be, a);
        },
    }
}

test "L2 non-200 gateway HTML error pages preserve HTTP status classification and retry rules without captive portal misdiagnosis across all four clients" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("2");
    defer retries.restore();

    const gateway_cases = [_]struct {
        status_line: []const u8,
        expected_status: u16,
        expected_cat: cc.api_model_error.Category,
        expected_retry: cc.api_model_error.Retry,
        expected_requests: usize,
    }{
        .{ .status_line = "HTTP/1.1 403 Forbidden", .expected_status = 403, .expected_cat = .permission, .expected_retry = .not_retryable, .expected_requests = 1 },
        .{ .status_line = "HTTP/1.1 500 Internal Server Error", .expected_status = 500, .expected_cat = .server_error, .expected_retry = .retryable, .expected_requests = 2 },
        .{ .status_line = "HTTP/1.1 502 Bad Gateway", .expected_status = 502, .expected_cat = .server_error, .expected_retry = .retryable, .expected_requests = 2 },
        .{ .status_line = "HTTP/1.1 503 Service Unavailable", .expected_status = 503, .expected_cat = .overloaded, .expected_retry = .retryable, .expected_requests = 2 },
        .{ .status_line = "HTTP/1.1 504 Gateway Timeout", .expected_status = 504, .expected_cat = .timeout, .expected_retry = .retryable, .expected_requests = 2 },
    };

    var render = cc.writer_backend.WriterBackend.initNull();
    const be = render.backend();

    for (gateway_cases) |gc| {
        inline for (ALL_PORTAL_WIRES) |wire| {
            var srv = try RawHttpServer.start(a, .{
                .status_line = gc.status_line,
                .content_type = "text/html; charset=utf-8",
                .body = "<!DOCTYPE html><html><head><title>Gateway Error</title></head><body><h1>Gateway Error</h1></body></html>",
            });
            defer srv.stop(a);
            const url = try srv.urlOwned(a);
            defer a.free(url);
            clearLastError();
            var captured: ?cc.api_model_error.Detail = null;
            const res = try runPortalTurnConfigured(a, wire, url, 1, 5_000, null, null, &be, &captured);
            try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
            try std.testing.expectEqual(gc.expected_requests, srv.requestCount());
            const detail = captured orelse return error.TestUnexpectedResult;
            const view = detail.view();
            try std.testing.expect(view.category != .unexpected_html);
            try std.testing.expectEqual(gc.expected_cat, view.category);
            try std.testing.expectEqual(gc.expected_retry, view.retry);
            try std.testing.expectEqual(@as(?u16, gc.expected_status), view.http_status);
            try std.testing.expect(view.code == null);
            try std.testing.expect(std.mem.indexOf(u8, view.message, "Wi-Fi") == null);
            try std.testing.expect(std.mem.indexOf(u8, view.message, "captive") == null);
            try std.testing.expect(std.mem.indexOf(u8, view.message, "HTML web page") == null);
            try std.testing.expectEqual(true, try viewSyntheticMessage(view));
            clearLastError();
        }
    }
}

test "L2 post-200 silent response without Content-Type switches wait watch to body phase and never re-enters connect retry across all four clients" {
    const a = std.testing.allocator;
    var retries = try MaxRetries.set("3");
    defer retries.restore();

    const WaitCatcher = struct {
        mutex: @import("platform").sync.Mutex = .{},
        waiting_head: usize = 0,
        waiting_body: usize = 0,
        retrying_head_timeout: usize = 0,

        fn emit(ctx: *anyopaque, _: cc.ui_backend.SessionId, ev: cc.ui_event.CoreEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mutex.lock();
            defer self.mutex.unlock();
            switch (ev) {
                .wait_notice => |w| {
                    if (w.active and w.kind == .waiting_head) self.waiting_head += 1;
                    if (w.active and w.kind == .waiting_body) self.waiting_body += 1;
                    if (w.active and w.kind == .retrying_head_timeout) self.retrying_head_timeout += 1;
                },
                else => {},
            }
        }

        fn poll(_: *anyopaque, _: cc.ui_backend.SessionId) ?cc.ui_event.UiEvent {
            return null;
        }

        fn backend(self: *@This()) cc.ui_backend.UiBackend {
            return .{
                .ctx = @ptrCast(self),
                .emit = emit,
                .poll = poll,
                .supports_async_wait_notice = true,
            };
        }
    };

    inline for (ALL_PORTAL_WIRES) |wire| {
        var srv = try RawHttpServer.start(a, .{
            .status_line = "HTTP/1.1 200 OK",
            .content_type = null,
            .hold_silent = true,
        });
        defer srv.stop(a);
        const url = try srv.urlOwned(a);
        defer a.free(url);
        clearLastError();
        var catcher = WaitCatcher{};
        const be = catcher.backend();
        var captured: ?cc.api_model_error.Detail = null;
        const res = try runPortalTurnConfigured(a, wire, url, 1, 300, 620, .{
            .head_notice_ms = 40,
            .body_notice_ms = 60,
            .repeat_interval_ms = 60_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        }, &be, &captured);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());

        catcher.mutex.lock();
        const head_hits = catcher.waiting_head;
        const body_hits = catcher.waiting_body;
        const head_retry_hits = catcher.retrying_head_timeout;
        catcher.mutex.unlock();

        try std.testing.expectEqual(@as(usize, 0), head_hits);
        try std.testing.expectEqual(@as(usize, 0), head_retry_hits);
        try std.testing.expect(body_hits >= 1);

        const detail = captured orelse return error.TestUnexpectedResult;
        const view = detail.view();
        try std.testing.expectEqual(cc.api_model_error.Category.timeout, view.category);
        try std.testing.expectEqual(@as(?u16, 200), view.http_status);
        const code = view.code orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("response_body_timeout", code);
        clearLastError();
    }
}
