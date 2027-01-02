//! Headless 模式：`-p "prompt"` / stdin pipe → 跑单次 agent_loop 后退出。
//!
//! 与 REPL 的区别：
//! - 不进交互循环，不开 raw mode / statusline / progress / history。
//! - 流式输出走静默 writer（不把 ANSI / tool 注解打到 stdout）；
//!   运行结束后从 conversation 提取最后一条 assistant 的文本，干净地打到 stdout。
//! - `--json`：改为 NDJSON 事件流（每行一个 JSON），便于 CI/脚本消费。
//!
//! 退出码：end_turn / max_turns / budget / tool_loop → 0；
//! api_error / tool_error / aborted / max_tokens_exhausted → 1；评测预算停下的 budget → 1。tool_loop 保留在
//! result.stop_reason 供上游区分，但它和其它受控软停一样不把已有产出判成进程失败。
//! 不带 `--json` 时，失败原因写 stderr（`stopNotice`），stdout 只放模型文本。

const std = @import("std");
const pfs = @import("metacodes-internal").platform.fs;
const platform_paths = @import("metacodes-internal").platform.paths;
const app_mod = @import("app.zig");
const agent_loop = @import("metacodes-internal").core.agent_loop;
const delivery_cadence_mod = @import("metacodes-internal").core.delivery_cadence;
const check_gate_mod = @import("metacodes-internal").core.check_gate;
const isolated_verifier_mod = @import("metacodes-internal").core.isolated_verifier;
const learning_turn_mod = @import("metacodes-internal").core.learning_turn;
const learning_end_of_run_mod = @import("metacodes-internal").core.learning_end_of_run;
const test_integrity_mod = @import("metacodes-internal").core.test_integrity;
const stall_gate_mod = @import("metacodes-internal").core.stall_gate;
const output_semantics = @import("metacodes-internal").core.output_semantics;
const McpUnavailable = @import("metacodes-internal").core.mcp_session.McpUnavailable;
const evaluation_backend_mod = @import("metacodes-internal").core.evaluation_backend;
const permission_mod = @import("metacodes-internal").permission_root;
const project_activation = @import("metacodes-internal").core.project_rule_activation;
const lean_trigger = @import("metacodes-internal").formal.lean_trigger;
const platform_signal = @import("metacodes-internal").platform.signal;
const platform_sync = @import("metacodes-internal").platform.sync;
const platform_thread = @import("metacodes-internal").platform.thread;
const util_time = @import("metacodes-internal").util.time;
const run_journal = @import("metacodes-internal").core.tool_observation_journal;
const self_evolution_mod = @import("metacodes-internal").core.self_evolution;
const request_gate_mod = @import("metacodes-internal").core.request_gate;
const tee_backend_mod = @import("metacodes-internal").core.tee_backend;
const tool_context_mod = @import("metacodes-internal").tools.context;
const ui_backend_mod = @import("metacodes-internal").core.protocol.ui_backend;
const writer_backend = @import("metacodes-internal").core.writer_backend;
const stream_json_mod = @import("stream_json_backend.zig");
const sandbox_exec = @import("metacodes-internal").sandbox.exec;
const util_json = @import("metacodes-internal").util.json;

/// A headless invocation must not wait forever on a child that never exits.
pub const HEADLESS_JOB_WAIT_TIMEOUT_MS: u64 = 30 * 60 * 1000;

/// Headless callers can make tool availability part of their frozen runtime
/// contract with `--disallowed-tools`. The ordinary permission settings still
/// enforce every rule at dispatch; this narrower ceiling additionally removes
/// exact bare tool names from the provider schema so the model cannot spend a
/// turn proposing an action the host has already forbidden.
///
/// Parameterized permission rules such as `Bash(git push *)` are intentionally
/// not treated as name bans: hiding all of Bash would be stronger than the
/// caller requested. They remain enforced by the normal permission pipeline.
const HeadlessToolPolicy = struct {
    disallowed_rules: []const u8,
    parent: ?tool_context_mod.ToolExecutionPolicy = null,

    fn executionPolicy(self: *const HeadlessToolPolicy) tool_context_mod.ToolExecutionPolicy {
        return .{
            .ctx = @ptrCast(self),
            .allowsToolFn = allowsToolAdapter,
            .allowsInvocationFn = allowsInvocationAdapter,
        };
    }

    fn deniesExactName(self: *const HeadlessToolPolicy, name: []const u8) bool {
        if (std.mem.eql(u8, name, "ScheduleWakeup")) return true;
        var it = std.mem.tokenizeScalar(u8, self.disallowed_rules, ',');
        while (it.next()) |raw| {
            const rule = std.mem.trim(u8, raw, " \t\r\n");
            if (rule.len == 0 or std.mem.indexOfScalar(u8, rule, '(') != null) continue;
            if (std.mem.eql(u8, rule, name)) return true;
        }
        return false;
    }

    fn allowsToolAdapter(raw: *const anyopaque, name: []const u8) bool {
        const self: *const HeadlessToolPolicy = @ptrCast(@alignCast(raw));
        if (self.deniesExactName(name)) return false;
        return if (self.parent) |parent| parent.allowsTool(name) else true;
    }

    fn allowsInvocationAdapter(raw: *const anyopaque, name: []const u8, arguments_json: []const u8) bool {
        const self: *const HeadlessToolPolicy = @ptrCast(@alignCast(raw));
        if (self.deniesExactName(name)) return false;
        return if (self.parent) |parent| parent.allowsInvocation(name, arguments_json) else true;
    }
};

/// 读 `--image` 路径列表(\x00 分隔),构造 text+images 按序混排的多模态 user 消息。
/// 每图:扩展名 → MIME 白名单(png/jpg/jpeg/gif/webp,复用 Read 工具判定);读取走
/// tools/common.readAllFromFdCapped(单一入口:读错误显式 ReadError,超 3.75MB 上限
/// FileTooLarge——绝不把截断/部分字节当完整图);base64 缓冲直接转移进 image block
/// (无二次 MB 级拷贝)。空路径段/类型不识别/读失败 → 显式错误(绝不静默跳过)。
fn buildImageUserMessage(
    allocator: std.mem.Allocator,
    text: []const u8,
    image_paths_nul: ?[]const u8,
) !@import("metacodes-internal").core.message.Message {
    const msg_mod = @import("metacodes-internal").core.message;
    const read_tool = @import("metacodes-internal").tools.read;
    const common = @import("metacodes-internal").tools.common;
    const types = @import("metacodes-internal").types;

    var blocks: std.ArrayList(msg_mod.Block) = .empty;
    errdefer {
        for (blocks.items) |b| b.deinit(allocator);
        blocks.deinit(allocator);
    }
    if (text.len > 0) try blocks.append(allocator, .{ .text = try allocator.dupe(u8, text) });

    // null = flag 未出现;"" = 用户真传了 `--image ""`,进循环后按空路径报错。
    if (image_paths_nul) |image_paths| {
        var it = std.mem.splitScalar(u8, image_paths, 0);
        while (it.next()) |path| {
            if (path.len == 0) {
                // 空参数(如未设的 shell 变量 `--image "$SHOT"`)静默丢图违背 issue #10 铁律。
                std.debug.print("error: --image: empty path argument\n", .{});
                return error.EmptyImagePath;
            }
            const declared_media_type = read_tool.imageMediaType(path) orelse {
                std.debug.print("error: --image {s}: unsupported image type (png/jpg/jpeg/gif/webp)\n", .{path});
                return error.UnsupportedImageType;
            };
            const fd = switch (pfs.openForReading(path) catch {
                std.debug.print("error: --image {s}: FileNotFound\n", .{path});
                return error.FileNotFound;
            }) {
                .file => |fd| fd,
                .special => |kind| {
                    std.debug.print("error: --image {s}: it is a {s}, not a regular file\n", .{ path, kind.label() });
                    return error.NotRegularFile;
                },
            };
            defer _ = pfs.close(fd);
            const raw = common.readAllFromFdCapped(fd, allocator, read_tool.MAX_IMAGE_BYTES) catch |err| {
                std.debug.print("error: --image {s}: {s}\n", .{ path, @errorName(err) });
                return err;
            };
            defer allocator.free(raw);
            const media_type = types.sniffImageMediaType(raw) orelse {
                const what = try types.describeNonImageContent(allocator, raw);
                defer allocator.free(what);
                std.debug.print(
                    "error: --image {s}: the extension says {s} but the file is not an image: {s}\n",
                    .{ path, types.imageFormatLabel(declared_media_type), what },
                );
                return error.ImageContentMismatch;
            };
            const enc = std.base64.standard.Encoder;
            const b64 = try allocator.alloc(u8, enc.calcSize(raw.len));
            errdefer allocator.free(b64);
            _ = enc.encode(b64, raw);
            const mt_owned = try allocator.dupe(u8, media_type);
            errdefer allocator.free(mt_owned);
            // b64 所有权直接转移进 block(消除此前经 userMessageWithImages 的二次 MB 拷贝)。
            try blocks.append(allocator, .{ .image = .{ .media_type = mt_owned, .data = b64 } });
        }
    }

    if (blocks.items.len == 0) return error.EmptyMessage;
    return .{ .role = .user, .blocks = try blocks.toOwnedSlice(allocator) };
}

fn describeIoFailure(err: anyerror) []const u8 {
    if (err == error.NoSpace) return "not enough disk space; free some space and try again";
    if (err == error.NoParentDir) return "the session directory does not exist";
    if (err == error.MigrationLockBusy) return @import("metacodes-internal").core.session_migrate.moving_elsewhere;
    return @errorName(err);
}

fn saveTurn(app: *app_mod.App) void {
    const unsaved = @import("metacodes-internal").core.transcript.unsavedTurn(app.saveTranscript()) orelse return;
    std.debug.print("warning: {s}\n", .{unsaved});
}

const DeadlineTimer = struct {
    app: *app_mod.App,
    timeout_seconds: ?u64,
    deadline_ms: i64 = 0,
    mutex: platform_sync.Mutex = .{},
    cond: platform_sync.Condition = .{},
    stopped: bool = false,
    thread: ?std.Thread = null,

    fn init(app: *app_mod.App, timeout_seconds: ?u64) DeadlineTimer {
        return .{
            .app = app,
            .timeout_seconds = timeout_seconds,
        };
    }

    fn start(self: *DeadlineTimer) !void {
        const seconds = self.timeout_seconds orelse return;
        const delta_ms = try std.math.mul(u64, seconds, std.time.ms_per_s);
        const delta_i64 = std.math.cast(i64, delta_ms) orelse return error.Overflow;
        self.deadline_ms = try std.math.add(i64, util_time.nowMs(), delta_i64);
        self.thread = try platform_thread.spawn(.waiter, wait, .{self});
    }

    fn stop(self: *DeadlineTimer) void {
        const thread = self.thread orelse return;
        self.thread = null;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.stopped = true;
            self.cond.signal();
        }
        thread.join();
    }

    fn wait(self: *DeadlineTimer) void {
        const max_slice_ms: u64 = 60 * std.time.ms_per_s;
        var fired = false;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            while (!self.stopped) {
                const now = util_time.nowMs();
                if (now >= self.deadline_ms) {
                    fired = true;
                    break;
                }
                const remaining_ms: u64 = @intCast(self.deadline_ms - now);
                const wait_ms: u64 = @min(remaining_ms, max_slice_ms);
                _ = self.cond.timedWait(&self.mutex, wait_ms * std.time.ns_per_ms);
            }
            if (!fired) return;
        }
        self.app.abort.abort(.timeout);
        self.app.cancelInFlightRequest(&self.app.abort);
        if (self.app.agent_jobs) |*jobs| _ = jobs.abortAllRunningForSession(self.app.session_id);
    }
};

fn writeTimeoutNotice(
    timeout_seconds: ?u64,
    abort: *const @import("metacodes-internal").util.abort.AbortSignal,
    write_ctx: ?*anyopaque,
    write_fn: *const fn (ctx: ?*anyopaque, line: []const u8) void,
) void {
    const seconds = timeout_seconds orelse return;
    if (abort.reason() != .timeout) return;
    var line_buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "timed out after {d} s", .{seconds}) catch "timed out";
    write_fn(write_ctx, line);
}

fn emitEarlyTimeout(app: *app_mod.App, allocator: std.mem.Allocator, json_output: bool, stream_json: bool) !void {
    const seconds = app.config.timeout_seconds orelse return;
    if (app.abort.reason() != .timeout) return;
    if (json_output or stream_json) {
        const empty_result: agent_loop.RunResult = .{
            .stop_reason = .aborted,
            .turns = 0,
            .tool_calls = 0,
        };
        try emitJson(allocator, "", "none", &app.file_change_journal, null, app.mcp_unavailable, sandbox_exec.presence(app.sandboxPtr()), seconds, empty_result, &app.usage, app.activeModel());
    }
    writeTimeoutNotice(seconds, &app.abort, null, defaultStderrLine);
}

