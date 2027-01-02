//! Provider:多 LLM 后端的可插拔接口(vtable),形状同 UiBackend。
//!
//! 设计(见 metaknow root「多 Provider 分离架构设计」f5no2pxq9rqvs99t23x8):
//! agent_loop core 只调 Provider 的语义方法,不知协议/认证/URL/SSE 格式。多 provider 的全部
//! 脏活(Anthropic / OpenAI / Gemini / Grok 各自的 wire format + 认证)锁在各 Provider 实现里。
//!
//! **中立 IR 是归一点**:请求侧用中立 ApiMessage/ToolDefinition,响应侧用中立 StreamHandle
//! (吐 StreamEvent:text/tool_use_start/usage/done)+ ApiResponse。各 provider 在自己实现内部
//! 翻译进/出这套 IR。agent_loop 拿到的永远是中立类型,换 provider 一行不改。
//!
//! **非 generic**:接口只认中立类型(StreamHandle / ApiResponse,均在 api/stream.zig 这一叶子层),
//! 不出现任何 provider 具体类型(如 client.zig 的 StreamResponse)。故无循环依赖、无需 generic 绕。
//! 各 provider 的具体 StreamResponse 各自 .handle() 成中立 StreamHandle。
//!
//! 认证不抽统一接口:OAuth/SigV4/企业中转站差异太大,是每个 Provider 实现的私事,塞在 sendStream
//! 内部(对齐 cc——它也没抽 Auth)。

const std = @import("std");
const types = @import("../types.zig");
const image_capability = @import("image_capability.zig");
const json_mod = @import("../json.zig");
const api_stream = @import("stream.zig");
const request_overrides = @import("request_overrides.zig");
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const sync = @import("platform").sync;
const platform_thread = @import("platform").thread;
const log = @import("metacodes-base").util.log;
const error_class = @import("error_class.zig");
const auth_header_mod = @import("auth_header.zig");

/// How this provider reaches its model: everything another process needs to
/// make the same request against the same account. A sealed Skill's gateway
/// (doc/SEALED_SKILL_PROTOCOL.md §8.1) runs the Skill's model calls with the
/// client's own route, so the model, the endpoint and the account are the
/// ones the user's fork would have used. Slices borrow the provider.
pub const ProviderRoute = struct {
    kind: types.ProviderKind,
    base_url: []const u8,
    model: []const u8,
    /// The secret as the provider sends it (API key or bearer token).
    credential: []const u8,
    /// Null keeps the kind's default header.
    auth_scheme: ?auth_header_mod.AuthScheme = null,
    openai_protocol: types.OpenAIProtocol = .chat_completions,
};

pub const StreamHandle = api_stream.StreamHandle;
pub const ApiResponse = api_stream.ApiResponse;
pub const RetryReporter = api_stream.RetryReporter;

pub const WaitNoticeKind = enum {
    waiting_head,
    retrying_head_timeout,
    waiting_body,
    @"unreachable",
    connection_dropped,
    service_busy,
};

pub const RetryReason = enum {
    connection_failed,
    dns_failed,
    head_timeout,
    tls_failed,
    rate_limited,
    overloaded,
    server_error,
    stream_interrupted,
};

pub fn classifyRetryReason(failure: []const u8) RetryReason {
    if (std.mem.eql(u8, failure, "UnknownHostName") or
        std.mem.eql(u8, failure, "NameServerFailure") or
        std.mem.eql(u8, failure, "TemporaryNameServerFailure") or
        std.mem.eql(u8, failure, "NoAddressReturned"))
    {
        return .dns_failed;
    }
    if (std.mem.eql(u8, failure, "HeadTimeout")) return .head_timeout;
    if (std.mem.eql(u8, failure, "TlsInitializationFailed")) return .tls_failed;
    if (std.mem.eql(u8, failure, "RateLimited")) return .rate_limited;
    if (std.mem.eql(u8, failure, "ServiceUnavailable")) return .overloaded;
    if (std.mem.eql(u8, failure, "ServerError") or std.mem.eql(u8, failure, "BadGateway")) return .server_error;
    if (std.mem.eql(u8, failure, "StreamStalled") or
        std.mem.eql(u8, failure, "StreamIncomplete") or
        std.mem.eql(u8, failure, "RequestFailed"))
    {
        return .stream_interrupted;
    }
    return .connection_failed;
}

pub fn isPreSendConnectFailureName(failure: []const u8) bool {
    return std.mem.eql(u8, failure, "ConnectionRefused") or
        std.mem.eql(u8, failure, "ConnectFailed") or
        std.mem.eql(u8, failure, "ConnectionResetByPeer") or
        std.mem.eql(u8, failure, "HttpConnectionClosing") or
        std.mem.eql(u8, failure, "BrokenPipe") or
        std.mem.eql(u8, failure, "TemporaryNameServerFailure") or
        std.mem.eql(u8, failure, "NameServerFailure") or
        std.mem.eql(u8, failure, "UnknownHostName") or
        std.mem.eql(u8, failure, "NoAddressReturned") or
        std.mem.eql(u8, failure, "NetworkUnreachable") or
        std.mem.eql(u8, failure, "HostUnreachable") or
        std.mem.eql(u8, failure, "AddressNotAvailable") or
        std.mem.eql(u8, failure, "AddressUnavailable") or
        std.mem.eql(u8, failure, "NetworkDown") or
        std.mem.eql(u8, failure, "ConnectionTimedOut") or
        std.mem.eql(u8, failure, "Timeout");
}

pub const OutageClock = struct {
    pub const StartPolicy = enum {
        from_connect_start,
        from_failure_detected,
        none,
    };

    attempt_connect_started_ms: ?u64 = null,
    started_ms: ?u64 = null,

    pub fn policyForReason(reason: RetryReason) StartPolicy {
        return switch (reason) {
            .connection_failed, .dns_failed, .tls_failed => .from_connect_start,
            .stream_interrupted => .from_failure_detected,
            .rate_limited, .overloaded, .server_error, .head_timeout => .none,
        };
    }

    pub fn noteConnectStart(self: *OutageClock, now_ms: u64) void {
        self.attempt_connect_started_ms = now_ms;
    }

    pub fn noteRetryScheduled(self: *OutageClock, reason: RetryReason, now_ms: u64) u64 {
        switch (policyForReason(reason)) {
            .from_connect_start => {
                if (self.started_ms == null) {
                    self.started_ms = self.attempt_connect_started_ms orelse now_ms;
                }
                return now_ms -| (self.started_ms orelse now_ms);
            },
            .from_failure_detected => {
                if (self.started_ms == null) {
                    self.started_ms = now_ms;
                }
                return now_ms -| (self.started_ms orelse now_ms);
            },
            .none => {
                self.started_ms = null;
                return 0;
            },
        }
    }

    pub fn elapsedMs(self: *const OutageClock, now_ms: u64) u64 {
        const started = self.started_ms orelse return 0;
        return now_ms -| started;
    }

    pub fn isActive(self: *const OutageClock) bool {
        return self.started_ms != null;
    }

    pub fn clear(self: *OutageClock) void {
        self.started_ms = null;
    }
};

pub const WaitNotice = struct {
    seq: u64 = 0,
    active: bool,
    kind: WaitNoticeKind,
    elapsed_ms: u64 = 0,
    remaining_delay_ms: u64 = 0,
    attempt: u32 = 0,
    max: u32 = 0,
    reason: ?RetryReason = null,
    leave_recovery_note: bool = false,
    outage_elapsed_ms: u64 = 0,
};

pub const WaitNoticeSinkFn = *const fn (ctx: *anyopaque, notice: WaitNotice) void;

pub const WaitNoticeSink = struct {
    ctx: *anyopaque,
    emit_fn: WaitNoticeSinkFn,
};

pub const WaitTuning = struct {
    head_notice_ms: u64 = 20_000,
    body_notice_ms: u64 = 60_000,
    repeat_interval_ms: u64 = 60_000,
    outage_debounce_ms: u64 = 2_000,
    recovery_note_ms: u64 = 30_000,
};

