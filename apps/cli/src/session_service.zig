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
const theme_mod = @import("repl/tui/theme.zig");
const session_theme = @import("repl/tui/session_theme.zig");
const session_intent = @import("session_intent.zig");
const hosted_session = @import("metacodes-internal").core.hosted_session;
const conversation_mod = @import("metacodes-internal").core.conversation;
const permission_mode = @import("metacodes-internal").permission.mode;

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
    /// 各 UI（loop.zig / web execConfigCommand）都调此 → 消息不再 loop/web 各写一份。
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
        const resolved = model_command.resolveTier(self.app.activeModelTiers(), model_id);
        // provider 守卫(对齐 loop.zig 旧 /model；顺带修 web /model 之前漏守卫)：收集当前
        // provider 的候选，拒绝跨 provider 的 model。候选 slice owned,元素借 catalog。
        const candidates = model_command.collectCandidates(alloc, self.app.config.provider_kind, self.app.api_client.catalog.entries.items) catch {
            return .{ .refused = .{ .kind = .err, .ok = false, .data = .{ .text = "model catalog unavailable" } } };
        };
        defer alloc.free(candidates);
        if (!model_command.canUseInCurrentProvider(self.app.config.provider_kind, candidates, resolved)) {
            return .{ .refused = .{ .kind = .err, .ok = false, .data = .{ .text = model_command.unavailable_reason } } };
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
    /// applying anything else (web/session.zig startAbiSubmission).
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
        const r = self.app.compactWindow(self.app.manualCompactThreshold());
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

pub const service_intent = session_intent;

pub fn configOutcome(svc: *SessionService, alloc: std.mem.Allocator, intent: session_intent.InputIntent) CommandOutcome {
    switch (intent) {
        .empty => return .{ .kind = .noop, .ok = true },
        .shell => |command| if (command.len == 0) return .{ .kind = .noop, .ok = true },
        .command => |command| {
            if (command.class == .service) {
                if (!session_intent.verbSpec(command.id()).takes_args and command.args.len > 0) {
                    return .{ .kind = .err, .ok = false, .data = .{ .text = "command takes no arguments" } };
                }
                return svc.exec(alloc, command.verb, command.args);
            }
        },
        else => {},
    }
    return .{ .kind = .unhandled, .ok = true };
}

pub const RunOptions = hosted_session.RunOptions;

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

test "U11: 无参动词带参 → err(不静默吞参执行)" {
    var app: app_mod.App = undefined;
    var svc = SessionService.init(&app);
    const d = configOutcome(&svc, testing.allocator, session_intent.parse("/compact now"));
    try testing.expectEqual(CommandOutcome.Kind.err, d.kind);
    const d2 = configOutcome(&svc, testing.allocator, session_intent.parse("/retry please"));
    try testing.expectEqual(CommandOutcome.Kind.err, d2.kind);
}

test "SessionService: model 无参 → unhandled(列候选归 caller)" {
    var app: app_mod.App = undefined;
    var svc = SessionService.init(&app);
    const o = svc.exec(testing.allocator, "model", "");
    try testing.expectEqual(CommandOutcome.Kind.unhandled, o.kind);
}
