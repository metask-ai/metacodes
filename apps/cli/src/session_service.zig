//! SessionService（U2 S3）— session 状态 mutation 的**唯一中立入口**。
//!
//! 设计（doc/history/U2_SESSIONSERVICE_DESIGN.md）：
//!   - **只收敛 mutation，不收敛渲染**。exec(verb,args)→CommandOutcome{kind,ok,data}；
//!     kind 供 U4 派生 config-change 事件，data 是结构化载荷，**渲染归各 UI**（render(buf)
//!     是共享格式化助手，消除 loop/web 消息重复）。
//!   - **借 *App，不持 backend**（Linus 定）。所有方法只在 driver 线程调（TUI run 循环 /
//!     web inbox popCommand 后）；App arena 非线程安全，绝不跨线程调。
//!   - **是所有 config 轴 mutation 的唯一写侧**（choke point）。会话轴 mutation
//!     (/resume /retry /goal) 显式排除，归 U5/U8（见 doc §1.5）。
//!   - U4 在 mutation 方法里接 event_sink（本模块不含 emit，只把 kind/data 结构就位）。
//!
//! **message 所有权（Linus 定）**：不用共享 scratch buffer（U4 会跨线程 emit）。
//!   CommandOutcome 只带 kind + data（值语义或借 App 稳定串，同步渲染安全）；render(buf)
//!   写进 **caller 提供的 per-call buf**（非 SessionService 共享），各 UI 自渲染。

const std = @import("std");
const app_mod = @import("metacodes-runner").app_root;
const types = @import("metacodes-internal").types;
const model_command = @import("repl/model_command.zig");
const model_availability = @import("metacodes-internal").api.model_availability;
const theme_mod = @import("repl/tui/theme.zig");
const session_theme = @import("repl/tui/session_theme.zig");
const session_intent = @import("session_intent.zig");
const agent_loop = @import("metacodes-internal").core.agent_loop;
const hosted_session = @import("metacodes-internal").core.hosted_session;
const conversation_mod = @import("metacodes-internal").core.conversation;
const permission_mode = @import("metacodes-internal").permission.mode;
const util_json = @import("metacodes-internal").util.json;
const util_time = @import("metacodes-internal").util.time;
const log = @import("metacodes-internal").util.log;
const swarm_tools = @import("metacodes-internal").swarm.tools;

/// Teammates' replies and notices waiting in the swarm lead's inbox, for a
/// driver that idles between messages (issue #277). The REPL reads the inbox
/// at its own turn boundary; web and daemon read it through this while idle,
/// so a teammate's answer starts the lead's next turn instead of waiting
/// unread until the user writes again.
pub const LeadMail = struct {
    /// The inbox is a locked file: read it at most this often.
    pub const POLL_MS: util_time.Millis = 500;

    last_poll_ms: util_time.Millis = 0,

    /// The lead's next input (owned by `allocator`), or null: no team,
    /// nothing new, or too soon since the last look. Mail it returns is
    /// marked read.
    pub fn take(self: *LeadMail, app: *app_mod.App, allocator: std.mem.Allocator) ?[]u8 {
        if (!app.swarm.hasTeam()) return null;
        const now = util_time.nowMs();
        if (now - self.last_poll_ms < POLL_MS) return null;
        self.last_poll_ms = now;
        return swarm_tools.pollLeadInbox(allocator, &app.swarm) catch |err| {
            log.warn("swarm", "lead inbox unreadable: {s}", .{@errorName(err)});
            return null;
        };
    }
};

pub const CommandOutcome = struct {
    kind: Kind,
    ok: bool,
    data: Data = .none,

    /// 变更类别。config 轴 mutation → U4 据此 emit；unhandled/noop/err 是控制信号。
    pub const Kind = enum {
        model_changed,
        mode_changed,
        dirs_changed,
        theme_changed,
        vim_changed,
        reasoning_changed,
        compacted,
        /// `!cmd` 已执行且输出追加进对话上下文（U11）。
        shell_ran,
        /// 非本命令面负责（纯展示命令 / 未知动词）→ caller 自渲染/兜底。
        unhandled,
        /// 已处理但无状态变更（如缺参提示）。
        noop,
        /// 处理出错（如 model 切换失败）。ok=false。
        err,
    };

    /// 结构化载荷（值语义或借 App 稳定串——同步渲染期 App 不变，安全）。
    pub const Data = union(enum) {
        none,
        model: []const u8, // 新 model（借 app.activeModel()）
        mode: types.PermissionMode,
        compact: app_mod.App.CompactResult,
        dir: []const u8, // 新增目录
        theme: struct { variant: theme_mod.Variant, persisted: bool },
        vim: bool,
        err_name: []const u8, // 错误名（借 @errorName，静态）
        text: []const u8, // 通用静态串（提示/回显）
    };

    /// 渲染人类可读消息到 **caller 的 buf**（per-call，非共享 scratch）。返回 buf 子切片或静态串。
    /// 各 UI（loop.zig / web execCommand）都调此 → 消息不再 loop/web 各写一份。
    pub fn render(self: CommandOutcome, buf: []u8) []const u8 {
        return switch (self.data) {
            .none => switch (self.kind) {
                .compacted => "compacted", // 理论不达（compacted 带 data）
                else => "",
            },
            .model => |m| std.fmt.bufPrint(buf, "model → {s}", .{m}) catch "model changed",
            .mode => |m| if (self.kind == .noop)
                std.fmt.bufPrint(buf, "permission mode: {s}", .{@tagName(m)}) catch "permission mode"
            else
                std.fmt.bufPrint(buf, "permission mode → {s}", .{@tagName(m)}) catch "mode changed",
            .compact => |c| std.fmt.bufPrint(buf, "compacted {d} messages ({d} → {d} active)", .{ c.dropped, c.before, c.after }) catch "compacted",
            .dir => |d| std.fmt.bufPrint(buf, "added directory: {s}", .{d}) catch "directory added",
            .theme => |t| std.fmt.bufPrint(buf, "theme → {s}", .{theme_mod.variantName(t.variant)}) catch "theme changed",
            .vim => |on| if (on) "editor mode → vim" else "editor mode → emacs",
            .err_name => |e| std.fmt.bufPrint(buf, "error: {s}", .{e}) catch "error",
            .text => |t| t,
        };
    }
};