/// Registry for in-flight HTTP requests that borrow an AbortSignal.
/// Concrete transports register only after the request is initialized and
/// unregister before destroying it. `cancel` runs the transport's shutdown
/// hook under the same lock, closing the lifetime race without knowing HTTP
/// details in this neutral module.
///
/// **Liveness (2026-09-10)**: a request registered with `idle_limit_ms > 0` is
/// also watched by a monitor thread. When no byte has arrived for that long the
/// monitor runs the same shutdown hook, so a read that is blocked in the kernel
/// returns instead of waiting forever — a TUI session froze for 40 minutes on a
/// gateway connection that stayed ESTABLISHED and silent; nothing else (abort
/// flag, watchdog, Ctrl+C) can wake a thread that sits in `readv`. The
/// transport reads `stalled` afterwards to report `StreamStalled` rather than
/// a generic connection error.
///
/// **Two phases, two limits (2026-09-11)**: the clock is refreshed by
/// `LivenessReader` on every transport read — bytes are the evidence of life,
/// not parsed events. A tool call's `input_json_delta` frames, SSE pings and
/// unknown events used to leave the clock untouched, so a legitimate 126 s
/// tool call died as "stalled" although bytes arrived every second. The
/// request is registered with the strict head-phase limit; once the response
/// head is accepted the transport switches the slot to the body-phase limit
/// with `setIdleLimit` (larger: a gateway may generate a whole tool call
/// before writing a single byte of it).
///
/// **Dead connections (2026-10-24)**: the body-phase limit is about *progress*
/// and is long (up to 30 minutes) because a gateway may legitimately sit on a
/// whole tool call. A connection that has died without a FIN or RST looks the
/// same to it — a session waited 1801 s on a socket that had received 6.5 KB
/// and then nothing, not even the keepalive pings that endpoint otherwise sends
/// every ≤15 s. So the registry also learns, per endpoint (one registry per
/// client), how long the peer stays quiet before it speaks up with a keepalive
/// mid-stream (`touchKeepalive`). Once it has seen that often enough, an SSE
/// body that goes silent at the *transport* level for several of those
/// intervals is judged dead (`Stall.cause == .transport_dead`). An endpoint
/// that never pinged mid-stream keeps exactly the old behaviour.
pub const RequestAbortRegistry = struct {
    const ShutdownFn = *const fn (ctx: *anyopaque) void;

    /// What the response body is once the head has been accepted. Only an SSE
    /// stream can carry keepalive lines, so only it is judged by the
    /// transport-dead rule; a whole body keeps the progress limit alone.
    pub const BodyKind = enum { whole, sse };

    const Phase = enum { head, whole_body, sse_body };

    const WaitPhase = enum { connecting_head, backoff, body };

    const WaitWatch = struct {
        key: *anyopaque,
        owner_thread: std.Thread.Id,
        sink: WaitNoticeSink,
        phase: WaitPhase = .connecting_head,
        head_started_ms: u64,
        body_last_progress_ms: u64,
        body_wait_enabled: bool = true,
        head_timeout_attempt: u32 = 0,
        outage_kind: ?WaitNoticeKind = null,
        outage_reason: ?RetryReason = null,
        outage: OutageClock = .{},
        retry_started_ms: ?u64 = null,
        backoff_end_ms: u64 = 0,
        attempt: u32 = 1,
        max: u32 = 0,
        emitted_active: bool = false,
        last_emitted_kind: ?WaitNoticeKind = null,
        last_emitted_attempt: u32 = 0,
        last_emit_ms: u64 = 0,
    };

    const PendingDispatch = struct {
        sink: WaitNoticeSink,
        notice: WaitNotice,
    };

    const Slot = struct {
        /// Null = not cancellable through an AbortSignal (liveness-only slot).
        signal: ?*const AbortSignal,
        ctx: ?*anyopaque,
        shutdown_fn: ?ShutdownFn,
        wait_key: ?usize = null,
        phase: Phase = .head,
        /// 0 = no liveness monitoring for this request.
        idle_limit_ms: u64 = 0,
        /// Last *progress*: bytes that carry model output (any SSE line that is
        /// not a keepalive, or any byte of a non-stream body). This is the clock
        /// the idle limit is judged against.
        last_activity_ms: u64 = 0,
        /// Last byte of any kind, keepalives included. Never judged, only
        /// reported: it tells a stall apart from a dead connection (2026-09-23:
        /// a gateway pinged every 15 s for 55 minutes while its upstream produced
        /// nothing; counting those pings as activity made the stall invisible).
        last_transport_ms: u64 = 0,
        /// The silence the most recent transport read ended (time since the
        /// byte before it). A keepalive line parsed out of that read inherits it
        /// as the interval the peer let pass before speaking up.
        last_transport_gap_ms: u64 = 0,
        /// A transport read has arrived that no keepalive sample has used yet;
        /// one read carrying "event: ping" + "data: {ping}" is one sample.
        unsampled_read: bool = false,
        /// This stream has produced progress in its body: keepalives sent before
        /// the first model line (proxies' "processing" comments) say nothing
        /// about how the endpoint behaves mid-stream.
        progress_seen: bool = false,
        /// Set once the monitor shut the request down for inactivity: how long
        /// it had been silent. Read by the transport to name the failure.
        stalled_after_ms: ?u64 = null,
        /// Transport idle at the moment of the stall verdict (see `Stall`).
        stalled_transport_idle_ms: u64 = 0,
        /// Which rule fired and the limit it judged against (see `Stall`).
        stalled_cause: Stall.Cause = .no_progress,
        stalled_limit_ms: u64 = 0,
        stalled_keepalive_gap_ms: u64 = 0,
        abort_shut_down: bool = false,

        fn shutDownIfAborted(active: *Slot) bool {
            if (active.abort_shut_down) return false;
            const signal = active.signal orelse return false;
            if (!signal.isAborted()) return false;
            active.abort_shut_down = true;
            if (active.shutdown_fn) |shutdown| {
                if (active.ctx) |ctx| shutdown(ctx);
            }
            return true;
        }
    };

    /// Monitor wake-up interval; also bounds how late a stall is detected.
    pub const MONITOR_TICK_MS: u64 = 250;

    /// What the monitor recorded when it shut a silent request down: how long
    /// the request had been silent and which limit was in force at the time
    /// (head- or body-phase). The transport names the failure with both.
    pub const Stall = struct {
        pub const Cause = enum {
            /// No model output for `limit_ms` (the head- or body-phase limit).
            no_progress,
            /// No byte at all, keepalives included, for `limit_ms` on an
            /// endpoint that has been seen to send a keepalive at least every
            /// `keepalive_gap_ms` mid-stream: the connection is dead.
            transport_dead,
        };
        /// Silence in *progress* terms (no model-output bytes for this long).
        idle_ms: u64,
        /// The limit of the rule that fired.
        limit_ms: u64,
        /// Silence in transport terms (no bytes at all, keepalives included).
        /// Much smaller than `idle_ms` means the gateway kept the connection
        /// alive while producing nothing; equal means the connection was dead.
        transport_idle_ms: u64,
        cause: Cause = .no_progress,
        /// For `.transport_dead`: the longest mid-stream keepalive interval
        /// the endpoint had shown. 0 otherwise.
        keepalive_gap_ms: u64 = 0,
    };

    /// How the keepalive evidence turns into a transport limit. Fields are
    /// public so tests can shrink the time scale; production uses the defaults.
    pub const KeepaliveTuning = struct {
        /// A keepalive that ends a shorter silence says nothing about the
        /// endpoint's cadence (Anthropic-style APIs send one ping right after
        /// message_start); only longer ones count as samples.
        min_gap_ms: u64 = 2_000,
        /// Samples needed before the transport rule arms.
        min_samples: u32 = 3,
        /// Silence of this many learned intervals = dead.
        multiplier: u64 = 4,
        /// Never judge a connection dead sooner than this.
        floor_ms: u64 = 120_000,
    };

    /// What this endpoint has shown about its mid-stream keepalives. Guarded by
    /// `mutex`. Reset when the transport rule fires, so an endpoint that stops
    /// pinging (a gateway redeploy) is re-learned instead of killed again.
    pub const KeepaliveEvidence = struct {
        samples: u32 = 0,
        /// Longest silence a mid-stream keepalive ended.
        max_gap_ms: u64 = 0,

        /// Transport limit for a body judged by `progress_limit_ms`; 0 = the
        /// rule is not armed (too little evidence, or monitoring is off). Never
        /// at or above the progress limit, which fires first in that case.
        pub fn deadLimitMs(self: KeepaliveEvidence, tuning: KeepaliveTuning, progress_limit_ms: u64) u64 {
            if (progress_limit_ms == 0 or self.samples < tuning.min_samples) return 0;
            const limit = @max(self.max_gap_ms *| tuning.multiplier, tuning.floor_ms);
            return if (limit < progress_limit_ms) limit else 0;
        }
    };

    const MAX_PENDING_RECOVERIES: usize = 128;

    mutex: sync.Mutex = .{},
    slots: std.ArrayList(Slot) = .empty,
    wait_watches: std.ArrayList(WaitWatch) = .empty,
    wait_tuning: WaitTuning = .{},
    awake_clock_ms: ?*const fn () u64 = null,
    wait_seq: u64 = 0,
    wait_allocator: ?std.mem.Allocator = null,
    dispatch_thread: ?std.Thread = null,
    dispatch_thread_id: ?std.Thread.Id = null,
    dispatch_stop: bool = false,
    dispatch_cond: sync.Condition = .{},
    dispatch_idle_cond: sync.Condition = .{},
    dispatch_in_flight_ctx: ?*anyopaque = null,
    pending_normals: std.ArrayList(PendingDispatch) = .empty,
    pending_recoveries: std.ArrayList(PendingDispatch) = .empty,
    pending_recovery_head: usize = 0,
    monitor: ?std.Thread = null,
    monitor_stop: bool = false,
    /// Set by the monitor, under `mutex`, as it returns because no slot was
    /// left to watch (#503): an idle Session keeps no monitor thread and takes
    /// no wake-ups. The next monitored registration joins it and spawns anew.
    monitor_exited: bool = false,
    monitor_cond: sync.Condition = .{},
    keepalive: KeepaliveEvidence = .{},
    keepalive_tuning: KeepaliveTuning = .{},

    fn nowAwakeMs(self: *const RequestAbortRegistry) u64 {
        return if (self.awake_clock_ms) |clock| clock() else awakeMs();
    }

    pub fn currentAwakeMs(self: *const RequestAbortRegistry) u64 {
        return self.nowAwakeMs();
    }

    fn ensureDispatchLocked(self: *RequestAbortRegistry) void {
        if (self.dispatch_thread != null or self.dispatch_stop) return;
        self.dispatch_thread = platform_thread.spawn(.waiter, dispatchMain, .{self}) catch |err| blk: {
            log.warn("client", "wait notice dispatcher unavailable ({s})", .{@errorName(err)});
            break :blk null;
        };
    }

    fn enqueueWaitNoticeLocked(self: *RequestAbortRegistry, sink: WaitNoticeSink, raw_notice: WaitNotice, sticky_recovery: bool) void {
        self.wait_seq += 1;
        var notice = raw_notice;
        notice.seq = self.wait_seq;
        const item = PendingDispatch{ .sink = sink, .notice = notice };
        if (sticky_recovery) {
            const queued = self.pending_recoveries.items.len - self.pending_recovery_head;
            if (queued >= MAX_PENDING_RECOVERIES) {
                self.pending_recovery_head += 1;
            }
            if (self.pending_recovery_head > 0 and
                (self.pending_recovery_head * 2 >= self.pending_recoveries.items.len or
                    self.pending_recoveries.items.len >= MAX_PENDING_RECOVERIES))
            {
                const remaining = self.pending_recoveries.items.len - self.pending_recovery_head;
                std.mem.copyForwards(
                    PendingDispatch,
                    self.pending_recoveries.items[0..remaining],
                    self.pending_recoveries.items[self.pending_recovery_head..],
                );
                self.pending_recoveries.items.len = remaining;
                self.pending_recovery_head = 0;
            }
            if (self.wait_allocator) |alloc| {
                self.pending_recoveries.append(alloc, item) catch {
                    if (self.pending_recoveries.items.len > self.pending_recovery_head) {
                        self.pending_recoveries.items[self.pending_recoveries.items.len - 1] = item;
                    }
                };
            }
        } else {
            var replaced = false;
            for (self.pending_normals.items) |*existing| {
                if (existing.sink.ctx == sink.ctx) {
                    existing.* = item;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                if (self.wait_allocator) |alloc| {
                    self.pending_normals.append(alloc, item) catch {};
                }
            }
        }
        self.ensureDispatchLocked();
        self.dispatch_cond.signal();
    }

    fn popNextPendingLocked(self: *RequestAbortRegistry) ?PendingDispatch {
        var best_normal_idx: ?usize = null;
        var best_normal_seq: u64 = std.math.maxInt(u64);
        for (self.pending_normals.items, 0..) |item, idx| {
            if (item.notice.seq < best_normal_seq) {
                best_normal_seq = item.notice.seq;
                best_normal_idx = idx;
            }
        }
        const recovery_head: ?PendingDispatch = if (self.pending_recovery_head < self.pending_recoveries.items.len)
            self.pending_recoveries.items[self.pending_recovery_head]
        else
            null;
        if (recovery_head) |rec| {
            if (best_normal_idx) |norm_idx| {
                if (best_normal_seq < rec.notice.seq) {
                    return self.pending_normals.swapRemove(norm_idx);
                }
            }
            self.pending_recovery_head += 1;
            if (self.pending_recovery_head == self.pending_recoveries.items.len) {
                self.pending_recoveries.clearRetainingCapacity();
                self.pending_recovery_head = 0;
            }
            return rec;
        }
        if (best_normal_idx) |norm_idx| {
            return self.pending_normals.swapRemove(norm_idx);
        }
        return null;
    }

    fn hasPendingForSinkLocked(self: *const RequestAbortRegistry, target: *anyopaque) bool {
        for (self.pending_normals.items) |item| {
            if (item.sink.ctx == target) return true;
        }
        for (self.pending_recoveries.items[self.pending_recovery_head..]) |item| {
            if (item.sink.ctx == target) return true;
        }
        return false;
    }

    fn hasAnyPendingLocked(self: *const RequestAbortRegistry) bool {
        return self.pending_normals.items.len > 0 or
            self.pending_recovery_head < self.pending_recoveries.items.len;
    }

    fn dropPendingForSinkLocked(self: *RequestAbortRegistry, target: *anyopaque) void {
        var idx: usize = 0;
        while (idx < self.pending_normals.items.len) {
            if (self.pending_normals.items[idx].sink.ctx == target) {
                _ = self.pending_normals.swapRemove(idx);
            } else {
                idx += 1;
            }
        }
        var write_idx: usize = self.pending_recovery_head;
        var read_idx: usize = self.pending_recovery_head;
        while (read_idx < self.pending_recoveries.items.len) : (read_idx += 1) {
            const item = self.pending_recoveries.items[read_idx];
            if (item.sink.ctx != target) {
                self.pending_recoveries.items[write_idx] = item;
                write_idx += 1;
            }
        }
        self.pending_recoveries.items.len = write_idx;
        if (self.pending_recovery_head == self.pending_recoveries.items.len) {
            self.pending_recoveries.clearRetainingCapacity();
            self.pending_recovery_head = 0;
        }
    }

    fn currentThreadWaitKeyLocked(self: *const RequestAbortRegistry) ?usize {
        const tid = std.Thread.getCurrentId();
        var idx = self.wait_watches.items.len;
        while (idx > 0) {
            idx -= 1;
            const w = self.wait_watches.items[idx];
            if (w.owner_thread == tid) return @intFromPtr(w.key);
        }
        return null;
    }

    fn dispatchMain(self: *RequestAbortRegistry) void {
        self.mutex.lock();
        self.dispatch_thread_id = std.Thread.getCurrentId();
        while (true) {
            if (self.popNextPendingLocked()) |item| {
                self.dispatch_in_flight_ctx = item.sink.ctx;
                self.mutex.unlock();
                item.sink.emit_fn(item.sink.ctx, item.notice);
                self.mutex.lock();
                self.dispatch_in_flight_ctx = null;
                self.dispatch_idle_cond.broadcast();
                continue;
            }
            if (self.dispatch_stop) break;
            self.dispatch_cond.wait(&self.mutex);
        }
        self.dispatch_thread_id = null;
        self.dispatch_idle_cond.broadcast();
        self.mutex.unlock();
    }

    pub fn beginWaitWatch(
        self: *RequestAbortRegistry,
        allocator: std.mem.Allocator,
        key: *anyopaque,
        sink: WaitNoticeSink,
        body_wait_enabled: bool,
    ) error{OutOfMemory}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const alloc = self.wait_allocator orelse blk: {
            self.wait_allocator = allocator;
            break :blk allocator;
        };
        const now = self.nowAwakeMs();
        const tid = std.Thread.getCurrentId();
        try self.pending_normals.ensureUnusedCapacity(alloc, 1);
        for (self.wait_watches.items) |*w| {
            if (w.key != key) continue;
            if (w.emitted_active) {
                const prev_kind = w.last_emitted_kind orelse w.outage_kind orelse .waiting_head;
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = false,
                    .kind = prev_kind,
                }, false);
            }
            w.* = .{
                .key = key,
                .owner_thread = tid,
                .sink = sink,
                .phase = .connecting_head,
                .head_started_ms = now,
                .body_last_progress_ms = now,
                .body_wait_enabled = body_wait_enabled,
                .outage = .{ .attempt_connect_started_ms = now },
            };
            self.ensureMonitorLocked();
            return;
        }
        try self.wait_watches.append(alloc, .{
            .key = key,
            .owner_thread = tid,
            .sink = sink,
            .phase = .connecting_head,
            .head_started_ms = now,
            .body_last_progress_ms = now,
            .body_wait_enabled = body_wait_enabled,
            .outage = .{ .attempt_connect_started_ms = now },
        });
        self.ensureMonitorLocked();
    }

    pub fn noteWaitRetryScheduled(
        self: *RequestAbortRegistry,
        key: *anyopaque,
        reason: RetryReason,
        next_attempt: u32,
        max: u32,
        delay_ms: u64,
        pre_send_connect: bool,
    ) void {
        _ = self.recordWaitRetryScheduled(key, reason, next_attempt, max, delay_ms, pre_send_connect);
    }

    pub fn recordWaitRetryScheduled(
        self: *RequestAbortRegistry,
        key: *anyopaque,
        reason: RetryReason,
        next_attempt: u32,
        max: u32,
        delay_ms: u64,
        pre_send_connect: bool,
    ) ?u64 {
        _ = pre_send_connect;
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = self.nowAwakeMs();
        for (self.wait_watches.items) |*w| {
            if (w.key != key) continue;
            if (reason == .head_timeout or w.head_timeout_attempt > 0) {
                w.outage.clear();
                w.outage_kind = null;
                w.outage_reason = null;
                w.head_timeout_attempt = next_attempt;
                w.phase = .backoff;
                w.backoff_end_ms = now +| delay_ms;
                w.attempt = next_attempt;
                w.max = max;
                const elapsed = now -| w.head_started_ms;
                w.emitted_active = true;
                w.last_emitted_kind = .retrying_head_timeout;
                w.last_emitted_attempt = next_attempt;
                w.last_emit_ms = now;
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = true,
                    .kind = .retrying_head_timeout,
                    .elapsed_ms = elapsed,
                    .remaining_delay_ms = delay_ms,
                    .attempt = next_attempt,
                    .max = max,
                    .reason = .head_timeout,
                }, false);
                return 0;
            }
            const policy = OutageClock.policyForReason(reason);
            const kind: WaitNoticeKind = switch (policy) {
                .from_connect_start => .@"unreachable",
                .from_failure_detected => .connection_dropped,
                .none => .service_busy,
            };
            const is_network_outage = policy != .none;
            const outage_ms = w.outage.noteRetryScheduled(reason, now);
            if (w.retry_started_ms == null) {
                w.retry_started_ms = if (policy == .from_connect_start)
                    (w.outage.attempt_connect_started_ms orelse now)
                else
                    now;
            }
            w.outage_kind = kind;
            w.outage_reason = reason;
            w.phase = .backoff;
            w.backoff_end_ms = now +| delay_ms;
            w.attempt = next_attempt;
            w.max = max;
            const kind_elapsed_ms: u64 = if (is_network_outage) outage_ms else now -| (w.retry_started_ms orelse now);
            if (kind_elapsed_ms >= self.wait_tuning.outage_debounce_ms) {
                w.emitted_active = true;
                w.last_emitted_kind = kind;
                w.last_emitted_attempt = next_attempt;
                w.last_emit_ms = now;
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = true,
                    .kind = kind,
                    .elapsed_ms = kind_elapsed_ms,
                    .remaining_delay_ms = delay_ms,
                    .attempt = next_attempt,
                    .max = max,
                    .reason = reason,
                    .outage_elapsed_ms = outage_ms,
                }, false);
            } else if (w.emitted_active) {
                const prev_kind = w.last_emitted_kind orelse kind;
                w.emitted_active = false;
                w.last_emitted_kind = null;
                w.last_emitted_attempt = 0;
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = false,
                    .kind = prev_kind,
                }, false);
            }
            return outage_ms;
        }
        return null;
    }

    pub fn noteWaitRetryAttemptStart(
        self: *RequestAbortRegistry,
        key: *anyopaque,
        attempt: u32,
        max: u32,
    ) void {
        _ = self.recordWaitRetryAttemptStart(key, attempt, max);
    }

    pub fn recordWaitRetryAttemptStart(
        self: *RequestAbortRegistry,
        key: *anyopaque,
        attempt: u32,
        max: u32,
    ) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = self.nowAwakeMs();
        for (self.wait_watches.items) |*w| {
            if (w.key != key) continue;
            w.phase = .connecting_head;
            w.backoff_end_ms = 0;
            w.attempt = attempt;
            w.max = max;
            w.outage.noteConnectStart(now);
            if (w.head_timeout_attempt > 0) {
                w.head_timeout_attempt = attempt;
                const elapsed = now -| w.head_started_ms;
                w.emitted_active = true;
                w.last_emitted_kind = .retrying_head_timeout;
                w.last_emitted_attempt = attempt;
                w.last_emit_ms = now;
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = true,
                    .kind = .retrying_head_timeout,
                    .elapsed_ms = elapsed,
                    .remaining_delay_ms = 0,
                    .attempt = attempt,
                    .max = max,
                    .reason = .head_timeout,
                }, false);
                return 0;
            }
            const outage_ms = w.outage.elapsedMs(now);
            if (w.outage_kind) |kind| {
                const is_network_outage = w.outage.isActive();
                const kind_elapsed_ms: u64 = if (is_network_outage) outage_ms else now -| (w.retry_started_ms orelse now);
                if (w.emitted_active or kind_elapsed_ms >= self.wait_tuning.outage_debounce_ms) {
                    w.emitted_active = true;
                    w.last_emitted_kind = kind;
                    w.last_emitted_attempt = attempt;
                    w.last_emit_ms = now;
                    self.enqueueWaitNoticeLocked(w.sink, .{
                        .active = true,
                        .kind = kind,
                        .elapsed_ms = kind_elapsed_ms,
                        .remaining_delay_ms = 0,
                        .attempt = attempt,
                        .max = max,
                        .reason = w.outage_reason,
                        .outage_elapsed_ms = outage_ms,
                    }, false);
                }
            }
            return outage_ms;
        }
        return null;
    }

    pub fn noteWaitHeadAccepted(self: *RequestAbortRegistry, key: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = self.nowAwakeMs();
        for (self.wait_watches.items) |*w| {
            if (w.key != key) continue;
            const had_network_outage = (w.outage_kind == .@"unreachable" or w.outage_kind == .connection_dropped) and w.outage.isActive();
            const outage_ms: u64 = if (had_network_outage) w.outage.elapsedMs(now) else 0;
            const leave_note = had_network_outage and outage_ms >= self.wait_tuning.recovery_note_ms;
            const preserve_body_notice = w.phase == .body and w.emitted_active and w.last_emitted_kind == .waiting_body;
            if ((!preserve_body_notice and w.emitted_active) or leave_note) {
                const kind = if (!preserve_body_notice)
                    (w.last_emitted_kind orelse w.outage_kind orelse .waiting_head)
                else
                    (w.outage_kind orelse .waiting_head);
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = false,
                    .kind = kind,
                    .leave_recovery_note = leave_note,
                    .outage_elapsed_ms = if (had_network_outage) outage_ms else 0,
                }, leave_note);
            }
            w.head_timeout_attempt = 0;
            w.outage_kind = null;
            w.outage_reason = null;
            w.outage.clear();
            w.retry_started_ms = null;
            w.backoff_end_ms = 0;
            if (!preserve_body_notice) {
                w.emitted_active = false;
                w.last_emitted_kind = null;
                w.last_emitted_attempt = 0;
                w.last_emit_ms = 0;
            }
            if (w.phase != .body) {
                w.phase = .body;
                w.body_last_progress_ms = now;
            }
            return;
        }
    }

    pub fn noteWaitBodyProgress(self: *RequestAbortRegistry, key: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = self.nowAwakeMs();
        for (self.wait_watches.items) |*w| {
            if (w.key != key) continue;
            w.body_last_progress_ms = now;
            if (w.emitted_active and w.last_emitted_kind == .waiting_body) {
                w.emitted_active = false;
                w.last_emitted_kind = null;
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = false,
                    .kind = .waiting_body,
                }, false);
            }
            return;
        }
    }

    pub fn endWaitWatch(self: *RequestAbortRegistry, key: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const key_addr = @intFromPtr(key);
        for (self.slots.items) |*active| {
            if (active.wait_key == key_addr) active.wait_key = null;
        }
        const on_dispatch_thread = if (self.dispatch_thread_id) |tid|
            tid == std.Thread.getCurrentId()
        else
            false;
        var sink_ctx: ?*anyopaque = null;
        for (self.wait_watches.items, 0..) |w, idx| {
            if (w.key != key) continue;
            sink_ctx = w.sink.ctx;
            if (!on_dispatch_thread and w.emitted_active) {
                const kind = w.last_emitted_kind orelse w.outage_kind orelse .waiting_head;
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = false,
                    .kind = kind,
                }, false);
            }
            _ = self.wait_watches.swapRemove(idx);
            break;
        }
        const target = sink_ctx orelse return;
        if (on_dispatch_thread) {
            self.dropPendingForSinkLocked(target);
            return;
        }
        while (true) {
            const has_pending = self.hasPendingForSinkLocked(target);
            const in_flight = self.dispatch_in_flight_ctx == target;
            if (!has_pending and !in_flight) break;
            if (self.dispatch_thread == null) {
                self.dropPendingForSinkLocked(target);
                break;
            }
            self.dispatch_idle_cond.wait(&self.mutex);
        }
    }

    fn tickWaitWatchesLocked(self: *RequestAbortRegistry, now: u64) void {
        for (self.wait_watches.items) |*w| {
            if (w.phase != .body and w.head_timeout_attempt > 0) {
                const elapsed = now -| w.head_started_ms;
                const rem = if (w.phase == .backoff) w.backoff_end_ms -| now else 0;
                const due = !w.emitted_active or
                    w.last_emitted_kind != .retrying_head_timeout or
                    w.last_emitted_attempt != w.head_timeout_attempt or
                    (now -| w.last_emit_ms) >= self.wait_tuning.repeat_interval_ms;
                if (due) {
                    w.emitted_active = true;
                    w.last_emitted_kind = .retrying_head_timeout;
                    w.last_emitted_attempt = w.head_timeout_attempt;
                    w.last_emit_ms = now;
                    self.enqueueWaitNoticeLocked(w.sink, .{
                        .active = true,
                        .kind = .retrying_head_timeout,
                        .elapsed_ms = elapsed,
                        .remaining_delay_ms = rem,
                        .attempt = w.head_timeout_attempt,
                        .max = w.max,
                        .reason = .head_timeout,
                    }, false);
                }
                continue;
            }
            if (w.phase != .body) if (w.outage_kind) |kind| {
                const is_network_outage = w.outage.isActive();
                const outage_ms: u64 = if (is_network_outage) w.outage.elapsedMs(now) else 0;
                const kind_elapsed_ms: u64 = if (is_network_outage) outage_ms else now -| (w.retry_started_ms orelse now);
                if (kind_elapsed_ms < self.wait_tuning.outage_debounce_ms) continue;
                const rem = if (w.phase == .backoff) w.backoff_end_ms -| now else 0;
                const due = !w.emitted_active or
                    w.last_emitted_kind != kind or
                    w.last_emitted_attempt != w.attempt or
                    (now -| w.last_emit_ms) >= self.wait_tuning.repeat_interval_ms;
                if (due) {
                    w.emitted_active = true;
                    w.last_emitted_kind = kind;
                    w.last_emitted_attempt = w.attempt;
                    w.last_emit_ms = now;
                    self.enqueueWaitNoticeLocked(w.sink, .{
                        .active = true,
                        .kind = kind,
                        .elapsed_ms = kind_elapsed_ms,
                        .remaining_delay_ms = rem,
                        .attempt = w.attempt,
                        .max = w.max,
                        .reason = w.outage_reason,
                        .outage_elapsed_ms = outage_ms,
                    }, false);
                }
                continue;
            };
            switch (w.phase) {
                .connecting_head => {
                    const elapsed = now -| w.head_started_ms;
                    if (elapsed < self.wait_tuning.head_notice_ms) continue;
                    const due = !w.emitted_active or
                        w.last_emitted_kind != .waiting_head or
                        (now -| w.last_emit_ms) >= self.wait_tuning.repeat_interval_ms;
                    if (due) {
                        w.emitted_active = true;
                        w.last_emitted_kind = .waiting_head;
                        w.last_emit_ms = now;
                        self.enqueueWaitNoticeLocked(w.sink, .{
                            .active = true,
                            .kind = .waiting_head,
                            .elapsed_ms = elapsed,
                        }, false);
                    }
                },
                .body => {
                    if (!w.body_wait_enabled) continue;
                    const idle = now -| w.body_last_progress_ms;
                    if (idle < self.wait_tuning.body_notice_ms) continue;
                    const due = !w.emitted_active or
                        w.last_emitted_kind != .waiting_body or
                        (now -| w.last_emit_ms) >= self.wait_tuning.repeat_interval_ms;
                    if (due) {
                        w.emitted_active = true;
                        w.last_emitted_kind = .waiting_body;
                        w.last_emit_ms = now;
                        self.enqueueWaitNoticeLocked(w.sink, .{
                            .active = true,
                            .kind = .waiting_body,
                            .elapsed_ms = idle,
                        }, false);
                    }
                },
                .backoff => {},
            }
        }
    }

    pub fn tickWaitWatchesForTest(self: *RequestAbortRegistry, now_ms: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.tickWaitWatchesLocked(now_ms);
    }

    pub fn flushWaitDispatchForTest(self: *RequestAbortRegistry) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.dispatch_thread_id) |tid| {
            if (tid == std.Thread.getCurrentId()) return;
        }
        while (self.dispatch_thread != null and
            (self.hasAnyPendingLocked() or self.dispatch_in_flight_ctx != null))
        {
            self.dispatch_idle_cond.wait(&self.mutex);
        }
    }

    pub fn register(
        self: *RequestAbortRegistry,
        allocator: std.mem.Allocator,
        signal: *const AbortSignal,
        ctx: *anyopaque,
        shutdown_fn: ShutdownFn,
    ) error{OutOfMemory}!void {
        return self.registerMonitored(allocator, signal, ctx, shutdown_fn, 0);
    }

    /// Register an in-flight request. `signal` null = no abort routing;
    /// `idle_limit_ms` > 0 = the monitor shuts the request down after that much
    /// silence (call `touch` whenever bytes arrive).
    pub fn registerMonitored(
        self: *RequestAbortRegistry,
        allocator: std.mem.Allocator,
        signal: ?*const AbortSignal,
        ctx: *anyopaque,
        shutdown_fn: ShutdownFn,
        idle_limit_ms: u64,
    ) error{OutOfMemory}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = monotonicMs();
        try self.slots.append(allocator, .{
            .signal = signal,
            .ctx = ctx,
            .shutdown_fn = shutdown_fn,
            .wait_key = self.currentThreadWaitKeyLocked(),
            .idle_limit_ms = idle_limit_ms,
            .last_activity_ms = now,
            .last_transport_ms = now,
        });
        // Close the race where abort was accepted just before the transport
        // published its request in this registry.
        _ = self.slots.items[self.slots.items.len - 1].shutDownIfAborted();
        self.ensureMonitorLocked();
    }

    pub fn bindMonitoredToWaitWatch(self: *RequestAbortRegistry, ctx: *anyopaque, wait_key: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const key_addr = @intFromPtr(wait_key);
        for (self.slots.items) |*active| {
            if (active.ctx != ctx) continue;
            active.wait_key = key_addr;
            return;
        }
    }

    /// Spawn the monitor thread when a slot needs watching and none is
    /// running. Caller holds the mutex.
    fn ensureMonitorLocked(self: *RequestAbortRegistry) void {
        if (!self.watchingLocked()) return;
        if (self.monitor) |thread| {
            if (!self.monitor_exited) return;
            // The monitor set the flag under this mutex and does nothing after
            // releasing it but return, so this join is short.
            thread.join();
            self.monitor = null;
        }
        self.monitor_stop = false;
        self.monitor_exited = false;
        // Waits on a condition and runs `reapStalled`: a waiter's stack.
        self.monitor = platform_thread.spawn(.waiter, monitorMain, .{self}) catch |err| blk: {
            // No monitor = no liveness guarantee for this process; say so
            // once rather than pretending the limit is enforced.
            log.warn("client", "stream liveness monitor unavailable ({s}); idle limits and aborts of blocked reads will not be enforced", .{@errorName(err)});
            break :blk null;
        };
    }

    /// Phase switch: the response head has been accepted, so from now on the
    /// request is judged against `limit_ms` (0 = stop monitoring it). The
    /// clock restarts here as well — the head itself was activity. A slot
    /// the monitor has already shut down keeps its verdict. `body` says
    /// whether the transport-dead rule may apply (SSE only).
    pub fn setIdleLimit(self: *RequestAbortRegistry, ctx: *anyopaque, limit_ms: u64, body: BodyKind) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.slots.items) |*active| {
            if (active.ctx != ctx) continue;
            active.idle_limit_ms = limit_ms;
            active.phase = switch (body) {
                .whole => .whole_body,
                .sse => .sse_body,
            };
            const now = monotonicMs();
            active.last_activity_ms = now;
            active.last_transport_ms = now;
            active.unsampled_read = false;
            if (active.wait_key) |wait_key| {
                const now_awake = self.nowAwakeMs();
                for (self.wait_watches.items) |*w| {
                    if (@intFromPtr(w.key) != wait_key) continue;
                    if (w.phase != .body) {
                        w.phase = .body;
                        w.body_last_progress_ms = now_awake;
                        w.head_timeout_attempt = 0;
                        if (w.outage_kind == null and w.emitted_active) {
                            const kind = w.last_emitted_kind orelse .waiting_head;
                            w.emitted_active = false;
                            w.last_emitted_kind = null;
                            w.last_emitted_attempt = 0;
                            self.enqueueWaitNoticeLocked(w.sink, .{
                                .active = false,
                                .kind = kind,
                            }, false);
                        }
                    }
                    break;
                }
            }
            self.ensureMonitorLocked();
            return;
        }
    }

    pub fn unregister(self: *RequestAbortRegistry, ctx: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.slots.items, 0..) |active, index| {
            if (active.ctx == ctx) {
                _ = self.slots.swapRemove(index);
                return;
            }
        }
    }

    pub fn cancel(self: *RequestAbortRegistry, signal: *const AbortSignal) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.slots.items) |*active| {
            if (active.signal != signal) continue;
            active.abort_shut_down = true;
            if (active.shutdown_fn) |shutdown| {
                if (active.ctx) |ctx| shutdown(ctx);
            }
        }
    }

    fn reapAborted(self: *RequestAbortRegistry) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var reaped: usize = 0;
        for (self.slots.items) |*active| {
            if (active.shutDownIfAborted()) reaped += 1;
        }
        return reaped;
    }

    /// Progress arrived for `ctx` (model-output bytes: a non-keepalive SSE line,
    /// or any byte of a non-stream body): restart the idle clock. Cheap (one
    /// uncontended lock).
    pub fn touch(self: *RequestAbortRegistry, ctx: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var matched_wait_key: ?usize = null;
        var found = false;
        for (self.slots.items) |*active| {
            if (active.ctx == ctx) {
                const now = monotonicMs();
                active.last_activity_ms = now;
                active.last_transport_ms = now;
                active.progress_seen = true;
                // The read that carried this line ended its silence with
                // progress, not with a keepalive.
                active.unsampled_read = false;
                matched_wait_key = active.wait_key;
                found = true;
                break;
            }
        }
        if (!found) return;
        const wait_key = matched_wait_key orelse return;
        const now_awake = self.nowAwakeMs();
        for (self.wait_watches.items) |*w| {
            if (@intFromPtr(w.key) != wait_key) continue;
            if (w.phase != .body) return;
            w.body_last_progress_ms = now_awake;
            if (w.emitted_active and w.last_emitted_kind == .waiting_body) {
                w.emitted_active = false;
                w.last_emitted_kind = null;
                self.enqueueWaitNoticeLocked(w.sink, .{
                    .active = false,
                    .kind = .waiting_body,
                }, false);
            }
            return;
        }
    }

    /// Bytes of any kind arrived for `ctx` (called per transport read by
    /// `LivenessReader` in transport-only mode). Does **not** restart the idle
    /// clock: a keepalive proves the gateway is up, not that the model is
    /// producing. The stall report and the transport-dead rule read this stamp.
    pub fn touchTransport(self: *RequestAbortRegistry, ctx: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.slots.items) |*active| {
            if (active.ctx == ctx) {
                const now = monotonicMs();
                active.last_transport_gap_ms = now -| active.last_transport_ms;
                active.last_transport_ms = now;
                active.unsampled_read = true;
                return;
            }
        }
    }

    /// A keepalive line (ping or SSE comment, never a blank separator) was
    /// parsed for `ctx`. Restarts no clock; it is evidence about the endpoint:
    /// when it arrives mid-stream in an SSE body after a real silence, the
    /// silence it ended is one sample of how long this endpoint stays quiet
    /// before it speaks up.
    pub fn touchKeepalive(self: *RequestAbortRegistry, ctx: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.slots.items) |*active| {
            if (active.ctx != ctx) continue;
            if (active.phase != .sse_body or !active.progress_seen or !active.unsampled_read) return;
            active.unsampled_read = false;
            if (active.last_transport_gap_ms < self.keepalive_tuning.min_gap_ms) return;
            self.keepalive.samples +|= 1;
            self.keepalive.max_gap_ms = @max(self.keepalive.max_gap_ms, active.last_transport_gap_ms);
            return;
        }
    }

    /// Shut down every monitored request that has been silent past its limit.
    /// Returns how many were shut down this pass. Idempotent per request: a
    /// stalled slot is never shut down twice.
    pub fn reapStalled(self: *RequestAbortRegistry, now_ms: u64) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var reaped: usize = 0;
        for (self.slots.items) |*active| {
            if (active.idle_limit_ms == 0 or active.stalled_after_ms != null or active.abort_shut_down) continue;
            const idle = now_ms -| active.last_activity_ms;
            const transport_idle = now_ms -| active.last_transport_ms;
            const dead_limit: u64 = if (active.phase == .sse_body)
                self.keepalive.deadLimitMs(self.keepalive_tuning, active.idle_limit_ms)
            else
                0;
            if (idle >= active.idle_limit_ms) {
                active.stalled_cause = .no_progress;
                active.stalled_limit_ms = active.idle_limit_ms;
                active.stalled_keepalive_gap_ms = 0;
            } else if (dead_limit > 0 and transport_idle >= dead_limit) {
                active.stalled_cause = .transport_dead;
                active.stalled_limit_ms = dead_limit;
                active.stalled_keepalive_gap_ms = self.keepalive.max_gap_ms;
                // The verdict spends the evidence: the retry starts unarmed, so
                // an endpoint that has stopped pinging is judged by the progress
                // limit until it shows keepalives again.
                self.keepalive = .{};
            } else continue;
            active.stalled_after_ms = idle;
            active.stalled_transport_idle_ms = transport_idle;
            log.warn("client", "stream {s} for {d}ms (limit {d}ms, last transport byte {d}ms ago): shutting down the connection so the blocked read returns", .{
                if (active.stalled_cause == .transport_dead) "dead (no byte, keepalives included)" else "idle",
                idle,
                active.stalled_limit_ms,
                transport_idle,
            });
            if (active.shutdown_fn) |shutdown| {
                if (active.ctx) |ctx| shutdown(ctx);
            }
            reaped += 1;
        }
        return reaped;
    }

    /// How long `ctx` had been silent when the monitor shut it down; null =
    /// not stalled (any read error then has another cause).
    pub fn stalledIdleMs(self: *RequestAbortRegistry, ctx: *anyopaque) ?u64 {
        return (self.stalled(ctx) orelse return null).idle_ms;
    }

    /// The monitor's verdict for `ctx` with the limit that was in force; null =
    /// not stalled (any read error then has another cause).
    pub fn stalled(self: *RequestAbortRegistry, ctx: *anyopaque) ?Stall {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.slots.items) |active| {
            if (active.ctx != ctx) continue;
            const idle = active.stalled_after_ms orelse return null;
            return .{
                .idle_ms = idle,
                .limit_ms = active.stalled_limit_ms,
                .transport_idle_ms = active.stalled_transport_idle_ms,
                .cause = active.stalled_cause,
                .keepalive_gap_ms = active.stalled_keepalive_gap_ms,
            };
        }
        return null;
    }

    fn monitorMain(self: *RequestAbortRegistry) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.monitor_stop) {
            // timedWait releases the mutex while sleeping and re-acquires it;
            // deinit signals the condition so a stop never waits a full tick.
            _ = self.monitor_cond.timedWait(&self.mutex, MONITOR_TICK_MS * std.time.ns_per_ms);
            if (self.monitor_stop) break;
            self.tickWaitWatchesLocked(self.nowAwakeMs());
            self.mutex.unlock();
            _ = self.reapAborted();
            _ = self.reapStalled(monotonicMs());
            self.mutex.lock();
            if (!self.watchingLocked()) {
                self.monitor_exited = true;
                return;
            }
        }
    }

    /// Whether a slot can still stall or be aborted: not shut down yet, and
    /// monitored or cancellable through a signal.
    fn watchingLocked(self: *const RequestAbortRegistry) bool {
        if (self.wait_watches.items.len > 0) return true;
        for (self.slots.items) |active| {
            if (active.stalled_after_ms != null or active.abort_shut_down) continue;
            if (active.idle_limit_ms != 0 or active.signal != null) return true;
        }
        return false;
    }

    pub fn isOnDispatchThread(self: *RequestAbortRegistry) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return if (self.dispatch_thread_id) |tid|
            tid == std.Thread.getCurrentId()
        else
            false;
    }

    pub fn deinit(
        self: *RequestAbortRegistry,
        allocator: std.mem.Allocator,
    ) void {
        self.mutex.lock();
        const on_dispatch_thread = if (self.dispatch_thread_id) |tid|
            tid == std.Thread.getCurrentId()
        else
            false;
        if (on_dispatch_thread) {
            self.mutex.unlock();
            @panic("RequestAbortRegistry.deinit cannot be called from wait_notice callback");
        }
        self.monitor_stop = true;
        self.monitor_cond.broadcast();
        self.dispatch_stop = true;
        self.dispatch_cond.broadcast();
        const monitor = self.monitor;
        self.monitor = null;
        const dispatch = self.dispatch_thread;
        self.dispatch_thread = null;
        self.mutex.unlock();
        if (monitor) |thread| thread.join();
        if (dispatch) |thread| thread.join();
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(self.slots.items.len == 0);
        const wait_alloc = self.wait_allocator orelse allocator;
        self.slots.deinit(allocator);
        self.wait_watches.deinit(wait_alloc);
        self.pending_normals.deinit(wait_alloc);
        self.pending_recoveries.deinit(wait_alloc);
    }
};