/// headless 用 WriterBackend null-sink:吞掉 agent_loop 的流式输出（ANSI + tool 注解），
/// 只要最终文本。工具卡事件 no-op,text_chunk/颜色括号全丢弃。
/// 跑单次 prompt。返回进程退出码。
/// `images`:`--image <path>` 的 \x00 分隔路径列表(null=纯文本)。有图时构造一条
/// text+images 按序混排的多模态 user 消息(issue #10);读文件/MIME/大小校验失败或
/// 当前 (provider, model) 不支持图像输入时显式报错退出——绝不静默丢图降级为文本。
/// `model_error_out`: where the Run leaves why the model failed
/// (`agent_loop.Options.model_error_out`), for the caller's next-step line.
pub fn run(
    app: *app_mod.App,
    allocator: std.mem.Allocator,
    prompt: []const u8,
    images: ?[]const u8,
    json_output: bool,
    model_error_out: ?*?@import("metacodes-internal").api.model_error.Detail,
) !u8 {
    if (app.transcript_conflict) |conflict| {
        const session_lock = @import("metacodes-internal").core.session_lock;
        var msg_buf: [session_lock.MAX_CONFLICT_BYTES]u8 = undefined;
        std.debug.print("error: {s}\n", .{session_lock.describeConflict(&msg_buf, conflict)});
        return 1;
    }
    if (app.transcript_format_unsupported) |msg| {
        std.debug.print("error: {s}\n", .{msg});
        return 1;
    }
    if (app.transcript_meta_error) |err| {
        std.debug.print("error: cannot open session {s}: {s}\n", .{ app.session_id.asSlice(), describeIoFailure(err) });
        return 1;
    }
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len == 0 and images == null) {
        std.debug.print("error: empty prompt\n", .{});
        return 1;
    }
    const task_hint_env = try platform_paths.envUtf8(allocator, learning_turn_mod.TASK_HINT_ENV);
    defer if (task_hint_env) |hint| allocator.free(hint);
    const cost_budget_env = try platform_paths.envUtf8(allocator, "METACODES_COST_BUDGET");
    defer if (cost_budget_env) |raw| allocator.free(raw);
    const cost_budget_usd = if (cost_budget_env) |raw| parseCostBudgetUsd(raw) else null;

    // A headless caller owns stdin and cannot answer an interactive permission
    // prompt.  This must be set on the session PermissionContext itself (rather
    // than inferred from isatty) so an .ask decision deterministically denies
    // without printing a prompt or consuming fd 0.  In particular, protected
    // paths still override bypassPermissions, but they cannot corrupt --json
    // stdout while failing closed.
    const previous_no_interactive = enterNonInteractivePermissionBoundary(&app.permission_ctx);
    defer restoreInteractivePermissionBoundary(&app.permission_ctx, previous_no_interactive);

    if (images) |image_paths| {
        // 入口预检:不支持 vision 的 (provider, model) 立即显式报错(不落网络请求)。
        if (!app.provider().supports(.image_input)) {
            std.debug.print(
                "error: model does not support image input (provider capability image_input=false)\n",
                .{},
            );
            return 1;
        }
        // 消息字节必须由 conversation 的 allocator 拥有(deinit 用 self.allocator 释放;
        // 当前两者相同,按构造正确性显式绑定,防将来任一侧换 allocator 变 UB)。
        const conv_allocator = app.conversation.allocator;
        const user_msg = try buildImageUserMessage(conv_allocator, trimmed, image_paths);
        errdefer user_msg.deinit(conv_allocator);
        if (refuseOversizedInput(app, allocator, agent_loop.userMessageTokens(user_msg))) {
            user_msg.deinit(conv_allocator);
            return 1;
        }
        try app.conversation.append(user_msg);
    } else {
        if (refuseOversizedInput(app, allocator, agent_loop.userTextTokens(trimmed))) return 1;
        try app.conversation.appendText(.user, trimmed);
    }

    // Headless is the benchmark/CI entry point, so evaluation cannot remain a
    // REPL-only decorator.  Metadata and event fds are host-owned; malformed
    // grounding fails before the provider or any tool can run.
    var eval_runtime = try evaluation_backend_mod.RuntimeConfig.fromEnvironment(allocator);
    defer if (eval_runtime) |*runtime| runtime.deinit();

    var wb = writer_backend.WriterBackend.initNullWithUsage(&app.usage);
    var wb_be = wb.backend();
    var notice_be = NotificationStderrBackend{ .inner = &wb_be };
    var notice_ui = notice_be.backend();
    var wait_sink = StderrWaitBackend{};
    var wait_be = wait_sink.backend();
    var wait_tee = tee_backend_mod.TeeBackend{ .primary = &notice_ui, .secondary = &wait_be };
    // --stream-json:实时 NDJSON 事件流(运行中止损/定位)。tee 挂在 usage 记账
    // 的 null writer 之上;下游 eval tee 组合拿到的 `be` 已含流式腿,零感知。
    // c_allocator:emit 可能来自工具线程,App arena 非线程安全(WebUI 同则)。
    var sjb = stream_json_mod.StreamJsonBackend.init(std.heap.c_allocator, stdoutStreamSink());
    sjb.abort = &app.abort;
    var sjb_be = sjb.backend();
    var stream_tee = tee_backend_mod.TeeBackend{ .primary = &notice_ui, .secondary = &sjb_be };
    var be = if (app.config.stream_json) stream_tee.backend() else wait_tee.backend();
    var deadline_timer = DeadlineTimer.init(app, app.config.timeout_seconds);
    try deadline_timer.start();
    defer deadline_timer.stop();
    const run_control: ?*project_activation.RunControl = if (app.sessionDir()) |dir|
        openRunControl(app, allocator, dir) orelse {
            deadline_timer.stop();
            try emitEarlyTimeout(app, allocator, json_output, app.config.stream_json);
            return 1;
        }
    else if (rulesNeedMissingSessionDir(app, allocator))
        return 1
    else
        null;
    defer if (run_control) |control| control.deinit();
    if (run_control) |control| control.requireDetachedIdle(
        (if (app.jobs) |*jobs| jobs.runningCountForOwner(app.session_id) else 0) +|
            (if (app.agent_jobs) |*jobs| jobs.runningCountForSession(app.session_id) else 0),
        app.swarm.hasTeam(),
    ) catch |err| {
        try control.finishRun(@errorName(err));
        return err;
    };
    // 自演化 S2:store 里有临时规则 → 以固定 kernel 合并进(或独立构成)
    // 项目规则 gate。装载失败/降级一律回退到普通 gate,绝不放倒 Run。
    const self_evo_enabled = self_evolution_mod.enabledFromEnv();
    // host-run 裁决:开工即钉住检查命令(内容哈希),收尾比对后由 host 执行。
    const host_check_mod = @import("metacodes-internal").core.host_check;
    const host_check_pin: ?host_check_mod.Pin = if (self_evo_enabled) host_check_mod.Pin.fromEnv() else null;
    const git_confinement_mod = @import("metacodes-internal").sandbox.git_confinement;
    var hidden_watch: git_confinement_mod.Watch = .{ .gpa = allocator };
    defer hidden_watch.deinit();
    if (host_check_pin != null) if (app.sandboxPtr()) |sandbox| if (sandbox.enabled) {
        hidden_watch = try .takeIn(allocator, app.cwdAbs(), sandbox.deny_read);
    };
    var self_evo_ingested: usize = 0;
    var provisional_gate: ?*self_evolution_mod.ProvisionalGate = null;
    defer if (provisional_gate) |pg| pg.deinit();
    // 任务范围收尾义务:上一轮 author 为本任务学得的环境规则(hint 绑定,
    // 有界 nudge)。装载失败 → null,不影响 Run。
    const obligation_gate_mod = @import("metacodes-internal").core.obligation_gate;
    var obligation_runtime: ?*obligation_gate_mod.Runtime = null;
    defer if (obligation_runtime) |runtime| {
        runtime.deinit();
        allocator.destroy(runtime);
    };
    if (self_evo_enabled) {
        if (app.kg) |*known_graph| {
            // 结局回灌先于 provisional 装载与 scoped recall:本 Run 一开始
            // 就把 host 提供的已完成 trial 结局写进 KG,召回面立即可见。
            const ingested = self_evolution_mod.ingestOutcomes(allocator, known_graph);
            self_evo_ingested = ingested;
            if (task_hint_env) |hint| {
                obligation_runtime = obligation_gate_mod.load(
                    allocator,
                    known_graph,
                    hint,
                );
            }
            if (run_control) |control| {
                provisional_gate = self_evolution_mod.loadProvisionalGate(
                    allocator,
                    known_graph,
                    if (control.project_gate) |base_gate| &base_gate.active else null,
                    if (app.project_dir_or_empty().len > 0) app.project_dir_or_empty() else app.cwdAbs(),
                    control.session_dir,
                    if (app.stateRoot().len > 0) app.stateRoot() else null,
                    &app.abort,
                    control.observer(),
                );
            }
        }
    }
    var eval_be: ?evaluation_backend_mod.EvaluationBackend = if (eval_runtime) |*runtime| blk: {
        const active_provider = app.provider();
        runtime.configureBudgetReserve(
            active_provider.maxInputTokens(),
            active_provider.maxTokens(),
            app.activeModel(),
        );
        break :blk try runtime.initEvaluation(allocator, runtime.nextMetadata(
            @tagName(app.config.provider_kind),
            app.activeModel(),
            @tagName(app.permission_ctx.modeValue()),
        ));
    } else null;
    const eval_request_gate = if (eval_runtime) |*runtime|
        runtime.requestGate(&app.abort)
    else
        null;
    const eval_execution_policy = if (eval_runtime) |*runtime|
        runtime.toolExecutionPolicy()
    else
        null;
    var headless_tool_policy = HeadlessToolPolicy{
        .disallowed_rules = app.config.disallowed_tools orelse "",
        .parent = eval_execution_policy,
    };
    const effective_execution_policy = headless_tool_policy.executionPolicy();
    defer if (eval_be) |*evaluation| evaluation.deinit();
    var eval_ui: ui_backend_mod.UiBackend = if (eval_be) |*evaluation| evaluation.backend() else be;
    var eval_tee = tee_backend_mod.TeeBackend{ .primary = &be, .secondary = &eval_ui };
    const eval_tee_ui = eval_tee.backend();
    const effective_be: *const ui_backend_mod.UiBackend = if (eval_be != null) &eval_tee_ui else &be;
    // scoped 自动召回(一等公民 P1):headless 单次 prompt 也按请求装配相关记忆(cache-safe 尾注入)。
    const scoped_recall_mod = @import("metacodes-internal").kg.scoped_recall;
    var scoped_recall_result: ?scoped_recall_mod.BuildResult = if (app.kg) |*k|
        (scoped_recall_mod.buildWithReceipt(allocator, k, &app.conversation, &app.abort, .{ .advisor = app.jevAdvisor() }) catch null)
    else
        null;
    defer if (scoped_recall_result) |*result| result.deinit(allocator);
    if (eval_be) |*evaluation| if (scoped_recall_result) |result| {
        try evaluation.setScopedRecallEvidence(.{
            .schema_version = result.receipt.schema_version,
            .status = result.receipt.status,
            .query_sha256 = result.receipt.query_sha256,
            .result_count = result.receipt.result_count,
            .injected_count = result.receipt.injected_count,
            .injected_bytes = result.receipt.injected_bytes,
            .injection_sha256 = result.receipt.injection_sha256,
            .system_one = if (result.system_one) |record| .{
                .audit = record.audit,
                .actuated = record.actuated,
                .judged = record.judged,
                .positive = record.positive,
                .changed = record.changed,
            } else null,
        });
    };
    const scoped_recall = if (scoped_recall_result) |result| result.text else null;
    var run_options = buildOptions(
        app,
        scoped_recall,
        eval_request_gate,
        effective_execution_policy,
        // 工具生命周期事件:eval 协议需要;--stream-json 的实时时间线同样依赖
        // tool_start/tool_result 事件流,单开也要点亮。
        eval_be != null or app.config.stream_json,
        if (run_control) |control| control.observer() else null,
        if (run_control) |control| control.executionBoundary() else null,
        if (provisional_gate) |pg|
            pg.gate()
        else if (run_control) |control|
            control.formalGate()
        else
            null,
    );
    if (run_options.learning_turn) |*learning| learning.task_hint = task_hint_env orelse "";
    run_options.obligations = obligation_runtime;
    run_options.cost_budget_usd = cost_budget_usd;
    var local_model_error: ?@import("metacodes-internal").api.model_error.Detail = null;
    const detail_slot = model_error_out orelse &local_model_error;
    run_options.model_error_out = detail_slot;
    // Lesson headers name the run by its journal id (stable for the Run).
    run_options.learning_turn = learning_turn_mod.labelled(run_options.learning_turn, run_control);
    // 输出语义账本:最终结果由 core 定性并组装。取代旧的 lastAssistantText 猜测——那个只看
    // conversation 最后一条 assistant message,分不清 commentary/final,也拼不回 max_tokens
    // 续写被拆成多条 message 的完整答案。
    var output_ledger = output_semantics.Ledger.init(allocator);
    defer output_ledger.deinit();
    run_options.output_ledger = &output_ledger;
    // Test integrity: the end state of the suite, for the user (JSON field or
    // a stderr notice), whether or not the model was asked to restore it.
    var integrity_report = test_integrity_mod.Report.init(allocator);
    defer integrity_report.deinit();
    if (run_options.test_integrity) |*integrity| integrity.report = &integrity_report;
    printMcpUnavailableNotice(allocator, app.mcp_unavailable);
    printMissingSandboxNotice(app.sandboxPtr());
    printUnsentOverridesNotice(app);
    const result = agent_loop.run(
        &app.conversation,
        app.provider(),
        app.tool_defs,
        &app.permission_ctx,
        run_options,
        effective_be,
        allocator,
    ) catch |err| {
        deadline_timer.stop();
        // --stream-json:run 报错提前返回没走到 diag_run_end 收口,悬挂的半个字符也要落地(U+FFFD)。
        if (app.config.stream_json) sjb.flush();
        if (run_control) |control| try control.finishRun(@errorName(err));
        std.debug.print("error: {s}\n", .{describeIoFailure(err)});
        return 1;
    };
    deadline_timer.stop();
    // --stream-json:正常路径 diag_run_end 已触发同一收口;这里幂等兜底,保证 result 行
    // 之前时间线已封口,不留半个字符悬在内存里。
    if (app.config.stream_json) sjb.flush();
    if (run_control) |control| try control.finishRun(@tagName(result.stop_reason));

    // v41 机制遥测:run 末把义务运行时状态折叠成 ontology 行(host 观测,
    // 任务无关)。独立于 self_evo 开关——遥测是机制自观察的数据面;一切
    // 失败静默。
    if (obligation_runtime) |runtime| {
        if (app.kg) |*known_graph| {
            const hint: []const u8 = task_hint_env orelse "";
            const rid: []const u8 = if (run_control) |control| blk: {
                const b = control.journal.runBinding() catch break :blk "unbound";
                break :blk b.run_id.asSlice();
            } else "unbound";
            _ = @import("metacodes-internal").core.obligation_gate.writeTelemetry(allocator, known_graph, runtime, hint, rid);
        }
    }

    // 自演化 S1+S3:Run 完结(观察日志封口)后,规则效果回灌本体 +
    // 满足稀疏触发时经隔离单次 provider 调用起草临时规则并写回 store。
    // 一切结果(含降级)静默——自演化永不影响 Run 的退出语义。
    if (self_evo_enabled) evolve: {
        const known_graph = if (app.kg) |*k| k else break :evolve;
        // host-run 裁决先于 endOfRun:裁决行入库后,author 的 task_context
        // 与下一轮注入立即可见(模型不可干预,失败静默降级)。
        if (host_check_pin) |*pin| {
            const hint: []const u8 = task_hint_env orelse "";
            // 裁决用的 outcome note 要的是**这次 Run 的结果**。conversation 尾条可能是工具调用
            // 前的过程说明,也可能是被主机拒绝的"过早最终答案"——拿它当结论会污染自演化的
            // 输入。core 已经定性好了,优先用;没定性出结果才退回旧取法。
            const classified = projectRunText(&output_ledger);
            const note_owned: ?[]const u8 = if (classified.text != null)
                null
            else
                lastAssistantText(&app.conversation, allocator) catch null;
            defer if (note_owned) |n| if (n.len > 0) allocator.free(n);
            const note: []const u8 = classified.text orelse (note_owned orelse "");
            // End-of-run learning turn (learning_end_of_run.zig): only after an
            // attempt that ended on its own, and only when the in-run turn did
            // not already decide on a verdict.
            const learning_mode = learning_end_of_run_mod.modeFor(
                learning_turn_mod.modeFromFlags(app.config.learning_turn, app.config.learning_turn_observe),
                result.learning,
                result.stop_reason == .end_turn,
            );
            var learning_evidence: host_check_mod.Evidence = .{};
            defer learning_evidence.deinit(allocator);
            // End-of-run isolated verifier: only where the in-run check gate
            // did not already audit the run (`main.resolveVerifier`).
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            const end_verifier: ?host_check_mod.EndOfRunVerifier = if (run_options.check_gate == null)
                if (isolated_verifier_mod.optionsFromFlags(app.config.verifier, app.config.verifier_observe, app.config.verifier_model)) |v| .{
                    .mode = v.mode,
                    .model = v.model,
                    .task_statement = prompt,
                    .repo = @import("metacodes-internal").platform.fs.getCwd(&cwd_buf) orelse "",
                    .deps = .{
                        .provider = app.provider(),
                        .tool_defs = app.tool_defs,
                        .permission_ctx = &app.permission_ctx,
                        .abort = &app.abort,
                        .session = app.session_id,
                        .state_root = app.stateRoot(),
                        .model_tiers = app.activeModelTiers(),
                        .sandbox = app.sandboxPtr(),
                        .home_dir = if (@import("metacodes-internal").sandbox.config.isOn(app.sandboxPtr())) app.homeDir() else "",
                        .hidden_watch = &hidden_watch,
                    },
                } else null
            else
                null;
            _ = host_check_mod.runAndIngestVerified(
                allocator,
                known_graph,
                pin,
                hint,
                note,
                @intCast(@import("metacodes-internal").util.time.nowWallNs()),
                if (learning_mode != null) &learning_evidence else null,
                if (end_verifier) |*v| v else null,
                .{ .sandbox = app.sandboxPtr(), .home_dir = app.homeDir(), .watch = &hidden_watch },
            );
            if (learning_mode) |mode| {
                _ = learning_end_of_run_mod.run(allocator, .{
                    .kg = known_graph,
                    .provider = app.provider(),
                    .session = app.session_id.asSlice(),
                    .abort = &app.abort,
                }, .{
                    .mode = mode,
                    .evidence = &learning_evidence,
                    .task_hint = hint,
                    .run_label = if (run_control) |control| control.journal.runId() else "",
                    .final_note = note,
                });
            }
        }
        const control = run_control orelse break :evolve;
        const binding = control.journal.runBinding() catch break :evolve;
        var identity_buffer: [512]u8 = undefined;
        const base_url: []const u8 = switch (@import("metacodes-internal").platform.paths.envInterned("METACODES_BASE_URL")) {
            .value => |v| v,
            .table_full => |last| last orelse "unknown-endpoint",
            .unset => "unknown-endpoint",
        };
        const actor_identity = std.fmt.bufPrint(
            &identity_buffer,
            "{s}|{s}",
            .{ base_url, app.activeModel() },
        ) catch break :evolve;
        const evo_outcome = self_evolution_mod.endOfRun(allocator, .{
            .kg = known_graph,
            .session_dir = control.session_dir,
            .project_root = if (app.project_dir_or_empty().len > 0) app.project_dir_or_empty() else app.cwdAbs(),
            .state_root = if (app.stateRoot().len > 0) app.stateRoot() else null,
            .cwd = app.cwdAbs(),
            .legacy_root = @import("metacodes-internal").util.state_root.legacySessionsRoot(),
            .provider = app.provider(),
            .actor_identity = actor_identity,
            .model = app.activeModel(),
            .run_binding = binding,
            .now_ns = @import("metacodes-internal").util.time.nowWallNs(),
            .stop_reason = @tagName(result.stop_reason),
            .provisional_active_count = if (provisional_gate) |pg| pg.provisional_count else 0,
            .outcomes_ingested = self_evo_ingested,
            .provisional_candidate_ids = if (provisional_gate) |pg| pg.provisional_candidate_ids else &.{},
            .provisional_bundle_sha256 = if (provisional_gate) |pg| pg.active.bundle_sha256 else null,
            .abort = &app.abort,
        });
        const log = @import("metacodes-internal").util.log;
        log.info("self-evolution", "outcome={s}", .{@tagName(evo_outcome)});
    }

    // Streaming writes every complete event as it is emitted; the final flush
    // is still mandatory so a short write or transient sink error cannot leave
    // a successful headless result backed by an incomplete artifact.
    if (eval_be) |*evaluation| {
        if (eval_runtime) |*runtime| try runtime.appendEvaluation(evaluation);
    }

    saveTurn(app);

    // L3:挂起 → 落 suspend.json(挂起元数据 + 同轮已完成结果),供跨进程恢复。
    if (result.suspend_info) |si| {
        defer si.deinit();
        if (app.sessionDir()) |dir| {
            const suspend_state = @import("metacodes-internal").core.suspend_state;
            suspend_state.writeFromSuspendInfo(dir, si, allocator) catch |e| {
                std.debug.print("warning: suspend.json write failed: {s}\n", .{@errorName(e)});
            };
            std.debug.print("⏸ Suspended (kind={s}) — resume from session dir: {s}\n", .{ si.kind, dir });
        }
    }

    const projected = projectRunText(&output_ledger);
    const final_text = if (projected.text) |t| t else lastAssistantText(&app.conversation, allocator) catch "";
    const final_text_owned = projected.text == null;
    const text_kind = if (projected.text != null) projected.kind else fallbackTextKind(final_text);
    defer if (final_text_owned and final_text.len > 0) allocator.free(final_text);
    const abort_reason = app.abort.reason();
    const timed_out_seconds: ?u64 = if (result.stop_reason == .aborted and abort_reason == .timeout)
        app.config.timeout_seconds
    else
        null;

    if (json_output or (app.config.stream_json and timed_out_seconds != null)) {
        try emitJson(allocator, final_text, text_kind, &app.file_change_journal, &integrity_report, app.mcp_unavailable, sandbox_exec.presence(app.sandboxPtr()), timed_out_seconds, result, &app.usage, app.activeModel());
    } else {
        // 纯文本：直接打模型最终回复 + 结尾换行
        writeStdout(final_text);
        if (final_text.len == 0 or final_text[final_text.len - 1] != '\n') writeStdout("\n");
        printIntegrityNotice(allocator, &integrity_report);
        if (timed_out_seconds == null) {
            printStopNotice(result, abort_reason);
            if (result.stop_reason == .api_error) printApiErrorNotice(detail_slot.*);
        }
    }
    if (timed_out_seconds) |seconds| std.debug.print("timed out after {d} s\n", .{seconds});
    // stdout carries the answer (or the result line); the stall notice goes to
    // stderr, where a person running the command still sees it.
    if (result.stall) |report| printStallNotice(allocator, report);

    return runExitCode(result.stop_reason, abort_reason);
}

