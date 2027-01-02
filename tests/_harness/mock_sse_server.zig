//! Mock SSE server：起一个 127.0.0.1 监听、accept 一次、写 HTTP 200 + 固定 SSE body，关闭。
//!
//! 用途：
//!   L3 集成测试（http_stream_e2e_test 等）已用 — 发响应,不验证请求体。
//!   L2 组件测试（tests/README.md）— 用 lastRequest()/CapturedRequest 断言请求体字段贯穿。
//!
//! 设计：同步，在调用线程起个辅助 std.Thread 跑 accept 循环；调用方拿到 port 后连接它。
//! 本期最小可用——不支持多连接、不支持请求路由（所有请求返回同一 body）、不支持 keep-alive。
//!
//! socket 层走 `platform/net`(POSIX + Winsock 双后端,keystone 真机测过)——不要在这里
//! 裸调 std.c socket API:std.c 的 fd_t/sockaddr 在 Windows 类型不同,直接用会编不过。

const std = @import("std");
const net = @import("platform").net;
const psync = @import("platform").sync;

/// A log file private to one test capture: unique per process and capture (#472).
pub const LogFile = @import("log_capture.zig").LogFile;
pub const span_file = @import("span_file.zig");

pub const TlsFront = @import("tls_front.zig").TlsFront;
pub const Endpoint = @import("tls_front.zig").Endpoint;
pub const Transport = @import("tls_front.zig").Transport;
pub const TlsEnding = @import("tls_front.zig").Ending;
pub const TlsOptions = @import("tls_front.zig").Options;
pub const protocol_gateway = @import("protocol_gateway.zig");

/// 把路径里的反斜杠原地改成正斜杠,返回同一 slice。
///
/// L2 组件测试普遍用 `tmpDir` + `realPath` 取 fixture 根,再把它插进 JSON 工具输入的
/// 字符串字面量:`{"file_path":"<root>/x.txt", ...}`。realPath 在 Windows 上返回原生
/// 反斜杠路径(`D:\prj\...\tmp\abc`),其中 `\t`、`\p` 会被 JSON 解析成
/// 转义序列,file_path 于是指向一个不存在的路径:工具报 MissingFileChange、
/// FileTargetState 落到 unavailable,断言全线崩。
///
/// Windows 的文件 API 同样接受正斜杠,所以在取根处归一一次,下游每个插值点都不必各自
/// 转义。POSIX 上路径本就没有反斜杠,这个函数是**空操作**——它只改变 Windows 行为。
/// 同一条纪律见 packages/base/src/tools/test_tmp.zig 对 TEMP 的处理。
pub fn normalizeSlashes(s: []u8) []const u8 {
    for (s) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return s;
}

pub fn toolSearchSse(allocator: std.mem.Allocator, query: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_search\",\"name\":\"ToolSearch\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"query\\\":\\\"{s}\\\"}}\"}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{query});
}

