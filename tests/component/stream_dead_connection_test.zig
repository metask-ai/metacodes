//! 死连接 L2:一个已经证明"流中途沉默时会按节奏发 keepalive"的端点,某条连接连 keepalive 都不来了
//! ——按学到的节奏判连接已死,而不是等满正文进展上限(生产里是 30 分钟)。
//!
//! 2026-10-24 的真实故障:glm-5.3-flash 经 napi,一个请求只收到 TLS 握手 + 响应头 + message_start
//! (6.5 KB),之后 1801 s 一个字节都没有,FIN/RST 也没有;同一网关健康时每 ≤15 s 必发一次 ping。
//! 客户端按 max_tokens 放大的正文上限盲等了 30 分钟,run 以 api_error 收口,用户手动 /retry,
//! 同一请求 18.7 s 完成。修法两层,本文件用真 HTTP 链路 + 真 client + 真 agent loop 逐层证明:
//!   ⑪ 三个 provider client(anthropic / openai chat / gemini)都学到保活节奏,随后的沉默连接在
//!     学到的上限附近被判"Connection dead",远早于正文进展上限,文案点名 keepalive 也没来(读于
//!     `retry_notice` 之时:请求自带的那次重发(#461)随后成功,会清掉现场);
//!   ⑫ 反例:从未在流中途发过 keepalive 的端点,沉默连接仍只按正文进展上限判(旧行为不变);
//!   ⑬ 反例:已学到节奏的端点,keepalive 一直在到的慢流(进展沉默 > 死连接上限)不被误杀;
//!   ⑭ 事故原形:message_start 之后连接死掉,判死后零可见输出 → 同轮自动重发一次 → end_turn。
//! 时间尺度用 `KeepaliveTuning` 缩小(生产:2 s 最小间隔 / 3 个样本 / 4 倍 / 2 分钟下限)。

const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

const Registry = cc.api_provider.RequestAbortRegistry;

const Wire = enum { anthropic, openai_chat, gemini };

/// 滴流间隔:每条 keepalive 前的真实沉默(≥ TUNING.min_gap_ms 才算样本)。
const TRICKLE_MS: u32 = 150;
/// 死连接上限 = max(学到的间隔 × 4, floor)。间隔 ~150 ms → 600 ms,被 floor 抬到 1000 ms;
/// 满载 CI 上间隔漂到 250 ms 以内,上限仍是 floor,断言稳定。
const TUNING = Registry.KeepaliveTuning{ .min_gap_ms = 50, .min_samples = 3, .multiplier = 4, .floor_ms = 1_000 };
/// 正文进展上限故意远大于死连接上限:⑪⑭ 若在它之前结束,就只能是死连接规则判的。
const BODY_MS: u64 = 20_000;
/// ⑫ 用的正文上限:未武装的端点必须等满它。
const SHORT_BODY_MS: u64 = 2_500;
const HEAD_MS: u64 = 5_000;
/// 单用例墙钟上限(真挂死会远超)。
const BOUND_MS: i64 = 10_000;

// ── cassettes ────────────────────────────────────────────────────────────────

const ANTHROPIC_PING = "event: ping\ndata: {\"type\": \"ping\"}\n\n";
const ANTHROPIC_START =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n";
const ANTHROPIC_TEXT_A = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"a\"}}\n\n";
const ANTHROPIC_END =
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"b\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const CHAT_TEXT_A = "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"a\"},\"finish_reason\":null}]}\n\n";
const CHAT_END =
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"b\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

const GEMINI_TEXT_A = "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"a\"}]}}]}\n\n";
const GEMINI_END = "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"b\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":1,\"candidatesTokenCount\":2}}\n\n";

/// SSE 注释行:OpenAI 兼容代理与 Gemini 网关常见的 keepalive 形状。
const COMMENT_KEEPALIVE = ": keepalive\n\n";

/// 进展之后三条 keepalive(各自前面一个 TRICKLE_MS 的沉默)再收尾:恰好够武装。
fn learnBody(comptime wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => ANTHROPIC_START ++ ANTHROPIC_TEXT_A ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_END,
        .openai_chat => CHAT_TEXT_A ++ COMMENT_KEEPALIVE ++ COMMENT_KEEPALIVE ++ COMMENT_KEEPALIVE ++ CHAT_END,
        .gemini => GEMINI_TEXT_A ++ COMMENT_KEEPALIVE ++ COMMENT_KEEPALIVE ++ COMMENT_KEEPALIVE ++ GEMINI_END,
    };
}

/// 同样的回答,但从不发 keepalive(⑫:端点没有证明过自己会 ping)。
fn quietBody(comptime wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => ANTHROPIC_START ++ ANTHROPIC_TEXT_A ++ ANTHROPIC_END,
        .openai_chat => CHAT_TEXT_A ++ CHAT_END,
        .gemini => GEMINI_TEXT_A ++ GEMINI_END,
    };
}

/// 沉默响应:先发 `silentPrefix` 里的可见文本,然后连接死掉不关(尾部永远不发)。
fn silentPrefix(comptime wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => ANTHROPIC_START ++ ANTHROPIC_TEXT_A,
        .openai_chat => CHAT_TEXT_A,
        .gemini => GEMINI_TEXT_A,
    };
}

fn silentBody(comptime wire: Wire) []const u8 {
    return comptime silentPrefix(wire) ++ switch (wire) {
        .anthropic => ANTHROPIC_END,
        .openai_chat => CHAT_END,
        .gemini => GEMINI_END,
    };
}

// ── driver ───────────────────────────────────────────────────────────────────

/// last_error 是进程级单例:同一测试二进制里其它用例可能留下现场,用例开头先清场。
fn clearLastError() void {
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    _ = cc.api_last_error.take(&buf);
}

/// What the TUI would print when a request is re-issued: the stall's
/// `last_error` record, read when `retry_notice` arrives (a re-issue that then
/// succeeds clears it).
const RetryCapture = struct {
    buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined,
    detail: ?[]const u8 = null,
    notices: u32 = 0,

    fn emit(ctx: *anyopaque, _: cc.session_id.SessionId, ev: cc.ui_event.CoreEvent) void {
        const self: *RetryCapture = @ptrCast(@alignCast(ctx));
        if (ev != .retry_notice) return;
        self.notices += 1;
        self.detail = cc.api_last_error.take(&self.buf);
    }

    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }
};

fn runOneTurn(a: std.mem.Allocator, provider: cc.api_provider.Provider) !cc.agent_loop.RunResult {
    var capture = RetryCapture{};
    return runOneTurnCapturing(a, provider, &capture);
}

fn runOneTurnCapturing(a: std.mem.Allocator, provider: cc.api_provider.Provider, capture: *RetryCapture) !cc.agent_loop.RunResult {
    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};
    const be = cc.ui_backend.UiBackend{ .ctx = @ptrCast(capture), .emit = RetryCapture.emit, .poll = RetryCapture.poll, .supports_async_wait_notice = false };
    // TUI 默认:max_stream_turn_retries = 0(每个请求只有自带的那一次重发)。
    return cc.agent_loop.run(&conv, provider, defs, &perm, .{
        .max_turns = 1,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
}

/// 三个 provider client 的流活性旋钮是同一套字段;按线格式建 client,交给 `body` 跑。
fn withClient(
    comptime wire: Wire,
    a: std.mem.Allocator,
    url: []const u8,
    body_ms: u64,
    comptime body: fn (std.mem.Allocator, cc.api_provider.Provider, *Registry) anyerror!void,
) !void {
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();
    switch (wire) {
        .anthropic => {
            var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
            defer client.deinit();
            client.stream_idle_timeout_ms = HEAD_MS;
            client.stream_body_idle_timeout_ms = body_ms;
            client.abort_registry.keepalive_tuning = TUNING;
            try body(a, client.provider(), &client.abort_registry);
        },
        .openai_chat => {
            var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", url);
            defer client.deinit();
            client.stream_idle_timeout_ms = HEAD_MS;
            client.stream_body_idle_timeout_ms = body_ms;
            client.abort_registry.keepalive_tuning = TUNING;
            try body(a, client.provider(), &client.abort_registry);
        },
        .gemini => {
            var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", url);
            defer client.deinit();
            client.stream_idle_timeout_ms = HEAD_MS;
            client.stream_body_idle_timeout_ms = body_ms;
            client.abort_registry.keepalive_tuning = TUNING;
            try body(a, client.provider(), &client.abort_registry);
        },
    }
}

/// The decimal number right after `label` in `text` (e.g. "limit 1000 ms" → 1000).
fn numberAfter(text: []const u8, label: []const u8) !u64 {
    const start = (std.mem.indexOf(u8, text, label) orelse return error.TestExpectedLabel) + label.len;
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(u64, text[start..end], 10);
}

fn keepaliveSamples(registry: *Registry) u32 {
    registry.mutex.lock();
    defer registry.mutex.unlock();
    return registry.keepalive.samples;
}

// ── ⑪ learned cadence → a dead connection is judged dead early, on every wire ──

const ArmedThenDead = struct {
    fn run(a: std.mem.Allocator, provider: cc.api_provider.Provider, registry: *Registry) anyerror!void {
        // Turn 1: the endpoint shows its cadence (three keepalives after real silences).
        const learn = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, learn.stop_reason);
        try std.testing.expectEqual(@as(u32, 3), keepaliveSamples(registry));

        // Turn 2: visible text, then the connection dies without closing.
        clearLastError();
        var capture = RetryCapture{};
        const t0 = cc.util_time.nowMs();
        const dead = try runOneTurnCapturing(a, provider, &capture);
        const elapsed = cc.util_time.nowMs() - t0;
        // Text had streamed; the request's own re-issue (#461) answers.
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, dead.stop_reason);
        try std.testing.expectEqual(@as(u32, 1), capture.notices);
        try std.testing.expect(elapsed >= @as(i64, @intCast(TUNING.floor_ms)));
        // Judged by the learned limit, not by the progress limit (20 s).
        try std.testing.expect(elapsed < BOUND_MS);
        try std.testing.expect(elapsed < @as(i64, @intCast(BODY_MS)));
        const detail = capture.detail orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.startsWith(u8, detail, "Connection dead: "));
        try std.testing.expect(std.mem.indexOf(u8, detail, "not even a keepalive") != null);
        // The printed limit is the learned one (floor 1 s, more only if the cadence drifted),
        // never the 20 s progress limit.
        const limit = try numberAfter(detail, "limit ");
        try std.testing.expect(limit >= TUNING.floor_ms);
        try std.testing.expect(limit < BODY_MS);
        // The verdict spent the evidence.
        try std.testing.expectEqual(@as(u32, 0), keepaliveSamples(registry));
    }
};

fn armedThenDead(comptime wire: Wire) !void {
    const a = std.testing.allocator;
    const bodies = [_][]const u8{ learnBody(wire), silentBody(wire) };
    var srv = try harness.MockServer.startCassetteTrickleSilent(&bodies, TRICKLE_MS, 1, silentPrefix(wire).len);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    try withClient(wire, a, url, BODY_MS, ArmedThenDead.run);
    // The learning turn, the dead attempt, its re-issue.
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
}

test "L2 dead connection ⑪ anthropic: learned keepalive cadence → a silent connection is judged dead at the learned limit, not the 20 s progress limit" {
    try armedThenDead(.anthropic);
}

test "L2 dead connection ⑪ openai chat: SSE comment keepalives arm the rule through the OpenAI client" {
    try armedThenDead(.openai_chat);
}

test "L2 dead connection ⑪ gemini: SSE comment keepalives arm the rule through the Gemini client" {
    try armedThenDead(.gemini);
}

// ── ⑫ an endpoint that never pinged mid-stream keeps the old behaviour ──────

const NeverPinged = struct {
    fn run(a: std.mem.Allocator, provider: cc.api_provider.Provider, registry: *Registry) anyerror!void {
        const first = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, first.stop_reason);
        try std.testing.expectEqual(@as(u32, 0), keepaliveSamples(registry));

        clearLastError();
        var capture = RetryCapture{};
        const t0 = cc.util_time.nowMs();
        const stalled = try runOneTurnCapturing(a, provider, &capture);
        const elapsed = cc.util_time.nowMs() - t0;
        // The request's own re-issue (#461) answers after the stall.
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, stalled.stop_reason);
        try std.testing.expectEqual(@as(u32, 1), capture.notices);
        // Total silence, but no evidence: only the progress limit may end it.
        try std.testing.expect(elapsed >= @as(i64, @intCast(SHORT_BODY_MS)));
        try std.testing.expect(elapsed < BOUND_MS);
        const detail = capture.detail orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.startsWith(u8, detail, "Response body timeout: "));
        try std.testing.expect(std.mem.indexOf(u8, detail, " ms (limit 2500 ms)") != null);
    }
};

fn neverPinged(comptime wire: Wire) !void {
    const a = std.testing.allocator;
    const bodies = [_][]const u8{ quietBody(wire), silentBody(wire) };
    var srv = try harness.MockServer.startCassetteTrickleSilent(&bodies, TRICKLE_MS, 1, silentPrefix(wire).len);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    try withClient(wire, a, url, SHORT_BODY_MS, NeverPinged.run);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
}

test "L2 dead connection ⑫ anthropic: no mid-stream keepalive ever seen → a silent connection waits for the progress limit" {
    try neverPinged(.anthropic);
}

test "L2 dead connection ⑫ openai chat: no mid-stream keepalive ever seen → progress limit only" {
    try neverPinged(.openai_chat);
}

test "L2 dead connection ⑫ gemini: no mid-stream keepalive ever seen → progress limit only" {
    try neverPinged(.gemini);
}

// ── ⑬ an armed endpoint whose keepalives keep arriving is never killed by transport ──

/// 14 个 ping(14 × 150 ms = 2.1 s 的进展沉默,超过 1 s 的死连接上限)之后才有正文。
const SLOW_ALIVE =
    ANTHROPIC_START ++
    ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++
    ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++ ANTHROPIC_PING ++
    ANTHROPIC_TEXT_A ++ ANTHROPIC_END;

const SlowButAlive = struct {
    fn run(a: std.mem.Allocator, provider: cc.api_provider.Provider, registry: *Registry) anyerror!void {
        const learn = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, learn.stop_reason);
        try std.testing.expectEqual(@as(u32, 3), keepaliveSamples(registry));
        clearLastError();
        const t0 = cc.util_time.nowMs();
        const slow = try runOneTurn(a, provider);
        const elapsed = cc.util_time.nowMs() - t0;
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, slow.stop_reason);
        // It really was silent in progress terms for longer than the dead limit.
        try std.testing.expect(elapsed >= @as(i64, @intCast(14 * TRICKLE_MS)));
        var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        try std.testing.expect(cc.api_last_error.take(&buf) == null);
        // Still armed: a progress-silent but alive stream spends nothing and adds samples.
        try std.testing.expect(keepaliveSamples(registry) > 3);
    }
};

test "L2 dead connection ⑬: an armed endpoint's slow stream with keepalives (progress silence > dead limit) completes" {
    const a = std.testing.allocator;
    const bodies = [_][]const u8{ learnBody(.anthropic), SLOW_ALIVE };
    var srv = try harness.MockServer.startCassette(&bodies, TRICKLE_MS);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    try withClient(.anthropic, a, url, BODY_MS, SlowButAlive.run);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
}

// ── ⑭ the incident: message_start, then a dead connection → judged dead → silent retry ──

