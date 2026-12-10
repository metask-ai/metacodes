//! Web 会话驱动 —— `metacodes --web [port]` 的主循环。
//!
//! 角色对照:repl/loop.zig 的 web 等价物,但**只做编排不做表达**:
//!   等 inbox 消息(POST /message 入队)→ startSubmission(应用该消息的 model/
//!   permission_mode → beginRun + journal 回显 user_message)→
//!   经 AgentCore ABI Session 运行(web/abi_host.zig 把 ABI 事件写进 journal,UI 请求走
//!   WebBackend 对话框;ABI Session 自己存 transcript)→ journal 通告 run_done(endRun)→ 回到等待。
//!
//! journal 的每一行都经 core/protocol/wire.zig 写成 v1 行(doc/WIRE_PROTOCOL.md):host 行
//! (user_message/run_done/command_result/message_rejected)经 WebBackend.journalHost/endRun,
//! 内核事件与 config_changed 经 WebBackend.journalEvent(Run 内带 run_id),session_lifecycle
//! 经 wire.writeEvent。本文件不手写任何 journal 行。
//!
//! 生成期入队的消息天然排队(inbox 是 SubmissionQueue,线程安全),本轮结束逐条续跑——
//! 对齐 TUI 的 commandQueue 语义,但不需要 watcher 线程:HTTP 线程就是输入线程。
//!
//! 退出:空闲期收到 AbortSignal(终端 Ctrl+C / SIGINT)→ 优雅收尾(close journal →
//! SSE 连接收到 session_closed → stop server)。生成期的 abort 只中断当前 run(对齐 TUI)。

const std = @import("std");
const time = @import("metacodes-base").util.time;
const app_mod = @import("metacodes-runner").app_root;
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const abi_host = @import("abi_host.zig");
const kernel_runtime = @import("../kernel_runtime.zig");
const permission_rules = @import("../permission_rules.zig");
const session_open = @import("../session_open.zig");
const skill_catalog = @import("../skill_catalog.zig");
const model_switch = @import("../model_switch.zig");
const mcp_status = @import("../mcp_status.zig");
const teammates = @import("../teammates.zig");
const sync = @import("platform").sync;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const journal_mod = @import("metacodes-base").util.event_journal;
const backend_mod = @import("backend.zig");
const server_mod = @import("server.zig");
const submission_mod = @import("submission.zig");
const log = @import("metacodes-base").util.log;
const util_json = @import("metacodes-base").util.json;
const wire = @import("metacodes-internal").core.protocol.wire;
const model_error = @import("metacodes-internal").api.model_error;

const EventJournal = journal_mod.EventJournal;
const WebBackend = backend_mod.WebBackend;
const WebServer = server_mod.WebServer;
const Submission = submission_mod.Submission;
const SubmissionQueue = submission_mod.SubmissionQueue;
const ui_event = @import("metacodes-internal").core.protocol.ui_event;

fn stringifyJson(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    const raw = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(raw);
    return util_json.repairJsonUtf8(allocator, raw);
}

/// **U4 A4:web 配置变更 sink**。config 变更(model/mode/dirs/reasoning/route 任一 UI/工具/消息
/// 触发)→ 经 WebBackend.journalEvent 落一条 wire v1 行 `{"v":1,"type":"config_changed",...}`
/// (与内核事件同一序列化,tests/fixtures/wire/v1 钉住;Run 内发生的带该 Run 的 run_id)→ 浏览器
/// SSE 收到更新状态。与 command_result 分开(config_changed 是状态广播,任何来源都发;
/// command_result 只是命令 ack)。
/// **借用契约**:emit 在 driver 线程同步序列化 ev(含 borrow .model/.dirs)→ journal.append **dup**
/// 进 journal 串,SSE 线程后读的是 dup,borrow 释放安全(dup 发生在 emit 调用内,早于下一次 mutation)。
pub const WebConfigSink = struct { // U10-D:daemon app_driver 复用
    wb: *WebBackend,
    mode_source: enum { app, kernel } = .app,
    fn emitThunk(ctx: *anyopaque, ev: ui_event.ConfigChange) void {
        const self: *WebConfigSink = @ptrCast(@alignCast(ctx));
        if (self.mode_source == .kernel and ev == .mode) return;
        self.wb.journalEvent(.{ .config_changed = ev }); // journal dup → borrow 同步序列化后即可释放
    }
    pub fn sink(self: *WebConfigSink) ui_event.ConfigEventSink { // U10-D 复用
        return .{ .ctx = @ptrCast(self), .emitFn = &emitThunk };
    }
};

/// U5 B2:把一条 session_lifecycle 事件以 wire v1 行写进 journal（进 seq 流，附着重放可见
/// session 边界）。created 挂 journal init 后（seq 0），closed 挂 journal.close 前。不属于
/// 任何 Run,故无 run_id。best-effort（OOM 静默丢）。
pub fn journalSessionLifecycle(journal: *EventJournal, alloc: std.mem.Allocator, ev: ui_event.SessionLifecycle) void { // U10-D 复用
    const line = wire.writeEvent(alloc, .{ .session_lifecycle = ev }) catch return;
    defer alloc.free(line);
    journal.append(line);
}