fn monotonicMs() u64 {
    return @intCast(@max(@import("metacodes-base").util.time.nowMs(), 0));
}

fn awakeMs() u64 {
    return @intCast(@max(@import("metacodes-base").util.time.awakeNowMs(), 0));
}

/// provider+model 的能力查询(P2 落 capability 表;P0 先留枚举 + 占位)。
/// Interrupt a std.http request without taking ownership of its connection.
/// Windows needs an abortive AFD disconnect: ordinary `Stream.shutdown` does
/// not wake an already-pending asynchronous receive. POSIX shutdown does.
/// Request.deinit remains the sole close/destroy owner.
pub fn abortHttpRequest(request: *std.http.Client.Request) void {
    const connection = request.connection orelse return;
    connection.closing = true;
    if (@import("builtin").os.tag == .windows) {
        const win = std.os.windows;
        var iosb: win.IO_STATUS_BLOCK = undefined;
        var disconnect = win.AFD.PARTIAL_DISCONNECT_INFO{
            .DisconnectMode = .{
                .SEND = true,
                .RECEIVE = true,
                .ABORTIVE = true,
            },
            .Timeout = -1,
        };
        _ = win.ntdll.NtDeviceIoControlFile(
            connection.stream_reader.stream.socket.handle,
            null,
            null,
            null,
            &iosb,
            win.IOCTL.AFD.PARTIAL_DISCONNECT,
            &disconnect,
            @sizeOf(@TypeOf(disconnect)),
            null,
            0,
        );
        return;
    }
    connection.stream_reader.stream.shutdown(request.client.io, .both) catch {};
}