const IncidentShape = struct {
    fn run(a: std.mem.Allocator, provider: cc.api_provider.Provider, registry: *Registry) anyerror!void {
        const learn = try runOneTurn(a, provider);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, learn.stop_reason);
        try std.testing.expectEqual(@as(u32, 3), keepaliveSamples(registry));
        clearLastError();
        const t0 = cc.util_time.nowMs();
        const result = try runOneTurn(a, provider);
        const elapsed = cc.util_time.nowMs() - t0;
        // Nothing visible had streamed, so the same turn is re-issued once and completes.
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        try std.testing.expect(elapsed >= @as(i64, @intCast(TUNING.floor_ms)));
        try std.testing.expect(elapsed < @as(i64, @intCast(BODY_MS)));
        try std.testing.expect(elapsed < BOUND_MS);
        // The successful retry's HTTP 200 cleared the stall's record.
        var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        try std.testing.expect(cc.api_last_error.take(&buf) == null);
    }
};

test "L2 dead connection ⑭: message_start then a dead connection → judged dead early → zero visible output → one same-turn retry → end_turn" {
    const a = std.testing.allocator;
    // Response 1 sends only message_start + content_block_start (what the incident received),
    // response 2 is the retry and answers normally.
    const bodies = [_][]const u8{ learnBody(.anthropic), quietBody(.anthropic), quietBody(.anthropic) };
    var srv = try harness.MockServer.startCassetteTrickleSilent(&bodies, TRICKLE_MS, 1, ANTHROPIC_START.len);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    try withClient(.anthropic, a, url, BODY_MS, IncidentShape.run);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
}

const BEDROCK_OK = awsEvent("messageStart", "{\"role\":\"assistant\"}").* ++
    awsEvent("contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"a\"}}").* ++
    awsEvent("contentBlockStop", "{\"contentBlockIndex\":0}").* ++
    awsEvent("messageStop", "{\"stopReason\":\"end_turn\"}").* ++
    awsEvent("metadata", "{\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}").*;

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

fn awsEventLen(comptime event_type: []const u8, comptime json: []const u8) usize {
    return 16 + awsHeader(":event-type", event_type).len + awsHeader(":content-type", "application/json").len + awsHeader(":message-type", "event").len + json.len;
}

fn awsHeader(comptime name: []const u8, comptime value: []const u8) [1 + name.len + 3 + value.len]u8 {
    return [_]u8{name.len} ++ name[0..name.len].* ++ [_]u8{7} ++ be16(value.len) ++ value[0..value.len].*;
}

fn be32(comptime value: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, value, .big);
    return out;
}

fn be16(comptime value: u16) [2]u8 {
    var out: [2]u8 = undefined;
    std.mem.writeInt(u16, &out, value, .big);
    return out;
}

const MaxRetriesEnv = struct {
    previous: ?[:0]u8,

    fn set(value: [*:0]const u8) !MaxRetriesEnv {
        const previous = try @import("platform").paths.envUtf8(std.testing.allocator, "CLAUDE_CODE_MAX_RETRIES");
        @import("platform").paths.setEnv("CLAUDE_CODE_MAX_RETRIES", value);
        return .{ .previous = previous };
    }

    fn clear() !MaxRetriesEnv {
        const previous = try @import("platform").paths.envUtf8(std.testing.allocator, "CLAUDE_CODE_MAX_RETRIES");
        @import("platform").paths.unsetEnv("CLAUDE_CODE_MAX_RETRIES");
        return .{ .previous = previous };
    }

    fn restore(self: *MaxRetriesEnv) void {
        if (self.previous) |previous| {
            @import("platform").paths.setEnv("CLAUDE_CODE_MAX_RETRIES", previous.ptr);
            std.testing.allocator.free(previous);
        } else {
            @import("platform").paths.unsetEnv("CLAUDE_CODE_MAX_RETRIES");
        }
    }
};

const RetryNoticeLog = struct {
    attempts: [64]u32 = undefined,
    maxes: [64]u32 = undefined,
    delays: [64]u64 = undefined,
    len: usize = 0,
    abort_on_notice: ?*cc.util_abort.AbortSignal = null,
    on_text_chunk_flag: ?*std.atomic.Value(bool) = null,
    first_notice_ms: std.atomic.Value(i64) = .init(0),

    fn emit(ctx: *anyopaque, _: cc.session_id.SessionId, ev: cc.ui_event.CoreEvent) void {
        const self: *RetryNoticeLog = @ptrCast(@alignCast(ctx));
        if (ev == .text_chunk) {
            if (self.on_text_chunk_flag) |flag| flag.store(true, .release);
            return;
        }
        if (ev != .retry_notice) return;
        const r = ev.retry_notice;
        if (self.len == 0) {
            self.first_notice_ms.store(cc.util_time.nowMs(), .release);
        }
        if (self.len < self.attempts.len) {
            self.attempts[self.len] = r.attempt;
            self.maxes[self.len] = r.max;
            self.delays[self.len] = r.delay_ms;
            self.len += 1;
        }
        if (self.abort_on_notice) |signal| signal.abort(.user_interrupt);
    }

    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }

    fn backend(self: *RetryNoticeLog) cc.ui_backend.UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = false };
    }
};

const FlakyDnsLookup = struct {
    var remaining_failures: std.atomic.Value(u32) = .init(0);

    fn resolve(
        _: std.Io.net.HostName,
        io: std.Io,
        answers: *@import("platform").name_lookup.Answers,
        options: std.Io.net.HostName.LookupOptions,
    ) std.Io.net.HostName.LookupError!void {
        defer answers.close(io);
        while (true) {
            const current = remaining_failures.load(.acquire);
            if (current == 0) break;
            if (remaining_failures.cmpxchgWeak(current, current - 1, .acq_rel, .acquire) == null) {
                return error.UnknownHostName;
            }
        }
        answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = options.port } } }) catch return;
    }
};

const CountingGate = struct {
    asked: usize = 0,

    fn gate(self: *@This()) cc.request_gate.Gate {
        return .{ .ctx = @ptrCast(self), .allows_fn = allows, .allows_request_fn = allowsRequest };
    }

    fn allows(raw: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.asked += 1;
        return true;
    }

    fn allowsRequest(raw: *anyopaque, _: cc.request_gate.RequestBound) bool {
        return allows(raw);
    }
};

const AllWires = enum { anthropic, openai_chat, gemini, bedrock };

fn waitLookupDrain(io: std.Io) !void {
    var waited_ms: u32 = 0;
    while (@import("platform").name_lookup.inFlight() != 0) : (waited_ms += 5) {
        if (waited_ms >= 10_000) return error.TestUnexpectedResult;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

const ANTHROPIC_MESSAGE_START =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n";

const BadNetOpts = struct {
    execution_boundary: ?cc.execution_effect.Boundary = null,
    request_gate: ?cc.request_gate.Gate = null,
    max_stream_turn_retries: u8 = 0,
    max_turns: u32 = 1,
    abort: ?*const cc.util_abort.AbortSignal = null,
    root: ?[]const u8 = null,
    user_message: []const u8 = "hi",
};

fn runBadNetTurn(
    a: std.mem.Allocator,
    provider: cc.api_provider.Provider,
    notices: *RetryNoticeLog,
    model_error_out: ?*?cc.api_model_error.Detail,
    extra_opts: BadNetOpts,
) !cc.agent_loop.RunResult {
    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, extra_opts.user_message);
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs = try cc.tools.toToolDefinitions(a);
    defer a.free(defs);
    const active_defs: []const cc.json_mod.ToolDefinition = if (extra_opts.root != null) defs else &.{};
    const be = notices.backend();
    return cc.agent_loop.run(&conv, provider, active_defs, &perm, .{
        .max_turns = extra_opts.max_turns,
        .auto_compact_threshold = std.math.maxInt(usize),
        .model_error_out = model_error_out,
        .execution_boundary = extra_opts.execution_boundary,
        .request_gate = extra_opts.request_gate,
        .max_stream_turn_retries = extra_opts.max_stream_turn_retries,
        .abort = extra_opts.abort,
        .cwd_abs = extra_opts.root orelse "",
        .home_dir = extra_opts.root orelse "",
    }, &be, a);
}

fn writeToolCallSse(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var input: std.Io.Writer.Allocating = .init(a);
    defer input.deinit();
    try input.writer.writeAll("{\"file_path\":");
    try std.json.Stringify.encodeJsonString(path, .{}, &input.writer);
    try input.writer.writeAll(",\"content\":\"written-once\"}");
    var encoded: std.Io.Writer.Allocating = .init(a);
    defer encoded.deinit();
    try std.json.Stringify.encodeJsonString(input.written(), .{}, &encoded.writer);
    return std.fmt.allocPrint(a, "{s}" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"toolu_k5\",\"name\":\"Write\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":4}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{ ANTHROPIC_MESSAGE_START, encoded.written() });
}

test "L2 K1a: silent head timeout caps at 3 attempts with 1/3 and 2/3 notices across all wires while 503 keeps 10" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    inline for (std.enums.values(AllWires)) |wire| {
        const bodies = [_][]const u8{switch (wire) {
            .anthropic => quietBody(.anthropic),
            .openai_chat => quietBody(.openai_chat),
            .gemini => quietBody(.gemini),
            .bedrock => &BEDROCK_OK,
        }};
        var srv = try harness.MockServer.startCassetteSilentFrom(&bodies, 0);
        defer srv.stop();
        const full_url = try srv.urlOwned(a);
        defer a.free(full_url);
        const origin = full_url[0 .. full_url.len - "/v1/messages".len];
        clearLastError();
        var notices = RetryNoticeLog{};
        var detail_opt: ?cc.api_model_error.Detail = null;
        const result = switch (wire) {
            .anthropic => blk: {
                var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", full_url);
                defer client.deinit();
                client.stream_idle_timeout_ms = 60;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, &detail_opt, .{});
            },
            .openai_chat => blk: {
                var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", full_url);
                defer client.deinit();
                client.stream_idle_timeout_ms = 60;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, &detail_opt, .{});
            },
            .gemini => blk: {
                var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", origin);
                defer client.deinit();
                client.stream_idle_timeout_ms = 60;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, &detail_opt, .{});
            },
            .bedrock => blk: {
                var client = cc.api_bedrock.BedrockClient.init(a, io, "k", "anthropic.claude-3", origin);
                defer client.deinit();
                client.stream_idle_timeout_ms = 60;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, &detail_opt, .{});
            },
        };
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
        try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(@as(u32, 1), notices.attempts[0]);
        try std.testing.expectEqual(@as(u32, 3), notices.maxes[0]);
        try std.testing.expectEqual(@as(u32, 2), notices.attempts[1]);
        try std.testing.expectEqual(@as(u32, 3), notices.maxes[1]);
        const detail = detail_opt orelse return error.TestExpectedModelError;
        try std.testing.expectEqual(cc.api_model_error.Category.timeout, detail.category);
        try std.testing.expectEqual(cc.api_model_error.Retry.retryable, detail.retry);
        try std.testing.expectEqual(@as(u32, 3), detail.attempts);
        var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = cc.api_last_error.take(&buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.startsWith(u8, summary, "Response head timeout (gave up after 3 attempts): "));
    }

    var srv_503 = try harness.MockServer.startRepeatingStatus(
        "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"try later\"}}",
        "HTTP/1.1 503 Service Unavailable",
        "retry-after: 0\r\n",
    );
    defer srv_503.stop();
    const url_503 = try srv_503.urlOwned(a);
    defer a.free(url_503);
    var client_503 = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url_503);
    defer client_503.deinit();
    client_503.retry_base_ms = 1;
    var notices_503 = RetryNoticeLog{};
    const res_503 = try runBadNetTurn(a, client_503.provider(), &notices_503, null, .{});
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res_503.stop_reason);
    try std.testing.expectEqual(@as(usize, 10), srv_503.requestCount());
    try std.testing.expectEqual(@as(usize, 9), notices_503.len);
    try std.testing.expectEqual(@as(u32, 10), notices_503.maxes[0]);
}

test "L2 K1a: explicit CLAUDE_CODE_MAX_RETRIES overrides head timeout 3-attempt default including 0 as 1 attempt" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    {
        var env_guard = try MaxRetriesEnv.set("5");
        defer env_guard.restore();
        var srv = try harness.MockServer.startCassetteSilentFrom(&[_][]const u8{quietBody(.anthropic)}, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 50;
        client.retry_base_ms = 1;
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 5), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 4), notices.len);
        try std.testing.expectEqual(@as(u32, 5), notices.maxes[0]);
    }
    {
        var env_guard = try MaxRetriesEnv.set("0");
        defer env_guard.restore();
        var srv = try harness.MockServer.startCassetteSilentFrom(&[_][]const u8{quietBody(.anthropic)}, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 50;
        client.retry_base_ms = 1;
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 0), notices.len);
    }
}

test "L2 K1b: phase-1 DNS and connect failures recover under budget across wires while phase-3 disconnects keep 10" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    const injected_errors = [_]anyerror{
        error.ConnectionRefused,
        error.UnknownHostName,
        error.NameServerFailure,
        error.HostUnreachable,
        error.AddressNotAvailable,
    };
    for (injected_errors) |injected| {
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 5_000;
        client.retry_base_ms = 1;
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 3, .failure = injected };
        client.request_setup_failure_injector = &injector;
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 0), injector.remaining);
        try std.testing.expectEqual(@as(usize, 3), notices.len);
        try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
    }

    @import("platform").name_lookup.replaceSystemLookupForTest(FlakyDnsLookup.resolve);
    defer @import("platform").name_lookup.replaceSystemLookupForTest(null);
    inline for (std.enums.values(AllWires)) |wire| {
        const body: []const u8 = switch (wire) {
            .anthropic => quietBody(.anthropic),
            .openai_chat => quietBody(.openai_chat),
            .gemini => quietBody(.gemini),
            .bedrock => &BEDROCK_OK,
        };
        var wire_srv = try harness.MockServer.start(body, 0);
        defer wire_srv.stop();
        var host_url_buf: [96]u8 = undefined;
        const wire_url = switch (wire) {
            .anthropic, .openai_chat => try std.fmt.bufPrint(&host_url_buf, "http://recover.localhost:{d}/v1/messages", .{wire_srv.port}),
            .gemini, .bedrock => try std.fmt.bufPrint(&host_url_buf, "http://recover.localhost:{d}", .{wire_srv.port}),
        };
        FlakyDnsLookup.remaining_failures.store(2, .release);
        var notices = RetryNoticeLog{};
        const res = switch (wire) {
            .anthropic => blk: {
                var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", wire_url);
                defer client.deinit();
                client.connect_retry_budget_ms = 5_000;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .openai_chat => blk: {
                var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", wire_url);
                defer client.deinit();
                client.connect_retry_budget_ms = 5_000;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .gemini => blk: {
                var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", wire_url);
                defer client.deinit();
                client.connect_retry_budget_ms = 5_000;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .bedrock => blk: {
                var client = cc.api_bedrock.BedrockClient.init(a, io, "k", "anthropic.claude-3", wire_url);
                defer client.deinit();
                client.connect_retry_budget_ms = 5_000;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
        };
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 0), FlakyDnsLookup.remaining_failures.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), wire_srv.requestCount());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
    }

    var flaky = try harness.MockServer.startFlaky(quietBody(.anthropic), 99);
    defer flaky.stop();
    const flaky_url = try flaky.urlOwned(a);
    defer a.free(flaky_url);
    var post_send_client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", flaky_url);
    defer post_send_client.deinit();
    post_send_client.connect_retry_budget_ms = 60_000;
    post_send_client.retry_base_ms = 1;
    var post_notices = RetryNoticeLog{};
    const post_res = try runBadNetTurn(a, post_send_client.provider(), &post_notices, null, .{});
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, post_res.stop_reason);
    try std.testing.expectEqual(@as(usize, 10), flaky.requestCount());
    try std.testing.expectEqual(@as(usize, 9), post_notices.len);
    try std.testing.expectEqual(@as(u32, 10), post_notices.maxes[0]);
}

