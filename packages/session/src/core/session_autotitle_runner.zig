const std = @import("std");
const sync = @import("platform").sync;
const platform_thread = @import("platform").thread;
const ai = @import("metacodes-ai");
const base = @import("metacodes-base");
const coding = @import("metacodes-coding");
const kernel = @import("metacodes-kernel");
const agent_session = @import("agent_session.zig");

const AbortSignal = base.util.abort.AbortSignal;
const log = base.util.log;
const util_time = base.util.time;
const provider_mod = ai.api.provider;
const provider_factory = ai.api.provider_factory;
const types = ai.types;
const session_autotitle = coding.core.session_autotitle;
const session_query = coding.core.session_query;
const transcript = coding.core.transcript;
const file_config = coding.core.file_config;
const request_gate_mod = coding.core.request_gate;
const agent_loop = coding.core.agent_loop;
const SessionId = kernel.session_id.SessionId;

pub const UsageSummary = struct {
    input_tokens: u64,
    output_tokens: u64,
    cost_usd: f64,
};

pub const TitleUpdate = struct {
    session_id: SessionId,
    title: []u8,
    display_label: []u8,
    title_source: session_query.TitleSource,
    revision: u64,
    usage: ?UsageSummary = null,

    pub fn deinit(self: TitleUpdate, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
        allocator.free(self.display_label);
    }
};

pub const UpdateSink = struct {
    ctx: *anyopaque,
    notifyFn: *const fn (ctx: *anyopaque, update: *const TitleUpdate) void,
};

pub const TestHook = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque) void,

    pub fn call(self: TestHook) void {
        self.runFn(self.ctx);
    }
};

pub const StartOptions = struct {
    is_headless: bool = false,
    timeout_ms: u64 = session_autotitle.DEFAULT_TIMEOUT_MS,
    stream_idle_timeout_ms: u64 = session_autotitle.DEFAULT_STREAM_IDLE_TIMEOUT_MS,
    tty_skip_model_override: ?bool = null,
    explicit_auto_title_override: ?bool = null,
    resolved_enabled: ?bool = null,
    request_gate: ?request_gate_mod.Gate = null,
    update_sink: ?UpdateSink = null,
};

pub const TestStartOptions = struct {
    base: StartOptions = .{},
    before_connect_hook: ?TestHook = null,
    before_provider_deinit_hook: ?TestHook = null,
    pre_aborted_for_test: bool = false,
};

pub const RenameOutcome = struct {
    title: []u8,
    custom_title: []u8,
    auto_title: []u8,
    display_label: []u8,
    title_source: session_query.TitleSource,
    revision: u64,

    pub fn deinit(self: RenameOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
        allocator.free(self.custom_title);
        allocator.free(self.auto_title);
        allocator.free(self.display_label);
    }
};

const WorkerJob = struct {
    runner: *AutoTitleRunner,
    session: *agent_session.AgentSession,
    writer: *transcript.Writer,
    session_id: SessionId,
    owned_provider: ?provider_factory.OwnedProvider,
    model_owned: []u8,
    user_prompt: []u8,
    timeout_ms: u64,
    update_sink: ?UpdateSink,
    before_connect_hook: ?TestHook,
    before_provider_deinit_hook: ?TestHook,

    fn deinit(self: *WorkerJob, allocator: std.mem.Allocator) void {
        if (self.owned_provider) |*p| p.deinit();
        allocator.free(self.model_owned);
        allocator.free(self.user_prompt);
        allocator.destroy(self);
    }
};

const WatchdogArgs = struct {
    runner: *AutoTitleRunner,
    timeout_ms: u64,
};