pub const MockServer = struct {
    const DelayedBurst = struct {
        index: usize,
        prefix_bytes: usize,
        delay_ms: u32,
    };

    pub const MAX_CAPTURED_REQUESTS: usize = 32;
    // Component tests exercise bounded 30KB tool previews across several
    // turns. 64KB truncated the third HTTP request mid-body, making the mock
    // server close a valid client stream before it could test the breaker.
    pub const MAX_REQUEST_BYTES: usize = 512 * 1024;

    listen_sock: net.Socket,
    port: u16,
    thread: std.Thread,
    body: []const u8,
    /// 每个 SSE event（\n\n 分隔）之间的 sleep，用于模拟慢流
    chunk_delay_ms: u32 = 0,
    /// HTTP 状态行。默认 200 OK(走 chunked SSE)。非 200 时 sendResponse 发纯 body
    /// (application/json,非 chunked)——用于 Stage 6 HTTP 错误现场 L2(401/429/5xx)。
    status_line: []const u8 = "HTTP/1.1 200 OK",
    /// Raw header lines, each ending in CRLF. Tests use this for Retry-After wiring.
    extra_response_headers: []const u8 = "",
    /// A non-200 body goes out with `transfer-encoding: chunked`, this many
    /// bytes to a chunk (the last one shorter), each chunk in its own write.
    /// 0 = the whole body at once, with `content-length`.
    status_body_chunk_bytes: usize = 0,
    /// A non-200 body with `content-length` goes out in two writes this many ms
    /// apart, split after `status_body_split_at` bytes. 0 = one write.
    status_body_pause_ms: u32 = 0,
    status_body_split_at: usize = 0,
    /// 有序、不可变的请求账本。每条仅保留实际读取长度；borrowed accessor slice
    /// 在 stop() 前稳定。写入和读取均由 capture_mutex 建立可见性。
    captured_requests: [MAX_CAPTURED_REQUESTS]?[]u8 =
        .{null} ** MAX_CAPTURED_REQUESTS,
    captured_count: usize = 0,
    captured_overflowed: bool = false,
    capture_mutex: psync.Mutex = .{},
    /// cassette 模式:多轮 SSE bodies(每个连接回一条,按序)。null = 单 body 模式。
    cassette: ?[]const []const u8 = null,
    /// Optional status line paired with each cassette body. This lets protocol
    /// component tests exercise a non-2xx probe followed by successful exact
    /// requests against the same endpoint.
    cassette_status_lines: ?[]const []const u8 = null,
    /// cassette 当前轮游标(serveLoop 递增)。
    cassette_pos: usize = 0,
    reject_request: ?RejectRule = null,
    routes: []Route = &.{},
    /// 流中期截断:该 0-based 响应序号只发一半 SSE body 就断连(模拟正文流
    /// 中断,与 flaky 的建连期断相互独立)。null = 不截断。
    midstream_cut_index: ?usize = null,
    /// serveLoop 为当前连接算好的"本响应要截断"标记。
    current_response_cut: bool = false,
    /// 沉默模式:该 0-based 响应序号读完请求后**保持连接打开但不再发任何字节**,直到 stop()。
    /// `silent_prefix_bytes` = 0 → 连响应头都不发(收头阶段 stall);> 0 → 发响应头 + 正文前
    /// 这么多字节后沉默(正文阶段 stall)。模拟对端"连接活着、字节不来"的网关/代理故障——
    /// 与 flaky(断连)、midstream_cut(截断后断连)相互独立:那两种服务端会关连接,这种不会。
    silent_index: ?usize = null,
    silent_prefix_bytes: usize = 0,
    /// `silent_index` covers every response from it on, not that one only.
    silent_from: bool = false,
    /// 指定响应发完 prefix 后零字节等待,再正常发完余下正文。
    delayed_burst: ?DelayedBurst = null,
    /// 在飞的沉默连接持有线程数:每条沉默连接由独立线程握着(accept 循环不能被它堵住,否则
    /// 客户端重试的下一条连接永远等不到服务);stop() 等它们归零再释放 self。
    silent_holders: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// flaky 模式:前 N 个连接读完请求后直接 close 不写响应(模拟服务端建连阶段断连,
    /// 客户端 receiveHead 拿到 ConnectionClosing/EOF)。serveLoop 每断一次递减,归 0 后正常服务。
    flaky_close_remaining: usize = 0,
    /// Reset mid-upload: the first N connections are closed as soon as the
    /// request head has arrived, with the body still unread. Closing a socket
    /// that holds unread data sends RST, so a client still writing a large body
    /// fails in its send, not in `receiveHead` as with `flaky_close_remaining`.
    reset_upload_remaining: usize = 0,
    /// Connections reset by `reset_upload_remaining` so far.
    upload_resets: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Deterministic concurrency gate for tests that must hold a provider
    /// request in-flight without relying on wall-clock sleeps.
    gate_next_response: std.atomic.Value(bool) = .init(false),
    response_gate_entered: std.atomic.Value(bool) = .init(false),
    release_response_gate: std.atomic.Value(bool) = .init(false),
    /// `gateResponseAt`: the 0-based response held before any of its bytes
    /// are sent (maxInt = none).
    gate_response_index: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    /// Answer like DeepSeek (#467): a request that offers gzip in
    /// `Accept-Encoding` gets its 200 body gzip-compressed with
    /// `content-encoding: gzip`; any other request gets it as is.
    gzip_when_accepted: bool = false,
    /// gzip every 200 body, whatever the request offers: a server or
    /// gateway that ignores `Accept-Encoding` (#467).
    gzip_unasked: bool = false,
    /// Set by serveLoop: the 200 body being sent goes out gzip-encoded.
    current_response_gzip: bool = false,
    /// 200 responses sent gzip-encoded so far, each counted before its head.
    gzip_responses: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// 停机标志:stop() 先置位、再自连唤醒 accept。Windows 上 closesocket **不可靠唤醒**
    /// 已阻塞的 accept(实测 join 永挂,竞态:线程先进 accept 则挂);POSIX close 同样无保证。
    /// 自连是跨平台确定性唤醒;accept 线程醒来见标志立即退出。
    closing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn start(body: []const u8, chunk_delay_ms: u32) !*MockServer {
        return startWithStatus(body, chunk_delay_ms, "HTTP/1.1 200 OK");
    }

    /// 起 server 并指定 HTTP 状态行。status_line 非 "...200 OK" 时,sendResponse 发纯 body
    /// (application/json,非 chunked SSE),让客户端的错误分支读到 body。
    /// 用于 Stage 6 L2:`startWithStatus("{\"error\":...}", 0, "HTTP/1.1 401 Unauthorized")`。
    pub fn startWithStatus(body: []const u8, chunk_delay_ms: u32, status_line: []const u8) !*MockServer {
        const listener = try net.listenLoopback(0, 1);
        errdefer net.closeSocket(listener.sock);

        const self = try std.heap.page_allocator.create(MockServer);
        self.* = .{
            .listen_sock = listener.sock,
            .port = listener.port,
            .thread = undefined,
            .body = body,
            .chunk_delay_ms = chunk_delay_ms,
            .status_line = status_line,
        };
        self.thread = try std.Thread.spawn(.{}, serveOne, .{self});
        return self;
    }

    /// Repeating non-200 response with caller-supplied headers. Unlike startWithStatus (one
    /// connection), this accepts the retry wrapper's subsequent attempts.
    pub fn startRepeatingStatus(body: []const u8, status_line: []const u8, extra_headers: []const u8) !*MockServer {
        const listener = try net.listenLoopback(0, 16);
        errdefer net.closeSocket(listener.sock);

        const self = try std.heap.page_allocator.create(MockServer);
        self.* = .{
            .listen_sock = listener.sock,
            .port = listener.port,
            .thread = undefined,
            .body = body,
            .status_line = status_line,
            .extra_response_headers = extra_headers,
        };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    /// `startRepeatingStatus` whose body goes out chunked, `chunk_bytes` to a
    /// chunk: a provider or proxy that streams its error answer (#565).
    pub fn startRepeatingStatusChunked(body: []const u8, status_line: []const u8, chunk_bytes: usize) !*MockServer {
        if (chunk_bytes == 0) return error.InvalidChunkSize;
        const self = try startRepeatingStatus(body, status_line, "");
        self.status_body_chunk_bytes = chunk_bytes;
        return self;
    }

    /// `startRepeatingStatus` whose body, still with `content-length`, goes
    /// out in two writes `pause_ms` apart, split after `split_at` bytes: a body
    /// that reaches the client in more than one read (#565).
    pub fn startRepeatingStatusPaused(body: []const u8, status_line: []const u8, split_at: usize, pause_ms: u32) !*MockServer {
        if (split_at == 0 or split_at >= body.len or pause_ms == 0) return error.InvalidSplit;
        const self = try startRepeatingStatus(body, status_line, "");
        self.status_body_split_at = split_at;
        self.status_body_pause_ms = pause_ms;
        return self;
    }

    /// cassette 模式:多轮回放。每个进来的连接回 bodies[i](i 递增),耗尽后回最后一条。
    /// 用于 record/replay(Stage 7):agent loop 多轮 tool-use,每轮一个 HTTP 请求。
    /// backlog 设大些以容纳并发连接。bodies 借用 caller(server 存活期间必须有效)。
    pub fn startCassette(bodies: []const []const u8, chunk_delay_ms: u32) !*MockServer {
        if (bodies.len == 0) return error.EmptyCassette;
        const listener = try net.listenLoopback(0, 16);
        errdefer net.closeSocket(listener.sock);

        const self = try std.heap.page_allocator.create(MockServer);
        self.* = .{
            .listen_sock = listener.sock,
            .port = listener.port,
            .thread = undefined,
            .body = bodies[bodies.len - 1],
            .chunk_delay_ms = chunk_delay_ms,
            .cassette = bodies,
        };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    pub fn startHttpCassette(
        bodies: []const []const u8,
        status_lines: []const []const u8,
    ) !*MockServer {
        if (bodies.len == 0 or bodies.len != status_lines.len)
            return error.InvalidCassette;
        const self = try startCassette(bodies, 0);
        self.cassette_status_lines = status_lines;
        return self;
    }

    pub const RejectRule = struct {
        needle: []const u8,
        status_line: []const u8,
        body: []const u8,
    };

    pub fn startCassetteRejecting(bodies: []const []const u8, rule: RejectRule) !*MockServer {
        if (rule.needle.len == 0) return error.InvalidRejectRule;
        const self = try startCassette(bodies, 0);
        self.reject_request = rule;
        return self;
    }

    pub const Route = struct {
        needle: []const u8,
        bodies: []const []const u8,
        served: usize = 0,
    };

    pub fn startCassetteRouted(bodies: []const []const u8, routes: []Route) !*MockServer {
        for (routes) |route| if (route.needle.len == 0 or route.bodies.len == 0) return error.InvalidRoute;
        const self = try startCassette(bodies, 0);
        self.routes = routes;
        return self;
    }

    /// Cassette whose 200 bodies are gzip-encoded for any request that offers
    /// gzip, the way DeepSeek answers (#467). `gzipResponses` counts them.
    pub fn startCassetteGzipWhenAccepted(bodies: []const []const u8) !*MockServer {
        const self = try startCassette(bodies, 0);
        self.gzip_when_accepted = true;
        return self;
    }

    /// Cassette whose 200 bodies are gzip-encoded whatever the request
    /// offers (#467). `gzipResponses` counts them.
    pub fn startCassetteGzipUnasked(bodies: []const []const u8) !*MockServer {
        const self = try startCassette(bodies, 0);
        self.gzip_unasked = true;
        return self;
    }

    pub fn gzipResponses(self: *MockServer) u32 {
        return self.gzip_responses.load(.acquire);
    }

    /// flaky 模式:前 close_first_n 个连接读完请求后直接断开(不写响应),之后正常回 body。
    /// 用于测试网络瞬态错误重试:客户端前 N 次 receiveHead 失败、第 N+1 次成功。
    /// close_first_n 很大(如 99)= 永远断,测重试耗尽。body 借用 caller(server 存活期间有效)。
    /// cassette 多轮 + 指定响应序号流中期截断:响应 cut_index 只发一半正文
    /// 后断连,其余照常。用于测 turn 级 mid-stream 重试。
    pub fn startCassetteMidStreamCut(
        bodies: []const []const u8,
        cut_index: usize,
    ) !*MockServer {
        const self = try startCassette(bodies, 0);
        self.midstream_cut_index = cut_index;
        return self;
    }

    /// cassette 多轮 + 指定响应序号沉默(见 silent_index 字段注释)。
    pub fn startCassetteSilent(
        bodies: []const []const u8,
        silent_index: usize,
        silent_prefix_bytes: usize,
    ) !*MockServer {
        const self = try startCassette(bodies, 0);
        self.silent_index = silent_index;
        self.silent_prefix_bytes = silent_prefix_bytes;
        return self;
    }

    /// 同 `startCassetteSilent`,但非沉默响应按 `chunk_delay_ms` 逐事件滴流:先让客户端在
    /// 前面的响应里看到端点的保活节奏(ping 之间的真实间隔),再让 `silent_index` 那条连接在
    /// 发完 prefix 后死掉而不关(2026-10-24 半开连接)。沉默响应本身不受 chunk_delay 影响。
    pub fn startCassetteTrickleSilent(
        bodies: []const []const u8,
        chunk_delay_ms: u32,
        silent_index: usize,
        silent_prefix_bytes: usize,
    ) !*MockServer {
        const self = try startCassette(bodies, chunk_delay_ms);
        self.silent_index = silent_index;
        self.silent_prefix_bytes = silent_prefix_bytes;
        return self;
    }

    /// cassette 多轮 + 从 `first_silent` 起的每个响应都沉默(连响应头都不发):its requests
    /// arrive in any order (a session and its background job, say) and all of them stall.
    pub fn startCassetteSilentFrom(bodies: []const []const u8, first_silent: usize) !*MockServer {
        const self = try startCassette(bodies, 0);
        self.silent_index = first_silent;
        self.silent_from = true;
        return self;
    }

    /// cassette 多轮 + 指定响应先发 prefix,保持连接沉默 delay_ms 后突发剩余正文。
    pub fn startCassetteDelayedBurst(
        bodies: []const []const u8,
        delay_index: usize,
        delay_prefix_bytes: usize,
        delay_ms: u32,
    ) !*MockServer {
        const self = try startCassette(bodies, 0);
        self.delayed_burst = .{
            .index = delay_index,
            .prefix_bytes = delay_prefix_bytes,
            .delay_ms = delay_ms,
        };
        return self;
    }

    pub fn startFlaky(body: []const u8, close_first_n: usize) !*MockServer {
        const listener = try net.listenLoopback(0, 16);
        errdefer net.closeSocket(listener.sock);

        const self = try std.heap.page_allocator.create(MockServer);
        self.* = .{
            .listen_sock = listener.sock,
            .port = listener.port,
            .thread = undefined,
            .body = body,
            .flaky_close_remaining = close_first_n,
        };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    /// The first `reset_first_n` connections are reset while the client is
    /// still sending its body (see `reset_upload_remaining`); later ones are
    /// served `body`. A body that fits in the socket buffers is sent before
    /// the reset lands, so the requests meant to be reset must be large.
    pub fn startResetDuringUpload(body: []const u8, reset_first_n: usize) !*MockServer {
        const listener = try net.listenLoopback(0, 16);
        errdefer net.closeSocket(listener.sock);

        const self = try std.heap.page_allocator.create(MockServer);
        self.* = .{
            .listen_sock = listener.sock,
            .port = listener.port,
            .thread = undefined,
            .body = body,
            .reset_upload_remaining = reset_first_n,
        };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    pub fn uploadResets(self: *MockServer) u32 {
        return self.upload_resets.load(.acquire);
    }

    pub fn stop(self: *MockServer) void {
        // 停机三步:置 closing → **自连唤醒**可能阻塞在 accept 的服务线程 → 关 listen socket → join。
        // 只靠 closeSocket 唤醒阻塞中的 accept 在 Windows/POSIX 都无保证(Windows 实测竞态挂死),
        // 自连是跨平台确定性唤醒;线程醒来见 closing 标志立即退出。
        self.closing.store(true, .release);
        // 有限重试自连(review-2 F11):backlog 满等病态下单次 connect 可能失败,而 fallback
        // 的裸 closeSocket 恰是"不可靠唤醒"那条路——重试三次把确定性兜住;全失败仍走 close
        // (此时线程极大概率已不在 accept 上)。
        var wake_try: u8 = 0;
        while (wake_try < 3) : (wake_try += 1) {
            if (net.connectLoopback(self.port)) |wake| {
                net.closeSocket(wake);
                break;
            } else |_| {}
        }
        net.closeSocket(self.listen_sock);
        self.thread.join();
        // 沉默连接的持有线程看到 closing 后自行退出;等归零再释放 self(它们还在读 self.closing)。
        while (self.silent_holders.load(.acquire) != 0) psync.sleepMs(5);
        for (self.captured_requests[0..self.captured_count]) |maybe_raw| {
            if (maybe_raw) |raw| std.heap.page_allocator.free(raw);
        }
        std.heap.page_allocator.destroy(self);
    }

    /// 取最近一次收到的请求(raw HTTP)。返回的 slice 借用 self,server 存活期间有效。
    /// 调用前应确保 serveOne 已完成(即客户端已读完响应)。返回 null = 还没收到请求。
    pub fn lastRequest(self: *MockServer) ?CapturedRequest {
        self.capture_mutex.lock();
        defer self.capture_mutex.unlock();
        if (self.captured_count == 0) return null;
        const raw = self.captured_requests[self.captured_count - 1] orelse
            return null;
        return .{ .raw = raw };
    }

    pub fn requestCount(self: *MockServer) usize {
        self.capture_mutex.lock();
        defer self.capture_mutex.unlock();
        return self.captured_count;
    }

    pub fn requestAt(self: *MockServer, index: usize) ?CapturedRequest {
        self.capture_mutex.lock();
        defer self.capture_mutex.unlock();
        if (index >= self.captured_count) return null;
        const raw = self.captured_requests[index] orelse return null;
        return .{ .raw = raw };
    }

    pub fn gateNextResponse(self: *MockServer) void {
        self.release_response_gate.store(false, .release);
        self.response_gate_entered.store(false, .release);
        self.gate_next_response.store(true, .release);
    }

    /// Hold the response with this 0-based index after its request is
    /// captured and before any byte of the response is sent, whatever its
    /// status: the client is still waiting for the head. `gateNextResponse`
    /// instead holds the next 200 body after its head. Released, and waited
    /// for, the same way.
    pub fn gateResponseAt(self: *MockServer, index: usize) void {
        self.release_response_gate.store(false, .release);
        self.response_gate_entered.store(false, .release);
        self.gate_response_index.store(index, .release);
    }

    fn waitAtGate(self: *MockServer) void {
        self.response_gate_entered.store(true, .release);
        while (!self.release_response_gate.load(.acquire) and
            !self.closing.load(.acquire))
        {
            std.Thread.yield() catch {};
        }
        self.response_gate_entered.store(false, .release);
    }

    /// `waitUntilResponseGated` 的上限:服务线程要先 accept、读完请求才进闸门,满载 CI 上给足余量。
    const RESPONSE_GATE_WAIT_MS: i64 = 60_000;

    /// 等服务线程进入 `gateNextResponse` 设下的闸门。上限按 awake 时钟计,不按自旋次数:
    /// 一百万次 `Thread.yield()` 在空闲的 macOS 上只要 ~0.1 s,本核没有其它就绪线程时
    /// Windows 的 yield 也立即返回;服务线程还没读完请求就判超时(2026-09-27 PR #167 的
    /// Windows Gates:swarm_tools_test SW2 F6 在 0.67 s 时 ResponseGateTimeout)。
    pub fn waitUntilResponseGated(self: *MockServer) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
            .raw = .fromMilliseconds(RESPONSE_GATE_WAIT_MS),
            .clock = .awake,
        });
        while (!self.response_gate_entered.load(.acquire)) {
            if (std.Io.Clock.Timestamp.now(io, .awake).compare(.gte, deadline)) return error.ResponseGateTimeout;
            std.Thread.yield() catch {};
        }
    }

    pub fn releaseGatedResponse(self: *MockServer) void {
        self.release_response_gate.store(true, .release);
    }

    pub fn captureOverflowed(self: *MockServer) bool {
        self.capture_mutex.lock();
        defer self.capture_mutex.unlock();
        return self.captured_overflowed;
    }

    /// 返回形如 "http://127.0.0.1:<port>/v1/messages" 的 URL（allocator-owned）
    pub fn urlOwned(self: *const MockServer, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1/messages", .{self.port});
    }

    fn serveOne(self: *MockServer) void {
        const conn = net.acceptConn(self.listen_sock) orelse return;
        defer net.closeSocket(conn);
        if (self.closing.load(.acquire)) return; // stop() 的自连唤醒,不是真请求

        // 读完整请求(headers + body)到临时缓冲，再按实际长度写入账本。
        // 算法:recv 直到看见 \r\n\r\n,然后根据 Content-Length 读余下 body。
        const cap: usize = MAX_REQUEST_BYTES;
        const buf = std.heap.page_allocator.alloc(u8, cap) catch {
            sendResponse(conn, self);
            return;
        };

        const total = readRequest(conn, buf);
        self.captureRequest(buf[0..total]);
        std.heap.page_allocator.free(buf);

        sendResponse(conn, self);
    }

    /// cassette 多轮:循环 accept,每个连接读请求 + 回 cassette[pos](pos 递增,
    /// 耗尽用最后一条)。listen_sock 关闭时 accept 失败,循环退出。
    fn serveLoop(self: *MockServer) void {
        while (true) {
            const conn = net.acceptConn(self.listen_sock) orelse return; // listen_sock 已关闭(stop)
            if (self.closing.load(.acquire)) {
                net.closeSocket(conn); // stop() 的自连唤醒,不是真请求
                return;
            }
            if (self.reset_upload_remaining > 0) {
                self.reset_upload_remaining -= 1;
                readHead(conn);
                // Counted before the reset: the client can see its failure and
                // read the count before this thread runs again.
                _ = self.upload_resets.fetchAdd(1, .release);
                net.closeSocket(conn);
                continue;
            }
            // 选本轮 body
            const bodies = self.cassette orelse &[_][]const u8{self.body};
            const idx = @min(self.cassette_pos, bodies.len - 1);
            self.body = bodies[idx];
            if (self.cassette_status_lines) |status_lines|
                self.status_line = status_lines[@min(self.cassette_pos, status_lines.len - 1)];
            const response_index = self.cassette_pos;
            self.cassette_pos += 1;
            self.current_response_cut = if (self.midstream_cut_index) |cut|
                response_index == cut
            else
                false;

            // 读请求(同 serveOne)
            const cap: usize = MAX_REQUEST_BYTES;
            const buf = std.heap.page_allocator.alloc(u8, cap) catch {
                sendResponse(conn, self);
                net.closeSocket(conn);
                continue;
            };
            const total = readRequest(conn, buf);
            self.captureRequest(buf[0..total]);
            self.current_response_gzip = self.gzip_unasked or (self.gzip_when_accepted and offersGzip(buf[0..total]));
            if (self.reject_request) |rule| {
                if (std.mem.indexOf(u8, buf[0..total], rule.needle) != null) {
                    self.cassette_pos -= 1;
                    self.body = rule.body;
                    self.status_line = rule.status_line;
                } else if (self.cassette_status_lines == null) {
                    self.status_line = "HTTP/1.1 200 OK";
                }
            }
            for (self.routes) |*route| if (std.mem.indexOf(u8, buf[0..total], route.needle) != null) {
                self.cassette_pos -= 1;
                self.body = route.bodies[@min(route.served, route.bodies.len - 1)];
                route.served += 1;
                break;
            };
            std.heap.page_allocator.free(buf);

            if (self.gate_response_index.load(.acquire) == response_index) {
                self.gate_response_index.store(std.math.maxInt(usize), .release);
                self.waitAtGate();
            }

            // flaky:前 N 个连接读完请求后直接断开(不写响应)→ 客户端 receiveHead 失败。
            if (self.flaky_close_remaining > 0) {
                self.flaky_close_remaining -= 1;
                net.closeSocket(conn);
                continue;
            }

            // 沉默:交给持有线程(发 prefix 后什么都不做,连接一直开着到 stop()),accept 循环继续。
            if (self.silent_index) |silent| if (response_index == silent or (self.silent_from and response_index > silent)) {
                _ = self.silent_holders.fetchAdd(1, .acq_rel);
                const holder = std.Thread.spawn(.{}, holdSilent, .{ conn, self }) catch {
                    _ = self.silent_holders.fetchSub(1, .acq_rel);
                    net.closeSocket(conn);
                    continue;
                };
                holder.detach();
                continue;
            };

            if (self.delayed_burst) |delay| if (response_index == delay.index) {
                sendResponseWithDelay(conn, self, delay);
                net.closeSocket(conn);
                continue;
            };

            sendResponse(conn, self);
            net.closeSocket(conn);
        }
    }

    /// 沉默模式的连接处理(独立线程):可选地发响应头 + 正文前 prefix 字节,然后保持连接直到
    /// stop()。客户端那边应由自己的空闲监视把连接 shutdown;这里绝不主动关(那是另一种故障)。
    fn holdSilent(conn: net.Socket, self: *MockServer) void {
        defer {
            net.closeSocket(conn);
            _ = self.silent_holders.fetchSub(1, .acq_rel);
        }
        if (self.silent_prefix_bytes > 0) {
            const header =
                "HTTP/1.1 200 OK\r\n" ++
                "content-type: text/event-stream\r\n" ++
                "cache-control: no-cache\r\n" ++
                "transfer-encoding: chunked\r\n" ++
                "connection: close\r\n";
            sendAll(conn, header);
            sendAll(conn, self.extra_response_headers);
            sendAll(conn, "\r\n");
            const prefix = self.body[0..@min(self.silent_prefix_bytes, self.body.len)];
            if (prefix.len > 0) writeChunk(conn, prefix);
        }
        while (!self.closing.load(.acquire)) psync.sleepMs(20);
    }

    fn captureRequest(self: *MockServer, raw: []const u8) void {
        const owned = std.heap.page_allocator.dupe(u8, raw) catch {
            self.capture_mutex.lock();
            defer self.capture_mutex.unlock();
            self.captured_overflowed = true;
            return;
        };
        self.capture_mutex.lock();
        defer self.capture_mutex.unlock();
        if (self.captured_count == MAX_CAPTURED_REQUESTS) {
            self.captured_overflowed = true;
            std.heap.page_allocator.free(owned);
            return;
        }
        self.captured_requests[self.captured_count] = owned;
        self.captured_count += 1;
    }

    /// Read up to the end of the request head and no further.
    fn readHead(conn: net.Socket) void {
        var head: [64 * 1024]u8 = undefined;
        var total: usize = 0;
        while (total < head.len) {
            const n = net.recv(conn, head[total..]);
            if (n <= 0) return;
            total += @intCast(n);
            if (std.mem.indexOf(u8, head[0..total], "\r\n\r\n") != null) return;
        }
    }

    /// 读一个完整 HTTP 请求(headers + Content-Length body)进 buf,返回读到的总字节数。
    /// serveOne/serveLoop 原本各自一份,收敛成一份。
    fn readRequest(conn: net.Socket, buf: []u8) usize {
        const cap = buf.len;
        var total: usize = 0;
        var headers_end: ?usize = null;
        var content_length: usize = 0;
        while (total < cap and headers_end == null) {
            const n = net.recv(conn, buf[total..]);
            if (n <= 0) break;
            total += @intCast(n);
            if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n")) |i| {
                headers_end = i + 4;
                content_length = parseContentLength(buf[0..i]);
            }
        }
        if (headers_end) |he| {
            while (total < cap and (total - he) < content_length) {
                const need = content_length - (total - he);
                const want = @min(need, cap - total);
                if (want == 0) break;
                const n = net.recv(conn, buf[total..][0..want]);
                if (n <= 0) break;
                total += @intCast(n);
            }
            var unread = content_length -| (total - he);
            var discard: [64 * 1024]u8 = undefined;
            while (unread > 0) {
                const n = net.recv(conn, discard[0..@min(unread, discard.len)]);
                if (n <= 0) break;
                unread -= @intCast(n);
            }
        }
        return total;
    }

    fn sendResponse(conn: net.Socket, self: *MockServer) void {
        sendResponseWithDelay(conn, self, null);
    }

    fn sendResponseWithDelay(conn: net.Socket, self: *MockServer, delayed_burst: ?DelayedBurst) void {
        // 非 200:发纯 body(application/json,Content-Length),不走 chunked SSE。
        // 让客户端的 HTTP 错误分支(logErrorBody)能读到 body。
        if (std.mem.indexOf(u8, self.status_line, "200") == null) {
            if (self.status_body_chunk_bytes > 0) {
                sendStatusChunked(conn, self);
                return;
            }
            var hdr_buf: [256]u8 = undefined;
            const hdr = std.fmt.bufPrint(&hdr_buf, "{s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n", .{ self.status_line, self.body.len }) catch return;
            sendAll(conn, hdr);
            sendAll(conn, self.extra_response_headers);
            sendAll(conn, "\r\n");
            if (self.status_body_pause_ms > 0) {
                sendAll(conn, self.body[0..self.status_body_split_at]);
                psync.sleepMs(self.status_body_pause_ms);
                sendAll(conn, self.body[self.status_body_split_at..]);
                return;
            }
            sendAll(conn, self.body);
            return;
        }

        const header =
            "HTTP/1.1 200 OK\r\n" ++
            "content-type: text/event-stream\r\n" ++
            "cache-control: no-cache\r\n" ++
            "transfer-encoding: chunked\r\n" ++
            "connection: close\r\n";
        if (self.current_response_gzip) {
            sendGzipResponse(conn, self, header);
            return;
        }
        sendAll(conn, header);
        sendAll(conn, self.extra_response_headers);
        sendAll(conn, "\r\n");

        if (self.gate_next_response.swap(false, .acq_rel)) self.waitAtGate();

        const effective_body = if (self.current_response_cut)
            self.body[0 .. self.body.len / 2]
        else
            self.body;
        var cursor: usize = 0;
        if (delayed_burst) |delay| {
            cursor = @min(delay.prefix_bytes, effective_body.len);
            if (cursor > 0) writeChunk(conn, effective_body[0..cursor]);
            var remaining_ms = delay.delay_ms;
            // 不发 ping/comment/终止 chunk;每 ≤20ms 检查停机,stop() 不必等完整 delay。
            while (!self.closing.load(.acquire) and remaining_ms > 0) {
                const slice_ms = @min(remaining_ms, 20);
                psync.sleepMs(slice_ms);
                remaining_ms -= slice_ms;
            }
            if (self.closing.load(.acquire)) return;
        }
        while (cursor < effective_body.len) {
            const end = std.mem.indexOfPos(u8, effective_body, cursor, "\n\n") orelse effective_body.len;
            const chunk_end = @min(end + 2, effective_body.len);
            const chunk = effective_body[cursor..chunk_end];
            // 写失败 = 客户端已挂断(如空闲监视判 stall 后关了连接):余下的事件没人收,不再按
            // chunk_delay 睡完。cassette 串行服务,客户端的重试连接正排在这一条后面。
            if (!tryWriteChunk(conn, chunk)) return;
            cursor = chunk_end;
            if (self.chunk_delay_ms > 0) {
                psync.sleepMs(self.chunk_delay_ms);
            }
        }
        if (self.current_response_cut) return; // 不发终止 chunk:模拟正文流中断
        sendAll(conn, "0\r\n\r\n");
    }

    /// Whether the request head names gzip in an `Accept-Encoding` header.
    fn offersGzip(raw: []const u8) bool {
        const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse raw.len;
        var lines = std.mem.splitSequence(u8, raw[0..head_end], "\r\n");
        _ = lines.next(); // request line
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "accept-encoding")) continue;
            var codings = std.mem.splitScalar(u8, line[colon + 1 ..], ',');
            while (codings.next()) |coding| {
                const name = std.mem.trim(u8, coding, " \t");
                const bare = name[0 .. std.mem.indexOfScalar(u8, name, ';') orelse name.len];
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, bare, " \t"), "gzip")) return true;
            }
        }
        return false;
    }

    /// The whole body, gzip-compressed, in one chunk after a
    /// `content-encoding: gzip` head. A body the harness cannot compress is
    /// not sent at all, so the client sees an empty stream rather than a
    /// plain one under a gzip label.
    fn sendGzipResponse(conn: net.Socket, self: *MockServer, header: []const u8) void {
        const gpa = std.heap.page_allocator;
        var out = std.Io.Writer.Allocating.initCapacity(gpa, 64) catch return;
        defer out.deinit();
        const window = gpa.alloc(u8, std.compress.flate.max_window_len) catch return;
        defer gpa.free(window);
        var compress = std.compress.flate.Compress.init(&out.writer, window, .gzip, .default) catch return;
        compress.writer.writeAll(self.body) catch return;
        compress.finish() catch return;

        // Counted before the head: a client that refuses the coding fails on
        // the head and can read the count before this thread runs again.
        _ = self.gzip_responses.fetchAdd(1, .release);
        sendAll(conn, header);
        sendAll(conn, "content-encoding: gzip\r\n");
        sendAll(conn, self.extra_response_headers);
        sendAll(conn, "\r\n");
        if (!tryWriteChunk(conn, out.written())) return;
        sendAll(conn, "0\r\n\r\n");
    }

    /// A non-200 answer whose body goes out chunked, `status_body_chunk_bytes`
    /// to a chunk, then the terminating chunk.
    fn sendStatusChunked(conn: net.Socket, self: *MockServer) void {
        var hdr_buf: [256]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "{s}\r\ncontent-type: application/json\r\ntransfer-encoding: chunked\r\nconnection: close\r\n", .{self.status_line}) catch return;
        sendAll(conn, hdr);
        sendAll(conn, self.extra_response_headers);
        sendAll(conn, "\r\n");
        var cursor: usize = 0;
        while (cursor < self.body.len) {
            const end = @min(cursor + self.status_body_chunk_bytes, self.body.len);
            if (!tryWriteChunk(conn, self.body[cursor..end])) return;
            cursor = end;
        }
        sendAll(conn, "0\r\n\r\n");
    }

    fn writeChunk(conn: net.Socket, bytes: []const u8) void {
        _ = tryWriteChunk(conn, bytes);
    }

    /// writeChunk that says whether all of it was sent: false once the client has hung up.
    fn tryWriteChunk(conn: net.Socket, bytes: []const u8) bool {
        var hex_buf: [32]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hex_buf, "{x}\r\n", .{bytes.len}) catch return false;
        return trySendAll(conn, hdr) and trySendAll(conn, bytes) and trySendAll(conn, "\r\n");
    }

    fn parseContentLength(headers: []const u8) usize {
        const targets = [_][]const u8{ "Content-Length:", "content-length:", "CONTENT-LENGTH:" };
        for (targets) |t| {
            if (std.mem.indexOf(u8, headers, t)) |idx| {
                var p = idx + t.len;
                while (p < headers.len and (headers[p] == ' ' or headers[p] == '\t')) : (p += 1) {}
                var e = p;
                while (e < headers.len and headers[e] >= '0' and headers[e] <= '9') : (e += 1) {}
                if (e > p) return std.fmt.parseInt(usize, headers[p..e], 10) catch 0;
            }
        }
        return 0;
    }
};

