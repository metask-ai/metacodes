//! 流存活性 L2:对端"连接活着、字节不来"时,请求必须在有界时间内结束,不能永远等。
//!
//! 2026-09-10 的真实故障:TaskBatch 派出的一个子 agent 的第一个请求在网关侧沉默,ESTABLISHED
//! 连接 40 分钟没有一个字节;子 agent 线程卡在 readv,看门狗/Ctrl+C 的 abort 标志只在事件之间
//! 被检查,主线程 join 整批,TUI 冻死。修法分三层,本文件逐层用真 HTTP 链路证明:
//!   ① 收头阶段沉默 → 注册表空闲监视 shutdown 连接 → TransientNetwork → sendStreamRetry 重试成功;
//!   ② 正文阶段沉默 → StreamStalled → 本轮以 api_error 结束(不挂死),TUI 文案点名 stall;
//!   ③ TaskBatch 并发:一个 item 沉默,整批仍在空闲上限的量级内返回;
//!   ④ 父 abort → watchdog 同时 provider.cancel:空闲上限远大于等待时间也能立即叫醒子 agent。
//! MockServer 的沉默模式(startCassetteSilent)是"不关连接"的故障——与 flaky/midstream_cut
//! (服务端关连接)互补:那两种此前已有覆盖,这一种此前不可测,所以缺口活到了生产。
//!
//! 2026-09-11 的第二次真实故障(PR #117 之后):一个 126s 的合法工具调用被判 stall。两个病根:
//!   (a) 空闲时钟按**语义事件**重置,而 tool_use 参数的 input_json_delta 串 / ping / unknown 事件
//!       全被迭代器 `continue` 掉——字节每秒都在到,时钟却一直不动;
//!   (b) 平的 120s 上限同样用于正文阶段,而 napi 网关把整个工具调用攒成一条 delta,生成期间零字节,
//!       20-40KB 的调用 = 120-200s 真实沉默,确定性被杀。
//! 本文件继续用真 HTTP 链路证明修法:
//!   ⑤ input_json_delta 帧滴流(帧间隔 < 上限,总时长 ≫ 上限)→ 按字节续命,完整 tool_use 收齐;
//!   ⑥ 只有 ping 的保活**不算进展**:超过正文上限即 stall,文案点名"gateway keepalives kept arriving";
//!   ⑥b ping 之间夹着真实进展(上限内)→ 正常 end_turn;
//!   ⑦ 收头阶段用严上限,正文阶段用另一个(更大的)上限:两者独立生效;
//!   ⑧ 非流式(auto-compact 那条路)正文 stall 同样点名而不是塌缩成 RequestFailed。
//!   ⑨ napi 网关先发短文本,零字节沉默超过收头上限但未达正文上限,再突发完整 tool_use → 正常收齐。
//!
//! 2026-09-23 的第三次真实故障:第二次修法把"任何字节"都当活着,网关每 15 秒一条 ping 就把
//! 空闲时钟一直复位——上游 55 分钟零产出,监视线程永远不开火,用户只能自己 Ctrl+C。ping 证明的
//! 是网关连接活着,不是模型在产出。修法:传输层字节只更新"最近字节"时间戳(供 stall 报告点名
//! 是 keepalive 撑着还是连接死了),正文空闲时钟只由**非保活行**续(`api/stream.zig isKeepaliveLine`)。
//! ⑤⑨ 仍成立(input_json_delta 帧是非保活行);⑥ 反转;⑥b 补正例。
//!
//! 2026-10-24 起,还没有任何可见输出(文本 / thinking / 工具调用)就 stall 或没收尾就结束的流,
//! TUI 默认也同轮重发一次;#461 起已流出可见内容的也一样(`agent_loop.STREAM_RETRIES_PER_REQUEST`,
//! 每个请求一次):② 两次尝试都在可见文本之后 stall,证明只重发一次、第二次 stall 以 api_error 收口;
//! ②z 证明零输出的 stall 重发后正常收尾;②i 同理覆盖 StreamIncomplete;②e 证明
//! 服务端错误帧(零输出)不重发;⑥ 两次零输出 stall,只重发一次。死连接按保活节奏判见
//! stream_dead_connection_test.zig。

const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

const OK_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"alive\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

/// 正文前两个事件的字节数:沉默模式发完这些再停,模拟"流开始了、中途对端不再发"。
const MID_STREAM_PREFIX: usize = blk: {
    const first = std.mem.indexOf(u8, OK_SSE, "\n\n").? + 2;
    const second = std.mem.indexOfPos(u8, OK_SSE, first, "\n\n").? + 2;
    break :blk second;
};

/// 正文前三个事件的字节数(含 text_delta "alive"):沉默模式发完这些再停——用户取消时已有半截文本。
const MID_STREAM_PREFIX_WITH_TEXT: usize = blk: {
    const third = std.mem.indexOfPos(u8, OK_SSE, MID_STREAM_PREFIX, "\n\n").? + 2;
    break :blk third;
};

/// 完整的 tool_use 参数,拆成 TOOL_CONTENT_FRAMES + 2 条 input_json_delta 滴流:开头一条,content
/// 每 10 个字符一条,收尾一条。老代码只在语义事件处 touch,而这些帧全是 `continue`——
/// content_block_start 到 content_block_stop 之间时钟一动不动。
const TOOL_CONTENT_FRAMES = 28;
const TOOL_CONTENT_PIECE = "0123456789";
const TOOL_INPUT_JSON = "{\"file_path\":\"/tmp/liveness.txt\",\"content\":\"" ++ TOOL_CONTENT_PIECE ** TOOL_CONTENT_FRAMES ++ "\"}";
const TOOL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Write\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"/tmp/liveness.txt\\\",\\\"content\\\":\\\"\"}}\n\n" ++
    ("data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"" ++ TOOL_CONTENT_PIECE ++ "\"}}\n\n") ** TOOL_CONTENT_FRAMES ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":9}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
/// TOOL_SSE 的 SSE 事件数(MockServer 每个事件之间 sleep chunk_delay)。
const TOOL_SSE_EVENTS: u64 = TOOL_CONTENT_FRAMES + 7;

/// ping 之间夹着真实进展:每两条 text_delta 之间一个 ping,任意相邻两条**进展**行的间隔 = 2 × TRICKLE_MS
/// < IDLE_MS。ping 不续命也不该被杀——续命的是 text_delta。
const PING_PROGRESS_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"a\"}}\n\n" ++
    PING_EVENT ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"l\"}}\n\n" ++
    PING_EVENT ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ive\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
const PING_PROGRESS_SSE_EVENTS: u64 = 10;

/// 只靠 ping 保活的响应:文本块开了之后是 PING_ONLY_PINGS 个 ping(28 × TRICKLE_MS = 4.2s >
/// PING_ONLY_BODY_MS),再来正文。这是 2026-09-23 的形状:网关 keepalive 一直到,模型什么都没产出。
/// 正文上限 3s:"keepalive 仍在到达"的判定是 transport 空闲 × 2 < progress 空闲,transport 空闲是
/// 一个 ping 周期(150ms)加上判定前的一次晚醒。上限 1.5s 时晚醒到 600ms 判定就翻成"无任何字节"
/// (整进程 SIGSTOP 500-900ms 实测 10 次 1 次),3s 容得下约 1.3s;ping 比上限多出的 1.2s
/// 让判定同样稳稳赶在正文之前。
const PING_ONLY_BODY_MS: u64 = 3_000;
const PING_ONLY_PINGS = 28;
const PING_EVENT = "event: ping\ndata: {\"type\": \"ping\"}\n\n";
const PING_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    PING_EVENT ** PING_ONLY_PINGS ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"alive\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
const PING_SSE_EVENTS: u64 = PING_ONLY_PINGS + 6;

/// 测试用空闲上限:秒级可复现,又远大于 MockServer 正常回包的耗时。
const IDLE_MS: u64 = 400;
/// 滴流帧间隔:小于空闲上限(每一帧都该续命),但整条响应的总时长远超上限——
/// 只有按字节续命才能活过去,按语义事件续命必死。
const TRICKLE_MS: u32 = 150;
/// ⑤ 的正文上限,帧间隔的 10 倍。⑤ 证明的是每一帧都续命:帧间隔离上限越远,负载高的 runner 上
/// mock 线程晚醒越不会被误判成 stall。用 IDLE_MS 时只留 250 ms,macos-26 上被一次晚醒撑破过
/// (run 40832171832);帧数随之加长,content_block_start 到 content_block_stop 仍是上限的 3 倍。
const TRICKLE_BODY_MS: u64 = 1_500;
/// 单个用例的墙钟上限:空闲上限 + 监视 tick + 一次重试退避(≤625ms)+ 余量。真挂死会远超。
const BOUND_MS: i64 = 8_000;

/// last_error 是进程级单例:同一测试二进制里其它用例可能留下现场,用例开头先清场。
fn clearLastError() void {
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    _ = cc.api_last_error.take(&buf);
}

/// 读 TUI 会打印的那行错误现场(repl/loop.zig .api_error 分支消费的就是 last_error.take)。
fn takeLastError(buf: *[cc.api_last_error.SUMMARY_BUF_LEN]u8) ?[]const u8 {
    return cc.api_last_error.take(buf);
}

fn mkClient(a: std.mem.Allocator, io: std.Io, url: []const u8, head_ms: u64, body_ms: ?u64) cc.client_mod.Client {
    var client = cc.client_mod.Client.initWithBaseUrl(a, io, "k", "claude-3-5-haiku-20241022", url);
    client.stream_idle_timeout_ms = head_ms;
    // 正文阶段默认按 max_tokens 放大到分钟级;测试显式给平上限,让正文 stall 秒级可复现
    // (或故意给大值,证明两个阶段的上限互不干扰)。
    client.stream_body_idle_timeout_ms = body_ms;
    return client;
}

fn runOneTurn(a: std.mem.Allocator, client: *cc.client_mod.Client, abort: ?*const cc.util_abort.AbortSignal) !cc.agent_loop.RunResult {
    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};
    var render = cc.writer_backend.WriterBackend.initNull();
    const be = render.backend();
    return cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
        .max_turns = 1,
        .abort = abort,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
}

fn livenessHeadStall(transport: harness.Transport) !void {
    const a = std.testing.allocator;
    // 响应 0 一个字节都不发(连响应头都没有),响应 1 正常。
    var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{ OK_SSE, OK_SSE }, 0, 0);
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(transport, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    // 正文阶段上限故意远大于用例时长:收头阶段的严上限必须独立于它生效。
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, 60_000);
    defer client.deinit();
    try endpoint.trust(&client.http_client);
    clearLastError();

    const t0 = cc.util_time.nowMs();
    const result = try runOneTurn(a, &client, null);
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(elapsed >= @as(i64, @intCast(IDLE_MS)));
    try std.testing.expect(elapsed < BOUND_MS);
    // 重试成功(HTTP 200)清掉收头 stall 的现场:陈旧错误不许活过一次成功。
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    try std.testing.expect(takeLastError(&buf) == null);
}

test "L2 liveness ①: 收头阶段对端沉默 → 空闲监视 shutdown 连接 → 重试第二次成功,耗时有界" {
    try livenessHeadStall(.plain);
}

test "L2 liveness ① over TLS: 收头阶段对端沉默 → 空闲监视 shutdown 连接 → 重试第二次成功,耗时有界" {
    try livenessHeadStall(.tls);
}

fn livenessBodyStall(transport: harness.Transport) !void {
    const a = std.testing.allocator;
    // 每条响应都在流出 "alive" 后沉默:请求自带的那次重发(#461)照样 stall,之后不再重发。
    var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{OK_SSE}, 0, MID_STREAM_PREFIX_WITH_TEXT);
    srv.silent_from = true;
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(transport, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, IDLE_MS);
    defer client.deinit();
    try endpoint.trust(&client.http_client);
    clearLastError();

    const t0 = cc.util_time.nowMs();
    const result = try runOneTurn(a, &client, null);
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(elapsed >= @as(i64, @intCast(2 * IDLE_MS)));
    try std.testing.expect(elapsed < BOUND_MS);
    // TUI 打印的就是这行:必须点名"Response body timeout"+ 空闲毫秒 + 生效的上限,而不是
    // "重试耗尽 / 后端错误 / 上下文超限"的猜谜文案。
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const detail = takeLastError(&buf) orelse return error.TestExpectedLastError;
    const prefix = "Response body timeout: ";
    try std.testing.expect(std.mem.startsWith(u8, detail, prefix));
    try std.testing.expect(std.mem.indexOf(u8, detail, " ms (limit 400 ms)") != null);
    const lead = prefix ++ "no byte for ";
    try std.testing.expect(std.mem.startsWith(u8, detail, lead));
    const idle_end = std.mem.indexOfPos(u8, detail, lead.len, " ms").?;
    const idle_ms = try std.fmt.parseInt(u64, detail[lead.len..idle_end], 10);
    try std.testing.expect(idle_ms >= IDLE_MS);
    try std.testing.expect(takeLastError(&buf) == null); // 读后清空
}

test "L2 liveness ②: 正文阶段已流出可见文本后对端沉默 → StreamStalled,同轮重发一次仍沉默 → api_error,不挂死也不空转重试,TUI 文案点名 stall" {
    try livenessBodyStall(.plain);
}

test "L2 liveness ② over TLS: 正文阶段已流出可见文本后对端沉默 → StreamStalled,同轮重发一次仍沉默 → api_error,不挂死也不空转重试,TUI 文案点名 stall" {
    try livenessBodyStall(.tls);
}

fn livenessBodyStallBeforeText(transport: harness.Transport) !void {
    const a = std.testing.allocator;
    // 响应 0 只发 message_start + content_block_start 就沉默(2026-10-24 实录的形状),
    // 响应 1(cassette 用尽后重复最后一条)正常回答。
    var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{OK_SSE}, 0, MID_STREAM_PREFIX);
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(transport, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, IDLE_MS);
    defer client.deinit();
    try endpoint.trust(&client.http_client);
    clearLastError();

    const t0 = cc.util_time.nowMs();
    // runOneTurn 用 TUI 默认(max_stream_turn_retries = 0)。
    const result = try runOneTurn(a, &client, null);
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(elapsed >= @as(i64, @intCast(IDLE_MS)));
    try std.testing.expect(elapsed < BOUND_MS);
    // 重发成功的 HTTP 200 清掉了 stall 现场。
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    try std.testing.expect(takeLastError(&buf) == null);
}

test "L2 liveness ②z: 正文阶段还没有任何可见输出就沉默 → TUI 默认也同轮自动重发一次 → end_turn" {
    try livenessBodyStallBeforeText(.plain);
}

test "L2 liveness ②z over TLS: 正文阶段还没有任何可见输出就沉默 → TUI 默认也同轮自动重发一次 → end_turn" {
    try livenessBodyStallBeforeText(.tls);
}

/// message_start 之后直接是服务端的错误帧:一个零可见输出、但服务端**给出了答复**的失败。
const ERROR_FRAME_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"model not found\"}}\n\n";

/// message_start 之后干净 EOF:流没报告停止原因就结束了(StreamIncomplete),零可见输出。
const START_THEN_EOF_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n";

