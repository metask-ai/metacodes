const std = @import("std");
const token_refresh_mod = @import("api/token_refresh.zig");
const builtin = @import("builtin");
const time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const http = std.http;
const types = @import("types.zig");
const json_mod = @import("json.zig");
const api_reasoning_item = @import("api/request.zig").reasoning_item;
const api_stream = @import("api/stream.zig");
const ResponseStatus = @import("api/http_status.zig").ResponseStatus;
const no_redirects = @import("api/http_status.zig").no_redirects;
const copyRedirectLocation = @import("api/http_status.zig").copyRedirectLocation;
const error_class = @import("api/error_class.zig");
const deadline_race = @import("api/deadline_race.zig");
const last_error = @import("api/last_error.zig");
const model_error = @import("api/model_error.zig");
const Catalog = @import("api/catalog.zig").Catalog;
const image_capability = @import("api/image_capability.zig");
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const provider_mod = @import("api/provider.zig");
const liveness_reader = @import("api/liveness_reader.zig");
const html_portal = @import("api/html_portal.zig");
const sync = @import("platform").sync;
const rng = @import("platform").rng;
const name_lookup = @import("platform").name_lookup;
const platform_paths = @import("platform").paths;
const connection_gate = @import("api/connection_gate.zig");
const http_connection = @import("api/http_connection.zig");
const http_proxy = @import("api/http_proxy.zig");
const models_pages = @import("api/models_pages.zig");
const dialect_mod = @import("api/dialect.zig");
const auth_header_mod = @import("api/auth_header.zig");
const credential_mod = @import("api/credential_cell.zig");
const context_pressure = @import("core/context_pressure.zig");
const metask_profile = @import("provider/profiles/metask.zig");

/// P0:AnthropicProvider 复用中立 Provider 接口(非 generic)。Client.provider() 产出它
/// (thunk 转调 + StreamResponse.handle() 中立化)。P1 起 agent_loop 等收 Provider 类型。
pub const AnthropicProvider = provider_mod.Provider;
pub const ANTHROPIC_API_URL = metask_profile.BASE_URL ++ "/v1/messages";

/// HTTP 请求结果
const RequestResult = union(enum) {
    full_body: struct {
        body: []u8,
        id: log.RequestId,
        server_request_id: []const u8 = "",
    },
    streaming_response: StreamResult,
};

/// 流式响应（持有 Response，caller 通过它逐行读取）
///
/// **生命周期陷阱**：`http.Client.Response` 内含 `request: *Request`，指向发起
/// 请求的 Request 实例。Request 必须在整个 stream 读取过程中存活。我们原先把
/// `var req` 直接塞进 StreamResult 按值返回，这让 `*Request` 悬挂到已 pop 的栈帧上；
/// debug 栈 0xaa 填充偶尔能活，ReleaseSmall 下紧凑栈 reuse 必炸。
/// 修法：Request 放 heap，StreamResult 持有 owned `*Request`，deinit 时 destroy。
pub const StreamResult = struct {
    request: *http.Client.Request,
    manager_client: ?*http.Client = null,
    proxied_client: ?*http_proxy.ProxiedClient = null,
    response: http.Client.Response,
    transfer_buf: [8192]u8,
    id: log.RequestId,
    abort_registry: ?*provider_mod.RequestAbortRegistry = null,
    server_request_id: [256]u8 = undefined,
    server_request_id_len: usize = 0,
    http_status: u16 = 0,
    retry_attempt: u32 = 0,
    content_kind: html_portal.ContentKind = .standard,
    /// What an error frame in this stream must not repeat.
    credential: ?model_error.SecretPrint,
};

fn isConnectNotSentError(err: anyerror) bool {
    return switch (err) {
        error.ConnectionRefused,
        error.ConnectFailed,
        error.ConnectionPending,
        error.ConnectionResetByPeer,
        error.HttpConnectionClosing,
        error.BrokenPipe,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.UnknownHostName,
        error.NoAddressReturned,
        error.ResolvConfParseFailed,
        error.InvalidDnsARecord,
        error.InvalidDnsAAAARecord,
        error.InvalidDnsCnameRecord,
        error.DetectingNetworkConfigurationFailed,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.AddressNotAvailable,
        error.AddressUnavailable,
        error.AddressInUse,
        error.WouldBlock,
        error.NetworkDown,
        error.ConnectionTimedOut,
        error.Timeout,
        => true,
        else => false,
    };
}

/// 网络瞬态错误判定:服务端关连接(keep-alive 回收/LB 断连)、连接重置、读到 EOF 等。
/// 这些是**建连/收头阶段**的可重试错误(请求未产生副作用,从头重发安全)。
/// 已实测:MockServer 断连时 std.http receiveHead 抛 error.HttpConnectionClosing。
pub fn isTransientNetworkError(err: anyerror) bool {
    if (isConnectNotSentError(err)) return true;
    return switch (err) {
        error.EndOfStream,
        error.UnexpectedReadFailure,
        error.UnexpectedWriteFailure,
        // std.http folds TLS certificate loading/handshake setup resource failures into this
        // concrete error. At request-setup time no response body has been consumed, so a bounded
        // retry is safe; permanent failures still terminate at max_retries with the original
        // concrete error retained in last_error diagnostics.
        error.TlsInitializationFailed,
        // std.Io.Writer/Reader 把底层 broken-pipe/reset **包装成通用 WriteFailed/ReadFailed**,
        // 丢了具体 errno。写 HTTP 请求体 / 读响应头时它必是连接问题(尤其长驻 daemon 撞到
        // 服务端已关的 pooled keep-alive 连接)→ 该重试(重连拿新连接)。非连接场景的
        // 请求体写失败不存在,retry 幂等(body 没发出去,重发无副作用)。
        // 病根:web 长驻进程复用 std.http.Client 连接池,空闲后连接被服务端关,首个 sendBody
        // WriteFailed 若不归瞬态就"1 attempt"放弃 → 用户见 api_error。headless 每次新进程无此问题。
        error.WriteFailed,
        error.ReadFailed,
        => true,
        else => false,
    };
}

/// Zig 0.16.0's Windows network layer maps no AFD connect status except
/// INSUFFICIENT_RESOURCES (`netConnectIpWindows` in lib/std/Io/Threaded.zig),
/// so a refused, unreachable or timed-out connect reaches request setup as
/// `error.Unexpected` and used to end the request after one attempt (#221).
/// Nothing has been sent at that point, so on Windows it is named the connect
/// failure it is and retried like `ConnectionRefused`. Upstream master maps
/// CONNECTION_REFUSED; drop this once the pinned Zig does.
pub fn requestSetupError(err: anyerror, os_tag: std.Target.Os.Tag) anyerror {
    if (os_tag == .windows and err == error.Unexpected) return error.ConnectFailed;
    return err;
}

/// The last_error detail for a connect-stage error. `ConnectFailed` stands for
/// several causes Windows does not tell apart; say which ones.
pub fn connectErrorDetail(err: anyerror) []const u8 {
    return switch (err) {
        error.ConnectFailed => "ConnectFailed (connection refused, host unreachable or timed out; Zig 0.16 does not tell them apart on Windows)",
        error.ConnectionPending => "ConnectionPending (interrupted TCP connect did not prove a live peer before completion)",
        error.AccessDenied, error.PermissionDenied => "AccessDenied (outbound socket or connection blocked by OS permissions, firewall, or sandbox)",
        error.ProcessFdQuotaExceeded => "ProcessFdQuotaExceeded (per-process open file descriptor limit reached)",
        error.SystemFdQuotaExceeded => "SystemFdQuotaExceeded (system-wide open file limit reached)",
        error.SystemResources => "SystemResources (kernel socket buffers or memory exhausted)",
        error.InvalidCredential => "InvalidCredential (the credential is empty, longer than 16 KiB, or holds bytes a request header cannot carry: control characters, spaces, non-ASCII; the request was not sent)",
        else => @errorName(err),
    };
}

/// 给定错误是否值得重试(瞬态网络错误 + 可重试 HTTP 状态)。对齐 CC shouldRetry:
/// 连接错误、429、5xx(ServerError/BadGateway/ServiceUnavailable,529 overloaded 也归 ServiceUnavailable)。
pub fn isRetriableError(err: anyerror) bool {
    if (isTransientNetworkError(err)) return true;
    return switch (err) {
        error.TransientNetwork,
        error.HeadTimeout,
        error.StreamStalled,
        error.RateLimited,
        error.ServerError,
        error.BadGateway,
        error.ServiceUnavailable,
        => true,
        else => false,
    };
}

/// 纯函数版本：sample 由调用方注入，便于测试边界；生产入口 retryDelayMs 使用系统熵。
pub fn retryDelayMsWithSample(attempt: u32, base_ms: u64, sample: u64) u64 {
    const shift: u6 = @min(@as(u6, @intCast(@min(attempt -| 1, 16))), 6);
    const base = if (base_ms >= 32_000 or base_ms > (@as(u64, 32_000) >> shift))
        32_000
    else
        base_ms << shift;
    const jitter_max = base / 4;
    const jitter = if (jitter_max == 0) 0 else sample % (jitter_max + 1);
    return base + jitter;
}

/// The wait before connect attempt `attempt + 1`: the reporter hears of the
/// failure, the sleep checks `abort` every 50 ms, and the reporter is asked
/// before the next attempt; error.Aborted when either says stop. Kept out of
/// sendMessageStreamFullRetry, where each `return error.Aborted` cost a
/// constant the size of StreamResponse (doc/PERF_MEMORY_PRINCIPLES.md §3g).
fn backOffBeforeRetry(
    reporter: ?RetryReporter,
    attempt: u32,
    max_attempts: u32,
    delay_ms: u64,
    abort: ?*const AbortSignal,
    failure: []const u8,
) error{Aborted}!void {
    if (reporter) |rep| {
        rep.noteFailure(failure);
        if (!rep.failed(attempt, max_attempts, delay_ms))
            return error.Aborted;
    }
    log.warn("client", "stream connect retry {d}/{d} after {s}; sleeping {d}ms", .{ attempt, max_attempts, failure, delay_ms });
    if (!interruptibleSleepMs(delay_ms, abort)) return error.Aborted;
    if (reporter) |rep| {
        if (!rep.beforeAttempt(attempt + 1, max_attempts))
            return error.Aborted;
    }
    // A cancel that lands after the sleep's last check still stops the next request.
    if (abort) |a| if (a.isAborted()) return error.Aborted;
}

/// The connect-phase retry policy of every HTTP provider client: Anthropic
/// Messages, OpenAI Chat Completions and Responses, and Gemini (issue #434).
/// One attempt covers DNS/TCP/TLS, the request and the response head, so
/// nothing has reached the caller yet and the very same request bytes, to the
/// same endpoint and model, can go again. A retriable failure
/// (`isRetriableError`: transient network, 429, 500/502/503/529, a head stall)
/// backs off - the server's Retry-After when it sent one, else `retryDelayMs` -
/// with the caller's reporter told, as in the Messages client since it was
/// added; anything else, and the last allowed attempt, ends the request with
/// its diagnostics recorded. A cancel ends it at once as `error.Aborted`.
///
///     var retry = ConnectRetryFor("module").init(max_retries, retry_base_ms, reporter, abort);
///     while (true) {
///         var hint = RetryHint{};
///         if (attempt(&hint)) |stream| return stream else |err| try retry.afterFailure(err, hint.delay_ms);
///     }
pub fn ConnectRetryFor(comptime module: []const u8) type {
    return struct {
        const Self = @This();

        /// `max_retries` of the Provider interface: the most attempts, the first included.
        max_attempts: u32,
        base_ms: u64,
        reporter: ?RetryReporter,
        abort: ?*const AbortSignal,
        /// Attempts that have failed so far.
        failed: u32 = 0,
        connect_not_sent_failed: u32 = 0,
        head_timeout_failed: u32 = 0,
        tls_failed: u32 = 0,
        sent_transient_failed: u32 = 0,
        explicit_env: bool = false,
        connect_budget_enabled: bool = false,
        connect_budget_ms: u64 = CONNECT_RETRY_BUDGET_MS,
        connect_budget_started_ms: ?u64 = null,
        awake_clock_ms: ?*const fn () u64 = null,

        /// `retry_base_ms` 0 = `RETRY_BASE_MS` (tests pass a small value).
        pub fn init(max_retries: u32, retry_base_ms: u64, reporter: ?RetryReporter, abort: ?*const AbortSignal) Self {
            return initWithBudget(max_retries, retry_base_ms, reporter, abort, CONNECT_RETRY_BUDGET_MS);
        }

        pub fn initWithBudget(
            max_retries: u32,
            retry_base_ms: u64,
            reporter: ?RetryReporter,
            abort: ?*const AbortSignal,
            connect_budget_ms: u64,
        ) Self {
            clearProxyDiagnosis();
            const explicit_env = hasExplicitMaxRetriesEnv();
            const attempts_before = if (reporter) |rep| rep.attempts_before else 0;
            const physical_attempts_before = if (reporter) |rep| @max(rep.physical_attempts_before, rep.attempts_before) else 0;
            const normalized_max = @max(max_retries, 1);
            const connect_budget_enabled = !explicit_env and
                (if (reporter) |rep| rep.connect_budget_enabled else false);
            return .{
                .max_attempts = normalized_max,
                .base_ms = if (retry_base_ms > 0) retry_base_ms else RETRY_BASE_MS,
                .reporter = reporter,
                .abort = abort,
                .failed = physical_attempts_before,
                .sent_transient_failed = attempts_before,
                .explicit_env = explicit_env,
                .connect_budget_enabled = connect_budget_enabled,
                .connect_budget_ms = connect_budget_ms,
                .connect_budget_started_ms = null,
            };
        }

        fn nowAwakeMs(self: *const Self) u64 {
            return if (self.awake_clock_ms) |clock| clock() else awakeTimestampMs();
        }

        /// The attempt just made failed with `err`: back off and return, so
        /// the caller makes the next attempt, or return the error that ends
        /// the request. `retry_after_ms` is the failed response's Retry-After.
        pub fn afterFailure(self: *Self, err: anytype, retry_after_ms: ?u64) (@TypeOf(err) || error{Aborted})!void {
            self.failed += 1;
            const any_err: anyerror = err;
            // A cancel is the caller's answer, not a failure to diagnose or retry.
            if (any_err == error.Aborted) return err;
            if (self.abort) |a| if (a.isAborted()) return error.Aborted;

            const connect_not_sent = isConnectNotSentError(any_err);
            if (connect_not_sent) {
                self.connect_not_sent_failed += 1;
                if (self.reporter) |rep| {
                    if (rep.connect_not_sent_failures_out) |out| out.* += 1;
                }
                if (self.connect_budget_enabled) {
                    const now_ms = self.nowAwakeMs();
                    const started_ms = self.connect_budget_started_ms orelse blk: {
                        self.connect_budget_started_ms = now_ms;
                        break :blk now_ms;
                    };
                    const elapsed_ms = now_ms -| started_ms;
                    if (elapsed_ms >= self.connect_budget_ms or self.connect_not_sent_failed >= CONNECT_RETRY_MAX_ATTEMPTS) {
                        log.err(module, "stream connect failed after {d} attempt(s): {s}", .{ self.failed, @errorName(any_err) });
                        noteConnectRetryEnd(any_err, self.failed);
                        return err;
                    }
                    const remaining_in_category = CONNECT_RETRY_MAX_ATTEMPTS - self.connect_not_sent_failed;
                    const reported_max = self.failed + remaining_in_category;
                    const raw_delay = retry_after_ms orelse connectRetryDelayMs(self.connect_not_sent_failed, self.base_ms);
                    const delay = @min(raw_delay, self.connect_budget_ms - elapsed_ms);
                    try backOffBeforeRetry(self.reporter, self.failed, reported_max, delay, self.abort, @errorName(any_err));
                    clearProxyDiagnosis();
                    model_error.nextSendIs(.transient_retry);
                    return;
                }
            } else {
                self.connect_not_sent_failed = 0;
                self.connect_budget_started_ms = null;
            }

            if (!isRetriableError(any_err)) {
                log.err(module, "stream connect failed after {d} attempt(s): {s}", .{ self.failed, @errorName(any_err) });
                noteConnectRetryEnd(any_err, self.failed);
                return err;
            }

            // TlsInitializationFailed can hide both transient resource pressure and permanent
            // certificate/protocol failures. Retrying is safe before body send, but cap it
            // tighter than generic network/HTTP retries to avoid minutes of deterministic pain.
            const category_limit: u32 = if (any_err == error.TlsInitializationFailed)
                @min(self.max_attempts, TLS_SETUP_MAX_ATTEMPTS)
            else if (any_err == error.HeadTimeout and !self.explicit_env)
                @min(self.max_attempts, HEAD_TIMEOUT_MAX_ATTEMPTS)
            else
                self.max_attempts;
            const category_failed: u32 = if (connect_not_sent)
                self.connect_not_sent_failed
            else if (any_err == error.TlsInitializationFailed) blk: {
                self.tls_failed += 1;
                break :blk self.tls_failed;
            } else if (any_err == error.HeadTimeout) blk: {
                self.head_timeout_failed += 1;
                break :blk self.head_timeout_failed;
            } else blk: {
                self.sent_transient_failed += 1;
                break :blk self.sent_transient_failed;
            };

            const category_remaining = category_limit -| category_failed;
            const remaining = if (self.connect_budget_enabled)
                category_remaining
            else
                @min(category_remaining, self.max_attempts -| self.failed);
            if (remaining == 0) {
                log.err(module, "stream connect failed after {d} attempt(s): {s}", .{ self.failed, @errorName(any_err) });
                noteConnectRetryEnd(any_err, self.failed);
                return err;
            }
            const reported_max = self.failed + remaining;
            const delay = retry_after_ms orelse if (connect_not_sent)
                connectRetryDelayMs(category_failed, self.base_ms)
            else
                retryDelayMs(category_failed, self.base_ms);
            try backOffBeforeRetry(self.reporter, self.failed, reported_max, delay, self.abort, @errorName(any_err));
            clearProxyDiagnosis();
            model_error.nextSendIs(.transient_retry);
        }
    };
}

fn holdsSetupDiagnosis() bool {
    const snap = last_error.snapshot() orelse return false;
    const kind = snap.kind_buf[0..snap.kind_len];
    return std.mem.startsWith(u8, kind, "Proxy ") or std.mem.eql(u8, kind, "Connection setup failed");
}

fn clearProxyDiagnosis() void {
    const had_proxy = last_error.holdsProxyDiagnosis();
    if (!holdsSetupDiagnosis()) return;
    last_error.clear();
    if (had_proxy) model_error.clearFailure();
}

/// The diagnostics of a request the connect retry gave up on after `attempts`.
fn noteConnectRetryEnd(err: anyerror, attempts: u32) void {
    switch (err) {
        // HTTP 状态类:失败现场(body)已记,只补尝试次数。
        error.Unauthorized, error.RateLimited, error.ServerError, error.BadGateway, error.ServiceUnavailable, error.HttpError, error.ContextWindowExceeded, error.ProxyRejected, error.UnexpectedHtmlResponse => last_error.noteAttempts(attempts),
        // 连接类:无 HTTP 响应没走 HTTP 失败报告,现场在这里补记。
        else => {
            // doRequest 已记录具体底层错误（例如 TlsInitializationFailed）；
            // TransientNetwork 与 HeadTimeout 是对 send/receive 错误的分类壳，不能在这里覆盖现场。
            const preserve_concrete = err == error.RequestFailed and holdsSetupDiagnosis();
            if (err != error.TransientNetwork and err != error.HeadTimeout and !last_error.holdsProxyDiagnosis() and !preserve_concrete) {
                last_error.recordNamed("Connection setup failed", connectErrorDetail(err));
                model_error.noteRequestError(err);
            }
            last_error.noteAttempts(attempts);
        },
    }
}

fn randomSample(attempt: u32) u64 {
    var bytes: [8]u8 = undefined;
    var sample: u64 = 0;
    if (rng.randomBytes(&bytes)) {
        for (bytes, 0..) |b, i| sample |= @as(u64, b) << @intCast(i * 8);
    } else {
        sample = @as(u64, @intCast(@max(time.nowMs(), 0))) ^ @as(u64, @intCast(@intFromPtr(&bytes))) ^ attempt;
    }
    return sample;
}

/// 重试退避(对齐 CC getRetryDelay):min(base * 2^(attempt-1), 32000) + 真随机 jitter(0~25%)。
/// attempt 从 1 起。若系统熵源罕见失败，以单调时间 + 栈地址混合作为降级，避免退回所有
/// session 按 attempt 同步重试的确定性羊群行为。
pub fn retryDelayMs(attempt: u32, base_ms: u64) u64 {
    return retryDelayMsWithSample(attempt, base_ms, randomSample(attempt));
}

fn connectRetryDelayMsWithSample(attempt: u32, base_ms: u64, sample: u64) u64 {
    const shift: u6 = @min(@as(u6, @intCast(@min(attempt -| 1, 16))), 6);
    const base = if (base_ms >= CONNECT_RETRY_CAP_MS or base_ms > (CONNECT_RETRY_CAP_MS >> shift))
        CONNECT_RETRY_CAP_MS
    else
        base_ms << shift;
    const jitter_max = base / 5;
    const jitter = if (jitter_max == 0) 0 else sample % (jitter_max + 1);
    return base + jitter;
}

fn connectRetryDelayMs(attempt: u32, base_ms: u64) u64 {
    return connectRetryDelayMsWithSample(attempt, base_ms, randomSample(attempt));
}

pub const MAX_RETRY_AFTER_MS: u64 = 60_000;
pub const TLS_SETUP_MAX_ATTEMPTS: u32 = 3;
pub const HEAD_TIMEOUT_MAX_ATTEMPTS: u32 = 3;
pub const CONNECT_RETRY_BUDGET_MS: u64 = 600_000;
pub const CONNECT_RETRY_MAX_ATTEMPTS: u32 = 64;
pub const CONNECT_RETRY_CAP_MS: u64 = 10_000;
pub const DEFAULT_CONNECT_TIMEOUT_MS: u64 = http_connection.DEFAULT_CONNECT_TIMEOUT_MS;
const DEFAULT_MAX_RETRIES: u32 = 10;

pub fn effectiveConnectTimeoutMs(stream_idle_timeout_ms: u64, connect_timeout_ms: u64) u64 {
    return if (stream_idle_timeout_ms == 0) 0 else connect_timeout_ms;
}

/// RFC 9110 Retry-After: delta-seconds or IMF-fixdate. Values are capped so a hostile/mistyped
/// header cannot pin an agent indefinitely. `now_unix` is injectable for deterministic tests.
pub fn parseRetryAfterMsAt(value_raw: []const u8, now_unix: i64) ?u64 {
    const value = std.mem.trim(u8, value_raw, " \t");
    if (value.len == 0) return null;
    var all_digits = true;
    var seconds: u64 = 0;
    for (value) |c| {
        if (c < '0' or c > '9') {
            all_digits = false;
            break;
        }
        seconds = @min(MAX_RETRY_AFTER_MS / 1000, seconds *| 10 +| (c - '0'));
    }
    if (all_digits) return @min(MAX_RETRY_AFTER_MS, seconds * 1000);

    const target = parseHttpDateUnix(value) orelse return null;
    if (target <= now_unix) return 0;
    const delta: u64 = @intCast(target - now_unix);
    return @min(MAX_RETRY_AFTER_MS, delta *| 1000);
}

