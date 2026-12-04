//! REPL 主循环（M4 完整版）。
//!
//! 行为：
//! - tty 输入：raw mode + LineEditor（↑↓←→/Home/End/Ctrl+A/E/U/K）+ History + Markdown 渲染
//! - 非 tty 输入（pipe / 重定向 / CI）：退化到行缓冲模式（保持 M0 行为，便于自动化测试）
//! - 多行：行尾 `\` 续行；独占 `"""` 切换块模式（M4.4 Accumulator）
//! - 命令：/help /clear /tools /exit /retry /compact /history
//! - Ctrl+C：输入阶段 → 清 buffer（ISIG=false 让字节 0x03 落到 LineEditor）；生成阶段 → SIGINT → app.abort

const std = @import("std");
const pfs = @import("platform").fs;
const platform_sync = @import("platform").sync;
const platform_term = @import("platform").terminal;
const posix = std.posix;
const app_mod = @import("metacodes-runner").app_root;
const Conversation = @import("metacodes-internal").core.conversation.Conversation;
const tools = @import("metacodes-internal").tools_root;
const agent_loop = @import("metacodes-internal").core.agent_loop;
const ephemeral_query = @import("metacodes-internal").core.ephemeral_query;
const input = @import("input.zig");
const copy_select = @import("tui/copy_select.zig");
const complete = @import("complete.zig");
const paste_mod = @import("paste.zig");
const history_mod = @import("history.zig");
const user_echo = @import("user_echo.zig");
const cmd_output = @import("cmd_output.zig");
const dialogs = @import("dialogs.zig");
const multiline_mod = @import("multiline.zig");
const render_mod = @import("render.zig");
const transcript_mod = @import("metacodes-internal").core.transcript;
const transcript_viewer = @import("transcript_viewer.zig");
const picker_host = @import("picker_host.zig");
const picker_mod = @import("metacodes-runner").model_picker;
const aliases = @import("metacodes-runner").app.aliases;
const kernel_auth = @import("../kernel_auth.zig");
const auth_sdk = @import("agentcore-sdk");
const sign_in = @import("sign_in.zig");
const terminal_prompt = @import("../app/terminal_prompt.zig");
const sdk = @import("agentcore-sdk");
const progress = @import("progress.zig");
const render_region_mod = @import("tui/render_region.zig");
const resize_wake = @import("tui/resize_wake.zig");
const agent_job_registry_mod = @import("metacodes-internal").core.agent_job_registry;
const msg_queue_mod = @import("msg_queue.zig");
const tui_term_root = @import("tui/term.zig");
const tui_theme = @import("tui/theme.zig");
const session_theme = @import("tui/session_theme.zig");
const providers_cli = @import("../app/providers_cli.zig");
const splash_player = @import("tui/splash_player.zig");
const util_fs = @import("metacodes-base").util.fs;
const ui_backend_mod = @import("metacodes-internal").core.protocol.ui_backend;
const writer_backend_mod = @import("metacodes-internal").core.writer_backend;
const tee_backend_mod = @import("metacodes-internal").core.tee_backend;
const diagnostics_backend_mod = @import("metacodes-internal").core.diagnostics_backend;
pub const run_policy = @import("../app/run_policy.zig");
pub const goal_commands = @import("goal_commands.zig");
pub const model_switch = @import("model_switch.zig");
pub const history_commands = @import("history_commands.zig");
pub const mcp_status = @import("mcp_status.zig");
pub const loop_control = @import("loop_control.zig");
pub const loop_driver = @import("loop_driver.zig");
pub const scheduled = @import("scheduled.zig");
pub const task_panel = @import("task_panel.zig");
const run_journal = run_policy.journal;
const tui_backend_mod = @import("tui/tui_backend.zig");
const terminal_title = @import("tui/terminal_title.zig");
const goal_mod = @import("metacodes-internal").core.goal;
const usage_mod = @import("metacodes-internal").core.usage;
const types_mod = @import("metacodes-internal").types;
const util_time = @import("metacodes-base").util.time;
const model_command = @import("model_command.zig");
const session_service = @import("../session_service.zig");
const replay = @import("replay.zig");
const saved_transcript = @import("transcript.zig");
const kernel_runtime = @import("../kernel_runtime.zig");
const abi_session = @import("../abi_session.zig");
const foreground = @import("foreground.zig");
const host_tools = @import("../host_tools.zig");
const abi_run_policy = @import("../app/abi_run_policy.zig");
const skill_cli_adapter = @import("metacodes-internal").skills.cli_adapter;
const teamwork = @import("teamwork.zig");
const feedback_flow_mod = @import("feedback_flow.zig");

fn hasPendingRunInput(ctx: *anyopaque) bool {
    const queue: *msg_queue_mod.MsgQueue = @ptrCast(@alignCast(ctx));
    return queue.len() > 0;
}

/// 把 CoreEvent 的字节写到 stderr——非 TTY 的生成期 backend。
/// 对齐旧 DebugWriter.print 行为。
fn debugSink(_: *anyopaque, bytes: []const u8) void {
    cmd_output.print("{s}", .{bytes});
}

/// 建一个走 std.debug.print 的 WriterBackend(着色复刻旧 DebugWriter 继承的默认,TERM=dumb 时不着色)。
fn debugBackend(verbose: bool, show_retry: bool, usage_acc: ?*@import("metacodes-internal").core.usage.UsageTotals) writer_backend_mod.WriterBackend {
    return .{ .sink_ctx = undefined, .sink = debugSink, .colorize = !dumbTerm(termName()), .verbose = verbose, .show_retry = show_retry, .usage_acc = usage_acc };
}

fn termName() ?[]const u8 {
    return if (std.c.getenv("TERM")) |name| std.mem.span(name) else null;
}

fn dumbTerm(term_name: ?[]const u8) bool {
    return if (term_name) |name| std.mem.eql(u8, name, "dumb") else false;
}

fn drawsTui(stdin_tty: bool, term_name: ?[]const u8) bool {
    return stdin_tty and !dumbTerm(term_name);
}

/// How the REPL starts.
pub const Startup = struct {
    /// `--resume <id>`: what apps/cli/src/main.zig restored before the REPL started.
    resumed: ?app_mod.App.ResumedConversation = null,
    /// The startup splash, as apps/cli/src/main.zig left it.
    splash: Splash = .not_started,
    /// The descriptor the prompt reads: stdin, or a pipe in tests.
    input_fd: c_int = 0,
};

/// The startup splash before the banner.
pub const Splash = union(enum) {
    /// Nobody started it: the banner plays it first (sequentially).
    not_started,
    /// Started before `App.init` and playing on its own thread (`startSplash`).
    playing: *splash_player.Background,
    /// The gate kept it off.
    off,
};

/// Start the startup splash on its own thread, so it plays while `App.init`
/// runs instead of after it (2026-10-23: ~4 s of blank terminal, then 1.5 s
/// of animation). Same gate as the sequential splash
/// (`playStartupSplash`); `variant` is the theme the App will use, resolved
/// first because its terminal query must not race the splash for stdin.
/// Until the REPL's banner (or `stopSplash`) the caller must leave the
/// terminal alone.
pub fn startSplash(allocator: std.mem.Allocator, variant: tui_theme.Variant, state_root: []const u8) Splash {
    const plan = splashPlan(allocator, state_root) orelse return .off;
    const bg = splash_player.Background.start(allocator, plan, splashStyle(variant), splashSeed()) catch |err| {
        @import("metacodes-base").util.log.debug("splash", "background start failed: {s}; playing after init", .{@errorName(err)});
        return .not_started;
    };
    return .{ .playing = bg };
}

/// Settle a playing splash now: startup failed and is about to say why.
pub fn stopSplash(splash: Splash) void {
    switch (splash) {
        .playing => |bg| endSplash(bg, .stop),
        .not_started, .off => {},
    }
}

fn endSplash(bg: *splash_player.Background, how: enum { wait, stop }) void {
    const plan = bg.plan;
    const mode = bg.style.mode;
    const outcome = switch (how) {
        .wait => bg.finish(),
        .stop => bg.cancel(),
    };
    logSplash(outcome, plan, mode);
}

fn logSplash(outcome: splash_player.Outcome, plan: splash_player.Plan, mode: @import("tui/splash.zig").ColorMode) void {
    @import("metacodes-base").util.log.debug("splash", "{s} ({d}x{d}, {s})", .{ @tagName(outcome), plan.layout.cols, plan.layout.rows, @tagName(mode) });
}

pub fn run(app: *app_mod.App, allocator: std.mem.Allocator, startup: Startup) !void {
    // A splash still playing ends before an error below is printed.
    var splash = startup.splash;
    errdefer stopSplash(splash);
    // Evaluation is opt-in and fail-closed: without METACODES_EVAL_METADATA no
    // object is created; when set, malformed/incomplete grounding aborts before
    // any rollout can be mistaken for comparable evidence.
    var eval_runtime = try run_policy.EvaluationRuntime.fromEnvironment(allocator);
    defer if (eval_runtime) |*runtime| runtime.deinit();

    // 启动 prompt 建议:基于 git 最近改动的文件给一条灰色提示(对齐 Claude Code)。它的 git log
    // 先在后台跑起来,与 banner 并行;首个输入框至多等它 STARTUP_SUGGESTION_WAIT_MS。
    // A resumed session goes on with its conversation; the suggestion is for a new one.
    var suggestion_git: StartupSuggestionGit = .{};
    if (startup.resumed == null and platform_term.isatty(1)) suggestion_git.start();
    defer suggestion_git.finish();

    printStartupBanner(app, allocator, splash);
    splash = .off; // ended (and freed) by the banner
    // A stored default passed over for want of a credential (#485): once.
    if (app.startup_notice) |notice| cmd_output.print("{s}{s}{s}\n\n", .{ session_theme.theme.warn, notice, session_theme.theme.reset });
    if (app.startsUnconfigured()) printFirstStartNotice(app);

    printStartupSuggestion(&suggestion_git);

    // U11(issue #3):config/会话 mutation 统一走 SessionService(web/daemon 同一命令面);
    // 渲染仍留 TUI。借 *App、不持 backend,方法只在本(driver)线程调。
    var svc = session_service.SessionService.init(app);
    var history = history_mod.History.init(allocator);
    defer history.deinit();

    // 历史文件路径：<state root>/history
    const hist_path = try historyPath(allocator, app.stateRoot());
    defer allocator.free(hist_path);
    history.loadFromFile(hist_path) catch {};
    defer history.saveToFile(hist_path) catch {};

    const stdin_fd: c_int = startup.input_fd;
    const tty = drawsTui(platform_term.isatty(stdin_fd), termName());
    if (tty) input.installResumeHandler();

    // TTY 会话只拥有一个 Renderer。输入期、生成期和队列续发共享同一份固定区状态
    // (区高、光标所在区内行、UiState),各期之间不再新建 region。
    var tui_region: ?render_region_mod.RenderRegion = if (tty)
        render_region_mod.RenderRegion.init(allocator, 2, session_theme.theme, tui_term_root.detectFromEnv(1))
    else
        null;
    defer if (tui_region) |*r| r.deinit();
    // 生成期重画合并窗口(#328):tool progress / spinner / 流式文本 / 打字回显在一个窗口内合成一帧。
    // 在 region 落到最终地址后打开(定时线程持有它)。
    if (tui_region) |*r| r.enableMergeWindow();
    if (tui_region) |*r| watchCommandOutput(r);
    defer cmd_output.watch(null);

    // `--resume <id>`: the conversation under the banner, as Claude Code shows
    // a resumed session, then what was restored.
    if (startup.resumed) |resumed| {
        if (tui_region) |*r| replayConversation(app, allocator, r);
        printResumed(app, resumed);
    }

    // 终端 tab 标题反映 session 状态(idle/working/需要输入)。仅 tty;退出时还原原标题。
    if (tty) terminal_title.save();
    defer if (tty) terminal_title.restore();
    if (tty) terminal_title.setFromApp(app, .idle);

    // 工具 progress 心跳:tty 下经 agent_loop Options.spawn_tick_fn 传入(per-session,非全局)。
    // 非 TTY 不接(避免污染 pipe 输出)。具体在每次 run() 的 Options 里设 .spawn_tick_fn。
    const spawn_tick: ?*const fn (u64, []const u8) void = if (tty) &progress.progressCb else null;

    // 待发送队列:生成期用户按回车提交的消息进此队列;本轮 LLM 结束后,主循环从队首
    // 逐条取出作为后续 input 续发,直到队空(对齐 Claude Code commandQueue)。
    var msg_queue = msg_queue_mod.MsgQueue.init(allocator);
    defer msg_queue.deinit();
    defer if (g_idle_lead_report) |report| {
        g_idle_lead_report = null;
        allocator.free(report);
    };
    var lead_reports: std.ArrayList(u8) = .empty;
    defer lead_reports.deinit(allocator);
    var unsent_draft: ?input.LineEditor = null;
    defer if (unsent_draft) |*draft| draft.deinit();
    var feedback_flow: feedback_flow_mod.Flow = .{ .gpa = allocator };
    defer feedback_flow.deinit();

    const kernel = kernel_runtime.started() orelse return error.RuntimeNotStarted;
    var abi_start = try startAbi(app, allocator);
    defer abi_start.deinit(allocator);
    const first_id: AbiSessionId = if (startup.resumed != null) .{ .saved = app.session_id.asSlice() } else .{ .new = app.session_id.asSlice() };
    const first_config = abi_start.config(app, first_id) catch {
        cmd_output.print("{s}Bedrock is not available on this path yet; choose another provider.{s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
        return;
    };
    var mcp_client: mcp_status.Client = .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = first_config.workspace_root };
    mcp_client.connect(allocator, null) catch {
        allocator.free(abi_start.policy_json);
        abi_start.policy_json = try abiRunPolicyJson(app, allocator, false);
    };
    var frontend = try foreground.Frontend.open(allocator, kernel.api, kernel.runtime, try abi_start.config(app, first_id), .{ .ctx = &abi_start, .send = printAbiNotice });
    defer frontend.close() catch {};

    var loop_remaining: u32 = 0;
    const turn_host: TurnHost = .{
        .app = app,
        .frontend = &frontend,
        .mcp = &mcp_client,
        .loop_remaining = &loop_remaining,
        .allocator = allocator,
        .tty = tty,
        .stdin_fd = stdin_fd,
        .region = if (tui_region) |*r| r else null,
        .msg_queue = &msg_queue,
        .unsent_draft = &unsent_draft,
        .history = &history,
        .eval_runtime = &eval_runtime,
        .spawn_tick = spawn_tick,
        .feedback = &feedback_flow,
    };

    var teamwork_session: teamwork.Session = .{};
    defer teamwork_session.deinit();
    if (tui_region) |*r| r.teamwork_board = &teamwork_session.board;
    defer if (tui_region) |*r| {
        r.teamwork_board = null;
    };
    var teamwork_reader: TeamworkReader = .{ .host = &turn_host };

    while (true) {
        // SIGTERM or SIGHUP stopped the last Run, which closed its journal on
        // the way out; nothing more is read from a terminal that may be gone.
        if (app_mod.terminateRequested()) break;

        // Idle point: nothing reads the model catalog between turns.
        app.adoptModelCatalogRefresh();

        // 检查到期的 cron 任务 —— 把它们的 prompt 作为 user message 注入并跑一轮
        try fireDueCrons(&turn_host);

        // Swarm lead 邮箱轮询(turn 边界):teammate 的回复/idle 通知在两轮之间拉进来,
        // 入队当作下一轮 user input(idle→立即;有 draft→排在队尾)。
        if (g_idle_lead_report) |report| {
            g_idle_lead_report = null;
            defer allocator.free(report);
            appendLeadReport(allocator, &lead_reports, report) catch {};
        }
        if (app.swarm.hasTeam()) {
            if (@import("metacodes-internal").swarm.tools.pollLeadInbox(allocator, &app.swarm) catch null) |pulled| {
                defer allocator.free(pulled);
                appendLeadReport(allocator, &lead_reports, pulled) catch {};
            }
        }
        const queued_count = msg_queue.len() + @intFromBool(lead_reports.items.len > 0);

        if (app.unbound() == null) {
            if (nextLoopRemaining(app, loop_remaining, queued_count)) |remaining_after| {
                try runLoopContinuation(&turn_host, remaining_after);
                continue;
            }
        }

        // tty:输入框(含状态/footer)由 readLineRaw 内的 RenderRegion 自画(钉底)。
        // 非 tty:保留裸 "> " prompt 供 pipe 模式可读。
        const has_queued = queued_count > 0;
        if (!tty and !has_queued) cmd_output.print("> ", .{});

        const line = if (msg_queue.popAllJoined("\n\n")) |q| blk: {
            // 待发送队列消费:上一轮生成期入队的(可能多条)消息一次性合并 → 本轮 input,
            // 回显 ❯ <内容> 到 scrollback。多条用空行分隔合成一次提交(对齐 cc 同模式批量)。
            echoUserSubmission(q, if (tui_region) |*r| r else null);
            if (lead_reports.items.len == 0) break :blk q; // q owned,与 readLine 返回所有权一致
            const joined = std.mem.concat(allocator, u8, &.{ q, "\n\n", lead_reports.items }) catch break :blk q;
            allocator.free(q);
            lead_reports.clearRetainingCapacity();
            break :blk joined;
        } else if (lead_reports.items.len > 0)
            lead_reports.toOwnedSlice(allocator) catch continue
        else if (tty)
            readLineRaw(stdin_fd, allocator, &history, app, &tui_region.?, &unsent_draft, true) catch |err| switch (err) {
                // The double-press exits leave quietly, as Claude Code does;
                // only `/exit` says goodbye.
                error.Eof, error.ExitRequested, error.TerminateRequested => break,
                error.ScheduledPromptDue, error.LeadReportArrived => continue,
                else => return err,
            }
        else
            readLineBuffered(allocator, stdin_fd) catch {
                cmd_output.print("Goodbye!\n", .{});
                break;
            };
        defer allocator.free(line);

        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) {
            // 空提交(空串/纯空白)→ 无操作,留在 REPL(对齐真 cc:空 enter 不做事、不退出)。
            // 退出只由真 EOF 触发:tty 由 readLineRaw 抛 error.Eof(上方 91-94),
            // 非 tty 由 readLineBuffered 抛 error.Eof(573 行起,read 返 0)。空串≠EOF。
            // 历史 bug:Warp 下 shift+enter 发裸 \n → 提交空 buffer → 旧代码当 EOF 退出整个程序。
            continue;
        }

        // A `/command` answers under `⎿` (Claude Code). Its echo is held back
        // until it prints, so an unknown command is reported in place of the
        // echo; anything that hands the turn to the model flushes and closes
        // the block first (`runTurn`).
        if (feedback_flow.active()) {
            if (std.mem.eql(u8, trimmed, "/cancel")) {
                feedback_flow.cancel();
                continue;
            }
            if (trimmed[0] == '/') {
                feedback_flow.cancel();
            } else {
                feedback_flow.answer(app, trimmed);
                continue;
            }
        }

        const shaped = tty and isSlashCommandLine(trimmed);
        if (shaped) beginCommandBlock(trimmed);
        defer if (shaped) cmd_output.end();

        // 命令派发（不走多行累加）
        if (std.mem.eql(u8, trimmed, "/exit") or std.mem.eql(u8, trimmed, "exit")) {
            cmd_output.print("Goodbye!\n", .{});
            break;
        }
        if (std.mem.eql(u8, trimmed, "/help")) {
            if (shaped) {
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const catalog = slashCatalog(arena.allocator(), app);
                var help: dialogs.HelpDialog = .{ .catalog = catalog, .term_rows = terminalRows() };
                runDialog(dialogs.HelpDialog, &help, app);
                printDismissed("Help dialog dismissed");
            } else {
                printReport(app, writeHelpReport);
            }
            continue;
        }
        // 行首单独 `?` → 快捷键帮助(对齐 CC `?` for shortcuts)。仅整行 trim 后 == "?" 触发,
        // 不拦截含 ? 的正常句子。
        // 注:tty 下 `?` 由 dispatch 即时拦截 → 非模态 footer 区展开(help_open,见 ui.zig),
        // 永不提交到这;此分支是 headless/非-tty fallback(headless 无 footer 区,`?` 提交后打帮助文本)。
        if (std.mem.eql(u8, trimmed, "?")) {
            printReport(app, writeShortcutsReport);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/clear")) {
            // Claude Code: a new session with empty context. The old one stays
            // on disk under its id (/resume); background work keeps running.
            app.clearConversation();
            if (shaped) {
                // The screen restarts at the banner with the command under it.
                cmd_output.dropEcho();
                cmd_output.end();
                turn_host.region.?.resetScreen();
                printBanner(app);
                if (renderEcho(trimmed)) |echo| {
                    defer std.heap.c_allocator.free(echo);
                    turn_host.region.?.emitScrollback(echo);
                }
            } else {
                cmd_output.print("Started a new session with empty context.\n", .{});
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/tools")) {
            // Servers that have all reported are registered first, so their tools are listed.
            if (app.startupSettled()) app.publishMcpServers() catch |err| {
                cmd_output.print("{s}MCP tools could not be registered: {s}{s}\n", .{ session_theme.theme.danger, @errorName(err), session_theme.theme.reset });
            };
            var builtin_tools = app.builtinTools();
            while (builtin_tools.next()) |t| {
                cmd_output.print("  \x1b[32m{s}\x1b[0m - {s}\n", .{ t.name, t.description });
            }
            // 动态工具（Skill / MCP）
            for (app.dyn_registry.entries.items) |e| {
                cmd_output.print("  \x1b[36m{s}\x1b[0m - {s}\n", .{ e.name, e.description });
            }
            if (app.mcpStartupInFlight() != null) {
                const progress_now = app.mcp_status.snapshot();
                cmd_output.print("  \x1b[2m(MCP tools load with your first message: {d} of {d} servers still connecting; see /mcp)\x1b[0m\n", .{ progress_now.total - progress_now.settled, progress_now.total });
            }
            continue;
        }
        // /task-test[:label] —— 测试专用:造一个 in_progress 任务驱动 TaskTab 渲染。
        // 无网/离线即可验证 TaskTab(任务通常靠模型 TaskCreate 产生,离线无从触发)。
        if (std.mem.eql(u8, trimmed, "/task-test") or std.mem.startsWith(u8, trimmed, "/task-test:")) {
            const label = if (trimmed.len > 11) trimmed[11..] else "test task running";
            const t = app.tasks.create(label, "test", label) catch {
                cmd_output.print("[task-test] create failed\n", .{});
                continue;
            };
            app.tasks.updateStatus(t.id, .in_progress) catch {};
            continue;
        }
        // /task-test-done[:label] —— 测试专用:造一个 completed 任务,离线驱动完成态图标(✓)渲染。
        if (std.mem.eql(u8, trimmed, "/task-test-done") or std.mem.startsWith(u8, trimmed, "/task-test-done:")) {
            const label = if (trimmed.len > 16) trimmed[16..] else "test task done";
            const t = app.tasks.create(label, "test", label) catch {
                cmd_output.print("[task-test-done] create failed\n", .{});
                continue;
            };
            app.tasks.updateStatus(t.id, .completed) catch {};
            continue;
        }
        // /agent-test[:desc] —— 测试专用:注册一个假 running subagent(无线程/无网络),
        // 离线驱动 agent 进度树渲染。
        if (std.mem.eql(u8, trimmed, "/agent-test") or std.mem.startsWith(u8, trimmed, "/agent-test:")) {
            const desc = if (trimmed.len > 12) trimmed[12..] else "inspect repo";
            if (app.agent_jobs) |*aj| {
                aj.pushTestEntryFull(app.session_id, "Explore", desc, 1, 17300, "Read", "{\"file_path\":\"/Users/x/mod0.py\"}", .running) catch {
                    cmd_output.print("[agent-test] push failed\n", .{});
                };
            }
            continue;
        }
        // /agent-test-multi —— 测试专用:造 3 个不同状态 Explore agent(驱动完整进度树
        // 三态 + 标题分组 + switcher)。① mid-tool(有 tokens) ② Initializing(0 tool) ③ Done。
        if (std.mem.eql(u8, trimmed, "/agent-test-multi")) {
            if (app.agent_jobs) |*aj| {
                aj.pushTestEntryFull(app.session_id, "Explore", "Summarize mod0.py", 1, 17300, "Read", "{\"file_path\":\"/Users/x/mod0.py\"}", .running) catch {};
                aj.pushTestEntryFull(app.session_id, "Explore", "Summarize mod1.py", 0, 0, "", "", .running) catch {};
                aj.pushTestEntryFull(app.session_id, "Explore", "Summarize mod2.py", 3, 17700, "", "", .done) catch {};
                // 给首个 agent 填假 output_buf,使 viewing 它时能看到对话视口(离线 tty 测试用)。
                if (aj.entries.items.len > 0) {
                    const e0 = aj.entries.items[0];
                    e0.output_buf.appendSlice(aj.allocator,
                        \\⏺ 我来分析 mod0.py 的结构。
                        \\  ⎿ Read: /Users/x/mod0.py
                        \\⏺ 这是一个数据处理模块,核心是 transform 函数。
                        \\  ⎿ Bash: rg -n transform src
                        \\⏺ transform 在第 42 行,负责把原始记录归一化。
                        \\
                    ) catch {};
                }
            }
            continue;
        }
        // /agent-churn-test —— 测试专用:**离线确定性复现 bug#2**(生成期 spinner 遗留进 scrollback)。
        // 真模型才触发的条件 = subagent 树在生成期**动态变行数** + spinner tick + emit 交替。这里用
        // 临时 RenderRegion 离线驱动:enterGenerating → 循环{tickSpinner + 增 agent(树长高)+ 偶尔
        // writeGenText emit} → leaveGenerating。无网络/无真模型。若固定区 erase 几何在树长高时失准,
        // spinner 行会漏擦遗留进 scrollback(tty 测试数最终屏 spinner 行数 >1 = bug)。
        if (std.mem.eql(u8, trimmed, "/agent-churn-test") and tty) {
            if (app.agent_jobs) |*aj| {
                var creg = render_region_mod.RenderRegion.init(allocator, 2, session_theme.theme, tui_term_root.detectFromEnv(1));
                defer creg.deinit();
                creg.enterGenerating(app, &msg_queue);
                var i: usize = 0;
                while (i < 12) : (i += 1) {
                    // 每 3 轮加一个 running agent → 进度树行数递增(模拟 subagent 陆续 spawn)。
                    if (i % 3 == 0 and aj.entries.items.len < 4) {
                        var nbuf: [32]u8 = undefined;
                        const desc = std.fmt.bufPrint(&nbuf, "subagent task {d}", .{aj.entries.items.len}) catch "task";
                        aj.pushTestEntryFull(app.session_id, "Explore", desc, @intCast(i), @intCast(i * 100), "Bash", "{\"command\":\"x\"}", .running) catch {};
                    }
                    creg.tickSpinner(app); // 重画固定区(spinner + 当前高度的进度树)
                    // 偶尔 emit 一行进 scrollback(模拟主 agent 产文本/工具卡)。
                    if (i % 2 == 1) creg.writeGenText("⏺ main agent step\n");
                }
                creg.leaveGenerating(app);
                // 清掉测试 agent(不污染后续)。
                aj.clearTestEntries();
            }
            cmd_output.print("\x1b[2m[agent-churn-test] done\x1b[0m\n", .{});
            continue;
        }
        // 供离线 tty 验证 Ctrl+O transcript 渲染等效(markdown 渲染、无 ▶/◀ 角色头、进出无源码残留)。
        if (std.mem.eql(u8, trimmed, "/md-test")) {
            app.conversation.appendText(.user, "你是谁") catch {};
            app.conversation.appendText(.assistant, "我是 **MetaCode**,一个本地 `CLI` 编程助手。\n- 阅读代码\n- 调试 bug") catch {};
            cmd_output.print("\x1b[2m[md-test] injected 1 user + 1 assistant message (markdown)\x1b[0m\n", .{});
            continue;
        }
        if (std.c.getenv("METACODES_TEST_HOOKS") != null and std.mem.eql(u8, trimmed, "/compact-stress-test")) {
            try injectCompactStressHistory(app, allocator);
            cmd_output.print("\x1b[2m[compact-stress-test] injected large history\x1b[0m\n", .{});
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/skills")) {
            if (shaped) {
                runSkillsDialog(app);
            } else {
                printReport(app, writeSkillsReport);
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/hooks")) {
            printReport(app, writeHooksReport);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/history")) {
            printHistory(&history);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/compact")) {
            // U11:经 SessionService.compact(canonical 命令面),渲染留此。
            // 投影:len() 不变(原始不删),真正收缩的是活跃窗口 → 显示活跃计数,否则 N→N 误导用户。
            const r = svc.compact().data.compact;
            if (r.dropped == 0) {
                cmd_output.print("Nothing to compact: {d} messages, under the threshold.\n", .{r.after});
            } else {
                cmd_output.print("Compacted {d} old messages; {d} remain in context.\n", .{ r.dropped, r.after });
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/goal") or std.mem.startsWith(u8, trimmed, "/goal ")) {
            const rest = std.mem.trim(u8, trimmed[5..], " \t");
            try handleGoal(app, rest);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/loop") or std.mem.startsWith(u8, trimmed, "/loop ")) {
            const rest = std.mem.trim(u8, trimmed[5..], " \t");
            handleLoop(app, &loop_remaining, rest);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/retry")) {
            if (refusedUnbound(app)) continue;
            // U11:回卷(丢弃最后 user 之后的回合)经 service;run 提交留宿主。
            if (svc.prepareRetry().run != null) {
                try runTurn(&turn_host, .macro, null);
            } else {
                cmd_output.print("\x1b[33mNo user message to retry\x1b[0m\n", .{});
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/edit") or std.mem.startsWith(u8, trimmed, "/edit ")) {
            // Issue #432: edit one of the user's messages and rerun from it.
            // Rewinding the conversation is the service's; the run is ours.
            const rest = std.mem.trim(u8, trimmed["/edit".len..], " \t");
            if (rest.len == 0) {
                var listing: std.Io.Writer.Allocating = .init(allocator);
                defer listing.deinit();
                session_service.writeEditableMessages(&listing.writer, &app.conversation) catch {};
                cmd_output.print("{s}", .{listing.written()});
                continue;
            }
            if (refusedUnbound(app)) continue;
            const d = svc.prepareEdit(rest);
            if (d.run != null) {
                cmd_output.print("\x1b[2mRewound to your message {s}; rerunning with the edited text.\x1b[0m\n", .{rest[0 .. std.mem.indexOfAny(u8, rest, " \t") orelse rest.len]});
                try runTurn(&turn_host, .prompt, null);
            } else {
                var buf: [256]u8 = undefined;
                cmd_output.print("\x1b[33m{s}\x1b[0m\n", .{d.outcome.render(&buf)});
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/kg") or std.mem.startsWith(u8, trimmed, "/kg ")) {
            const rest = std.mem.trim(u8, trimmed[3..], " \t");
            try handleKg(app, allocator, rest);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/status")) {
            printStatus(app);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/feedback") or std.mem.startsWith(u8, trimmed, "/feedback ")) {
            feedback_flow.startSuggestion(app, std.mem.trim(u8, trimmed["/feedback".len..], " \t"));
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/bug") or std.mem.startsWith(u8, trimmed, "/bug ")) {
            feedback_flow.startBug(std.mem.trim(u8, trimmed["/bug".len..], " \t"));
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/cost")) {
            const u = app.usage;
            cmd_output.print(
                \\Total cost:  ${d:.4}
                \\Usage:       {d} input, {d} output, {d} cache read, {d} cache write
                \\Model:       {s}
                \\
            , .{ u.costUsd(app.activeModel()), u.input_tokens, u.output_tokens, u.cache_read_input_tokens, u.cache_creation_input_tokens, app.displayModel() });
            continue;
        }
        // issue #16:`/models` 选的是**凭证**(账号 API key),不是路由。路由选择归
        // `/model` / Ctrl+O 的跨 UI picker;两者是不同的问题,合并会让"换账号"和
        // "换模型"互相顶掉。picker 的 credential 阶段尚未落地(见架构文档未实现清单)。
        if (std.mem.eql(u8, trimmed, "/models")) {
            cmd_output.print("/models is an interactive account-key picker: type it and use the menu. Use /model (or Ctrl+O) to choose a provider, model, and channel.\n", .{});
            continue;
        }
        // /model [name] —— 无参开 picker;有参走文本选择器(向后兼容)
        if (std.mem.eql(u8, trimmed, "/model") or std.mem.startsWith(u8, trimmed, "/model ")) {
            const rest = std.mem.trim(u8, trimmed[6..], " \t");
            if (rest.len == 0) {
                app.pending_overlay = .model_picker;
                continue;
            }
            try handleModel(app, allocator, rest);
            continue;
        }
        // issue #16:transcript 查看器从 Ctrl+O 移到 Ctrl+X Ctrl+O,`/transcript`
        // 是等价的可发现入口——绑定变了,可达性不能变。
        // issue #33:`/login <provider>` 调内核 OAuth 流程(loopback PKCE 或设备码),
        // 登录落到 `metacodes login --provider` 写的同一个 store。流程期间 REPL 阻塞,
        // 与 CLI 阻塞终端一样。
        if (std.mem.eql(u8, trimmed, "/login") or std.mem.startsWith(u8, trimmed, "/login ")) {
            const rest = std.mem.trim(u8, trimmed[6..], " \t");
            if (shaped) try handleLoginDialog(app, rest) else try handleLogin(app, allocator, rest);
            continue;
        }
        // #485: `/logout` signs out of Metask (both sign-ins) and moves the
        // session to the provider `.env` configures, or to none;
        // `/logout <provider>` forgets the key `/login <provider>` stored.
        if (std.mem.eql(u8, trimmed, "/logout") or std.mem.startsWith(u8, trimmed, "/logout ")) {
            handleLogout(app, std.mem.trim(u8, trimmed["/logout".len..], " \t"));
            continue;
        }
        // issue #16:`/providers` 列出当前所有路由;`/providers refresh` 重新拉取
        // 配置里声明的 provider catalog(失败保留旧 catalog——陈旧目录远好过空目录)。
        if (std.mem.eql(u8, trimmed, "/providers") or std.mem.startsWith(u8, trimmed, "/providers ")) {
            const rest = std.mem.trim(u8, trimmed[10..], " \t");
            try handleProviders(app, allocator, rest);
            continue;
        }
        // issue #16:`/alias` 是本地路由别名。pinned 跨 catalog 刷新恒指同一条路由;
        // floating 在新 catalog 上重解析,并记下落到了哪里。
        if (std.mem.eql(u8, trimmed, "/alias") or std.mem.startsWith(u8, trimmed, "/alias ")) {
            const rest = std.mem.trim(u8, trimmed[6..], " \t");
            try handleAlias(app, rest);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/transcript")) {
            app.pending_overlay = .transcript;
            continue;
        }
        // /effort [level] —— 无参显示当前 reasoning_effort;有参切换(none|minimal|low|medium|high|xhigh)
        if (std.mem.eql(u8, trimmed, "/effort") or std.mem.startsWith(u8, trimmed, "/effort ")) {
            const rest = std.mem.trim(u8, trimmed[7..], " \t");
            try handleEffort(app, allocator, rest);
            continue;
        }
        // /mode [name] —— 无参轮换权限模式(同 Shift+Tab);有参命名设置
        // (default|accept-edits|auto|dont-ask|bypass)。U11 新增:与 web/daemon 同一命令面。
        if (std.mem.eql(u8, trimmed, "/mode") or std.mem.startsWith(u8, trimmed, "/mode ")) {
            const rest = std.mem.trim(u8, trimmed[5..], " \t");
            const o = if (rest.len == 0) svc.cyclePermMode() else svc.setPermModeNamed(rest);
            var obuf: [128]u8 = undefined;
            cmd_output.print("{s}\n", .{o.render(&obuf)});
            continue;
        }
        // /overrides [field value | clear] —— 查看/清/单字段设方言覆盖
        if (std.mem.eql(u8, trimmed, "/overrides") or std.mem.startsWith(u8, trimmed, "/overrides ")) {
            const rest = std.mem.trim(u8, trimmed[10..], " \t");
            try handleOverridesCmd(app, allocator, rest);
            continue;
        }
        // /resume [id] —— 无参列最近 10 个 session；有参加载
        if (std.mem.startsWith(u8, trimmed, "/resume")) {
            const rest = std.mem.trim(u8, trimmed[7..], " \t");
            if (try handleResume(app, allocator, rest)) |resumed| {
                if (shaped) {
                    // Claude Code redraws the screen as the resumed session:
                    // the banner and its conversation, then this command and
                    // what it restored.
                    cmd_output.dropEcho();
                    cmd_output.end();
                    turn_host.region.?.resetScreen();
                    printBanner(app);
                    replayConversation(app, allocator, turn_host.region.?);
                    beginCommandBlock(trimmed);
                }
                printResumed(app, resumed);
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/doctor")) {
            try handleDoctor(app, allocator);
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "/config")) {
            const rest = std.mem.trim(u8, trimmed[7..], " \t");
            try handleConfigCmd(app, allocator, rest);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/init")) {
            if (refusedUnbound(app)) continue;
            // 对齐 cc:prompt 型命令——注入指令让模型扫码库写 CLAUDE.md(走正常 agent_loop)。
            const d = svc.submitMacro(session_service.INIT_PROMPT);
            if (d.run != null) {
                try runTurn(&turn_host, .macro, null);
            } else {
                var obuf: [96]u8 = undefined;
                cmd_output.print("\x1b[31m/init failed: {s}\x1b[0m\n", .{d.outcome.render(&obuf)});
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/mcp") or std.mem.startsWith(u8, trimmed, "/mcp ")) {
            const rest = std.mem.trim(u8, trimmed["/mcp".len..], " \t");
            if (rest.len == 0) {
                try handleMcp(app);
            } else if (parseMcpReconnect(rest)) |target| {
                try handleMcpReconnect(&turn_host, target);
            } else {
                cmd_output.print("usage: /mcp [reconnect [<server>]]\n", .{});
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/teamwork") or std.mem.startsWith(u8, trimmed, "/teamwork ") or std.mem.startsWith(u8, trimmed, "/teamwork\n")) {
            teamwork.handle(app, allocator, &teamwork_session, std.mem.trim(u8, trimmed["/teamwork".len..], " \t\r\n"), teamwork_reader.reader());
            continue;
        }
        // /btw <question>:侧问,不进对话历史(用临时 conversation 跑一次)
        if (std.mem.startsWith(u8, trimmed, "/btw ")) {
            if (refusedUnbound(app)) continue;
            if (!try awaitMcpServers(&turn_host)) continue;
            try handleBtw(app, allocator, std.mem.trim(u8, trimmed[5..], " \t"));
            continue;
        }
        // /recap:生成会话一行总结(不进历史)
        if (std.mem.eql(u8, trimmed, "/recap")) {
            if (refusedUnbound(app)) continue;
            if (app.conversation.len() >= 2 and !try awaitMcpServers(&turn_host)) continue;
            try handleRecap(app, allocator);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/agents")) {
            printReport(app, writeAgentsReport);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/permissions")) {
            handlePermissions(app);
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "/theme")) {
            const rest = std.mem.trim(u8, trimmed[6..], " \t");
            handleTheme(app, rest);
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/terminal-setup") or std.mem.startsWith(u8, trimmed, "/terminal-setup ")) {
            handleTerminalSetup(app, allocator, std.mem.trim(u8, trimmed["/terminal-setup".len..], " \t"));
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "/add-dir")) {
            const rest = std.mem.trim(u8, trimmed[8..], " \t");
            if (rest.len == 0) {
                cmd_output.print("Usage: /add-dir <path>\n", .{});
            } else {
                const o = svc.addDirectory(rest); // U11:经 service
                if (o.ok) {
                    cmd_output.print("Added working directory {s}\n", .{rest});
                } else {
                    cmd_output.print("{s}Could not add {s}: {s}{s}\n", .{ session_theme.theme.danger, rest, o.data.err_name, session_theme.theme.reset });
                }
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/memory") or std.mem.startsWith(u8, trimmed, "/memory ")) {
            const rest = std.mem.trim(u8, trimmed[7..], " \t");
            try handleMemory(app, allocator, rest);
            continue;
        }

        // ! shell mode:直接执行 shell 命令,输出加入对话上下文(不走模型)
        if (trimmed.len > 1 and trimmed[0] == '!') {
            // The command's output hangs off `⎿` under its echo, as Claude
            // Code shows bash mode.
            if (tty) beginCommandBlock("");
            defer if (tty) cmd_output.end();
            try handleShellMode(app, allocator, std.mem.trim(u8, trimmed[1..], " \t"));
            continue;
        }
        // /commit 和 /review：把预置 prompt 注入为 user message，走正常 agent_loop 路径
        // (U11:注入经 service.submitMacro,prompt 常量归 session_service——web/daemon 同源)
        if (std.mem.eql(u8, trimmed, "/commit")) {
            if (refusedUnbound(app)) continue;
            const d = svc.submitMacro(session_service.COMMIT_PROMPT);
            if (d.run != null) {
                try runTurn(&turn_host, .macro, null);
            } else {
                var obuf: [96]u8 = undefined;
                cmd_output.print("\x1b[31m/commit failed: {s}\x1b[0m\n", .{d.outcome.render(&obuf)});
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/review")) {
            if (refusedUnbound(app)) continue;
            const d = svc.submitMacro(session_service.REVIEW_PROMPT);
            if (d.run != null) {
                try runTurn(&turn_host, .macro, null);
            } else {
                var obuf: [96]u8 = undefined;
                cmd_output.print("\x1b[31m/review failed: {s}\x1b[0m\n", .{d.outcome.render(&obuf)});
            }
            continue;
        }
        // 用户显式 /<skill-name> [args] 触发。所有内建 Command 已先消费，
        // 因而同名 Skill 不会劫持 /review、/commit 等产品路由。
        if (trimmed.len > 0 and trimmed[0] == '/') {
            // A Skill run streams the model's reply straight to the terminal:
            // the echo goes first and the block closes. An unknown name gets
            // the unknown-command report in place of the echo.
            if (shaped) {
                const head = switch (skill_cli_adapter.parseSlashSyntax(trimmed[1..])) {
                    .command => |value| value,
                    .not_a_command => unreachable, // `shaped` checked the syntax
                };
                if (app.skill_runtime.findRecord(head) == null and app.skill_runtime.findIssue(head) == null) {
                    reportUnknownCommand(app, trimmed);
                    continue;
                }
                if (!app.skill_runtime.overrideState(head).userInvocable()) {
                    reportSkillDisabled(trimmed, tty);
                    continue;
                }
                cmd_output.end();
            }
            // Activation builds the Skill policy frame from the tool list
            // (cached for the session), and a fork sends a request: both
            // need every MCP server's tools in it.
            switch (skill_cli_adapter.parseSlashSyntax(trimmed[1..])) {
                .command => |head| if (app.skill_runtime.findRecord(head) != null and
                    app.skill_runtime.overrideState(head).userInvocable())
                {
                    // A Skill run is a model request (a fork sends its own).
                    if (refusedUnbound(app)) continue;
                    if (!try awaitMcpServers(&turn_host)) continue;
                },
                .not_a_command => {},
            }
            switch (try skill_cli_adapter.handleSlash(app, allocator, trimmed[1..])) {
                .handled => continue,
                .disabled => {
                    reportSkillDisabled(trimmed, tty);
                    continue;
                },
                .run => {
                    try runTurn(&turn_host, .skill, null);
                    continue;
                },
                .unknown_command => {
                    reportUnknownCommand(app, trimmed);
                    continue;
                },
                .not_a_command => {},
            }
        }
        // Not a command after all: the block (if any) closes before the turn.
        cmd_output.end();

        // tty 模式：LineEditor 已经在 buffer 里保存换行（Shift+Enter / Ctrl+Enter），一次提交
        // 非 tty 模式：保留 Accumulator fallback（行尾 `\` 续行 / 独占 `"""` 块）
        const final_input = if (tty)
            try allocator.dupe(u8, line)
        else blk: {
            var accum = multiline_mod.Accumulator.init(allocator);
            defer accum.deinit();
            var status = try accum.feedLine(line);
            while (status == .more) {
                const cont = readLineBuffered(allocator, stdin_fd) catch break;
                defer allocator.free(cont);
                status = try accum.feedLine(cont);
            }
            if (status == .more) continue;
            break :blk try accum.finish();
        };
        defer allocator.free(final_input);

        if (final_input.len == 0) continue;

        // 新一条 user message → 清掉上一次 skill 激活的临时白/黑名单
        app.clearActiveSkill();

        try history.append(final_input);
        // No model (#484): the line stays in the history (↑ brings it back
        // once one is set up) and goes nowhere else: no conversation entry,
        // no request, no session record. The reminder hangs off its echo.
        if (app.unbound() != null) {
            if (tty) beginCommandBlock("");
            printUnboundReminder(app);
            if (tty) cmd_output.end();
            continue;
        }
        // 粘贴占位符 [Pasted text #N] → 展开成真实内容再喂给模型；history 保留紧凑占位符。
        const expanded = blk: {
            if (app.stateRoot().len == 0) break :blk null;
            break :blk paste_mod.expandPlaceholders(allocator, app.stateRoot(), final_input) catch null;
        };
        defer if (expanded) |e| allocator.free(e);
        try runTurnAbi(&turn_host, .prompt, .{ .text = &.{expanded orelse final_input} });
    }
    // Every way out of the prompt (/exit, Ctrl+C or Ctrl+D twice, EOF) ends here.
    if (tty) printResumeHint(app);
}

/// What the generation path needs from the REPL loop that owns it.
const AbiRunPolicy = struct {
    progress_updates_observe: bool,
    background_job_notifications: bool = true,
    project_instructions: bool = true,
    session_start_date: bool = true,
    configured_mcp: bool = true,
    defer_mcp_tools: bool = true,
    harnessmm: bool,
    rsi: bool,
};

fn abiRunPolicyJson(app: *app_mod.App, gpa: std.mem.Allocator, configured_mcp: bool) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(gpa, AbiRunPolicy{
        .configured_mcp = configured_mcp,
        .progress_updates_observe = app.config.progress_updates_observe,
        .harnessmm = app.config.harnessmm,
        .rsi = app.config.rsi,
    }, .{});
}

fn abiPermissionCode(mode: anytype) u32 {
    return switch (mode) {
        .default, .prompt => sdk.types.PERMISSION_DEFAULT,
        .accept_edits => sdk.types.PERMISSION_ACCEPT_EDITS,
        .auto => sdk.types.PERMISSION_AUTO,
        .dont_ask => sdk.types.PERMISSION_DONT_ASK,
        .bypass_permissions, .bypass => sdk.types.PERMISSION_FULL_ACCESS,
    };
}

const team_tools = host_tools.builtin ++ [_][]const u8{ "TeamCreate", "TeamDelete", "SendMessage", "SpawnTeammate" };

const AbiStart = struct {
    policy_json: []u8,
    team: sdk.types.TeamConfigV1,

    fn deinit(self: *AbiStart, gpa: std.mem.Allocator) void {
        gpa.free(self.policy_json);
    }

    fn config(self: *const AbiStart, app: *app_mod.App, session_id: AbiSessionId) error{ProviderNotOnAbi}!abi_session.Config {
        const provider_code: u32, const base_url: []const u8 = switch (app.config.provider_kind) {
            .anthropic => .{ sdk.types.PROVIDER_ANTHROPIC, app.api_client.base_url },
            .openai => .{ sdk.types.PROVIDER_OPENAI, app.openai_client.?.base_url orelse "" },
            .gemini => .{ sdk.types.PROVIDER_GEMINI, app.gemini_client.?.base_url },
            .bedrock => return error.ProviderNotOnAbi,
        };
        const project_dir = app.project_dir_or_empty();
        return .{
            .provider_kind_code = provider_code,
            .protocol_kind_code = if (app.config.provider_kind == .openai and app.config.openai_protocol == .responses) sdk.types.OPENAI_PROTOCOL_RESPONSES else sdk.types.PROTOCOL_DEFAULT,
            .permission_mode_code = abiPermissionCode(app.permMode()),
            .api_key = app.api_key,
            .base_url = base_url,
            .workspace_root = if (project_dir.len > 0) project_dir else app.cwdAbs(),
            .workspace_home = app.homeDir(),
            .model = app.activeModel(),
            .allowed_tools = if (app.config.agent_teams) &team_tools else &host_tools.builtin,
            .saved_session_id = switch (session_id) {
                .saved => |id| id,
                .new => "",
            },
            .new_session_id = switch (session_id) {
                .saved => "",
                .new => |id| id,
            },
            .run_control_flags = sdk.types.RUN_CONTROL_ALL,
            .run_journal_mode_code = sdk.types.RUN_JOURNAL_DURABLE_WORKSPACE,
            .team = if (app.config.agent_teams) &self.team else null,
            .run_policy_json = self.policy_json,
            .reasoning_effort = if (app.config.reasoning_effort) |effort| effort.name() else null,
            .additional_directories = app.additionalDirs(),
            .callback_flags = sdk.types.CALLBACK_FLAGS_ALL,
        };
    }
};

const AbiSessionId = union(enum) { new: []const u8, saved: []const u8 };

fn startAbi(app: *app_mod.App, gpa: std.mem.Allocator) error{OutOfMemory}!AbiStart {
    var team = std.mem.zeroes(sdk.types.TeamConfigV1);
    team.struct_size = @sizeOf(sdk.types.TeamConfigV1);
    team.role_code = sdk.types.TEAM_ROLE_LEAD;
    return .{ .policy_json = try abiRunPolicyJson(app, gpa, true), .team = team };
}

fn printAbiNotice(_: *anyopaque, message: []const u8) void {
    cmd_output.print("{s}{s}{s}\n", .{ session_theme.theme.warn, message, session_theme.theme.reset });
}

fn abiPolicySource(kind: TurnKind) run_policy.Source {
    return switch (kind) {
        .prompt => .prompt,
        .skill => .skill,
        .macro => .macro,
    };
}

fn abiModelContext(app: *app_mod.App) run_policy.ModelContext {
    const provider = app.provider();
    return .{
        .provider = @tagName(app.config.provider_kind),
        .model = app.activeModel(),
        .permission_mode = @tagName(app.permMode()),
        .max_input_tokens = provider.maxInputTokens(),
        .max_output_tokens = provider.maxTokens(),
    };
}

const TurnHost = struct {
    app: *app_mod.App,
    frontend: *foreground.Frontend,
    mcp: *mcp_status.Client,
    loop_remaining: *u32,
    allocator: std.mem.Allocator,
    tty: bool,
    stdin_fd: c_int,
    region: ?*render_region_mod.RenderRegion,
    msg_queue: *msg_queue_mod.MsgQueue,
    unsent_draft: *?input.LineEditor,
    history: *history_mod.History,
    eval_runtime: *?run_policy.EvaluationRuntime,
    spawn_tick: ?*const fn (u64, []const u8) void,
    feedback: *feedback_flow_mod.Flow,
};

/// Who handed this turn to the model. Every kind renders the same way —
/// spinner, tool cards, Esc to interrupt, queued input — as a Claude Code
/// turn does whether it began as a prompt, `/init`, or a Skill. They differ
/// in the host contracts layered on top:
///   - `prompt`: a typed submission; the evaluation record, scoped recall,
///     project-rule run control and the primary-run obligations (delivery
///     cadence, progress updates, stall/check gates, learning turn, test
///     integrity) apply;
///   - `skill`: a user-invoked Skill; project-rule run control applies, as it
///     always did for Skill runs;
///   - `macro`: a prompt the host injected (`/init`, `/commit`, `/review`,
///     `/retry`, cron, loop continuation); none of the above, as before.
const TurnKind = run_policy.Source;

/// The TUI backend of a generating phase: renders into `region`, owns the
/// keyboard while it runs (Esc / Ctrl+C interrupt, Enter queues). Lives on
/// the caller's stack at a fixed address while its watcher runs.
fn turnBackend(host: *const TurnHost, region: *render_region_mod.RenderRegion) tui_backend_mod.TuiBackend {
    const app = host.app;
    return .{ .region = region, .theme = &session_theme.theme, .alloc = host.allocator, .colorize = true, .verbose = app.config.verbose, .show_retry = true, .usage_acc = &app.usage, .queue = host.msg_queue, .history = host.history, .abort_signal = &app.abort, .state_root = app.stateRoot(), .unsent_draft = host.unsent_draft, .input_abort = &app.abort };
}

/// What the spinner says while a request waits on MCP servers.
const MCP_WAIT_VERB = "Connecting to MCP servers";
const MCP_RECONNECT_VERB = "Reconnecting MCP servers";
const KG_WAIT_VERB = "Starting TinyKG";

/// Wait, inside a generating phase, until every MCP server and TinyKG have
/// reported. On a tty the spinner names the wait and the input watcher keeps
/// Esc, Ctrl+C and queued typing working; elsewhere SIGINT interrupts it.
/// False when the user interrupted (the startups go on).
fn waitForMcpServers(host: *const TurnHost, tb: ?*tui_backend_mod.TuiBackend) bool {
    return waitForMcpConnects(host, tb, MCP_WAIT_VERB);
}

fn waitForMcpConnects(host: *const TurnHost, tb: ?*tui_backend_mod.TuiBackend, verb: []const u8) bool {
    const app = host.app;
    if (app.startupSettled()) return !app.abort.isAborted();
    const shown = if (app.mcpStartupSettled()) KG_WAIT_VERB else verb;
    const previous_verb: ?[]const u8 = if (host.region) |r| r.setSpinnerVerb(shown) else null;
    defer if (host.region) |r| {
        _ = r.setSpinnerVerb(previous_verb.?);
    };
    if (host.tty) if (tb) |b| b.startInput(host.stdin_fd, app, host.allocator) catch {};
    defer if (tb) |b| b.stopInput();
    while (!app.startupSettled() and !app.abort.isAborted()) util_time.sleepMs(MCP_WAIT_POLL_MS);
    return !app.abort.isAborted();
}

const MCP_WAIT_POLL_MS = 50;

/// Join the background MCP startup before a request is assembled outside
/// `runTurn` (`/<skill>`, `/btw`, `/recap`): the spinner shows while servers
/// still connect. False when the user interrupted the wait (reported here).
fn awaitMcpServers(host: *const TurnHost) !bool {
    return awaitMcpConnects(host, .startup);
}

const McpWait = enum { startup, reconnect };

fn awaitMcpConnects(host: *const TurnHost, wait: McpWait) !bool {
    const app = host.app;
    if (wait == .startup and app.toolSurfaceReady()) return true;
    if (!app.startupSettled()) {
        // A held command echo goes out before the spinner takes the screen.
        cmd_output.flushEcho();
        const region = host.region;
        if (region) |r| r.enterGenerating(app, host.msg_queue);
        defer if (region) |r| leaveGenerationRegion(app, r);
        const raw = if (host.tty) input.enterRawMode(host.stdin_fd) else null;
        defer if (raw) |o| input.restoreMode(host.stdin_fd, o);
        var tui_be: ?tui_backend_mod.TuiBackend = if (region) |r| turnBackend(host, r) else null;
        defer if (tui_be) |*tb| tb.deinit();
        const verb = switch (wait) {
            .startup => MCP_WAIT_VERB,
            .reconnect => MCP_RECONNECT_VERB,
        };
        if (!waitForMcpConnects(host, if (tui_be) |*tb| tb else null, verb)) {
            if (region) |r| leaveGenerationRegion(app, r);
            app.abort.reset();
            switch (wait) {
                .startup => {
                    if (app.mcpStartupSettled())
                        cmd_output.print("Interrupted · TinyKG is still starting (see /kg)\n", .{})
                    else
                        cmd_output.print("Interrupted · MCP servers are still connecting (see /mcp)\n", .{});
                },
                .reconnect => {
                    try app.cancelMcpReconnect();
                    cmd_output.print("Interrupted · reconnect canceled (see /mcp)\n", .{});
                },
            }
            return false;
        }
    }
    try app.publishMcpServers();
    return true;
}

/// Run one model turn on the conversation as it stands (the caller appended
/// the user side) through the interactive generation path.
fn waitForAbiMcp(host: *const TurnHost) void {
    while (true) {
        var status = host.mcp.read(host.allocator) catch return;
        defer status.deinit();
        if (status.ready()) return;
        @import("platform").sync.sleepMs(50);
    }
}

fn runTurnAbi(host: *const TurnHost, kind: TurnKind, request: foreground.Request) !void {
    const app = host.app;
    const allocator = host.allocator;
    if (refusedUnbound(app)) return;
    cmd_output.end();
    const gen_region = host.region;
    if (gen_region) |r| r.enterGenerating(app, host.msg_queue);
    defer if (gen_region) |r| leaveGenerationRegion(app, r);
    if (host.tty) terminal_title.setFromApp(app, .working);
    const gen_raw_orig = if (host.tty) input.enterRawMode(host.stdin_fd) else null;
    defer if (gen_raw_orig) |o| input.restoreMode(host.stdin_fd, o);
    var tui_be: ?tui_backend_mod.TuiBackend = if (gen_region) |r| turnBackend(host, r) else null;
    defer if (tui_be) |*tb| tb.deinit();
    waitForAbiMcp(host);

    var integrity_report = run_policy.IntegrityReport.init(allocator);
    defer integrity_report.deinit();
    var prepared = try abi_run_policy.Prepared.init(allocator, abiPolicySource(kind), app.config, .{
        .journal_available = true,
        .evaluation = null,
        .model = abiModelContext(app),
        .abort = &app.abort,
        .integrity_report = &integrity_report,
        .limits = .{ .max_turns = maxTurnsFromEnv(), .cost_budget_usd = costBudgetFromEnv() },
    });
    defer prepared.deinit();
    var options = std.mem.zeroes(sdk.types.RunOptionsV1);
    options.struct_size = @sizeOf(sdk.types.RunOptionsV1);
    options.max_turns = prepared.max_turns;

    if (host.tty) if (tui_be) |*tb| try tb.startInput(host.stdin_fd, app, allocator);
    const result = host.frontend.run(request, options, host.msg_queue, .{
        .backend = if (tui_be) |*tb| tb else null,
        .policy = &prepared,
    }) catch |err| {
        if (tui_be) |*tb| tb.stopInput();
        if (host.tty) drainStdin(host.stdin_fd);
        cmd_output.print("\x1b[31mError: {s}\x1b[0m\n", .{@errorName(err)});
        if (err == error.Refused) {
            const why = host.frontend.session().lastRefusal();
            if (why.len > 0) cmd_output.print("\x1b[31m  {s}\x1b[0m\n", .{why});
        }
        return;
    };
    if (tui_be) |*tb| tb.stopInput();
    if (gen_region) |r| leaveGenerationRegion(app, r);
    if (host.tty) terminal_title.setFromApp(app, .idle);
    if (host.tty) drainStdin(host.stdin_fd);
    app.abort.reset();

    if (integrity_report.renderNotice(allocator) catch null) |notice| {
        defer allocator.free(notice);
        cmd_output.print("\x1b[33m{s}\x1b[0m\n", .{notice});
    }
    switch (result.stop_reason_code) {
        sdk.types.STOP_ABORTED => printInterrupted(),
        sdk.types.STOP_MAX_TURNS => {
            cmd_output.print("\x1b[33mStopped after {d} turns; the task may be unfinished.\x1b[0m\n", .{result.turns});
            cmd_output.print("\x1b[33mType your next step to continue, or change direction.\x1b[0m\n", .{});
        },
        sdk.types.STOP_API_ERROR => {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            if (host.frontend.session().lastModelError(scratch.allocator())) |failure| {
                cmd_output.print("\x1b[31mAPI request failed; the turn stopped.\n  {s}\x1b[0m\n", .{failure.message});
            } else cmd_output.print("\x1b[31mAPI request failed (retries exhausted, server error, or context too long); the turn stopped.\x1b[0m\n", .{});
        },
        sdk.types.STOP_BUDGET => cmd_output.print("\x1b[33mCost budget reached; the turn stopped.\nType your next step to continue, or raise METACODES_COST_BUDGET.\x1b[0m\n", .{}),
        sdk.types.STOP_BACKGROUNDED => cmd_output.print("\x1b[33mMoving a turn to the background is not available on this path yet.\x1b[0m\n", .{}),
        else => {},
    }
}

fn runTurn(host: *const TurnHost, kind: TurnKind, synthetic_user_input: ?[]const u8) !void {
    const app = host.app;
    const allocator = host.allocator;
    // Every way into a turn checks first; this is the last line (#484).
    if (refusedUnbound(app)) return;
    // A `/v1/models` refresh that finished while the prompt was typed sets
    // this turn's limits.
    app.adoptModelCatalogRefresh();
    // The model streams to the terminal unshaped; a command that started the
    // turn has its echo written first.
    cmd_output.end();
    // 生成期间底部状态栏(spinner + 实时 token/cost)。仅 tty。
    // RenderRegion 在生成期维护一个底部 spinner 行;agent_loop 的文本输出经
    // RegionWriter 与 spinner 协调(文本来时擦 spinner,tick 在文本下方重画)。
    const gen_region = host.region;
    if (gen_region) |r| {
        r.enterGenerating(app, host.msg_queue);
        // A queued message starts this reply without an input phase in
        // between, so the picker the last reply left open comes here.
        if (app.pending_overlay == .model_picker_kept) {
            app.pending_overlay = .none;
            picker_host.keep(app, &r.ui, .of(r));
        }
    }
    // The region is shared by the whole session: an exit from this
    // iteration that skips leaveGenerating (a refused run's `continue`,
    // an error before the run) would leave it generating and the input
    // box would never draw again. The explicit calls after stopInput
    // below keep their ordering; this fallback is a no-op after them.
    defer if (gen_region) |r| leaveGenerationRegion(app, r);
    if (host.tty) terminal_title.setFromApp(app, .working); // tab:生成中

    var region_writer: ?render_region_mod.RegionWriter =
        if (gen_region) |r| .{ .region = r } else null;

    // 生成期间也要 raw mode:readLineRaw 返回时已 restoreMode(回 cooked),
    // cooked 下内核按行缓冲,未按 Enter 的键不会被 watcher 的 read 读到 → 边等边打字被吞。
    // 重进 raw 让 watcher 能逐字节读到输入(编辑 / 回车入队 / Esc 中断)。
    const gen_raw_orig = if (host.tty) input.enterRawMode(host.stdin_fd) else null; // ?platform.terminal.SavedMode
    defer if (gen_raw_orig) |o| input.restoreMode(host.stdin_fd, o);

    // UI backend:TUI 路径用 TuiBackend(包 region,渲染工具卡 + 颜色 + owns 生成期键盘输入);
    // 非 TTY 用 WriterBackend(走 std.debug.print)。两者实现同一 UiBackend vtable。
    // 阶段 C:生成期 stdin watcher 线程归 TuiBackend(startInput/stopInput),loop 不再硬编码。
    //
    // 生命周期约束(隐式但必须守):`tui_be` 必须在整个生成期(直到 stopInput 返回)保持
    // 栈存活且**地址不被移动**。`ui_be.ctx` = `@ptrCast(&tui_be.?)`(经 `if(tui_be)|*tb|`
    // capture,指向 optional payload 在 tui_be 内部的稳定地址),watcher 线程的 `self` 也是
    // 同一地址——agent_loop(emit)与 watcher(键盘)共享这一个 TuiBackend 实例。
    // 不要把 tui_be 重新赋值 / 搬移 / 放进会 realloc 的容器,否则两个指针指向坟墓。
    var tui_be: ?tui_backend_mod.TuiBackend = if (region_writer) |*rw| turnBackend(host, rw.region) else null;
    // The reply's draft lives in the backend across dialog restarts of the watcher;
    // any exit from here stops the watcher before the draft is freed.
    defer if (tui_be) |*tb| tb.deinit();
    var fallback_be = debugBackend(app.config.verbose, true, &app.usage);
    const ui_be: ui_backend_mod.UiBackend = if (tui_be) |*tb| tb.backend() else fallback_be.backend();

    // MCP servers connect in the background while the prompt is up. Nothing
    // provider-visible exists until every one has reported: wait here (the
    // spinner says so; Esc or Ctrl+C stops waiting and the turn does not
    // start), then register them and build the tool list and system prompt
    // once, so the bytes a provider sees never depend on the timing.
    if (!app.toolSurfaceReady()) {
        const settled = waitForMcpServers(host, if (tui_be) |*tb| tb else null);
        const published = if (settled) app.publishMcpServers() else error.Interrupted;
        published catch |err| {
            if (gen_region) |r| leaveGenerationRegion(app, r);
            if (host.tty) terminal_title.setFromApp(app, .idle);
            if (err == error.Interrupted) {
                app.abort.reset();
                printInterrupted();
            } else {
                cmd_output.print("\x1b[31mError: {s}\x1b[0m\n", .{@errorName(err)});
            }
            return;
        };
    }
    // A turn is where the user looks next: the footer's MCP failure notice has done its job.
    app.mcp_status.acknowledged.store(true, .release);

    // L4:METACODES_TRACE 开启时,旁挂 DiagnosticsBackend(经 TeeBackend 转发)收集结构化
    // trace,run 结束后 dump 成 NDJSON 到 stderr。关闭时直接用 ui_be,零开销。
    const trace_on = std.c.getenv("METACODES_TRACE") != null;
    var diag_be = diagnostics_backend_mod.DiagnosticsBackend.init(allocator);
    defer diag_be.deinit();
    var diag_ui = diag_be.backend();
    var tee = tee_backend_mod.TeeBackend{ .primary = &ui_be, .secondary = &diag_ui };
    const tee_ui = tee.backend();
    const traced_be: *const ui_backend_mod.UiBackend = if (trace_on) &tee_ui else &ui_be;
    defer if (trace_on) {
        const jsonl = diag_be.toJsonl(allocator) catch null;
        if (jsonl) |j| {
            defer allocator.free(j);
            cmd_output.print("{s}", .{j});
        }
    };

    // Actual dispatch evidence is a product-level session artifact, not a
    // UI projection and not an evaluation-only stream. Open and validate it
    // before the provider can run; corruption or durability failure ends
    // the run fail-closed.
    // A session another process is running, or whose last Run left evidence
    // unpublished, refuses this turn and says why; the REPL stays up. A Run
    // whose process died is closed as abandoned first, and said so.
    var lease_report: run_journal.OpenReport = .{};
    const run_control = kind.openProject(
        allocator,
        app.sessionDir(),
        app.session_id,
        if (app.project_dir_or_empty().len > 0) app.project_dir_or_empty() else app.cwdAbs(),
        &app.abort,
        &lease_report,
    ) catch |err| {
        var text_buf: [512]u8 = undefined;
        const text = run_journal.describeRefusal(&text_buf, err, &lease_report) orelse
            std.fmt.bufPrint(&text_buf, "This turn could not start: the session's run journal failed to open ({s}).", .{@errorName(err)}) catch @errorName(err);
        if (gen_region) |r| leaveGenerationRegion(app, r);
        if (host.tty) terminal_title.setFromApp(app, .idle);
        printNotice(session_theme.theme.danger, text);
        return;
    };
    defer if (run_control) |control| control.deinit();
    if (run_control != null) if (lease_report.unfinished) |abandoned| {
        var text_buf: [512]u8 = undefined;
        printNotice(session_theme.theme.warn, run_journal.describeAbandoned(&text_buf, &abandoned));
    };
    if (run_control) |control| control.requireDetachedIdle(
        (if (app.jobs) |*jobs| jobs.runningCountForOwner(app.session_id) else 0) +|
            (if (app.agent_jobs) |*jobs| jobs.runningCountForSession(app.session_id) else 0),
        app.swarm.hasTeam(),
    ) catch |err| {
        try control.finishRun(@errorName(err));
        cmd_output.print("\x1b[31mThe project rules refused to start this turn: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };

    // Native evaluation events are a second decorator over the normal UI
    // (and optional diagnostics decorator). Each user submission is one
    // invocation inside the execution-grounded scenario rollout.
    const evaluation_runtime = kind.evaluationRuntime(if (host.eval_runtime.*) |*runtime| runtime else null);
    var eval_be: ?run_policy.EvaluationBackend = if (evaluation_runtime) |runtime| blk: {
        const active_provider = app.provider();
        break :blk try run_policy.beginEvaluation(allocator, runtime, .{
            .max_input_tokens = active_provider.maxInputTokens(),
            .max_output_tokens = active_provider.maxTokens(),
            .model = app.activeModel(),
            .provider = @tagName(app.config.provider_kind),
            .permission_mode = @tagName(app.permission_ctx.modeValue()),
        });
    } else null;
    defer if (eval_be) |*evaluation| {
        if (host.eval_runtime.*) |*runtime| {
            runtime.appendEvaluation(evaluation) catch |err| {
                cmd_output.print("evaluation artifact write failed: {s}\n", .{@errorName(err)});
            };
        }
        evaluation.deinit();
    };
    var eval_ui: ui_backend_mod.UiBackend = if (eval_be) |*evaluation| evaluation.backend() else ui_be;
    var eval_tee = tee_backend_mod.TeeBackend{ .primary = traced_be, .secondary = &eval_ui };
    const eval_tee_ui = eval_tee.backend();
    const effective_be: *const ui_backend_mod.UiBackend = if (eval_be != null) &eval_tee_ui else traced_be;

    // 生成期键盘监听:仅 tty + 有 TuiBackend 时启动(回车入队 / Esc 中断 / 超时 tickSpinner)。
    if (host.tty) {
        if (tui_be) |*tb| try tb.startInput(host.stdin_fd, app, allocator);
    }
    // 权限弹窗 UI runner:有 TuiBackend 时注入到 per-session permission_ctx(终端接管路径:
    // 停 watcher+持锁,不抢 fd0)。生成期结束统一清(defer),避免悬垂指向 tui_be 栈实例。
    if (tui_be) |*tb| {
        app.permission_ctx.ui_requester = .{ .ctx = @ptrCast(tb), .requestFn = &tui_backend_mod.TuiBackend.uiRequestTrampoline };
    }
    defer if (tui_be != null) {
        app.permission_ctx.ui_requester = null;
    };
    // scoped 自动召回(一等公民 P1):按用户请求自动装配相关记忆到尾部(cache-safe,有命中才注入)。
    const scoped_recall = if (!kind.primary()) null else if (app.kg) |*k| (scoped_recall_mod.build(allocator, k, &app.conversation, &app.abort, .{ .advisor = app.jevAdvisor() }) catch null) else null;
    defer if (scoped_recall) |s| allocator.free(s);
    // 会话根目录跟着改名走:这里是唯一向用户说一句的地方(buildRunOptions 里的再次调用是 no-op)。
    switch (app.refreshWorkspaceRoot()) {
        .unchanged => {},
        .renamed => |now| cmd_output.print("working directory was renamed; now {s}\n", .{now}),
        .missing => if (!app.root_missing_warned) {
            app.root_missing_warned = true;
            cmd_output.print("working directory {s} no longer exists; shell commands will fail until it is restored\n", .{app.cwdAbs()});
        },
    }
    // U11:App 可导出字段统一走 canonical buildRunOptions(五处前端装配漂移的收敛点);
    // 宿主专属字段(eval gate/policy、run_control 三件套、预算、UI requester、心跳)在此补。
    var run_opts = session_service.buildHostedOptions(app, kind.userContext(scoped_recall, synthetic_user_input));
    run_opts.signals.pending_input = .{ .ctx = @ptrCast(host.msg_queue), .hasPendingFn = &hasPendingRunInput };
    // 宿主契约:主 REPL 是唯一消化 .backgrounded(下方尾声)并复位 flag 的宿主,
    // 故 background_request 在此接——canonical 不带(见 buildRunOptions 注)。
    run_opts.signals.background_request = &app.background_request;
    var integrity_report = run_policy.IntegrityReport.init(allocator);
    defer integrity_report.deinit();
    const constraints = run_policy.assemble(kind, app.config, .{
        .project = run_control,
        .evaluation = evaluation_runtime,
        .abort = &app.abort,
        .integrity_report = &integrity_report,
        .limits = .{ .max_turns = maxTurnsFromEnv(), .cost_budget_usd = costBudgetFromEnv() },
    });
    constraints.apply(&run_opts);
    run_opts.ui_requester = if (tui_be) |*tb| .{ .ctx = @as(*anyopaque, @ptrCast(tb)), .requestFn = &tui_backend_mod.TuiBackend.uiRequestTrampoline } else null;
    run_opts.signals.spawn_tick_fn = host.spawn_tick;
    // issue #16:turn 边界刷新 OAuth access token。commit 时拷的是当时有效的
    // 那个;会话跑过期后继续用它就会开始 401——看起来像密钥坏了。单飞在
    // provider/oauth.zig 里,并发 turn 仍只换一次。
    _ = app.refreshRouteCredential() catch |err| blk: {
        if (err == error.RefreshRejected and
            std.ascii.eqlIgnoreCase(app.config.provider_profile orelse "", "metask"))
        {
            cmd_output.print(
                "\x1b[33mwarning: the provider OAuth refresh was rejected; " ++
                    "run `metacodes login --provider metask` to log in again\x1b[0m\n",
                .{},
            );
        } else {
            cmd_output.print(
                "\x1b[33mwarning: could not refresh the provider credential ({s}); " ++
                    "continuing with the current one\x1b[0m\n",
                .{@errorName(err)},
            );
        }
        break :blk false;
    };

    // Why the model failed, for the next step the `.api_error` notice below gives.
    var model_failure: ?@import("metacodes-internal").api.model_error.Detail = null;
    run_opts.model_error_out = &model_failure;
    var bridge = session_service.BackendBridge{ .backend = effective_be };
    const result = session_service.runHosted(
        app,
        run_opts,
        bridge.sink(),
        bridge.input(),
        allocator,
    ) catch |err| {
        if (run_control) |control| try control.finishRun(@errorName(err));
        // 停 watcher + 清 stdin 缓冲
        if (tui_be) |*tb| tb.stopInput();
        if (gen_region) |r| leaveGenerationRegion(app, r);
        if (host.tty) terminal_title.setFromApp(app, .idle); // tab:回空闲
        if (host.tty) drainStdin(host.stdin_fd);
        app.clearPendingModelSwitchCompact();
        cmd_output.print("\x1b[31mError: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    if (run_control) |control| try control.finishRun(@tagName(result.stop_reason));
    app.clearPendingModelSwitchCompact();
    stopLoopIfGoalLimited(app, host.loop_remaining);
    // 停 watcher + 清 stdin 缓冲（生成期间用户可能误按的键，别污染下一轮）
    if (tui_be) |*tb| tb.stopInput();
    if (gen_region) |r| leaveGenerationRegion(app, r);
    if (host.tty) terminal_title.setFromApp(app, .idle); // tab:回空闲
    if (host.tty) drainStdin(host.stdin_fd);

    // 每轮结束 flush transcript（含错误 / abort 路径；只要有变动都想落盘）
    app.persistTranscript();

    // Test integrity: tests that existed before the run were rewritten,
    // deleted or disabled — the user hears it from the host, not only
    // from the model's own account.
    if (integrity_report.renderNotice(allocator) catch null) |notice| {
        defer allocator.free(notice);
        cmd_output.print("\x1b[33m{s}\x1b[0m\n", .{notice});
    }

    // issue #16:把本轮新增的控制面**决策**投影进 TinyKG 审计面。turn 边界,
    // 不在请求路径上;审计面不可用只记账,不影响路由。
    _ = app.auditProviderDecisions();

    // L3:挂起 → 落 suspend.json + 提示恢复方式。释放 suspend_info(owned)。
    if (result.suspend_info) |si| {
        defer si.deinit();
        if (app.sessionDir()) |dir| {
            const suspend_state = @import("metacodes-internal").core.suspend_state;
            suspend_state.writeFromSuspendInfo(dir, si, allocator) catch {};
            cmd_output.print("\x1b[36m⏸ Suspended (kind={s}) — resume from: {s}\x1b[0m\n", .{ si.kind, dir });
        }
    }

    // U2 S2:删掉 config←ctx sync-back hack。permission_mode 单一源=permission_ctx.mode,
    // footer/border/statusline 都读 app.permMode()(=ctx),工具改 ctx 即时反映,无需回同步。
    // (旧版双存储靠此 hack 补,web 侧漏了它→/state 陈旧 bug task#14;单一源后根治。)

    if (app.abort.reason() == .evaluation_budget)
        return error.EvaluationBudgetExhausted;

    if (result.stop_reason == .aborted) printInterrupted();
    // 无条件复位,不看 stop_reason:标志由 SIGINT/Esc 在生成期置位,run 一结束就该清。
    // 只在 .aborted 时复位的旧逻辑在"^C 被归为 api_error"时留下残留标志,下一次 run
    // (排队消息)开跑即被吞掉。evaluation_budget 在上面已经 return,不会走到这里。
    app.abort.reset();

    // 撞 backstop(防呆兜底,非防跑飞主闸):非静默 + 续接出口,不自动续(把"是否失控"
    // 交给唯一持全局意图的人——对齐 codex 只在有 pending 输入才续)。
    if (result.stop_reason == .max_turns) {
        const bd = toolCallBreakdown(app, allocator);
        defer if (bd) |b| allocator.free(b);
        cmd_output.print("\x1b[33mStopped after {d} turns ({d} tool calls); the task may be unfinished.\x1b[0m\n", .{ result.turns, result.tool_calls });
        if (bd) |b| cmd_output.print("\x1b[33m  Tool calls: {s}\x1b[0m\n", .{b});
        cmd_output.print("\x1b[33mType your next step to continue, or change direction.\x1b[0m\n", .{});
    }
    // 熔断停止(环境故障累计达 MAX_ENVIRONMENT_FAULTS,或插件契约 fail-closed):原因已在
    // 上方逐条打印,这里只说明"为什么停、怎么续",不再复述。
    if (result.stop_reason == .tool_loop) {
        cmd_output.print("\x1b[33mStopped: repeated tool failures (see above). Fix the cause, then type your next step.\x1b[0m\n", .{});
    }
    // 无进展停止(stall gate):连续几轮工具调用没带回任何新结果。说清证据和续接方式;
    // 对话完整保留,下一句输入即续接。
    if (result.stall) |report| {
        if (run_policy.renderStallStopNotice(allocator, report)) |notice| {
            defer allocator.free(notice);
            cmd_output.print("\x1b[33m{s}\x1b[0m\n", .{notice});
        } else |_| cmd_output.print("\x1b[33mStopped: several turns of tool calls brought back nothing new. Type your next step to continue.\x1b[0m\n", .{});
    }
    // 模型 API 撞墙:带真实错误现场告知(HTTP 状态 + body 摘要),不许塌缩成猜谜文案——
    // 2026-07-12 NUL 字节 bug 排障靠抓包才看到 "Failed to parse request body" 的教训。
    // The last line is the next step. A rejected sign-in or key, or a balance
    // that ran out, says what helps instead of /retry (next_step.zig).
    if (result.stop_reason == .api_error) {
        const last_error = @import("metacodes-internal").api.last_error;
        const next_step = @import("metacodes-runner").next_step;
        const next_owned: ?[]u8 = if (model_failure) |*failure|
            next_step.forFailure(allocator, app, failure, .interactive) catch null
        else
            null;
        defer if (next_owned) |line| allocator.free(line);
        const next = next_owned orelse "Retry with /retry, or switch models or compact the context first.";
        var detail_buf: [last_error.SUMMARY_BUF_LEN]u8 = undefined;
        if (last_error.take(&detail_buf)) |detail| {
            cmd_output.print("\x1b[31mAPI request failed; the turn stopped.\n  {s}\n{s}\x1b[0m\n", .{ detail, next });
        } else {
            cmd_output.print("\x1b[31mAPI request failed (retries exhausted, server error, or context too long); the turn stopped.\n{s}\x1b[0m\n", .{next});
        }
        host.feedback.reportError(app, @tagName(result.stop_reason), if (model_failure) |*failure| failure else null);
    }
    // 工具不可恢复错误撞墙:明确告知,非静默。
    if (result.stop_reason == .tool_error) {
        cmd_output.print("\x1b[31mA tool failed in a way that cannot be retried; the turn stopped. See the error above.\x1b[0m\n", .{});
    }
    // 续写预算耗尽后仍被 token 上限截断(#394):上方可见正文只是没写完的前缀,明确告知,
    // 不让它读起来像完整回答。对话完整保留,下一句输入即续接。
    if (result.stop_reason == .max_tokens_exhausted) {
        cmd_output.print("\x1b[33mStopped: the reply was still cut off at the output token limit after {d} continuations, so it is incomplete.\nType your next step to continue.\x1b[0m\n", .{result.continuations});
    }
    // 成本预算撞墙(次闸):明确告知累计成本,非静默,不自动续——由用户决定是否继续烧钱。
    if (result.stop_reason == .budget) {
        cmd_output.print("\x1b[33mCost budget reached (${d:.4} this session); the turn stopped.\nType your next step to continue, or raise METACODES_COST_BUDGET.\x1b[0m\n", .{app.usage.costUsd(app.activeModel())});
    }

    // Ctrl+B 转后台:turn 边界返回 .backgrounded。深拷贝当前对话 → spawnBackground 续跑 →
    // 成功才 reset 前台开新会话。顺序铁律:先 clone 再 spawn 再 reset(失败不 reset,保留对话重试)。
    if (result.stop_reason == .backgrounded) {
        app.background_request.store(false, .monotonic); // 复位信号(否则下一轮 run 立即又转后台)
        if (run_control != null and run_control.?.project_gate != null) {
            cmd_output.print("\x1b[33mProject rules are active; a governed turn cannot move to the background.\x1b[0m\n", .{});
        } else {
            backgroundCurrentSession(app) catch |err| {
                cmd_output.print("\x1b[31mCould not move to the background: {s}. The conversation stays here.\x1b[0m\n", .{@errorName(err)});
            };
        }
    }
}

/// Ctrl+B:把当前主对话深拷贝转后台续跑,成功后 reset 前台开新会话。
/// 顺序铁律:① clone(registry allocator)② spawnBackground(成功后 copy 所有权转移)③ reset 前台。
/// 任一步失败 → 不 reset 前台(保留对话让用户重试),copy 在失败路径释放。
///
/// **隐性契约(D)**:后台 job 借用 app.agents/skills/dyn_registry(只读,App 生命周期)。agents
/// 在后台 job 存活期间(可数分钟)**必须保持不可变**——前台若有运行时写入路径(注册 agent),
/// 与后台读并发就是竞争;新增前需重新评估。skills 按代际发布(`App.currentSkills`):热加载另建
/// 新一代,job 借用的那一代不再改、会话结束才释放。dyn_registry 有运行时写入(MCP 热插拔):
/// 它自己加锁,条目只退役不释放。
/// conversation 是深拷贝(零共享);Client/io_runtime/abort 后台专属;故唯一隐患就是上述借用集。
///
/// **MVP 简化(E)**:单击即转后台,不可逆(无 foreground-back),无双击防抖。误触代价=对话被搬走、
/// 前台清空;靠转后台后的明确提示("⤳ 已转后台续跑")让用户知道发生了什么 + 去 agent switcher 找回。
/// 双击防抖 / foreground-back 列后续增强。
fn backgroundCurrentSession(app: *app_mod.App) !void {
    const reg = if (app.agent_jobs) |*aj| aj else return error.NoBackgroundRegistry;
    if (app.conversation.len() == 0) return; // 空对话无意义,静默忽略

    // Before the job exists: once it is spawned, failing to record the
    // hand-off would leave a running conversation the new foreground cannot
    // see or stop (#219).
    try app.prepareHandOff();

    // ① 深拷贝到 registry allocator(后台线程独立持有,与前台 0 共享)。
    const copy = try app.conversation.cloneInto(reg.allocator);
    // 注:spawnBackground 是 consume-on-call —— 成败都接管 copy 所有权,故此处**不**加 errdefer,
    // 也不在成功后置空(传值进去后本地 copy 只是个失效别名,不再 deinit)。

    // desc = 对话首个 text block 首句(agent tree 标题);空兜底 "main session"。
    const desc = firstUserLine(&app.conversation);

    // ② spawnBackground(prebuilt=copy)。consume 语义:成功转移给 job,失败它自己释放 copy。
    _ = try reg.spawnBackground(.{
        .preview = app.config.preview.features(),
        .harnessmm = app.config.harnessmm,
        .rsi = app.config.rsi,
        .rsi_policy = if (app.rsi_policy) |*policy| &policy.parsed.value else null,
        .prompt = "", // 忽略(prebuilt 非 null)
        .system_prompt = app.system_prompt orelse "",
        .session = app.session_id,
        .tool_defs = app.tool_defs,
        .permission_ctx = app.permission_ctx,
        .agents = &app.agents,
        .dyn_registry = &app.dyn_registry,
        .skills = app.currentSkills(),
        .agent_depth = 0,
        .parent_model = app.activeModel(),
        .desc = desc,
        .agent_type = "main",
        // It shares the App with the foreground, and EnterWorktree would chdir the
        // whole process under it: it keeps the root it was handed.
        .host_services = app.backgroundSessionServices(),
        // task#12(Linus review 第四处):Ctrl+B 转后台的是**主会话**(全权限+Bash),更不能丢 sandbox。
        // 前台 agent_loop 有 sandbox,转后台若不透传则主会话 Bash 突然脱离 sandbox。
        .sandbox = app.sandboxPtr(),
        .cwd_abs = app.cwdAbs(),
        .home_dir = app.homeDir(),
        .state_root = app.stateRoot(),
        .artifact_root = app.sessionDir() orelse "",
        .tool_result_metrics = &app.tool_result_metrics,
        .file_change_journal = &app.file_change_journal,
        .additional_dirs = app.additionalDirs(),
        .prebuilt_conversation = copy,
    });

    // ③ reset 前台开新空会话(对齐 cc:转后台后前台清空)。后台拿的是副本,前台 deinit 不影响它。
    app.conversation.deinit();
    app.conversation = Conversation.init(app.allocator);
    // R3-1:前台同步换会话身份 + transcript writer——旧 writer 复用会让下一次 flush
    // 把旧历史的 transcript 毁掉重写成新会话(见 App.rotateSessionIdentity doc)。
    // The job stays in the old session; the new foreground keeps it in its
    // agent scope (App.completeHandOff, #219).
    app.completeHandOff();
    cmd_output.print("\x1b[36m⤳ Running in the background (see the agent list); this is a new session.\x1b[0m\n", .{});
}

/// 取对话首个 user text block 首句(截断 80),供 agent tree 标题。空对话返 "main session"。
fn firstUserLine(conv: *const Conversation) []const u8 {
    for (conv.messages.items) |m| {
        for (m.blocks) |b| switch (b) {
            .text => |t| {
                const trimmed = std.mem.trim(u8, t, " \t\r\n");
                if (trimmed.len == 0) continue;
                const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
                return trimmed[0..@min(end, 80)];
            },
            else => {},
        };
    }
    return "main session";
}

/// Drain stdin buffer: 非阻塞丢弃剩余输入。生成结束后调用，避免用户在 LLM 输出时
/// 误按的字符进入下一轮输入缓冲。Through discardPendingInput: on Windows a bare
/// modifier pressed during the reply is a readable key-down that ReadConsoleW
/// would block on, holding the next prompt until a printable key.
fn drainStdin(fd: c_int) void {
    platform_term.discardPendingInput(fd);
}

/// 非 tty / 管道模式下的朴素逐字节行读（保留 M0 行为）。
fn readLineBuffered(allocator: std.mem.Allocator, fd: c_int) ![]u8 {
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        var b: [1]u8 = undefined;
        const n_i = platform_term.readInput(fd, &b);
        if (n_i < 0) {
            if (input.retryInterruptedRead(fd)) continue;
            return error.ReadError;
        }
        const n: usize = @intCast(n_i);
        if (n == 0) {
            if (len == 0) return error.Eof;
            break;
        }
        if (b[0] == '\n') break;
        buf[len] = b[0];
        len += 1;
    }
    const r = try allocator.alloc(u8, len);
    @memcpy(r, buf[0..len]);
    return r;
}

/// 处理一次括号粘贴：从 paste_begin 之后读到 paste_end，累积原始文本。
fn handlePaste(
    fd: c_int,
    target: PasteTarget,
    parser: *input.KeyParser,
    allocator: std.mem.Allocator,
    state_root: []const u8,
) !void {
    var pasted = std.ArrayList(u8).empty;
    defer pasted.deinit(allocator);

    // 在粘贴内，原始字节直接收集；只有 paste_end 这个 CSI 序列需要靠 parser 识别。
    // 实现：逐字节喂 parser；若产出 .paste_end 则结束；产出 .char 收集其字节；
    // 其它控制键在粘贴内罕见，按其原始字节收集（保留 \n \t 等）。
    while (true) {
        var b: [1]u8 = undefined;
        const n = platform_term.readInput(fd, &b);
        if (n < 0 and input.retryInterruptedRead(fd)) continue;
        if (n <= 0) break;
        const key = parser.feed(b[0]) orelse {
            // parser 处于 CSI 中间态——字节已被吞，等下一个
            continue;
        };
        // feed 可能吐两个键(ESC+普通字符):先处理 feed 的,再排空 pending。
        var k: ?input.Key = key;
        var done = false;
        while (k) |kk| {
            if (kk == .paste_end) {
                done = true;
                break;
            }
            if (input.pastedByte(kk)) |byte| try pasted.append(allocator, byte);
            k = parser.drain();
        }
        if (done) break;
    }

    try routePaste(target, allocator, state_root, pasted.items);
}

const PasteTarget = union(enum) {
    editor: *input.LineEditor,
    picker: struct { app: *app_mod.App, region: *render_region_mod.RenderRegion },
};

fn pasteTarget(app: *app_mod.App, region: *render_region_mod.RenderRegion, editor: *input.LineEditor) PasteTarget {
    if (region.pickerOpen()) return .{ .picker = .{ .app = app, .region = region } };
    return .{ .editor = editor };
}

fn routePaste(target: PasteTarget, allocator: std.mem.Allocator, state_root: []const u8, text: []const u8) !void {
    switch (target) {
        .editor => |editor| try paste_mod.insert(editor, allocator, state_root, text),
        .picker => |p| picker_host.onPaste(p.app, &p.region.ui, text, .of(p.region)),
    }
}

const startup_text_cut = "Some of what was typed during startup did not fit in memory and was dropped.";
const startup_text_lost = "What was typed during startup did not fit in memory and was dropped.";

/// Put what was typed during startup into the first prompt (`editor`, still
/// empty) as one paste. What memory could not hold, while it was read or now
/// while it goes in (a large paste with no state root to store it in stays
/// inline), is dropped, never left to be typed as keys; the notice returned
/// says so, and the prompt comes up either way.
fn insertStartupText(
    editor: *input.LineEditor,
    allocator: std.mem.Allocator,
    state_root: []const u8,
    startup: *const input.StartupText,
) ?[]const u8 {
    paste_mod.insert(editor, allocator, state_root, startup.text()) catch {
        editor.reset();
        return startup_text_lost;
    };
    return if (startup.dropped) startup_text_cut else null;
}

fn openRouterTick(app: *app_mod.App, region: *render_region_mod.RenderRegion) bool {
    const change = app.takeOpenRouterRefresh(util_time.nowMs());
    if (!region.pickerOpen()) return false;
    if (change.listed) {
        picker_host.relist(app, .of(region));
        return true;
    }
    return picker_host.renote(app, .of(region));
}

fn metaskListTick(app: *app_mod.App, region: *render_region_mod.RenderRegion) bool {
    if (!app.takeMetaskSessionList()) return false;
    if (region.pickerOpen()) picker_host.relist(app, .of(region));
    return true;
}

/// What the footer's MCP notice depends on, packed: a change means redraw.
fn mcpFooterKey(app: *const app_mod.App) u64 {
    const status = app.mcp_status.snapshot();
    return @as(u64, status.settled) | (@as(u64, status.failed) << 24) |
        (@as(u64, @intFromBool(status.acknowledged)) << 48) | (@as(u64, @intFromBool(status.published)) << 49);
}

/// Windows resize 轮询的上次尺寸(无 SIGWINCH,poll 超时 tick 比对;仅 REPL 单线程读写)。
var g_last_ws: ?platform_term.TermSize = null;

var g_idle_lead_report: ?[]u8 = null;

fn idleLeadReport(allocator: std.mem.Allocator, swarm: *@import("metacodes-internal").swarm.context.SwarmContext, prompt_idle: bool) ?[]u8 {
    if (!prompt_idle or !swarm.hasTeam()) return null;
    return @import("metacodes-internal").swarm.tools.pollLeadInbox(allocator, swarm) catch null;
}

pub fn watchCommandOutput(region: *render_region_mod.RenderRegion) void {
    cmd_output.watch(.{ .ctx = region, .wrote = noteRegionText });
}

fn noteRegionText(ctx: *anyopaque, bytes: []const u8) void {
    const region: *render_region_mod.RenderRegion = @ptrCast(@alignCast(ctx));
    region.noteOutsideText(bytes);
}

/// Leave the generation phase of the shared region (idempotent). #220: a
/// picker opened during the reply stays open after it, so the hand-off to the
/// next input read is recorded before the region leaves generation. Called
/// after the watcher has stopped, and once more by the iteration's defer.
fn leaveGenerationRegion(app: *app_mod.App, region: *render_region_mod.RenderRegion) void {
    if (!region.isGenerating()) return;
    if (region.pickerOpen()) app.pending_overlay = .model_picker_kept;
    region.leaveGenerating(app);
}

/// End the input phase of the shared region (idempotent). Everything the read
/// opened closes with it (#330); a picker still open (vim NORMAL Enter submits
/// past it) is handed to the next phase the same way a reply hands it off.
fn endInputRegion(app: *app_mod.App, region: *render_region_mod.RenderRegion) void {
    if (region.ui.phase != .input) return;
    if (region.pickerOpen()) app.pending_overlay = .model_picker_kept;
    region.endInput();
}

fn appendLeadReport(allocator: std.mem.Allocator, reports: *std.ArrayList(u8), report: []const u8) !void {
    if (reports.items.len > 0) try reports.appendSlice(allocator, "\n\n");
    try reports.appendSlice(allocator, report);
}

/// 把提交的输入回显到 scrollback(复刻 Claude Code:提交后历史里留 "❯ <内容>")。
/// 多行内容续行对齐 2 空格;空输入只打一个换行。commit 路径 + carryover 自动提交共用。
/// A `/command` line is not echoed here: the command's result block holds the
/// echo back (`beginCommandBlock`) so an unknown command can replace it.
fn echoUserSubmission(submitted: []const u8, region: ?*render_region_mod.RenderRegion) void {
    if (isSlashCommandLine(submitted)) return;
    const echo = renderEcho(submitted) orelse return;
    defer std.heap.c_allocator.free(echo);
    if (region) |r| r.emitScrollback(echo) else cmd_output.print("{s}", .{echo});
}

/// The `❯ <text>` scrollback line for a submission (owned by c_allocator).
fn renderEcho(submitted: []const u8) ?[]u8 {
    // 排版(软折 + 2 列悬挂缩进)在 user_echo.zig,与 TuiBackend 在 turn 边界消费队列时的回显同源。
    const th = session_theme.theme;
    const cols: usize = if (tui_term_root.getSize(1)) |s| s.cols else 80;
    var out = std.ArrayList(u8).empty;
    user_echo.render(&out, std.heap.c_allocator, th.accent, th.reset, cols, submitted) catch {
        out.deinit(std.heap.c_allocator);
        return std.fmt.allocPrint(std.heap.c_allocator, "{s}❯{s} {s}\n", .{ th.accent, th.reset, submitted }) catch null;
    };
    return out.toOwnedSlice(std.heap.c_allocator) catch {
        out.deinit(std.heap.c_allocator);
        return null;
    };
}

/// A submission the REPL treats as a `/command` (built-in or Skill) rather
/// than a prompt: `/` then a valid invocation name. `/usr/bin/env` is a prompt.
fn isSlashCommandLine(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return false;
    return switch (skill_cli_adapter.parseSlashSyntax(trimmed[1..])) {
        .command => true,
        .not_a_command => false,
    };
}

/// The `/` catalog for this session: built-ins, then user-invocable Skills
/// labelled with their tier. Entries live in `arena`.
fn slashCatalog(arena: std.mem.Allocator, app: *const app_mod.App) complete.SlashCatalog {
    const skills = app.currentSkills().skills.items;
    const slash_skills = arena.alloc(complete.SlashSkill, skills.len) catch return .builtin;
    for (skills, slash_skills) |skill, *slash_skill| slash_skill.* = .{
        .name = skill.name,
        .description = skill.description,
        .argument_hint = skill.argument_hint,
        .takes_arguments = skill.arguments.len != 0,
        .user_invocable = skill.user_invocable,
    };
    const base = complete.buildSlashCatalog(arena, slash_skills) catch return .builtin;
    var entries = std.ArrayList(complete.SlashCmd).initCapacity(arena, base.entries.len) catch return base;
    for (base.entries) |cmd| {
        var entry = cmd;
        if (entry.kind == .skill) {
            const name = entry.name[1..];
            // A Skill `skillOverrides` turns off leaves the menu (Claude Code).
            if (!app.skill_runtime.overrideState(name).userInvocable()) continue;
            if (app.skill_runtime.findRecord(name)) |record| entry.source = dialogs.scopeName(record.source_scope);
        }
        entries.appendAssumeCapacity(entry);
    }
    appendProviderRows(arena, &entries, app);
    return .{ .entries = entries.items };
}

/// `/login <provider>` for each provider `/login` signs in to, and `/logout
/// <provider>` for each with a key stored here, as rows of their own, so
/// typing `/login` shows what can follow it (`SlashCmd.arg_of`). Providers
/// that sign in on their own site (OpenRouter) come first. Without a provider
/// host yet there are none: `/login`'s own row still names `<provider>`.
fn appendProviderRows(arena: std.mem.Allocator, entries: *std.ArrayList(complete.SlashCmd), app: *const app_mod.App) void {
    if (app.provider_host == null) return;
    var signed = sign_in.read(arena) orelse return;
    defer signed.deinit();
    const status = signed.status;
    for ([_]bool{ true, false }) |site_sign_in| {
        for (status.providers) |provider| {
            if (std.mem.eql(u8, provider.id, "metask")) continue;
            if ((provider.key_grant != null) != site_sign_in) continue;
            const desc = loginRowText(arena, provider) orelse continue;
            const name = std.fmt.allocPrint(arena, "/login {s}", .{provider.id}) catch return;
            entries.append(arena, .{ .name = name, .desc = desc, .arg_of = "/login" }) catch return;
        }
    }
    for (status.providers) |provider| {
        if (std.mem.eql(u8, provider.id, "metask")) continue;
        if (provider.key == null) continue;
        const name = std.fmt.allocPrint(arena, "/logout {s}", .{provider.id}) catch return;
        const desc = std.fmt.allocPrint(arena, "Forget the {s} key stored here", .{provider.label}) catch return;
        entries.append(arena, .{ .name = name, .desc = desc, .arg_of = "/logout" }) catch return;
    }
}

fn loginRowText(arena: std.mem.Allocator, provider: sign_in.Provider) ?[]const u8 {
    if (provider.key_grant != null) {
        return std.fmt.allocPrint(arena, "Sign in to {s}: in the browser, on another device, or with a key", .{provider.label}) catch null;
    }
    if (provider.offers("browser")) {
        return std.fmt.allocPrint(arena, "Sign in to {s}", .{provider.label}) catch null;
    }
    if (provider.offers("api_key")) {
        return std.fmt.allocPrint(arena, "Store a {s} API key", .{provider.label}) catch null;
    }
    return null;
}

/// Open the result block of a `/command`. A built-in's echo is written at
/// once (a command that waits on the model or a subprocess must not leave the
/// screen blank); any other name's echo is held until it proves to be a Skill,
/// since an unknown command is reported in its place.
fn beginCommandBlock(line: []const u8) void {
    const cols: usize = if (tui_term_root.getSize(1)) |s| s.cols else 80;
    // An empty line: the echo is already on screen (bash mode).
    const echo = if (line.len == 0) null else renderEcho(line);
    defer if (echo) |bytes| std.heap.c_allocator.free(bytes);
    cmd_output.begin(cols, session_theme.theme.dim, session_theme.theme.reset, session_theme.theme.gutter, echo orelse "");
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const head_end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
    if (complete.isBuiltinCommand(trimmed[0..head_end])) cmd_output.flushEcho();
}

/// #484: the session has no model, so nothing that would reach one runs.
/// True after printing the reminder in its place (inside the open command
/// block, if any); false when the session has a model.
fn refusedUnbound(app: *app_mod.App) bool {
    if (app.unbound() == null) return false;
    printUnboundReminder(app);
    return true;
}

fn printStatus(app: *app_mod.App) void {
    var out: std.Io.Writer.Allocating = .init(app.allocator);
    defer out.deinit();
    app.writeStatus(&out.writer) catch {
        cmd_output.print("{s}(out of memory rendering the status){s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
        return;
    };
    cmd_output.print("{s}", .{out.written()});
}

fn printFirstStartNotice(app: *app_mod.App) void {
    var text: std.Io.Writer.Allocating = .init(app.allocator);
    defer text.deinit();
    app.writeFirstStartNotice(&text.writer) catch return;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text.written(), "\n"), '\n');
    while (lines.next()) |line| cmd_output.print("{s}{s}{s}\n", .{ session_theme.theme.dim, line, session_theme.theme.reset });
    cmd_output.print("\n", .{});
}

/// The unbound reminder (`App.writeUnboundReminder`), in the theme's danger
/// colour, line by line (a block's gutter would otherwise reset it).
fn printUnboundReminder(app: *app_mod.App) void {
    var text: std.Io.Writer.Allocating = .init(app.allocator);
    defer text.deinit();
    app.writeUnboundReminder(&text.writer) catch {
        cmd_output.print("{s}No model is set up: /login, or configure .env{s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
        return;
    };
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text.written(), "\n"), '\n');
    while (lines.next()) |line| cmd_output.print("{s}{s}{s}\n", .{ session_theme.theme.danger, line, session_theme.theme.reset });
}

/// `⏺ Unknown command: /foo. Did you mean /loop?` in place of the command's
/// echo (Claude Code).
fn reportUnknownCommand(app: *const app_mod.App, line: []const u8) void {
    const th = session_theme.theme;
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const head_end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
    const head = trimmed[0..head_end];
    cmd_output.dropEcho();
    cmd_output.end();
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const catalog = slashCatalog(arena.allocator(), app);
    const text = if (complete.closestCommand(catalog, head)) |suggestion|
        std.fmt.allocPrint(arena.allocator(), "Unknown command: {s}. Did you mean {s}?", .{ head, suggestion })
    else
        std.fmt.allocPrint(arena.allocator(), "Unknown command: {s}", .{head});
    printNotice(th.warn, text catch head);
}

/// `/name` of a Skill `skillOverrides` turns off, in place of the echo, in
/// Claude Code's words (interactive and non-interactive).
fn reportSkillDisabled(line: []const u8, interactive: bool) void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const head_end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
    const name = std.mem.trimStart(u8, trimmed[0..head_end], "/");
    cmd_output.dropEcho();
    cmd_output.end();
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "Skill \"{s}\" is disabled via skillOverrides. {s}", .{
        name,
        if (interactive)
            "Re-enable it in /skills or remove the override from your settings to run it."
        else
            "Remove the override from your settings to run it.",
    }) catch "Skill is disabled via skillOverrides.";
    printNotice(session_theme.theme.warn, text);
}

fn printNotice(color: []const u8, text: []const u8) void {
    const th = session_theme.theme;
    var marker_buf: [96]u8 = undefined;
    const marker = std.fmt.bufPrint(&marker_buf, "{s}{s}{s}", .{ color, th.icon_act, th.reset }) catch th.icon_act;
    const cols: usize = if (tui_term_root.getSize(1)) |size| size.cols else 80;
    cmd_output.notice(cols, marker, text);
}

const TeamworkReader = struct {
    host: *const TurnHost,

    fn reader(self: *TeamworkReader) teamwork.LineReader {
        return .{ .ctx = self, .readFn = read };
    }

    fn read(ctx: *anyopaque) ?[]u8 {
        const self: *TeamworkReader = @ptrCast(@alignCast(ctx));
        const host = self.host;
        if (host.region) |region| return readLineRaw(host.stdin_fd, host.allocator, host.history, host.app, region, host.unsent_draft, false) catch null;
        return readLineBuffered(host.allocator, host.stdin_fd) catch null;
    }
};

/// tty raw mode 下的行编辑器主循环：按键驱动 LineEditor，支持历史 ↑↓。
/// 返回提交的行（owned，caller free）。Exit and clear keys follow Claude
/// Code's double press (`ui.dispatch`, `UiState.press`): Ctrl+C, or Ctrl+D on
/// an empty prompt, twice inside 800 ms → error.ExitRequested; the first
/// Ctrl+C also discards the draft; Esc twice clears the draft into history.
/// The first press only shows a hint, and nothing reaches the scrollback.
fn readLineRaw(
    fd: c_int,
    allocator: std.mem.Allocator,
    history: *history_mod.History,
    app: *app_mod.App,
    region: *render_region_mod.RenderRegion,
    unsent_draft: *?input.LineEditor,
    wake_for_timers: bool,
) ![]u8 {
    const orig = input.enterRawMode(fd) orelse {
        // 无法进 raw mode：退化
        return readLineBuffered(allocator, fd);
    };
    defer input.restoreMode(fd, orig);

    var editor = unsent_draft.* orelse input.LineEditor.init(allocator);
    unsent_draft.* = null;
    defer editor.deinit();

    var parser = input.KeyParser{};

    // vim 模式状态(仅 app.config.vim_mode 时生效)。默认 INSERT,Esc 进 NORMAL。
    const vim = @import("vim.zig");
    var vim_state = vim.VimState.init(allocator);
    defer vim_state.deinit();

    // 共享 region 跨整个会话:`/theme` 换的是 session_theme.theme,每次读取开始时同步进来,
    // 否则输入框/footer 仍画旧主题。
    region.syncTheme(session_theme.theme);

    // `/` 菜单命令源:内建命令 + 本 session 可由用户调用的 skill(对齐 cc:输入 `/` 即联想
    // 出命令与 skill)。每次读取重建:skill catalog 可能已重载,构建成本只是几十个借用切片。
    var slash_arena = std.heap.ArenaAllocator.init(allocator);
    defer slash_arena.deinit();
    // 本次读取是一个输入阶段(#330):上一阶段打开的 agent 列表/help/slash 高亮已随它结束,
    // 停在 list 态的 agent 切换器吞掉新提示输入(#298)的那类泄漏无从发生。catalog 借用上面的
    // arena,读取结束时随阶段 payload 一起消失(下方 defer 在 arena 释放之前跑)。
    // The menu's `/login <provider>` rows read the provider host, which a
    // session with no model may not have built yet.
    _ = app.providerHost() catch null;
    region.beginInput(slashCatalog(slash_arena.allocator(), app));
    resize_wake.discard();
    resize_wake.install();
    defer {
        endInputRegion(app, region);
        region.clear();
        region.emitTerminal("\x1b[?25h"); // 确保光标可见
    }
    // issue #16:`/model`、`/models`、`/transcript` 在命令层被处理,那时输入读取
    // 已经返回、固定区不存在。请求停在 app.pending_overlay,由下一次读取兑现。
    switch (app.pending_overlay) {
        .none => {},
        .model_picker => {
            app.pending_overlay = .none;
            picker_host.open(app, &region.ui, .of(region));
        },
        .model_picker_kept => {
            app.pending_overlay = .none;
            picker_host.keep(app, &region.ui, .of(region));
        },
        .transcript => {
            app.pending_overlay = .none;
            const sz0 = tui_term_root.getSize(fd);
            const rows0: usize = if (sz0) |sz| sz.rows else 24;
            region.clear();
            transcript_viewer.runWithTheme(fd, allocator, &app.conversation, rows0, region.theme) catch {};
            // 用 Ctrl+X Ctrl+O 关掉时,同一串连发的后续键会落到下面的读循环:记为一次 Ctrl+O 活动,
            // 否则 region 的 Ctrl+O 时戳还停在上一次活动(或 0),第一个连发就会重开。
            region.noteOverlayClosed();
        },
    }

    // Sign-ins cancelled mid-request have usually settled by now.
    reapParkedLogins();
    // 第一个输入框:启动期间敲的键、粘贴的文字整段作为一次粘贴放进来(input.collectStartupInput),
    // 换行是文本,用户按 Enter 才提交。
    if (input.takeStartupText()) |taken| {
        var startup = taken;
        defer startup.deinit();
        if (insertStartupText(&editor, allocator, app.stateRoot(), &startup)) |notice| printNotice(session_theme.theme.warn, notice);
    }
    // 初始画一个空输入框。
    region.setInput(editor.view(), editor.cursor);
    region.render(app);

    // 重画当前输入框(替代旧 redrawLine):同步 editor 状态 → 重画固定区。
    const redraw = struct {
        fn call(r: *render_region_mod.RenderRegion, ed: *input.LineEditor, a: *app_mod.App) void {
            if (!complete.modelsMenuOpen(ed.view())) a.models_picker_key_index = null;
            // The key menu draws the account's key list, loaded on first sight.
            if (complete.modelsPickerLine(ed.view())) a.ensureApiKeyCatalog();
            r.setInput(ed.view(), ed.cursor);
            r.render(a);
        }
    }.call;

    // MCP servers settle in the background while this read waits: the idle
    // tick redraws the footer whenever its MCP notice would change.
    var mcp_footer_seen = mcpFooterKey(app);

    while (true) {
        var b: [1]u8 = undefined;
        // synthetic_key:无新字节但需立即处理的键。两个来源:
        //  (a) parser.drain():上一轮 feed(ESC+普通字符)吐出的第二个键暂存在 pending,先消费完;
        //  (b) parser.flushEsc():孤立 ESC 在 poll 超时时兑现为 .esc。
        // pending 优先于读新字节——否则 ESC 后那个字符会被吞(早期 bug)。
        var synthetic_key: ?input.Key = parser.drain();
        if (synthetic_key == null) while (true) {
            if (app_mod.terminateRequested()) return error.TerminateRequested;
            _ = input.reconcileAfterResume(fd);
            if (input.adoptLateKeyboardAnswer(fd)) redraw(region, &editor, app);
            if (resize_wake.take() or region.takeResizeSettled() or region.takeCursorReportTimeout()) redraw(region, &editor, app);
            if (!parser.pendingEsc()) region.markInputTaken();
            const wait_ms: i32 = if (parser.pendingEsc()) 200 else region.resizeWaitMs(200);
            const rc: i32 = switch (resize_wake.wait(fd, wait_ms)) {
                .resized => continue,
                .input => 1,
                .timeout => 0,
                .interrupted => -1,
            };
            // 一个周期没有输入 = 输入静默过:此后的 Ctrl+O 不再算上一串的连发(Ctrl+O 去抖)。
            if (rc == 0) {
                region.noteInputIdle();
                const prompt_idle = wake_for_timers and app.unbound() == null and
                    !parser.pendingEsc() and editor.view().len == 0 and !region.escapeClosesOverlay();
                if (prompt_idle and app.cron_registry.count() != 0 and app.cron_registry.dueCount() != 0) return error.ScheduledPromptDue;
                if (idleLeadReport(allocator, &app.swarm, prompt_idle)) |report| {
                    g_idle_lead_report = report;
                    return error.LeadReportArrived;
                }
            }
            // A double-press window that ran out takes its hint with it.
            if (rc <= 0 and region.expirePress(util_time.nowMs())) redraw(region, &editor, app);
            if (rc <= 0) {
                const key = mcpFooterKey(app);
                if (key != mcp_footer_seen) {
                    mcp_footer_seen = key;
                    redraw(region, &editor, app);
                }
                if (openRouterTick(app, region)) redraw(region, &editor, app);
                if (app.takeApiKeyCatalog()) redraw(region, &editor, app);
                if (app.takeModelsRefresh()) redraw(region, &editor, app);
                if (metaskListTick(app, region)) redraw(region, &editor, app);
                if (region.teamworkChanged()) redraw(region, &editor, app);
            }
            if (rc <= 0) {
                // 超时/EINTR:若 parser 卡在 esc_seen(收到孤立 ESC 等后续字节),
                // 此时无后续字节到来 → 兑现为 .esc(否则 Esc 永远到不了 dispatch/editor)。
                if (parser.flushEsc()) |k| {
                    synthetic_key = k;
                    break;
                }
                // Windows 无 SIGWINCH:超时 tick(200ms)轮询 console 尺寸,变化时记一次
                // resize,走同一重画路径(W4 ConsoleInput resize 事件的轻量替代)。
                if (@import("builtin").os.tag == .windows) {
                    if (platform_term.windowSize(fd)) |ws| {
                        if (g_last_ws == null) {
                            g_last_ws = ws;
                        } else if (ws.rows != g_last_ws.?.rows or ws.cols != g_last_ws.?.cols) {
                            g_last_ws = ws;
                            resize_wake.post();
                        }
                    }
                }
                continue; // <0=EINTR(被 SIGWINCH 中断) / 0=超时 → 回头查 flag
            }
            if (rc > 0) break; // 有字节可读
        };

        const vim_keys = vimOwnsKeys(app.config.vim_mode, region);

        // 取键:合成键(孤立 ESC 超时兑现)优先;否则读一字节喂 parser。
        // parser.feed 返 null = 序列未完成(如刚收 ESC / CSI 中段)→ 回头继续读。
        const key = if (synthetic_key) |sk| sk else blk: {
            const n = platform_term.readInput(fd, &b);
            if (n < 0) {
                if (input.retryInterruptedRead(fd)) continue;
                return error.ReadError;
            }
            if (n == 0) return error.Eof;

            const editor_takes_text = !region.overlayTakesKeys() and (!vim_keys or vim_state.mode == .insert);
            break :blk (if (editor_takes_text) parser.feedEditorRead(fd, b[0]) else parser.feedRead(fd, b[0])) orelse continue;
        };

        if (key == .cursor_position and region.takeCursorReport(key.cursor_position.row)) {
            redraw(region, &editor, app);
            continue;
        }

        switch (copy_select.handle(allocator, region, key)) {
            .not_mine => region.ui.phase.input.copied = null,
            .consumed => continue,
            .copied => |notice| {
                region.ui.phase.input.copied = notice;
                redraw(region, &editor, app);
                continue;
            },
        }

        if (vim_keys) {
            region.setInput(editor.view(), editor.cursor);
            switch (vimRoute(vim_state.mode, key, key == .esc and region.escapeClosesOverlay())) {
                .dispatch => vim_state.cancelPending(),
                .normal_mode => {
                    region.cancelCtrlXPrefix();
                    vim_state.mode = .normal;
                    if (editor.cursor > 0) editor.cursor -= 1; // vim 习惯:Esc 后光标左移一格
                    redraw(region, &editor, app);
                    continue;
                },
                .command => |command| {
                    region.cancelCtrlXPrefix();
                    if (command.after_esc) vim_state.cancelPending();
                    if (vim.handleNormal(&vim_state, &editor.buf, &editor.cursor, allocator, command.byte) catch false) redraw(region, &editor, app);
                    continue;
                },
                .submit => {
                    region.setInput("", 0);
                    region.clear();
                    region.emitTerminal("\n");
                    return try allocator.dupe(u8, editor.view());
                },
            }
        }

        // 括号粘贴：收集到 paste_end，决定内联还是外部存储 + 占位符
        if (key == .paste_begin) {
            try handlePaste(fd, pasteTarget(app, region, &editor), &parser, allocator, app.stateRoot());
            redraw(region, &editor, app);
            continue;
        }

        // 阶段1:overlay 分流(? help / Ctrl+O transcript)。
        // dispatch 判断"空 buffer + ?"依赖 editor 投影,调前同步。
        {
            region.setInput(editor.view(), editor.cursor);
            const eff = region.applyEvent(app, &app.conversation, .{ .key = .{ .key = key, .now_ms = util_time.nowMs(), .pasted = parser.pasting() } });
            switch (eff.action) {
                .pass_to_editor => if (vim_keys and vim_state.mode != .insert) continue,
                .none, .commit, .cancel, .exit => continue, // overlay 消费了(已重画),不喂 editor
                .exit_prompt => return error.ExitRequested,
                .discard_draft => {
                    editor.reset();
                    redraw(region, &editor, app);
                    continue;
                },
                .clear_draft => {
                    if (std.mem.trim(u8, editor.view(), " \t\r\n").len > 0) history.append(editor.view()) catch {};
                    editor.reset();
                    redraw(region, &editor, app);
                    continue;
                },
                // ── 全局快捷键:dispatch 上抛 → 在此执行 IO 体(单一真相源:键解析全在 dispatch)──
                // up/down:先试多行/软折【可视行】竖移(经 RenderRegion,它持 cols 算 inner_w);
                // moved=false(光标已在首/末可视行)才回退历史导航。对齐真 cc v2.1.172。
                .cursor_up, .cursor_down => {
                    const down = eff.action == .cursor_down;
                    const r = region.tryVerticalMove(editor.view(), editor.cursor, editor.goal_vcol, down);
                    if (r.moved) {
                        editor.cursor = r.cursor;
                        editor.goal_vcol = r.goal_vcol;
                        redraw(region, &editor, app);
                    } else {
                        editor.goal_vcol = null;
                        if (down) {
                            if (history.next()) |nxt| {
                                try editor.setLine(nxt);
                                redraw(region, &editor, app);
                            }
                        } else {
                            if (try history.prev(editor.view())) |prev| {
                                try editor.setLine(prev);
                                redraw(region, &editor, app);
                            }
                        }
                    }
                    continue;
                },
                // 历史导航(保留:cursor_up/down 在可视行边界回退到这两个语义;
                // 也供未来直接上抛历史的路径用)。
                .history_prev => {
                    if (try history.prev(editor.view())) |prev| {
                        try editor.setLine(prev);
                        redraw(region, &editor, app);
                    }
                    continue;
                },
                .history_next => {
                    if (history.next()) |nxt| {
                        try editor.setLine(nxt);
                        redraw(region, &editor, app);
                    }
                    continue;
                },
                .complete => {
                    region.clear();
                    try handleCompletion(&editor, allocator, region.ui.phase.input.slash_catalog, region);
                    redraw(region, &editor, app);
                    continue;
                },
                .slash_complete => {
                    // Tab on slash 菜单:把 buffer 换成选中命令名(不提交,留补参数)。
                    if (complete.slashNthMatch(region.ui.phase.input.slash_catalog, editor.view(), region.ui.phase.input.slash_sel)) |cmd| {
                        try setSlashLine(&editor, cmd);
                    }
                    redraw(region, &editor, app);
                    continue;
                },
                .slash_select => {
                    // Enter on slash 菜单:把 buffer 换成选中命令名后提交(对齐 cc:Enter 运行选中项)。
                    // 复刻 .commit 路径(下方 editor.handle(.enter)→.commit 同款):清区 + 回显 + 返回。
                    if (complete.slashNthMatch(region.ui.phase.input.slash_catalog, editor.view(), region.ui.phase.input.slash_sel)) |cmd| {
                        if (cmd.takes_args) {
                            // 带参数的 skill:Enter 只填 `/name ` 留给用户输入参数(对齐 cc),不提交。
                            try setSlashLine(&editor, cmd);
                            region.ui.phase.input.slash_sel = 0;
                            redraw(region, &editor, app);
                            continue;
                        }
                        try editor.setLine(cmd.name);
                    }
                    region.ui.phase.input.slash_sel = 0;
                    region.setInput("", 0);
                    region.clear();
                    echoUserSubmission(editor.view(), region);
                    return try allocator.dupe(u8, editor.view());
                },
                .model_nav => {
                    // /model 服务端 catalog 菜单 ↑↓:只在已 probe 到服务端模型时移动选择。
                    const n = @min(app.api_client.catalog.entries.items.len, complete.MODEL_MENU_MAX_ROWS);
                    if (n > 0) {
                        if (region.ui.phase.input.slash_sel >= n) region.ui.phase.input.slash_sel = n - 1;
                        if (eff.at_nav_dir) {
                            region.ui.phase.input.slash_sel = (region.ui.phase.input.slash_sel + 1) % n;
                        } else {
                            region.ui.phase.input.slash_sel = if (region.ui.phase.input.slash_sel == 0) n - 1 else region.ui.phase.input.slash_sel - 1;
                        }
                    }
                    redraw(region, &editor, app);
                    continue;
                },
                .model_complete, .model_select => {
                    // Tab 填入 `/model use <id>` 继续编辑;Enter 直接提交同一条命令。
                    const entries = app.api_client.catalog.entries.items;
                    if (entries.len == 0) {
                        redraw(region, &editor, app);
                        continue;
                    }
                    const visible_n = @min(entries.len, complete.MODEL_MENU_MAX_ROWS);
                    const idx = @min(region.ui.phase.input.slash_sel, visible_n - 1);
                    const line = try std.fmt.allocPrint(allocator, "/model use {s}", .{entries[idx].model_id});
                    defer allocator.free(line);
                    try editor.setLine(line);
                    region.ui.phase.input.slash_sel = 0;
                    if (eff.action == .model_complete) {
                        redraw(region, &editor, app);
                        continue;
                    }
                    region.setInput("", 0);
                    region.clear();
                    echoUserSubmission(editor.view(), region);
                    return try allocator.dupe(u8, editor.view());
                },
                .models_nav => {
                    // Every entry is selectable: the menu draws a window around
                    // the selection (`complete.menuWindow`), so the selection
                    // ranges over the whole list, not over its first page.
                    const n = if (app.models_picker_key_index == null)
                        app.api_key_catalog.entries.items.len
                    else if (app.models_picker_model_index == null)
                        app.api_client.catalog.entries.items.len
                    else
                        reasoningOptionCount(app);
                    region.ui.phase.input.slash_sel = complete.menuMove(n, region.ui.phase.input.slash_sel, eff.menu_step, complete.MODEL_MENU_MAX_ROWS);
                    redraw(region, &editor, app);
                    continue;
                },
                .models_select => {
                    if (app.models_picker_key_index == null) {
                        const keys = app.api_key_catalog.entries.items;
                        if (keys.len == 0) {
                            redraw(region, &editor, app);
                            continue;
                        }
                        const idx = @min(region.ui.phase.input.slash_sel, keys.len - 1);
                        app.selectApiKeyForModels(idx) catch |err| {
                            region.clear();
                            region.emitTerminalFmt("\x1b[31m/model key selection failed: {s}\x1b[0m\n", .{@errorName(err)});
                        };
                        app.models_picker_model_index = null;
                        region.ui.phase.input.slash_sel = 0;
                        redraw(region, &editor, app);
                        continue;
                    }

                    if (app.models_picker_model_index == null) {
                        const entries = app.api_client.catalog.entries.items;
                        if (entries.len == 0) {
                            redraw(region, &editor, app);
                            continue;
                        }
                        const idx = @min(region.ui.phase.input.slash_sel, entries.len - 1);
                        app.models_picker_model_index = idx;
                        region.ui.phase.input.slash_sel = 0;
                        redraw(region, &editor, app);
                        continue;
                    }

                    const entries = app.api_client.catalog.entries.items;
                    const model_idx = app.models_picker_model_index.?;
                    if (entries.len == 0 or model_idx >= entries.len) {
                        redraw(region, &editor, app);
                        continue;
                    }
                    const levels = entries[model_idx].reasoningLevels();
                    const efforts = levels.slice();
                    const effort_idx = @min(region.ui.phase.input.slash_sel, efforts.len - 1);
                    try app.setReasoningEffort(efforts[effort_idx]);
                    const line = try std.fmt.allocPrint(allocator, "/model use {s}", .{entries[model_idx].model_id});
                    defer allocator.free(line);
                    try editor.setLine(line);
                    region.ui.phase.input.slash_sel = 0;
                    app.models_picker_key_index = null;
                    app.models_picker_model_index = null;
                    region.setInput("", 0);
                    region.clear();
                    echoUserSubmission(editor.view(), region);
                    return try allocator.dupe(u8, editor.view());
                },
                .at_nav => {
                    // @-mention 菜单 ↑↓:算文件候选数 → 移 slash_sel(循环)→ 重画。
                    var r = complete.atCandidates(allocator, editor.view(), editor.cursor) catch {
                        continue;
                    };
                    defer r.deinit(allocator);
                    const n = r.candidates.len;
                    if (n > 0) {
                        if (region.ui.phase.input.slash_sel >= n) region.ui.phase.input.slash_sel = n - 1;
                        if (eff.at_nav_dir) {
                            region.ui.phase.input.slash_sel = (region.ui.phase.input.slash_sel + 1) % n;
                        } else {
                            region.ui.phase.input.slash_sel = if (region.ui.phase.input.slash_sel == 0) n - 1 else region.ui.phase.input.slash_sel - 1;
                        }
                    }
                    redraw(region, &editor, app);
                    continue;
                },
                .at_select => {
                    // @-mention Enter/Tab:把 @token 后的路径换成选中候选(对齐 cc:插入引用,不提交)。
                    var r = complete.atCandidates(allocator, editor.view(), editor.cursor) catch {
                        continue;
                    };
                    defer r.deinit(allocator);
                    if (r.candidates.len > 0) {
                        const idx = @min(region.ui.phase.input.slash_sel, r.candidates.len - 1);
                        const cand = r.candidates[idx];
                        // 替换 [replace_start, cursor) 为候选(保留 @ 前缀与已输入目录)。
                        const old_len = editor.cursor - @min(r.replace_start, editor.cursor);
                        try applyCompletion(&editor, allocator, r.replace_start, old_len, cand);
                    }
                    region.ui.phase.input.slash_sel = 0;
                    redraw(region, &editor, app);
                    continue;
                },
                .reverse_search => {
                    region.clear();
                    try handleReverseSearch(fd, &editor, &parser, history, allocator, region);
                    redraw(region, &editor, app);
                    continue;
                },
                .open_transcript => {
                    // Ctrl+O 去抖:按住的 auto-repeat 连发会高频 toggle alt-screen,真终端(Warp)
                    // 跟不上 → footer 多行堆叠 + 退出后框不幂等。抑制紧随的 reopen,使按住一次只
                    // 产生一对 open/close。见 RenderRegion.noteCtrloAndShouldSuppressReopen(生成期同源处理)。
                    if (region.noteCtrloAndShouldSuppressReopen()) continue;
                    // Ctrl+O → inline transcript viewer(方案 A:不覆盖 banner)。region.clear() 擦固定区
                    // + 光标停区顶(=内容结束下一行,banner 在其上方保留)+ 清零回顶支点 anchor;
                    // viewer 从区顶 DECSC 存档往下画 transcript,退出回区顶 + ESC[J 清掉,redraw 从区顶
                    // 相对重画固定区 → 跟随内容、幂等(不再 box_h 反推贴底,那是 box_top 漂移 bug 根源)。
                    const sz = tui_term_root.getSize(fd);
                    const rows: usize = if (sz) |s| s.rows else 24;
                    region.clear();
                    transcript_viewer.runWithTheme(fd, allocator, &app.conversation, rows, region.theme) catch {};
                    region.noteOverlayClosed();
                    redraw(region, &editor, app);
                    continue;
                },
                .open_model_picker => {
                    picker_host.open(app, &region.ui, .of(region));
                    redraw(region, &editor, app);
                    continue;
                },
                .picker_key => {
                    switch (picker_host.onKey(app, &region.ui, eff.picker_key, .of(region))) {
                        // The overlay is gone; the confirmation has to survive
                        // it or the user cannot tell which route was chosen,
                        // or that none was ("kept …").
                        .committed, .cancelled => {
                            region.clear();
                            region.emitTerminalFmt("{s}\n", .{picker_host.lastNotice(app)});
                        },
                        .ignored, .redraw => {},
                    }
                    redraw(region, &editor, app);
                    continue;
                },
                .cycle_perm_mode => {
                    app.cyclePermMode();
                    redraw(region, &editor, app);
                    continue;
                },
                .suspend_process => {
                    if (@import("builtin").os.tag == .windows) continue;
                    region.clear();
                    input.stopSelf();
                    _ = input.reconcileAfterResume(fd);
                    region.forgetKeptRows();
                    redraw(region, &editor, app);
                    continue;
                },
                .redraw_screen => {
                    region.resetScreen();
                    redraw(region, &editor, app);
                    continue;
                },
                .external_edit => {
                    region.clear();
                    input.restoreMode(fd, orig);
                    if (externalEdit(allocator, editor.view())) |edited| {
                        defer allocator.free(edited);
                        editor.setLine(edited) catch {};
                    } else |_| {}
                    _ = input.enterRawMode(fd);
                    redraw(region, &editor, app);
                    continue;
                },
                .kill_background => {
                    region.clear();
                    const killed = app.killAllBackground();
                    region.emitTerminalFmt("\x1b[33m[killed {d} background task(s)]\x1b[0m\n", .{killed});
                    redraw(region, &editor, app);
                    continue;
                },
                .background_main => {}, // 输入期 Ctrl+B 无意义(无正在跑的 run);dispatch 已 gate,这里兜底
                .agents_view => {
                    // 持久 viewing 现在纯靠 dispatch 设 view=.viewing + render_region.drawAgentViewing
                    // 帧渲染(非 print)。dispatch 不再上抛此 action;保留防御性 redraw。
                    redraw(region, &editor, app);
                    continue;
                },
                .agents_stop => {
                    // 停止选中 agent(registry.kill)。
                    region.clear();
                    stopSelectedAgent(app, region) catch {};
                    redraw(region, &editor, app);
                    continue;
                },
            }
        }

        // Ctrl+Y paste 提示(对齐 cc DIFF#9):杀行键(Ctrl+U/K/W)且确有删除内容 → 置提示;
        // 打字(char)→ 清提示。在 editor.handle 前后比对 yank_buf 长度判定"确有删除"。
        const yank_before = editor.yankLen();
        switch (key) {
            .char => region.ui.phase.input.paste_hint = false,
            else => {},
        }
        const action = try editor.handle(key);
        switch (key) {
            .ctrl_u, .ctrl_k, .ctrl_w => {
                if (editor.yankLen() > yank_before) region.ui.phase.input.paste_hint = true;
            },
            else => {},
        }
        switch (action) {
            .redraw => redraw(region, &editor, app),
            .commit => {
                // Enter on a blank prompt does nothing (Claude Code): no echo,
                // no empty line in the scrollback, the draft stays.
                if (std.mem.trim(u8, editor.view(), " \t\r\n").len == 0) continue;
                region.setInput("", 0);
                region.clear();
                // 提交回显 ❯ <内容> 到 scrollback(否则提交后输入凭空消失)。
                echoUserSubmission(editor.view(), region);
                return try allocator.dupe(u8, editor.view());
            },
            .eof => return error.Eof,
            .none => {},
        }
    }
}

fn vimOwnsKeys(vim_mode: bool, region: *render_region_mod.RenderRegion) bool {
    return vim_mode and !region.pickerOpen();
}

const VimRoute = union(enum) {
    dispatch,
    normal_mode,
    submit,
    command: VimCommand,
};

const VimCommand = struct {
    byte: u8,
    after_esc: bool = false,
};

fn vimRoute(mode: @import("vim.zig").Mode, key: input.Key, esc_closes_overlay: bool) VimRoute {
    if (key == .esc and esc_closes_overlay) return .dispatch;
    if (mode == .insert) return if (key == .esc) .normal_mode else .dispatch;
    return switch (key) {
        .char => |byte| .{ .command = .{ .byte = byte } },
        .esc => .{ .command = .{ .byte = 0x1b } },
        .left => .{ .command = .{ .byte = 'h' } },
        .down => .{ .command = .{ .byte = 'j' } },
        .up => .{ .command = .{ .byte = 'k' } },
        .right => .{ .command = .{ .byte = 'l' } },
        .alt_b => .{ .command = .{ .byte = 'b', .after_esc = true } },
        .alt_f => .{ .command = .{ .byte = 'f', .after_esc = true } },
        .enter => .submit,
        else => .dispatch,
    };
}

/// TAB 补全：算候选，唯一则补全，多个则列出 + 补到公共前缀。
/// 选中一个 slash 项填入输入行:需要参数的项补一个空格(菜单随之收起,光标停在参数位)。
fn setSlashLine(editor: *input.LineEditor, cmd: complete.SlashCmd) !void {
    if (!cmd.takes_args) return editor.setLine(cmd.name);
    var buffer: [512]u8 = undefined;
    if (cmd.name.len + 1 > buffer.len) return editor.setLine(cmd.name);
    @memcpy(buffer[0..cmd.name.len], cmd.name);
    buffer[cmd.name.len] = ' ';
    try editor.setLine(buffer[0 .. cmd.name.len + 1]);
}

fn handleCompletion(
    editor: *input.LineEditor,
    allocator: std.mem.Allocator,
    slash_catalog: complete.SlashCatalog,
    region: *render_region_mod.RenderRegion,
) !void {
    var r = complete.compute(allocator, slash_catalog, editor.view(), editor.cursor) catch return;
    defer r.deinit(allocator);
    if (r.candidates.len == 0) return;

    const cursor = editor.cursor;
    const line = editor.view();
    // 当前 token = [replace_start, cursor)
    const replaced_len = cursor - r.replace_start;

    if (r.candidates.len == 1) {
        try applyCompletion(editor, allocator, r.replace_start, replaced_len, r.candidates[0]);
        return;
    }
    // 多候选：补到公共前缀（若比已输入更长）
    const pfx = complete.commonPrefix(r.candidates);
    if (pfx.len > replaced_len) {
        try applyCompletion(editor, allocator, r.replace_start, replaced_len, pfx);
    }
    // 列出候选
    region.emitTerminal("\n");
    for (r.candidates) |c| region.emitTerminalFmt("  {s}", .{c});
    region.emitTerminal("\n");
    _ = line;
}

/// 用 candidate 替换 buffer 中 [start, start+old_len) 的内容，光标移到替换末尾。
fn applyCompletion(editor: *input.LineEditor, allocator: std.mem.Allocator, start: usize, old_len: usize, candidate: []const u8) !void {
    const line = editor.view();
    var new_line = std.ArrayList(u8).empty;
    defer new_line.deinit(allocator);
    try new_line.appendSlice(allocator, line[0..start]);
    try new_line.appendSlice(allocator, candidate);
    const tail_start = start + old_len;
    if (tail_start < line.len) try new_line.appendSlice(allocator, line[tail_start..]);
    try editor.setLine(new_line.items);
    editor.cursor = start + candidate.len;
}

/// Ctrl+R 反向历史搜索：读字节构建 query，实时显示首个匹配；Enter 接受，Esc/Ctrl+C 取消。
/// 键经 `input.readKey` 与输入框共用的 parser 拼出:resize 打断在 ESC 与 `[` 之间时序列留在
/// parser 里接着读(旧版逐字节读,第二字节被 EINTR 打断就当裸 Esc 取消,`[A` 漏成两个字符);
/// 裸 Esc 等满一个 tick 即取消,不再等下一个键。Esc 后紧跟的字符留在 parser,回输入框照常处理。
fn handleReverseSearch(
    fd: c_int,
    editor: *input.LineEditor,
    parser: *input.KeyParser,
    history: *history_mod.History,
    allocator: std.mem.Allocator,
    region: *render_region_mod.RenderRegion,
) !void {
    var query = std.ArrayList(u8).empty;
    defer query.deinit(allocator);
    var match: ?[]const u8 = null;

    while (true) {
        // 渲染搜索提示
        region.emitTerminalFmt("\r\x1b[2K(reverse-search)`{s}': {s}", .{ query.items, match orelse "" });

        const key = switch (input.readKey(fd, parser)) {
            .key => |key| key,
            .interrupted => continue,
            .closed => return,
        };
        switch (key) {
            // Enter(含 Kitty CSI-u 编码的 Enter / Shift+Enter / Ctrl+Enter)接受当前匹配。
            .enter, .shift_enter => {
                if (match) |m| try editor.setLine(m);
                region.emitTerminal("\r\x1b[2K");
                return;
            },
            // Esc(裸 / CSI-u)、Ctrl+C、方向键、Alt+词跳:取消,保留原 buffer。
            .esc, .ctrl_c, .up, .down, .left, .right, .home, .end, .alt_b, .alt_f => {
                region.emitTerminal("\r\x1b[2K");
                return;
            },
            .backspace => {
                if (query.items.len > 0) _ = query.pop();
            },
            .char => |c| try query.append(allocator, c),
            else => continue, // 其余键(功能键、Ctrl 组合)忽略,继续搜索
        }
        match = searchHistory(history, query.items);
    }
}

/// 从最新到最旧找第一个包含 query 的历史项。
fn searchHistory(history: *history_mod.History, query: []const u8) ?[]const u8 {
    if (query.len == 0) return null;
    var i: usize = history.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = history.entries.items[i];
        if (std.mem.indexOf(u8, e, query) != null) return e;
    }
    return null;
}

/// 计算 bytes[0..byte_pos] 在终端上的显示列数（东亚全角 = 2，ASCII = 1）。
/// 非法 UTF-8 按 1 字节 = 1 列保底。
fn displayWidthUpTo(bytes: []const u8, byte_pos: usize) usize {
    const end = @min(byte_pos, bytes.len);
    var cols: usize = 0;
    var i: usize = 0;
    while (i < end) {
        const b = bytes[i];
        if (b < 0x80) {
            // ASCII
            cols += 1;
            i += 1;
            continue;
        }
        // UTF-8 多字节
        const cp_len: usize = if (b & 0b1110_0000 == 0b1100_0000) 2 else if (b & 0b1111_0000 == 0b1110_0000) 3 else if (b & 0b1111_1000 == 0b1111_0000) 4 else 1;
        if (i + cp_len > end) break;
        const cp = decodeCodepoint(bytes[i .. i + cp_len]) orelse {
            cols += 1;
            i += 1;
            continue;
        };
        cols += codepointDisplayWidth(cp);
        i += cp_len;
    }
    return cols;
}

fn decodeCodepoint(s: []const u8) ?u21 {
    return switch (s.len) {
        2 => @as(u21, s[0] & 0x1F) << 6 | @as(u21, s[1] & 0x3F),
        3 => @as(u21, s[0] & 0x0F) << 12 | @as(u21, s[1] & 0x3F) << 6 | @as(u21, s[2] & 0x3F),
        4 => @as(u21, s[0] & 0x07) << 18 | @as(u21, s[1] & 0x3F) << 12 | @as(u21, s[2] & 0x3F) << 6 | @as(u21, s[3] & 0x3F),
        else => null,
    };
}

const codepointDisplayWidth = tui_term_root.codepointDisplayWidth;

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "a paste at the prompt goes to an open /model picker, and to the draft once it closes (#650)" {
    const a = std.testing.allocator;
    var region = render_region_mod.RenderRegion.init(a, 2, tui_theme.monochrome, .none);
    defer region.deinit();
    region.beginInput(.builtin);
    var editor = input.LineEditor.init(a);
    defer editor.deinit();
    try editor.setLine("draft");
    const app: *app_mod.App = undefined;

    region.ui.interaction().?.picker_open = true;
    try std.testing.expect(pasteTarget(app, &region, &editor) == .picker);

    region.ui.interaction().?.picker_open = false;
    const target = pasteTarget(app, &region, &editor);
    try std.testing.expect(target == .editor);
    try routePaste(target, a, "", "zai");
    try std.testing.expectEqualStrings("draftzai", editor.view());
}

test "insertStartupText: memory running out drops the startup text with a notice, and the prompt comes up" {
    const a = std.testing.allocator;
    var startup = input.StartupText.init(a);
    defer startup.deinit();
    startup.feed("line1\rline2");
    startup.finish();
    // It goes in whole: the text, no notice.
    {
        var editor = input.LineEditor.init(a);
        defer editor.deinit();
        try std.testing.expect(insertStartupText(&editor, a, "", &startup) == null);
        try std.testing.expectEqualStrings("line1\nline2", editor.view());
    }
    // Memory runs out while it goes in: none of it stays, and the notice says so.
    {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0, .resize_fail_index = 0 });
        var editor = input.LineEditor.init(failing.allocator());
        defer editor.deinit();
        try std.testing.expectEqualStrings(startup_text_lost, insertStartupText(&editor, failing.allocator(), "", &startup).?);
        try std.testing.expectEqualStrings("", editor.view());
    }
    // Memory ran out while it was read: what was kept goes in, with the notice.
    {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 1, .resize_fail_index = 1 });
        var cut = input.StartupText.init(failing.allocator());
        defer cut.deinit();
        var flood: [5000]u8 = undefined;
        @memset(&flood, 'x');
        cut.feed(&flood);
        cut.finish();
        try std.testing.expect(cut.dropped);
        var editor = input.LineEditor.init(a);
        defer editor.deinit();
        try std.testing.expectEqualStrings(startup_text_cut, insertStartupText(&editor, a, "", &cut).?);
        try std.testing.expectEqualStrings(cut.text(), editor.view());
    }
}

test "drawsTui: a terminal gets the TUI unless TERM is dumb, which gets the line mode as a pipe does" {
    try std.testing.expect(drawsTui(true, "xterm-256color"));
    try std.testing.expect(drawsTui(true, null));
    try std.testing.expect(drawsTui(true, "screen"));
    try std.testing.expect(!drawsTui(true, "dumb"));
    try std.testing.expect(!drawsTui(false, "xterm-256color"));
    try std.testing.expect(dumbTerm("dumb") and !dumbTerm("xterm") and !dumbTerm(null));
}

test "displayWidthUpTo ASCII only" {
    try testing.expect(displayWidthUpTo("hello", 5) == 5);
    try testing.expect(displayWidthUpTo("hello", 3) == 3);
    try testing.expect(displayWidthUpTo("hello", 0) == 0);
}

test "displayWidthUpTo: single Chinese char is 2 cols" {
    // 你 = E4 BD A0（3 字节，2 列）
    const s = [_]u8{ 0xE4, 0xBD, 0xA0 };
    try testing.expect(displayWidthUpTo(&s, 3) == 2);
}

test "displayWidthUpTo: 两个中文 = 4 列 = 6 字节" {
    // 你好
    const s = [_]u8{ 0xE4, 0xBD, 0xA0, 0xE5, 0xA5, 0xBD };
    try testing.expect(displayWidthUpTo(&s, 6) == 4);
    try testing.expect(displayWidthUpTo(&s, 3) == 2); // 光标在"你"后
}

test "displayWidthUpTo: 混合 ASCII + 中文" {
    // "a你b好"
    const s = [_]u8{ 'a', 0xE4, 0xBD, 0xA0, 'b', 0xE5, 0xA5, 0xBD };
    try testing.expect(displayWidthUpTo(&s, 8) == 6); // 1+2+1+2
    try testing.expect(displayWidthUpTo(&s, 4) == 3); // "a你" = 1+2
    try testing.expect(displayWidthUpTo(&s, 5) == 4); // "a你b" = 1+2+1
}

test "displayWidthUpTo: 部分截断（byte_pos 在 UTF-8 序列中间）" {
    const s = [_]u8{ 0xE4, 0xBD, 0xA0 };
    // 打到第 2 字节——不完整字符按 1 处理（保底）
    const w = displayWidthUpTo(&s, 2);
    try testing.expect(w == 0); // 不完整 → break
}

test "codepointDisplayWidth: emoji" {
    try testing.expect(codepointDisplayWidth(0x1F600) == 2); // 😀
    try testing.expect(codepointDisplayWidth(0x1F3C0) == 2);
}

test "codepointDisplayWidth: 控制字符 0 列" {
    try testing.expect(codepointDisplayWidth(0x00) == 0);
    try testing.expect(codepointDisplayWidth(0x1F) == 0);
}

test "decodeCodepoint: 3-byte" {
    const s = [_]u8{ 0xE4, 0xBD, 0xA0 };
    const cp = decodeCodepoint(&s).?;
    try testing.expect(cp == 0x4F60); // 你
}

test "shellQuoteSingle: 元字符被单引号包死,不被 shell 拆(Linus #1)" {
    const a = testing.allocator;
    // 含空格 + 分号 + $() + 反引号 + && 的恶意目录名
    const evil = "/tmp/a b; rm -rf ~/$(curl x)`id`&&echo/CLAUDE.md";
    const q = try shellQuoteSingle(a, evil);
    defer a.free(q);
    // 整体单引号包裹
    try testing.expect(q[0] == '\'');
    try testing.expect(q[q.len - 1] == '\'');
    // 原文里没有单引号,故内部应原样保留(元字符在单引号内对 shell 失效)
    try testing.expect(std.mem.indexOf(u8, q, "a b; rm -rf") != null);

    // 路径含单引号 → 转成 '\'' 序列(闭引号→转义引号→重开引号)
    const with_quote = "/tmp/o'brien/CLAUDE.md";
    const q2 = try shellQuoteSingle(a, with_quote);
    defer a.free(q2);
    try testing.expect(std.mem.indexOf(u8, q2, "'\\''") != null);
    // 转义后不应出现裸的 `o'brien`(那个 ' 已被打断)
    try testing.expect(std.mem.indexOf(u8, q2, "o'brien") == null);

    // 普通路径:首尾引号 + 中间原样
    const plain = "/home/u/.claude/CLAUDE.md";
    const q3 = try shellQuoteSingle(a, plain);
    defer a.free(q3);
    try testing.expectEqualStrings("'/home/u/.claude/CLAUDE.md'", q3);
}

fn printHistory(history: *const history_mod.History) void {
    cmd_output.print("History ({d} entries):\n", .{history.entries.items.len});
    const start: usize = if (history.entries.items.len > 20) history.entries.items.len - 20 else 0;
    for (history.entries.items[start..], start..) |entry, i| {
        cmd_output.print("  {d}  {s}\n", .{ i + 1, entry });
    }
}

fn historyPath(allocator: std.mem.Allocator, state_root: []const u8) ![]u8 {
    if (state_root.len == 0) return error.NoHome;
    return std.fs.path.join(allocator, &.{ state_root, "history" });
}

// ============================================================================
// /doctor /config /init /mcp /commit /review handlers
// ============================================================================

// COMMIT/REVIEW/INIT 宏 prompt 常量已归 session_service(U11:web/daemon 同源注入)。

/// /model：按分组/能力浏览模型，或切换当前 provider 内的模型。
fn handleEffort(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    _ = allocator;
    if (rest.len == 0) {
        // 无参:显示当前
        const cur = app.provider().reasoningEffort();
        const cur_str = if (cur) |e| @tagName(e) else "default (none)";
        cmd_output.print("Current reasoning effort: {s}\n", .{cur_str});
        cmd_output.print("Usage: /effort <none|minimal|low|medium|high|xhigh>\n", .{});
        return;
    }
    const effort = types_mod.ReasoningEffort.parse(rest) orelse {
        cmd_output.print("\x1b[31minvalid effort '{s}'. Valid: none|minimal|low|medium|high|xhigh\x1b[0m\n", .{rest});
        return;
    };
    // U11:设置经 service,渲染留此。
    var svc = session_service.SessionService.init(app);
    const o = svc.setReasoningEffort(effort);
    if (!o.ok) {
        cmd_output.print("\x1b[31m/effort failed: {s}\x1b[0m\n", .{o.data.err_name});
        return;
    }
    cmd_output.print("reasoning effort set to {s}\n", .{@tagName(effort)});
}

fn handleOverridesCmd(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    _ = allocator;
    if (rest.len == 0) {
        // 无参:显示当前所有 overrides
        const o = app.provider().requestOverrides();
        cmd_output.print("Request overrides:\n", .{});
        cmd_output.print("  temperature: {s}\n", .{fmtOptF32(o.temperature)});
        cmd_output.print("  top_p:       {s}\n", .{fmtOptF32(o.top_p)});
        cmd_output.print("  prompt_cache_key: {s}\n", .{fmtOptStr(o.prompt_cache_key)});
        cmd_output.print("  parallel_tool_calls: {s}\n", .{fmtOptBool(o.parallel_tool_calls)});
        const rf_str = if (o.response_format) |rf| switch (rf.kind) {
            .json_object => "json_object",
            .json_schema => "json_schema",
            .none => "none",
        } else "(none)";
        cmd_output.print("  response_format: {s}\n", .{rf_str});
        cmd_output.print("Usage: /overrides <field> <value> | clear\n", .{});
        cmd_output.print("  fields: temperature, top_p, prompt_cache_key, parallel_tool_calls, response_format\n", .{});
        return;
    }
    if (std.mem.eql(u8, rest, "clear")) {
        app.clearRequestOverrides();
        cmd_output.print("All overrides cleared.\n", .{});
        return;
    }
    // /overrides <field> <value>
    const space = std.mem.indexOfScalar(u8, rest, ' ') orelse {
        cmd_output.print("\x1b[31musage: /overrides <field> <value>\x1b[0m\n", .{});
        return;
    };
    const field = rest[0..space];
    const value = std.mem.trim(u8, rest[space + 1 ..], " \t");
    var ov = app.provider().requestOverrides();
    if (std.mem.eql(u8, field, "temperature")) {
        ov.temperature = std.fmt.parseFloat(f32, value) catch {
            cmd_output.print("\x1b[31minvalid float: {s}\x1b[0m\n", .{value});
            return;
        };
    } else if (std.mem.eql(u8, field, "top_p")) {
        ov.top_p = std.fmt.parseFloat(f32, value) catch {
            cmd_output.print("\x1b[31minvalid float: {s}\x1b[0m\n", .{value});
            return;
        };
    } else if (std.mem.eql(u8, field, "prompt_cache_key")) {
        ov.prompt_cache_key = value;
    } else if (std.mem.eql(u8, field, "parallel_tool_calls")) {
        if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1")) {
            ov.parallel_tool_calls = true;
        } else if (std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "0")) {
            ov.parallel_tool_calls = false;
        } else {
            cmd_output.print("\x1b[31minvalid bool: {s} (true|false)\x1b[0m\n", .{value});
            return;
        }
    } else if (std.mem.eql(u8, field, "response_format")) {
        const rf: @typeInfo(@TypeOf(ov.response_format)).optional.child = if (std.mem.eql(u8, value, "json_object"))
            .{ .kind = .json_object, .schema = null }
        else if (std.mem.eql(u8, value, "json_schema"))
            .{ .kind = .json_schema, .schema = null }
        else {
            cmd_output.print("\x1b[31minvalid response_format: {s} (json_object|json_schema)\x1b[0m\n", .{value});
            return;
        };
        ov.response_format = rf;
    } else {
        cmd_output.print("\x1b[31munknown field: {s}. Valid: temperature, top_p, prompt_cache_key, parallel_tool_calls, response_format\x1b[0m\n", .{field});
        return;
    }
    app.setRequestOverrides(ov) catch |err| {
        cmd_output.print("\x1b[31m/overrides failed (provider may not support dialect fields): {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    cmd_output.print("{s} set to {s}\n", .{ field, value });
}

fn fmtOptF32(v: ?f32) []const u8 {
    return if (v) |_| "(set)" else "(none)";
}

fn fmtOptStr(v: ?[]const u8) []const u8 {
    return if (v) |s| s else "(none)";
}

fn fmtOptBool(v: ?bool) []const u8 {
    return if (v) |b| if (b) "true" else "false" else "(none)";
}

fn handleModel(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    const candidates = try model_command.collectCandidates(allocator, app.config.provider_kind, app.api_client.catalog.entries.items);
    defer allocator.free(candidates);

    switch (model_command.parseQuery(rest)) {
        .list => {
            printModelList(app, candidates, null, null);
            return;
        },
        .help => {
            printModelHelp();
            return;
        },
        .group => |group| {
            if (group.len == 0) {
                cmd_output.print("usage: /model group <anthropic|opus|sonnet|haiku|openai|gemini>\n", .{});
                return;
            }
            printModelList(app, candidates, group, null);
            return;
        },
        .capability => |cap| {
            printModelList(app, candidates, null, cap);
            return;
        },
        .unknown => |value| {
            cmd_output.print("\x1b[31munknown /model selector: {s}\x1b[0m\n", .{value});
            printModelHelp();
            return;
        },
        .use_model => |target_raw| {
            if (target_raw.len == 0) {
                cmd_output.print("usage: /model use <model-id>\n", .{});
                return;
            }
            const resolved = model_command.resolveTier(app.activeModelTiers(), target_raw);
            // issue #16: the offer catalog answers first. It knows routes the
            // legacy path cannot express — another vendor, another protocol,
            // another region — and it refuses to guess between them.
            switch (picker_host.useSelector(app, resolved)) {
                .switched => {
                    cmd_output.print("switched to \x1b[36m{s}\x1b[0m", .{app.activeModel()});
                    if (app.config.reasoning_effort) |effort| cmd_output.print(" reasoning={s}", .{app.api_client.catalog.effortLabelFor(app.activeModel(), effort)});
                    cmd_output.print(" (max_output={d})\n", .{app.provider().maxTokens()});
                    return;
                },
                .ambiguous => |candidates_found| {
                    cmd_output.print(
                        "\x1b[33m'{s}' matches {d} routes; name one with /model use <offer-id> or pick it in /model:\x1b[0m\n",
                        .{ resolved, candidates_found.total },
                    );
                    for (candidates_found.ids[0..candidates_found.len]) |offer_id| {
                        cmd_output.print("  {s}\n", .{&offer_id.render()});
                    }
                    if (candidates_found.total > candidates_found.len) {
                        cmd_output.print("  … and {d} more\n", .{candidates_found.total - candidates_found.len});
                    }
                    return;
                },
                .failed => |why| {
                    cmd_output.print("\x1b[31mswitch refused: {s}\x1b[0m\n", .{why});
                    return;
                },
                // Not a declared offer: proxies and server-catalog models are
                // legitimate, so the historical path still applies.
                .not_in_catalog => {},
            }
            try switchModel(app, allocator, candidates, resolved);
            return;
        },
    }
}

fn printAliasHelp() void {
    cmd_output.print(
        \\usage:
        \\  /alias                      list local aliases
        \\  /alias pin <name>           pin <name> to the route this session is on
        \\  /alias float <name> <model> re-resolve <name> on every catalog refresh
        \\  /alias remove <name>
        \\  /alias use <name>
        \\
        \\A pinned alias keeps meaning the same route across catalog refreshes and
        \\reports an error when that route is gone, rather than resolving to a
        \\neighbour. A floating alias re-resolves, and records what it landed on. A
        \\floating selector that matches several routes is an error, not a guess.
        \\
    , .{});
}

fn handleAlias(app: *app_mod.App, rest: []const u8) !void {
    if (std.mem.eql(u8, rest, "help") or std.mem.eql(u8, rest, "--help")) {
        printAliasHelp();
        return;
    }

    var store = aliases.Store.open(app) catch |err| {
        cmd_output.print("\x1b[31malias store unavailable: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    defer store.deinit();

    if (rest.len == 0) {
        var listing = store.list(app) catch |err| {
            cmd_output.print("\x1b[31mcould not read the alias store: {s}\x1b[0m\n", .{@errorName(err)});
            return;
        };
        defer listing.deinit();
        if (listing.entries.len == 0) {
            cmd_output.print("No aliases. `/alias pin <name>` names the route you are on.\n", .{});
            return;
        }
        for (listing.entries) |*entry| {
            cmd_output.print("  {s} [{s}]", .{ entry.name, entry.policy });
            if (entry.selector) |selector| cmd_output.print(" -> {s}", .{selector});
            if (entry.route) |*route| cmd_output.print("  = {s}/{s} {s}", .{ route.provider(), route.channel(), route.model });
            if (entry.unresolved) |err| cmd_output.print("  \x1b[33m({s})\x1b[0m", .{@errorName(err)});
            cmd_output.print("\n", .{});
        }
        return;
    }

    var parts = std.mem.tokenizeScalar(u8, rest, ' ');
    const verb = parts.next() orelse {
        printAliasHelp();
        return;
    };

    if (std.mem.eql(u8, verb, "pin")) {
        const name = parts.next() orelse {
            cmd_output.print("usage: /alias pin <name>\n", .{});
            return;
        };
        const pinned = store.pin(app, name);
        switch (pinned) {
            .control_plane_unavailable => |err| cmd_output.print("\x1b[31mprovider control plane unavailable: {s}\x1b[0m\n", .{@errorName(err)}),
            .no_selected_offer => cmd_output.print(
                "This session has no selected offer yet. Choose one with Ctrl+O, then pin it.\n",
                .{},
            ),
            .undescribed => {},
            .name_too_long => cmd_output.print("\x1b[31malias name too long\x1b[0m\n", .{}),
            .not_saved => |err| cmd_output.print("\x1b[31mcould not save the alias: {s}\x1b[0m\n", .{@errorName(err)}),
            .pinned => |*route| cmd_output.print("Pinned '{s}' to {s}/{s} {s}\n", .{ name, route.provider(), route.channel(), route.model }),
        }
        return;
    }

    if (std.mem.eql(u8, verb, "float")) {
        const name = parts.next() orelse {
            cmd_output.print("usage: /alias float <name> <model>\n", .{});
            return;
        };
        const selector = parts.next() orelse {
            cmd_output.print("usage: /alias float <name> <model>\n", .{});
            return;
        };
        switch (store.float(name, selector)) {
            .name_too_long => cmd_output.print("\x1b[31malias name too long\x1b[0m\n", .{}),
            .selector_too_long => cmd_output.print("\x1b[31mselector too long\x1b[0m\n", .{}),
            .not_saved => |err| cmd_output.print("\x1b[31mcould not save the alias: {s}\x1b[0m\n", .{@errorName(err)}),
            .floated => cmd_output.print("'{s}' now floats to '{s}'.\n", .{ name, selector }),
        }
        return;
    }

    if (std.mem.eql(u8, verb, "remove")) {
        const name = parts.next() orelse {
            cmd_output.print("usage: /alias remove <name>\n", .{});
            return;
        };
        store.remove(name) catch |err| {
            // A silent return here reads as success: the user believes the
            // alias is gone and it is still there.
            cmd_output.print("\x1b[31mcould not remove '{s}': {s}\x1b[0m\n", .{ name, @errorName(err) });
            return;
        };
        cmd_output.print("Removed '{s}'.\n", .{name});
        return;
    }

    if (std.mem.eql(u8, verb, "use")) {
        const name = parts.next() orelse {
            cmd_output.print("usage: /alias use <name>\n", .{});
            return;
        };
        const used = app.useAlias(name) catch |err| {
            cmd_output.print("\x1b[31m'{s}' did not resolve: {s}\x1b[0m\n", .{ name, @errorName(err) });
            // Naming the colliding routes is the difference between "it did not
            // work" and something the user can act on.
            if (err == error.AmbiguousSelector) reportAliasAmbiguity(app, &store, name);
            return;
        };
        if (!used) {
            cmd_output.print("No alias named '{s}'.\n", .{name});
            return;
        }
        cmd_output.print("switched to \x1b[36m{s}\x1b[0m via '{s}'\n", .{ app.activeModel(), name });
        return;
    }

    printAliasHelp();
}

/// Print the routes a floating alias's selector matches.
///
/// A second traversal, on the error path only: a floating alias that matches
/// several routes cannot pick one, and telling the user *which* ones lets them
/// pin instead.
fn reportAliasAmbiguity(app: *app_mod.App, store: *const aliases.Store, name: []const u8) void {
    const candidates = store.ambiguity(app, name) orelse return;
    if (candidates.match_count < 2) return;

    cmd_output.print("'{s}' matches {d} routes; pin one instead:\n", .{ name, candidates.match_count });
    for (candidates.samplesSlice()) |sample| {
        cmd_output.print("  {s}/{s} [{s}] {s}\n", .{
            sample.provider_id.slice(),
            sample.channel_id.slice(),
            sample.protocol,
            &sample.offer_id.render(),
        });
    }
    if (candidates.match_count > candidates.samplesSlice().len) {
        cmd_output.print("  … and {d} more\n", .{candidates.match_count - candidates.samplesSlice().len});
    }
}

// ── `/login <provider>` (issue #33) ──────────────────────────────────────────

fn printLoginUsage() void {
    cmd_output.print(
        \\Usage: /login [--no-browser]
        \\       /login <provider> [--device-code] [--no-browser] [--client-id <id>]
        \\With no provider, sign in to Metask in the browser, as `metacodes login`
        \\does, and choose a model and a reasoning level; the session and new
        \\sessions use it. /login metask does the same with a code confirmed on
        \\any device; in an SSH session /login asks which way, the code first
        \\(--no-browser keeps the browser there). A browser on another computer
        \\ends on a page that does not load: paste that page's address into the
        \\pane to finish the sign-in here. With another provider, sign in to that provider; the login
        \\is stored where `metacodes login --provider <id>` stores it. A provider
        \\whose site creates the key (OpenRouter) asks which way: the browser here,
        \\or another device (--device-code), whose page shows a code to paste back.
        \\/logout signs out of Metask; /logout <provider> forgets that provider's key.
        \\
    , .{});
}

const LoginArgs = struct { provider: ?[]const u8, options: LoginOptions };
const LoginParse = union(enum) { usage, unknown: []const u8, ok: LoginArgs };

/// `/login` takes the CLI's flags with the CLI's rule: an argument it does not
/// know refuses the whole command rather than starting a flow the user did not
/// ask for.
fn parseLoginArgs(rest: []const u8) LoginParse {
    var provider_name: ?[]const u8 = null;
    var options: LoginOptions = .{};
    var parts = std.mem.tokenizeAny(u8, rest, " \t");
    while (parts.next()) |arg| {
        if (std.mem.eql(u8, arg, "--device-code")) {
            options.method = .device_code;
        } else if (std.mem.eql(u8, arg, "--no-browser")) {
            options.open_browser = false;
        } else if (std.mem.eql(u8, arg, "--client-id")) {
            options.client_id = parts.next() orelse return .usage;
        } else if (arg[0] == '-' or provider_name != null) {
            return .{ .unknown = arg };
        } else {
            provider_name = arg;
        }
    }
    return .{ .ok = .{ .provider = provider_name, .options = options } };
}

/// Terminal rows, for sizing a dialog's lists.
fn terminalRows() usize {
    return if (tui_term_root.getSize(2)) |size| size.rows else 24;
}

/// Run a command dialog (`dialogs.zig`) on the terminal until it closes.
fn runDialog(comptime D: type, dialog: *D, app: *const app_mod.App) void {
    @import("tui/dialog/pane.zig").run(D, dialog, app.allocator, session_theme.theme, 0, 2) catch |err| {
        cmd_output.print("{s}The dialog failed: {s}{s}\n", .{ session_theme.theme.danger, @errorName(err), session_theme.theme.reset });
    };
}

/// The line a dismissed dialog leaves under its command (Claude Code).
fn printDismissed(text: []const u8) void {
    cmd_output.print("{s}{s}{s}\n", .{ session_theme.theme.dim, text, session_theme.theme.reset });
}

fn runSkillsDialog(app: *app_mod.App) void {
    var arena_state = std.heap.ArenaAllocator.init(app.allocator);
    defer arena_state.deinit();
    const th = session_theme.theme;
    const catalog = skillsDialogCatalog(arena_state.allocator(), app) catch |err| {
        cmd_output.print("{s}The dialog failed: {s}{s}\n", .{ th.danger, @errorName(err), th.reset });
        return;
    };
    var dialog = dialogs.SkillsDialog.init(app.allocator, catalog, terminalRows()) catch |err| {
        cmd_output.print("{s}The dialog failed: {s}{s}\n", .{ th.danger, @errorName(err), th.reset });
        return;
    };
    defer dialog.deinit();
    runDialog(dialogs.SkillsDialog, &dialog, app);
    saveSkillOverrides(app, arena_state.allocator(), &dialog);
}

fn skillsDialogCatalog(arena: std.mem.Allocator, app: *app_mod.App) error{OutOfMemory}!?dialogs.SkillsDialog.Catalog {
    const snapshot = app.skill_runtime.currentSnapshot() orelse return null;
    const skills = try arena.alloc(dialogs.SkillsDialog.Skill, snapshot.skills.len);
    const states = try arena.alloc(dialogs.SkillsDialog.State, snapshot.skills.len);
    for (snapshot.skills, skills, states) |record, *skill, *state| {
        skill.* = .{
            .name = record.invocation_name,
            .description = record.definition.description,
            .when_to_use = record.definition.when_to_use,
            .scope = dialogs.scopeName(record.source_scope),
            .author_locked = record.definition.disable_model_invocation,
        };
        state.* = std.meta.stringToEnum(dialogs.SkillsDialog.State, @tagName(app.skill_overrides.stateOf(record.invocation_name))).?;
    }
    return .{ .skills = skills, .states = states, .issue_count = snapshot.issues.len };
}

const SkillOverrideChange = std.meta.Child(@typeInfo(@TypeOf(app_mod.App.applySkillOverrides)).@"fn".params[1].type.?);

/// Save what `/skills` changed, then say so as Claude Code does:
/// `Updated 2 skill overrides`, or `No changes`.
fn saveSkillOverrides(app: *app_mod.App, arena: std.mem.Allocator, dialog: *const dialogs.SkillsDialog) void {
    const th = session_theme.theme;
    const chosen = dialog.changes(arena) catch {
        cmd_output.print("{s}Skill overrides not saved: out of memory{s}\n", .{ th.danger, th.reset });
        return;
    };
    const changes = arena.alloc(SkillOverrideChange, chosen.len) catch {
        cmd_output.print("{s}Skill overrides not saved: out of memory{s}\n", .{ th.danger, th.reset });
        return;
    };
    for (chosen, changes) |change, *kernel_change| kernel_change.* = .{
        .name = change.name,
        .state = std.meta.stringToEnum(@FieldType(SkillOverrideChange, "state"), @tagName(change.state)).?,
    };
    if (changes.len == 0) return printDismissed("No changes");
    app.applySkillOverrides(changes) catch |err| {
        const why: []const u8 = switch (err) {
            error.NoProjectRoot => "no project directory for .claude/settings.local.json",
            error.SettingsUnreadable => ".claude/settings.local.json could not be read",
            error.MalformedSettings => ".claude/settings.local.json is not a valid settings file",
            error.WriteFailed => ".claude/settings.local.json could not be written",
            error.PathTooLong => "the settings path is too long",
            error.OutOfMemory => "out of memory",
        };
        cmd_output.print("{s}Skill overrides not saved: {s}{s}\n", .{ th.danger, why, th.reset });
        return;
    };
    var buf: [64]u8 = undefined;
    printDismissed(std.fmt.bufPrint(&buf, "Updated {d} skill override{s}", .{
        changes.len,
        if (changes.len == 1) "" else "s",
    }) catch "Updated skill overrides");
}

/// `/login` in the TUI: a provider picker, then the sign-in in the kernel so
/// Esc can end it (Claude Code's Login dialog). `/login <provider>` starts
/// that provider's sign-in directly. Flags as in the CLI.
fn handleLoginDialog(app: *app_mod.App, rest: []const u8) !void {
    const th = session_theme.theme;
    var named: ?[]const u8 = null;
    const options: LoginOptions = switch (parseLoginArgs(rest)) {
        .usage => return printLoginUsage(),
        .unknown => |arg| {
            cmd_output.print("{s}Unknown /login argument '{s}'{s}\n", .{ th.danger, arg, th.reset });
            return printLoginUsage();
        },
        .ok => |value| blk: {
            named = value.provider;
            break :blk value.options;
        },
    };
    // `/login` alone (or with `--no-browser`) is the Metask sign-in
    // `metacodes login` runs (#485); over SSH it asks which way, the device
    // code first (#722); the provider list is `/login <provider>`.
    if (named == null and options.method == .loopback and options.client_id == null) {
        const over_ssh = options.open_browser and terminal_prompt.sshSession();
        return handleMetaskSignIn(app, options.open_browser, false, over_ssh);
    }
    var signed = sign_in.read(app.allocator) orelse {
        cmd_output.print("{s}The provider registry is unavailable: {s}{s}\n", .{ th.danger, "RuntimeNotStarted", th.reset });
        return;
    };
    defer signed.deinit();
    // `/login metask` is the device code (#485): the same dialog as `/login`,
    // with the code confirmed on any device, then the model and reasoning
    // level (#527). Without them a start on the sign-in would run the
    // compiled default, which the gateway does not serve.
    if (named) |name| if (options.client_id == null) {
        if (signed.status.find(name)) |provider| if (provider.isMetask()) return handleMetaskSignIn(app, options.open_browser, true, false);
    };

    var dialog: dialogs.LoginDialog = .{
        .allocator = app.allocator,
        .open_browser = options.open_browser,
        .client_id = options.client_id,
        // A key grant (OpenRouter) offers the other device first over SSH,
        // and starts there with `--device-code`.
        .how_ssh = terminal_prompt.sshSession(),
        .how_start = if (options.method == .device_code) .other_device else .ask,
    };
    defer dialog.deinit();
    // The key a key-grant provider has stored now, as its manage page: a new
    // sign-in leaves it working on the provider's site, and the user is told.
    var start_at: ?usize = null;
    for (signed.status.providers) |provider| {
        // Metask signs in by `/login` and `/login metask`, which go on to its
        // model and reasoning level; the list does not offer a third way.
        if (named == null and provider.isMetask()) continue;
        const is_named = if (named) |name| provider.named(name) else false;
        const method = loginMethod(provider, options, is_named) orelse {
            if (is_named) return printCannotSignIn(app, provider, options);
            continue;
        };
        offerLogin(&dialog, &start_at, is_named, .{ .provider = provider, .method = method });
    }
    if (named) |name| if (start_at == null) {
        cmd_output.print("{s}Unknown provider '{s}'{s}\n", .{ th.danger, name, th.reset });
        return;
    };
    if (start_at) |index| dialog.startAt(index);

    runDialog(dialogs.LoginDialog, &dialog, app);
    if (dialog.takeDetached()) |login| parkLogin(login);
    switch (dialog.outcome) {
        .interrupted => cmd_output.print("Login interrupted\n", .{}),
        .failed => |why| cmd_output.print("{s}Login failed: {s}{s}\n", .{ th.danger, why, th.reset }),
        .signed_in, .key_stored => |label| {
            const chosen = dialog.chosenProvider();
            const previous = if (chosen.key) |key| key.manage_url else null;
            if (chosen.key_grant != null) {
                // A key pasted for a provider whose site describes keys
                // (OpenRouter): what it said, and what a sign-in's key says.
                printKeyGrantSignedIn(app, chosen, previous, .background);
            } else if (dialog.outcome == .key_stored) {
                cmd_output.print("Stored the key for {s} · /model to choose a model\n", .{label});
                // A key variable in the shell or `.env` is read before the
                // stored key: say which, by name.
                var notice_buf: [std.fs.max_path_bytes + 256]u8 = undefined;
                if (app.storedKeyShadowNotice(chosen.id, &notice_buf)) |notice| {
                    cmd_output.print("{s}{s}{s}\n", .{ th.warn, notice, th.reset });
                }
            } else {
                cmd_output.print("Signed in to {s} · /model to choose a model\n", .{label});
            }
            // A route on this provider may have been unusable for want of a
            // credential; the picker catalog is rebuilt so it reflects the login.
            app.refreshModelPicker() catch |err| {
                cmd_output.print("{s}The model list did not refresh ({s}); /providers refresh retries{s}\n", .{ th.warn, @errorName(err), th.reset });
            };
            // A session on this provider sends what was just stored (#566).
            if (picker_mod.Slug.parse(chosen.id)) |id| {
                _ = app.adoptProviderLogin(id);
            } else |_| {}
        },
    }
}

/// How `/login` signs in to `provider` with `options`, or null when it
/// cannot. A provider whose site creates the key (OpenRouter) takes its key
/// grant; an OAuth sign-in its method; a provider with a key page the pasted
/// key. A client `--client-id` names is tried for the provider it names.
fn loginMethod(provider: sign_in.Provider, options: LoginOptions, is_named: bool) ?dialogs.LoginDialog.Method {
    const client_id = if (is_named) options.client_id else null;
    const own_client = provider.key_grant != null or provider.isMetask();
    if (provider.key_grant != null and client_id == null) return .key_grant;
    if (!own_client or client_id == null) {
        const method: dialogs.LoginDialog.Method = if (options.method == .device_code) .device_code else .browser;
        if (provider.offers(@tagName(method))) return method;
        if (client_id != null and provider.oauth) return method;
    }
    if (provider.offers("api_key")) return .api_key;
    return null;
}

/// `/login <provider>` for a provider that sign-in cannot start for: why,
/// as the kernel names it when the sign-in begins.
fn printCannotSignIn(app: *app_mod.App, provider: sign_in.Provider, options: LoginOptions) void {
    const th = session_theme.theme;
    const device_code = options.method == .device_code;
    var why: []const u8 = "that provider offers no sign-in here";
    var answer_holder: ?sign_in.Polled = null;
    defer if (answer_holder) |*held| held.deinit();
    if (provider.key_grant != null or provider.isMetask()) {
        why = sign_in.refusalText("ClientIdFixed", device_code).?;
    } else if (kernel_auth.Login.begin(app.allocator, .{
        .provider = provider.id,
        .method = if (device_code) "device_code" else "browser",
        .open_browser = false,
        .client_id = options.client_id,
    })) |begun| switch (begun) {
        .started => |login| {
            defer login.release();
            if (sign_in.poll(app.allocator, login)) |polled| {
                answer_holder = polled;
                if (polled.poll.failure) |failure| why = sign_in.refusalText(failure, device_code) orelse why;
            } else |_| {}
        },
        .refused => |refusal| {
            var answer = refusal;
            answer.deinit();
        },
    } else |_| {}
    cmd_output.print("{s}Cannot sign in to {s}: {s}{s}\n", .{ th.danger, provider.label, why, th.reset });
}

const LoginOptions = struct {
    method: enum { loopback, device_code } = .loopback,
    open_browser: bool = true,
    client_id: ?[]const u8 = null,
};

var parked_logins: [4]?kernel_auth.Login = .{null} ** 4;

/// Take a cancelled `/login` whose thread has not finished. With every slot
/// taken, the oldest is waited for.
fn parkLogin(login: kernel_auth.Login) void {
    login.cancel();
    reapParkedLogins();
    for (&parked_logins) |*slot| if (slot.* == null) {
        slot.* = login;
        return;
    };
    parked_logins[0].?.release();
    std.mem.copyForwards(?kernel_auth.Login, parked_logins[0..3], parked_logins[1..4]);
    parked_logins[3] = login;
}

/// Release the parked sign-ins that have settled.
fn reapParkedLogins() void {
    for (&parked_logins) |*slot| if (slot.*) |login| if (sign_in.settled(login)) {
        login.release();
        slot.* = null;
    };
}

const ListingFetch = enum { background, now };

/// After a key grant (OpenRouter) stored a key: what the provider said about
/// it, an account without credits, the key a previous sign-in left behind,
/// and a variable that is read before the stored key.
fn printKeyGrantSignedIn(app: *app_mod.App, provider: sign_in.Provider, previous: ?[]const u8, fetch: ListingFetch) void {
    const th = session_theme.theme;
    const grant = provider.key_grant orelse return;
    var after = sign_in.read(app.allocator);
    defer if (after) |*value| value.deinit();
    const stored: ?sign_in.StoredKey = if (after) |*value| (if (value.status.find(provider.id)) |found| found.key else null) else null;
    const meta: sign_in.StoredKey = stored orelse .{};
    var line_buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line_buf);
    w.print("{s} {s}", .{ if (meta.pasted()) "Stored the key for" else "Signed in to", provider.label }) catch {};
    sign_in.writeKeyDescription(&w, meta) catch {};
    w.writeAll("\n") catch {};
    cmd_output.print("{s}", .{w.buffered()});
    var notes_buf: [1024]u8 = undefined;
    var notes: std.Io.Writer = .fixed(&notes_buf);
    sign_in.writeAfterSignIn(&notes, provider.label, grant.origin, meta, previous, if (stored != null) meta.manage_url else null) catch {};
    if (notes.buffered().len > 0) cmd_output.print("{s}{s}{s}", .{ th.warn, notes.buffered(), th.reset });
    var notice_buf: [std.fs.max_path_bytes + 256]u8 = undefined;
    if (app.storedKeyShadowNotice(provider.id, &notice_buf)) |notice| {
        cmd_output.print("{s}{s}{s}\n", .{ th.warn, notice, th.reset });
    }
    // The account's own models, so /model lists them.
    switch (fetch) {
        .background => app.startOpenRouterRefresh(true) catch |err| {
            @import("metacodes-base").util.log.debug("catalog", "OpenRouter listing not fetched in the background ({s}); fetching now", .{@errorName(err)});
            fetchListingNow(app, provider.label);
        },
        .now => fetchListingNow(app, provider.label),
    }
    // Signed in: on to choosing the model, as `/login` goes on for Metask.
    // The picker opens applying it from now on, so the next start uses it
    // too; on the free models when the account has no credits, the only ones
    // that answer then.
    app.pending_overlay = .model_picker;
    app.pending_picker_preset = app_mod.PickerPreset.withFilter(.global, if (meta.free_tier orelse false) ":free" else "");
}

fn fetchListingNow(app: *app_mod.App, label: []const u8) void {
    const th = session_theme.theme;
    cmd_output.print("{s}Downloading the models your {s} account can use…{s}\n", .{ th.dim, label, th.reset });
    _ = app.refreshOpenRouterListing() catch |err| {
        cmd_output.print("{s}{s}'s model list did not refresh ({s}); /providers refresh retries{s}\n", .{ th.warn, label, @errorName(err), th.reset });
    };
}

/// Offer one provider in `/login`'s list. The one `/login <id>` named is
/// held even past the rows the list shows (`LoginDialog.addNamed`), and
/// `start_at` takes its index.
fn offerLogin(dialog: *dialogs.LoginDialog, start_at: *?usize, is_named: bool, choice: dialogs.LoginDialog.Choice) void {
    if (is_named) {
        start_at.* = dialog.addNamed(choice);
        return;
    }
    dialog.add(choice);
}

/// `/login` (#485, #527): the Metask browser sign-in, or with `device_code`
/// (`/login metask`) the device code, then the model and reasoning level, in
/// a dialog (`dialogs.MetaskSignInDialog`). Once both are chosen the kernel
/// stores the sign-in where `metacodes login` stores it: the token response
/// as the Metask session (`oauth/metask.json`, the gateway it names
/// included), the model and reasoning level in `auth.json`, and forgets a
/// stored `/model` default (which would outrank the sign-in at the next
/// start). The session then moves onto it. Esc at any step stores and
/// changes nothing.
fn handleMetaskSignIn(app: *app_mod.App, open_browser: bool, device_code: bool, over_ssh: bool) !void {
    const th = session_theme.theme;
    var dialog = dialogs.MetaskSignInDialog.init(app.allocator);
    defer dialog.deinit();
    dialog.term_rows = terminalRows();
    var others: std.ArrayList(u8) = .empty;
    defer others.deinit(app.allocator);
    var signed = sign_in.read(app.allocator);
    defer if (signed) |*value| value.deinit();
    if (signed) |value| {
        // The providers `/login <provider>` signs in to: a key page, or a
        // grant it can run.
        for (value.status.providers) |provider| {
            if (provider.isMetask()) continue;
            if (!provider.offers("browser") and !provider.offers("api_key")) continue;
            if (others.items.len > 0) others.appendSlice(app.allocator, ", ") catch break;
            others.appendSlice(app.allocator, provider.id) catch break;
        }
    }
    dialog.others = others.items;
    if (over_ssh) {
        dialog.offerWays(.{ .open_browser = open_browser, .device_code = device_code });
    } else {
        dialog.start(.{ .open_browser = open_browser, .device_code = device_code });
    }
    runDialog(dialogs.MetaskSignInDialog, &dialog, app);
    if (dialog.outcome != .chosen) {
        cmd_output.print("Login interrupted · nothing was changed\n", .{});
        return;
    }
    const model = dialog.chosenModel() orelse return;
    const login = dialog.login orelse return;

    var completed = login.complete(app.allocator, .{ .action = "store", .model = model, .effort = if (dialog.effort) |effort| effort.name() else null }) catch |err| {
        cmd_output.print("{s}Login failed: {s}; the previous sign-in, model default, and this session are unchanged{s}\n", .{ th.danger, @errorName(err), th.reset });
        return;
    };
    defer completed.deinit();
    const Completed = struct {
        replaced: auth_sdk.AuthReplaced = .nothing_replaced,
        default_forgotten: bool = false,
        default_error: ?[]const u8 = null,
        @"error": ?[]const u8 = null,
    };
    const result = completed.decode(Completed) catch Completed{};
    if (!completed.ok()) {
        cmd_output.print("{s}Login failed: {s}; the previous sign-in, model default, and this session are unchanged{s}\n", .{ th.danger, result.@"error" orelse completed.diagnostic, th.reset });
        return;
    }
    app.bindMetaskSession(.{
        .gateway = dialog.gateway,
        .model = model,
        .effort = dialog.effort,
        .models_json = dialog.models_json,
    }) catch |err| {
        var rolled_back = login.completeJson(app.allocator, "{\"action\":\"rollback\"}") catch {
            login.cancel();
            cmd_output.print("{s}Login failed: {s}; the previous sign-in could not be restored{s}\n", .{ th.danger, @errorName(err), th.reset });
            return;
        };
        defer rolled_back.deinit();
        if (!rolled_back.ok()) {
            cmd_output.print("{s}Login failed: {s}; the previous sign-in could not be restored ({s}){s}\n", .{ th.danger, @errorName(err), rolled_back.diagnostic, th.reset });
        } else {
            cmd_output.print("{s}Login failed: {s}; the previous sign-in, model default, and this session are unchanged{s}\n", .{ th.danger, @errorName(err), th.reset });
        }
        return;
    };
    var finished = login.completeJson(app.allocator, "{\"action\":\"finish\"}") catch |err| {
        cmd_output.print("{s}Login completion failed: {s}{s}\n", .{ th.danger, @errorName(err), th.reset });
        return;
    };
    defer finished.deinit();
    if (!finished.ok()) {
        cmd_output.print("{s}Login completion failed: {s}{s}\n", .{ th.danger, finished.diagnostic, th.reset });
        return;
    }
    const committed = finished.decode(Completed) catch Completed{};
    if (committed.default_forgotten) app.adoptMetaskDefault();
    cmd_output.print("Signed in to Metask", .{});
    // Who signed in, when the server said (a second account is easy to pick
    // up from a browser already signed in).
    if (dialog.account) |name| cmd_output.print(" as {s}", .{name});
    cmd_output.print(" · {s}", .{app.activeModel()});
    if (dialog.effort) |effort| cmd_output.print(" · reasoning {s}", .{sign_in.effortLabel(dialog.chosenVocabulary(), effort)});
    cmd_output.print("\n", .{});
    // The session this sign-in replaced, revoked at Metask (#560).
    if (replacedNote(committed.replaced)) |note| {
        cmd_output.print("{s}{s}{s}\n", .{ if (note.warn) th.warn else th.dim, note.text, th.reset });
    }
    if (committed.default_error) |why| {
        cmd_output.print("{s}The stored default model could not be cleared ({s}); the next start may use it{s}\n", .{ th.warn, why, th.reset });
    } else {
        cmd_output.print("{s}New sessions start on Metask{s}{s}.{s}\n", .{
            th.dim,
            " too",
            if (committed.default_forgotten) " (the previous default model is forgotten)" else "",
            th.reset,
        });
    }
}

const ReplacedNote = struct { text: []const u8, warn: bool };

fn replacedNote(replaced: auth_sdk.AuthReplaced) ?ReplacedNote {
    return switch (replaced) {
        .nothing_replaced => null,
        .revoked => .{ .text = "Metask revoked the previous sign-in.", .warn = false },
        .failed => .{ .text = "Metask could not revoke the previous sign-in; it stays valid there until it expires.", .warn = true },
        .timed_out => .{ .text = "Metask did not answer the revocation of the previous sign-in in time; it may stay valid there until it expires.", .warn = true },
        .other_site => .{ .text = "The previous sign-in is from another Metask site, so it was not revoked; it stays valid there until it expires.", .warn = true },
    };
}

/// `/logout` (#485, #499 part 2): out of Metask, both sign-ins, and the
/// session onto the provider `.env` configures, or none. `/logout
/// <provider>` forgets the key `/login <provider>` stored for it.
fn handleLogout(app: *app_mod.App, rest: []const u8) void {
    const th = session_theme.theme;
    if (rest.len > 0) {
        if (std.mem.indexOfAny(u8, rest, " \t") != null or rest[0] == '-') {
            cmd_output.print("Usage: /logout [<provider>]\n", .{});
            return;
        }
        var signed = sign_in.read(app.allocator) orelse {
            cmd_output.print("{s}The provider registry is unavailable: {s}{s}\n", .{ th.danger, "RuntimeNotStarted", th.reset });
            return;
        };
        defer signed.deinit();
        const provider = signed.status.find(rest) orelse {
            cmd_output.print("{s}Unknown provider '{s}'{s}\n", .{ th.danger, rest, th.reset });
            return;
        };
        if (!provider.isMetask()) return logoutProvider(app, provider.id);
    }
    var answer = kernel_auth.logout(app.allocator, "metask") catch |err| {
        cmd_output.print("{s}Logout failed: {s}{s}\n", .{ th.danger, @errorName(err), th.reset });
        return;
    };
    defer answer.deinit();
    if (!answer.ok()) {
        cmd_output.print("{s}Logout failed: {s}{s}\n", .{ th.danger, answer.diagnostic, th.reset });
        return;
    }
    const done = switch (answer.result.?.value.outcome) {
        .metask => |value| value,
        else => {
            cmd_output.print("{s}Logout failed: InvalidPayload{s}\n", .{ th.danger, th.reset });
            return;
        },
    };
    const after = app.adoptMetaskSignOut(done.default_cleared) catch |err| {
        cmd_output.print("{s}Logout failed: {s}{s}\n", .{ th.danger, @errorName(err), th.reset });
        return;
    };
    // The browser sign-in and the device code both store the Metask
    // session (#527); `auth.json` alone is an older sign-in or a key.
    if (done.removed.session) {
        cmd_output.print("Signed out of Metask: removed the sign-in.\n", .{});
    } else if (done.removed.auth_file) {
        cmd_output.print("Signed out of Metask: removed the browser sign-in.\n", .{});
    } else if (!done.removed.key) {
        cmd_output.print("No Metask sign-in was stored.\n", .{});
    }
    if (done.revocation == .revoked) {
        cmd_output.print("{s}Metask revoked it too.{s}\n", .{ th.dim, th.reset });
    } else if (done.revocation == .failed) {
        cmd_output.print("{s}Metask could not revoke it; it stays valid there until it expires.{s}\n", .{ th.warn, th.reset });
    } else if (done.revocation == .timed_out) {
        cmd_output.print("{s}Metask did not answer the revocation in time; it may stay valid there until it expires.{s}\n", .{ th.warn, th.reset });
    }
    if (done.removed.key) cmd_output.print("Removed the stored key for Metask.\n", .{});
    if (done.default_cleared) cmd_output.print("Forgot the default model, which was a Metask one.\n", .{});
    switch (after.session) {
        .kept => {},
        .switched => |switched| if (switched.preset) |preset| {
            if (switched.origin.label()) |origin|
                cmd_output.print("Switched to the preset {s} ({s}): {s} · {s}\n", .{ preset, origin, switched.name, app.activeModel() })
            else
                cmd_output.print("Switched to the preset {s}: {s} · {s}\n", .{ preset, switched.name, app.activeModel() });
        } else if (switched.origin.label()) |origin|
            cmd_output.print("Switched to {s} ({s}) · {s}\n", .{ switched.name, origin, app.activeModel() })
        else
            cmd_output.print("Switched to {s} · {s}\n", .{ switched.name, app.activeModel() }),
        .unbound => cmd_output.print("{s}No model is set up now: /login, or configure .env{s}\n", .{ th.warn, th.reset }),
        .missing_key => |missing| printMissingKey(app, missing),
    }
    if (after.key_in_shell) cmd_output.print("{s}METASK_API_KEY is still set in your shell: the next start signs in with it.{s}\n", .{ th.warn, th.reset });
    if (after.key_in_local_config) {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}{c}.env", .{ app.stateRoot(), std.fs.path.sep }) catch ".env";
        cmd_output.print("{s}METASK_API_KEY is still set in {s}; remove it there to stay signed out.{s}\n", .{ th.warn, path, th.reset });
    }
}

fn printMissingKey(app: *app_mod.App, missing: app_mod.App.SignOut.MissingKey) void {
    const th = session_theme.theme;
    if (missing.preset) |preset|
        cmd_output.print("{s}No model is set up now: the preset {s} needs a key for {s}.{s}\n", .{ th.warn, preset, missing.name, th.reset })
    else
        cmd_output.print("{s}No model is set up now: {s} has no key.{s}\n", .{ th.warn, missing.name, th.reset });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}{c}.env", .{ app.stateRoot(), std.fs.path.sep }) catch ".env";
    if (missing.login and missing.variable != null) {
        cmd_output.print("  /login {s}, or set {s} in {s}\n", .{ missing.provider.slice(), missing.variable.?, path });
    } else if (missing.login) {
        cmd_output.print("  /login {s}\n", .{missing.provider.slice()});
    } else if (missing.variable) |variable| {
        cmd_output.print("  Set {s} in {s}\n", .{ variable, path });
    }
}

/// `/logout <provider>`: the key `/login <provider>` stored. A session that
/// was using it holds no credential afterwards. A key in `.env` or the shell
/// is not removed here; the line says where it is.
fn logoutProvider(app: *app_mod.App, provider_id: []const u8) void {
    const th = session_theme.theme;
    var answer = kernel_auth.logout(app.allocator, provider_id) catch |err| {
        cmd_output.print("{s}Logout failed: {s}{s}\n", .{ th.danger, @errorName(err), th.reset });
        return;
    };
    defer answer.deinit();
    if (!answer.ok()) {
        cmd_output.print("{s}Logout failed: {s}{s}\n", .{ th.danger, answer.diagnostic, th.reset });
        return;
    }
    const result = switch (answer.result.?.value.outcome) {
        .provider => |value| value,
        else => {
            cmd_output.print("{s}Logout failed: InvalidPayload{s}\n", .{ th.danger, th.reset });
            return;
        },
    };
    const label = result.label;
    const id = picker_mod.Slug.parse(provider_id) catch return;
    const after = app.adoptProviderSignOut(id, result.removed.key, result.removed.sign_in) catch |err| {
        cmd_output.print("{s}Logout failed: {s}{s}\n", .{ th.danger, @errorName(err), th.reset });
        return;
    };
    // The provider's own sign-in, revoked at the provider first where it
    // offers that, in the words Metask's uses.
    if (result.removed.sign_in) {
        cmd_output.print("Signed out of {s}: removed the sign-in.\n", .{label});
        if (result.revocation == .revoked) {
            cmd_output.print("{s}{s} revoked it too.{s}\n", .{ th.dim, label, th.reset });
        } else if (result.revocation == .failed) {
            cmd_output.print("{s}{s} could not revoke it; it stays valid there until it expires.{s}\n", .{ th.warn, label, th.reset });
        } else if (result.revocation == .timed_out) {
            cmd_output.print("{s}{s} did not answer the revocation in time; it may stay valid there until it expires.{s}\n", .{ th.warn, label, th.reset });
        }
    }
    if (result.removed.key and result.key_grant) {
        cmd_output.print("Removed the {s} key stored on this machine.\n", .{label});
        if (result.key_manage_url) |url| cmd_output.print("It still works on {s} until you delete it there: {s}\n", .{ label, url });
    } else if (result.removed.key) {
        cmd_output.print("Removed the stored key for {s}.\n", .{label});
    } else if (!result.removed.sign_in) {
        cmd_output.print("{s} is stored for {s}.\n", .{ sign_in.nothingStoredText(result.accepts.key, result.accepts.sign_in), label });
    }
    if (after.unbound) cmd_output.print("{s}This session was using it: no model is set up now (/model, or /login {s}).{s}\n", .{ th.warn, provider_id, th.reset });
    if (after.local_variable) |name| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}{c}.env", .{ app.stateRoot(), std.fs.path.sep }) catch ".env";
        cmd_output.print("{s}{s} is set in {s}; remove it there to stop using that key.{s}\n", .{ th.dim, name, path, th.reset });
    }
    if (after.shell_variable) |name| cmd_output.print("{s}{s} is set in your shell; unset it to stop using that key.{s}\n", .{ th.dim, name, th.reset });
}

/// `/login` without a terminal to draw a dialog on: the named provider's
/// sign-in, blocking, with its instructions on stderr.
fn handleLogin(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    const args = switch (parseLoginArgs(rest)) {
        .usage => return printLoginUsage(),
        .unknown => |arg| {
            cmd_output.print("\x1b[31mUnknown /login argument '{s}'\x1b[0m\n", .{arg});
            return printLoginUsage();
        },
        .ok => |value| value,
    };
    const name = args.provider orelse return printLoginUsage();
    const options = args.options;
    var signed = sign_in.read(allocator) orelse {
        cmd_output.print("\x1b[31mThe provider registry is unavailable: {s}\x1b[0m\n", .{"RuntimeNotStarted"});
        return;
    };
    defer signed.deinit();
    const provider = signed.status.find(name) orelse {
        cmd_output.print("\x1b[31mUnknown provider '{s}'\x1b[0m\n", .{name});
        return;
    };
    const device_code = options.method == .device_code;
    const method = if (provider.isMetask()) (if (options.client_id == null) dialogs.LoginDialog.Method.browser else null) else loginMethod(provider, options, true);
    const chosen = method orelse return printCannotSignIn(app, provider, options);
    if (chosen == .api_key) {
        // A pasted key needs a hidden prompt; without a dialog there is no
        // safe place to type one here.
        cmd_output.print("{s} signs in with an API key: run `metacodes login --provider {s}`.\n", .{ provider.label, provider.id });
        return;
    }
    if (chosen == .key_grant and device_code) {
        // The code is pasted back at a prompt; without a dialog there is no
        // safe place to type it here.
        cmd_output.print("Run `metacodes login --provider {s} --device-code` to sign in on another device.\n", .{provider.id});
        return;
    }
    const previous = if (chosen == .key_grant) (if (provider.key) |key| key.manage_url else null) else null;
    cmd_output.print("Signing in to {s}…\n", .{provider.label});
    const begun = kernel_auth.Login.begin(allocator, .{
        .provider = provider.id,
        .method = if (provider.isMetask() or (device_code and chosen != .key_grant)) "device_code" else "browser",
        .open_browser = options.open_browser,
        .client_id = if (chosen == .key_grant) null else options.client_id,
        .list_models = !provider.isMetask(),
    }) catch |err| {
        cmd_output.print("\x1b[31mLogin failed: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    const login = switch (begun) {
        .started => |started| started,
        .refused => |refusal| {
            var answer = refusal;
            defer answer.deinit();
            cmd_output.print("\x1b[31mLogin failed: {s}\x1b[0m\n", .{answer.diagnostic});
            return;
        },
    };
    defer login.release();
    var settled = waitForLogin(allocator, login) catch |err| {
        cmd_output.print("\x1b[31mLogin failed: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    defer settled.deinit();
    if (settled.poll.is("awaiting_completion")) {
        var completed = login.complete(allocator, .{ .model = null }) catch |err| {
            cmd_output.print("\x1b[31mLogin failed: {s}\x1b[0m\n", .{@errorName(err)});
            return;
        };
        defer completed.deinit();
        if (!completed.ok()) {
            cmd_output.print("\x1b[31mLogin failed: {s}\x1b[0m\n", .{completed.diagnostic});
            return;
        }
    } else if (!settled.poll.is("succeeded")) {
        const failure = settled.poll.failure orelse settled.poll.state;
        if (chosen == .key_grant) {
            var line_buf: [256]u8 = undefined;
            var retry_buf: [96]u8 = undefined;
            const retry = std.fmt.bufPrint(&retry_buf, "/login {s}", .{provider.id}) catch "/login";
            cmd_output.print("\x1b[31m{s}\x1b[0m\n", .{sign_in.keyGrantFailureLine(&line_buf, failure, provider.label, retry)});
            return;
        }
        if (sign_in.refusalText(failure, device_code)) |why| {
            cmd_output.print("\x1b[31mCannot sign in to {s}: {s}\x1b[0m\n", .{ provider.label, why });
        } else if (settled.poll.failure_cause) |cause| {
            cmd_output.print("\x1b[31mLogin failed: {s} ({s})\x1b[0m\n", .{ failure, cause });
        } else {
            cmd_output.print("\x1b[31mLogin failed: {s}\x1b[0m\n", .{failure});
        }
        return;
    }
    if (chosen == .key_grant) {
        printKeyGrantSignedIn(app, provider, previous, .now);
    } else {
        cmd_output.print("Signed in to {s} · /model to choose a model\n", .{provider.id});
    }
    // A route on this provider may have been unusable for want of a
    // credential; the picker catalog is rebuilt so it reflects the login.
    app.refreshModelPicker() catch |err| {
        cmd_output.print("\x1b[33mThe model list did not refresh ({s}); /providers refresh retries\x1b[0m\n", .{@errorName(err)});
    };
    // A session on this provider sends what was just stored (#566).
    if (picker_mod.Slug.parse(provider.id)) |id| {
        _ = app.adoptProviderLogin(id);
    } else |_| {}
    if (provider.isMetask() and app.adoptMetaskLogin() == .other_gateway) {
        cmd_output.print("{s}This session runs on another Metask gateway than the new sign-in: /model moves it onto the new one, or restart metacodes.{s}\n", .{ session_theme.theme.warn, session_theme.theme.reset });
    }
}

/// Wait for a blocking `/login`: its instructions on stderr as they come,
/// until it settles or waits for a choice.
fn waitForLogin(gpa: std.mem.Allocator, login: kernel_auth.Login) !sign_in.Polled {
    var printed: usize = 0;
    while (true) {
        var polled = try sign_in.poll(gpa, login);
        const transcript = polled.poll.transcript;
        if (transcript.len > printed) {
            cmd_output.print("{s}", .{transcript[printed..]});
            printed = transcript.len;
        }
        if (!polled.poll.is("running")) return polled;
        polled.deinit();
        util_time.sleepMs(50);
    }
}

fn handleProviders(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    if (std.mem.eql(u8, rest, "refresh")) {
        if (app.hasOpenRouterKey()) cmd_output.print("{s}Downloading OpenRouter's model list…{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
        const refreshed = app.refreshProviderCatalogs() catch |err| {
            cmd_output.print("\x1b[31mcatalog refresh failed: {s}\x1b[0m\n", .{@errorName(err)});
            return;
        };
        if (app.last_catalog_refresh_error) |why| {
            // A per-catalog failure does not abort the others, so it has to be
            // reported here or it disappears entirely.
            cmd_output.print(
                "\x1b[33mone or more catalogs did not refresh ({s}); the previous " ++
                    "catalog is still in use\x1b[0m\n",
                .{why},
            );
        }
        if (refreshed == 0) {
            cmd_output.print(
                "No provider catalogs are configured. Add `provider_catalogs` to " ++
                    "<state root>/config.json with a models_url (or models_file).\n",
                .{},
            );
            return;
        }
        cmd_output.print("Refreshed {d} provider catalog(s).\n", .{refreshed});
        return;
    }
    if (rest.len != 0) {
        var parts = std.mem.tokenizeScalar(u8, rest, ' ');
        const verb = parts.next().?;
        const target = parts.next() orelse {
            cmd_output.print("usage: /providers [refresh | enable <id> | disable <id> | remove <id>]\n", .{});
            return;
        };
        const id = picker_mod.Slug.parse(target) catch {
            cmd_output.print("\x1b[31minvalid provider id '{s}'\x1b[0m\n", .{target});
            return;
        };
        if (std.mem.eql(u8, verb, "enable") or std.mem.eql(u8, verb, "disable")) {
            const enabled = std.mem.eql(u8, verb, "enable");
            const in_use = !enabled and app.isRoutedThrough(id);
            app.setProviderEnabled(id, enabled) catch |err| {
                cmd_output.print("\x1b[31mcould not update '{s}': {s}\x1b[0m\n", .{ target, @errorName(err) });
                return;
            };
            // Disabling keeps the instance's configuration and credential
            // references; that is the difference from removing it.
            cmd_output.print("{s} '{s}'.\n", .{ if (enabled) "Enabled" else "Disabled", target });
            if (in_use) {
                // A session is not torn off the route it is running on — that
                // would be the worse surprise — but reporting only "Disabled"
                // would describe something other than what happened.
                cmd_output.print(
                    "This session is still routed through it. Pick another route with " ++
                        "Ctrl+O; new sessions will not offer it.\n",
                    .{},
                );
            }
            return;
        }
        if (std.mem.eql(u8, verb, "remove")) {
            const in_use = app.isRoutedThrough(id);
            const removed = providers_cli.removeFromSession(app, id) catch |err| {
                cmd_output.print("\x1b[31mcould not remove '{s}': {s}\x1b[0m\n", .{ target, @errorName(err) });
                return;
            };
            if (removed.definition) {
                // A provider the user defined goes whole, as `metacodes
                // providers remove` takes it; this session read its
                // definition at start and keeps listing it until the next.
                cmd_output.print("Removed '{s}': its definition in config.json{s}{s}{s}. It is gone from the next start; this session still lists it.\n", .{
                    target,
                    if (removed.settings) ", its settings" else "",
                    if (removed.key) ", its stored key" else "",
                    if (removed.login) ", its stored login" else "",
                });
                if (removed.default_forgotten) cmd_output.print("The default model was one of its; it is forgotten.\n", .{});
            } else {
                cmd_output.print("Removed the configuration for '{s}'.\n", .{target});
            }
            if (in_use) {
                cmd_output.print("This session is still routed through it until you pick another route.\n", .{});
            }
            return;
        }
        cmd_output.print("usage: /providers [refresh | enable <id> | disable <id> | remove <id>]\n", .{});
        return;
    }

    const host = app.providerHost() catch |err| {
        cmd_output.print("\x1b[31mprovider control plane unavailable: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    var page: std.ArrayList(picker_mod.OfferSummary) = .empty;
    defer page.deinit(allocator);
    const listed = host.kernel.modelList(.{}, .{}, allocator, &page) catch |err| {
        cmd_output.print("\x1b[31mmodel.list failed: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };

    var current: ?[]const u8 = null;
    for (listed.offers) |summary| {
        const marker = if (summary.is_current) blk: {
            current = summary.request_model_id;
            break :blk "*";
        } else " ";
        cmd_output.print("{s} {s}/{s} [{s}] {s}", .{
            marker,
            summary.provider_id.slice(),
            summary.channel_id.slice(),
            summary.protocol,
            summary.request_model_id,
        });
        if (summary.credential_ref) |ref| cmd_output.print(" account={s}", .{ref.slice()});
        if (summary.limits.context_window) |window| {
            cmd_output.print(" ctx={d}", .{window});
        } else {
            cmd_output.print(" ctx=?", .{});
        }
        if (summary.quote.priced() == null) cmd_output.print(" price=?", .{});
        cmd_output.print("\n", .{});
    }
    cmd_output.print(
        "{d} route(s), catalog revision {d}. Ctrl+O or /model to choose one.\n",
        .{ listed.total, listed.meta.catalog_revision.value() },
    );
}

fn printModelHelp() void {
    cmd_output.print(
        \\usage:
        \\  /model                      open the picker (same as Ctrl+O)
        \\  /model group <anthropic|opus|sonnet|haiku|openai|gemini>
        \\  /model capability <web_search|thinking|prompt_cache|structured_output|server_tool>
        \\  /model use <model-id|offer-id>
        \\  /model <model-id>
        \\
        \\`/model use` resolves against the provider offer catalog first, so a model
        \\served by another provider or protocol switches in place. A name carried by
        \\several routes is reported with their offer ids instead of guessed. Names the
        \\catalog does not declare stay on the historical path, which cannot leave the
        \\provider family selected at startup.
        \\
    , .{});
}

fn printModelList(
    app: *app_mod.App,
    candidates: []const model_command.Candidate,
    group_filter: ?[]const u8,
    cap_filter: ?model_command.Capability,
) void {
    cmd_output.print("current model: \x1b[36m{s}\x1b[0m  provider={s}\n", .{ app.displayModel(), @tagName(app.config.provider_kind) });
    if (group_filter) |g| cmd_output.print("filter group: {s}\n", .{g});
    if (cap_filter) |cap| cmd_output.print("filter capability: {s}\n", .{model_command.capabilityLabel(cap)});

    var listed: usize = 0;
    var last_group: []const u8 = "";
    for (candidates) |c| {
        if (group_filter) |g| if (!model_command.matchesGroup(c, g)) continue;
        if (cap_filter) |cap| if (!model_command.supports(app, c.id, cap)) continue;
        if (!std.mem.eql(u8, last_group, c.group)) {
            last_group = c.group;
            cmd_output.print("\n{s}:\n", .{c.group});
        }
        printModelCandidate(app, c, std.mem.eql(u8, c.id, app.activeModel()));
        listed += 1;
    }

    if (listed == 0) {
        cmd_output.print("  no models match this selector for provider {s}\n", .{@tagName(app.config.provider_kind)});
    }
    cmd_output.print("\nusage: /model use <model-id>  |  /model group <name>  |  /model capability <name>\n", .{});
}

fn printModelCandidate(app: *app_mod.App, c: model_command.Candidate, current: bool) void {
    if (current) {
        cmd_output.print("  \x1b[36m*{s}\x1b[0m", .{c.id});
    } else {
        cmd_output.print("   {s}", .{c.id});
    }
    cmd_output.print("  [{s}/{s} {s}]", .{ @tagName(c.provider), c.group, @tagName(c.source) });
    if (c.max_input_tokens) |v| cmd_output.print(" context={d}", .{v});
    if (c.max_tokens) |v| cmd_output.print(" max_output={d}", .{v});
    cmd_output.print(" capabilities=", .{});
    printCapabilities(app, c.id);
    cmd_output.print("\n", .{});
}

fn reasoningOptionCount(app: *const app_mod.App) usize {
    const idx = app.models_picker_model_index orelse return 0;
    if (idx >= app.api_client.catalog.entries.items.len) return 0;
    return app.api_client.catalog.entries.items[idx].reasoningLevels().len;
}

fn printCapabilities(app: *app_mod.App, model: []const u8) void {
    const caps = [_]model_command.Capability{ .web_search, .server_tool, .extended_thinking, .prompt_cache, .structured_output };
    var first = true;
    for (caps) |cap| {
        if (!model_command.supports(app, model, cap)) continue;
        if (!first) cmd_output.print(",", .{});
        cmd_output.print("{s}", .{model_command.capabilityLabel(cap)});
        first = false;
    }
    if (first) cmd_output.print("none", .{});
}

fn switchModel(
    app: *app_mod.App,
    allocator: std.mem.Allocator,
    candidates: []const model_command.Candidate,
    model: []const u8,
) !void {
    if (!model_command.canUseInCurrentProvider(app.config.provider_kind, candidates, model)) {
        if (model_command.providerForModel(model)) |p| {
            cmd_output.print(
                "\x1b[31mrefused: {s} belongs to provider {s}, but this session is {s}\x1b[0m\n",
                .{ model, @tagName(p), @tagName(app.config.provider_kind) },
            );
        } else {
            cmd_output.print("\x1b[31mrefused: unknown model id '{s}'\x1b[0m\n", .{model});
        }
        cmd_output.print("Start a new session with --model <id> to switch provider families.\n", .{});
        return;
    }

    // U11:切换+持久化经 SessionService.setModel(canonical;含别名解析与 provider 守卫
    // 的第二道校验),丰富的拒绝文案留上方 TUI 渲染。
    var svc = session_service.SessionService.init(app);
    const o = svc.setModel(allocator, model);
    if (!o.ok) {
        const why = switch (o.data) {
            .err_name => |e| e,
            .text => |t| t,
            else => "unknown",
        };
        cmd_output.print("\x1b[33mwarn: model sync failed ({s})\x1b[0m\n", .{why});
        return;
    }

    cmd_output.print("switched to \x1b[36m{s}\x1b[0m", .{app.activeModel()});
    if (app.config.reasoning_effort) |effort| cmd_output.print(" reasoning={s}", .{app.api_client.catalog.effortLabelFor(app.activeModel(), effort)});
    cmd_output.print(" (max_output={d})\n", .{app.provider().maxTokens()});
}

fn handleDoctor(app: *app_mod.App, allocator: std.mem.Allocator) !void {
    const th = session_theme.theme;
    var problems_buf: [160]u8 = undefined;
    const problems = formatConfigProblems(&problems_buf, app.configProblems());
    cmd_output.print("Model:            {s}\n", .{app.displayModel()});
    cmd_output.print("Permission mode:  {s}\n", .{modeName(app.permission_ctx.modeValue())});
    if (app.api_key.len > 0) {
        cmd_output.print("Credential:       set\n", .{});
    } else {
        cmd_output.print("Credential:       {s}missing · /login or set an API key{s}\n", .{ th.danger, th.reset });
    }
    cmd_output.print("Transcript:       {s}\n", .{if (app.transcript_writer != null) "on" else "off"});
    cmd_output.print("Background jobs:  {s}\n", .{if (app.jobs != null) "on" else "off"});
    cmd_output.print("Skills:           {d}\n", .{app.currentSkills().len()});
    cmd_output.print("Permission rules: {d}\n", .{if (app.rule_set) |r| r.rules.items.len else 0});
    if (problems.len != 0) {
        cmd_output.print("Config problems:  {s}{s}{s}\n", .{ th.warn, problems[CONFIG_PROBLEMS_PREFIX.len..], th.reset });
    } else {
        cmd_output.print("Config problems:  none\n", .{});
    }
    cmd_output.print("Keyboard:         {s}\n", .{input.keyboardSummary()});
    cmd_output.print("Home:             {s}\n", .{@import("platform").paths.homeDir() orelse "unset"});
    if (util_fs.getCwd(allocator)) |cwd| {
        defer allocator.free(cwd);
        cmd_output.print("Working dir:      {s}\n", .{cwd});
    } else |_| {
        cmd_output.print("Working dir:      unreadable\n", .{});
    }
    cmd_output.print("{s}Run `metacodes doctor` in a shell for the full installation check.{s}\n", .{ th.dim, th.reset });
}

fn injectCompactStressHistory(app: *app_mod.App, allocator: std.mem.Allocator) !void {
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const text = try allocator.alloc(u8, 12_000);
        defer allocator.free(text);
        @memset(text, 'x');
        try app.conversation.appendText(if (i % 2 == 0) .user else .assistant, text);
    }
}

fn handleConfigCmd(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    if (app.stateRoot().len == 0) {
        cmd_output.print("No state root: HOME is not set.\n", .{});
        return;
    }
    const cfg_path = try std.fs.path.join(allocator, &.{ app.stateRoot(), "config.json" });
    defer allocator.free(cfg_path);

    if (rest.len == 0 or std.mem.eql(u8, rest, "show")) {
        // The summary only: the file itself is the user's to open, and a raw
        // dump would echo whatever was hand-written into it.
        const theme_mod = @import("tui/theme.zig");
        cmd_output.print("Model:            {s}\n", .{app.displayModel()});
        cmd_output.print("Permission mode:  {s}\n", .{modeName(app.permMode())});
        cmd_output.print("Theme:            {s}\n", .{theme_mod.variantName(session_theme.variant)});
        cmd_output.print("Verbose output:   {}\n", .{app.config.verbose});
        cmd_output.print("Skills:           {d}\n", .{app.currentSkills().len()});
        cmd_output.print("Subagents:        {d}\n", .{app.agents.len()});
        if (app.mcpStartupInFlight()) |startup| {
            cmd_output.print("MCP servers:      {d} connecting (see /mcp)\n", .{startup.connecting});
        } else {
            cmd_output.print("MCP servers:      {d}\n", .{app.mcp_sessions.items.len});
        }
        const cfg_z = try allocator.dupeZ(u8, cfg_path);
        defer allocator.free(cfg_z);
        const exists = pfs.exists(cfg_z.ptr);
        cmd_output.print("Config file:      {s}{s}\n", .{ cfg_path, if (exists) "" else " (not created yet)" });
        return;
    }
    if (std.mem.eql(u8, rest, "path")) {
        cmd_output.print("{s}\n", .{cfg_path});
        return;
    }
    cmd_output.print("Usage: /config [show|path]\n", .{});
}

pub const GoalCommand = goal_commands.Command;
pub const parseGoalCommand = goal_commands.parse;

/// /kg —— KG 用户面(设计 v3-final §7:状态/记忆列表/删除/导出)。
/// 无参=状态;`mem`=最近记忆;`forget <id>`=删除(投毒自救);`export`=导出 markdown。
fn handleKg(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    if (app.kgStarting()) {
        if (!app.kgStartupSettled()) {
            cmd_output.print("TinyKG is still starting; its state is joined before your first message.\n", .{});
            return;
        }
        app.joinKgStartup();
    }
    const kg = if (app.kg) |*k| k else {
        cmd_output.print("KG unavailable: not configured\nFix: {s}\n", .{@import("metacodes-internal").kg.client.KgClient.hintFor(.unconfigured)});
        return;
    };
    // An explicit status request probes now; the backoff only paces the tools.
    if (!kg.retryReadyNow()) {
        cmd_output.print("KG unavailable: {s}\nReason: {s}\nFix: {s}\n", .{ @tagName(kg.degradedKind() orelse .unconfigured), kg.degradedMessage(), kg.degradedHint() });
        return;
    }
    const arg = std.mem.trim(u8, rest, " \t");

    if (arg.len == 0) {
        // 状态:store 路径 + domain + frontier(有 kg_root 时)。
        // daemon 拥有 Store 时这里显示占位符而非路径——本进程确实没有本地 store 路径可报。
        cmd_output.print("KG store: {s}\ndomain:   {s}\n", .{ kg.store.argvSlot(), kg.domain });
        // 记忆同步检视面(PM P1:autosync 静默失败要可见)。
        if (kg.autosync_ok + kg.autosync_fail > 0) {
            if (kg.autosync_last_err) |e| {
                cmd_output.print("Memory sync this session: {d} ok, {d} failed (last: {s})\n", .{ kg.autosync_ok, kg.autosync_fail, e });
            } else {
                cmd_output.print("Memory sync this session: {d} ok, {d} failed\n", .{ kg.autosync_ok, kg.autosync_fail });
            }
        }
        if (app.memdir_abs.len > 0) cmd_output.print("Edited a memory file by hand? /kg sync re-imports it.\n", .{});
        // 分类结晶发现面(PM 终审:tentative 边无人知晓就永远不结晶)。本 session 有任务
        // 产出待确认分类 → 提示人类去审阅(concept id 只能从 /kg refs 取,这是唯一入口)。
        {
            const pend = kg.pendingRefTasks(allocator);
            defer if (pend.len > 0) allocator.free(pend);
            if (pend.len > 0) {
                const color = std.c.getenv("NO_COLOR") == null;
                cmd_output.print("{s}{d} task(s) have tentative classifications awaiting review.{s}\n  Review:", .{ if (color) "\x1b[36m" else "", pend.len, if (color) "\x1b[0m" else "" });
                for (pend, 0..) |t, i| {
                    if (i >= 8) {
                        cmd_output.print(" … ({d} total)", .{pend.len});
                        break;
                    }
                    cmd_output.print("{s}/kg refs {d}", .{ if (i == 0) "" else " · ", t });
                }
                cmd_output.print("\n", .{});
            }
        }
        // 重复 project 检测(旧 bug 时代增殖的同名节点让一半记忆召回不可见,用户自己不可能发现)。
        if (kg.duplicateProjectHint(allocator)) |hint| {
            defer allocator.free(hint);
            // NO_COLOR 纪律(L1 血泪:Apple Terminal 系统级 NO_COLOR)。
            const color = std.c.getenv("NO_COLOR") == null;
            cmd_output.print("{s}Duplicate project nodes: {s}. /kg projects lists them; /kg merge <from> <to> merges them.{s}\n", .{ if (color) "\x1b[33m" else "", hint, if (color) "\x1b[0m" else "" });
        }
        if (app.kg_projects_dir.len > 0) {
            // 12b 单入口:有 task 锚指针 → 一次深遍历看全(多计划+inbox,与模型侧
            // appendKgFrontier 同源);存量店退回双指针(kg_root+kg_inbox)。
            const inject_mod = @import("metacodes-internal").kg.inject;
            const has_anchor = inject_mod.readIdPointer(allocator, app.kg_projects_dir, "kg_task_anchor") != null;
            const shown_plan = if (has_anchor)
                printKgRootFrontier(allocator, kg, app.kg_projects_dir, "kg_task_anchor", "Tasks")
            else
                printKgRootFrontier(allocator, kg, app.kg_projects_dir, "kg_root", "Plan");
            const shown_inbox = if (has_anchor) false else printKgRootFrontier(allocator, kg, app.kg_projects_dir, "kg_inbox", "Inbox");
            if (!shown_plan and !shown_inbox) {
                cmd_output.print("No active plan or inbox for this project. One appears after a plan is approved or a task is created.\n", .{});
            }
        }
        return;
    }

    if (std.mem.eql(u8, arg, "mem")) {
        const hits = kg.listRecentMemories(15) catch {
            cmd_output.print("Could not list memories.\n", .{});
            return;
        };
        defer {
            for (hits) |*h| h.deinit(allocator);
            allocator.free(hits);
        }
        if (hits.len == 0) {
            cmd_output.print("No memories yet.\n", .{});
            return;
        }
        cmd_output.print("Recent memories ({d}):\n", .{hits.len});
        for (hits) |h| {
            // list-recent TSV 路径不带 source_label(PM P0-1:靠 struct 默认空判断是死代码)
            // —— document hit 现场补查(≤15 条列表,仅 document 才 spawn,成本可控)。
            const label: ?[]u8 = if (std.mem.eql(u8, h.kind, "document")) kg.nodeMemorySource(h.node_id).label else null;
            defer if (label) |l| allocator.free(l);
            if (label) |l| {
                cmd_output.print("  [{d}] {s}({s}): {s}\n", .{ h.node_id, h.kind, l, firstLine(h.text) });
            } else {
                cmd_output.print("  [{d}] {s}: {s}\n", .{ h.node_id, h.kind, firstLine(h.text) });
            }
        }
        return;
    }

    if (std.mem.eql(u8, arg, "plan")) {
        // TinyKG task graph is the sole progress source. `kg_plan_doc` is a
        // legacy approved-plan artifact, never an authority for lifecycle.
        const inject = @import("metacodes-internal").kg.inject;
        const root = if (app.kg_projects_dir.len > 0)
            inject.readIdPointer(allocator, app.kg_projects_dir, "kg_root")
        else
            null;
        const root_id = root orelse {
            cmd_output.print("This project has no kg_root, so there is no plan to show.\n", .{});
            return;
        };
        const md = @import("metacodes-internal").kg.plan_view.render(allocator, kg, root_id) catch |err| {
            const detail = kg.detail();
            if (detail.len > 0) {
                cmd_output.print("Could not render the plan: {s}: {s}\n", .{ @errorName(err), detail });
            } else {
                cmd_output.print("Could not render the plan: {s}\n", .{@errorName(err)});
            }
            return;
        };
        defer allocator.free(md);
        cmd_output.print("{s}", .{md});
        if (md.len == 0 or md[md.len - 1] != '\n') cmd_output.print("\n", .{});
        return;
    }

    if (std.mem.eql(u8, arg, "projects")) {
        // PM P0-3:merge 的 <from>/<to> id 此前无处可查(mem 过滤 project kind)——本命令是唯一出口。
        const listing = kg.listProjects(allocator) catch {
            cmd_output.print("Could not list projects.\n", .{});
            return;
        };
        defer allocator.free(listing);
        if (listing.len == 0) {
            cmd_output.print("No project nodes in the store.\n", .{});
        } else {
            cmd_output.print("Project nodes (id  name):\n{s}Merge duplicates with /kg merge <from-id> <to-id>.\n", .{listing});
        }
        return;
    }

    if (std.mem.eql(u8, arg, "sync")) {
        // PM P1:手工编辑(vim)不经 Write 钩子 → 图里旧版;sync 遍历 memdir 重跑幂等 upsert。
        const autosync = @import("metacodes-internal").kg.autosync;
        const stats = autosync.syncAll(allocator, kg, app.memdir_abs);
        cmd_output.print("Memory sync done: {d} imported, {d} failed, {d} skipped (index or invalid path).\n", .{ stats.synced, stats.failed, stats.skipped });
        return;
    }

    if (std.mem.eql(u8, arg, "gc") or std.mem.eql(u8, arg, "gc!")) {
        // gc-md-orphans 接线。默认干跑预览,gc! 真删(对齐 forget/forget! 惯例:
        // 无预览直接删 + 裸机器输出,用户不敢按)。
        const apply = std.mem.eql(u8, arg, "gc!");
        const summary = kg.gcMdOrphans(apply) catch |e| {
            cmd_output.print("gc failed ({s}): {s}\n", .{ @errorName(e), kg.detail() });
            return;
        };
        defer allocator.free(summary);
        const n = extractGcCount(summary, if (apply) "deleted=" else "candidates=");
        if (apply) {
            cmd_output.print("Removed {d} orphan node(s).\n", .{n});
        } else if (n == 0) {
            cmd_output.print("No orphan nodes.\n", .{});
        } else {
            cmd_output.print("{d} orphan node(s) left by edited or deleted memory files (not recalled). Remove them with /kg gc!\n", .{n});
        }
        return;
    }

    if (std.mem.startsWith(u8, arg, "merge ")) {
        // 存量重复 project 节点合并(reparent-contain 增量迁移;输家空壳可再 forget)。
        var it2 = std.mem.tokenizeAny(u8, arg["merge ".len..], " \t");
        const from_s = it2.next() orelse "";
        const to_s = it2.next() orelse "";
        const from = std.fmt.parseInt(u64, from_s, 10) catch 0;
        const to = std.fmt.parseInt(u64, to_s, 10) catch 0;
        if (from == 0 or to == 0) {
            cmd_output.print("Usage: /kg merge <from-project-id> <to-project-id>\n", .{});
            return;
        }
        const summary = kg.reparentContain(from, to) catch |e| {
            cmd_output.print("merge failed ({s}): {s}\n", .{ @errorName(e), kg.detail() });
            return;
        };
        defer allocator.free(summary);
        cmd_output.print("{s}\nProject {d} is now empty; /kg forget {d} removes it.\n", .{ summary, from, from });
        return;
    }

    if (std.mem.startsWith(u8, arg, "forget ") or std.mem.startsWith(u8, arg, "forget! ")) {
        const force = std.mem.startsWith(u8, arg, "forget! ");
        const raw_id = if (force) arg["forget! ".len..] else arg["forget ".len..];
        const id_str = std.mem.trim(u8, raw_id, " \t");
        const id = std.fmt.parseInt(u64, id_str, 10) catch {
            cmd_output.print("Usage: /kg forget <node-id> (forget! for nodes derived from memory files)\n", .{});
            return;
        };
        // md 派生节点假删除防护(PM P1 + Linus 次要5):document 根**与 section/正文**都会被
        // 同文件 Write upsert 复活——同拦。有 label(document 根)且源文件仍在 → 给完整路径引导;
        // 源文件已不存在 → 放行(复活警告在此场景是误导);section(md_derived 无 label)→ 拦 +
        // 引导改源文件(文件名看所属 document,/kg mem 可查)。
        if (!force) {
            const msrc = kg.nodeMemorySource(id);
            defer if (msrc.label) |l| allocator.free(l);
            if (msrc.md_derived) {
                if (msrc.label) |label| {
                    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
                    const full = if (app.memdir_abs.len > 0) std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ app.memdir_abs, label }) catch label else label;
                    const exists = if (app.memdir_abs.len > 0) blk: {
                        var zbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
                        if (full.len >= zbuf.len) break :blk false;
                        @memcpy(zbuf[0..full.len], full);
                        zbuf[full.len] = 0;
                        break :blk pfs.exists(@ptrCast(&zbuf));
                    } else false;
                    if (exists) {
                        cmd_output.print("Node {d} comes from the memory file {s}; forgetting it brings it back the next time the file is written.\nEmpty the file instead (then /kg sync). To remove it anyway: /kg forget! {d}\n", .{ id, full, id });
                        return;
                    }
                    // 源文件已不存在 → 放行删除。
                } else {
                    // content: 前缀无法区分"md 文件正文"(会复活)与"KgRemember 投影节点"(不会)
                    // —— 文案不武断(Linus:安全闸给错误操作指引是半个 bug)。
                    cmd_output.print("Node {d} is derived (a memory file body or a KgRemember projection).\nIf it comes from a memory file, forgetting it brings it back on the next write; edit the source instead (/kg mem shows it).\nTo remove it anyway: /kg forget! {d}\n", .{ id, id });
                    return;
                }
            }
        }
        kg.forget(id) catch |e| {
            cmd_output.print("Delete failed ({s}): {s}\n", .{ @errorName(e), kg.detail() });
            return;
        };
        cmd_output.print("Deleted node {d}.\n", .{id});
        return;
    }

    // /kg refs（无参）—— 列出本 session 有待确认分类的任务,作为发现入口。
    if (std.mem.eql(u8, arg, "refs")) {
        const pend = kg.pendingRefTasks(allocator);
        defer if (pend.len > 0) allocator.free(pend);
        if (pend.len == 0) {
            cmd_output.print("No classifications awaiting review this session; they appear when a task closes with acts_on/uses/produces.\nUsage: /kg refs <task-id> shows one task's classifications\n", .{});
            return;
        }
        cmd_output.print("Tasks with classifications awaiting review (/kg refs <id> to open):\n", .{});
        for (pend) |t| cmd_output.print("  /kg refs {d}\n", .{t});
        return;
    }

    // /kg refs <task-id> —— 看某任务的分类投影(acts_on/uses/produces/about + concept id + 两态)。
    // confirm/correct 需要 concept id,此视图是**获取 id 的唯一入口**——没它这两个命令没法用。
    if (std.mem.startsWith(u8, arg, "refs ")) {
        var id_str = std.mem.trim(u8, arg["refs ".len..], " \t");
        if (std.mem.startsWith(u8, id_str, "kg-")) id_str = id_str["kg-".len..]; // 容忍 TaskList 的 kg-<id> 形式
        const task = std.fmt.parseInt(u64, id_str, 10) catch {
            cmd_output.print("Usage: /kg refs <task-id> (the id from /kg plan, or kg-<id> in TaskList)\n", .{});
            return;
        };
        const nb = kg.neighborsJson(task, 200) catch |e| {
            cmd_output.print("Query failed ({s}): {s}\n", .{ @errorName(e), kg.detail() });
            return;
        };
        defer kg.allocator.free(nb); // neighborsJson 用 kg.allocator 分配(契约,勿依赖实例同一)
        const Edge = struct { rel: []const u8, dst: u64, props: struct { state: ?[]const u8 = null } = .{} };
        const Doc = struct { edges: []const Edge };
        const parsed = std.json.parseFromSlice(Doc, allocator, nb, .{ .ignore_unknown_fields = true }) catch {
            cmd_output.print("Could not parse the neighbors.\n", .{});
            return;
        };
        defer parsed.deinit();
        cmd_output.print("Classifications of task {d}:\n", .{task});
        var any = false;
        for (parsed.value.edges) |e| {
            if (!isRefRel(e.rel)) continue;
            any = true;
            const state = e.props.state orelse "tentative";
            var subject: []const u8 = "";
            const dtext = kg.fetchNodeText(e.dst) catch null;
            defer if (dtext) |t| kg.allocator.free(t);
            if (dtext) |t| {
                const nl = std.mem.indexOfScalar(u8, t, '\n');
                subject = if (nl) |i| t[0..i] else t;
            }
            cmd_output.print("  {s:<9} concept {d} [{s}]  {s}\n", .{ e.rel, e.dst, state, subject });
        }
        if (!any) cmd_output.print("None; they appear when the task closes with acts_on/uses/produces.\n", .{});
        cmd_output.print("Confirm: /kg confirm {d} <rel> <concept-id> · Correct: /kg correct {d} <rel> <old-concept-id> <new-name>\n", .{ task, task });
        return;
    }

    // /kg confirm <task-id> <rel> <concept-id> —— 人类背书一个分类(tentative→confirmed,改动三)。
    if (std.mem.startsWith(u8, arg, "confirm ")) {
        var it = std.mem.tokenizeScalar(u8, arg["confirm ".len..], ' ');
        const task = if (it.next()) |t| (std.fmt.parseInt(u64, t, 10) catch null) else null;
        const rel = it.next();
        const concept = if (it.next()) |c| (std.fmt.parseInt(u64, c, 10) catch null) else null;
        if (task == null or rel == null or concept == null or !isRefRel(rel.?)) {
            cmd_output.print("Usage: /kg confirm <task-id> <acts_on|uses|produces|about> <concept-id>\n", .{});
            return;
        }
        kg.confirmClassification(task.?, rel.?, concept.?) catch |e| {
            cmd_output.print("Confirm failed ({s}): {s}. The classification may not exist yet; it comes from a closed task.\n", .{ @errorName(e), kg.detail() });
            return;
        };
        cmd_output.print("Confirmed: task {d} {s} concept {d}.\n", .{ task.?, rel.?, concept.? });
        return;
    }

    // /kg correct <task-id> <rel> <old-concept-id> <new-name...> —— 纠正分类(改动四:覆盖+留痕)。
    if (std.mem.startsWith(u8, arg, "correct ")) {
        var it = std.mem.tokenizeScalar(u8, arg["correct ".len..], ' ');
        const task = if (it.next()) |t| (std.fmt.parseInt(u64, t, 10) catch null) else null;
        const rel = it.next();
        const old_concept = if (it.next()) |c| (std.fmt.parseInt(u64, c, 10) catch null) else null;
        const new_name = std.mem.trim(u8, it.rest(), " \t");
        if (task == null or rel == null or old_concept == null or new_name.len == 0 or !isRefRel(rel.?)) {
            cmd_output.print("Usage: /kg correct <task-id> <acts_on|uses|produces|about> <old-concept-id> <new-name>\n", .{});
            return;
        }
        kg.correctClassification(task.?, rel.?, old_concept.?, new_name) catch |e| {
            cmd_output.print("Correction failed ({s}): {s}\n", .{ @errorName(e), kg.detail() });
            return;
        };
        cmd_output.print("Corrected: task {d} {s} {d} → \"{s}\" (old edge removed, confirmed edge added, fix recorded).\n", .{ task.?, rel.?, old_concept.?, new_name });
        return;
    }

    cmd_output.print("Usage: /kg [mem | plan | projects | sync | gc[!] | merge <from> <to> | forget[!] <id> | refs <task> | confirm <task> <rel> <concept> | correct <task> <rel> <old> <new-name>]\n", .{});
}

/// ref 关系白名单(改动二的 3+1)。confirm/correct 只作用于分类性引用边。
fn isRefRel(rel: []const u8) bool {
    return std.mem.eql(u8, rel, "acts_on") or std.mem.eql(u8, rel, "uses") or
        std.mem.eql(u8, rel, "produces") or std.mem.eql(u8, rel, "about");
}

/// gc 输出提取计数("candidates=N"/"deleted=N")。解析失败返 0。
fn extractGcCount(summary: []const u8, key: []const u8) usize {
    const pos = std.mem.indexOf(u8, summary, key) orelse return 0;
    const rest = summary[pos + key.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \n\t") orelse rest.len;
    return std.fmt.parseInt(usize, rest[0..end], 10) catch 0;
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    if (end <= 100) return text[0..end];
    return text[0..@import("metacodes-base").util.utf8.prefixEnd(text, 100)]; // 不切半个 CJK 字
}

/// max_turns backstop 可配(METACODES_MAX_TURNS 覆盖;默认 400)。非法值退默认。
fn maxTurnsFromEnv() u32 {
    if (std.c.getenv("METACODES_MAX_TURNS")) |v| {
        return std.fmt.parseInt(u32, std.mem.span(v), 10) catch 400;
    }
    return 400;
}

/// 成本次闸预算(USD)可配(METACODES_COST_BUDGET;默认 null=不设)。非法/≤0 → null。
fn costBudgetFromEnv() ?f64 {
    const v = std.c.getenv("METACODES_COST_BUDGET") orelse return null;
    const b = std.fmt.parseFloat(f64, std.mem.span(v)) catch return null;
    return if (b > 0) b else null;
}

/// 统计对话里工具调用分类("31×Read · 13×Bash · 5×Grep"),撞 backstop 时展示,
/// 让用户一眼判"合法长任务"(动作多样)vs"原地打转"(某工具霸榜)。owned;空→null。
fn toolCallBreakdown(app: *app_mod.App, allocator: std.mem.Allocator) ?[]u8 {
    const Pair = struct { name: []const u8, n: u32 };
    var counts = std.StringHashMap(u32).init(allocator);
    defer counts.deinit();
    for (app.conversation.messages.items) |m| {
        for (m.blocks) |b| {
            switch (b) {
                .tool_use => |tu| {
                    const gop = counts.getOrPut(tu.name) catch continue;
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                },
                else => {},
            }
        }
    }
    if (counts.count() == 0) return null;
    var list: std.ArrayList(Pair) = .empty;
    defer list.deinit(allocator);
    var it = counts.iterator();
    while (it.next()) |e| list.append(allocator, .{ .name = e.key_ptr.*, .n = e.value_ptr.* }) catch return null;
    std.mem.sort(Pair, list.items, {}, struct {
        fn lt(_: void, a: Pair, c: Pair) bool {
            return a.n > c.n;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (list.items, 0..) |e, i| {
        if (i > 0) out.appendSlice(allocator, " · ") catch return null;
        const seg = std.fmt.allocPrint(allocator, "{d}×{s}", .{ e.n, e.name }) catch return null;
        defer allocator.free(seg);
        out.appendSlice(allocator, seg) catch return null;
    }
    return out.toOwnedSlice(allocator) catch null;
}

const scoped_recall_mod = @import("metacodes-internal").kg.scoped_recall;

/// 打印某个 root(kg_root/kg_inbox)的 frontier。返回是否显示了内容(供"全空"提示)。
fn printKgRootFrontier(allocator: std.mem.Allocator, kg: anytype, projects_dir: []const u8, pointer: []const u8, label: []const u8) bool {
    const inject = @import("metacodes-internal").kg.inject;
    const root = inject.readIdPointer(allocator, projects_dir, pointer) orelse return false;
    const rows = kg.frontier(root, 30) catch return false;
    defer {
        // kg 内存契约:kg.allocator 释放(见 KgClient 顶注)。
        for (rows) |*r| r.deinit(kg.allocator);
        kg.allocator.free(rows);
    }
    if (rows.len == 0) return false;
    var actionable: usize = 0;
    for (rows) |r| {
        if (r.role != .branch) actionable += 1;
    }
    cmd_output.print("{s} (root {d}): {d} open or failed task(s)\n", .{ label, root, actionable });
    for (rows) |r| {
        // branch = 开放复合节点(等子树闭合)→ ▹;缩进按 depth 呈现树形。
        const mark = if (r.status == .failed)
            "✗"
        else if (r.role == .branch)
            "▹"
        else switch (r.readiness) {
            .ready => "○",
            .blocked => "⊘",
            .missing_dependencies => "…",
        };
        const depth = if (r.depth > 0) r.depth - 1 else 0;
        var indent_buf: [16]u8 = undefined;
        const indent_n = @min(depth * 2, indent_buf.len);
        @memset(indent_buf[0..indent_n], ' ');
        cmd_output.print("  {s}{s} [{d}] {s}", .{ indent_buf[0..indent_n], mark, r.task_id, firstLine(r.text) });
        if (r.claimed_by) |c| cmd_output.print(" (claimed by {s})", .{c});
        cmd_output.print("\n", .{});
    }
    return true;
}

fn handleGoal(app: *app_mod.App, rest: []const u8) !void {
    switch (parseGoalCommand(rest)) {
        .view => {
            printGoal(app);
            return;
        },
        .help => {
            printGoalHelp();
            return;
        },
        .clear => {
            app.goal_state.clearInMemory();
            app.persistGoal();
            cmd_output.print("Goal cleared.\n", .{});
            return;
        },
        .set => |objective| {
            app.goal_state.setNew(objective, null) catch |err| {
                printGoalError(err);
                return;
            };
            app.persistGoal();
            cmd_output.print("Goal set.\n", .{});
            printGoal(app);
            return;
        },
        .edit => |objective| {
            app.goal_state.editObjective(objective) catch |err| {
                printGoalError(err);
                return;
            };
            app.persistGoal();
            cmd_output.print("Goal updated.\n", .{});
            printGoal(app);
            return;
        },
        .budget => |budget| {
            app.goal_state.setBudget(budget) catch |err| {
                printGoalError(err);
                return;
            };
            app.persistGoal();
            printGoal(app);
            return;
        },
        .pause => {
            applyGoalAction(app, .pause);
            return;
        },
        .resume_goal => {
            applyGoalAction(app, .activate);
            return;
        },
        .complete => {
            applyGoalAction(app, .complete);
            return;
        },
        .blocked => {
            applyGoalAction(app, .block);
            return;
        },
        .invalid => {},
    }
    cmd_output.print("usage: /goal [view|set <objective>|edit <objective>|budget <tokens|none>|pause|resume|complete|blocked|clear]\n", .{});
}

fn applyGoalAction(app: *app_mod.App, action: goal_mod.Action) void {
    app.goal_state.apply(action) catch |err| {
        printGoalError(err);
        return;
    };
    app.persistGoal();
    printGoal(app);
}

fn printGoal(app: *const app_mod.App) void {
    const g = app.goal_state.current orelse {
        cmd_output.print("No goal set. Use /goal set <objective>.\n", .{});
        return;
    };
    cmd_output.print("\x1b[1mGoal\x1b[0m [{s}]\n", .{@tagName(g.status)});
    cmd_output.print("  id:      {s}\n", .{g.id[0..]});
    cmd_output.print("  target:  {s}\n", .{g.objective});
    if (g.token_budget) |budget| {
        const remaining: u64 = if (g.tokens_used >= budget) 0 else budget - g.tokens_used;
        cmd_output.print("  budget:  {d} tokens ({d} used, {d} left)\n", .{ budget, g.tokens_used, remaining });
    } else {
        cmd_output.print("  budget:  none ({d} tokens used)\n", .{g.tokens_used});
    }
}

fn printGoalHelp() void {
    cmd_output.print(
        \\Goal commands:
        \\  /goal                         Show current goal
        \\  /goal set <objective>         Create or replace the session goal
        \\  /goal edit <objective>        Edit the current objective
        \\  /goal budget <tokens|none>    Set or clear token budget
        \\  /goal pause|resume            Pause the goal, or make it active again
        \\  /goal complete|blocked        Mark final status
        \\  /goal clear                   Remove the goal
        \\
    , .{});
}

fn printGoalError(err: anyerror) void {
    const msg = switch (err) {
        error.EmptyObjective => "empty objective",
        error.ObjectiveTooLong => "objective is longer than 4000 characters",
        error.InvalidObjective => "objective is not valid UTF-8",
        error.NoGoal => "no goal set",
        error.InvalidBudget => "invalid budget",
        error.GoalNotActive => "only an active goal can be paused",
        error.BudgetExhausted => "the token budget is used up; raise it with /goal budget <tokens> or clear it with /goal budget none",
        error.GoalComplete => "the goal is complete; /goal resume reopens it",
        else => @errorName(err),
    };
    cmd_output.print("\x1b[31m/goal failed: {s}\x1b[0m\n", .{msg});
}

pub const LoopCommand = loop_control.Command;
pub const parseLoopCommand = loop_control.parse;

fn handleLoop(app: *app_mod.App, loop_remaining: *u32, rest: []const u8) void {
    switch (parseLoopCommand(rest)) {
        .status => {
            printLoopStatus(app, loop_remaining.*);
            return;
        },
        .off => {
            loop_remaining.* = 0;
            _ = app.cron_registry.stopWakeup();
            cmd_output.print("Loop continuation stopped.\n", .{});
            return;
        },
        .on => |n| {
            if (app.goal_state.current == null) {
                cmd_output.print("Set a goal first: /goal set <objective>\n", .{});
                return;
            }
            if (app.goal_state.current.?.status != .active) {
                cmd_output.print("Goal must be active before loop continuation can start.\n", .{});
                return;
            }
            loop_remaining.* = n;
            printLoopStatus(app, loop_remaining.*);
            return;
        },
        .invalid => {},
    }
    cmd_output.print("usage: /loop [status|on [max-continuations]|off]\n", .{});
}

fn printLoopStatus(app: *const app_mod.App, loop_remaining: u32) void {
    cmd_output.print("Loop continuation: {s}", .{if (loop_remaining > 0) "on" else "off"});
    if (loop_remaining > 0) cmd_output.print(" ({d} remaining)", .{loop_remaining});
    if (app.cron_registry.pendingWakeup()) |job| cmd_output.print(" (next wakeup at unix {d})", .{job.next_fire_unix});
    cmd_output.print("\n", .{});
    if (app.goal_state.current) |g| {
        cmd_output.print("Goal status: {s}\n", .{@tagName(g.status)});
    } else {
        cmd_output.print("No goal set.\n", .{});
    }
}

fn nextLoopRemaining(app: *const app_mod.App, loop_remaining: u32, queued_count: usize) ?u32 {
    const goal_status = if (app.goal_state.current) |g| g.status else null;
    return nextLoopRemainingInput(.{
        .loop_enabled = loop_remaining > 0,
        .loop_remaining = loop_remaining,
        .queued_count = queued_count,
        .goal_status = goal_status,
        .aborted = app.abort.isAborted(),
        .wakeup_pending = app.cron_registry.pendingWakeup() != null,
    });
}

fn runLoopContinuation(host: *const TurnHost, remaining_after: u32) !void {
    const app = host.app;
    const allocator = host.allocator;
    const g = if (app.goal_state.current) |*g| g else return;
    const remaining = host.loop_remaining;
    remaining.* = remaining_after;
    const prompt = try goal_mod.continuationPrompt(allocator, g);
    defer allocator.free(prompt);
    cmd_output.print("\x1b[2m[loop continuation: {d} remaining]\x1b[0m\n", .{remaining.*});
    try runTurn(host, .macro, prompt);
    if (remaining.* == 0) {
        cmd_output.print("\x1b[2m[loop continuation stopped: limit reached]\x1b[0m\n", .{});
    }
}

pub const LoopGateInput = struct {
    loop_enabled: bool,
    loop_remaining: u32,
    queued_count: usize,
    goal_status: ?goal_mod.Status,
    aborted: bool,
    wakeup_pending: bool = false,
};

pub fn shouldRunLoopContinuationInput(input_state: LoopGateInput) bool {
    return nextLoopRemainingInput(input_state) != null;
}

fn nextLoopRemainingInput(input_state: LoopGateInput) ?u32 {
    return (loop_control.Gate{
        .remaining = if (input_state.loop_enabled) input_state.loop_remaining else 0,
        .queued_count = input_state.queued_count,
        .goal_state = if (input_state.goal_status) |status| switch (status) {
            .active => .active,
            .budget_limited => .budget_limited,
            else => .inactive,
        } else .inactive,
        .aborted = input_state.aborted,
        .wakeup_pending = input_state.wakeup_pending,
    }).nextRemaining();
}

/// The agent loop charged the goal (`App.goal_meter`); a budget it used up
/// ends `/loop` continuation.
fn stopLoopIfGoalLimited(app: *app_mod.App, loop_remaining: *u32) void {
    const g = app.goal_state.current orelse return;
    if (g.status != .budget_limited or loop_remaining.* == 0) return;
    loop_remaining.* = 0;
    cmd_output.print("\x1b[2m[goal budget reached]\x1b[0m\n", .{});
}

fn runEphemeral(app: *app_mod.App, allocator: std.mem.Allocator, prompt: []const u8) ![]u8 {
    return ephemeral_query.run(allocator, prompt, .{
        .provider = app.provider(),
        .anthropic_client = app.anthropicClientOrNull(),
        .tool_defs = app.tool_defs,
        .permission_ctx = &app.permission_ctx,
        .abort = &app.abort,
        .session_id = app.session_id,
        .preview = app.config.preview.features(),
    });
}

/// /btw <question>:侧问。看当前对话上下文,但不进主历史。
fn handleBtw(app: *app_mod.App, allocator: std.mem.Allocator, question: []const u8) !void {
    if (question.len == 0) {
        cmd_output.print("usage: /btw <question>\n", .{});
        return;
    }
    const prompt = try ephemeral_query.buildPrompt(allocator, &app.conversation, .{ .side_question = question });
    defer allocator.free(prompt);

    const answer = runEphemeral(app, allocator, prompt) catch |err| {
        cmd_output.print("\x1b[31m/btw failed: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    defer allocator.free(answer);
    cmd_output.print("\x1b[2m─── btw ───\x1b[0m\n{s}\n\x1b[2m───────────\x1b[0m\n", .{answer});
}

/// /recap:一行会话总结(不进历史)。
fn handleRecap(app: *app_mod.App, allocator: std.mem.Allocator) !void {
    if (app.conversation.len() < 2) {
        cmd_output.print("(not enough conversation to recap)\n", .{});
        return;
    }
    const prompt = try ephemeral_query.buildPrompt(allocator, &app.conversation, .recap);
    defer allocator.free(prompt);

    const recap = runEphemeral(app, allocator, prompt) catch |err| {
        cmd_output.print("\x1b[31m/recap failed: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    defer allocator.free(recap);
    cmd_output.print("\x1b[36m↻ {s}\x1b[0m\n", .{std.mem.trim(u8, recap, " \n")});
}

/// Render a `/command` report to the terminal. The report itself is written
/// to a `*std.Io.Writer` so tests read exactly what the user sees.
fn printReport(app: *const app_mod.App, comptime write: fn (*std.Io.Writer, *const app_mod.App) std.Io.Writer.Error!void) void {
    var out: std.Io.Writer.Allocating = .init(app.allocator);
    defer out.deinit();
    write(&out.writer, app) catch {
        cmd_output.print("\x1b[31m(out of memory rendering the report)\x1b[0m\n", .{});
        return;
    };
    cmd_output.print("{s}", .{out.written()});
}

/// The official name of a permission mode (`acceptEdits`, …), with the
/// historic aliases folded in.
fn modeName(m: types_mod.PermissionMode) []const u8 {
    return @import("../permission_names.zig").canonicalName(m);
}

/// `/help` as text (non-interactive sessions, and the source the dialog's
/// lists come from): the built-in commands and Skills from the one slash
/// catalog, then the shortcut grid.
pub fn writeHelpReport(w: *std.Io.Writer, app: *const app_mod.App) std.Io.Writer.Error!void {
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const catalog = slashCatalog(arena.allocator(), app);
    try w.writeAll("metacodes understands your codebase, makes edits with your permission, and runs commands from your terminal.\n\n");
    try writeCommandList(w, catalog, .builtin, "Commands");
    try writeCommandList(w, catalog, .skill, "Skills");
    try w.writeAll("Shortcuts\n");
    try writeShortcutsReport(w, app);
}

/// The shortcut grid of the `?` panel, as report text.
pub fn writeShortcutsReport(w: *std.Io.Writer, app: *const app_mod.App) std.Io.Writer.Error!void {
    _ = app;
    const ui = @import("tui/ui.zig");
    const cols: u16 = if (tui_term_root.getSize(1)) |size| size.cols else 80;
    var plain: PlainLines = .{ .w = w };
    _ = try ui.renderHelpLines(&plain, @import("tui/theme.zig").monochrome, cols);
}

/// Adapts `ui.renderHelpLines` (CRLF rows for the live region) to report text.
const PlainLines = struct {
    w: *std.Io.Writer,
    pub fn writeAll(self: *PlainLines, bytes: []const u8) std.Io.Writer.Error!void {
        var rest = bytes;
        while (std.mem.indexOf(u8, rest, "\r\n")) |at| {
            try self.w.writeAll(rest[0..at]);
            try self.w.writeAll("\n");
            rest = rest[at + 2 ..];
        }
        try self.w.writeAll(rest);
    }
    pub fn print(self: *PlainLines, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
        var buf: [256]u8 = undefined;
        try self.writeAll(std.fmt.bufPrint(&buf, fmt, args) catch return error.WriteFailed);
    }
};

fn writeCommandList(w: *std.Io.Writer, catalog: complete.SlashCatalog, kind: complete.SlashKind, title: []const u8) std.Io.Writer.Error!void {
    var width: usize = 0;
    var any = false;
    for (catalog.entries) |cmd| {
        if (cmd.kind != kind) continue;
        any = true;
        width = @max(width, tui_term_root.displayWidth(cmd.name) + (if (cmd.hint.len != 0) 1 + tui_term_root.displayWidth(cmd.hint) else 0));
    }
    if (!any) return;
    try w.print("{s}\n", .{title});
    for (catalog.entries) |cmd| {
        if (cmd.kind != kind) continue;
        try w.print("  {s}", .{cmd.name});
        var used = tui_term_root.displayWidth(cmd.name);
        if (cmd.hint.len != 0) {
            try w.print(" {s}", .{cmd.hint});
            used += 1 + tui_term_root.displayWidth(cmd.hint);
        }
        while (used < width + 2) : (used += 1) try w.writeAll(" ");
        try w.print("{s}\n", .{cmd.desc});
    }
    try w.writeAll("\n");
}

/// /skills:列出已加载 skill(来源 scope + 根目录)、加载失败的 skill(issue)、被跳过的根目录,
/// 以及缺(或空写)`description` 的 skill(列给模型的是首行正文或空)、空写 `name` 的 skill
/// (以目录名代替)。失败、跳过与缺描述都必须可见——
/// 静默丢 skill 或静默降级正是兼容问题最难排查的形态。
pub fn writeSkillsReport(w: *std.Io.Writer, app: *const app_mod.App) std.Io.Writer.Error!void {
    const snapshot = app.skill_runtime.currentSnapshot() orelse {
        try w.writeAll("Skills unavailable (catalog not loaded; run with METACODES_LOG=warn for the reason)\n");
        return;
    };
    if (snapshot.skills.len == 0 and snapshot.issues.len == 0 and snapshot.skipped_sources.len == 0) {
        try w.print(
            \\No skills installed. Put <name>/SKILL.md under any of:
            \\  {s}/skills  ~/.agents/skills  ~/.claude/skills  ~/.codex/skills
            \\  <project>/.metacodes/skills  .agents/skills  .claude/skills  .codex/skills
            \\
        , .{app.stateRoot()});
        return;
    }
    try w.print("Skills ({d}):\n", .{snapshot.skills.len});
    for (snapshot.skills) |record| {
        const scope = switch (record.source_scope) {
            .enterprise => "enterprise",
            .personal => "user",
            .project => "project",
            .plugin => "plugin",
        };
        const flags = if (record.definition.disable_model_invocation)
            " [manual only]"
        else if (!record.definition.user_invocable)
            " [model only]"
        else
            "";
        // A `skillOverrides` state other than the default, as settings spell it.
        const override = app.skill_runtime.overrideState(record.invocation_name);
        var line_buf: [96]u8 = undefined;
        try w.print("  \x1b[36m/{s}\x1b[0m \x1b[2m({s}{s}{s}{s})\x1b[0m {s}\n", .{
            record.invocation_name,
            scope,
            flags,
            if (override == .on) "" else " · ",
            if (override == .on) "" else override.wireName(),
            oneLine(&line_buf, record.definition.description),
        });
        try w.print("    \x1b[2m{s}\x1b[0m\n", .{record.live_dir orelse record.source_root});
    }
    var undescribed: usize = 0;
    for (snapshot.skills) |record| undescribed += @intFromBool(record.definition.description_source != .frontmatter);
    if (undescribed != 0) {
        try w.print("\x1b[33mNo description ({d}):\x1b[0m\n", .{undescribed});
        for (snapshot.skills) |record| {
            var line_buf: [96]u8 = undefined;
            // A blank `description` is read as absent; say which one it was.
            const lack = if (record.definition.warnings.contains(.blank_description))
                "has a blank `description`"
            else
                "has no `description`";
            switch (record.definition.description_source) {
                .frontmatter => {},
                .body_first_line => try w.print("  /{s}: SKILL.md {s}; listings show its first line instead: \"{s}\"\n", .{
                    record.invocation_name,
                    lack,
                    oneLine(&line_buf, record.definition.description),
                }),
                .missing => try w.print("  /{s}: SKILL.md {s}; listings say nothing about when to use it\n", .{ record.invocation_name, lack }),
            }
        }
    }
    var unnamed: usize = 0;
    for (snapshot.skills) |record| unnamed += @intFromBool(record.definition.warnings.contains(.blank_name));
    if (unnamed != 0) {
        try w.print("\x1b[33mBlank name ({d}):\x1b[0m\n", .{unnamed});
        for (snapshot.skills) |record| {
            if (record.definition.warnings.contains(.blank_name))
                try w.print("  /{s}: SKILL.md has a blank `name`; the directory name stands in\n", .{record.invocation_name});
        }
    }
    if (snapshot.issues.len != 0) {
        try w.print("\x1b[33mNot loaded ({d}):\x1b[0m\n", .{snapshot.issues.len});
        for (snapshot.issues) |issue| {
            try w.print("  {s}: {s}{s}{s}\n", .{
                issue.invocation_name orelse "(invalid name)",
                @tagName(issue.code),
                if (issue.reason != null) " / " else "",
                if (issue.reason) |reason| @tagName(reason) else "",
            });
        }
    }
    for (snapshot.skipped_sources) |skipped| {
        try w.print("\x1b[33mSkipped skills root\x1b[0m {s} ({s})\n", .{
            skipped.root,
            switch (skipped.reason) {
                .unreadable => "unreadable",
                .scan_limit => "too many entries to scan",
            },
        });
    }
}

/// /hooks:生效的 hook(按事件)与最近一次加载发现的每一处坏配置。格式错的 hook 不会报错,
/// 只会永不触发——这里是用户看见"为什么没触发"的地方。
pub fn writeHooksReport(w: *std.Io.Writer, app: *const app_mod.App) std.Io.Writer.Error!void {
    const hooks_mod = @import("metacodes-internal").permission.hooks;
    const problems: []const hooks_mod.Problem = if (app.hook_diagnostics) |*diag| diag.items() else &.{};
    const sources = "<project>/.claude/settings.json and ~/.claude/settings.json";
    if (app.hooks == null and problems.len == 0) {
        try w.print("No hooks configured. metacodes reads \"hooks\" from {s}.\n", .{sources});
        try w.print("Events: {s}\n", .{hooks_mod.EVENT_LIST});
        return;
    }
    if (app.hooks) |*set| {
        try w.print("Hooks (from {s}):\n", .{sources});
        for (std.enums.values(hooks_mod.Event)) |event| {
            const entries = set.entries(event);
            if (entries.len == 0) continue;
            try w.print("  \x1b[36m{s}\x1b[0m\n", .{@tagName(event)});
            for (entries) |entry| {
                const tool_event = event == .PreToolUse or event == .PostToolUse;
                for (entry.commands, 0..) |command, index| {
                    try w.print("    {s}{s}{s}{s}", .{
                        if (tool_event) "[" else "",
                        if (tool_event) entry.matcher else "",
                        if (tool_event) "] " else "",
                        command,
                    });
                    const timeout_ms = entry.timeoutMs(index);
                    if (index < entry.timeouts_ms.len and entry.timeouts_ms[index] > 0)
                        try w.print(" \x1b[2m(timeout {d} s)\x1b[0m", .{@divTrunc(timeout_ms, 1000)});
                    try w.writeByte('\n');
                }
                if (entry.commands.len == 0) try w.print("    {s}{s}{s}\x1b[2m(no commands)\x1b[0m\n", .{
                    if (tool_event) "[" else "",
                    if (tool_event) entry.matcher else "",
                    if (tool_event) "] " else "",
                });
            }
        }
    } else {
        try w.writeAll("No hooks loaded.\n");
    }
    if (problems.len != 0) {
        try w.print("\x1b[33mProblems ({d}):\x1b[0m\n", .{problems.len});
        for (problems) |problem| {
            try w.print("  \x1b[33m!\x1b[0m {s}{s}{s}: {s}\n", .{
                problem.source,
                if (problem.location.len != 0) " " else "",
                problem.location,
                problem.message,
            });
        }
    }
}

const CONFIG_PROBLEMS_PREFIX = "config issues: ";

/// "config issues: 2 hooks, 1 skill · see /hooks /skills" for the startup banner
/// and `/doctor`; "" when there is nothing to report.
pub fn formatConfigProblems(buf: []u8, problems: app_mod.App.ConfigProblems) []const u8 {
    if (problems.total() == 0) return "";
    const Part = struct { count: usize, noun: []const u8, command: []const u8 };
    const parts = [_]Part{
        .{ .count = problems.hooks, .noun = "hook", .command = "/hooks" },
        .{ .count = problems.skills, .noun = "skill", .command = "/skills" },
        .{ .count = problems.agents, .noun = "agent", .command = "/agents" },
    };
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(CONFIG_PROBLEMS_PREFIX) catch {};
    var first = true;
    for (parts) |part| {
        if (part.count == 0) continue;
        w.print("{s}{d} {s}{s}", .{ if (first) "" else ", ", part.count, part.noun, if (part.count == 1) "" else "s" }) catch {};
        first = false;
    }
    w.writeAll(" · see") catch {};
    for (parts) |part| {
        if (part.count != 0) w.print(" {s}", .{part.command}) catch {};
    }
    return w.buffered();
}

/// Collapse whitespace and cut at a UTF-8 boundary to fit `buf` (display only).
fn oneLine(buf: []u8, text: []const u8) []const u8 {
    var len: usize = 0;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        const need = word.len + @intFromBool(len != 0);
        if (len + need > buf.len) {
            var room = buf.len - len;
            if (len != 0 and room != 0) {
                buf[len] = ' ';
                len += 1;
                room -= 1;
            }
            var take = @min(room, word.len);
            while (take > 0 and take < word.len and (word[take] & 0xc0) == 0x80) take -= 1;
            @memcpy(buf[len .. len + take], word[0..take]);
            len += take;
            break;
        }
        if (len != 0) {
            buf[len] = ' ';
            len += 1;
        }
        @memcpy(buf[len .. len + word.len], word);
        len += word.len;
    }
    return buf[0..len];
}

/// /mcp:每个配置来源里的 MCP server 及其启动结果(已连接/失败原因/协议版本/工具数/日志),
/// 待批准的项目级 server、被禁用的名字与配置问题。失败必须可见——启动期只打 warn 日志
/// 而默认日志级别看不到,这里是用户唯一的排查入口。
fn handleMcp(app: *app_mod.App) !void {
    app.mcp_status.acknowledged.store(true, .release);
    // Every server has reported: register them now (this thread, no Run in
    // flight), so the report below has their tool counts.
    if (app.startupSettled()) app.publishMcpServers() catch |err| {
        cmd_output.print("{s}MCP tools could not be registered: {s}{s}\n", .{ session_theme.theme.danger, @errorName(err), session_theme.theme.reset });
    };
    if (app.mcpStartupInFlight()) |startup| return printMcpConnecting(app, startup);
    const report = app.mcp_report;
    if (report.servers.len == 0 and report.pending.len == 0 and report.problems.len == 0) {
        cmd_output.print(
            \\MCP servers: (none configured)
            \\
            \\metacodes reads, highest precedence first:
            \\  {s}/config.json  {{"mcpServers": {{"name": {{"command": "npx", "args": ["-y", "pkg"]}}}}}}
            \\  ~/.claude.json (Claude Code user/local), <project>/.mcp.json (needs approval)
            \\  ~/.codex/config.toml [mcp_servers.<name>] (Codex)
            \\
        , .{app.stateRoot()});
        return;
    }
    cmd_output.print("MCP servers ({d}):\n", .{report.servers.len});
    for (report.servers) |server| printMcpServer(app, server);
    for (report.pending) |pending| {
        switch (pending.reason) {
            .needs_approval => cmd_output.print("  \x1b[33m○\x1b[0m \x1b[36m{s}\x1b[0m  awaiting approval (project {s}); add \"{s}\" to \"enabledMcpjsonServers\" in {s}/config.json\n", .{
                pending.name, pending.origin_path, pending.name, app.stateRoot(),
            }),
            .rejected => cmd_output.print("  \x1b[2m○ {s}  rejected (disabledMcpjsonServers)\x1b[0m\n", .{pending.name}),
        }
    }
    for (report.disabled) |name| cmd_output.print("  \x1b[2m○ {s}  disabled\x1b[0m\n", .{name});
    for (report.problems) |problem| {
        cmd_output.print("  \x1b[33m!\x1b[0m {s}{s}{s}: {s}\n", .{
            problem.origin_path,
            if (problem.server.len != 0) " / " else "",
            problem.server,
            problem.message,
        });
    }
}

fn printMcpServer(app: *const app_mod.App, server: app_mod.McpServerStatus) void {
    switch (server.state) {
        .connected => cmd_output.print("  \x1b[32m●\x1b[0m \x1b[36m{s}\x1b[0m  {d} tools as mcp__{s}__*  \x1b[2m(MCP {s}; {s})\x1b[0m\n", .{
            server.name, server.tool_count, server.name, server.protocol, server.origin.label(),
        }),
        .failed => cmd_output.print("  \x1b[31m✗\x1b[0m \x1b[36m{s}\x1b[0m  {s}  \x1b[2m({s})\x1b[0m\n", .{
            server.name, server.detail, server.origin.label(),
        }),
        .needs_auth => cmd_output.print("  \x1b[33m!\x1b[0m \x1b[36m{s}\x1b[0m  needs authentication: {s}  \x1b[2m({s})\x1b[0m\n", .{
            server.name, server.detail, server.origin.label(),
        }),
        .connecting => cmd_output.print("  \x1b[2m◌\x1b[0m \x1b[36m{s}\x1b[0m  connecting…  \x1b[2m({s})\x1b[0m\n", .{
            server.name, server.origin.label(),
        }),
        .not_loaded => cmd_output.print("  \x1b[33m○\x1b[0m \x1b[36m{s}\x1b[0m  {s}  \x1b[2m({s})\x1b[0m\n", .{
            server.name, server.detail, server.origin.label(),
        }),
    }
    cmd_output.print("      \x1b[2m{s}{s}{s}\x1b[0m\n", .{
        server.origin_path,
        if (server.log_path.len != 0) "  log: " else "",
        server.log_path,
    });
    for (app.mcp_sessions.items) |entry| {
        if (std.mem.eql(u8, entry.name, server.name) and entry.client.tools_changed.load(.acquire))
            cmd_output.print("      \x1b[33mthe server changed its tools; the new list is loaded before the next request\x1b[0m\n", .{});
    }
}

fn parseMcpReconnect(rest: []const u8) ?app_mod.McpReconnectTarget {
    var words = std.mem.tokenizeAny(u8, rest, " \t");
    const verb = words.next() orelse return null;
    if (!std.mem.eql(u8, verb, "reconnect")) return null;
    const name = words.next() orelse return .unconnected;
    if (words.next() != null) return null;
    return .{ .server = name };
}

fn handleMcpReconnect(host: *const TurnHost, target: app_mod.McpReconnectTarget) !void {
    const app = host.app;
    if (!try awaitMcpServers(host)) return;
    const begun = app.beginMcpReconnect(target) catch |err| {
        switch (err) {
            error.McpDisabled => cmd_output.print("MCP servers are off in this session.\n", .{}),
            error.McpStartupInProgress => cmd_output.print("MCP servers are still connecting (see /mcp).\n", .{}),
            error.OutOfMemory => return error.OutOfMemory,
        }
        return;
    };
    switch (begun) {
        .all_connected => {
            app.mcp_status.acknowledged.store(true, .release);
            if (app.mcp_report.servers.len == 0)
                cmd_output.print("No MCP servers configured (see /mcp; `{s} mcp add` adds one).\n", .{app.commandName()})
            else
                cmd_output.print("Every configured MCP server is connected; `/mcp reconnect <server>` restarts one.\n", .{});
        },
        .not_configured => |reason| {
            const name = target.server;
            switch (reason) {
                .unknown => cmd_output.print("No MCP server named '{s}' is configured (see /mcp; `{s} mcp add` adds one).\n", .{ name, app.commandName() }),
                .awaiting_approval => cmd_output.print("'{s}' is a project server awaiting approval; add \"{s}\" to \"enabledMcpjsonServers\" in {s}/config.json, then reconnect.\n", .{ name, name, app.stateRoot() }),
                .rejected => cmd_output.print("'{s}' is rejected by disabledMcpjsonServers.\n", .{name}),
                .disabled => cmd_output.print("'{s}' is disabled in the MCP configuration.\n", .{name}),
            }
        },
        .connecting => |names| {
            if (!try awaitMcpConnects(host, .reconnect)) return;
            app.mcp_status.acknowledged.store(true, .release);
            cmd_output.print("Reconnected {d} MCP {s}:\n", .{ names.len, if (names.len == 1) "server" else "servers" });
            for (names) |name| {
                for (app.mcp_report.servers) |server| {
                    if (std.mem.eql(u8, server.name, name)) printMcpServer(app, server);
                }
            }
        },
    }
}

/// `/mcp` while the servers are still connecting: each one's state so far.
/// A connected server's tools are registered when the first message is
/// sent (or `/mcp` runs again after every server has reported).
fn printMcpConnecting(app: *const app_mod.App, startup: *const @import("metacodes-runner").app.mcp_startup.Startup) void {
    const failure_detail = @import("metacodes-runner").app.mcp_startup.failureDetail;
    const now = util_time.nowMs();
    cmd_output.print("MCP servers ({d}), connecting:\n", .{startup.jobs.len});
    for (startup.jobs) |*job| {
        const name = job.server.name;
        const origin = job.server.origin.label();
        if (!job.isSettled()) {
            cmd_output.print("  \x1b[2m◌\x1b[0m \x1b[36m{s}\x1b[0m  connecting… {d}s  \x1b[2m({s})\x1b[0m\n", .{
                name, @divTrunc(@max(now - job.started_ms, 0), 1000), origin,
            });
            continue;
        }
        switch (job.result) {
            .pending => {},
            .kept => for (app.mcp_report.servers) |server| {
                if (std.mem.eql(u8, server.name, name)) printMcpServer(app, server);
            },
            .connected => cmd_output.print("  \x1b[32m●\x1b[0m \x1b[36m{s}\x1b[0m  connected; its tools load with your first message  \x1b[2m({s})\x1b[0m\n", .{ name, origin }),
            .failed => |err| if (err == error.McpAuthRequired)
                cmd_output.print("  \x1b[33m!\x1b[0m \x1b[36m{s}\x1b[0m  needs authentication: {s}  \x1b[2m({s})\x1b[0m\n", .{ name, failure_detail(err, job), origin })
            else
                cmd_output.print("  \x1b[31m✗\x1b[0m \x1b[36m{s}\x1b[0m  {s}  \x1b[2m({s})\x1b[0m\n", .{ name, failure_detail(err, job), origin }),
        }
    }
    for (startup.pending) |pending| if (pending.reason == .needs_approval)
        cmd_output.print("  \x1b[33m○\x1b[0m \x1b[36m{s}\x1b[0m  awaiting approval (project {s}); add \"{s}\" to \"enabledMcpjsonServers\" in {s}/config.json\n", .{
            pending.name, pending.origin_path, pending.name, app.stateRoot(),
        });
}

/// /agents:列出已加载的 subagent 定义(builtin / personal / project / plugin),缺 `description`
/// 的 agent(Task 工具按描述列出,模型据此决定委托),以及没加载成的 agent 文件。
pub fn writeAgentsReport(w: *std.Io.Writer, app: *const app_mod.App) std.Io.Writer.Error!void {
    const failures = app.agents.load_failures.items;
    if (app.agents.len() == 0 and failures.len == 0) {
        try w.writeAll("(no subagents loaded)\n");
        return;
    }

    // 按来源分组打印
    const origins = [_]struct { tag: []const u8, label: []const u8, color: []const u8 }{
        .{ .tag = "builtin", .label = "Built-in", .color = "\x1b[33m" },
        .{ .tag = "personal", .label = "Personal", .color = "\x1b[36m" },
        .{ .tag = "project", .label = "Project", .color = "\x1b[32m" },
        .{ .tag = "plugin", .label = "Plugin", .color = "\x1b[35m" },
        .{ .tag = "cli", .label = "CLI", .color = "\x1b[34m" },
    };

    try w.print("\x1b[1mAvailable subagents ({d})\x1b[0m\n", .{app.agents.len()});
    for (origins) |og| {
        var first = true;
        for (app.agents.agents.items) |*a| {
            if (!std.mem.eql(u8, @tagName(a.origin), og.tag)) continue;
            if (first) {
                try w.print("\n{s}{s}\x1b[0m:\n", .{ og.color, og.label });
                first = false;
            }
            // tools 提示
            const tools_label = if (a.tools.len == 0) "(inherits parent tools)" else "";
            try w.print("  \x1b[1m{s}\x1b[0m — {s}\n", .{ a.name, a.description });
            if (a.tools.len > 0) {
                try w.writeAll("    tools: ");
                for (a.tools, 0..) |t, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.writeAll(t);
                }
                try w.writeByte('\n');
            } else {
                try w.print("    {s}\n", .{tools_label});
            }
            if (a.disallowed_tools.len > 0) {
                try w.writeAll("    disallowed: ");
                for (a.disallowed_tools, 0..) |t, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.writeAll(t);
                }
                try w.writeByte('\n');
            }
            if (!std.mem.eql(u8, a.model, "inherit") and a.model.len > 0) {
                try w.print("    model: {s}\n", .{a.model});
            }
            if (a.permission_mode) |m| {
                const refused = !app.permission_ctx.modeAllowed(@import("../permission_names.zig").parse(@tagName(m)));
                try w.print("    permissionMode: {s}{s}\n", .{
                    @tagName(m),
                    if (refused) " \x1b[33m(disabled by settings; runs as default)\x1b[0m" else "",
                });
            }
            if (a.preload_skills.len > 0) {
                try w.writeAll("    preloaded skills: ");
                for (a.preload_skills, 0..) |s, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.writeAll(s);
                }
                try w.writeByte('\n');
            }
            if (a.source_path.len > 0) {
                try w.print("    \x1b[2msource: {s}\x1b[0m\n", .{a.source_path});
            }
        }
    }

    const undescribed = app.agents.missingDescriptionCount();
    if (undescribed != 0) {
        try w.print("\n\x1b[33mNo description ({d}):\x1b[0m\n", .{undescribed});
        for (app.agents.agents.items) |*a| {
            if (!@TypeOf(app.agents).missingDescription(a)) continue;
            try w.print("  {s}: no `description` in {s}; the model cannot tell when to delegate to it\n", .{ a.name, a.source_path });
        }
    }
    if (failures.len != 0) {
        try w.print("\n\x1b[33mNot loaded ({d}):\x1b[0m\n", .{failures.len});
        for (failures) |failure| try w.print("  {s}: {s}\n", .{ failure.path, failure.reason });
    }

    try w.writeAll(
        \\
        \\Use via the `Task` tool: `Task(subagent_type="<name>", description="...", prompt="...")`.
        \\
    );
}

/// /permissions：显示当前权限模式 + 已从 config.json 加载的细粒度规则。
fn handlePermissions(app: *app_mod.App) void {
    cmd_output.print("Permission mode: {s} · Shift+Tab to cycle\n", .{modeName(app.permission_ctx.modeValue())});
    if (app.rule_set) |rs| {
        if (rs.rules.items.len == 0) {
            cmd_output.print("Rules: none\n", .{});
        } else {
            cmd_output.print("Rules ({d}):\n", .{rs.rules.items.len});
            for (rs.rules.items) |r| {
                const dec = switch (r.decision) {
                    .allow => "allow",
                    .deny => "deny",
                    .ask => "ask",
                };
                cmd_output.print("  [{s}] tool={s}", .{ dec, r.tool });
                if (r.command_prefix) |p| cmd_output.print(" command_prefix=\"{s}\"", .{p});
                if (r.path_glob) |g| cmd_output.print(" path_glob=\"{s}\"", .{g});
                cmd_output.print("\n", .{});
            }
        }
    } else {
        cmd_output.print("Rules: none · add permissions.allow/ask/deny to .claude/settings.json\n", .{});
    }

    // 新 schema settings 层(permissions.allow/ask/deny)
    if (app.settings) |*s| {
        if (s.layers.len != 0) cmd_output.print("Settings layers ({d}):\n", .{s.layers.len});
        for (s.layers) |L| {
            cmd_output.print("  [{s}] allow={d} ask={d} deny={d}\n", .{
                @tagName(L.source), L.allow.len, L.ask.len, L.deny.len,
            });
            for (L.allow) |r| cmd_output.print("      allow: {s}\n", .{r.raw});
            for (L.ask) |r| cmd_output.print("      ask:   {s}\n", .{r.raw});
            for (L.deny) |r| cmd_output.print("      deny:  {s}\n", .{r.raw});
            for (L.additional_directories) |d| cmd_output.print("      +dir:  {s}\n", .{d});
        }
        if (s.isBypassDisabled()) cmd_output.print("  disableBypassPermissionsMode: true\n", .{});
        if (s.isAutoModeDisabled()) cmd_output.print("  disableAutoMode: true\n", .{});
    }
}

/// /theme:列当前 / 切预设(dark / light / mono / auto)
fn handleTheme(app: *app_mod.App, rest: []const u8) void {
    const theme_mod = @import("tui/theme.zig");
    if (rest.len == 0) {
        cmd_output.print("Theme: {s}\n", .{theme_mod.variantName(session_theme.variant)});
        cmd_output.print("Available: auto, dark, light, mono · /theme <name> to switch\n", .{});
        return;
    }
    // U11:解析+设置经 SessionService.setTheme(canonical),渲染留此。
    var svc = session_service.SessionService.init(app);
    const o = svc.setTheme(rest);
    if (o.kind == .err) {
        cmd_output.print("Unknown theme '{s}'. Available: auto, dark, light, mono\n", .{rest});
        return;
    }
    cmd_output.print("Theme set to {s}\n", .{theme_mod.variantName(session_theme.variant)});
    switch (o.data) {
        .err_name => |e| cmd_output.print("{s}Not saved: {s}{s}\n", .{ session_theme.theme.warn, e, session_theme.theme.reset }),
        else => {},
    }
}

/// `/terminal-setup [restore | status]` (#386): bind Shift+Enter to a newline
/// in this terminal's own settings (`app/terminal_setup/setup.zig`), undo it,
/// or say what it would change. A VS Code binding takes effect at once, so the
/// footer hint follows the result; Apple Terminal's waits for a restart.
fn handleTerminalSetup(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) void {
    const terminal_setup = @import("../app/terminal_setup/setup.zig");
    const action: terminal_setup.Action = if (rest.len == 0)
        .install
    else if (std.mem.eql(u8, rest, "restore") or std.mem.eql(u8, rest, "--restore"))
        .restore
    else if (std.mem.eql(u8, rest, "status") or std.mem.eql(u8, rest, "--dry-run"))
        .preview
    else {
        cmd_output.print("Usage: /terminal-setup [restore | status]\n", .{});
        return;
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const env = terminal_setup.Env.fromProcess(arena_state.allocator()) catch {
        cmd_output.print("{s}Terminal setup: out of memory{s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
        return;
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const report = terminal_setup.run(allocator, .{
        .env = env,
        .state_root = app.stateRoot(),
        .now_unix = util_time.nowUnix(),
        .terminal_pid = @import("../app/terminal_setup/apple_terminal.zig").runningTerminalPid(arena_state.allocator(), app.io),
        .keyboard_protocol = input.shouldEnableKittyKeyboard(),
        .restore_hint = "/terminal-setup restore (or metacodes terminal-setup --restore)",
    }, .{ .action = action }, &out.writer);
    cmd_output.print("{s}", .{out.written()});
    if (report.binding_live) |live| input.recordNewlineBinding(live);
}

/// libc system(3)(0.16 std.c 无绑定):fork + /bin/sh -c + waitpid,stdio 继承父进程。
/// 用于 /memory edit 启动交互式 $EDITOR(需继承 tty,Bash 工具捕获输出不适用)。
extern "c" fn system(command: [*:0]const u8) c_int;
fn c_system(command: [*:0]const u8) c_int {
    return system(command);
}

/// /memory:列出记忆文件槽位 + 用 $EDITOR 打开(对齐 cc /memory MemoryFileSelector)。
///   /memory               列出所有记忆文件槽位(User/Project/Local CLAUDE.md + 自动记忆目录)
///   /memory edit <slot>   用 $VISUAL/$EDITOR 打开指定槽位(user|project|local|auto);不存在则创建
/// 旧的 `/memory add <text>` 写 ~/.metacodes/memory.md 已废弃——那条链从不注入模型(死记忆),
/// 现对齐 cc:记忆 = CLAUDE.md 链(人写)+ memdir 自动记忆(模型写),都已真正喂给模型。
fn handleMemory(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    const home = app.homeDir();
    const cwd = app.cwdAbs();

    if (std.mem.eql(u8, rest, "edit") or std.mem.startsWith(u8, rest, "edit ")) {
        const slot = std.mem.trim(u8, rest[4..], " \t");
        return editMemorySlot(app, allocator, home, cwd, slot);
    }

    // 列出槽位
    cmd_output.print("Memory files (edit with: /memory edit <slot>):\n", .{});
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;

    if (home.len > 0) {
        const up = std.fmt.bufPrint(&pbuf, "{s}/.claude/CLAUDE.md", .{home}) catch "";
        printMemorySlot("user", up, "your global instructions for all projects");
    }
    if (cwd.len > 0) {
        var b2: [std.fs.max_path_bytes]u8 = undefined;
        const pp = std.fmt.bufPrint(&b2, "{s}/CLAUDE.md", .{cwd}) catch "";
        printMemorySlot("project", pp, "project instructions, checked into the repo");
        var b3: [std.fs.max_path_bytes]u8 = undefined;
        const lp = std.fmt.bufPrint(&b3, "{s}/CLAUDE.local.md", .{cwd}) catch "";
        printMemorySlot("local", lp, "private project instructions, gitignored");
    }
    if (app.memdir_abs.len > 0) {
        var b4: [std.fs.max_path_bytes]u8 = undefined;
        const ap = std.fmt.bufPrint(&b4, "{s}/MEMORY.md", .{app.memdir_abs}) catch "";
        printMemorySlot("auto", ap, "auto-memory index (model-managed, persists across sessions)");
    }
}

fn printMemorySlot(slot: []const u8, path: []const u8, desc: []const u8) void {
    if (path.len == 0) return;
    const exists = blk: {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (path.len + 1 > buf.len) break :blk false;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        break :blk pfs.exists(@ptrCast(&buf));
    };
    const tag = if (exists) "        " else " (new)  ";
    cmd_output.print("  \x1b[36m{s: <8}\x1b[0m{s}{s}\n    \x1b[2m{s}\x1b[0m\n", .{ slot, tag, path, desc });
}

/// 解析 slot → 路径,mkdir 父目录,$VISUAL/$EDITOR 打开(对齐 cc editFileInEditor)。
fn editMemorySlot(app: *app_mod.App, allocator: std.mem.Allocator, home: []const u8, cwd: []const u8, slot: []const u8) !void {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path: []const u8 = blk: {
        if (std.mem.eql(u8, slot, "user")) {
            if (home.len == 0) return cmd_output.print("HOME not set\n", .{});
            break :blk std.fmt.bufPrint(&pbuf, "{s}/.claude/CLAUDE.md", .{home}) catch return;
        } else if (std.mem.eql(u8, slot, "project")) {
            if (cwd.len == 0) return cmd_output.print("no cwd\n", .{});
            break :blk std.fmt.bufPrint(&pbuf, "{s}/CLAUDE.md", .{cwd}) catch return;
        } else if (std.mem.eql(u8, slot, "local")) {
            if (cwd.len == 0) return cmd_output.print("no cwd\n", .{});
            break :blk std.fmt.bufPrint(&pbuf, "{s}/CLAUDE.local.md", .{cwd}) catch return;
        } else if (std.mem.eql(u8, slot, "auto")) {
            if (app.memdir_abs.len == 0) return cmd_output.print("auto-memory disabled\n", .{});
            break :blk std.fmt.bufPrint(&pbuf, "{s}/MEMORY.md", .{app.memdir_abs}) catch return;
        } else {
            return cmd_output.print("usage: /memory edit <user|project|local|auto>\n", .{});
        }
    };

    // mkdir 父目录(~/.claude 等可能不存在);创建空文件(保留已存在,wx 语义)。
    if (std.fs.path.dirname(path)) |d| @import("metacodes-base").util.fs.mkdirParents(d) catch {};
    {
        var zb: [std.fs.max_path_bytes]u8 = undefined;
        if (path.len + 1 <= zb.len) {
            @memcpy(zb[0..path.len], path);
            zb[path.len] = 0;
            // O_CREAT|O_EXCL:已存在不动,不存在建空。
            const fd = pfs.open(@ptrCast(&zb), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(std.c.mode_t, 0o644));
            if (fd >= 0) _ = pfs.close(fd);
        }
    }

    const editor = std.c.getenv("VISUAL") orelse std.c.getenv("EDITOR") orelse {
        cmd_output.print("$VISUAL/$EDITOR not set. File is at:\n  {s}\n", .{path});
        return;
    };
    const ed = std.mem.span(editor);
    // 安全(Linus #1):path 含 cwd/home,目录名可合法含 shell 元字符(空格/;/$/`/&&/$(...))。
    // 未引用直接进 system() 的 /bin/sh -c 就是命令注入(`/tmp/a;rm -rf ~` 这种目录名触发)。
    // 修:path 用单引号包死 + 转义内部单引号(`'`→`'\''`),shell 单引号内一切元字符失效。
    // editor 不引(允许 `$EDITOR="code -w"` 带参数;它来自用户自己的 env,信任级别高于 cwd)。
    const quoted_path = try shellQuoteSingle(allocator, path);
    defer allocator.free(quoted_path);
    const cmd = try std.fmt.allocPrintSentinel(allocator, "{s} {s}", .{ ed, quoted_path }, 0);
    defer allocator.free(cmd);
    const rc = c_system(cmd.ptr);
    if (rc != 0) {
        cmd_output.print("editor exited non-zero (rc={d}); file is at:\n  {s}\n", .{ rc, path });
        return;
    }
    cmd_output.print("\x1b[2medited {s} (restart or /model to reload into context)\x1b[0m\n", .{path});
}

/// POSIX shell 单引号转义:把 s 包成可安全嵌入 `/bin/sh -c` 的单引号字符串。
/// 规则:整体单引号包裹;内部每个 `'` 替成 `'\''`(闭引号→转义引号→重开引号)。
/// 单引号内 shell 不解释任何元字符,故除 `'` 外无需处理。返回 owned。
fn shellQuoteSingle(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (s) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

/// 启动 banner:圆角 box(对齐 cc 2.1.x)。版本 + 模型 + cwd 三行。
/// 非 TTY 退化为纯文本两行(pipe 友好)。box 内宽固定取 min(cols-2, 64)。
/// TTY 下先播启动动画(tui/splash.zig),定格的 "Metask Lab" 字标留在 box 上方;
/// main 已在 App.init 前起播的(`startSplash`)只等它定格。
fn printStartupBanner(app: *const app_mod.App, allocator: std.mem.Allocator, splash: Splash) void {
    switch (splash) {
        .playing => |bg| endSplash(bg, .wait),
        .not_started => if (platform_term.isatty(1)) playStartupSplash(app, allocator),
        .off => {},
    }
    var problems_buf: [160]u8 = undefined;
    const problems = formatConfigProblems(&problems_buf, app.configProblems());
    if (!platform_term.isatty(1)) {
        cmd_output.print("metacodes\nType your message or /help for commands\n", .{});
        if (problems.len != 0) cmd_output.print("{s}\n", .{problems});
        cmd_output.print("\n", .{});
        return;
    }
    printBanner(app);
}

/// The welcome box alone (no animation): startup draws it after the splash,
/// `/clear` draws it again on a cleared screen.
fn printBanner(app: *const app_mod.App) void {
    const th = session_theme.theme;
    var problems_buf: [160]u8 = undefined;
    const problems = formatConfigProblems(&problems_buf, app.configProblems());
    const cols: usize = blk: {
        if (platform_term.windowSize(1)) |sz| {
            if (sz.cols > 0) break :blk sz.cols;
        }
        break :blk 80;
    };
    // welcome 框宽度对齐输入分隔线:框总宽 = box_tl + inner×box_h + box_tr = inner+2,
    // 须等于输入分隔线宽 inner_w = cols-1(见 render_region.innerWidth)→ inner = cols-3。
    // 去掉旧的 64 封顶——宽窗口下旧版框 64 列、分隔线满宽,两条线不等长(用户实测割裂)。
    const inner: usize = if (cols > 3) cols - 3 else 60;

    const title = " metacodes v" ++ @import("metacodes-base").version.semver ++ " ";
    // 顶边框:╭─ metacodes ───…──╮
    cmd_output.print("{s}{s}{s}{s}", .{ th.accent, th.box_tl, th.box_h, title });
    var filled: usize = 1 + displayWidthAscii(title); // box_h(1) + title
    while (filled < inner) : (filled += 1) cmd_output.print("{s}", .{th.box_h});
    cmd_output.print("{s}{s}\n", .{ th.box_tr, th.reset });

    // 内容行:模型 + cwd。The model line says where its credential came
    // from, or that none is set up (#484).
    var model_line_buf: [256]u8 = undefined;
    printBannerLine(th, inner, app.bannerModelLine(&model_line_buf));
    printBannerLine(th, inner, app.cwdAbs());
    if (!app.kgStarting() and (app.kg == null or !(app.kg.?.ready))) {
        const kind = if (app.kg) |*kg| @tagName(kg.degradedKind() orelse .unconfigured) else "unconfigured";
        var kg_line: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&kg_line, "KG unavailable: {s} · metacodes doctor", .{kind}) catch "KG unavailable: unconfigured · metacodes doctor";
        printBannerLine(th, inner, text);
    }
    if (problems.len != 0) printBannerLine(th, inner, problems);

    // 底边框。
    cmd_output.print("{s}{s}", .{ th.accent, th.box_bl });
    var k: usize = 0;
    while (k < inner) : (k += 1) cmd_output.print("{s}", .{th.box_h});
    cmd_output.print("{s}{s}\n\n", .{ th.box_br, th.reset });
}

/// 启动动画:门控(TTY 两端/METACODES_NO_STARTUP_ANIMATION/config.json startupAnimation/
/// TERM=dumb/终端太小)由 splash_player.decide 判定;任意键跳到定格帧。结果只进 debug 日志。
fn playStartupSplash(app: *const app_mod.App, allocator: std.mem.Allocator) void {
    const plan = splashPlan(allocator, app.stateRoot()) orelse return;
    const style = splashStyle(session_theme.variant);
    logSplash(splash_player.play(allocator, plan, style, splashSeed()), plan, style.mode);
}

/// The splash's plan for this terminal, or null (logged) when its gate keeps it off.
fn splashPlan(allocator: std.mem.Allocator, state_root: []const u8) ?splash_player.Plan {
    const config = if (state_root.len > 0) @import("tui/config.zig").loadStartupAnimation(allocator, state_root) else null;
    return switch (splash_player.decide(splash_player.gateFromEnv(config))) {
        .skip => |why| {
            @import("metacodes-base").util.log.debug("splash", "skipped: {s}", .{@tagName(why)});
            return null;
        },
        .play => |plan| plan,
    };
}

fn splashStyle(variant: tui_theme.Variant) @import("tui/splash.zig").Style {
    return splash_player.styleFor(variant, tui_term_root.detectFromEnv(1));
}

fn splashSeed() u64 {
    return @truncate(@as(u128, @bitCast(util_time.nowNs())));
}

/// banner 一行内容:│ + inner 列(2 空格缩进 + text + 右补空格)+ │。
/// inner 列宽 == 顶/底边框的 box_h 数,保证左右竖线对齐。
fn printBannerLine(th: anytype, inner: usize, text: []const u8) void {
    const pad_left = 2;
    const avail = if (inner > pad_left) inner - pad_left else 0; // text 最多占 inner-2 列
    const shown = if (displayWidthAscii(text) > avail) prefixToDisplayWidth(text, avail) else text;
    cmd_output.print("{s}{s}{s}  {s}", .{ th.accent, th.box_v, th.reset, shown });
    // 右补空格,使 pad_left + shown_width + fill == inner,再竖线。
    var w: usize = pad_left + displayWidthAscii(shown);
    while (w < inner) : (w += 1) cmd_output.print(" ", .{});
    cmd_output.print("{s}{s}{s}\n", .{ th.accent, th.box_v, th.reset });
}

/// 粗略显示宽(ASCII 1/字;非 ASCII 字节按 UTF-8 估算——banner 文本多为路径/模型名,ASCII 为主)。
fn displayWidthAscii(s: []const u8) usize {
    return @import("tui/term.zig").displayWidth(s);
}

fn prefixToDisplayWidth(s: []const u8, max_cols: usize) []const u8 {
    const term = @import("tui/term.zig");
    var i: usize = 0;
    var cols: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const width = if (n > 1 and n <= s.len - i and std.unicode.utf8ValidateSlice(s[i .. i + n]))
            term.displayWidth(s[i .. i + n])
        else
            1;
        if (width > max_cols - cols) break;
        cols += width;
        i += if (n > 1 and n <= s.len - i and std.unicode.utf8ValidateSlice(s[i .. i + n])) n else 1;
    }
    return s[0..i];
}

/// 启动建议:`git log` 找到的最近改动文件,给一条灰色提示。git 失败、没在时限内答复则静默。
fn printStartupSuggestion(git: *StartupSuggestionGit) void {
    const out = git.take() orelse return;
    defer std.heap.c_allocator.free(out);
    // 取第一个非空行作为最近改动文件
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        const f = std.mem.trim(u8, line, " \t\r");
        if (f.len == 0) continue;
        cmd_output.print("\x1b[2m  suggestion: explain or improve {s}\x1b[0m\n\n", .{f});
        return;
    }
}

/// How long the first prompt waits for the startup suggestion's `git log`,
/// counted from the start of the REPL; past it this session has no
/// suggestion. The capture runs git with an empty environment, so on macOS
/// it is `/usr/bin/git`, Xcode's shim: 20-40 ms warm on macOS 26, 15 and 15
/// Intel runners (3 ms on Linux), but 1.1-2.5 s while the xcrun cache is
/// cold, when its first calls run `xcodebuild -license check` and `-find
/// git`. The old code waited for it up to 2 s (2026-10-29).
const STARTUP_SUGGESTION_WAIT_MS: i64 = 250;

/// How long the suggestion's git may run in the background after the first
/// prompt stopped waiting for it. A cold shim killed before it finishes
/// never writes its cache (measured: killed at 250 ms three times, the next
/// call still took 1.1-1.8 s), so every later start would find it cold
/// again and never show a suggestion. The old 2 s limit cut the slowest
/// ones off too (2.2-2.5 s on a macOS 15 Intel runner). Let run to its end,
/// it warms, and the next start has the suggestion.
const STARTUP_SUGGESTION_GIT_LIMIT_MS: u64 = 10_000;

/// The startup suggestion's `git log`, on a thread of its own from the start
/// of the REPL (it runs while the banner prints). `take` waits for its answer
/// until STARTUP_SUGGESTION_WAIT_MS; a git still running then goes on, up to
/// STARTUP_SUGGESTION_GIT_LIMIT_MS, and `finish` stops it when the REPL ends
/// (the capture kills its process group), so none outlives the session.
const StartupSuggestionGit = struct {
    mutex: platform_sync.Mutex = .{},
    cond: platform_sync.Condition = .{},
    /// Raised by `finish`; the capture checks it while it waits on git.
    stop: @import("metacodes-base").util.abort.AbortSignal = .init(),
    thread: ?std.Thread = null,
    started_ms: i64 = 0,
    done: bool = false,
    /// git's stdout (c_allocator) once done, until `take` hands it over.
    out: ?[]u8 = null,

    fn start(self: *StartupSuggestionGit) void {
        self.started_ms = util_time.nowMs();
        self.thread = @import("platform").thread.spawn(.full, fetch, .{self}) catch null;
    }

    fn fetch(self: *StartupSuggestionGit) void {
        const argv = [_]?[*:0]const u8{ "/usr/bin/env", "git", "log", "-1", "--name-only", "--pretty=format:", null };
        const out = @import("metacodes-base").util.spawn.captureStdout(argv[0..], std.heap.c_allocator, &self.stop, STARTUP_SUGGESTION_GIT_LIMIT_MS, 0) catch null;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.out = out;
        self.done = true;
        self.cond.signal();
    }

    /// git's stdout if it answered in time (the caller frees it with
    /// c_allocator); null if it failed, was not started, or is still running.
    fn take(self: *StartupSuggestionGit) ?[]u8 {
        if (self.thread == null) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        const deadline = self.started_ms + STARTUP_SUGGESTION_WAIT_MS;
        while (!self.done) {
            const left = deadline - util_time.nowMs();
            if (left <= 0) return null;
            _ = self.cond.timedWait(&self.mutex, @as(u64, @intCast(left)) * std.time.ns_per_ms);
        }
        const out = self.out;
        self.out = null;
        return out;
    }

    /// The REPL ends: a git still running is stopped, and an answer nobody
    /// took is freed. Waits at most one of the capture's polls (100 ms) and
    /// its kill.
    fn finish(self: *StartupSuggestionGit) void {
        const thread = self.thread orelse return;
        self.stop.abort(.timeout); // the capture reads only that it was raised
        thread.join();
        if (self.out) |out| std.heap.c_allocator.free(out);
    }
};

/// 取终端行数(失败回退 24)。
fn termRows() usize {
    if (platform_term.windowSize(1)) |sz| {
        if (sz.rows > 0) return sz.rows;
    }
    return 24;
}

/// Ctrl+G:把当前 buffer 写临时文件,开 $VISUAL/$EDITOR 编辑,读回。
/// 实现移到 input.externalEdit(与 AskUserQuestion preview note 共用),此处转发。
fn externalEdit(allocator: std.mem.Allocator, current: []const u8) ![]u8 {
    return input.externalEdit(allocator, current);
}

/// 杀所有 running 后台任务,返回杀掉的数量。
/// 停止选中 agent(registry.kill)。region.ui.phase.input.interaction.agents.sel 是 1-based agent index。
fn stopSelectedAgent(app: *app_mod.App, region: *render_region_mod.RenderRegion) !void {
    const reg = app.agentJobsPtr() orelse return;
    const sel = region.ui.phase.input.interaction.agents.sel;
    if (sel == 0) return;
    const allocator = app.allocator;
    // The switcher lists `agentJobScope()`, so stopping by its index must use
    // the same scope: a main session handed off with Ctrl+B is stoppable here.
    const scope = app.agentJobScope();
    const snaps = reg.snapshotJobsInScope(allocator, scope) catch return;
    defer agent_job_registry_mod.AgentJobRegistry.freeSnapshots(allocator, snaps);
    if (sel - 1 >= snaps.len) return;
    if (snaps[sel - 1].foreground) {
        reg.abortInScope(snaps[sel - 1].id, scope) catch {};
    } else {
        reg.killInScope(snaps[sel - 1].id, scope) catch {};
    }
    cmd_output.print("\r\x1b[2K\x1b[33m[stopped agent {s}]\x1b[0m\n", .{snaps[sel - 1].desc});
}

fn printTaskList(app: *app_mod.App) void {
    const tasks = app.tasks.tasks.items;
    cmd_output.print("\r\x1b[2K", .{}); // 清当前行
    if (tasks.len == 0) {
        cmd_output.print("\x1b[2m(no tasks)\x1b[0m\n", .{});
    } else {
        cmd_output.print("\x1b[1mTasks ({d}):\x1b[0m\n", .{tasks.len});
        var shown: usize = 0;
        for (tasks) |t| {
            if (t.status == .deleted) continue;
            if (shown >= 5) {
                cmd_output.print("  \x1b[2m... more\x1b[0m\n", .{});
                break;
            }
            const icon = switch (t.status) {
                .pending => "\x1b[90m○\x1b[0m", // 灰圈
                .in_progress => "\x1b[33m◐\x1b[0m", // 黄半
                .completed => "\x1b[32m✓\x1b[0m", // 绿勾:完成
                .deleted => unreachable,
            };
            cmd_output.print("  {s} {s}\n", .{ icon, t.subject });
            shown += 1;
        }
    }

    // 后台 subagent jobs(独立于 todo 任务):running/done/failed/killed。
    if (app.agent_jobs) |*reg| {
        const snaps = reg.snapshotJobsInScope(app.allocator, app.agentJobScope()) catch return;
        defer @import("metacodes-internal").core.agent_job_registry.AgentJobRegistry.freeSnapshots(app.allocator, snaps);
        if (snaps.len == 0) return;
        cmd_output.print("\x1b[1mSubagents ({d}):\x1b[0m\n", .{snaps.len});
        for (snaps) |s| {
            const icon = switch (s.status) {
                .running => "\x1b[33m◐\x1b[0m", // 黄半:跑
                .done => "\x1b[32m●\x1b[0m", // 绿实:完成
                .failed => "\x1b[31m✗\x1b[0m", // 红叉:失败
                .killed => "\x1b[90m○\x1b[0m", // 灰:终止
            };
            const label = if (s.desc.len > 0) s.desc else s.id;
            cmd_output.print("  {s} {s} \x1b[2m({d} turns, {d} tool calls)\x1b[0m\n", .{ icon, label, s.turns, s.tool_calls });
        }
    }
}

/// ! shell mode:执行 shell 命令,实时输出 + 加入对话上下文(不经模型审批/解释)。
fn handleShellMode(app: *app_mod.App, allocator: std.mem.Allocator, command: []const u8) !void {
    if (command.len == 0) return;
    // U11:业务核(Bash execute + 输出进对话上下文)经 SessionService.shellExec
    // (用户显式 ! = 授权;web/daemon 同源),stdout/stderr 渲染留此。
    var svc = session_service.SessionService.init(app);
    const result = svc.shellExec(allocator, command) catch |err| {
        cmd_output.print("\x1b[31m! error: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    defer allocator.free(result);

    // 显示 stdout/stderr(与回放的会话同一份排版,见 cmd_output.shellOutputText)。
    const text = try cmd_output.shellOutputText(allocator, session_theme.theme.dim, session_theme.theme.reset, result);
    defer allocator.free(text);
    cmd_output.print("{s}", .{text});
}

/// 检查到期 cron,逐个把其 prompt 作为 user message 注入并跑一轮 agent_loop。
fn fireDueCrons(host: *const TurnHost) !void {
    const app = host.app;
    const allocator = host.allocator;
    // Without a model a due prompt stays due (#484).
    if (app.unbound() != null) return;
    const due = app.cron_registry.collectDue(allocator, std.math.maxInt(usize)) catch return;
    defer {
        for (due) |p| allocator.free(p);
        allocator.free(due);
    }
    for (due) |prompt| {
        cmd_output.print("\x1b[2m[cron fired]\x1b[0m {s}\n", .{prompt});
        try app.conversation.appendText(.user, prompt);
        try runTurn(host, .macro, null);
    }
}

/// An interrupted turn, as Claude Code marks it: `⎿  Interrupted · What
/// should metacodes do instead?`, dim.
fn printInterrupted() void {
    const th = session_theme.theme;
    cmd_output.print("  {s}{s}  Interrupted · What should metacodes do instead?{s}\n", .{ th.dim, th.gutter, th.reset });
}

/// /resume：rest == "" 时列出最近 session；rest 是 session id 时加载。
/// Returns what a load restored, for the caller to report (and redraw); null
/// after a listing or a failure, which it reports itself.
fn handleResume(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !?app_mod.App.ResumedConversation {
    const state_dir = app.stateRoot();
    if (state_dir.len == 0) {
        cmd_output.print("no state root (HOME not set)\n", .{});
        return null;
    }

    const cwd = util_fs.getCwd(allocator) catch {
        cmd_output.print("getcwd failed\n", .{});
        return null;
    };
    defer allocator.free(cwd);

    if (rest.len == 0) {
        const list = transcript_mod.listSessions(cwd, .{ .path = state_dir }, allocator) catch |err| {
            cmd_output.print("listSessions failed: {s}\n", .{@errorName(err)});
            return null;
        };
        defer transcript_mod.freeSessionList(list, allocator);

        if (list.len == 0) {
            cmd_output.print("No previous sessions in this project.\n", .{});
            return null;
        }

        const show = @min(list.len, 10);
        cmd_output.print("Recent sessions (most recent first):\n", .{});
        for (list[0..show], 0..) |e, i| {
            const title = if (e.title.len == 0) "(no title)" else e.title;
            cmd_output.print("  \x1b[36m{d})\x1b[0m \x1b[90m{s}\x1b[0m  {s}  ({d} msgs, model={s})\n", .{ i + 1, e.id, title, e.message_count, e.model });
        }
        cmd_output.print("\nUse /resume <id> (or /resume <N>) to load a session.\n", .{});
        return null;
    }

    // rest 是 session id 或纯数字（对应列表位置 1..N）
    const list = transcript_mod.listSessions(cwd, .{ .path = state_dir }, allocator) catch |err| {
        cmd_output.print("listSessions failed: {s}\n", .{@errorName(err)});
        return null;
    };
    defer transcript_mod.freeSessionList(list, allocator);

    var target_path: ?[]const u8 = null;
    var target_id: ?[]const u8 = null; // 会话身份:resume 后须切 app.session_id(路由键,#16)
    // 先尝试解析成数字
    if (std.fmt.parseInt(usize, rest, 10) catch null) |n| {
        if (n >= 1 and n <= list.len) {
            target_path = list[n - 1].path;
            target_id = list[n - 1].id;
        }
    }
    if (target_path == null) {
        // 按 id 精确匹配 / 前缀匹配(与 `--resume <id>` 同一规则)
        if (transcript_mod.findSession(list, rest)) |e| {
            target_path = e.path;
            target_id = e.id;
        }
    }
    const path = target_path orelse {
        cmd_output.print("No session matching '{s}'\n", .{rest});
        return null;
    };

    // Validate the durable identity before staging or switching any runtime
    // state. A hand-created/legacy directory with a malformed id must never
    // leave the writer pointed at one session while routing/permissions still
    // use another.
    const target_sid = @import("metacodes-internal").core.session_id.SessionId.fromSlice(target_id orelse "") orelse {
        cmd_output.print("load failed: invalid session id (session state unchanged)\n", .{});
        return null;
    };

    // 事务性加载：先在临时 conversation 加载，成功后才 atomic 切换。
    // 失败时保持原 conversation 和 writer 不变，用户下次输入仍写到原 session。
    var staged = Conversation.init(app.allocator);
    // ownership 转移标志：true 时下面的 errdefer 不释放（已交给 app.conversation）。
    // 不用 errdefer staged.deinit() 是因为 Zig 的 errdefer 无法 cancel；
    // 在 ownership 转移后若后续 error，errdefer 会 double-free。
    var staged_owned_here = true;
    errdefer if (staged_owned_here) staged.deinit();

    transcript_mod.loadTranscript(&staged, path, allocator) catch |err| {
        // loadTranscript 是原子的,失败时 staged 为空。
        cmd_output.print("load failed: {s} (session state unchanged)\n", .{resumeLoadFailure(err)});
        staged.deinit();
        staged_owned_here = false;
        return null;
    };

    // 预构造新 writer（dup 可能 OOM，放在切换之前）
    const dir_owned = try app.allocator.dupe(u8, path);
    errdefer app.allocator.free(dir_owned);
    const new_writer = transcript_mod.Writer.openExisting(
        app.allocator,
        dir_owned,
        app.activeModel(),
        staged.len(),
    );

    // 到这里所有操作已经成功：真正 atomic 切换。
    // R2/F2:先清 active skill——必须在 session_id 切走**之前**(clearActiveSkill 按当前
    // id 注销 skill_runtime 的 ExecutionState;晚清会用新 id 注销不到旧态 → 泄漏),且
    // 不清则 resumed 会话的下一次 run(如紧跟的 /retry)会带着上一会话的 skill 工具面。
    app.clearActiveSkill();
    app.conversation.deinit();
    app.conversation = staged;
    staged_owned_here = false; // ownership 已转移给 app.conversation
    if (app.transcript_writer) |*w| w.deinit();
    app.transcript_writer = new_writer;
    app.publishSessionDir();
    app.loadGoalFromSessionDir(path);
    // 账本是**本 session 的**文件修改记录。会话身份在下面被切走,留着被放弃会话的条目
    // 会把它们误报成 resumed session 的改动。
    app.file_change_journal.reset();

    // #16:切换会话身份——路由键(permission_ctx.session)与 transcript 落点必须一致。resume 前
    // app.session_id 是启动时 gen 的旧 id,writer 已指向 resumed 目录,但 session_id 没变 → 后续
    // agent_loop 的 Options.session / 权限对话框路由仍用旧 id(漂移)。同步切到 resumed session id。
    // A team is live process state, not part of the transcript. Drop
    // the old roster before changing identity so `/resume` cannot
    // leave an old worker, inbox, or worktree visible to the new run.
    if (!std.mem.eql(u8, app.session_id.asSlice(), target_sid.asSlice())) {
        app.resetSessionToolState();
        if (app.swarm.hasTeam()) app.swarm.detachTeam();
    }
    app.session_id = target_sid;
    app.permission_ctx.session = target_sid; // 权限对话框路由到本会话视图(M5/M6)
    app.swarm.session = target_sid;
    // The resumed conversation did not hand anything to the background; the
    // jobs earlier foregrounds handed off keep their own sessions (#219).
    app.handed_off_sessions.clearRetainingCapacity();

    // issue #16:恢复本 session 自己的路由选择。它比 global 窄,所以赢——resume
    // 回来的会话应该继续用它当时那条路由,而不是这期间变成 global 的那条。
    // 选择存在但已解析不出来时明说,绝不静默换成别家 provider。
    return .{ .messages = app.conversation.len(), .route = app.restoreSessionRoute() };
}

/// The resumed conversation in the scrollback (`replay.zig`); a failure to
/// lay it out leaves a dim line instead, the session itself is loaded.
fn replayConversation(app: *app_mod.App, allocator: std.mem.Allocator, region: *render_region_mod.RenderRegion) void {
    const kernel = kernel_runtime.started() orelse {
        cmd_output.print("{s}(conversation not shown: kernel unavailable){s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
        return;
    };
    var snapshot = saved_transcript.Snapshot.read(allocator, kernel.api, kernel.runtime, app.cwdAbs(), app.session_id.asSlice(), 1000) catch |err| {
        cmd_output.print("{s}(conversation not shown: {s}){s}\n", .{ session_theme.theme.dim, @errorName(err), session_theme.theme.reset });
        return;
    };
    defer snapshot.deinit();
    replay.replayStored(allocator, .{ .region = region, .theme = &session_theme.theme, .verbose = app.config.verbose }, &snapshot) catch |err| {
        cmd_output.print("{s}(conversation not shown: {s}){s}\n", .{ session_theme.theme.dim, @errorName(err), session_theme.theme.reset });
    };
}

/// Why a stored session could not be loaded (`/resume`, `--resume`). A
/// session that used the withdrawn document input is intact on disk, so it is
/// named as such: sending the user to check the disk would mislead.
pub fn resumeLoadFailure(err: anyerror) []const u8 {
    if (err == error.WithdrawnDocumentBlock) return "this session contains a PDF document block from the withdrawn " ++
        "first-class document input; it cannot be resumed faithfully by this build";
    return @errorName(err);
}

/// The report of a resumed session, after `/resume <id>` or at the start of
/// `--resume <id>`: the session's own route when it changed the current one,
/// then the message count.
fn printResumed(app: *const app_mod.App, resumed: app_mod.App.ResumedConversation) void {
    switch (resumed.route) {
        .kept => {},
        .restored => cmd_output.print("Restored this session's model route: {s}\n", .{app.activeModel()}),
        .unavailable => |err| cmd_output.print(
            "\x1b[33mwarning: this session's stored model route is unavailable ({s}); " ++
                "the current route is unchanged\x1b[0m\n",
            .{@errorName(err)},
        ),
    }
    cmd_output.print("Resumed session ({d} messages). Continue by sending a message.\n", .{resumed.messages});
}

/// Claude Code's exit hint, dim, after an interactive session: the command
/// that reopens it. Only for a session whose transcript is on disk; one that
/// never persisted a turn has nothing to resume.
fn printResumeHint(app: *app_mod.App) void {
    if (!app.hasPersistedTranscript()) return;
    // `--state-dir` is per invocation; the command must name the same root.
    const state_dir: ?[]const u8 = if (app.config.state_dir != null) app.stateRoot() else null;
    var buffer: [std.fs.max_path_bytes * 2 + 256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeResumeHint(&writer, session_theme.theme, app.session_id.asSlice(), state_dir) catch return;
    std.debug.print("{s}", .{writer.buffered()});
}

fn writeResumeHint(w: *std.Io.Writer, th: anytype, session_id: []const u8, state_dir: ?[]const u8) std.Io.Writer.Error!void {
    try w.print("\n{s}Resume this session with:{s}\n{s}metacodes ", .{ th.dim, th.reset, th.dim });
    if (state_dir) |dir| {
        try w.writeAll("--state-dir ");
        try writeShellWord(w, dir);
        try w.writeAll(" ");
    }
    try w.print("--resume {s}{s}\n", .{ session_id, th.reset });
}

/// `word` as one POSIX shell word: bare when every byte is plainly safe,
/// single-quoted otherwise (each `'` becomes `'\''`).
fn writeShellWord(w: *std.Io.Writer, word: []const u8) std.Io.Writer.Error!void {
    const bare = word.len > 0 and for (word) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/._-+,:@%=", c) != null)) break false;
    } else true;
    if (bare) return w.writeAll(word);
    try w.writeByte('\'');
    for (word) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

test "the exit hint: two dim lines naming the session, the state root only when --state-dir set it" {
    const th = @import("tui/theme.zig").dark;
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeResumeHint(&w, th, "019a2b3c4d5e6f7a8b9c0d1e", null);
    try std.testing.expectEqualStrings(
        "\n\x1b[2mResume this session with:\x1b[0m\n\x1b[2mmetacodes --resume 019a2b3c4d5e6f7a8b9c0d1e\x1b[0m\n",
        w.buffered(),
    );
    w = .fixed(&buffer);
    try writeResumeHint(&w, @import("tui/theme.zig").no_color, "019a2b3c4d5e6f7a8b9c0d1e", "/srv/state");
    try std.testing.expectEqualStrings(
        "\nResume this session with:\nmetacodes --state-dir /srv/state --resume 019a2b3c4d5e6f7a8b9c0d1e\n",
        w.buffered(),
    );
    // A root the shell would split or expand is quoted, and a quote in it survives.
    w = .fixed(&buffer);
    try writeResumeHint(&w, @import("tui/theme.zig").no_color, "019a2b3c4d5e6f7a8b9c0d1e", "/Users/a b/it's $HOME");
    try std.testing.expectEqualStrings(
        "\nResume this session with:\nmetacodes --state-dir '/Users/a b/it'\\''s $HOME' --resume 019a2b3c4d5e6f7a8b9c0d1e\n",
        w.buffered(),
    );
}

test "/login parses the CLI's flags and fails closed on an argument it does not know" {
    const parsed = parseLoginArgs("relay --device-code --no-browser --client-id abc");
    try std.testing.expect(parsed == .ok);
    try std.testing.expectEqualStrings("relay", parsed.ok.provider.?);
    try std.testing.expect(parsed.ok.options.method == .device_code);
    try std.testing.expect(!parsed.ok.options.open_browser);
    try std.testing.expectEqualStrings("abc", parsed.ok.options.client_id.?);
    // Flags may precede the name; a second bare word is refused, as is a typo.
    try std.testing.expect(parseLoginArgs("--no-browser relay") == .ok);
    try std.testing.expect(parseLoginArgs("relay extra") == .unknown);
    // No provider: the TUI opens its provider list; flags still apply.
    const bare = parseLoginArgs("--no-browser");
    try std.testing.expect(bare == .ok and bare.ok.provider == null and !bare.ok.options.open_browser);
    try std.testing.expect(parseLoginArgs("").ok.provider == null);
    try std.testing.expect(parseLoginArgs("relay --client-id") == .usage);
    const typo = parseLoginArgs("relay --device-cod");
    try std.testing.expect(typo == .unknown);
    try std.testing.expectEqualStrings("--device-cod", typo.unknown);
}

test "/loop gate: requires active goal, no queued input, non-aborted run" {
    const base = LoopGateInput{
        .loop_enabled = true,
        .loop_remaining = 3,
        .queued_count = 0,
        .goal_status = .active,
        .aborted = false,
    };
    try std.testing.expect(shouldRunLoopContinuationInput(base));

    var no_goal = base;
    no_goal.goal_status = null;
    try std.testing.expect(!shouldRunLoopContinuationInput(no_goal));

    var paused = base;
    paused.goal_status = .paused;
    try std.testing.expect(!shouldRunLoopContinuationInput(paused));

    var completed_goal = base;
    completed_goal.goal_status = .complete;
    try std.testing.expect(!shouldRunLoopContinuationInput(completed_goal));

    var queued = base;
    queued.queued_count = 1;
    try std.testing.expect(!shouldRunLoopContinuationInput(queued));

    var aborted = base;
    aborted.aborted = true;
    try std.testing.expect(!shouldRunLoopContinuationInput(aborted));

    var exhausted = base;
    exhausted.loop_remaining = 0;
    try std.testing.expect(!shouldRunLoopContinuationInput(exhausted));
}

test "/goal command parser covers user input command surface" {
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .view), std.meta.activeTag(parseGoalCommand("")));
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .view), std.meta.activeTag(parseGoalCommand("status")));
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .help), std.meta.activeTag(parseGoalCommand("help")));
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .clear), std.meta.activeTag(parseGoalCommand("clear")));

    const set_cmd = parseGoalCommand("set   ship oauth");
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .set), std.meta.activeTag(set_cmd));
    try std.testing.expectEqualStrings("ship oauth", set_cmd.set);

    const edit_cmd = parseGoalCommand("edit revised goal ");
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .edit), std.meta.activeTag(edit_cmd));
    try std.testing.expectEqualStrings("revised goal", edit_cmd.edit);

    const budget_cmd = parseGoalCommand("budget 123");
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .budget), std.meta.activeTag(budget_cmd));
    try std.testing.expectEqual(@as(?u64, 123), budget_cmd.budget);

    const clear_budget = parseGoalCommand("budget none");
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .budget), std.meta.activeTag(clear_budget));
    try std.testing.expectEqual(@as(?u64, null), clear_budget.budget);

    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .pause), std.meta.activeTag(parseGoalCommand("pause")));
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .resume_goal), std.meta.activeTag(parseGoalCommand("resume")));
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .complete), std.meta.activeTag(parseGoalCommand("complete")));
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .blocked), std.meta.activeTag(parseGoalCommand("block")));
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .invalid), std.meta.activeTag(parseGoalCommand("budget nope")));
}

test "/loop command parser covers user input command surface" {
    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .status), std.meta.activeTag(parseLoopCommand("")));
    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .status), std.meta.activeTag(parseLoopCommand("status")));
    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .off), std.meta.activeTag(parseLoopCommand("off")));
    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .off), std.meta.activeTag(parseLoopCommand("stop")));

    const on_default = parseLoopCommand("on");
    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .on), std.meta.activeTag(on_default));
    try std.testing.expectEqual(@as(u32, 10), on_default.on);

    const on_limited = parseLoopCommand("on 3");
    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .on), std.meta.activeTag(on_limited));
    try std.testing.expectEqual(@as(u32, 3), on_limited.on);

    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .invalid), std.meta.activeTag(parseLoopCommand("on 0")));
    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .invalid), std.meta.activeTag(parseLoopCommand("on nope")));
    try std.testing.expectEqual(@as(std.meta.Tag(LoopCommand), .invalid), std.meta.activeTag(parseLoopCommand("forever")));
}

test "vim leaves the keys to an open /model picker, and takes them back when it closes (#606)" {
    var region = render_region_mod.RenderRegion.init(std.testing.allocator, 2, tui_theme.monochrome, .none);
    defer region.deinit();
    region.beginInput(.builtin);
    try std.testing.expect(vimOwnsKeys(true, &region));
    try std.testing.expect(!vimOwnsKeys(false, &region));

    region.ui.interaction().?.picker_open = true;
    try std.testing.expect(!vimOwnsKeys(true, &region));
    try std.testing.expect(!vimOwnsKeys(false, &region));

    region.ui.interaction().?.picker_open = false;
    try std.testing.expect(vimOwnsKeys(true, &region));
}

test "vim INSERT mode dispatches every key but its Esc; NORMAL mode runs vim's keys and dispatches the rest (#660)" {
    const Mode = @import("vim.zig").Mode;
    try std.testing.expect(vimRoute(.insert, .esc, false) == .normal_mode);
    try std.testing.expect(vimRoute(.insert, .esc, true) == .dispatch);
    for ([_]input.Key{ .shift_tab, .ctrl_o, .ctrl_r, .ctrl_t, .ctrl_g, .ctrl_x, .ctrl_c, .ctrl_d, .up, .down, .left, .right, .enter, .tab, .{ .char = '?' }, .{ .char = '/' }, .{ .char = '@' } }) |key| {
        try std.testing.expect(vimRoute(.insert, key, false) == .dispatch);
    }

    const Command = struct { key: input.Key, byte: u8, after_esc: bool = false };
    for ([_]Command{
        .{ .key = .left, .byte = 'h' },
        .{ .key = .down, .byte = 'j' },
        .{ .key = .up, .byte = 'k' },
        .{ .key = .right, .byte = 'l' },
        .{ .key = .{ .char = 'D' }, .byte = 'D' },
        .{ .key = .{ .char = '?' }, .byte = '?' },
        .{ .key = .esc, .byte = 0x1b },
        .{ .key = .alt_b, .byte = 'b', .after_esc = true },
        .{ .key = .alt_f, .byte = 'f', .after_esc = true },
    }) |want| {
        for ([_]Mode{ .normal, .visual, .visual_line }) |mode| {
            const route = vimRoute(mode, want.key, false);
            try std.testing.expect(route == .command);
            try std.testing.expectEqual(want.byte, route.command.byte);
            try std.testing.expectEqual(want.after_esc, route.command.after_esc);
        }
    }
    try std.testing.expect(vimRoute(.normal, .enter, false) == .submit);
    try std.testing.expect(vimRoute(.normal, .esc, true) == .dispatch);
    for ([_]input.Key{ .ctrl_c, .ctrl_d, .shift_tab, .ctrl_o, .ctrl_r, .ctrl_t, .ctrl_g, .ctrl_x, .ctrl_k, .ctrl_l, .tab, .backspace, .shift_enter, .paste_begin }) |key| {
        try std.testing.expect(vimRoute(.normal, key, false) == .dispatch);
    }
}

test "L2 #16: /resume 切 app.session_id + permission_ctx.session(路由键随会话)" {
    const a = std.testing.allocator;
    const ppaths = @import("platform").paths;
    var home_buf: [512]u8 = undefined;
    const home = util_fs.testing.perPidDir(&home_buf, "cc-zig-resume-l2-16");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer util_fs.testing.rmrfBestEffort(home);
    // App.init 无显式状态根时取 $HOME/.metacodes;setEnv HOME 后 defer 还原,免污染同 binary 其它测试(单线程顺序跑)。
    const old_home = std.c.getenv("HOME");
    ppaths.setEnv("HOME", home.ptr);
    defer if (old_home) |h| ppaths.setEnv("HOME", h) else ppaths.unsetEnv("HOME");
    ppaths.setEnv("METACODES_NO_PROBE", "1"); // 跳过 App.init 的终端背景 probe

    // App 用独立 arena(App 是 arena 生命周期设计,避免 testing.allocator 噪声);测试自身用 a。
    var app_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer app_arena.deinit();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const cfg = types_mod.Config{ .model = "claude-sonnet-4-20250514" };
    const app = try app_mod.App.init(app_arena.allocator(), io_rt.io(), cfg, "test-key");
    defer app.deinit();
    const old_id = app.session_id; // 启动时 gen 的旧 id

    // 造一个磁盘 session(与 handleResume 的 getCwd()+app.stateRoot() 对齐 → listSessions 能找到)。
    const cwd = try util_fs.getCwd(a);
    defer a.free(cwd);
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "resume me");
    const sid = transcript_mod.genSessionId();
    var w = try transcript_mod.Writer.init(a, cwd, .{ .path = app.stateRoot() }, "claude-sonnet-4-20250514", sid);
    w.flush(&conv);
    w.deinit();

    // #219: a Ctrl+B hand-off before the resume. The resumed conversation is
    // not the successor of the handed-off one, so it must not show its job.
    try app.prepareHandOff();
    app.completeHandOff();
    try std.testing.expect(app.agentJobScope().contains(old_id));

    // resume by id → 修复前 app.session_id 仍是 old_id(漂移);修复后切到 sid。
    // 传 app.allocator(生产同款:staged conversation 用 app.allocator,loadTranscript 须同源,否则
    // conversation 消息块 alloc/free 跨 allocator 泄漏)。
    const resumed = (try handleResume(app, app_arena.allocator(), sid.asSlice())).?;
    try std.testing.expectEqual(app.conversation.len(), resumed.messages); // 报告的就是加载进来的
    try std.testing.expect(!std.mem.eql(u8, &old_id.bytes, &app.session_id.bytes)); // 变了
    try std.testing.expectEqualStrings(sid.asSlice(), app.session_id.asSlice()); // 切到 resumed
    try std.testing.expectEqualStrings(sid.asSlice(), app.permission_ctx.session.asSlice()); // 路由键同步
    try std.testing.expectEqualStrings(app.activeModel(), app.transcript_writer.?.model);
    try std.testing.expect(!app.agentJobScope().contains(old_id));
}

const LeadInboxFixture = struct {
    home_buf: [256]u8 = undefined,
    home: []const u8 = "",
    swarm: @import("metacodes-internal").swarm.context.SwarmContext = undefined,
    lease: @import("metacodes-internal").core.session_id.SessionId = undefined,

    fn init(self: *LeadInboxFixture) !void {
        const internal = @import("metacodes-internal");
        const a = testing.allocator;
        self.home = @import("metacodes-base").util.fs.testing.uniqueDir(&self.home_buf, "cc-zig-lead-wake");
        try @import("metacodes-base").util.fs.mkdirParents(self.home);
        self.swarm = .{ .allocator = a, .state_root = self.home, .api_key = "k", .model = "m" };
        const ctx = internal.tools.context.ToolContext{ .allocator = a, .swarm = &self.swarm };
        a.free(try internal.swarm.tools.executeTeamCreate(&ctx, "{\"name\":\"proj\"}"));
        var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cfg_path = self.swarm.configPath(&cfg_buf);
        var seeded = internal.swarm.team.load(a, cfg_path) orelse return error.NoTeamConfig;
        defer seeded.deinit();
        self.lease = internal.core.session_id.gen();
        try seeded.addMember(.{
            .agent_id = "bob@proj",
            .name = "bob",
            .cwd = "/tmp",
            .session_id = self.swarm.session.asSlice(),
            .lease_id = self.lease.asSlice(),
        });
        try internal.swarm.team.save(a, &seeded, cfg_path);
    }

    fn deinit(self: *LeadInboxFixture) void {
        self.swarm.deinit();
        @import("metacodes-base").util.fs.testing.rmrfBestEffort(self.home);
    }

    fn deliver(self: *LeadInboxFixture, text: []const u8) !void {
        var inbox_buf: [std.fs.max_path_bytes]u8 = undefined;
        const inbox = @import("metacodes-internal").swarm.team.inboxPath(self.home, "proj", "team-lead", &inbox_buf);
        try @import("metacodes-internal").swarm.mailbox.deliverWithIdentity(testing.allocator, inbox, "bob", text, null, null, self.swarm.session.asSlice(), self.lease.asSlice());
    }

    fn unread(self: *LeadInboxFixture) !usize {
        var inbox_buf: [std.fs.max_path_bytes]u8 = undefined;
        const inbox = @import("metacodes-internal").swarm.team.inboxPath(self.home, "proj", "team-lead", &inbox_buf);
        var list = try @import("metacodes-internal").swarm.mailbox.readUnread(testing.allocator, inbox);
        defer list.deinit();
        return list.items.items.len;
    }
};

test "an idle prompt takes a teammate's report from the lead inbox; a prompt being typed in leaves it there" {
    var fx: LeadInboxFixture = .{};
    try fx.init();
    defer fx.deinit();
    try fx.deliver("here is my result");

    try testing.expect(idleLeadReport(testing.allocator, &fx.swarm, false) == null);
    try testing.expectEqual(@as(usize, 1), try fx.unread());

    const report = idleLeadReport(testing.allocator, &fx.swarm, true) orelse return error.NoReport;
    defer testing.allocator.free(report);
    try testing.expect(std.mem.indexOf(u8, report, "here is my result") != null);
    try testing.expectEqual(@as(usize, 0), try fx.unread());
    try testing.expect(idleLeadReport(testing.allocator, &fx.swarm, true) == null);
}

test "a protocol message left unread in the lead inbox does not wake the idle prompt" {
    var fx: LeadInboxFixture = .{};
    try fx.init();
    defer fx.deinit();
    try fx.deliver("{\"type\":\"permission_request\",\"request_id\":\"r1\"}");

    try testing.expect(idleLeadReport(testing.allocator, &fx.swarm, true) == null);
    try testing.expect(idleLeadReport(testing.allocator, &fx.swarm, true) == null);
    try testing.expectEqual(@as(usize, 1), try fx.unread());
}