pub const Capability = enum {
    web_search,
    extended_thinking,
    prompt_cache,
    structured_output,
    server_tool,
    /// 返回 reasoning_content 平级字段(DeepSeek/Kimi/Qwen/GLM-5;Claude 用 thinking block,OpenAI 不暴露)。
    /// 用于 UI 决定是否折叠显示思考过程 + preserved thinking 回传策略。
    reasoning_content,
    /// 原生图像输入(vision)。宿主入口预检用;序列化层守门以
    /// ModelProfile.supports_image_input 为单一真相(capability.zig 转发查表)。
    image_input,
};

/// LLM 后端接口。ctx 是后端实例(Client / 未来 OpenAIClient)的 type-erased 指针。
/// 方法签名镜像现 Client 的公开面——这是各 provider 必须覆盖的方法集。**全中立类型,非 generic。**
///
/// **借用契约**:Provider 值借用底层 ctx(如 *Client);底层必须比 Provider 值活得久。
/// 勿把 Provider 值存进比 ctx 长寿的容器(否则 UAF)。Provider 是廉价值(fn-ptr+指针),按值传。
pub const Provider = struct {
    ctx: *anyopaque,
    host_capabilities: ?*const image_capability.Declarations = null,

    /// 当前 model 名(显示 / model_override 解析 / 日志)。借用,provider 生命周期有效。
    modelFn: *const fn (ctx: *anyopaque) []const u8,

    /// 流式请求(主路径)。messages/system/tools 是中立 IR;返回中立 StreamHandle。
    /// model_override:subagent 用;tool_choice:web_search 强制工具用。abort 网络读阶段生效。
    /// user_query:**本轮用户原话**(中立——任何 provider 的 server-tool 进度行显示真实 query 用;
    /// 不支持 server tool 的 provider 忽略它即可,无害)。空="" = 无。
    sendStreamFn: *const fn (
        ctx: *anyopaque,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
        abort: ?*const AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?json_mod.ToolChoice,
        user_query: []const u8,
    ) anyerror!StreamHandle,

    /// 带建连重试的流式请求。
    sendStreamRetryFn: *const fn (
        ctx: *anyopaque,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
        abort: ?*const AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?json_mod.ToolChoice,
        max_retries: u32,
        retry_base_ms: u64,
        reporter: ?RetryReporter,
        user_query: []const u8,
    ) anyerror!StreamHandle,

    /// 非流式请求(compact summary 用)。
    sendFn: *const fn (
        ctx: *anyopaque,
        messages: []const types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const json_mod.ToolDefinition,
        model_override: ?[]const u8,
    ) anyerror!ApiResponse,

    /// Actively interrupt transport I/O registered against this exact signal.
    /// The default is a no-op for synthetic Providers that already observe the
    /// signal without a blocking transport.
    cancelFn: *const fn (ctx: *anyopaque, signal: *const AbortSignal) void = noopCancel,

    /// 模型规格:output 上限 / input context window(auto-compact 阈值用)。
    maxTokensFn: *const fn (ctx: *anyopaque) u32,
    maxInputTokensFn: *const fn (ctx: *anyopaque) u32,
    /// The same two numbers for a *specific* model, so a subagent whose
    /// `model_override` names something other than this provider's own model
    /// is budgeted against the window it will actually be sent to. Optional: a
    /// provider that cannot answer per model keeps returning its own numbers,
    /// which is what every caller got before these existed.
    maxTokensForFn: ?*const fn (ctx: *anyopaque, model: []const u8) u32 = null,
    maxInputTokensForFn: ?*const fn (ctx: *anyopaque, model: []const u8) u32 = null,
    outputReserveForFn: ?*const fn (ctx: *anyopaque, model: []const u8) u32 = null,
    reasoningEffortFn: *const fn (ctx: *anyopaque) ?types.ReasoningEffort,
    /// Scoped subagent/teammate effort override. Optional because some wire
    /// protocols do not expose an equivalent control. A missing setter must
    /// fail explicitly instead of silently accepting an AgentDef field that
    /// cannot affect the request.
    setReasoningEffortFn: ?*const fn (ctx: *anyopaque, effort: ?types.ReasoningEffort) void = null,

    /// 当前生效的方言字段覆盖(null 字段 = profile 默认,即 dialect 静态推断)。
    /// 默认实现返全 null(等价"无覆盖",保持现状)。TUI / Config / AgentDef 可经
    /// setRequestOverridesFn 覆盖。来源:计划 jolly-glacier(2026-08-11)。
    requestOverridesFn: *const fn (ctx: *anyopaque) request_overrides.RequestOverrides = defaultRequestOverrides,
    /// 可选 setter;不支持配置方言字段的 provider 可不实现(返 error.OverridesUnsupportedProvider)。
    setRequestOverridesFn: ?*const fn (ctx: *anyopaque, o: request_overrides.RequestOverrides) void = null,
    unsentOverridesFn: ?*const fn (ctx: *anyopaque, o: request_overrides.RequestOverrides) request_overrides.OverrideFields = null,

    /// 能力查询(P2 真接表;P0 实现可恒按 Anthropic 能力答)。
    supportsFn: *const fn (ctx: *anyopaque, cap: Capability) bool,
    /// 同一问题针对**某个具体模型**——subagent 的 `model_override` 指向的不是本
    /// provider 自己的模型时,它的能力(尤其 image_input)要按它真要发往的模型答,
    /// 不是按父模型答。可选:答不了的 provider 保持返回自己的答案,与 maxTokensForFn
    /// 同一约定。
    supportsForModelFn: ?*const fn (ctx: *anyopaque, cap: Capability, model: []const u8) bool = null,
    /// Image input for `model` together with who said so (issue #273): the
    /// Host, the provider catalog, the family table, or nobody. Optional; a
    /// provider without it answers through `supportsForModel` with the
    /// source `model_family` for yes and `unknown` for no - it never claims
    /// a model is known not to take images.
    imageInputFn: ?*const fn (ctx: *anyopaque, model: []const u8) image_capability.Resolution = null,
    /// 本路由目录里声明能收图的模型名(借用 provider 内存;调用方只释放外层 slice)。
    /// 可选:没有目录的 provider 不实现,调用方视为"不知道",不编造候选。
    visionModelsFn: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]const []const u8 = null,
    /// Last transport identifiers, available even when a request failed before
    /// a StreamHandle could be returned (used by the Metask ledger).
    requestIdTextFn: ?*const fn (ctx: *anyopaque) []const u8 = null,
    serverRequestIdFn: ?*const fn (ctx: *anyopaque) []const u8 = null,
    httpStatusFn: ?*const fn (ctx: *anyopaque) u16 = null,
    retryAttemptFn: ?*const fn (ctx: *anyopaque) u32 = null,
    /// Numbers from the last head-phase context-window-exceeded response body
    /// (best effort; empty when the provider or the message carries none).
    lastContextWindowNumbersFn: ?*const fn (ctx: *anyopaque) error_class.ContextWindowNumbers = null,
    /// Stable identity of the endpoint requests go to (base URL). Learned
    /// context caps are keyed by it together with the model: the same model
    /// behind two gateways is two different walls.
    endpointIdFn: ?*const fn (ctx: *anyopaque) []const u8 = null,
    /// The route to this provider's model (see `ProviderRoute`). Null for a
    /// provider that has no delegable route (synthetic, test, or sealed).
    routeFn: ?*const fn (ctx: *anyopaque) ?ProviderRoute = null,
    waitRegistryFn: ?*const fn (ctx: *anyopaque) ?*RequestAbortRegistry = null,
    bodyWaitEnabledFn: ?*const fn (ctx: *anyopaque) bool = null,

    // ── 便利转发 ──────────────────────────────────────────────────────────
    pub inline fn waitRegistry(self: Provider) ?*RequestAbortRegistry {
        const f = self.waitRegistryFn orelse return null;
        return f(self.ctx);
    }
    pub inline fn bodyWaitEnabled(self: Provider) bool {
        const f = self.bodyWaitEnabledFn orelse return true;
        return f(self.ctx);
    }
    pub inline fn route(self: Provider) ?ProviderRoute {
        const f = self.routeFn orelse return null;
        return f(self.ctx);
    }
    pub inline fn model(self: Provider) []const u8 {
        return self.modelFn(self.ctx);
    }
    pub inline fn sendStream(self: Provider, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, user_query: []const u8) anyerror!StreamHandle {
        return self.sendStreamFn(self.ctx, messages, system, tools, abort, model_override, tool_choice, user_query);
    }
    pub inline fn sendStreamRetry(self: Provider, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, max_retries: u32, retry_base_ms: u64, reporter: ?RetryReporter, user_query: []const u8) anyerror!StreamHandle {
        return self.sendStreamRetryFn(self.ctx, messages, system, tools, abort, model_override, tool_choice, max_retries, retry_base_ms, reporter, user_query);
    }
    pub inline fn send(self: Provider, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition) anyerror!ApiResponse {
        return self.sendWithModel(messages, system, tools, null);
    }
    pub inline fn sendWithModel(self: Provider, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, model_override: ?[]const u8) anyerror!ApiResponse {
        return self.sendFn(self.ctx, messages, system, tools, model_override);
    }
    pub inline fn cancel(self: Provider, signal: *const AbortSignal) void {
        self.cancelFn(self.ctx, signal);
    }
    pub inline fn maxTokens(self: Provider) u32 {
        return self.maxTokensFn(self.ctx);
    }
    pub inline fn maxInputTokens(self: Provider) u32 {
        return self.maxInputTokensFn(self.ctx);
    }

    /// Context window of the model a request will actually name. Every budget
    /// derived from the window - per-result bytes, the turn budget, the
    /// auto-compact thresholds - has to use this rather than
    /// `maxInputTokens()`, because a subagent shares its parent's Provider and
    /// differs from it only by `model_override`. Sizing a child's results
    /// against the parent's window is how a 200K parent hands a 32K child a
    /// history the child's endpoint rejects outright.
    pub inline fn maxInputTokensFor(self: Provider, model_override: ?[]const u8) u32 {
        const name = model_override orelse return self.maxInputTokens();
        const resolve = self.maxInputTokensForFn orelse return self.maxInputTokens();
        return resolve(self.ctx, name);
    }

    pub inline fn maxTokensFor(self: Provider, model_override: ?[]const u8) u32 {
        const name = model_override orelse return self.maxTokens();
        const resolve = self.maxTokensForFn orelse return self.maxTokens();
        return resolve(self.ctx, name);
    }

    pub inline fn outputReserveFor(self: Provider, model_override: ?[]const u8) u32 {
        const resolve = self.outputReserveForFn orelse return self.maxTokensFor(model_override);
        return resolve(self.ctx, model_override orelse self.model());
    }
    pub inline fn reasoningEffort(self: Provider) ?types.ReasoningEffort {
        return self.reasoningEffortFn(self.ctx);
    }
    pub inline fn setReasoningEffort(self: Provider, effort: ?types.ReasoningEffort) !void {
        const setter = self.setReasoningEffortFn orelse return error.AgentEffortUnsupportedProvider;
        setter(self.ctx, effort);
    }
    pub inline fn requestOverrides(self: Provider) request_overrides.RequestOverrides {
        return self.requestOverridesFn(self.ctx);
    }
    pub inline fn setRequestOverrides(self: Provider, o: request_overrides.RequestOverrides) !void {
        const setter = self.setRequestOverridesFn orelse return error.OverridesUnsupportedProvider;
        setter(self.ctx, o);
    }
    pub fn unsentOverrides(self: Provider, o: request_overrides.RequestOverrides) request_overrides.OverrideFields {
        if (self.unsentOverridesFn) |answer| return answer(self.ctx, o).intersect(o.requested());
        if (self.setRequestOverridesFn == null) return o.requested();
        return .{};
    }
    pub inline fn supports(self: Provider, cap: Capability) bool {
        return self.supportsFn(self.ctx, cap);
    }
    /// 能力查询,按请求真会命名的模型答:`model_override` 为 null 时等价 `supports`。
    /// 与 `maxInputTokensFor` 同一形状——每一处按 override 派生的判断都要问这个,
    /// 否则子 agent 的图片门控会拿父模型的能力当自己的。
    pub inline fn supportsForModel(self: Provider, cap: Capability, model_override: ?[]const u8) bool {
        const name = model_override orelse return self.supports(cap);
        const resolve = self.supportsForModelFn orelse return self.supports(cap);
        return resolve(self.ctx, cap, name);
    }
    /// Image input for the model a request will name, with its source. The
    /// AgentCore preflight uses this to tell "known not to take images" from
    /// "nothing says it does".
    pub fn imageInput(self: Provider, model_override: ?[]const u8) image_capability.Resolution {
        const name = model_override orelse self.model();
        if (self.imageInputFn) |resolve| return resolve(self.ctx, name);
        const supported = self.supportsForModel(.image_input, model_override);
        return .{ .supported = supported, .source = if (supported) .model_family else .unknown };
    }
    /// 目录声明能收图的模型名;provider 没有目录 → 空 slice(不是错误)。
    pub inline fn visionModels(self: Provider, allocator: std.mem.Allocator) anyerror![]const []const u8 {
        const f = self.visionModelsFn orelse return try allocator.alloc([]const u8, 0);
        return f(self.ctx, allocator);
    }
    pub inline fn requestIdText(self: Provider) []const u8 {
        const f = self.requestIdTextFn orelse return "";
        return f(self.ctx);
    }
    pub inline fn serverRequestId(self: Provider) []const u8 {
        const f = self.serverRequestIdFn orelse return "";
        return f(self.ctx);
    }
    pub inline fn lastContextWindowNumbers(self: Provider) error_class.ContextWindowNumbers {
        const f = self.lastContextWindowNumbersFn orelse return .{};
        return f(self.ctx);
    }
    pub inline fn endpointId(self: Provider) []const u8 {
        const f = self.endpointIdFn orelse return "";
        return f(self.ctx);
    }
    pub inline fn httpStatus(self: Provider) u16 {
        const f = self.httpStatusFn orelse return 0;
        return f(self.ctx);
    }
    pub inline fn retryAttempt(self: Provider) u32 {
        const f = self.retryAttemptFn orelse return 0;
        return f(self.ctx);
    }
};