test "L2 K1b: wall-clock connect budget stops on time, explicit env overrides, InvalidUrl and 404 do not retry" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    {
        var env_guard = try MaxRetriesEnv.clear();
        defer env_guard.restore();
        var srv = try harness.MockServer.start(quietBody(.anthropic), 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        FakeAwakeClock.reset(1_000, 60_000, 0, 0);
        client.connect_budget_clock_ms = FakeAwakeClock.now;
        client.retry_base_ms = 1;
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 100, .failure = error.ConnectionRefused };
        client.request_setup_failure_injector = &injector;
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        const attempts_made = 100 - injector.remaining;
        try std.testing.expect(attempts_made >= 10 and attempts_made < cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS);
        try std.testing.expectEqual(@as(u32, 11), attempts_made);
        try std.testing.expectEqual(@as(usize, 10), notices.len);
        try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
    }

    inline for (.{ .{ "0", @as(u32, 1) }, .{ "2", @as(u32, 2) }, .{ "10", @as(u32, 10) } }) |case| {
        var env_guard = try MaxRetriesEnv.set(case[0]);
        defer env_guard.restore();
        var srv = try harness.MockServer.start(quietBody(.anthropic), 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 60_000;
        client.retry_base_ms = 1;
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 100, .failure = error.UnknownHostName };
        client.request_setup_failure_injector = &injector;
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(case[1], 100 - injector.remaining);
    }

    {
        var env_guard = try MaxRetriesEnv.clear();
        defer env_guard.restore();
        var bad_url_client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", "://not a url");
        defer bad_url_client.deinit();
        bad_url_client.connect_retry_budget_ms = 5_000;
        bad_url_client.retry_base_ms = 1;
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, bad_url_client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 0), notices.len);

        var srv_404 = try harness.MockServer.startRepeatingStatus("{\"error\":{\"message\":\"not found\"}}", "HTTP/1.1 404 Not Found", "");
        defer srv_404.stop();
        const url_404 = try srv_404.urlOwned(a);
        defer a.free(url_404);
        var client_404 = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url_404);
        defer client_404.deinit();
        client_404.connect_retry_budget_ms = 5_000;
        client_404.retry_base_ms = 1;
        var notices_404 = RetryNoticeLog{};
        const res_404 = try runBadNetTurn(a, client_404.provider(), &notices_404, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res_404.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv_404.requestCount());
        try std.testing.expectEqual(@as(usize, 0), notices_404.len);

        var srv_tls = try harness.MockServer.start(quietBody(.anthropic), 0);
        defer srv_tls.stop();
        const url_tls = try srv_tls.urlOwned(a);
        defer a.free(url_tls);
        var client_tls = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url_tls);
        defer client_tls.deinit();
        client_tls.connect_retry_budget_ms = 60_000;
        client_tls.retry_base_ms = 1;
        var tls_injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 10, .failure = error.TlsInitializationFailed };
        client_tls.request_setup_failure_injector = &tls_injector;
        var notices_tls = RetryNoticeLog{};
        const res_tls = try runBadNetTurn(a, client_tls.provider(), &notices_tls, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res_tls.stop_reason);
        try std.testing.expectEqual(@as(u32, 7), tls_injector.remaining);
        try std.testing.expectEqual(@as(usize, 2), notices_tls.len);
        try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS, notices_tls.maxes[0]);
    }
}

test "L2 K1b RetryUi + execution_boundary: pre-send connect failures past attempt 10 continue and succeed with a valid journal" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    client.connect_retry_budget_ms = 10_000;
    client.retry_base_ms = 1;
    var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 11, .failure = error.ConnectionRefused };
    client.request_setup_failure_injector = &injector;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    const sid = cc.session_id.SessionId.fromSlice("5123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(root, sid);
    defer journal.deinit();

    var notices = RetryNoticeLog{};
    const result = try runBadNetTurn(a, client.provider(), &notices, null, .{
        .execution_boundary = journal.executionBoundary(),
        .root = root,
    });
    try journal.finishRun(@tagName(result.stop_reason));

    const summary = try cc.tool_observation_journal.validate(root, sid);
    try std.testing.expect(summary.complete);
    var loaded = try cc.tool_observation_journal.loadRunDispatches(a, root, try journal.runBinding());
    defer loaded.deinit();

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(u32, 0), injector.remaining);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expectEqual(@as(usize, 11), notices.len);
    try std.testing.expectEqual(@as(u32, 11), notices.attempts[10]);
    try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[10]);
    try std.testing.expectEqual(@as(usize, 12), loaded.provider_attempts.len);
    for (loaded.provider_attempts[0..11], 1..) |attempt, expected| {
        try std.testing.expectEqual(@as(u32, @intCast(expected)), attempt.physical_attempt);
        try std.testing.expectEqual(cc.execution_effect.ProviderAttemptOutcome.api_error, attempt.outcome);
    }
    const final_attempt = loaded.provider_attempts[11];
    try std.testing.expectEqual(@as(u32, 12), final_attempt.physical_attempt);
    try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, final_attempt.max_attempts);
    try std.testing.expectEqual(cc.execution_effect.ProviderAttemptOutcome.succeeded, final_attempt.outcome);
}

test "L2 K1b evaluation_gated: fixed 3-attempt cap holds on pre-send connect failures without entering 10-minute budget" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    client.connect_retry_budget_ms = 10_000;
    client.retry_base_ms = 1;
    var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 20, .failure = error.ConnectionRefused };
    client.request_setup_failure_injector = &injector;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    const sid = cc.session_id.SessionId.fromSlice("6123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(root, sid);
    defer journal.deinit();

    var counting_gate = CountingGate{};
    var notices = RetryNoticeLog{};
    const result = try runBadNetTurn(a, client.provider(), &notices, null, .{
        .execution_boundary = journal.executionBoundary(),
        .request_gate = counting_gate.gate(),
        .root = root,
    });
    try journal.finishRun(@tagName(result.stop_reason));

    var loaded = try cc.tool_observation_journal.loadRunDispatches(a, root, try journal.runBinding());
    defer loaded.deinit();

    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
    try std.testing.expectEqual(@as(u32, 17), injector.remaining);
    try std.testing.expectEqual(@as(usize, 1), counting_gate.asked);
    try std.testing.expectEqual(@as(usize, 2), notices.len);
    try std.testing.expectEqual(@as(u32, 3), notices.maxes[0]);
    try std.testing.expectEqual(@as(usize, 3), loaded.provider_attempts.len);
}

test "L2 K5: mid-stream input_json_delta cuts retry after 1s then 3s, run tool once, and abort promptly during sleep" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    const cut_tool_delta =
        ANTHROPIC_MESSAGE_START ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_k5\",\"name\":\"Write\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"\"}}\n\n";

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = harness.normalizeSlashes(root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)]);
        const target = try std.fmt.allocPrint(a, "{s}/k5-once.txt", .{root});
        defer a.free(target);
        const complete_tool = try writeToolCallSse(a, target);
        defer a.free(complete_tool);

        const bodies = [_][]const u8{ cut_tool_delta, cut_tool_delta, complete_tool, quietBody(.anthropic) };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();

        var notices = RetryNoticeLog{};
        const t0 = cc.util_time.nowMs();
        const result = try runBadNetTurn(a, client.provider(), &notices, null, .{
            .max_turns = 4,
            .max_stream_turn_retries = 2,
            .root = root,
        });
        const elapsed = cc.util_time.nowMs() - t0;

        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        try std.testing.expectEqual(@as(u32, 1), result.tool_calls);
        try std.testing.expectEqual(@as(usize, 4), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(@as(u32, 1), notices.attempts[0]);
        try std.testing.expectEqual(@as(u32, 3), notices.maxes[0]);
        try std.testing.expectEqual(@as(u64, 1_000), notices.delays[0]);
        try std.testing.expectEqual(@as(u32, 2), notices.attempts[1]);
        try std.testing.expectEqual(@as(u32, 3), notices.maxes[1]);
        try std.testing.expectEqual(@as(u64, 3_000), notices.delays[1]);
        try std.testing.expect(elapsed >= 3_800);
        var file_buf: [64]u8 = undefined;
        const written = try tmp.dir.readFile(std.testing.io, "k5-once.txt", &file_buf);
        try std.testing.expectEqualStrings("written-once", written);
    }

    {
        const bodies = [_][]const u8{ cut_tool_delta, quietBody(.anthropic) };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();

        var abort = cc.util_abort.AbortSignal.init();
        var notices = RetryNoticeLog{ .abort_on_notice = &abort };
        const result = try runBadNetTurn(a, client.provider(), &notices, null, .{
            .max_turns = 2,
            .max_stream_turn_retries = 2,
            .abort = &abort,
        });
        const ended_ms = cc.util_time.nowMs();
        const notice_ms = notices.first_notice_ms.load(.acquire);

        try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, result.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 1), notices.len);
        try std.testing.expectEqual(@as(u64, 1_000), notices.delays[0]);
        try std.testing.expect(notice_ms > 0);
        try std.testing.expect(ended_ms - notice_ms < 500);
    }
}

const SilentTlsProxy = struct {
    const pnet = @import("platform").net;
    const RelayPair = struct {
        client: pnet.Socket,
        upstream: pnet.Socket,
        c2u: std.Thread,
        u2c: std.Thread,
    };

    listener: pnet.Listener,
    hang_first_n: u32,
    forward_port: u16,
    stop_flag: std.atomic.Value(bool) = .init(false),
    accepted_count: std.atomic.Value(u32) = .init(0),
    accept_thread: std.Thread = undefined,
    held: [32]pnet.Socket = undefined,
    held_len: usize = 0,
    relays: [8]RelayPair = undefined,
    relays_len: usize = 0,

    fn start(allocator: std.mem.Allocator, hang_first_n: u32, forward_port: u16) !*SilentTlsProxy {
        const listener = try pnet.listenLoopback(0, 16);
        errdefer pnet.closeSocket(listener.sock);
        const self = try allocator.create(SilentTlsProxy);
        errdefer allocator.destroy(self);
        self.* = .{
            .listener = listener,
            .hang_first_n = hang_first_n,
            .forward_port = forward_port,
        };
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    fn stop(self: *SilentTlsProxy, allocator: std.mem.Allocator) void {
        self.stop_flag.store(true, .release);
        pnet.shutdownSocket(self.listener.sock);
        self.accept_thread.join();
        pnet.closeSocket(self.listener.sock);
        for (self.held[0..self.held_len]) |sock| {
            pnet.shutdownSocket(sock);
            pnet.closeSocket(sock);
        }
        for (self.relays[0..self.relays_len]) |*pair| {
            pnet.shutdownSocket(pair.client);
            pnet.shutdownSocket(pair.upstream);
            pair.c2u.join();
            pair.u2c.join();
            pnet.closeSocket(pair.client);
            pnet.closeSocket(pair.upstream);
        }
        allocator.destroy(self);
    }

    fn accepted(self: *const SilentTlsProxy) u32 {
        return self.accepted_count.load(.acquire);
    }

    fn acceptLoop(self: *SilentTlsProxy) void {
        while (!self.stop_flag.load(.acquire)) {
            if (!pnet.pollReadable(self.listener.sock, 10)) continue;
            if (self.stop_flag.load(.acquire)) break;
            const conn = pnet.acceptConn(self.listener.sock) orelse continue;
            const index = self.accepted_count.fetchAdd(1, .acq_rel);
            if (index < self.hang_first_n or self.forward_port == 0) {
                if (self.held_len < self.held.len) {
                    self.held[self.held_len] = conn;
                    self.held_len += 1;
                } else {
                    pnet.closeSocket(conn);
                }
                continue;
            }
            const upstream = pnet.connectLoopback(self.forward_port) catch {
                pnet.closeSocket(conn);
                continue;
            };
            if (self.relays_len >= self.relays.len) {
                pnet.closeSocket(upstream);
                pnet.closeSocket(conn);
                continue;
            }
            const c2u = std.Thread.spawn(.{}, relayLoop, .{ conn, upstream }) catch {
                pnet.closeSocket(upstream);
                pnet.closeSocket(conn);
                continue;
            };
            const u2c = std.Thread.spawn(.{}, relayLoop, .{ upstream, conn }) catch {
                pnet.shutdownSocket(conn);
                pnet.shutdownSocket(upstream);
                c2u.join();
                pnet.closeSocket(upstream);
                pnet.closeSocket(conn);
                continue;
            };
            self.relays[self.relays_len] = .{
                .client = conn,
                .upstream = upstream,
                .c2u = c2u,
                .u2c = u2c,
            };
            self.relays_len += 1;
        }
    }

    fn relayLoop(src: pnet.Socket, dst: pnet.Socket) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = pnet.recv(src, &buf);
            if (n <= 0) break;
            var sent: usize = 0;
            const total: usize = @intCast(n);
            while (sent < total) {
                const w = pnet.send(dst, buf[sent..total]);
                if (w <= 0) return;
                sent += @intCast(w);
            }
        }
        pnet.shutdownSocket(dst);
    }
};

const StalledThenLoopbackLookup = struct {
    var stall_remaining: std.atomic.Value(u32) = .init(0);
    var generation: std.atomic.Value(u32) = .init(0);
    var asked: std.atomic.Value(u32) = .init(0);
    var delay_ms: std.atomic.Value(u32) = .init(0);

    fn reset(stalls: u32) void {
        stall_remaining.store(stalls, .release);
        asked.store(0, .release);
        delay_ms.store(0, .release);
        _ = generation.fetchAdd(1, .acq_rel);
    }

    fn resetDelayed(ms: u32) void {
        stall_remaining.store(0, .release);
        asked.store(0, .release);
        delay_ms.store(ms, .release);
        _ = generation.fetchAdd(1, .acq_rel);
    }

    fn release() void {
        _ = generation.fetchAdd(1, .acq_rel);
        std.Io.Threaded.global_single_threaded.io().futexWake(u32, &generation.raw, std.math.maxInt(u32));
    }

    fn awaitAsked(io: std.Io, count: u32) !void {
        var waited_ms: u32 = 0;
        while (asked.load(.acquire) < count) : (waited_ms += 5) {
            if (waited_ms >= 10_000) return error.TestUnexpectedResult;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    fn resolve(
        _: std.Io.net.HostName,
        io: std.Io,
        answers: *@import("platform").name_lookup.Answers,
        options: std.Io.net.HostName.LookupOptions,
    ) std.Io.net.HostName.LookupError!void {
        defer answers.close(io);
        const entered = generation.load(.acquire);
        _ = asked.fetchAdd(1, .acq_rel);
        while (true) {
            const current = stall_remaining.load(.acquire);
            if (current == 0) break;
            if (stall_remaining.cmpxchgWeak(current, current - 1, .acq_rel, .acquire) == null) {
                const started = std.Io.Clock.awake.now(io);
                while (generation.load(.acquire) == entered and started.untilNow(io, .awake).toMilliseconds() < 30_000) {
                    io.futexWaitTimeout(u32, &generation.raw, entered, .{
                        .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
                    }) catch {};
                }
                return error.UnknownHostName;
            }
        }
        const wait_ms = delay_ms.load(.acquire);
        if (wait_ms > 0) {
            cc.util_time.sleepMs(wait_ms);
        }
        answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = options.port } } }) catch return;
    }
};