/// /state 快照的数据源:driver 拥有,server 经回调读(HTTP 线程)。
/// U11:pub + generating 改指针——daemon serve/serve_multi 复用同一 StateSource
/// (rich /state + /command 入队),不再各自 trivialState "{}" / 501。
pub const StateSource = struct {
    app: *app_mod.App,
    wb: *WebBackend,
    inbox: *SubmissionQueue,
    journal: *EventJournal, // U5 B1:快照带 seq(锁内 count())供附着握手
    /// 生成期标志(driver 维护;web run 持有自己的,daemon 指 host.generating)。
    generating: *std.atomic.Value(bool),
    abi: ?*WebAbi = null,

    /// **U5 B1:附着快照**（HTTP 线程调）。核心：
    /// - **seq = journal.count()（锁内，Linus ① 定死）**：语义=下界，客户端订阅 `?since=seq` 严格续接。
    /// - **slice 字段(model/dirs) 经 app.snapshotSlices 锁内 dup 读**：避免撞 driver free 的 UAF(§1.4)。
    /// - 标量(mode/usage/generating)直读(值语义良性 skew)。
    pub fn spans(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *StateSource = @ptrCast(@alignCast(ctx));
        if (self.abi) |abi| return abi.readSpans(allocator);
        const store = @import("metacodes-base").util.span_store;
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = self.app.session_dir_cell.copy(&dir_buf) orelse "";
        return store.readAsRequest(allocator, dir, @import("metacodes-base").version.semver);
    }

    pub fn snapshot(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *StateSource = @ptrCast(@alignCast(ctx));
        const seq = self.journal.count(); // 锁内取（Linus ①：seq 定序 + 跨线程可见性）
        const epoch = self.journal.epochHex(); // seq 所属的 journal(重连游标 ?since=seq&epoch=epoch)
        const slices: ?app_mod.SnapshotSlices = if (self.abi == null) try self.app.snapshotSlices(allocator) else null;
        defer if (slices) |legacy| {
            allocator.free(legacy.model);
            for (legacy.dirs) |d| allocator.free(d);
            allocator.free(legacy.dirs);
        };
        // **U6 A4:附着 agent roster**。attach 客户端据此见 attach 前已 spawn 的 agent(之后靠
        // agent_lifecycle SSE 增量)。snapshotJobs **线程安全**(registry mutex 内 dup 值语义),
        // 比 U5 model/dirs 更省心(JobSnapshot 本就是 owned 值拷贝,非裸跨线程 slice)。
        // **task#19 已修**:TaskStore 加 mutex 后,task 列表进快照(下方 snapshotTasks 锁内 dup 读)。
        // attach 客户端由此见 mid-session 已有 task(完整 attach),不再只靠 tasks_changed 增量近似。
        const AgentView = struct {
            id: []const u8,
            agent_type: []const u8,
            state: []const u8,
            turns: u32,
            tool_calls: u32,
            foreground: bool,
        };
        const RegT = @import("metacodes-internal").core.agent_job_registry.AgentJobRegistry;
        var job_snaps: []RegT.JobSnapshot = &.{};
        var agent_views: []AgentView = &.{};
        const abi_jobs_json: ?[]u8 = if (self.abi) |abi| try abi.readJobs(allocator) else null;
        defer if (abi_jobs_json) |json| allocator.free(json);
        const AbiJob = struct { id: []const u8, agent_type: []const u8, status: []const u8, turns: u32, tool_calls: u32, foreground: bool };
        const AbiJobs = struct { agent: []const AbiJob };
        var abi_jobs: ?std.json.Parsed(AbiJobs) = if (abi_jobs_json) |json|
            try std.json.parseFromSlice(AbiJobs, allocator, json, .{ .ignore_unknown_fields = true })
        else
            null;
        defer if (abi_jobs) |*parsed| parsed.deinit();
        if (abi_jobs) |parsed| {
            agent_views = try allocator.alloc(AgentView, parsed.value.agent.len);
            for (agent_views, parsed.value.agent) |*view, job| view.* = .{
                .id = job.id,
                .agent_type = job.agent_type,
                .state = job.status,
                .turns = job.turns,
                .tool_calls = job.tool_calls,
                .foreground = job.foreground,
            };
        } else if (self.app.agentJobsPtr()) |reg| {
            job_snaps = reg.snapshotJobsForSession(allocator, self.app.session_id) catch &.{};
            agent_views = allocator.alloc(AgentView, job_snaps.len) catch &.{};
            for (job_snaps, 0..) |js, i| {
                if (i >= agent_views.len) break; // alloc 失败降级(agent_views 空)
                agent_views[i] = .{
                    .id = js.id,
                    .agent_type = js.agent_type,
                    .state = @tagName(js.status), // JobStatus tagName(静态串)
                    .turns = js.turns,
                    .tool_calls = js.tool_calls,
                    .foreground = js.foreground,
                };
            }
        }
        defer {
            if (agent_views.len > 0) allocator.free(agent_views);
            if (job_snaps.len > 0) RegT.freeSnapshots(allocator, job_snaps);
        }
        // **task#19:附着快照带 task 列表**。TaskStore 加 mutex 后 HTTP 线程可安全读(snapshotTasks
        // 锁内 dup 值语义)。attach 客户端由此见 attach 前 mid-session 已有 task,不再只靠 tasks_changed 增量。
        const TaskView = struct { id: []const u8, subject: []const u8, state: []const u8 };
        const raw_tasks = if (self.abi == null) self.app.tasks.snapshotTasks(allocator) catch &.{} else &.{};
        defer @import("metacodes-internal").core.task_store.TaskStore.freeTaskViews(allocator, raw_tasks);
        const abi_tasks_json: ?[]u8 = if (self.abi) |abi| try abi.readTasks(allocator) else null;
        defer if (abi_tasks_json) |json| allocator.free(json);
        const AbiTask = struct { id: []const u8, subject: []const u8, status: []const u8 };
        const AbiTasks = struct { tasks: []const AbiTask };
        var abi_tasks = if (abi_tasks_json) |json|
            try std.json.parseFromSlice(AbiTasks, allocator, json, .{ .ignore_unknown_fields = true })
        else
            null;
        defer if (abi_tasks) |*parsed| parsed.deinit();
        var task_views: []TaskView = &.{};
        if (abi_tasks) |tasks| {
            task_views = try allocator.alloc(TaskView, tasks.value.tasks.len);
            for (task_views, tasks.value.tasks) |*view, task| view.* = .{ .id = task.id, .subject = task.subject, .state = task.status };
        } else if (raw_tasks.len > 0) task_views = allocator.alloc(TaskView, raw_tasks.len) catch &.{};
        defer if (task_views.len > 0) allocator.free(task_views);
        for (raw_tasks, 0..) |t, i| {
            if (i >= task_views.len) break;
            task_views[i] = .{ .id = t.id, .subject = t.subject, .state = t.status.toString() };
        }

        const plugin_inventory_json = try self.app.describePlugins(allocator);
        defer allocator.free(plugin_inventory_json);
        var plugin_inventory = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            plugin_inventory_json,
            .{},
        );
        defer plugin_inventory.deinit();

        // The frontend's declaration in force (doc/WIRE_PROTOCOL.md §2.3): the
        // capabilities_accepted line as an object, null while undeclared.
        const capabilities_line = try self.wb.acceptedCapabilities(allocator);
        defer if (capabilities_line) |line| allocator.free(line);
        var capabilities: ?std.json.Parsed(std.json.Value) = if (capabilities_line) |line|
            try std.json.parseFromSlice(std.json.Value, allocator, line, .{})
        else
            null;
        defer if (capabilities) |*parsed| parsed.deinit();

        const abi_view: ?WebAbi.View = if (self.abi) |abi| try abi.view(allocator) else null;
        defer if (abi_view) |v| v.deinit(allocator);
        var abi_directories = if (abi_view) |v|
            try std.json.parseFromSlice(Directories, allocator, v.directories_json, .{})
        else
            null;
        defer if (abi_directories) |*dirs| dirs.deinit();
        const model = if (abi_view) |v| v.model else slices.?.model;
        const u = &self.app.usage; // u64 无锁读，良性 skew（poll-based）
        const tokens: abi_session.Usage = if (self.abi) |abi| abi.session.usageTotals() else .{
            .input_tokens = u.input_tokens,
            .output_tokens = u.output_tokens,
            .cache_read_input_tokens = u.cache_read_input_tokens,
            .cache_creation_input_tokens = u.cache_creation_input_tokens,
        };
        return stringifyJson(allocator, .{
            .seq = seq,
            .epoch = @as([]const u8, &epoch),
            .session_id = if (abi_view) |v| v.session_id else self.app.session_id.asSlice(),
            .model = model,
            .additional_dirs = if (abi_directories) |dirs| dirs.value.directories else slices.?.dirs,
            .permission_mode = if (abi_view) |v| v.permission_mode else @tagName(self.app.permMode()),
            .input_tokens = tokens.input_tokens,
            .output_tokens = tokens.output_tokens,
            .cost_usd = tokens.costUsd(model),
            .generating = self.generating.load(.acquire),
            .pending_request_id = self.wb.pendingId(),
            .queued = self.inbox.len(),
            .max_queued = self.inbox.max_queued,
            .agents = agent_views, // U6 A4:附着 roster
            .tasks = task_views, // task#19:mid-session task 列表进快照
            .plugin_inventory = plugin_inventory.value,
            .frontend_capabilities = if (capabilities) |parsed| parsed.value else @as(?std.json.Value, null),
        });
    }

    /// 斜杠命令入口(HTTP 连接线程调)。**只入队,绝不碰 App**:命令要改 conversation/
    /// config/allocator,而这些非线程安全,唯一安全 toucher 是 driver 线程。commandFn 把
    /// 命令 push 进 inbox,driver 在空闲点(它独占 conversation/allocator 时)执行 execCommand,
    /// 结果经 journal command_result 事件异步回浏览器。返回 202 ack。
    ///
    /// **为什么不在 HTTP 线程执行**:generating flag 只保护一轮运行(HostedSession.run),不保护 driver
    /// 空闲循环里的 appendText/allocator——那些在 flag 窗口外照样改 App。HTTP 线程直接
    /// 改 conversation 会与 driver 的 appendText 并发 mutate 同一 ArrayList(堆损坏)。
    pub fn command(ctx: *anyopaque, allocator: std.mem.Allocator, cmd: []const u8) anyerror![]u8 {
        const self: *StateSource = @ptrCast(@alignCast(ctx));
        try self.inbox.pushCommand(cmd);
        return reply(allocator, true, "queued");
    }
};

/// 命令结果信封 `{"ok":bool,"message":"…"}`(owned)。
fn reply(allocator: std.mem.Allocator, ok: bool, msg: []const u8) ![]u8 {
    return stringifyJson(allocator, .{ .ok = ok, .message = msg });
}

pub const CommandBatch = struct {
    /// At least one line planned a Run.
    run_planned: bool = false,
    /// Its `user_message` lines, in order, owned by the allocator given to
    /// `execCommand`: a prompt or an `/edit` echoes its text; a macro
    /// (`/commit`, `/review`, `/init`) or `/retry` does not, as in the TUI.
    echoes: std.ArrayList(Echo) = .empty,
    inputs: std.ArrayList([]const u8) = .empty,
    run_kind: enum { inputs, history } = .inputs,

    pub const Echo = struct { text: []u8, replaces: ?usize = null };

    pub fn deinit(self: *CommandBatch, allocator: std.mem.Allocator) void {
        for (self.echoes.items) |echo| allocator.free(echo.text);
        self.echoes.deinit(allocator);
        for (self.inputs.items) |input| allocator.free(input);
        self.inputs.deinit(allocator);
        self.* = undefined;
    }

    pub fn appendInputs(self: *CommandBatch, session: *abi_session.Session, allocator: std.mem.Allocator) abi_session.Error!void {
        while (self.inputs.items.len > 0) {
            const text = self.inputs.items[0];
            try session.appendText(text);
            allocator.free(self.inputs.orderedRemove(0));
            self.run_kind = .history;
        }
    }

    /// Best effort, like every journal line: out of memory loses the echo,
    /// never the Run.
    fn addEcho(self: *CommandBatch, allocator: std.mem.Allocator, text: []const u8, replaces: ?usize) void {
        const owned = allocator.dupe(u8, text) catch return;
        self.echoes.append(allocator, .{ .text = owned, .replaces = replaces }) catch allocator.free(owned);
    }
};

/// Driver thread: begins the Run a batch of `/command` lines planned and
/// journals its `user_message` lines. The caller runs it and ends it with
/// `announceRunFinished` or `announceRunFailed`.
pub fn beginPlannedRun(wb: *WebBackend, batch: *const CommandBatch) void {
    std.debug.assert(batch.run_planned);
    const run_id = wb.beginRun();
    journalPlannedRun(wb, batch, run_id);
}

fn journalPlannedRun(wb: *WebBackend, batch: *const CommandBatch, run_id: u64) void {
    for (batch.echoes.items) |echo| {
        wb.journalHost(.{ .user_message = .{ .run_id = run_id, .text = echo.text, .replaces = echo.replaces } });
    }
}