fn noopCancel(_: *anyopaque, _: *const AbortSignal) void {}

/// 默认 requestOverrides 实现:返全 null(等价"无覆盖",走 profile 默认)。
/// 既有 provider 若不实现 requestOverridesFn,自动用此 default,行为不变。
fn defaultRequestOverrides(_: *anyopaque) request_overrides.RequestOverrides {
    return .{};
}

test "Capability enum + StreamHandle 可表达" {
    try std.testing.expect(Capability.web_search != Capability.prompt_cache);
    try std.testing.expect(@sizeOf(Provider) > 0);
}

const LivenessProbe = struct {
    shutdowns: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fn shutdown(ctx: *anyopaque) void {
        const self: *LivenessProbe = @ptrCast(@alignCast(ctx));
        _ = self.shutdowns.fetchAdd(1, .acq_rel);
    }
};

test "RequestAbortRegistry: reapStalled shuts a silent request down once, touch restarts the clock, limit 0 never stalls" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    var watched = LivenessProbe{};
    var unwatched = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&watched), LivenessProbe.shutdown, 1_000);
    try registry.registerMonitored(a, null, @ptrCast(&unwatched), LivenessProbe.shutdown, 0);
    defer registry.unregister(@ptrCast(&watched));
    defer registry.unregister(@ptrCast(&unwatched));
    // Measure from the slot's own clock: registering spawns the monitor thread,
    // which can take more than a millisecond, so "now" is not the registration time.
    const registered_at = registry.slots.items[0].last_activity_ms;
    // Below the limit: nothing happens.
    try std.testing.expectEqual(@as(usize, 0), registry.reapStalled(registered_at + 999));
    try std.testing.expect(registry.stalledIdleMs(@ptrCast(&watched)) == null);
    // Activity restarts the idle clock.
    registry.touch(@ptrCast(&watched));
    const touched_at = registry.slots.items[0].last_activity_ms;
    try std.testing.expect(touched_at >= registered_at);
    try std.testing.expectEqual(@as(usize, 0), registry.reapStalled(touched_at + 999));
    // Past the limit: shut down exactly once, stall recorded, unmonitored slot untouched.
    try std.testing.expectEqual(@as(usize, 1), registry.reapStalled(touched_at + 1_000));
    try std.testing.expectEqual(@as(usize, 0), registry.reapStalled(touched_at + 5_000));
    try std.testing.expectEqual(@as(u32, 1), watched.shutdowns.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), unwatched.shutdowns.load(.acquire));
    try std.testing.expect(registry.stalledIdleMs(@ptrCast(&watched)).? >= 1_000);
    try std.testing.expect(registry.stalledIdleMs(@ptrCast(&unwatched)) == null);
    const verdict = registry.stalled(@ptrCast(&watched)).?;
    try std.testing.expect(verdict.idle_ms >= 1_000);
    try std.testing.expectEqual(@as(u64, 1_000), verdict.limit_ms);
    // No transport activity was reported after the progress touch, so both clocks agree.
    try std.testing.expectEqual(verdict.idle_ms, verdict.transport_idle_ms);
    try std.testing.expect(registry.stalled(@ptrCast(&unwatched)) == null);
    // A liveness-only slot is not cancellable through any signal.
    var signal = AbortSignal.init();
    signal.abort(.user_ctrl_c);
    registry.cancel(&signal);
    try std.testing.expectEqual(@as(u32, 1), watched.shutdowns.load(.acquire));
}

test "RequestAbortRegistry: setIdleLimit switches the slot to the body-phase limit, restarts the clock, and 0 stops monitoring" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    var probe = LivenessProbe{};
    // Registered under the strict head-phase limit.
    try registry.registerMonitored(a, null, @ptrCast(&probe), LivenessProbe.shutdown, 1_000);
    defer registry.unregister(@ptrCast(&probe));
    const registered_at = registry.slots.items[0].last_activity_ms;
    // Head accepted: the body phase is judged against a larger limit. The old
    // limit no longer applies even though more than 1s of "silence" elapsed.
    registry.setIdleLimit(@ptrCast(&probe), 5_000, .whole);
    const switched_at = registry.slots.items[0].last_activity_ms;
    try std.testing.expect(switched_at >= registered_at);
    try std.testing.expectEqual(@as(u64, 5_000), registry.slots.items[0].idle_limit_ms);
    try std.testing.expectEqual(@as(usize, 0), registry.reapStalled(switched_at + 4_999));
    try std.testing.expect(registry.stalled(@ptrCast(&probe)) == null);
    try std.testing.expectEqual(@as(usize, 1), registry.reapStalled(switched_at + 5_000));
    const verdict = registry.stalled(@ptrCast(&probe)).?;
    try std.testing.expectEqual(@as(u64, 5_000), verdict.limit_ms);
    try std.testing.expect(verdict.idle_ms >= 5_000);
    try std.testing.expectEqual(@as(u32, 1), probe.shutdowns.load(.acquire));

    // A limit of 0 takes a fresh slot out of monitoring entirely.
    var quiet = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&quiet), LivenessProbe.shutdown, 1_000);
    defer registry.unregister(@ptrCast(&quiet));
    registry.setIdleLimit(@ptrCast(&quiet), 0, .whole);
    const quiet_at = registry.slots.items[1].last_activity_ms;
    try std.testing.expectEqual(@as(usize, 0), registry.reapStalled(quiet_at + 1_000_000));
    try std.testing.expect(registry.stalled(@ptrCast(&quiet)) == null);
    try std.testing.expectEqual(@as(u32, 0), quiet.shutdowns.load(.acquire));
}

test "RequestAbortRegistry: setIdleLimit on a slot registered without monitoring spawns the monitor" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    var probe = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&probe), LivenessProbe.shutdown, 0);
    defer registry.unregister(@ptrCast(&probe));
    try std.testing.expect(registry.monitor == null);
    registry.setIdleLimit(@ptrCast(&probe), 50, .whole);
    try std.testing.expect(registry.monitor != null);
    var waited: u64 = 0;
    while (registry.stalled(@ptrCast(&probe)) == null and waited < 5_000) : (waited += 10) {
        @import("metacodes-base").util.time.sleepMs(10);
    }
    try std.testing.expect(registry.stalled(@ptrCast(&probe)).?.idle_ms >= 50);
}

test "RequestAbortRegistry: the monitor thread reaps a stalled request on its own and stops promptly on deinit" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    var probe = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&probe), LivenessProbe.shutdown, 50);
    try std.testing.expect(registry.monitor != null);
    // Wait for the monitor (250ms tick) rather than calling reapStalled by hand.
    var waited_ms: u64 = 0;
    while (probe.shutdowns.load(.acquire) == 0 and waited_ms < 5_000) : (waited_ms += 20) {
        @import("metacodes-base").util.time.sleepMs(20);
    }
    try std.testing.expectEqual(@as(u32, 1), probe.shutdowns.load(.acquire));
    try std.testing.expect(registry.stalledIdleMs(@ptrCast(&probe)).? >= 50);
    registry.unregister(@ptrCast(&probe));
    const before = monotonicMs();
    registry.deinit(a);
    // deinit signals the monitor instead of waiting out a full tick (generous bound: a loaded
    // CI box, not a tick multiple, is what this must survive).
    try std.testing.expect(monotonicMs() - before < 2_000);
}