pub const SessionService = struct {
    app: *app_mod.App,

    pub fn init(app: *app_mod.App) SessionService {
        return .{ .app = app };
    }

    /// 分派一条命令。verb=已去 `/` 的动词，args=其余（已 trim）。alloc 供需要临时分配的命令
    /// （setModel 收集候选做 provider 守卫）;driver 线程的临时分配器。
    /// 只处理 **config 轴 mutation**，以及无参 `/mode`（报告当前模式、不改，.noop）；
    /// 纯展示命令 / 未知动词 / 其余缺参的展示子形式 → .unhandled，
    /// caller 自渲染（如 /model 无参列候选、/theme 无参列变体）。
    pub fn exec(self: *SessionService, alloc: std.mem.Allocator, verb: []const u8, args: []const u8) CommandOutcome {
        const eql = std.mem.eql;
        if (eql(u8, verb, "model")) {
            if (args.len == 0) return .{ .kind = .unhandled, .ok = true }; // 无参=列候选(展示)→caller
            return self.setModel(alloc, args);
        }
        if (eql(u8, verb, "mode")) {
            if (args.len == 0) return self.showPermMode();
            return self.setPermModeNamed(args);
        }
        if (eql(u8, verb, "effort")) {
            if (args.len == 0) return .{ .kind = .unhandled, .ok = true }; // 无参=展示当前→caller
            const effort = types.ReasoningEffort.parse(args) orelse {
                return .{ .kind = .err, .ok = false, .data = .{ .text = "invalid effort (none|minimal|low|medium|high|xhigh|max)" } };
            };
            return self.setReasoningEffort(effort);
        }
        if (eql(u8, verb, "compact")) return self.compact();
        if (eql(u8, verb, "add-dir")) {
            if (args.len == 0) return .{ .kind = .noop, .ok = false, .data = .{ .text = "usage: /add-dir <path>" } };
            return self.addDirectory(args);
        }
        if (eql(u8, verb, "theme")) {
            if (args.len == 0) return .{ .kind = .unhandled, .ok = true }; // 无参=列变体(展示)→caller
            return self.setTheme(args);
        }
        if (eql(u8, verb, "vim")) return self.toggleVim();
        return .{ .kind = .unhandled, .ok = true };
    }

    // ── 直接 mutation API（exec 内部调；也供非命令触发点直调，如 Shift+Tab/model-picker 键）──

    /// `/model <id>`: switch the session's model and save it as the login's
    /// selected model, so the next session starts on it.
    pub fn setModel(self: *SessionService, alloc: std.mem.Allocator, model_id: []const u8) CommandOutcome {
        const resolved = switch (self.resolveModel(alloc, model_id)) {
            .model => |m| m,
            .refused => |outcome| return outcome,
        };
        self.app.switchModel(resolved) catch |e| {
            return .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } };
        };
        self.app.persistLoginSelection();
        return .{ .kind = .model_changed, .ok = true, .data = .{ .model = self.app.activeModel() } };
    }

    /// The `model` field of a web/daemon message: the same resolution and
    /// provider guard as `setModel`, but for this session only. It never writes
    /// the login's saved selection — a model a control plane picks for one
    /// message must not become the user's default for every later session.
    ///
    /// A model that is already active is not switched again (no system prompt
    /// rebuild, the usage anchor is kept); `config_changed{model}` is still
    /// emitted so whoever sent the message can see what the turn runs on.
    /// On a refusal or a failed switch nothing has changed.
    pub fn setTurnModel(self: *SessionService, alloc: std.mem.Allocator, model_id: []const u8) CommandOutcome {
        const resolved = switch (self.resolveModel(alloc, model_id)) {
            .model => |m| m,
            .refused => |outcome| return outcome,
        };
        if (std.mem.eql(u8, resolved, self.app.activeModel())) {
            self.app.announceModel();
        } else {
            self.app.switchModel(resolved) catch |e| {
                return .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } };
            };
        }
        return .{ .kind = .model_changed, .ok = true, .data = .{ .model = self.app.activeModel() } };
    }

    const ModelResolution = union(enum) {
        /// Borrowed from the caller's `model_id` or the App's tier table.
        model: []const u8,
        refused: CommandOutcome,
    };

    /// Tier/alias resolution, then the provider guard. Changes nothing.
    fn resolveModel(self: *SessionService, alloc: std.mem.Allocator, model_id: []const u8) ModelResolution {
        // U11:档位/别名解析先于守卫——对齐 loop.zig /model use 路径。档位名
        // (low/mid/high;兼容 haiku/sonnet/opus)查当前 provider 档位表;未配置时
        // 按字面交给 provider 守卫拒绝(明确报错,不静默映射硬编码 ID,不无声 no-op)。
        const resolved = model_availability.resolveTierName(self.app.activeModelTiers(), model_id);
        // provider 守卫(对齐 loop.zig 旧 /model；顺带修 web /model 之前漏守卫)：收集当前
        // provider 的候选，拒绝跨 provider 的 model。候选 slice owned,元素借 catalog。
        const candidates = model_command.collectCandidates(alloc, self.app.config.provider_kind, self.app.api_client.catalog.entries.items) catch {
            return .{ .refused = .{ .kind = .err, .ok = false, .data = .{ .text = "model catalog unavailable" } } };
        };
        defer alloc.free(candidates);
        if (!model_command.canUseInCurrentProvider(self.app.config.provider_kind, candidates, resolved)) {
            return .{ .refused = .{ .kind = .err, .ok = false, .data = .{ .text = model_availability.unavailable_reason } } };
        }
        return .{ .model = resolved };
    }

    /// `/mode <name>`:按名设权限模式(U11 新增;TUI 此前只有 Shift+Tab 轮换,web 只有
    /// cycle——两侧都补齐命名设置)。接受官方驼峰/下划线/历史名及连字符形式(parseName)。
    pub fn setPermModeNamed(self: *SessionService, name: []const u8) CommandOutcome {
        const mode = @import("permission_names.zig").parseName(name) orelse {
            return .{ .kind = .err, .ok = false, .data = .{ .text = "unknown mode (try: default, accept-edits, auto, dont-ask, bypass)" } };
        };
        return self.setPermMode(mode);
    }

    pub fn showPermMode(self: *SessionService) CommandOutcome {
        return .{ .kind = .noop, .ok = true, .data = .{ .mode = self.app.permMode() } };
    }

    /// The refusal for a mode the settings disable (`disableBypassPermissionsMode`,
    /// `disableAutoMode`; PermissionContext.modeAllowed), or null when `mode` may be
    /// set. Changes nothing. Every mode switch on every surface goes through
    /// `setPermMode`, which asks this first; the web/daemon message asks it before
    /// applying anything else (web/session.zig startSubmission).
    pub fn checkPermMode(self: *SessionService, mode: types.PermissionMode) ?CommandOutcome {
        if (self.app.permission_ctx.modeAllowed(mode)) return null;
        return .{ .kind = .err, .ok = false, .data = .{ .text = permission_mode.disabledReason(mode) } };
    }

    /// Set the permission mode; a mode the settings disable is refused and
    /// nothing changes (no config_changed).
    pub fn setPermMode(self: *SessionService, mode: types.PermissionMode) CommandOutcome {
        if (self.checkPermMode(mode)) |refusal| return refusal;
        self.app.setPermMode(mode);
        return .{ .kind = .mode_changed, .ok = true, .data = .{ .mode = self.app.permMode() } };
    }

    pub fn compact(self: *SessionService) CommandOutcome {
        const r = self.app.compactWindow(self.app.api_client.resolveMaxInputTokens() / 2);
        return .{ .kind = .compacted, .ok = true, .data = .{ .compact = r } };
    }

    pub fn addDirectory(self: *SessionService, dir: []const u8) CommandOutcome {
        self.app.addDirectory(dir) catch |e| {
            return .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } };
        };
        return .{ .kind = .dirs_changed, .ok = true, .data = .{ .dir = dir } };
    }

    pub fn setReasoningEffort(self: *SessionService, effort: types.ReasoningEffort) CommandOutcome {
        if (self.app.routeReasoningLevels()) |levels| {
            if (levels.count() == 0) return .{ .kind = .err, .ok = false, .data = .{ .text = "the current model takes no reasoning level to choose" } };
            if (!levels.contains(effort)) return .{ .kind = .err, .ok = false, .data = .{ .text = "the current model does not take this reasoning level" } };
        }
        self.app.setReasoningEffort(effort) catch |e| {
            return .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } };
        };
        return .{ .kind = .reasoning_changed, .ok = true, .data = .{ .text = effort.name() } };
    }

    pub fn setTheme(self: *SessionService, variant_name: []const u8) CommandOutcome {
        const variant = theme_mod.parseVariant(variant_name) orelse {
            return .{ .kind = .err, .ok = false, .data = .{ .text = "unknown theme (try: auto, dark, light, mono)" } };
        };
        const persisted = session_theme.set(variant, self.app.stateRoot()) catch |e| {
            // theme 已切，仅持久化失败 → 仍算 changed，但 ok=false 带错误
            return .{ .kind = .theme_changed, .ok = false, .data = .{ .err_name = @errorName(e) } };
        };
        return .{ .kind = .theme_changed, .ok = true, .data = .{ .theme = .{ .variant = variant, .persisted = persisted } } };
    }

    pub fn toggleVim(self: *SessionService) CommandOutcome {
        const on = self.app.toggleVim();
        return .{ .kind = .vim_changed, .ok = true, .data = .{ .vim = on } };
    }

    // ── U11 扩展方法(实现于文件下方;同一 driver 线程契约)──
    pub const dispatch = dispatchIntent;
    pub const submitPrompt = submitPromptImpl;
    pub const submitMacro = submitMacroImpl;
    pub const prepareRetry = prepareRetryImpl;
    pub const prepareEdit = prepareEditImpl;
    pub const shellExec = shellExecImpl;
    const shellDispatch = shellDispatchImpl;
};