fn parseHttpDateUnix(value: []const u8) ?i64 {
    // IMF-fixdate: "Sun, 06 Nov 1994 08:49:37 GMT"
    if (value.len != 29 or !std.mem.eql(u8, value[26..29], "GMT")) return null;
    if (!std.mem.eql(u8, value[3..5], ", ") or value[7] != ' ' or value[11] != ' ' or
        value[16] != ' ' or value[19] != ':' or value[22] != ':' or value[25] != ' ')
        return null;
    const day = parseFixed2(value[5..7]) orelse return null;
    const month = monthNumber(value[8..11]) orelse return null;
    const year = std.fmt.parseInt(i64, value[12..16], 10) catch return null;
    const hour = parseFixed2(value[17..19]) orelse return null;
    const minute = parseFixed2(value[20..22]) orelse return null;
    const second = parseFixed2(value[23..25]) orelse return null;
    if (hour > 23 or minute > 59 or second > 60) return null;
    const days = daysFromCivil(year, month, day) orelse return null;
    return days * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

fn parseFixed2(s: *const [2]u8) ?u8 {
    if (s[0] < '0' or s[0] > '9' or s[1] < '0' or s[1] > '9') return null;
    return (s[0] - '0') * 10 + (s[1] - '0');
}

fn monthNumber(s: *const [3]u8) ?u8 {
    const names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (names, 1..) |name, n| if (std.mem.eql(u8, s, name)) return @intCast(n);
    return null;
}

fn daysFromCivil(year_raw: i64, month: u8, day: u8) ?i64 {
    if (month < 1 or month > 12 or day < 1) return null;
    const leap = @mod(year_raw, 4) == 0 and (@mod(year_raw, 100) != 0 or @mod(year_raw, 400) == 0);
    const month_days = [_]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day > month_days[month - 1]) return null;
    var year = year_raw;
    if (month <= 2) year -= 1;
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const adjusted_month: i64 = @as(i64, month) + (if (month > 2) @as(i64, -3) else @as(i64, 9));
    const doy = @divFloor(153 * adjusted_month + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

/// What a failed attempt's response head said about the wait before the next
/// one (Retry-After), for `ConnectRetryFor`.
pub const RetryHint = struct { delay_ms: ?u64 = null };

/// Deterministic L2 seam: fail the next N request-setup attempts with a concrete Zig error,
/// then allow the real HTTP request. This proves the public retry wrapper is wired to setup
/// classification; classifier-only unit tests cannot catch an earlier error-collapse bug.
pub const RequestSetupFailureInjector = struct {
    remaining: u32,
    failure: anyerror,
    /// The platform whose request setup the failure stands for, so the
    /// Windows mapping of `error.Unexpected` is provable on every host.
    os_tag: std.Target.Os.Tag = builtin.os.tag,

    fn take(self: *RequestSetupFailureInjector) ?anyerror {
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        return self.failure;
    }
};

pub fn retryAfterFromHead(head: http.Client.Response.Head) ?u64 {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after"))
            return parseRetryAfterMsAt(header.value, time.nowUnix());
    }
    return null;
}

fn explicitMaxRetriesFromEnv() ?u32 {
    var buf: [64]u8 = undefined;
    const parsed = switch (platform_paths.envRaw("CLAUDE_CODE_MAX_RETRIES", &buf)) {
        .value => |v| std.fmt.parseInt(u32, v, 10) catch return null,
        .unset, .empty, .too_long => return null,
    };
    return @max(parsed, 1);
}

pub fn hasExplicitMaxRetriesEnv() bool {
    return explicitMaxRetriesFromEnv() != null;
}

/// 默认重试次数(对齐 CC DEFAULT_MAX_RETRIES=10;env CLAUDE_CODE_MAX_RETRIES 覆盖)。
pub fn defaultMaxRetries() u32 {
    return explicitMaxRetriesFromEnv() orelse DEFAULT_MAX_RETRIES;
}

pub const RETRY_BASE_MS: u64 = 500;

/// **收头阶段**的空闲上限:请求发出后这么久对端一个字节都不回,注册表的监视线程 shutdown 该连接,
/// 阻塞在内核里的读立即返回,归为 HeadTimeout 走重试(默认最多 3 次,请求尚无副作用)。
/// 之前没有这一层:一个 ESTABLISHED 但对端沉默的连接能让子 agent 线程永远卡在 readv,
/// 看门狗/Ctrl+C 的 abort 标志只在事件之间被检查,整个 TUI 冻死 40 分钟。0 = 整个活性监视关闭。
///
/// 响应头一到就切到**正文阶段**上限(`bodyIdleLimitMs`)——两个阶段的"合理沉默"量级不同:
/// 收头阶段沉默 = 网关根本没接活;正文阶段沉默 = 网关可能正在生成一整个工具调用
/// (napi 网关把 tool_use 参数攒成**一条** input_json_delta,生成期间零字节、无 ping;
/// 一个 20-40KB 的 Write/Bash 调用 = 120-200 秒真实的线路沉默)。用 120s 的平上限判正文,
/// 合法的长工具调用会被**确定性**杀掉(2026-09-11 实录:126.4s 后 StreamStalled)。
pub const DEFAULT_STREAM_IDLE_TIMEOUT_MS: u64 = 120_000;

/// 正文阶段空闲上限的下限(10 分钟):再小的 max_tokens 也至少容忍这么久的生成沉默。
pub const DEFAULT_STREAM_BODY_IDLE_FLOOR_MS: u64 = 600_000;
/// 正文阶段按 max_tokens 放大的预算:每个可能生成的 token 给 100ms(= 10 tok/s,比实测
/// glm-5.3-flash 经网关 ~50 tok/s 慢 5 倍的"活着但慢"下界)。
pub const STREAM_BODY_IDLE_MS_PER_TOKEN: u64 = 100;
/// 正文阶段空闲上限的封顶(30 分钟)。曾是 1 小时:2026-09-23 实录里 glm-5.3-flash 的目录
/// max_tokens=131072 把上限直接推到封顶,用户在一条零产出的流上盲等了 55 分钟。合法的
/// 沉默上界是"网关攒一整个工具调用":实测 34KB 参数 ≈ 96s;一个 400KB 的 Write 按 50 tok/s
/// 也在 30 分钟内。误杀的代价是同轮重发一次(max_stream_turn_retries),漏判的代价是用户
/// 半小时看不到任何东西——后者更贵。`METACODES_STREAM_BODY_IDLE_TIMEOUT_MS` 可显式覆盖。
pub const STREAM_BODY_IDLE_CAP_MS: u64 = 1_800_000;

/// `METACODES_STREAM_IDLE_TIMEOUT_MS` 覆盖收头阶段默认空闲上限(毫秒;0 关闭;非法值用默认)。
pub fn streamIdleTimeoutMsFromEnv() u64 {
    var buf: [64]u8 = undefined;
    return switch (platform_paths.envRaw("METACODES_STREAM_IDLE_TIMEOUT_MS", &buf)) {
        .value => |v| std.fmt.parseInt(u64, v, 10) catch DEFAULT_STREAM_IDLE_TIMEOUT_MS,
        .unset, .empty, .too_long => DEFAULT_STREAM_IDLE_TIMEOUT_MS,
    };
}

/// `METACODES_STREAM_BODY_IDLE_TIMEOUT_MS`:正文阶段的**平**上限覆盖(毫秒;0 = 正文阶段不监视)。
/// 未设/非法 = null = 按 max_tokens 自动(`bodyIdleLimitMs`)。
pub fn streamBodyIdleTimeoutMsFromEnv() ?u64 {
    var buf: [64]u8 = undefined;
    return switch (platform_paths.envRaw("METACODES_STREAM_BODY_IDLE_TIMEOUT_MS", &buf)) {
        .value => |v| std.fmt.parseInt(u64, v, 10) catch null,
        .unset, .empty, .too_long => null,
    };
}

/// 正文阶段空闲上限:显式覆盖 > 收头上限为 0(整体关闭)→ 0 > clamp(max_tokens × 100ms, 10min, 30min)。
/// 按 max_tokens 放大是因为正文沉默的上界就是"一次生成能有多长";下限/封顶见各常量注释。
pub fn bodyIdleLimitMs(override: ?u64, head_limit_ms: u64, max_tokens: u32) u64 {
    if (override) |flat| return flat;
    if (head_limit_ms == 0) return 0;
    const scaled = @as(u64, max_tokens) * STREAM_BODY_IDLE_MS_PER_TOKEN;
    return @min(@max(scaled, DEFAULT_STREAM_BODY_IDLE_FLOOR_MS), STREAM_BODY_IDLE_CAP_MS);
}

test "bodyIdleLimitMs: override wins, head 0 disables, otherwise max_tokens scaling clamped to [floor, cap]" {
    try std.testing.expectEqual(@as(u64, 400), bodyIdleLimitMs(400, DEFAULT_STREAM_IDLE_TIMEOUT_MS, 8192));
    try std.testing.expectEqual(@as(u64, 0), bodyIdleLimitMs(0, DEFAULT_STREAM_IDLE_TIMEOUT_MS, 8192));
    try std.testing.expectEqual(@as(u64, 0), bodyIdleLimitMs(null, 0, 8192));
    // 8192 tokens × 100ms = 819.2s > floor.
    try std.testing.expectEqual(@as(u64, 819_200), bodyIdleLimitMs(null, DEFAULT_STREAM_IDLE_TIMEOUT_MS, 8192));
    // Small max_tokens never drops below the floor.
    try std.testing.expectEqual(DEFAULT_STREAM_BODY_IDLE_FLOOR_MS, bodyIdleLimitMs(null, DEFAULT_STREAM_IDLE_TIMEOUT_MS, 1024));
    // Huge max_tokens is capped.
    try std.testing.expectEqual(STREAM_BODY_IDLE_CAP_MS, bodyIdleLimitMs(null, DEFAULT_STREAM_IDLE_TIMEOUT_MS, 131072));
    // The body limit is always at least as permissive as the documented floor for the TUI default.
    try std.testing.expect(bodyIdleLimitMs(null, DEFAULT_STREAM_IDLE_TIMEOUT_MS, 1) >= DEFAULT_STREAM_IDLE_TIMEOUT_MS);
}

/// 收头阶段 stall 的统一交代:日志 + last_error 现场(重试成功后被 HTTP 200 清掉;
/// 重试耗尽时 TUI 打印"Response head timeout: …"而不是猜谜文案)。三个 provider client 共用。
pub fn reportHeadStall(comptime module: []const u8, rid: log.RequestId, stall: provider_mod.RequestAbortRegistry.Stall) void {
    log.warnId(module, rid, "no response head for {d}ms (head idle limit {d}ms): connection shut down, will retry", .{ stall.idle_ms, stall.limit_ms });
    var buf: [128]u8 = undefined;
    const detail = std.fmt.bufPrint(&buf, "no response head for {d} ms (limit {d} ms); the client closed the connection", .{ stall.idle_ms, stall.limit_ms }) catch "StreamStalled";
    last_error.recordNamed("Response head timeout", detail);
    var message_buf: [128]u8 = undefined;
    model_error.noteTransportFailureWithCode(.timeout, .retryable, "response_head_timeout", std.fmt.bufPrint(&message_buf, "No response head within {d} ms (limit {d} ms); the client closed the connection.", .{ stall.idle_ms, stall.limit_ms }) catch "No response head in time; the client closed the connection.");
}

/// A 3xx to a request that carries a key is the answer, not a hop
/// (`http_status.no_redirects`). Say where it points: the fix is to use that
/// URL as the endpoint, and "HTTP 302" alone does not say so. Shared by the
/// three provider clients; overwrites the generic HTTP record. `credential` is
/// the auth header value the request carried: a server that echoes it in the
/// URL does not get it into the log or onto the screen.
pub fn reportRedirect(comptime module: []const u8, rid: log.RequestId, status: ResponseStatus, location: []const u8, credential: []const u8) void {
    var masked: model_error.MaskedLocation = .{};
    var buf: [@sizeOf(model_error.MaskedLocation) + 256]u8 = undefined;
    const detail = if (model_error.maskLocation(&masked, location, credentialSecret(credential))) |target| blk: {
        log.errId(module, rid, "HTTP {d} {s}: redirect to {s} not followed: the request carries a credential", .{ status.code, status.name, target });
        break :blk std.fmt.bufPrint(&buf, "HTTP {d} → {s}; a request that carries a credential does not follow redirects: set the endpoint (--base-url) to the address it redirects to", .{ status.code, target });
    } else blk: {
        log.errId(module, rid, "HTTP {d} {s}: redirect to a URL too long to report not followed: the request carries a credential", .{ status.code, status.name });
        break :blk std.fmt.bufPrint(&buf, "HTTP {d} → an address too long to show; a request that carries a credential does not follow redirects: set the endpoint (--base-url) to the address it redirects to", .{status.code});
    };
    last_error.recordNamed("Endpoint redirect", detail catch "a request that carries a credential does not follow redirects");
    model_error.noteRedirect(status.code, location);
}

/// 正文阶段 stall 的统一交代:日志 + last_error 现场。此前 mid-stream 的 StreamStalled 不写
/// last_error,TUI 只能打"重试耗尽 / 后端错误 / 上下文超限"三选一的猜谜文案——排障靠翻
/// 观测日志才知道是空闲超时。三个 provider client 共用。
///
/// 两种形状要分开点名:传输层也沉默 = 连接死了(网络/代理);传输层活着但没有模型输出 = 网关在
/// 用 keepalive 撑着一条上游不再产出的流(2026-09-23:napi 每 15s 一条 ping,上游 55 分钟零输出)。
/// 前者该查网络,后者该查网关/上游——文案让用户一眼分清,不用翻观测日志。
///
/// 第三种(2026-10-24):端点此前在流中途总会按节奏发 keepalive,这次连 keepalive 都断了——
/// 不等 30 分钟的进展上限,按学到的节奏判连接已死(见 RequestAbortRegistry 的 Dead connections)。
pub fn reportBodyStall(comptime module: []const u8, rid: log.RequestId, stall: provider_mod.RequestAbortRegistry.Stall) void {
    var buf: [256]u8 = undefined;
    if (stall.cause == .transport_dead) {
        log.warnId(module, rid, "no byte for {d}ms, keepalives included (endpoint had pinged at least every {d}ms mid-stream, dead limit {d}ms): connection judged dead and shut down", .{ stall.transport_idle_ms, stall.keepalive_gap_ms, stall.limit_ms });
        const detail = std.fmt.bufPrint(&buf, "no byte for {d} ms, not even a keepalive (this endpoint had sent one at least every {d} ms mid-stream; limit {d} ms): the connection was judged dead and the client closed it", .{ stall.transport_idle_ms, stall.keepalive_gap_ms, stall.limit_ms }) catch "StreamStalled";
        last_error.recordNamed("Connection dead", detail);
        var dead_buf: [160]u8 = undefined;
        model_error.noteStreamFailure(.stream_interrupted, .retryable, std.fmt.bufPrint(&dead_buf, "The connection went silent for {d} ms, keepalives included (limit {d} ms), and was judged dead.", .{ stall.transport_idle_ms, stall.limit_ms }) catch "The connection went silent and was judged dead.");
        return;
    }
    const keepalive_only = stall.transport_idle_ms * 2 < stall.idle_ms;
    log.warnId(module, rid, "no model output for {d}ms (body idle limit {d}ms, last transport byte {d}ms ago): stream stalled, connection shut down", .{ stall.idle_ms, stall.limit_ms, stall.transport_idle_ms });
    const detail = if (keepalive_only)
        std.fmt.bufPrint(&buf, "no model output for {d} ms, but gateway keepalives kept arriving (last byte {d} ms ago; limit {d} ms); the client closed the connection: the upstream or the gateway is stuck, not the network", .{ stall.idle_ms, stall.transport_idle_ms, stall.limit_ms }) catch "StreamStalled"
    else
        std.fmt.bufPrint(&buf, "no byte for {d} ms (limit {d} ms); the client closed the connection", .{ stall.idle_ms, stall.limit_ms }) catch "StreamStalled";
    last_error.recordNamed("Response body timeout", detail);
    var message_buf: [160]u8 = undefined;
    model_error.noteStreamFailureWithCode(.timeout, .retryable, "response_body_timeout", std.fmt.bufPrint(&message_buf, "No model output for {d} ms (limit {d} ms); the client closed the connection.", .{ stall.idle_ms, stall.limit_ms }) catch "No model output in time; the client closed the connection.");
}

fn isEndpointUrlSetupError(err: anyerror) bool {
    return switch (err) {
        error.InvalidUrl, error.UnsupportedUriScheme, error.UriMissingHost => true,
        else => false,
    };
}

fn isLocalConnectDeniedOrResourceError(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied,
        error.PermissionDenied,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => true,
        else => false,
    };
}

fn isKnownNonTransientSetupError(err: anyerror) bool {
    if (err == error.CertificateBundleLoadFailure or isLocalConnectDeniedOrResourceError(err)) return true;
    return switch (err) {
        error.AddressFamilyUnsupported,
        error.AddressFamilyNotSupported,
        error.ProtocolUnsupportedBySystem,
        error.ProtocolUnsupportedByAddressFamily,
        error.ProtocolFamilyNotAvailable,
        error.SocketModeUnsupported,
        error.OptionUnsupported,
        => true,
        else => false,
    };
}

fn classifyDirectSetupError(err: anyerror, tls_dropped: bool) anyerror {
    if (isEndpointUrlSetupError(err)) {
        last_error.recordNamed("Connection setup failed", @errorName(err));
        noteConnectFailure(err);
        return error.InvalidUrl;
    }
    if (isTransientNetworkError(err)) {
        last_error.recordNamed("Connection setup failed", connectErrorDetail(err));
        if (tls_dropped) noteTlsHandshakeDropped() else noteConnectFailure(err);
        return err;
    }
    if (isKnownNonTransientSetupError(err)) {
        last_error.recordNamed("Connection setup failed", connectErrorDetail(err));
        noteConnectFailure(err);
        return error.RequestFailed;
    }
    return error.RequestFailed;
}

/// The error a provider request ends with when `std.http.Client.request`
/// failed (DNS, connect, TLS setup): a transient cause keeps its name, so the
/// connect retry sees it, and anything else is `RequestFailed`. The same
/// classification as the Messages client's `doRequestInto`, for the OpenAI
/// and Gemini clients.
pub fn requestSetupFailure(comptime module: []const u8, rid: log.RequestId, raw_err: anyerror) anyerror {
    const tls_dropped = http_connection.takeCallerTlsDisconnect();
    if (raw_err == error.Aborted) return error.Aborted;
    const err = requestSetupError(raw_err, builtin.os.tag);
    log.errId(module, rid, "request setup failed: {s}", .{@errorName(err)});
    return classifyDirectSetupError(err, tls_dropped);
}

/// The error a provider request ends with when sending its body (`stage`
/// "sendBody") or reading the response head ("receiveHead") failed: nothing
/// came back, so a transient cause is `TransientNetwork` (TLS setup keeps its
/// name for its tighter cap) and the connect retry sends the request again.
/// The caller has already ruled out a cancel and a head stall.
pub fn requestTransportFailure(comptime module: []const u8, rid: log.RequestId, comptime stage: []const u8, err: anyerror) anyerror {
    log.errId(module, rid, stage ++ " failed: {s}", .{@errorName(err)});
    if (isTransientNetworkError(err)) {
        last_error.recordNamed("Connection failed", @errorName(err));
        notePostConnectFailure(err);
        if (err == error.TlsInitializationFailed) return err;
        return error.TransientNetwork;
    }
    notePostConnectFailure(err);
    return error.RequestFailed;
}

/// A connection-level failure before any response head, for the structured
/// detail. Shared by the three provider clients.
pub fn requestProxyFailure(comptime module: []const u8, rid: log.RequestId, err: http_proxy.Error, variable: []const u8) anyerror {
    log.errId(module, rid, "proxy setup failed ({s}): {s}", .{ variable, @errorName(err) });
    var detail: [96]u8 = undefined;
    last_error.recordNamed("Proxy setup failed", std.fmt.bufPrint(&detail, "{s}: {s}", .{ variable, @errorName(err) }) catch @errorName(err));
    var buf: [224]u8 = undefined;
    const text = if (variable.len == 0)
        "The configured proxy address has an invalid format; check your proxy settings and use a valid HTTP proxy address."
    else
        std.fmt.bufPrint(&buf, "The proxy address configured in {s} has an invalid format; check {s} and use a valid HTTP proxy address.", .{ variable, variable }) catch "The configured proxy address has an invalid format; check your proxy settings and use a valid HTTP proxy address.";
    model_error.noteTransportFailureWithCode(.connection, .not_retryable, "invalid_proxy_url", text);
    return error.RequestFailed;
}

fn noteProxyUnreachable(variable: []const u8, err: anyerror) void {
    var detail: [96]u8 = undefined;
    last_error.recordNamed("Proxy unreachable", std.fmt.bufPrint(&detail, "{s}: {s}", .{ variable, @errorName(err) }) catch variable);
    var buf: [224]u8 = undefined;
    const text = if (variable.len == 0)
        "Could not connect to the configured proxy; check that the proxy service is running and your proxy settings are valid."
    else
        std.fmt.bufPrint(&buf, "Could not connect to the proxy configured in {s}; check that the proxy service is running and {s} is set properly.", .{ variable, variable }) catch "Could not connect to the configured proxy; check that the proxy service is running and your proxy settings are valid.";
    const retry: model_error.Retry = if (isTransientNetworkError(err)) .retryable else .not_retryable;
    model_error.noteTransportFailureWithCode(.connection, retry, "proxy_unreachable", text);
}

fn tunnelledSetupError(raw_err: anyerror, os_tag: std.Target.Os.Tag) anyerror {
    const err = requestSetupError(raw_err, os_tag);
    return switch (err) {
        error.ConnectFailed, error.ConnectionPending, error.ConnectionResetByPeer => error.TlsInitializationFailed,
        else => err,
    };
}

pub fn requestSetupFailureVia(comptime module: []const u8, rid: log.RequestId, proxied: ?*const http_proxy.ProxiedClient, raw_err: anyerror) anyerror {
    const p = proxied orelse return requestSetupFailure(module, rid, raw_err);
    _ = http_connection.takeCallerTlsDisconnect();
    if (raw_err == error.Aborted) return error.Aborted;
    if (p.tunnel) |*tunnel| if (tunnel.rejected_status) |status| {
        var buf: [96]u8 = undefined;
        const kind = "Proxy rejected CONNECT";
        const detail = std.fmt.bufPrint(&buf, kind ++ ": HTTP {d}, set by {s}", .{ status, p.variable }) catch unreachable;
        log.errId(module, rid, "{s}", .{detail});
        last_error.recordNamed(kind, detail[kind.len + 2 ..]);
        model_error.noteTransportFailure(.connection, .not_retryable, detail);
        return error.ProxyRejected;
    };
    const tunnelled = if (p.tunnel) |*tunnel| tunnel.established else false;
    const tunnel_tls_dropped = if (p.tunnel) |*tunnel|
        tunnel.established and (tunnel.tls_disconnected or isTunnelRawDisconnect(raw_err, builtin.os.tag))
    else
        false;
    const err = if (tunnelled) tunnelledSetupError(raw_err, builtin.os.tag) else requestSetupError(raw_err, builtin.os.tag);
    log.errId(module, rid, "proxy request setup failed ({s}): {s}", .{ p.variable, @errorName(err) });
    if (isEndpointUrlSetupError(err)) {
        last_error.recordNamed("Connection setup failed", @errorName(err));
        noteConnectFailure(err);
        return error.InvalidUrl;
    }
    if (!isTransientNetworkError(err)) {
        if (isKnownNonTransientSetupError(err)) {
            if (tunnelled or err == error.CertificateBundleLoadFailure or isLocalConnectDeniedOrResourceError(err)) {
                last_error.recordNamed("Connection setup failed", connectErrorDetail(err));
                noteConnectFailure(err);
            } else {
                noteProxyUnreachable(p.variable, err);
            }
        }
        return error.RequestFailed;
    }
    if (tunnel_tls_dropped) {
        last_error.recordNamed("Connection setup failed", connectErrorDetail(err));
        noteTlsHandshakeDropped();
        return err;
    }
    if (err == error.TlsInitializationFailed) {
        noteConnectFailure(err);
        return err;
    }
    noteProxyUnreachable(p.variable, err);
    return if (isConnectNotSentError(err)) err else error.TransientNetwork;
}

fn isTunnelRawDisconnect(raw_err: anyerror, os_tag: std.Target.Os.Tag) bool {
    const err = requestSetupError(raw_err, os_tag);
    return switch (err) {
        error.ConnectFailed,
        error.ConnectionPending,
        error.ConnectionResetByPeer,
        error.EndOfStream,
        error.ReadFailed,
        error.WriteFailed,
        error.BrokenPipe,
        error.ConnectionTimedOut,
        error.Timeout,
        => true,
        else => false,
    };
}

fn noteTlsHandshakeDropped() void {
    model_error.noteTransportFailureWithCode(
        .connection,
        .retryable,
        "tls_handshake_dropped",
        "The encrypted connection disconnected while being established, most likely due to the network or a proxy; check your network connection or proxy stability and try again.",
    );
}

fn notePostConnectFailure(err: anyerror) void {
    if (err == error.ContextWindowExceeded) return;
    if (err == error.TlsInitializationFailed or err == error.CertificateBundleLoadFailure) {
        noteConnectFailure(err);
        return;
    }
    model_error.noteTransportFailureWithCode(
        .connection,
        .retryable,
        "connection_interrupted",
        "The connection to the model endpoint was interrupted after connecting; check your network or proxy stability and try again.",
    );
}

pub fn noteConnectFailure(err: anyerror) void {
    if (isEndpointUrlSetupError(err) or isTransientNetworkError(err) or isKnownNonTransientSetupError(err)) {
        model_error.clearFailure();
        model_error.noteRequestError(err);
    }
}