test "L2 liveness ②e: 零可见输出但服务端报了错误帧 → 不兜底重发,api_error(服务端的答复不能被重发盖掉)" {
    const a = std.testing.allocator;
    // 若被重发,第二条响应会正常回答,run 以 end_turn 收尾,错误被吞掉。
    var srv = try harness.MockServer.startCassette(&[_][]const u8{ ERROR_FRAME_SSE, OK_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, IDLE_MS);
    defer client.deinit();
    clearLastError();

    const result = try runOneTurn(a, &client, null);
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    clearLastError();
}

test "L2 liveness ②i: 零可见输出、流没报告停止原因就结束(StreamIncomplete)→ 兜底重发一次 → end_turn" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&[_][]const u8{ START_THEN_EOF_SSE, OK_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, IDLE_MS);
    defer client.deinit();
    clearLastError();

    const result = try runOneTurn(a, &client, null);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    clearLastError();
}

test "L2 liveness: StreamStalled 归为可重试错误(与 TransientNetwork 同类)" {
    try std.testing.expect(cc.client_mod.isRetriableError(error.StreamStalled));
    try std.testing.expect(cc.client_mod.isRetriableError(error.TransientNetwork));
    try std.testing.expect(!cc.client_mod.isRetriableError(error.RequestFailed));
}

fn batchCtx(a: std.mem.Allocator, client: *cc.client_mod.Client, reg: *cc.agent_job_registry.AgentJobRegistry, perm: *const cc.permission.PermissionContext, abort: ?*const cc.util_abort.AbortSignal) cc.tool_context.ToolContext {
    const empty_defs: []const cc.json_mod.ToolDefinition = &.{};
    return .{
        .allocator = a,
        .api_client = client,
        .tool_defs = empty_defs,
        .permission_ctx = @constCast(perm),
        .agent_jobs = reg,
        .agent_depth = 0,
        .abort = abort,
    };
}

test "L2 liveness ③: TaskBatch 并发——一个 item 对端沉默,整批仍有界返回(沉默项经重试完成)" {
    const a = std.testing.allocator;
    // 3 个 item 并发各发一个请求;响应 1 沉默(无字节),其余正常。沉默项被空闲监视叫醒后重试,
    // 第 4 个请求拿到 cassette 末条 → 3 个都 completed,请求总数 4。
    var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{ OK_SSE, OK_SSE, OK_SSE }, 1, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var reg = try cc.agent_job_registry.AgentJobRegistry.init(std.heap.c_allocator, "k", url, "claude-3-5-haiku-20241022", .anthropic);
    defer reg.deinit();
    reg.stream_idle_timeout_ms = IDLE_MS;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    const perm = cc.permission.createContext(.bypass_permissions, a);
    var ctx = batchCtx(a, &client, &reg, &perm, null);

    const t0 = cc.util_time.nowMs();
    const res = try cc.tools_task_batch.execute(&ctx,
        \\{"prompt_template":"handle {x}","items":[{"x":"a"},{"x":"b"},{"x":"c"}]}
    );
    defer a.free(res);
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expect(std.mem.indexOf(u8, res, "\"total\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "\"completed\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "\"failed\":0") != null);
    try std.testing.expectEqual(@as(usize, 4), srv.requestCount());
    try std.testing.expect(elapsed < BOUND_MS);
}

fn abortAfter(signal: *cc.util_abort.AbortSignal, delay_ms: u64) void {
    cc.util_time.sleepMs(delay_ms);
    signal.abort(.user_ctrl_c);
}

test "L2 liveness ④: 父 abort → watchdog 同时 cancel 在飞请求:空闲上限 60s 也能在秒级叫醒沉默的子 agent" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{OK_SSE}, 0, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var reg = try cc.agent_job_registry.AgentJobRegistry.init(std.heap.c_allocator, "k", url, "claude-3-5-haiku-20241022", .anthropic);
    defer reg.deinit();
    reg.stream_idle_timeout_ms = 60_000; // 空闲监视故意远大于用例时长:只有 cancel 能救
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    const perm = cc.permission.createContext(.bypass_permissions, a);
    var parent = cc.util_abort.AbortSignal.init();
    var ctx = batchCtx(a, &client, &reg, &perm, &parent);

    const aborter = try std.Thread.spawn(.{}, abortAfter, .{ &parent, 300 });
    defer aborter.join();
    const t0 = cc.util_time.nowMs();
    const res = try cc.tools_task_batch.execute(&ctx,
        \\{"prompt_template":"handle {x}","items":[{"x":"a"}]}
    );
    defer a.free(res);
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expect(std.mem.indexOf(u8, res, "\"total\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "\"completed\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "\"failed\":1") != null);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(elapsed < BOUND_MS);
}

test "L2 liveness ⑤: input_json_delta 帧滴流(帧间隔 < 空闲上限,总时长 ≫ 上限)→ 按字节续命,完整 tool_use 收齐" {
    const a = std.testing.allocator;
    // 每个 SSE 事件之间 sleep TRICKLE_MS:任意相邻两帧的间隔都在上限之内,但从 content_block_start
    // 到 content_block_stop 之间没有任何语义事件,总时长 (TOOL_CONTENT_FRAMES + 3) × 150ms ≈ 4.6s,
    // 是上限 1.5s 的 3 倍。
    var srv = try harness.MockServer.startCassette(&[_][]const u8{TOOL_SSE}, TRICKLE_MS);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, TRICKLE_BODY_MS);
    defer client.deinit();
    clearLastError();

    const empty: []const cc.types_mod.ApiMessage = &.{};
    const t0 = cc.util_time.nowMs();
    var handle = try client.provider().sendStream(empty, null, null, null, null, null, "");
    defer handle.deinit();
    var tool_input: ?[]const u8 = null;
    defer if (tool_input) |t| a.free(t);
    var tool_name_ok = false;
    var tool_uses: usize = 0;
    while (try handle.next()) |ev| switch (ev) {
        .text => |t| a.free(t),
        .thinking => |t| a.free(t),
        .tool_use_start => |tu| {
            defer a.free(tu.id);
            defer a.free(tu.name);
            tool_uses += 1;
            tool_name_ok = std.mem.eql(u8, tu.name, "Write");
            if (tool_input) |old| a.free(old);
            tool_input = tu.input_json;
        },
        else => {},
    };
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expectEqual(@as(usize, 1), tool_uses);
    try std.testing.expect(tool_name_ok);
    try std.testing.expectEqualStrings(TOOL_INPUT_JSON, tool_input.?);
    // 流确实活过了空闲上限好几倍——这不是"上限没触发"而是"字节续了命"。
    const trickle_ms: i64 = @intCast((TOOL_SSE_EVENTS - 1) * TRICKLE_MS);
    try std.testing.expect(elapsed >= trickle_ms);
    // 挂死的上界:滴流本身的时长之外,和其它用例一样留 BOUND_MS。
    try std.testing.expect(elapsed < trickle_ms + BOUND_MS);
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    try std.testing.expect(takeLastError(&buf) == null);
}

test "L2 liveness ⑥: 只有 ping 的保活不算进展 → 超过正文上限即 stall,零可见输出只兜底重发一次,文案点名网关 keepalive 仍在到达" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&[_][]const u8{PING_SSE}, TRICKLE_MS);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    // 收头上限放宽:cassette 模式串行服务,客户端断开后 MockServer 要到下一次写失败(一两个滴流间隔)
    // 才轮到重发的连接;400ms 的收头上限会把这段排队误判成收头 stall(本用例只看正文阶段)。
    var client = mkClient(a, io_rt.io(), url, 10_000, PING_ONLY_BODY_MS);
    defer client.deinit();
    clearLastError();

    const t0 = cc.util_time.nowMs();
    const result = try runOneTurn(a, &client, null);
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
    // 两次都在任何可见输出之前 stall:第一次重发,第二次用尽(STREAM_RETRIES_PER_REQUEST = 1)。
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(elapsed >= @as(i64, @intCast(2 * PING_ONLY_BODY_MS)));
    // 挂死的上界:两次 stall,第一次的上限之外和其它用例一样留 BOUND_MS。
    try std.testing.expect(elapsed < @as(i64, @intCast(PING_ONLY_BODY_MS)) + BOUND_MS);
    // 文案必须区分"keepalive 撑着的死上游"和"连接死了":前者查网关/上游,后者查网络。
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const detail = takeLastError(&buf) orelse return error.TestExpectedLastError;
    try std.testing.expect(std.mem.startsWith(u8, detail, "Response body timeout: "));
    try std.testing.expect(std.mem.indexOf(u8, detail, "gateway keepalives kept arriving") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "limit 3000 ms)") != null);
}

test "L2 liveness ⑥b: ping 之间夹着真实进展(进展间隔 < 上限)→ 正常 end_turn,ping 既不续命也不致命" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&[_][]const u8{PING_PROGRESS_SSE}, TRICKLE_MS);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    // 进展间隔 2 × TRICKLE_MS = 300ms;正文上限 1.5s 留 5× 余量给满载 CI(与 ⑤ 同一个上限)。
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, TRICKLE_BODY_MS);
    defer client.deinit();
    clearLastError();

    const t0 = cc.util_time.nowMs();
    const result = try runOneTurn(a, &client, null);
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(elapsed >= @as(i64, @intCast((PING_PROGRESS_SSE_EVENTS - 1) * TRICKLE_MS)));
    try std.testing.expect(elapsed < BOUND_MS);
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    try std.testing.expect(takeLastError(&buf) == null);
}

test "L2 liveness ⑦: 收头/正文阶段各用各的上限——正文沉默按正文上限判(更大),收头严上限不越界" {
    const a = std.testing.allocator;
    // 每条响应都在可见文本后沉默:请求自带的那次重发(#461)也按正文上限判。
    var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{OK_SSE}, 0, MID_STREAM_PREFIX_WITH_TEXT);
    srv.silent_from = true;
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const body_ms: u64 = 1_500;
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, body_ms);
    defer client.deinit();
    clearLastError();

    const t0 = cc.util_time.nowMs();
    const result = try runOneTurn(a, &client, null);
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    // 若正文阶段仍按收头上限(400ms)判,两次尝试会在 ~1.3-1.8 s 就结束。
    try std.testing.expect(elapsed >= @as(i64, @intCast(2 * body_ms)));
    try std.testing.expect(elapsed < BOUND_MS);
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const detail = takeLastError(&buf) orelse return error.TestExpectedLastError;
    try std.testing.expect(std.mem.startsWith(u8, detail, "Response body timeout: "));
    try std.testing.expect(std.mem.indexOf(u8, detail, "(limit 1500 ms)") != null);
}

fn livenessNonStreamingStall(transport: harness.Transport) !void {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{OK_SSE}, 0, MID_STREAM_PREFIX);
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(transport, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, IDLE_MS);
    defer client.deinit();
    try endpoint.trust(&client.http_client);
    clearLastError();

    const empty: []const cc.types_mod.ApiMessage = &.{};
    const t0 = cc.util_time.nowMs();
    try std.testing.expectError(error.StreamStalled, client.sendMessage(empty, null, null));
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expect(elapsed >= @as(i64, @intCast(IDLE_MS)));
    try std.testing.expect(elapsed < BOUND_MS);
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const detail = takeLastError(&buf) orelse return error.TestExpectedLastError;
    try std.testing.expect(std.mem.startsWith(u8, detail, "Response body timeout: "));
}

test "L2 liveness ⑧: 非流式请求正文阶段沉默 → StreamStalled 并点名(auto-compact 走的就是这条路)" {
    try livenessNonStreamingStall(.plain);
}

test "L2 liveness ⑧ over TLS: 非流式请求正文阶段沉默 → StreamStalled 并点名(auto-compact 走的就是这条路)" {
    try livenessNonStreamingStall(.tls);
}

test "L2 liveness ⑨: 短文本后零字节沉默超过收头上限,正文上限内突发完整 tool_use → 正常收齐不报 stall" {
    const a = std.testing.allocator;
    const delay_ms: u32 = 1_500;
    // 正文上限只需远大于沉默期;6 s 在满载的托管 macOS 上曾被撑破(8 个 shard 并行,
    // mock 线程的 20 ms 切片睡眠总计漂到 >6 s,PR #119 CI 实测),故给 13× 余量。
    // 断言只看下界(elapsed >= delay_ms),放大上限不削弱"沉默期内不 stall"这一命题;
    // 变异检查仍成立:把上限压到收头上限(300 ms)本测试必以 StreamStalled 失败。
    const body_ms: u64 = 20_000;
    // napi 网关实测形状:先发短文本,工具生成期间不发任何字节,完整参数只在一条长 SSE 行里到达。
    const content = "0123456789abcdef" ** 128;
    const input_json = "{\"file_path\":\"/tmp/burst.txt\",\"content\":\"" ++ content ++ "\"}";
    const prefix =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"开始撰写\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n";
    const body = prefix ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_burst\",\"name\":\"Write\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"/tmp/burst.txt\\\",\\\"content\\\":\\\"" ++ content ++ "\\\"}\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1024}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var srv = try harness.MockServer.startCassetteDelayedBurst(&[_][]const u8{body}, 0, prefix.len, delay_ms);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = mkClient(a, io_rt.io(), url, 300, body_ms);
    defer client.deinit();
    clearLastError();
    // 失败时保留具体错误及 TUI 现场,便于区分正文 stall 与其它链路失败。
    errdefer |err| {
        var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        std.debug.print("run test L2 liveness ⑨: expected normal stream, got {t}; last_error={s}\n", .{
            err, takeLastError(&buf) orelse "<null>",
        });
    }

    const empty: []const cc.types_mod.ApiMessage = &.{};
    const t0 = cc.util_time.nowMs();
    var handle = try client.provider().sendStream(empty, null, null, null, null, null, "");
    defer handle.deinit();
    var text_received = false;
    var tool_uses: usize = 0;
    var done = false;
    while (try handle.next()) |ev| switch (ev) {
        .text => |t| {
            defer a.free(t);
            try std.testing.expectEqualStrings("开始撰写", t);
            text_received = true;
        },
        .thinking => |t| a.free(t),
        .tool_use_start => |tu| {
            defer a.free(tu.id);
            defer a.free(tu.name);
            defer a.free(tu.input_json);
            tool_uses += 1;
            try std.testing.expectEqualStrings("Write", tu.name);
            try std.testing.expectEqualStrings(input_json, tu.input_json);
        },
        .done => done = true,
        else => {},
    };
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expect(text_received);
    try std.testing.expectEqual(@as(usize, 1), tool_uses);
    try std.testing.expect(done);
    // 只断言下界:沉默确实发生在网络上,不限制加载较重的 CI 的总耗时。
    try std.testing.expect(elapsed >= @as(i64, delay_ms));
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    try std.testing.expect(takeLastError(&buf) == null);
}

const CancelAfterText = struct {
    received: std.atomic.Value(bool) = .init(false),
    timed_out: bool = false,

    fn sink(ctx: *anyopaque, bytes: []const u8) void {
        const self: *CancelAfterText = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, bytes, "alive")) self.received.store(true, .release);
    }
};