// ============================================================================
// U11(issue #3):canonical 输入管线 —— parse → dispatch → (outcome, run 计划)
// ============================================================================

/// prompt 宏(/commit /review /init):产品命令 = 预置 user prompt + 一轮 run。
/// 从 loop.zig 迁入——宏内容是业务,不是终端表达;三前端同一份。
pub const COMMIT_PROMPT =
    \\Please help create a git commit for the current working tree.
    \\
    \\Steps you should follow:
    \\  1) Run `git status` and `git diff --stat` (via the Bash tool) to see what changed.
    \\  2) Run `git log -n 5 --oneline` to match the project's commit style.
    \\  3) Draft a concise, conventional commit message summarising the WHY of the change.
    \\  4) Stage the intended files with `git add <path> ...` (do NOT use `git add -A`; skip secrets).
    \\  5) Run `git commit -m "..."`.
    \\  6) Show `git status` at the end to confirm.
    \\
    \\Do NOT push. If the diff is empty, say so and stop.
;

pub const REVIEW_PROMPT =
    \\Please review the current change set (unstaged + staged diff against HEAD).
    \\
    \\Steps:
    \\  1) Run `git diff HEAD` (via Bash) to see all pending changes.
    \\  2) Identify bugs, edge cases, missing error handling, broken invariants, style issues.
    \\  3) Group findings by severity: blockers → warnings → nits.
    \\  4) Quote the specific lines you are commenting on.
    \\  5) End with a one-line verdict: ready to merge / needs fixes.
;