test "L2 connect timeout: TLS handshake hang times out, retries cleanly without leaks, and abort interrupts immediately" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    {
        var env_guard = try MaxRetriesEnv.set("2");
        defer env_guard.restore();
        var proxy = try SilentTlsProxy.start(a, 16, 0);
        defer proxy.stop(a);
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{proxy.listener.port});

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.http_client.now = std.Io.Clock.real.now(io);
        client.connect_timeout_ms = 80;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        var detail_opt: ?cc.api_model_error.Detail = null;
        const t0 = cc.util_time.nowMs();
        const res = try runBadNetTurn(a, client.provider(), &notices, &detail_opt, .{});
        const elapsed = cc.util_time.nowMs() - t0;

        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 2), proxy.accepted());
        try std.testing.expectEqual(@as(usize, 1), notices.len);
        try std.testing.expectEqual(@as(u32, 2), notices.maxes[0]);
        try std.testing.expect(elapsed >= 120 and elapsed < 5_000);
        const detail = detail_opt orelse return error.TestExpectedModelError;
        try std.testing.expectEqual(cc.api_model_error.Category.connection, detail.category);
        try std.testing.expectEqual(cc.api_model_error.Retry.retryable, detail.retry);
    }

    {
        var env_guard = try MaxRetriesEnv.clear();
        defer env_guard.restore();
        var proxy = try SilentTlsProxy.start(a, 16, 0);
        defer proxy.stop(a);
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{proxy.listener.port});

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.http_client.now = std.Io.Clock.real.now(io);
        client.connect_timeout_ms = cc.client_mod.DEFAULT_CONNECT_TIMEOUT_MS;
        client.retry_base_ms = 1;

        var abort = cc.util_abort.AbortSignal.init();
        const Aborter = struct {
            proxy: *const SilentTlsProxy,
            abort: *cc.util_abort.AbortSignal,

            fn run(ctx: *@This()) void {
                var waited_ms: u32 = 0;
                while (ctx.proxy.accepted() == 0 and waited_ms < 5_000) : (waited_ms += 5) {
                    cc.util_time.sleepMs(5);
                }
                ctx.abort.abort(.user_interrupt);
            }
        };
        var aborter = Aborter{ .proxy = proxy, .abort = &abort };
        const thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});

        var notices = RetryNoticeLog{};
        const t0 = cc.util_time.nowMs();
        const res = runBadNetTurn(a, client.provider(), &notices, null, .{ .abort = &abort }) catch |err| {
            abort.abort(.user_interrupt);
            thread.join();
            return err;
        };
        thread.join();
        const elapsed = cc.util_time.nowMs() - t0;

        try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 1), proxy.accepted());
        try std.testing.expectEqual(@as(usize, 0), notices.len);
        try std.testing.expect(elapsed < 5_000);
    }
}

test "L2 connect timeout: TLS handshake hang recovers when peer resumes TLS handshake" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
    defer srv.stop();
    const front = try harness.TlsFront.start(srv.port, .{});
    defer front.stop();
    var proxy = try SilentTlsProxy.start(a, 2, front.port);
    defer proxy.stop(a);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{proxy.listener.port});
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    try front.trust(&client.http_client);
    client.connect_timeout_ms = 1_500;
    client.connect_retry_budget_ms = 30_000;
    client.retry_base_ms = 1;

    var notices = RetryNoticeLog{};
    const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(proxy.accepted() >= 3);
    try std.testing.expect(notices.len >= 2);
    try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
}

test "L2 connect timeout: stalled DNS recovers across all four wires with abort == null and honors explicit env and evaluation_gated" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    @import("platform").name_lookup.replaceSystemLookupForTest(StalledThenLoopbackLookup.resolve);
    defer {
        StalledThenLoopbackLookup.release();
        @import("platform").name_lookup.replaceSystemLookupForTest(null);
        waitLookupDrain(io) catch {};
    }

    {
        var env_guard = try MaxRetriesEnv.clear();
        defer env_guard.restore();
        inline for (std.enums.values(AllWires)) |wire| {
            const body: []const u8 = switch (wire) {
                .anthropic => quietBody(.anthropic),
                .openai_chat => quietBody(.openai_chat),
                .gemini => quietBody(.gemini),
                .bedrock => &BEDROCK_OK,
            };
            var wire_srv = try harness.MockServer.start(body, 0);
            defer wire_srv.stop();
            var host_url_buf: [96]u8 = undefined;
            const wire_url = switch (wire) {
                .anthropic, .openai_chat => try std.fmt.bufPrint(&host_url_buf, "http://stalled-dns.localhost:{d}/v1/messages", .{wire_srv.port}),
                .gemini, .bedrock => try std.fmt.bufPrint(&host_url_buf, "http://stalled-dns.localhost:{d}", .{wire_srv.port}),
            };
            StalledThenLoopbackLookup.reset(1);
            var notices = RetryNoticeLog{};
            const t0 = cc.util_time.nowMs();
            const res = switch (wire) {
                .anthropic => blk: {
                    var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", wire_url);
                    defer client.deinit();
                    client.connect_timeout_ms = 350;
                    client.connect_retry_budget_ms = 10_000;
                    client.retry_base_ms = 1;
                    break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
                },
                .openai_chat => blk: {
                    var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", wire_url);
                    defer client.deinit();
                    client.connect_timeout_ms = 350;
                    client.connect_retry_budget_ms = 10_000;
                    client.retry_base_ms = 1;
                    break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
                },
                .gemini => blk: {
                    var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", wire_url);
                    defer client.deinit();
                    client.connect_timeout_ms = 350;
                    client.connect_retry_budget_ms = 10_000;
                    client.retry_base_ms = 1;
                    break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
                },
                .bedrock => blk: {
                    var client = cc.api_bedrock.BedrockClient.init(a, io, "k", "anthropic.claude-3", wire_url);
                    defer client.deinit();
                    client.connect_timeout_ms = 350;
                    client.connect_retry_budget_ms = 10_000;
                    client.retry_base_ms = 1;
                    break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
                },
            };
            const elapsed = cc.util_time.nowMs() - t0;
            StalledThenLoopbackLookup.release();
            try waitLookupDrain(io);
            try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
            try std.testing.expectEqual(@as(usize, 1), wire_srv.requestCount());
            try std.testing.expectEqual(@as(u32, 2), StalledThenLoopbackLookup.asked.load(.acquire));
            try std.testing.expectEqual(@as(usize, 1), notices.len);
            try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
            try std.testing.expect(elapsed >= 300 and elapsed < 5_000);
        }
    }

    {
        var env_guard = try MaxRetriesEnv.set("2");
        defer env_guard.restore();
        StalledThenLoopbackLookup.reset(10);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", "http://stalled-dns.localhost:1/v1/messages");
        defer client.deinit();
        client.connect_timeout_ms = 60;
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        StalledThenLoopbackLookup.release();
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 2), StalledThenLoopbackLookup.asked.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), notices.len);
        try std.testing.expectEqual(@as(u32, 2), notices.maxes[0]);
    }

    {
        var env_guard = try MaxRetriesEnv.clear();
        defer env_guard.restore();
        StalledThenLoopbackLookup.reset(10);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", "http://stalled-dns.localhost:1/v1/messages");
        defer client.deinit();
        client.connect_timeout_ms = 60;
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;
        var counting_gate = CountingGate{};
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{ .request_gate = counting_gate.gate() });
        StalledThenLoopbackLookup.release();
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 3), StalledThenLoopbackLookup.asked.load(.acquire));
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(@as(u32, 3), notices.maxes[0]);
    }
}

test "L2 connect timeout: stream_idle_timeout_ms == 0 disables connect timeout and abort interrupts stalled DNS before 30s" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    @import("platform").name_lookup.replaceSystemLookupForTest(StalledThenLoopbackLookup.resolve);
    defer {
        StalledThenLoopbackLookup.release();
        @import("platform").name_lookup.replaceSystemLookupForTest(null);
        waitLookupDrain(io) catch {};
    }

    {
        var srv = try harness.MockServer.start(quietBody(.anthropic), 0);
        defer srv.stop();
        var host_url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&host_url_buf, "http://slow-dns.localhost:{d}/v1/messages", .{srv.port});
        StalledThenLoopbackLookup.resetDelayed(150);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 0;
        client.connect_timeout_ms = 50;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const t0 = cc.util_time.nowMs();
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        const elapsed = cc.util_time.nowMs() - t0;
        try waitLookupDrain(io);

        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 0), notices.len);
        try std.testing.expect(elapsed >= 130);
    }

    {
        StalledThenLoopbackLookup.reset(5);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", "http://stalled-dns.localhost:1/v1/messages");
        defer client.deinit();
        client.connect_timeout_ms = cc.client_mod.DEFAULT_CONNECT_TIMEOUT_MS;
        client.retry_base_ms = 1;

        var abort = cc.util_abort.AbortSignal.init();
        const Aborter = struct {
            abort: *cc.util_abort.AbortSignal,
            io: std.Io,

            fn run(ctx: *@This()) void {
                StalledThenLoopbackLookup.awaitAsked(ctx.io, 1) catch return;
                ctx.abort.abort(.user_interrupt);
            }
        };
        var aborter = Aborter{ .abort = &abort, .io = io };
        const thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});

        var notices = RetryNoticeLog{};
        const t0 = cc.util_time.nowMs();
        const res = runBadNetTurn(a, client.provider(), &notices, null, .{ .abort = &abort }) catch |err| {
            abort.abort(.user_interrupt);
            StalledThenLoopbackLookup.release();
            thread.join();
            return err;
        };
        thread.join();
        const elapsed = cc.util_time.nowMs() - t0;
        StalledThenLoopbackLookup.release();
        try waitLookupDrain(io);

        try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 0), notices.len);
        try std.testing.expect(elapsed < 5_000);
    }
}

const ScriptedDnsLookup = struct {
    var fail_mask: std.atomic.Value(u64) = .init(0);
    var call_index: std.atomic.Value(u32) = .init(0);

    fn reset(mask: u64) void {
        fail_mask.store(mask, .release);
        call_index.store(0, .release);
    }

    fn calls() u32 {
        return call_index.load(.acquire);
    }

    fn resolve(
        _: std.Io.net.HostName,
        io: std.Io,
        answers: *@import("platform").name_lookup.Answers,
        options: std.Io.net.HostName.LookupOptions,
    ) std.Io.net.HostName.LookupError!void {
        defer answers.close(io);
        const idx = call_index.fetchAdd(1, .acq_rel);
        const mask = fail_mask.load(.acquire);
        if (idx < 64 and ((mask >> @intCast(idx)) & 1) != 0) {
            return error.UnknownHostName;
        }
        answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = options.port } } }) catch return;
    }
};

const FakeAwakeClock = struct {
    var now_ms: std.atomic.Value(u64) = .init(0);
    var step_ms: std.atomic.Value(u64) = .init(0);
    var sleep_on_call: std.atomic.Value(u32) = .init(0);
    var sleep_wall_ms: std.atomic.Value(u64) = .init(0);
    var calls: std.atomic.Value(u32) = .init(0);

    fn reset(start_ms: u64, step: u64, sleep_at_call: u32, wall_sleep_ms: u64) void {
        now_ms.store(start_ms, .release);
        step_ms.store(step, .release);
        sleep_on_call.store(sleep_at_call, .release);
        sleep_wall_ms.store(wall_sleep_ms, .release);
        calls.store(0, .release);
    }

    fn now() u64 {
        const c = calls.fetchAdd(1, .acq_rel) + 1;
        if (c == sleep_on_call.load(.acquire)) {
            const wall = sleep_wall_ms.load(.acquire);
            if (wall > 0) cc.util_time.sleepMs(wall);
        }
        return now_ms.fetchAdd(step_ms.load(.acquire), .acq_rel);
    }
};

fn bitRange(start: u6, count: u6) u64 {
    var mask: u64 = 0;
    var i: u6 = 0;
    while (i < count) : (i += 1) {
        mask |= @as(u64, 1) << (start + i);
    }
    return mask;
}

const ANTHROPIC_STREAM_OVERLOADED =
    "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n";

test "L2 M1 mixed failures: prior pre-send connect failures do not consume HeadTimeout or 503 retry budgets" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    {
        const bodies = [_][]const u8{quietBody(.anthropic)};
        var srv = try harness.MockServer.startCassetteSilentFrom(&bodies, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 600;
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 5, .failure = error.ConnectionRefused };
        client.request_setup_failure_injector = &injector;

        var notices = RetryNoticeLog{};
        var detail_opt: ?cc.api_model_error.Detail = null;
        const res = try runBadNetTurn(a, client.provider(), &notices, &detail_opt, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 0), injector.remaining);
        try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 7), notices.len);
        try std.testing.expectEqual(@as(u32, 6), notices.attempts[5]);
        try std.testing.expectEqual(@as(u32, 8), notices.maxes[5]);
        try std.testing.expectEqual(@as(u32, 7), notices.attempts[6]);
        try std.testing.expectEqual(@as(u32, 8), notices.maxes[6]);
        const detail = detail_opt orelse return error.TestExpectedModelError;
        try std.testing.expectEqual(cc.api_model_error.Category.timeout, detail.category);
    }

    {
        var srv = try harness.MockServer.startRepeatingStatus(
            "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"try later\"}}",
            "HTTP/1.1 503 Service Unavailable",
            "",
        );
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 12, .failure = error.ConnectionRefused };
        client.request_setup_failure_injector = &injector;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 0), injector.remaining);
        try std.testing.expectEqual(@as(usize, 10), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 21), notices.len);
        try std.testing.expectEqual(@as(u32, 13), notices.attempts[12]);
        try std.testing.expectEqual(@as(u32, 22), notices.maxes[12]);
        try std.testing.expectEqual(@as(u32, 21), notices.attempts[20]);
        try std.testing.expectEqual(@as(u32, 22), notices.maxes[20]);
    }

    {
        const bodies = [_][]const u8{ quietBody(.anthropic), quietBody(.anthropic), quietBody(.anthropic) };
        var srv = try harness.MockServer.startCassetteSilent(&bodies, 0, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 600;
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 5, .failure = error.ConnectionRefused };
        client.request_setup_failure_injector = &injector;

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
        const root = root_buf[0..root_len];
        const sid = cc.session_id.SessionId.fromSlice("5123456789abcdef01234569").?;
        var journal = try cc.tool_observation_journal.Journal.init(root, sid);
        defer journal.deinit();

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{
            .execution_boundary = journal.executionBoundary(),
            .root = root,
        });
        try journal.finishRun(@tagName(res.stop_reason));
        const summary = try cc.tool_observation_journal.validate(root, sid);
        try std.testing.expect(summary.complete);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 6), notices.len);
    }
}