fn cancelAt(signal: *cc.util_abort.AbortSignal, client: *cc.client_mod.Client, text: *CancelAfterText, at_ms: i64, deadline_ms: i64) void {
    while (true) {
        const now = cc.util_time.nowMs();
        if (now >= at_ms and text.received.load(.acquire)) break;
        if (now >= deadline_ms) {
            text.timed_out = true;
            break;
        }
        cc.util_time.sleepMs(@intCast(@min(5, deadline_ms - now)));
    }
    signal.abort(.user_ctrl_c);
    client.provider().cancel(signal);
}

fn livenessUserCancel(transport: harness.Transport) !void {
    const a = std.testing.allocator;
    // 服务端发完 message_start + block_start + text_delta("alive") 后沉默、不关连接;正文上限 60s——
    // 只有 cancel 能结束它。2026-09-23 实录:cancel 关掉 socket,阻塞的读以 ReadFailed 醒来,曾被
    // 归为 RequestFailed → api_error,半截文本被丢,屏幕打"模型 API 请求失败"。
    var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{OK_SSE}, 0, MID_STREAM_PREFIX_WITH_TEXT);
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(transport, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = mkClient(a, io_rt.io(), url, IDLE_MS, 60_000);
    defer client.deinit();
    try endpoint.trust(&client.http_client);
    clearLastError();

    var signal = cc.util_abort.AbortSignal.init();
    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};
    var text = CancelAfterText{};
    var render = cc.writer_backend.WriterBackend{ .sink_ctx = &text, .sink = CancelAfterText.sink };
    const be = render.backend();
    const t0 = cc.util_time.nowMs();
    const canceller = try std.Thread.spawn(.{}, cancelAt, .{ &signal, &client, &text, t0 + 400, t0 + BOUND_MS });
    const pending_result = cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
        .max_turns = 1,
        .abort = &signal,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
    canceller.join();
    if (text.timed_out) return error.TextNotReceivedBeforeCancel;
    const result = try pending_result;
    const elapsed = cc.util_time.nowMs() - t0;
    try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(elapsed >= 400);
    try std.testing.expect(elapsed < BOUND_MS);
    // 取消不是 API 错误:没有 last_error 现场(否则 TUI 会打"模型 API 请求失败")。
    var buf: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    try std.testing.expect(takeLastError(&buf) == null);
    // 已流出的文本以 partial 身份留在对话里(对齐 aborted 路径),不像 stream_error 那样整段丢弃。
    const last = conv.messages.items[conv.messages.items.len - 1];
    try std.testing.expectEqual(cc.message.Role.assistant, last.role);
    var saw_partial = false;
    for (last.blocks) |b| switch (b) {
        .text => |t| saw_partial = std.mem.eql(u8, t, "alive"),
        else => {},
    };
    try std.testing.expect(saw_partial);
}

test "L2 liveness ⑩: 正文阶段用户取消(abort + provider.cancel)→ aborted 而非 api_error,半截文本保留,不写 last_error" {
    try livenessUserCancel(.plain);
}

test "L2 liveness ⑩ over TLS: 正文阶段用户取消(abort + provider.cancel)→ aborted 而非 api_error,半截文本保留,不写 last_error" {
    try livenessUserCancel(.tls);
}

test "L2 2s outage debounce suppresses short glitches and emits unreachable/connection_dropped/service_busy at threshold" {
    const Reg = cc.api_provider.RequestAbortRegistry;
    if (comptime @hasDecl(Reg, "beginWaitWatch")) {
        const State = struct {
            var now: u64 = 1_000;
            fn clock() u64 {
                return now;
            }
        };
        const Log = struct {
            mutex: @import("platform").sync.Mutex = .{},
            items: [32]cc.api_provider.WaitNotice = undefined,
            len: usize = 0,
            fn emit(ctx: *anyopaque, n: cc.api_provider.WaitNotice) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.len < self.items.len) {
                    self.items[self.len] = n;
                    self.len += 1;
                }
            }
            fn count(self: *@This()) usize {
                self.mutex.lock();
                defer self.mutex.unlock();
                return self.len;
            }
        };

        const a = std.testing.allocator;
        State.now = 1_000;
        var reg = Reg{
            .awake_clock_ms = State.clock,
            .wait_tuning = .{
                .head_notice_ms = 20_000,
                .body_notice_ms = 60_000,
                .repeat_interval_ms = 60_000,
                .outage_debounce_ms = 2_000,
                .recovery_note_ms = 30_000,
            },
        };
        defer reg.deinit(a);

        var log_buf = Log{};
        var watch_key: u8 = 0;
        try reg.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&log_buf), .emit_fn = Log.emit }, true);
        State.now = 1_500;
        reg.noteWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 2, 64, 500, true);
        reg.tickWaitWatchesForTest(1_900);
        State.now = 2_200;
        reg.noteWaitHeadAccepted(@ptrCast(&watch_key));
        reg.endWaitWatch(@ptrCast(&watch_key));
        try std.testing.expectEqual(@as(usize, 0), log_buf.count());

        State.now = 10_000;
        try reg.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&log_buf), .emit_fn = Log.emit }, true);
        State.now = 10_200;
        reg.noteWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 2, 64, 3_000, true);
        reg.tickWaitWatchesForTest(11_500);
        State.now = 12_100;
        reg.tickWaitWatchesForTest(12_100);
        reg.flushWaitDispatchForTest();
        State.now = 13_200;
        reg.noteWaitRetryAttemptStart(@ptrCast(&watch_key), 2, 64);
        reg.flushWaitDispatchForTest();
        State.now = 13_500;
        reg.noteWaitHeadAccepted(@ptrCast(&watch_key));
        reg.endWaitWatch(@ptrCast(&watch_key));

        var saw_unreachable = false;
        var saw_clear = false;
        for (log_buf.items[0..log_buf.len]) |ev| {
            if (ev.active and ev.kind == .@"unreachable") {
                saw_unreachable = true;
                try std.testing.expect(ev.outage_elapsed_ms >= 2_000);
            }
            if (!ev.active) {
                saw_clear = true;
                try std.testing.expect(!ev.leave_recovery_note);
            }
        }
        try std.testing.expect(saw_unreachable);
        try std.testing.expect(saw_clear);

        log_buf.len = 0;
        State.now = 50_000;
        try reg.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&log_buf), .emit_fn = Log.emit }, true);
        State.now = 50_100;
        reg.noteWaitRetryScheduled(@ptrCast(&watch_key), .stream_interrupted, 2, 3, 2_500, false);
        State.now = 52_200;
        reg.tickWaitWatchesForTest(52_200);
        reg.flushWaitDispatchForTest();
        State.now = 52_500;
        reg.noteWaitRetryScheduled(@ptrCast(&watch_key), .rate_limited, 3, 10, 4_000, false);
        reg.flushWaitDispatchForTest();
        State.now = 53_000;
        reg.noteWaitHeadAccepted(@ptrCast(&watch_key));
        reg.endWaitWatch(@ptrCast(&watch_key));

        var saw_dropped = false;
        var saw_busy = false;
        for (log_buf.items[0..log_buf.len]) |ev| {
            if (ev.active and ev.kind == .connection_dropped) saw_dropped = true;
            if (ev.active and ev.kind == .service_busy) saw_busy = true;
        }
        try std.testing.expect(saw_dropped and saw_busy);
    } else return error.TestUnexpectedResult;
}

test "L2 waiting_head 20s and waiting_body 60s with 1m periodic beat, head_timeout_attempt never falls back, input_json_delta has 0 false notices" {
    const Reg = cc.api_provider.RequestAbortRegistry;
    if (comptime @hasDecl(Reg, "beginWaitWatch")) {
        const State = struct {
            var now: u64 = 1_000;
            fn clock() u64 {
                return now;
            }
        };
        const Log = struct {
            mutex: @import("platform").sync.Mutex = .{},
            items: [32]cc.api_provider.WaitNotice = undefined,
            len: usize = 0,
            fn emit(ctx: *anyopaque, n: cc.api_provider.WaitNotice) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.len < self.items.len) {
                    self.items[self.len] = n;
                    self.len += 1;
                }
            }
        };

        const a = std.testing.allocator;
        State.now = 1_000;
        var reg = Reg{
            .awake_clock_ms = State.clock,
            .wait_tuning = .{
                .head_notice_ms = 20_000,
                .body_notice_ms = 60_000,
                .repeat_interval_ms = 60_000,
                .outage_debounce_ms = 2_000,
                .recovery_note_ms = 30_000,
            },
        };
        defer reg.deinit(a);

        var log_buf = Log{};
        var watch_key: u8 = 0;
        try reg.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&log_buf), .emit_fn = Log.emit }, true);

        State.now = 21_000;
        reg.tickWaitWatchesForTest(21_000);
        reg.flushWaitDispatchForTest();
        State.now = 81_000;
        reg.tickWaitWatchesForTest(81_000);
        reg.flushWaitDispatchForTest();

        State.now = 121_000;
        reg.noteWaitRetryScheduled(@ptrCast(&watch_key), .head_timeout, 2, 3, 500, false);
        reg.flushWaitDispatchForTest();
        State.now = 121_500;
        reg.noteWaitRetryAttemptStart(@ptrCast(&watch_key), 2, 3);
        reg.flushWaitDispatchForTest();
        State.now = 145_000;
        reg.tickWaitWatchesForTest(145_000);
        reg.flushWaitDispatchForTest();

        State.now = 150_000;
        reg.noteWaitHeadAccepted(@ptrCast(&watch_key));
        reg.flushWaitDispatchForTest();

        State.now = 180_000;
        reg.noteWaitBodyProgress(@ptrCast(&watch_key));
        State.now = 210_000;
        reg.tickWaitWatchesForTest(210_000);
        reg.flushWaitDispatchForTest();

        State.now = 240_000;
        reg.tickWaitWatchesForTest(240_000);
        reg.flushWaitDispatchForTest();
        State.now = 300_000;
        reg.tickWaitWatchesForTest(300_000);
        reg.flushWaitDispatchForTest();
        State.now = 305_000;
        reg.noteWaitBodyProgress(@ptrCast(&watch_key));
        reg.flushWaitDispatchForTest();
        reg.endWaitWatch(@ptrCast(&watch_key));

        var head_beats: usize = 0;
        var retry_head_seen = false;
        var fell_back_after_head_timeout = false;
        var body_beats: usize = 0;
        var body_cleared = false;
        for (log_buf.items[0..log_buf.len]) |ev| {
            if (ev.active and ev.kind == .waiting_head) {
                if (retry_head_seen) fell_back_after_head_timeout = true;
                head_beats += 1;
            }
            if (ev.active and ev.kind == .retrying_head_timeout) {
                retry_head_seen = true;
                try std.testing.expectEqual(@as(u32, 2), ev.attempt);
                try std.testing.expectEqual(@as(u32, 3), ev.max);
            }
            if (ev.active and ev.kind == .waiting_body) body_beats += 1;
            if (!ev.active and ev.kind == .waiting_body) body_cleared = true;
        }
        try std.testing.expectEqual(@as(usize, 2), head_beats);
        try std.testing.expect(retry_head_seen);
        try std.testing.expect(!fell_back_after_head_timeout);
        try std.testing.expectEqual(@as(usize, 2), body_beats);
        try std.testing.expect(body_cleared);
    } else return error.TestUnexpectedResult;
}

test "L2 30s awake recovery note sticky pending_recovery survives slow callback and excludes simulated 2h sleep" {
    const Reg = cc.api_provider.RequestAbortRegistry;
    if (comptime @hasDecl(Reg, "beginWaitWatch")) {
        const psync = @import("platform").sync;
        const State = struct {
            var awake_ms: u64 = 1_000;
            fn readAwake() u64 {
                return awake_ms;
            }
        };
        const SlowSink = struct {
            mutex: psync.Mutex = .{},
            cond: psync.Condition = .{},
            block_first: bool = true,
            first_entered: bool = false,
            release_first: bool = false,
            items: [32]cc.api_provider.WaitNotice = undefined,
            len: usize = 0,

            fn emit(ctx: *anyopaque, n: cc.api_provider.WaitNotice) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.mutex.lock();
                if (self.block_first) {
                    self.block_first = false;
                    self.first_entered = true;
                    self.cond.broadcast();
                    while (!self.release_first) self.cond.wait(&self.mutex);
                }
                if (self.len < self.items.len) {
                    self.items[self.len] = n;
                    self.len += 1;
                }
                self.cond.broadcast();
                self.mutex.unlock();
            }
        };

        const a = std.testing.allocator;
        State.awake_ms = 1_000;
        var reg = Reg{
            .awake_clock_ms = State.readAwake,
            .wait_tuning = .{
                .head_notice_ms = 20_000,
                .body_notice_ms = 60_000,
                .repeat_interval_ms = 60_000,
                .outage_debounce_ms = 2_000,
                .recovery_note_ms = 30_000,
            },
        };
        defer reg.deinit(a);

        var sink = SlowSink{};
        var watch_key: u8 = 0;
        try reg.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&sink), .emit_fn = SlowSink.emit }, true);
        State.awake_ms = 4_000;
        reg.noteWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 2, 64, 5_000, true);

        sink.mutex.lock();
        while (!sink.first_entered) sink.cond.wait(&sink.mutex);
        sink.mutex.unlock();

        State.awake_ms = 35_000;
        reg.noteWaitHeadAccepted(@ptrCast(&watch_key));
        State.awake_ms = 96_000;
        reg.tickWaitWatchesForTest(96_000);

        sink.mutex.lock();
        sink.release_first = true;
        sink.cond.broadcast();
        sink.mutex.unlock();

        reg.endWaitWatch(@ptrCast(&watch_key));

        var saw_recovery = false;
        var prev_seq: u64 = 0;
        for (sink.items[0..sink.len]) |ev| {
            try std.testing.expect(ev.seq > prev_seq);
            prev_seq = ev.seq;
            if (!ev.active and ev.leave_recovery_note) {
                saw_recovery = true;
                try std.testing.expectEqual(@as(u64, 34_000), ev.outage_elapsed_ms);
            }
        }
        try std.testing.expect(saw_recovery);
    } else return error.TestUnexpectedResult;
}