/// 构造 agent_loop.Options(run + resumeSuspended 共用,消两份字段漂移)。
/// scoped_recall = 本轮尾注入的召回记忆(fresh run 传;resume 传 null——续跑不重新召回)。
/// **task#20:headless 挂起 requester**。恒返 .pending → UI 工具(ask_user/custom)返 error.UiPending
/// → agent_loop 挂起(写 suspend.json)。out 不写(响应经 subprocess resume 的 --resume-response 迟来)。
const ui_request_mod = @import("metacodes-internal").core.protocol.ui_request;
fn pendingRequestFn(
    _: *anyopaque,
    _: @import("metacodes-internal").core.session_id.SessionId,
    _: std.mem.Allocator,
    _: *const ui_request_mod.UiRequest,
    _: *ui_request_mod.UiResponse,
) anyerror!ui_request_mod.RequestOutcome {
    return .pending;
}
var pending_requester_dummy: u8 = 0;

var stderr_mutex: platform_sync.Mutex = .{};

var retry_line_ctx: u8 = 0;

const stderr_retry_observer: agent_loop.RetryObserver = .{ .ctx = @ptrCast(&retry_line_ctx), .notifyFn = &printRetryLine };

fn writeStderrPartsLocked(prefix: []const u8, body: []const u8) void {
    var stack_buf: [512]u8 = undefined;
    stderr_mutex.lock();
    defer stderr_mutex.unlock();
    const total = prefix.len + body.len + 1;
    if (total <= stack_buf.len) {
        @memcpy(stack_buf[0..prefix.len], prefix);
        @memcpy(stack_buf[prefix.len .. prefix.len + body.len], body);
        stack_buf[prefix.len + body.len] = '\n';
        _ = pfs.writeAll(2, stack_buf[0..total]);
        return;
    }
    if (prefix.len > 0) _ = pfs.writeAll(2, prefix);
    if (body.len > 0) _ = pfs.writeAll(2, body);
    _ = pfs.writeAll(2, "\n");
}

fn writeStderrLineLocked(line: []const u8) void {
    writeStderrPartsLocked("", line);
}

fn formatShortDuration(buf: []u8, ms: u64) []const u8 {
    const total_secs = ms / 1000;
    if (total_secs < 60) {
        return std.fmt.bufPrint(buf, "{d}s", .{total_secs}) catch buf[0..0];
    }
    const mins = total_secs / 60;
    const secs = total_secs % 60;
    if (mins < 60) {
        if (secs == 0) return std.fmt.bufPrint(buf, "{d}m", .{mins}) catch buf[0..0];
        return std.fmt.bufPrint(buf, "{d}m {d}s", .{ mins, secs }) catch buf[0..0];
    }
    const hours = mins / 60;
    const rem_mins = mins % 60;
    if (rem_mins == 0) return std.fmt.bufPrint(buf, "{d}h", .{hours}) catch buf[0..0];
    return std.fmt.bufPrint(buf, "{d}h {d}m", .{ hours, rem_mins }) catch buf[0..0];
}

fn waitNoticeLine(buf: []u8, ev: ui_backend_mod.CoreEvent) ?[]const u8 {
    switch (ev) {
        .wait_notice => |n| {
            if (!n.active) return null;
            var dur_buf: [32]u8 = undefined;
            const dur = formatShortDuration(&dur_buf, n.elapsed_ms);
            return switch (n.kind) {
                .waiting_head => std.fmt.bufPrint(buf, "Still waiting for a response \xc2\xb7 {s}", .{dur}) catch null,
                .waiting_body => std.fmt.bufPrint(buf, "No new content for {s}", .{dur}) catch null,
                else => null,
            };
        },
        else => return null,
    }
}

const StderrWaitBackend = struct {
    sink_ctx: ?*anyopaque = null,
    sink_fn: *const fn (ctx: ?*anyopaque, line: []const u8) void = &writeStderrWaitLine,

    fn writeStderrWaitLine(_: ?*anyopaque, line: []const u8) void {
        writeStderrLineLocked(line);
    }

    fn backend(self: *StderrWaitBackend) ui_backend_mod.UiBackend {
        return .{
            .ctx = @ptrCast(self),
            .emit = emitThunk,
            .poll = pollThunk,
            .supports_async_wait_notice = true,
        };
    }

    fn emitThunk(ctx: *anyopaque, _: ui_backend_mod.SessionId, ev: ui_backend_mod.CoreEvent) void {
        const self: *StderrWaitBackend = @ptrCast(@alignCast(ctx));
        var buf: [160]u8 = undefined;
        const line = waitNoticeLine(&buf, ev) orelse return;
        self.sink_fn(self.sink_ctx, line);
    }

    fn pollThunk(_: *anyopaque, _: ui_backend_mod.SessionId) ?ui_backend_mod.UiEvent {
        return null;
    }
};

fn printRetryLine(_: *anyopaque, retry: agent_loop.RetryObserver.Retry) void {
    var buf: [256]u8 = undefined;
    const line = retryLine(&buf, retry);
    if (line.len == 0) return;
    writeStderrLineLocked(line);
}

fn retryLine(buf: []u8, retry: agent_loop.RetryObserver.Retry) []const u8 {
    return std.fmt.bufPrint(buf, "model request attempt {d}/{d} failed after {d}.{d}s: {s}; retrying in {d}.{d}s", .{
        retry.failed_attempt,
        retry.max_attempts,
        retry.waited_ms / 1000,
        retry.waited_ms % 1000 / 100,
        retry.failure,
        retry.delay_ms / 1000,
        retry.delay_ms % 1000 / 100,
    }) catch buf[0..0];
}

/// The headless Run's Options (pub for the App-level wiring tests).
pub fn buildOptions(
    app: *app_mod.App,
    scoped_recall: ?[]const u8,
    request_gate: ?request_gate_mod.Gate,
    execution_policy: ?tool_context_mod.ToolExecutionPolicy,
    emit_semantic_tool_events: bool,
    tool_observer: ?@import("metacodes-internal").tools.context.ToolObservationSink,
    execution_boundary: ?@import("metacodes-internal").core.execution_effect.Boundary,
    project_rule_gate: ?@import("metacodes-internal").tools.context.ProjectRuleGate,
) agent_loop.Options {
    const check_gate = check_gate_mod.optionsFromFlags(app.config.host_check_command, app.config.check_gate, app.config.check_gate_observe, app.config.check_gate_max);
    return .{
        // R2/F3:run 身份用真实 session id(此前缺省 SessionId.single——RunControl/
        // transcript 用真 id 而 agent_loop 内 KG 任务 claim/lease 归属却是 single,
        // 并发 headless 进程共享 KG store 时租约互相碰撞)。
        .session = app.session_id,
        .preview = app.config.preview.features(),
        // Span recording.
        .telemetry = @import("metacodes-internal").telemetry.telemetry.forSession(app.sessionDir()),
        // task#20:--suspendable 时装恒 .pending requester → headless 遇 UI 工具挂起而非 NotATty。
        .ui_requester = if (app.config.suspendable)
            .{ .ctx = @ptrCast(&pending_requester_dummy), .requestFn = &pendingRequestFn }
        else
            null,
        .abort = &app.abort,
        .request_gate = request_gate,
        .retry_observer = stderr_retry_observer,
        .execution_policy = execution_policy,
        .tool_observer = tool_observer,
        .execution_boundary = execution_boundary,
        .project_rule_gate = project_rule_gate,
        .verification_checkpoint = app.config.verification_checkpoint,
        .verification_final_gate = app.config.verification_final_gate,
        .verification_final_observe = app.config.verification_final_observe,
        .requirement_ledger = app.config.requirement_ledger,
        .requirement_ledger_observe = app.config.requirement_ledger_observe,
        .delivery_cadence = app.config.delivery_cadence,
        .delivery_cadence_observe = app.config.delivery_cadence_observe,
        // Progress notes need a reader: only the --stream-json timeline forwards
        // commentary live; --json / plain print mode discard it, so a nudge
        // there would cost tokens for nobody (and every eval rollout runs here).
        .progress_updates = app.config.progress_updates and app.config.stream_json,
        .progress_updates_observe = app.config.progress_updates_observe,
        // Print mode carries evaluation rollouts whose stop-reason sets are
        // fixed: the stall gate runs here only when asked for.
        .stall_gate = stall_gate_mod.modeFor(app.config.stall_gate, .headless),
        .check_gate = check_gate,
        // Isolated verifier: follows the in-run check gate's green verdicts.
        .isolated_verifier = if (check_gate != null)
            isolated_verifier_mod.optionsFromFlags(app.config.verifier, app.config.verifier_observe, app.config.verifier_model)
        else
            null,
        // In-run learning turn where the check gate grounds it; the
        // end-of-run form after the host check covers the rest (run()).
        .learning_turn = learning_turn_mod.inRunOptions(
            learning_turn_mod.modeFromFlags(app.config.learning_turn, app.config.learning_turn_observe),
            check_gate != null,
            "",
        ),
        .test_integrity = test_integrity_mod.optionsFromFlags(app.config.test_integrity, app.config.test_integrity_observe),
        .delivery_cadence_thresholds = .{
            .first = app.config.delivery_cadence_first orelse delivery_cadence_mod.DEFAULT_FIRST_THRESHOLD,
            .second = app.config.delivery_cadence_second orelse delivery_cadence_mod.DEFAULT_SECOND_THRESHOLD,
        },
        .max_stream_turn_retries = 2,
        // Tool lifecycle events are part of the evaluation protocol even
        // though the null writer renders no cards.  Leaving this false made
        // headless traces contain policy decisions without tool attempts.
        .emit_tool_cards = emit_semantic_tool_events,
        .read_state = &app.read_state,
        .lsp = app.lsp_service, // Y2:headless 也接 LSP 诊断
        .jobs = if (app.jobs) |*j| j else null,
        .job_notifications = if (app.jobs) |*j| j else null,
        .job_wait = .{ .timeout_ms = HEADLESS_JOB_WAIT_TIMEOUT_MS },
        .agent_jobs = if (app.agent_jobs) |*aj| aj else null,
        .swarm = &app.swarm, // SW7:headless 也接 swarm
        .tasks = &app.tasks,
        .kg = if (app.kg) |*k| k else null,
        .jev = app.jevAdvisor(),
        .kg_projects_dir = app.kg_projects_dir,
        .memdir_abs = app.memdir_abs,
        .api_client = app.anthropicClientOrNull(),
        .tool_defs = app.tool_defs,
        .system_prompt = app.system_prompt,
        .harnessmm = app.config.harnessmm,
        .rsi = app.config.rsi,
        .rsi_policy = if (app.rsi_policy) |*policy| &policy.parsed.value else null,
        .inject_user_context = app.user_context,
        .time_announcer = if (app.time_announcer) |*announcer| announcer else null,
        .goal_meter = if (app.goal_meter) |*meter| meter else null,
        .synthetic_user_input = scoped_recall,
        .dyn_registry = &app.dyn_registry,
        .hide_deferred_tools = true,
        .host_notifications = true,
        .host_services = app.hostServices(),
        .project_dir = app.project_dir_or_empty(),
        .sandbox = app.sandboxPtr(),
        .cwd_abs = app.cwdAbs(),
        .additional_dirs = app.additionalDirs(),
        .home_dir = app.homeDir(),
        .state_root = app.stateRoot(),
        .artifact_root = app.sessionDir() orelse "",
        .metask_ledger_protocol = if (@import("metacodes-internal").api.metask_oauth.usesGateway(app.allocator, app.stateRoot(), app.config.base_url))
            @import("metacodes-internal").provider.metask_ledger.protocolFor(app.config.provider_kind)
        else
            null,
        .tool_result_metrics = &app.tool_result_metrics,
        .file_change_journal = &app.file_change_journal,
        .agents = &app.agents,
        .parent_model = app.activeModel(),
        .skills_set = app.currentSkills(),
        .mcp_sessions = &app.mcp_sessions.items,
        .mcp_unavailable = app.mcp_unavailable,
        .mcp_late = app.mcpLateProbe(),
        .tool_changes = app.toolChangesHook(),
        .cron_registry = &app.cron_registry,
    };
}