pub const INIT_PROMPT =
    \\Please analyze this codebase and create a CLAUDE.md file in the repository root, which will be
    \\provided to future Claude Code sessions as project memory.
    \\
    \\What to do:
    \\  1) Explore the codebase (use Bash to find files and search code, then Read the relevant lines) to
    \\     understand: build & test & lint commands, the high-level architecture, key modules and how they
    \\     fit together, and any non-obvious conventions.
    \\  2) If a CLAUDE.md already exists, improve it rather than overwrite — preserve anything still correct.
    \\  3) Also incorporate any existing rules files if present (e.g. .cursorrules, .github/copilot-instructions.md)
    \\     and useful pointers from README.
    \\  4) Write CLAUDE.md with the Write tool. Begin the file with this exact header:
    \\
    \\     # CLAUDE.md
    \\
    \\     This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.
    \\
    \\Keep it concise and high-signal: commands a developer actually runs, the architecture a newcomer needs,
    \\and conventions that are NOT obvious from reading a single file. Do not pad it with restated source code.
;

/// The command a stored macro prompt came from (`/commit`, `/review`,
/// `/init`), so a view of the conversation shows what the user typed rather
/// than the prompt it expands to. null for any other text.
pub fn macroCommand(prompt: []const u8) ?[]const u8 {
    const macros = [_]struct { prompt: []const u8, command: []const u8 }{
        .{ .prompt = COMMIT_PROMPT, .command = "/commit" },
        .{ .prompt = REVIEW_PROMPT, .command = "/review" },
        .{ .prompt = INIT_PROMPT, .command = "/init" },
    };
    for (macros) |m| if (std.mem.eql(u8, prompt, m.prompt)) return m.command;
    return null;
}

/// How a `!cmd` run is recorded in the conversation: this prefix, the
/// command, a newline, then the Bash tool's JSON result.
pub const SHELL_RECORD_PREFIX = "[shell] $ ";

pub const ShellRecord = struct { command: []const u8, result: []const u8 };

/// The command and result of a recorded `!cmd` run (`SHELL_RECORD_PREFIX`),
/// borrowed from `text`; null for any other text.
pub fn parseShellRecord(text: []const u8) ?ShellRecord {
    if (!std.mem.startsWith(u8, text, SHELL_RECORD_PREFIX)) return null;
    const rest = text[SHELL_RECORD_PREFIX.len..];
    const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
    return .{ .command = rest[0..nl], .result = rest[nl + 1 ..] };
}

/// run 计划:dispatch 完成全部 validate/prepare/commit(含 conversation append)后,
/// 告知宿主"现在提交一轮 run"。失败的 preflight 绝不产生 RunPlan,也绝不 append——
/// 保证 "failed preflight must not mutate Conversation or consume a run id"。
pub const RunPlan = struct {
    kind: Kind,
    pub const Kind = enum {
        user_prompt,
        injected_macro,
        retry,
        /// `/edit <n> <text>` (issue #432): user message n was replaced by
        /// `text` and everything after it dropped; the run answers `text`.
        edited_prompt,
    };
};

/// The two arguments of `/edit <n> <text>`, borrowed from the raw args.
pub const EditArgs = struct {
    position: conversation_mod.MessagePosition,
    text: []const u8,

    pub const ParseError = error{ MissingEditText, InvalidPosition, PositionOutOfRange };

    pub fn parse(args: []const u8) ParseError!EditArgs {
        const trimmed = std.mem.trim(u8, args, " \t\r\n");
        const split = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse return error.MissingEditText;
        const text = std.mem.trim(u8, trimmed[split..], " \t\r\n");
        if (text.len == 0) return error.MissingEditText;
        return .{ .position = try conversation_mod.MessagePosition.parse(trimmed[0..split]), .text = text };
    }
};

pub const EDIT_USAGE = "usage: /edit <message number> <new text> (`/edit` alone lists the messages you can edit)";

/// `/edit` without arguments: one line per message the user wrote, with the
/// number `/edit` takes and the start of its first line. A message behind the
/// compact boundary is listed as compacted: it cannot be edited.
pub fn writeEditableMessages(w: *std.Io.Writer, conversation: *const conversation_mod.Conversation) std.Io.Writer.Error!void {
    const PREVIEW_BYTES = 72;
    const active_start = conversation.activeStart();
    var listed: usize = 0;
    for (conversation.messages.items, 0..) |m, i| {
        if (!conversation_mod.isUserPrompt(m)) continue;
        listed += 1;
        var text: []const u8 = "";
        var images: usize = 0;
        for (m.blocks) |b| switch (b) {
            .text => |t| if (text.len == 0) {
                text = t;
            },
            .image => images += 1,
            else => {},
        };
        const body = std.mem.trim(u8, text, " \t\r\n");
        const first_line = std.mem.trimEnd(u8, body[0 .. std.mem.indexOfScalar(u8, body, '\n') orelse body.len], " \t\r");
        const end = @import("metacodes-internal").util.utf8.prefixEnd(first_line, PREVIEW_BYTES);
        const more = end < first_line.len or first_line.len < body.len;
        try w.print("  {d: >4}  {s}{s}", .{ i + 1, first_line[0..end], if (more) " …" else "" });
        if (images > 0) try w.print(" [{d} image{s}]", .{ images, if (images == 1) "" else "s" });
        if (i < active_start) try w.writeAll("  (compacted; cannot be edited)");
        try w.writeByte('\n');
    }
    if (listed == 0) {
        try w.writeAll("No messages of yours to edit yet.\n");
    } else {
        try w.writeAll(EDIT_USAGE);
        try w.writeByte('\n');
    }
}

/// What a refused `/edit` says, on every surface.
pub fn editRefusal(err: (EditArgs.ParseError || conversation_mod.RewindError)) []const u8 {
    return switch (err) {
        error.MissingEditText => EDIT_USAGE,
        error.InvalidPosition => "edit refused: the message number must be a positive whole number (InvalidPosition)",
        error.PositionOutOfRange => "edit refused: there is no message at that position (PositionOutOfRange)",
        error.NotUserMessage => "edit refused: that message is not one you wrote; only your own messages can be edited (NotUserMessage)",
        error.PositionCompacted => "edit refused: that message was compacted into a summary, so the context before it cannot be reconstructed (PositionCompacted)",
    };
}