test "L2 single managed dispatch thread isolates wedged callback from cancel/stall under 100ms and joins cleanly with zero leak" {
    const Reg = cc.api_provider.RequestAbortRegistry;
    if (comptime @hasDecl(Reg, "beginWaitWatch")) {
        const psync = @import("platform").sync;
        const LatchSink = struct {
            mutex: psync.Mutex = .{},
            cond: psync.Condition = .{},
            entered: bool = false,
            released: bool = false,
            count: usize = 0,
            fn emit(ctx: *anyopaque, _: cc.api_provider.WaitNotice) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.mutex.lock();
                self.count += 1;
                if (!self.entered) {
                    self.entered = true;
                    self.cond.broadcast();
                    while (!self.released) self.cond.wait(&self.mutex);
                }
                self.mutex.unlock();
            }
        };
        const Probe = struct {
            shutdown_called: std.atomic.Value(bool) = .init(false),
            fn shutdown(ctx: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.shutdown_called.store(true, .release);
            }
        };

        const a = std.testing.allocator;
        var reg = Reg{
            .wait_tuning = .{
                .head_notice_ms = 1,
                .body_notice_ms = 60_000,
                .repeat_interval_ms = 60_000,
                .outage_debounce_ms = 1,
                .recovery_note_ms = 30_000,
            },
        };
        defer reg.deinit(a);

        var sink = LatchSink{};
        var watch_key: u8 = 0;
        try reg.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&sink), .emit_fn = LatchSink.emit }, true);
        reg.noteWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 2, 64, 5_000, true);
        reg.tickWaitWatchesForTest(@as(u64, @intCast(@max(cc.util_time.awakeNowMs(), 0))) + 10);

        sink.mutex.lock();
        while (!sink.entered) sink.cond.wait(&sink.mutex);
        sink.mutex.unlock();

        var sig = cc.util_abort.AbortSignal.init();
        var probe = Probe{};
        try reg.registerMonitored(a, &sig, @ptrCast(&probe), Probe.shutdown, 10_000);
        const t0 = cc.util_time.nowMs();
        sig.abort(.user_ctrl_c);
        reg.cancel(&sig);
        const cancel_ms = cc.util_time.nowMs() - t0;
        try std.testing.expect(probe.shutdown_called.load(.acquire));
        try std.testing.expect(cancel_ms < 100);
        reg.unregister(@ptrCast(&probe));

        sink.mutex.lock();
        sink.released = true;
        sink.cond.broadcast();
        sink.mutex.unlock();

        reg.endWaitWatch(@ptrCast(&watch_key));
    } else return error.TestUnexpectedResult;
}

test "L2 TeeBackend AND-gates supports_async_wait_notice across WriterBackend, StreamJsonBackend, and lockless backends" {
    if (comptime @hasField(cc.ui_backend.UiBackend, "supports_async_wait_notice")) {
        const Dummy = struct {
            fn emit(_: *anyopaque, _: cc.ui_backend.SessionId, _: cc.ui_event.CoreEvent) void {}
            fn poll(_: *anyopaque, _: cc.ui_backend.SessionId) ?cc.ui_event.UiEvent {
                return null;
            }
        };
        const UsageTotals = @typeInfo(@typeInfo(@FieldType(cc.writer_backend.WriterBackend, "usage_acc")).optional.child).pointer.child;
        var dummy: u8 = 0;
        var usage = UsageTotals{};
        var wb_usage = cc.writer_backend.WriterBackend.initNullWithUsage(&usage);
        const wb_usage_be = wb_usage.backend();
        try std.testing.expect(wb_usage_be.supports_async_wait_notice);

        var wb_null = cc.writer_backend.WriterBackend.initNull();
        const wb_null_be = wb_null.backend();
        try std.testing.expect(!wb_null_be.supports_async_wait_notice);

        const async_be = cc.ui_backend.UiBackend{
            .ctx = @ptrCast(&dummy),
            .emit = Dummy.emit,
            .poll = Dummy.poll,
            .supports_async_wait_notice = true,
        };
        const lockless_be = cc.ui_backend.UiBackend{
            .ctx = @ptrCast(&dummy),
            .emit = Dummy.emit,
            .poll = Dummy.poll,
            .supports_async_wait_notice = false,
        };

        var tee_ok = cc.tee_backend.TeeBackend{ .primary = &wb_usage_be, .secondary = &async_be };
        try std.testing.expect(tee_ok.backend().supports_async_wait_notice);

        var tee_eval = cc.tee_backend.TeeBackend{ .primary = &wb_usage_be, .secondary = &lockless_be };
        try std.testing.expect(!tee_eval.backend().supports_async_wait_notice);
    } else return error.TestUnexpectedResult;
}

test "L2 agent_loop end-to-end input_json_delta produces 0 waiting_body, abort==null fires waiting_head, subagent emits 0 wait_notice" {
    const a = std.testing.allocator;
    const EventCatcher = struct {
        mutex: @import("platform").sync.Mutex = .{},
        wait_head_count: usize = 0,
        wait_body_count: usize = 0,
        wait_total: usize = 0,

        fn emit(ctx: *anyopaque, _: cc.ui_backend.SessionId, ev: cc.ui_event.CoreEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mutex.lock();
            defer self.mutex.unlock();
            switch (ev) {
                .wait_notice => |w| {
                    self.wait_total += 1;
                    if (w.active and w.kind == .waiting_head) self.wait_head_count += 1;
                    if (w.active and w.kind == .waiting_body) self.wait_body_count += 1;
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

    {
        var srv = try harness.MockServer.startCassette(&[_][]const u8{TOOL_SSE}, 80);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = mkClient(a, io_rt.io(), url, 5_000, 5_000);
        defer client.deinit();
        client.abort_registry.wait_tuning = .{
            .head_notice_ms = 5_000,
            .body_notice_ms = 400,
            .repeat_interval_ms = 60_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        };
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        var catcher = EventCatcher{};
        const be = catcher.backend();
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        _ = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .abort = null,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        try std.testing.expectEqual(@as(usize, 0), catcher.wait_body_count);
    }

    {
        var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{OK_SSE}, 0, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = mkClient(a, io_rt.io(), url, 650, 5_000);
        defer client.deinit();
        client.abort_registry.wait_tuning = .{
            .head_notice_ms = 120,
            .body_notice_ms = 60_000,
            .repeat_interval_ms = 60_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        };
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        var catcher = EventCatcher{};
        const be = catcher.backend();
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        _ = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .abort = null,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        try std.testing.expect(catcher.wait_head_count >= 1);

        var sub_conv = cc.conversation.Conversation.init(a);
        defer sub_conv.deinit();
        try sub_conv.appendText(.user, "hi");
        var sub_catcher = EventCatcher{};
        const sub_be = sub_catcher.backend();
        _ = try cc.agent_loop.run(&sub_conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .abort = null,
            .agent_depth = 1,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &sub_be, a);
        try std.testing.expectEqual(@as(usize, 0), sub_catcher.wait_total);
    }
}

test "L2 retry_notice carries next_attempt, outage_elapsed_ms, retracted_visible_output, reason and emits retry_attempt" {
    const RetryNoticePayload = @FieldType(cc.ui_event.CoreEvent, "retry_notice");
    if (comptime @hasField(RetryNoticePayload, "next_attempt") and
        @hasField(RetryNoticePayload, "outage_elapsed_ms") and
        @hasField(RetryNoticePayload, "retracted_visible_output") and
        @hasField(RetryNoticePayload, "reason") and
        @hasField(cc.ui_event.CoreEvent, "retry_attempt"))
    {
        const a = std.testing.allocator;
        const Recorder = struct {
            notices: std.ArrayList(RetryNoticePayload) = .empty,
            attempts: std.ArrayList(@FieldType(cc.ui_event.CoreEvent, "retry_attempt")) = .empty,
            alloc: std.mem.Allocator,

            fn deinit(self: *@This()) void {
                self.notices.deinit(self.alloc);
                self.attempts.deinit(self.alloc);
            }
            fn emit(ctx: *anyopaque, _: cc.ui_backend.SessionId, ev: cc.ui_event.CoreEvent) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                switch (ev) {
                    .retry_notice => |r| self.notices.append(self.alloc, r) catch {},
                    .retry_attempt => |r| self.attempts.append(self.alloc, r) catch {},
                    else => {},
                }
            }
            fn poll(_: *anyopaque, _: cc.ui_backend.SessionId) ?cc.ui_event.UiEvent {
                return null;
            }
            fn backend(self: *@This()) cc.ui_backend.UiBackend {
                return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = true };
            }
        };

        const runWithPrefix = struct {
            fn go(alloc: std.mem.Allocator, sse: []const u8, cut_len: usize) !struct { notice: RetryNoticePayload, attempts: usize } {
                var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{ sse, OK_SSE }, 0, cut_len);
                defer srv.stop();
                const url = try srv.urlOwned(alloc);
                defer alloc.free(url);
                var io_rt = @import("platform").signal.threadedIo(alloc, .{});
                defer io_rt.deinit();
                var client = mkClient(alloc, io_rt.io(), url, 300, 350);
                defer client.deinit();
                var conv = cc.conversation.Conversation.init(alloc);
                defer conv.deinit();
                try conv.appendText(.user, "hi");
                var perm = cc.permission.createContext(.bypass_permissions, alloc);
                perm.no_interactive_prompt = true;
                var rec = Recorder{ .alloc = alloc };
                defer rec.deinit();
                const be = rec.backend();
                const defs: []const cc.json_mod.ToolDefinition = &.{};
                const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                    .max_turns = 1,
                    .max_stream_turn_retries = 1,
                    .stream_retry_backoff_ms = 5,
                    .auto_compact_threshold = std.math.maxInt(usize),
                }, &be, alloc);
                try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
                if (rec.notices.items.len == 0) return error.TestUnexpectedResult;
                return .{ .notice = rec.notices.items[0], .attempts = rec.attempts.items.len };
            }
        }.go;

        const text_cut = try runWithPrefix(a, OK_SSE, MID_STREAM_PREFIX_WITH_TEXT);
        try std.testing.expect(text_cut.notice.retracted_visible_output);
        try std.testing.expectEqual(@as(u32, 2), text_cut.notice.next_attempt);
        try std.testing.expectEqual(cc.ui_event.RetryReason.stream_interrupted, text_cut.notice.reason);
        try std.testing.expect(text_cut.attempts >= 1);

        const THINKING_PREFIX =
            "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hmm\"}}\n\n";
        const thinking_cut = try runWithPrefix(a, THINKING_PREFIX, THINKING_PREFIX.len);
        try std.testing.expect(thinking_cut.notice.retracted_visible_output);
        try std.testing.expect(thinking_cut.attempts >= 1);

        const TOOL_DELTA_PREFIX =
            "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Read\",\"input\":{}}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\"}}\n\n";
        const tool_cut = try runWithPrefix(a, TOOL_DELTA_PREFIX, TOOL_DELTA_PREFIX.len);
        try std.testing.expect(!tool_cut.notice.retracted_visible_output);
        try std.testing.expect(tool_cut.attempts >= 1);
    } else return error.TestUnexpectedResult;
}

test "L2 concurrent requests on shared Client and RequestAbortRegistry isolate touch(request) per wait_key" {
    const a = std.testing.allocator;
    const Reg = cc.api_provider.RequestAbortRegistry;
    const psync = @import("platform").sync;

    {
        const Clock = struct {
            var now: std.atomic.Value(u64) = std.atomic.Value(u64).init(1_000);
            fn read() u64 {
                return now.load(.acquire);
            }
            fn set(ms: u64) void {
                now.store(ms, .release);
            }
        };
        const Sink = struct {
            mutex: psync.Mutex = .{},
            events: std.ArrayList(cc.api_provider.WaitNotice) = .empty,
            alloc: std.mem.Allocator,

            fn deinit(self: *@This()) void {
                self.events.deinit(self.alloc);
            }
            fn emit(raw: *anyopaque, n: cc.api_provider.WaitNotice) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.mutex.lock();
                defer self.mutex.unlock();
                self.events.append(self.alloc, n) catch {};
            }
        };
        const Probe = struct {
            fn shutdown(_: *anyopaque) void {}
        };

        Clock.set(10_000);
        var reg = Reg{
            .awake_clock_ms = Clock.read,
            .wait_tuning = .{
                .head_notice_ms = 20_000,
                .body_notice_ms = 60_000,
                .repeat_interval_ms = 60_000,
                .outage_debounce_ms = 2_000,
                .recovery_note_ms = 30_000,
            },
        };
        defer reg.deinit(a);

        var sink_a = Sink{ .alloc = a };
        defer sink_a.deinit();
        var sink_b = Sink{ .alloc = a };
        defer sink_b.deinit();
        var key_a: u8 = 0;
        var key_b: u8 = 0;
        var req_a: u8 = 0;
        var req_b: u8 = 0;

        try reg.beginWaitWatch(a, @ptrCast(&key_a), .{ .ctx = @ptrCast(&sink_a), .emit_fn = Sink.emit }, true);
        try reg.registerMonitored(a, null, @ptrCast(&req_a), Probe.shutdown, 60_000);
        defer reg.unregister(@ptrCast(&req_a));
        reg.noteWaitHeadAccepted(@ptrCast(&key_a));

        try reg.beginWaitWatch(a, @ptrCast(&key_b), .{ .ctx = @ptrCast(&sink_b), .emit_fn = Sink.emit }, true);
        try reg.registerMonitored(a, null, @ptrCast(&req_b), Probe.shutdown, 60_000);
        defer reg.unregister(@ptrCast(&req_b));
        reg.noteWaitHeadAccepted(@ptrCast(&key_b));

        var t: u64 = 20_000;
        while (t <= 60_000) : (t += 10_000) {
            Clock.set(t);
            reg.touch(@ptrCast(&req_b));
            reg.tickWaitWatchesForTest(t);
        }
        reg.flushWaitDispatchForTest();

        sink_a.mutex.lock();
        try std.testing.expectEqual(@as(usize, 0), sink_a.events.items.len);
        sink_a.mutex.unlock();

        Clock.set(70_000);
        reg.touch(@ptrCast(&req_b));
        reg.tickWaitWatchesForTest(70_000);
        reg.flushWaitDispatchForTest();

        sink_a.mutex.lock();
        try std.testing.expectEqual(@as(usize, 1), sink_a.events.items.len);
        try std.testing.expect(sink_a.events.items[0].active);
        try std.testing.expectEqual(cc.api_provider.WaitNoticeKind.waiting_body, sink_a.events.items[0].kind);
        try std.testing.expectEqual(@as(u64, 60_000), sink_a.events.items[0].elapsed_ms);
        sink_a.mutex.unlock();

        Clock.set(80_000);
        reg.touch(@ptrCast(&req_b));
        reg.flushWaitDispatchForTest();

        sink_a.mutex.lock();
        var spurious_clear = false;
        for (sink_a.events.items) |ev| {
            if (!ev.active) spurious_clear = true;
        }
        try std.testing.expect(!spurious_clear);
        sink_a.mutex.unlock();

        sink_b.mutex.lock();
        try std.testing.expectEqual(@as(usize, 0), sink_b.events.items.len);
        sink_b.mutex.unlock();

        reg.endWaitWatch(@ptrCast(&key_a));
        reg.endWaitWatch(@ptrCast(&key_b));
    }

    {
        var srv = try harness.MockServer.startCassetteTrickleSilent(&[_][]const u8{ OK_SSE, TOOL_SSE }, 40, 0, MID_STREAM_PREFIX);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);

        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = mkClient(a, io_rt.io(), url, 5_000, 1_500);
        defer client.deinit();
        client.abort_registry.wait_tuning = .{
            .head_notice_ms = 5_000,
            .body_notice_ms = 250,
            .repeat_interval_ms = 60_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        };

        const Watcher = struct {
            mutex: psync.Mutex = .{},
            active_body_hits: usize = 0,
            clear_body_hits: usize = 0,
            done: std.atomic.Value(bool) = .init(false),

            fn emit(raw: *anyopaque, n: cc.api_provider.WaitNotice) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.mutex.lock();
                defer self.mutex.unlock();
                if (n.kind == .waiting_body) {
                    if (n.active) {
                        self.active_body_hits += 1;
                    } else {
                        self.clear_body_hits += 1;
                    }
                }
            }
        };

        const freeEvent = struct {
            fn go(alloc: std.mem.Allocator, ev: cc.api_stream.StreamEvent) void {
                switch (ev) {
                    .text, .thinking, .web_search_query, .reasoning_item => |b| alloc.free(b),
                    .tool_use_start => |tu| {
                        alloc.free(tu.id);
                        alloc.free(tu.name);
                        alloc.free(tu.input_json);
                    },
                    .web_search_result => |w| {
                        alloc.free(w.ui_text);
                        alloc.free(w.content_json);
                    },
                    .usage, .done => {},
                }
            }
        }.go;

        const RunnerB = struct {
            alloc: std.mem.Allocator,
            client: *cc.client_mod.Client,
            start_gate: *std.atomic.Value(bool),
            watcher_b: Watcher = .{},
            stream_events: usize = 0,

            fn run(self: *@This()) void {
                while (!self.start_gate.load(.acquire)) {
                    std.Thread.yield() catch {};
                }
                var key_b: u8 = 0;
                self.client.abort_registry.beginWaitWatch(self.alloc, @ptrCast(&key_b), .{
                    .ctx = @ptrCast(&self.watcher_b),
                    .emit_fn = Watcher.emit,
                }, true) catch return;
                defer self.client.abort_registry.endWaitWatch(@ptrCast(&key_b));

                const msgs = [_]cc.types_mod.ApiMessage{.{
                    .role = .user,
                    .content = &.{.{ .text = "stream b" }},
                }};
                var stream = self.client.sendMessageStreamFull(&msgs, null, null, null, null, null) catch return;
                defer stream.deinit();
                self.client.abort_registry.noteWaitHeadAccepted(@ptrCast(&key_b));

                while (true) {
                    const ev = stream.next() catch break;
                    if (ev) |event| {
                        freeEvent(self.alloc, event);
                        self.stream_events += 1;
                    } else break;
                }
                self.watcher_b.done.store(true, .release);
            }
        };

        var start_gate = std.atomic.Value(bool).init(false);
        var runner_b = RunnerB{
            .alloc = a,
            .client = &client,
            .start_gate = &start_gate,
        };
        const thread_b = try std.Thread.spawn(.{}, RunnerB.run, .{&runner_b});
        var thread_b_joined = false;
        defer if (!thread_b_joined) thread_b.join();

        var watcher_a = Watcher{};
        var key_a: u8 = 0;
        try client.abort_registry.beginWaitWatch(a, @ptrCast(&key_a), .{
            .ctx = @ptrCast(&watcher_a),
            .emit_fn = Watcher.emit,
        }, true);

        const msgs_a = [_]cc.types_mod.ApiMessage{.{
            .role = .user,
            .content = &.{.{ .text = "silent a" }},
        }};
        var stream_a = try client.sendMessageStreamFull(&msgs_a, null, null, null, null, null);
        defer stream_a.deinit();
        client.abort_registry.noteWaitHeadAccepted(@ptrCast(&key_a));
        start_gate.store(true, .release);

        var saw_stall_a = false;
        while (true) {
            const ev = stream_a.next() catch |err| {
                if (err == error.StreamStalled) saw_stall_a = true;
                break;
            };
            if (ev) |event| {
                freeEvent(a, event);
            } else break;
        }

        watcher_a.mutex.lock();
        const active_hits_before_end = watcher_a.active_body_hits;
        const clear_hits_before_end = watcher_a.clear_body_hits;
        watcher_a.mutex.unlock();

        client.abort_registry.endWaitWatch(@ptrCast(&key_a));
        thread_b.join();
        thread_b_joined = true;

        try std.testing.expect(saw_stall_a);
        try std.testing.expect(active_hits_before_end >= 1);
        try std.testing.expectEqual(@as(usize, 0), clear_hits_before_end);
        try std.testing.expect(runner_b.watcher_b.done.load(.acquire));
        try std.testing.expect(runner_b.stream_events >= 1);
        runner_b.watcher_b.mutex.lock();
        const b_active_hits = runner_b.watcher_b.active_body_hits;
        runner_b.watcher_b.mutex.unlock();
        try std.testing.expectEqual(@as(usize, 0), b_active_hits);
    }
}