test "L2 S2 large body send stall maps to HeadTimeout and caps at 3 attempts across all wires" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    const big_msg = try a.alloc(u8, 16 * 1024 * 1024);
    defer a.free(big_msg);
    @memset(big_msg, 'x');
    const msgs = [_]cc.types_mod.ApiMessage{.{
        .role = .user,
        .content = &.{.{ .text = big_msg }},
    }};

    const DirectReporter = struct {
        maxes: [16]u32 = undefined,
        len: usize = 0,

        fn failed(state: *anyopaque, _: u32, max: u32, _: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(state));
            if (self.len < self.maxes.len) {
                self.maxes[self.len] = max;
                self.len += 1;
            }
            return true;
        }

        fn beforeAttempt(_: *anyopaque, _: u32, _: u32) bool {
            return true;
        }

        fn reporter(self: *@This()) cc.api_provider.RetryReporter {
            return .{
                .state = @ptrCast(self),
                .failedFn = failed,
                .beforeAttemptFn = beforeAttempt,
                .connect_budget_enabled = true,
            };
        }
    };

    inline for (std.enums.values(AllWires)) |wire| {
        var proxy = try SilentTlsProxy.start(a, 16, 0);
        defer proxy.stop(a);
        var url_buf: [64]u8 = undefined;
        const url = switch (wire) {
            .anthropic, .openai_chat => try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{proxy.listener.port}),
            .gemini, .bedrock => try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}", .{proxy.listener.port}),
        };
        clearLastError();
        var rep = DirectReporter{};
        const send_res = switch (wire) {
            .anthropic => blk: {
                var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
                defer client.deinit();
                client.stream_idle_timeout_ms = 60;
                client.retry_base_ms = 1;
                break :blk client.provider().sendStreamRetry(&msgs, null, null, null, null, null, 10, 1, rep.reporter(), "");
            },
            .openai_chat => blk: {
                var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", url);
                defer client.deinit();
                client.stream_idle_timeout_ms = 60;
                client.retry_base_ms = 1;
                break :blk client.provider().sendStreamRetry(&msgs, null, null, null, null, null, 10, 1, rep.reporter(), "");
            },
            .gemini => blk: {
                var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", url);
                defer client.deinit();
                client.stream_idle_timeout_ms = 60;
                client.retry_base_ms = 1;
                break :blk client.provider().sendStreamRetry(&msgs, null, null, null, null, null, 10, 1, rep.reporter(), "");
            },
            .bedrock => blk: {
                var client = cc.api_bedrock.BedrockClient.init(a, io, "k", "anthropic.claude-3", url);
                defer client.deinit();
                client.stream_idle_timeout_ms = 60;
                client.retry_base_ms = 1;
                break :blk client.provider().sendStreamRetry(&msgs, null, null, null, null, null, 10, 1, rep.reporter(), "");
            },
        };
        try std.testing.expectError(error.HeadTimeout, send_res);
        try std.testing.expectEqual(@as(u32, 3), proxy.accepted());
        try std.testing.expectEqual(@as(usize, 2), rep.len);
        try std.testing.expectEqual(@as(u32, 3), rep.maxes[0]);
        try std.testing.expectEqual(@as(u32, 3), rep.maxes[1]);
        var err_buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = cc.api_last_error.take(&err_buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.indexOf(u8, summary, "Response head timeout") != null);
    }
}

test "L2 S1 connect budget starts on first connect failure, uses awake clock across sleep, and resets clock and count on connect" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    @import("platform").name_lookup.replaceSystemLookupForTest(ScriptedDnsLookup.resolve);
    defer {
        @import("platform").name_lookup.replaceSystemLookupForTest(null);
        waitLookupDrain(io) catch {};
    }

    {
        const bodies = [_][]const u8{ quietBody(.anthropic), quietBody(.anthropic) };
        var srv = try harness.MockServer.startCassetteSilent(&bodies, 0, 0);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://p6-budget.localhost:{d}/v1/messages", .{srv.port});
        ScriptedDnsLookup.reset(bitRange(1, 6));

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.stream_idle_timeout_ms = 700;
        client.connect_retry_budget_ms = 550;
        client.connect_budget_clock_ms = FakeAwakeClock.now;
        client.retry_base_ms = 1;
        FakeAwakeClock.reset(10_000, 100, 0, 0);

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 8), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(u32, 6), FakeAwakeClock.calls.load(.acquire));
    }

    {
        var srv = try harness.MockServer.start(quietBody(.anthropic), 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 200;
        client.connect_budget_clock_ms = FakeAwakeClock.now;
        client.retry_base_ms = 1;
        FakeAwakeClock.reset(10_000, 5, 12, 260);
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 15, .failure = error.ConnectionRefused };
        client.request_setup_failure_injector = &injector;

        const wall_start = cc.util_time.nowMs();
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        const wall_elapsed = cc.util_time.nowMs() - wall_start;
        try std.testing.expect(wall_elapsed >= 250);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 0), injector.remaining);
        try std.testing.expectEqual(@as(usize, 15), notices.len);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    }

    {
        var srv = try harness.MockServer.start(quietBody(.anthropic), 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 100;
        client.connect_budget_clock_ms = FakeAwakeClock.now;
        client.retry_base_ms = 1;
        FakeAwakeClock.reset(20_000, 35, 0, 0);
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 20, .failure = error.ConnectionRefused };
        client.request_setup_failure_injector = &injector;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 4), 20 - injector.remaining);
        try std.testing.expectEqual(@as(usize, 3), notices.len);
    }

    {
        const bodies = [_][]const u8{
            "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}",
            quietBody(.anthropic),
        };
        const statuses = [_][]const u8{
            "HTTP/1.1 503 Service Unavailable",
            "HTTP/1.1 200 OK",
        };
        var srv = try harness.MockServer.startHttpCassette(&bodies, &statuses);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://s1-reset.localhost:{d}/v1/messages", .{srv.port});
        ScriptedDnsLookup.reset(bitRange(0, 8) | bitRange(9, 8));

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 1_000;
        client.connect_budget_clock_ms = FakeAwakeClock.now;
        client.retry_base_ms = 1;
        FakeAwakeClock.reset(30_000, 100, 0, 0);

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 18), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(u32, 16), FakeAwakeClock.calls.load(.acquire));
        try std.testing.expectEqual(@as(usize, 17), notices.len);
        try std.testing.expectEqual(@as(u32, 10), notices.attempts[9]);
        try std.testing.expectEqual(@as(u32, 73), notices.maxes[9]);
    }
}

test "L2 M1 in-stream overload excludes pre-send connect failures and keeps 10-minute budget after overload" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    @import("platform").name_lookup.replaceSystemLookupForTest(ScriptedDnsLookup.resolve);
    defer {
        @import("platform").name_lookup.replaceSystemLookupForTest(null);
        waitLookupDrain(io) catch {};
    }

    {
        const bodies = [_][]const u8{ ANTHROPIC_STREAM_OVERLOADED, quietBody(.anthropic) };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://p3-overload.localhost:{d}/v1/messages", .{srv.port});
        ScriptedDnsLookup.reset(bitRange(0, 12));

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
        const root = root_buf[0..root_len];
        const sid = cc.session_id.SessionId.fromSlice("5123456789abcdef01234570").?;
        var journal = try cc.tool_observation_journal.Journal.init(root, sid);
        defer journal.deinit();

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{
            .execution_boundary = journal.executionBoundary(),
            .root = root,
        });
        try journal.finishRun(@tagName(res.stop_reason));
        try waitLookupDrain(io);
        const summary = try cc.tool_observation_journal.validate(root, sid);
        try std.testing.expect(summary.complete);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 14), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(usize, 13), notices.len);
        for (0..notices.len) |i| {
            try std.testing.expectEqual(@as(u32, @intCast(i + 1)), notices.attempts[i]);
        }
        try std.testing.expectEqual(@as(u32, 22), notices.maxes[12]);
    }

    {
        const bodies = [_][]const u8{ ANTHROPIC_STREAM_OVERLOADED, quietBody(.anthropic) };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://p4-overload.localhost:{d}/v1/messages", .{srv.port});
        ScriptedDnsLookup.reset(bitRange(1, 11));

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
        const root = root_buf[0..root_len];
        const sid = cc.session_id.SessionId.fromSlice("5123456789abcdef01234571").?;
        var journal = try cc.tool_observation_journal.Journal.init(root, sid);
        defer journal.deinit();

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{
            .execution_boundary = journal.executionBoundary(),
            .root = root,
        });
        try journal.finishRun(@tagName(res.stop_reason));
        try waitLookupDrain(io);
        const summary = try cc.tool_observation_journal.validate(root, sid);
        try std.testing.expect(summary.complete);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 13), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(usize, 12), notices.len);
        for (0..notices.len) |i| {
            try std.testing.expectEqual(@as(u32, @intCast(i + 1)), notices.attempts[i]);
        }
        try std.testing.expectEqual(@as(u32, 10), notices.maxes[0]);
        try std.testing.expectEqual(@as(u32, 65), notices.maxes[1]);
    }

    {
        const bodies = [_][]const u8{
            ANTHROPIC_STREAM_OVERLOADED,
            ANTHROPIC_STREAM_OVERLOADED,
            quietBody(.anthropic),
        };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://p4-monotonic.localhost:{d}/v1/messages", .{srv.port});
        ScriptedDnsLookup.reset(bitRange(0, 2) | bitRange(3, 1));

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
        const root = root_buf[0..root_len];
        const sid = cc.session_id.SessionId.fromSlice("5123456789abcdef01234572").?;
        var journal = try cc.tool_observation_journal.Journal.init(root, sid);
        defer journal.deinit();

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{
            .execution_boundary = journal.executionBoundary(),
            .root = root,
        });
        try journal.finishRun(@tagName(res.stop_reason));
        try waitLookupDrain(io);
        const summary = try cc.tool_observation_journal.validate(root, sid);
        try std.testing.expect(summary.complete);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 6), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(usize, 5), notices.len);
        const expected_attempts = [_]u32{ 1, 2, 3, 4, 5 };
        const expected_maxes = [_]u32{ 64, 64, 12, 67, 13 };
        for (expected_attempts, expected_maxes, 0..) |want_attempt, want_max, i| {
            try std.testing.expectEqual(want_attempt, notices.attempts[i]);
            try std.testing.expectEqual(want_max, notices.maxes[i]);
        }
    }
}

test "L2 M1 explicit CLAUDE_CODE_MAX_RETRIES and evaluation_gated never exceed total attempt cap across pre-send failures and in-stream overload" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    @import("platform").name_lookup.replaceSystemLookupForTest(ScriptedDnsLookup.resolve);
    defer {
        @import("platform").name_lookup.replaceSystemLookupForTest(null);
        waitLookupDrain(io) catch {};
    }

    const bodies = [_][]const u8{
        ANTHROPIC_STREAM_OVERLOADED,
        ANTHROPIC_STREAM_OVERLOADED,
        ANTHROPIC_STREAM_OVERLOADED,
        ANTHROPIC_STREAM_OVERLOADED,
        ANTHROPIC_STREAM_OVERLOADED,
        ANTHROPIC_STREAM_OVERLOADED,
    };

    {
        var env_guard = try MaxRetriesEnv.set("2");
        defer env_guard.restore();
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://cap-env2.localhost:{d}/v1/messages", .{srv.port});
        ScriptedDnsLookup.reset(bitRange(0, 1) | bitRange(2, 1));

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 2), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    }

    for ([_]u64{ bitRange(0, 2) | bitRange(3, 1), bitRange(0, 1) | bitRange(2, 1) }) |mask| {
        var env_guard = try MaxRetriesEnv.set("3");
        defer env_guard.restore();
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://cap-env3.localhost:{d}/v1/messages", .{srv.port});
        ScriptedDnsLookup.reset(mask);

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 3), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    }

    for ([_]u64{ bitRange(0, 2) | bitRange(3, 1), bitRange(0, 1) | bitRange(2, 1) }) |mask| {
        var env_guard = try MaxRetriesEnv.clear();
        defer env_guard.restore();
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://cap-eval.localhost:{d}/v1/messages", .{srv.port});
        ScriptedDnsLookup.reset(mask);

        var gate = CountingGate{};
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{
            .request_gate = gate.gate(),
        });
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 3), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    }
}

test "L2 S5 literal max_retries without connect_budget_enabled caps at 10 and explicit env keeps TLS at min(N, 3)" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    {
        var env_guard = try MaxRetriesEnv.clear();
        defer env_guard.restore();
        var srv = try harness.MockServer.start(quietBody(.anthropic), 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 60_000;
        client.retry_base_ms = 1;
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 20, .failure = error.ConnectionRefused };
        client.request_setup_failure_injector = &injector;

        const msgs = [_]cc.types_mod.ApiMessage{.{
            .role = .user,
            .content = &.{.{ .text = "hi" }},
        }};
        try std.testing.expectError(
            error.ConnectionRefused,
            client.provider().sendStreamRetry(&msgs, null, null, null, null, null, 10, 1, null, ""),
        );
        try std.testing.expectEqual(@as(u32, 10), 20 - injector.remaining);
    }

    inline for (.{ .{ "5", @as(u32, 3) }, .{ "2", @as(u32, 2) } }) |case| {
        var env_guard = try MaxRetriesEnv.set(case[0]);
        defer env_guard.restore();
        var srv = try harness.MockServer.start(quietBody(.anthropic), 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.retry_base_ms = 1;
        var injector = cc.client_mod.RequestSetupFailureInjector{ .remaining = 10, .failure = error.TlsInitializationFailed };
        client.request_setup_failure_injector = &injector;
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(case[1], 10 - injector.remaining);
    }
}

const ANTHROPIC_SIGNED_TURN =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIG-1\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const ANTHROPIC_REPLAY_400 =
    "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"reasoning replay verification failed\"}}";

const ANTHROPIC_ACCEPTED_THEN_OVERLOADED = ANTHROPIC_START ++ ANTHROPIC_TEXT_A ++ ANTHROPIC_STREAM_OVERLOADED;

fn runConvTurn(
    a: std.mem.Allocator,
    conv: *cc.conversation.Conversation,
    provider: cc.api_provider.Provider,
    notices: *RetryNoticeLog,
    user_message: []const u8,
    execution_boundary: ?cc.execution_effect.Boundary,
) !cc.agent_loop.RunResult {
    try conv.appendText(.user, user_message);
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};
    const be = notices.backend();
    return cc.agent_loop.run(conv, provider, defs, &perm, .{
        .max_turns = 1,
        .auto_compact_threshold = std.math.maxInt(usize),
        .execution_boundary = execution_boundary,
    }, &be, a);
}