/// dispatch 结果:结构化 outcome(渲染归各 UI)+ 可选 run 计划(宿主用自己的
/// backend/装饰器提交,经 buildRunOptions 的 canonical Options)。
pub const Dispatched = struct {
    outcome: CommandOutcome,
    run: ?RunPlan = null,
};

pub fn dispatchIntent(svc: *SessionService, alloc: std.mem.Allocator, intent: session_intent.InputIntent) Dispatched {
    switch (intent) {
        .empty => return .{ .outcome = .{ .kind = .noop, .ok = true } },
        .prompt => |text| return svc.submitPrompt(text),
        .shell => |cmd| return svc.shellDispatch(alloc, cmd),
        .skill => return .{ .outcome = .{ .kind = .unhandled, .ok = true } },
        .command => |c| {
            if (c.class == .local) return .{ .outcome = .{ .kind = .unhandled, .ok = true } };
            const eql = std.mem.eql;
            // 无参动词带参 → 拒绝(fail-closed):web/daemon 不静默吞参执行("/compact now"
            // 不是 /compact);TUI 链对这些动词只做精确匹配(带参落 skill 兜底),两侧一致
            // 地"带参不执行"。
            const argless = eql(u8, c.verb, "compact") or eql(u8, c.verb, "vim") or
                eql(u8, c.verb, "retry") or eql(u8, c.verb, "commit") or
                eql(u8, c.verb, "review") or eql(u8, c.verb, "init");
            if (argless and c.args.len > 0) {
                return .{ .outcome = .{ .kind = .err, .ok = false, .data = .{ .text = "command takes no arguments" } } };
            }
            if (eql(u8, c.verb, "commit")) return svc.submitMacro(COMMIT_PROMPT);
            if (eql(u8, c.verb, "review")) return svc.submitMacro(REVIEW_PROMPT);
            if (eql(u8, c.verb, "init")) return svc.submitMacro(INIT_PROMPT);
            if (eql(u8, c.verb, "retry")) return svc.prepareRetry();
            if (eql(u8, c.verb, "edit")) return svc.prepareEdit(c.args);
            return .{ .outcome = svc.exec(alloc, c.verb, c.args) };
        },
    }
}

/// canonical 单行入口(web/daemon 用):raw → parse → dispatch。
/// TUI 在 intent 层分流(终端表达命令自渲染),但凡业务路径与此完全同源。
pub fn execLine(svc: *SessionService, alloc: std.mem.Allocator, raw: []const u8) Dispatched {
    return dispatchIntent(svc, alloc, session_intent.parse(raw));
}

pub const service_intent = session_intent; // re-export:宿主取 parse/Intent 类型

// ── SessionService 的 U11 扩展方法(与上方 config-mutation API 同线程契约)──

pub fn submitPromptImpl(self: *SessionService, text: []const u8) Dispatched {
    if (text.len == 0) return .{ .outcome = .{ .kind = .noop, .ok = true } };
    self.app.clearActiveSkill();
    self.app.conversation.appendText(.user, text) catch |e| {
        return .{ .outcome = .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } } };
    };
    return .{
        .outcome = .{ .kind = .noop, .ok = true },
        .run = .{ .kind = .user_prompt },
    };
}

pub fn submitMacroImpl(self: *SessionService, macro_prompt: []const u8) Dispatched {
    self.app.conversation.appendText(.user, macro_prompt) catch |e| {
        return .{ .outcome = .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } } };
    };
    return .{
        .outcome = .{ .kind = .noop, .ok = true },
        .run = .{ .kind = .injected_macro },
    };
}

/// /retry:回卷到最后一条 user 消息(丢弃其后所有回合)→ run 计划。
/// 无 user 消息 → err outcome,零 mutation。回卷本体在 Conversation.rollbackForRetry
/// (持快照锁 + bump mutation + compact_boundary 钳制——见其 doc)。
pub fn prepareRetryImpl(self: *SessionService) Dispatched {
    var idx: ?usize = null;
    var i = self.app.conversation.messages.items.len;
    while (i > 0) {
        i -= 1;
        if (self.app.conversation.messages.items[i].role == .user) {
            idx = i;
            break;
        }
    }
    if (idx == null) {
        return .{ .outcome = .{ .kind = .err, .ok = false, .data = .{ .text = "no user message to retry" } } };
    }
    self.app.conversation.rollbackForRetry(idx.?);
    return .{
        .outcome = .{ .kind = .noop, .ok = true },
        .run = .{ .kind = .retry },
    };
}

/// `/edit <n> <text>` (issue #432): edit user message n and rerun from there.
/// The conversation becomes messages 1..n-1 followed by `text`; the original
/// message n and everything after it are dropped (`Conversation.
/// replaceUserMessage`), and the transcript is rewritten from it at the next
/// flush, so a resume restores the edited history. Only the conversation
/// changes: files and other effects of the dropped turns stay. What the model
/// read in them no longer counts for the must-read-first check. A refused
/// edit (`editRefusal`) changes nothing and plans no run.
pub fn prepareEditImpl(self: *SessionService, args: []const u8) Dispatched {
    const edit = EditArgs.parse(args) catch |err| {
        return .{ .outcome = .{ .kind = .err, .ok = false, .data = .{ .text = editRefusal(err) } } };
    };
    self.app.conversation.replaceUserMessage(edit.position, &.{.{ .text = edit.text }}) catch |err| switch (err) {
        error.OutOfMemory, error.EmptyMessage => |e| return .{ .outcome = .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } } },
        error.PositionOutOfRange, error.NotUserMessage, error.PositionCompacted => |e| return .{ .outcome = .{ .kind = .err, .ok = false, .data = .{ .text = editRefusal(e) } } },
    };
    self.app.clearActiveSkill();
    self.app.read_state.clearAll();
    return .{
        .outcome = .{ .kind = .noop, .ok = true },
        .run = .{ .kind = .edited_prompt },
    };
}