test "L2 slow callback isolates per-sink pending wait_notice and delivers interleaved sinks in strict global seq order" {
    const a = std.testing.allocator;
    const Reg = cc.api_provider.RequestAbortRegistry;
    const psync = @import("platform").sync;
    const Clock = struct {
        var now: std.atomic.Value(u64) = std.atomic.Value(u64).init(1_000);
        fn read() u64 {
            return now.load(.acquire);
        }
        fn set(ms: u64) void {
            now.store(ms, .release);
        }
    };
    const Record = struct {
        sink_id: u8,
        notice: cc.api_provider.WaitNotice,
    };
    const Shared = struct {
        mutex: psync.Mutex = .{},
        cond: psync.Condition = .{},
        block_first: bool = true,
        first_entered: bool = false,
        release_first: bool = false,
        records: std.ArrayList(Record) = .empty,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.records.deinit(self.alloc);
        }
    };
    const Sink = struct {
        id: u8,
        shared: *Shared,

        fn emit(raw: *anyopaque, n: cc.api_provider.WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const s = self.shared;
            s.mutex.lock();
            if (s.block_first) {
                s.block_first = false;
                s.first_entered = true;
                s.cond.broadcast();
                while (!s.release_first) s.cond.wait(&s.mutex);
            }
            s.records.append(s.alloc, .{ .sink_id = self.id, .notice = n }) catch {};
            s.mutex.unlock();
        }
    };

    Clock.set(1_000);
    var reg = Reg{
        .awake_clock_ms = Clock.read,
        .wait_tuning = .{
            .head_notice_ms = 20_000,
            .body_notice_ms = 60_000,
            .repeat_interval_ms = 120_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        },
    };
    defer reg.deinit(a);

    var shared = Shared{ .alloc = a };
    defer shared.deinit();
    var sink_a = Sink{ .id = 1, .shared = &shared };
    var sink_b = Sink{ .id = 2, .shared = &shared };
    var key_a: u8 = 0;
    var key_b: u8 = 0;

    try reg.beginWaitWatch(a, @ptrCast(&key_a), .{ .ctx = @ptrCast(&sink_a), .emit_fn = Sink.emit }, true);
    try reg.beginWaitWatch(a, @ptrCast(&key_b), .{ .ctx = @ptrCast(&sink_b), .emit_fn = Sink.emit }, true);

    reg.noteWaitRetryScheduled(@ptrCast(&key_a), .connection_failed, 2, 20, 2_000, true);
    Clock.set(3_500);
    reg.tickWaitWatchesForTest(3_500);

    shared.mutex.lock();
    while (!shared.first_entered) shared.cond.wait(&shared.mutex);
    shared.mutex.unlock();

    Clock.set(22_000);
    reg.tickWaitWatchesForTest(22_000);

    Clock.set(35_000);
    reg.noteWaitHeadAccepted(@ptrCast(&key_a));

    Clock.set(96_000);
    reg.tickWaitWatchesForTest(96_000);

    shared.mutex.lock();
    shared.release_first = true;
    shared.cond.broadcast();
    shared.mutex.unlock();

    reg.endWaitWatch(@ptrCast(&key_a));
    reg.endWaitWatch(@ptrCast(&key_b));

    shared.mutex.lock();
    defer shared.mutex.unlock();
    var prev_seq: u64 = 0;
    var saw_b_normal = false;
    var saw_a_recovery = false;
    var seq_b_normal: u64 = 0;
    var seq_a_recovery: u64 = 0;
    for (shared.records.items) |rec| {
        try std.testing.expect(rec.notice.seq > prev_seq);
        prev_seq = rec.notice.seq;
        if (rec.sink_id == 2 and rec.notice.active and rec.notice.kind == .waiting_head) {
            saw_b_normal = true;
            seq_b_normal = rec.notice.seq;
        }
        if (rec.sink_id == 1 and !rec.notice.active and rec.notice.leave_recovery_note) {
            saw_a_recovery = true;
            seq_a_recovery = rec.notice.seq;
        }
    }
    try std.testing.expect(saw_b_normal);
    try std.testing.expect(saw_a_recovery);
    try std.testing.expect(seq_b_normal < seq_a_recovery);
}

test "L2 slow callback preserves consecutive 30s leave_recovery_note events for the same sink without loss" {
    const a = std.testing.allocator;
    const Reg = cc.api_provider.RequestAbortRegistry;
    const psync = @import("platform").sync;
    const Clock = struct {
        var now: std.atomic.Value(u64) = std.atomic.Value(u64).init(1_000);
        fn read() u64 {
            return now.load(.acquire);
        }
        fn set(ms: u64) void {
            now.store(ms, .release);
        }
    };
    const SlowSink = struct {
        mutex: psync.Mutex = .{},
        cond: psync.Condition = .{},
        block_first: bool = true,
        first_entered: bool = false,
        release_first: bool = false,
        events: std.ArrayList(cc.api_provider.WaitNotice) = .empty,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.events.deinit(self.alloc);
        }
        fn emit(raw: *anyopaque, n: cc.api_provider.WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mutex.lock();
            if (self.block_first) {
                self.block_first = false;
                self.first_entered = true;
                self.cond.broadcast();
                while (!self.release_first) self.cond.wait(&self.mutex);
            }
            self.events.append(self.alloc, n) catch {};
            self.mutex.unlock();
        }
    };

    Clock.set(1_000);
    var reg = Reg{
        .awake_clock_ms = Clock.read,
        .wait_tuning = .{
            .head_notice_ms = 20_000,
            .body_notice_ms = 60_000,
            .repeat_interval_ms = 120_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        },
    };
    defer reg.deinit(a);

    var sink = SlowSink{ .alloc = a };
    defer sink.deinit();
    var key: u8 = 0;

    try reg.beginWaitWatch(a, @ptrCast(&key), .{ .ctx = @ptrCast(&sink), .emit_fn = SlowSink.emit }, true);
    reg.noteWaitRetryScheduled(@ptrCast(&key), .connection_failed, 2, 20, 2_000, true);
    Clock.set(3_500);
    reg.tickWaitWatchesForTest(3_500);

    sink.mutex.lock();
    while (!sink.first_entered) sink.cond.wait(&sink.mutex);
    sink.mutex.unlock();

    Clock.set(35_000);
    reg.noteWaitHeadAccepted(@ptrCast(&key));

    Clock.set(36_000);
    reg.noteWaitRetryScheduled(@ptrCast(&key), .stream_interrupted, 2, 20, 2_000, false);
    Clock.set(70_000);
    reg.noteWaitHeadAccepted(@ptrCast(&key));

    sink.mutex.lock();
    sink.release_first = true;
    sink.cond.broadcast();
    sink.mutex.unlock();

    reg.endWaitWatch(@ptrCast(&key));

    sink.mutex.lock();
    defer sink.mutex.unlock();
    var prev_seq: u64 = 0;
    var recovery_count: usize = 0;
    var first_outage: u64 = 0;
    var second_outage: u64 = 0;
    for (sink.events.items) |ev| {
        try std.testing.expect(ev.seq > prev_seq);
        prev_seq = ev.seq;
        if (!ev.active and ev.leave_recovery_note) {
            recovery_count += 1;
            if (recovery_count == 1) first_outage = ev.outage_elapsed_ms;
            if (recovery_count == 2) second_outage = ev.outage_elapsed_ms;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), recovery_count);
    try std.testing.expectEqual(@as(u64, 34_000), first_outage);
    try std.testing.expectEqual(@as(u64, 34_000), second_outage);
}