/// driver 线程执行一个命令(独占 conversation/config/app.allocator,无并发)。
/// 结果经 journal 的 `command_result` 行发回浏览器(异步)。
///
/// U2 S3 → U11:**不再有独立命令实现,也不再有独立解析**——整行进共享
/// SessionService.execLine(session_intent.parse → dispatch,与 loop.zig 同一命令面/
/// 同一解析)。web 由此白捡 /commit /review /init /retry /mode 与 `!cmd`(带 run 计划,
/// caller 提交)。终端表达类动词(/help /tools…)按设计返回 unsupported 文案。
/// 返回 dispatch 的 run 计划:非 null 时它已记进 `batch`(含要回显的 user_message),
/// caller(driver 循环)跑完这一批命令后 beginPlannedRun,再跑一轮 agent_loop。
pub fn execCommand(app: *app_mod.App, wb: *WebBackend, web_alloc: std.mem.Allocator, cmd: []const u8, batch: *CommandBatch) ?session_service_mod.RunPlan {
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    var svc = session_service_mod.SessionService.init(app);
    // `!cmd` shell 车道单独走:业务核仍是 service.shellExec(执行 + 输出进对话上下文),
    // 但 web/daemon 用户看不到对话内的追加,故把 stdout/stderr 摘录放进 command_result
    // (对齐 TUI 的"渲染归各 UI":TUI 打终端,这里进 journal)。
    const intent = session_service_mod.service_intent.parse(trimmed);
    if (intent == .shell and intent.shell.len > 0) {
        shellCommandResult(&svc, wb, web_alloc, intent.shell);
        return null;
    }
    const d = session_service_mod.execLine(&svc, app.allocator, trimmed);
    if (d.run) |plan| {
        batch.run_planned = true;
        switch (plan.kind) {
            // prompt 经 /command 提交时补 user_message 回显——与 POST /message 的回显对齐,
            // 否则 attach/重放的 SSE 客户端只见 assistant 回合,可见 transcript 与 conversation 脱节。
            .user_prompt => batch.addEcho(web_alloc, trimmed, null),
            // `/edit <n> <text>` (issue #432): the edited text is the turn's input and
            // `replaces` the position it took over; everything from there was dropped.
            .edited_prompt => if (session_service_mod.EditArgs.parse(intent.command.args)) |edit| {
                batch.addEcho(web_alloc, edit.text, edit.position.ordinal());
            } else |_| {}, // not reached: the plan exists only for args that parsed
            // 宏注入(/commit 等)与 /retry 不回显,对齐 TUI。
            .injected_macro, .retry => {},
        }
    }
    var buf: [256]u8 = undefined;
    const message: []const u8 = switch (d.outcome.kind) {
        .unhandled => std.fmt.bufPrint(&buf, "unsupported here: {s}", .{trimmed}) catch "unsupported command",
        .noop => if (d.run != null) "queued for run" else d.outcome.render(&buf),
        else => d.outcome.render(&buf),
    };
    const ok = d.outcome.ok and d.outcome.kind != .unhandled;
    wb.journalHost(.{ .command_result = .{
        .command = commandName(intent),
        .ok = ok,
        .error_name = if (ok) null else refusalName(d.outcome),
        .message = if (message.len > 0) message else null,
    } });
    return d.run;
}
const session_service_mod = @import("../session_service.zig");

/// `command_result.command` of a `/command` line: the verb of a `/verb` line
/// (a built-in verb, or the name of a skill this surface does not run),
/// `shell` for `!cmd`, `prompt` for plain text. Borrows `intent`.
fn commandName(intent: session_service_mod.service_intent.InputIntent) []const u8 {
    return switch (intent) {
        .command => |command| command.verb,
        .skill => |skill| skill.head,
        .shell => "shell",
        .prompt => "prompt",
        .empty => "empty",
    };
}

/// `command_result.error_name` of a refused line: the error the service
/// names, when it names one; `CommandUnsupported` for a line this surface
/// does not run (a terminal verb, a skill, a listing such as `/model` alone);
/// `CommandRefused` for any other refusal, whose reason is the `message`.
fn refusalName(outcome: session_service_mod.CommandOutcome) []const u8 {
    if (outcome.kind == .unhandled) return "CommandUnsupported";
    return switch (outcome.data) {
        .err_name => |name| name,
        else => "CommandRefused",
    };
}

/// Driver-thread start of one queued message (`POST /message`, UDS `message`):
/// apply its configuration, put its text into the conversation and begin its
/// Run. true = the caller runs the Run now and ends it with
/// `announceRunFinished` or `announceRunFailed`. The web `run()` loop and the
/// daemon driver (daemon/app_driver.zig) both take messages through here.
///
/// Journal order for one message (wire v1 lines):
///   `config_changed{model}` (if `model` was given) → `config_changed{mode}`
///   (if `permission_mode` was given) → `user_message` (the Run's first line,
///   with its `run_id`) → the Run's events.
/// A given field is announced even when its value was already in force, so a
/// client sees what the turn runs with.
///
/// Both fields are checked before anything changes: the mode must not be one
/// the settings disable (`disableBypassPermissionsMode`, `disableAutoMode`),
/// and the model must resolve (tier names) and be usable with the current
/// provider. If either is refused, neither is applied, the text stays out of
/// the conversation, no Run begins, and `message_rejected` takes the place of
/// `user_message`. The model is switched for the session only: the login's
/// saved selection, which `/model` writes, is left alone
/// (SessionService.setTurnModel).
pub fn startSubmission(app: *app_mod.App, wb: *WebBackend, web_alloc: std.mem.Allocator, submission: *const Submission) bool {
    if (!applySubmissionConfig(app, wb, web_alloc, submission, null)) return false;
    var svc = session_service_mod.SessionService.init(app);
    var reason_buf: [256]u8 = undefined;
    const d = svc.submitPrompt(submission.text);
    if (d.run == null) {
        journalRejected(wb, submission, if (d.outcome.ok) "empty message" else d.outcome.render(&reason_buf));
        return false;
    }
    const run_id = wb.beginRun();
    wb.journalHost(.{ .user_message = .{ .run_id = run_id, .text = submission.text } });
    return true;
}

fn applySubmissionConfig(app: *app_mod.App, wb: *WebBackend, web_alloc: std.mem.Allocator, submission: *const Submission, abi: ?*WebAbi) bool {
    var svc = session_service_mod.SessionService.init(app);
    var reason_buf: [256]u8 = undefined;
    // Check the mode before switching the model: a refusal found after setTurnModel would
    // leave the model switched for a message that is then refused.
    if (submission.permission_mode) |mode| {
        if (svc.checkPermMode(mode)) |refusal| {
            journalRejected(wb, submission, refusal.render(&reason_buf));
            return false;
        }
    }
    if (submission.model) |model| {
        const outcome = svc.setTurnModel(web_alloc, model);
        if (!outcome.ok) {
            journalRejected(wb, submission, outcome.render(&reason_buf));
            return false;
        }
    }
    if (submission.permission_mode) |mode| {
        // Allowed by the check above; nothing between it and here reloads settings. Should
        // that ever change, refuse the turn rather than run it in a mode the settings forbid.
        if (abi) |session| {
            session.setPermissionMode(app, wb, mode) catch {
                journalRejected(wb, submission, session.session.lastRefusal());
                return false;
            };
            return true;
        }
        const applied = svc.setPermMode(mode);
        if (!applied.ok) {
            journalRejected(wb, submission, applied.render(&reason_buf));
            return false;
        }
    }
    return true;
}

/// `message_rejected`: the message started no Run. `model`/`permission_mode` repeat
/// what the message asked for (null = not given); `permission_mode` in the canonical
/// spelling `/state` reports.
fn journalRejected(wb: *WebBackend, submission: *const Submission, message: []const u8) void {
    log.warn("web", "message rejected: {s}", .{message});
    wb.journalHost(.{ .message_rejected = .{
        .message = message,
        .text = submission.text,
        .model = submission.model,
        .permission_mode = if (submission.permission_mode) |m| @tagName(m) else null,
    } });
}

/// `!cmd` 的 journal 渲染:执行(service 业务核)→ stdout/stderr 摘录进 command_result。
/// 摘录上限 2 KiB/流(完整输出已在对话上下文里,模型可见;这里只为浏览器用户回显)。
fn shellCommandResult(svc: *session_service_mod.SessionService, wb: *WebBackend, web_alloc: std.mem.Allocator, command: []const u8) void {
    const result = session_service_mod.shellExecImpl(svc, web_alloc, command) catch |e| {
        wb.journalHost(.{ .command_result = .{ .command = "shell", .ok = false, .error_name = @errorName(e) } });
        return;
    };
    defer web_alloc.free(result);
    journalShellResult(wb, web_alloc, command, result);
}

fn journalShellResult(wb: *WebBackend, web_alloc: std.mem.Allocator, command: []const u8, result: []const u8) void {
    const json_util = @import("metacodes-base").util.json;
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(web_alloc);
    msg_buf.appendSlice(web_alloc, "$ ") catch return;
    msg_buf.appendSlice(web_alloc, command) catch return;
    inline for (.{ "stdout", "stderr" }) |stream| {
        // parity-correct 提取 + 一次解码(util/json 单源;旧 extractJsonArg 的闭引号
        // 扫描对结尾反斜杠的内容会误判边界)。
        const maybe_text = json_util.extractAndUnescapeStringField(result, stream, web_alloc) catch null;
        if (maybe_text) |text| {
            defer web_alloc.free(text);
            if (text.len > 0) {
                msg_buf.appendSlice(web_alloc, "\n") catch return;
                var cap = @min(text.len, 2048);
                // 截断必须退到 UTF-8 边界:从多字节字符中间切开会让整条 message 变成
                // 非法 UTF-8,std.json 只能把它序列化成字节数组(SPA 渲染成数字串)。
                while (cap > 0 and cap < text.len and (text[cap] & 0xC0) == 0x80) cap -= 1;
                msg_buf.appendSlice(web_alloc, text[0..cap]) catch return;
                if (text.len > cap) msg_buf.appendSlice(web_alloc, "\n[… truncated]") catch return;
            }
        }
    }
    wb.journalHost(.{ .command_result = .{ .command = "shell", .ok = true, .message = msg_buf.items } });
}

/// **U10-D → U11**:构造 web/daemon session 的运行参数(web run() 与 daemon
/// app_driver 共用)。字段装配走 canonical session_service.buildHostedOptions,只补 web
/// 宿主专属的 ui_requester(WebBackend 对话框)和有人在看时才接的过程门。
pub fn webHostedOptions(app: *app_mod.App, wb: *WebBackend, scoped_recall: ?[]const u8) session_service_mod.RunOptions {
    var options = session_service_mod.buildHostedOptions(app, scoped_recall);
    options.ui_requester = wb.requester();
    // 进度更新义务(#114):web 会话有人在看,与 REPL 主 run 同样接上(宿主契约字段,canonical 不带)。
    options.gates.progress_updates = app.config.progress_updates;
    options.gates.progress_updates_observe = app.config.progress_updates_observe;
    // Stall gate: a person resumes the web session with one message, so a run
    // that keeps getting nothing new back is stopped like in the REPL.
    options.gates.stall_gate = @import("metacodes-internal").core.stall_gate.modeFor(app.config.stall_gate, .interactive);
    return options;
}

const Directories = struct { directories: []const []const u8 };