fn monitorExited(registry: *RequestAbortRegistry) bool {
    registry.mutex.lock();
    defer registry.mutex.unlock();
    return registry.monitor_exited;
}

fn waitMonitorExited(registry: *RequestAbortRegistry) bool {
    var waited_ms: u64 = 0;
    while (!monitorExited(registry) and waited_ms < 5_000) : (waited_ms += 20) {
        @import("metacodes-base").util.time.sleepMs(20);
    }
    return monitorExited(registry);
}

test "RequestAbortRegistry: the monitor exits once nothing is watched and the next monitored request brings it back (#503)" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    var first = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&first), LivenessProbe.shutdown, 60_000);
    try std.testing.expect(registry.monitor != null);
    // A watched slot keeps the monitor running across ticks.
    @import("metacodes-base").util.time.sleepMs(3 * RequestAbortRegistry.MONITOR_TICK_MS);
    try std.testing.expect(!monitorExited(&registry));
    // The request ends: within a tick the monitor is gone, as it is for a
    // Session idling between Runs.
    registry.unregister(@ptrCast(&first));
    try std.testing.expect(waitMonitorExited(&registry));
    // The next monitored request gets a monitor again, and it still reaps.
    var second = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&second), LivenessProbe.shutdown, 50);
    defer registry.unregister(@ptrCast(&second));
    try std.testing.expect(!monitorExited(&registry));
    var waited_ms: u64 = 0;
    while (second.shutdowns.load(.acquire) == 0 and waited_ms < 5_000) : (waited_ms += 20) {
        @import("metacodes-base").util.time.sleepMs(20);
    }
    try std.testing.expectEqual(@as(u32, 1), second.shutdowns.load(.acquire));
    try std.testing.expect(registry.stalledIdleMs(@ptrCast(&second)).? >= 50);
    // Its only slot is shut down, so nothing is left to watch: it exits again.
    try std.testing.expect(waitMonitorExited(&registry));
}

test "RequestAbortRegistry closes pre-registration abort race" {
    var registry = RequestAbortRegistry{};
    defer registry.deinit(std.testing.allocator);
    var signal = AbortSignal.init();
    signal.abort(.user_interrupt);
    var interrupted = false;
    const Probe = struct {
        fn shutdown(raw: *anyopaque) void {
            const value: *bool = @ptrCast(@alignCast(raw));
            value.* = true;
        }
    };
    try registry.register(
        std.testing.allocator,
        &signal,
        &interrupted,
        Probe.shutdown,
    );
    defer registry.unregister(&interrupted);
    try std.testing.expect(interrupted);
}

test "RequestAbortRegistry: the monitor shuts a request down once its signal is aborted, with no cancel and no idle limit" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    var signal = AbortSignal.init();
    var probe = LivenessProbe{};
    try registry.registerMonitored(a, &signal, @ptrCast(&probe), LivenessProbe.shutdown, 0);
    defer registry.unregister(@ptrCast(&probe));
    try std.testing.expect(registry.monitor != null);
    @import("metacodes-base").util.time.sleepMs(2 * RequestAbortRegistry.MONITOR_TICK_MS);
    try std.testing.expectEqual(@as(u32, 0), probe.shutdowns.load(.acquire));
    signal.abort(.user_ctrl_c);
    var waited_ms: u64 = 0;
    while (probe.shutdowns.load(.acquire) == 0 and waited_ms < 5_000) : (waited_ms += 10) {
        @import("metacodes-base").util.time.sleepMs(10);
    }
    try std.testing.expectEqual(@as(u32, 1), probe.shutdowns.load(.acquire));
    try std.testing.expect(registry.stalled(@ptrCast(&probe)) == null);
    try std.testing.expect(waitMonitorExited(&registry));
    try std.testing.expectEqual(@as(usize, 0), registry.reapAborted());
    registry.cancel(&signal);
    try std.testing.expectEqual(@as(u32, 2), probe.shutdowns.load(.acquire));
}

test "runtime capability bridge covers the full runtime enum" {
    // **必须绑真枚举**:此前 offer.zig 里是一份手抄副本,于是"加运行时能力却漏
    // 映射会编译报错"的承诺其实只覆盖副本——issue #25 加 `pdf_input` 时它一声
    // 没吭。绑 `Capability` 本尊后,这条断言才真正是那个 comptime 守卫。
    //
    // 断言住在 api 侧而不是 offer.zig 里,是因为 `subsystem:boundary` 不许
    // provider 子系统 import 传输层——那正是 `test:provider` 隔离性的全部内容。
    // offer.zig 的两个 helper 对运行时枚举是泛型的,生产代码因此不跨界;只有这
    // 条断言需要具体类型,于是它下沉到允许同时看见两层的这一侧。方向是
    // api → provider,守卫的强度一分未减。
    const offer = @import("../provider/offer.zig");
    offer.assertRuntimeCoverage(Capability);
    try std.testing.expectEqual(offer.Capability.vision, offer.fromRuntimeCapability(Capability.image_input));
    try std.testing.expectEqual(offer.Capability.reasoning, offer.fromRuntimeCapability(Capability.extended_thinking));
    try std.testing.expectEqual(offer.Capability.caching, offer.fromRuntimeCapability(Capability.prompt_cache));
}

test "a subagent's budget follows its model_override, not the shared provider" {
    // A subagent shares its parent's Provider and differs from it only by
    // `model_override` (see subagent.zig: "共享:api provider"). Every budget
    // derived from the context window therefore has to resolve that override,
    // or a 200K parent sizes a 32K child's results - and its auto-compact
    // thresholds - against a window the child's endpoint does not have.
    const Fake = struct {
        fn model(_: *anyopaque) []const u8 {
            return "parent-200k";
        }
        fn maxTokens(_: *anyopaque) u32 {
            return 32_000;
        }
        fn maxInputTokens(_: *anyopaque) u32 {
            return 200_000;
        }
        fn maxInputTokensFor(_: *anyopaque, name: []const u8) u32 {
            return if (std.mem.eql(u8, name, "child-32k")) 32_000 else 200_000;
        }
        fn maxTokensForModel(_: *anyopaque, name: []const u8) u32 {
            return if (std.mem.eql(u8, name, "child-32k")) 8_000 else 32_000;
        }
        fn supports(_: *anyopaque, _: Capability) bool {
            return false;
        }
        fn reasoningEffort(_: *anyopaque) ?types.ReasoningEffort {
            return null;
        }
    };
    var ctx: u8 = 0;
    const capable = Provider{
        .ctx = &ctx,
        .modelFn = Fake.model,
        .sendStreamFn = undefined,
        .sendStreamRetryFn = undefined,
        .sendFn = undefined,
        .maxTokensFn = Fake.maxTokens,
        .maxInputTokensFn = Fake.maxInputTokens,
        .maxTokensForFn = Fake.maxTokensForModel,
        .maxInputTokensForFn = Fake.maxInputTokensFor,
        .reasoningEffortFn = Fake.reasoningEffort,
        .supportsFn = Fake.supports,
    };
    // No override: the provider's own model, exactly as before.
    try std.testing.expectEqual(@as(u32, 200_000), capable.maxInputTokensFor(null));
    try std.testing.expectEqual(@as(u32, 32_000), capable.maxTokensFor(null));
    // Override: the window the request will actually be sent to.
    try std.testing.expectEqual(@as(u32, 32_000), capable.maxInputTokensFor("child-32k"));
    try std.testing.expectEqual(@as(u32, 8_000), capable.maxTokensFor("child-32k"));

    // A provider that cannot answer per model keeps its own numbers rather
    // than guessing - the behavior every caller had before these existed.
    var plain = capable;
    plain.maxInputTokensForFn = null;
    plain.maxTokensForFn = null;
    try std.testing.expectEqual(@as(u32, 200_000), plain.maxInputTokensFor("child-32k"));
    try std.testing.expectEqual(@as(u32, 32_000), plain.maxTokensFor("child-32k"));
}

test "RequestAbortRegistry: touchTransport keeps the connection's byte stamp fresh but never restarts the idle clock" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    var probe = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&probe), LivenessProbe.shutdown, 1_000);
    defer registry.unregister(@ptrCast(&probe));
    const registered_at = registry.slots.items[0].last_activity_ms;
    // Keepalive bytes keep arriving (gateway pings) — the transport stamp moves,
    // the progress stamp does not.
    registry.slots.items[0].last_transport_ms = registered_at + 900;
    registry.touchTransport(@ptrCast(&probe));
    try std.testing.expect(registry.slots.items[0].last_transport_ms >= registered_at);
    try std.testing.expectEqual(registered_at, registry.slots.items[0].last_activity_ms);
    // Force the stamps to known values so the verdict is deterministic.
    registry.slots.items[0].last_transport_ms = registered_at + 950;
    try std.testing.expectEqual(@as(usize, 1), registry.reapStalled(registered_at + 1_000));
    const verdict = registry.stalled(@ptrCast(&probe)).?;
    try std.testing.expectEqual(@as(u64, 1_000), verdict.idle_ms);
    try std.testing.expectEqual(@as(u64, 50), verdict.transport_idle_ms);
    try std.testing.expectEqual(@as(u32, 1), probe.shutdowns.load(.acquire));
}

/// Test helper: a transport read arrives `gap_ms` after the previous byte and
/// carries one keepalive line. Back-dates the stamp instead of sleeping.
fn keepaliveAfter(registry: *RequestAbortRegistry, ctx: *anyopaque, gap_ms: u64) void {
    registry.mutex.lock();
    for (registry.slots.items) |*active| {
        if (active.ctx == ctx) active.last_transport_ms = monotonicMs() -| gap_ms;
    }
    registry.mutex.unlock();
    registry.touchTransport(ctx);
    registry.touchKeepalive(ctx);
}

test "RequestAbortRegistry: only a mid-stream SSE keepalive that ends a real silence is evidence, once per read" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    var probe = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&probe), LivenessProbe.shutdown, 60_000);
    defer registry.unregister(@ptrCast(&probe));

    // Head phase: there is no body yet, nothing to learn.
    keepaliveAfter(&registry, @ptrCast(&probe), 3_000);
    try std.testing.expectEqual(@as(u32, 0), registry.keepalive.samples);
    registry.setIdleLimit(@ptrCast(&probe), 1_800_000, .sse);
    // Before the first model line: a proxy's "processing" comment, not mid-stream behaviour.
    keepaliveAfter(&registry, @ptrCast(&probe), 3_000);
    try std.testing.expectEqual(@as(u32, 0), registry.keepalive.samples);
    registry.touch(@ptrCast(&probe));
    // A ping that ends a short silence (Anthropic's ping right after message_start) says nothing.
    keepaliveAfter(&registry, @ptrCast(&probe), 500);
    try std.testing.expectEqual(@as(u32, 0), registry.keepalive.samples);
    // A ping after a real silence is one sample, and records how long that silence was.
    keepaliveAfter(&registry, @ptrCast(&probe), 3_000);
    try std.testing.expectEqual(@as(u32, 1), registry.keepalive.samples);
    try std.testing.expect(registry.keepalive.max_gap_ms >= 3_000);
    // "event: ping" + "data: {ping}" arrive in one read: the second line is not a second sample.
    registry.touchKeepalive(@ptrCast(&probe));
    try std.testing.expectEqual(@as(u32, 1), registry.keepalive.samples);
    // A read whose silence was ended by progress does not become a sample through a
    // keepalive parsed after it.
    registry.mutex.lock();
    registry.slots.items[0].last_transport_ms = monotonicMs() -| 5_000;
    registry.mutex.unlock();
    registry.touchTransport(@ptrCast(&probe));
    registry.touch(@ptrCast(&probe));
    registry.touchKeepalive(@ptrCast(&probe));
    try std.testing.expectEqual(@as(u32, 1), registry.keepalive.samples);

    // A whole (non-SSE) body is never evidence, whatever arrives.
    var whole = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&whole), LivenessProbe.shutdown, 60_000);
    defer registry.unregister(@ptrCast(&whole));
    registry.setIdleLimit(@ptrCast(&whole), 1_800_000, .whole);
    registry.touch(@ptrCast(&whole));
    keepaliveAfter(&registry, @ptrCast(&whole), 3_000);
    try std.testing.expectEqual(@as(u32, 1), registry.keepalive.samples);
}

test "KeepaliveEvidence.deadLimitMs: arms after min_samples, multiplier over a floor, never at or above the progress limit" {
    const tuning = RequestAbortRegistry.KeepaliveTuning{};
    const E = RequestAbortRegistry.KeepaliveEvidence;
    // Too little evidence: unarmed.
    try std.testing.expectEqual(@as(u64, 0), (E{ .samples = 2, .max_gap_ms = 15_000 }).deadLimitMs(tuning, 1_800_000));
    // napi's 15 s cadence: 4 × 15 s = 60 s, raised to the 2-minute floor.
    try std.testing.expectEqual(@as(u64, 120_000), (E{ .samples = 3, .max_gap_ms = 15_000 }).deadLimitMs(tuning, 1_800_000));
    // A slower pinger gets proportionally more room.
    try std.testing.expectEqual(@as(u64, 240_000), (E{ .samples = 3, .max_gap_ms = 60_000 }).deadLimitMs(tuning, 1_800_000));
    // At or above the progress limit the rule is redundant: off.
    try std.testing.expectEqual(@as(u64, 0), (E{ .samples = 3, .max_gap_ms = 15_000 }).deadLimitMs(tuning, 120_000));
    // Body monitoring off (METACODES_STREAM_BODY_IDLE_TIMEOUT_MS=0) turns this off too.
    try std.testing.expectEqual(@as(u64, 0), (E{ .samples = 9, .max_gap_ms = 15_000 }).deadLimitMs(tuning, 0));
}