test "L2 wait_notice, retry_attempt, and retry_notice never enter prompts or change a single model request byte" {
    const a = std.testing.allocator;
    const pnet = @import("platform").net;
    const psync = @import("platform").sync;

    const StepAction = union(enum) {
        delay_head_503: u32,
        tool_with_body_pause: u32,
        drop_before_head,
        ok_final,
    };

    const CaptureServer = struct {
        listener: pnet.Listener,
        alloc: std.mem.Allocator,
        steps: []const StepAction,
        mutex: psync.Mutex = .{},
        bodies: std.ArrayList([]u8) = .empty,
        stop_flag: std.atomic.Value(bool) = .init(false),
        thread: std.Thread = undefined,

        fn start(alloc: std.mem.Allocator, steps: []const StepAction) !*@This() {
            const listener = try pnet.listenLoopback(0, 16);
            errdefer pnet.closeSocket(listener.sock);
            const self = try alloc.create(@This());
            errdefer alloc.destroy(self);
            self.* = .{
                .listener = listener,
                .alloc = alloc,
                .steps = steps,
            };
            self.thread = try std.Thread.spawn(.{}, serve, .{self});
            return self;
        }

        fn stop(self: *@This()) void {
            self.stop_flag.store(true, .release);
            pnet.shutdownSocket(self.listener.sock);
            self.thread.join();
            pnet.closeSocket(self.listener.sock);
            for (self.bodies.items) |body| self.alloc.free(body);
            self.bodies.deinit(self.alloc);
            self.alloc.destroy(self);
        }

        fn urlOwned(self: *const @This()) ![]u8 {
            return std.fmt.allocPrint(self.alloc, "http://127.0.0.1:{d}/v1/messages", .{self.listener.port});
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

        fn readBody(alloc: std.mem.Allocator, conn: pnet.Socket) ?[]u8 {
            var head_buf: [16 * 1024]u8 = undefined;
            var total: usize = 0;
            var head_end: ?usize = null;
            var content_len: usize = 0;
            while (total < head_buf.len and head_end == null) {
                const n = pnet.recv(conn, head_buf[total..]);
                if (n <= 0) return null;
                total += @intCast(n);
                if (std.mem.indexOf(u8, head_buf[0..total], "\r\n\r\n")) |idx| {
                    head_end = idx + 4;
                    var lines = std.mem.splitSequence(u8, head_buf[0..idx], "\r\n");
                    while (lines.next()) |line| {
                        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-length")) {
                            content_len = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
                        }
                    }
                }
            }
            const he = head_end orelse return null;
            const out = alloc.alloc(u8, content_len) catch return null;
            const initial = @min(content_len, total - he);
            @memcpy(out[0..initial], head_buf[he .. he + initial]);
            var filled = initial;
            while (filled < content_len) {
                const n = pnet.recv(conn, out[filled..content_len]);
                if (n <= 0) {
                    alloc.free(out);
                    return null;
                }
                filled += @intCast(n);
            }
            return out;
        }

        fn serve(self: *@This()) void {
            const tool_prefix =
                "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n";
            const tool_tail =
                "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_fixed_1\",\"name\":\"noop_probe\",\"input\":{}}}\n\n" ++
                "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}\n\n" ++
                "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
                "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
                "data: {\"type\":\"message_stop\"}\n\n";

            var step_idx: usize = 0;
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                defer pnet.closeSocket(conn);
                const req_body = readBody(self.alloc, conn) orelse continue;
                self.mutex.lock();
                self.bodies.append(self.alloc, req_body) catch {
                    self.mutex.unlock();
                    self.alloc.free(req_body);
                    continue;
                };
                const idx = step_idx;
                step_idx += 1;
                self.mutex.unlock();

                const action = if (idx < self.steps.len) self.steps[idx] else StepAction.ok_final;
                switch (action) {
                    .delay_head_503 => |ms| {
                        psync.sleepMs(ms);
                        const err_body = "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}";
                        var hdr: [256]u8 = undefined;
                        const head = std.fmt.bufPrint(
                            &hdr,
                            "HTTP/1.1 503 Service Unavailable\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
                            .{ err_body.len, err_body },
                        ) catch continue;
                        _ = sendAll(conn, head);
                    },
                    .tool_with_body_pause => |ms| {
                        const total_len = tool_prefix.len + tool_tail.len;
                        var hdr: [256]u8 = undefined;
                        const head = std.fmt.bufPrint(
                            &hdr,
                            "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n",
                            .{total_len},
                        ) catch continue;
                        if (!sendAll(conn, head)) continue;
                        if (!sendAll(conn, tool_prefix)) continue;
                        psync.sleepMs(ms);
                        _ = sendAll(conn, tool_tail);
                    },
                    .drop_before_head => {
                        psync.sleepMs(15);
                    },
                    .ok_final => {
                        var hdr: [256]u8 = undefined;
                        const head = std.fmt.bufPrint(
                            &hdr,
                            "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n",
                            .{OK_SSE.len},
                        ) catch continue;
                        if (sendAll(conn, head)) _ = sendAll(conn, OK_SSE);
                    },
                }
            }
        }
    };

    const EventTally = struct {
        mutex: psync.Mutex = .{},
        wait_head: usize = 0,
        wait_body: usize = 0,
        wait_busy: usize = 0,
        wait_unreachable: usize = 0,
        wait_recovery: usize = 0,
        wait_total: usize = 0,
        retry_notices: usize = 0,
        retry_attempts: usize = 0,

        fn emit(ctx: *anyopaque, _: cc.ui_backend.SessionId, ev: cc.ui_event.CoreEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mutex.lock();
            defer self.mutex.unlock();
            switch (ev) {
                .wait_notice => |w| {
                    self.wait_total += 1;
                    if (w.active and w.kind == .waiting_head) self.wait_head += 1;
                    if (w.active and w.kind == .waiting_body) self.wait_body += 1;
                    if (w.active and w.kind == .service_busy) self.wait_busy += 1;
                    if (w.active and w.kind == .@"unreachable") self.wait_unreachable += 1;
                    if (!w.active and w.leave_recovery_note) self.wait_recovery += 1;
                },
                .retry_notice => self.retry_notices += 1,
                .retry_attempt => self.retry_attempts += 1,
                else => {},
            }
        }

        fn poll(_: *anyopaque, _: cc.ui_backend.SessionId) ?cc.ui_event.UiEvent {
            return null;
        }

        fn backend(self: *@This(), async_wait: bool) cc.ui_backend.UiBackend {
            return .{
                .ctx = @ptrCast(self),
                .emit = emit,
                .poll = poll,
                .supports_async_wait_notice = async_wait,
            };
        }
    };

    const NoopTool = struct {
        fn exec(ctx: *const cc.tools.ToolContext, _: []const u8, _: ?*anyopaque) anyerror![]u8 {
            return ctx.allocator.dupe(u8, "{\"ok\":true}");
        }
    };

    const steps = [_]StepAction{
        .{ .delay_head_503 = 380 },
        .{ .tool_with_body_pause = 380 },
        .drop_before_head,
        .ok_final,
    };

    const runArm = struct {
        fn go(alloc: std.mem.Allocator, srv: *CaptureServer, async_wait: bool) !EventTally {
            const url = try srv.urlOwned();
            defer alloc.free(url);
            var io_rt = @import("platform").signal.threadedIo(alloc, .{});
            defer io_rt.deinit();
            var client = mkClient(alloc, io_rt.io(), url, 5_000, 5_000);
            defer client.deinit();
            client.retry_base_ms = 40;
            client.abort_registry.wait_tuning = .{
                .head_notice_ms = 25,
                .body_notice_ms = 30,
                .repeat_interval_ms = 60_000,
                .outage_debounce_ms = 0,
                .recovery_note_ms = 1,
            };

            var dyn = cc.tools_dynamic.DynRegistry.init(alloc);
            defer dyn.deinit();
            try dyn.register("noop_probe", "probe", &.{}, NoopTool.exec, null, false);
            const defs = try cc.tools.toToolDefinitionsFull(alloc, &dyn, null);
            defer alloc.free(defs);

            var conv = cc.conversation.Conversation.init(alloc);
            defer conv.deinit();
            try conv.appendText(.user, "verify prompt byte invariance");
            var perm = cc.permission.createContext(.bypass_permissions, alloc);
            perm.no_interactive_prompt = true;

            var tally = EventTally{};
            const be = tally.backend(async_wait);
            const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
                .max_turns = 4,
                .system_prompt = "stable-system-contract",
                .dyn_registry = &dyn,
                .auto_compact_threshold = std.math.maxInt(usize),
            }, &be, alloc);
            try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
            return tally;
        }
    }.go;

    var srv_on = try CaptureServer.start(a, &steps);
    defer srv_on.stop();
    const tally_on = try runArm(a, srv_on, true);

    var srv_off = try CaptureServer.start(a, &steps);
    defer srv_off.stop();
    const tally_off = try runArm(a, srv_off, false);

    try std.testing.expect(tally_on.wait_head >= 1);
    try std.testing.expect(tally_on.wait_body >= 1);
    try std.testing.expect(tally_on.wait_busy >= 1);
    try std.testing.expect(tally_on.wait_unreachable >= 1);
    try std.testing.expect(tally_on.wait_recovery >= 1);
    try std.testing.expectEqual(@as(usize, 2), tally_on.retry_notices);
    try std.testing.expectEqual(@as(usize, 2), tally_on.retry_attempts);

    try std.testing.expectEqual(@as(usize, 0), tally_off.wait_total);
    try std.testing.expectEqual(@as(usize, 2), tally_off.retry_notices);
    try std.testing.expectEqual(@as(usize, 2), tally_off.retry_attempts);

    try std.testing.expectEqual(@as(usize, 4), srv_on.bodies.items.len);
    try std.testing.expectEqual(@as(usize, 4), srv_off.bodies.items.len);
    try std.testing.expectEqualStrings(srv_on.bodies.items[0], srv_on.bodies.items[1]);
    try std.testing.expectEqualStrings(srv_on.bodies.items[2], srv_on.bodies.items[3]);

    const forbidden = [_][]const u8{
        "wait_notice",
        "waiting_head",
        "waiting_body",
        "service_busy",
        "retry_notice",
        "retry_attempt",
        "leave_recovery_note",
    };
    for (srv_on.bodies.items, srv_off.bodies.items) |body_on, body_off| {
        try std.testing.expectEqualStrings(body_off, body_on);
        for (forbidden) |needle| {
            try std.testing.expect(std.mem.indexOf(u8, body_on, needle) == null);
        }
    }
}

test "L2 early exit on cancel or body timeout drains wait watch before diag_run_end so no wait_notice arrives after run end" {
    const a = std.testing.allocator;
    const psync = @import("platform").sync;

    const OrderProbe = struct {
        mutex: psync.Mutex = .{},
        cond: psync.Condition = .{},
        saw_active_wait: bool = false,
        saw_clear_wait: bool = false,
        run_ended: bool = false,
        wait_after_run_end: usize = 0,

        fn emit(ctx: *anyopaque, _: cc.ui_backend.SessionId, ev: cc.ui_event.CoreEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (ev) {
                .wait_notice => |w| {
                    if (!w.active) psync.sleepMs(20);
                    self.mutex.lock();
                    defer self.mutex.unlock();
                    if (self.run_ended) self.wait_after_run_end += 1;
                    if (w.active) {
                        self.saw_active_wait = true;
                        self.cond.broadcast();
                    } else {
                        self.saw_clear_wait = true;
                    }
                },
                .diag_run_end => {
                    self.mutex.lock();
                    defer self.mutex.unlock();
                    self.run_ended = true;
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

    {
        var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{OK_SSE}, 0, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = mkClient(a, io_rt.io(), url, 10_000, 10_000);
        defer client.deinit();
        client.abort_registry.wait_tuning = .{
            .head_notice_ms = 30,
            .body_notice_ms = 60_000,
            .repeat_interval_ms = 60_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        };

        var signal = cc.util_abort.AbortSignal.init();
        var probe = OrderProbe{};
        const be = probe.backend();

        const Canceller = struct {
            probe: *OrderProbe,
            sig: *cc.util_abort.AbortSignal,
            client: *cc.client_mod.Client,

            fn run(self: *@This()) void {
                self.probe.mutex.lock();
                while (!self.probe.saw_active_wait) self.probe.cond.wait(&self.probe.mutex);
                self.probe.mutex.unlock();
                self.sig.abort(.user_ctrl_c);
                self.client.provider().cancel(self.sig);
            }
        };
        var canceller_ctx = Canceller{ .probe = &probe, .sig = &signal, .client = &client };
        const canceller = try std.Thread.spawn(.{}, Canceller.run, .{&canceller_ctx});

        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .abort = &signal,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        canceller.join();
        clearLastError();

        try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, res.stop_reason);
        probe.mutex.lock();
        defer probe.mutex.unlock();
        try std.testing.expect(probe.saw_active_wait);
        try std.testing.expect(probe.saw_clear_wait);
        try std.testing.expect(probe.run_ended);
        try std.testing.expectEqual(@as(usize, 0), probe.wait_after_run_end);
    }

    {
        const tool_started_prefix =
            "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Read\",\"input\":{}}}\n\n";
        var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{tool_started_prefix}, 0, tool_started_prefix.len);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = mkClient(a, io_rt.io(), url, 2_000, 620);
        defer client.deinit();
        client.abort_registry.wait_tuning = .{
            .head_notice_ms = 5_000,
            .body_notice_ms = 40,
            .repeat_interval_ms = 60_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        };

        var probe = OrderProbe{};
        const be = probe.backend();
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        clearLastError();

        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, res.stop_reason);
        probe.mutex.lock();
        defer probe.mutex.unlock();
        try std.testing.expect(probe.saw_active_wait);
        try std.testing.expect(probe.saw_clear_wait);
        try std.testing.expect(probe.run_ended);
        try std.testing.expectEqual(@as(usize, 0), probe.wait_after_run_end);
    }
}

test "L2 retry_attempt fires only after boundary and request_gate admission and numbers connection retries and same-turn re-issues separately" {
    const a = std.testing.allocator;
    const pnet = @import("platform").net;
    const RetryNoticePayload = @FieldType(cc.ui_event.CoreEvent, "retry_notice");
    const RetryAttemptPayload = @FieldType(cc.ui_event.CoreEvent, "retry_attempt");

    const Recorder = struct {
        notices: std.ArrayList(RetryNoticePayload) = .empty,
        attempts: std.ArrayList(RetryAttemptPayload) = .empty,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.notices.deinit(self.alloc);
            self.attempts.deinit(self.alloc);
        }
        fn emit(ctx: *anyopaque, _: cc.ui_backend.SessionId, ev: cc.ui_event.CoreEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (ev) {
                .retry_notice => |r| self.notices.append(self.alloc, r) catch {},
                .retry_attempt => |r| self.attempts.append(self.alloc, r) catch {},
                else => {},
            }
        }
        fn poll(_: *anyopaque, _: cc.ui_backend.SessionId) ?cc.ui_event.UiEvent {
            return null;
        }
        fn backend(self: *@This()) cc.ui_backend.UiBackend {
            return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = true };
        }
    };

    {
        const Boundary = struct {
            before_calls: usize = 0,
            fn onEvent(raw: *anyopaque, ev: cc.execution_effect.BoundaryEvent) bool {
                const self: *@This() = @ptrCast(@alignCast(raw));
                switch (ev) {
                    .before => |b| switch (b) {
                        .provider_request => {
                            self.before_calls += 1;
                            return self.before_calls <= 1;
                        },
                        else => return true,
                    },
                    .after => return true,
                }
            }
        };

        var srv = try harness.MockServer.startRepeatingStatus(
            "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}",
            "HTTP/1.1 503 Service Unavailable",
            "retry-after: 0\r\n",
        );
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = mkClient(a, io_rt.io(), url, 5_000, 5_000);
        defer client.deinit();
        client.retry_base_ms = 5;

        var boundary_state = Boundary{};
        var rec = Recorder{ .alloc = a };
        defer rec.deinit();
        const be = rec.backend();
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .execution_boundary = .{ .ctx = @ptrCast(&boundary_state), .emitFn = Boundary.onEvent },
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        clearLastError();

        try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), boundary_state.before_calls);
        try std.testing.expectEqual(@as(usize, 1), rec.notices.items.len);
        try std.testing.expectEqual(@as(usize, 0), rec.attempts.items.len);
    }

    {
        const Gate = struct {
            calls: usize = 0,
            fn allow(raw: *anyopaque) bool {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.calls += 1;
                return self.calls <= 1;
            }
        };

        var srv = try harness.MockServer.startCassetteSilent(&[_][]const u8{ OK_SSE, OK_SSE }, 0, MID_STREAM_PREFIX_WITH_TEXT);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = mkClient(a, io_rt.io(), url, 300, 150);
        defer client.deinit();

        var gate_state = Gate{};
        var rec = Recorder{ .alloc = a };
        defer rec.deinit();
        const be = rec.backend();
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .stream_retry_backoff_ms = 5,
            .request_gate = .{ .ctx = @ptrCast(&gate_state), .allows_fn = Gate.allow },
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        clearLastError();

        try std.testing.expectEqual(cc.agent_loop.StopReason.budget, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), rec.notices.items.len);
        try std.testing.expectEqual(@as(usize, 0), rec.attempts.items.len);
    }

    {
        const MixedServer = struct {
            listener: pnet.Listener,
            requests: std.atomic.Value(usize) = .init(0),
            stop_flag: std.atomic.Value(bool) = .init(false),
            thread: std.Thread = undefined,

            fn sendAll(sock: pnet.Socket, bytes: []const u8) bool {
                var off: usize = 0;
                while (off < bytes.len) {
                    const n = pnet.send(sock, bytes[off..]);
                    if (n <= 0) return false;
                    off += @intCast(n);
                }
                return true;
            }

            fn drainReq(conn: pnet.Socket) void {
                var buf: [8192]u8 = undefined;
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
                var rem = content_len -| (total - he);
                while (rem > 0) {
                    const n = pnet.recv(conn, buf[0..@min(rem, buf.len)]);
                    if (n <= 0) return;
                    rem -= @intCast(n);
                }
            }

            fn serve(self: *@This()) void {
                while (!self.stop_flag.load(.acquire)) {
                    if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                    if (self.stop_flag.load(.acquire)) break;
                    const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                    defer pnet.closeSocket(conn);
                    drainReq(conn);
                    const n = self.requests.fetchAdd(1, .acq_rel);
                    if (n == 0) {
                        continue;
                    } else if (n == 1) {
                        const cut = OK_SSE[0..MID_STREAM_PREFIX_WITH_TEXT];
                        const head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n";
                        if (!sendAll(conn, head)) continue;
                        var chunk_hdr: [32]u8 = undefined;
                        const ch = std.fmt.bufPrint(&chunk_hdr, "{x}\r\n", .{cut.len}) catch continue;
                        if (sendAll(conn, ch)) {
                            _ = sendAll(conn, cut);
                            _ = sendAll(conn, "\r\n");
                        }
                    } else {
                        var hdr: [256]u8 = undefined;
                        const head = std.fmt.bufPrint(
                            &hdr,
                            "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n",
                            .{OK_SSE.len},
                        ) catch continue;
                        if (sendAll(conn, head)) _ = sendAll(conn, OK_SSE);
                    }
                }
            }
        };

        const listener = try pnet.listenLoopback(0, 16);
        var srv = MixedServer{ .listener = listener };
        srv.thread = try std.Thread.spawn(.{}, MixedServer.serve, .{&srv});
        defer {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
            pnet.closeSocket(srv.listener.sock);
        }

        const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
        defer a.free(url);
        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = mkClient(a, io_rt.io(), url, 5_000, 5_000);
        defer client.deinit();
        client.retry_base_ms = 5;

        var rec = Recorder{ .alloc = a };
        defer rec.deinit();
        const be = rec.backend();
        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};
        const res = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
            .max_turns = 1,
            .stream_retry_backoff_ms = 5,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        clearLastError();

        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);
        try std.testing.expectEqual(@as(usize, 3), srv.requests.load(.acquire));
        try std.testing.expectEqual(@as(usize, 2), rec.notices.items.len);
        try std.testing.expectEqual(@as(usize, 2), rec.attempts.items.len);

        try std.testing.expectEqual(@as(u32, 1), rec.notices.items[0].attempt);
        try std.testing.expectEqual(@as(u32, 2), rec.notices.items[0].next_attempt);
        try std.testing.expectEqual(@as(u32, 2), rec.attempts.items[0].attempt);

        try std.testing.expectEqual(@as(u32, 1), rec.notices.items[1].attempt);
        try std.testing.expectEqual(@as(u32, 2), rec.notices.items[1].next_attempt);
        try std.testing.expectEqual(@as(u32, 2), rec.attempts.items[1].attempt);
    }
}