/// 服务端在流里**主动声明**的失败(OpenAI chat 兼容端 / Gemini 的顶层 `error` 对象、Responses 的
/// `response.failed` / `error` 事件)的统一交代:日志 + last_error 现场,与 Anthropic 错误帧
/// (stream.zig `.error_event`)同一个名字。返回调用方要上抛的错误:过载是
/// `error.ServiceUnavailable`,与 HTTP 503/529 同名,agent_loop 按 provider 的重试上限和退避重发;
/// 其余是 `error.ApiError`——它是服务端的答复,不是断连(`RequestFailed`),agent_loop 不会为它兜底重发。
///
/// `credential` is what the stream's request carried: a server that echoes it in
/// the frame does not get it into the log or onto the screen.
pub fn reportServerError(comptime module: []const u8, rid: log.RequestId, err_obj: []const u8, credential: ?model_error.SecretPrint) error{ ApiError, ServiceUnavailable } {
    var masked: model_error.MaskedFailure = .{};
    const shown = model_error.maskFailure(&masked, err_obj, credential);
    log.warnId(module, rid, "API error in stream: {s}", .{shown});
    last_error.recordNamed("API error frame", shown);
    model_error.noteStreamError(err_obj);
    return if (model_error.isOverloaded(err_obj)) error.ServiceUnavailable else error.ApiError;
}

/// What lies beneath a stream read that failed (#573). std folds every
/// transport failure into `ReadFailed`, and the stream's log line named only
/// that, so a drop the proxy caused looked like any other. This collects the
/// layers it came from:
/// - `body`: the HTTP body's own error, such as `HttpChunkTruncated` (a
///   chunked body that ended before its terminating chunk);
/// - `tls`: the TLS layer's, such as `TlsConnectionTruncated` (a record cut
///   short), and `tls_ended`: whether TLS took the stream as ended. std.http
///   lets an end of the TCP stream at a record boundary stand in for a
///   close_notify, so `yes` is either, not proof that a close_notify came;
///   null on a plain connection;
/// - `socket`: the socket's, such as `ConnectionResetByPeer` for a reset;
/// - how the answer was framed, and whether its head kept the connection
///   alive (`no` when the server said it would close after the answer).
pub const ReadFailure = struct {
    body: ?anyerror = null,
    tls: ?anyerror = null,
    tls_ended: ?bool = null,
    socket: ?anyerror = null,
    framing: []const u8,
    /// The response head's: false when the server said it would close.
    head_keep_alive: bool,

    /// Read from `request` after a body read failed. `head` is the response's:
    /// only its framing and keep-alive are read, which the body reader leaves
    /// valid.
    pub fn of(request: *http.Client.Request, head: *const http.Client.Response.Head) ReadFailure {
        var failure: ReadFailure = .{
            .body = if (request.reader.body_err) |err| err else null,
            .framing = if (head.transfer_encoding == .chunked)
                "chunked"
            else if (head.content_length != null)
                "content-length"
            else
                "close-delimited",
            .head_keep_alive = head.keep_alive,
        };
        const connection = request.connection orelse return failure;
        failure.socket = if (connection.stream_reader.err) |err| err else null;
        if (connection.protocol == .tls) {
            // `Connection.getReadError` asserts that one of the two errors is
            // set; a stream can fail with neither (a cut chunked body), so the
            // TLS client is read directly.
            const tls_client: *std.crypto.tls.Client = @alignCast(@fieldParentPtr("reader", connection.reader()));
            failure.tls = if (tls_client.read_err) |err| err else null;
            failure.tls_ended = tls_client.received_close_notify;
        }
        return failure;
    }

    pub fn format(self: ReadFailure, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("body {s}, ", .{errorText(self.body)});
        if (self.tls_ended) |ended| {
            try writer.print("tls {s}, tls ended {s}, ", .{ errorText(self.tls), if (ended) "yes" else "no" });
        } else {
            try writer.writeAll("plain, ");
        }
        try writer.print("socket {s}; {s}, keep-alive {s}", .{ errorText(self.socket), self.framing, if (self.head_keep_alive) "yes" else "no" });
    }

    fn errorText(err: ?anyerror) []const u8 {
        return if (err) |e| @errorName(e) else "none";
    }
};

test "ReadFailure names each layer, and an unknown TLS end as an end" {
    var buf: [256]u8 = undefined;
    const cut_chunk: ReadFailure = .{ .body = error.HttpChunkTruncated, .framing = "chunked", .head_keep_alive = false };
    try std.testing.expectEqualStrings(
        "body HttpChunkTruncated, plain, socket none; chunked, keep-alive no",
        try std.fmt.bufPrint(&buf, "{f}", .{cut_chunk}),
    );
    const cut_record: ReadFailure = .{ .tls = error.TlsConnectionTruncated, .tls_ended = false, .framing = "chunked", .head_keep_alive = true };
    try std.testing.expectEqualStrings(
        "body none, tls TlsConnectionTruncated, tls ended no, socket none; chunked, keep-alive yes",
        try std.fmt.bufPrint(&buf, "{f}", .{cut_record}),
    );
    const reset: ReadFailure = .{ .tls_ended = false, .socket = error.ConnectionResetByPeer, .framing = "content-length", .head_keep_alive = true };
    try std.testing.expectEqualStrings(
        "body none, tls none, tls ended no, socket ConnectionResetByPeer; content-length, keep-alive yes",
        try std.fmt.bufPrint(&buf, "{f}", .{reset}),
    );
}

/// The start of a non-2xx response body, read into `dest`: the whole body when
/// it fits, else its first `dest.len` bytes. `dest.len` is the `read_bound` to
/// pass to `reportHttpFailure`. Call it before the request is deinitialized,
/// and after everything still needed from `head`'s bytes has been read: the
/// body read may reuse them.
///
/// The body reader gets a transfer buffer of its own, as on the success paths.
/// It keeps there what it has decoded and not handed out yet. When it was
/// given `dest` for that as well, a body that took more than one read (the
/// chunks of a chunked body, or a `content-length` body whose bytes came in
/// apart) had each later piece decoded onto the front of `dest`, over what had
/// already been read, and came out scrambled (#565).
pub fn readErrorBody(request: *http.Client.Request, head: http.Client.Response.Head, dest: []u8) []const u8 {
    const response: http.Client.Response = .{ .request = request, .head = head };
    var transfer_buf: [8192]u8 = undefined;
    const body_reader = http_connection.bodyReader(&response, &transfer_buf);
    const n = body_reader.readSliceShort(dest) catch 0;
    return dest[0..n];
}

/// A non-2xx answer the provider client has read the body of, for every sink
/// that wants it. `read_bound` is the size of the buffer it was read into: a
/// body that filled it may end in part of the credential. `credential` is the
/// auth header value the request carried.
pub fn reportHttpFailure(comptime module: []const u8, rid: log.RequestId, status: ResponseStatus, body: []const u8, read_bound: usize, credential: []const u8) void {
    const print = credentialPrint(credential);
    const kept = if (body.len >= read_bound) model_error.withoutCutCredential(body, print) else body;
    var masked: model_error.MaskedFailure = .{};
    const shown = model_error.maskFailure(&masked, kept, print);
    log.errId(module, rid, "HTTP {d} {s}: body={s}", .{ status.code, status.name, shown });
    last_error.recordHttp(status.code, shown);
    model_error.noteHttpFailure(status.code, kept);
}

/// The secret part of an auth header value: `Bearer <key>` or the bare key.
fn credentialSecret(header_value: []const u8) []const u8 {
    const space = std.mem.lastIndexOfScalar(u8, header_value, ' ') orelse return header_value;
    return header_value[space + 1 ..];
}

/// What a stream keeps of the credential its request carried, to recognize it in
/// a later error frame: never its bytes, which a key update must not leave behind.
pub fn credentialPrint(header_value: []const u8) ?model_error.SecretPrint {
    return model_error.SecretPrint.of(credentialSecret(header_value));
}

/// The response head of a provider request, while its bytes are still valid.
/// Shared by the three provider clients so all report the same request id.
/// `credential` is the auth header value the request carried: a server that
/// echoes it does not get it past the structured detail.
pub fn noteResponseHead(status: u16, head: http.Client.Response.Head, credential: []const u8) void {
    model_error.noteResponseHead(status, upstreamRequestId(head), retryAfterFromHead(head), credentialSecret(credential));
}

/// The request id a support desk can look up. Gateways usually set their own
/// header beside the vendor's, and theirs is the one the user's account sees.
fn upstreamRequestId(head: http.Client.Response.Head) ?[]const u8 {
    const names = [_][]const u8{ "x-metask-request-id", "request-id", "x-request-id", "x-goog-request-id", "x-amzn-requestid", "x-ms-request-id" };
    for (names) |name| {
        var it = head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name) and header.value.len > 0) return header.value;
        }
    }
    return null;
}

/// The provider accepted the request: a failure before this one is over.
pub fn noteRequestAccepted() void {
    last_error.clear();
    model_error.clearFailure();
}

/// 流在报告"怎么停的"之前就结束(干净 EOF / 只有 `[DONE]`,却没有 stop_reason、
/// finish_reason、Responses 终止事件或 finishReason)的统一交代:日志 + last_error 现场 +
/// Run 级明细(`stream_interrupted` / `retryable`,带本次响应头的 status 与 request id,
/// issue #451)。这样的流不能当成完整回答——丢的可能正是 max_tokens(issue #269);调用方
/// (agent_loop)把它当流内失败,丢弃残片走同轮重试。取消/stall 判定在调用前已排除。
/// 四个流解析器共用(Messages、OpenAI chat 与 Responses、Gemini、Bedrock)。
pub fn reportStreamIncomplete(comptime module: []const u8, rid: log.RequestId) void {
    log.warnId(module, rid, "stream ended before reporting how it stopped (no terminal event): treated as a mid-stream failure", .{});
    last_error.recordNamed("Incomplete stream", "the response stream ended before it said how it stopped (stop_reason / finish_reason / end event); the answer may be cut off");
    // The server stated no failure: the stream it accepted just ended. That is
    // the connection giving no answer, as a drop or a stall is (agent_loop
    // `isSilentRetryFailure`), so the same request may well succeed.
    model_error.noteStreamFailure(.stream_interrupted, .retryable, "The response stream ended before it reported how it stopped.");
}

pub fn reportUnexpectedHtml(comptime module: []const u8, rid: log.RequestId, status: u16) void {
    log.warnId(module, rid, "HTTP {d} returned an HTML page instead of a model response", .{status});
    last_error.recordNamed("Unexpected HTML response", "Received an HTML web page instead of a model response. Check whether Wi-Fi sign-in is required or a proxy intercepted the connection.");
    model_error.noteUnexpectedHtml(status);
}

/// 重试 UI 上报回调(agent_loop 注入,把 attempt/max/delay 渲染成 "Retrying in Ns…")。
/// state 类型擦除(指向 stdout_writer 等);headless 传 null。
pub const RetryReporter = api_stream.RetryReporter;

pub const PreSendRenewFn = token_refresh_mod.PreSendRenewFn;
pub const AbortablePreSendRenewFn = token_refresh_mod.AbortablePreSendRenewFn;
pub const PreSendRenewal = token_refresh_mod.PreSendRenewal;

pub const ExpiredTokenRefresh = struct {
    ctx: *anyopaque,
    run: Client.RefreshFn,
    run_abortable: ?token_refresh_mod.AbortableRefreshFn = null,
};

pub const TokenRenewal = struct {
    before_send: ?PreSendRenewal = null,
    after_token_expired: ?ExpiredTokenRefresh = null,
};

/// The caller cancelled this request. A transport error read after a cancel
/// is the cancel's own doing (`Provider.cancel` shut the socket down), so the
/// provider clients answer `error.Aborted` instead of a network failure.
pub fn cancelled(abort: ?*const AbortSignal) bool {
    const signal = abort orelse return false;
    return signal.isAborted();
}

/// 可中断 sleep:分片 sleep(每 ≤50ms 查一次 abort)。返回 true=睡满,false=被 abort 打断。
pub fn interruptibleSleepMs(total_ms: u64, abort: ?*const AbortSignal) bool {
    const step_ms: u64 = 50;
    var slept: u64 = 0;
    while (slept < total_ms) {
        if (abort) |a| if (a.isAborted()) return false;
        const chunk = @min(step_ms, total_ms - slept);
        time.sleepMs(@intCast(chunk)); // 可移植睡眠(POSIX nanosleep / Windows Sleep)
        slept += chunk;
    }
    if (abort) |a| if (a.isAborted()) return false;
    return true;
}