/// A server behind a proxy that loses the end of an answer when the server
/// closes the connection right after it (#573).
///
/// A request whose head asks for `connection: close` is answered the way such
/// a server and proxy answered it: `body` goes out up to `cut_at` bytes,
/// inside a chunk (or under a `content-length`) that announced all of it, and
/// the connection is closed. Any other request gets all of `body`, and the
/// connection then stays open, as a server that keeps connections alive leaves
/// it, until the client closes it or `HOLD_MS` passes. A request that arrives
/// on a connection that already answered one is answered too and counted as
/// reuse. One connection is served at a time.
pub const LossyProxy = struct {
    pub const Framing = enum {
        /// `transfer-encoding: chunked`, the whole body in one chunk.
        chunked,
        content_length,
        /// No length and no body (a 204).
        none,
    };

    pub const Options = struct {
        status_line: []const u8 = "HTTP/1.1 200 OK",
        content_type: []const u8 = "text/event-stream",
        framing: Framing = .chunked,
        /// Bytes of `body` a cut answer carries; null = no answer is cut.
        cut_at: ?usize = null,
        /// Cut every answer, whatever its request asked for: a stream cut
        /// short is incomplete however the connection was meant to end.
        cut_always: bool = false,
    };

    pub const MAX_REQUESTS: usize = 16;
    /// How long a connection is held open after an answer sent whole.
    pub const HOLD_MS: i64 = 5_000;

    const CloseResult = error{ IncompleteResponse, FramingWriteFailed, ReadFailed, HoldExpired, ProxyStopped }!i64;

    listen_sock: net.Socket,
    port: u16,
    thread: std.Thread,
    body: []const u8,
    options: Options,
    closing: std.atomic.Value(bool) = .init(false),
    mutex: psync.Mutex = .{},
    requests: [MAX_REQUESTS][]u8 = undefined,
    request_count: usize = 0,
    accepted: usize = 0,
    reused: usize = 0,
    cut: usize = 0,
    close_results: [MAX_REQUESTS]CloseResult = undefined,
    close_count: usize = 0,

    pub fn start(body: []const u8, options: Options) !*LossyProxy {
        if (options.cut_at) |at| std.debug.assert(at < body.len);
        const listener = try net.listenLoopback(0, 16);
        errdefer net.closeSocket(listener.sock);
        const self = try std.heap.page_allocator.create(LossyProxy);
        errdefer std.heap.page_allocator.destroy(self);
        self.* = .{
            .listen_sock = listener.sock,
            .port = listener.port,
            .thread = undefined,
            .body = body,
            .options = options,
        };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    /// Stops the server (as `MockServer.stop`: the flag, a self-connect to
    /// wake `accept`, then join) and frees it.
    pub fn stop(self: *LossyProxy) void {
        self.closing.store(true, .release);
        var wake_try: u8 = 0;
        while (wake_try < 3) : (wake_try += 1) {
            if (net.connectLoopback(self.port)) |wake| {
                net.closeSocket(wake);
                break;
            } else |_| {}
        }
        net.closeSocket(self.listen_sock);
        self.thread.join();
        for (self.requests[0..self.request_count]) |raw| std.heap.page_allocator.free(raw);
        std.heap.page_allocator.destroy(self);
    }

    /// "http://127.0.0.1:<port>/v1/messages" (allocator-owned), as `MockServer.urlOwned`.
    pub fn urlOwned(self: *const LossyProxy, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1/messages", .{self.port});
    }

    pub fn requestCount(self: *LossyProxy) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.request_count;
    }

    /// A request as received (head and body), borrowed until `stop`.
    pub fn requestAt(self: *LossyProxy, index: usize) ?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (index >= self.request_count) return null;
        return self.requests[index];
    }

    /// TCP connections accepted.
    pub fn acceptedCount(self: *LossyProxy) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.accepted;
    }

    /// Requests that arrived on a connection that had answered one already.
    pub fn reusedCount(self: *LossyProxy) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.reused;
    }

    /// Answers sent cut.
    pub fn cutCount(self: *LossyProxy) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.cut;
    }

    pub fn closeLatencyMs(self: *LossyProxy, index: usize) !i64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (index >= self.close_count) return error.NoCloseRecorded;
        return self.close_results[index];
    }

    pub fn waitForCloses(self: *LossyProxy, n: usize, timeout_ms: i64) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        const begun = std.Io.Timestamp.now(io, .awake);
        while (true) {
            self.mutex.lock();
            const have = self.close_count;
            self.mutex.unlock();
            if (have >= n) return true;
            if (begun.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() >= timeout_ms) return false;
            psync.sleepMs(5);
        }
    }

    /// The `connection` header lines of a request head; with `option`, only
    /// those that name it (`close`, `keep-alive`), whatever its case.
    pub fn connectionHeaders(raw: []const u8, option: ?[]const u8) usize {
        const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse raw.len;
        var lines = std.mem.splitSequence(u8, raw[0..head_end], "\r\n");
        _ = lines.next(); // request line
        var count: usize = 0;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "connection")) continue;
            const wanted = option orelse {
                count += 1;
                continue;
            };
            var named = std.mem.splitScalar(u8, line[colon + 1 ..], ',');
            while (named.next()) |name| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, name, " \t"), wanted)) {
                    count += 1;
                    break;
                }
            }
        }
        return count;
    }

    fn serve(self: *LossyProxy) void {
        const buf = std.heap.page_allocator.alloc(u8, MockServer.MAX_REQUEST_BYTES) catch return;
        defer std.heap.page_allocator.free(buf);
        while (true) {
            const conn = net.acceptConn(self.listen_sock) orelse return;
            if (self.closing.load(.acquire)) {
                net.closeSocket(conn);
                return;
            }
            self.mutex.lock();
            self.accepted += 1;
            self.mutex.unlock();
            self.serveConnection(conn, buf);
            net.closeSocket(conn);
        }
    }

    fn serveConnection(self: *LossyProxy, conn: net.Socket, buf: []u8) void {
        var have: usize = 0;
        var answered: usize = 0;
        while (true) {
            const total = readRequestFrom(conn, buf, have);
            if (total == 0) return;
            const raw = buf[0..total];
            self.capture(raw, answered > 0);
            const asks_close = connectionHeaders(raw, "close") > 0;
            if (self.options.cut_at) |cut_at| if (asks_close or self.options.cut_always) {
                self.mutex.lock();
                self.cut += 1;
                self.mutex.unlock();
                // The proxy passed the server's close on before the last bytes.
                _ = self.sendPayload(conn, cut_at, true);
                return;
            };
            if (!self.sendPayload(conn, self.body.len, asks_close)) {
                if (!asks_close) self.noteClose(error.IncompleteResponse);
                return;
            }
            answered += 1;
            switch (self.finishAnswer(conn, buf, asks_close)) {
                .closed => return,
                .next_request => |n| have = n,
            }
        }
    }

    const Hold = union(enum) { closed, next_request: usize };

    fn finishAnswer(self: *LossyProxy, conn: net.Socket, buf: []u8, asks_close: bool) Hold {
        const io = std.Io.Threaded.global_single_threaded.io();
        const sent = std.Io.Timestamp.now(io, .awake);
        if (self.options.framing == .chunked) {
            const end = if (self.body.len > 0) "\r\n0\r\n\r\n" else "0\r\n\r\n";
            writeAll(conn, end) catch |err| {
                if (!asks_close) self.noteClose(switch (err) {
                    error.PeerClosed => sent.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds(),
                    error.WriteFailed => error.FramingWriteFailed,
                });
                return .closed;
            };
        }
        if (asks_close) return .closed;
        while (!self.closing.load(.acquire)) {
            const waited = sent.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
            if (waited >= HOLD_MS) {
                self.noteClose(error.HoldExpired);
                return .closed;
            }
            if (!net.pollReadable(conn, 20)) continue;
            const n = net.recv(conn, buf);
            if (n > 0) return .{ .next_request = @intCast(n) };
            if (n < 0) switch (net.lastSocketFailure()) {
                .interrupted => continue,
                .peer_closed => {},
                .other => {
                    self.noteClose(error.ReadFailed);
                    return .closed;
                },
            };
            self.noteClose(sent.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds());
            return .closed;
        }
        self.noteClose(error.ProxyStopped);
        return .closed;
    }

    fn noteClose(self: *LossyProxy, result: CloseResult) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.close_count == MAX_REQUESTS) return;
        self.close_results[self.close_count] = result;
        self.close_count += 1;
    }

    fn capture(self: *LossyProxy, raw: []const u8, on_used_connection: bool) void {
        const owned = std.heap.page_allocator.dupe(u8, raw) catch return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (on_used_connection) self.reused += 1;
        if (self.request_count == MAX_REQUESTS) {
            std.heap.page_allocator.free(owned);
            return;
        }
        self.requests[self.request_count] = owned;
        self.request_count += 1;
    }

    fn sendPayload(self: *LossyProxy, conn: net.Socket, sent: usize, closes: bool) bool {
        const connection = if (closes) "connection: close\r\n" else "";
        var head_buf: [512]u8 = undefined;
        const head = switch (self.options.framing) {
            .chunked => std.fmt.bufPrint(&head_buf, "{s}\r\ncontent-type: {s}\r\ntransfer-encoding: chunked\r\n{s}\r\n", .{ self.options.status_line, self.options.content_type, connection }),
            .content_length => std.fmt.bufPrint(&head_buf, "{s}\r\ncontent-type: {s}\r\ncontent-length: {d}\r\n{s}\r\n", .{ self.options.status_line, self.options.content_type, self.body.len, connection }),
            .none => std.fmt.bufPrint(&head_buf, "{s}\r\n{s}\r\n", .{ self.options.status_line, connection }),
        } catch return false;
        if (!trySendAll(conn, head)) return false;
        if (self.options.framing == .none) return true;
        if (self.options.framing == .chunked and self.body.len > 0) {
            var size_buf: [32]u8 = undefined;
            const size = std.fmt.bufPrint(&size_buf, "{x}\r\n", .{self.body.len}) catch return false;
            if (!trySendAll(conn, size)) return false;
        }
        return trySendAll(conn, self.body[0..sent]);
    }

    /// Reads one request (head, then a `content-length` body) into `buf`,
    /// whose first `have` bytes were read already. 0 = the client closed
    /// before a whole head.
    fn readRequestFrom(conn: net.Socket, buf: []u8, have: usize) usize {
        var total = have;
        const head_end = while (true) {
            if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n")) |i| break i + 4;
            if (total == buf.len) return 0;
            const n = net.recv(conn, buf[total..]);
            if (n <= 0) return 0;
            total += @intCast(n);
        };
        const length = MockServer.parseContentLength(buf[0 .. head_end - 4]);
        const end = @min(buf.len, head_end + length);
        while (total < end) {
            const n = net.recv(conn, buf[total..end]);
            if (n <= 0) break;
            total += @intCast(n);
        }
        return total;
    }
};