test "L2 40s service_busy backoff does not inflate subsequent network outage_elapsed_ms or trigger false 30s recovery note" {
    const a = std.testing.allocator;
    const Reg = cc.api_provider.RequestAbortRegistry;
    const psync = @import("platform").sync;

    const Clock = struct {
        var now: std.atomic.Value(u64) = std.atomic.Value(u64).init(1_000);
        fn read() u64 {
            return now.load(.acquire);
        }
        fn set(ms: u64) void {
            now.store(ms, .release);
        }
    };

    const Sink = struct {
        mutex: psync.Mutex = .{},
        events: std.ArrayList(cc.api_provider.WaitNotice) = .empty,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.events.deinit(self.alloc);
        }
        fn emit(raw: *anyopaque, n: cc.api_provider.WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mutex.lock();
            defer self.mutex.unlock();
            self.events.append(self.alloc, n) catch {};
        }
    };

    Clock.set(1_000);
    var reg = Reg{
        .awake_clock_ms = Clock.read,
        .wait_tuning = .{
            .head_notice_ms = 20_000,
            .body_notice_ms = 60_000,
            .repeat_interval_ms = 60_000,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        },
    };
    defer reg.deinit(a);

    var sink = Sink{ .alloc = a };
    defer sink.deinit();
    var key: u8 = 0;

    try reg.beginWaitWatch(a, @ptrCast(&key), .{ .ctx = @ptrCast(&sink), .emit_fn = Sink.emit }, true);
    Clock.set(1_200);
    reg.noteWaitRetryScheduled(@ptrCast(&key), .overloaded, 2, 10, 40_000, false);
    Clock.set(4_000);
    reg.tickWaitWatchesForTest(4_000);
    reg.flushWaitDispatchForTest();

    Clock.set(41_200);
    reg.noteWaitRetryAttemptStart(@ptrCast(&key), 2, 10);
    reg.flushWaitDispatchForTest();

    Clock.set(41_300);
    reg.noteWaitRetryScheduled(@ptrCast(&key), .connection_failed, 3, 10, 1_000, true);
    Clock.set(42_000);
    reg.tickWaitWatchesForTest(42_000);
    reg.flushWaitDispatchForTest();

    Clock.set(42_300);
    reg.noteWaitHeadAccepted(@ptrCast(&key));
    reg.endWaitWatch(@ptrCast(&key));

    sink.mutex.lock();
    var saw_busy = false;
    var saw_unreachable_short = false;
    var saw_false_recovery = false;
    for (sink.events.items) |ev| {
        if (ev.active and ev.kind == .service_busy) {
            saw_busy = true;
            try std.testing.expectEqual(@as(u64, 0), ev.outage_elapsed_ms);
        }
        if (ev.active and ev.kind == .@"unreachable") saw_unreachable_short = true;
        if (!ev.active and ev.leave_recovery_note) saw_false_recovery = true;
    }
    sink.events.clearRetainingCapacity();
    sink.mutex.unlock();

    try std.testing.expect(saw_busy);
    try std.testing.expect(!saw_unreachable_short);
    try std.testing.expect(!saw_false_recovery);

    Clock.set(100_000);
    try reg.beginWaitWatch(a, @ptrCast(&key), .{ .ctx = @ptrCast(&sink), .emit_fn = Sink.emit }, true);
    Clock.set(100_200);
    reg.noteWaitRetryScheduled(@ptrCast(&key), .overloaded, 2, 10, 40_000, false);
    Clock.set(103_000);
    reg.tickWaitWatchesForTest(103_000);
    reg.flushWaitDispatchForTest();

    Clock.set(140_200);
    reg.noteWaitRetryAttemptStart(@ptrCast(&key), 2, 10);
    Clock.set(140_500);
    reg.noteWaitRetryScheduled(@ptrCast(&key), .connection_failed, 3, 10, 32_000, true);
    Clock.set(143_000);
    reg.tickWaitWatchesForTest(143_000);
    reg.flushWaitDispatchForTest();

    Clock.set(172_200);
    reg.noteWaitHeadAccepted(@ptrCast(&key));
    reg.endWaitWatch(@ptrCast(&key));

    sink.mutex.lock();
    defer sink.mutex.unlock();
    var saw_true_recovery = false;
    for (sink.events.items) |ev| {
        if (!ev.active and ev.leave_recovery_note) {
            saw_true_recovery = true;
            try std.testing.expectEqual(@as(u64, 32_000), ev.outage_elapsed_ms);
        }
    }
    try std.testing.expect(saw_true_recovery);
}

const FakeOutageClock = struct {
    var now_ms: std.atomic.Value(u64) = std.atomic.Value(u64).init(10_000);

    fn read() u64 {
        return now_ms.load(.acquire);
    }

    fn set(ms: u64) void {
        now_ms.store(ms, .release);
    }

    fn advance(delta_ms: u64) void {
        _ = now_ms.fetchAdd(delta_ms, .acq_rel);
    }
};

const OutageConnectStep = struct {
    wait_ms: u64,
    failure: ?[]const u8 = null,
    delay_ms: u64 = 0,
    max: u32 = 10,
    backoff_advance_ms: u64 = 0,
};

const OutageStreamStep = struct {
    wait_before_drop_ms: u64 = 0,
    fail_error: ?anyerror = null,
};