test "L2 M1 suspected replay retry after pre-send connect failures keeps overload budget and explicit cap" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    @import("platform").name_lookup.replaceSystemLookupForTest(ScriptedDnsLookup.resolve);
    defer {
        @import("platform").name_lookup.replaceSystemLookupForTest(null);
        waitLookupDrain(io) catch {};
    }

    const bodies = [_][]const u8{
        ANTHROPIC_SIGNED_TURN,
        ANTHROPIC_STREAM_OVERLOADED,
        ANTHROPIC_REPLAY_400,
        ANTHROPIC_ACCEPTED_THEN_OVERLOADED,
        quietBody(.anthropic),
    };
    const statuses = [_][]const u8{
        "HTTP/1.1 200 OK",
        "HTTP/1.1 200 OK",
        "HTTP/1.1 400 Bad Request",
        "HTTP/1.1 200 OK",
        "HTTP/1.1 200 OK",
    };

    {
        var env_guard = try MaxRetriesEnv.clear();
        defer env_guard.restore();
        var srv = try harness.MockServer.startHttpCassette(&bodies, &statuses);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://m1-replay-default.localhost:{d}/v1/messages", .{srv.port});

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.connect_retry_budget_ms = 10_000;
        client.retry_base_ms = 1;

        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        ScriptedDnsLookup.reset(0);
        var turn1_notices = RetryNoticeLog{};
        const turn1 = try runConvTurn(a, &conv, client.provider(), &turn1_notices, "hi", null);
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, turn1.stop_reason);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
        const root = root_buf[0..root_len];
        const sid = cc.session_id.SessionId.fromSlice("5123456789abcdef01234573").?;
        var journal = try cc.tool_observation_journal.Journal.init(root, sid);
        defer journal.deinit();

        ScriptedDnsLookup.reset(bitRange(0, 12));
        var notices = RetryNoticeLog{};
        const res = try runConvTurn(a, &conv, client.provider(), &notices, "again", journal.executionBoundary());
        try journal.finishRun(@tagName(res.stop_reason));
        try waitLookupDrain(io);
        const summary = try cc.tool_observation_journal.validate(root, sid);
        try std.testing.expect(summary.complete);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 5), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 16), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(usize, 14), notices.len);
        try std.testing.expectEqual(@as(u32, 13), notices.attempts[12]);
        try std.testing.expectEqual(@as(u32, 22), notices.maxes[12]);
        try std.testing.expectEqual(@as(u32, 14), notices.attempts[13]);
        try std.testing.expectEqual(@as(u32, 22), notices.maxes[13]);
        try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(2).?.body(), "SIG-1") != null);
        try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(3).?.body(), "SIG-1") == null);
        try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(4).?.body(), "SIG-1") == null);
    }

    {
        var env_guard = try MaxRetriesEnv.set("3");
        defer env_guard.restore();
        var srv = try harness.MockServer.startHttpCassette(&bodies, &statuses);
        defer srv.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://m1-replay-env3.localhost:{d}/v1/messages", .{srv.port});

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.retry_base_ms = 1;

        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        ScriptedDnsLookup.reset(0);
        var turn1_notices = RetryNoticeLog{};
        const turn1 = try runConvTurn(a, &conv, client.provider(), &turn1_notices, "hi", null);
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, turn1.stop_reason);

        ScriptedDnsLookup.reset(bitRange(0, 1));
        var notices = RetryNoticeLog{};
        const res = try runConvTurn(a, &conv, client.provider(), &notices, "again", null);
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 4), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 4), ScriptedDnsLookup.calls());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(@as(u32, 1), notices.attempts[0]);
        try std.testing.expectEqual(@as(u32, 3), notices.maxes[0]);
        try std.testing.expectEqual(@as(u32, 2), notices.attempts[1]);
        try std.testing.expectEqual(@as(u32, 3), notices.maxes[1]);
        try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(2).?.body(), "SIG-1") != null);
        try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(3).?.body(), "SIG-1") == null);
    }
}

test "L2 pre-send OAuth renewal abort interrupts hung token endpoint promptly for Anthropic and OpenAI clients" {
    const a = std.testing.allocator;
    const pnet = @import("platform").net;
    const psync = @import("platform").sync;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    const GatedTokenServer = struct {
        listener: pnet.Listener,
        body: []const u8,
        gate_timeout_ms: u32 = 4_000,
        stopped: bool = false,
        stop_flag: std.atomic.Value(bool) = .init(false),
        received_count: std.atomic.Value(usize) = .init(0),
        responses_sent: std.atomic.Value(usize) = .init(0),
        released_by_timeout: std.atomic.Value(bool) = .init(false),
        gate_mu: psync.Mutex = .{},
        gate_cv: psync.Condition = .{},
        gate_entered: bool = false,
        gate_released: bool = false,
        thread: ?std.Thread = null,

        fn start(self: *@This(), body: []const u8, gate_timeout_ms: u32) !void {
            self.* = .{
                .listener = try pnet.listenLoopback(0, 8),
                .body = body,
                .gate_timeout_ms = gate_timeout_ms,
            };
            errdefer pnet.closeSocket(self.listener.sock);
            self.thread = try std.Thread.spawn(.{}, serve, .{self});
        }

        fn stop(self: *@This()) void {
            if (self.stopped) return;
            self.stopped = true;
            self.stop_flag.store(true, .release);
            self.releaseGate();
            if (self.thread) |t| {
                self.thread = null;
                t.join();
            }
            pnet.closeSocket(self.listener.sock);
        }

        fn waitEnteredGate(self: *@This(), limit_ms: i64) bool {
            self.gate_mu.lock();
            defer self.gate_mu.unlock();
            const deadline_ns = cc.util_time.nowNs() + @as(i128, limit_ms) * std.time.ns_per_ms;
            while (!self.gate_entered) {
                const rem_ns = deadline_ns - cc.util_time.nowNs();
                if (rem_ns <= 0) return false;
                const wait_ns: u64 = @intCast(@min(rem_ns, @as(i128, 50 * std.time.ns_per_ms)));
                _ = self.gate_cv.timedWait(&self.gate_mu, wait_ns);
            }
            return true;
        }

        fn releaseGate(self: *@This()) void {
            self.gate_mu.lock();
            self.gate_released = true;
            self.gate_cv.broadcast();
            self.gate_mu.unlock();
        }

        fn serve(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 50)) continue;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                self.handleConn(conn);
            }
        }

        fn handleConn(self: *@This(), conn: pnet.Socket) void {
            defer pnet.closeSocket(conn);
            pnet.setRecvTimeoutMs(conn, 1_000);
            var buf: [8192]u8 = undefined;
            var len: usize = 0;
            var header_end: ?usize = null;
            var content_length: usize = 0;
            while (len < buf.len) {
                const n = pnet.recv(conn, buf[len..]);
                if (n <= 0) break;
                len += @intCast(n);
                if (header_end == null) {
                    if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |idx| {
                        header_end = idx + 4;
                        content_length = parseContentLength(buf[0..idx]);
                    }
                }
                if (header_end) |he| {
                    if (len >= he + content_length) break;
                }
            }
            _ = self.received_count.fetchAdd(1, .acq_rel);

            self.gate_mu.lock();
            self.gate_entered = true;
            self.gate_cv.broadcast();
            const deadline_ns = cc.util_time.nowNs() + @as(i128, self.gate_timeout_ms) * std.time.ns_per_ms;
            while (!self.gate_released and !self.stop_flag.load(.acquire)) {
                const rem_ns = deadline_ns - cc.util_time.nowNs();
                if (rem_ns <= 0) {
                    self.released_by_timeout.store(true, .release);
                    break;
                }
                const wait_ns: u64 = @intCast(@min(rem_ns, @as(i128, 50 * std.time.ns_per_ms)));
                _ = self.gate_cv.timedWait(&self.gate_mu, wait_ns);
            }
            self.gate_mu.unlock();
            if (self.stop_flag.load(.acquire)) return;

            var resp_buf: [1024]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &resp_buf,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ self.body.len, self.body },
            ) catch return;
            var off: usize = 0;
            while (off < resp.len) {
                const sent = pnet.send(conn, resp[off..]);
                if (sent <= 0) return;
                off += @intCast(sent);
            }
            _ = self.responses_sent.fetchAdd(1, .acq_rel);
        }

        fn parseContentLength(headers: []const u8) usize {
            var lines = std.mem.splitSequence(u8, headers, "\r\n");
            while (lines.next()) |line| {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) continue;
                return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch 0;
            }
            return 0;
        }
    };

    const RenewalFixture = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        session: *cc.provider_oauth.Session,
        token_url: []const u8,
        timeout_ms: u32 = 15_000,

        fn renewSync(ctx: *anyopaque, out: std.mem.Allocator, current: []const u8) anyerror!?[]u8 {
            return renewAbortable(ctx, out, current, null);
        }

        fn renewAbortable(ctx: *anyopaque, out: std.mem.Allocator, current: []const u8, abort: ?*const cc.abort.AbortSignal) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var exchange = cc.api_oauth_exchange.HttpExchange{
                .allocator = self.allocator,
                .io = self.io,
                .endpoint = .{ .token_url = self.token_url, .client_id = "test-client" },
                .timeout_ms = self.timeout_ms,
                .abort = abort,
            };
            const token = (try self.session.replacementAccessTokenAbortable(
                cc.util_time.nowUnix(),
                exchange.exchange(),
                current,
                cc.api_token_refresh.cancelCheck(abort),
            )) orelse return null;
            defer cc.provider_oauth.secureFree(self.allocator, token);
            return try out.dupe(u8, token);
        }
    };

    inline for ([_]Wire{ .anthropic, .openai_chat }) |wire| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        var store_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try std.fmt.bufPrint(&store_path_buf, "{s}/oauth.json", .{root});

        var session = try cc.provider_oauth.Session.init(a, cc.api_oauth_exchange.Slug.lit("oauth-test"), store_path);
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "expiring-access",
            .refresh_token = "refresh-1",
            .expires_in_seconds = 60,
        }, cc.util_time.nowUnix());

        const token_answer = "{\"access_token\":\"fresh-access\",\"refresh_token\":\"refresh-2\",\"expires_in\":3600}";
        var token_srv: GatedTokenServer = undefined;
        try token_srv.start(token_answer, 4_000);
        defer token_srv.stop();
        var api_srv = try harness.MockServer.startCassette(&.{quietBody(wire)}, 0);
        defer api_srv.stop();

        var token_url_buf: [96]u8 = undefined;
        const token_url = try std.fmt.bufPrint(&token_url_buf, "http://127.0.0.1:{d}/oauth/token", .{token_srv.listener.port});
        var api_url_buf: [96]u8 = undefined;
        const api_url = if (wire == .anthropic)
            try std.fmt.bufPrint(&api_url_buf, "http://127.0.0.1:{d}/v1/messages", .{api_srv.port})
        else
            try std.fmt.bufPrint(&api_url_buf, "http://127.0.0.1:{d}/v1/chat/completions", .{api_srv.port});

        var fixture = RenewalFixture{
            .allocator = a,
            .io = io,
            .session = &session,
            .token_url = token_url,
        };
        const hook = cc.client_mod.PreSendRenewal{
            .ctx = &fixture,
            .run = RenewalFixture.renewSync,
            .run_abortable = RenewalFixture.renewAbortable,
        };

        var abort = cc.abort.AbortSignal.init();
        const Aborter = struct {
            srv: *GatedTokenServer,
            abort: *cc.abort.AbortSignal,
            sent_ms: std.atomic.Value(i64) = .init(0),
            triggered: std.atomic.Value(bool) = .init(false),

            fn run(self: *@This()) void {
                if (!self.srv.waitEnteredGate(10_000)) return;
                self.sent_ms.store(cc.util_time.nowMs(), .release);
                self.triggered.store(true, .release);
                self.abort.abort(.user_interrupt);
            }
        };
        var aborter = Aborter{ .srv = &token_srv, .abort = &abort };
        const aborter_thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});
        var aborter_joined = false;
        defer if (!aborter_joined) {
            token_srv.stop();
            aborter_thread.join();
        };

        var notices = RetryNoticeLog{};
        const res = if (wire == .anthropic) blk: {
            var client = cc.client_mod.Client.initWithBaseUrl(a, io, "expiring-access", "claude-3-5-haiku-20241022", api_url);
            defer client.deinit();
            client.token_refresh.setRenewal(hook);
            break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{ .abort = &abort });
        } else blk: {
            var client = cc.api_openai.OpenAIClient.init(a, io, "expiring-access", "gpt-5.2", api_url);
            defer client.deinit();
            client.token_refresh.setRenewal(hook);
            break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{ .abort = &abort });
        };
        const finished_ms = cc.util_time.nowMs();
        aborter_thread.join();
        aborter_joined = true;

        const elapsed_ms = finished_ms - aborter.sent_ms.load(.acquire);
        try std.testing.expect(aborter.triggered.load(.acquire));
        try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, res.stop_reason);
        try std.testing.expect(!token_srv.released_by_timeout.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), token_srv.responses_sent.load(.acquire));
        try std.testing.expect(elapsed_ms < 15_000);
        try std.testing.expectEqual(@as(usize, 1), token_srv.received_count.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), api_srv.requestCount());

        token_srv.releaseGate();
        session.drainBackground();
        try std.testing.expectEqual(@as(usize, 1), token_srv.responses_sent.load(.acquire));
        var reloaded = try cc.provider_oauth.Session.init(a, cc.api_oauth_exchange.Slug.lit("oauth-test"), store_path);
        defer reloaded.deinit();
        try std.testing.expect(try reloaded.load());
        const stored = reloaded.tokens orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("fresh-access", stored.access_token);
        try std.testing.expectEqualStrings("refresh-2", stored.refresh_token);
    }
}

const TlsFaultMode = enum {
    eof_zero,
    rst,
    truncated_handshake,
    tls_alert,
    plaintext_http,
    short_banner,
};

const TlsFaultProxy = struct {
    const pnet = @import("platform").net;
    const RelayPair = struct {
        client: pnet.Socket,
        upstream: pnet.Socket,
        c2u: std.Thread,
        u2c: std.Thread,
    };

    listener: pnet.Listener,
    mode: TlsFaultMode,
    fail_first_n: u32,
    forward_port: u16,
    stop_flag: std.atomic.Value(bool) = .init(false),
    accepted_count: std.atomic.Value(u32) = .init(0),
    rst_sent_count: std.atomic.Value(u32) = .init(0),
    banner_read_flag: ?*std.atomic.Value(bool) = null,
    accept_thread: std.Thread = undefined,
    relays: [16]RelayPair = undefined,
    relays_len: usize = 0,

    fn start(allocator: std.mem.Allocator, mode: TlsFaultMode, fail_first_n: u32, forward_port: u16) !*TlsFaultProxy {
        const listener = try pnet.listenLoopback(0, 32);
        errdefer pnet.closeSocket(listener.sock);
        const self = try allocator.create(TlsFaultProxy);
        errdefer allocator.destroy(self);
        self.* = .{
            .listener = listener,
            .mode = mode,
            .fail_first_n = fail_first_n,
            .forward_port = forward_port,
        };
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    fn stop(self: *TlsFaultProxy, allocator: std.mem.Allocator) void {
        self.stop_flag.store(true, .release);
        pnet.shutdownSocket(self.listener.sock);
        self.accept_thread.join();
        pnet.closeSocket(self.listener.sock);
        for (self.relays[0..self.relays_len]) |*pair| {
            pnet.shutdownSocket(pair.client);
            pnet.shutdownSocket(pair.upstream);
            pair.c2u.join();
            pair.u2c.join();
            pnet.closeSocket(pair.client);
            pnet.closeSocket(pair.upstream);
        }
        allocator.destroy(self);
    }

    fn accepted(self: *const TlsFaultProxy) u32 {
        return self.accepted_count.load(.acquire);
    }

    fn sendAll(sock: pnet.Socket, bytes: []const u8) void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const w = pnet.send(sock, bytes[sent..]);
            if (w <= 0) return;
            sent += @intCast(w);
        }
    }

    fn resetSocket(sock: pnet.Socket) bool {
        var ok = false;
        if (comptime @import("builtin").os.tag != .windows) {
            const linger: std.c.linger = .{ .onoff = 1, .linger = 0 };
            ok = std.c.setsockopt(sock, std.c.SOL.SOCKET, std.c.SO.LINGER, &linger, @sizeOf(std.c.linger)) == 0;
        }
        pnet.closeSocket(sock);
        return ok;
    }

    fn acceptLoop(self: *TlsFaultProxy) void {
        while (!self.stop_flag.load(.acquire)) {
            if (!pnet.pollReadable(self.listener.sock, 10)) continue;
            if (self.stop_flag.load(.acquire)) break;
            const conn = pnet.acceptConn(self.listener.sock) orelse continue;
            const index = self.accepted_count.fetchAdd(1, .acq_rel);
            if (index < self.fail_first_n or self.forward_port == 0) {
                var hello_buf: [4096]u8 = undefined;
                if (pnet.pollReadable(conn, 2_000)) {
                    _ = pnet.recv(conn, &hello_buf);
                }
                switch (self.mode) {
                    .eof_zero => pnet.closeSocket(conn),
                    .rst => {
                        if (resetSocket(conn)) _ = self.rst_sent_count.fetchAdd(1, .acq_rel);
                    },
                    .truncated_handshake => {
                        const partial = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x20, 0x02, 0x00, 0x00, 0x1c };
                        sendAll(conn, &partial);
                        pnet.closeSocket(conn);
                    },
                    .tls_alert => {
                        const alert = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 };
                        sendAll(conn, &alert);
                        pnet.closeSocket(conn);
                    },
                    .plaintext_http => {
                        sendAll(conn, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n");
                        pnet.closeSocket(conn);
                    },
                    .short_banner => {
                        if (self.banner_read_flag) |flag| flag.store(false, .release);
                        sendAll(conn, "ERR\n");
                        if (self.banner_read_flag) |flag| {
                            var waited_ms: u32 = 0;
                            while (!flag.load(.acquire) and !self.stop_flag.load(.acquire) and waited_ms < 2_000) : (waited_ms += 1) {
                                @import("platform").sync.sleepMs(1);
                            }
                        }
                        if (resetSocket(conn)) _ = self.rst_sent_count.fetchAdd(1, .acq_rel);
                    },
                }
                continue;
            }
            const upstream = pnet.connectLoopback(self.forward_port) catch {
                pnet.closeSocket(conn);
                continue;
            };
            if (self.relays_len >= self.relays.len) {
                pnet.closeSocket(upstream);
                pnet.closeSocket(conn);
                continue;
            }
            const c2u = std.Thread.spawn(.{}, relayLoop, .{ conn, upstream }) catch {
                pnet.closeSocket(upstream);
                pnet.closeSocket(conn);
                continue;
            };
            const u2c = std.Thread.spawn(.{}, relayLoop, .{ upstream, conn }) catch {
                pnet.shutdownSocket(conn);
                pnet.shutdownSocket(upstream);
                c2u.join();
                pnet.closeSocket(upstream);
                pnet.closeSocket(conn);
                continue;
            };
            self.relays[self.relays_len] = .{
                .client = conn,
                .upstream = upstream,
                .c2u = c2u,
                .u2c = u2c,
            };
            self.relays_len += 1;
        }
    }

    fn relayLoop(src: pnet.Socket, dst: pnet.Socket) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = pnet.recv(src, &buf);
            if (n <= 0) break;
            sendAll(dst, buf[0..@intCast(n)]);
        }
        pnet.shutdownSocket(dst);
    }
};