test "LossyProxy #625 records a disconnect during the terminating chunk" {
    const listener = try net.listenLoopback(0, 1);
    defer net.closeSocket(listener.sock);
    var proxy: LossyProxy = .{
        .listen_sock = listener.sock,
        .port = listener.port,
        .thread = undefined,
        .body = "data: [DONE]\n\n",
        .options = .{},
    };
    const client = try net.connectLoopback(listener.port);
    const conn = net.acceptConn(listener.sock) orelse {
        net.closeSocket(client);
        return error.AcceptFailed;
    };
    defer net.closeSocket(conn);
    {
        defer net.closeSocket(client);
        try std.testing.expect(proxy.sendPayload(conn, proxy.body.len, false));
        try readTestResponseThrough(client, "data: [DONE]\n");
        try std.testing.expect(net.pollReadable(client, 1000));
    }
    try std.testing.expect(net.pollReadable(conn, 1000));
    var buf: [128]u8 = undefined;
    try std.testing.expect(proxy.finishAnswer(conn, &buf, false) == .closed);
    try std.testing.expect(try proxy.closeLatencyMs(0) < 2000);
    try std.testing.expectError(error.NoCloseRecorded, proxy.closeLatencyMs(1));
}

test "LossyProxy #625 reports an expired hold when the client keeps its connection open" {
    var proxy = try LossyProxy.start("answer", .{});
    defer proxy.stop();
    const client = try net.connectLoopback(proxy.port);
    defer net.closeSocket(client);
    try writeAll(client, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try readTestResponseThrough(client, "6\r\nanswer\r\n0\r\n\r\n");
    try std.testing.expect(proxy.waitForCloses(1, 2 * LossyProxy.HOLD_MS));
    try std.testing.expectError(error.HoldExpired, proxy.closeLatencyMs(0));
}

fn readTestResponseThrough(client: net.Socket, suffix: []const u8) !void {
    net.setRecvTimeoutMs(client, 4000);
    var response: [256]u8 = undefined;
    for (0..response.len) |i| {
        if (net.recv(client, response[i..][0..1]) != 1) return error.IncompleteResponse;
        if (std.mem.endsWith(u8, response[0 .. i + 1], suffix)) return;
    }
    return error.ResponseTooLong;
}

/// 发完整 buffer(send 可能部分写,循环补齐)。失败(对端断开)静默返回——mock 语境
/// 下客户端提前断开是合法场景;只有逐事件滴流的循环要知道(trySendAll),好不再睡完余下的事件。
fn sendAll(conn: net.Socket, bytes: []const u8) void {
    _ = trySendAll(conn, bytes);
}

/// sendAll that says whether all of `bytes` was sent.
fn trySendAll(conn: net.Socket, bytes: []const u8) bool {
    writeAll(conn, bytes) catch return false;
    return true;
}

fn writeAll(conn: net.Socket, bytes: []const u8) error{ PeerClosed, WriteFailed }!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = net.send(conn, bytes[off..]);
        if (n < 0) switch (net.lastSocketFailure()) {
            .interrupted => continue,
            .peer_closed => return error.PeerClosed,
            .other => return error.WriteFailed,
        };
        if (n == 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

/// 测试客户端:连 127.0.0.1:port,发 raw bytes,读响应直到 until 出现(null = 读到对端关闭)。
/// 返回 allocator-owned 响应字节。recv 设 5s 超时,server 不 close 也不会挂死测试。
/// auth_test / web_ui_test / 本文件自测共用——不要在测试里再手写裸 socket 客户端。
pub fn clientRoundtrip(a: std.mem.Allocator, port: u16, raw: []const u8, until: ?[]const u8) ![]u8 {
    const conn = net.connectLoopback(port) catch return error.ConnectFailed;
    defer net.closeSocket(conn);
    net.setRecvTimeoutMs(conn, 5000);

    var pos: usize = 0;
    while (pos < raw.len) {
        const n = net.send(conn, raw[pos..]);
        if (n <= 0) return error.WriteFailed;
        pos += @intCast(n);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = net.recv(conn, &chunk);
        if (n <= 0) break;
        try out.appendSlice(a, chunk[0..@intCast(n)]);
        if (until) |u| {
            if (std.mem.indexOf(u8, out.items, u) != null) break;
        }
    }
    return out.toOwnedSlice(a);
}

/// 捕获到的 HTTP 请求(raw bytes,含 headers + body)。
pub const CapturedRequest = struct {
    /// 整段 HTTP 请求(borrowed from MockServer)。
    raw: []const u8,

    /// 提取 body(headers 后的 "\r\n\r\n" 之后)。返回 borrowed slice。
    pub fn body(self: *const CapturedRequest) []const u8 {
        const sep = "\r\n\r\n";
        const idx = std.mem.indexOf(u8, self.raw, sep) orelse return "";
        return self.raw[idx + sep.len ..];
    }

    /// 简易顶层 JSON 字段提取:body 必须是 `{...}`,key 必须在顶层。
    /// 仅供 L2 测试断言用,不是通用 JSON parser。返回 borrowed slice(包含引号 / 数字 / 布尔)。
    /// 找不到返 null。
    pub fn jsonField(self: *const CapturedRequest, key: []const u8) ?[]const u8 {
        const b = self.body();
        var pat_buf: [128]u8 = undefined;
        if (key.len + 4 > pat_buf.len) return null;
        pat_buf[0] = '"';
        @memcpy(pat_buf[1..][0..key.len], key);
        pat_buf[1 + key.len] = '"';
        pat_buf[2 + key.len] = ':';
        const pat = pat_buf[0 .. 3 + key.len];
        const idx = std.mem.indexOf(u8, b, pat) orelse return null;
        var p = idx + pat.len;
        while (p < b.len and (b[p] == ' ' or b[p] == '\t')) : (p += 1) {}
        if (p >= b.len) return null;
        const start = p;
        const c = b[p];
        if (c == '"') {
            p += 1;
            while (p < b.len) : (p += 1) {
                if (b[p] == '\\') {
                    p += 1;
                    continue;
                }
                if (b[p] == '"') {
                    p += 1;
                    break;
                }
            }
            return b[start..p];
        }
        if (c == '{' or c == '[') {
            const open = c;
            const close: u8 = if (c == '{') '}' else ']';
            var depth: usize = 1;
            p += 1;
            var in_str = false;
            while (p < b.len) : (p += 1) {
                const ch = b[p];
                if (in_str) {
                    if (ch == '\\') {
                        p += 1;
                        continue;
                    }
                    if (ch == '"') in_str = false;
                    continue;
                }
                if (ch == '"') {
                    in_str = true;
                    continue;
                }
                if (ch == open) depth += 1;
                if (ch == close) {
                    depth -= 1;
                    if (depth == 0) {
                        p += 1;
                        break;
                    }
                }
            }
            return b[start..p];
        }
        // 数字 / 布尔 / null:吃到逗号 / } / 空白
        while (p < b.len and b[p] != ',' and b[p] != '}' and b[p] != ' ' and b[p] != '\n' and b[p] != '\r' and b[p] != '\t') : (p += 1) {}
        return b[start..p];
    }
};

// --------------------------------------------------------------------------
// Self-tests
// --------------------------------------------------------------------------

test "MockServer: an empty cassette is refused at start" {
    const server = MockServer.startCassette(&.{}, 0) catch |err| {
        try std.testing.expectEqual(error.EmptyCassette, err);
        return;
    };
    server.stop();
    return error.EmptyCassetteAccepted;
}

test "MockServer: a routed request takes the next reply of its route and leaves the cassette's order alone" {
    const reply = struct {
        fn sse(comptime text: []const u8) []const u8 {
            return "data: {\"type\":\"" ++ text ++ "\"}\n\n";
        }
    };
    const cassette = [_][]const u8{ reply.sse("main-1"), reply.sse("main-2") };
    const child = [_][]const u8{ reply.sse("child-1"), reply.sse("child-2") };
    var routes = [_]MockServer.Route{.{ .needle = "from-child", .bodies = &child }};
    var srv = try MockServer.startCassetteRouted(&cassette, &routes);
    defer srv.stop();

    const exchanges = [_][2][]const u8{
        .{ "{\"from-child\":1}", "child-1" },
        .{ "{\"from-main\":1}", "main-1" },
        .{ "{\"from-child\":2}", "child-2" },
        .{ "{\"from-child\":3}", "child-2" },
        .{ "{\"from-main\":2}", "main-2" },
    };
    for (exchanges) |exchange| {
        var request_buf: [256]u8 = undefined;
        const request = try std.fmt.bufPrint(
            &request_buf,
            "POST /v1/messages HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ exchange[0].len, exchange[0] },
        );
        const answer = try clientRoundtrip(std.testing.allocator, srv.port, request, null);
        defer std.testing.allocator.free(answer);
        try std.testing.expect(std.mem.indexOf(u8, answer, exchange[1]) != null);
    }
    try std.testing.expectEqual(@as(usize, 5), srv.requestCount());
    var unnamed = [_]MockServer.Route{.{ .needle = "", .bodies = &child }};
    try std.testing.expectError(error.InvalidRoute, MockServer.startCassetteRouted(&cassette, &unnamed));
}

test "MockServer: start/stop does not leak" {
    const body = "data: {\"type\":\"message_stop\"}\n\n";
    var srv = try MockServer.start(body, 0);
    srv.stop();
}

test "MockServer: simple fetch returns body" {
    const body =
        "data: {\"type\":\"message_start\"}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var srv = try MockServer.start(body, 0);
    defer srv.stop();

    const req = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    const resp = try clientRoundtrip(std.testing.allocator, srv.port, req, null);
    defer std.testing.allocator.free(resp);

    try std.testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "message_stop") != null);
}