/// **U8:suspend/resume 生产接线 —— read→resumeRun 闭环**。异步前端(Slack/邮件/工作流)的
/// UI 请求返 error.UiPending → run 挂起落 suspend.json + 退出码 2。响应 out-of-band 到达后,
/// 新进程带 response_json 调本函数:loadTranscript 重建对话 → suspend_state.read 取挂起点
/// (tool_use_id/completed_results)→ resumeRun 注入迟来结果续跑 → 完成清 suspend.json,再挂起则
/// 重写(resume 可链式)。**这是把此前只有 write 侧的挂起机制补成完整闭环**(read 侧原零调用者)。
///
/// 前置:app 已用与挂起时**同一 session_id** init(transcript 目录一致);response_json 是挂起工具
/// (AskUserQuestion/custom)的迟来结果(工具结果 JSON,直接作 tool_result content)。
pub fn resumeSuspended(
    app: *app_mod.App,
    allocator: std.mem.Allocator,
    response_json: []const u8,
    json_output: bool,
) !u8 {
    if (app.transcript_conflict) |conflict| {
        const session_lock = @import("metacodes-internal").core.session_lock;
        var msg_buf: [session_lock.MAX_CONFLICT_BYTES]u8 = undefined;
        std.debug.print("error: {s}\n", .{session_lock.describeConflict(&msg_buf, conflict)});
        return 1;
    }
    if (app.transcript_format_unsupported) |msg| {
        std.debug.print("error: {s}\n", .{msg});
        return 1;
    }
    if (app.transcript_meta_error) |err| {
        std.debug.print("error: cannot open session {s}: {s}\n", .{ app.session_id.asSlice(), describeIoFailure(err) });
        return 1;
    }
    const previous_no_interactive = enterNonInteractivePermissionBoundary(&app.permission_ctx);
    defer restoreInteractivePermissionBoundary(&app.permission_ctx, previous_no_interactive);

    const suspend_state = @import("metacodes-internal").core.suspend_state;
    const transcript = @import("metacodes-internal").core.transcript;
    const writer = if (app.transcript_writer) |*w| w else {
        std.debug.print("error: resuming needs a session directory (--session, or a saved transcript)\n", .{});
        return 1;
    };

    const dir = writer.dir;

    // 读挂起点(tool_use_id/kind/completed_results)。缺 suspend.json = 无挂起可恢复。
    const state = suspend_state.read(dir, allocator) catch |e| {
        std.debug.print("error: could not read suspend.json ({s}); does this session have a suspended run to resume?\n", .{@errorName(e)});
        return 1;
    };
    defer suspend_state.freeState(state, allocator);

    // 重建对话(挂起前的完整历史;transcript 是持久真相)。app.conversation 由 init 已建空,
    // loadTranscript 追加历史消息。
    transcript.loadTranscriptForResume(&app.conversation, dir, allocator, &writer.session_lock) catch |e| {
        // 同 REPL:撤回的 document 块要给出可行动的提示,而不是一个错误名。
        // loadTranscript 是原子的,失败时 app.conversation 仍是空的。
        if (e == error.WithdrawnDocumentBlock) {
            std.debug.print(
                "error: this session contains a PDF document block from the withdrawn " ++
                    "first-class document input; it cannot be resumed by this build\n",
                .{},
            );
        } else if (e == error.UnsupportedTranscriptFormat) {
            const info: transcript.FormatInfo = transcript.readFormatInfo(dir, allocator) catch .{ .format_version = transcript.FORMAT_VERSION + 1 };
            defer info.deinit(allocator);
            if (transcript.formatUnsupportedDiagnostic(allocator, info)) |msg| {
                defer allocator.free(msg);
                std.debug.print("error: {s}\n", .{msg});
            } else |_| {
                std.debug.print("error: saved session uses a newer format version than this build supports; upgrade before continuing\n", .{});
            }
        } else {
            std.debug.print("error: could not load the transcript ({s})\n", .{@errorName(e)});
        }
        return 1;
    };

    var wb = writer_backend.WriterBackend.initNullWithUsage(&app.usage);
    var wb_be = wb.backend();
    var notice_be = NotificationStderrBackend{ .inner = &wb_be };
    var notice_ui = notice_be.backend();
    var wait_sink = StderrWaitBackend{};
    var wait_be = wait_sink.backend();
    var wait_tee = tee_backend_mod.TeeBackend{ .primary = &notice_ui, .secondary = &wait_be };
    var sjb = stream_json_mod.StreamJsonBackend.init(std.heap.c_allocator, stdoutStreamSink());
    sjb.abort = &app.abort;
    var sjb_be = sjb.backend();
    var stream_tee = tee_backend_mod.TeeBackend{ .primary = &notice_ui, .secondary = &sjb_be };
    const be = if (app.config.stream_json) stream_tee.backend() else wait_tee.backend();
    var deadline_timer = DeadlineTimer.init(app, app.config.timeout_seconds);
    try deadline_timer.start();
    defer deadline_timer.stop();
    var run_control = openRunControl(app, allocator, dir) orelse {
        deadline_timer.stop();
        try emitEarlyTimeout(app, allocator, json_output, app.config.stream_json);
        return 1;
    };
    defer run_control.deinit();
    run_control.requireDetachedIdle(
        (if (app.jobs) |*jobs| jobs.runningCountForOwner(app.session_id) else 0) +|
            (if (app.agent_jobs) |*jobs| jobs.runningCountForSession(app.session_id) else 0),
        app.swarm.hasTeam(),
    ) catch |err| {
        try run_control.finishRun(@errorName(err));
        return err;
    };

    // suspend_state.CompletedResult → agent_loop.SuspendInfo.CompletedResult(同形状,异 nominal 类型)。
    const CR = agent_loop.SuspendInfo.CompletedResult;
    const crs = allocator.alloc(CR, state.completed_results.len) catch {
        std.debug.print("error: resume OOM\n", .{});
        return 1;
    };
    defer allocator.free(crs);
    for (state.completed_results, 0..) |src, i| {
        crs[i] = .{ .tool_use_id = src.tool_use_id, .content = src.content, .is_error = src.is_error };
    }

    var headless_tool_policy = HeadlessToolPolicy{
        .disallowed_rules = app.config.disallowed_tools orelse "",
    };
    const execution_policy = headless_tool_policy.executionPolicy();

    var output_ledger = output_semantics.Ledger.init(allocator);
    defer output_ledger.deinit();
    // resume 不重新召回;fresh eval metadata 已在原进程消费。
    var resume_options = buildOptions(
        app,
        null,
        null,
        execution_policy,
        app.config.stream_json,
        run_control.observer(),
        run_control.executionBoundary(),
        run_control.formalGate(),
    );
    resume_options.output_ledger = &output_ledger;
    const task_hint_env = try platform_paths.envUtf8(allocator, learning_turn_mod.TASK_HINT_ENV);
    defer if (task_hint_env) |hint| allocator.free(hint);
    const cost_budget_env = try platform_paths.envUtf8(allocator, "METACODES_COST_BUDGET");
    defer if (cost_budget_env) |raw| allocator.free(raw);
    resume_options.cost_budget_usd = if (cost_budget_env) |raw| parseCostBudgetUsd(raw) else null;
    var local_model_error: ?@import("metacodes-internal").api.model_error.Detail = null;
    resume_options.model_error_out = &local_model_error;
    if (resume_options.learning_turn) |*learning| learning.task_hint = task_hint_env orelse "";
    var integrity_report = test_integrity_mod.Report.init(allocator);
    defer integrity_report.deinit();
    if (resume_options.test_integrity) |*integrity| integrity.report = &integrity_report;
    printMcpUnavailableNotice(allocator, app.mcp_unavailable);
    printMissingSandboxNotice(app.sandboxPtr());
    printUnsentOverridesNotice(app);
    const result = agent_loop.resumeRun(
        &app.conversation,
        app.provider(),
        app.tool_defs,
        &app.permission_ctx,
        state.tool_use_id,
        response_json,
        crs,
        resume_options,
        &be,
        allocator,
    ) catch |err| {
        deadline_timer.stop();
        if (app.config.stream_json) sjb.flush();
        try run_control.finishRun(@errorName(err));
        std.debug.print("error: resuming the run failed ({s})\n", .{@errorName(err)});
        return 1;
    };
    deadline_timer.stop();
    if (app.config.stream_json) sjb.flush();
    try run_control.finishRun(@tagName(result.stop_reason));

    saveTurn(app);

    // 完成 → 清 suspend.json;再次挂起(resume 链式)→ 重写新挂起点。
    if (result.suspend_info) |si| {
        defer si.deinit();
        suspend_state.writeFromSuspendInfo(dir, si, allocator) catch |e| {
            std.debug.print("warning: could not rewrite suspend.json: {s}\n", .{@errorName(e)});
        };
        std.debug.print("⏸ Suspended again (kind={s}) — resume from: {s}\n", .{ si.kind, dir });
    } else {
        suspend_state.clear(dir); // 恢复完成,挂起点作废
    }

    const projected = projectRunText(&output_ledger);
    const final_text = if (projected.text) |t| t else lastAssistantText(&app.conversation, allocator) catch "";
    const final_text_owned = projected.text == null;
    const text_kind = if (projected.text != null) projected.kind else fallbackTextKind(final_text);
    defer if (final_text_owned and final_text.len > 0) allocator.free(final_text);
    const abort_reason = app.abort.reason();
    const timed_out_seconds: ?u64 = if (result.stop_reason == .aborted and abort_reason == .timeout)
        app.config.timeout_seconds
    else
        null;
    if (json_output or (app.config.stream_json and timed_out_seconds != null)) {
        try emitJson(allocator, final_text, text_kind, &app.file_change_journal, &integrity_report, app.mcp_unavailable, sandbox_exec.presence(app.sandboxPtr()), timed_out_seconds, result, &app.usage, app.activeModel());
    } else {
        writeStdout(final_text);
        if (final_text.len == 0 or final_text[final_text.len - 1] != '\n') writeStdout("\n");
        printIntegrityNotice(allocator, &integrity_report);
        if (timed_out_seconds == null) {
            printStopNotice(result, abort_reason);
            if (result.stop_reason == .api_error) printApiErrorNotice(local_model_error);
        }
    }
    if (timed_out_seconds) |seconds| std.debug.print("timed out after {d} s\n", .{seconds});
    if (result.stall) |report| printStallNotice(allocator, report);
    return runExitCode(result.stop_reason, abort_reason);
}

/// Install the process-input ownership boundary used by both fresh headless
/// runs and subprocess resume.  The previous value is returned so library
/// consumers that reuse an App can restore their session exactly.
/// The Run's control for a headless turn, or null once it has said on stderr
/// why the session cannot run one (another process holds it, its journal is
/// unusable). A previous Run whose process died is closed as abandoned first,
/// and noted.
fn defaultStderrLine(_: ?*anyopaque, line: []const u8) void {
    std.debug.print("{s}\n", .{line});
}

fn ensureRunControlLean(
    allocator: std.mem.Allocator,
    session_dir: []const u8,
    state_root_opt: ?[]const u8,
    project_root: []const u8,
    require_state_root: bool,
    abort: ?*const @import("metacodes-internal").util.abort.AbortSignal,
    lean_opts_override: ?lean_trigger.EnsureOptions,
    write_ctx: ?*anyopaque,
    write_fn: *const fn (ctx: ?*anyopaque, line: []const u8) void,
) bool {
    return ensureRunControlLeanFor(allocator, .{
        .session_dir = session_dir,
        .state_root = state_root_opt,
        .project_root = project_root,
        .cwd = project_root,
        .legacy_root = null,
    }, require_state_root, abort, lean_opts_override, write_ctx, write_fn, null);
}

fn ensureRunControlLeanFor(
    allocator: std.mem.Allocator,
    lookup: project_activation.RulesLookup,
    require_state_root: bool,
    abort: ?*const @import("metacodes-internal").util.abort.AbortSignal,
    lean_opts_override: ?lean_trigger.EnsureOptions,
    write_ctx: ?*anyopaque,
    write_fn: *const fn (ctx: ?*anyopaque, line: []const u8) void,
    rules_directory_out: ?*?[]u8,
) bool {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const state_root_opt = lookup.state_root;

    if (require_state_root) {
        const sr = state_root_opt orelse {
            write_fn(write_ctx, "error: ProjectRulesStateRootUnavailable");
            return false;
        };
        if (sr.len == 0) {
            write_fn(write_ctx, "error: ProjectRulesStateRootUnavailable");
            return false;
        }
    }

    const found = project_activation.lookupActiveRules(a, lookup) catch |err| {
        var line_buf: [280]u8 = undefined;
        const msg = std.fmt.bufPrint(&line_buf, "error: {s}", .{@errorName(err)}) catch "error: project rules lookup failed";
        write_fn(write_ctx, msg);
        return false;
    };
    const rules = switch (found) {
        .none => return true,
        .unavailable => |path| {
            const msg = std.fmt.allocPrint(a, project_activation.lookup_unavailable_format, .{path}) catch "error: ProjectRulesLookupUnavailable";
            write_fn(write_ctx, msg);
            return false;
        },
        .found => |value| value,
    };
    if (project_activation.shadowNotice(a, rules) catch null) |notice| write_fn(write_ctx, notice);
    const rules_dir = rules.directory;
    if (rules_directory_out) |slot| slot.* = allocator.dupe(u8, rules_dir) catch null;

    const state_root = state_root_opt orelse "";
    var prefix_buf: [std.fs.max_path_bytes]u8 = undefined;
    var progress = lean_trigger.StderrProgress{
        .write_fn = write_fn,
        .ctx = write_ctx,
    };
    var opts = lean_opts_override orelse lean_trigger.EnsureOptions{
        .prefix_dir = lean_trigger.detectPrefixDir(&prefix_buf),
        .state_root = state_root,
        .abort = abort,
    };
    if (opts.state_root.len == 0) opts.state_root = state_root;
    if (opts.abort == null) opts.abort = abort;
    if (opts.progress_cb == null) {
        opts.progress_ctx = &progress;
        opts.progress_cb = lean_trigger.StderrProgress.callback;
    }

    var threaded = platform_signal.threadedIo(allocator, .{});
    defer threaded.deinit();
    _ = lean_trigger.ensureForResolvedRules(
        allocator,
        threaded.io(),
        rules_dir,
        opts,
    ) catch |err| switch (err) {
        error.KernelEnvInvalid => return true,
        else => |lean_err| {
            if (opts.abort) |sig| if (sig.reason() == .timeout) return false;
            var msg_buf: [256]u8 = undefined;
            const msg = std.fmt.allocPrint(a, "error: project rule activation refused for {s}: {s}; run metacodes doctor", .{ rules_dir, lean_trigger.formatFailure(&msg_buf, lean_err) }) catch "error: project rule activation refused; run metacodes doctor";
            write_fn(write_ctx, msg);
            return false;
        },
    };
    return true;
}

fn rulesNeedMissingSessionDir(app: *app_mod.App, allocator: std.mem.Allocator) bool {
    const files = app_mod.SessionFiles.init(allocator, app.sessionsRoot(), app.session_id) catch |err| switch (err) {
        error.NoHome => return false,
        else => {
            std.debug.print("error: cannot check the project rules without a session directory: {s}\n", .{@errorName(err)});
            return true;
        },
    };
    defer files.deinit(allocator);
    const project_root = if (app.project_dir_or_empty().len > 0) app.project_dir_or_empty() else app.cwdAbs();
    var found = project_activation.lookupActiveRules(allocator, .{
        .session_dir = files.dir,
        .state_root = if (app.stateRoot().len > 0) app.stateRoot() else null,
        .project_root = project_root,
        .cwd = app.cwdAbs(),
        .legacy_root = @import("metacodes-internal").util.state_root.legacySessionsRoot(),
    }) catch |err| {
        std.debug.print("error: {s}\n", .{@errorName(err)});
        return true;
    };
    defer found.deinit(allocator);
    switch (found) {
        .none => return false,
        .unavailable => |path| std.debug.print(project_activation.lookup_unavailable_format ++ "\n", .{path}),
        .found => std.debug.print("error: ProjectRulesRequireSessionDirectory: this project has active rules, and the session directory {s} could not be opened to record their checks\n", .{files.dir}),
    }
    return true;
}

fn openRunControl(app: *app_mod.App, allocator: std.mem.Allocator, dir: []const u8) ?*project_activation.RunControl {
    const project_root = if (app.project_dir_or_empty().len > 0) app.project_dir_or_empty() else app.cwdAbs();
    const state_root_opt: ?[]const u8 = if (app.stateRoot().len > 0) app.stateRoot() else null;
    const legacy_root = @import("metacodes-internal").util.state_root.legacySessionsRoot();
    return openRunControlFor(allocator, .{
        .session_dir = dir,
        .state_root = state_root_opt,
        .project_root = project_root,
        .cwd = app.cwdAbs(),
        .legacy_root = legacy_root,
    }, app.session_id, &app.abort, null, defaultStderrLine);
}