/// API 客户端
pub const Client = struct {
    pub const RefreshFn = token_refresh_mod.RefreshFn;
    pub const AbortableRefreshFn = token_refresh_mod.AbortableRefreshFn;
    allocator: std.mem.Allocator,
    http_client: http.Client,
    observe_io: http_connection.ObservedIo,
    /// What every request authenticates with, read when its header is built
    /// (each attempt, retries included). A Session's clients share its
    /// replaceable cell (issue #336); the CLI's borrow fixed bytes.
    credential: credential_mod.Credential,
    /// **写务必走 setModel、跨线程读走 modelSnapshot(task#13)**:model 是 []const u8(ptr+len 两字),
    /// 非原子写。lead 主线程 switchModel(app.setModel→api_client.setModel)与后台 subagent 降级路径
    /// (owned_prov OOM 回退共享 api_client)的请求体读并发 → 撕裂 {new_ptr,old_len} 可致 OOB。mutex 串行。
    model: []const u8,
    model_mutex: sync.Mutex = .{},
    /// 完整的 messages endpoint URL。生产 = ANTHROPIC_API_URL;测试 = mock server URL。
    /// 通过 init 的 base_url_override 注入(L2 测试用)。
    base_url: []const u8,
    /// 模型 catalog——启动时 `probeModels` 填充。构造后为空，调 probeModels 再生效。
    catalog: Catalog,
    /// Host declarations about models' image input (issue #273) and token
    /// limits. They outrank the catalog and models.toml: the Host knows its
    /// own route. Owned; empty by default.
    host_capabilities: image_capability.Declarations = .{},
    /// 模型上下文窗口表(~/.metacode/models.toml)。precedence:Host 声明 > 命中此表 > catalog probe > 200K。
    /// App 持有,借用不拥有(null = 未挂,落 catalog)。
    model_context: ?*const @import("api/model_context.zig").ModelContext = null,
    /// 用户 CLI `--max-tokens N` 覆盖；null = 自动（catalog → fallback table → default）。
    max_tokens_override: ?u32 = null,
    reasoning_effort: ?types.ReasoningEffort = null,
    /// Provider-declared authentication for the selected offer (issue #16).
    /// Null keeps the historical `authorization: Bearer <key>` bytes exactly,
    /// so existing sessions and recorded cassettes are unaffected.
    auth_scheme: ?auth_header_mod.AuthScheme = null,
    /// Immutable Runtime-scoped model dialect lookup. Ordinary App/CLI clients
    /// use the built-in resolver; AgentRuntime injects its Snapshot resolver.
    dialect_resolver: dialect_mod.Resolver = .{},
    /// The dialect the route declares (`ModelOffer.dialect`): the bound model's
    /// entry declaration applies to `model` only, the route's to any model a
    /// request names. Empty infers it from the model name. Set with the route,
    /// like `auth_scheme`.
    declared_dialect: dialect_mod.DialectDeclaration = .{},
    abort_registry: provider_mod.RequestAbortRegistry = .{},
    /// 收头阶段空闲上限,见 DEFAULT_STREAM_IDLE_TIMEOUT_MS;init 时从 env 取,测试可直接改字段。
    stream_idle_timeout_ms: u64 = DEFAULT_STREAM_IDLE_TIMEOUT_MS,
    /// 正文阶段空闲上限的平覆盖;null = 按 max_tokens 自动(bodyIdleLimitMs)。init 时从 env 取。
    stream_body_idle_timeout_ms: ?u64 = null,
    connect_timeout_ms: u64 = DEFAULT_CONNECT_TIMEOUT_MS,
    connect_retry_budget_ms: u64 = CONNECT_RETRY_BUDGET_MS,
    connect_budget_clock_ms: ?*const fn () u64 = null,
    retry_base_ms: u64 = 0,
    request_setup_failure_injector: ?*RequestSetupFailureInjector = null,
    last_request_id: log.RequestId = .{ .bytes = .{0} ** 12 },
    last_http_status: u16 = 0,
    /// Numbers the last head-phase overflow body carried (cleared on the next
    /// accepted response). Read by the agent loop's context recovery.
    last_context_window_numbers: error_class.ContextWindowNumbers = .{},
    sends_cache_control: bool = true,
    /// Last gateway request id; overwritten at each response head. Borrowed
    /// metadata is copied so error responses are observable as well.
    server_request_id: [256]u8 = undefined,
    server_request_id_len: usize = 0,
    token_refresh: token_refresh_mod.TokenRefresh = .{},
    last_retry_attempt: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, api_key: []const u8, model: []const u8) Client {
        return initWithBaseUrl(allocator, io, api_key, model, null);
    }

    /// 测试用:允许覆盖 base_url(指向 MockServer)。生产代码用 init。
    pub fn initWithBaseUrl(
        allocator: std.mem.Allocator,
        io: std.Io,
        api_key: []const u8,
        model: []const u8,
        base_url_override: ?[]const u8,
    ) Client {
        const base_io = name_lookup.cancelable(http_connection.ObservedIo.unwrap(io));
        return .{
            .allocator = allocator,
            .http_client = http.Client{ .allocator = allocator, .io = base_io },
            .observe_io = http_connection.ObservedIo.init(base_io),
            .credential = .{ .fixed = api_key },
            .model = model,
            .base_url = base_url_override orelse ANTHROPIC_API_URL,
            .catalog = Catalog.init(allocator),
            .stream_idle_timeout_ms = streamIdleTimeoutMsFromEnv(),
            .stream_body_idle_timeout_ms = streamBodyIdleTimeoutMsFromEnv(),
        };
    }

    pub fn deinit(client: *Client) void {
        client.token_refresh.deinit(client.allocator);
        client.abort_registry.deinit(client.allocator);
        client.observe_io.unbind(&client.http_client);
        client.http_client.deinit();
        client.catalog.deinit();
        client.host_capabilities.deinit();
    }

    pub fn serverRequestId(client: *const Client) []const u8 {
        return client.server_request_id[0..client.server_request_id_len];
    }

    /// Install the provider's single-flight refresh seam. The callback must
    /// return an access token allocated with the allocator it is given; the
    /// client owns it until replaced or deinit. Keeping this seam at the
    /// transport boundary means replay uses the exact request bytes that
    /// already passed serialization.
    pub fn setRefreshCallback(client: *Client, ctx: *anyopaque, callback: RefreshFn) void {
        client.token_refresh.setRefreshCallback(ctx, callback);
    }

    pub fn setAbortableRefreshCallback(client: *Client, ctx: *anyopaque, callback: RefreshFn, abortable: ?AbortableRefreshFn) void {
        client.token_refresh.setAbortableRefreshCallback(ctx, callback, abortable);
    }

    // ── P0:Provider vtable 包装(AnthropicProvider = Client 的 thunk)─────────
    // Client.provider() 产出一个 Provider,其 fn-ptr 转调本 Client 的现有方法,行为零变化。
    // agent_loop 后续(P1)改收 AnthropicProvider 而非 *Client,解耦到接口。
    pub fn provider(client: *Client) AnthropicProvider {
        return .{
            .ctx = @ptrCast(client),
            .host_capabilities = &client.host_capabilities,
            .modelFn = &pModel,
            .sendStreamFn = &pSendStream,
            .sendStreamRetryFn = &pSendStreamRetry,
            .sendFn = &pSend,
            .cancelFn = &pCancel,
            .maxTokensFn = &pMaxTokens,
            .maxInputTokensFn = &pMaxInputTokens,
            .maxTokensForFn = &pMaxTokensFor,
            .maxInputTokensForFn = &pMaxInputTokensFor,
            .reasoningEffortFn = &pReasoningEffort,
            .setReasoningEffortFn = &pSetReasoningEffort,
            // Anthropic 不支持方言字段覆盖(Claude 无 prompt_cache_key/parallel_tool_calls/response_format 方言字段);
            // requestOverridesFn 走 default(返全 null),setRequestOverridesFn 留 null(setter 调用返 error)
            .supportsFn = &pSupports,
            .supportsForModelFn = &pSupportsForModel,
            .imageInputFn = &pImageInput,
            .visionModelsFn = &pVisionModels,
            .requestIdTextFn = &pRequestIdText,
            .serverRequestIdFn = &pServerRequestId,
            .httpStatusFn = &pHttpStatus,
            .retryAttemptFn = &pRetryAttempt,
            .lastContextWindowNumbersFn = &pLastContextWindowNumbers,
            .endpointIdFn = &pEndpointId,
            .routeFn = &pRoute,
            .waitRegistryFn = &pWaitRegistry,
            .bodyWaitEnabledFn = &pBodyWaitEnabled,
        };
    }
    fn pWaitRegistry(ctx: *anyopaque) ?*provider_mod.RequestAbortRegistry {
        return &asClient(ctx).abort_registry;
    }
    fn pBodyWaitEnabled(ctx: *anyopaque) bool {
        return asClient(ctx).stream_idle_timeout_ms != 0;
    }
    fn pRoute(ctx: *anyopaque) ?provider_mod.ProviderRoute {
        const client = asClient(ctx);
        return .{
            .kind = .anthropic,
            .base_url = client.base_url,
            .model = client.modelSnapshot(),
            // A replaceable credential is never lent: no delegable route.
            .credential = client.credential.lendable() orelse return null,
            .auth_scheme = client.auth_scheme,
        };
    }
    fn pLastContextWindowNumbers(ctx: *anyopaque) error_class.ContextWindowNumbers {
        return asClient(ctx).last_context_window_numbers;
    }
    fn pEndpointId(ctx: *anyopaque) []const u8 {
        return asClient(ctx).base_url;
    }
    fn pModel(ctx: *anyopaque) []const u8 {
        return asClient(ctx).modelSnapshot(); // task#13:一致读(避免撕裂)
    }
    fn pSendStream(ctx: *anyopaque, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, user_query: []const u8) anyerror!provider_mod.StreamHandle {
        const c = asClient(ctx);
        var sr = try c.sendMessageStreamFull(messages, system, tools, abort, model_override, tool_choice);
        sr.user_query = user_query;
        return boxHandle(c.allocator, sr);
    }
    fn pSendStreamRetry(ctx: *anyopaque, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, max_retries: u32, retry_base_ms: u64, reporter: ?RetryReporter, user_query: []const u8) anyerror!provider_mod.StreamHandle {
        const c = asClient(ctx);
        var sr = try c.sendMessageStreamFullRetry(messages, system, tools, abort, model_override, tool_choice, max_retries, retry_base_ms, reporter);
        sr.user_query = user_query;
        return boxHandle(c.allocator, sr);
    }
    /// 把按值返回的 StreamResponse 堆框 + 包成中立 StreamHandle(地址稳定,next 后不移动)。
    fn boxHandle(allocator: std.mem.Allocator, sr: StreamResponse) !provider_mod.StreamHandle {
        // 拷贝前断言:sr 的 event_iter 与 reader 未初始化(否则拷贝会把指向旧框 transfer_buf 的
        // reader 带进新框 → 悬挂)。send 路径返回的 sr 恒未初始化;此 assert 焊死该契约,防未来改坏。
        std.debug.assert(!sr.iter_initialized and sr.reader == null);
        const heap = allocator.create(StreamResponse) catch |err| {
            var cleanup = sr;
            cleanup.deinit();
            return err;
        };
        heap.* = sr;
        errdefer {
            heap.deinit();
            allocator.destroy(heap);
        }
        try heap.checkHtmlPortal();
        return heap.heapHandle();
    }
    fn pSend(ctx: *anyopaque, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, model_override: ?[]const u8) anyerror!ApiResponse {
        return asClient(ctx).sendMessageWithModel(messages, system, tools, model_override);
    }
    fn pCancel(ctx: *anyopaque, signal: *const AbortSignal) void {
        asClient(ctx).abort_registry.cancel(signal);
    }
    fn pMaxTokens(ctx: *anyopaque) u32 {
        return asClient(ctx).resolveMaxTokens();
    }
    fn pMaxInputTokens(ctx: *anyopaque) u32 {
        return asClient(ctx).resolveMaxInputTokens();
    }
    fn pMaxTokensFor(ctx: *anyopaque, model: []const u8) u32 {
        return asClient(ctx).resolveMaxTokensFor(model);
    }
    fn pMaxInputTokensFor(ctx: *anyopaque, model: []const u8) u32 {
        return asClient(ctx).resolveMaxInputTokensFor(model);
    }
    fn pReasoningEffort(ctx: *anyopaque) ?types.ReasoningEffort {
        return asClient(ctx).reasoning_effort;
    }
    fn pSetReasoningEffort(ctx: *anyopaque, effort: ?types.ReasoningEffort) void {
        asClient(ctx).reasoning_effort = effort;
    }
    fn pSupports(ctx: *anyopaque, cap: provider_mod.Capability) bool {
        // P2:走 capability 表(单一真相源),按当前 model 真判, 不再恒 true stub。
        return asClient(ctx).supportsForModel(cap, asClient(ctx).model);
    }
    fn pSupportsForModel(ctx: *anyopaque, cap: provider_mod.Capability, model: []const u8) bool {
        return asClient(ctx).supportsForModel(cap, model);
    }
    fn pImageInput(ctx: *anyopaque, model: []const u8) image_capability.Resolution {
        const profile = asClient(ctx).dialectFor(model).profileFor(.anthropic, model);
        return .{ .supported = profile.supports_image_input, .source = profile.image_input_source };
    }
    fn pVisionModels(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]const []const u8 {
        return asClient(ctx).catalog.visionModels(allocator);
    }

    /// 本 client 发往 `model` 时用的方言:注册表/插件解析出的 Dialect,再叠上 Host 或目录对
    /// image_input 的声明(Host 优先)和目录对思考开关的声明。**序列化守门与能力查询的唯一出口**——两条 send 路径和
    /// `supportsForModel` 都从这里拿 profile,声明不可能只影响其中一边。
    pub fn dialectFor(client: *const Client, model: []const u8) dialect_mod.Dialect {
        var dialect = client.dialect_resolver.resolve(.anthropic, client.declared_dialect.vendorFor(client.model, model), model);
        dialect.declareImageInput(client.host_capabilities.imageInputFor(model), client.catalog.imageInputFor(model));
        dialect.declareThinkingSwitch(client.catalog.thinkingSwitchFor(model));
        return dialect;
    }

    /// provider+model 能力,image_input 经 `dialectFor` 走目录覆盖后的 profile;其余能力
    /// 走 capability 表。
    pub fn supportsForModel(client: *const Client, cap: provider_mod.Capability, model: []const u8) bool {
        const capability = @import("api/capability.zig");
        return switch (cap) {
            .image_input => client.dialectFor(model).profileFor(.anthropic, model).supports_image_input,
            else => capability.supports(.anthropic, model, cap),
        };
    }
    fn pRequestIdText(ctx: *anyopaque) []const u8 {
        return asClient(ctx).last_request_id.asSlice();
    }
    fn pServerRequestId(ctx: *anyopaque) []const u8 {
        return asClient(ctx).serverRequestId();
    }
    fn pHttpStatus(ctx: *anyopaque) u16 {
        return asClient(ctx).last_http_status;
    }
    fn pRetryAttempt(ctx: *anyopaque) u32 {
        return asClient(ctx).last_retry_attempt;
    }
    inline fn asClient(ctx: *anyopaque) *Client {
        return @ptrCast(@alignCast(ctx));
    }

    /// 设置 CLI max_tokens 覆盖。null 恢复自动。
    pub fn setMaxTokensOverride(client: *Client, v: ?u32) void {
        client.max_tokens_override = v;
    }

    /// **切换 model(task#13)**:锁内写 {ptr,len} 一对,避免与跨线程读撕裂。app.setModel 唯一入口调它。
    pub fn setModel(client: *Client, m: []const u8) void {
        _ = client.model_mutex.lock();
        client.model = m;
        _ = client.model_mutex.unlock();
    }

    /// **跨线程一致读 model(task#13)**:锁内取 {ptr,len} 一对返回(避免撕裂)。请求体构造走它。
    pub fn modelSnapshot(client: *Client) []const u8 {
        _ = client.model_mutex.lock();
        defer _ = client.model_mutex.unlock();
        return client.model;
    }

    /// 按当前 model 解析真实使用的 max_tokens。
    pub fn resolveMaxTokens(client: *const Client) u32 {
        return client.resolveMaxTokensFor(client.model);
    }

    pub fn resolveMaxTokensFor(client: *const Client, model: []const u8) u32 {
        const listed = client.catalog.maxTokensFor(model, client.max_tokens_override);
        if (client.max_tokens_override != null) return listed;
        const declared = client.host_capabilities.maxTokensFor(model) orelse listed;
        return context_pressure.requestOutputTokens(declared, client.resolveMaxInputTokensFor(model));
    }

    /// 按当前 model 解析 input context window(用于 auto-compact 阈值,非 output max_tokens)。
    pub fn resolveMaxInputTokens(client: *const Client) u32 {
        return client.resolveMaxInputTokensFor(client.model);
    }

    pub fn resolveMaxInputTokensFor(client: *const Client, model: []const u8) u32 {
        // precedence:Host 声明 > ~/.metacode/models.toml 命中 > catalog(/v1/models probe)> 200K 默认。
        if (client.host_capabilities.maxInputTokensFor(model)) |declared| return declared;
        if (client.model_context) |mc| {
            if (mc.windowFor(model)) |w| return w;
        }
        return client.catalog.maxInputTokensFor(model);
    }

    /// 启动时探测 `/v1/models` → 填 catalog。失败静默（不报错，fallback 仍可用）。
    pub fn probeModels(client: *Client) void {
        const body = client.fetchModelsList() catch |err| {
            log.debug("catalog", "probeModels: {s} (falling back to local table)", .{@errorName(err)});
            return;
        };
        defer client.allocator.free(body);
        client.catalog.loadFromModelsListJson(body) catch |err| {
            log.debug("catalog", "parse /v1/models failed: {s}", .{@errorName(err)});
        };
    }

    /// GET <base>/v1/models with this client's route and credential: the body,
    /// owned by `client.allocator`.
    pub fn fetchModelsList(client: *Client) ![]u8 {
        return client.fetchModelsListWithin(MODELS_PAGE_TIMEOUT_MS);
    }

    pub fn fetchModelsListWithin(client: *Client, page_timeout_ms: u32) ![]u8 {
        client.observe_io.bind(&client.http_client);
        var status: u16 = 0;
        defer if (status != 0) {
            client.last_http_status = status;
        };
        return getModelsList(client.allocator, &client.http_client, client.base_url, .{ .credential = .{
            .credential = client.credential,
            .scheme = client.auth_scheme,
        } }, &status, page_timeout_ms);
    }

    /// 发送非流式消息请求
    pub fn sendMessage(
        client: *Client,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
    ) !ApiResponse {
        return client.sendMessageWithModel(messages, system, tools, null);
    }

    pub fn sendMessageWithModel(
        client: *Client,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
        model_override: ?[]const u8,
    ) !ApiResponse {
        const effective_model = model_override orelse client.modelSnapshot();
        const max_tokens = client.resolveMaxTokensFor(effective_model); // task#13:用同一 effective_model 快照(不再单读 client.model 撕裂)
        const result = while (true) {
            const sent_cache_control = client.sends_cache_control;
            const req_body = try json_mod.serializeMessagesRequestWithDialect(.{
                .model = effective_model,
                .max_tokens = max_tokens,
                .messages = messages,
                .system = system,
                .stream = false,
                .tools = tools,
                .reasoning_effort = client.reasoning_effort,
                .cache_control = client.cacheControl(),
            }, client.allocator, client.dialectFor(effective_model));
            defer client.allocator.free(req_body);
            break client.doRequestWithAuthReplay(req_body, false, null, null, max_tokens) catch |err| {
                if (client.retriesWithoutCacheControl(err, sent_cache_control)) {
                    model_error.nextSendIs(.cache_control_retry);
                    continue;
                }
                return err;
            };
        };
        switch (result) {
            .full_body => |fb| {
                defer client.allocator.free(fb.body);
                log.debugId("client", fb.id, "response body ({d} bytes):\n{s}", .{ fb.body.len, fb.body });
                var response = try parseApiResponse(fb.body, client.allocator);
                response.server_request_id = fb.server_request_id;
                return response;
            },
            .streaming_response => unreachable,
        }
    }

    /// 发送流式消息请求，返回流式响应迭代器
    pub fn sendMessageStream(
        client: *Client,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
    ) !StreamResponse {
        return client.sendMessageStreamAbortable(messages, system, tools, null);
    }

    /// 带 AbortSignal 的流式请求。abort 在网络读取阶段通过 EventIterator 的检查点生效。
    pub fn sendMessageStreamAbortable(
        client: *Client,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
        abort: ?*const AbortSignal,
    ) !StreamResponse {
        return client.sendMessageStreamFull(messages, system, tools, abort, null, null);
    }

    /// 完整签名:支持 per-call model_override(subagent 用 def.zig 的 model 字段覆盖父 model)。
    /// model_override = null → 用 client.modelSnapshot();非 null → 用 override。
    /// **task#13**:max_tokens 用与 .model **同一** effective_model(resolveMaxTokensFor(effective_model)),
    /// 即请求内一致(override 时 max_tokens 也按 override model 查,与实际发送的 model 匹配,更正确);
    /// 且不再在 .model 快照后紧接着单独裸读 client.model(避免跨线程撕裂 {new_ptr,old_len} OOB)。
    pub fn sendMessageStreamFull(
        client: *Client,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
        abort: ?*const AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?json_mod.ToolChoice,
    ) !StreamResponse {
        return client.sendMessageStreamFullAttempt(messages, system, tools, abort, model_override, tool_choice, null);
    }

    fn sendMessageStreamFullAttempt(
        client: *Client,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
        abort: ?*const AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?json_mod.ToolChoice,
        retry_hint: ?*RetryHint,
    ) !StreamResponse {
        const effective_model = model_override orelse client.modelSnapshot();
        const dialect = client.dialectFor(effective_model);
        // 图像 tool_result 是发原生块还是占位文本,由序列化器**实际**报告(插件方言可以在
        // profile 声称支持时仍拒绝发图),随流句柄回传给 agent_loop 的送达水位。
        var report = json_mod.SerializationReport{};
        defer report.deinit(client.allocator);
        const max_tokens = client.resolveMaxTokensFor(effective_model); // task#13:用同一 effective_model 快照(不再单读 client.model 撕裂)
        const result = while (true) {
            const sent_cache_control = client.sends_cache_control;
            report.deinit(client.allocator);
            report = .{};
            const req_body = try json_mod.serializeMessagesRequestWithDialectReport(.{
                .model = effective_model,
                .max_tokens = max_tokens,
                .messages = messages,
                .system = system,
                .stream = true,
                .tools = tools,
                .tool_choice = tool_choice,
                .reasoning_effort = client.reasoning_effort,
                .cache_control = client.cacheControl(),
            }, client.allocator, dialect, &report);
            model_error.noteReplayed(report.replayed());
            // doRequest 内部 sendBodyComplete 是同步全发,返回后 body 即可释放(stream/error 都)。
            defer client.allocator.free(req_body);
            break client.doRequestWithAuthReplay(req_body, true, abort, retry_hint, max_tokens) catch |err| {
                if (client.retriesWithoutCacheControl(err, sent_cache_control)) {
                    model_error.nextSendIs(.cache_control_retry);
                    continue;
                }
                return err;
            };
        };
        switch (result) {
            .streaming_response => |r| {
                var sr = StreamResponse.init(client.allocator, r, abort);
                // sr owns the accepted response from here: an allocation failure
                // below must release it instead of leaking the connection.
                errdefer sr.deinit();
                sr.image_placeholder_ids = try report.placeholder_ids.toOwnedSlice(client.allocator);
                sr.request_prefix = report.request_prefix;
                sr.signed_thinking_sent = report.signed_thinking_sent;
                return sr;
            },
            .full_body => unreachable,
        }
    }

    fn cacheControl(client: *const Client) ?json_mod.CacheControl {
        return if (client.sends_cache_control) .{} else null;
    }

    fn retriesWithoutCacheControl(client: *const Client, err: anyerror, sent_cache_control: bool) bool {
        return err == error.HttpError and sent_cache_control and !client.sends_cache_control;
    }

    fn doRequestWithAuthReplay(
        client: *Client,
        body: []const u8,
        streaming: bool,
        abort: ?*const AbortSignal,
        retry_hint: ?*RetryHint,
        max_tokens: u32,
    ) !RequestResult {
        client.last_retry_attempt = 0;
        try client.token_refresh.renewBeforeSendAbortable(client.allocator, &client.credential, &client.base_url, abort, "client");
        // The error paths below return an error held in a variable, never a
        // literal `error.X`: in a function returning the 8 KiB RequestResult a
        // literal costs a constant that size (doc/PERF_MEMORY_PRINCIPLES.md §3g).
        var result = client.doRequest(body, streaming, abort, retry_hint, max_tokens) catch |err| {
            if (err != error.TokenExpired and err != error.CredentialRejected) return err;
            try client.token_refresh.refreshExpiredAbortable(client.allocator, &client.credential, &client.base_url, abort);
            client.last_retry_attempt = 1;
            model_error.nextSendIs(.token_replay);
            // No event has been delivered: the body is still the exact slice
            // produced by the serializer, so this is a byte-for-byte replay.
            var replay_result = client.doRequest(body, streaming, abort, retry_hint, max_tokens) catch |replay_err|
                return if (replay_err == error.TokenExpired or replay_err == error.CredentialRejected) error.Unauthorized else replay_err;
            if (streaming) replay_result.streaming_response.retry_attempt = 1;
            return replay_result;
        };
        if (streaming) result.streaming_response.retry_attempt = 0;
        return result;
    }

    /// 建连阶段重试包装(对齐 CC withRetry)。仅覆盖 sendMessageStreamFull(建连+收头),
    /// 此时流尚未消费、未输出任何文本 → 从头重发安全。可重试错误(瞬态网络/429/5xx)按
    /// 指数退避重试,最多 max_retries 次;UI 经 reporter 回调(前 3 次由 reporter 自行降噪)。
    /// retry_base_ms=0 时用默认 RETRY_BASE_MS(测试注入小值避免真 sleep)。
    pub fn sendMessageStreamFullRetry(
        client: *Client,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
        abort: ?*const AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?json_mod.ToolChoice,
        max_retries: u32,
        retry_base_ms: u64,
        reporter: ?RetryReporter,
    ) !StreamResponse {
        const effective_base = if (retry_base_ms > 0) retry_base_ms else client.retry_base_ms;
        var retry = ConnectRetryFor("client").initWithBudget(max_retries, effective_base, reporter, abort, client.connect_retry_budget_ms);
        retry.awake_clock_ms = client.connect_budget_clock_ms;
        while (true) {
            var retry_hint = RetryHint{};
            if (client.sendMessageStreamFullAttempt(messages, system, tools, abort, model_override, tool_choice, &retry_hint)) |stream| {
                return stream;
            } else |err| try retry.afterFailure(err, retry_hint.delay_ms);
        }
    }

    /// `max_tokens` = 本请求实际发送的输出预算,只用于推正文阶段空闲上限(bodyIdleLimitMs)。
    fn doRequest(
        client: *Client,
        body: []const u8,
        streaming: bool,
        abort: ?*const AbortSignal,
        retry_hint: ?*RetryHint,
        max_tokens: u32,
    ) !RequestResult {
        var result: RequestResult = undefined;
        try client.doRequestInto(&result, body, streaming, abort, retry_hint, max_tokens);
        return result;
    }

    /// `doRequest` writing its result to `out`. In a function returning the
    /// 8 KiB RequestResult, each `return error.X` would copy a constant of
    /// that size, one per error name (doc/PERF_MEMORY_PRINCIPLES.md §3g).
    fn doRequestInto(
        client: *Client,
        out: *RequestResult,
        body: []const u8,
        streaming: bool,
        abort: ?*const AbortSignal,
        retry_hint: ?*RetryHint,
        max_tokens: u32,
    ) !void {
        const rid = log.genRequestId();
        client.last_request_id = rid;
        const t_start = timestampMs();
        model_error.noteSend(body);

        // 凭据及其任何片段都不得进入日志/eval artifact。
        log.infoId("client", rid, "POST {s} model={s} streaming={} body_bytes={d} reasoning_effort={s}", .{
            client.base_url,
            client.model,
            streaming,
            body.len,
            if (client.reasoning_effort) |effort| effort.name() else "default",
        });
        log.debugId("client", rid, "request body:\n{s}", .{body});

        // record/replay(Stage 7):录请求 body(开启新一轮 cassette)。dir 未设时 no-op。
        @import("core/recorder.zig").recordRequest(body);

        const uri = std.Uri.parse(client.base_url) catch {
            log.errId("client", rid, "invalid url", .{});
            return error.InvalidUrl;
        };

        // Request 必须 heap-allocate：Response 内含 *Request，生命周期要覆盖 stream
        // 读取过程。若放栈上，doRequest 返回后 *Request 悬挂 → stream.next() 踩到
        // 新栈内容 segfault（ReleaseSmall 紧凑栈 reuse 下必炸）。
        const req_ptr = client.allocator.create(http.Client.Request) catch |err| {
            log.errId("client", rid, "alloc request: {s}", .{@errorName(err)});
            return error.RequestFailed;
        };
        errdefer client.allocator.destroy(req_ptr);

        var connection_lease = try connection_gate.acquire(abort);
        defer connection_lease.release();

        if (client.request_setup_failure_injector) |injector| {
            if (injector.take()) |injected| {
                const err = requestSetupError(injected, injector.os_tag);
                log.errId("client", rid, "request setup injected failure: {s}", .{@errorName(err)});
                return classifyDirectSetupError(err, false);
            }
        }

        // The credential is read now, with the connection slot held and the
        // request about to open (issue #336): a request that waited for a slot
        // carries a credential published while it waited. OAuth access tokens
        // can be longer than a small stack buffer, so the header value is
        // allocated and scrubbed after request setup.
        const auth = client.credential.header(client.allocator, client.auth_scheme) catch |err| {
            log.errId("client", rid, "auth header materialization failed: {s}", .{@errorName(err)});
            return credential_mod.requestError(err);
        };
        defer secureFree(client.allocator, auth.value);

        // keep_alive=false:长驻(serve)复用连接池,空闲后服务端关连接,首个 sendBody 撞
        // WriteFailed → 重试风暴(isTransientNetworkError 注释的病根)。新连接的握手洪峰由
        // process-wide connection_gate(MAX_CONNECTING_REQUESTS) 限制，不重新引入陈旧池连接。
        // std 只在收到响应头后才执行 keep_alive=false:receiveHead 失败它自己关连接,
        // 发送失败的连接靠 http_connection 丢弃。
        client.observe_io.bind(&client.http_client);
        const manager = try http_connection.managerClient(&client.http_client, uri, auth.value);
        errdefer http_connection.releaseManagerClient(manager);
        var proxy_diag: http_proxy.Diagnostic = .{};
        const proxied = if (manager == null) http_proxy.openClient(&client.http_client, uri, &proxy_diag) catch |err| {
            return requestProxyFailure("client", rid, err, proxy_diag.variable);
        } else null;
        errdefer http_proxy.releaseClient(proxied);
        const transport = manager orelse if (proxied) |p| &p.client else &client.http_client;
        req_ptr.* = http_connection.openTransportRequestWithTimeout(transport, .POST, uri, .{
            .keep_alive = false,
            // The key rides in a header; a redirect would carry it to another host.
            .redirect_behavior = no_redirects,
            // The body is read raw (`response.reader`), so ask for it
            // uncompressed: std's default offers gzip, and a server that
            // takes the offer (DeepSeek, #467) sends bytes the SSE parser
            // cannot read.
            .headers = .{ .accept_encoding = .omit },
            .extra_headers = &.{
                .{ .name = "anthropic-version", .value = "2023-06-01" },
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = auth.name, .value = auth.value },
            },
        }, abort, effectiveConnectTimeoutMs(client.stream_idle_timeout_ms, client.connect_timeout_ms), proxied != null) catch |raw_err| {
            if (raw_err == error.Aborted or cancelled(abort)) {
                log.warnId("client", rid, "request setup cancelled ({s}) → Aborted", .{@errorName(raw_err)});
                return error.Aborted;
            }
            return requestSetupFailureVia("client", rid, proxied, raw_err);
        };
        // errdefer 销毁顺序：先 req.deinit()（释放连接/缓冲），再 destroy 槽位。
        errdefer req_ptr.deinit();
        // Ask the server to keep the connection open; `keep_alive = false`
        // still closes it once the answer is read (#573).
        http_connection.keepServerOpen(req_ptr);
        // 总是登记:abort 路由(有 signal 时)+ 空闲监视(idle limit > 0 时)。收头阶段的等待也
        // 由同一只表计时——请求发出后对端一个字节都不回同样是 stall。
        try client.abort_registry.registerMonitored(
            client.allocator,
            abort,
            req_ptr,
            shutdownRequest,
            client.stream_idle_timeout_ms,
        );
        errdefer client.abort_registry.unregister(req_ptr);

        // 发送 body。失败的连接由 http_connection 标为 closing:std 会把收头前失败的连接
        // 放回池里,重试会一直拿到同一条死连接(见 api/http_connection.zig)。
        http_connection.sendBodyComplete(req_ptr, body) catch |err| {
            // 取消优先于传输层错误分类:cancel 关闭了 socket,写才失败的。
            if (cancelled(abort)) return error.Aborted;
            if (client.abort_registry.stalled(req_ptr)) |stall| {
                reportHeadStall("client", rid, stall);
                return error.HeadTimeout;
            }
            log.errId("client", rid, "sendBody failed: {s}", .{@errorName(err)});
            if (isTransientNetworkError(err)) {
                last_error.recordNamed("Connection failed", @errorName(err));
                notePostConnectFailure(err);
                if (err == error.TlsInitializationFailed) return err;
                return error.TransientNetwork;
            }
            notePostConnectFailure(err);
            return error.RequestFailed;
        };

        // 读取响应头
        var redirect_buf: [4096]u8 = undefined;
        const http_response = http_connection.receiveHead(req_ptr, &redirect_buf) catch |err| {
            // 等响应头时被取消:cancel 关闭了 socket,不是网络故障(issue #434)。
            if (cancelled(abort)) {
                log.warnId("client", rid, "receiveHead failed after cancel ({s}) → Aborted", .{@errorName(err)});
                return error.Aborted;
            }
            if (client.abort_registry.stalled(req_ptr)) |stall| {
                reportHeadStall("client", rid, stall);
                return error.HeadTimeout;
            }
            log.errId("client", rid, "receiveHead failed: {s}", .{@errorName(err)});
            // 网络瞬态错误(服务端关连接等)上抛区分性 error,让重试层识别;非瞬态塌缩 RequestFailed。
            if (isTransientNetworkError(err)) {
                last_error.recordNamed("Connection failed", @errorName(err));
                notePostConnectFailure(err);
                if (err == error.TlsInitializationFailed) return err;
                return error.TransientNetwork;
            }
            notePostConnectFailure(err);
            return error.RequestFailed;
        };
        const status = ResponseStatus.capture(&http_response);
        client.last_http_status = status.code;
        const server_request_id_len = copyMetaskRequestId(&client.server_request_id, http_response.head.bytes);
        client.server_request_id_len = server_request_id_len;
        noteResponseHead(status.code, http_response.head, auth.value);
        // DNS/TCP/TLS + request-head phase is complete; active streaming must not consume a slot.
        connection_lease.release();

        if (retry_hint) |hint| hint.delay_ms = retryAfterFromHead(http_response.head);

        const header_ms = timestampMs() - t_start;
        log.infoId("client", rid, "HTTP {d} {s} header_latency_ms={d}", .{
            status.code,
            status.name,
            header_ms,
        });

        switch (classifyHttpStatus(status.code)) {
            // 成功即清陈旧错误现场——否则后续无记录的失败路径(如 mid-stream 断连)
            // 会把几轮前的无关错误当死因端给用户。
            .ok => {
                noteRequestAccepted();
                client.last_context_window_numbers = .{};
            },
            .failure => |failure| {
                // The head's bytes are reused by the body read below.
                var location_buf: [@import("api/http_status.zig").REDIRECT_LOCATION_BYTES]u8 = undefined;
                if (copyRedirectLocation(&http_response, &location_buf)) |location| {
                    // Unread, as in the other two clients: the report says where it
                    // points, and a 3xx body only repeats that.
                    reportRedirect("client", rid, status, location, auth.value);
                    client.last_context_window_numbers = .{};
                    return resolveHttpFailure(failure, .{});
                }
                // Read every other error body exactly once while the request reader is alive.
                // Cleanup remains with the surrounding errdefers; do not deinit/destroy here.
                const body_info = logErrorBody(req_ptr, rid, status, http_response, auth.value);
                client.last_context_window_numbers = body_info.context_window_numbers;
                if (body_info.cache_control_rejected and client.sends_cache_control) {
                    client.sends_cache_control = false;
                    log.warnId("client", rid, "provider rejected cache_control; resending without it for the rest of the session", .{});
                }
                return resolveHttpFailure(failure, body_info);
            },
        }
        // 响应头已接受 → 正文阶段:切到按 max_tokens 放大的上限(见 bodyIdleLimitMs)。收头阶段的
        // 严上限从此不再适用于这条连接;字节级续命由 LivenessReader 负责。
        const body_idle_limit_ms = bodyIdleLimitMs(client.stream_body_idle_timeout_ms, client.stream_idle_timeout_ms, max_tokens);
        client.abort_registry.setIdleLimit(req_ptr, body_idle_limit_ms, if (streaming) .sse else .whole);
        log.debugId("client", rid, "body idle limit {d}ms (head limit {d}ms, max_tokens {d})", .{ body_idle_limit_ms, client.stream_idle_timeout_ms, max_tokens });
        const content_kind = html_portal.classifyContentType(http_response.head.content_type, .sse_or_json);

        if (streaming) {
            // 所有权转给调用方：StreamResult.request 拥有 req_ptr，StreamResponse.deinit
            // 负责 req_ptr.deinit() + destroy。
            out.* = .{
                .streaming_response = .{
                    .request = req_ptr,
                    .manager_client = manager,
                    .proxied_client = proxied,
                    .response = http_response,
                    .transfer_buf = undefined,
                    .id = rid,
                    .abort_registry = &client.abort_registry,
                    .server_request_id = client.server_request_id,
                    .server_request_id_len = client.server_request_id_len,
                    .http_status = status.code,
                    .content_kind = content_kind,
                    .credential = credentialPrint(auth.value),
                },
            };
            return;
        }

        // 非流式：读取完整 body；结束后立即 deinit+destroy req_ptr（不再返回）
        var transfer_buf: [8192]u8 = undefined;
        const raw_body_reader = http_connection.bodyReader(&http_response, &transfer_buf);
        // 字节级续命(同流式路径):大 body 分多次 recv 到达,每次都是活着的证据。
        var liveness_buf: [8192]u8 = undefined;
        // 非流式 body 里没有保活,每个字节都是进展。
        var liveness = liveness_reader.LivenessReader.init(raw_body_reader, &client.abort_registry, req_ptr, &liveness_buf, .bytes_are_progress);
        var portal_replay: html_portal.ReplayReader = undefined;
        const body_reader = html_portal.inspectClassified(&portal_replay, &liveness.interface, content_kind, .sse_or_json) catch |err| {
            if (abort) |a| if (a.isAborted()) {
                log.warnId("client", rid, "read body failed after cancel ({s}) → Aborted", .{@errorName(err)});
                return error.Aborted;
            };
            if (client.abort_registry.stalled(req_ptr)) |stall| {
                reportBodyStall("client", rid, stall);
                return error.StreamStalled;
            }
            if (err == error.UnexpectedHtmlResponse) {
                reportUnexpectedHtml("client", rid, status.code);
                return error.UnexpectedHtmlResponse;
            }
            log.errId("client", rid, "read body failed: {s}", .{@errorName(err)});
            return error.RequestFailed;
        };
        const response_body = body_reader.allocRemaining(client.allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
            // 取消优先于传输层错误分类:cancel 关闭了 socket,读才失败的。
            if (abort) |a| if (a.isAborted()) {
                log.warnId("client", rid, "read body failed after cancel ({s}) → Aborted", .{@errorName(err)});
                return error.Aborted;
            };
            if (client.abort_registry.stalled(req_ptr)) |stall| {
                reportBodyStall("client", rid, stall);
                return error.StreamStalled;
            }
            log.errId("client", rid, "read body failed: {s}", .{@errorName(err)});
            return error.RequestFailed;
        };
        client.abort_registry.unregister(req_ptr);
        req_ptr.deinit();
        client.allocator.destroy(req_ptr);
        http_connection.releaseManagerClient(manager);
        http_proxy.releaseClient(proxied);
        log.infoId("client", rid, "response complete bytes={d} total_ms={d}", .{ response_body.len, timestampMs() - t_start });
        out.* = .{ .full_body = .{ .body = response_body, .id = rid, .server_request_id = client.serverRequestId() } };
    }
};