pub const WebAbi = struct {
    gpa: std.mem.Allocator,
    session: *abi_session.Session,
    mutex: sync.Mutex = .{},
    model: []u8 = &.{},
    session_id: []u8 = &.{},
    permission_mode: sdk.protocol.PermissionMode = .default,
    compacts: u64 = 0,
    directories_json: []u8 = &.{},
    last_mail_poll_ms: time.Millis = 0,
    span_directory: ?[]u8 = null,
    route: model_switch.Synced,
    effort: ?[]const u8 = null,
    skills_stale: bool = false,
    team: teammates.Team,

    pub fn init(gpa: std.mem.Allocator, session: *abi_session.Session, app: *app_mod.App) error{OutOfMemory}!WebAbi {
        var self: WebAbi = .{ .gpa = gpa, .session = session, .route = .{ .gpa = gpa }, .team = .{ .gpa = gpa, .api = session.api, .runtime = session.runtime } };
        self.effort = if (app.config.reasoning_effort) |effort| effort.name() else null;
        var opened = session_open.route(app) catch return self;
        opened.auth_scheme = .{};
        opened.dialect = null;
        try self.route.store(.{ .route = opened, .effort = self.effort });
        return self;
    }

    pub const View = struct {
        model: []u8,
        session_id: []u8,
        permission_mode: []const u8,
        directories_json: []u8,

        pub fn deinit(self: View, allocator: std.mem.Allocator) void {
            allocator.free(self.model);
            allocator.free(self.session_id);
            allocator.free(self.directories_json);
        }
    };

    pub fn deinit(self: *WebAbi) void {
        self.team.close();
        self.gpa.free(self.model);
        self.gpa.free(self.session_id);
        self.gpa.free(self.directories_json);
        if (self.span_directory) |directory| self.gpa.free(directory);
        self.route.deinit();
    }

    pub fn readJobs(self: *WebAbi, allocator: std.mem.Allocator) abi_session.Error![]u8 {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        return self.session.readJobs(allocator);
    }

    pub fn readTasks(self: *WebAbi, allocator: std.mem.Allocator) abi_session.Error![]u8 {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        return self.session.readTasks(allocator);
    }

    pub fn readSpans(self: *WebAbi, allocator: std.mem.Allocator) abi_session.Error![]u8 {
        const directory = blk: {
            _ = self.mutex.lock();
            defer _ = self.mutex.unlock();
            if (self.span_directory == null) {
                const project = try self.session.projectDirectory(self.gpa);
                defer self.gpa.free(project);
                self.span_directory = try std.fs.path.join(self.gpa, &.{ project, self.session_id });
            }
            break :blk try allocator.dupe(u8, self.span_directory.?);
        };
        defer allocator.free(directory);
        return @import("metacodes-base").util.span_store.readAsRequest(allocator, directory, @import("metacodes-base").version.semver);
    }

    pub fn stop(self: *WebAbi) abi_session.Error!void {
        self.team.stop();
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        try self.session.stopBackgroundWork();
    }

    pub fn pollEvents(self: *WebAbi) abi_session.Error!void {
        try self.session.pollEvents();
    }

    pub fn publishToApp(self: *WebAbi, app: *app_mod.App) error{OutOfMemory}!void {
        app.setPermMode(nativeMode(self.session.permission_mode));
        try self.publish();
    }

    fn setPermissionMode(self: *WebAbi, app: *app_mod.App, wb: *WebBackend, mode: std.meta.Child(@FieldType(Submission, "permission_mode"))) abi_session.Error!void {
        const unchanged = permissionCode(mode) == modeCode(self.session.permission_mode);
        try self.session.setPermissionMode(permissionCode(mode));
        app.setPermMode(nativeMode(self.session.permission_mode));
        if (unchanged) wb.journalEvent(.{ .config_changed = .{ .mode = app.permMode() } });
        try self.publish();
    }

    pub fn takeLeadSubmission(self: *WebAbi, allocator: std.mem.Allocator) ?Submission {
        const now = time.nowMs();
        if (now - self.last_mail_poll_ms < 500) return null;
        self.last_mail_poll_ms = now;
        if (self.keepTeammates(allocator)) |report| return .{ .text = report };
        const text = self.session.pollTeamInput(allocator) catch |err| {
            log.warn("swarm", "lead inbox unreadable: {s}", .{@errorName(err)});
            return null;
        };
        return if (text) |input| .{ .text = input } else null;
    }

    pub fn startTeammates(self: *WebAbi, app: *app_mod.App) void {
        if (!app.config.agent_teams) return;
        const team_name = (self.session.teamName(self.gpa) catch return) orelse return;
        self.gpa.free(team_name);
        const kernel = kernel_runtime.started() orelse return;
        var start = TeammateStart.open(app, self.gpa, kernel) catch |err| {
            log.warn("swarm", "teammates could not be started: {s}", .{@errorName(err)});
            return;
        };
        defer start.close(self.gpa);
        const config = start.config(app) catch |err| {
            log.warn("swarm", "teammates could not be started: {s}", .{@errorName(err)});
            return;
        };
        self.team.fulfil(.{
            .lead = self.session,
            .config = config,
            .placement = start.placement(app),
            .max_turns = run_max_turns,
        }) catch log.warn("swarm", "teammates could not be started: out of memory", .{});
    }

    fn keepTeammates(self: *WebAbi, allocator: std.mem.Allocator) ?[]u8 {
        const described = self.session.teamName(self.gpa);
        defer if (described) |maybe| if (maybe) |name| self.gpa.free(name) else {} else |_| {};
        const foreground_team: teammates.ForegroundTeam = if (described) |maybe|
            (if (maybe) |name| .{ .named = name } else .none)
        else |_|
            .unknown;
        self.team.retain(self, foreground_team);
        const failures = self.team.takeFailures() catch return null;
        defer self.team.freeFailures(failures);
        if (failures.len == 0) return null;
        var report: std.ArrayList(u8) = .empty;
        defer report.deinit(allocator);
        for (failures) |failure| {
            log.warn("swarm", "teammate {s} was not started: {s}", .{ failure.name, failure.reason });
            if (report.items.len > 0) report.appendSlice(allocator, "\n\n") catch return null;
            report.print(allocator, "<teammate-status from=\"{s}\" state=\"failed\">teammate was not started: {s}</teammate-status>", .{ failure.name, failure.reason }) catch return null;
        }
        return report.toOwnedSlice(allocator) catch null;
    }

    pub fn currentSessionId(self: *const WebAbi) []const u8 {
        return self.session.session_id;
    }

    pub fn hostsSession(self: *const WebAbi, session_id: []const u8) bool {
        return std.mem.eql(u8, self.session.session_id, session_id);
    }

    pub fn view(self: *WebAbi, allocator: std.mem.Allocator) error{OutOfMemory}!View {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        const model = try allocator.dupe(u8, self.model);
        errdefer allocator.free(model);
        const session_id = try allocator.dupe(u8, self.session_id);
        errdefer allocator.free(session_id);
        return .{
            .model = model,
            .session_id = session_id,
            .permission_mode = modeName(self.permission_mode),
            .directories_json = try allocator.dupe(u8, self.directories_json),
        };
    }

    pub fn publish(self: *WebAbi) error{OutOfMemory}!void {
        const model = try self.gpa.dupe(u8, self.session.model);
        errdefer self.gpa.free(model);
        const session_id = try self.gpa.dupe(u8, self.session.session_id);
        errdefer self.gpa.free(session_id);
        const directories_json = try self.gpa.dupe(u8, self.session.directories_json);
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        if (!std.mem.eql(u8, self.session_id, session_id)) {
            if (self.span_directory) |directory| self.gpa.free(directory);
            self.span_directory = null;
        }
        self.gpa.free(self.model);
        self.gpa.free(self.session_id);
        self.gpa.free(self.directories_json);
        self.model = model;
        self.session_id = session_id;
        self.directories_json = directories_json;
        self.permission_mode = self.session.permission_mode;
    }

    fn followMcp(self: *WebAbi, app: *app_mod.App) void {
        if (!kernelOwnsMcp(app)) return;
        var client: mcp_status.Client = .{ .api = self.session.api, .runtime = self.session.runtime, .workspace_root = self.session.workspace_root };
        client.follow(self.gpa, app.additionalDirs()) catch |err| switch (err) {
            error.Busy => {},
            else => {
                const why = client.lastRefusal();
                log.warn("mcp", "MCP servers were not checked for changes: {s}", .{if (why.len > 0) why else @errorName(err)});
            },
        };
        waitForMcp(&client, self.gpa, &app.abort);
    }

    fn followSkills(self: *WebAbi, app: *app_mod.App) void {
        const before = app.currentSkills();
        app.pollSkillChanges();
        if (app.currentSkills() != before) self.skills_stale = true;
        if (!self.skills_stale) return;
        const kernel = kernel_runtime.started() orelse return;
        const next = session_open.resolveSkills(app, self.gpa, kernel, self.session.workspace_root, app.homeDir()) catch return;
        defer next.destroy(self.gpa);
        if (next.handle == null) return;
        var reason: skill_catalog.Reason = .{};
        if (next.bindPolicy(self.session.handle, &reason)) {
            self.skills_stale = false;
            return;
        }
        log.warn("skill", "the session keeps its earlier Skills: the changed ones were not bound ({s})", .{if (reason.len > 0) reason.text() else "refused"});
    }

    fn follow(self: *WebAbi, app: *app_mod.App) abi_session.Error!void {
        _ = app.refreshRouteCredential() catch |err| log.warn("web", "the provider credential was not refreshed ({s}); continuing with the current one", .{@errorName(err)});
        const target: model_switch.Target = .{ .route = session_open.route(app) catch return error.Refused, .effort = self.effort };
        if (!self.route.matches(target)) {
            if (self.route.sameConnection(target.route)) {
                try self.session.setModel(target.route.model);
            } else if (self.route.onlyCredentialDiffers(target)) {
                try self.session.updateCredential(target.route.api_key);
            } else {
                self.route.forget();
                model_switch.apply(self.session, target) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.Busy => error.Busy,
                    error.Refused => error.Refused,
                };
            }
            self.route.store(target) catch self.route.forget();
        }
        try session_open.followModelTiers(app, self.gpa, self.session);
        const code = permissionCode(app.permMode());
        if (code != modeCode(self.session.permission_mode)) try self.session.setPermissionMode(code);
        try self.publish();
    }
};