fn openRunControlFor(
    allocator: std.mem.Allocator,
    lookup: project_activation.RulesLookup,
    session_id: @import("metacodes-internal").core.session_id.SessionId,
    abort: ?*const @import("metacodes-internal").util.abort.AbortSignal,
    write_ctx: ?*anyopaque,
    write_fn: *const fn (ctx: ?*anyopaque, line: []const u8) void,
) ?*project_activation.RunControl {
    var rules_directory: ?[]u8 = null;
    defer if (rules_directory) |path| allocator.free(path);
    if (!ensureRunControlLeanFor(allocator, lookup, true, abort, null, write_ctx, write_fn, &rules_directory)) return null;
    var report: run_journal.OpenReport = .{};
    var text_buf: [512]u8 = undefined;
    const control = project_activation.RunControl.initWithOptions(
        allocator,
        lookup.session_dir,
        session_id,
        .{
            .project_root = lookup.project_root,
            .abandoned_run = .record_abandoned,
            .abort = abort,
            .report = &report,
            .state_root = lookup.state_root,
            .require_state_root = true,
            .cwd = lookup.cwd,
            .legacy_root = lookup.legacy_root,
        },
    ) catch |err| {
        if (abort) |sig| if (sig.reason() == .timeout) return null;
        if (err == error.ProjectKernelDigestMismatch or err == error.PromotionReattestationFailed or
            err == error.ProjectKernelConfigurationMissing or err == error.ProjectKernelConfigurationInvalid)
        {
            const reason: []const u8 = switch (err) {
                error.ProjectKernelDigestMismatch => "the Lean component digest does not match the active rules or this installation",
                error.PromotionReattestationFailed => "Lean could not confirm the saved rule check",
                error.ProjectKernelConfigurationMissing => "the Lean component is missing",
                error.ProjectKernelConfigurationInvalid => "the Lean component configuration is invalid",
                else => unreachable,
            };
            var line_buf: [std.fs.max_path_bytes + 512]u8 = undefined;
            const line = if (rules_directory) |path|
                std.fmt.bufPrint(&line_buf, "error: project rule activation refused for {s}: {s}; run metacodes doctor, then metacodes lean install if the Lean component needs repair", .{ path, reason }) catch "error: project rule activation refused; run metacodes doctor"
            else
                std.fmt.bufPrint(&line_buf, "error: project rule activation refused: {s}; run metacodes doctor, then metacodes lean install if the Lean component needs repair", .{reason}) catch "error: project rule activation refused; run metacodes doctor";
            write_fn(write_ctx, line);
        } else {
            var line_buf: [600]u8 = undefined;
            const line = std.fmt.bufPrint(&line_buf, "error: {s}", .{run_journal.describeRefusal(&text_buf, err, &report) orelse @errorName(err)}) catch "error: project rule activation failed";
            write_fn(write_ctx, line);
        }
        return null;
    };
    if (report.unfinished) |abandoned| {
        var line_buf: [600]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "note: {s}", .{run_journal.describeAbandoned(&text_buf, &abandoned)}) catch "note: previous run was abandoned";
        write_fn(write_ctx, line);
    }
    return control;
}

fn refuseOversizedInput(app: *app_mod.App, allocator: std.mem.Allocator, input_tokens: usize) bool {
    const tool_policy = HeadlessToolPolicy{ .disallowed_rules = app.config.disallowed_tools orelse "" };
    const room = agent_loop.inputRoom(allocator, app.provider(), null, app.system_prompt, .{
        .defs = app.tool_defs,
        .hide_deferred_tools = true,
        .execution_policy = tool_policy.executionPolicy(),
    }, &app.conversation) orelse return false;
    const overflow = agent_loop.inputOverflow(room, &app.conversation, input_tokens) orelse return false;
    var text: [512]u8 = undefined;
    std.debug.print("error: {s}\n", .{overflow.describe(&text)});
    return true;
}

fn enterNonInteractivePermissionBoundary(ctx: *permission_mod.PermissionContext) bool {
    const previous = ctx.no_interactive_prompt;
    ctx.no_interactive_prompt = true;
    return previous;
}

const OverrideFields = @import("metacodes-internal").api.request_overrides.OverrideFields;

pub fn parseCostBudgetUsd(raw: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const value = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (!std.math.isFinite(value) or value <= 0) return null;
    return value;
}

fn unsentWireLabel(app: *const app_mod.App) []const u8 {
    return switch (app.config.provider_kind) {
        .anthropic => "Anthropic Messages",
        .openai => switch (app.config.openai_protocol) {
            .chat_completions => "OpenAI Chat Completions",
            .responses => "OpenAI Responses",
        },
        .gemini => "Gemini",
        .bedrock => "Bedrock Converse",
    };
}

pub fn formatUnsentOverridesNotice(buf: []u8, label: []const u8, unsent: OverrideFields) ?[]const u8 {
    if (unsent.isEmpty()) return null;
    var pos: usize = 0;
    const Append = struct {
        fn slice(out: []u8, cursor: *usize, text: []const u8) bool {
            if (cursor.* + text.len > out.len) return false;
            @memcpy(out[cursor.* .. cursor.* + text.len], text);
            cursor.* += text.len;
            return true;
        }
    };
    if (!Append.slice(buf, &pos, "warning: Not sent on ")) return null;
    if (!Append.slice(buf, &pos, label)) return null;
    if (!Append.slice(buf, &pos, ": ")) return null;
    var wrote_any = false;
    inline for (comptime std.meta.tags(OverrideFields.Field)) |field| {
        if (unsent.has(field)) {
            if (wrote_any) {
                if (!Append.slice(buf, &pos, ", ")) return null;
            }
            if (!Append.slice(buf, &pos, @tagName(field))) return null;
            wrote_any = true;
        }
    }
    if (!Append.slice(buf, &pos, ".")) return null;
    return buf[0..pos];
}

fn unsentOverridesForHeadlessNotice(
    provider_kind: @import("metacodes-internal").types.ProviderKind,
    response_format: ?[]const u8,
    unsent: OverrideFields,
) OverrideFields {
    var filtered = unsent;
    if (response_format != null and (provider_kind == .anthropic or provider_kind == .bedrock)) {
        filtered.response_format = false;
    }
    return filtered;
}

fn notificationPrefix(message: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, message, "warning: ")) "" else "warning: ";
}

const NotificationStderrBackend = struct {
    inner: *const ui_backend_mod.UiBackend,
    emit_line: ?*const fn (ctx: *anyopaque, prefix: []const u8, message: []const u8) void = null,
    emit_line_ctx: ?*anyopaque = null,

    fn backend(self: *const NotificationStderrBackend) ui_backend_mod.UiBackend {
        return .{
            .ctx = @ptrCast(@constCast(self)),
            .emit = &emitFn,
            .poll = &pollFn,
            .supports_async_wait_notice = self.inner.supports_async_wait_notice,
        };
    }

    fn pollFn(raw: *anyopaque, sess: ui_backend_mod.SessionId) ?ui_backend_mod.UiEvent {
        const self: *const NotificationStderrBackend = @ptrCast(@alignCast(raw));
        return self.inner.pollEvent(sess);
    }

    fn emitFn(raw: *anyopaque, sess: ui_backend_mod.SessionId, ev: ui_backend_mod.CoreEvent) void {
        const self: *const NotificationStderrBackend = @ptrCast(@alignCast(raw));
        if (ev == .notification) {
            const prefix = notificationPrefix(ev.notification.message);
            if (self.emit_line) |sink| {
                if (self.emit_line_ctx) |sink_ctx| sink(sink_ctx, prefix, ev.notification.message);
            } else {
                writeStderrPartsLocked(prefix, ev.notification.message);
            }
        }
        self.inner.emitEvent(sess, ev);
    }
};

test "NotificationStderrBackend emits unsent-override and image-limit notifications once without double warning prefix" {
    const a = std.testing.allocator;
    const Capture = struct {
        lines: std.ArrayList([]u8) = .empty,
        forwarded: usize = 0,
        allocator: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            for (self.lines.items) |line| self.allocator.free(line);
            self.lines.deinit(self.allocator);
        }

        fn recordLine(raw: *anyopaque, prefix: []const u8, message: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const line = std.fmt.allocPrint(self.allocator, "{s}{s}\n", .{ prefix, message }) catch return;
            self.lines.append(self.allocator, line) catch self.allocator.free(line);
        }

        fn innerEmit(raw: *anyopaque, _: ui_backend_mod.SessionId, _: ui_backend_mod.CoreEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.forwarded += 1;
        }

        fn innerPoll(_: *anyopaque, _: ui_backend_mod.SessionId) ?ui_backend_mod.UiEvent {
            return null;
        }
    };

    var cap = Capture{ .allocator = a };
    defer cap.deinit();
    const inner_be = ui_backend_mod.UiBackend{
        .ctx = @ptrCast(&cap),
        .emit = &Capture.innerEmit,
        .poll = &Capture.innerPoll,
        .supports_async_wait_notice = false,
    };
    const notice_be = NotificationStderrBackend{
        .inner = &inner_be,
        .emit_line = &Capture.recordLine,
        .emit_line_ctx = @ptrCast(&cap),
    };
    const be = notice_be.backend();
    try std.testing.expect(!be.supports_async_wait_notice);

    const async_inner_be = ui_backend_mod.UiBackend{
        .ctx = @ptrCast(&cap),
        .emit = &Capture.innerEmit,
        .poll = &Capture.innerPoll,
        .supports_async_wait_notice = true,
    };
    const async_notice_be = NotificationStderrBackend{
        .inner = &async_inner_be,
        .emit_line = &Capture.recordLine,
        .emit_line_ctx = @ptrCast(&cap),
    };
    try std.testing.expect(async_notice_be.backend().supports_async_wait_notice);

    be.emitEvent(.single, .{ .notification = .{ .message = "subagent request overrides not sent on this provider/model: temperature" } });
    be.emitEvent(.single, .{ .notification = .{ .message = "image limit: omitted image 1 of 1 (image/png, 4500000 bytes); exceeded remaining image budget of 4063232 bytes (request cap 4194304 bytes)" } });
    be.emitEvent(.single, .{ .notification = .{ .message = "warning: already prefixed" } });

    try std.testing.expectEqual(@as(usize, 3), cap.lines.items.len);
    try std.testing.expectEqual(@as(usize, 3), cap.forwarded);
    try std.testing.expectEqualStrings("warning: subagent request overrides not sent on this provider/model: temperature\n", cap.lines.items[0]);
    try std.testing.expectEqualStrings("warning: image limit: omitted image 1 of 1 (image/png, 4500000 bytes); exceeded remaining image budget of 4063232 bytes (request cap 4194304 bytes)\n", cap.lines.items[1]);
    try std.testing.expectEqualStrings("warning: already prefixed\n", cap.lines.items[2]);
}

fn printUnsentOverridesNotice(app: *app_mod.App) void {
    const unsent = unsentOverridesForHeadlessNotice(
        app.config.provider_kind,
        app.config.response_format,
        app.provider().unsentOverrides(app.requestOverrides()),
    );
    var buf: [256]u8 = undefined;
    if (formatUnsentOverridesNotice(&buf, unsentWireLabel(app), unsent)) |notice| {
        std.debug.print("{s}\n", .{notice});
    }
}

test "unsentOverridesForHeadlessNotice deduplicates response_format already warned at startup" {
    const both: OverrideFields = .{ .temperature = true, .response_format = true };
    const anthropic = unsentOverridesForHeadlessNotice(.anthropic, "json_object", both);
    try std.testing.expect(anthropic.temperature);
    try std.testing.expect(!anthropic.response_format);
    const bedrock = unsentOverridesForHeadlessNotice(.bedrock, "json_schema", both);
    try std.testing.expect(bedrock.temperature);
    try std.testing.expect(!bedrock.response_format);
    const openai = unsentOverridesForHeadlessNotice(.openai, "json_object", both);
    try std.testing.expect(openai.temperature);
    try std.testing.expect(openai.response_format);
    const no_flag = unsentOverridesForHeadlessNotice(.anthropic, null, both);
    try std.testing.expect(no_flag.response_format);
}

test "parseCostBudgetUsd accepts positive finite numbers and rejects invalid values" {
    try std.testing.expectEqual(@as(?f64, 0.5), parseCostBudgetUsd("0.5"));
    try std.testing.expectEqual(@as(?f64, 1.25), parseCostBudgetUsd(" 1.25\n"));
    try std.testing.expect(parseCostBudgetUsd("") == null);
    try std.testing.expect(parseCostBudgetUsd("0") == null);
    try std.testing.expect(parseCostBudgetUsd("-2") == null);
    try std.testing.expect(parseCostBudgetUsd("nan") == null);
    try std.testing.expect(parseCostBudgetUsd("inf") == null);
    try std.testing.expect(parseCostBudgetUsd("abc") == null);
}

test "formatUnsentOverridesNotice formats unsent fields in order and skips empty sets" {
    var buf: [256]u8 = undefined;
    try std.testing.expect(formatUnsentOverridesNotice(&buf, "Anthropic Messages", .{}) == null);
    try std.testing.expectEqualStrings(
        "warning: Not sent on Anthropic Messages: temperature, top_p.",
        formatUnsentOverridesNotice(&buf, "Anthropic Messages", .{ .top_p = true, .temperature = true }).?,
    );
    try std.testing.expectEqualStrings(
        "warning: Not sent on Bedrock Converse: temperature, response_format.",
        formatUnsentOverridesNotice(&buf, "Bedrock Converse", .{ .temperature = true, .response_format = true }).?,
    );
}

fn restoreInteractivePermissionBoundary(ctx: *permission_mod.PermissionContext, previous: bool) void {
    ctx.no_interactive_prompt = previous;
}

test "headless permission boundary restores reusable session state" {
    var permission = permission_mod.createContext(.default, std.testing.allocator);
    permission.no_interactive_prompt = true;
    const previous = enterNonInteractivePermissionBoundary(&permission);
    restoreInteractivePermissionBoundary(&permission, previous);
    try std.testing.expect(permission.no_interactive_prompt);
}

test "headless tool policy intersects exact CLI denies with its parent" {
    const Parent = struct {
        var sentinel: u8 = 0;
        fn allowsTool(_: *const anyopaque, name: []const u8) bool {
            return !std.mem.eql(u8, name, "Write");
        }
        fn allowsInvocation(_: *const anyopaque, name: []const u8, _: []const u8) bool {
            return !std.mem.eql(u8, name, "Write");
        }
    };
    var policy = HeadlessToolPolicy{
        .disallowed_rules = " TeamCreate, Bash(git push *), Agent ",
        .parent = .{
            .ctx = @ptrCast(&Parent.sentinel),
            .allowsToolFn = Parent.allowsTool,
            .allowsInvocationFn = Parent.allowsInvocation,
        },
    };
    const execution = policy.executionPolicy();
    try std.testing.expect(!execution.allowsTool("ScheduleWakeup"));
    try std.testing.expect(!execution.allowsInvocation("ScheduleWakeup", "{}"));
    try std.testing.expect(!execution.allowsTool("TeamCreate"));
    try std.testing.expect(!execution.allowsInvocation("Agent", "{}"));
    try std.testing.expect(!execution.allowsTool("Write"));
    try std.testing.expect(execution.allowsTool("Bash"));
    try std.testing.expect(execution.allowsInvocation("Bash", "{\"command\":\"git status\"}"));
    try std.testing.expect(execution.allowsTool("KgRecall"));
}

/// Run 文本 + 它到底是什么。text 借自 ledger(不 owned);null = core 没定性出任何可见输出,
/// 调用方退回 lastAssistantText(兜底:嵌入方没挂账本,或本 Run 只产出过 commentary)。
pub const RunText = struct {
    text: ?[]const u8,
    /// "final"(完成的结果)| "partial"(可见但未完成)| "unclassified"(兜底取到的
    /// conversation 尾条文本,core 没把它定性成结果)| "none"(没有可见输出)。
    kind: []const u8,
};

pub fn projectRunText(ledger: *const output_semantics.Ledger) RunText {
    if (ledger.finalText()) |t| return .{ .text = t, .kind = "final" };
    // 中断/错误/限额停机产生的可见文本:照打给用户,但明确不是完成的结果。
    if (ledger.partialText()) |t| return .{ .text = t, .kind = "partial" };
    return .{ .text = null, .kind = "none" };
}

/// 兜底路径的诚实标注:core 没定性出结果,但 conversation 尾条还有文本(例如整个 Run 只产出
/// commentary 后撞 max_turns)。**不能沿用 "none"**——那等于一边说"没有可见输出"一边把文本
/// 打进同一条 receipt。
fn fallbackTextKind(text: []const u8) []const u8 {
    return if (text.len == 0) "none" else "unclassified";
}