/// GET `<base>/v1/models`, where `messages_url` is the route's
/// `<base>/v1/messages`: the body, owned by `allocator`. `status` receives the
/// HTTP status once a response head arrived. Free of `Client` state, so a
/// background refresh can run it on an HTTP client of its own.
/// How a models-list request authenticates: a header its caller built (the
/// models cache), or a client's credential, read for each page once that
/// page's connection slot is held, as every other request reads it.
pub const ModelsAuth = union(enum) {
    header: http.Header,
    credential: struct {
        credential: credential_mod.Credential,
        scheme: ?auth_header_mod.AuthScheme,
    },
};

pub const MODELS_PAGE_TIMEOUT_MS: u32 = 10_000;
pub const STARTUP_PROBE_TIMEOUT_MS: u32 = 2_000;

pub fn getModelsList(
    allocator: std.mem.Allocator,
    http_client: *http.Client,
    messages_url: []const u8,
    auth: ModelsAuth,
    status: *u16,
    page_timeout_ms: u32,
) ![]u8 {
    const suffix = "/v1/messages";
    if (!std.mem.endsWith(u8, messages_url, suffix)) return error.UnexpectedUrl;
    const base = messages_url[0 .. messages_url.len - suffix.len];
    const url = try std.fmt.allocPrint(allocator, "{s}/v1/models", .{base});
    defer allocator.free(url);

    // Every page of the list (`has_more` + `last_id`): a gateway may serve a
    // key's models over several, and the first alone drops the rest. A
    // single page comes back byte for byte; a continuation that fails keeps
    // the pages already read.
    const deadline_ms = time.nowMs() + @as(i64, @intCast(page_timeout_ms));
    const first = try getModelsPageWithin(allocator, http_client, url, auth, status, page_timeout_ms);
    var pages: std.ArrayList([]u8) = .empty;
    defer {
        for (pages.items) |page| allocator.free(page);
        pages.deinit(allocator);
    }
    pages.append(allocator, first) catch {
        allocator.free(first);
        return error.OutOfMemory;
    };
    while (pages.items.len < models_pages.MAX_PAGES) {
        const remaining = deadline_ms - time.nowMs();
        if (remaining <= 0) break;
        const cursor = (try models_pages.nextCursor(allocator, pages.items[pages.items.len - 1])) orelse break;
        defer allocator.free(cursor);
        const next_url = try models_pages.continuationUrl(allocator, url, cursor);
        defer allocator.free(next_url);
        const budget_ms: u32 = @intCast(@min(remaining, @as(i64, page_timeout_ms)));
        var page_status: u16 = 0;
        const page = getModelsPageWithin(allocator, http_client, next_url, auth, &page_status, budget_ms) catch break;
        pages.append(allocator, page) catch {
            allocator.free(page);
            return error.OutOfMemory;
        };
    }
    if (pages.items.len == 1) {
        const only = pages.items[0];
        pages.clearRetainingCapacity();
        return only;
    }
    return models_pages.merge(allocator, pages.items);
}

fn getModelsPageWithin(
    allocator: std.mem.Allocator,
    http_client: *http.Client,
    url: []const u8,
    auth: ModelsAuth,
    status: *u16,
    limit_ms: u32,
) ![]u8 {
    return deadline_race.run(http_client.io, limit_ms, getModelsPage, .{ allocator, http_client, url, auth, status }, discardLatePage) catch |err| return err;
}

fn discardLatePage(args: deadline_race.Args(getModelsPage), late: deadline_race.Answer(getModelsPage)) void {
    const page = late catch return;
    args[0].free(page);
}

/// One GET of a `/v1/models` page at `url`.
fn getModelsPage(
    allocator: std.mem.Allocator,
    http_client: *http.Client,
    url: []const u8,
    auth: ModelsAuth,
    status: *u16,
) ![]u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;

    var connection_lease = connection_gate.acquire(null) catch return error.RequestFailed;
    defer connection_lease.release();
    var built: ?auth_header_mod.Header = null;
    defer if (built) |header| secureFree(allocator, header.value);
    const header: http.Header = switch (auth) {
        .header => |fixed| fixed,
        .credential => |source| blk: {
            built = source.credential.header(allocator, source.scheme) catch return error.RequestFailed;
            break :blk .{ .name = built.?.name, .value = built.?.value };
        },
    };
    const manager = try http_connection.managerClient(http_client, uri, header.value);
    defer http_connection.releaseManagerClient(manager);
    var proxy_diag: http_proxy.Diagnostic = .{};
    const proxied = if (manager == null) http_proxy.openClient(http_client, uri, &proxy_diag) catch |err| {
        log.warn("client", "proxy setup failed ({s}): {s}", .{ proxy_diag.variable, @errorName(err) });
        return error.RequestFailed;
    } else null;
    defer http_proxy.releaseClient(proxied);
    const transport = manager orelse if (proxied) |p| &p.client else http_client;
    var req = http_connection.callTransportRequestMode(transport, .GET, uri, .{
        .keep_alive = false, // 同 POST:不复用陈旧连接
        .redirect_behavior = no_redirects, // 同 POST:key 不随重定向去别的主机
        .extra_headers = &.{
            .{ .name = "anthropic-version", .value = "2023-06-01" },
            header,
        },
    }, proxied != null) catch |err| {
        if (proxied) |p| log.warn("client", "proxy request failed ({s}): {s}", .{ p.variable, @errorName(err) });
        return error.RequestFailed;
    };
    defer req.deinit();
    // As the stream request (#573): std does not check a `content-length`
    // body for a cut, so a list the proxy cut short read as a complete one.
    http_connection.keepServerOpen(&req);

    http_connection.sendBodiless(&req) catch return error.RequestFailed;
    var redirect_buf: [4096]u8 = undefined;
    const http_response = http_connection.receiveHead(&req, &redirect_buf) catch return error.RequestFailed;
    const response_status = ResponseStatus.capture(&http_response);
    status.* = response_status.code;
    connection_lease.release();
    if (!response_status.isOk()) return error.HttpError;

    var transfer_buf: [8192]u8 = undefined;
    const body_reader = http_connection.bodyReader(&http_response, &transfer_buf);
    return body_reader.allocRemaining(allocator, std.Io.Limit.limited(1024 * 1024)) catch return error.RequestFailed;
}

fn shutdownRequest(raw: *anyopaque) void {
    const request: *http.Client.Request = @ptrCast(@alignCast(raw));
    provider_mod.abortHttpRequest(request);
}

/// `std.http` preserves unknown response headers in Head.bytes but only
/// promotes a small standard subset to fields.  Scan the raw head so Metask's
/// vendor request id is captured case-insensitively on every response.
fn copyMetaskRequestId(dst: *[256]u8, raw_head: []const u8) usize {
    var lines = std.mem.splitSequence(u8, raw_head, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "x-metask-request-id")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const n = @min(value.len, dst.len);
        @memcpy(dst[0..n], value[0..n]);
        return n;
    }
    return 0;
}

fn secureFree(allocator: std.mem.Allocator, buf: []u8) void {
    @memset(buf, 0);
    allocator.free(buf);
}

/// 毫秒时间戳（monotonic），用于测量请求延迟。失败返 0。可移植走 util/time。
fn timestampMs() u64 {
    const ms = time.nowMs();
    return if (ms < 0) 0 else @intCast(ms);
}

fn awakeTimestampMs() u64 {
    const ms = time.awakeNowMs();
    return if (ms < 0) 0 else @intCast(ms);
}

const HttpFailure = enum {
    unauthorized,
    rate_limited,
    server_error,
    bad_gateway,
    service_unavailable,
    generic,
};

const HttpDisposition = union(enum) {
    ok,
    failure: HttpFailure,
};

pub const HttpFailureError = error{
    TokenExpired,
    CredentialRejected,
    Unauthorized,
    RateLimited,
    ServerError,
    BadGateway,
    ServiceUnavailable,
    ContextWindowExceeded,
    HttpError,
};

/// Total interpretation of the open HTTP status code domain into a closed,
/// provider-owned disposition.
fn classifyHttpStatus(status_code: u16) HttpDisposition {
    return switch (status_code) {
        200 => .ok,
        401 => .{ .failure = .unauthorized },
        429 => .{ .failure = .rate_limited },
        408, 500, 507, 520 => .{ .failure = .server_error },
        502, 504, 522, 524 => .{ .failure = .bad_gateway },
        503, 529 => .{ .failure = .service_unavailable },
        else => .{ .failure = .generic },
    };
}

/// Exhaustive mapping over the closed provider failure set. Adding a new
/// failure category forces this function to make an explicit error decision.
fn resolveHttpFailure(failure: HttpFailure, body: ErrorBodyInfo) HttpFailureError {
    return switch (failure) {
        .unauthorized => if (body.token_expired)
            error.TokenExpired
        else if (body.credential_rejected)
            error.CredentialRejected
        else
            error.Unauthorized,
        .rate_limited => error.RateLimited,
        .server_error => error.ServerError,
        .bad_gateway => error.BadGateway,
        .service_unavailable => error.ServiceUnavailable,
        .generic => if (body.context_window_exceeded)
            error.ContextWindowExceeded
        else
            error.HttpError,
    };
}

/// HTTP 错误现场:唯一失败分支在这里读取一次响应 body(截断 2KB)并以 err 级打日志。
/// 必须在 req_ptr.deinit() 之前调用(reader 还活着)。
fn logErrorBody(
    req_ptr: *http.Client.Request,
    rid: log.RequestId,
    status: ResponseStatus,
    http_response: http.Client.Response,
    credential: []const u8,
) ErrorBodyInfo {
    var err_body: [2048]u8 = undefined;
    const preview = readErrorBody(req_ptr, http_response.head, &err_body);
    reportHttpFailure("client", rid, status, preview, err_body.len, credential);
    return errorBodyInfo(status.code, preview);
}

/// What a non-2xx body tells the request lifecycle. Read with the same
/// classifier `model_error` uses, so a body the structured detail calls
/// `context_window` is the one the provider answers `ContextWindowExceeded` for.
pub fn errorBodyInfo(status_code: u16, preview: []const u8) ErrorBodyInfo {
    const context_window_exceeded = error_class.isContextWindowExceeded(preview);
    return .{
        .context_window_exceeded = context_window_exceeded,
        .context_window_numbers = if (context_window_exceeded) error_class.parseContextWindowNumbers(preview) else .{},
        .token_expired = status_code == 401 and hasErrorCode(preview, "token_expired"),
        .credential_rejected = status_code == 401 and
            (hasErrorCode(preview, "invalid_api_key") or hasErrorCode(preview, "invalid_token")),
        .cache_control_rejected = status_code == 400 and std.mem.indexOf(u8, preview, "cache_control") != null and
            std.mem.indexOf(u8, preview, "not supported") != null,
    };
}

/// The error a provider request ends with for a non-2xx head, and what its
/// body said. Shared by the provider clients so a 429, a 503 or an overflow
/// is the same error on every protocol (issue #434).
pub fn httpFailureError(status_code: u16, body: ErrorBodyInfo) HttpFailureError {
    return switch (classifyHttpStatus(status_code)) {
        // The clients accept a 200 before asking; the arm keeps the switch total.
        .ok => error.HttpError,
        .failure => |failure| resolveHttpFailure(failure, body),
    };
}

fn hasErrorCode(body: []const u8, comptime code: []const u8) bool {
    // The gateway's error envelope is JSON and the code is authoritative. A
    // message may mention the words `token_expired` while carrying a different
    // code (for example invalid_token), so only an actual `code` field can
    // trigger the replay.
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, body, from, "\"code\"")) |key_pos| {
        var i = key_pos + "\"code\"".len;
        while (i < body.len and std.ascii.isWhitespace(body[i])) : (i += 1) {}
        if (i >= body.len or body[i] != ':') {
            from = i;
            continue;
        }
        i += 1;
        while (i < body.len and std.ascii.isWhitespace(body[i])) : (i += 1) {}
        const value = "\"" ++ code ++ "\"";
        if (i + value.len <= body.len and std.mem.eql(u8, body[i .. i + value.len], value)) return true;
        from = i + 1;
    }
    return false;
}

pub const ErrorBodyInfo = struct {
    context_window_exceeded: bool = false,
    context_window_numbers: error_class.ContextWindowNumbers = .{},
    token_expired: bool = false,
    credential_rejected: bool = false,
    cache_control_rejected: bool = false,
};

test "HTTP status classification is total and preserves provider semantics" {
    try std.testing.expectEqual(HttpDisposition.ok, classifyHttpStatus(200));

    const cases = [_]struct { code: u16, failure: HttpFailure }{
        .{ .code = 401, .failure = .unauthorized },
        .{ .code = 408, .failure = .server_error },
        .{ .code = 409, .failure = .generic },
        .{ .code = 429, .failure = .rate_limited },
        .{ .code = 500, .failure = .server_error },
        .{ .code = 501, .failure = .generic },
        .{ .code = 502, .failure = .bad_gateway },
        .{ .code = 503, .failure = .service_unavailable },
        .{ .code = 504, .failure = .bad_gateway },
        .{ .code = 507, .failure = .server_error },
        .{ .code = 520, .failure = .server_error },
        .{ .code = 522, .failure = .bad_gateway },
        .{ .code = 524, .failure = .bad_gateway },
        .{ .code = 529, .failure = .service_unavailable },
        .{ .code = 599, .failure = .generic },
    };
    for (cases) |case| {
        const disposition = classifyHttpStatus(case.code);
        try std.testing.expectEqual(case.failure, disposition.failure);
    }

    for ([_]u16{ 408, 429, 500, 502, 503, 504, 507, 520, 522, 524, 529 }) |status| {
        try std.testing.expect(isRetriableError(httpFailureError(status, .{})));
    }
    for ([_]u16{ 400, 404, 409, 501 }) |status| {
        try std.testing.expect(!isRetriableError(httpFailureError(status, .{})));
    }

    try std.testing.expectEqual(error.Unauthorized, resolveHttpFailure(.unauthorized, .{ .context_window_exceeded = true }));
    try std.testing.expectEqual(error.ContextWindowExceeded, resolveHttpFailure(.generic, .{ .context_window_exceeded = true }));
    try std.testing.expectEqual(error.HttpError, resolveHttpFailure(.generic, .{}));
}

test "HTTP 409 business_conflict and 501 Not Implemented are not retried over the transport" {
    const Server = struct {
        listener: std.Io.net.Server,
        status_line: []const u8,
        body: []const u8,
        requests: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            var threaded = @import("platform").signal.threadedIo(std.heap.c_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var rbuf: [4096]u8 = undefined;
            while (!self.stop.load(.acquire)) {
                var stream = self.listener.accept(io) catch break;
                defer stream.close(io);
                if (self.stop.load(.acquire)) break;
                var r = stream.reader(io, &rbuf);
                _ = r.interface.peekByte() catch {};
                _ = r.interface.discardDelimiterExclusive('\n') catch {};
                _ = self.requests.fetchAdd(1, .acq_rel);
                var wbuf: [1024]u8 = undefined;
                var w = stream.writer(io, &wbuf);
                w.interface.print(
                    "{s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
                    .{ self.status_line, self.body.len, self.body },
                ) catch {};
                w.interface.flush() catch {};
            }
        }
    };

    var io_rt = @import("platform").signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();
    const cases = [_]struct { status_line: []const u8, body: []const u8 }{
        .{ .status_line = "HTTP/1.1 409 Conflict", .body = "{\"error\":{\"code\":\"business_conflict\",\"message\":\"nope\"}}" },
        .{ .status_line = "HTTP/1.1 501 Not Implemented", .body = "{\"error\":{\"message\":\"not implemented\"}}" },
    };
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
    };
    for (cases) |case| {
        const loopback: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        var srv = Server{
            .listener = try loopback.listen(io_rt.io(), .{}),
            .status_line = case.status_line,
            .body = case.body,
        };
        const port = srv.listener.socket.address.getPort();
        srv.thread = try std.Thread.spawn(.{}, Server.run, .{&srv});
        defer {
            srv.stop.store(true, .release);
            if (std.Io.net.IpAddress.connect(&.{ .ip4 = std.Io.net.Ip4Address.loopback(port) }, io_rt.io(), .{ .mode = .stream })) |stream| {
                var s = stream;
                s.close(io_rt.io());
            } else |_| {}
            srv.thread.join();
            srv.listener.deinit(io_rt.io());
        }
        const base = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/v1/messages", .{port});
        defer std.testing.allocator.free(base);
        var client = Client.initWithBaseUrl(std.testing.allocator, io_rt.io(), "sk-test", "claude-sonnet-4-6", base);
        defer client.deinit();
        try std.testing.expectError(
            error.HttpError,
            client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 3, 1, null),
        );
        try std.testing.expectEqual(@as(usize, 1), srv.requests.load(.acquire));
    }
}

test "a 401 whose code says the credential was revoked or is invalid is CredentialRejected; nothing else is" {
    const rejected = [_][]const u8{
        "{\"error\":{\"type\":\"invalid_api_key\",\"code\":\"invalid_api_key\",\"message\":\"x\"}}",
        "{\"error\":{\"code\" : \"invalid_token\"}}",
    };
    for (rejected) |body| {
        const info = errorBodyInfo(401, body);
        try std.testing.expect(info.credential_rejected and !info.token_expired);
        try std.testing.expectEqual(error.CredentialRejected, httpFailureError(401, info));
    }
    const other = [_]struct { status: u16, body: []const u8 }{
        .{ .status = 403, .body = "{\"error\":{\"code\":\"invalid_api_key\"}}" },
        .{ .status = 401, .body = "{\"error\":{\"code\":\"authentication_error\",\"message\":\"invalid_api_key\"}}" },
        .{ .status = 401, .body = "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}" },
        .{ .status = 401, .body = "" },
    };
    for (other) |case| {
        const info = errorBodyInfo(case.status, case.body);
        try std.testing.expect(!info.credential_rejected);
        try std.testing.expect(httpFailureError(case.status, info) != error.CredentialRejected);
    }
    const expired = errorBodyInfo(401, "{\"error\":{\"code\":\"token_expired\"}}");
    try std.testing.expect(expired.token_expired and !expired.credential_rejected);
    try std.testing.expectEqual(error.TokenExpired, httpFailureError(401, expired));
}

test "Metask request id capture is case-insensitive and trims the value" {
    var out: [256]u8 = undefined;
    const n = copyMetaskRequestId(&out, "HTTP/1.1 401 Unauthorized\r\nx-MeTaSk-ReQuEsT-iD:  req-abc  \r\n\r\n");
    try std.testing.expectEqualStrings("req-abc", out[0..n]);
}

/// API 响应（非流式）
// ApiResponse/ToolCallResult 下沉到中立层 api/stream.zig(多 Provider 重构);此处 re-export 保持兼容。
pub const ApiResponse = api_stream.ApiResponse;
pub const ToolCallResult = api_stream.ToolCallResult;

