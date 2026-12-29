//! Web 会话驱动 —— `metacodes serve` 每个 session 的主循环(daemon/app_driver.zig 调 drive)。
//!
//! 角色对照:repl/loop.zig 的 web 等价物,但**只做编排不做表达**:
//!   等 inbox 消息(POST /message 入队)→ startAbiSubmission(应用该消息的 model/
//!   permission_mode → beginRun + journal 回显 user_message)→
//!   经 AgentCore ABI Session 运行(web/abi_host.zig 把 ABI 事件写进 journal,UI 请求走
//!   WebBackend 对话框;ABI Session 自己存 transcript)→ journal 通告 run_done(endRun)→ 回到等待。
//!
//! 生成期入队的消息天然排队(inbox 是 SubmissionQueue,线程安全),本轮结束逐条续跑——
//! 对齐 TUI 的 commandQueue 语义,但不需要 watcher 线程:HTTP 线程就是输入线程。
//!
//! 退出:宿主置 stop flag → drive 返回,宿主收尾(close journal → SSE 连接收到
//! session_closed → stop server)。生成期的 user_interrupt 只中断当前 run(对齐 TUI)。

const std = @import("std");
const session_inputs = @import("metacodes-base").app.session_inputs;
const time = @import("metacodes-base").util.time;
const session_host = @import("metacodes-base").app.session_host;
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
const wire = @import("metacodes-base").wire_v1;
const permission_names = @import("../permission_names.zig");

const EventJournal = journal_mod.EventJournal;
const WebBackend = backend_mod.WebBackend;
const WebServer = server_mod.WebServer;
const Submission = submission_mod.Submission;
const SubmissionQueue = submission_mod.SubmissionQueue;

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
    fn emitThunk(ctx: *anyopaque, ev: wire.ConfigChange) void {
        const self: *WebConfigSink = @ptrCast(@alignCast(ctx));
        if (self.mode_source == .kernel and ev == .mode) return;
        self.wb.journalEvent(.{ .config_changed = ev }); // journal dup → borrow 同步序列化后即可释放
    }
    pub fn sink(self: *WebConfigSink) wire.ConfigEventSink { // U10-D 复用
        return .{ .ctx = @ptrCast(self), .emitFn = &emitThunk };
    }
};

/// U5 B2:把一条 session_lifecycle 事件以 wire v1 行写进 journal（进 seq 流，附着重放可见
/// session 边界）。created 挂 journal init 后（seq 0），closed 挂 journal.close 前。不属于
/// 任何 Run,故无 run_id。best-effort（OOM 静默丢）。
pub fn journalSessionLifecycle(journal: *EventJournal, alloc: std.mem.Allocator, ev: wire.SessionLifecycle) void { // U10-D 复用
    const line = wire.writeJournalEvent(alloc, null, .{ .session_lifecycle = ev }) catch return;
    defer alloc.free(line);
    journal.append(line);
}