const RstSpyIo = struct {
    base: std.Io,
    saw_read: std.atomic.Value(bool) = .init(false),
    rst_seen: std.atomic.Value(u32) = .init(0),

    fn io(self: *RstSpyIo) std.Io {
        return .{ .userdata = @ptrCast(self), .vtable = &vtable };
    }

    fn fromUserdata(userdata: ?*anyopaque) *RstSpyIo {
        return @ptrCast(@alignCast(userdata orelse unreachable));
    }

    fn paramType(comptime params: []const std.builtin.Type.Fn.Param, comptime idx: usize) type {
        return params[idx].type orelse @compileError("missing param");
    }

    fn forward(comptime field_name: []const u8) @FieldType(std.Io.VTable, field_name) {
        const Ptr = @FieldType(std.Io.VTable, field_name);
        const Fn = @typeInfo(Ptr).pointer.child;
        const info = @typeInfo(Fn).@"fn";
        const Ret = info.return_type orelse @compileError("missing return type");
        const P = info.params;
        return switch (P.len) {
            1 => &struct {
                fn call(userdata: ?*anyopaque) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata);
                }
            }.call,
            2 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1);
                }
            }.call,
            3 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2);
                }
            }.call,
            4 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2), a3: paramType(P, 3)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2, a3);
                }
            }.call,
            5 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2), a3: paramType(P, 3), a4: paramType(P, 4)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2, a3, a4);
                }
            }.call,
            6 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2), a3: paramType(P, 3), a4: paramType(P, 4), a5: paramType(P, 5)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2, a3, a4, a5);
                }
            }.call,
            7 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2), a3: paramType(P, 3), a4: paramType(P, 4), a5: paramType(P, 5), a6: paramType(P, 6)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2, a3, a4, a5, a6);
                }
            }.call,
            else => @compileError("unsupported Io.VTable arity"),
        };
    }

    fn spyNetRead(
        userdata: ?*anyopaque,
        src: std.Io.net.Socket.Handle,
        data: [][]u8,
    ) std.Io.net.Stream.Reader.Error!usize {
        const self = fromUserdata(userdata);
        const n = self.base.vtable.netRead(self.base.userdata, src, data) catch |err| {
            if (err == error.ConnectionResetByPeer) {
                _ = self.rst_seen.fetchAdd(1, .acq_rel);
            }
            return err;
        };
        if (n > 0) {
            self.saw_read.store(true, .release);
        }
        return n;
    }

    const vtable: std.Io.VTable = init_vtable: {
        var table: std.Io.VTable = undefined;
        for (@typeInfo(std.Io.VTable).@"struct".fields) |field| {
            if (std.mem.eql(u8, field.name, "netRead")) {
                @field(table, field.name) = spyNetRead;
            } else {
                @field(table, field.name) = forward(field.name);
            }
        }
        break :init_vtable table;
    };
};

const MidBodyResetServer = struct {
    const pnet = @import("platform").net;

    listener: pnet.Listener,
    cut_trigger: *std.atomic.Value(bool),
    stop_flag: std.atomic.Value(bool) = .init(false),
    request_count: std.atomic.Value(u32) = .init(0),
    resets_sent: std.atomic.Value(u32) = .init(0),
    saw_text_before_reset: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(allocator: std.mem.Allocator, cut_trigger: *std.atomic.Value(bool)) !*MidBodyResetServer {
        const listener = try pnet.listenLoopback(0, 16);
        errdefer pnet.closeSocket(listener.sock);
        const self = try allocator.create(MidBodyResetServer);
        errdefer allocator.destroy(self);
        self.* = .{
            .listener = listener,
            .cut_trigger = cut_trigger,
        };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    fn stop(self: *MidBodyResetServer, allocator: std.mem.Allocator) void {
        self.stop_flag.store(true, .release);
        pnet.shutdownSocket(self.listener.sock);
        self.thread.join();
        pnet.closeSocket(self.listener.sock);
        allocator.destroy(self);
    }

    fn writeChunk(sock: pnet.Socket, payload: []const u8) void {
        var len_buf: [32]u8 = undefined;
        const prefix = std.fmt.bufPrint(&len_buf, "{x}\r\n", .{payload.len}) catch return;
        TlsFaultProxy.sendAll(sock, prefix);
        TlsFaultProxy.sendAll(sock, payload);
        TlsFaultProxy.sendAll(sock, "\r\n");
    }

    fn drainRequest(conn: pnet.Socket) void {
        var buf: [16 * 1024]u8 = undefined;
        var total: usize = 0;
        var head_end: ?usize = null;
        while (total < buf.len) {
            if (!pnet.pollReadable(conn, 2_000)) break;
            const n = pnet.recv(conn, buf[total..]);
            if (n <= 0) break;
            total += @intCast(n);
            if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n")) |idx| {
                head_end = idx + 4;
                break;
            }
        }
        const he = head_end orelse return;
        var content_length: usize = 0;
        var lines = std.mem.splitSequence(u8, buf[0..he], "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-length")) continue;
            content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
            break;
        }
        var unread = content_length -| (total - he);
        var discard: [4096]u8 = undefined;
        while (unread > 0) {
            if (!pnet.pollReadable(conn, 2_000)) break;
            const n = pnet.recv(conn, discard[0..@min(unread, discard.len)]);
            if (n <= 0) break;
            unread -= @intCast(n);
        }
    }

    fn serveLoop(self: *MidBodyResetServer) void {
        const header =
            "HTTP/1.1 200 OK\r\n" ++
            "content-type: text/event-stream\r\n" ++
            "cache-control: no-cache\r\n" ++
            "transfer-encoding: chunked\r\n" ++
            "connection: close\r\n\r\n";
        while (!self.stop_flag.load(.acquire)) {
            if (!pnet.pollReadable(self.listener.sock, 10)) continue;
            if (self.stop_flag.load(.acquire)) break;
            const conn = pnet.acceptConn(self.listener.sock) orelse continue;
            drainRequest(conn);
            const idx = self.request_count.fetchAdd(1, .acq_rel);
            TlsFaultProxy.sendAll(conn, header);
            if (idx == 0) {
                writeChunk(conn, ANTHROPIC_START ++ ANTHROPIC_TEXT_A);
                var waited_ms: u32 = 0;
                while (!self.cut_trigger.load(.acquire) and !self.stop_flag.load(.acquire) and waited_ms < 5_000) : (waited_ms += 1) {
                    @import("platform").sync.sleepMs(1);
                }
                if (self.cut_trigger.load(.acquire)) {
                    self.saw_text_before_reset.store(true, .release);
                }
                if (TlsFaultProxy.resetSocket(conn)) {
                    _ = self.resets_sent.fetchAdd(1, .acq_rel);
                }
            } else {
                writeChunk(conn, quietBody(.anthropic));
                TlsFaultProxy.sendAll(conn, "0\r\n\r\n");
                pnet.closeSocket(conn);
            }
        }
    }
};

const MultiAddrLoopbackLookup = struct {
    var closed_port: std.atomic.Value(u16) = .init(0);

    fn install() !void {
        const pnet = @import("platform").net;
        const probe = try pnet.listenLoopback(0, 1);
        const port = probe.port;
        pnet.closeSocket(probe.sock);
        closed_port.store(port, .release);
        @import("platform").name_lookup.replaceSystemLookupForTest(resolve);
    }

    fn remove() void {
        @import("platform").name_lookup.replaceSystemLookupForTest(null);
    }

    fn resolve(
        _: std.Io.net.HostName,
        io: std.Io,
        answers: *@import("platform").name_lookup.Answers,
        options: std.Io.net.HostName.LookupOptions,
    ) std.Io.net.HostName.LookupError!void {
        defer answers.close(io);
        const dead = closed_port.load(.acquire);
        if (dead != 0) {
            answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = dead } } }) catch return;
        }
        answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = options.port } } }) catch return;
    }
};

test "L2 TLS handshake 0-byte EOF, RST, and 0x16 truncation over multi-address hostname enter 10-minute budget and recover" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    try MultiAddrLoopbackLookup.install();
    defer {
        MultiAddrLoopbackLookup.remove();
        waitLookupDrain(io) catch {};
    }

    inline for ([_]TlsFaultMode{ .eof_zero, .rst, .truncated_handshake }) |mode| {
        var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
        defer srv.stop();
        const front = try harness.TlsFront.start(srv.port, .{});
        defer front.stop();
        var proxy = try TlsFaultProxy.start(a, mode, 4, front.port);
        defer proxy.stop(a);

        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/v1/messages", .{proxy.listener.port});
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        try front.trust(&client.http_client);
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 5), proxy.accepted());
        try std.testing.expectEqual(@as(usize, 4), notices.len);
        try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
    }

    {
        var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
        defer srv.stop();
        const front = try harness.TlsFront.start(srv.port, .{});
        defer front.stop();
        var proxy = try TlsFaultProxy.start(a, .eof_zero, 4, front.port);
        defer proxy.stop(a);

        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/v1/messages", .{proxy.listener.port});
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        try front.trust(&client.http_client);
        client.stream_idle_timeout_ms = 0;
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 5), proxy.accepted());
        try std.testing.expectEqual(@as(usize, 4), notices.len);
        try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
    }

    inline for (std.enums.values(AllWires)) |wire| {
        const body: []const u8 = switch (wire) {
            .anthropic => quietBody(.anthropic),
            .openai_chat => quietBody(.openai_chat),
            .gemini => quietBody(.gemini),
            .bedrock => &BEDROCK_OK,
        };
        var srv = try harness.MockServer.start(body, 0);
        defer srv.stop();
        const front = try harness.TlsFront.start(srv.port, .{});
        defer front.stop();
        var proxy = try TlsFaultProxy.start(a, .eof_zero, 4, front.port);
        defer proxy.stop(a);

        var url_buf: [96]u8 = undefined;
        const url = switch (wire) {
            .anthropic, .openai_chat => try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/v1/messages", .{proxy.listener.port}),
            .gemini, .bedrock => try std.fmt.bufPrint(&url_buf, "https://localhost:{d}", .{proxy.listener.port}),
        };
        var notices = RetryNoticeLog{};
        const res = switch (wire) {
            .anthropic => blk: {
                const init_val = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
                var client = init_val;
                defer client.deinit();
                try front.trust(&client.http_client);
                client.connect_retry_budget_ms = 30_000;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .openai_chat => blk: {
                const init_val = cc.api_openai.OpenAIClient.init(a, io, "k", "model", url);
                var client = init_val;
                defer client.deinit();
                try front.trust(&client.http_client);
                client.connect_retry_budget_ms = 30_000;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .gemini => blk: {
                const init_val = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", url);
                var client = init_val;
                defer client.deinit();
                try front.trust(&client.http_client);
                client.connect_retry_budget_ms = 30_000;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .bedrock => blk: {
                const init_val = cc.api_bedrock.BedrockClient.init(a, io, "k", "anthropic.claude-3", url);
                var client = init_val;
                defer client.deinit();
                try front.trust(&client.http_client);
                client.connect_retry_budget_ms = 30_000;
                client.retry_base_ms = 1;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
        };
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 5), proxy.accepted());
        try std.testing.expectEqual(@as(usize, 4), notices.len);
        try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
    }
}

test "L2 untrusted certificate, hostname mismatch, and TLS Alert 0x15 stay capped at 3 attempts" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    {
        var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
        defer srv.stop();
        const front = try harness.TlsFront.start(srv.port, .{});
        defer front.stop();
        const url = try front.urlOwned(a);
        defer a.free(url);

        clearLastError();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.http_client.now = std.Io.Clock.real.now(io);
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 0), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS, notices.maxes[0]);
        var err_buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = cc.api_last_error.take(&err_buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.indexOf(u8, summary, "TlsInitializationFailed") != null);
    }

    {
        try MultiAddrLoopbackLookup.install();
        defer {
            MultiAddrLoopbackLookup.remove();
            waitLookupDrain(io) catch {};
        }
        var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
        defer srv.stop();
        const front = try harness.TlsFront.start(srv.port, .{});
        defer front.stop();
        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://wrong-host.invalid:{d}/v1/messages", .{front.port});

        clearLastError();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        try front.trust(&client.http_client);
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 0), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS, notices.maxes[0]);
        var err_buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = cc.api_last_error.take(&err_buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.indexOf(u8, summary, "TlsInitializationFailed") != null);
    }

    {
        var proxy = try TlsFaultProxy.start(a, .tls_alert, 16, 0);
        defer proxy.stop(a);
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{proxy.listener.port});

        clearLastError();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.http_client.now = std.Io.Clock.real.now(io);
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 3), proxy.accepted());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS, notices.maxes[0]);
        var err_buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = cc.api_last_error.take(&err_buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.indexOf(u8, summary, "TlsInitializationFailed") != null);
    }
}