test "RequestAbortRegistry: an armed endpoint's silent SSE body is judged dead at the learned limit, and the verdict spends the evidence" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.keepalive = .{ .samples = 3, .max_gap_ms = 15_000 };
    var sse = LivenessProbe{};
    var whole = LivenessProbe{};
    // The whole body is registered first so the reaper reaches it while the evidence is
    // still armed: after the SSE verdict spends it, nothing would be judged by transport.
    try registry.registerMonitored(a, null, @ptrCast(&whole), LivenessProbe.shutdown, 60_000);
    defer registry.unregister(@ptrCast(&whole));
    try registry.registerMonitored(a, null, @ptrCast(&sse), LivenessProbe.shutdown, 60_000);
    defer registry.unregister(@ptrCast(&sse));
    registry.setIdleLimit(@ptrCast(&sse), 1_800_000, .sse);
    registry.setIdleLimit(@ptrCast(&whole), 1_800_000, .whole);
    registry.mutex.lock();
    const base = registry.slots.items[0].last_transport_ms;
    for (registry.slots.items) |*active| {
        active.last_activity_ms = base;
        active.last_transport_ms = base;
    }
    registry.mutex.unlock();

    try std.testing.expectEqual(@as(usize, 0), registry.reapStalled(base + 119_999));
    // Two minutes without a byte: the SSE body is dead; the whole body is not judged by this rule.
    try std.testing.expectEqual(@as(usize, 1), registry.reapStalled(base + 120_000));
    const verdict = registry.stalled(@ptrCast(&sse)) orelse return error.TestExpectedStall;
    try std.testing.expectEqual(RequestAbortRegistry.Stall.Cause.transport_dead, verdict.cause);
    try std.testing.expectEqual(@as(u64, 120_000), verdict.limit_ms);
    try std.testing.expectEqual(@as(u64, 120_000), verdict.transport_idle_ms);
    try std.testing.expectEqual(@as(u64, 15_000), verdict.keepalive_gap_ms);
    try std.testing.expectEqual(@as(u32, 1), sse.shutdowns.load(.acquire));
    try std.testing.expect(registry.stalled(@ptrCast(&whole)) == null);
    try std.testing.expectEqual(@as(u32, 0), whole.shutdowns.load(.acquire));
    // Spent: the next request is judged by the progress limit until the endpoint pings again.
    try std.testing.expectEqual(@as(u32, 0), registry.keepalive.samples);
    try std.testing.expectEqual(@as(u64, 0), registry.keepalive.max_gap_ms);
    // The whole body still stalls on the progress limit as before.
    try std.testing.expectEqual(@as(usize, 1), registry.reapStalled(base + 1_800_000));
    try std.testing.expectEqual(RequestAbortRegistry.Stall.Cause.no_progress, (registry.stalled(@ptrCast(&whole)) orelse return error.TestExpectedStall).cause);
}

test "RequestAbortRegistry: an armed endpoint whose keepalives keep arriving is judged by progress only, and an unarmed one never by transport" {
    const a = std.testing.allocator;
    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.keepalive = .{ .samples = 3, .max_gap_ms = 15_000 };
    var probe = LivenessProbe{};
    try registry.registerMonitored(a, null, @ptrCast(&probe), LivenessProbe.shutdown, 60_000);
    defer registry.unregister(@ptrCast(&probe));
    registry.setIdleLimit(@ptrCast(&probe), 1_800_000, .sse);
    registry.mutex.lock();
    const base = registry.slots.items[0].last_transport_ms;
    registry.slots.items[0].last_activity_ms = base;
    // Pings every 15 s for the whole half hour: the transport is alive.
    registry.slots.items[0].last_transport_ms = base + 1_785_000;
    registry.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), registry.reapStalled(base + 1_799_999));
    try std.testing.expectEqual(@as(usize, 1), registry.reapStalled(base + 1_800_000));
    const verdict = registry.stalled(@ptrCast(&probe)) orelse return error.TestExpectedStall;
    try std.testing.expectEqual(RequestAbortRegistry.Stall.Cause.no_progress, verdict.cause);
    try std.testing.expectEqual(@as(u64, 1_800_000), verdict.limit_ms);
    // A progress verdict does not spend the keepalive evidence.
    try std.testing.expectEqual(@as(u32, 3), registry.keepalive.samples);

    // Unarmed (an endpoint that never pinged mid-stream): total silence waits for the progress limit.
    var quiet_registry = RequestAbortRegistry{};
    defer quiet_registry.deinit(a);
    var quiet = LivenessProbe{};
    try quiet_registry.registerMonitored(a, null, @ptrCast(&quiet), LivenessProbe.shutdown, 60_000);
    defer quiet_registry.unregister(@ptrCast(&quiet));
    quiet_registry.setIdleLimit(@ptrCast(&quiet), 1_800_000, .sse);
    quiet_registry.mutex.lock();
    const quiet_base = quiet_registry.slots.items[0].last_transport_ms;
    quiet_registry.slots.items[0].last_activity_ms = quiet_base;
    quiet_registry.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), quiet_registry.reapStalled(quiet_base + 1_799_999));
    try std.testing.expectEqual(@as(usize, 1), quiet_registry.reapStalled(quiet_base + 1_800_000));
    try std.testing.expectEqual(RequestAbortRegistry.Stall.Cause.no_progress, (quiet_registry.stalled(@ptrCast(&quiet)) orelse return error.TestExpectedStall).cause);
}

test "RequestAbortRegistry wait_notice: debounce, thresholds, head_timeout non-regression, sticky recovery and monotonic seq" {
    const a = std.testing.allocator;
    const Clock = struct {
        var now: std.atomic.Value(u64) = std.atomic.Value(u64).init(1_000);
        fn read() u64 {
            return now.load(.acquire);
        }
        fn set(ms: u64) void {
            now.store(ms, .release);
        }
    };
    const Recorder = struct {
        mutex: sync.Mutex = .{},
        cond: sync.Condition = .{},
        events: std.ArrayList(WaitNotice) = .empty,
        block_on_first: bool = false,
        entered_first: bool = false,
        release_first: bool = false,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.events.deinit(self.alloc);
        }

        fn emit(raw: *anyopaque, notice: WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mutex.lock();
            self.events.append(self.alloc, notice) catch {};
            if (self.block_on_first and !self.entered_first) {
                self.entered_first = true;
                self.cond.broadcast();
                while (!self.release_first) self.cond.wait(&self.mutex);
            }
            self.mutex.unlock();
        }
    };

    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.awake_clock_ms = Clock.read;

    var rec = Recorder{ .alloc = a };
    defer rec.deinit();
    var watch_key: u8 = 0;

    Clock.set(10_000);
    try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&rec), .emit_fn = Recorder.emit }, true);
    registry.noteWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 2, 10, 500, true);
    Clock.set(11_500);
    registry.tickWaitWatchesForTest(11_500);
    registry.noteWaitHeadAccepted(@ptrCast(&watch_key));
    registry.flushWaitDispatchForTest();
    rec.mutex.lock();
    try std.testing.expectEqual(@as(usize, 0), rec.events.items.len);
    rec.mutex.unlock();

    Clock.set(20_000);
    try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&rec), .emit_fn = Recorder.emit }, true);
    Clock.set(39_999);
    registry.tickWaitWatchesForTest(39_999);
    registry.flushWaitDispatchForTest();
    rec.mutex.lock();
    try std.testing.expectEqual(@as(usize, 0), rec.events.items.len);
    rec.mutex.unlock();

    Clock.set(40_000);
    registry.tickWaitWatchesForTest(40_000);
    registry.flushWaitDispatchForTest();
    rec.mutex.lock();
    try std.testing.expectEqual(@as(usize, 1), rec.events.items.len);
    try std.testing.expect(rec.events.items[0].active);
    try std.testing.expectEqual(WaitNoticeKind.waiting_head, rec.events.items[0].kind);
    try std.testing.expectEqual(@as(u64, 20_000), rec.events.items[0].elapsed_ms);
    rec.mutex.unlock();

    Clock.set(100_000);
    registry.tickWaitWatchesForTest(100_000);
    registry.flushWaitDispatchForTest();
    rec.mutex.lock();
    try std.testing.expectEqual(@as(usize, 2), rec.events.items.len);
    try std.testing.expectEqual(WaitNoticeKind.waiting_head, rec.events.items[1].kind);
    try std.testing.expectEqual(@as(u64, 80_000), rec.events.items[1].elapsed_ms);
    rec.mutex.unlock();

    registry.noteWaitRetryScheduled(@ptrCast(&watch_key), .head_timeout, 2, 3, 1_000, false);
    Clock.set(101_000);
    registry.noteWaitRetryAttemptStart(@ptrCast(&watch_key), 2, 3);
    Clock.set(125_000);
    registry.tickWaitWatchesForTest(125_000);
    registry.noteWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 3, 3, 2_000, true);
    registry.flushWaitDispatchForTest();
    rec.mutex.lock();
    try std.testing.expect(rec.events.items.len >= 3);
    const last_ht = rec.events.items[rec.events.items.len - 1];
    try std.testing.expectEqual(WaitNoticeKind.retrying_head_timeout, last_ht.kind);
    try std.testing.expectEqual(@as(u32, 3), last_ht.attempt);
    rec.mutex.unlock();

    Clock.set(126_000);
    registry.noteWaitHeadAccepted(@ptrCast(&watch_key));
    registry.flushWaitDispatchForTest();
    Clock.set(186_000);
    registry.tickWaitWatchesForTest(186_000);
    registry.flushWaitDispatchForTest();
    Clock.set(246_000);
    registry.tickWaitWatchesForTest(246_000);
    registry.flushWaitDispatchForTest();
    rec.mutex.lock();
    var body_hits: usize = 0;
    for (rec.events.items) |ev| {
        if (ev.active and ev.kind == .waiting_body) body_hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), body_hits);
    rec.mutex.unlock();

    registry.noteWaitBodyProgress(@ptrCast(&watch_key));
    registry.flushWaitDispatchForTest();

    rec.mutex.lock();
    rec.events.clearRetainingCapacity();
    rec.block_on_first = true;
    rec.entered_first = false;
    rec.release_first = false;
    rec.mutex.unlock();

    Clock.set(300_000);
    try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&rec), .emit_fn = Recorder.emit }, true);
    registry.noteWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 2, 20, 1_000, true);
    Clock.set(302_500);
    registry.tickWaitWatchesForTest(302_500);

    rec.mutex.lock();
    while (!rec.entered_first) rec.cond.wait(&rec.mutex);
    rec.mutex.unlock();

    Clock.set(335_000);
    registry.noteWaitHeadAccepted(@ptrCast(&watch_key));
    Clock.set(396_000);
    registry.tickWaitWatchesForTest(396_000);

    rec.mutex.lock();
    rec.release_first = true;
    rec.cond.broadcast();
    rec.mutex.unlock();

    registry.endWaitWatch(@ptrCast(&watch_key));
    rec.mutex.lock();
    defer rec.mutex.unlock();
    var saw_recovery = false;
    var prev_seq: u64 = 0;
    for (rec.events.items) |ev| {
        try std.testing.expect(ev.seq > prev_seq);
        prev_seq = ev.seq;
        if (!ev.active and ev.leave_recovery_note and ev.outage_elapsed_ms == 35_000) {
            saw_recovery = true;
        }
    }
    try std.testing.expect(saw_recovery);
}

test "RequestAbortRegistry wait_notice: wedged callback never blocks reapStalled or abort" {
    const a = std.testing.allocator;
    const Latch = struct {
        mutex: sync.Mutex = .{},
        cond: sync.Condition = .{},
        entered: bool = false,
        release: bool = false,

        fn emit(raw: *anyopaque, _: WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mutex.lock();
            self.entered = true;
            self.cond.broadcast();
            while (!self.release) self.cond.wait(&self.mutex);
            self.mutex.unlock();
        }
    };

    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.wait_tuning.head_notice_ms = 0;

    var latch = Latch{};
    var watch_key: u8 = 0;
    try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&latch), .emit_fn = Latch.emit }, true);
    registry.tickWaitWatchesForTest(registry.nowAwakeMs());

    latch.mutex.lock();
    while (!latch.entered) latch.cond.wait(&latch.mutex);
    latch.mutex.unlock();

    var probe = LivenessProbe{};
    var signal = AbortSignal.init();
    try registry.registerMonitored(a, &signal, @ptrCast(&probe), LivenessProbe.shutdown, 100);
    defer registry.unregister(@ptrCast(&probe));

    const t0 = monotonicMs();
    signal.abort(.user_ctrl_c);
    registry.cancel(&signal);
    const reaped = registry.reapStalled(t0 + 500);
    const dt = monotonicMs() -| t0;
    try std.testing.expect(dt < 100);
    try std.testing.expectEqual(@as(u32, 1), probe.shutdowns.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), reaped);

    latch.mutex.lock();
    latch.release = true;
    latch.cond.broadcast();
    latch.mutex.unlock();

    registry.endWaitWatch(@ptrCast(&watch_key));
}

test "RequestAbortRegistry wait_notice: touch only updates matching slot wait_key, never other concurrent watch" {
    const a = std.testing.allocator;
    const Clock = struct {
        var now: std.atomic.Value(u64) = std.atomic.Value(u64).init(1_000);
        fn read() u64 {
            return now.load(.acquire);
        }
        fn set(ms: u64) void {
            now.store(ms, .release);
        }
    };
    const Recorder = struct {
        mutex: sync.Mutex = .{},
        events: std.ArrayList(WaitNotice) = .empty,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.events.deinit(self.alloc);
        }

        fn emit(raw: *anyopaque, notice: WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mutex.lock();
            defer self.mutex.unlock();
            self.events.append(self.alloc, notice) catch {};
        }
    };

    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.awake_clock_ms = Clock.read;

    var rec_a = Recorder{ .alloc = a };
    defer rec_a.deinit();
    var rec_b = Recorder{ .alloc = a };
    defer rec_b.deinit();

    var key_a: u8 = 0;
    var key_b: u8 = 0;
    var probe_a = LivenessProbe{};
    var probe_b = LivenessProbe{};
    var probe_unbound = LivenessProbe{};

    Clock.set(10_000);
    try registry.registerMonitored(a, null, @ptrCast(&probe_unbound), LivenessProbe.shutdown, 60_000);
    defer registry.unregister(@ptrCast(&probe_unbound));

    try registry.beginWaitWatch(a, @ptrCast(&key_a), .{ .ctx = @ptrCast(&rec_a), .emit_fn = Recorder.emit }, true);
    try registry.registerMonitored(a, null, @ptrCast(&probe_a), LivenessProbe.shutdown, 60_000);
    defer registry.unregister(@ptrCast(&probe_a));
    registry.noteWaitHeadAccepted(@ptrCast(&key_a));

    try registry.beginWaitWatch(a, @ptrCast(&key_b), .{ .ctx = @ptrCast(&rec_b), .emit_fn = Recorder.emit }, true);
    try registry.registerMonitored(a, null, @ptrCast(&probe_b), LivenessProbe.shutdown, 60_000);
    defer registry.unregister(@ptrCast(&probe_b));
    registry.noteWaitHeadAccepted(@ptrCast(&key_b));

    Clock.set(40_000);
    registry.touch(@ptrCast(&probe_b));
    registry.touch(@ptrCast(&probe_unbound));
    registry.tickWaitWatchesForTest(40_000);
    registry.flushWaitDispatchForTest();

    Clock.set(70_000);
    registry.touch(@ptrCast(&probe_b));
    registry.touch(@ptrCast(&probe_unbound));
    registry.tickWaitWatchesForTest(70_000);
    registry.flushWaitDispatchForTest();

    rec_a.mutex.lock();
    try std.testing.expectEqual(@as(usize, 1), rec_a.events.items.len);
    try std.testing.expect(rec_a.events.items[0].active);
    try std.testing.expectEqual(WaitNoticeKind.waiting_body, rec_a.events.items[0].kind);
    try std.testing.expectEqual(@as(u64, 60_000), rec_a.events.items[0].elapsed_ms);
    rec_a.mutex.unlock();

    Clock.set(80_000);
    registry.touch(@ptrCast(&probe_b));
    registry.touch(@ptrCast(&probe_unbound));
    registry.flushWaitDispatchForTest();

    rec_a.mutex.lock();
    try std.testing.expectEqual(@as(usize, 1), rec_a.events.items.len);
    rec_a.mutex.unlock();

    Clock.set(90_000);
    registry.touch(@ptrCast(&probe_a));
    registry.flushWaitDispatchForTest();

    rec_a.mutex.lock();
    try std.testing.expectEqual(@as(usize, 2), rec_a.events.items.len);
    try std.testing.expect(!rec_a.events.items[1].active);
    try std.testing.expectEqual(WaitNoticeKind.waiting_body, rec_a.events.items[1].kind);
    rec_a.mutex.unlock();

    rec_b.mutex.lock();
    try std.testing.expectEqual(@as(usize, 0), rec_b.events.items.len);
    rec_b.mutex.unlock();

    registry.endWaitWatch(@ptrCast(&key_a));
    registry.endWaitWatch(@ptrCast(&key_b));
}