const permissionCode = session_open.permissionCode;

fn modeCode(mode: sdk.protocol.PermissionMode) u32 {
    return switch (mode) {
        .default => sdk.types.PERMISSION_DEFAULT,
        .accept_edits => sdk.types.PERMISSION_ACCEPT_EDITS,
        .auto => sdk.types.PERMISSION_AUTO,
        .dont_ask => sdk.types.PERMISSION_DONT_ASK,
        .full_access => sdk.types.PERMISSION_FULL_ACCESS,
    };
}

fn modeName(mode: sdk.protocol.PermissionMode) []const u8 {
    return switch (mode) {
        .full_access => "bypass_permissions",
        else => @tagName(mode),
    };
}

fn nativeMode(mode: sdk.protocol.PermissionMode) std.meta.Child(@FieldType(Submission, "permission_mode")) {
    return switch (mode) {
        .default => .default,
        .accept_edits => .accept_edits,
        .auto => .auto,
        .dont_ask => .dont_ask,
        .full_access => .bypass_permissions,
    };
}

fn kernelOwnsMcp(app: *const app_mod.App) bool {
    return app.config.mcp_connect == .disabled;
}

fn mcpSettled(client: *mcp_status.Client, gpa: std.mem.Allocator) bool {
    var status = client.read(gpa) catch return true;
    defer status.deinit();
    return status.ready();
}

fn waitForMcp(client: *mcp_status.Client, gpa: std.mem.Allocator, abort: *const AbortSignal) void {
    while (!abort.isAborted() and !mcpSettled(client, gpa)) time.sleepMs(20);
}

fn connectMcp(app: *app_mod.App, gpa: std.mem.Allocator, kernel: kernel_runtime.Started) bool {
    if (!kernelOwnsMcp(app)) return false;
    var client: mcp_status.Client = .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = session_open.workspaceRoot(app) };
    client.connect(gpa, null) catch |err| {
        const why = client.lastRefusal();
        log.warn("mcp", "the configured MCP servers were not connected: {s}", .{if (why.len > 0) why else @errorName(err)});
        return false;
    };
    waitForMcp(&client, gpa, &app.abort);
    return true;
}

fn rememberAllow(ctx: *anyopaque, tool: []const u8) void {
    permission_rules.rememberAllow(@ptrCast(@alignCast(ctx)), tool);
}

fn rememberDeny(ctx: *anyopaque, tool: []const u8) void {
    permission_rules.rememberDeny(@ptrCast(@alignCast(ctx)), tool);
}

const TeammateStart = struct {
    rules: *permission_rules.Rules,
    skills: *skill_catalog.Catalog,
    policy_json: []u8,
    worktree_policy_json: ?[]u8,
    team: sdk.types.TeamConfigV1,

    fn open(app: *app_mod.App, gpa: std.mem.Allocator, kernel: kernel_runtime.Started) !TeammateStart {
        const rules = try permission_rules.Rules.fromApp(gpa, app);
        errdefer rules.destroy(gpa);
        const skills = try session_open.resolveSkills(app, gpa, kernel, session_open.workspaceRoot(app), app.homeDir());
        errdefer skills.destroy(gpa);
        const policy_json = try leadPolicy(app, gpa, kernelOwnsMcp(app));
        errdefer gpa.free(policy_json);
        const worktree_policy_json = if (worktreePlacement(app)) try session_open.runPolicyJson(app, gpa, .{ .configured_mcp = false }) else null;
        var team = std.mem.zeroes(sdk.types.TeamConfigV1);
        team.struct_size = @sizeOf(sdk.types.TeamConfigV1);
        team.role_code = sdk.types.TEAM_ROLE_LEAD;
        return .{ .rules = rules, .skills = skills, .policy_json = policy_json, .worktree_policy_json = worktree_policy_json, .team = team };
    }

    fn close(self: *TeammateStart, gpa: std.mem.Allocator) void {
        if (self.worktree_policy_json) |policy| gpa.free(policy);
        gpa.free(self.policy_json);
        self.skills.destroy(gpa);
        self.rules.destroy(gpa);
    }

    fn config(self: *const TeammateStart, app: *app_mod.App) error{ProviderNotOnAbi}!abi_session.Config {
        return session_open.config(app, .{
            .route = try session_open.route(app),
            .session_id = .{ .new = "" },
            .permission_mode_code = permissionCode(app.permMode()),
            .rules = &self.rules.set,
            .skills = self.skills,
            .team = &self.team,
            .policy_json = self.policy_json,
        });
    }

    fn placement(self: *const TeammateStart, app: *app_mod.App) teammates.Placement {
        const policy = self.worktree_policy_json orelse return .shared;
        return .{ .worktree = .{ .state_root = app.stateRoot(), .repo_root = app.project_dir_or_empty(), .run_policy_json = policy } };
    }
};

fn worktreePlacement(app: *app_mod.App) bool {
    return app.config.teammate_out_of_process and app.project_dir_or_empty().len > 0;
}

fn leadPolicy(app: *app_mod.App, gpa: std.mem.Allocator, configured_mcp: bool) error{OutOfMemory}![]u8 {
    const stall = @import("metacodes-internal").core.stall_gate.modeFor(app.config.stall_gate, .interactive);
    return session_open.runPolicyJson(app, gpa, .{ .configured_mcp = configured_mcp, .stall_gate = if (stall) |mode| @tagName(mode) else null });
}

pub fn openAbiSession(app: *app_mod.App, gpa: std.mem.Allocator, kernel: kernel_runtime.Started, resources: *abi_host.OwnedBackend) !*abi_session.Session {
    resources.permission_memory = .{ .ctx = app, .allow = rememberAllow, .deny = rememberDeny };
    var refusal: abi_session.Refusal = .{};
    var host = resources.callbacks();
    host.open_refusal = &refusal;
    var transferred = false;
    errdefer if (!transferred) {
        host.release(host.callbacks.ctx);
    };
    const policy = try leadPolicy(app, gpa, connectMcp(app, gpa, kernel));
    defer gpa.free(policy);
    const rules = permission_rules.Rules.fromApp(gpa, app) catch |err| {
        switch (err) {
            error.InvalidRule => log.err("web", "a permission rule in the settings or --allowedTools/--disallowedTools cannot be parsed; fix it and start again", .{}),
            error.ResourceLimit => log.err("web", "the permission rules exceed the limit (at most 1024 rules, 64 KiB each, 1 MiB in total); trim them and start again", .{}),
            error.OutOfMemory => {},
        }
        return err;
    };
    defer rules.destroy(gpa);
    const route = try session_open.route(app);
    const skills = try session_open.resolveSkills(app, gpa, kernel, session_open.workspaceRoot(app), app.homeDir());
    defer skills.destroy(gpa);
    var team = std.mem.zeroes(sdk.types.TeamConfigV1);
    team.struct_size = @sizeOf(sdk.types.TeamConfigV1);
    team.role_code = sdk.types.TEAM_ROLE_LEAD;
    const config = session_open.config(app, .{
        .route = route,
        .session_id = if (app.config.resume_session != null) .{ .saved = app.session_id.asSlice() } else .{ .new = app.session_id.asSlice() },
        .permission_mode_code = permissionCode(app.permMode()),
        .rules = &rules.set,
        .skills = skills,
        .team = &team,
        .policy_json = policy,
    });
    app.releaseTranscriptWriterForAbi();
    transferred = true;
    return abi_session.Session.open(gpa, kernel.api, kernel.runtime, config, host) catch |err| {
        if (refusal.len > 0) log.err("web", "the agent kernel gave this reason for refusing the session: {s}", .{refusal.text()});
        return err;
    };
}

pub fn startAbiSubmission(app: *app_mod.App, abi: *WebAbi, wb: *WebBackend, web_alloc: std.mem.Allocator, submission: *const Submission) bool {
    const run_id = wb.nextRunId(abi.session.last_run_id) catch |err| {
        journalRejected(wb, submission, @errorName(err));
        return false;
    };
    if (!applySubmissionConfig(app, wb, web_alloc, submission, abi)) return false;
    abi.follow(app) catch {
        journalRejected(wb, submission, abi.session.lastRefusal());
        return false;
    };
    abi.followMcp(app);
    abi.followSkills(app);
    wb.beginRunAt(run_id);
    wb.journalHost(.{ .user_message = .{ .run_id = run_id, .text = submission.text } });
    return true;
}