pub const AutoTitleRunner = struct {
    allocator: std.mem.Allocator,
    mutex: sync.Mutex = .{},
    watchdog_cond: sync.Condition = .{},
    attempted: bool = false,
    worker_done: bool = false,
    abort: AbortSignal = AbortSignal.init(),
    external_abort: AbortSignal = AbortSignal.init(),
    active_provider: ?provider_mod.Provider = null,
    worker_thread: ?std.Thread = null,

    sink_mutex: sync.Mutex = .{},
    pending_title_mutex: sync.Mutex = .{},
    title_revision: u64 = 0,
    published_title_revision: u64 = 0,
    pending_update: ?TitleUpdate = null,

    pub fn init(allocator: std.mem.Allocator) AutoTitleRunner {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *AutoTitleRunner) void {
        self.stopAndJoin();
        self.pending_title_mutex.lock();
        const pending = self.pending_update;
        self.pending_update = null;
        self.pending_title_mutex.unlock();
        if (pending) |u| u.deinit(self.allocator);
    }

    pub fn isAttempted(self: *AutoTitleRunner) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.attempted;
    }

    pub fn cancel(self: *AutoTitleRunner) void {
        self.mutex.lock();
        self.attempted = true;
        self.external_abort.abort(.user_interrupt);
        self.abort.abort(.user_interrupt);
        if (self.active_provider) |p| p.cancel(&self.abort);
        self.watchdog_cond.broadcast();
        self.mutex.unlock();
    }

    pub fn stopAndJoin(self: *AutoTitleRunner) void {
        self.mutex.lock();
        self.attempted = true;
        self.external_abort.abort(.user_interrupt);
        self.abort.abort(.user_interrupt);
        if (self.active_provider) |p| p.cancel(&self.abort);
        self.watchdog_cond.broadcast();
        const thread = self.worker_thread;
        self.worker_thread = null;
        self.mutex.unlock();
        if (thread) |t| t.join();
    }

    pub fn waitIdle(self: *AutoTitleRunner) void {
        self.mutex.lock();
        const thread = self.worker_thread;
        self.worker_thread = null;
        self.mutex.unlock();
        if (thread) |t| t.join();
    }

    pub fn takePendingUpdate(self: *AutoTitleRunner) ?TitleUpdate {
        self.pending_title_mutex.lock();
        defer self.pending_title_mutex.unlock();
        const out = self.pending_update;
        self.pending_update = null;
        return out;
    }

    fn computeSessionDisplayLabel(
        allocator: std.mem.Allocator,
        session_dir: []const u8,
        session_id: SessionId,
        fallback_text: []const u8,
    ) error{OutOfMemory}![]u8 {
        if (std.fs.path.dirname(session_dir)) |project_dir| {
            const entries = try transcript.listSessionsInProjectDir(project_dir, allocator);
            defer transcript.freeSessionList(entries, allocator);
            const sid_slice = session_id.asSlice();
            var active_archived = false;
            for (entries) |entry| {
                if (std.mem.eql(u8, entry.id, sid_slice)) {
                    active_archived = entry.archived;
                    break;
                }
            }
            const labels = try session_query.computeDisplayLabels(allocator, entries, active_archived, null);
            defer session_query.freeDisplayLabels(allocator, labels);
            for (labels) |label| {
                if (std.mem.eql(u8, entries[label.entry_index].id, sid_slice)) {
                    return allocator.dupe(u8, label.display_label);
                }
            }
        }
        return allocator.dupe(u8, fallback_text);
    }

    pub fn renameActive(
        self: *AutoTitleRunner,
        writer: *transcript.Writer,
        session_id: SessionId,
        custom_title: []const u8,
    ) (transcript.MetaMutationError || error{OutOfMemory})!RenameOutcome {
        try transcript.validateCustomTitle(custom_title);
        self.cancel();

        const titles = try writer.renameAndReadTitles(self.allocator, custom_title);
        defer titles.deinit(self.allocator);
        const eff = session_query.effectiveTitle(titles.custom_title, titles.auto_title, titles.title_guess);
        const computed_label = try computeSessionDisplayLabel(self.allocator, writer.dir, session_id, eff.text);
        defer self.allocator.free(computed_label);

        const out_title = try self.allocator.dupe(u8, eff.text);
        errdefer self.allocator.free(out_title);
        const out_custom = try self.allocator.dupe(u8, titles.custom_title);
        errdefer self.allocator.free(out_custom);
        const out_auto = try self.allocator.dupe(u8, titles.auto_title);
        errdefer self.allocator.free(out_auto);
        const out_label = try self.allocator.dupe(u8, computed_label);
        errdefer self.allocator.free(out_label);

        const ev_title = try self.allocator.dupe(u8, eff.text);
        errdefer self.allocator.free(ev_title);
        const ev_label = try self.allocator.dupe(u8, computed_label);
        errdefer self.allocator.free(ev_label);

        var replaced: ?TitleUpdate = null;
        var published = false;
        var rev: u64 = 0;
        {
            self.sink_mutex.lock();
            defer self.sink_mutex.unlock();
            self.pending_title_mutex.lock();
            self.title_revision += 1;
            rev = self.title_revision;
            if (rev > self.published_title_revision) {
                self.published_title_revision = rev;
                replaced = self.pending_update;
                self.pending_update = .{
                    .session_id = session_id,
                    .title = ev_title,
                    .display_label = ev_label,
                    .title_source = eff.source,
                    .revision = rev,
                    .usage = null,
                };
                published = true;
            }
            self.pending_title_mutex.unlock();
        }
        if (!published) {
            self.allocator.free(ev_title);
            self.allocator.free(ev_label);
        }

        if (replaced) |old| old.deinit(self.allocator);
        return .{
            .title = out_title,
            .custom_title = out_custom,
            .auto_title = out_auto,
            .display_label = out_label,
            .title_source = eff.source,
            .revision = rev,
        };
    }

    pub fn maybeStartAfterRun(
        self: *AutoTitleRunner,
        session: *agent_session.AgentSession,
        writer: ?*transcript.Writer,
        stop_reason: agent_loop.StopReason,
        opts: StartOptions,
    ) bool {
        return self.maybeStartAfterRunForTest(session, writer, stop_reason, .{ .base = opts });
    }

    pub fn maybeStartAfterRunForTest(
        self: *AutoTitleRunner,
        session: *agent_session.AgentSession,
        writer: ?*transcript.Writer,
        stop_reason: agent_loop.StopReason,
        opts: TestStartOptions,
    ) bool {
        return self.startAfterRunImpl(session, writer, stop_reason, opts) catch |err| {
            log.debug("autotitle", "start skipped/failed: {s}", .{@errorName(err)});
            return false;
        };
    }

    fn startAfterRunImpl(
        self: *AutoTitleRunner,
        session: *agent_session.AgentSession,
        writer: ?*transcript.Writer,
        stop_reason: agent_loop.StopReason,
        test_opts: TestStartOptions,
    ) !bool {
        const opts = test_opts.base;
        if (stop_reason != .end_turn) return false;
        const active_writer = writer orelse return false;

        const enabled = opts.resolved_enabled orelse self.resolveEnabledNow(session, opts);
        if (!enabled) return false;

        self.mutex.lock();
        if (self.attempted or self.worker_thread != null) {
            self.mutex.unlock();
            return false;
        }
        self.mutex.unlock();

        if (active_writer.hasExistingTitle()) {
            self.markAttempted();
            return false;
        }

        const selection = (try session.selectAutoTitleProfileOwned(self.allocator)) orelse {
            self.markAttempted();
            return false;
        };
        errdefer selection.deinit(self.allocator);

        if (!session.canAffordAutoTitle(selection.model, opts.request_gate)) {
            selection.deinit(self.allocator);
            log.debug("autotitle", "skipped: cost budget exhausted or tight", .{});
            self.markAttempted();
            return false;
        }

        var lease = try session.snapshotCommittedForRunMeasurement();
        defer lease.deinit();
        const messages = lease.conversation.messages.items;

        const user_excerpt = (try transcript.firstUserPromptExcerpt(self.allocator, messages, session_autotitle.MAX_USER_EXCERPT_BYTES)) orelse {
            selection.deinit(self.allocator);
            return false;
        };
        defer self.allocator.free(user_excerpt);
        const assistant_excerpt = (try transcript.firstAssistantTextExcerpt(self.allocator, messages, session_autotitle.MAX_ASSISTANT_EXCERPT_BYTES)) orelse {
            selection.deinit(self.allocator);
            return false;
        };
        defer self.allocator.free(assistant_excerpt);

        const user_prompt = try session_autotitle.buildUserPrompt(self.allocator, user_excerpt, assistant_excerpt);
        errdefer self.allocator.free(user_prompt);

        var owned_provider = try session.makeAutoTitleProvider(
            self.allocator,
            .{
                .model = selection.model,
                .reasoning_effort = selection.reasoning_effort,
                .max_tokens_override = selection.max_tokens_override,
                .transport = selection.transport,
            },
            opts.stream_idle_timeout_ms,
        );
        errdefer owned_provider.deinit();

        const job = try self.allocator.create(WorkerJob);
        job.* = .{
            .runner = self,
            .session = session,
            .writer = active_writer,
            .session_id = session.session_id,
            .owned_provider = owned_provider,
            .model_owned = selection.model,
            .user_prompt = user_prompt,
            .timeout_ms = opts.timeout_ms,
            .update_sink = opts.update_sink,
            .before_connect_hook = test_opts.before_connect_hook,
            .before_provider_deinit_hook = test_opts.before_provider_deinit_hook,
        };

        self.mutex.lock();
        if (self.attempted or self.worker_thread != null) {
            self.mutex.unlock();
            job.deinit(self.allocator);
            return false;
        }
        self.attempted = true;
        self.worker_done = false;
        self.abort.reset();
        self.external_abort.reset();
        if (test_opts.pre_aborted_for_test) {
            self.external_abort.abort(.user_interrupt);
            self.abort.abort(.user_interrupt);
        }
        const thread = platform_thread.spawn(.io_worker, workerMain, .{job}) catch {
            self.worker_done = true;
            self.mutex.unlock();
            job.deinit(self.allocator);
            return false;
        };
        self.worker_thread = thread;
        self.mutex.unlock();
        return true;
    }

    fn resolveEnabledNow(self: *AutoTitleRunner, session: *agent_session.AgentSession, opts: StartOptions) bool {
        const tty_skip = opts.tty_skip_model_override orelse file_config.isTtySkipModelEnv();
        const explicit_override = opts.explicit_auto_title_override orelse session.auto_title_override;
        const env_override = file_config.autoTitleEnvOverride();
        var config_auto_title: ?bool = null;
        if (session.workspace.state_root.len > 0) {
            const cfg = file_config.loadFromHome(self.allocator, session.workspace.state_root) catch file_config.FileConfig{};
            defer cfg.deinit(self.allocator);
            config_auto_title = cfg.auto_title;
        }
        return session_autotitle.resolveEnabled(.{
            .persist_transcript = true,
            .is_headless = opts.is_headless,
            .agent_depth = session.agent_depth,
            .is_teammate = session.isTeammateSession(),
            .tty_skip_model = tty_skip,
            .explicit_override = explicit_override,
            .env_override = env_override,
            .config_auto_title = config_auto_title,
        });
    }

    fn markAttempted(self: *AutoTitleRunner) void {
        self.mutex.lock();
        self.attempted = true;
        self.mutex.unlock();
    }

    fn watchdogMain(args: WatchdogArgs) void {
        const self = args.runner;
        const start_ms = util_time.nowMs();
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.worker_done and !self.abort.isAborted()) {
            const now_ms = util_time.nowMs();
            const elapsed: u64 = if (now_ms > start_ms) @intCast(now_ms - start_ms) else 0;
            if (elapsed >= args.timeout_ms) {
                self.abort.abort(.timeout);
                if (self.active_provider) |p| p.cancel(&self.abort);
                return;
            }
            const remaining_ms = args.timeout_ms - elapsed;
            const wait_ns = std.math.mul(u64, remaining_ms, std.time.ns_per_ms) catch std.math.maxInt(u64);
            _ = self.watchdog_cond.timedWait(&self.mutex, wait_ns);
        }
    }

    fn workerMain(job: *WorkerJob) void {
        const self = job.runner;
        defer job.deinit(self.allocator);

        var owned = job.owned_provider.?;
        job.owned_provider = null;

        var watchdog: ?std.Thread = null;
        defer {
            self.mutex.lock();
            self.active_provider = null;
            self.worker_done = true;
            self.watchdog_cond.broadcast();
            self.mutex.unlock();
            if (watchdog) |w| w.join();
            if (job.before_provider_deinit_hook) |hook| hook.call();
            owned.deinit();
        }

        self.mutex.lock();
        if (self.abort.isAborted()) {
            self.mutex.unlock();
            return;
        }
        self.active_provider = owned.provider();
        self.mutex.unlock();

        if (job.timeout_ms > 0) {
            watchdog = platform_thread.spawn(.waiter, watchdogMain, .{WatchdogArgs{
                .runner = self,
                .timeout_ms = job.timeout_ms,
            }}) catch null;
        }

        if (job.before_connect_hook) |hook| hook.call();
        if (self.abort.isAborted()) return;

        const user_blocks = [_]types.ApiContent{.{ .text = job.user_prompt }};
        const api_messages = [_]types.ApiMessage{.{
            .role = .user,
            .content = &user_blocks,
        }};
        var stream = owned.provider().sendStream(
            &api_messages,
            session_autotitle.SYSTEM_PROMPT,
            null,
            &self.abort,
            job.model_owned,
            null,
            "",
        ) catch |err| {
            log.debug("autotitle", "stream request failed: {s}", .{@errorName(err)});
            return;
        };
        defer stream.deinit();

        var acc: session_autotitle.StreamAccumulator = .{};
        var saw_usage = false;
        var input_tokens: u64 = 0;
        var output_tokens: u64 = 0;
        var cache_read_tokens: u64 = 0;
        var cache_creation_tokens: u64 = 0;
        var early_stopped = false;
        var read_failed = false;

        while (true) {
            const maybe_ev = stream.next() catch |err| {
                if (!early_stopped) {
                    log.debug("autotitle", "stream read failed: {s}", .{@errorName(err)});
                    read_failed = true;
                }
                break;
            };
            const ev = maybe_ev orelse break;
            switch (ev) {
                .text => |chunk| {
                    defer self.allocator.free(chunk);
                    if (acc.pushTextDelta(chunk)) {
                        early_stopped = true;
                        self.abort.abort(.user_interrupt);
                        owned.provider().cancel(&self.abort);
                        break;
                    }
                },
                .thinking => |chunk| self.allocator.free(chunk),
                .reasoning_item => |chunk| self.allocator.free(chunk),
                .web_search_query => |chunk| self.allocator.free(chunk),
                .web_search_result => |res| {
                    self.allocator.free(res.ui_text);
                    self.allocator.free(res.content_json);
                },
                .tool_use_start => |tu| {
                    self.allocator.free(tu.id);
                    self.allocator.free(tu.name);
                    self.allocator.free(tu.input_json);
                },
                .usage => |u| {
                    saw_usage = true;
                    input_tokens = u.input_tokens;
                    output_tokens = u.output_tokens;
                    cache_read_tokens = u.cache_read_input_tokens;
                    cache_creation_tokens = u.cache_creation_input_tokens;
                },
                .done => break,
            }
        }

        if (self.external_abort.isAborted()) return;
        if (!early_stopped and self.abort.isAborted()) return;

        if (!saw_usage) {
            const est = session_autotitle.estimateFallbackUsageTokens(job.user_prompt.len, acc.text().len);
            input_tokens = est.input_tokens;
            output_tokens = est.output_tokens;
        }
        const cost_usd = session_autotitle.computeActualCostUsd(
            job.model_owned,
            input_tokens,
            output_tokens,
            cache_read_tokens,
            cache_creation_tokens,
        );
        job.session.recordSideChannelCost(cost_usd, input_tokens, output_tokens);
        log.info("autotitle", "channel=auto_title model={s} in={d} out={d} cost_usd={d:.6}", .{
            job.model_owned,
            input_tokens,
            output_tokens,
            cost_usd,
        });

        if (!early_stopped) {
            const stop = stream.stopReason();
            if (read_failed or !session_autotitle.adoptsTitleStop(stop)) {
                log.debug("autotitle", "title discarded: stop_reason={s} read_failed={}", .{ @tagName(stop), read_failed });
                return;
            }
        }

        const sanitized = (session_autotitle.sanitizeAutoTitle(self.allocator, acc.text()) catch return) orelse return;
        defer self.allocator.free(sanitized);

        const written = job.writer.writeAutoTitleIfUnaborted(sanitized, &self.external_abort) catch |err| {
            log.debug("autotitle", "meta write skipped/failed: {s}", .{@errorName(err)});
            return;
        };
        if (!written) return;

        const computed_label = computeSessionDisplayLabel(self.allocator, job.writer.dir, job.session_id, sanitized) catch return;
        defer self.allocator.free(computed_label);

        const ev_title = self.allocator.dupe(u8, sanitized) catch return;
        const ev_label = self.allocator.dupe(u8, computed_label) catch {
            self.allocator.free(ev_title);
            return;
        };
        const usage = UsageSummary{
            .input_tokens = input_tokens,
            .output_tokens = output_tokens,
            .cost_usd = cost_usd,
        };

        var sink_copy: ?TitleUpdate = null;
        if (job.update_sink != null) {
            const t2 = self.allocator.dupe(u8, sanitized) catch null;
            const l2 = self.allocator.dupe(u8, computed_label) catch null;
            if (t2 != null and l2 != null) {
                sink_copy = .{
                    .session_id = job.session_id,
                    .title = t2.?,
                    .display_label = l2.?,
                    .title_source = .auto,
                    .revision = 0,
                    .usage = usage,
                };
            } else {
                if (t2) |p| self.allocator.free(p);
                if (l2) |p| self.allocator.free(p);
            }
        }
        defer if (sink_copy) |u| u.deinit(self.allocator);

        var published = false;
        var replaced: ?TitleUpdate = null;
        {
            self.sink_mutex.lock();
            defer self.sink_mutex.unlock();

            self.pending_title_mutex.lock();
            if (!self.external_abort.isAborted()) {
                self.title_revision += 1;
                const rev = self.title_revision;
                if (rev > self.published_title_revision) {
                    self.published_title_revision = rev;
                    replaced = self.pending_update;
                    self.pending_update = .{
                        .session_id = job.session_id,
                        .title = ev_title,
                        .display_label = ev_label,
                        .title_source = .auto,
                        .revision = rev,
                        .usage = usage,
                    };
                    if (sink_copy) |*u| u.revision = rev;
                    published = true;
                }
            }
            self.pending_title_mutex.unlock();

            if (published) {
                if (job.update_sink) |sink| {
                    if (sink_copy) |*u| sink.notifyFn(sink.ctx, u);
                }
            }
        }

        if (!published) {
            self.allocator.free(ev_title);
            self.allocator.free(ev_label);
            return;
        }
        if (replaced) |old| old.deinit(self.allocator);
    }
};