test "MockServer: captures request body + jsonField extracts fields" {
    const body = "data: {\"type\":\"message_stop\"}\n\n";
    var srv = try MockServer.start(body, 0);
    defer srv.stop();

    const req_body = "{\"model\":\"claude-3-5-haiku-20241022\",\"max_tokens\":100,\"stream\":true,\"messages\":[]}";
    var req_buf: [512]u8 = undefined;
    const req = try std.fmt.bufPrint(&req_buf, "POST /v1/messages HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}", .{ req_body.len, req_body });
    const resp = try clientRoundtrip(std.testing.allocator, srv.port, req, null);
    std.testing.allocator.free(resp);

    const cap = srv.lastRequest().?;
    try std.testing.expectEqualStrings(req_body, cap.body());
    try std.testing.expectEqualStrings("\"claude-3-5-haiku-20241022\"", cap.jsonField("model").?);
    try std.testing.expectEqualStrings("100", cap.jsonField("max_tokens").?);
    try std.testing.expectEqualStrings("true", cap.jsonField("stream").?);
    try std.testing.expectEqualStrings("[]", cap.jsonField("messages").?);
    try std.testing.expect(cap.jsonField("nonexistent") == null);
}

test "MockServer: request ledger preserves order and lastRequest compatibility" {
    const response = "data: {\"type\":\"message_stop\"}\n\n";
    const bodies = [_][]const u8{ response, response };
    var srv = try MockServer.startCassette(&bodies, 0);
    defer srv.stop();

    const request_bodies = [_][]const u8{
        "{\"model\":\"first\"}",
        "{\"model\":\"second\"}",
    };
    for (request_bodies) |request_body| {
        var request_buf: [256]u8 = undefined;
        const request = try std.fmt.bufPrint(
            &request_buf,
            "POST /v1/messages HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ request_body.len, request_body },
        );
        const reply = try clientRoundtrip(
            std.testing.allocator,
            srv.port,
            request,
            null,
        );
        std.testing.allocator.free(reply);
    }

    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expectEqualStrings(
        request_bodies[0],
        srv.requestAt(0).?.body(),
    );
    try std.testing.expectEqualStrings(
        request_bodies[1],
        srv.requestAt(1).?.body(),
    );
    try std.testing.expectEqualStrings(
        request_bodies[1],
        srv.lastRequest().?.body(),
    );
    try std.testing.expect(!srv.captureOverflowed());
}