/// `!cmd` 业务核:执行 Bash 工具(用户显式 ! = 授权)+ 把命令与输出追加进对话
/// 上下文。返回 owned 工具结果 JSON(caller free;TUI 据此渲染 stdout/stderr)。
pub fn shellExecImpl(self: *SessionService, alloc: std.mem.Allocator, command: []const u8) ![]u8 {
    const bash = @import("metacodes-internal").tools.bash;
    var tool_ctx = @import("metacodes-internal").tools_root.ToolContext{
        .allocator = alloc,
        .abort = &self.app.abort,
        .jobs = if (self.app.jobs) |*j| j else null,
        .agent_jobs = if (self.app.agent_jobs) |*aj| aj else null,
        .artifact_root = self.app.sessionDir() orelse "",
        // `!cmd` output lands in the same Conversation as any tool result, so
        // it is bounded by the same window-derived budget. Left at the field
        // default it would be capped at the 8KiB floor on a 200K-window model.
        .result_budget = .fromModel(self.app.provider().maxInputTokens()),
        .tool_result_metrics = &self.app.tool_result_metrics,
        .file_change_journal = &self.app.file_change_journal,
    };
    var args_buf: std.Io.Writer.Allocating = .init(alloc);
    defer args_buf.deinit();
    try args_buf.writer.writeAll("{\"command\":");
    try util_json.writeJsonString(&args_buf.writer, command);
    try args_buf.writer.writeByte('}');
    const args_json = try args_buf.toOwnedSlice();
    defer alloc.free(args_json);

    const result = try bash.execute(&tool_ctx, args_json);
    errdefer alloc.free(result);
    const ctx_msg = try std.fmt.allocPrint(alloc, SHELL_RECORD_PREFIX ++ "{s}\n{s}", .{ command, result });
    defer alloc.free(ctx_msg);
    try self.app.conversation.appendText(.user, ctx_msg);
    return result;
}

fn shellDispatchImpl(self: *SessionService, alloc: std.mem.Allocator, command: []const u8) Dispatched {
    if (command.len == 0) return .{ .outcome = .{ .kind = .noop, .ok = true } };
    const result = self.shellExec(alloc, command) catch |e| {
        return .{ .outcome = .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } } };
    };
    alloc.free(result);
    return .{ .outcome = .{ .kind = .shell_ran, .ok = true, .data = .{ .text = "shell command executed; output appended to context" } } };
}

/// **canonical run Options(U11)**:App 可导出字段的唯一装配点。此前 5 处前端各抄
/// 一份且互有缺漏(skill 触发的 run 缺 agents/mcp/skills_set/cron/file_change_journal
/// 等 7 字段;web 缺 lsp/swarm/background_request)——漂移在此收敛。
/// 宿主专属字段(ui_requester、run_control 三件套、eval gate/policy、max_turns、
/// spawn_tick_fn)由宿主在返回值上补;emit_tool_cards 默认开,WriterBackend 宿主可关。
pub const RunOptions = hosted_session.RunOptions;
pub const EventSink = hosted_session.EventSink;
pub const BackendBridge = hosted_session.BackendBridge;

pub fn buildHostedOptions(app: *app_mod.App, synthetic_user_input: ?[]const u8) hosted_session.RunOptions {
    // Nothing provider-visible exists before every MCP server has reported.
    // The REPL joins at its own join points (interruptibly); a path that got
    // here without one still sends the complete tool list, it only blocks.
    if (!app.toolSurfaceReady()) {
        @import("metacodes-internal").util.log.warn("mcp", "a run was assembled before the MCP join; joining now", .{});
        app.publishMcpServers() catch |err| {
            @import("metacodes-internal").util.log.err("mcp", "tool surface unavailable: {s}", .{@errorName(err)});
        };
    }
    // 会话根目录的唯一校验点:改名了就先跟过去,再装配(cwd_abs / project_dir / system_prompt
    // 都在这之后读)。REPL 在自己的 run 前也调它以便打印一行;这里的再次调用是 no-op。
    _ = app.refreshWorkspaceRoot();
    return .{
        .workspace = .{
            .project_dir = app.project_dir_or_empty(),
            .cwd_abs = app.cwdAbs(),
            .additional_dirs = app.additionalDirs(),
            .home_dir = app.homeDir(),
            .state_root = app.stateRoot(),
            .artifact_root = app.sessionDir() orelse "",
            .sandbox = app.sandboxPtr(),
        },
        .prompt = .{
            .preview = app.config.preview.features(),
            .system_prompt = app.system_prompt,
            .tool_defs = app.tool_defs,
            .parent_model = app.activeModel(),
            .model_tiers = app.activeModelTiers(),
            .model_switch_compact = app.pendingModelSwitchCompact(),
            .synthetic_user_input = synthetic_user_input,
            .inject_user_context = app.user_context,
            .hide_deferred_tools = true,
            .harnessmm = app.config.harnessmm,
            .rsi = app.config.rsi,
            .rsi_policy = if (app.rsi_policy) |*policy| &policy.parsed.value else null,
            .metask_ledger_protocol = if (std.ascii.eqlIgnoreCase(app.config.provider_profile orelse "", "metask"))
                if (app.config.provider_kind == .openai) "openai_chat" else "anthropic_messages"
            else
                null,
            .verbose = app.config.verbose,
        },
        .objects = .{
            .read_state = &app.read_state,
            .jobs = if (app.jobs) |*j| j else null,
            .job_notifications = if (app.jobs) |*j| j else null,
            .agent_jobs = if (app.agent_jobs) |*aj| aj else null,
            .swarm = &app.swarm,
            .tasks = &app.tasks,
            .cron_registry = &app.cron_registry,
            .goal_meter = if (app.goal_meter) |*meter| meter else null,
            .lsp = app.lsp_service,
            .kg = if (app.kg) |*k| k else null,
            .jev = app.jevAdvisor(),
            .kg_projects_dir = app.kg_projects_dir,
            .memdir_abs = app.memdir_abs,
            .api_client = app.anthropicClientOrNull(),
            .time_announcer = if (app.time_announcer) |*announcer| announcer else null,
            .dyn_registry = &app.dyn_registry,
            .host_services = app.hostServices(),
            .agents = &app.agents,
            .skills_set = app.currentSkills(),
            .mcp_sessions = &app.mcp_sessions.items,
            .mcp_unavailable = app.mcp_unavailable,
            .tool_result_metrics = &app.tool_result_metrics,
            .file_change_journal = &app.file_change_journal,
            .telemetry = @import("metacodes-internal").telemetry.telemetry.forSession(app.sessionDir()),
        },
        .signals = .{
            .mcp_late = app.mcpLateProbe(),
            .tool_changes = app.toolChangesHook(),
        },
    };
}