/// 把 conversation 最后一条 assistant message 的所有 text block 拼起来（owned）。
pub fn lastAssistantText(conv: *const @import("metacodes-internal").core.conversation.Conversation, allocator: std.mem.Allocator) ![]const u8 {
    var i: usize = conv.messages.items.len;
    while (i > 0) {
        i -= 1;
        const m = conv.messages.items[i];
        if (m.role != .assistant) continue;
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        for (m.blocks) |b| {
            switch (b) {
                .text => |t| try buf.appendSlice(allocator, t),
                else => {},
            }
        }
        // A breaker finalization provider may ignore the empty tool set and
        // return only tool_use. Fall back to the preceding assistant prose
        // instead of replacing useful partial work with an empty final result.
        if (buf.items.len == 0) {
            buf.deinit(allocator);
            continue;
        }
        return buf.toOwnedSlice(allocator);
    }
    return allocator.dupe(u8, "");
}

/// NDJSON：一行 result 事件。包含最终文本、stop_reason、turns、tool_calls、usage。
fn emitJson(
    allocator: std.mem.Allocator,
    final_text: []const u8,
    text_kind: []const u8,
    changes: ?*@import("metacodes-internal").core.file_change.Journal,
    integrity: ?*const test_integrity_mod.Report,
    mcp_unavailable: []const McpUnavailable,
    sandbox: ?sandbox_exec.Presence,
    timed_out_seconds: ?u64,
    result: agent_loop.RunResult,
    usage: *const app_mod.UsageTotals,
    model: []const u8,
) !void {
    const plain = try buildResultLineWithTimeout(allocator, final_text, text_kind, changes, integrity, mcp_unavailable, timed_out_seconds, result, usage, model);
    defer allocator.free(plain);
    const line = try withSandbox(allocator, plain, sandbox);
    defer allocator.free(line);
    writeStdout(line);
}

pub fn withSandbox(allocator: std.mem.Allocator, line: []const u8, sandbox: ?sandbox_exec.Presence) error{OutOfMemory}![]u8 {
    const present = sandbox orelse return allocator.dupe(u8, line);
    return std.fmt.allocPrint(allocator, "{s},\"sandbox\":\"{s}\"}}\n", .{ line[0 .. line.len - "}\n".len], @tagName(present) });
}

/// 构造 result NDJSON 行(owned,含尾部 \n)。提 pub 供 L2 断言格式,不直接写 stdout。
pub fn buildResultLine(
    allocator: std.mem.Allocator,
    final_text: []const u8,
    /// 输出语义(见 core/output_semantics.zig):"final" = 完成的结果;"partial" = 可见但未完成
    /// (中断/API 错误/限额);"none" = 本 Run 没有可见输出。消费者不必再从 stop_reason 猜。
    text_kind: []const u8,
    /// 本 Run 的文件修改账本(见 core/file_change.zig)。非 null → 结果行带 `file_changes`
    /// 信封(`{schema_version, truncated, changes[]}`,由该模块自己拼,不在这里散装),
    /// 消费者拿实际改动不解析 tool_result 里的工具私有 gitDiff。
    changes: ?*@import("metacodes-internal").core.file_change.Journal,
    /// Test-integrity end state (core/test_integrity.zig). Filled → the line
    /// carries a `test_integrity` object; unfilled or null → no field.
    integrity: ?*const test_integrity_mod.Report,
    mcp_unavailable: []const McpUnavailable,
    result: agent_loop.RunResult,
    usage: *const app_mod.UsageTotals,
    model: []const u8,
) ![]u8 {
    return buildResultLineWithTimeout(allocator, final_text, text_kind, changes, integrity, mcp_unavailable, null, result, usage, model);
}

pub fn buildResultLineWithTimeout(
    allocator: std.mem.Allocator,
    final_text: []const u8,
    text_kind: []const u8,
    changes: ?*@import("metacodes-internal").core.file_change.Journal,
    integrity: ?*const test_integrity_mod.Report,
    mcp_unavailable: []const McpUnavailable,
    timed_out_seconds: ?u64,
    result: agent_loop.RunResult,
    usage: *const app_mod.UsageTotals,
    model: []const u8,
) ![]u8 {
    const stop = if (timed_out_seconds != null) "timeout" else switch (result.stop_reason) {
        .end_turn => "end_turn",
        .max_turns => "max_turns",
        .aborted => "aborted",
        .api_error => "api_error",
        .tool_error => "tool_error",
        .tool_loop => "tool_loop",
        .suspended => "suspended",
        .backgrounded => "backgrounded", // headless 不会转后台,但 switch 须穷尽
        .budget => "budget",
        // 续写预算耗尽后最后一轮仍被 token 上限截断且没有 tool_use(见 agent_loop
        // MAX_CONTINUATIONS):一个显式的失败终态,不能当作 end_turn。该轮有可见正文时
        // 正文照样交付,text_kind=partial(#394)。
        .max_tokens_exhausted => "max_tokens_exhausted",
        // The stall gate stopped a run that kept returning nothing new: a
        // controlled stop (exit 0), distinct from the environment breaker.
        .stalled => "stalled",
    };
    const cost = usage.costUsd(model);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try aw.writer.print(
        \\{{"type":"result","stop_reason":"{s}","turns":{d},"tool_calls":{d},"continuations":{d},"input_tokens":{d},"output_tokens":{d},"cache_read_input_tokens":{d},"cache_creation_input_tokens":{d},"cost_usd":{d:.6},"usage_status":"{s}","text":
    , .{
        stop,
        result.turns,
        result.tool_calls,
        // max_tokens 续写次数:续写后的正文是无缝拼接,没有这个数消费者看不出回答被截断过。
        result.continuations,
        usage.input_tokens,
        usage.output_tokens,
        usage.cache_read_input_tokens,
        usage.cache_creation_input_tokens,
        cost,
        @tagName(result.usage_status),
    });
    // 规范编码器(util/json.zig):非法 UTF-8 字节 → U+FFFD。std.json 的 encodeJsonString 默认
    // 原样透传 0x80..0xFF,二进制工具输出混进最终文本会让整行无法严格解码。
    try util_json.writeJsonString(&aw.writer, final_text);
    try aw.writer.writeAll(",\"text_kind\":");
    try util_json.writeJsonString(&aw.writer, text_kind);
    if (changes) |journal| {
        const file_change = @import("metacodes-internal").core.file_change;
        const records = journal.acquire();
        defer journal.release();
        try aw.writer.writeAll(",\"file_changes\":");
        try file_change.writeJsonEnvelope(&aw.writer, records, journal.truncated);
    }
    if (integrity) |report| if (report.filled) {
        try aw.writer.writeAll(",\"test_integrity\":");
        try report.writeJson(&aw.writer);
    };
    if (mcp_unavailable.len != 0) {
        try aw.writer.writeAll(",\"mcp_unavailable\":[");
        for (mcp_unavailable, 0..) |server, index| {
            if (index != 0) try aw.writer.writeByte(',');
            try aw.writer.writeAll("{\"name\":");
            try util_json.writeJsonString(&aw.writer, server.name);
            try aw.writer.writeAll(",\"detail\":");
            try util_json.writeJsonString(&aw.writer, server.detail);
            try aw.writer.writeByte('}');
        }
        try aw.writer.writeByte(']');
    }
    if (timed_out_seconds) |seconds| {
        try aw.writer.print(",\"timeout_seconds\":{d},\"error\":\"timed out after {d} s\"", .{ seconds, seconds });
    }
    try aw.writer.writeAll("}\n");
    return try aw.toOwnedSlice();
}

pub fn mcpUnavailableNotice(allocator: std.mem.Allocator, servers: []const McpUnavailable) !?[]u8 {
    if (servers.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (servers) |server| try out.writer.print("warning: MCP server '{s}' did not connect: {s}\n", .{ server.name, server.detail });
    return try out.toOwnedSlice();
}

fn printMissingSandboxNotice(settings: ?*const @import("metacodes-internal").sandbox.config.SandboxSettings) void {
    if (sandbox_exec.presence(settings) != .unavailable) return;
    std.debug.print("{s}\n", .{if (sandbox_exec.runsWithoutSandbox(settings)) sandbox_exec.missingSandboxNotice() else sandbox_exec.refusedRunNotice()});
}

fn printMcpUnavailableNotice(allocator: std.mem.Allocator, servers: []const McpUnavailable) void {
    const notice = (mcpUnavailableNotice(allocator, servers) catch return) orelse return;
    defer allocator.free(notice);
    std.debug.print("{s}", .{notice});
}

fn printStallNotice(allocator: std.mem.Allocator, report: stall_gate_mod.Report) void {
    const notice = stall_gate_mod.renderStopNotice(allocator, report) catch return;
    defer allocator.free(notice);
    std.debug.print("{s}\n", .{notice});
}

/// Plain-text mode keeps stdout for the answer; the integrity notice goes to
/// stderr, where a person running the command still sees it.
fn printIntegrityNotice(allocator: std.mem.Allocator, report: *const test_integrity_mod.Report) void {
    const notice = (report.renderNotice(allocator) catch return) orelse return;
    defer allocator.free(notice);
    std.debug.print("{s}\n", .{notice});
}

/// Why a failed Run stopped, for a plain-text caller, who has no result line to
/// read it from. The exit code alone cannot tell these failures apart (#417).
/// Every stop reason is decided here, so a new one has to choose.
fn stopNotice(buf: []u8, stop_reason: agent_loop.StopReason, continuations: u32) ?[]const u8 {
    return switch (stop_reason) {
        .max_tokens_exhausted => std.fmt.bufPrint(
            buf,
            "error: stopped (max_tokens_exhausted): the reply was still cut off at the output token limit after {d} continuations, so any text on stdout is incomplete.",
            .{continuations},
        ) catch unreachable,
        .aborted => "error: stopped (aborted): the run was interrupted, so any text on stdout is incomplete.",
        .tool_error => "error: stopped (tool_error): a tool failed in a way that cannot be retried, so any text on stdout is incomplete.",
        // The provider and agent logs have already said why on stderr.
        .api_error => null,
        // Announced by the suspend line and the stall notice.
        .suspended, .stalled => null,
        // Controlled stops exit 0, and headless never moves to the background.
        .end_turn, .max_turns, .budget, .tool_loop, .backgrounded => null,
    };
}

const STOP_NOTICE_BUF_LEN = 200;

const TRUNCATED_TOOL_CALLS_NOTICE = "error: stopped (max_tokens_exhausted): the model's tool calls were cut off at the output token limit several times in a row and were not run. Ask for smaller steps, or raise --max-tokens.";

/// Plain-text mode only: `--json` reports the stop in its result line.
fn printStopNotice(result: agent_loop.RunResult, abort_reason: AbortReason) void {
    if (result.tool_calls_truncated) {
        std.debug.print("{s}\n", .{TRUNCATED_TOOL_CALLS_NOTICE});
        return;
    }
    var buf: [STOP_NOTICE_BUF_LEN]u8 = undefined;
    if (runStopNotice(&buf, result.stop_reason, abort_reason, result.continuations)) |notice| std.debug.print("{s}\n", .{notice});
}

const API_ERROR_NOTICE_BUF_LEN = 1280;

pub fn formatApiErrorNotice(buf: []u8, detail: @import("metacodes-internal").api.model_error.Detail) ?[]const u8 {
    const show = switch (detail.category) {
        .stream_interrupted, .connection, .unexpected_html => true,
        .timeout, .invalid_request => detail.http_status == null,
        else => false,
    };
    if (!show) return null;
    const view = detail.view();
    const attempt_word = if (view.attempts == 1) "attempt" else "attempts";
    const msg = if (view.message.len > 0) view.message else "The model request failed without further detail.";
    if (view.elapsed_ms >= 1000) {
        var dur_buf: [32]u8 = undefined;
        const dur = formatShortDuration(&dur_buf, view.elapsed_ms);
        return std.fmt.bufPrint(
            buf,
            "error: stopped (api_error, {s}, {d} {s}, {s}): {s}",
            .{ @tagName(view.category), view.attempts, attempt_word, dur, msg },
        ) catch std.fmt.bufPrint(
            buf,
            "error: stopped (api_error, {s}, {d} {s}, {s})",
            .{ @tagName(view.category), view.attempts, attempt_word, dur },
        ) catch null;
    }
    return std.fmt.bufPrint(
        buf,
        "error: stopped (api_error, {s}, {d} {s}): {s}",
        .{ @tagName(view.category), view.attempts, attempt_word, msg },
    ) catch std.fmt.bufPrint(
        buf,
        "error: stopped (api_error, {s}, {d} {s})",
        .{ @tagName(view.category), view.attempts, attempt_word },
    ) catch null;
}

fn printApiErrorNotice(detail_opt: ?@import("metacodes-internal").api.model_error.Detail) void {
    const detail = detail_opt orelse return;
    var buf: [API_ERROR_NOTICE_BUF_LEN]u8 = undefined;
    if (formatApiErrorNotice(&buf, detail)) |notice| std.debug.print("{s}\n", .{notice});
}

test "formatApiErrorNotice renders readable cause and attempt count for stream drops and connection failures" {
    const model_error = @import("metacodes-internal").api.model_error;
    var buf: [API_ERROR_NOTICE_BUF_LEN]u8 = undefined;

    var capture = model_error.Capture{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();

    model_error.noteAttempt();
    model_error.noteResponseHead(200, "req_1", null, "");
    model_error.noteStreamReadError(error.RequestFailed);
    var detail: model_error.Detail = .{};
    capture.finish(&detail);
    try std.testing.expectEqualStrings(
        "error: stopped (api_error, stream_interrupted, 1 attempt): The connection dropped while the response was streaming.",
        formatApiErrorNotice(&buf, detail).?,
    );

    model_error.noteAttempt();
    capture.finish(&detail);
    try std.testing.expectEqualStrings(
        "error: stopped (api_error, stream_interrupted, 2 attempts): The connection dropped while the response was streaming.",
        formatApiErrorNotice(&buf, detail).?,
    );

    model_error.noteTransportFailure(.connection, .retryable, "Could not reach the model endpoint: ConnectionRefused.");
    capture.finish(&detail);
    try std.testing.expectEqualStrings(
        "error: stopped (api_error, connection, 2 attempts): Could not reach the model endpoint: ConnectionRefused.",
        formatApiErrorNotice(&buf, detail).?,
    );

    model_error.noteTransportFailure(.timeout, .retryable, "No response head within 30000 ms.");
    capture.finish(&detail);
    try std.testing.expectEqualStrings(
        "error: stopped (api_error, timeout, 2 attempts): No response head within 30000 ms.",
        formatApiErrorNotice(&buf, detail).?,
    );

    model_error.noteResponseHead(529, "req_529", null, "");
    model_error.noteHttpFailure(529, "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}");
    capture.finish(&detail);
    try std.testing.expect(formatApiErrorNotice(&buf, detail) == null);

    model_error.noteResponseHead(200, "req_html", null, "");
    model_error.noteUnexpectedHtml(200);
    capture.finish(&detail);
    const html_notice = formatApiErrorNotice(&buf, detail) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "error: stopped (api_error, unexpected_html, 2 attempts): Received an HTML web page instead of a model response. Check whether Wi-Fi sign-in is required or a proxy intercepted the connection.",
        html_notice,
    );
}

test "formatApiErrorNotice emits pre-send invalid_request URL diagnostics and suppresses HTTP status responses" {
    const model_error = @import("metacodes-internal").api.model_error;
    var buf: [API_ERROR_NOTICE_BUF_LEN]u8 = undefined;

    var capture = model_error.Capture{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();

    model_error.noteAttempt();
    model_error.noteTransportFailureWithCode(
        .invalid_request,
        .not_retryable,
        "invalid_endpoint_url",
        "The model endpoint URL format is invalid; check --base-url or your endpoint configuration and use a complete http:// or https:// address.",
    );
    var detail: model_error.Detail = .{};
    capture.finish(&detail);
    const url_notice = formatApiErrorNotice(&buf, detail) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "error: stopped (api_error, invalid_request, 1 attempt): The model endpoint URL format is invalid; check --base-url or your endpoint configuration and use a complete http:// or https:// address.",
        url_notice,
    );

    model_error.noteResponseHead(400, "req_400", null, "");
    model_error.noteHttpFailure(400, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad param\"}}");
    capture.finish(&detail);
    try std.testing.expect(formatApiErrorNotice(&buf, detail) == null);

    model_error.noteTransportFailureWithCode(
        .connection,
        .retryable,
        "dns_lookup_failed",
        "Could not resolve the model endpoint domain name (DNS lookup failed); check your network connection, DNS settings, or endpoint URL.",
    );
    capture.finish(&detail);
    detail.attempts = 53;
    detail.elapsed_ms = 600_000;
    try std.testing.expectEqualStrings(
        "error: stopped (api_error, connection, 53 attempts, 10m): Could not resolve the model endpoint domain name (DNS lookup failed); check your network connection, DNS settings, or endpoint URL.",
        formatApiErrorNotice(&buf, detail).?,
    );

    model_error.clearFailure();
    model_error.noteRequestError(error.AccessDenied);
    capture.finish(&detail);
    const blocked_notice = formatApiErrorNotice(&buf, detail) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, blocked_notice, "firewall") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocked_notice, "AccessDenied") == null);

    model_error.clearFailure();
    model_error.noteStreamError("{\"error\":{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"message\":\"Input exceeds the context limit (150000 tokens).\"}}");
    capture.finish(&detail);
    try std.testing.expect(formatApiErrorNotice(&buf, detail) == null);
}