/// 流式响应迭代器（M1.4 起改为真流式）。
///
/// 持有 Response + transfer buffer + EventIterator，按需逐行解析事件。
/// 不再 allocRemaining，大响应不会 OOM，首字节延迟真实。
pub const StreamResponse = struct {
    allocator: std.mem.Allocator,
    stream_result: StreamResult,
    event_iter: api_stream.EventIterator = undefined,
    iter_initialized: bool = false,
    /// 字节级活性适配器(见 api/liveness_reader.zig):包在 http body reader 外面,每次传输层
    /// 读到字节就给注册表 touch。首次 next 时初始化,之后 self 不可移动(内含 buffer 指针)。
    liveness: liveness_reader.LivenessReader = undefined,
    liveness_buf: [8192]u8 = undefined,
    reader: ?*std.Io.Reader = null,
    portal_replay: html_portal.ReplayReader = undefined,
    abort: ?*const AbortSignal = null,
    done: bool = false,
    /// 本轮用户原始输入(borrowed),透传给 EventIterator 供 web_search 显示真实 query。
    user_query: []const u8 = "",
    /// 序列化时走占位的图像 tool_result id(owned 切片,元素借用),随 StreamHandle 回传给 agent_loop。
    image_placeholder_ids: ?[]const []const u8 = null,
    request_prefix: ?api_reasoning_item.Digest = null,
    signed_thinking_sent: bool = false,
    /// 本次流式请求的 request_id，所有下游（stream event、agent loop、工具调用）
    /// 用它把日志串起来。
    id: log.RequestId,
    http_status: u16 = 0,
    retry_attempt: u32 = 0,
    /// Copied from the event iterator when a mid-stream error frame reported a
    /// context-window overflow; exposed through the StreamHandle hook.
    context_window_numbers: error_class.ContextWindowNumbers = .{},

    fn init(allocator: std.mem.Allocator, sr: StreamResult, abort: ?*const AbortSignal) StreamResponse {
        return .{
            .allocator = allocator,
            .stream_result = sr,
            .abort = abort,
            .id = sr.id,
            .http_status = sr.http_status,
            .retry_attempt = sr.retry_attempt,
        };
    }

    pub fn deinit(self: *StreamResponse) void {
        if (self.image_placeholder_ids) |ids| self.allocator.free(ids);
        // EventIterator 可能持有未 emit 的 pending_tool(流中途断开时残留),释放它。
        if (self.iter_initialized) self.event_iter.deinit(self.allocator);
        if (self.stream_result.abort_registry) |registry|
            registry.unregister(self.stream_result.request);
        self.stream_result.request.deinit();
        self.allocator.destroy(self.stream_result.request);
        http_connection.releaseManagerClient(self.stream_result.manager_client);
        http_proxy.releaseClient(self.stream_result.proxied_client);
    }

    // ── 中立化:把 *堆分配* 的 StreamResponse 包成 provider 无关的 StreamHandle ──
    // StreamResponse.next 懒初始化 event_iter 时取 &self.stream_result 内部地址,故 self 首次
    // next 后**不可移动**——必须堆分配地址稳定。heapHandle 接管堆指针,handle.deinit 释放内部
    // 资源 + 销毁堆框。返回的 StreamHandle 借用该堆 StreamResponse(同步消费)。
    pub fn heapHandle(self: *StreamResponse) api_stream.StreamHandle {
        // 安全前提(焊死):self 必须堆分配 + event_iter **尚未初始化**。因为 next() 懒初始化时
        // 取 &self.stream_result.transfer_buf 的地址喂 reader——一旦初始化过, self 就不可移动/拷贝
        // (那个内联 8KB 数组地址会悬挂)。boxHandle 在 send 返回后立刻包, 此时恒未初始化。
        // 违反此前提(未来若有人在包之前先 next 一次)= 偶发悬挂指针, assert 当场 panic 暴露。
        std.debug.assert(!self.iter_initialized);
        return .{
            .ctx = @ptrCast(self),
            .image_placeholder_ids = self.image_placeholder_ids,
            .signed_thinking_sent = self.signed_thinking_sent,
            .nextFn = &hNext,
            .deinitFn = &hDeinit,
            .stopReasonFn = &hStopReason,
            .requestIdFn = &hRequestId,
            .serverRequestIdFn = &hServerRequestId,
            .httpStatusFn = &hHttpStatus,
            .retryAttemptFn = &hRetryAttempt,
            .contextWindowNumbersFn = &hContextWindowNumbers,
            .toolCallStartedFn = &hToolCallStarted,
        };
    }
    fn hToolCallStarted(ctx: *anyopaque) bool {
        const sr: *StreamResponse = @ptrCast(@alignCast(ctx));
        return sr.iter_initialized and sr.event_iter.tool_call_started;
    }
    fn hContextWindowNumbers(ctx: *anyopaque) error_class.ContextWindowNumbers {
        return @as(*StreamResponse, @ptrCast(@alignCast(ctx))).context_window_numbers;
    }
    fn hNext(ctx: *anyopaque) anyerror!?StreamEvent {
        return @as(*StreamResponse, @ptrCast(@alignCast(ctx))).next();
    }
    fn hDeinit(ctx: *anyopaque) void {
        const sr: *StreamResponse = @ptrCast(@alignCast(ctx));
        const a = sr.allocator;
        sr.deinit();
        a.destroy(sr); // 销毁堆框(heapHandle 的前提是 sr 来自 a.create)
    }
    fn hStopReason(ctx: *anyopaque) api_stream.StopReason {
        return @as(*StreamResponse, @ptrCast(@alignCast(ctx))).stopReason();
    }
    fn hRequestId(ctx: *anyopaque) log.RequestId {
        return @as(*StreamResponse, @ptrCast(@alignCast(ctx))).id;
    }
    fn hServerRequestId(ctx: *anyopaque) []const u8 {
        const sr: *StreamResponse = @ptrCast(@alignCast(ctx));
        return sr.stream_result.server_request_id[0..sr.stream_result.server_request_id_len];
    }
    fn hHttpStatus(ctx: *anyopaque) u16 {
        return @as(*StreamResponse, @ptrCast(@alignCast(ctx))).http_status;
    }
    fn hRetryAttempt(ctx: *anyopaque) u32 {
        return @as(*StreamResponse, @ptrCast(@alignCast(ctx))).retry_attempt;
    }

    /// drain 完后读 API 报告的 stop_reason(max_tokens 续写判断用)。
    /// 未初始化 / 未收到 message_delta → .unknown。
    pub fn stopReason(self: *const StreamResponse) api_stream.StopReason {
        if (!self.iter_initialized) return .unknown;
        return self.event_iter.last_stop_reason;
    }

    /// 注册表对这条请求的 stall 判定(null = 没被监视线程 shutdown 过,读错误另有原因)。
    fn stalledVerdict(self: *StreamResponse) ?provider_mod.RequestAbortRegistry.Stall {
        const registry = self.stream_result.abort_registry orelse return null;
        return registry.stalled(self.stream_result.request);
    }

    /// 用户/宿主已取消:传输层错误(含 cancel 关掉 socket 后醒来的 ReadFailed / 干净 EOF)
    /// 一律归为 Aborted,不归 API 错误——否则 ^C 变成"模型 API 请求失败",部分文本被丢弃,
    /// abort 标志残留到下一次 run(2026-09-23 实录)。
    fn cancelled(self: *const StreamResponse) bool {
        const a = self.abort orelse return false;
        return a.isAborted();
    }

    /// EventIterator 的进展钩子:一条非保活 SSE 行 = 模型在产出 → 续正文空闲时钟。
    fn progressThunk(raw: *anyopaque) void {
        const self: *StreamResponse = @ptrCast(@alignCast(raw));
        const registry = self.stream_result.abort_registry orelse return;
        registry.touch(self.stream_result.request);
    }

    /// EventIterator 的保活钩子:一条 ping / 注释行 → 交给注册表学习该端点的保活节奏。
    fn keepaliveThunk(raw: *anyopaque) void {
        const self: *StreamResponse = @ptrCast(@alignCast(raw));
        const registry = self.stream_result.abort_registry orelse return;
        registry.touchKeepalive(self.stream_result.request);
    }

    fn ensureReader(self: *StreamResponse) !*std.Io.Reader {
        if (self.reader) |existing| return existing;
        const raw_reader = http_connection.bodyReader(&self.stream_result.response, &self.stream_result.transfer_buf);
        // 字节级续命:每次 recv 到字节就 touch——tool_use 参数的 input_json_delta 串、ping、
        // unknown 事件都不再是"沉默"。无注册表(纯测试构造)时直接用裸 reader。
        // 传输层字节只更新"最近字节"时间戳(stall 报告用);进展由下面的钩子按非保活行续。
        const base_reader = if (self.stream_result.abort_registry) |registry| blk: {
            self.liveness = liveness_reader.LivenessReader.init(raw_reader, registry, self.stream_result.request, &self.liveness_buf, .transport_only);
            break :blk &self.liveness.interface;
        } else raw_reader;
        const checked = html_portal.inspectClassified(&self.portal_replay, base_reader, self.stream_result.content_kind, .sse_or_json) catch |err| {
            if (self.cancelled()) return error.Aborted;
            if (self.stalledVerdict()) |stall| {
                reportBodyStall("stream", self.id, stall);
                return error.StreamStalled;
            }
            if (err == error.UnexpectedHtmlResponse) {
                reportUnexpectedHtml("stream", self.id, self.http_status);
                return error.UnexpectedHtmlResponse;
            }
            log.warnId("stream", self.id, "portal inspect failed: {s} ({f})", .{ @errorName(err), ReadFailure.of(self.stream_result.request, &self.stream_result.response.head) });
            return error.RequestFailed;
        };
        self.reader = checked;
        return checked;
    }

    fn checkHtmlPortal(self: *StreamResponse) !void {
        if (self.stream_result.content_kind == .standard) return;
        _ = try self.ensureReader();
    }

    /// 读下一个事件。首次调用时懒初始化 EventIterator——bodyReader / ReplayReader 借用
    /// self 内部字段的地址，必须在 self 地址稳定后才能初始化(非标准 Content-Type 会在
    /// boxHandle 落堆后先由 checkHtmlPortal 预建 reader)。
    pub fn next(self: *StreamResponse) !?StreamEvent {
        if (self.done) return null;

        if (!self.iter_initialized) {
            const reader = try self.ensureReader();
            self.event_iter = if (self.abort) |a|
                api_stream.EventIterator.initWithAbort(reader, a)
            else
                api_stream.EventIterator.init(reader);
            self.event_iter.setRequestId(self.id);
            self.event_iter.setCredential(self.stream_result.credential);
            if (self.stream_result.abort_registry != null)
                self.event_iter.setProgressHook(.{ .ctx = @ptrCast(self), .call = progressThunk, .keepalive = keepaliveThunk });
            if (self.user_query.len > 0) self.event_iter.setUserQuery(self.user_query);
            if (self.request_prefix) |prefix| self.event_iter.captureSignedThinking(prefix);
            self.iter_initialized = true;
        }

        const ev_opt = self.event_iter.next(self.allocator) catch |err| switch (err) {
            error.Aborted => {
                log.warnId("stream", self.id, "aborted during event read", .{});
                return error.Aborted;
            },
            error.ReadFailed => {
                // 取消优先:cancel 关掉了 socket,阻塞的读才以 ReadFailed 醒来。
                if (self.cancelled()) {
                    log.warnId("stream", self.id, "read failed after cancel → Aborted", .{});
                    return error.Aborted;
                }
                // 监视线程因沉默 shutdown 了连接 → 读失败的真因是 stall,不是网络。
                if (self.stalledVerdict()) |stall| {
                    reportBodyStall("stream", self.id, stall);
                    return error.StreamStalled;
                }
                log.warnId("stream", self.id, "event_iter.next failed: {s} ({f})", .{ @errorName(err), ReadFailure.of(self.stream_result.request, &self.stream_result.response.head) });
                return error.RequestFailed;
            },
            error.ApiErrorEvent => {
                // SSE `event: error` 帧:API 主动报错(overloaded/invalid_request 等)。
                // 上抛**区分性** error,不塌缩成 RequestFailed,让 agent_loop/测试能识别。
                log.warnId("stream", self.id, "API error event surfaced", .{});
                return error.ApiError;
            },
            error.OverloadedEvent => {
                log.warnId("stream", self.id, "overloaded error event surfaced", .{});
                return error.ServiceUnavailable;
            },
            error.ContextWindowExceededEvent => {
                self.context_window_numbers = self.event_iter.context_window_numbers;
                log.warnId("stream", self.id, "context-window-exceeded error event surfaced", .{});
                return error.ContextWindowExceeded;
            },
            error.StreamIncomplete => {
                // 同干净 EOF 的判定顺序:取消与 stall 关掉的连接也会以"没收尾的 EOF"醒来。
                if (self.cancelled()) return error.Aborted;
                if (self.stalledVerdict()) |stall| {
                    reportBodyStall("stream", self.id, stall);
                    return error.StreamStalled;
                }
                reportStreamIncomplete("stream", self.id);
                return error.StreamIncomplete;
            },
            else => {
                if (self.cancelled()) {
                    log.warnId("stream", self.id, "event_iter.next failed after cancel ({s}) → Aborted", .{@errorName(err)});
                    return error.Aborted;
                }
                // 本地/解析类失败(StreamTooLong / InvalidJson / OutOfMemory…)保留原名:
                // RequestFailed 只留给流中途断连(见 stream.zig midStreamReadError 的约定)。
                log.warnId("stream", self.id, "event_iter.next failed: {s}", .{@errorName(err)});
                return err;
            },
        };
        // 正文空闲时钟由 EventIterator 的进展钩子续(每条非保活行);LivenessReader 只记传输层字节。
        const ev = ev_opt orelse {
            self.done = true;
            // 干净 EOF 而无 message_stop:cancel 关掉的连接在非 chunked 编码下读到的就是 EOF——
            // 是取消,不是模型说完了(否则半截文本被当成完整回复提交)。
            if (self.cancelled()) return error.Aborted;
            // 若连接是被监视线程 shutdown 的,这仍是 stall,不能装成正常收尾。
            if (self.stalledVerdict()) |stall| {
                reportBodyStall("stream", self.id, stall);
                return error.StreamStalled;
            }
            return null;
        };
        return switch (ev) {
            .text_delta => |t| StreamEvent{ .text = t },
            .thinking_delta => |t| StreamEvent{ .thinking = t },
            .tool_use_start => |tu| StreamEvent{ .tool_use_start = tu },
            .web_search_result => |w| StreamEvent{ .web_search_result = w },
            .web_search_query => |q| StreamEvent{ .web_search_query = q },
            .reasoning_item => |json| StreamEvent{ .reasoning_item = json },
            .usage => |u| StreamEvent{ .usage = u },
            .done => blk: {
                self.done = true;
                break :blk StreamEvent{ .done = {} };
            },
        };
    }
};

// StreamEvent 下沉到中立层 api/stream.zig(多 Provider 重构);此处 re-export 保持兼容
// (cc.client_mod.StreamEvent 等现有引用不变)。
pub const StreamEvent = api_stream.StreamEvent;

/// 解析非流式 API 响应
fn parseApiResponse(data: []const u8, allocator: std.mem.Allocator) !ApiResponse {
    var response = ApiResponse{};

    if (std.mem.indexOf(u8, data, "\"content\":[")) |idx| {
        // needle `"content":[` 长 11;`[` 在 idx+10。从 `[` 起扫(depth 计数要看到开括号),
        // findJsonArrayEnd 返回**闭括号之后**的索引 → 切片 [bracket, end) 含整个 `[...]`。
        const bracket = idx + 10;
        if (bracket < data.len) {
            const end = findJsonArrayEnd(data, bracket) orelse data.len;
            // 防御:end 已是"闭括号后一位",最大可为 data.len;不再 +1(旧 bug:content_end+1 越界)。
            const safe_end = @min(end, data.len);
            if (safe_end > bracket) {
                response.content = try allocator.dupe(u8, data[bracket..safe_end]);
            }
        }
    }

    if (std.mem.indexOf(u8, data, "\"stop_reason\":")) |idx| {
        const start = idx + 14;
        const end = std.mem.indexOfScalar(u8, data[start..], ',') orelse (std.mem.indexOfScalar(u8, data[start..], '}') orelse data.len - start);
        response.stop_reason = internStopReason(data[start .. start + @min(end, data.len - start)]);
    }

    if (std.mem.indexOf(u8, data, "\"tool_calls\":[")) |tc_idx| {
        const arr_start = tc_idx + 13;
        const arr_end = findJsonArrayEnd(data, arr_start) orelse data.len;
        response.tool_calls = parseToolCalls(data[arr_start..arr_end], allocator) catch |err| {
            if (response.content.len > 0) allocator.free(response.content);
            return err;
        };
    }

    return response;
}

/// 将非流式响应里的 stop_reason 归一到静态字面量:sendMessageWithModel 会在返回前释放
/// fb.body,直接切片借用会产生悬垂指针(UAF),而静态切片既无 UAF 也不改变调用方仅释放
/// content/tool_calls 的既有内存契约。
fn internStopReason(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\"");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "null")) return null;
    inline for (.{
        "end_turn",
        "tool_use",
        "max_tokens",
        "stop_sequence",
        "pause_turn",
        "refusal",
        "model_context_window_exceeded",
        "stop",
        "length",
        "tool_calls",
        "content_filter",
    }) |known| {
        if (std.mem.eql(u8, trimmed, known)) return known;
    }
    return "unknown";
}

fn parseToolCalls(arr_data: []const u8, allocator: std.mem.Allocator) ![]ToolCallResult {
    var results = try std.ArrayList(ToolCallResult).initCapacity(allocator, 4);
    errdefer {
        for (results.items) |tc| {
            if (tc.id.len > 0) allocator.free(tc.id);
            if (tc.name.len > 0) allocator.free(tc.name);
            if (tc.input.len > 0) allocator.free(tc.input);
        }
        results.deinit(allocator);
    }

    var i: usize = 0;
    while (i < arr_data.len) {
        while (i < arr_data.len and (std.ascii.isWhitespace(arr_data[i]) or arr_data[i] == '[' or arr_data[i] == ',')) i += 1;
        if (i >= arr_data.len or arr_data[i] != '{') break;

        const obj_end = findJsonObjectEnd(arr_data, i) orelse break;
        const obj = arr_data[i..obj_end];

        if (extractJsonString(obj, "id")) |id| {
            if (extractJsonString(obj, "name")) |name| {
                if (extractJsonString(obj, "input")) |input| {
                    const owned_id = try allocator.dupe(u8, id);
                    errdefer allocator.free(owned_id);
                    const owned_name = try allocator.dupe(u8, name);
                    errdefer allocator.free(owned_name);
                    const owned_input = try allocator.dupe(u8, input);
                    errdefer allocator.free(owned_input);
                    try results.append(allocator, .{
                        .id = owned_id,
                        .name = owned_name,
                        .input = owned_input,
                    });
                }
            }
        }
        i = obj_end;
    }

    return try results.toOwnedSlice(allocator);
}

fn findJsonArrayEnd(data: []const u8, start: usize) ?usize {
    var depth: i32 = 0;
    var in_string = false;
    var escaped = false;

    for (data[start..], start..) |c, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (c == '"') {
            in_string = !in_string;
            continue;
        }
        if (in_string) continue;

        if (c == '[' or c == '{') depth += 1;
        if (c == ']' or c == '}') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return null;
}

fn findJsonObjectEnd(data: []const u8, start: usize) ?usize {
    var depth: i32 = 0;
    var in_string = false;
    var escaped = false;

    for (data[start..], start..) |c, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (c == '"') {
            in_string = !in_string;
            continue;
        }
        if (in_string) continue;

        if (c == '{') depth += 1;
        if (c == '}') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return null;
}

fn extractJsonString(data: []const u8, field: []const u8) ?[]const u8 {
    var pattern_buf: [256]u8 = undefined;
    std.debug.assert(field.len < 200);
    pattern_buf[0] = '"';
    @memcpy(pattern_buf[1..][0..field.len], field);
    pattern_buf[1 + field.len] = '"';
    pattern_buf[2 + field.len] = ':';
    pattern_buf[3 + field.len] = '"';
    const pattern = pattern_buf[0 .. 4 + field.len];

    const idx = std.mem.indexOf(u8, data, pattern) orelse return null;
    const start = idx + pattern.len;
    var end = start;
    var escaped = false;
    while (end < data.len) : (end += 1) {
        const byte = data[end];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (byte == '\\') {
            escaped = true;
            continue;
        }
        if (byte == '"') break;
    }
    return data[start..end];
}

/// 带重试的请求
pub fn withRetry(
    allocator: std.mem.Allocator,
    io: std.Io,
    api_key: []const u8,
    model: []const u8,
    messages: []const types.ApiMessage,
    system: ?[]const u8,
    tools: ?[]const json_mod.ToolDefinition,
    max_retries: u32,
) !ApiResponse {
    var client = Client.init(allocator, io, api_key, model);
    defer client.deinit();

    var retries: u32 = 0;
    while (true) : (retries += 1) {
        if (retries >= max_retries) {
            log.err("client", "max retries ({d}) exceeded", .{max_retries});
            return error.MaxRetriesExceeded;
        }

        const result = client.sendMessage(messages, system, tools);
        switch (result) {
            error.TransientNetwork, error.HeadTimeout, error.RateLimited, error.ServerError, error.BadGateway, error.ServiceUnavailable => |err| {
                const delay_ms = retryDelayMs(retries + 1, RETRY_BASE_MS);
                log.warn("client", "retry {d}/{d} after {s}; sleeping {d}ms", .{
                    retries + 1,
                    max_retries,
                    @errorName(err),
                    delay_ms,
                });
                _ = interruptibleSleepMs(delay_ms, null);
                continue;
            },
            else => return result,
        }
    }
}

/// Token 计数估算(与 Conversation.estimateTokens 同公式:ASCII/4 + 非 ASCII 码点)。
pub fn estimateTokens(text: []const u8) usize {
    if (text.len == 0) return 0;
    var ascii: usize = 0;
    var other: usize = 0;
    var view = std.unicode.Utf8View.init(text) catch return text.len / 4;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x80) ascii += 1 else other += 1;
    }
    return (ascii + 3) / 4 + other;
}

test "findJsonObjectEnd" {
    try std.testing.expect(findJsonObjectEnd("{\"a\":1}", 0) == 7);
    try std.testing.expect(findJsonObjectEnd("{\"a\":{\"b\":2}}", 0) == 13);
    try std.testing.expect(findJsonObjectEnd("{\"a\":[1,2]}", 0) == 11); // [1,2] doesn't affect brace depth
}

test "findJsonArrayEnd" {
    try std.testing.expect(findJsonArrayEnd("[1,2,3]", 0) == 7);
    try std.testing.expect(findJsonArrayEnd("[{\"a\":1},{\"b\":2}]", 0) == 17);
    try std.testing.expect(findJsonArrayEnd("[1,[2,3]]", 0) == 9); // closing ] is at index 8, returns 9
}

test "parseApiResponse: 提取 content 数组 + stop_reason" {
    const a = std.testing.allocator;
    const data = "{\"content\":[{\"type\":\"text\",\"text\":\"hi\"}],\"stop_reason\":\"end_turn\"}";
    const resp = try parseApiResponse(data, a);
    defer a.free(resp.content);
    // content 应是完整 `[...]` 数组(含括号)。
    try std.testing.expect(resp.content.len > 0);
    try std.testing.expect(resp.content[0] == '[');
    try std.testing.expect(resp.content[resp.content.len - 1] == ']');
    try std.testing.expect(std.mem.indexOf(u8, resp.content, "\"text\":\"hi\"") != null);
    // stop_reason 现有实现含引号(`"end_turn"`);只断言包含 end_turn(不锁引号细节)。
    try std.testing.expect(resp.stop_reason != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.stop_reason.?, "end_turn") != null);
}

test "parseApiResponse: content 数组在末尾(回归 index OOB:旧 content_end+1 越界)" {
    // 真 TTY 实测崩点:auto-compact 的非流式响应,content 数组是最后一段时,
    // 旧代码 `data[content_start-1 .. content_end+1]` 的 +1 越界 panic。
    const a = std.testing.allocator;
    const data = "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"plan summary\"}]}";
    const resp = try parseApiResponse(data, a);
    defer a.free(resp.content);
    try std.testing.expect(std.mem.indexOf(u8, resp.content, "plan summary") != null);
    try std.testing.expect(resp.content[resp.content.len - 1] == ']'); // 不越界,正确收尾
}

test "parseApiResponse: 畸形响应(content 数组未闭合)不崩" {
    // findJsonArrayEnd 返回 null → fallback data.len;不该 +1 越界。
    const a = std.testing.allocator;
    const data = "{\"content\":[{\"type\":\"text\",\"text\":\"truncated";
    const resp = try parseApiResponse(data, a);
    defer if (resp.content.len > 0) a.free(resp.content);
    // 不崩即通过(content 截到 data 末尾)。
    try std.testing.expect(resp.content.len <= data.len);
}

test "parseApiResponse: 无 content 字段 → 空" {
    const a = std.testing.allocator;
    const resp = try parseApiResponse("{\"stop_reason\":\"end_turn\"}", a);
    defer if (resp.content.len > 0) a.free(resp.content);
    try std.testing.expect(resp.content.len == 0);
}

test "parseApiResponse: stop_reason and tool_calls outlive freed response body buffer (no UAF)" {
    const a = std.testing.allocator;
    const body = try a.dupe(
        u8,
        "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"refusal\",\"tool_calls\":[{\"id\":\"tc_1\",\"name\":\"Read\",\"input\":\"{}\"}]}",
    );
    const resp = try parseApiResponse(body, a);
    @memset(body, 0xAA);
    a.free(body);
    defer {
        if (resp.content.len > 0) a.free(resp.content);
        for (resp.tool_calls) |tc| {
            if (tc.id.len > 0) a.free(tc.id);
            if (tc.name.len > 0) a.free(tc.name);
            if (tc.input.len > 0) a.free(tc.input);
        }
        if (resp.tool_calls.len > 0) a.free(resp.tool_calls);
    }
    try std.testing.expectEqualStrings("refusal", resp.stop_reason.?);
    try std.testing.expectEqual(@as(usize, 1), resp.tool_calls.len);
    try std.testing.expectEqualStrings("tc_1", resp.tool_calls[0].id);
    try std.testing.expectEqualStrings("Read", resp.tool_calls[0].name);
    try std.testing.expectEqualStrings("{}", resp.tool_calls[0].input);
}