pub fn buildRunOptions(app: *app_mod.App, synthetic_user_input: ?[]const u8) agent_loop.Options {
    return hosted_session.loopOptions(app.session_id, &app.abort, buildHostedOptions(app, synthetic_user_input));
}

pub fn runHosted(
    app: *app_mod.App,
    options: hosted_session.RunOptions,
    events: hosted_session.EventSink,
    input: ?hosted_session.HostInput,
    allocator: std.mem.Allocator,
) anyerror!agent_loop.RunResult {
    return app.hosted.run(.{
        .session = app.session_id,
        .conversation = &app.conversation,
        .provider = app.provider(),
        .permission_ctx = &app.permission_ctx,
        .abort = &app.abort,
        .allocator = allocator,
        .events = events,
        .input = input,
        .options = options,
    });
}

// ============================================================================
// Tests
// ============================================================================
const testing = std.testing;

test "SessionService.exec: 未知动词 → unhandled(caller 兜底)" {
    var app: app_mod.App = undefined;
    var svc = SessionService.init(&app);
    const o = svc.exec(testing.allocator, "doctor", "");
    try testing.expectEqual(CommandOutcome.Kind.unhandled, o.kind);
}

test "SessionService: vim toggle → vim_changed + render" {
    var app: app_mod.App = undefined;
    app.config = types.Config{};
    var svc = SessionService.init(&app);
    const o = svc.exec(testing.allocator, "vim", "");
    try testing.expectEqual(CommandOutcome.Kind.vim_changed, o.kind);
    try testing.expect(o.ok);
    try testing.expect(o.data.vim); // false→true
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("editor mode → vim", o.render(&buf));
}

test "SessionService: compact → compacted + 结构化 data + render" {
    const a = testing.allocator;
    var app: app_mod.App = undefined;
    app.conversation = @import("metacodes-internal").core.conversation.Conversation.init(a);
    defer app.conversation.deinit();
    app.api_client.model = "test-model";
    app.api_client.model_context = null;
    app.api_client.catalog = .init(a);
    defer app.api_client.catalog.deinit();
    var svc = SessionService.init(&app);
    const o = svc.exec(testing.allocator, "compact", "");
    try testing.expectEqual(CommandOutcome.Kind.compacted, o.kind);
    try testing.expectEqual(@as(usize, 0), o.data.compact.dropped); // 空对话
    var buf: [80]u8 = undefined;
    try testing.expectEqualStrings("compacted 0 messages (0 → 0 active)", o.render(&buf));
}

test "SessionService: compact acts past half of the model's input window" {
    const a = testing.allocator;
    var app: app_mod.App = undefined;
    app.conversation = conversation_mod.Conversation.init(a);
    defer app.conversation.deinit();
    app.api_client.model = "small-window";
    app.api_client.model_context = null;
    app.api_client.catalog = .init(a);
    defer app.api_client.catalog.deinit();
    for (0..6) |i| try app.conversation.appendText(if (i % 2 == 0) .user else .assistant, "a message long enough to count");
    var svc = SessionService.init(&app);
    const kept = svc.exec(a, "compact", "").data.compact;
    try testing.expectEqual(@as(usize, 100_000), kept.threshold);
    try testing.expectEqual(@as(usize, 0), kept.dropped);
    try app.api_client.catalog.entries.append(a, .{ .model_id = try a.dupe(u8, "small-window"), .max_tokens = null, .max_input_tokens = 40 });
    const dropped = svc.exec(a, "compact", "").data.compact;
    try testing.expectEqual(@as(usize, 20), dropped.threshold);
    try testing.expect(dropped.context_tokens > dropped.threshold);
    try testing.expectEqual(@as(usize, 3), dropped.dropped);
}

test "SessionService: add-dir 无参 → noop + usage 提示" {
    var app: app_mod.App = undefined;
    var svc = SessionService.init(&app);
    const o = svc.exec(testing.allocator, "add-dir", "");
    try testing.expectEqual(CommandOutcome.Kind.noop, o.kind);
    try testing.expect(!o.ok);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("usage: /add-dir <path>", o.render(&buf));
}

test "U11: /mode 命名设置(含连字符归一)与非法名" {
    var app: app_mod.App = undefined;
    app.config = types.Config{};
    app.permission_ctx = @import("metacodes-internal").permission_root.createContext(.default, testing.allocator);
    var svc = SessionService.init(&app);

    const o1 = svc.exec(testing.allocator, "mode", "dont-ask");
    try testing.expectEqual(CommandOutcome.Kind.mode_changed, o1.kind);
    try testing.expectEqual(types.PermissionMode.dont_ask, o1.data.mode);

    const o2 = svc.exec(testing.allocator, "mode", "accept-edits");
    try testing.expectEqual(types.PermissionMode.accept_edits, o2.data.mode);

    // plan 已不是权限模式:按非法名拒绝,不静默落到别的模式。
    const o_plan = svc.exec(testing.allocator, "mode", "plan");
    try testing.expectEqual(CommandOutcome.Kind.err, o_plan.kind);
    try testing.expectEqual(types.PermissionMode.accept_edits, app.permission_ctx.modeValue());

    const o3 = svc.exec(testing.allocator, "mode", "nonsense");
    try testing.expectEqual(CommandOutcome.Kind.err, o3.kind);
    try testing.expect(!o3.ok);
    // 失败不改状态:仍是 accept_edits。
    try testing.expectEqual(types.PermissionMode.accept_edits, app.permission_ctx.modeValue());
}