test "MockServer: request ledger reports overflow without overwriting entries" {
    const response = "data: {\"type\":\"message_stop\"}\n\n";
    var srv = try MockServer.startCassette(&.{response}, 0);
    defer srv.stop();

    for (0..MockServer.MAX_CAPTURED_REQUESTS + 1) |index| {
        var body_buf: [64]u8 = undefined;
        const request_body = try std.fmt.bufPrint(
            &body_buf,
            "{{\"index\":{d}}}",
            .{index},
        );
        var request_buf: [256]u8 = undefined;
        const request = try std.fmt.bufPrint(
            &request_buf,
            "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ request_body.len, request_body },
        );
        const reply = try clientRoundtrip(
            std.testing.allocator,
            srv.port,
            request,
            null,
        );
        std.testing.allocator.free(reply);
    }

    try std.testing.expectEqual(
        MockServer.MAX_CAPTURED_REQUESTS,
        srv.requestCount(),
    );
    try std.testing.expect(srv.captureOverflowed());
    try std.testing.expectEqualStrings(
        "{\"index\":0}",
        srv.requestAt(0).?.body(),
    );
}

test "MockServer: waitUntilResponseGated is bounded by wall time, not by a spin count" {
    // 请求在开始等待半秒后才到闸门:一百万次 yield 在空闲的 macOS 上只要 ~0.1 s,
    // 按自旋次数计的上限会先放弃。
    const body = "data: {\"type\":\"message_stop\"}\n\n";
    var srv = try MockServer.start(body, 0);
    defer srv.stop();
    srv.gateNextResponse();

    const Client = struct {
        fn run(port: u16, got_reply: *bool) void {
            psync.sleepMs(500);
            const reply = clientRoundtrip(std.heap.page_allocator, port, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", null) catch return;
            defer std.heap.page_allocator.free(reply);
            got_reply.* = std.mem.indexOf(u8, reply, "message_stop") != null;
        }
    };
    var got_reply = false;
    const client = try std.Thread.spawn(.{}, Client.run, .{ srv.port, &got_reply });
    const gated = srv.waitUntilResponseGated();
    srv.releaseGatedResponse();
    client.join();
    try gated;
    try std.testing.expect(got_reply);
}

test "MockServer: flaky closed requests remain in the ledger" {
    const response = "data: {\"type\":\"message_stop\"}\n\n";
    var srv = try MockServer.startFlaky(response, 1);
    defer srv.stop();

    const request = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    const closed_reply = try clientRoundtrip(
        std.testing.allocator,
        srv.port,
        request,
        null,
    );
    std.testing.allocator.free(closed_reply);
    const served_reply = try clientRoundtrip(
        std.testing.allocator,
        srv.port,
        request,
        null,
    );
    std.testing.allocator.free(served_reply);

    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(!srv.captureOverflowed());
}
