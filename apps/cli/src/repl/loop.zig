//! REPL 主循环（M4 完整版）。
//!
//! 行为：
//! - tty 输入：raw mode + LineEditor（↑↓←→/Home/End/Ctrl+A/E/U/K）+ History + Markdown 渲染
//! - 非 tty 输入（pipe / 重定向 / CI）：退化到行缓冲模式（保持 M0 行为，便于自动化测试）
//! - 多行：行尾 `\` 续行；独占 `"""` 切换块模式（M4.4 Accumulator）
//! - 命令：/help /clear /tools /exit /retry /compact
//! - Ctrl+C：输入阶段 → 清 buffer（ISIG=false 让字节 0x03 落到 LineEditor）；生成阶段 → SIGINT → app.abort

const std = @import("std");
const pfs = @import("platform").fs;
const platform_sync = @import("platform").sync;
const platform_term = @import("platform").terminal;
const posix = std.posix;
const app_mod = @import("metacodes-runner").app_root;
const side_query = @import("side_query.zig");
const permission_rules = @import("../permission_rules.zig");
const skill_catalog = @import("../skill_catalog.zig");
const session_open = @import("../session_open.zig");
const input = @import("input.zig");
const copy_select = @import("tui/copy_select.zig");
const complete = @import("complete.zig");
const session_intent = @import("../session_intent.zig");
const paste_mod = @import("paste.zig");
const history_mod = @import("history.zig");
const user_echo = @import("user_echo.zig");
const cmd_output = @import("cmd_output.zig");
const dialogs = @import("dialogs.zig");
const multiline_mod = @import("multiline.zig");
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
const render_region_mod = @import("tui/render_region.zig");
const abi_panels = @import("abi_panels.zig");
const resize_wake = @import("tui/resize_wake.zig");
const msg_queue_mod = @import("msg_queue.zig");
const test_hooks = @import("test_hooks.zig");
const tui_term_root = @import("tui/term.zig");
const color_probe = @import("tui/color_probe.zig");
const tui_theme = @import("tui/theme.zig");
const session_theme = @import("tui/session_theme.zig");
const providers_cli = @import("../app/providers_cli.zig");
const splash_player = @import("tui/splash_player.zig");
const util_fs = @import("metacodes-base").util.fs;
pub const run_policy = @import("../app/run_policy.zig");
pub const goal_commands = @import("goal_commands.zig");
pub const model_switch = @import("../model_switch.zig");
pub const history_commands = @import("history_commands.zig");
pub const mcp_status = @import("../mcp_status.zig");
pub const loop_control = @import("loop_control.zig");
pub const loop_driver = @import("loop_driver.zig");
pub const scheduled = @import("scheduled.zig");
pub const task_panel = @import("task_panel.zig");
const run_journal = run_policy.journal;
const tui_backend_mod = @import("tui/tui_backend.zig");
const terminal_title = @import("tui/terminal_title.zig");
const goal_mod = @import("metacodes-internal").core.goal;
const types_mod = @import("metacodes-internal").types;
const util_time = @import("metacodes-base").util.time;
const model_command = @import("model_command.zig");
const session_service = @import("../session_service.zig");
const replay = @import("replay.zig");
const saved_transcript = @import("../transcript.zig");
const kernel_runtime = @import("../kernel_runtime.zig");
const abi_session = @import("../abi_session.zig");
const foreground = @import("foreground.zig");
const abi_run_policy = @import("../app/abi_run_policy.zig");
const skill_cli_adapter = @import("metacodes-internal").skills.cli_adapter;
const teamwork = @import("teamwork.zig");
const feedback_flow_mod = @import("feedback_flow.zig");
const teammates = @import("../teammates.zig");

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
    const evaluation: ?*abi_run_policy.Evaluation = if (eval_runtime) |runtime| try abi_run_policy.Evaluation.create(allocator, runtime) else null;
    if (evaluation != null) eval_runtime = null;
    defer if (evaluation) |owner| owner.release();

    // 启动 prompt 建议:基于 git 最近改动的文件给一条灰色提示(对齐 Claude Code)。它的 git log
    // 先在后台跑起来,与 banner 并行;首个输入框至多等它 STARTUP_SUGGESTION_WAIT_MS。
    // A resumed session goes on with its conversation; the suggestion is for a new one.
    var suggestion_git: StartupSuggestionGit = .{};
    if (startup.resumed == null and platform_term.isatty(1)) suggestion_git.start();
    defer suggestion_git.finish();

    printStartupBanner(app, allocator, splash);
    splash = .off; // ended (and freed) by the banner
    if (app.startup_alert) |alert| cmd_output.print("{s}{s}{s}\n\n", .{ session_theme.theme.danger, alert, session_theme.theme.reset });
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
        render_region_mod.RenderRegion.init(allocator, 2, session_theme.theme, color_probe.detect(1))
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
        if (tui_region) |*r| replayConversation(app, allocator, r, app.session_id.asSlice());
        printResumed(app, resumed);
    }

    // 终端 tab 标题反映 session 状态(idle/working/需要输入)。仅 tty;退出时还原原标题。
    if (tty) terminal_title.save();
    defer if (tty) terminal_title.restore();
    if (tty) terminal_title.setFromApp(app, .idle);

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
        cmd_output.print("{s}This route's authentication setting is too long to pass to the session; choose another provider.{s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
        return;
    };
    var mcp_client: mcp_status.Client = .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = first_config.workspace_root };
    abi_start.skill_workspace_root = first_config.workspace_root;
    abi_start.skill_workspace_home = first_config.workspace_home;
    abi_start.skills = try resolveSkills(app, allocator, kernel, first_config.workspace_root, first_config.workspace_home);
    abi_start.skills_stale = abi_start.skills.?.handle == null;
    mcp_client.connect(allocator, null) catch {
        allocator.free(abi_start.policy_json);
        abi_start.policy_json = try session_open.runPolicyJson(app, allocator, .{ .configured_mcp = false });
    };
    app.releaseTranscriptWriterForAbi();
    var teamwork_session: teamwork.Session = .{};
    defer teamwork_session.board.deinit();
    var frontend = try foreground.Frontend.open(allocator, kernel.api, kernel.runtime, try abi_start.config(app, first_id), .{ .ctx = &abi_start, .send = printAbiNotice, .teamwork = &teamwork_session.board });
    defer frontend.close() catch {};
    defer teamwork_session.finish(&frontend);
    var team: teammates.Team = .{ .gpa = allocator, .api = kernel.api, .runtime = kernel.runtime };
    defer team.close();
    if (app.unbound() != null and first_id == .new) frontend.standIn(.{ .session_id = first_id.new[0..24].* });
    followForeground(app, &frontend);

    var route_notice: RouteNotice = .{};
    var abi_mode: AbiMode = .{ .frontend = &frontend };
    abi_start.mode = &abi_mode;
    var panels = abi_panels.Panels.init(allocator, &frontend);
    defer panels.deinit();
    panels.mcp = .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = first_config.workspace_root };
    if (tui_region) |*r| r.panel_source = panels.source();
    if (tui_region) |*r| r.mode_source = abi_mode.source();

    var loop_remaining: u32 = 0;
    const turn_host: TurnHost = .{
        .app = app,
        .frontend = &frontend,
        .mcp = &mcp_client,
        .route_notice = &route_notice,
        .mode = &abi_mode,
        .evaluation = evaluation,
        .start = &abi_start,
        .loop_remaining = &loop_remaining,
        .allocator = allocator,
        .tty = tty,
        .stdin_fd = stdin_fd,
        .region = if (tui_region) |*r| r else null,
        .msg_queue = &msg_queue,
        .unsent_draft = &unsent_draft,
        .history = &history,
        .feedback = &feedback_flow,
        .team = &team,
    };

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
        _ = syncAbiRoute(&turn_host);
        var idle_skill_reason: skill_catalog.Reason = .{};
        _ = syncAbiSkills(&turn_host, &idle_skill_reason);
        refreshPermissionRules(&turn_host);

        // 检查到期的 cron 任务 —— 把它们的 prompt 作为 user message 注入并跑一轮
        try fireDueCronsAbi(&turn_host);

        // Swarm lead 邮箱轮询(turn 边界):teammate 的回复/idle 通知在两轮之间拉进来,
        // 入队当作下一轮 user input(idle→立即;有 draft→排在队尾)。
        if (g_idle_lead_report) |report| {
            g_idle_lead_report = null;
            defer allocator.free(report);
            appendLeadReport(allocator, &lead_reports, report) catch {};
        }
        keepTeammates(&turn_host, &lead_reports);
        if (frontend.session().pollTeamInput(allocator) catch null) |pulled| {
            defer allocator.free(pulled);
            appendLeadReport(allocator, &lead_reports, pulled) catch {};
        }
        const queued_count = msg_queue.len() + @intFromBool(lead_reports.items.len > 0);

        if (app.unbound() == null and try runLoopContinuationAbi(&turn_host, queued_count)) continue;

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
            readLineRaw(stdin_fd, allocator, &history, app, &tui_region.?, &unsent_draft, .{ .frontend = &frontend, .team = &teamwork_session }) catch |err| switch (err) {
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

        // 行首单独 `?` → 快捷键帮助(对齐 CC `?` for shortcuts)。仅整行 trim 后 == "?" 触发,
        // 不拦截含 ? 的正常句子。
        // 注:tty 下 `?` 由 dispatch 即时拦截 → 非模态 footer 区展开(help_open,见 ui.zig),
        // 永不提交到这;此分支是 headless/非-tty fallback(headless 无 footer 区,`?` 提交后打帮助文本)。
        if (std.mem.eql(u8, trimmed, "?")) {
            printReport(app, writeShortcutsReport);
            continue;
        }
        const intent = session_intent.parse(trimmed);
        // ! shell mode:直接执行 shell 命令,输出加入对话上下文(不走模型)
        if (intent == .shell and intent.shell.len > 0) {
            // The command's output hangs off `⎿` under its echo, as Claude
            // Code shows bash mode.
            if (tty) beginCommandBlock("");
            defer if (tty) cmd_output.end();
            try handleShellMode(frontend.session(), allocator, intent.shell);
            continue;
        }
        command: {
            if (intent != .command) break :command;
            const command = intent.command;
            const spec = session_intent.verbSpec(command.id());
            if (!spec.terminal) break :command;
            if (spec.test_only) {
                if (test_hooks.handle(app, allocator, &msg_queue, tty, trimmed, .{ .panels = &panels, .session = frontend.session() })) continue;
                break :command;
            }
            if (!spec.takes_args and command.args.len > 0) {
                cmd_output.print("/{s} takes no arguments\n", .{command.verb});
                continue;
            }
            switch (command.id()) {
                .exit => {
                    cmd_output.print("Goodbye!\n", .{});
                    break;
                },
                .help => {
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
                },
                .clear => {
                    // Claude Code: a new session with empty context. The old one stays
                    // on disk under its id (/resume); background work keeps running.
                    const cleared = abi_start.config(app, .{ .new = "" }) catch {
                        cmd_output.print("\x1b[33mThis route's authentication setting is too long to pass to the session.\x1b[0m\n", .{});
                        continue;
                    };
                    frontend.replace(cleared) catch {
                        cmd_output.print("\x1b[31m/clear failed: {s}\x1b[0m\n", .{frontend.lastFailure()});
                        continue;
                    };
                    if (app.unbound() != null) frontend.standIn(.kernel_id);
                    followForeground(app, &frontend);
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
                },
                .tools => {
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
                },
                .skills => {
                    if (shaped) {
                        runSkillsDialog(app);
                        regrantSkills(app, abi_start.skills);
                    } else {
                        printReport(app, writeSkillsReport);
                    }
                    continue;
                },
                .hooks => {
                    printReport(app, writeHooksReport);
                    continue;
                },
                .compact => {
                    const messages = frontend.session().message_count;
                    if (messages > 0 and refusedUnbound(app)) continue;
                    frontend.session().forgetRefusal();
                    const outcome = compactAbi(&turn_host) catch |err| {
                        const why = frontend.session().lastRefusal();
                        cmd_output.print("\x1b[31m/compact failed: {s}\x1b[0m\n", .{if (why.len > 0) why else foreground.failureText(err)});
                        continue;
                    };
                    switch (outcome) {
                        .no_change => |reading| {
                            var report_buf: [512]u8 = undefined;
                            var report: std.Io.Writer = .fixed(&report_buf);
                            history_commands.writeNoChange(&report, messages, reading) catch {};
                            cmd_output.print("{s}", .{report.buffered()});
                        },
                        .compacted => |tokens| cmd_output.print("Compacted the conversation: {d} → {d} context tokens.\n", .{ tokens.before_tokens, tokens.after_tokens }),
                        .degraded => cmd_output.print("\x1b[33mCompaction fell back to dropping older messages; the summary could not be made.\x1b[0m\n", .{}),
                        .aborted => cmd_output.print("Compaction was interrupted; nothing changed.\n", .{}),
                    }
                    continue;
                },
                .goal => {
                    const rest = std.mem.trim(u8, trimmed[5..], " \t");
                    handleGoalAbi(&turn_host, rest);
                    continue;
                },
                .loop => {
                    const rest = std.mem.trim(u8, trimmed[5..], " \t");
                    handleLoopAbi(&turn_host, rest);
                    continue;
                },
                .retry => {
                    if (refusedUnbound(app)) continue;
                    if (frontend.session().message_count == 0) {
                        cmd_output.print("\x1b[33mNo user message to retry\x1b[0m\n", .{});
                        continue;
                    }
                    frontend.session().forgetRefusal();
                    frontend.session().rollbackForRetry() catch |err| {
                        const why = frontend.session().lastRefusal();
                        cmd_output.print("\x1b[31m/retry failed: {s}\x1b[0m\n", .{if (why.len > 0) why else foreground.failureText(err)});
                        continue;
                    };
                    try runTurnAbi(&turn_host, .macro, .current_history);
                    continue;
                },
                .edit => {
                    // Issue #432: edit one of the user's messages and rerun from it.
                    const rest = std.mem.trim(u8, trimmed["/edit".len..], " \t");
                    if (rest.len == 0) {
                        printEditableAbi(&turn_host);
                        continue;
                    }
                    if (refusedUnbound(app)) continue;
                    const edit = history_commands.Edit.parse(rest) catch |err| {
                        cmd_output.print("\x1b[33m{s}\x1b[0m\n", .{history_commands.editRefusal(err)});
                        continue;
                    };
                    history_commands.rewind(frontend.session(), edit.position) catch |err| {
                        cmd_output.print("\x1b[33m{s}\x1b[0m\n", .{history_commands.editRefusal(err)});
                        continue;
                    };
                    cmd_output.print("\x1b[2mRewound to your message {d}; rerunning with the edited text.\x1b[0m\n", .{edit.position});
                    try runTurnAbi(&turn_host, .prompt, .{ .text = &.{edit.text} });
                    continue;
                },
                .kg => {
                    try handleKg(app, allocator, command.args);
                    continue;
                },
                .status => {
                    printStatus(app, .{ .session = frontend.session(), .mode = AbiMode.read(&abi_mode), .mcp = &mcp_client });
                    continue;
                },
                .feedback => {
                    feedback_flow.startSuggestion(app, command.args);
                    continue;
                },
                .bug => {
                    feedback_flow.startBug(command.args);
                    continue;
                },
                .cost => {
                    const session = frontend.session();
                    const u = session.usageTotals();
                    cmd_output.print(
                        \\Total cost:  ${d:.4}
                        \\Usage:       {d} input, {d} output, {d} cache read, {d} cache write
                        \\Model:       {s}
                        \\
                    , .{ u.costUsd(session.model), u.input_tokens, u.output_tokens, u.cache_read_input_tokens, u.cache_creation_input_tokens, app.displayModel() });
                    continue;
                },
                // issue #16:`/models` 选的是**凭证**(账号 API key),不是路由。路由选择归
                // `/model` / Ctrl+O 的跨 UI picker;两者是不同的问题,合并会让"换账号"和
                // "换模型"互相顶掉。picker 的 credential 阶段尚未落地(见架构文档未实现清单)。
                .models => {
                    if (app.hasAccountKeyList()) {
                        cmd_output.print("/models is an interactive account-key picker: type it and use the menu. Use /model (or Ctrl+O) to choose a provider, model, and channel.\n", .{});
                    } else {
                        cmd_output.print("/models chooses one of the Metask account's API keys, and this session has no account key list. Use /model (or Ctrl+O) to choose a provider, model, and channel.\n", .{});
                    }
                    continue;
                },
                // /model [name] —— 无参开 picker;有参走文本选择器(向后兼容)
                .model => {
                    const rest = command.args;
                    if (rest.len == 0) {
                        app.pending_overlay = .model_picker;
                        continue;
                    }
                    try handleModel(app, allocator, rest);
                    continue;
                },
                // issue #16:transcript 查看器从 Ctrl+O 移到 Ctrl+X Ctrl+O,`/transcript`
                // 是等价的可发现入口——绑定变了,可达性不能变。
                // issue #33:`/login <provider>` 调内核 OAuth 流程(loopback PKCE 或设备码),
                // 登录落到 `metacodes login --provider` 写的同一个 store。流程期间 REPL 阻塞,
                // 与 CLI 阻塞终端一样。
                .login => {
                    const rest = command.args;
                    if (shaped) try handleLoginDialog(app, rest) else try handleLogin(app, allocator, rest);
                    continue;
                },
                // #485: `/logout` signs out of Metask (both sign-ins) and moves the
                // session to the provider `.env` configures, or to none;
                // `/logout <provider>` forgets the key `/login <provider>` stored.
                .logout => {
                    handleLogout(app, command.args);
                    continue;
                },
                // issue #16:`/providers` 列出当前所有路由;`/providers refresh` 重新拉取
                // 配置里声明的 provider catalog(失败保留旧 catalog——陈旧目录远好过空目录)。
                .providers => {
                    try handleProviders(app, allocator, command.args);
                    continue;
                },
                // issue #16:`/alias` 是本地路由别名。pinned 跨 catalog 刷新恒指同一条路由;
                // floating 在新 catalog 上重解析,并记下落到了哪里。
                .alias => {
                    try handleAlias(app, command.args);
                    continue;
                },
                .transcript => {
                    app.pending_overlay = .transcript;
                    continue;
                },
                // /effort [level] —— 无参显示当前 reasoning_effort 与当前路由可选的档位;有参切换(只收路由声明的档位)
                .effort => {
                    try handleEffort(app, allocator, command.args);
                    continue;
                },
                .mode => {
                    handleModeCmd(&svc, &abi_mode, command.args);
                    continue;
                },
                // /resume [id] —— 无参列最近 10 个 session；有参加载
                .@"resume" => {
                    const rest = std.mem.trim(u8, trimmed[7..], " \t");
                    if (try handleResume(app, allocator, rest, &frontend, &abi_start)) |resumed| {
                        if (shaped) {
                            // Claude Code redraws the screen as the resumed session:
                            // the banner and its conversation, then this command and
                            // what it restored.
                            cmd_output.dropEcho();
                            cmd_output.end();
                            turn_host.region.?.resetScreen();
                            printBanner(app);
                            replayConversation(app, allocator, turn_host.region.?, frontend.session().session_id);
                            beginCommandBlock(trimmed);
                        }
                        printResumed(app, resumed);
                    }
                    continue;
                },
                .doctor => {
                    try handleDoctor(app, allocator);
                    continue;
                },
                .config => {
                    const rest = std.mem.trim(u8, trimmed[7..], " \t");
                    try handleConfigCmd(app, allocator, rest, .{ .session = frontend.session(), .mode = AbiMode.read(&abi_mode), .mcp = &mcp_client });
                    continue;
                },
                .init => {
                    if (refusedUnbound(app)) continue;
                    // 对齐 cc:prompt 型命令——注入指令让模型扫码库写 CLAUDE.md(走正常 agent_loop)。
                    try runTurnAbi(&turn_host, .macro, .{ .text = &.{session_service.INIT_PROMPT} });
                    continue;
                },
                .mcp => {
                    const rest = std.mem.trim(u8, trimmed["/mcp".len..], " \t");
                    if (rest.len == 0) {
                        handleMcp(&turn_host);
                    } else if (parseMcpReconnect(rest)) |target| {
                        try handleMcpReconnect(&turn_host, target);
                    } else {
                        cmd_output.print("usage: /mcp [reconnect [<server>]]\n", .{});
                    }
                    continue;
                },
                .teamwork => {
                    teamwork_session.handle(&frontend, app.config.preview.features(), .{
                        .state_root = app.stateRoot(),
                        .abort = &app.abort,
                        .reader = teamwork_reader.reader(),
                    }, command.args);
                    continue;
                },
                // /btw <question>:侧问,不进对话历史(用临时 conversation 跑一次)
                .btw => {
                    const question = command.args;
                    if (refusedUnbound(app)) continue;
                    if (question.len > 0 and !try awaitMcpServers(&turn_host)) continue;
                    askSideQuery(&turn_host, .{ .side_question = question });
                    continue;
                },
                // /recap:生成会话一行总结(不进历史)
                .recap => {
                    if (refusedUnbound(app)) continue;
                    if (frontend.session().message_count >= 2 and !try awaitMcpServers(&turn_host)) continue;
                    askSideQuery(&turn_host, .recap);
                    continue;
                },
                .agents => {
                    printReport(app, writeAgentsReport);
                    continue;
                },
                .permissions => {
                    handlePermissions(app);
                    continue;
                },
                .theme => {
                    handleTheme(app, command.args);
                    continue;
                },
                .@"terminal-setup" => {
                    handleTerminalSetup(app, allocator, command.args);
                    continue;
                },
                .@"add-dir" => {
                    const rest = command.args;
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
                },
                .memory => {
                    try handleMemory(app, allocator, command.args);
                    continue;
                },
                // /commit 和 /review：把预置 prompt 注入为 user message，走正常 agent_loop 路径
                .commit => {
                    if (refusedUnbound(app)) continue;
                    try runTurnAbi(&turn_host, .macro, .{ .text = &.{session_service.COMMIT_PROMPT} });
                    continue;
                },
                .review => {
                    if (refusedUnbound(app)) continue;
                    try runTurnAbi(&turn_host, .macro, .{ .text = &.{session_service.REVIEW_PROMPT} });
                    continue;
                },
                .@"task-test", .@"task-test-done", .@"agent-test", .@"agent-test-multi", .@"agent-churn-test", .@"md-test", .@"compact-stress-test" => unreachable,
            }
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
            if (try runCatalogSkill(&turn_host, abi_start.skills, trimmed[1..])) continue;
            switch (try skill_cli_adapter.handleSlash(app, allocator, trimmed[1..])) {
                .handled => continue,
                .disabled => {
                    reportSkillDisabled(trimmed, tty);
                    continue;
                },
                .run => {
                    cmd_output.print("\x1b[31m{s}: this Skill is not in the session's Skill catalog\x1b[0m\n", .{trimmed});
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
    if (tty) printResumeHint(app, &frontend);
}

const abiPermissionCode = session_open.permissionCode;

const AbiStart = struct {
    policy_json: []u8,
    team: sdk.types.TeamConfigV1,
    mode: ?*AbiMode = null,
    rules: *permission_rules.Rules,
    skills: ?*skill_catalog.Catalog = null,
    skill_workspace_root: []const u8 = "",
    skill_workspace_home: []const u8 = "",
    skills_stale: bool = false,

    fn deinit(self: *AbiStart, gpa: std.mem.Allocator) void {
        if (self.skills) |skills| skills.destroy(gpa);
        self.rules.destroy(gpa);
        gpa.free(self.policy_json);
    }

    fn config(self: *const AbiStart, app: *app_mod.App, session_id: AbiSessionId) error{ProviderNotOnAbi}!abi_session.Config {
        var built = self.boundConfig(app, session_id, try abiRoute(app));
        if (app.unbound() != null and session_id == .new) {
            built.saved_session_id = "";
            built.new_session_id = "";
            built.persist_transcript = false;
            built.run_journal_mode_code = sdk.types.RUN_JOURNAL_EPHEMERAL;
            built.run_control_flags = 0;
        }
        return built;
    }

    fn boundConfig(self: *const AbiStart, app: *app_mod.App, session_id: AbiSessionId, route: abi_session.Route) abi_session.Config {
        return session_open.config(app, .{
            .route = route,
            .session_id = session_id,
            .permission_mode_code = abiPermissionCode(if (self.mode) |mode| AbiMode.read(mode) else app.permMode()),
            .rules = &self.rules.set,
            .skills = self.skills,
            .team = &self.team,
            .policy_json = self.policy_json,
        });
    }
};

const AbiSessionId = session_open.SessionId;

const abiRoute = session_open.route;

fn abiRouteTarget(app: *app_mod.App) error{ProviderNotOnAbi}!model_switch.Target {
    return .{
        .route = try abiRoute(app),
        .effort = if (app.config.reasoning_effort) |effort| effort.name() else null,
    };
}

const RouteNotice = struct {
    text: [1024]u8 = undefined,
    len: usize = 0,

    fn say(self: *RouteNotice, comptime fmt: []const u8, args: anytype) void {
        var buf: [1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        writer.print(fmt, args) catch {};
        const written = writer.buffered();
        var end = written.len;
        while (end > 0 and !std.unicode.utf8ValidateSlice(written[0..end])) end -= 1;
        const line = written[0..end];
        if (std.mem.eql(u8, line, self.text[0..self.len])) return;
        self.len = line.len;
        @memcpy(self.text[0..line.len], line);
        cmd_output.print("\x1b[33m{s}\x1b[0m\n", .{line});
    }

    fn clear(self: *RouteNotice) void {
        self.len = 0;
    }
};

fn followForeground(app: *app_mod.App, frontend: *foreground.Frontend) void {
    const session = frontend.session();
    if (frontend.standsIn() != .none) return;
    const dir = session.sessionDirectory() catch return;
    defer session.gpa.free(dir);
    app.setSessionSelectionDir(dir) catch {};
}

fn syncAbiRoute(host: *const TurnHost) bool {
    const stand_in = host.frontend.standsIn();
    if (stand_in != .none and host.app.unbound() == null) {
        const intended: []const u8 = switch (stand_in) {
            .session_id => |*id| id,
            .kernel_id, .none => "",
        };
        const config = host.start.config(host.app, .{ .new = intended }) catch {
            host.route_notice.say("This route's authentication setting is too long to pass to the session; it stays on its previous model.", .{});
            return false;
        };
        host.app.releaseTranscriptWriterForAbi();
        host.frontend.replace(config) catch {
            host.route_notice.say("The session for the selected model could not be opened ({s}); it is retried before the next turn.", .{host.frontend.lastFailure()});
            return false;
        };
        followForeground(host.app, host.frontend);
    }
    const target = abiRouteTarget(host.app) catch {
        host.route_notice.say("This route's authentication setting is too long to pass to the session; it stays on its previous model.", .{});
        return false;
    };
    host.frontend.syncForeground(target) catch {
        host.route_notice.say("The model change has not reached the session yet ({s}); it is retried before the next turn.", .{host.frontend.lastFailure()});
        return false;
    };
    host.route_notice.clear();
    return true;
}

const resolveSkills = session_open.resolveSkills;

fn startAbi(app: *app_mod.App, gpa: std.mem.Allocator) error{ OutOfMemory, InvalidPermissionRules }!AbiStart {
    var team = std.mem.zeroes(sdk.types.TeamConfigV1);
    team.struct_size = @sizeOf(sdk.types.TeamConfigV1);
    team.role_code = sdk.types.TEAM_ROLE_LEAD;
    const rules = permission_rules.Rules.fromApp(gpa, app) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidRule => {
            cmd_output.print("{s}A permission rule in your settings or --allowedTools/--disallowedTools cannot be parsed; fix it and start again.{s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
            return error.InvalidPermissionRules;
        },
        error.ResourceLimit => {
            cmd_output.print("{s}Your permission rules exceed the limit (at most 1024 rules, 64 KiB each, 1 MiB in total); trim them and start again.{s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
            return error.InvalidPermissionRules;
        },
    };
    errdefer rules.destroy(gpa);
    return .{ .policy_json = try session_open.runPolicyJson(app, gpa, .{ .configured_mcp = true }), .team = team, .rules = rules };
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

fn abiModelContext(app: *app_mod.App, mode: types_mod.PermissionMode) run_policy.ModelContext {
    const provider = app.provider();
    return .{
        .provider = @tagName(app.config.provider_kind),
        .model = app.activeModel(),
        .permission_mode = @tagName(mode),
        .max_input_tokens = provider.maxInputTokens(),
        .max_output_tokens = provider.maxTokens(),
    };
}

const AbiMode = struct {
    frontend: *foreground.Frontend,
    pending: std.atomic.Value(u8) = .init(none),
    refusal: abi_session.Refusal = .{},

    const none: u8 = 0xff;

    fn source(self: *AbiMode) render_region_mod.ModeSource {
        return .{ .ctx = self, .read = effective, .pending = pendingMode, .cycle = cycle };
    }

    fn read(self: *AbiMode) types_mod.PermissionMode {
        return internalMode(pendingMode(self) orelse effective(self));
    }

    fn effective(ctx: *anyopaque) sdk.protocol.PermissionMode {
        const self: *AbiMode = @ptrCast(@alignCast(ctx));
        return self.frontend.session().permission_mode;
    }

    fn pendingMode(ctx: *anyopaque) ?sdk.protocol.PermissionMode {
        const self: *AbiMode = @ptrCast(@alignCast(ctx));
        const pending = self.pending.load(.acquire);
        if (pending == none) return null;
        return @enumFromInt(pending);
    }

    fn cycle(ctx: *anyopaque) void {
        const self: *AbiMode = @ptrCast(@alignCast(ctx));
        self.set(app_mod.App.nextPermMode(self.read()));
    }

    fn set(self: *AbiMode, mode: types_mod.PermissionMode) void {
        if (self.frontend.session().setPermissionModeReporting(abiPermissionCode(mode), &self.refusal)) |_| {
            self.pending.store(none, .release);
        } else |_| self.pending.store(@intFromEnum(sdkMode(mode)), .release);
    }

    fn applyPending(self: *AbiMode) void {
        self.commitPending() catch {};
    }

    fn commitPending(self: *AbiMode) abi_session.Error!void {
        const pending = self.pending.load(.acquire);
        if (pending == none) return;
        const mode: sdk.protocol.PermissionMode = @enumFromInt(pending);
        self.refusal = .{};
        try self.frontend.session().setPermissionModeReporting(abiPermissionCode(internalMode(mode)), &self.refusal);
        self.pending.store(none, .release);
    }

    fn sdkMode(mode: types_mod.PermissionMode) sdk.protocol.PermissionMode {
        return switch (mode) {
            .default, .prompt => .default,
            .accept_edits => .accept_edits,
            .auto => .auto,
            .dont_ask => .dont_ask,
            .bypass_permissions, .bypass => .full_access,
        };
    }

    fn internalMode(mode: sdk.protocol.PermissionMode) types_mod.PermissionMode {
        return switch (mode) {
            .default => .default,
            .accept_edits => .accept_edits,
            .auto => .auto,
            .dont_ask => .dont_ask,
            .full_access => .bypass_permissions,
        };
    }
};

const TurnHost = struct {
    app: *app_mod.App,
    frontend: *foreground.Frontend,
    mcp: *mcp_status.Client,
    route_notice: *RouteNotice,
    mode: *AbiMode,
    evaluation: ?*abi_run_policy.Evaluation,
    start: *AbiStart,
    loop_remaining: *u32,
    allocator: std.mem.Allocator,
    tty: bool,
    stdin_fd: c_int,
    region: ?*render_region_mod.RenderRegion,
    msg_queue: *msg_queue_mod.MsgQueue,
    unsent_draft: *?input.LineEditor,
    history: *history_mod.History,
    feedback: *feedback_flow_mod.Flow,
    team: *teammates.Team,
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
    return .{ .region = region, .theme = &session_theme.theme, .alloc = host.allocator, .colorize = true, .verbose = app.config.verbose, .show_retry = true, .queue = host.msg_queue, .history = host.history, .abort_signal = &app.abort, .state_root = app.stateRoot(), .unsent_draft = host.unsent_draft, .input_abort = &app.abort };
}

/// What the spinner says while a request waits on MCP servers.
const MCP_WAIT_VERB = "Connecting to MCP servers";
const MCP_RECONNECT_VERB = "Reconnecting MCP servers";
const KG_WAIT_VERB = tui_backend_mod.KG_WAIT_VERB;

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
fn abiMcpSettled(host: *const TurnHost) bool {
    var status = host.mcp.read(host.allocator) catch return true;
    defer status.deinit();
    return status.ready();
}

fn followMcpConfiguration(host: *const TurnHost) void {
    host.mcp.follow(host.allocator, host.app.additionalDirs()) catch |err| switch (err) {
        error.Busy => {},
        else => {
            const why = host.mcp.lastRefusal();
            cmd_output.print("{s}MCP servers were not checked for changes: {s}{s}\n", .{ session_theme.theme.warn, if (why.len > 0) why else @errorName(err), session_theme.theme.reset });
        },
    };
}

fn waitForAbiMcp(host: *const TurnHost, tb: ?*tui_backend_mod.TuiBackend) bool {
    const app = host.app;
    if (abiMcpSettled(host)) return !app.abort.isAborted();
    cmd_output.flushEcho();
    const previous_verb: ?[]const u8 = if (host.region) |r| r.setSpinnerVerb(MCP_WAIT_VERB) else null;
    defer if (host.region) |r| {
        _ = r.setSpinnerVerb(previous_verb.?);
    };
    if (host.tty) if (tb) |b| b.startInput(host.stdin_fd, app, host.allocator) catch {};
    defer if (tb) |b| b.stopInput();
    while (!abiMcpSettled(host) and !app.abort.isAborted()) util_time.sleepMs(MCP_WAIT_POLL_MS);
    return !app.abort.isAborted();
}

fn refreshAbiCredential(host: *const TurnHost) void {
    const app = host.app;
    const refreshed = app.refreshRouteCredential() catch |err| {
        if (err == error.RefreshRejected and std.ascii.eqlIgnoreCase(app.config.provider_profile orelse "", "metask")) {
            cmd_output.print("\x1b[33mwarning: the provider OAuth refresh was rejected; run `metacodes login --provider metask --reauth` to log in again\x1b[0m\n", .{});
        } else {
            cmd_output.print("\x1b[33mwarning: could not refresh the provider credential ({s}); continuing with the current one\x1b[0m\n", .{@errorName(err)});
        }
        return;
    };
    if (!refreshed) return;
    const route = abiRoute(app) catch return;
    host.team.updateCredential(route, app.api_key) catch |err| {
        cmd_output.print("\x1b[33mwarning: the refreshed credential could not be handed to every teammate on this route ({s})\x1b[0m\n", .{@errorName(err)});
    };
    host.frontend.updateCredential(route, app.api_key) catch |err| {
        cmd_output.print("\x1b[33mwarning: the refreshed credential could not be handed to every session on this route ({s})\x1b[0m\n", .{@errorName(err)});
    };
}

fn credentialRejected(failure: ?sdk.protocol.ModelError) bool {
    const next_step = @import("metacodes-runner").next_step;
    const known = failure orelse return false;
    const category = std.meta.stringToEnum(@FieldType(next_step.Input, "category"), @tagName(known.category)) orelse return false;
    return next_step.situation(category, known.code) == .credential_rejected;
}

fn nextStepFor(app: *app_mod.App, arena: std.mem.Allocator, failure: ?sdk.protocol.ModelError) error{OutOfMemory}!?[]u8 {
    const runner = @import("metacodes-runner");
    const next_step = runner.next_step;
    const known = failure orelse return null;
    const category = std.meta.stringToEnum(@FieldType(next_step.Input, "category"), @tagName(known.category)) orelse return null;
    const route = next_step.routeOf(app) orelse return null;
    const state_root = app.stateRoot();
    return next_step.render(arena, .{
        .category = category,
        .code = known.code,
        .route = route,
        .env_path = if (state_root.len == 0) "" else try std.fs.path.join(arena, &.{ state_root, runner.app.state_env.file_name }),
        .surface = .interactive,
        .retry_after_ms = known.retry_after_ms,
    });
}

fn compactAbi(host: *const TurnHost) history_commands.CompactError!history_commands.Compacted {
    const app = host.app;
    var job = history_commands.Compaction.begin(host.frontend.session());
    defer host.mode.applyPending();
    const worker = @import("platform").thread.spawn(.full, history_commands.Compaction.run, .{&job}) catch {
        job.run();
        return job.outcome;
    };
    cmd_output.flushEcho();
    const region = host.region;
    if (region) |r| r.enterGenerating(app, host.msg_queue);
    defer if (region) |r| leaveGenerationRegion(app, r);
    const previous_verb: ?[]const u8 = if (region) |r| r.setSpinnerVerb(COMPACT_VERB) else null;
    defer if (region) |r| {
        _ = r.setSpinnerVerb(previous_verb.?);
    };
    const raw = if (host.tty) input.enterRawMode(host.stdin_fd) else null;
    defer if (raw) |o| input.restoreMode(host.stdin_fd, o);
    var tui_be: ?tui_backend_mod.TuiBackend = if (region) |r| turnBackend(host, r) else null;
    defer if (tui_be) |*tb| tb.deinit();
    if (host.tty) if (tui_be) |*tb| tb.startInput(host.stdin_fd, app, host.allocator) catch {};
    var abort_sent = false;
    while (!job.finished()) {
        if (!abort_sent and app.abort.isAborted()) {
            job.abort();
            abort_sent = true;
        }
        util_time.sleepMs(MCP_WAIT_POLL_MS);
    }
    worker.join();
    if (tui_be) |*tb| tb.stopInput();
    app.abort.reset();
    return job.outcome;
}

const COMPACT_VERB = "Compacting";

fn runTurnAbi(host: *const TurnHost, kind: TurnKind, request: foreground.Request) !void {
    const app = host.app;
    const allocator = host.allocator;
    if (refusedUnbound(app)) return;
    cmd_output.end();
    const gen_region = host.region;
    if (gen_region) |r| r.enterGenerating(app, host.msg_queue);
    defer if (gen_region) |r| leaveGenerationRegion(app, r);
    if (host.tty) terminal_title.setFromApp(app, .working);
    const gen_raw_orig = if (host.tty) enterTurnRaw(host.stdin_fd, host.unsent_draft) else null;
    defer if (gen_raw_orig) |o| restoreTurnRaw(host.stdin_fd, o, host.unsent_draft);
    var tui_be: ?tui_backend_mod.TuiBackend = if (gen_region) |r| turnBackend(host, r) else null;
    defer if (tui_be) |*tb| tb.deinit();
    followMcpConfiguration(host);
    if (!waitForAbiMcp(host, if (tui_be) |*tb| tb else null)) {
        if (gen_region) |r| leaveGenerationRegion(app, r);
        app.abort.reset();
        printInterrupted();
        return;
    }

    refreshAbiCredential(host);
    if (!syncAbiRoute(host)) {
        if (gen_region) |r| leaveGenerationRegion(app, r);
        cmd_output.print("\x1b[31mThis turn did not start: the session is not on the selected model yet.\x1b[0m\n", .{});
        return;
    }
    host.frontend.session().forgetRefusal();
    session_open.followModelTiers(app, allocator, host.frontend.session()) catch |err| {
        if (gen_region) |r| leaveGenerationRegion(app, r);
        const why = host.frontend.session().lastRefusal();
        cmd_output.print("\x1b[31mThis turn did not start: the session's sub-agent model tiers could not be updated ({s}).\x1b[0m\n", .{if (why.len > 0) why else foreground.failureText(err)});
        return;
    };
    var skill_reason: skill_catalog.Reason = .{};
    if (!syncAbiSkills(host, &skill_reason)) {
        if (gen_region) |r| leaveGenerationRegion(app, r);
        const why = skill_reason.text();
        cmd_output.print("\x1b[31mThis turn did not start: the session's Skill settings could not be updated ({s}).\x1b[0m\n", .{if (why.len > 0) why else "refused"});
        return;
    }

    var integrity_report = run_policy.IntegrityReport.init(allocator);
    defer integrity_report.deinit();
    var prepared = try abi_run_policy.Prepared.init(allocator, abiPolicySource(kind), app.config, .{
        .journal_available = true,
        .evaluation = host.evaluation,
        .model = abiModelContext(app, AbiMode.read(host.mode)),
        .abort = &app.abort,
        .integrity_report = &integrity_report,
        .limits = .{ .max_turns = maxTurnsFromEnv(), .cost_budget_usd = costBudgetFromEnv() },
    });
    defer prepared.deinit();
    var options = std.mem.zeroes(sdk.types.RunOptionsV1);
    options.struct_size = @sizeOf(sdk.types.RunOptionsV1);
    options.max_turns = prepared.max_turns;

    if (host.tty) if (tui_be) |*tb| try tb.startInput(host.stdin_fd, app, allocator);
    defer host.mode.applyPending();
    const messages_before = host.frontend.session().message_count;
    host.frontend.session().forgetRefusal();
    const result = host.frontend.run(request, options, host.msg_queue, .{
        .backend = if (tui_be) |*tb| tb else null,
        .policy = &prepared,
    }) catch |err| {
        if (tui_be) |*tb| tb.stopInput();
        if (gen_region) |r| leaveGenerationRegion(app, r);
        if (host.tty) terminal_title.setFromApp(app, .idle);
        if (host.tty) finishTurnInput(host.stdin_fd, &tui_be);
        printAbandonedNotice(host);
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
    if (host.tty) finishTurnInput(host.stdin_fd, &tui_be);
    app.abort.reset();

    printAbandonedNotice(host);
    if (gen_region == null) printReply(host, messages_before);
    startTeammates(host);
    if (integrity_report.renderNotice(allocator) catch null) |notice| {
        defer allocator.free(notice);
        cmd_output.print("\x1b[33m{s}\x1b[0m\n", .{notice});
    }
    if (host.evaluation) |evaluation| if (evaluation.budgetExhausted()) return error.EvaluationBudgetExhausted;
    switch (result.stop_reason_code) {
        sdk.types.STOP_END_TURN => if (onMetaskSignIn(app)) {
            g_metask_sign_in_refused = false;
        },
        sdk.types.STOP_ABORTED => printInterrupted(),
        sdk.types.STOP_MAX_TURNS => {
            cmd_output.print("\x1b[33mStopped after {d} turns; the task may be unfinished.\x1b[0m\n", .{result.turns});
            cmd_output.print("\x1b[33mType your next step to continue, or change direction.\x1b[0m\n", .{});
        },
        sdk.types.STOP_API_ERROR => {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const failure = host.frontend.session().lastModelError(scratch.allocator());
            defer host.feedback.reportModelError(app, host.frontend.session().session_id, failure);
            if (credentialRejected(failure) and onMetaskSignIn(app)) g_metask_sign_in_refused = true;
            const advice = nextStepFor(app, scratch.allocator(), failure) catch null;
            const next = advice orelse "Retry with /retry, or switch models or compact the context first.";
            if (failure) |known| {
                cmd_output.print("\x1b[31mAPI request failed; the turn stopped.\n  {s}\n{s}\x1b[0m\n", .{ known.message, next });
            } else cmd_output.print("\x1b[31mAPI request failed (retries exhausted, server error, or context too long); the turn stopped.\n{s}\x1b[0m\n", .{next});
        },
        sdk.types.STOP_BUDGET => cmd_output.print("\x1b[33mCost budget reached; the turn stopped.\nType your next step to continue, or raise METACODES_COST_BUDGET.\x1b[0m\n", .{}),
        sdk.types.STOP_BACKGROUNDED => handOffToBackground(host, options, request),
        else => {},
    }
}

fn printReply(host: *const TurnHost, messages_before: u64) void {
    const session = host.frontend.session();
    var stored = saved_transcript.Snapshot.read(host.allocator, session.api, session.runtime, session.workspace_root, session.session_id, 1000) catch return;
    defer stored.deinit();
    for (stored.messages) |message| {
        if (message.index < messages_before or message.role != .assistant) continue;
        for (message.blocks) |block| switch (block) {
            .text => |text| cmd_output.print("{s}\n", .{text.text}),
            else => {},
        };
    }
}

fn handOffToBackground(host: *const TurnHost, options: sdk.types.RunOptionsV1, request: foreground.Request) void {
    const app = host.app;
    host.mode.commitPending() catch |err| {
        const why = host.mode.refusal.text();
        cmd_output.print("\x1b[31mThe turn stopped but did not move to the background: the permission mode you chose could not be applied ({s}).\x1b[0m\n", .{if (why.len > 0) why else foreground.failureText(err)});
        return;
    };
    const config = host.start.config(app, .{ .new = "" }) catch {
        cmd_output.print("\x1b[31mThe turn stopped but could not move to the background: no session can be opened for this provider.\x1b[0m\n", .{});
        return;
    };
    host.frontend.handoff(config, options, backgroundLabel(request)) catch {
        cmd_output.print("\x1b[31mThe turn stopped but could not move to the background: {s}\x1b[0m\n", .{host.frontend.lastFailure()});
        return;
    };
    followForeground(app, host.frontend);
    cmd_output.print("\x1b[36m⤳ Running in the background (see the agent list); this is a new session.\x1b[0m\n", .{});
}

fn backgroundLabel(request: foreground.Request) []const u8 {
    const text = switch (request) {
        .text => |parts| if (parts.len > 0) parts[0] else "",
        else => "",
    };
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const line = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
    var end = @min(line.len, 80);
    while (end > 0 and end < line.len and (line[end] & 0xC0) == 0x80) end -= 1;
    return line[0..end];
}

fn regrantSkills(app: *app_mod.App, skills: ?*skill_catalog.Catalog) void {
    const catalog = skills orelse return;
    catalog.regrant(&app.skill_runtime);
}

fn refreshSkillCatalog(host: *const TurnHost) void {
    const app = host.app;
    const before = app.currentSkills();
    app.pollSkillChanges();
    if (app.currentSkills() != before) host.start.skills_stale = true;
    if (!host.start.skills_stale) return;
    const current = if (host.start.skills) |*catalog| catalog else return;
    const kernel = kernel_runtime.started() orelse return;
    const next = resolveSkills(app, host.allocator, kernel, host.start.skill_workspace_root, host.start.skill_workspace_home) catch return;
    host.start.skills_stale = !skill_catalog.Catalog.replace(host.allocator, current, next);
}

fn refreshPermissionRules(host: *const TurnHost) void {
    const previous = host.start.rules;
    if (permission_rules.Rules.rememberedCount(host.app) == previous.remembered) return;
    const next = permission_rules.Rules.fromApp(host.allocator, host.app) catch return;
    previous.destroy(host.allocator);
    host.start.rules = next;
}

fn syncAbiSkills(host: *const TurnHost, reason: *skill_catalog.Reason) bool {
    refreshSkillCatalog(host);
    const catalog = host.start.skills orelse return true;
    return host.frontend.syncSkills(catalog, reason);
}

fn runCatalogSkill(host: *const TurnHost, skills: ?*skill_catalog.Catalog, rest: []const u8) !bool {
    const catalog = skills orelse return false;
    const head = switch (skill_cli_adapter.parseSlashSyntax(rest)) {
        .command => |value| value,
        .not_a_command => return false,
    };
    const skill = catalog.find(head) orelse return false;
    if (!skill.user_invocable or !host.app.skill_runtime.overrideState(head).userInvocable()) return false;
    const values = skill_cli_adapter.parseSlashValues(host.allocator, std.mem.trim(u8, rest[head.len..], " \t")) catch |err| {
        cmd_output.print("\x1b[31m/{s}: invalid Skill arguments: {s}\x1b[0m\n", .{ head, @errorName(err) });
        return true;
    };
    defer {
        for (values) |value| host.allocator.free(value);
        host.allocator.free(values);
    }
    const arguments = if (values.len == 0) null else try std.json.Stringify.valueAlloc(host.allocator, .{ .values = values }, .{});
    defer if (arguments) |owned| host.allocator.free(owned);
    var invocation = std.mem.zeroes(sdk.types.RunInputV1);
    invocation.struct_size = @sizeOf(sdk.types.RunInputV1);
    invocation.kind_code = sdk.types.RUN_INPUT_SKILL;
    invocation.skill_id = sdk.bytesView(skill.skill_id);
    invocation.catalog_revision = sdk.bytesView(catalog.revision);
    if (arguments) |encoded| invocation.arguments_json = sdk.bytesView(encoded);
    try runTurnAbi(host, .skill, .{ .typed = invocation });
    return true;
}

fn printEditableAbi(host: *const TurnHost) void {
    const kernel = kernel_runtime.started() orelse return;
    const session = host.frontend.session();
    var snapshot = saved_transcript.Snapshot.read(host.allocator, kernel.api, kernel.runtime, session.workspace_root, session.session_id, 200) catch |err| {
        cmd_output.print("\x1b[31m/edit failed: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    defer snapshot.deinit();
    var listed: usize = 0;
    for (snapshot.messages) |message| {
        if (message.role != .user or message.origin != .participant) continue;
        const text = for (message.blocks) |block| switch (block) {
            .text => |t| if (!t.host_injected) break t.text,
            else => {},
        } else continue;
        listed += 1;
        const body = std.mem.trim(u8, text, " \t\r\n");
        const first_line = body[0 .. std.mem.indexOfScalar(u8, body, '\n') orelse body.len];
        const end = @import("metacodes-base").util.utf8.prefixEnd(first_line, 72);
        cmd_output.print("  {d: >4}  {s}{s}", .{ message.index + 1, first_line[0..end], if (end < first_line.len or first_line.len < body.len) " …" else "" });
        if (message.index < snapshot.compact_boundary) cmd_output.print("  (compacted; cannot be edited)", .{});
        cmd_output.print("\n", .{});
    }
    if (listed == 0) {
        cmd_output.print("No messages of yours to edit yet.\n", .{});
    } else cmd_output.print("{s}\n", .{history_commands.edit_usage});
}

fn fireDueCronsAbi(host: *const TurnHost) !void {
    if (host.app.unbound() != null) return;
    var client: scheduled.Client = .{ .session = host.frontend.session() };
    var due = client.takeDue(host.allocator, 16) catch return;
    defer due.deinit();
    for (due.value.prompts) |prompt| {
        cmd_output.print("\x1b[2m[cron fired]\x1b[0m {s}\n", .{prompt});
        try runTurnAbi(host, .macro, .{ .text = &.{prompt} });
    }
}

fn runLoopContinuationAbi(host: *const TurnHost, queued_count: usize) !bool {
    const remaining = host.loop_remaining;
    const aborted = host.app.abort.isAborted();
    if (!loop_control.inputReady(remaining.*, queued_count, aborted)) return false;
    const client: loop_control.Client = .{ .session = host.frontend.session(), .remaining = remaining };
    const gate = client.gate(host.allocator, queued_count, aborted) catch return false;
    if (gate.goal_state == .budget_limited) {
        remaining.* = 0;
        cmd_output.print("\x1b[2m[goal budget reached]\x1b[0m\n", .{});
        return false;
    }
    remaining.* = gate.nextRemaining() orelse return false;
    cmd_output.print("\x1b[2m[loop continuation: {d} remaining]\x1b[0m\n", .{remaining.*});
    try runTurnAbi(host, .macro, .goal_continuation);
    if (host.frontend.lastGoalStatus() == .budget_limited) {
        remaining.* = 0;
        cmd_output.print("\x1b[2m[goal budget reached]\x1b[0m\n", .{});
    } else if (remaining.* == 0) cmd_output.print("\x1b[2m[loop continuation stopped: limit reached]\x1b[0m\n", .{});
    return true;
}

fn handleGoalAbi(host: *const TurnHost, rest: []const u8) void {
    const command = goal_commands.parse(rest);
    var client: goal_commands.Client = .{ .session = host.frontend.session() };
    switch (command) {
        .help => return printGoalHelp(),
        .run => |n| return applyLoopAbi(host, .{ .on = n }),
        .stop => return applyLoopAbi(host, .off),
        .invalid => {
            cmd_output.print("usage: /goal [view|set <objective>|edit <objective>|budget <tokens|none>|pause|resume|run [n]|stop|complete|blocked|clear]\n", .{});
            return;
        },
        .view => {},
        else => client.apply(command) catch |err| {
            const why = client.lastRefusal();
            cmd_output.print("\x1b[31m/goal failed: {s}\x1b[0m\n", .{if (why.len > 0) why else @errorName(err)});
            return;
        },
    }
    switch (command) {
        .clear => return cmd_output.print("Goal cleared.\n", .{}),
        .set => cmd_output.print("Goal set.\n", .{}),
        .edit => cmd_output.print("Goal updated.\n", .{}),
        else => {},
    }
    printGoalAbi(host);
}

fn printGoalAbi(host: *const TurnHost) void {
    var client: goal_commands.Client = .{ .session = host.frontend.session() };
    var snapshot = client.read(host.allocator) catch |err| {
        cmd_output.print("\x1b[31m/goal failed: {s}\x1b[0m\n", .{@errorName(err)});
        return;
    };
    defer snapshot.deinit();
    const g = snapshot.goal orelse {
        cmd_output.print("No goal set. Use /goal set <objective>.\n", .{});
        return;
    };
    cmd_output.print("\x1b[1mGoal\x1b[0m [{s}]\n", .{@tagName(g.status)});
    cmd_output.print("  id:      {s}\n", .{g.id});
    cmd_output.print("  target:  {s}\n", .{g.objective});
    if (g.token_budget) |budget| {
        const left: u64 = if (g.tokens_used >= budget) 0 else budget - g.tokens_used;
        cmd_output.print("  budget:  {d} tokens ({d} used, {d} left)\n", .{ budget, g.tokens_used, left });
    } else cmd_output.print("  budget:  none ({d} tokens used)\n", .{g.tokens_used});
}

fn handleLoopAbi(host: *const TurnHost, rest: []const u8) void {
    const command = loop_control.parse(rest);
    if (command == .invalid) {
        cmd_output.print("usage: /loop [status|on [max-continuations]|off]\n", .{});
        return;
    }
    applyLoopAbi(host, command);
}

fn applyLoopAbi(host: *const TurnHost, command: loop_control.Command) void {
    const client: loop_control.Client = .{ .session = host.frontend.session(), .remaining = host.loop_remaining };
    client.apply(host.allocator, command) catch |err| {
        switch (err) {
            error.MissingGoal => cmd_output.print("Set a goal first: /goal set <objective>\n", .{}),
            error.GoalNotActive => cmd_output.print("Goal must be active before loop continuation can start.\n", .{}),
            else => cmd_output.print("\x1b[31m/loop failed: {s}\x1b[0m\n", .{@errorName(err)}),
        }
        return;
    };
    if (command == .off) return cmd_output.print("Loop continuation stopped.\n", .{});
    const remaining = host.loop_remaining.*;
    cmd_output.print("Loop continuation: {s}", .{if (remaining > 0) "on" else "off"});
    if (remaining > 0) cmd_output.print(" ({d} remaining)", .{remaining});
    var jobs_client: scheduled.Client = .{ .session = host.frontend.session() };
    if (jobs_client.list(host.allocator)) |listing| {
        var owned = listing;
        defer owned.deinit();
        if (owned.value.dynamicWakeup() catch null) |job| cmd_output.print(" (next wakeup at unix {d})", .{job.next_fire_unix});
    } else |_| {}
    cmd_output.print("\n", .{});
    var goal_client: goal_commands.Client = .{ .session = host.frontend.session() };
    if (goal_client.read(host.allocator)) |snapshot| {
        var owned = snapshot;
        defer owned.deinit();
        if (owned.goal) |g| cmd_output.print("Goal status: {s}\n", .{@tagName(g.status)}) else cmd_output.print("No goal set.\n", .{});
    } else |_| {}
}

/// Drain stdin buffer: 非阻塞丢弃剩余输入。生成结束后调用，避免用户在 LLM 输出时
/// 误按的字符进入下一轮输入缓冲。Through discardPendingInput: on Windows a bare
/// modifier pressed during the reply is a readable key-down that ReadConsoleW
/// would block on, holding the next prompt until a printable key.
fn drainStdin(fd: c_int) void {
    platform_term.discardPendingInput(fd);
}

fn keepPendingInput(fd: c_int, has_draft: bool) bool {
    platform_term.dropSilentInput(fd);
    if (has_draft) return true;
    while (true) {
        const rc = platform_term.waitReadable(fd, 0);
        if (rc < 0 and input.retryInterruptedRead(fd)) continue;
        if (rc <= 0) return false;
        if (@import("builtin").os.tag != .windows) return true;
        platform_term.dropSilentInput(fd);
        const recheck = platform_term.waitReadable(fd, 0);
        if (recheck < 0 and input.retryInterruptedRead(fd)) continue;
        return recheck > 0;
    }
}

fn enterTurnRaw(fd: c_int, unsent_draft: *const ?input.LineEditor) ?platform_term.SavedMode {
    return if (keepPendingInput(fd, unsent_draft.* != null))
        input.enterRawModeKeepingInput(fd)
    else
        input.enterRawMode(fd);
}

fn restoreTurnRaw(fd: c_int, saved: platform_term.SavedMode, unsent_draft: *const ?input.LineEditor) void {
    if (keepPendingInput(fd, unsent_draft.* != null))
        input.restoreModeKeepingInput(fd, saved)
    else
        input.restoreMode(fd, saved);
}

fn finishTurnInput(fd: c_int, tui_be: *?tui_backend_mod.TuiBackend) void {
    const has_draft = if (tui_be.*) |*tb| tb.hasDraft() else false;
    if (!keepPendingInput(fd, has_draft)) drainStdin(fd);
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
fn mcpFooterKey(app: *const app_mod.App, region: *render_region_mod.RenderRegion) u64 {
    const status = region.mcpSnapshot(app);
    return @as(u64, status.settled) | (@as(u64, status.failed) << 24) |
        (@as(u64, @intFromBool(status.acknowledged)) << 48) | (@as(u64, @intFromBool(status.published)) << 49);
}

/// Windows resize 轮询的上次尺寸(无 SIGWINCH,poll 超时 tick 比对;仅 REPL 单线程读写)。
var g_last_ws: ?platform_term.TermSize = null;

var g_idle_lead_report: ?[]u8 = null;

fn idleLeadReport(allocator: std.mem.Allocator, session: *abi_session.Session) ?[]u8 {
    return session.pollTeamInput(allocator) catch null;
}

fn scheduledPromptDue(allocator: std.mem.Allocator, session: *abi_session.Session) bool {
    var client: scheduled.Client = .{ .session = session };
    return client.hasDue(allocator, util_time.nowUnix()) catch false;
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
fn startTeammates(host: *const TurnHost) void {
    const app = host.app;
    if (!app.config.agent_teams) return;
    const config = host.start.config(app, .{ .new = "" }) catch return;
    const project = app.project_dir_or_empty();
    const worktrees = app.config.teammate_out_of_process and project.len > 0;
    const worktree_policy = if (worktrees) session_open.runPolicyJson(app, host.allocator, .{ .configured_mcp = false }) catch return else "";
    defer if (worktrees) host.allocator.free(worktree_policy);
    host.team.fulfil(.{
        .lead = host.frontend.session(),
        .config = config,
        .placement = if (worktrees)
            .{ .worktree = .{ .state_root = app.stateRoot(), .repo_root = project, .run_policy_json = worktree_policy } }
        else
            .shared,
        .max_turns = maxTurnsFromEnv(),
    }) catch {
        cmd_output.print("{s}Teammates could not be started: out of memory{s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
    };
}

fn keepTeammates(host: *const TurnHost, lead_reports: *std.ArrayList(u8)) void {
    const described = host.frontend.session().teamName(host.allocator);
    const foreground_team: teammates.ForegroundTeam = if (described) |maybe|
        (if (maybe) |name| .{ .named = name } else .none)
    else |_|
        .unknown;
    defer if (described) |maybe| if (maybe) |name| host.allocator.free(name) else {} else |_| {};
    host.team.retain(host.frontend, foreground_team);
    const failures = host.team.takeFailures() catch return;
    defer host.team.freeFailures(failures);
    for (failures) |failure| {
        cmd_output.print("{s}Teammate {s} was not started: {s}{s}\n", .{ session_theme.theme.danger, failure.name, failure.reason, session_theme.theme.reset });
        const report = std.fmt.allocPrint(host.allocator, "<teammate-status from=\"{s}\" state=\"failed\">teammate was not started: {s}</teammate-status>", .{ failure.name, failure.reason }) catch continue;
        defer host.allocator.free(report);
        appendLeadReport(host.allocator, lead_reports, report) catch {};
    }
}

fn printAbandonedNotice(host: *const TurnHost) void {
    printNotice(session_theme.theme.warn, host.frontend.session().takeAbandonedNotice() orelse return);
}

fn leaveGenerationRegion(app: *app_mod.App, region: *render_region_mod.RenderRegion) void {
    if (!region.isGenerating()) return;
    if (region.pickerOpen()) app.pending_overlay = .model_picker_kept;
    region.leaveGenerating(app);
}

/// End the input phase of the shared region (idempotent). Everything the read
/// opened closes with it (#330); a picker still open is handed to the next
/// phase the same way a reply hands it off.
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
        if (std.mem.eql(u8, cmd.name, "/models") and !app.hasAccountKeyList()) continue;
        var entry = cmd;
        if (!app.config.preview.features().teamwork and std.mem.eql(u8, cmd.name, "/teamwork")) continue;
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

const StatusView = struct {
    session: *abi_session.Session,
    mode: types_mod.PermissionMode,
    mcp: *mcp_status.Client,
};

fn printStatus(app: *app_mod.App, view: StatusView) void {
    var out: std.Io.Writer.Allocating = .init(app.allocator);
    defer out.deinit();
    writeSessionStatus(app, &out.writer, view) catch {
        cmd_output.print("{s}(out of memory rendering the status){s}\n", .{ session_theme.theme.danger, session_theme.theme.reset });
        return;
    };
    cmd_output.print("{s}", .{out.written()});
}

fn writeSessionStatus(app: *app_mod.App, w: *std.Io.Writer, view: StatusView) !void {
    var route: std.Io.Writer.Allocating = .init(app.allocator);
    defer route.deinit();
    try app.writeStatus(&route.writer);
    var lines = std.mem.splitScalar(u8, route.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "  Context:")) {
            view.session.refresh() catch {};
            try history_commands.writeContextLine(w, view.session.context);
            continue;
        }
        try w.print("{s}\n", .{line});
    }
    try w.print("  Permissions: {s}\n", .{modeName(view.mode)});
    try w.print("  Skills:      {d}\n", .{app.currentSkills().len()});
    if (view.mcp.read(app.allocator)) |status| {
        var owned = status;
        defer owned.deinit();
        const configured = owned.configured;
        if (owned.ready()) {
            try w.print("  MCP servers: {d}\n", .{configured.servers.len});
        } else try w.print("  MCP servers: {d} connecting (see /mcp)\n", .{configured.total -| configured.settled});
    } else |_| try w.writeAll("  MCP servers: unavailable (see /mcp)\n");
    const root = app.stateRoot();
    if (root.len == 0) return w.writeAll("  Config file: none, HOME is not set\n");
    const path = try std.fs.path.joinZ(app.allocator, &.{ root, "config.json" });
    defer app.allocator.free(path);
    try w.print("  Config file: {s}{s}\n", .{ path, if (pfs.exists(path.ptr)) "" else " (not created yet)" });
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

/// `⏺ Unknown command: /hlep. Did you mean /help?` in place of the command's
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
        if (host.region) |region| return readLineRaw(host.stdin_fd, host.allocator, host.history, host.app, region, host.unsent_draft, null) catch null;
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
    idle: ?struct { frontend: *foreground.Frontend, team: *teamwork.Session },
) ![]u8 {
    const idle_session = if (idle) |context| context.frontend.session() else null;
    const orig = enterTurnRaw(fd, unsent_draft) orelse {
        // 无法进 raw mode：退化
        return readLineBuffered(allocator, fd);
    };
    defer input.restoreMode(fd, orig);

    var editor = unsent_draft.* orelse input.LineEditor.init(allocator);
    unsent_draft.* = null;
    defer editor.deinit();

    var parser = input.KeyParser{};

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
            if (region.transcriptLines(allocator, region.theme)) |lines| transcript_viewer.runLines(fd, allocator, lines, rows0, region.theme) catch {};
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
            const key_menu = r.modelsMenuOpen(ed.view());
            if (!key_menu) a.models_picker_key_index = null;
            // The key menu draws the account's key list, loaded on first sight.
            if (key_menu) a.ensureApiKeyCatalog();
            r.setInput(ed.view(), ed.cursor);
            r.render(a);
        }
    }.call;

    // MCP servers settle in the background while this read waits: the idle
    // tick redraws the footer whenever its MCP notice would change.
    var mcp_footer_seen = mcpFooterKey(app, region);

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
                const prompt_idle = idle_session != null and app.unbound() == null and
                    !parser.pendingEsc() and editor.view().len == 0 and !region.escapeClosesOverlay();
                if (prompt_idle) {
                    if (scheduledPromptDue(allocator, idle_session.?)) return error.ScheduledPromptDue;
                    if (idleLeadReport(allocator, idle_session.?)) |report| {
                        g_idle_lead_report = report;
                        return error.LeadReportArrived;
                    }
                }
            }
            // A double-press window that ran out takes its hint with it.
            if (rc <= 0 and region.expirePress(util_time.nowMs())) redraw(region, &editor, app);
            if (rc <= 0) {
                const key = mcpFooterKey(app, region);
                if (key != mcp_footer_seen) {
                    mcp_footer_seen = key;
                    redraw(region, &editor, app);
                }
                if (openRouterTick(app, region)) redraw(region, &editor, app);
                if (app.takeApiKeyCatalog()) redraw(region, &editor, app);
                if (app.takeModelsRefresh()) redraw(region, &editor, app);
                if (metaskListTick(app, region)) redraw(region, &editor, app);
                if (idle) |context| context.team.poll(context.frontend);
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

        // 取键:合成键(孤立 ESC 超时兑现)优先;否则读一字节喂 parser。
        // parser.feed 返 null = 序列未完成(如刚收 ESC / CSI 中段)→ 回头继续读。
        const key = if (synthetic_key) |sk| sk else blk: {
            const n = platform_term.readInput(fd, &b);
            if (n < 0) {
                if (input.retryInterruptedRead(fd)) continue;
                return error.ReadError;
            }
            if (n == 0) return error.Eof;

            break :blk (if (!region.overlayTakesKeys()) parser.feedEditorRead(fd, b[0]) else parser.feedRead(fd, b[0])) orelse continue;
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
            const eff = region.applyEvent(app, .{ .key = .{ .key = key, .now_ms = util_time.nowMs(), .pasted = parser.pasting() } });
            switch (eff.action) {
                .pass_to_editor => {},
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
                        app.models_picker_chosen_effort = .none;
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
                    stageModelsPickerEffort(app, model_idx, region.ui.phase.input.slash_sel);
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
                    if (region.transcriptLines(allocator, region.theme)) |lines| transcript_viewer.runLines(fd, allocator, lines, rows, region.theme) catch {};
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
                    region.cyclePermissionMode(app);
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
                    const killed = region.killBackground();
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

fn historyPath(allocator: std.mem.Allocator, state_root: []const u8) ![]u8 {
    if (state_root.len == 0) return error.NoHome;
    return std.fs.path.join(allocator, &.{ state_root, "history" });
}

// ============================================================================
// /doctor /config /init /mcp /commit /review handlers
// ============================================================================

// COMMIT/REVIEW/INIT 宏 prompt 常量已归 session_service(U11:web/daemon 同源注入)。

fn handleEffort(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    _ = allocator;
    const levels = app.routeReasoningLevels();
    if (rest.len == 0) {
        // 无参:显示当前
        const cur = app.provider().reasoningEffort();
        const cur_str = if (cur) |e| @tagName(e) else "not set (the route's default)";
        cmd_output.print("Current reasoning effort: {s}\n", .{cur_str});
        printEffortChoices(levels orelse .initFull());
        return;
    }
    if (std.ascii.eqlIgnoreCase(rest, "default")) {
        var svc = session_service.SessionService.init(app);
        _ = svc.clearReasoningEffort();
        cmd_output.print("reasoning effort set to default\n", .{});
        return;
    }
    const effort = types_mod.ReasoningEffort.parse(rest) orelse {
        cmd_output.print("\x1b[31minvalid effort '{s}'\x1b[0m\n", .{rest});
        printEffortChoices(levels orelse .initFull());
        return;
    };
    // U11:设置经 service,渲染留此。
    var svc = session_service.SessionService.init(app);
    const o = svc.setReasoningEffort(effort);
    if (!o.ok) {
        const why = switch (o.data) {
            .err_name => |name| name,
            .text => |text| text,
            else => "",
        };
        cmd_output.print("\x1b[31m/effort failed: {s}\x1b[0m\n", .{why});
        if (levels) |set| if (set.count() > 0) printEffortChoices(set);
        return;
    }
    cmd_output.print("reasoning effort set to {s}\n", .{@tagName(effort)});
}

fn printEffortChoices(levels: std.EnumSet(types_mod.ReasoningEffort)) void {
    if (levels.count() == 0) {
        cmd_output.print("The current model takes no reasoning level to choose.\n", .{});
        return;
    }
    var buf: [96]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var it = levels.iterator();
    while (it.next()) |level| {
        if (w.end > 0) w.writeByte('|') catch {};
        w.writeAll(level.name()) catch {};
    }
    cmd_output.print("Usage: /effort <{s}>\n", .{w.buffered()});
}

pub fn handleModel(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8) !void {
    const pending_effort = app.models_picker_chosen_effort;
    app.models_picker_chosen_effort = .none;
    const candidates = try model_command.collectCandidates(allocator, app.config.provider_kind, app.api_client.catalog.entries.items);
    defer allocator.free(candidates);

    switch (model_command.parseQuery(rest)) {
        .help => {
            printModelHelp();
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
                    switch (pending_effort) {
                        .none => {},
                        .clear => {
                            app.clearReasoningEffort();
                            app.persistLoginSelection();
                        },
                        .set => |effort| {
                            try app.setReasoningEffort(effort);
                            app.persistLoginSelection();
                        },
                    }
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
            _ = try switchModel(app, allocator, candidates, resolved, pending_effort);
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
        \\Usage: /login [--no-browser] [--reauth]
        \\       /login <provider> [--device-code] [--no-browser] [--client-id <id>]
        \\With no provider, sign in to Metask in the browser, as `metacodes login`
        \\does, and choose a model and a reasoning level; the session and new
        \\sessions use it. /login metask does the same with a code confirmed on
        \\any device; in an SSH session /login asks which way, the code first
        \\(--no-browser keeps the browser there). Signed in to Metask already,
        \\/login and /login metask say so and keep the sign-in unless you choose
        \\to sign in again (--reauth goes straight there): that ends the current
        \\sign-in at Metask. A browser on another computer
        \\ends on a page that does not load: paste that page's address into the
        \\pane to finish the sign-in here. With another provider, sign in to that provider; the login
        \\is stored where `metacodes login --provider <id>` stores it. A provider
        \\whose site creates the key (OpenRouter) asks which way: the browser here,
        \\or another device (--device-code), whose page shows a code to paste back.
        \\/logout signs out of Metask; /logout <provider> forgets that provider's key.
        \\
    , .{});
}

const LoginArgs = struct { provider: ?[]const u8, options: LoginOptions, reauth: bool = false };
const LoginParse = union(enum) { usage, unknown: []const u8, ok: LoginArgs };

/// `/login` takes the CLI's flags with the CLI's rule: an argument it does not
/// know refuses the whole command rather than starting a flow the user did not
/// ask for.
fn parseLoginArgs(rest: []const u8) LoginParse {
    var provider_name: ?[]const u8 = null;
    var options: LoginOptions = .{};
    var reauth = false;
    var parts = std.mem.tokenizeAny(u8, rest, " \t");
    while (parts.next()) |arg| {
        if (std.mem.eql(u8, arg, "--device-code")) {
            options.method = .device_code;
        } else if (std.mem.eql(u8, arg, "--reauth")) {
            reauth = true;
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
    return .{ .ok = .{ .provider = provider_name, .options = options, .reauth = reauth } };
}

var g_metask_sign_in_refused = false;

fn keptMetaskSignIn(app: *app_mod.App) bool {
    if (!kernel_auth.metaskSignedIn(app.allocator)) return false;
    const refused = g_metask_sign_in_refused or startedWithoutMetaskSignIn(app);
    var line_buf: [192]u8 = undefined;
    var dialog: dialogs.MetaskSignedInDialog = .{
        .model_and_level = if (refused) "" else sessionModelAndLevel(app, &line_buf),
        .refused = refused,
        .sel = if (refused) 1 else 0,
    };
    runDialog(dialogs.MetaskSignedInDialog, &dialog, app);
    switch (dialog.outcome) {
        .keep => cmd_output.print("{s}\n", .{if (refused)
            "Kept the stored Metask sign-in · /login --reauth signs in again"
        else
            "Still signed in to Metask · /model to change the model"}),
        .sign_out => handleLogout(app, ""),
        .sign_in_again => return false,
    }
    return true;
}

fn startedWithoutMetaskSignIn(app: *const app_mod.App) bool {
    const why = app.unbound() orelse return false;
    return switch (why) {
        .missing_credential => |id| id.eqlText("metask"),
        else => false,
    };
}

fn onMetaskSignIn(app: *const app_mod.App) bool {
    if (!app.config.metask_oauth_selected) return false;
    if (app.live_route) |live| return live.provider.eqlText("metask");
    return true;
}

fn sessionModelAndLevel(app: *const app_mod.App, buffer: []u8) []const u8 {
    if (!onMetaskSignIn(app)) return "";
    const model = app.activeModel();
    const effort = app.config.reasoning_effort orelse return model;
    if (!effort.active()) return model;
    return std.fmt.bufPrint(buffer, "{s} · reasoning {s}", .{ model, effort.name() }) catch model;
}

fn printedStoredMetaskSignIn(app: *app_mod.App) bool {
    if (!kernel_auth.metaskSignedIn(app.allocator)) return false;
    cmd_output.print("A Metask sign-in is already stored here.\n", .{});
    cmd_output.print("/login metask --reauth signs in again, also when the stored one no longer works: it ends the stored sign-in at Metask and moves other metacodes windows on this machine to the new one. /logout signs out.\n", .{});
    return true;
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
    var reauth = false;
    const options: LoginOptions = switch (parseLoginArgs(rest)) {
        .usage => return printLoginUsage(),
        .unknown => |arg| {
            cmd_output.print("{s}Unknown /login argument '{s}'{s}\n", .{ th.danger, arg, th.reset });
            return printLoginUsage();
        },
        .ok => |value| blk: {
            named = value.provider;
            reauth = value.reauth;
            break :blk value.options;
        },
    };
    // `/login` alone (or with `--no-browser`) is the Metask sign-in
    // `metacodes login` runs (#485); over SSH it asks which way, the device
    // code first (#722); the provider list is `/login <provider>`.
    if (named == null and options.method == .loopback and options.client_id == null) {
        if (!reauth and keptMetaskSignIn(app)) return;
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
        if (signed.status.find(name)) |provider| {
            if (provider.isMetask()) {
                if (!reauth and keptMetaskSignIn(app)) return;
                return handleMetaskSignIn(app, options.open_browser, true, false);
            }
        }
    };
    if (reauth) {
        cmd_output.print("{s}--reauth goes with the Metask sign-in: /login --reauth, or /login metask --reauth{s}\n", .{ th.danger, th.reset });
        return;
    }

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
    g_metask_sign_in_refused = false;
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
    if (provider.isMetask()) {
        if (!args.reauth and printedStoredMetaskSignIn(app)) return;
    } else if (args.reauth) {
        cmd_output.print("\x1b[31m--reauth goes with the Metask sign-in: /login metask --reauth\x1b[0m\n", .{});
        return;
    }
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

pub fn stageModelsPickerEffort(app: *app_mod.App, model_idx: usize, effort_sel: usize) void {
    const entries = app.api_client.catalog.entries.items;
    if (model_idx >= entries.len) return;
    const choices = entries[model_idx].menuReasoningChoices();
    const items = choices.slice();
    app.models_picker_chosen_effort = if (items[@min(effort_sel, items.len - 1)].effort) |effort|
        .{ .set = effort }
    else
        .clear;
}

fn reasoningOptionCount(app: *const app_mod.App) usize {
    const idx = app.models_picker_model_index orelse return 0;
    if (idx >= app.api_client.catalog.entries.items.len) return 0;
    return app.api_client.catalog.entries.items[idx].menuReasoningChoices().len;
}

fn switchModel(
    app: *app_mod.App,
    allocator: std.mem.Allocator,
    candidates: []const model_command.Candidate,
    model: []const u8,
    pending_effort: app_mod.ModelsPickerEffort,
) !bool {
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
        return false;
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
        return false;
    }

    switch (pending_effort) {
        .none => {},
        .clear => {
            app.clearReasoningEffort();
            app.persistLoginSelection();
        },
        .set => |effort| {
            try app.setReasoningEffort(effort);
            app.persistLoginSelection();
        },
    }

    cmd_output.print("switched to \x1b[36m{s}\x1b[0m", .{app.activeModel()});
    if (app.config.reasoning_effort) |effort| cmd_output.print(" reasoning={s}", .{app.api_client.catalog.effortLabelFor(app.activeModel(), effort)});
    cmd_output.print(" (max_output={d})\n", .{app.provider().maxTokens()});
    return true;
}

fn handleDoctor(app: *app_mod.App, allocator: std.mem.Allocator) !void {
    const th = session_theme.theme;
    var problems_buf: [160]u8 = undefined;
    const problems = formatConfigProblems(&problems_buf, app.configProblems());
    cmd_output.print("Transcript:       {s}\n", .{if (app.sessionDir() != null) "on" else "off"});
    cmd_output.print("Background jobs:  {s}\n", .{if (app.jobs != null) "on" else "off"});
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

fn handleConfigCmd(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8, view: StatusView) !void {
    if (rest.len == 0 or std.mem.eql(u8, rest, "show")) {
        printStatus(app, view);
        return;
    }
    if (!std.mem.eql(u8, rest, "path")) {
        cmd_output.print("Usage: /config [show|path]\n", .{});
        return;
    }
    if (app.stateRoot().len == 0) {
        cmd_output.print("No state root: HOME is not set.\n", .{});
        return;
    }
    const cfg_path = try std.fs.path.join(allocator, &.{ app.stateRoot(), "config.json" });
    defer allocator.free(cfg_path);
    cmd_output.print("{s}\n", .{cfg_path});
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

    cmd_output.print("Usage: /kg [mem | plan | sync]\n", .{});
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

fn printGoalHelp() void {
    cmd_output.print(
        \\Goal commands:
        \\  /goal                         Show current goal
        \\  /goal set <objective>         Create or replace the session goal
        \\  /goal edit <objective>        Edit the current objective
        \\  /goal budget <tokens|none>    Set or clear token budget
        \\  /goal pause|resume            Pause the goal, or make it active again
        \\  /goal run [n]                 Keep working toward the goal for up to n turns (10 by default)
        \\  /goal stop                    Stop working toward the goal
        \\  /goal complete|blocked        Mark final status
        \\  /goal clear                   Remove the goal
        \\
    , .{});
}

pub const LoopCommand = loop_control.Command;
pub const parseLoopCommand = loop_control.parse;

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

const EPHEMERAL_SYSTEM = "You answer one request about a conversation that the user quotes. " ++
    "No tools are available in this request: answer from the quoted conversation alone, in plain text.";

fn runEphemeral(app: *app_mod.App, allocator: std.mem.Allocator, prompt: []const u8) ![]u8 {
    if (app.abort.isAborted()) return error.Aborted;
    const messages = [_]types_mod.ApiMessage{.{
        .role = .user,
        .content = &[_]types_mod.ApiContent{.{ .text = prompt }},
    }};
    const stream = app.provider().sendStream(&messages, EPHEMERAL_SYSTEM, null, &app.abort, null, null, "") catch |err| {
        if (app.abort.isAborted()) return error.Aborted;
        return err;
    };
    defer stream.deinit();
    const stream_owner = app.allocator;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    while (true) {
        if (app.abort.isAborted()) return error.Aborted;
        const event = stream.next() catch |err| {
            if (app.abort.isAborted()) return error.Aborted;
            return err;
        } orelse break;
        switch (event) {
            .text => |bytes| {
                defer stream_owner.free(bytes);
                try text.appendSlice(allocator, bytes);
            },
            .thinking, .reasoning_item, .web_search_query => |bytes| stream_owner.free(bytes),
            .tool_use_start => |tool| {
                stream_owner.free(tool.id);
                stream_owner.free(tool.name);
                stream_owner.free(tool.input_json);
            },
            .web_search_result => |result| {
                stream_owner.free(result.ui_text);
                stream_owner.free(result.content_json);
            },
            .usage, .done => {},
        }
    }
    if (app.abort.isAborted()) return error.Aborted;
    return try text.toOwnedSlice(allocator);
}

fn reportEphemeralFailure(app: *app_mod.App, command: []const u8, err: anyerror) void {
    if (err == error.Aborted) {
        app.abort.reset();
        printInterrupted();
        return;
    }
    cmd_output.print("\x1b[31m{s} failed: {s}\x1b[0m\n", .{ command, @errorName(err) });
}

fn askSideQuery(host: *const TurnHost, query: side_query.Query) void {
    const name = switch (query) {
        .side_question => "/btw",
        .recap => "/recap",
    };
    if (query == .side_question and query.side_question.len == 0) {
        cmd_output.print("usage: /btw <question>\n", .{});
        return;
    }
    const gpa = host.allocator;
    const session = host.frontend.session();
    var stored = saved_transcript.Snapshot.read(gpa, session.api, session.runtime, session.workspace_root, session.session_id, 1000) catch null;
    defer if (stored) |*snapshot| snapshot.deinit();
    const messages: []const saved_transcript.Message = if (stored) |snapshot| snapshot.messages else &.{};
    const prompt = side_query.buildPrompt(gpa, messages, query) catch |err| {
        if (err == error.NotEnoughConversation) {
            cmd_output.print("(not enough conversation to recap)\n", .{});
        } else cmd_output.print("\x1b[31m{s} failed: {s}\x1b[0m\n", .{ name, @errorName(err) });
        return;
    };
    defer gpa.free(prompt);
    const answer = runEphemeral(host.app, gpa, prompt) catch |err| {
        reportEphemeralFailure(host.app, name, err);
        return;
    };
    defer gpa.free(answer);
    switch (query) {
        .side_question => cmd_output.print("\x1b[2m─── btw ───\x1b[0m\n{s}\n\x1b[2m───────────\x1b[0m\n", .{answer}),
        .recap => cmd_output.print("\x1b[36m↻ {s}\x1b[0m\n", .{answer}),
    }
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

fn handleModeCmd(svc: *session_service.SessionService, mode: *AbiMode, name: []const u8) void {
    const current = AbiMode.read(mode);
    if (name.len == 0) return cmd_output.print("permission mode: {s}\n", .{modeName(current)});
    const target = @import("../permission_names.zig").parseName(name) orelse {
        cmd_output.print("unknown mode (try: default, acceptEdits, auto, dontAsk, bypassPermissions)\n", .{});
        return;
    };
    if (svc.checkPermMode(target)) |refusal| {
        var buf: [128]u8 = undefined;
        cmd_output.print("{s}\n", .{refusal.render(&buf)});
        return;
    }
    if (target == current) return cmd_output.print("permission mode: {s}\n", .{modeName(current)});
    mode.set(target);
    cmd_output.print("permission mode → {s}\n", .{modeName(AbiMode.read(mode))});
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
        if (cmd.kind != kind or cmd.hidden) continue;
        any = true;
        width = @max(width, tui_term_root.displayWidth(cmd.name) + (if (cmd.hint.len != 0) 1 + tui_term_root.displayWidth(cmd.hint) else 0));
    }
    if (!any) return;
    try w.print("{s}\n", .{title});
    for (catalog.entries) |cmd| {
        if (cmd.kind != kind or cmd.hidden) continue;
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

test "/help as text leaves out the hidden commands" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeCommandList(&out.writer, .builtin, .builtin, "Commands");
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "/add-dir <path>") != null);
    var hidden: usize = 0;
    for (complete.SLASH_COMMAND_TABLE) |cmd| {
        if (!cmd.hidden) continue;
        hidden += 1;
        try std.testing.expect(std.mem.indexOf(u8, text, cmd.name) == null);
    }
    try std.testing.expect(hidden > 0);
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
fn handleMcp(host: *const TurnHost) void {
    const app = host.app;
    app.mcp_status.acknowledged.store(true, .release);
    var status = host.mcp.read(host.allocator) catch |err| {
        cmd_output.print("{s}MCP status is unavailable: {s}{s}\n", .{ session_theme.theme.danger, @errorName(err), session_theme.theme.reset });
        return;
    };
    defer status.deinit();
    const configured = status.configured;
    if (configured.servers.len == 0 and configured.pending.len == 0 and configured.problems.len == 0) {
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
    const connecting = if (configured.state == .connecting) ", connecting" else "";
    cmd_output.print("MCP servers ({d}){s}:\n", .{ configured.servers.len, connecting });
    for (configured.servers) |server| printMcpServer(server);
    for (configured.pending) |pending| cmd_output.print("  \x1b[33m○\x1b[0m \x1b[36m{s}\x1b[0m  {s}\n", .{ pending.name, pending.reason });
    for (configured.problems) |problem| {
        cmd_output.print("  \x1b[33m!\x1b[0m {s}{s}{s}\n", .{
            if (problem.server) |name| name else "",
            if (problem.server != null) ": " else "",
            problem.message,
        });
    }
}

fn printMcpServer(server: mcp_status.Server) void {
    const detail = server.detail orelse "";
    switch (server.state) {
        .connected => cmd_output.print("  \x1b[32m●\x1b[0m \x1b[36m{s}\x1b[0m  {d} tools as mcp__{s}__*  \x1b[2m({s})\x1b[0m\n", .{ server.name, server.tool_count, server.name, server.origin }),
        .failed => cmd_output.print("  \x1b[31m✗\x1b[0m \x1b[36m{s}\x1b[0m  {s}  \x1b[2m({s})\x1b[0m\n", .{ server.name, detail, server.origin }),
        .needs_auth => cmd_output.print("  \x1b[33m!\x1b[0m \x1b[36m{s}\x1b[0m  needs authentication: {s}  \x1b[2m({s})\x1b[0m\n", .{ server.name, detail, server.origin }),
        .connecting => cmd_output.print("  \x1b[2m◌\x1b[0m \x1b[36m{s}\x1b[0m  connecting…  \x1b[2m({s})\x1b[0m\n", .{ server.name, server.origin }),
        .not_loaded => cmd_output.print("  \x1b[33m○\x1b[0m \x1b[36m{s}\x1b[0m  {s}  \x1b[2m({s})\x1b[0m\n", .{ server.name, detail, server.origin }),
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
    const server: ?[]const u8 = switch (target) {
        .unconnected => null,
        .server => |name| name,
    };
    host.mcp.connect(host.allocator, server) catch |err| {
        const why = host.mcp.lastRefusal();
        cmd_output.print("{s}MCP reconnect failed: {s}{s}\n", .{ session_theme.theme.danger, if (why.len > 0) why else @errorName(err), session_theme.theme.reset });
        return;
    };
    handleMcp(host);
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
        \\The model calls these agents through its `Task` tool.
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
/// or say what it would change. The footer hint follows the result: a VS Code
/// binding takes effect at once; Apple Terminal's waits for a restart, and the
/// hint says Ctrl+J until then.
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
    _ = terminal_setup.run(allocator, .{
        .env = env,
        .state_root = app.stateRoot(),
        .now_unix = util_time.nowUnix(),
        .terminal_pid = @import("../app/terminal_setup/apple_terminal.zig").runningTerminalPid(arena_state.allocator(), app.io),
        .keyboard_protocol = input.shouldEnableKittyKeyboard(),
        .restore_hint = "/terminal-setup restore (or metacodes terminal-setup --restore)",
    }, .{ .action = action }, &out.writer);
    cmd_output.print("{s}", .{out.written()});
    if (action != .preview) input.recordNewlineKey(terminal_setup.newlineStateHere(allocator, app.stateRoot()).key());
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

    const editor = std.c.getenv("VISUAL") orelse std.c.getenv("EDITOR") orelse {
        cmd_output.print("$VISUAL/$EDITOR not set. File is at:\n  {s}\n", .{path});
        return;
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
    const cols = startupCols();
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
    return splash_player.styleFor(variant, color_probe.detect(1));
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
        const file = startupSuggestionFile(f, startupCols()) orelse return;
        cmd_output.print("\x1b[2m" ++ STARTUP_SUGGESTION_LEAD ++ "{s}{s}{s}\x1b[0m\n\n", .{ file.opening, file.shown, if (file.cut) "…" else "" });
        return;
    }
}

fn startupCols() usize {
    if (platform_term.windowSize(1)) |sz| {
        if (sz.cols > 0) return sz.cols;
    }
    return 80;
}

const STARTUP_SUGGESTION_LEAD = "  suggestion: explain or improve ";

const StartupSuggestionFile = struct {
    opening: []const u8 = "",
    shown: []const u8,
    cut: bool,
};

fn startupSuggestionFile(file: []const u8, cols: usize) ?StartupSuggestionFile {
    if (!startupSuggestionPrints(file)) return null;
    const room = cols -| (1 + displayWidthAscii(STARTUP_SUGGESTION_LEAD));
    if (displayWidthAscii(file) <= room) return .{ .shown = file, .cut = false };
    if (room < 2) return null;
    const quoted = std.mem.startsWith(u8, file, "\"");
    const opening: []const u8 = if (quoted) "\"" else "";
    const name = startupSuggestionName(file[opening.len..]);
    const fitted = render_region_mod.truncateToWidth(name, room - opening.len);
    const end = if (quoted and fitted < name.len) gitQuotedWholeEscapes(name, fitted) else fitted;
    if (end == 0) return null;
    return .{ .opening = opening, .shown = name[0..end], .cut = end < name.len };
}

fn startupSuggestionName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn startupSuggestionPrints(file: []const u8) bool {
    const view = std.unicode.Utf8View.init(file) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return false;
    }
    return true;
}

fn gitQuotedWholeEscapes(quoted: []const u8, end: usize) usize {
    var at: usize = 0;
    while (at < end) {
        const unit: usize = if (quoted[at] != '\\')
            1
        else if (at + 1 < quoted.len and quoted[at + 1] >= '0' and quoted[at + 1] <= '7')
            4
        else
            2;
        if (unit > end - at) break;
        at += unit;
    }
    return at;
}

test "the startup suggestion names the whole path when the row holds it, else the file name, cut with an ellipsis when that is too wide" {
    const lead_cols = displayWidthAscii(STARTUP_SUGGESTION_LEAD);
    try std.testing.expectEqual(@as(usize, 33), lead_cols);

    const short = startupSuggestionFile("src/recent_change.zig", 80).?;
    try std.testing.expectEqualStrings("src/recent_change.zig", short.shown);
    try std.testing.expect(!short.cut);

    const fills_the_row = "dir/" ++ "a" ** 42;
    try std.testing.expectEqual(@as(usize, 79), lead_cols + fills_the_row.len);
    try std.testing.expectEqualStrings(fills_the_row, startupSuggestionFile(fills_the_row, 80).?.shown);

    const one_column_over = "dir/" ++ "a" ** 43;
    const name_alone = startupSuggestionFile(one_column_over, 80).?;
    try std.testing.expectEqualStrings("a" ** 43, name_alone.shown);
    try std.testing.expect(!name_alone.cut);

    const long_path = "apps/cli/src/app/terminal_setup/apple_terminal.zig";
    try std.testing.expectEqualStrings("apple_terminal.zig", startupSuggestionFile(long_path, 80).?.shown);
    try std.testing.expectEqualStrings(long_path, startupSuggestionFile(long_path, 120).?.shown);

    const long_name = startupSuggestionFile("notes/" ++ "b" ** 60, 80).?;
    try std.testing.expectEqualStrings("b" ** 45, long_name.shown);
    try std.testing.expect(long_name.cut);

    const wide_name = startupSuggestionFile("notes/" ++ "文" ** 30 ++ ".zig", 80).?;
    try std.testing.expectEqualStrings("文" ** 22, wide_name.shown);
    try std.testing.expect(wide_name.cut);

    try std.testing.expectEqualStrings("r", startupSuggestionFile("src/recent_change.zig", 36).?.shown);
    try std.testing.expect(startupSuggestionFile("src/recent_change.zig", 35) == null);
    try std.testing.expect(startupSuggestionFile("src/recent_change.zig", 0) == null);

    const wide_path = "笔记/" ++ "文" ** 30 ++ ".md";
    try std.testing.expectEqualStrings("文", startupSuggestionFile(wide_path, 37).?.shown);
    try std.testing.expect(startupSuggestionFile(wide_path, 36) == null);
}

test "the startup suggestion for a path git put in quotes is its file name, quoted, and never part of an escape" {
    const short = "\"notes/tab\\there.zig\"";
    const whole = startupSuggestionFile(short, 80).?;
    try std.testing.expectEqualStrings("", whole.opening);
    try std.testing.expectEqualStrings(short, whole.shown);
    try std.testing.expect(!whole.cut);

    const name_fits = startupSuggestionFile("\"" ++ "d" ** 60 ++ "/a\\\"b.zig\"", 80).?;
    try std.testing.expectEqualStrings("\"", name_fits.opening);
    try std.testing.expectEqualStrings("a\\\"b.zig\"", name_fits.shown);
    try std.testing.expect(!name_fits.cut);

    const octal = startupSuggestionFile("\"notes/x" ++ "\\033" ** 20 ++ ".zig\"", 80).?;
    try std.testing.expectEqualStrings("\"", octal.opening);
    try std.testing.expectEqualStrings("x" ++ "\\033" ** 10, octal.shown);
    try std.testing.expect(octal.cut);

    const tabs = startupSuggestionFile("\"notes/x" ++ "\\t" ** 30 ++ ".zig\"", 80).?;
    try std.testing.expectEqualStrings("x" ++ "\\t" ** 21, tabs.shown);
    try std.testing.expect(tabs.cut);

    const mixed = startupSuggestionFile("\"笔记/" ++ "文" ** 30 ++ "\\t.md\"", 80).?;
    try std.testing.expectEqualStrings("文" ** 22, mixed.shown);
    try std.testing.expect(mixed.cut);

    try std.testing.expect(startupSuggestionFile("\"notes/" ++ "\\033" ** 20 ++ ".zig\"", 38) == null);
}

test "a name that is not UTF-8 or holds a control character gives no startup suggestion" {
    try std.testing.expect(startupSuggestionFile("c1\xc2\x9b31m.txt", 80) == null);
    try std.testing.expect(startupSuggestionFile("esc\x1b[31m.txt", 80) == null);
    try std.testing.expect(startupSuggestionFile("del\x7f.txt", 80) == null);
    try std.testing.expect(startupSuggestionFile("latin\xe9.txt", 80) == null);
    try std.testing.expectEqualStrings("文档/说明.md", startupSuggestionFile("文档/说明.md", 80).?.shown);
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
        const argv = [_]?[*:0]const u8{ "/usr/bin/env", "git", "-c", "core.quotePath=false", "log", "-1", "--name-only", "--pretty=format:", null };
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

/// Ctrl+G:把当前 buffer 写临时文件,开 $VISUAL/$EDITOR 编辑,读回。
/// 实现移到 input.externalEdit(与 AskUserQuestion preview note 共用),此处转发。
fn externalEdit(allocator: std.mem.Allocator, current: []const u8) ![]u8 {
    return input.externalEdit(allocator, current);
}

fn stopSelectedAgent(app: *app_mod.App, region: *render_region_mod.RenderRegion) !void {
    const sel = region.ui.phase.input.interaction.agents.sel;
    if (sel == 0) return;
    const description = region.stopAgent(app.allocator, sel - 1) orelse return;
    defer app.allocator.free(description);
    cmd_output.print("\r\x1b[2K\x1b[33m[stopped agent {s}]\x1b[0m\n", .{description});
}

/// ! shell mode:执行 shell 命令,实时输出 + 加入对话上下文(不经模型审批/解释)。
fn handleShellMode(session: *abi_session.Session, allocator: std.mem.Allocator, command: []const u8) !void {
    if (command.len == 0) return;
    session.forgetRefusal();
    const response = session.runShell(allocator, command) catch |err| {
        const why = session.lastRefusal();
        cmd_output.print("\x1b[31m! error: {s}\x1b[0m\n", .{if (why.len > 0) why else foreground.failureText(err)});
        return;
    };
    defer allocator.free(response);
    const parsed = std.json.parseFromSlice(struct { result: []const u8 }, allocator, response, .{ .ignore_unknown_fields = true }) catch {
        cmd_output.print("\x1b[31m! error: InvalidResponse\x1b[0m\n", .{});
        return;
    };
    defer parsed.deinit();
    const text = try cmd_output.shellOutputText(allocator, session_theme.theme.dim, session_theme.theme.reset, parsed.value.result);
    defer allocator.free(text);
    cmd_output.print("{s}", .{text});
}

fn printInterrupted() void {
    const th = session_theme.theme;
    cmd_output.print("  {s}{s}  Interrupted · What should metacodes do instead?{s}\n", .{ th.dim, th.gutter, th.reset });
}

/// /resume：rest == "" 时列出最近 session；rest 是 session id 时加载。
/// Returns what a load restored, for the caller to report (and redraw); null
/// after a listing or a failure, which it reports itself.
fn handleResume(app: *app_mod.App, allocator: std.mem.Allocator, rest: []const u8, frontend: *foreground.Frontend, start: *const AbiStart) !?app_mod.App.ResumedConversation {
    const state_dir = app.sessionsRoot();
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
    const target_sid = @import("metacodes-base").util.session_id.SessionId.fromSlice(target_id orelse "") orelse {
        cmd_output.print("load failed: invalid session id (session state unchanged)\n", .{});
        return null;
    };

    _ = path;
    const config = start.config(app, .{ .saved = target_sid.asSlice() }) catch {
        cmd_output.print("load failed: this route's authentication setting is too long to pass to the session (session state unchanged)\n", .{});
        return null;
    };
    frontend.replace(config) catch {
        cmd_output.print("load failed: {s} (session state unchanged)\n", .{frontend.lastFailure()});
        return null;
    };
    followForeground(app, frontend);
    return .{ .messages = frontend.session().message_count, .route = app.restoreSessionRoute() };
}

/// The resumed conversation in the scrollback (`replay.zig`); a failure to
/// lay it out leaves a dim line instead, the session itself is loaded.
fn replayConversation(app: *app_mod.App, allocator: std.mem.Allocator, region: *render_region_mod.RenderRegion, session_id: []const u8) void {
    const kernel = kernel_runtime.started() orelse {
        cmd_output.print("{s}(conversation not shown: kernel unavailable){s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
        return;
    };
    var snapshot = saved_transcript.Snapshot.read(allocator, kernel.api, kernel.runtime, app.cwdAbs(), session_id, 1000) catch |err| {
        cmd_output.print("{s}(conversation not shown: {s}){s}\n", .{ session_theme.theme.dim, @errorName(err), session_theme.theme.reset });
        return;
    };
    defer snapshot.deinit();
    replay.replayStored(allocator, .{ .region = region, .theme = &session_theme.theme, .verbose = app.config.verbose }, snapshot.messages) catch |err| {
        cmd_output.print("{s}(conversation not shown: {s}){s}\n", .{ session_theme.theme.dim, @errorName(err), session_theme.theme.reset });
    };
}

/// Why a stored session could not be loaded (`/resume`, `--resume`). A
/// session that used the withdrawn document input is intact on disk, so it is
/// named as such: sending the user to check the disk would mislead.
pub fn resumeLoadFailure(err: anyerror) []const u8 {
    if (err == error.WithdrawnDocumentBlock) return "this session contains a PDF document block from the withdrawn " ++
        "first-class document input; it cannot be resumed faithfully by this build";
    if (err == error.SessionAlreadyOpen) return "session is already open in another process; close that process and retry, or copy/fork the session to a new id";
    if (err == error.UnsupportedTranscriptFormat) return "saved session uses a newer format version than this build supports; upgrade before continuing";
    if (err == error.MetaTooLarge) return "saved session meta.json exceeds the 1 MiB safety limit and cannot be opened for writing";
    if (err == error.InvalidMeta) return "saved session meta.json is invalid or corrupted and cannot be opened for writing";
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
fn printResumeHint(app: *app_mod.App, frontend: *foreground.Frontend) void {
    const session = frontend.session();
    const dir = session.sessionDirectory() catch return;
    defer session.gpa.free(dir);
    var path_buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    const transcript = std.fmt.bufPrintZ(&path_buffer, "{s}/transcript.jsonl", .{dir}) catch return;
    if (!pfs.exists(transcript.ptr)) return;
    const state_dir: ?[]const u8 = if (app.config.state_dir != null) app.stateRoot() else null;
    const sessions_dir: ?[]const u8 = if (app.config.sessions_dir != null) app.sessionsRoot() else null;
    var buffer: [std.fs.max_path_bytes * 4 + 256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeResumeHint(&writer, session_theme.theme, session.session_id, state_dir, sessions_dir) catch return;
    std.debug.print("{s}", .{writer.buffered()});
}

fn writeResumeHint(w: *std.Io.Writer, th: anytype, session_id: []const u8, state_dir: ?[]const u8, sessions_dir: ?[]const u8) std.Io.Writer.Error!void {
    try w.print("\n{s}Resume this session with:{s}\n{s}metacodes ", .{ th.dim, th.reset, th.dim });
    if (state_dir) |dir| {
        try w.writeAll("--state-dir ");
        try writeShellWord(w, dir);
        try w.writeAll(" ");
    }
    if (sessions_dir) |dir| {
        try w.writeAll("--sessions-dir ");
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
    try writeResumeHint(&w, th, "019a2b3c4d5e6f7a8b9c0d1e", null, null);
    try std.testing.expectEqualStrings(
        "\n\x1b[2mResume this session with:\x1b[0m\n\x1b[2mmetacodes --resume 019a2b3c4d5e6f7a8b9c0d1e\x1b[0m\n",
        w.buffered(),
    );
    w = .fixed(&buffer);
    try writeResumeHint(&w, @import("tui/theme.zig").no_color, "019a2b3c4d5e6f7a8b9c0d1e", "/srv/state", null);
    try std.testing.expectEqualStrings(
        "\nResume this session with:\nmetacodes --state-dir /srv/state --resume 019a2b3c4d5e6f7a8b9c0d1e\n",
        w.buffered(),
    );
    w = .fixed(&buffer);
    try writeResumeHint(&w, @import("tui/theme.zig").no_color, "019a2b3c4d5e6f7a8b9c0d1e", "/srv/state", "/srv/shared sessions");
    try std.testing.expectEqualStrings(
        "\nResume this session with:\nmetacodes --state-dir /srv/state --sessions-dir '/srv/shared sessions' --resume 019a2b3c4d5e6f7a8b9c0d1e\n",
        w.buffered(),
    );
    // A root the shell would split or expand is quoted, and a quote in it survives.
    w = .fixed(&buffer);
    try writeResumeHint(&w, @import("tui/theme.zig").no_color, "019a2b3c4d5e6f7a8b9c0d1e", "/Users/a b/it's $HOME", null);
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

test "/login --reauth goes to the Metask sign-in without the signed-in step, with or without the name" {
    const bare = parseLoginArgs("--reauth");
    try std.testing.expect(bare == .ok and bare.ok.provider == null and bare.ok.reauth);
    const named = parseLoginArgs("metask --reauth --no-browser");
    try std.testing.expect(named == .ok and named.ok.reauth and !named.ok.options.open_browser);
    try std.testing.expectEqualStrings("metask", named.ok.provider.?);
    try std.testing.expect(!parseLoginArgs("metask").ok.reauth);
    try std.testing.expect(parseLoginArgs("--reauth metask extra") == .unknown);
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

test "/goal run and /goal stop parse as /loop on and /loop off do" {
    try std.testing.expectEqual(@as(u32, 10), parseGoalCommand("run").run);
    try std.testing.expectEqual(@as(u32, 3), parseGoalCommand(" run  3 ").run);
    try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .stop), std.meta.activeTag(parseGoalCommand("stop")));
    for ([_][]const u8{ "run 0", "run nope", "run -1", "running", "stop now" }) |rest| {
        try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .invalid), std.meta.activeTag(parseGoalCommand(rest)));
    }
    for ([_][]const u8{ "", "3", "0", "x", " 12 " }) |count| {
        var goal_buf: [16]u8 = undefined;
        var loop_buf: [16]u8 = undefined;
        const goal = parseGoalCommand(try std.fmt.bufPrint(&goal_buf, "run {s}", .{count}));
        const loop = parseLoopCommand(try std.fmt.bufPrint(&loop_buf, "on {s}", .{count}));
        switch (loop) {
            .on => |n| try std.testing.expectEqual(n, goal.run),
            else => try std.testing.expectEqual(@as(std.meta.Tag(GoalCommand), .invalid), std.meta.activeTag(goal)),
        }
    }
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

test "turn-end handoff preserves text+Enter and gives Esc and Ctrl+C prompt semantics without cancelling agents (#1364)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Pty = struct {
        master: c_int,
        slave: c_int,
        done: std.atomic.Value(bool) = .init(false),
        drainer: ?std.Thread = null,

        extern "c" fn posix_openpt(oflag: std.c.O) c_int;
        extern "c" fn grantpt(fd: c_int) c_int;
        extern "c" fn unlockpt(fd: c_int) c_int;
        extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

        fn open() !*@This() {
            const master = posix_openpt(.{ .ACCMODE = .RDWR, .NOCTTY = true });
            if (master < 0) return error.SkipZigTest;
            errdefer _ = std.c.close(master);
            if (grantpt(master) != 0 or unlockpt(master) != 0) return error.SkipZigTest;
            const name = ptsname(master) orelse return error.SkipZigTest;
            const slave = pfs.openZ(std.mem.span(name), .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0) catch return error.SkipZigTest;
            errdefer _ = std.c.close(slave);
            const self = try std.testing.allocator.create(@This());
            errdefer std.testing.allocator.destroy(self);
            self.* = .{ .master = master, .slave = slave };
            self.drainer = try @import("platform").thread.spawn(.waiter, drainMaster, .{self});
            return self;
        }

        fn drainMaster(self: *@This()) void {
            var buf: [512]u8 = undefined;
            while (!self.done.load(.acquire)) {
                var fds = [_]std.c.pollfd{.{ .fd = self.master, .events = std.c.POLL.IN, .revents = 0 }};
                if (std.c.poll(&fds, 1, 20) <= 0) continue;
                if (std.c.read(self.master, &buf, buf.len) <= 0) break;
            }
        }

        fn write(self: *@This(), bytes: []const u8) !void {
            try std.testing.expect(pfs.writeAll(self.master, bytes));
            var tries: usize = 0;
            while (tries < 50 and platform_term.waitReadable(self.slave, 0) <= 0) : (tries += 1) {
                util_time.sleepMs(2);
            }
        }

        fn close(self: *@This()) void {
            self.done.store(true, .release);
            if (self.drainer) |t| t.join();
            _ = std.c.close(self.slave);
            _ = std.c.close(self.master);
            std.testing.allocator.destroy(self);
        }
    };

    const PanelStub = struct {
        cancelled: std.atomic.Value(bool) = .init(false),

        fn source(self: *@This()) abi_panels.Source {
            return .{
                .ctx = self,
                .agents = agents,
                .tasks = tasks,
                .agent_output = agentOutput,
                .cancel_running_agents = cancel,
                .stop_agent = stopAgent,
                .kill_background = killBg,
                .transcript_lines = transcriptLines,
                .mcp_progress = mcpProgress,
            };
        }

        fn agents(_: *anyopaque, _: std.mem.Allocator) ?@import("agent_panel.zig").Snapshot {
            return null;
        }
        fn tasks(_: *anyopaque, _: std.mem.Allocator) ?task_panel.Snapshot {
            return null;
        }
        fn agentOutput(_: *anyopaque, _: std.mem.Allocator, _: []const u8) ?[]u8 {
            return null;
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancelled.store(true, .release);
        }
        fn stopAgent(_: *anyopaque, _: std.mem.Allocator, _: usize) ?[]u8 {
            return null;
        }
        fn killBg(_: *anyopaque) usize {
            return 0;
        }
        fn transcriptLines(_: *anyopaque, _: std.mem.Allocator, _: tui_theme.Theme) ?[][]u8 {
            return null;
        }
        fn mcpProgress(_: *anyopaque) ?abi_panels.McpProgress {
            return null;
        }
    };

    const DelayedWriter = struct {
        pty: *Pty,
        delay_ms: u64,
        bytes: []const u8,
        second_delay_ms: u64 = 0,
        second_bytes: []const u8 = "",

        fn run(self: @This()) void {
            util_time.sleepMs(self.delay_ms);
            _ = pfs.writeAll(self.pty.master, self.bytes);
            if (self.second_bytes.len > 0) {
                util_time.sleepMs(self.second_delay_ms);
                _ = pfs.writeAll(self.pty.master, self.second_bytes);
            }
        }
    };

    var pty = try Pty.open();
    defer pty.close();

    if (input.enterRawMode(pty.slave)) |first| input.restoreMode(pty.slave, first);

    var app_arena = std.heap.ArenaAllocator.init(a);
    defer app_arena.deinit();
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const app = try app_mod.App.init(app_arena.allocator(), io_rt.io(), .{ .model = "claude-sonnet-4-20250514" }, "test-key");
    defer app.deinit();

    var sink = std.Io.Writer.Allocating.init(a);
    defer sink.deinit();
    var region = render_region_mod.RenderRegion.init(a, -1, tui_theme.monochrome, .none);
    defer region.deinit();
    region.sink = &sink.writer;
    var panel_stub: PanelStub = .{};
    region.panel_source = panel_stub.source();

    var history = history_mod.History.init(a);
    defer history.deinit();
    var queue = msg_queue_mod.MsgQueue.init(a);
    defer queue.deinit();

    {
        var unsent_draft: ?input.LineEditor = null;
        defer if (unsent_draft) |*d| d.deinit();

        region.enterGenerating(app, &queue);
        const saved = enterTurnRaw(pty.slave, &unsent_draft) orelse return error.TestUnexpectedResult;
        var tui_be: ?tui_backend_mod.TuiBackend = .{
            .region = &region,
            .queue = &queue,
            .unsent_draft = &unsent_draft,
        };
        var draft = input.LineEditor.init(a);
        try draft.setLine("keep me");
        tui_be.?.draft = draft;

        try pty.write("!\r");
        tui_be.?.stopInput();
        leaveGenerationRegion(app, &region);
        finishTurnInput(pty.slave, &tui_be);
        tui_be.?.deinit();
        restoreTurnRaw(pty.slave, saved, &unsent_draft);

        const fallback = try @import("platform").thread.spawn(.waiter, DelayedWriter.run, .{DelayedWriter{
            .pty = pty,
            .delay_ms = 200,
            .bytes = "fallback\r",
        }});
        defer fallback.join();
        const line = try readLineRaw(pty.slave, a, &history, app, &region, &unsent_draft, null);
        defer a.free(line);
        try std.testing.expectEqualStrings("keep me!", line);
        try std.testing.expectEqual(@as(usize, 0), queue.len());
        try std.testing.expect(!panel_stub.cancelled.load(.acquire));
    }

    drainStdin(pty.slave);

    {
        var unsent_draft: ?input.LineEditor = null;
        defer if (unsent_draft) |*d| d.deinit();

        region.enterGenerating(app, &queue);
        const saved = enterTurnRaw(pty.slave, &unsent_draft) orelse return error.TestUnexpectedResult;
        var tui_be: ?tui_backend_mod.TuiBackend = .{
            .region = &region,
            .queue = &queue,
            .unsent_draft = &unsent_draft,
        };
        var draft = input.LineEditor.init(a);
        try draft.setLine("stay in box");
        tui_be.?.draft = draft;

        try pty.write("\x1b");
        tui_be.?.stopInput();
        leaveGenerationRegion(app, &region);
        finishTurnInput(pty.slave, &tui_be);
        tui_be.?.deinit();
        restoreTurnRaw(pty.slave, saved, &unsent_draft);

        try std.testing.expectEqual(@as(usize, 0), queue.len());
        try std.testing.expect(!panel_stub.cancelled.load(.acquire));
        try std.testing.expect(unsent_draft != null);

        const writer = try @import("platform").thread.spawn(.waiter, DelayedWriter.run, .{DelayedWriter{
            .pty = pty,
            .delay_ms = 260,
            .bytes = "\x1b",
            .second_delay_ms = 260,
            .second_bytes = "after\r",
        }});
        defer writer.join();
        const line = try readLineRaw(pty.slave, a, &history, app, &region, &unsent_draft, null);
        defer a.free(line);
        try std.testing.expectEqualStrings("after", line);
        try std.testing.expectEqual(@as(usize, 0), queue.len());
        try std.testing.expect(!panel_stub.cancelled.load(.acquire));
        try std.testing.expect(history.entries.items.len >= 1);
        try std.testing.expectEqualStrings("stay in box", history.entries.items[history.entries.items.len - 1]);
    }

    drainStdin(pty.slave);

    {
        var unsent_draft: ?input.LineEditor = null;
        defer if (unsent_draft) |*d| d.deinit();

        region.enterGenerating(app, &queue);
        const saved = enterTurnRaw(pty.slave, &unsent_draft) orelse return error.TestUnexpectedResult;
        var tui_be: ?tui_backend_mod.TuiBackend = .{
            .region = &region,
            .queue = &queue,
            .unsent_draft = &unsent_draft,
        };
        var draft = input.LineEditor.init(a);
        try draft.setLine("discard me");
        tui_be.?.draft = draft;

        try pty.write("\x03");
        tui_be.?.stopInput();
        leaveGenerationRegion(app, &region);
        finishTurnInput(pty.slave, &tui_be);
        tui_be.?.deinit();
        restoreTurnRaw(pty.slave, saved, &unsent_draft);

        try std.testing.expectEqual(@as(usize, 0), queue.len());
        try std.testing.expect(!panel_stub.cancelled.load(.acquire));

        const writer = try @import("platform").thread.spawn(.waiter, DelayedWriter.run, .{DelayedWriter{
            .pty = pty,
            .delay_ms = 60,
            .bytes = "\x03",
            .second_delay_ms = 120,
            .second_bytes = "fallback\r",
        }});
        defer writer.join();
        const res = readLineRaw(pty.slave, a, &history, app, &region, &unsent_draft, null);
        if (res) |unexpected| {
            defer a.free(unexpected);
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.ExitRequested, err);
        }
        try std.testing.expectEqual(@as(usize, 0), queue.len());
        try std.testing.expect(!panel_stub.cancelled.load(.acquire));
    }

    drainStdin(pty.slave);
    try std.testing.expect(!keepPendingInput(pty.slave, false));
}