test "extractJsonString" {
    try std.testing.expect(std.mem.eql(u8, extractJsonString("{\"id\":\"abc\"}", "id") orelse "", "abc"));
    try std.testing.expect(std.mem.eql(u8, extractJsonString("{\"name\":\"foo\"}", "name") orelse "", "foo"));
    try std.testing.expect(extractJsonString("{\"x\":1}", "missing") == null);
}

test "estimateTokens" {
    try std.testing.expect(estimateTokens("hello world") > 0);
    try std.testing.expect(estimateTokens("你好") == 2); // 2 CJK codepoints ≈ 2 tokens
    try std.testing.expect(estimateTokens("") == 0);
    // 校准:ASCII ≈ 4 字符/token(实测 claude/gpt/glm 3.3~4.5 bytes/token)。
    try std.testing.expect(estimateTokens("abcdefgh") == 2);
}

// Regression: GET /v1/models 必须用 sendBodiless()；std.http 对带 body 的 GET 会 assert。
// 有人把 sendBodiless 改回 sendBodyComplete("")，离线 probeModels 会 panic（非 error）。
// 源码扫描级断言兜底：测试读自己的源文件，确保关键行不退化。
test "getModelsList uses sendBodiless (no sendBodyComplete on GET)" {
    const src = @embedFile("client.zig");
    // 确认函数里有 sendBodiless 调用
    try std.testing.expect(std.mem.indexOf(u8, src, "http_connection.sendBodiless(&req)") != null);
    // 确认没人回退到 sendBodyComplete("") 模式
    try std.testing.expect(std.mem.indexOf(u8, src, "sendBodyComplete(@constCast(\"\"))") == null);
}

test "resolveMaxTokensFor asks for at most half the model's window; an explicit --max-tokens is sent as given" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "kimi-k3.1-pro", "http://x");
    defer client.deinit();
    try client.catalog.loadFromModelsListJson(
        \\{"data":[
        \\{"id":"kimi-k3.1-pro","max_input_tokens":1048576,"max_tokens":1048576},
        \\{"id":"DeepSeek-V4.1-Flash-1017","max_input_tokens":1000000,"max_tokens":384000},
        \\{"id":"no-window-listed","max_tokens":384000}
        \\]}
    );
    try std.testing.expectEqual(@as(u32, 524_288), client.resolveMaxTokensFor("kimi-k3.1-pro"));
    try std.testing.expectEqual(@as(u32, 524_288), client.resolveMaxTokens());
    try std.testing.expectEqual(@as(u32, 524_288), client.provider().maxTokensFor("kimi-k3.1-pro"));
    try std.testing.expectEqual(@as(u32, 384_000), client.resolveMaxTokensFor("DeepSeek-V4.1-Flash-1017"));
    try std.testing.expectEqual(@as(u32, 100_000), client.resolveMaxTokensFor("no-window-listed"));

    client.setMaxTokensOverride(1_048_576);
    try std.testing.expectEqual(@as(u32, 1_048_576), client.resolveMaxTokensFor("kimi-k3.1-pro"));
}

test "task#13: setModel/modelSnapshot round-trip + 并发无撕裂(mutex 串行)" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", "http://x");
    defer client.deinit();

    // round-trip:setModel 写 → modelSnapshot 读回。
    try std.testing.expectEqualStrings("claude-3-5-haiku-20241022", client.modelSnapshot());
    client.setModel("claude-sonnet-4-20250514");
    try std.testing.expectEqualStrings("claude-sonnet-4-20250514", client.modelSnapshot());

    // 并发 hammer:writer 在**两个不同长度** model 间切,reader 每次 snapshot 必是完整一个。
    // 撕裂({new_ptr,old_len} 等)会得到既非 A 又非 B 的 slice(甚至 OOB 越读)。mutex 串行 → 永远一致。
    const A = "m"; // len 1
    const B = "claude-sonnet-4-longname-xyz"; // len 28(与 A 差异大,撕裂立显)
    const Ctx = struct {
        c: *Client,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn writer(s: *@This()) void {
            var i: usize = 0;
            while (!s.stop.load(.acquire)) : (i += 1) {
                s.c.setModel(if (i & 1 == 0) A else B);
            }
        }
    };
    client.setModel(A); // 起点置 A,避免 reader 读到初始 model(既非 A 又非 B)误报
    var wctx = Ctx{ .c = &client };
    const th = try std.Thread.spawn(.{}, Ctx.writer, .{&wctx});
    defer th.join();
    defer wctx.stop.store(true, .release);
    var n: usize = 0;
    while (n < 50_000) : (n += 1) {
        const m = client.modelSnapshot();
        if (!std.mem.eql(u8, m, A) and !std.mem.eql(u8, m, B)) return error.TornModelRead;
    }
}

test "Client: aborting during stalled DNS resolution returns Aborted promptly without retrying or recording model_error" {
    const platform = @import("platform");
    const a = std.testing.allocator;
    var stalled = platform.test_support.StalledNameLookup.install();
    defer stalled.remove();

    var io_rt = platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = Client.initWithBaseUrl(a, io_rt.io(), "test-key", "claude-sonnet-4-20250514", "http://stalled.localhost/v1/messages");
    defer client.deinit();

    var err_capture: model_error.Capture = .{};
    const err_scope = model_error.Scope.enter(&err_capture);
    defer err_scope.exit();
    var abort = AbortSignal.init();
    const Aborter = struct {
        stalled: *const platform.test_support.StalledNameLookup,
        abort: *AbortSignal,
        io: std.Io,
        abort_sent_ms: std.atomic.Value(i64) = .init(0),
        called: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            ctx.stalled.awaitAsked(ctx.io, 1) catch return;
            ctx.abort_sent_ms.store(time.nowMs(), .release);
            ctx.called.store(true, .release);
            ctx.abort.abort(.user_interrupt);
        }
    };
    var aborter = Aborter{ .stalled = &stalled, .abort = &abort, .io = io_rt.io() };
    const thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});

    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
    };
    try std.testing.expectError(
        error.Aborted,
        client.sendMessageStreamFullRetry(&msgs, null, null, &abort, null, null, 3, 10, null),
    );
    const ended_ms = time.nowMs();
    thread.join();
    try std.testing.expect(aborter.called.load(.acquire));
    try std.testing.expect(ended_ms - aborter.abort_sent_ms.load(.acquire) < 500);
    try std.testing.expectEqual(@as(u32, 1), stalled.asked());
    try std.testing.expect(!err_capture.has_failure);

    stalled.release();
    var waited_ms: u32 = 0;
    while (name_lookup.inFlight() != 0) : (waited_ms += 5) {
        if (waited_ms >= 10_000) return error.TestUnexpectedResult;
        try io_rt.io().sleep(.fromMilliseconds(5), .awake);
    }
}

test "connectRetryDelayMsWithSample ramps to 10s cap with 0..20% jitter and saturates safely" {
    try std.testing.expectEqual(@as(u64, 500), connectRetryDelayMsWithSample(1, RETRY_BASE_MS, 0));
    try std.testing.expectEqual(@as(u64, 600), connectRetryDelayMsWithSample(1, RETRY_BASE_MS, 100));
    try std.testing.expectEqual(@as(u64, 1_000), connectRetryDelayMsWithSample(2, RETRY_BASE_MS, 0));
    try std.testing.expectEqual(@as(u64, 2_000), connectRetryDelayMsWithSample(3, RETRY_BASE_MS, 0));
    try std.testing.expectEqual(@as(u64, 4_000), connectRetryDelayMsWithSample(4, RETRY_BASE_MS, 0));
    try std.testing.expectEqual(@as(u64, 8_000), connectRetryDelayMsWithSample(5, RETRY_BASE_MS, 0));
    try std.testing.expectEqual(@as(u64, 10_000), connectRetryDelayMsWithSample(6, RETRY_BASE_MS, 0));
    try std.testing.expectEqual(@as(u64, 12_000), connectRetryDelayMsWithSample(6, RETRY_BASE_MS, 2_000));
    try std.testing.expectEqual(@as(u64, 500), connectRetryDelayMsWithSample(0, RETRY_BASE_MS, 0));
    const saturated = connectRetryDelayMsWithSample(99, std.math.maxInt(u64), 2_000);
    try std.testing.expect(saturated >= CONNECT_RETRY_CAP_MS and saturated <= CONNECT_RETRY_CAP_MS + CONNECT_RETRY_CAP_MS / 5);
}

test "isConnectNotSentError classifies phase-1 DNS and route failures without pulling in post-send or non-retriable errors" {
    const phase1 = [_]anyerror{
        error.ConnectionRefused,
        error.ConnectFailed,
        error.ConnectionPending,
        error.ConnectionResetByPeer,
        error.HttpConnectionClosing,
        error.BrokenPipe,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.UnknownHostName,
        error.NoAddressReturned,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.AddressNotAvailable,
        error.AddressUnavailable,
        error.NetworkDown,
        error.ConnectionTimedOut,
        error.Timeout,
    };
    for (phase1) |err| {
        try std.testing.expect(isConnectNotSentError(err));
        try std.testing.expect(isTransientNetworkError(err));
        try std.testing.expect(isRetriableError(err));
    }
    try std.testing.expect(!isConnectNotSentError(error.HeadTimeout));
    try std.testing.expect(isRetriableError(error.HeadTimeout));
    try std.testing.expect(!isConnectNotSentError(error.TransientNetwork));
    try std.testing.expect(isRetriableError(error.TransientNetwork));
    try std.testing.expect(!isConnectNotSentError(error.TlsInitializationFailed));
    try std.testing.expect(isTransientNetworkError(error.TlsInitializationFailed));
    try std.testing.expect(!isConnectNotSentError(error.InvalidUrl));
    try std.testing.expect(!isRetriableError(error.InvalidUrl));
    try std.testing.expect(!isConnectNotSentError(error.Unauthorized));
    try std.testing.expect(!isRetriableError(error.Unauthorized));
    try std.testing.expect(!isConnectNotSentError(error.HttpError));
    try std.testing.expect(!isRetriableError(error.HttpError));
    try std.testing.expect(!isConnectNotSentError(error.CertificateBundleLoadFailure));
    try std.testing.expect(!isRetriableError(error.CertificateBundleLoadFailure));
    try std.testing.expectEqual(@as(u64, 0), effectiveConnectTimeoutMs(0, DEFAULT_CONNECT_TIMEOUT_MS));
    try std.testing.expectEqual(DEFAULT_CONNECT_TIMEOUT_MS, effectiveConnectTimeoutMs(DEFAULT_STREAM_IDLE_TIMEOUT_MS, DEFAULT_CONNECT_TIMEOUT_MS));
    try std.testing.expectEqual(@as(u64, 80), effectiveConnectTimeoutMs(1_000, 80));
}

test "getModelsList shares one monotonic deadline across continuation pages" {
    const Server = struct {
        listener: std.Io.net.Server,
        requests: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            var threaded = @import("platform").signal.threadedIo(std.heap.c_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var rbuf: [4096]u8 = undefined;
            while (!self.stop.load(.acquire)) {
                var stream = self.listener.accept(io) catch break;
                defer stream.close(io);
                if (self.stop.load(.acquire)) break;
                var r = stream.reader(io, &rbuf);
                _ = r.interface.peekByte() catch {};
                _ = r.interface.discardDelimiterExclusive('\n') catch {};
                const n = self.requests.fetchAdd(1, .acq_rel) + 1;
                io.sleep(.fromMilliseconds(300), .awake) catch {};
                var body_buf: [256]u8 = undefined;
                const body = std.fmt.bufPrint(
                    &body_buf,
                    "{{\"data\":[{{\"id\":\"m-{d}\"}}],\"has_more\":true,\"last_id\":\"m-{d}\"}}",
                    .{ n, n },
                ) catch continue;
                var wbuf: [1024]u8 = undefined;
                var w = stream.writer(io, &wbuf);
                w.interface.print(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: keep-alive\r\n\r\n{s}",
                    .{ body.len, body },
                ) catch {};
                w.interface.flush() catch {};
            }
        }
    };

    var io_rt = @import("platform").signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();
    const loopback: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var srv = Server{ .listener = try loopback.listen(io_rt.io(), .{}) };
    const port = srv.listener.socket.address.getPort();
    srv.thread = try std.Thread.spawn(.{}, Server.run, .{&srv});
    defer {
        srv.stop.store(true, .release);
        if (std.Io.net.IpAddress.connect(&.{ .ip4 = std.Io.net.Ip4Address.loopback(port) }, io_rt.io(), .{ .mode = .stream })) |stream| {
            var s = stream;
            s.close(io_rt.io());
        } else |_| {}
        srv.thread.join();
        srv.listener.deinit(io_rt.io());
    }

    var url_buf: [128]u8 = undefined;
    const messages_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{port});
    var http_client = http.Client{ .allocator = std.testing.allocator, .io = io_rt.io() };
    defer http_client.deinit();
    var status: u16 = 0;
    const started_ms = time.nowMs();
    const body = try getModelsList(
        std.testing.allocator,
        &http_client,
        messages_url,
        .{ .header = .{ .name = "x-api-key", .value = "test-key" } },
        &status,
        550,
    );
    defer std.testing.allocator.free(body);
    const elapsed_ms = time.nowMs() - started_ms;
    try std.testing.expectEqual(@as(u16, 200), status);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"m-1\"") != null);
    try std.testing.expect(srv.requests.load(.acquire) <= 2);
    try std.testing.expect(elapsed_ms < 1_500);
}

test "a proxy diagnosis from an earlier attempt does not hide the last attempt's failure" {
    last_error.clear();
    noteProxyUnreachable("HTTP_PROXY", error.ConnectionRefused);
    var retry = ConnectRetryFor("client").init(2, 1, null, null);
    try retry.afterFailure(error.TransientNetwork, null);
    try std.testing.expectError(error.TlsInitializationFailed, retry.afterFailure(error.TlsInitializationFailed, null));
    var buf: [last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const said = last_error.take(&buf) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, said, "TlsInitializationFailed") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "Proxy") == null);
}

test "a request that starts after a proxy failure reports its own failure" {
    last_error.clear();
    noteProxyUnreachable("HTTP_PROXY", error.ConnectionRefused);
    var retry = ConnectRetryFor("client").init(1, 1, null, null);
    try std.testing.expectError(error.RequestFailed, retry.afterFailure(error.RequestFailed, null));
    var buf: [last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const said = last_error.take(&buf) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, said, "RequestFailed") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "Proxy") == null);
}

test "a handshake reset inside an open proxy tunnel is a TLS failure, not an unreachable proxy" {
    try std.testing.expectEqual(error.TlsInitializationFailed, tunnelledSetupError(error.Unexpected, .windows));
    try std.testing.expectEqual(error.Unexpected, tunnelledSetupError(error.Unexpected, .macos));
    try std.testing.expectEqual(error.ConnectionTimedOut, tunnelledSetupError(error.ConnectionTimedOut, .windows));
    var host = "localhost".*;
    var proxied = http_proxy.ProxiedClient{
        .client = .{ .allocator = std.testing.allocator, .io = std.testing.io },
        .proxy = .{ .protocol = .plain, .host = .{ .bytes = &host }, .authorization = null, .port = 8080, .supports_connect = true },
        .tunnel = .{ .inner_io = std.testing.io, .proxy_host = .{ .bytes = &host }, .proxy_port = 8080, .target_host = &host, .target_port = 443, .authorization = null },
        .host_bytes = &host,
        .authorization = null,
        .variable = "HTTPS_PROXY",
    };
    defer proxied.client.deinit();
    last_error.clear();
    defer last_error.clear();
    const rid = log.genRequestId();
    proxied.tunnel.?.established = true;
    try std.testing.expectEqual(error.TlsInitializationFailed, requestSetupFailureVia("client", rid, &proxied, error.ConnectionResetByPeer));
    try std.testing.expect(!last_error.holdsProxyDiagnosis());
    proxied.tunnel.?.established = false;
    try std.testing.expectEqual(error.ConnectionResetByPeer, requestSetupFailureVia("client", rid, &proxied, error.ConnectionResetByPeer));
    try std.testing.expect(last_error.holdsProxyDiagnosis());
}

test "proxy connect timeouts use the pre-send budget and keep only the final diagnosis" {
    var host = "localhost".*;
    var proxied = http_proxy.ProxiedClient{
        .client = .{ .allocator = std.testing.allocator, .io = std.testing.io },
        .proxy = .{ .protocol = .plain, .host = .{ .bytes = &host }, .authorization = null, .port = 8080, .supports_connect = true },
        .host_bytes = &host,
        .authorization = null,
        .variable = "HTTPS_PROXY",
    };
    defer proxied.client.deinit();
    last_error.clear();
    defer last_error.clear();
    var retry = ConnectRetryFor("client").init(1, 1, null, null);
    retry.connect_budget_enabled = true;
    const rid = log.genRequestId();
    const timeout = requestSetupFailureVia("client", rid, &proxied, error.ConnectionTimedOut);
    try std.testing.expectEqual(error.ConnectionTimedOut, timeout);
    try retry.afterFailure(timeout, 0);
    try std.testing.expectEqual(@as(u32, 1), retry.connect_not_sent_failed);
    try std.testing.expectEqual(@as(u32, 0), retry.sent_transient_failed);
    try std.testing.expect(!last_error.holdsProxyDiagnosis());

    retry.connect_budget_ms = 0;
    const refused = requestSetupFailureVia("client", rid, &proxied, error.ConnectionRefused);
    try std.testing.expectError(error.ConnectionRefused, retry.afterFailure(refused, null));
    var buf: [last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const said = last_error.take(&buf) orelse "";
    try std.testing.expect(std.mem.indexOf(u8, said, "HTTPS_PROXY") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "ConnectionRefused") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "ConnectionTimedOut") == null);
}

test "Client: post-bind value move with poisoned old stack safely rebinds ObservedIo and preserves TLS disconnect observation" {
    const pnet = @import("platform").net;
    const EofServer = struct {
        listener: pnet.Listener,
        stop_flag: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(u32) = .init(0),
        drained_ok: std.atomic.Value(u32) = .init(0),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                if (http_connection.drainTlsClientHelloForTest(conn)) {
                    _ = self.drained_ok.fetchAdd(1, .acq_rel);
                }
                pnet.shutdownSocket(conn);
                pnet.closeSocket(conn);
            }
        }
    };
    const RstServer = struct {
        listener: pnet.Listener,
        stop_flag: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(u32) = .init(0),
        rst_applied: std.atomic.Value(u32) = .init(0),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                _ = http_connection.drainTlsClientHelloForTest(conn);
                if (http_connection.setSocketLingerZeroForTest(conn)) {
                    _ = self.rst_applied.fetchAdd(1, .acq_rel);
                }
                pnet.closeSocket(conn);
            }
        }
    };
    const ExpectKind = enum { eof, rst };
    const Expect = struct {
        fn err(client: *Client, expected: anyerror, kind: ExpectKind, res: anyerror!RequestResult) !void {
            if (res) |val| {
                switch (val) {
                    .full_body => |fb| client.allocator.free(fb.body),
                    .streaming_response => |sr| {
                        if (sr.abort_registry) |reg| reg.unregister(sr.request);
                        sr.request.deinit();
                        client.allocator.destroy(sr.request);
                        http_connection.releaseManagerClient(sr.manager_client);
                        http_proxy.releaseClient(sr.proxied_client);
                    },
                }
                http_connection.printTlsObsDiagnostic(expected, null);
                return error.TestExpectedError;
            } else |actual| {
                switch (kind) {
                    .eof => try http_connection.expectTlsEofErrorForTest(expected, actual),
                    .rst => try http_connection.expectTlsRstErrorForTest(expected, actual),
                }
            }
        }
    };

    const listener = try pnet.listenLoopback(0, 8);
    var srv = EofServer{ .listener = listener };
    var srv_started = false;
    defer {
        if (srv_started) {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
        }
        pnet.closeSocket(srv.listener.sock);
    }
    srv.thread = try std.Thread.spawn(.{}, EofServer.run, .{&srv});
    srv_started = true;

    const rst_listener = try pnet.listenLoopback(0, 8);
    var rst_srv = RstServer{ .listener = rst_listener };
    var rst_srv_started = false;
    defer {
        if (rst_srv_started) {
            rst_srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(rst_srv.listener.sock);
            rst_srv.thread.join();
        }
        pnet.closeSocket(rst_srv.listener.sock);
    }
    rst_srv.thread = try std.Thread.spawn(.{}, RstServer.run, .{&rst_srv});
    rst_srv_started = true;

    var io_rt = @import("platform").signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{srv.listener.port});

    var old_client = Client.initWithBaseUrl(std.testing.allocator, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    _ = old_client.provider();
    try std.testing.expectEqual(@as(usize, 0), old_client.observe_io.bound_self.load(.acquire));

    old_client.observe_io.bind(&old_client.http_client);
    try std.testing.expectEqual(@intFromPtr(&old_client.observe_io), old_client.observe_io.bound_self.load(.acquire));
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&old_client.observe_io)), old_client.http_client.io.userdata);

    var moved_client = old_client;
    @memset(@as([*]volatile u8, @ptrCast(&old_client))[0..@sizeOf(Client)], 0xaa);
    moved_client.http_client.now = std.Io.Clock.real.now(io_rt.io());
    try Expect.err(
        &moved_client,
        error.ConnectionResetByPeer,
        .eof,
        moved_client.doRequest("{}", false, null, null, 1024),
    );
    try std.testing.expectEqual(@intFromPtr(&moved_client.observe_io), moved_client.observe_io.bound_self.load(.acquire));
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&moved_client.observe_io)), moved_client.http_client.io.userdata);

    var moved_again = moved_client;
    @memset(@as([*]volatile u8, @ptrCast(&moved_client))[0..@sizeOf(Client)], 0xaa);
    defer moved_again.deinit();

    _ = moved_again.provider();
    try std.testing.expectEqual(@intFromPtr(&moved_client.observe_io), moved_again.observe_io.bound_self.load(.acquire));
    try Expect.err(
        &moved_again,
        error.ConnectionResetByPeer,
        .eof,
        moved_again.doRequest("{}", false, null, null, 1024),
    );
    try std.testing.expectEqual(@intFromPtr(&moved_again.observe_io), moved_again.observe_io.bound_self.load(.acquire));
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&moved_again.observe_io)), moved_again.http_client.io.userdata);
    try std.testing.expectEqual(@as(u32, 2), srv.accepted.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), srv.drained_ok.load(.acquire));

    {
        var bound_before_move = Client.initWithBaseUrl(std.testing.allocator, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        bound_before_move.observe_io.bind(&bound_before_move.http_client);
        var direct_deinit_client = bound_before_move;
        @memset(@as([*]volatile u8, @ptrCast(&bound_before_move))[0..@sizeOf(Client)], 0xaa);
        direct_deinit_client.deinit();
    }

    {
        var rst_url_buf: [64]u8 = undefined;
        const rst_url = try std.fmt.bufPrint(&rst_url_buf, "https://127.0.0.1:{d}/v1/messages", .{rst_srv.listener.port});
        var rst_client = Client.initWithBaseUrl(std.testing.allocator, io_rt.io(), "k", "claude-3-5-haiku-20241022", rst_url);
        defer rst_client.deinit();
        rst_client.http_client.now = std.Io.Clock.real.now(io_rt.io());
        try Expect.err(
            &rst_client,
            error.ConnectionResetByPeer,
            .rst,
            rst_client.doRequest("{}", false, null, null, 1024),
        );
        try std.testing.expectEqual(@as(u32, 1), rst_srv.accepted.load(.acquire));
        try std.testing.expectEqual(@as(u32, 1), rst_srv.rst_applied.load(.acquire));
    }
}