pub fn execAbiCommand(app: *app_mod.App, abi: *WebAbi, wb: *WebBackend, web_alloc: std.mem.Allocator, cmd: []const u8, batch: *CommandBatch) void {
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    switch (session_service_mod.service_intent.parse(trimmed)) {
        .shell => |command| if (command.len > 0) {
            batch.appendInputs(abi.session, web_alloc) catch |err| {
                abiCommandFailed(abi, wb, "shell", err);
                return;
            };
            const result = abi.session.runShell(web_alloc, command) catch |err| {
                wb.journalHost(.{ .command_result = .{ .command = "shell", .ok = false, .error_name = @errorName(err), .message = nonEmpty(abi.session.lastRefusal()) } });
                return;
            };
            defer web_alloc.free(result);
            const parsed = std.json.parseFromSlice(struct { result: []const u8 }, web_alloc, result, .{ .ignore_unknown_fields = true }) catch {
                wb.journalHost(.{ .command_result = .{ .command = "shell", .ok = false, .error_name = "InvalidShellResult" } });
                return;
            };
            defer parsed.deinit();
            journalShellResult(wb, web_alloc, command, parsed.value.result);
            return;
        },
        .prompt => {
            const input = web_alloc.dupe(u8, trimmed) catch {
                wb.journalHost(.{ .command_result = .{ .command = "prompt", .ok = false, .error_name = "OutOfMemory" } });
                return;
            };
            batch.inputs.append(web_alloc, input) catch {
                web_alloc.free(input);
                wb.journalHost(.{ .command_result = .{ .command = "prompt", .ok = false, .error_name = "OutOfMemory" } });
                return;
            };
            batch.run_planned = true;
            batch.addEcho(web_alloc, trimmed, null);
            wb.journalHost(.{ .command_result = .{ .command = "prompt", .ok = true, .message = "queued for run" } });
            return;
        },
        .command => |command| {
            if (std.mem.eql(u8, command.verb, "mode")) {
                var svc = session_service_mod.SessionService.init(app);
                if (command.args.len == 0) {
                    const shown = svc.showPermMode();
                    var shown_buffer: [256]u8 = undefined;
                    wb.journalHost(.{ .command_result = .{ .command = "mode", .ok = true, .message = shown.render(&shown_buffer) } });
                    return;
                }
                const mode: std.meta.Child(@FieldType(Submission, "permission_mode")) = @import("../permission_names.zig").parseName(command.args) orelse {
                    _ = execCommand(app, wb, web_alloc, trimmed, batch);
                    return;
                };
                const outcome = svc.checkPermMode(mode) orelse blk: {
                    abi.setPermissionMode(app, wb, mode) catch |err| {
                        abiCommandFailed(abi, wb, "mode", err);
                        return;
                    };
                    break :blk session_service_mod.CommandOutcome{ .kind = .mode_changed, .ok = true, .data = .{ .mode = app.permMode() } };
                };
                var buffer: [256]u8 = undefined;
                wb.journalHost(.{ .command_result = .{ .command = "mode", .ok = outcome.ok, .error_name = if (outcome.ok) null else refusalName(outcome), .message = outcome.render(&buffer) } });
                return;
            }
            if (std.mem.eql(u8, command.verb, "edit")) {
                abiEdit(abi, wb, web_alloc, command.args, batch);
                return;
            }
            if (std.mem.eql(u8, command.verb, "effort") and command.args.len > 0) {
                const Effort = std.meta.Child(@FieldType(ui_event.ConfigChange, "reasoning"));
                const effort = Effort.parse(command.args) orelse {
                    wb.journalHost(.{ .command_result = .{ .command = "effort", .ok = false, .message = "invalid effort (none|minimal|low|medium|high|xhigh)" } });
                    return;
                };
                abi.session.setReasoningEffort(effort.name()) catch |err| {
                    abiCommandFailed(abi, wb, "effort", err);
                    return;
                };
                abi.effort = effort.name();
                abi.route.storeEffort(abi.effort) catch abi.route.forget();
                wb.journalEvent(.{ .config_changed = .{ .reasoning = effort } });
                wb.journalHost(.{ .command_result = .{ .command = "effort", .ok = true, .message = effort.name() } });
                return;
            }
            if (std.mem.eql(u8, command.verb, "add-dir")) {
                abiAddDirectory(abi, wb, web_alloc, app.cwdAbs(), command.args);
                return;
            }
            const macro_prompt: ?[]const u8 = if (std.mem.eql(u8, command.verb, "commit")) session_service_mod.COMMIT_PROMPT else if (std.mem.eql(u8, command.verb, "review")) session_service_mod.REVIEW_PROMPT else if (std.mem.eql(u8, command.verb, "init")) session_service_mod.INIT_PROMPT else null;
            if (macro_prompt) |text| {
                if (command.args.len > 0) {
                    wb.journalHost(.{ .command_result = .{ .command = command.verb, .ok = false, .message = "command takes no arguments" } });
                    return;
                }
                const owned = web_alloc.dupe(u8, text) catch {
                    abiCommandFailed(abi, wb, command.verb, error.OutOfMemory);
                    return;
                };
                batch.inputs.append(web_alloc, owned) catch {
                    web_alloc.free(owned);
                    abiCommandFailed(abi, wb, command.verb, error.OutOfMemory);
                    return;
                };
                batch.run_planned = true;
                wb.journalHost(.{ .command_result = .{ .command = command.verb, .ok = true, .message = "queued for run" } });
                return;
            }
            if (std.mem.eql(u8, command.verb, "compact") and command.args.len == 0) {
                batch.appendInputs(abi.session, web_alloc) catch |err| {
                    abiCommandFailed(abi, wb, "compact", err);
                    return;
                };
                abiCompactResult(abi, wb);
                return;
            }
            if (std.mem.eql(u8, command.verb, "retry")) {
                abiRetry(abi, wb, web_alloc, batch);
                return;
            }
        },
        else => {},
    }
    _ = execCommand(app, wb, web_alloc, trimmed, batch);
    abi.follow(app) catch |err| log.err("web", "the ABI session did not follow {s}: {s}: {s}", .{ trimmed, @errorName(err), abi.session.lastRefusal() });
}

fn nonEmpty(text: []const u8) ?[]const u8 {
    return if (text.len > 0) text else null;
}

pub fn prepareAbiBatch(abi: *WebAbi, wb: *WebBackend, allocator: std.mem.Allocator, batch: *CommandBatch) bool {
    if (batch.run_kind == .inputs) return true;
    batch.appendInputs(abi.session, allocator) catch |err| {
        abiCommandFailed(abi, wb, "prompt", err);
        return false;
    };
    return true;
}

pub fn startAbiPlannedRun(abi: *WebAbi, wb: *WebBackend, allocator: std.mem.Allocator, batch: *CommandBatch) bool {
    std.debug.assert(batch.run_planned);
    const run_id = wb.nextRunId(abi.session.last_run_id) catch |err| {
        abiCommandFailed(abi, wb, "run", err);
        return false;
    };
    if (!prepareAbiBatch(abi, wb, allocator, batch)) return false;
    wb.beginRunAt(run_id);
    journalPlannedRun(wb, batch, run_id);
    return true;
}

fn abiCommandFailed(abi: *WebAbi, wb: *WebBackend, command: []const u8, err: anyerror) void {
    wb.journalHost(.{ .command_result = .{
        .command = command,
        .ok = false,
        .error_name = @errorName(err),
        .message = if (err == error.Refused) nonEmpty(abi.session.lastRefusal()) else null,
    } });
}

fn abiRetry(abi: *WebAbi, wb: *WebBackend, allocator: std.mem.Allocator, batch: *CommandBatch) void {
    batch.appendInputs(abi.session, allocator) catch |err| {
        abiCommandFailed(abi, wb, "retry", err);
        return;
    };
    if (abi.session.message_count == 0) {
        wb.journalHost(.{ .command_result = .{ .command = "retry", .ok = false, .error_name = "CommandRefused", .message = "no user message to retry" } });
        return;
    }
    abi.session.forgetRefusal();
    abi.session.rollbackForRetry() catch |err| {
        abiCommandFailed(abi, wb, "retry", err);
        return;
    };
    batch.run_kind = .history;
    batch.run_planned = true;
    wb.journalHost(.{ .command_result = .{ .command = "retry", .ok = true, .message = "queued for run" } });
}

fn abiEdit(abi: *WebAbi, wb: *WebBackend, allocator: std.mem.Allocator, args: []const u8, batch: *CommandBatch) void {
    const edit = session_service_mod.EditArgs.parse(args) catch |err| {
        wb.journalHost(.{ .command_result = .{ .command = "edit", .ok = false, .error_name = @errorName(err), .message = session_service_mod.editRefusal(err) } });
        return;
    };
    const position = edit.position.ordinal();
    const existing = abi.session.message_count;
    if (position > existing + batch.inputs.items.len) {
        wb.journalHost(.{ .command_result = .{ .command = "edit", .ok = false, .error_name = "PositionOutOfRange", .message = session_service_mod.editRefusal(error.PositionOutOfRange) } });
        return;
    }
    const text = allocator.dupe(u8, edit.text) catch |err| {
        abiCommandFailed(abi, wb, "edit", err);
        return;
    };
    batch.inputs.ensureUnusedCapacity(allocator, 1) catch |err| {
        allocator.free(text);
        abiCommandFailed(abi, wb, "edit", err);
        return;
    };
    if (position <= existing) abi.session.rewindToUserMessage(position) catch |err| {
        allocator.free(text);
        abiCommandFailed(abi, wb, "edit", err);
        return;
    };
    const keep: usize = if (position <= existing) 0 else @intCast(position - existing - 1);
    for (batch.inputs.items[keep..]) |input| allocator.free(input);
    batch.inputs.shrinkRetainingCapacity(keep);
    batch.inputs.appendAssumeCapacity(text);
    batch.addEcho(allocator, edit.text, position);
    batch.run_planned = true;
    wb.journalHost(.{ .command_result = .{ .command = "edit", .ok = true, .message = "queued for run" } });
}

fn abiAddDirectory(abi: *WebAbi, wb: *WebBackend, allocator: std.mem.Allocator, cwd: []const u8, directory: []const u8) void {
    if (directory.len == 0) {
        wb.journalHost(.{ .command_result = .{ .command = "add-dir", .ok = false, .message = "usage: /add-dir <path>" } });
        return;
    }
    var parsed = std.json.parseFromSlice(Directories, allocator, abi.session.directories_json, .{}) catch |err| {
        abiCommandFailed(abi, wb, "add-dir", err);
        return;
    };
    defer parsed.deinit();
    const directories = allocator.alloc([]const u8, parsed.value.directories.len + 1) catch |err| {
        abiCommandFailed(abi, wb, "add-dir", err);
        return;
    };
    defer allocator.free(directories);
    const absolute = std.fs.path.resolve(allocator, &.{ cwd, directory }) catch |err| {
        abiCommandFailed(abi, wb, "add-dir", err);
        return;
    };
    defer allocator.free(absolute);
    @memcpy(directories[0..parsed.value.directories.len], parsed.value.directories);
    directories[directories.len - 1] = absolute;
    abi.session.setAdditionalDirectories(directories) catch |err| {
        abiCommandFailed(abi, wb, "add-dir", err);
        return;
    };
    abi.publish() catch |err| {
        abiCommandFailed(abi, wb, "add-dir", err);
        return;
    };
    wb.journalEvent(.{ .config_changed = .{ .dirs = directory } });
    var buf: [512]u8 = undefined;
    wb.journalHost(.{ .command_result = .{ .command = "add-dir", .ok = true, .message = std.fmt.bufPrint(&buf, "added directory: {s}", .{directory}) catch "directory added" } });
}

