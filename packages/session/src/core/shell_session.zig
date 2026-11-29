//! A stable, heap-owned session for engines driven by a host callback.
//! Configure the engine and its transport before starting the driver. Stop
//! every transport using the journal or inbox before destroying this shell.
const std = @import("std");
const abort = @import("metacodes-base").util.abort;
const SessionId = @import("metacodes-kernel").session_id.SessionId;
const EventJournal = @import("metacodes-coding").core.event_journal.EventJournal;
const SubmissionQueue = @import("shell_inbox.zig").SubmissionQueue;

/// 一个 session 的运行时宿主单元。堆分配,registry 持 *ShellSession。
pub const ShellSession = struct {
    id: SessionId,
    allocator: std.mem.Allocator,
    journal: EventJournal,
    inbox: SubmissionQueue, // 客户端消息(text + 可选 model/permission_mode);driver 线程消费

    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// **生成期标志**(driver 维护:一轮 agent_loop.run 期间 true,空闲 false)。transport 的
    /// SessionView.generating 指它:`/interrupt` 只在生成期打 abort(空闲期误打会让下一条消息被
    /// already-aborted 信号即刻吞掉——PM review S1)。单/多 session daemon 共用此门。
    generating: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    driver_ctx: *anyopaque,
    driver_fn: *const fn (host: *ShellSession, ctx: *anyopaque) void,
    ctx_deinit_fn: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator) void = null,
    /// **run-abort 句柄**:requestStop 调它中断 driver in-flight IO(真=app.abort.abort(reason))。
    /// null=cooperative driver(仅靠 stop_flag poll,如测试 echo)。
    abort_fn: ?*const fn (ctx: *anyopaque, reason: abort.Reason) void = null,

    pub fn create(
        allocator: std.mem.Allocator,
        id: SessionId,
        driver_ctx: *anyopaque,
        driver_fn: *const fn (host: *ShellSession, ctx: *anyopaque) void,
        ctx_deinit_fn: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator) void,
        abort_fn: ?*const fn (ctx: *anyopaque, reason: abort.Reason) void,
    ) !*ShellSession {
        const self = try allocator.create(ShellSession);
        self.* = .{
            .id = id,
            .allocator = allocator,
            .journal = EventJournal.init(allocator),
            .inbox = SubmissionQueue.init(allocator),
            .driver_ctx = driver_ctx,
            .driver_fn = driver_fn,
            .ctx_deinit_fn = ctx_deinit_fn,
            .abort_fn = abort_fn,
        };
        return self;
    }

    pub fn start(self: *ShellSession) !void {
        self.thread = try @import("platform").thread.spawn(.full, driverTrampoline, .{self});
    }

    fn driverTrampoline(self: *ShellSession) void {
        self.driver_fn(self, self.driver_ctx);
    }

    /// host 停止:**先中断 in-flight run**(abort_fn,让阻塞的网络 IO 立即返回)→ stop_flag(cooperative
    /// driver poll 退出)→ close journal(唤醒未来附着的 SSE/UDS waitSince)。幂等
    /// (AbortSignal.abort 幂等 cmpxchg;journal.close 幂等;store 幂等)。
    pub fn requestStop(self: *ShellSession) void {
        if (self.abort_fn) |f| f(self.driver_ctx, .user_ctrl_c);
        self.stop_flag.store(true, .seq_cst);
        self.journal.close();
    }

    /// Stop the driver and wait for it, leaving the journal open (#254): the
    /// multi-session daemon's per-session destroy appends the driver's last
    /// events and `session_lifecycle.closed` before it closes the journal, so
    /// an attached client sees the run end and then the session close.
    /// Bounded by `abort_fn` (it interrupts an in-flight run). Idempotent.
    pub fn stopDriver(self: *ShellSession) void {
        self.signalStop();
        self.join();
    }

    /// `stopDriver` without the join: interrupt the run and ask the driver to
    /// exit. Lets a shutdown wind every driver down at once before joining
    /// them one by one. Idempotent.
    pub fn signalStop(self: *ShellSession) void {
        if (self.abort_fn) |f| f(self.driver_ctx, .user_ctrl_c);
        self.stop_flag.store(true, .seq_cst);
    }

    pub fn stopRequested(self: *const ShellSession) bool {
        return self.stop_flag.load(.seq_cst);
    }

    fn join(self: *ShellSession) void {
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    /// 全清(锁外调):requestStop(中断 driver + 唤醒附着者)→ join driver(退出后不再碰 journal/inbox)
    /// → ctx_deinit + deinit journal/inbox + free。The caller guarantees that no
    /// transport thread still points at this host: the single-session `serve`
    /// stops its transport first; the multi-session daemon calls this only
    /// once the session's last lease is released (serve_multi.zig, #254).
    pub fn destroy(self: *ShellSession) void {
        self.requestStop();
        self.join();
        if (self.ctx_deinit_fn) |f| f(self.driver_ctx, self.allocator);
        self.journal.deinit();
        self.inbox.deinit();
        const alloc = self.allocator;
        alloc.destroy(self);
    }
};