test "non-streaming sendMessage replays slow-chunked JSON across text/html and missing Content-Type and unregisters abort_registry slot" {
    const a = std.testing.allocator;
    const pnet = @import("platform").net;
    const psync = @import("platform").sync;

    const json_body =
        "{\"id\":\"msg_01\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-3-5-haiku-20241022\"," ++
        "\"content\":[{\"type\":\"text\",\"text\":\"non-stream replay ok\"}],\"stop_reason\":\"end_turn\"," ++
        "\"usage\":{\"input_tokens\":3,\"output_tokens\":5}}";

    const NonStreamServer = struct {
        listener: pnet.Listener,
        content_type: ?[]const u8,
        stop_flag: std.atomic.Value(bool) = .init(false),
        requests: std.atomic.Value(usize) = .init(0),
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
            var unread = content_len -| (total - he);
            while (unread > 0) {
                const n = pnet.recv(conn, buf[0..@min(unread, buf.len)]);
                if (n <= 0) return;
                unread -= @intCast(n);
            }
        }

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                defer pnet.closeSocket(conn);
                drainReq(conn);
                _ = self.requests.fetchAdd(1, .acq_rel);

                var hdr_buf: [256]u8 = undefined;
                var fbs: std.Io.Writer = .fixed(&hdr_buf);
                fbs.writeAll("HTTP/1.1 200 OK\r\n") catch continue;
                if (self.content_type) |ct| {
                    fbs.print("content-type: {s}\r\n", .{ct}) catch continue;
                }
                fbs.writeAll("transfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch continue;
                if (!sendAll(conn, fbs.buffered())) continue;

                var pos: usize = 0;
                while (pos < json_body.len) {
                    const end = @min(pos + 2, json_body.len);
                    var len_buf: [16]u8 = undefined;
                    const len_hdr = std.fmt.bufPrint(&len_buf, "{x}\r\n", .{end - pos}) catch break;
                    if (!sendAll(conn, len_hdr)) break;
                    if (!sendAll(conn, json_body[pos..end])) break;
                    if (!sendAll(conn, "\r\n")) break;
                    pos = end;
                    psync.sleepMs(1);
                }
                _ = sendAll(conn, "0\r\n\r\n");
            }
        }
    };

    const content_types = [_]?[]const u8{ "text/html; charset=utf-8", null };
    for (content_types) |ct| {
        var srv = NonStreamServer{
            .listener = try pnet.listenLoopback(0, 16),
            .content_type = ct,
        };
        srv.thread = try std.Thread.spawn(.{}, NonStreamServer.run, .{&srv});
        defer {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
            pnet.closeSocket(srv.listener.sock);
        }

        var io_rt = @import("platform").signal.threadedIo(a, .{});
        defer io_rt.deinit();

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();

        const msgs = [_]types.ApiMessage{
            .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "summarize" }} },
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
        try std.testing.expectEqual(@as(usize, 1), srv.requests.load(.acquire));
        try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"non-stream replay ok\"}]", resp.content);
        const sr = resp.stop_reason orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("end_turn", sr);
    }
}

var client_connect_signal_hits: std.atomic.Value(u32) = .init(0);

fn countClientConnectSignal(_: std.posix.SIG) callconv(.c) void {
    _ = client_connect_signal_hits.fetchAdd(1, .acq_rel);
}

test "Client: connect interrupted by a signal finishes on the same connection without failing the request" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const pnet = @import("platform").net;
    const psync = @import("platform").sync;
    client_connect_signal_hits.store(0, .release);

    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = countClientConnectSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.USR1, &action, &previous);
    defer std.posix.sigaction(std.posix.SIG.USR1, &previous, null);

    const listener = try pnet.listenLoopback(0, 1);
    defer pnet.closeSocket(listener.sock);

    var fillers: [32]pnet.Socket = undefined;
    var filler_count: usize = 0;
    defer {
        for (fillers[0..filler_count]) |sock| pnet.closeSocket(sock);
    }

    var in_addr: std.c.sockaddr.in = .{
        .family = std.c.AF.INET,
        .port = std.mem.nativeToBig(u16, listener.port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        .zero = [_]u8{0} ** 8,
    };
    var queue_saturated = false;
    while (filler_count < fillers.len) {
        const sock = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
        if (sock < 0) break;
        if (!pnet.setNonblocking(sock, true)) {
            pnet.closeSocket(sock);
            break;
        }
        const rc = std.c.connect(sock, @ptrCast(&in_addr), @sizeOf(std.c.sockaddr.in));
        if (rc < 0 and !pnet.pollWritable(sock, 15)) {
            pnet.closeSocket(sock);
            queue_saturated = true;
            break;
        }
        fillers[filler_count] = sock;
        filler_count += 1;
    }
    if (!queue_saturated) return error.SkipZigTest;

    var io_rt = @import("platform").signal.threadedIo(a, .{
        .async_limit = .nothing,
        .concurrent_limit = .nothing,
    });
    defer io_rt.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{listener.port});
    var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
    defer client.deinit();

    const Worker = struct {
        c: *Client,
        tid_bits: std.atomic.Value(usize) = .init(0),
        ready: std.atomic.Value(bool) = .init(false),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.tid_bits.store(@intFromPtr(std.c.pthread_self()), .release);
            self.ready.store(true, .release);
            const msgs = [_]types.ApiMessage{
                .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "ping" }} },
            };
            var stream = self.c.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 1, 1, null) catch |e| {
                self.err = e;
                return;
            };
            defer stream.deinit();
            while (true) {
                const ev = (stream.next() catch |e| {
                    self.err = e;
                    return;
                }) orelse break;
                switch (ev) {
                    .text => |t| self.c.allocator.free(t),
                    else => {},
                }
                if (stream.done) break;
            }
        }
    };

    var worker = Worker{ .c = &client };
    const worker_thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    while (!worker.ready.load(.acquire)) psync.sleepMs(1);
    psync.sleepMs(25);
    const tid: std.c.pthread_t = @ptrFromInt(worker.tid_bits.load(.acquire));
    _ = std.c.pthread_kill(tid, std.posix.SIG.USR1);
    psync.sleepMs(15);

    var served_requests: usize = 0;
    var rounds: usize = 0;
    while (served_requests == 0 and rounds < 150) : (rounds += 1) {
        if (!pnet.pollReadable(listener.sock, 100)) continue;
        if (pnet.acceptConn(listener.sock)) |conn| {
            defer pnet.closeSocket(conn);
            if (!pnet.pollReadable(conn, 1_000)) continue;
            served_requests += 1;
            pnet.setRecvTimeoutMs(conn, 500);
            var req_buf: [2048]u8 = undefined;
            _ = pnet.recv(conn, &req_buf);
            const sse =
                "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n" ++
                "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1}}}\n\n" ++
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
                "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"pong\"}}\n\n" ++
                "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
                "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
            var off: usize = 0;
            while (off < sse.len) {
                const n = pnet.send(conn, sse[off..]);
                if (n <= 0) break;
                off += @intCast(n);
            }
        }
    }

    worker_thread.join();
    try std.testing.expect(client_connect_signal_hits.load(.acquire) >= 1);
    if (worker.err) |e| return e;
    try std.testing.expectEqual(@as(usize, 1), served_requests);
}

test "Client: unprovable interrupted connect enters pre-send budget while Unexpected and post-send failures never resend as setup errors" {
    const a = std.testing.allocator;
    const pnet = @import("platform").net;

    const ServerMode = enum { ok_sse, drop_after_request_body, drop_mid_response_body };
    const LocalServer = struct {
        listener: pnet.Listener,
        mode: ServerMode,
        stop_flag: std.atomic.Value(bool) = .init(false),
        requests_with_body: std.atomic.Value(u32) = .init(0),
        thread: std.Thread = undefined,

        fn readRequestWithBody(conn: pnet.Socket) bool {
            pnet.setRecvTimeoutMs(conn, 500);
            var buf: [4096]u8 = undefined;
            var used: usize = 0;
            var header_end: ?usize = null;
            var content_len: usize = 0;
            while (used < buf.len) {
                const n = pnet.recv(conn, buf[used..]);
                if (n <= 0) break;
                used += @intCast(n);
                if (header_end == null) {
                    if (std.mem.indexOf(u8, buf[0..used], "\r\n\r\n")) |idx| {
                        header_end = idx + 4;
                        var lines = std.mem.splitSequence(u8, buf[0..idx], "\r\n");
                        while (lines.next()) |line| {
                            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-length")) {
                                content_len = std.fmt.parseUnsigned(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
                            }
                        }
                    }
                }
                if (header_end) |hend| {
                    if (used >= hend + content_len and content_len > 0) return true;
                }
            }
            return false;
        }

        fn sendAll(conn: pnet.Socket, bytes: []const u8) void {
            var off: usize = 0;
            while (off < bytes.len) {
                const n = pnet.send(conn, bytes[off..]);
                if (n <= 0) return;
                off += @intCast(n);
            }
        }

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                defer pnet.closeSocket(conn);
                if (readRequestWithBody(conn)) {
                    _ = self.requests_with_body.fetchAdd(1, .acq_rel);
                }
                switch (self.mode) {
                    .ok_sse => {
                        const sse =
                            "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n" ++
                            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1}}}\n\n" ++
                            "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
                            "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
                        sendAll(conn, sse);
                    },
                    .drop_after_request_body => {},
                    .drop_mid_response_body => {
                        sendAll(conn, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n10\r\n{\"id\":\"cut\"");
                    },
                }
            }
        }
    };

    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "check" }} },
    };

    {
        var srv = LocalServer{ .listener = try pnet.listenLoopback(0, 8), .mode = .ok_sse };
        srv.thread = try std.Thread.spawn(.{}, LocalServer.run, .{&srv});
        defer {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
            pnet.closeSocket(srv.listener.sock);
        }

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();

        var pending_injector = RequestSetupFailureInjector{
            .remaining = 2,
            .failure = error.ConnectionPending,
            .os_tag = .macos,
        };
        client.request_setup_failure_injector = &pending_injector;
        var connect_not_sent: u32 = 0;
        const NoopReporter = struct {
            fn onFailed(_: *anyopaque, _: u32, _: u32, _: u64) bool {
                return true;
            }
            fn onBefore(_: *anyopaque, _: u32, _: u32) bool {
                return true;
            }
        };
        var dummy_ctx: u8 = 0;
        const reporter = RetryReporter{
            .state = &dummy_ctx,
            .failedFn = NoopReporter.onFailed,
            .beforeAttemptFn = NoopReporter.onBefore,
            .connect_budget_enabled = true,
            .connect_not_sent_failures_out = &connect_not_sent,
        };

        var stream = try client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 1, 1, reporter);
        defer stream.deinit();
        while (try stream.next()) |ev| {
            switch (ev) {
                .text => |t| a.free(t),
                else => {},
            }
            if (stream.done) break;
        }
        try std.testing.expectEqual(@as(u32, 0), pending_injector.remaining);
        try std.testing.expectEqual(@as(u32, 2), connect_not_sent);
        try std.testing.expectEqual(@as(u32, 1), srv.requests_with_body.load(.acquire));

        var unexpected_injector = RequestSetupFailureInjector{
            .remaining = 5,
            .failure = error.Unexpected,
            .os_tag = .macos,
        };
        client.request_setup_failure_injector = &unexpected_injector;
        connect_not_sent = 0;
        try std.testing.expectError(
            error.RequestFailed,
            client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 3, 1, reporter),
        );
        try std.testing.expectEqual(@as(u32, 4), unexpected_injector.remaining);
        try std.testing.expectEqual(@as(u32, 0), connect_not_sent);
        try std.testing.expectEqual(@as(u32, 1), srv.requests_with_body.load(.acquire));
    }

    {
        var srv = LocalServer{ .listener = try pnet.listenLoopback(0, 8), .mode = .drop_after_request_body };
        srv.thread = try std.Thread.spawn(.{}, LocalServer.run, .{&srv});
        defer {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
            pnet.closeSocket(srv.listener.sock);
        }

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();

        var connect_not_sent: u32 = 0;
        const NoopReporter = struct {
            fn onFailed(_: *anyopaque, _: u32, _: u32, _: u64) bool {
                return true;
            }
            fn onBefore(_: *anyopaque, _: u32, _: u32) bool {
                return true;
            }
        };
        var dummy_ctx: u8 = 0;
        const reporter = RetryReporter{
            .state = &dummy_ctx,
            .failedFn = NoopReporter.onFailed,
            .beforeAttemptFn = NoopReporter.onBefore,
            .connect_budget_enabled = true,
            .connect_not_sent_failures_out = &connect_not_sent,
        };
        try std.testing.expectError(
            error.TransientNetwork,
            client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 1, 1, reporter),
        );
        try std.testing.expectEqual(@as(u32, 0), connect_not_sent);
        try std.testing.expectEqual(@as(u32, 1), srv.requests_with_body.load(.acquire));
    }

    {
        var srv = LocalServer{ .listener = try pnet.listenLoopback(0, 8), .mode = .drop_mid_response_body };
        srv.thread = try std.Thread.spawn(.{}, LocalServer.run, .{&srv});
        defer {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
            pnet.closeSocket(srv.listener.sock);
        }

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();

        try std.testing.expectError(error.RequestFailed, client.sendMessage(&msgs, null, null));
        try std.testing.expectEqual(@as(u32, 1), srv.requests_with_body.load(.acquire));
    }
}

test "Client distinguishes TLS mid-handshake disconnect, proxied tunnel TLS drop, and post-connect HTTP drop" {
    const a = std.testing.allocator;
    const pnet = @import("platform").net;

    const DropMode = enum { tls_eof, proxy_tunnel_eof, http_head_eof };

    const DropServer = struct {
        listener: pnet.Listener,
        mode: DropMode,
        stop_flag: std.atomic.Value(bool) = .init(false),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                defer pnet.closeSocket(conn);
                switch (self.mode) {
                    .tls_eof => {
                        _ = http_connection.drainTlsClientHelloForTest(conn);
                    },
                    .proxy_tunnel_eof => {
                        var buf: [2048]u8 = undefined;
                        var got: usize = 0;
                        while (got < buf.len and std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") == null) {
                            const n = pnet.recv(conn, buf[got..]);
                            if (n <= 0) break;
                            got += @intCast(n);
                        }
                        const ok = "HTTP/1.1 200 Connection Established\r\n\r\n";
                        var sent: usize = 0;
                        while (sent < ok.len) {
                            const n = pnet.send(conn, ok[sent..]);
                            if (n <= 0) break;
                            sent += @intCast(n);
                        }
                        _ = http_connection.drainTlsClientHelloForTest(conn);
                    },
                    .http_head_eof => {
                        var buf: [4096]u8 = undefined;
                        var got: usize = 0;
                        while (got < buf.len and std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") == null) {
                            const n = pnet.recv(conn, buf[got..]);
                            if (n <= 0) break;
                            got += @intCast(n);
                        }
                    },
                }
            }
        }
    };

    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "ping" }} },
    };

    {
        var srv = DropServer{ .listener = try pnet.listenLoopback(0, 16), .mode = .tls_eof };
        srv.thread = try std.Thread.spawn(.{}, DropServer.run, .{&srv});
        defer {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
            pnet.closeSocket(srv.listener.sock);
        }

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();

        var capture = model_error.Capture{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        model_error.beginRequest();
        try std.testing.expectError(error.ConnectionResetByPeer, client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 1, 1, null));
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        const view = detail.view();
        try std.testing.expectEqualStrings("tls_handshake_dropped", view.code orelse return error.TestUnexpectedResult);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "encrypted connection disconnected") != null);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "expired") == null);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "system clock") == null);
    }

    {
        var srv = DropServer{ .listener = try pnet.listenLoopback(0, 16), .mode = .proxy_tunnel_eof };
        srv.thread = try std.Thread.spawn(.{}, DropServer.run, .{&srv});
        defer {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
            pnet.closeSocket(srv.listener.sock);
        }

        var proxy_buf: [96]u8 = undefined;
        const proxy_z = try std.fmt.bufPrintZ(&proxy_buf, "http://proxyuser:secretpass@127.0.0.1:{d}", .{srv.listener.port});
        platform_paths.setEnv("HTTPS_PROXY", proxy_z);
        defer platform_paths.unsetEnv("HTTPS_PROXY");

        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", "https://example.invalid/v1/messages");
        defer client.deinit();

        var capture = model_error.Capture{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        model_error.beginRequest();
        try std.testing.expectError(error.TlsInitializationFailed, client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 1, 1, null));
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        const view = detail.view();
        try std.testing.expectEqualStrings("tls_handshake_dropped", view.code orelse return error.TestUnexpectedResult);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "encrypted connection disconnected") != null);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "proxyuser") == null);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "secretpass") == null);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "expired") == null);
    }

    {
        var srv = DropServer{ .listener = try pnet.listenLoopback(0, 16), .mode = .http_head_eof };
        srv.thread = try std.Thread.spawn(.{}, DropServer.run, .{&srv});
        defer {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
            pnet.closeSocket(srv.listener.sock);
        }

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", url);
        defer client.deinit();

        var capture = model_error.Capture{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        model_error.beginRequest();
        try std.testing.expectError(error.TransientNetwork, client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 1, 1, null));
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        const view = detail.view();
        try std.testing.expectEqualStrings("connection_interrupted", view.code orelse return error.TestUnexpectedResult);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "interrupted after connecting") != null);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "Could not connect") == null);
    }
}

test "Client classifies #1953 custom connect errors across direct and proxied setup while preserving ContextWindowExceeded and Unexpected" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "check" }} },
    };

    {
        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", "http://127.0.0.1:1/v1/messages");
        defer client.deinit();

        var pending_inj = RequestSetupFailureInjector{
            .remaining = 2,
            .failure = error.ConnectionPending,
            .os_tag = .macos,
        };
        client.request_setup_failure_injector = &pending_inj;
        var capture = model_error.Capture{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        model_error.beginRequest();
        try std.testing.expectError(
            error.ConnectionPending,
            client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 2, 1, null),
        );
        try std.testing.expectEqual(@as(u32, 0), pending_inj.remaining);
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        const view = detail.view();
        try std.testing.expectEqual(model_error.Category.connection, view.category);
        try std.testing.expectEqual(model_error.Retry.retryable, view.retry);
        try std.testing.expectEqualStrings("endpoint_unreachable", view.code orelse return error.TestUnexpectedResult);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "ConnectionPending") == null);
    }

    const NonRetryCase = struct {
        err: anyerror,
        expected_code: []const u8,
        expected_last_err: []const u8,
    };
    const non_retry_cases = [_]NonRetryCase{
        .{ .err = error.AccessDenied, .expected_code = "connection_blocked", .expected_last_err = "AccessDenied" },
        .{ .err = error.PermissionDenied, .expected_code = "connection_blocked", .expected_last_err = "AccessDenied" },
        .{ .err = error.ProcessFdQuotaExceeded, .expected_code = "network_resources_exhausted", .expected_last_err = "ProcessFdQuotaExceeded" },
        .{ .err = error.SystemFdQuotaExceeded, .expected_code = "network_resources_exhausted", .expected_last_err = "SystemFdQuotaExceeded" },
        .{ .err = error.SystemResources, .expected_code = "network_resources_exhausted", .expected_last_err = "SystemResources" },
        .{ .err = error.AddressFamilyUnsupported, .expected_code = "endpoint_unreachable", .expected_last_err = "AddressFamilyUnsupported" },
        .{ .err = error.ProtocolUnsupportedBySystem, .expected_code = "endpoint_unreachable", .expected_last_err = "ProtocolUnsupportedBySystem" },
    };

    for (non_retry_cases) |nc| {
        last_error.clear();
        defer last_error.clear();
        var client = Client.initWithBaseUrl(a, io_rt.io(), "k", "claude-3-5-haiku-20241022", "http://127.0.0.1:1/v1/messages");
        defer client.deinit();

        var inj = RequestSetupFailureInjector{
            .remaining = 4,
            .failure = nc.err,
            .os_tag = .macos,
        };
        client.request_setup_failure_injector = &inj;
        var connect_not_sent: u32 = 0;
        var dummy_ctx: u8 = 0;
        const NoopReporter = struct {
            fn onFailed(_: *anyopaque, _: u32, _: u32, _: u64) bool {
                return true;
            }
            fn onBefore(_: *anyopaque, _: u32, _: u32) bool {
                return true;
            }
        };
        const reporter = RetryReporter{
            .state = &dummy_ctx,
            .failedFn = NoopReporter.onFailed,
            .beforeAttemptFn = NoopReporter.onBefore,
            .connect_budget_enabled = true,
            .connect_not_sent_failures_out = &connect_not_sent,
        };

        var capture = model_error.Capture{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        model_error.beginRequest();
        try std.testing.expectError(
            error.RequestFailed,
            client.sendMessageStreamFullRetry(&msgs, null, null, null, null, null, 3, 1, reporter),
        );
        try std.testing.expectEqual(@as(u32, 3), inj.remaining);
        try std.testing.expectEqual(@as(u32, 0), connect_not_sent);
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        const view = detail.view();
        try std.testing.expectEqual(model_error.Category.connection, view.category);
        try std.testing.expectEqual(model_error.Retry.not_retryable, view.retry);
        try std.testing.expectEqualStrings(nc.expected_code, view.code orelse return error.TestUnexpectedResult);
        try std.testing.expect(std.mem.indexOf(u8, view.message, "RequestFailed") == null);
        var summary_buf: [last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const summary = last_error.take(&summary_buf) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, summary, nc.expected_last_err) != null);
    }

    {
        var host = "localhost".*;
        var proxied = http_proxy.ProxiedClient{
            .client = .{ .allocator = a, .io = std.testing.io },
            .proxy = .{ .protocol = .plain, .host = .{ .bytes = &host }, .authorization = null, .port = 8080, .supports_connect = true },
            .tunnel = .{ .inner_io = std.testing.io, .proxy_host = .{ .bytes = &host }, .proxy_port = 8080, .target_host = &host, .target_port = 443, .authorization = null },
            .host_bytes = &host,
            .authorization = null,
            .variable = "HTTPS_PROXY",
        };
        defer proxied.client.deinit();
        const rid = log.genRequestId();

        {
            var capture = model_error.Capture{};
            const scope = model_error.Scope.enter(&capture);
            defer scope.exit();
            model_error.beginRequest();
            proxied.tunnel.?.established = false;
            try std.testing.expectEqual(error.ConnectionPending, requestSetupFailureVia("client", rid, &proxied, error.ConnectionPending));
            var detail: model_error.Detail = .{};
            capture.finish(&detail);
            try std.testing.expectEqualStrings("proxy_unreachable", detail.view().code orelse return error.TestUnexpectedResult);
        }

        {
            var capture = model_error.Capture{};
            const scope = model_error.Scope.enter(&capture);
            defer scope.exit();
            model_error.beginRequest();
            proxied.tunnel.?.established = true;
            try std.testing.expectEqual(error.TlsInitializationFailed, requestSetupFailureVia("client", rid, &proxied, error.ConnectionPending));
            var detail: model_error.Detail = .{};
            capture.finish(&detail);
            try std.testing.expectEqualStrings("tls_handshake_dropped", detail.view().code orelse return error.TestUnexpectedResult);
        }

        {
            var capture = model_error.Capture{};
            const scope = model_error.Scope.enter(&capture);
            defer scope.exit();
            model_error.beginRequest();
            proxied.tunnel.?.established = false;
            try std.testing.expectEqual(error.RequestFailed, requestSetupFailureVia("client", rid, &proxied, error.SystemResources));
            var detail: model_error.Detail = .{};
            capture.finish(&detail);
            try std.testing.expectEqualStrings("network_resources_exhausted", detail.view().code orelse return error.TestUnexpectedResult);
        }

        {
            var capture = model_error.Capture{};
            const scope = model_error.Scope.enter(&capture);
            defer scope.exit();
            model_error.beginRequest();
            proxied.tunnel.?.established = false;
            try std.testing.expectEqual(error.RequestFailed, requestSetupFailureVia("client", rid, &proxied, error.AddressFamilyUnsupported));
            var detail: model_error.Detail = .{};
            capture.finish(&detail);
            try std.testing.expectEqualStrings("proxy_unreachable", detail.view().code orelse return error.TestUnexpectedResult);
        }
    }

    {
        last_error.clear();
        defer last_error.clear();
        var capture = model_error.Capture{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        model_error.beginRequest();
        noteConnectFailure(error.ContextWindowExceeded);
        try std.testing.expect(!capture.has_failure);

        model_error.noteStreamError("{\"error\":{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"message\":\"Input exceeds the context limit (150000 tokens).\"}}");
        var retry = ConnectRetryFor("client").init(3, 1, null, null);
        try std.testing.expectError(error.ContextWindowExceeded, retry.afterFailure(error.ContextWindowExceeded, null));
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        try std.testing.expectEqual(model_error.Category.context_window, detail.view().category);
        try std.testing.expectEqualStrings("context_length_exceeded", detail.view().code orelse return error.TestUnexpectedResult);
    }
}