const AbortReason = @import("metacodes-internal").util.abort.Reason;

const EVALUATION_BUDGET_NOTICE = "error: stopped (budget): the evaluation budget cannot cover another model request, so the run ended before it finished.";

fn stoppedByEvaluationBudget(stop_reason: agent_loop.StopReason, abort_reason: AbortReason) bool {
    return stop_reason == .budget and abort_reason == .evaluation_budget;
}

fn runStopNotice(buf: []u8, stop_reason: agent_loop.StopReason, abort_reason: AbortReason, continuations: u32) ?[]const u8 {
    if (stoppedByEvaluationBudget(stop_reason, abort_reason)) return EVALUATION_BUDGET_NOTICE;
    return stopNotice(buf, stop_reason, continuations);
}

pub fn runExitCode(stop_reason: agent_loop.StopReason, abort_reason: AbortReason) u8 {
    if (stoppedByEvaluationBudget(stop_reason, abort_reason)) return 1;
    return exitCodeFor(stop_reason);
}

test "a Run the evaluation budget stopped exits 1 with a notice; any other budget stop still exits 0" {
    var buf: [STOP_NOTICE_BUF_LEN]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 1), runExitCode(.budget, .evaluation_budget));
    try std.testing.expectEqualStrings(EVALUATION_BUDGET_NOTICE, runStopNotice(&buf, .budget, .evaluation_budget, 0).?);
    try std.testing.expect(EVALUATION_BUDGET_NOTICE.len <= STOP_NOTICE_BUF_LEN);
    for (std.enums.values(AbortReason)) |abort_reason| {
        if (abort_reason == .evaluation_budget) continue;
        try std.testing.expectEqual(@as(u8, 0), runExitCode(.budget, abort_reason));
        try std.testing.expect(runStopNotice(&buf, .budget, abort_reason, 0) == null);
    }
    for (std.enums.values(agent_loop.StopReason)) |stop_reason| {
        if (stop_reason == .budget) continue;
        for (std.enums.values(AbortReason)) |abort_reason| {
            try std.testing.expectEqual(exitCodeFor(stop_reason), runExitCode(stop_reason, abort_reason));
            var observed_buf: [STOP_NOTICE_BUF_LEN]u8 = undefined;
            const expected = stopNotice(&buf, stop_reason, 3);
            const observed = runStopNotice(&observed_buf, stop_reason, abort_reason, 3);
            try std.testing.expectEqual(expected == null, observed == null);
            if (observed) |notice| try std.testing.expectEqualStrings(expected.?, notice);
        }
    }
}

test "stopNotice speaks for each failure with no diagnostic of its own, and only those" {
    var buf: [STOP_NOTICE_BUF_LEN]u8 = undefined;
    try std.testing.expectEqualStrings(
        "error: stopped (max_tokens_exhausted): the reply was still cut off at the output token limit after 4294967295 continuations, so any text on stdout is incomplete.",
        stopNotice(&buf, .max_tokens_exhausted, std.math.maxInt(u32)).?,
    );
    for (std.enums.values(agent_loop.StopReason)) |stop_reason| {
        const has_notice = stopNotice(&buf, stop_reason, 3) != null;
        const expected = switch (stop_reason) {
            .max_tokens_exhausted, .aborted, .tool_error => true,
            else => false,
        };
        try std.testing.expectEqual(expected, has_notice);
        // A controlled stop never reads as a failure.
        if (exitCodeFor(stop_reason) == 0) try std.testing.expect(!has_notice);
    }
    try std.testing.expect(std.mem.indexOf(u8, stopNotice(&buf, .tool_error, 0).?, "tool_error") != null);
}

/// 退出码逻辑(提 pub 供 L2):受控停止 → 0;suspended → 2(挂起待恢复,非失败);
/// 其它(api/tool error、max_tokens_exhausted 或 aborted)→ 1。
pub fn exitCodeFor(stop_reason: agent_loop.StopReason) u8 {
    return switch (stop_reason) {
        .end_turn, .max_turns, .budget, .tool_loop, .stalled => 0,
        .suspended => 2, // 挂起待恢复:区别于完成(0)与失败(1)
        else => 1,
    };
}

fn writeStdout(bytes: []const u8) void {
    _ = pfs.writeAll(1, bytes); // 可移植(POSIX write / Windows _write),fd 1=stdout
}

/// --stream-json 的 stdout sink(fd 1 直写,一行一次调用,无缓冲即最实时)。
fn stdoutStreamWrite(_: *anyopaque, line: []const u8) void {
    writeStdout(line);
}
var stdout_stream_sink_ctx: u8 = 0;
fn stdoutStreamSink() stream_json_mod.Sink {
    return .{ .ctx = @ptrCast(&stdout_stream_sink_ctx), .writeFn = &stdoutStreamWrite };
}

test "lastAssistantText extracts trailing assistant text" {
    const a = std.testing.allocator;
    var conv = @import("metacodes-internal").core.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    try conv.appendText(.assistant, "hello there");
    const t = try lastAssistantText(&conv, a);
    defer a.free(t);
    try std.testing.expectEqualStrings("hello there", t);
}

test "lastAssistantText empty when no assistant" {
    const a = std.testing.allocator;
    var conv = @import("metacodes-internal").core.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hi");
    const t = try lastAssistantText(&conv, a);
    defer a.free(t);
    try std.testing.expectEqualStrings("", t);
}

test "buildImageUserMessage: 文件 → text+image 按序构造(MIME/base64 正确)" {
    const a = std.testing.allocator;
    var tmp_buf: [512]u8 = undefined;
    const dir = @import("metacodes-internal").tools.test_tmp.dir(&tmp_buf);
    const path = try std.fmt.allocPrint(a, "{s}/cc-headless-img-test.png", .{dir});
    defer a.free(path);
    {
        const fd = pfs.openZ(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600) catch return error.SkipZigTest;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "\x89PNG\r\n\x1a\n");
    }
    defer @import("metacodes-internal").util.fs.testing.rmrfBestEffort(path);

    var paths_nul: std.ArrayList(u8) = .empty;
    defer paths_nul.deinit(a);
    try paths_nul.appendSlice(a, path);

    const m = try buildImageUserMessage(a, "看图", paths_nul.items);
    defer m.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), m.blocks.len);
    try std.testing.expectEqualStrings("看图", m.blocks[0].text);
    try std.testing.expectEqualStrings("image/png", m.blocks[1].image.media_type);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", m.blocks[1].image.data);
}

test "buildImageUserMessage: 不识别扩展名/空路径段 → 显式错误(不静默跳过)" {
    const a = std.testing.allocator;
    try std.testing.expectError(
        error.UnsupportedImageType,
        buildImageUserMessage(a, "t", "note.txt"),
    );
    try std.testing.expectError(
        error.EmptyImagePath,
        buildImageUserMessage(a, "t", ""),
    );
    try std.testing.expectError(
        error.FileNotFound,
        buildImageUserMessage(a, "t", "/definitely/not/there.png"),
    );
}

test "buildImageUserMessage rejects non-image .png and relabels JPEG bytes in .png" {
    const a = std.testing.allocator;
    var tmp_buf: [512]u8 = undefined;
    const dir = @import("metacodes-internal").tools.test_tmp.dir(&tmp_buf);

    const text_path = try std.fmt.allocPrint(a, "{s}/cc-headless-text-mismatch.png", .{dir});
    defer a.free(text_path);
    {
        const fd = pfs.openZ(text_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600) catch return error.SkipZigTest;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "Preview unavailable. This is a synthetic test placeholder.\n");
    }
    defer @import("metacodes-internal").util.fs.testing.rmrfBestEffort(text_path);
    try std.testing.expectError(error.ImageContentMismatch, buildImageUserMessage(a, "t", text_path));

    const jpeg_path = try std.fmt.allocPrint(a, "{s}/cc-headless-jpeg-relabel.png", .{dir});
    defer a.free(jpeg_path);
    {
        const fd = pfs.openZ(jpeg_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600) catch return error.SkipZigTest;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, &[_]u8{ 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10 });
    }
    defer @import("metacodes-internal").util.fs.testing.rmrfBestEffort(jpeg_path);

    const m = try buildImageUserMessage(a, "看图", jpeg_path);
    defer m.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), m.blocks.len);
    try std.testing.expectEqualStrings("image/jpeg", m.blocks[1].image.media_type);
    try std.testing.expectEqualStrings("/9j/4AAQ", m.blocks[1].image.data);
}

test "buildImageUserMessage refuses an image path that names a device" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(std.testing.io, "/dev/null", "shot.png", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.join(a, &.{ root, "shot.png" });
    defer a.free(path);
    try std.testing.expectError(error.NotRegularFile, buildImageUserMessage(a, "t", path));
}

test "headless ensureRunControlLean skips when no active rules and writes stderr only on failure" {
    const a = std.testing.allocator;
    const ppaths = @import("metacodes-internal").platform.paths;
    const lean_config = @import("metacodes-internal").formal.lean_config;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const session_dir = try std.fs.path.join(a, &.{ root, "session" });
    defer a.free(session_dir);

    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
    ppaths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    defer {
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
        ppaths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    }

    const Capture = struct {
        lines: usize = 0,
        last: [std.fs.max_path_bytes + 512]u8 = undefined,
        last_len: usize = 0,
        fn write(ctx: ?*anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.lines += 1;
            const n = @min(line.len, self.last.len);
            @memcpy(self.last[0..n], line[0..n]);
            self.last_len = n;
        }
    };

    var clean_cap = Capture{};
    try std.testing.expect(ensureRunControlLean(a, session_dir, root, root, true, null, .{
        .prefix_dir = root,
        .state_root = root,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }, &clean_cap, Capture.write));
    try std.testing.expectEqual(@as(usize, 0), clean_cap.lines);

    var missing_state_cap = Capture{};
    try std.testing.expect(!ensureRunControlLean(a, session_dir, null, root, true, null, .{
        .prefix_dir = root,
        .state_root = "",
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }, &missing_state_cap, Capture.write));
    try std.testing.expectEqual(@as(usize, 1), missing_state_cap.lines);
    try std.testing.expect(std.mem.indexOf(u8, missing_state_cap.last[0..missing_state_cap.last_len], "ProjectRulesStateRootUnavailable") != null);

    try tmp.dir.createDirPath(std.testing.io, "project-rules");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project-rules/active.json", .data = "{}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = "{\"lean_kernel\":{\"auto_download\":false}}" });

    var fail_cap = Capture{};
    try std.testing.expect(!ensureRunControlLean(a, session_dir, root, root, true, null, .{
        .prefix_dir = root,
        .state_root = root,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }, &fail_cap, Capture.write));
    try std.testing.expectEqual(@as(usize, 1), fail_cap.lines);
    const err_line = fail_cap.last[0..fail_cap.last_len];
    try std.testing.expect(std.mem.indexOfScalar(u8, err_line, '\n') == null);
    try std.testing.expect(std.mem.indexOf(u8, err_line, "project rule activation") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_line, "metacodes doctor") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_line, root) != null);
    try std.testing.expect(std.mem.indexOf(u8, err_line, "metacodes lean install --from") != null);

    const split_state = try std.fs.path.join(a, &.{ root, "split-state" });
    defer a.free(split_state);
    const split_sessions = try std.fs.path.join(a, &.{ root, "split-sessions" });
    defer a.free(split_sessions);
    const split_project = try std.fs.path.join(a, &.{ root, "split-work" });
    defer a.free(split_project);
    try @import("metacodes-internal").util.fs.mkdirParents(split_project);
    try @import("metacodes-internal").util.fs.mkdirParents(split_state);
    const transcript = @import("metacodes-internal").core.transcript;
    const split_session_dir = try transcript.sessionDir(a, .{ .path = split_sessions }, split_project, @import("metacodes-internal").core.session_id.SessionId.fromSlice("0123456789abcdef0123456c").?);
    defer a.free(split_session_dir);
    try @import("metacodes-internal").util.fs.mkdirParents(split_session_dir);
    const cwd_hash = try transcript.sessionCwdHash(a, split_project);
    const split_rules_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/project-rules", .{ split_state, cwd_hash[0..] });
    defer a.free(split_rules_dir);
    try @import("metacodes-internal").util.fs.mkdirParents(split_rules_dir);
    const split_active = try std.fs.path.join(a, &.{ split_rules_dir, "active.json" });
    defer a.free(split_active);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = split_active, .data = "{}" });
    const split_cfg = try std.fs.path.join(a, &.{ split_state, "config.json" });
    defer a.free(split_cfg);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = split_cfg, .data = "{\"lean_kernel\":{\"auto_download\":false}}" });

    var split_cap = Capture{};
    try std.testing.expect(!ensureRunControlLean(a, split_session_dir, split_state, split_project, true, null, .{
        .prefix_dir = root,
        .state_root = split_state,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }, &split_cap, Capture.write));
    try std.testing.expectEqual(@as(usize, 1), split_cap.lines);
    try std.testing.expect(std.mem.indexOf(u8, split_cap.last[0..split_cap.last_len], split_rules_dir) != null);
    try std.testing.expect(std.mem.indexOf(u8, split_cap.last[0..split_cap.last_len], "metacodes lean install --from") != null);
}

test "headless openRunControl names the resolved active rules directory on activation refusal" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const project_root = try std.fs.path.join(allocator, &.{ root, "workspace" });
    defer allocator.free(project_root);
    const state_root = try std.fs.path.join(allocator, &.{ root, "state" });
    defer allocator.free(state_root);
    const session_dir = try std.fs.path.join(allocator, &.{ root, "session" });
    defer allocator.free(session_dir);
    try @import("metacodes-internal").util.fs.mkdirParents(project_root);
    try @import("metacodes-internal").util.fs.mkdirParents(state_root);
    try @import("metacodes-internal").util.fs.mkdirParents(session_dir);
    const hash = try @import("metacodes-internal").core.transcript.sessionCwdHash(allocator, project_root);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer allocator.free(rules_dir);
    try @import("metacodes-internal").util.fs.mkdirParents(rules_dir);
    const active_path = try std.fs.path.join(allocator, &.{ rules_dir, "active.json" });
    defer allocator.free(active_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = active_path, .data = "{}" });
    try platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", "relative-kernel");
    defer platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};

    const Capture = struct {
        last: [std.fs.max_path_bytes + 512]u8 = undefined,
        len: usize = 0,
        fn write(ctx: ?*anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.len = @min(line.len, self.last.len);
            @memcpy(self.last[0..self.len], line[0..self.len]);
        }
    };
    var capture = Capture{};
    const sid = @import("metacodes-internal").core.session_id.SessionId.fromSlice("0123456789abcdef0123456c").?;
    const control = openRunControlFor(allocator, .{
        .session_dir = session_dir,
        .state_root = state_root,
        .project_root = project_root,
        .cwd = project_root,
        .legacy_root = null,
    }, sid, null, &capture, Capture.write);
    if (control) |value| {
        value.deinit();
        return error.TestUnexpectedResult;
    }
    const notice = capture.last[0..capture.len];
    try std.testing.expect(std.mem.indexOf(u8, notice, rules_dir) != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, project_root) == null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "Lean component configuration is invalid") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "metacodes doctor") != null);
}