fn abiCompactResult(abi: *WebAbi, wb: *WebBackend) void {
    abi.compacts += 1;
    const result = abi.session.compact(abi.compacts) catch |err| {
        wb.journalHost(.{ .command_result = .{ .command = "compact", .ok = false, .error_name = @errorName(err), .message = nonEmpty(abi.session.lastRefusal()) } });
        return;
    };
    var buf: [128]u8 = undefined;
    const ok = result.outcome_code != sdk.types.COMPACT_ABORTED;
    const message = switch (result.outcome_code) {
        sdk.types.COMPACT_NO_CHANGE => "nothing to compact",
        sdk.types.COMPACT_ABORTED => "compact aborted",
        else => std.fmt.bufPrint(&buf, "compacted ({d} → {d} context tokens)", .{ result.before_context_tokens, result.after_context_tokens }) catch "compacted",
    };
    wb.journalHost(.{ .command_result = .{ .command = "compact", .ok = ok, .error_name = if (ok) null else "CompactAborted", .message = message } });
}

const AbortWatch = struct {
    session: *abi_session.Session,
    abort: *const AbortSignal,
    run_id: u64,
    done: std.atomic.Value(bool) = .init(false),

    fn watch(self: *AbortWatch) void {
        while (!self.done.load(.acquire)) {
            if (self.abort.isAborted()) self.session.abort(self.run_id);
            time.sleepMs(20);
        }
    }
};

pub fn runAbi(session: *abi_session.Session, abort: *const AbortSignal, run_id: u64, text: []const u8) abi_session.Error!sdk.types.RunResultV1 {
    return runAbiInputs(session, abort, run_id, &.{text});
}

pub fn runAbiInputs(session: *abi_session.Session, abort: *const AbortSignal, run_id: u64, inputs: []const []const u8) abi_session.Error!sdk.types.RunResultV1 {
    return runAbiInput(session, abort, run_id, .{ .inputs = inputs });
}

pub fn runAbiHistory(session: *abi_session.Session, abort: *const AbortSignal, run_id: u64) abi_session.Error!sdk.types.RunResultV1 {
    return runAbiInput(session, abort, run_id, .history);
}

const AbiInput = union(enum) { inputs: []const []const u8, history };

const run_max_turns = 400;

fn runAbiInput(session: *abi_session.Session, abort: *const AbortSignal, run_id: u64, input: AbiInput) abi_session.Error!sdk.types.RunResultV1 {
    var watcher: AbortWatch = .{ .session = session, .abort = abort, .run_id = run_id };
    const thread = @import("platform").thread.spawn(.waiter, AbortWatch.watch, .{&watcher}) catch |err| {
        log.err("web", "interrupt watcher unavailable: {s}", .{@errorName(err)});
        return error.Refused;
    };
    defer {
        watcher.done.store(true, .release);
        thread.join();
    }
    var options = std.mem.zeroes(sdk.types.RunOptionsV1);
    options.struct_size = @sizeOf(sdk.types.RunOptionsV1);
    options.max_turns = run_max_turns;
    return switch (input) {
        .inputs => |inputs| session.runInputs(run_id, inputs, options),
        .history => session.continueHistory(run_id, options),
    };
}

pub fn modelErrorView(failure: sdk.protocol.ModelError) model_error.Detail.View {
    const View = model_error.Detail.View;
    return .{
        .category = std.meta.stringToEnum(@FieldType(View, "category"), @tagName(failure.category)) orelse .unknown,
        .code = failure.code,
        .type = failure.type,
        .message = failure.message,
        .http_status = failure.http_status,
        .request_id = failure.request_id,
        .retry = std.meta.stringToEnum(@FieldType(View, "retry"), @tagName(failure.retry)) orelse .unknown,
        .retry_after_ms = failure.retry_after_ms,
        .attempts = failure.attempts,
        .truncated = failure.truncated,
    };
}

/// 跑 web 会话直到退出(空闲期 SIGINT)。返回进程退出码。`surface` = bind 地址/端口、
/// token、/health 版本(main 解析 flag+env,#251-#253)。
pub fn run(app: *app_mod.App, allocator: std.mem.Allocator, surface: server_mod.Surface) !u8 {
    _ = allocator;
    const kernel = kernel_runtime.started() orelse return error.RuntimeNotStarted;
    // web 侧资源统一 c_allocator:emit/journal/HTTP 连接线程并发分配,必须线程安全,
    // 不依赖调用方传入的 allocator 是否线程安全。生命周期 = 本函数,deinit 成对。
    const web_alloc = std.heap.c_allocator;

    const resources = try abi_host.OwnedBackend.create(web_alloc);
    const wb = &resources.backend;
    const journal = wb.journal;
    wb.abort = &app.abort;
    wb.usage_totals = &app.usage;

    const session = openAbiSession(app, web_alloc, kernel, resources) catch |err| {
        log.err("web", "the agent kernel refused the web session: {s}", .{@errorName(err)});
        return err;
    };
    defer session.close() catch |err| {
        log.err("web", "Session destroy refused; retaining callbacks: {s}: {s}", .{ @errorName(err), session.lastRefusal() });
        session.deferClose();
    };
    var abi = try WebAbi.init(web_alloc, session, app);
    defer abi.deinit();
    try abi.publish();

    // U5 B2:session_lifecycle.created 作 journal 第一条(seq 0)——事件流建立点，
    // 任何后来 attach 的客户端(since=0/快照重放)都见 session 边界起点。
    journalSessionLifecycle(journal, web_alloc, .{ .created = abi.session_id });
    const inbox = resources.inbox.?;
    var generating_flag = std.atomic.Value(bool).init(false);
    var state_src = StateSource{ .app = app, .wb = wb, .inbox = inbox, .journal = journal, .generating = &generating_flag, .abi = &abi };

    // U4 A4:装配 config 变更 sink(model/mode/dirs/reasoning 变更 → journal → SSE)。
    // setConfigEventSink 同步设 App sink + permission_ctx.event_sink(mode),并 **seed snapshot_cache**。
    // **U5 review MINOR#3:必须在 WebServer.start **之前**装配**——否则 [start, setSink) 窗口内 HTTP
    // 线程 snapshot() 撞 null-cache fallback(直读 app.additionalDirs(),driver 若此刻 mutate 则 UAF)。
    // 提前 seed 关死该窗口:server 起来时 cache 必已就位。defer setConfigEventSink(null) 注册在
    // srv.stop 之前 → LIFO 保证它在 server 停后才清(无 HTTP 线程读已清 sink)。
    var config_sink = WebConfigSink{ .wb = wb, .mode_source = .kernel };
    app.setConfigEventSink(config_sink.sink());
    defer app.setConfigEventSink(null);

    const srv = try WebServer.start(web_alloc, surface, .{
        .journal = journal,
        .web_backend = wb,
        .inbox = inbox,
        .abort = &app.abort,
        // /interrupt 只在生成期放行:空闲期的 abort 是本 driver 的"优雅退出"信号
        // (终端 SIGINT 专属),不能让浏览器 Stop 按钮误杀 daemon。
        .generating = &generating_flag,
        .state_ctx = @ptrCast(&state_src),
        .state_fn = &StateSource.snapshot,
        .command_fn = &StateSource.command,
        .spans_fn = &StateSource.spans,
    });
    // 关停顺序契约(见 WebServer.stop doc):先 close journal 唤醒 SSE,再 stop。
    defer srv.stop();
    defer journal.close();
    // U5 B2:closed 在 journal.close() **之前** emit(LIFO:此 defer 后注册→先运行)——
    // SSE 客户端在 session_closed 传输帧前先收到 journal 里的 lifecycle.closed 事件。
    defer journalSessionLifecycle(journal, web_alloc, .{ .closed = abi.session_id });

    srv.announce("metacodes web UI");

    var exit_code: u8 = 0;

    outer: while (true) {
        abi.pollEvents() catch |err| {
            log.err("web", "ABI idle events failed: {s}: {s}", .{ @errorName(err), session.lastRefusal() });
            exit_code = 1;
            break;
        };
        var batch: CommandBatch = .{};
        defer batch.deinit(web_alloc);
        while (inbox.popCommand()) |c| {
            defer web_alloc.free(c);
            // 命令执行期也亮 generating:`!cmd` 可长时间阻塞 driver,不亮则 /interrupt 被
            // 409 门挡死(浏览器 Stop 失效)。
            generating_flag.store(true, .release);
            defer generating_flag.store(false, .release);
            execAbiCommand(app, &abi, wb, web_alloc, c, &batch);
        }
        if (app.abort.isAborted() and app.abort.reason() == .user_interrupt) app.abort.reset();

        var msg: ?Submission = null;
        defer if (msg) |*m| m.deinit(web_alloc);
        if (batch.run_planned) {
            if (!startAbiPlannedRun(&abi, wb, web_alloc, &batch)) continue;
        } else {
            // ── 空闲期:等消息 ──────────────────────────────────────────────
            // abort 二义:user_ctrl_c=真 SIGINT(退出进程)vs user_interrupt=浏览器 Stop
            // (只中断 run)。空闲期若 flag 亮:SIGINT → 退出;残留的 interrupt → 复位丢弃,继续等。
            msg = inbox.popFront() orelse abi.takeLeadSubmission(web_alloc) orelse {
                if (app.abort.isAborted()) {
                    if (app.abort.reason() == .user_ctrl_c) break :outer;
                    app.abort.reset();
                }
                time.sleepMs(50);
                continue;
            };
            if (!startAbiSubmission(app, &abi, wb, web_alloc, &msg.?)) continue;
        }
        const message_input = [_][]const u8{if (msg) |*m| m.text else ""};
        const inputs: []const []const u8 = if (msg != null) &message_input else batch.inputs.items;
        // 自此到 run_done 是一个 Run:每条出口都写它的 run_done。
        generating_flag.store(true, .release);
        defer generating_flag.store(false, .release);

        const result = (if (msg == null and batch.run_kind == .history)
            runAbiHistory(session, &app.abort, wb.runId())
        else
            runAbiInputs(session, &app.abort, wb.runId(), inputs)) catch |err| {
            log.err("web", "ABI run failed: {s}: {s}", .{ @errorName(err), session.lastRefusal() });
            announceRunFailed(wb, @errorName(err));
            exit_code = 1;
            continue;
        };
        abi.publishToApp(app) catch {};
        const stop = sdk.types.StopReason.fromCode(result.stop_reason_code) catch {
            announceRunFailed(wb, "UnknownStopReason");
            exit_code = 1;
            continue;
        };
        var arena_state = std.heap.ArenaAllocator.init(web_alloc);
        defer arena_state.deinit();
        const failure = session.lastModelError(arena_state.allocator());
        wb.endRun(.{ .stop_reason = @tagName(stop), .model_error = if (failure) |detail| modelErrorView(detail) else null });
        abi.startTeammates(app);

        // run 因 abort 结束:据 reason 决定退出还是继续(复位供下一轮)。
        // user_ctrl_c=生成期真 SIGINT → 退出;user_interrupt=浏览器 Stop → 继续。
        if (stop == .aborted) {
            if (app.abort.reason() == .user_ctrl_c) break :outer;
            app.abort.reset();
        }
    }

    std.debug.print("\nweb session closed.\n", .{});
    return exit_code;
}