test "L2 plaintext HTTP port and short non-TLS banner stay capped at 3 attempts" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    inline for ([_]TlsFaultMode{ .plaintext_http, .short_banner }) |mode| {
        var spy = RstSpyIo{ .base = io };
        var proxy = try TlsFaultProxy.start(a, mode, 16, 0);
        defer proxy.stop(a);
        if (mode == .short_banner) {
            proxy.banner_read_flag = &spy.saw_read;
        }
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{proxy.listener.port});

        clearLastError();
        var client = cc.client_mod.Client.initWithBaseUrl(a, if (mode == .short_banner) spy.io() else io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.http_client.now = std.Io.Clock.real.now(io);
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(u32, 3), proxy.accepted());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS, notices.maxes[0]);
        if (mode == .short_banner and comptime @import("builtin").os.tag != .windows) {
            try std.testing.expectEqual(@as(u32, 3), proxy.rst_sent_count.load(.acquire));
            try std.testing.expectEqual(@as(u32, 3), spy.rst_seen.load(.acquire));
        }
        var err_buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = cc.api_last_error.take(&err_buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.indexOf(u8, summary, "TlsInitializationFailed") != null);
    }
}

test "L2 post-handshake HTTPS body streaming and mid-stream disconnects remain unaffected" {
    const a = std.testing.allocator;
    var env_guard = try MaxRetriesEnv.clear();
    defer env_guard.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    {
        const truncated_sse = ANTHROPIC_START ++ ANTHROPIC_TEXT_A;
        const bodies = [_][]const u8{ quietBody(.anthropic), truncated_sse, quietBody(.anthropic) };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        const front = try harness.TlsFront.start(srv.port, .{});
        defer front.stop();
        const url = try front.urlOwned(a);
        defer a.free(url);

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        try front.trust(&client.http_client);

        var notices1 = RetryNoticeLog{};
        const ok_res = try runBadNetTurn(a, client.provider(), &notices1, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, ok_res.stop_reason);
        try std.testing.expectEqual(@as(usize, 0), notices1.len);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());

        var notices2 = RetryNoticeLog{};
        const cut_res = try runBadNetTurn(a, client.provider(), &notices2, null, .{
            .max_stream_turn_retries = 2,
        });
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, cut_res.stop_reason);
        try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
        try std.testing.expectEqual(@as(usize, 1), notices2.len);
        try std.testing.expectEqual(@as(u32, 4), notices2.maxes[0]);
        try std.testing.expectEqual(@as(u64, 1_000), notices2.delays[0]);
    }

    {
        var saw_text_chunk = std.atomic.Value(bool).init(false);
        var mid_srv = try MidBodyResetServer.start(a, &saw_text_chunk);
        defer mid_srv.stop(a);
        const front = try harness.TlsFront.start(mid_srv.listener.port, .{});
        defer front.stop();
        const url = try front.urlOwned(a);
        defer a.free(url);

        var spy = RstSpyIo{ .base = io };
        var client = cc.client_mod.Client.initWithBaseUrl(a, spy.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        try front.trust(&client.http_client);
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{ .on_text_chunk_flag = &saw_text_chunk };
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{
            .max_stream_turn_retries = 2,
        });
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expect(mid_srv.saw_text_before_reset.load(.acquire));
        try std.testing.expect(saw_text_chunk.load(.acquire));
        try std.testing.expectEqual(@as(u32, 2), mid_srv.request_count.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), notices.len);
        try std.testing.expectEqual(@as(u32, 4), notices.maxes[0]);
        try std.testing.expectEqual(@as(u64, 1_000), notices.delays[0]);
        if (comptime @import("builtin").os.tag != .windows) {
            try std.testing.expectEqual(@as(u32, 1), mid_srv.resets_sent.load(.acquire));
            try std.testing.expectEqual(@as(u32, 1), spy.rst_seen.load(.acquire));
        }
    }
}

test "L2 explicit CLAUDE_CODE_MAX_RETRIES caps TLS disconnect at N without entering 10-minute budget" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    inline for (.{ .{ "2", @as(u32, 2) }, .{ "4", @as(u32, 4) } }) |case| {
        var env_guard = try MaxRetriesEnv.set(case[0]);
        defer env_guard.restore();
        var proxy = try TlsFaultProxy.start(a, .eof_zero, 16, 0);
        defer proxy.stop(a);
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{proxy.listener.port});

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.http_client.now = std.Io.Clock.real.now(io);
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(case[1], proxy.accepted());
        try std.testing.expectEqual(@as(usize, case[1] - 1), notices.len);
        try std.testing.expectEqual(case[1], notices.maxes[0]);
    }

    {
        var env_guard = try MaxRetriesEnv.set("5");
        defer env_guard.restore();
        var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
        defer srv.stop();
        const front = try harness.TlsFront.start(srv.port, .{});
        defer front.stop();
        const url = try front.urlOwned(a);
        defer a.free(url);

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        client.http_client.now = std.Io.Clock.real.now(io);
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS, notices.maxes[0]);
    }
}

const ProxyEnvGuard = struct {
    const ppaths = @import("platform").paths;
    const names = [_][*:0]const u8{
        "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY",
        "all_proxy",  "ALL_PROXY",  "no_proxy",    "NO_PROXY",
    };
    saved: [names.len]?[:0]u8 = .{null} ** names.len,

    fn clearAll() !ProxyEnvGuard {
        var guard: ProxyEnvGuard = .{};
        errdefer guard.restore();
        for (names, 0..) |name, idx| {
            guard.saved[idx] = try ppaths.envUtf8(std.testing.allocator, std.mem.span(name));
            ppaths.unsetEnv(name);
        }
        return guard;
    }

    fn restore(self: *ProxyEnvGuard) void {
        for (names, 0..) |name, idx| {
            if (self.saved[idx]) |val| {
                ppaths.setEnv(name, val.ptr);
                std.testing.allocator.free(val);
                self.saved[idx] = null;
            } else {
                ppaths.unsetEnv(name);
            }
        }
    }
};

const ConnectTunnelFaultProxy = struct {
    const pnet = @import("platform").net;

    listener: pnet.Listener,
    mode: TlsFaultMode,
    stop_flag: std.atomic.Value(bool) = .init(false),
    connect_count: std.atomic.Value(u32) = .init(0),
    thread: std.Thread = undefined,

    fn start(allocator: std.mem.Allocator, mode: TlsFaultMode) !*ConnectTunnelFaultProxy {
        const listener = try pnet.listenLoopback(0, 32);
        errdefer pnet.closeSocket(listener.sock);
        const self = try allocator.create(ConnectTunnelFaultProxy);
        errdefer allocator.destroy(self);
        self.* = .{
            .listener = listener,
            .mode = mode,
        };
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    fn stop(self: *ConnectTunnelFaultProxy, allocator: std.mem.Allocator) void {
        self.stop_flag.store(true, .release);
        pnet.shutdownSocket(self.listener.sock);
        self.thread.join();
        pnet.closeSocket(self.listener.sock);
        allocator.destroy(self);
    }

    fn connects(self: *const ConnectTunnelFaultProxy) u32 {
        return self.connect_count.load(.acquire);
    }

    fn acceptLoop(self: *ConnectTunnelFaultProxy) void {
        while (!self.stop_flag.load(.acquire)) {
            if (!pnet.pollReadable(self.listener.sock, 10)) continue;
            if (self.stop_flag.load(.acquire)) break;
            const conn = pnet.acceptConn(self.listener.sock) orelse continue;
            var req_buf: [4096]u8 = undefined;
            var got: usize = 0;
            while (got < req_buf.len) {
                if (!pnet.pollReadable(conn, 2_000)) break;
                const n = pnet.recv(conn, req_buf[got..]);
                if (n <= 0) break;
                got += @intCast(n);
                if (std.mem.indexOf(u8, req_buf[0..got], "\r\n\r\n") != null) break;
            }
            if (!std.mem.startsWith(u8, req_buf[0..got], "CONNECT api.example.test:443 HTTP/1.1\r\n")) {
                pnet.closeSocket(conn);
                continue;
            }
            _ = self.connect_count.fetchAdd(1, .acq_rel);
            TlsFaultProxy.sendAll(conn, "HTTP/1.1 200 Connection Established\r\n\r\n");
            _ = cc.api_http_connection.drainTlsClientHelloForTest(conn);
            switch (self.mode) {
                .eof_zero => {
                    pnet.shutdownSocket(conn);
                    pnet.closeSocket(conn);
                },
                .rst => {
                    _ = cc.api_http_connection.setSocketLingerZeroForTest(conn);
                    pnet.closeSocket(conn);
                },
                .truncated_handshake => {
                    const partial = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x20, 0x02, 0x00, 0x00, 0x1c };
                    TlsFaultProxy.sendAll(conn, &partial);
                    pnet.shutdownSocket(conn);
                    pnet.closeSocket(conn);
                },
                else => pnet.closeSocket(conn),
            }
        }
    }
};

fn namesProxyVarCaseAware(text: []const u8, var_name: []const u8) bool {
    if (@import("builtin").os.tag == .windows) {
        return std.ascii.indexOfIgnoreCase(text, var_name) != null;
    }
    return std.mem.indexOf(u8, text, var_name) != null;
}

test "L2 HTTPS CONNECT tunnel disconnect after 200 does not enter direct TLS disconnect observation or connect budget" {
    const a = std.testing.allocator;
    var max_env = try MaxRetriesEnv.clear();
    defer max_env.restore();
    var proxy_env = try ProxyEnvGuard.clearAll();
    defer proxy_env.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    inline for ([_]TlsFaultMode{ .eof_zero, .rst, .truncated_handshake }) |mode| {
        var tunnel_proxy = try ConnectTunnelFaultProxy.start(a, mode);
        defer tunnel_proxy.stop(a);

        var proxy_url_buf: [64:0]u8 = undefined;
        const proxy_url = try std.fmt.bufPrintZ(&proxy_url_buf, "http://127.0.0.1:{d}", .{tunnel_proxy.listener.port});
        @import("platform").paths.setEnv("HTTPS_PROXY", proxy_url.ptr);

        clearLastError();
        cc.api_http_connection.clearLastTlsAttemptObsForTest();

        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", "https://api.example.test/v1/messages");
        defer client.deinit();
        client.http_client.now = std.Io.Clock.real.now(io);
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS, tunnel_proxy.connects());
        try std.testing.expectEqual(@as(usize, 2), notices.len);
        try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS, notices.maxes[0]);
        var err_buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = cc.api_last_error.take(&err_buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.indexOf(u8, summary, "TlsInitializationFailed") != null);
        try std.testing.expect(std.mem.indexOf(u8, summary, "Proxy unreachable") == null);
        try std.testing.expect(!cc.api_http_connection.lastTlsAttemptObsForTest().active);

        if (mode == .eof_zero) {
            cc.api_http_connection.clearLastTlsAttemptObsForTest();
            try std.testing.expectError(error.RequestFailed, client.fetchModelsListWithin(2_000));
            try std.testing.expectEqual(cc.client_mod.TLS_SETUP_MAX_ATTEMPTS + 1, tunnel_proxy.connects());
            try std.testing.expect(!cc.api_http_connection.lastTlsAttemptObsForTest().active);
        }
    }
}

test "L2 unreachable HTTPS_PROXY preserves proxy error classification without entering direct TLS disconnect observation" {
    const a = std.testing.allocator;
    var max_env = try MaxRetriesEnv.clear();
    defer max_env.restore();
    var proxy_env = try ProxyEnvGuard.clearAll();
    defer proxy_env.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    const pnet = @import("platform").net;
    const probe = try pnet.listenLoopback(0, 1);
    const dead_port = probe.port;
    pnet.closeSocket(probe.sock);

    var proxy_url_buf: [64:0]u8 = undefined;
    const proxy_url = try std.fmt.bufPrintZ(&proxy_url_buf, "http://127.0.0.1:{d}", .{dead_port});
    @import("platform").paths.setEnv("HTTPS_PROXY", proxy_url.ptr);

    inline for (std.enums.values(AllWires)) |wire| {
        clearLastError();
        cc.api_http_connection.clearLastTlsAttemptObsForTest();

        var notices = RetryNoticeLog{};
        const res = switch (wire) {
            .anthropic => blk: {
                var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", "https://api.example.test/v1/messages");
                defer client.deinit();
                client.connect_retry_budget_ms = 25;
                client.retry_base_ms = 10;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .openai_chat => blk: {
                var client = cc.api_openai.OpenAIClient.init(a, io, "k", "model", "https://api.example.test/v1/chat/completions");
                defer client.deinit();
                client.connect_retry_budget_ms = 25;
                client.retry_base_ms = 10;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .gemini => blk: {
                var client = cc.api_gemini.GeminiClient.init(a, io, "k", "gemini-2.5-flash", "https://api.example.test/v1beta");
                defer client.deinit();
                client.connect_retry_budget_ms = 25;
                client.retry_base_ms = 10;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
            .bedrock => blk: {
                var client = cc.api_bedrock.BedrockClient.init(a, io, "k", "anthropic.claude-3", "https://api.example.test");
                defer client.deinit();
                client.connect_retry_budget_ms = 25;
                client.retry_base_ms = 10;
                break :blk try runBadNetTurn(a, client.provider(), &notices, null, .{});
            },
        };
        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        var err_buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = cc.api_last_error.take(&err_buf) orelse return error.TestExpectedLastError;
        try std.testing.expect(std.mem.indexOf(u8, summary, "Proxy unreachable") != null);
        try std.testing.expect(namesProxyVarCaseAware(summary, "HTTPS_PROXY"));
        try std.testing.expect(std.mem.indexOf(u8, summary, "TlsInitializationFailed") == null);
        try std.testing.expect(!cc.api_http_connection.lastTlsAttemptObsForTest().active);
    }
}

test "L2 NO_PROXY direct HTTPS bypass observes TLS handshake disconnects and enters connect retry budget" {
    const a = std.testing.allocator;
    var max_env = try MaxRetriesEnv.clear();
    defer max_env.restore();
    var proxy_env = try ProxyEnvGuard.clearAll();
    defer proxy_env.restore();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    const pnet = @import("platform").net;
    const probe = try pnet.listenLoopback(0, 1);
    const dead_port = probe.port;
    pnet.closeSocket(probe.sock);

    var proxy_url_buf: [64:0]u8 = undefined;
    const proxy_url = try std.fmt.bufPrintZ(&proxy_url_buf, "http://127.0.0.1:{d}", .{dead_port});
    @import("platform").paths.setEnv("HTTPS_PROXY", proxy_url.ptr);
    @import("platform").paths.setEnv("NO_PROXY", "api.example.test");

    try MultiAddrLoopbackLookup.install();
    defer {
        MultiAddrLoopbackLookup.remove();
        waitLookupDrain(io) catch {};
    }

    inline for ([_]TlsFaultMode{ .eof_zero, .rst, .truncated_handshake }) |mode| {
        var srv = try harness.MockServer.startCassette(&.{quietBody(.anthropic)}, 0);
        defer srv.stop();
        const front = try harness.TlsFront.start(srv.port, .{});
        defer front.stop();
        var fault_proxy = try TlsFaultProxy.start(a, mode, 4, front.port);
        defer fault_proxy.stop(a);

        var url_buf: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://api.example.test:{d}/v1/messages", .{fault_proxy.listener.port});
        var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();
        try front.trust(&client.http_client);
        client.connect_retry_budget_ms = 30_000;
        client.retry_base_ms = 1;

        cc.api_http_connection.clearLastTlsAttemptObsForTest();
        var notices = RetryNoticeLog{};
        const res = try runBadNetTurn(a, client.provider(), &notices, null, .{});
        try waitLookupDrain(io);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 5), fault_proxy.accepted());
        try std.testing.expectEqual(@as(usize, 4), notices.len);
        try std.testing.expectEqual(cc.client_mod.CONNECT_RETRY_MAX_ATTEMPTS, notices.maxes[0]);
        try std.testing.expect(cc.api_http_connection.lastTlsAttemptObsForTest().active);
    }
}