const FakeOutageCollector = struct {
    const RetryNoticePayload = @FieldType(cc.ui_event.CoreEvent, "retry_notice");
    const RetryAttemptPayload = @FieldType(cc.ui_event.CoreEvent, "retry_attempt");

    mutex: @import("platform").sync.Mutex = .{},
    alloc: std.mem.Allocator,
    registry: *cc.api_provider.RequestAbortRegistry,
    stream_backoff_advance_ms: u64 = 0,
    retry_notices: std.ArrayList(RetryNoticePayload) = .empty,
    retry_attempts: std.ArrayList(RetryAttemptPayload) = .empty,
    wait_notices: std.ArrayList(cc.api_provider.WaitNotice) = .empty,

    fn deinit(self: *@This()) void {
        self.retry_notices.deinit(self.alloc);
        self.retry_attempts.deinit(self.alloc);
        self.wait_notices.deinit(self.alloc);
    }

    fn emit(raw: *anyopaque, _: cc.ui_backend.SessionId, ev: cc.ui_event.CoreEvent) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var advance_stream_backoff: u64 = 0;
        self.mutex.lock();
        switch (ev) {
            .retry_notice => |r| {
                self.retry_notices.append(self.alloc, r) catch {};
                if (r.reason == .stream_interrupted and self.stream_backoff_advance_ms > 0) {
                    advance_stream_backoff = self.stream_backoff_advance_ms;
                }
            },
            .retry_attempt => |r| {
                self.retry_attempts.append(self.alloc, r) catch {};
            },
            .wait_notice => |w| {
                self.wait_notices.append(self.alloc, w) catch {};
            },
            else => {},
        }
        self.mutex.unlock();
        if (advance_stream_backoff > 0) {
            FakeOutageClock.advance(advance_stream_backoff);
            self.registry.tickWaitWatchesForTest(FakeOutageClock.read());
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

const FakeOutageProvider = struct {
    const ScriptedStream = struct {
        alloc: std.mem.Allocator,
        step: OutageStreamStep,
        stage: u8 = 0,
        rid: cc.util_log.RequestId,

        fn next(raw: *anyopaque) anyerror!?cc.api_stream.StreamEvent {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.step.fail_error) |err| {
                if (self.stage == 0) {
                    self.stage = 1;
                    FakeOutageClock.advance(self.step.wait_before_drop_ms);
                    return err;
                }
                return null;
            }
            switch (self.stage) {
                0 => {
                    self.stage = 1;
                    return .{ .text = try self.alloc.dupe(u8, "ok") };
                },
                1 => {
                    self.stage = 2;
                    return .done;
                },
                else => return null,
            }
        }

        fn deinit(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.alloc.destroy(self);
        }

        fn stopReason(raw: *anyopaque) cc.api_stream.StopReason {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return if (self.step.fail_error != null) .unknown else .end_turn;
        }

        fn requestId(raw: *anyopaque) cc.util_log.RequestId {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.rid;
        }
    };

    alloc: std.mem.Allocator,
    registry: cc.api_provider.RequestAbortRegistry,
    connect_steps: []const OutageConnectStep,
    stream_steps: []const OutageStreamStep,
    connect_index: usize = 0,
    stream_index: usize = 0,

    fn init(
        alloc: std.mem.Allocator,
        connect_steps: []const OutageConnectStep,
        stream_steps: []const OutageStreamStep,
    ) FakeOutageProvider {
        return .{
            .alloc = alloc,
            .registry = .{
                .awake_clock_ms = FakeOutageClock.read,
                .wait_tuning = .{
                    .head_notice_ms = 20_000,
                    .body_notice_ms = 60_000,
                    .repeat_interval_ms = 60_000,
                    .outage_debounce_ms = 2_000,
                    .recovery_note_ms = 30_000,
                },
            },
            .connect_steps = connect_steps,
            .stream_steps = stream_steps,
        };
    }

    fn deinit(self: *FakeOutageProvider) void {
        self.registry.deinit(self.alloc);
    }

    fn provider(self: *FakeOutageProvider) cc.api_provider.Provider {
        return .{
            .ctx = @ptrCast(self),
            .modelFn = modelFn,
            .sendStreamFn = sendStreamFn,
            .sendStreamRetryFn = sendStreamRetryFn,
            .sendFn = sendFn,
            .maxTokensFn = maxTokensFn,
            .maxInputTokensFn = maxInputTokensFn,
            .reasoningEffortFn = reasoningEffortFn,
            .supportsFn = supportsFn,
            .waitRegistryFn = waitRegistryFn,
        };
    }

    fn modelFn(_: *anyopaque) []const u8 {
        return "claude-3-5-haiku-20241022";
    }

    fn maxTokensFn(_: *anyopaque) u32 {
        return 4096;
    }

    fn maxInputTokensFn(_: *anyopaque) u32 {
        return 200_000;
    }

    fn reasoningEffortFn(_: *anyopaque) ?cc.types_mod.ReasoningEffort {
        return null;
    }

    fn supportsFn(_: *anyopaque, _: cc.api_provider.Capability) bool {
        return false;
    }

    fn waitRegistryFn(raw: *anyopaque) ?*cc.api_provider.RequestAbortRegistry {
        const self: *FakeOutageProvider = @ptrCast(@alignCast(raw));
        return &self.registry;
    }

    fn sendStreamFn(
        raw: *anyopaque,
        messages: []const cc.types_mod.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const cc.json_mod.ToolDefinition,
        abort: ?*const cc.util_abort.AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?cc.json_mod.ToolChoice,
        user_query: []const u8,
    ) anyerror!cc.api_stream.StreamHandle {
        return sendStreamRetryFn(raw, messages, system, tools, abort, model_override, tool_choice, 1, 0, null, user_query);
    }

    fn sendStreamRetryFn(
        raw: *anyopaque,
        _: []const cc.types_mod.ApiMessage,
        _: ?[]const u8,
        _: ?[]const cc.json_mod.ToolDefinition,
        _: ?*const cc.util_abort.AbortSignal,
        _: ?[]const u8,
        _: ?cc.json_mod.ToolChoice,
        _: u32,
        _: u64,
        reporter: ?cc.api_provider.RetryReporter,
        _: []const u8,
    ) anyerror!cc.api_stream.StreamHandle {
        const self: *FakeOutageProvider = @ptrCast(@alignCast(raw));
        var attempt: u32 = if (reporter) |rep| rep.physical_attempts_before + 1 else 1;
        while (self.connect_index < self.connect_steps.len) {
            const step = self.connect_steps[self.connect_index];
            self.connect_index += 1;
            FakeOutageClock.advance(step.wait_ms);
            if (step.failure) |failure| {
                if (reporter) |rep| {
                    rep.noteFailure(failure);
                    if (!rep.failed(attempt, step.max, step.delay_ms)) return error.Aborted;
                }
                self.registry.flushWaitDispatchForTest();
                FakeOutageClock.advance(step.backoff_advance_ms);
                attempt += 1;
                if (reporter) |rep| {
                    if (!rep.beforeAttempt(attempt, step.max)) return error.Aborted;
                }
                self.registry.flushWaitDispatchForTest();
                continue;
            }
            const stream_step = if (self.stream_index < self.stream_steps.len) blk: {
                const s = self.stream_steps[self.stream_index];
                self.stream_index += 1;
                break :blk s;
            } else OutageStreamStep{};
            const st = try self.alloc.create(ScriptedStream);
            st.* = .{ .alloc = self.alloc, .step = stream_step, .rid = cc.util_log.genRequestId() };
            return .{
                .ctx = @ptrCast(st),
                .nextFn = ScriptedStream.next,
                .deinitFn = ScriptedStream.deinit,
                .stopReasonFn = ScriptedStream.stopReason,
                .requestIdFn = ScriptedStream.requestId,
            };
        }
        return error.TransientNetwork;
    }

    fn sendFn(
        _: *anyopaque,
        _: []const cc.types_mod.ApiMessage,
        _: ?[]const u8,
        _: ?[]const cc.json_mod.ToolDefinition,
        _: ?[]const u8,
    ) anyerror!cc.api_provider.ApiResponse {
        return .{};
    }
};

test "L2 single outage clock: issue 1950 17s wait before connection_failed aligns retry_notice, retry_attempt, and wait_notice" {
    const a = std.testing.allocator;
    FakeOutageClock.set(10_000);

    const connect_steps = [_]OutageConnectStep{
        .{ .wait_ms = 17_000, .failure = "TransientNetwork", .delay_ms = 756, .max = 10, .backoff_advance_ms = 756 },
        .{ .wait_ms = 50 },
    };
    const stream_steps = [_]OutageStreamStep{.{}};
    var prov = FakeOutageProvider.init(a, &connect_steps, &stream_steps);
    defer prov.deinit();

    var collector = FakeOutageCollector{ .alloc = a, .registry = &prov.registry };
    defer collector.deinit();
    const be = collector.backend();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};

    const res = try cc.agent_loop.run(&conv, prov.provider(), defs, &perm, .{
        .max_turns = 1,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);

    try std.testing.expectEqual(@as(usize, 1), collector.retry_notices.items.len);
    try std.testing.expectEqual(cc.ui_event.RetryReason.connection_failed, collector.retry_notices.items[0].reason);
    try std.testing.expectEqual(@as(u64, 17_000), collector.retry_notices.items[0].outage_elapsed_ms);

    try std.testing.expectEqual(@as(usize, 1), collector.retry_attempts.items.len);
    try std.testing.expectEqual(cc.ui_event.RetryReason.connection_failed, collector.retry_attempts.items[0].reason);
    try std.testing.expectEqual(@as(u64, 17_756), collector.retry_attempts.items[0].outage_elapsed_ms);

    var saw_wait_fail = false;
    var saw_wait_attempt = false;
    var saw_wait_clear = false;
    for (collector.wait_notices.items) |w| {
        if (w.active and w.kind == .@"unreachable" and w.remaining_delay_ms == 756) {
            saw_wait_fail = true;
            try std.testing.expectEqual(@as(u64, 17_000), w.outage_elapsed_ms);
        }
        if (w.active and w.kind == .@"unreachable" and w.remaining_delay_ms == 0) {
            saw_wait_attempt = true;
            try std.testing.expectEqual(@as(u64, 17_756), w.outage_elapsed_ms);
        }
        if (!w.active) {
            saw_wait_clear = true;
            try std.testing.expect(!w.leave_recovery_note);
            try std.testing.expectEqual(@as(u64, 17_806), w.outage_elapsed_ms);
        }
    }
    try std.testing.expect(saw_wait_fail);
    try std.testing.expect(saw_wait_attempt);
    try std.testing.expect(saw_wait_clear);
}

test "L2 single outage clock: tls_failed includes pre-handshake wait across retry_notice, retry_attempt, and wait_notice" {
    const a = std.testing.allocator;
    FakeOutageClock.set(20_000);

    const connect_steps = [_]OutageConnectStep{
        .{ .wait_ms = 5_000, .failure = "TlsInitializationFailed", .delay_ms = 600, .max = 3, .backoff_advance_ms = 600 },
        .{ .wait_ms = 100 },
    };
    const stream_steps = [_]OutageStreamStep{.{}};
    var prov = FakeOutageProvider.init(a, &connect_steps, &stream_steps);
    defer prov.deinit();

    var collector = FakeOutageCollector{ .alloc = a, .registry = &prov.registry };
    defer collector.deinit();
    const be = collector.backend();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};

    const res = try cc.agent_loop.run(&conv, prov.provider(), defs, &perm, .{
        .max_turns = 1,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);

    try std.testing.expectEqual(@as(usize, 1), collector.retry_notices.items.len);
    try std.testing.expectEqual(cc.ui_event.RetryReason.tls_failed, collector.retry_notices.items[0].reason);
    try std.testing.expectEqual(@as(u64, 5_000), collector.retry_notices.items[0].outage_elapsed_ms);

    try std.testing.expectEqual(@as(usize, 1), collector.retry_attempts.items.len);
    try std.testing.expectEqual(cc.ui_event.RetryReason.tls_failed, collector.retry_attempts.items[0].reason);
    try std.testing.expectEqual(@as(u64, 5_600), collector.retry_attempts.items[0].outage_elapsed_ms);

    var saw_wait_fail = false;
    var saw_wait_attempt = false;
    var saw_wait_clear = false;
    for (collector.wait_notices.items) |w| {
        if (w.active and w.kind == .@"unreachable" and w.remaining_delay_ms == 600) {
            saw_wait_fail = true;
            try std.testing.expectEqual(@as(?cc.api_provider.RetryReason, .tls_failed), w.reason);
            try std.testing.expectEqual(@as(u64, 5_000), w.outage_elapsed_ms);
        }
        if (w.active and w.kind == .@"unreachable" and w.remaining_delay_ms == 0) {
            saw_wait_attempt = true;
            try std.testing.expectEqual(@as(?cc.api_provider.RetryReason, .tls_failed), w.reason);
            try std.testing.expectEqual(@as(u64, 5_600), w.outage_elapsed_ms);
        }
        if (!w.active) {
            saw_wait_clear = true;
            try std.testing.expect(!w.leave_recovery_note);
            try std.testing.expectEqual(@as(u64, 5_700), w.outage_elapsed_ms);
        }
    }
    try std.testing.expect(saw_wait_fail);
    try std.testing.expect(saw_wait_attempt);
    try std.testing.expect(saw_wait_clear);
}

test "L2 single outage clock: mid-stream drop starts at disconnect detection across retry_notice, retry_attempt, and wait_notice" {
    const a = std.testing.allocator;
    FakeOutageClock.set(10_000);

    const connect_steps = [_]OutageConnectStep{
        .{ .wait_ms = 4_000 },
        .{ .wait_ms = 500 },
    };
    const stream_steps = [_]OutageStreamStep{
        .{ .wait_before_drop_ms = 8_000, .fail_error = error.StreamIncomplete },
        .{},
    };
    var prov = FakeOutageProvider.init(a, &connect_steps, &stream_steps);
    defer prov.deinit();

    var collector = FakeOutageCollector{
        .alloc = a,
        .registry = &prov.registry,
        .stream_backoff_advance_ms = 2_500,
    };
    defer collector.deinit();
    const be = collector.backend();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    var perm = cc.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    const defs: []const cc.json_mod.ToolDefinition = &.{};

    const res = try cc.agent_loop.run(&conv, prov.provider(), defs, &perm, .{
        .max_turns = 1,
        .max_stream_turn_retries = 1,
        .stream_retry_backoff_ms = 5,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);

    try std.testing.expectEqual(@as(usize, 1), collector.retry_notices.items.len);
    try std.testing.expectEqual(cc.ui_event.RetryReason.stream_interrupted, collector.retry_notices.items[0].reason);
    try std.testing.expectEqual(@as(u64, 0), collector.retry_notices.items[0].outage_elapsed_ms);

    try std.testing.expectEqual(@as(usize, 1), collector.retry_attempts.items.len);
    try std.testing.expectEqual(cc.ui_event.RetryReason.stream_interrupted, collector.retry_attempts.items[0].reason);
    try std.testing.expectEqual(@as(u64, 2_500), collector.retry_attempts.items[0].outage_elapsed_ms);

    var saw_wait_dropped = false;
    var saw_wait_clear = false;
    for (collector.wait_notices.items) |w| {
        if (w.active and w.kind == .connection_dropped) {
            saw_wait_dropped = true;
            try std.testing.expectEqual(@as(?cc.api_provider.RetryReason, .stream_interrupted), w.reason);
            try std.testing.expectEqual(@as(u64, 2_500), w.outage_elapsed_ms);
        }
        if (!w.active and w.kind == .connection_dropped) {
            saw_wait_clear = true;
            try std.testing.expect(!w.leave_recovery_note);
            try std.testing.expectEqual(@as(u64, 3_000), w.outage_elapsed_ms);
        }
    }
    try std.testing.expect(saw_wait_dropped);
    try std.testing.expect(saw_wait_clear);
}

test "L2 single outage clock: consecutive failures stay monotonic, recovery resets, and service_busy zeroes all three events" {
    const a = std.testing.allocator;

    {
        FakeOutageClock.set(10_000);
        const connect_steps = [_]OutageConnectStep{
            .{ .wait_ms = 15_000, .failure = "TransientNetwork", .delay_ms = 1_000, .max = 10, .backoff_advance_ms = 1_000 },
            .{ .wait_ms = 6_000, .failure = "TlsInitializationFailed", .delay_ms = 2_000, .max = 10, .backoff_advance_ms = 2_000 },
            .{ .wait_ms = 8_000 },
            .{ .wait_ms = 500 },
        };
        const stream_steps = [_]OutageStreamStep{
            .{ .wait_before_drop_ms = 8_000, .fail_error = error.StreamIncomplete },
            .{},
        };
        var prov = FakeOutageProvider.init(a, &connect_steps, &stream_steps);
        defer prov.deinit();

        var collector = FakeOutageCollector{
            .alloc = a,
            .registry = &prov.registry,
            .stream_backoff_advance_ms = 2_500,
        };
        defer collector.deinit();
        const be = collector.backend();

        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};

        const res = try cc.agent_loop.run(&conv, prov.provider(), defs, &perm, .{
            .max_turns = 1,
            .max_stream_turn_retries = 1,
            .stream_retry_backoff_ms = 5,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);

        try std.testing.expectEqual(@as(usize, 3), collector.retry_notices.items.len);
        try std.testing.expectEqual(@as(u64, 15_000), collector.retry_notices.items[0].outage_elapsed_ms);
        try std.testing.expectEqual(@as(u64, 22_000), collector.retry_notices.items[1].outage_elapsed_ms);
        try std.testing.expectEqual(@as(u64, 0), collector.retry_notices.items[2].outage_elapsed_ms);

        try std.testing.expectEqual(@as(usize, 3), collector.retry_attempts.items.len);
        try std.testing.expectEqual(@as(u64, 16_000), collector.retry_attempts.items[0].outage_elapsed_ms);
        try std.testing.expectEqual(@as(u64, 24_000), collector.retry_attempts.items[1].outage_elapsed_ms);
        try std.testing.expectEqual(@as(u64, 2_500), collector.retry_attempts.items[2].outage_elapsed_ms);

        var saw_15k = false;
        var saw_16k = false;
        var saw_22k = false;
        var saw_24k = false;
        var saw_32k_recovery = false;
        var saw_2500_drop = false;
        var saw_3000_clear = false;
        for (collector.wait_notices.items) |w| {
            if (w.active and w.kind == .@"unreachable" and w.outage_elapsed_ms == 15_000) saw_15k = true;
            if (w.active and w.kind == .@"unreachable" and w.outage_elapsed_ms == 16_000) saw_16k = true;
            if (w.active and w.kind == .@"unreachable" and w.outage_elapsed_ms == 22_000) saw_22k = true;
            if (w.active and w.kind == .@"unreachable" and w.outage_elapsed_ms == 24_000) saw_24k = true;
            if (!w.active and w.leave_recovery_note and w.outage_elapsed_ms == 32_000) saw_32k_recovery = true;
            if (w.active and w.kind == .connection_dropped and w.outage_elapsed_ms == 2_500) saw_2500_drop = true;
            if (!w.active and w.kind == .connection_dropped and !w.leave_recovery_note and w.outage_elapsed_ms == 3_000) saw_3000_clear = true;
        }
        try std.testing.expect(saw_15k);
        try std.testing.expect(saw_16k);
        try std.testing.expect(saw_22k);
        try std.testing.expect(saw_24k);
        try std.testing.expect(saw_32k_recovery);
        try std.testing.expect(saw_2500_drop);
        try std.testing.expect(saw_3000_clear);
    }

    {
        FakeOutageClock.set(100_000);
        const connect_steps = [_]OutageConnectStep{
            .{ .wait_ms = 17_000, .failure = "TransientNetwork", .delay_ms = 1_000, .max = 10, .backoff_advance_ms = 1_000 },
            .{ .wait_ms = 1_000, .failure = "RateLimited", .delay_ms = 2_000, .max = 10, .backoff_advance_ms = 2_000 },
            .{ .wait_ms = 1_000, .failure = "ServiceUnavailable", .delay_ms = 1_000, .max = 10, .backoff_advance_ms = 1_000 },
            .{ .wait_ms = 200 },
        };
        const stream_steps = [_]OutageStreamStep{.{}};
        var prov = FakeOutageProvider.init(a, &connect_steps, &stream_steps);
        defer prov.deinit();

        var collector = FakeOutageCollector{ .alloc = a, .registry = &prov.registry };
        defer collector.deinit();
        const be = collector.backend();

        var conv = cc.conversation.Conversation.init(a);
        defer conv.deinit();
        try conv.appendText(.user, "hi");
        var perm = cc.permission.createContext(.bypass_permissions, a);
        perm.no_interactive_prompt = true;
        const defs: []const cc.json_mod.ToolDefinition = &.{};

        const res = try cc.agent_loop.run(&conv, prov.provider(), defs, &perm, .{
            .max_turns = 1,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, a);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, res.stop_reason);

        try std.testing.expectEqual(@as(usize, 3), collector.retry_notices.items.len);
        try std.testing.expectEqual(@as(u64, 17_000), collector.retry_notices.items[0].outage_elapsed_ms);
        try std.testing.expectEqual(@as(u64, 0), collector.retry_notices.items[1].outage_elapsed_ms);
        try std.testing.expectEqual(@as(u64, 0), collector.retry_notices.items[2].outage_elapsed_ms);

        try std.testing.expectEqual(@as(usize, 3), collector.retry_attempts.items.len);
        try std.testing.expectEqual(@as(u64, 18_000), collector.retry_attempts.items[0].outage_elapsed_ms);
        try std.testing.expectEqual(@as(u64, 0), collector.retry_attempts.items[1].outage_elapsed_ms);
        try std.testing.expectEqual(@as(u64, 0), collector.retry_attempts.items[2].outage_elapsed_ms);

        var saw_wait_unreachable_17k = false;
        var saw_wait_unreachable_18k = false;
        var saw_wait_busy_rate_limit_zero = false;
        var saw_wait_busy_overloaded_zero = false;
        var saw_wait_clear_zero = false;
        for (collector.wait_notices.items) |w| {
            if (w.active and w.kind == .@"unreachable" and w.outage_elapsed_ms == 17_000) saw_wait_unreachable_17k = true;
            if (w.active and w.kind == .@"unreachable" and w.outage_elapsed_ms == 18_000) saw_wait_unreachable_18k = true;
            if (w.active and w.kind == .service_busy) {
                try std.testing.expectEqual(@as(u64, 0), w.outage_elapsed_ms);
                if (w.reason == .rate_limited) saw_wait_busy_rate_limit_zero = true;
                if (w.reason == .overloaded) saw_wait_busy_overloaded_zero = true;
            }
            if (!w.active) {
                saw_wait_clear_zero = true;
                try std.testing.expect(!w.leave_recovery_note);
                try std.testing.expectEqual(@as(u64, 0), w.outage_elapsed_ms);
            }
        }
        try std.testing.expect(saw_wait_unreachable_17k);
        try std.testing.expect(saw_wait_unreachable_18k);
        try std.testing.expect(saw_wait_busy_rate_limit_zero);
        try std.testing.expect(saw_wait_busy_overloaded_zero);
        try std.testing.expect(saw_wait_clear_zero);
    }
}