/// Ends the Run in progress as failed (it never returned): `run_done` names the
/// error in `error_name`, with no `stop_reason`, as SessionHost writes it.
pub fn announceRunFailed(wb: *WebBackend, error_name: []const u8) void { // U10-D 复用
    wb.endRun(.{ .error_name = error_name });
}

/// Ends a Run that returned. On a model failure (`api_error`,
/// `max_tokens_exhausted`) `model_error` is the structured detail (issue
/// #408), whose `message` is the displayable text; otherwise it is null.
pub fn announceRunFinished(wb: *WebBackend, stop_reason: []const u8, failure: ?*const model_error.Detail) void {
    wb.endRun(.{ .stop_reason = stop_reason, .model_error = if (failure) |detail| detail.view() else null });
}

test {
    std.testing.refAllDecls(@This());
}

test "U4 A5: web config sink 跨线程留存 dup(emit 后覆写源串,journal 仍旧值不悬挂)" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = WebBackend.init(a, &journal);
    defer wb.deinit();
    var config_sink = WebConfigSink{ .wb = &wb };
    const sink = config_sink.sink();

    // 可变缓冲当 model 源串(模拟 app.activeModel() 借用会被 switchModel free/覆写)。
    var model_buf: [16]u8 = undefined;
    @memcpy(model_buf[0..7], "model-A");
    sink.emit(.{ .model = model_buf[0..7] });

    // emit 后覆写源串(模拟 switchModel free 旧 model_switch_owned + 指向新串)。
    @memcpy(model_buf[0..7], "ZZZZZZZ");

    // journal 里那条应是 dup 的 "model-A",不是被覆写的 "ZZZZZZZ"(证 dup/序列化在 emit 内)。
    const maybe = try journal.waitSince(a, 0, 0);
    try std.testing.expect(maybe != null);
    const lines = maybe.?;
    defer {
        for (lines) |l| a.free(l);
        a.free(lines);
    }
    try std.testing.expect(lines.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "model-A") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "ZZZZZZZ") == null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "config_changed") != null);
}

test "U5 B2: session_lifecycle.created 落 journal seq 0；closed 可 journal" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();

    // created 作第一条 → seq 0。
    journalSessionLifecycle(&journal, a, .{ .created = "abc123session" });
    try std.testing.expectEqual(@as(usize, 1), journal.count()); // 一条，下一 seq=1

    const maybe = try journal.waitSince(a, 0, 0);
    try std.testing.expect(maybe != null);
    const lines = maybe.?;
    defer {
        for (lines) |l| a.free(l);
        a.free(lines);
    }
    try std.testing.expect(lines.len == 1);
    // A wire v1 line (#444), byte for byte the fixture's shape.
    try std.testing.expectEqualStrings("{\"v\":1,\"type\":\"session_lifecycle\",\"data\":{\"created\":\"abc123session\"}}", lines[0]);

    // closed 可 journal（收尾）。
    journalSessionLifecycle(&journal, a, .{ .closed = "abc123session" });
    try std.testing.expectEqual(@as(usize, 2), journal.count());
}

test "#444 /command lines: command_result first, then the planned Run's user_message lines with its run_id" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = WebBackend.init(a, &journal);
    defer wb.deinit();

    // What execCommand records for a batch: a prompt and an edit plan one Run.
    var batch: CommandBatch = .{};
    defer batch.deinit(a);
    batch.run_planned = true;
    batch.addEcho(a, "first", null);
    wb.journalHost(.{ .command_result = .{ .command = "prompt", .ok = true, .message = "queued for run" } });
    batch.addEcho(a, "second, edited", 3);
    wb.journalHost(.{ .command_result = .{ .command = "edit", .ok = true, .message = "queued for run" } });
    beginPlannedRun(&wb, &batch);
    wb.journalEvent(.stream_done);
    announceRunFinished(&wb, "end_turn", null);
    wb.journalEvent(.stream_done); // between Runs: no run_id

    const lines = (try journal.waitSince(a, 0, 0)).?;
    defer {
        for (lines) |l| a.free(l);
        a.free(lines);
    }
    const expected = [_][]const u8{
        "{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"prompt\",\"ok\":true,\"error_name\":null,\"message\":\"queued for run\"}}",
        "{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"edit\",\"ok\":true,\"error_name\":null,\"message\":\"queued for run\"}}",
        "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"first\",\"replaces\":null}}",
        "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"second, edited\",\"replaces\":3}}",
        "{\"v\":1,\"type\":\"stream_done\",\"run_id\":1,\"data\":null}",
        "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":1,\"trace_id\":null,\"stop_reason\":\"end_turn\",\"error_name\":null,\"model_error\":null}}",
        "{\"v\":1,\"type\":\"stream_done\",\"data\":null}",
    };
    try std.testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual(@as(u64, 0), wb.runId());
}

test "U6 A4: /state 快照含 agent roster(attach 见已 spawn 的 agent)" {
    const a = std.testing.allocator;
    const RegT = @import("metacodes-internal").core.agent_job_registry.AgentJobRegistry;
    const session_id = @import("metacodes-internal").core.session_id;

    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = WebBackend.init(a, &journal);
    defer wb.deinit();

    // 最小 App(undefined trick):只初始化 snapshot() 触及的字段。
    var app: app_mod.App = undefined;
    app.allocator = a;
    app.config = @import("metacodes-internal").types.Config{}; // provider_kind=.anthropic(activeModel 读它)
    app.snapshot_cache = null; // → snapshotSlices 走 activeModel/additionalDirs 直读
    app.additional_dirs_abs = null;
    app.plugin_snapshot = null;
    app.usage = .{};
    app.session_id = session_id.SessionId.single;
    app.permission_ctx = @import("metacodes-internal").permission_root.createContext(.default, a);
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    app.api_client = @import("metacodes-internal").client.Client.initWithBaseUrl(a, io_rt.io(), "k", "m", null);
    defer app.api_client.deinit();
    // agent_jobs:直接赋值(勿经 copied local——registry 含 mutex/ArrayList,值拷会双释)。
    app.agent_jobs = try RegT.init(a, "k", null, "m", .anthropic);
    defer app.agent_jobs.?.deinit();
    try app.agent_jobs.?.pushTestEntryFull(app.session_id, "Explore", "scan files", 3, 100, "Grep", "{}", .running);
    // tasks 必须真 init:snapshot() 走 snapshotTasks 要拿 mutex。undefined 的 mutex 在
    // POSIX 侥幸不崩(pthread 返回错误码被吞),Windows SRW 顺垃圾指针走 → 段错误。
    app.tasks = @import("metacodes-internal").core.task_store.TaskStore.init(a);
    defer app.tasks.deinit();

    var inbox = SubmissionQueue.init(a);
    defer inbox.deinit();
    var generating_flag = std.atomic.Value(bool).init(false);
    var src = StateSource{ .app = &app, .wb = &wb, .inbox = &inbox, .journal = &journal, .generating = &generating_flag };

    const json = try StateSource.snapshot(@ptrCast(&src), a);
    defer a.free(json);

    // roster 里那条 Explore agent(agent_type/state 投影)。
    try std.testing.expect(std.mem.indexOf(u8, json, "\"agents\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"agent_type\":\"Explore\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"state\":\"running\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tool_calls\":3") != null);
    // seq 与它所属的 journal epoch 也在(附着握手:?since=seq&epoch=epoch)。
    try std.testing.expect(std.mem.indexOf(u8, json, "\"seq\":") != null);
    var epoch_buf: [40]u8 = undefined;
    const epoch_field = try std.fmt.bufPrint(&epoch_buf, "\"epoch\":\"{s}\"", .{&journal.epochHex()});
    try std.testing.expect(std.mem.indexOf(u8, json, epoch_field) != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"plugin_inventory\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "metacodes.plugin-inventory/v1") != null);
}