test "headless ensureRunControlLeanFor names the other active rules it does not enforce" {
    const a = std.testing.allocator;
    const ppaths = @import("metacodes-internal").platform.paths;
    const lean_config = @import("metacodes-internal").formal.lean_config;
    const transcript = @import("metacodes-internal").core.transcript;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
    ppaths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    defer {
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
        ppaths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    }

    const repo = try std.fs.path.join(arena, &.{ root, "repo" });
    const sub = try std.fs.path.join(arena, &.{ repo, "sub" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    try @import("metacodes-internal").util.fs.mkdirParents(try std.fs.path.join(arena, &.{ repo, ".git" }));
    try @import("metacodes-internal").util.fs.mkdirParents(sub);
    const session_dir = try transcript.sessionDir(arena, .{ .path = try std.fs.path.join(arena, &.{ root, "sessions" }) }, sub, @import("metacodes-internal").core.session_id.SessionId.fromSlice("0123456789abcdef0123456d").?);
    try @import("metacodes-internal").util.fs.mkdirParents(session_dir);
    const repo_hash = try transcript.sessionCwdHash(arena, repo);
    const sub_hash = try transcript.sessionCwdHash(arena, sub);
    const repo_rules = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state, repo_hash[0..] });
    const sub_rules = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state, sub_hash[0..] });
    for ([_][]const u8{ repo_rules, sub_rules }, [_][]const u8{ "{\"revision\":1}", "{\"revision\":2}" }) |dir, body| {
        try @import("metacodes-internal").util.fs.mkdirParents(dir);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ dir, "active.json" }), .data = body });
    }
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ state, "config.json" }), .data = "{\"lean_kernel\":{\"auto_download\":false}}" });

    const Lines = struct {
        items: [4][2048]u8 = undefined,
        lens: [4]usize = .{ 0, 0, 0, 0 },
        count: usize = 0,
        fn write(ctx: ?*anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count == self.items.len) return;
            const n = @min(line.len, self.items[self.count].len);
            @memcpy(self.items[self.count][0..n], line[0..n]);
            self.lens[self.count] = n;
            self.count += 1;
        }
    };
    var lines = Lines{};
    _ = ensureRunControlLeanFor(a, .{
        .session_dir = session_dir,
        .state_root = state,
        .project_root = repo,
        .cwd = sub,
        .legacy_root = null,
    }, true, null, .{
        .prefix_dir = root,
        .state_root = state,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }, &lines, Lines.write, null);
    try std.testing.expect(lines.count >= 1);
    const notice = lines.items[0][0..lines.lens[0]];
    try std.testing.expect(std.mem.indexOf(u8, notice, "not enforced") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, repo_hash[0..]) != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, sub_hash[0..]) != null);
}

test "headless ensureRunControlLeanFor says which other rules location it could not check" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const ppaths = @import("metacodes-internal").platform.paths;
    const lean_config = @import("metacodes-internal").formal.lean_config;
    const transcript = @import("metacodes-internal").core.transcript;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
    ppaths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    defer {
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
        ppaths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    }

    const repo = try std.fs.path.join(arena, &.{ root, "repo" });
    const sub = try std.fs.path.join(arena, &.{ repo, "sub" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    try @import("metacodes-internal").util.fs.mkdirParents(try std.fs.path.join(arena, &.{ repo, ".git" }));
    try @import("metacodes-internal").util.fs.mkdirParents(sub);
    const session_dir = try transcript.sessionDir(arena, .{ .path = try std.fs.path.join(arena, &.{ root, "sessions" }) }, sub, @import("metacodes-internal").core.session_id.SessionId.fromSlice("0123456789abcdef0123456e").?);
    try @import("metacodes-internal").util.fs.mkdirParents(session_dir);
    const repo_hash = try transcript.sessionCwdHash(arena, repo);
    const sub_hash = try transcript.sessionCwdHash(arena, sub);
    const repo_rules = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state, repo_hash[0..] });
    try @import("metacodes-internal").util.fs.mkdirParents(repo_rules);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ repo_rules, "active.json" }), .data = "{\"revision\":1}" });
    const guarded = try std.fmt.allocPrintSentinel(arena, "{s}/projects/{s}", .{ state, sub_hash[0..] }, 0);
    try @import("metacodes-internal").util.fs.mkdirParents(guarded);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ state, "config.json" }), .data = "{\"lean_kernel\":{\"auto_download\":false}}" });
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(guarded.ptr, 0));
    defer _ = pfs.chmod(guarded.ptr, 0o700);

    const Lines = struct {
        items: [4][2048]u8 = undefined,
        lens: [4]usize = .{ 0, 0, 0, 0 },
        count: usize = 0,
        fn write(ctx: ?*anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count == self.items.len) return;
            const n = @min(line.len, self.items[self.count].len);
            @memcpy(self.items[self.count][0..n], line[0..n]);
            self.lens[self.count] = n;
            self.count += 1;
        }
    };
    var lines = Lines{};
    _ = ensureRunControlLeanFor(a, .{
        .session_dir = session_dir,
        .state_root = state,
        .project_root = repo,
        .cwd = sub,
        .legacy_root = null,
    }, true, null, .{
        .prefix_dir = root,
        .state_root = state,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }, &lines, Lines.write, null);
    try std.testing.expect(lines.count >= 1);
    const notice = lines.items[0][0..lines.lens[0]];
    try std.testing.expect(std.mem.indexOf(u8, notice, "could not be checked") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "not enforced") == null);
    try std.testing.expect(std.mem.indexOf(u8, notice, repo_hash[0..]) != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, sub_hash[0..]) != null);
}

test "headless I/O failure formatter explains full disk and missing directory" {
    try std.testing.expect(std.mem.indexOf(u8, describeIoFailure(error.NoSpace), "disk space") != null);
    try std.testing.expect(std.mem.indexOf(u8, describeIoFailure(error.NoParentDir), "directory does not exist") != null);
    try std.testing.expectEqualStrings("OutOfMemory", describeIoFailure(error.OutOfMemory));
}

test "headless openRunControl and ensureRunControlLeanFor suppress refusal errors on timeout" {
    const allocator = std.testing.allocator;
    const lean_config = @import("metacodes-internal").formal.lean_config;
    const AbortSignal = @import("metacodes-internal").util.abort.AbortSignal;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const project_root = try std.fs.path.join(allocator, &.{ root, "workspace" });
    defer allocator.free(project_root);
    const state_root = try std.fs.path.join(allocator, &.{ root, "state" });
    defer allocator.free(state_root);
    const session_dir = try std.fs.path.join(allocator, &.{ root, "session" });
    defer allocator.free(session_dir);
    try @import("metacodes-internal").util.fs.mkdirParents(project_root);
    try @import("metacodes-internal").util.fs.mkdirParents(state_root);
    try @import("metacodes-internal").util.fs.mkdirParents(session_dir);
    const hash = try @import("metacodes-internal").core.transcript.sessionCwdHash(allocator, project_root);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer allocator.free(rules_dir);
    try @import("metacodes-internal").util.fs.mkdirParents(rules_dir);
    const active_path = try std.fs.path.join(allocator, &.{ rules_dir, "active.json" });
    defer allocator.free(active_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = active_path, .data = "{}" });
    const cfg_path = try std.fs.path.join(allocator, &.{ state_root, "config.json" });
    defer allocator.free(cfg_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = cfg_path, .data = "{\"lean_kernel\":{\"auto_download\":false}}" });

    platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
    platform_paths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    defer {
        platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
        platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
        platform_paths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    }

    const Capture = struct {
        lines: usize = 0,
        last: [std.fs.max_path_bytes + 512]u8 = undefined,
        last_len: usize = 0,
        fn write(ctx: ?*anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.lines += 1;
            const n = @min(line.len, self.last.len);
            @memcpy(self.last[0..n], line[0..n]);
            self.last_len = n;
        }
    };

    const lookup: project_activation.RulesLookup = .{
        .session_dir = session_dir,
        .state_root = state_root,
        .project_root = project_root,
        .cwd = project_root,
        .legacy_root = null,
    };
    const sid = @import("metacodes-internal").core.session_id.SessionId.fromSlice("0123456789abcdef0123456f").?;

    var timeout_abort = AbortSignal.init();
    timeout_abort.abort(.timeout);

    var lean_timeout_cap = Capture{};
    try std.testing.expect(!ensureRunControlLeanFor(allocator, lookup, true, &timeout_abort, .{
        .prefix_dir = root,
        .state_root = state_root,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }, &lean_timeout_cap, Capture.write, null));
    try std.testing.expectEqual(@as(usize, 0), lean_timeout_cap.lines);
    writeTimeoutNotice(2, &timeout_abort, &lean_timeout_cap, Capture.write);
    try std.testing.expectEqual(@as(usize, 1), lean_timeout_cap.lines);
    try std.testing.expectEqualStrings("timed out after 2 s", lean_timeout_cap.last[0..lean_timeout_cap.last_len]);

    try platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", "relative-kernel");
    var open_timeout_cap = Capture{};
    if (openRunControlFor(allocator, lookup, sid, &timeout_abort, &open_timeout_cap, Capture.write)) |value| {
        value.deinit();
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 0), open_timeout_cap.lines);
    writeTimeoutNotice(5, &timeout_abort, &open_timeout_cap, Capture.write);
    try std.testing.expectEqual(@as(usize, 1), open_timeout_cap.lines);
    try std.testing.expectEqualStrings("timed out after 5 s", open_timeout_cap.last[0..open_timeout_cap.last_len]);

    var ctrl_c_abort = AbortSignal.init();
    ctrl_c_abort.abort(.user_ctrl_c);
    var open_ctrl_c_cap = Capture{};
    if (openRunControlFor(allocator, lookup, sid, &ctrl_c_abort, &open_ctrl_c_cap, Capture.write)) |value| {
        value.deinit();
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(open_ctrl_c_cap.lines >= 1);
    try std.testing.expect(std.mem.indexOf(u8, open_ctrl_c_cap.last[0..open_ctrl_c_cap.last_len], "project rule activation refused") != null);
}

test "headless StderrWaitBackend emits waiting_head and waiting_body lines only and keeps stdout clean" {
    const a = std.testing.allocator;
    const UsageTotals = @import("metacodes-internal").core.usage.UsageTotals;
    const sid = @import("metacodes-internal").core.session_id.SessionId.single;

    const SinkCap = struct {
        buf: std.ArrayList(u8) = .empty,
        alloc: std.mem.Allocator,
        fn onLine(ctx: ?*anyopaque, line: []const u8) void {
            const raw = ctx orelse return;
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.buf.appendSlice(self.alloc, line) catch return;
            self.buf.append(self.alloc, '\n') catch return;
        }
    };

    var usage = UsageTotals{};
    var wb = writer_backend.WriterBackend.initNullWithUsage(&usage);
    var wb_be = wb.backend();
    var cap = SinkCap{ .alloc = a };
    defer cap.buf.deinit(a);
    var wait_sink = StderrWaitBackend{ .sink_ctx = @ptrCast(&cap), .sink_fn = SinkCap.onLine };
    var wait_be = wait_sink.backend();
    var tee = tee_backend_mod.TeeBackend{ .primary = &wb_be, .secondary = &wait_be };
    const be = tee.backend();

    try std.testing.expect(be.supports_async_wait_notice);

    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 1, .active = true, .kind = .waiting_head, .elapsed_ms = 20_000 } });
    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 2, .active = true, .kind = .waiting_head, .elapsed_ms = 80_000 } });
    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 3, .active = true, .kind = .waiting_body, .elapsed_ms = 60_000 } });
    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 4, .active = true, .kind = .waiting_body, .elapsed_ms = 120_000 } });
    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 5, .active = true, .kind = .@"unreachable", .elapsed_ms = 10_000, .outage_elapsed_ms = 10_000 } });
    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 6, .active = true, .kind = .connection_dropped, .elapsed_ms = 3_000 } });
    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 7, .active = true, .kind = .service_busy, .elapsed_ms = 4_000 } });
    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 8, .active = true, .kind = .retrying_head_timeout, .elapsed_ms = 120_000, .attempt = 2, .max = 3 } });
    be.emitEvent(sid, .{ .wait_notice = .{ .seq = 9, .active = false, .kind = .waiting_head, .elapsed_ms = 80_000 } });
    be.emitEvent(sid, .{ .usage = .{ .input_tokens = 11, .output_tokens = 4 } });

    try std.testing.expectEqualStrings(
        "Still waiting for a response \xc2\xb7 20s\n" ++
            "Still waiting for a response \xc2\xb7 1m 20s\n" ++
            "No new content for 1m\n" ++
            "No new content for 2m\n",
        cap.buf.items,
    );
    try std.testing.expectEqual(@as(u64, 11), usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 4), usage.output_tokens);
}

test "headless stderr_mutex serializes concurrent wait lines, retry lines, and notifications without tearing" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const sid = @import("metacodes-internal").core.session_id.SessionId.single;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const err_path = try std.fs.path.join(a, &.{ root, "stderr.log" });
    defer a.free(err_path);

    const fd = pfs.openZ(err_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600) catch return error.OpenFailed;
    defer _ = pfs.close(fd);
    const saved_stderr = std.c.dup(2);
    if (saved_stderr < 0) return error.DupFailed;
    defer {
        _ = std.c.dup2(saved_stderr, 2);
        _ = pfs.close(saved_stderr);
    }
    if (std.c.dup2(fd, 2) < 0) return error.Dup2Failed;

    const Worker = struct {
        fn emitWaits(session_id: @import("metacodes-internal").core.session_id.SessionId) void {
            var sink = StderrWaitBackend{};
            const be = sink.backend();
            var i: u64 = 0;
            while (i < 40) : (i += 1) {
                if (i % 2 == 0) {
                    be.emitEvent(session_id, .{ .wait_notice = .{ .seq = i + 1, .active = true, .kind = .waiting_head, .elapsed_ms = 20_000 } });
                } else {
                    be.emitEvent(session_id, .{ .wait_notice = .{ .seq = i + 1, .active = true, .kind = .waiting_body, .elapsed_ms = 60_000 } });
                }
            }
        }
        fn emitRetries() void {
            var dummy: u8 = 0;
            var i: usize = 0;
            while (i < 40) : (i += 1) {
                printRetryLine(@ptrCast(&dummy), .{
                    .failed_attempt = 1,
                    .max_attempts = 3,
                    .waited_ms = 1_500,
                    .delay_ms = 2_000,
                    .failure = "ServiceUnavailable",
                });
            }
        }
        fn emitNotifications(session_id: @import("metacodes-internal").core.session_id.SessionId) void {
            var usage = @import("metacodes-internal").core.usage.UsageTotals{};
            var wb = writer_backend.WriterBackend.initNullWithUsage(&usage);
            const wb_be = wb.backend();
            const notice_be = NotificationStderrBackend{ .inner = &wb_be };
            const be = notice_be.backend();
            var i: usize = 0;
            while (i < 20) : (i += 1) {
                be.emitEvent(session_id, .{ .notification = .{ .message = "route fallback active" } });
            }
        }
    };

    const t1 = try std.Thread.spawn(.{}, Worker.emitWaits, .{sid});
    const t2 = try std.Thread.spawn(.{}, Worker.emitRetries, .{});
    const t3 = try std.Thread.spawn(.{}, Worker.emitNotifications, .{sid});
    t1.join();
    t2.join();
    t3.join();

    _ = std.c.dup2(saved_stderr, 2);
    const captured = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, err_path, a, .limited(256 * 1024));
    defer a.free(captured);

    var head_count: usize = 0;
    var body_count: usize = 0;
    var retry_count: usize = 0;
    var notice_count: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, captured, "\n"), '\n');
    while (it.next()) |line| {
        if (std.mem.eql(u8, line, "Still waiting for a response \xc2\xb7 20s")) {
            head_count += 1;
        } else if (std.mem.eql(u8, line, "No new content for 1m")) {
            body_count += 1;
        } else if (std.mem.eql(u8, line, "model request attempt 1/3 failed after 1.5s: ServiceUnavailable; retrying in 2.0s")) {
            retry_count += 1;
        } else if (std.mem.eql(u8, line, "warning: route fallback active")) {
            notice_count += 1;
        } else {
            return error.TornStderrLine;
        }
    }
    try std.testing.expectEqual(@as(usize, 20), head_count);
    try std.testing.expectEqual(@as(usize, 20), body_count);
    try std.testing.expectEqual(@as(usize, 40), retry_count);
    try std.testing.expectEqual(@as(usize, 20), notice_count);
}