/// /state 快照的数据源:driver 拥有,server 经回调读(HTTP 线程)。
/// U11:pub + generating 改指针——daemon serve/serve_multi 复用同一 StateSource
/// (rich /state + /command 入队),不再各自 trivialState "{}" / 501。
pub const StateSource = struct {
    wb: *WebBackend,
    inbox: *SubmissionQueue,
    journal: *EventJournal, // U5 B1:快照带 seq(锁内 count())供附着握手
    /// 生成期标志(driver 维护;web run 持有自己的,daemon 指 host.generating)。
    generating: *std.atomic.Value(bool),
    abi: *WebAbi,

    pub fn spans(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *StateSource = @ptrCast(@alignCast(ctx));
        return self.abi.readSpans(allocator);
    }

    pub fn snapshot(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *StateSource = @ptrCast(@alignCast(ctx));
        const seq = self.journal.count(); // 锁内取（Linus ①：seq 定序 + 跨线程可见性）
        const epoch = self.journal.epochHex(); // seq 所属的 journal(重连游标 ?since=seq&epoch=epoch)
        const AgentView = struct {
            id: []const u8,
            agent_type: []const u8,
            state: []const u8,
            turns: u32,
            tool_calls: u32,
            foreground: bool,
        };
        const jobs_json = try self.abi.readJobs(allocator);
        defer allocator.free(jobs_json);
        const AbiJob = struct { id: []const u8, agent_type: []const u8, status: []const u8, turns: u32, tool_calls: u32, foreground: bool };
        const jobs = try std.json.parseFromSlice(struct { agent: []const AbiJob }, allocator, jobs_json, .{ .ignore_unknown_fields = true });
        defer jobs.deinit();
        const agent_views = try allocator.alloc(AgentView, jobs.value.agent.len);
        defer allocator.free(agent_views);
        for (agent_views, jobs.value.agent) |*view, job| view.* = .{
            .id = job.id,
            .agent_type = job.agent_type,
            .state = job.status,
            .turns = job.turns,
            .tool_calls = job.tool_calls,
            .foreground = job.foreground,
        };
        const tasks_json = try self.abi.readTasks(allocator);
        defer allocator.free(tasks_json);
        const AbiTask = struct { id: []const u8, subject: []const u8, status: []const u8 };
        const tasks = try std.json.parseFromSlice(struct { tasks: []const AbiTask }, allocator, tasks_json, .{ .ignore_unknown_fields = true });
        defer tasks.deinit();
        const TaskView = struct { id: []const u8, subject: []const u8, state: []const u8 };
        const task_views = try allocator.alloc(TaskView, tasks.value.tasks.len);
        defer allocator.free(task_views);
        for (task_views, tasks.value.tasks) |*view, task| view.* = .{ .id = task.id, .subject = task.subject, .state = task.status };

        var plugin_inventory = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            self.abi.plugin_inventory_json,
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

        const view = try self.abi.view(allocator);
        defer view.deinit(allocator);
        const directories = try std.json.parseFromSlice(Directories, allocator, view.directories_json, .{});
        defer directories.deinit();
        const tokens = self.abi.session.usageTotals();
        return stringifyJson(allocator, .{
            .seq = seq,
            .epoch = @as([]const u8, &epoch),
            .session_id = view.session_id,
            .model = view.summary.model,
            .additional_dirs = directories.value.directories,
            .permission_mode = view.summary.permission_mode,
            .input_tokens = tokens.input_tokens,
            .output_tokens = tokens.output_tokens,
            .cost_usd = tokens.costUsd(view.summary.model),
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
    /// 命令 push 进 inbox,driver 在空闲点(它独占 conversation/allocator 时)执行 execAbiCommand,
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
    /// `execAbiCommand`: a prompt or an `/edit` echoes its text; a macro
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

fn journalPlannedRun(wb: *WebBackend, batch: *const CommandBatch, run_id: u64) void {
    for (batch.echoes.items) |echo| {
        wb.journalHost(.{ .user_message = .{ .run_id = run_id, .text = echo.text, .replaces = echo.replaces } });
    }
}

pub fn execConfigCommand(svc: *session_service_mod.SessionService, allocator: std.mem.Allocator, wb: *WebBackend, trimmed: []const u8, intent: session_service_mod.service_intent.InputIntent) void {
    const outcome = session_service_mod.configOutcome(svc, allocator, intent);
    var buf: [256]u8 = undefined;
    const message = if (outcome.kind == .unhandled)
        std.fmt.bufPrint(&buf, "unsupported here: {s}", .{trimmed}) catch "unsupported command"
    else
        outcome.render(&buf);
    const ok = outcome.ok and outcome.kind != .unhandled;
    wb.journalHost(.{ .command_result = .{
        .command = commandName(intent),
        .ok = ok,
        .error_name = if (ok) null else refusalName(outcome),
        .message = if (message.len > 0) message else null,
    } });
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

fn applySubmissionConfig(wb: *WebBackend, web_alloc: std.mem.Allocator, submission: *const Submission, abi: *WebAbi) bool {
    const svc = &abi.service;
    var reason_buf: [256]u8 = undefined;
    // Check the mode before switching the model: a refusal found after setTurnModel would
    // leave the model switched for a message that is then refused.
    if (submission.permission_mode) |mode| {
        if (svc.checkPermMode(permission_names.toKernel(mode))) |refusal| {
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
        abi.setPermissionMode(wb, mode) catch {
            journalRejected(wb, submission, abi.session.lastRefusal());
            return false;
        };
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
        .permission_mode = if (submission.permission_mode) |m| @tagName(permission_names.toKernel(m)) else null,
    } });
}

fn journalShellResult(wb: *WebBackend, web_alloc: std.mem.Allocator, command: []const u8, result: []const u8) void {
    const json_util = @import("metacodes-base").util.json;
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(web_alloc);
    msg_buf.appendSlice(web_alloc, "$ ") catch return;
    msg_buf.appendSlice(web_alloc, command) catch return;
    if (std.mem.startsWith(u8, result, "Output hidden:")) {
        msg_buf.appendSlice(web_alloc, "\n") catch return;
        msg_buf.appendSlice(web_alloc, result) catch return;
        wb.journalHost(.{ .command_result = .{ .command = "shell", .ok = true, .message = msg_buf.items } });
        return;
    }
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

const Directories = struct { directories: []const []const u8 };

pub const WebAbi = struct {
    gpa: std.mem.Allocator,
    session: *abi_session.Session,
    service: session_service_mod.SessionService,
    updates: session_inputs.Updates,
    abort: *AbortSignal,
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
    plugin_inventory_json: []u8,

    pub fn init(gpa: std.mem.Allocator, session: *abi_session.Session, driver: session_host.Driver) !WebAbi {
        var self: WebAbi = .{
            .plugin_inventory_json = driver.plugin_inventory_json,
            .gpa = gpa,
            .session = session,
            .service = session_service_mod.SessionService.init(driver.commands),
            .updates = driver.updates,
            .abort = driver.abort,
            .route = .{ .gpa = gpa },
            .team = .{ .gpa = gpa, .api = session.api, .runtime = session.runtime },
        };
        errdefer self.deinit();
        const active = driver.route;
        self.effort = active.effort;
        var opened = session_open.route(active) catch return self;
        opened.auth_scheme = .{};
        opened.dialect = null;
        try self.route.store(.{ .route = opened, .effort = self.effort });
        self.follow() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => log.warn("web", "initial ABI route sync failed ({s}: {s})", .{ @errorName(err), self.session.lastRefusal() }),
        };
        return self;
    }

    pub const Summary = struct {
        model: []u8,
        permission_mode: []const u8,
    };

    pub const View = struct {
        summary: Summary,
        session_id: []u8,
        directories_json: []u8,

        pub fn deinit(self: View, allocator: std.mem.Allocator) void {
            allocator.free(self.summary.model);
            allocator.free(self.session_id);
            allocator.free(self.directories_json);
        }
    };

    pub fn deinit(self: *WebAbi) void {
        self.team.close();
        self.gpa.free(self.plugin_inventory_json);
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

    fn publishRunState(self: *WebAbi) error{OutOfMemory}!void {
        self.updates.record_mode(self.updates.ctx, nativeMode(self.session.permission_mode));
        try self.publish();
    }

    fn setPermissionMode(self: *WebAbi, wb: *WebBackend, mode: sdk.types.PermissionMode) abi_session.Error!void {
        const unchanged = @intFromEnum(mode) == modeCode(self.session.permission_mode);
        try self.session.setPermissionMode(@intFromEnum(mode));
        const accepted = nativeMode(self.session.permission_mode);
        self.updates.record_mode(self.updates.ctx, accepted);
        if (unchanged) wb.journalEvent(.{ .config_changed = .{ .mode = accepted } });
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

    fn startTeammates(self: *WebAbi) void {
        const current = self.updates.teammate_launch orelse return;
        const launch = current(self.updates.ctx) orelse return;
        const team_name = (self.session.teamName(self.gpa) catch return) orelse return;
        self.gpa.free(team_name);
        const kernel = kernel_runtime.started() orelse return;
        const start = SessionStart.init(launch, self.gpa, kernel, launch.configured_mcp) catch |err| {
            log.warn("swarm", "teammates could not be started: {s}", .{@errorName(err)});
            return;
        };
        defer start.deinit(self.gpa);
        const placement = teammates.Placement.prepare(self.gpa, launch.worktree, launch.policy) catch |err| {
            log.warn("swarm", "teammates could not be started: {s}", .{@errorName(err)});
            return;
        };
        defer placement.deinit(self.gpa);
        self.team.fulfil(.{
            .lead = self.session,
            .config = start.config(.{ .new = "" }),
            .placement = placement,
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

    fn summaryLocked(self: *const WebAbi, allocator: std.mem.Allocator) error{OutOfMemory}!Summary {
        return .{ .model = try allocator.dupe(u8, self.model), .permission_mode = modeName(self.permission_mode) };
    }

    pub fn summary(self: *WebAbi, allocator: std.mem.Allocator) error{OutOfMemory}!Summary {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        return self.summaryLocked(allocator);
    }

    pub fn view(self: *WebAbi, allocator: std.mem.Allocator) error{OutOfMemory}!View {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        const info = try self.summaryLocked(allocator);
        errdefer allocator.free(info.model);
        const session_id = try allocator.dupe(u8, self.session_id);
        errdefer allocator.free(session_id);
        return .{
            .summary = info,
            .session_id = session_id,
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

    fn prepareRun(self: *WebAbi) abi_session.Error!void {
        try self.follow();
        self.followMcp();
        self.followSkills();
    }

    fn followMcp(self: *WebAbi) void {
        const dirs = self.updates.mcp_dirs(self.updates.ctx) orelse return;
        var client: mcp_status.Client = .{ .api = self.session.api, .runtime = self.session.runtime, .workspace_root = self.session.workspace_root };
        client.follow(self.gpa, dirs) catch |err| switch (err) {
            error.Busy => {},
            else => {
                const why = client.lastRefusal();
                log.warn("mcp", "MCP servers were not checked for changes: {s}", .{if (why.len > 0) why else @errorName(err)});
            },
        };
        waitForMcp(&client, self.gpa, self.abort);
    }

    fn followSkills(self: *WebAbi) void {
        const next_inputs = self.updates.poll_skills(self.updates.ctx, self.skills_stale) orelse return;
        self.skills_stale = true;
        const kernel = kernel_runtime.started() orelse return;
        const next = session_open.resolveSkills(next_inputs.skills, self.gpa, kernel, self.session.workspace_root, next_inputs.home) catch return;
        defer next.destroy(self.gpa);
        if (next.handle == null) return;
        var reason: skill_catalog.Reason = .{};
        if (next.bindPolicy(self.session.handle, &reason)) {
            self.skills_stale = false;
            return;
        }
        log.warn("skill", "the session keeps its earlier Skills: the changed ones were not bound ({s})", .{if (reason.len > 0) reason.text() else "refused"});
    }

    fn invocableSkill(self: *WebAbi, name: []const u8) bool {
        self.followSkills();
        const update = self.updates.poll_skills(self.updates.ctx, true) orelse return false;
        const kernel = kernel_runtime.started() orelse return false;
        const catalog = session_open.resolveSkills(update.skills, self.gpa, kernel, self.session.workspace_root, update.home) catch return false;
        defer catalog.destroy(self.gpa);
        const skill = catalog.find(name) orelse return false;
        return skill.user_invocable;
    }

    fn follow(self: *WebAbi) abi_session.Error!void {
        const routing = self.updates.refresh_route(self.updates.ctx);
        if (routing.refresh_error) |err| log.warn("web", "the provider credential was not refreshed ({s}); continuing with the current one", .{@errorName(err)});
        const target = session_open.target(routing.route) catch return error.Refused;
        if (!self.route.matches(target)) {
            if (self.route.sameConnection(target.route)) {
                if (!std.mem.eql(u8, self.route.model, target.route.model)) {
                    try self.session.setModel(target.route.model);
                }
                if (!optionalStrEql(self.route.effort, target.effort)) {
                    try self.session.setReasoningEffort(target.effort);
                }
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
        self.effort = target.effort;
        try session_open.followModelTiers(routing.tiers, self.gpa, self.session);
        const code = permissionCode(self.service.currentMode());
        if (code != modeCode(self.session.permission_mode)) try self.session.setPermissionMode(code);
        try self.publish();
    }
};

fn optionalStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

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

fn nativeMode(mode: sdk.protocol.PermissionMode) permission_names.NativeMode {
    return switch (mode) {
        .default => .default,
        .accept_edits => .accept_edits,
        .auto => .auto,
        .dont_ask => .dont_ask,
        .full_access => .bypass_permissions,
    };
}

fn waitForMcp(client: *mcp_status.Client, gpa: std.mem.Allocator, abort: *const AbortSignal) void {
    while (!abort.isAborted() and !client.settled(gpa)) time.sleepMs(20);
}

fn connectMcp(launch: session_inputs.Launch, abort: *const AbortSignal, gpa: std.mem.Allocator, kernel: kernel_runtime.Started) bool {
    if (!launch.configured_mcp) return false;
    var client: mcp_status.Client = .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = launch.workspace.root };
    client.connect(gpa, null) catch |err| {
        const why = client.lastRefusal();
        log.warn("mcp", "the configured MCP servers were not connected: {s}", .{if (why.len > 0) why else @errorName(err)});
        return false;
    };
    waitForMcp(&client, gpa, abort);
    return true;
}

const SessionStart = struct {
    workspace: session_inputs.Workspace,
    route: abi_session.Route,
    permission_mode_code: u32,
    rules: *permission_rules.Rules,
    skills: *skill_catalog.Catalog,
    policy_json: []u8,
    team: sdk.types.TeamConfigV1,

    fn init(launch: session_inputs.Launch, gpa: std.mem.Allocator, kernel: kernel_runtime.Started, configured_mcp: bool) !SessionStart {
        const stall = @import("../app/run_policy.zig").interactiveStall(launch.stall_gate);
        const policy_json = try session_open.runPolicyJson(launch.policy, gpa, .{
            .configured_mcp = configured_mcp,
            .stall_gate = if (stall) |mode| @tagName(mode) else null,
        });
        errdefer gpa.free(policy_json);
        const rules = try session_open.permissionRules(gpa, launch.permissions);
        errdefer rules.destroy(gpa);
        const route = try session_open.route(launch.route);
        const workspace = launch.workspace;
        const skills = try session_open.resolveSkills(launch.skills, gpa, kernel, workspace.root, workspace.home);
        return .{
            .workspace = workspace,
            .route = route,
            .permission_mode_code = permissionCode(launch.mode),
            .rules = rules,
            .skills = skills,
            .policy_json = policy_json,
            .team = session_open.leadTeam(),
        };
    }

    fn deinit(self: *const SessionStart, gpa: std.mem.Allocator) void {
        self.skills.destroy(gpa);
        self.rules.destroy(gpa);
        gpa.free(self.policy_json);
    }

    fn config(self: *const SessionStart, session_id: session_open.SessionId) abi_session.Config {
        var cfg = session_open.config(self.workspace, .{
            .route = self.route,
            .session_id = session_id,
            .permission_mode_code = self.permission_mode_code,
            .rules = &self.rules.set,
            .skills = self.skills,
            .team = &self.team,
            .policy_json = self.policy_json,
        });
        cfg.auto_title_code = sdk.types.AUTO_TITLE_OFF;
        return cfg;
    }
};

pub fn openAbiSession(product: session_host.Session, gpa: std.mem.Allocator, kernel: kernel_runtime.Started, resources: *abi_host.OwnedBackend) !*abi_session.Session {
    resources.permission_memory = .{ .ctx = product.ctx, .remember = product.remember };
    var refusal: abi_session.Refusal = .{};
    var host = resources.callbacks();
    host.open_refusal = &refusal;
    var transferred = false;
    errdefer if (!transferred) {
        host.release(host.callbacks.ctx);
    };
    const launch = product.launch(product.ctx);
    const connected = connectMcp(launch, product.abort, gpa, kernel);
    const start = SessionStart.init(launch, gpa, kernel, connected) catch |err| {
        switch (err) {
            error.InvalidRule => log.err("web", "a permission rule in the settings or --allowedTools/--disallowedTools cannot be parsed; fix it and start again", .{}),
            error.ResourceLimit => log.err("web", "the permission rules exceed the limit (at most 1024 rules, 64 KiB each, 1 MiB in total); trim them and start again", .{}),
            else => {},
        }
        return err;
    };
    defer start.deinit(gpa);
    const config = start.config(if (product.restore) .{ .saved = product.id.asSlice() } else .{ .new = product.id.asSlice() });
    product.release_writer(product.ctx);
    transferred = true;
    return abi_session.Session.open(gpa, kernel.api, kernel.runtime, config, host) catch |err| {
        if (refusal.len > 0) log.err("web", "the agent kernel gave this reason for refusing the session: {s}", .{refusal.text()});
        return err;
    };
}

pub fn startAbiSubmission(abi: *WebAbi, wb: *WebBackend, web_alloc: std.mem.Allocator, submission: *const Submission) bool {
    const run_id = wb.nextRunId(abi.session.last_run_id) catch |err| {
        journalRejected(wb, submission, @errorName(err));
        return false;
    };
    if (!applySubmissionConfig(wb, web_alloc, submission, abi)) return false;
    abi.prepareRun() catch {
        journalRejected(wb, submission, abi.session.lastRefusal());
        return false;
    };
    wb.beginRunAt(run_id);
    wb.journalHost(.{ .user_message = .{ .run_id = run_id, .text = submission.text } });
    return true;
}

pub fn execAbiCommand(abi: *WebAbi, wb: *WebBackend, web_alloc: std.mem.Allocator, cmd: []const u8, batch: *CommandBatch) void {
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    const service_intent = session_service_mod.service_intent;
    if (service_intent.unregistered(trimmed)) |line| switch (line) {
        .text => return queuePrompt(wb, web_alloc, trimmed, batch, "prompt", "queued for run"),
        .name => |name| if (!abi.invocableSkill(name)) {
            var note_buffer: [256]u8 = undefined;
            return queuePrompt(wb, web_alloc, trimmed, batch, name, service_intent.unregisteredNote(&note_buffer, name));
        },
    };
    const intent = service_intent.parse(trimmed);
    switch (intent) {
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
        .prompt => return queuePrompt(wb, web_alloc, trimmed, batch, "prompt", "queued for run"),
        .command => |command| {
            if (std.mem.eql(u8, command.verb, "mode")) {
                const svc = &abi.service;
                if (command.args.len == 0) {
                    const shown = svc.showPermMode();
                    var shown_buffer: [256]u8 = undefined;
                    wb.journalHost(.{ .command_result = .{ .command = "mode", .ok = true, .message = shown.render(&shown_buffer) } });
                    return;
                }
                const mode: sdk.types.PermissionMode = sdk.types.PermissionMode.parseName(command.args) orelse {
                    execConfigCommand(svc, web_alloc, wb, trimmed, intent);
                    return;
                };
                const outcome = svc.checkPermMode(permission_names.toKernel(mode)) orelse blk: {
                    abi.setPermissionMode(wb, mode) catch |err| {
                        abiCommandFailed(abi, wb, "mode", err);
                        return;
                    };
                    break :blk session_service_mod.CommandOutcome{ .kind = .mode_changed, .ok = true, .data = .{ .mode = svc.currentMode() } };
                };
                var buffer: [256]u8 = undefined;
                wb.journalHost(.{ .command_result = .{ .command = "mode", .ok = outcome.ok, .error_name = if (outcome.ok) null else refusalName(outcome), .message = outcome.render(&buffer) } });
                return;
            }
            if (std.mem.eql(u8, command.verb, "edit")) {
                abiEdit(abi, wb, web_alloc, command.args, batch);
                return;
            }
            if (std.mem.eql(u8, command.verb, "add-dir")) {
                abiAddDirectory(abi, wb, web_alloc, abi.updates.cwd(abi.updates.ctx), command.args);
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
                abi.follow() catch |err| {
                    abiCommandFailed(abi, wb, "compact", err);
                    return;
                };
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
    execConfigCommand(&abi.service, web_alloc, wb, trimmed, intent);
    abi.follow() catch |err| log.err("web", "the ABI session did not follow {s}: {s}: {s}", .{ trimmed, @errorName(err), abi.session.lastRefusal() });
}

fn queuePrompt(wb: *WebBackend, web_alloc: std.mem.Allocator, text: []const u8, batch: *CommandBatch, command: []const u8, message: []const u8) void {
    const input = web_alloc.dupe(u8, text) catch {
        wb.journalHost(.{ .command_result = .{ .command = command, .ok = false, .error_name = "OutOfMemory" } });
        return;
    };
    batch.inputs.append(web_alloc, input) catch {
        web_alloc.free(input);
        wb.journalHost(.{ .command_result = .{ .command = command, .ok = false, .error_name = "OutOfMemory" } });
        return;
    };
    batch.run_planned = true;
    batch.addEcho(web_alloc, text, null);
    wb.journalHost(.{ .command_result = .{ .command = command, .ok = true, .message = message } });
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
    abi.prepareRun() catch |err| {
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
    const position = edit.position;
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

fn compactSaveWarning(outcome_code: u32, error_code: u32) ?[]const u8 {
    if (outcome_code == sdk.types.TRANSCRIPT_OUTCOME_FAILED) {
        return switch (error_code) {
            sdk.types.TRANSCRIPT_ERROR_NO_SPACE, sdk.types.TRANSCRIPT_ERROR_IO => " (warning: compaction was not saved to disk; disk may be full)",
            else => " (warning: compaction was not saved to disk)",
        };
    }
    if (outcome_code == sdk.types.TRANSCRIPT_OUTCOME_WRITTEN and error_code != sdk.types.TRANSCRIPT_ERROR_NONE) {
        return switch (error_code) {
            sdk.types.TRANSCRIPT_ERROR_NO_SPACE, sdk.types.TRANSCRIPT_ERROR_IO => " (warning: session metadata was not updated on disk; disk may be full)",
            else => " (warning: session metadata was not updated on disk)",
        };
    }
    return null;
}

fn abiCompactResult(abi: *WebAbi, wb: *WebBackend) void {
    abi.compacts += 1;
    const result = abi.session.compact(abi.compacts) catch |err| {
        wb.journalHost(.{ .command_result = .{ .command = "compact", .ok = false, .error_name = @errorName(err), .message = nonEmpty(abi.session.lastRefusal()) } });
        return;
    };
    var buf: [256]u8 = undefined;
    const ok = result.outcome_code != sdk.types.COMPACT_ABORTED;
    const warning = compactSaveWarning(result.transcript_outcome_code, result.transcript_error_code) orelse "";
    const message = switch (result.outcome_code) {
        sdk.types.COMPACT_NO_CHANGE => "nothing to compact",
        sdk.types.COMPACT_ABORTED => nonEmpty(abi.session.lastRefusal()) orelse "compact aborted",
        else => std.fmt.bufPrint(&buf, "compacted ({d} → {d} context tokens){s}", .{ result.before_context_tokens, result.after_context_tokens, warning }) catch "compacted",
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

pub fn drive(binding: *const SessionBinding, allocator: std.mem.Allocator, stop_flag: *const std.atomic.Value(bool)) u8 {
    const state = &binding.state;
    const wb = state.wb;
    const abi = state.abi;
    const signal = abi.abort;
    const module = "daemon";
    var exit_code: u8 = 0;
    while (!stop_flag.load(.seq_cst)) {
        abi.pollEvents() catch |err| {
            log.err(module, "ABI idle events failed: {s}: {s}", .{ @errorName(err), abi.session.lastRefusal() });
            return 1;
        };
        var batch: CommandBatch = .{};
        defer batch.deinit(allocator);
        while (state.inbox.popCommand()) |command| {
            defer allocator.free(command);
            if (stop_flag.load(.seq_cst)) return exit_code;
            state.generating.store(true, .release);
            defer state.generating.store(false, .release);
            execAbiCommand(abi, wb, allocator, command, &batch);
        }
        if (stop_flag.load(.seq_cst)) break;
        if (signal.isAborted() and signal.reason() == .user_interrupt) signal.reset();

        var submission: ?Submission = null;
        defer if (submission) |*message| message.deinit(allocator);
        if (batch.run_planned) {
            if (!startAbiPlannedRun(abi, wb, allocator, &batch)) continue;
        } else {
            submission = state.inbox.popFront() orelse abi.takeLeadSubmission(allocator) orelse {
                time.sleepMs(50);
                continue;
            };
            if (!startAbiSubmission(abi, wb, allocator, &submission.?)) continue;
        }

        state.generating.store(true, .release);
        defer state.generating.store(false, .release);
        const result = if (submission) |message|
            runAbi(abi.session, signal, wb.runId(), message.text)
        else switch (batch.run_kind) {
            .history => runAbiHistory(abi.session, signal, wb.runId()),
            .inputs => runAbiInputs(abi.session, signal, wb.runId(), batch.inputs.items),
        };
        const completed = result catch |err| {
            log.err(module, "ABI run failed: {s}: {s}", .{ @errorName(err), abi.session.lastRefusal() });
            announceRunFailed(wb, @errorName(err));
            exit_code = 1;
            continue;
        };
        abi.publishRunState() catch {};
        const stop = sdk.types.StopReason.fromCode(completed.stop_reason_code) catch {
            announceRunFailed(wb, "UnknownStopReason");
            exit_code = 1;
            continue;
        };
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const failure = abi.session.lastModelError(arena.allocator());
        wb.endRun(.{ .stop_reason = @tagName(stop), .model_error = failure });
        abi.startTeammates();
        if (stop == .aborted and signal.reason() == .user_interrupt and !stop_flag.load(.seq_cst)) signal.reset();
    }
    return exit_code;
}

const SessionId = @import("metacodes-base").util.session_id.SessionId;

pub const SessionBindings = struct {
    gpa: std.mem.Allocator,
    factory: session_host.Pool,

    pub fn deinit(self: *SessionBindings) void {
        self.factory.release(self.factory.ctx);
    }

    pub fn takeFirst(self: *SessionBindings) ?SessionBinding {
        return .{ .product = self.factory.take_first(self.factory.ctx) orelse return null };
    }

    pub const Prepared = struct {
        pool: *const SessionBindings,
        id: SessionId,
        history: ?session_host.History,
        restore: bool,

        pub fn deinit(self: Prepared) void {
            if (self.history) |saved| self.pool.gpa.free(saved.dir);
        }

        pub fn bind(self: Prepared, io: std.Io, id: *const SessionId) !SessionBinding {
            const factory = self.pool.factory;
            const product = try factory.open(factory.ctx, io, id, self.restore);
            std.debug.assert(std.mem.eql(u8, product.id.asSlice(), self.id.asSlice()));
            return .{ .product = product };
        }

        pub fn diagnoseFormat(self: Prepared, binding: *const SessionBinding, diag: *server_mod.CreateDiagnostic) void {
            if (binding.product.format_error) |msg| if (msg.len > 0) {
                diag.set(msg);
                return;
            };
            const saved = self.history orelse return;
            const msg = saved.diagnostic(saved.dir, self.pool.gpa) orelse return;
            defer self.pool.gpa.free(msg);
            diag.set(msg);
        }
    };

    pub fn prepare(self: *const SessionBindings, id: SessionId, restore: bool, diag: *server_mod.CreateDiagnostic) server_mod.CreateError!Prepared {
        var diagnostic: ?[]u8 = null;
        defer if (diagnostic) |msg| {
            diag.set(msg);
            self.gpa.free(msg);
        };
        return .{
            .pool = self,
            .id = id,
            .history = try self.factory.preflight(self.factory.ctx, self.gpa, id, restore, &diagnostic),
            .restore = restore,
        };
    }
};

pub const SessionBinding = struct {
    product: session_host.Session,
    state: StateSource = undefined,
    abi: WebAbi = undefined,
    config_sink: WebConfigSink = undefined,

    pub fn interrupt(self: *SessionBinding, reason: @import("metacodes-base").util.abort.Reason) void {
        self.product.abort.abort(reason);
        self.abi.session.abort(self.state.wb.runId());
    }

    pub fn id(self: *const SessionBinding) SessionId {
        return self.product.id.*;
    }

    pub fn stopBackgroundWork(self: *SessionBinding) !void {
        try self.abi.stop();
        self.product.stop(self.product.ctx);
    }

    pub fn releaseOwned(self: *const SessionBinding) void {
        self.product.release(self.product.ctx);
    }

    pub fn open(self: *SessionBinding, gpa: std.mem.Allocator, kernel: kernel_runtime.Started, resources: *abi_host.OwnedBackend, generating: *std.atomic.Value(bool)) !void {
        const wb = &resources.backend;
        wb.abort = self.product.abort;
        wb.usage_totals = self.product.usage;
        const session = openAbiSession(self.product, gpa, kernel, resources) catch |err| {
            log.err("web", "the agent kernel refused the web session: {s}", .{@errorName(err)});
            return err;
        };
        try self.bindSession(gpa, session, resources, generating);
    }

    pub fn bindSession(self: *SessionBinding, gpa: std.mem.Allocator, session: *abi_session.Session, resources: *abi_host.OwnedBackend, generating: *std.atomic.Value(bool)) !void {
        errdefer closeOrDefer(session);
        const wb = &resources.backend;
        self.abi = try WebAbi.init(gpa, session, try self.product.driver(self.product.ctx, gpa));
        errdefer self.abi.deinit();
        try self.abi.publish();
        self.state = .{
            .wb = wb,
            .inbox = resources.inbox.?,
            .journal = wb.journal,
            .generating = generating,
            .abi = &self.abi,
        };
        self.config_sink = .{ .wb = wb, .mode_source = .kernel };
        self.product.subscribe(self.product.ctx, self.config_sink.sink());
        if (session.takeOpenNotice()) |notice| wb.journalHost(.{ .command_result = .{ .command = "goal", .ok = true, .message = notice } });
    }

    pub fn view(self: *SessionBinding) server_mod.SessionView {
        return .{
            .journal = self.state.journal,
            .web_backend = self.state.wb,
            .inbox = self.state.inbox,
            .abort = self.product.abort,
            .generating = self.state.generating,
            .state_ctx = @ptrCast(&self.state),
            .state_fn = &StateSource.snapshot,
            .command_fn = &StateSource.command,
            .spans_fn = &StateSource.spans,
        };
    }

    pub fn startServer(self: *SessionBinding, gpa: std.mem.Allocator, surface: server_mod.Surface) !*WebServer {
        const v = self.view();
        return WebServer.start(gpa, surface, .{
            .journal = v.journal,
            .web_backend = v.web_backend,
            .inbox = v.inbox,
            .abort = v.abort,
            .generating = v.generating,
            .state_ctx = v.state_ctx,
            .state_fn = v.state_fn,
            .command_fn = v.command_fn,
            .spans_fn = v.spans_fn,
        });
    }

    pub fn close(self: *SessionBinding) !void {
        self.product.subscribe(self.product.ctx, null);
        try self.abi.session.close();
        self.abi.deinit();
    }

    pub fn deinit(self: *SessionBinding) void {
        self.product.subscribe(self.product.ctx, null);
        const session = self.abi.session;
        self.abi.deinit();
        closeOrDefer(session);
    }

    fn closeOrDefer(session: *abi_session.Session) void {
        session.close() catch |err| {
            log.err("web", "Session destroy refused; retaining callbacks: {s}: {s}", .{ @errorName(err), session.lastRefusal() });
            session.deferClose();
        };
    }
};

/// Ends the Run in progress as failed (it never returned): `run_done` names the
/// error in `error_name`, with no `stop_reason`, as SessionHost writes it.
pub fn announceRunFailed(wb: *WebBackend, error_name: []const u8) void { // U10-D 复用
    wb.endRun(.{ .error_name = error_name });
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

    // What execAbiCommand records for a batch: a prompt and an edit plan one Run.
    var batch: CommandBatch = .{};
    defer batch.deinit(a);
    batch.run_planned = true;
    batch.addEcho(a, "first", null);
    wb.journalHost(.{ .command_result = .{ .command = "prompt", .ok = true, .message = "queued for run" } });
    batch.addEcho(a, "second, edited", 3);
    wb.journalHost(.{ .command_result = .{ .command = "edit", .ok = true, .message = "queued for run" } });
    wb.beginRunAt(1);
    journalPlannedRun(&wb, &batch, 1);
    wb.journalEvent(.stream_done);
    wb.endRun(.{ .stop_reason = "end_turn" });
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

test "compactSaveWarning reports failed disk persistence and metadata failures" {
    try std.testing.expectEqual(@as(?[]const u8, null), compactSaveWarning(sdk.types.TRANSCRIPT_OUTCOME_NONE, sdk.types.TRANSCRIPT_ERROR_NONE));
    try std.testing.expectEqual(@as(?[]const u8, null), compactSaveWarning(sdk.types.TRANSCRIPT_OUTCOME_WRITTEN, sdk.types.TRANSCRIPT_ERROR_NONE));
    const no_space = compactSaveWarning(sdk.types.TRANSCRIPT_OUTCOME_FAILED, sdk.types.TRANSCRIPT_ERROR_NO_SPACE).?;
    try std.testing.expect(std.mem.indexOf(u8, no_space, "disk may be full") != null);
    const perm = compactSaveWarning(sdk.types.TRANSCRIPT_OUTCOME_FAILED, sdk.types.TRANSCRIPT_ERROR_PERMISSION_DENIED).?;
    try std.testing.expect(std.mem.indexOf(u8, perm, "not saved to disk") != null);
    const meta_warn = compactSaveWarning(sdk.types.TRANSCRIPT_OUTCOME_WRITTEN, sdk.types.TRANSCRIPT_ERROR_NO_SPACE).?;
    try std.testing.expect(std.mem.indexOf(u8, meta_warn, "metadata was not updated") != null);
}