test "RequestAbortRegistry wait_notice: per-sink isolation, multi-recovery FIFO preservation, and strict global seq order" {
    const a = std.testing.allocator;
    const Clock = struct {
        var now: std.atomic.Value(u64) = std.atomic.Value(u64).init(1_000);
        fn read() u64 {
            return now.load(.acquire);
        }
        fn set(ms: u64) void {
            now.store(ms, .release);
        }
    };
    const Entry = struct {
        sink_id: u8,
        notice: WaitNotice,
    };
    const Shared = struct {
        mutex: sync.Mutex = .{},
        cond: sync.Condition = .{},
        block_first: bool = true,
        entered_first: bool = false,
        release_first: bool = false,
        entries: std.ArrayList(Entry) = .empty,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.entries.deinit(self.alloc);
        }
    };
    const SinkCtx = struct {
        id: u8,
        shared: *Shared,

        fn emit(raw: *anyopaque, notice: WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const s = self.shared;
            s.mutex.lock();
            if (s.block_first) {
                s.block_first = false;
                s.entered_first = true;
                s.cond.broadcast();
                while (!s.release_first) s.cond.wait(&s.mutex);
            }
            s.entries.append(s.alloc, .{ .sink_id = self.id, .notice = notice }) catch {};
            s.mutex.unlock();
        }
    };

    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.awake_clock_ms = Clock.read;

    var shared = Shared{ .alloc = a };
    defer shared.deinit();
    var sink_a = SinkCtx{ .id = 1, .shared = &shared };
    var sink_b = SinkCtx{ .id = 2, .shared = &shared };
    var key_a: u8 = 0;
    var key_b: u8 = 0;

    Clock.set(1_000);
    try registry.beginWaitWatch(a, @ptrCast(&key_a), .{ .ctx = @ptrCast(&sink_a), .emit_fn = SinkCtx.emit }, true);
    try registry.beginWaitWatch(a, @ptrCast(&key_b), .{ .ctx = @ptrCast(&sink_b), .emit_fn = SinkCtx.emit }, true);

    registry.noteWaitRetryScheduled(@ptrCast(&key_a), .connection_failed, 2, 20, 1_000, true);
    Clock.set(3_500);
    registry.tickWaitWatchesForTest(3_500);

    shared.mutex.lock();
    while (!shared.entered_first) shared.cond.wait(&shared.mutex);
    shared.mutex.unlock();

    Clock.set(22_000);
    registry.tickWaitWatchesForTest(22_000);

    Clock.set(35_000);
    registry.noteWaitHeadAccepted(@ptrCast(&key_a));

    Clock.set(96_000);
    registry.tickWaitWatchesForTest(96_000);

    registry.noteWaitRetryScheduled(@ptrCast(&key_a), .connection_failed, 2, 20, 1_000, true);
    Clock.set(130_000);
    registry.noteWaitHeadAccepted(@ptrCast(&key_a));

    shared.mutex.lock();
    shared.release_first = true;
    shared.cond.broadcast();
    shared.mutex.unlock();

    registry.endWaitWatch(@ptrCast(&key_a));
    registry.endWaitWatch(@ptrCast(&key_b));

    shared.mutex.lock();
    defer shared.mutex.unlock();
    var prev_seq: u64 = 0;
    var saw_b_head = false;
    var a_recoveries: usize = 0;
    for (shared.entries.items) |entry| {
        try std.testing.expect(entry.notice.seq > prev_seq);
        prev_seq = entry.notice.seq;
        if (entry.sink_id == 2 and entry.notice.active and entry.notice.kind == .waiting_head) {
            saw_b_head = true;
        }
        if (entry.sink_id == 1 and !entry.notice.active and entry.notice.leave_recovery_note) {
            a_recoveries += 1;
        }
    }
    try std.testing.expect(saw_b_head);
    try std.testing.expectEqual(@as(usize, 2), a_recoveries);
}

test "RequestAbortRegistry wait_notice: reentrant endWaitWatch inside custom sink callback never deadlocks" {
    const a = std.testing.allocator;
    const ReentrantSink = struct {
        registry: *RequestAbortRegistry,
        watch_key: *anyopaque,
        calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn emit(raw: *anyopaque, _: WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.calls.fetchAdd(1, .acq_rel);
            self.registry.endWaitWatch(self.watch_key);
        }
    };

    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.wait_tuning.head_notice_ms = 0;

    var watch_key: u8 = 0;
    var sink = ReentrantSink{
        .registry = &registry,
        .watch_key = @ptrCast(&watch_key),
    };
    try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&sink), .emit_fn = ReentrantSink.emit }, true);
    registry.tickWaitWatchesForTest(registry.nowAwakeMs());
    registry.flushWaitDispatchForTest();

    try std.testing.expectEqual(@as(u32, 1), sink.calls.load(.acquire));
}

test "RequestAbortRegistry wait_notice: isOnDispatchThread reports true inside callback and false outside" {
    const a = std.testing.allocator;
    const ProbeSink = struct {
        registry: *RequestAbortRegistry,
        seen_on_dispatch: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        seen_off_dispatch: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn emit(raw: *anyopaque, _: WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.registry.isOnDispatchThread()) {
                self.seen_on_dispatch.store(true, .release);
            } else {
                self.seen_off_dispatch.store(true, .release);
            }
            _ = self.calls.fetchAdd(1, .acq_rel);
        }
    };

    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.wait_tuning.head_notice_ms = 0;

    try std.testing.expect(!registry.isOnDispatchThread());

    var watch_key: u8 = 0;
    var sink = ProbeSink{ .registry = &registry };
    try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&sink), .emit_fn = ProbeSink.emit }, true);
    registry.tickWaitWatchesForTest(registry.nowAwakeMs());
    registry.flushWaitDispatchForTest();
    registry.endWaitWatch(@ptrCast(&watch_key));

    try std.testing.expectEqual(@as(u32, 2), sink.calls.load(.acquire));
    try std.testing.expect(sink.seen_on_dispatch.load(.acquire));
    try std.testing.expect(!sink.seen_off_dispatch.load(.acquire));
    try std.testing.expect(!registry.isOnDispatchThread());
}

test "RequestAbortRegistry wait_notice: pending_recoveries cap of 128 evicts oldest on 129th and preserves latest 128 in monotonic seq order" {
    const a = std.testing.allocator;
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
        mutex: sync.Mutex = .{},
        cond: sync.Condition = .{},
        block_first: bool = true,
        first_entered: bool = false,
        release_first: bool = false,
        events: std.ArrayList(WaitNotice) = .empty,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.events.deinit(self.alloc);
        }

        fn emit(raw: *anyopaque, notice: WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mutex.lock();
            if (self.block_first) {
                self.block_first = false;
                self.first_entered = true;
                self.cond.broadcast();
                while (!self.release_first) self.cond.wait(&self.mutex);
            }
            self.events.append(self.alloc, notice) catch {};
            self.mutex.unlock();
        }
    };

    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.awake_clock_ms = Clock.read;

    var sink = SlowSink{ .alloc = a };
    defer sink.deinit();
    var watch_key: u8 = 0;

    Clock.set(1_000);
    try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&sink), .emit_fn = SlowSink.emit }, true);
    registry.noteWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 2, 20, 1_000, true);
    Clock.set(3_500);
    registry.tickWaitWatchesForTest(3_500);

    sink.mutex.lock();
    while (!sink.first_entered) sink.cond.wait(&sink.mutex);
    sink.mutex.unlock();

    var cursor: u64 = 10_000;
    var idx: u64 = 1;
    while (idx <= RequestAbortRegistry.MAX_PENDING_RECOVERIES + 1) : (idx += 1) {
        Clock.set(cursor);
        try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&sink), .emit_fn = SlowSink.emit }, true);
        registry.noteWaitRetryScheduled(@ptrCast(&watch_key), .stream_interrupted, 2, 20, 1_000, false);
        const duration = 30_000 + idx;
        cursor += duration;
        Clock.set(cursor);
        registry.noteWaitHeadAccepted(@ptrCast(&watch_key));
        cursor += 1_000;
    }

    sink.mutex.lock();
    sink.release_first = true;
    sink.cond.broadcast();
    sink.mutex.unlock();

    registry.endWaitWatch(@ptrCast(&watch_key));

    sink.mutex.lock();
    defer sink.mutex.unlock();
    var prev_seq: u64 = 0;
    var recovery_count: usize = 0;
    for (sink.events.items) |ev| {
        try std.testing.expect(ev.seq > prev_seq);
        prev_seq = ev.seq;
        if (!ev.active and ev.leave_recovery_note) {
            recovery_count += 1;
            try std.testing.expectEqual(@as(u64, 30_000 + 1 + recovery_count), ev.outage_elapsed_ms);
        }
    }
    try std.testing.expectEqual(RequestAbortRegistry.MAX_PENDING_RECOVERIES, recovery_count);
}

test "OutageClock enforces single start policy, monotonic progression, recovery clear, and non-outage reset" {
    var clock = OutageClock{};
    clock.noteConnectStart(10_000);
    try std.testing.expectEqual(@as(u64, 17_000), clock.noteRetryScheduled(.connection_failed, 27_000));
    try std.testing.expect(clock.isActive());
    clock.noteConnectStart(27_756);
    try std.testing.expectEqual(@as(u64, 17_756), clock.elapsedMs(27_756));
    try std.testing.expectEqual(@as(u64, 20_000), clock.noteRetryScheduled(.tls_failed, 30_000));
    try std.testing.expectEqual(@as(u64, 0), clock.noteRetryScheduled(.rate_limited, 31_000));
    try std.testing.expect(!clock.isActive());
    try std.testing.expectEqual(@as(u64, 0), clock.elapsedMs(32_000));

    clock.noteConnectStart(40_000);
    try std.testing.expectEqual(@as(u64, 3_500), clock.noteRetryScheduled(.dns_failed, 43_500));
    try std.testing.expectEqual(@as(u64, 0), clock.noteRetryScheduled(.overloaded, 44_000));
    try std.testing.expect(!clock.isActive());

    clock.noteConnectStart(50_000);
    try std.testing.expectEqual(@as(u64, 2_000), clock.noteRetryScheduled(.tls_failed, 52_000));
    try std.testing.expectEqual(@as(u64, 0), clock.noteRetryScheduled(.server_error, 53_000));
    try std.testing.expect(!clock.isActive());

    clock.noteConnectStart(60_000);
    try std.testing.expectEqual(@as(u64, 4_000), clock.noteRetryScheduled(.connection_failed, 64_000));
    try std.testing.expectEqual(@as(u64, 0), clock.noteRetryScheduled(.head_timeout, 65_000));
    try std.testing.expect(!clock.isActive());

    clock.noteConnectStart(70_000);
    try std.testing.expectEqual(@as(u64, 0), clock.noteRetryScheduled(.stream_interrupted, 78_000));
    try std.testing.expect(clock.isActive());
    try std.testing.expectEqual(@as(u64, 2_500), clock.elapsedMs(80_500));
    clock.clear();
    try std.testing.expect(!clock.isActive());
    try std.testing.expectEqual(@as(u64, 0), clock.elapsedMs(85_000));
}

test "RequestAbortRegistry recordWaitRetryScheduled clears prior outage on head_timeout and aligns return value with wait_notice" {
    const a = std.testing.allocator;
    const Clock = struct {
        var now: std.atomic.Value(u64) = std.atomic.Value(u64).init(1_000);
        fn read() u64 {
            return now.load(.acquire);
        }
        fn set(ms: u64) void {
            now.store(ms, .release);
        }
    };
    const Recorder = struct {
        mutex: sync.Mutex = .{},
        events: std.ArrayList(WaitNotice) = .empty,
        alloc: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.events.deinit(self.alloc);
        }

        fn emit(raw: *anyopaque, notice: WaitNotice) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mutex.lock();
            defer self.mutex.unlock();
            self.events.append(self.alloc, notice) catch {};
        }
    };

    var registry = RequestAbortRegistry{};
    defer registry.deinit(a);
    registry.awake_clock_ms = Clock.read;

    var rec = Recorder{ .alloc = a };
    defer rec.deinit();
    var watch_key: u8 = 0;

    Clock.set(10_000);
    try registry.beginWaitWatch(a, @ptrCast(&watch_key), .{ .ctx = @ptrCast(&rec), .emit_fn = Recorder.emit }, true);
    Clock.set(27_000);
    try std.testing.expectEqual(@as(?u64, 17_000), registry.recordWaitRetryScheduled(@ptrCast(&watch_key), .connection_failed, 2, 10, 1_000, false));
    registry.flushWaitDispatchForTest();
    Clock.set(28_000);
    try std.testing.expectEqual(@as(?u64, 18_000), registry.recordWaitRetryAttemptStart(@ptrCast(&watch_key), 2, 10));
    registry.flushWaitDispatchForTest();
    Clock.set(60_000);
    try std.testing.expectEqual(@as(?u64, 0), registry.recordWaitRetryScheduled(@ptrCast(&watch_key), .head_timeout, 3, 3, 1_000, false));
    registry.flushWaitDispatchForTest();
    Clock.set(61_000);
    try std.testing.expectEqual(@as(?u64, 0), registry.recordWaitRetryAttemptStart(@ptrCast(&watch_key), 3, 3));
    registry.flushWaitDispatchForTest();
    Clock.set(62_000);
    registry.noteWaitHeadAccepted(@ptrCast(&watch_key));
    registry.endWaitWatch(@ptrCast(&watch_key));

    rec.mutex.lock();
    defer rec.mutex.unlock();
    var saw_17k = false;
    var saw_18k = false;
    var saw_false_recovery = false;
    for (rec.events.items) |ev| {
        if (ev.active and ev.kind == .@"unreachable" and ev.outage_elapsed_ms == 17_000) saw_17k = true;
        if (ev.active and ev.kind == .@"unreachable" and ev.outage_elapsed_ms == 18_000) saw_18k = true;
        if (!ev.active and ev.leave_recovery_note) saw_false_recovery = true;
    }
    try std.testing.expect(saw_17k);
    try std.testing.expect(saw_18k);
    try std.testing.expect(!saw_false_recovery);
}