const testing = std.testing;

test "S1-v2: concurrent cancel during worker provider teardown never touches freed handle" {
    const FakeProvider = struct {
        freed: std.atomic.Value(bool) = .init(false),
        cancels: std.atomic.Value(usize) = .init(0),

        fn modelFn(_: *anyopaque) []const u8 {
            return "fake";
        }
        fn sendStreamFn(_: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const ai.json.ToolDefinition, _: ?*const AbortSignal, _: ?[]const u8, _: ?ai.json.ToolChoice, _: []const u8) anyerror!provider_mod.StreamHandle {
            return error.Unavailable;
        }
        fn sendStreamRetryFn(_: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const ai.json.ToolDefinition, _: ?*const AbortSignal, _: ?[]const u8, _: ?ai.json.ToolChoice, _: u32, _: u64, _: ?provider_mod.RetryReporter, _: []const u8) anyerror!provider_mod.StreamHandle {
            return error.Unavailable;
        }
        fn sendFn(_: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const ai.json.ToolDefinition, _: ?[]const u8) anyerror!provider_mod.ApiResponse {
            return error.Unavailable;
        }
        fn cancelFn(ctx: *anyopaque, _: *const AbortSignal) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(!self.freed.load(.acquire));
            _ = self.cancels.fetchAdd(1, .acq_rel);
        }
        fn maxTokensFn(_: *anyopaque) u32 {
            return 64;
        }
        fn maxInputTokensFn(_: *anyopaque) u32 {
            return 1000;
        }
        fn reasoningEffortFn(_: *anyopaque) ?types.ReasoningEffort {
            return .none;
        }
        fn supportsFn(_: *anyopaque, _: provider_mod.Capability) bool {
            return false;
        }
        fn provider(self: *@This()) provider_mod.Provider {
            return .{
                .ctx = @ptrCast(self),
                .modelFn = modelFn,
                .sendStreamFn = sendStreamFn,
                .sendStreamRetryFn = sendStreamRetryFn,
                .sendFn = sendFn,
                .cancelFn = cancelFn,
                .maxTokensFn = maxTokensFn,
                .maxInputTokensFn = maxInputTokensFn,
                .reasoningEffortFn = reasoningEffortFn,
                .supportsFn = supportsFn,
            };
        }
    };

    const Shared = struct {
        runner: *AutoTitleRunner,
        fake: *FakeProvider,
        registered: std.atomic.Value(bool) = .init(false),
        go: std.atomic.Value(bool) = .init(false),
    };

    var runner = AutoTitleRunner.init(testing.allocator);
    defer runner.deinit();

    var fake = FakeProvider{};
    var shared = Shared{ .runner = &runner, .fake = &fake };

    const worker = try platform_thread.spawn(.waiter, struct {
        fn run(s: *Shared) void {
            s.runner.mutex.lock();
            s.runner.active_provider = s.fake.provider();
            s.runner.mutex.unlock();
            s.registered.store(true, .release);
            while (!s.go.load(.acquire)) std.atomic.spinLoopHint();

            s.runner.mutex.lock();
            s.runner.active_provider = null;
            s.runner.worker_done = true;
            s.runner.watchdog_cond.broadcast();
            s.runner.mutex.unlock();

            s.fake.freed.store(true, .release);
        }
    }.run, .{&shared});

    while (!shared.registered.load(.acquire)) std.atomic.spinLoopHint();
    shared.go.store(true, .release);
    for (0..200) |_| runner.cancel();
    worker.join();
    try testing.expect(fake.freed.load(.acquire));
}