test "CommandOutcome: a reported mode is worded apart from a changed one (#1073)" {
    var buf: [64]u8 = undefined;
    const shown = CommandOutcome{ .kind = .noop, .ok = true, .data = .{ .mode = .accept_edits } };
    const changed = CommandOutcome{ .kind = .mode_changed, .ok = true, .data = .{ .mode = .accept_edits } };
    try testing.expectEqualStrings("permission mode: accept_edits", shown.render(&buf));
    try testing.expectEqualStrings("permission mode → accept_edits", changed.render(&buf));
}

test "U11: execLine 管线 —— prompt/宏 append + RunPlan;失败前零 mutation" {
    const a = testing.allocator;
    var app: app_mod.App = undefined;
    app.conversation = @import("metacodes-internal").core.conversation.Conversation.init(a);
    defer app.conversation.deinit();
    // submitPrompt 走 clearActiveSkill:置零其触达的三处状态(最小 App 惯例)。
    app.active_skill = null;
    app.permission_ctx = @import("metacodes-internal").permission_root.createContext(.default, a);
    app.session_id = @import("metacodes-internal").core.session_id.SessionId.single;
    var io_rt = @import("metacodes-internal").platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();
    app.skill_runtime = @import("metacodes-internal").skills.cli_adapter.Runtime.init(a, io_rt.io());
    defer app.skill_runtime.deinit();
    var svc = SessionService.init(&app);

    // 普通 prompt → append + user_prompt 计划。
    const d1 = execLine(&svc, a, "hello world");
    try testing.expect(d1.run != null);
    try testing.expectEqual(RunPlan.Kind.user_prompt, d1.run.?.kind);
    try testing.expectEqual(@as(usize, 1), app.conversation.len());

    // /commit 宏 → append 宏文本 + injected_macro 计划。
    const d2 = execLine(&svc, a, "/commit");
    try testing.expectEqual(RunPlan.Kind.injected_macro, d2.run.?.kind);
    try testing.expectEqual(@as(usize, 2), app.conversation.len());

    // 展示类(/help)→ unhandled,零 run、零 mutation。
    const d3 = execLine(&svc, a, "/help");
    try testing.expectEqual(CommandOutcome.Kind.unhandled, d3.outcome.kind);
    try testing.expect(d3.run == null);
    try testing.expectEqual(@as(usize, 2), app.conversation.len());

    // 空提交 → noop。
    const d4 = execLine(&svc, a, "   ");
    try testing.expectEqual(CommandOutcome.Kind.noop, d4.outcome.kind);
    try testing.expect(d4.run == null);
}

test "U11: /retry 回卷到最后一条 user;空对话 err 零 mutation" {
    const a = testing.allocator;
    var app: app_mod.App = undefined;
    app.conversation = @import("metacodes-internal").core.conversation.Conversation.init(a);
    defer app.conversation.deinit();
    var svc = SessionService.init(&app);

    // 空对话:err,无计划。
    const d0 = execLine(&svc, a, "/retry");
    try testing.expectEqual(CommandOutcome.Kind.err, d0.outcome.kind);
    try testing.expect(d0.run == null);

    try app.conversation.appendText(.user, "q1");
    try app.conversation.appendText(.assistant, "a1");
    try app.conversation.appendText(.user, "q2");
    try app.conversation.appendText(.assistant, "a2");
    const d1 = execLine(&svc, a, "/retry");
    try testing.expectEqual(RunPlan.Kind.retry, d1.run.?.kind);
    // 回卷:只剩 q1/a1/q2(q2 之后的 assistant 被丢弃)。
    try testing.expectEqual(@as(usize, 3), app.conversation.len());
}

test "U11: /retry 回卷穿过 compact_boundary → boundary 钳制,重发的 user 仍在活跃窗口" {
    // 回归(review round 1):auto-compact 可把 boundary 推到最后一条 user 之后;旧回卷不钳
    // boundary → activeStart 逐读 clamp 到 len,活跃窗口投影为**空**(请求只剩 summary,
    // 无 user 消息),其后追加的消息也隐形。修复后 boundary ≤ user_idx。
    const a = testing.allocator;
    var app: app_mod.App = undefined;
    app.conversation = @import("metacodes-internal").core.conversation.Conversation.init(a);
    defer app.conversation.deinit();
    var svc = SessionService.init(&app);

    try app.conversation.appendText(.user, "q1");
    try app.conversation.appendText(.assistant, "a1");
    try app.conversation.appendText(.user, "q2"); // idx=2:要重发的最后一条 user
    try app.conversation.appendText(.assistant, "tool churn 1");
    try app.conversation.appendText(.assistant, "tool churn 2");
    // 模拟 auto-compact 把 boundary 推过最后一条 user(保留窗只剩工具回合的情形)。
    try app.conversation.restoreCompactState(4, "summary of q1..churn");

    const d = execLine(&svc, a, "/retry");
    try testing.expectEqual(RunPlan.Kind.retry, d.run.?.kind);
    try testing.expectEqual(@as(usize, 3), app.conversation.len());
    // boundary 钳到 user_idx=2:活跃窗口非空,且首条就是重发的 q2。
    const active = app.conversation.activeMessages();
    try testing.expect(active.len >= 1);
    try testing.expectEqualStrings("q2", active[0].blocks[0].text);
}

test "U11: 无参动词带参 → err(不静默吞参执行)" {
    var app: app_mod.App = undefined;
    var svc = SessionService.init(&app);
    const d = execLine(&svc, testing.allocator, "/compact now");
    try testing.expectEqual(CommandOutcome.Kind.err, d.outcome.kind);
    try testing.expect(d.run == null);
    const d2 = execLine(&svc, testing.allocator, "/retry please");
    try testing.expectEqual(CommandOutcome.Kind.err, d2.outcome.kind);
    try testing.expect(d2.run == null);
}

test "SessionService: model 无参 → unhandled(列候选归 caller)" {
    var app: app_mod.App = undefined;
    var svc = SessionService.init(&app);
    const o = svc.exec(testing.allocator, "model", "");
    try testing.expectEqual(CommandOutcome.Kind.unhandled, o.kind);
}
