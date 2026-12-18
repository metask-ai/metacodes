const std = @import("std");
const commands = @import("metacodes-base").app.session_commands;
const PermissionMode = @import("metacodes-base").util.permission_mode.PermissionMode;
const ReasoningEffort = @import("metacodes-base").util.reasoning_effort.ReasoningEffort;
const theme_config = @import("app/theme_config.zig");
const session_intent = @import("session_intent.zig");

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
        mode: PermissionMode,
        compact: commands.CompactResult,
        dir: []const u8, // 新增目录
        theme: struct { variant: theme_config.Variant, persisted: bool },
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
            .theme => |t| std.fmt.bufPrint(buf, "theme → {s}", .{theme_config.variantName(t.variant)}) catch "theme changed",
            .err_name => |e| std.fmt.bufPrint(buf, "error: {s}", .{e}) catch "error",
            .text => |t| t,
        };
    }
};

pub const SessionService = struct {
    config: commands.Commands,

    pub fn init(config: commands.Commands) SessionService {
        return .{ .config = config };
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
            if (std.ascii.eqlIgnoreCase(args, "default")) return self.clearReasoningEffort();
            const effort = ReasoningEffort.parse(args) orelse {
                return .{ .kind = .err, .ok = false, .data = .{ .text = "invalid effort (none|minimal|low|medium|high|xhigh|max|default)" } };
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
        return .{ .kind = .unhandled, .ok = true };
    }

    // ── 直接 mutation API（exec 内部调；也供非命令触发点直调，如 Shift+Tab/model-picker 键）──

    /// `/model <id>`: switch the session's model and save it as the login's
    /// selected model, so the next session starts on it.
    pub fn setModel(self: *SessionService, alloc: std.mem.Allocator, model_id: []const u8) CommandOutcome {
        return self.selectModel(alloc, model_id, .command) catch |err| modelRefusal(err);
    }

    pub fn setResolvedModel(self: *SessionService, alloc: std.mem.Allocator, resolved: []const u8) commands.ModelError!CommandOutcome {
        return self.selectModel(alloc, resolved, .resolved_command);
    }

    pub fn setTurnModel(self: *SessionService, alloc: std.mem.Allocator, model_id: []const u8) CommandOutcome {
        return self.selectModel(alloc, model_id, .message) catch |err| modelRefusal(err);
    }

    fn selectModel(self: *SessionService, alloc: std.mem.Allocator, id: []const u8, source: commands.ModelSource) commands.ModelError!CommandOutcome {
        return switch (try self.config.select_model(self.config.ctx, alloc, id, source)) {
            .selected => |model| .{ .kind = .model_changed, .ok = true, .data = .{ .model = model } },
            .failed => |name| .{ .kind = .err, .ok = false, .data = .{ .err_name = name } },
        };
    }

    fn modelRefusal(err: commands.ModelError) CommandOutcome {
        const reason = switch (err) {
            error.OutOfMemory => "model catalog unavailable",
            error.ModelUnavailable => "model not available for current provider",
        };
        return .{ .kind = .err, .ok = false, .data = .{ .text = reason } };
    }

    /// `/mode <name>`:按名设权限模式(U11 新增;TUI 此前只有 Shift+Tab 轮换,web 只有
    /// cycle——两侧都补齐命名设置)。接受官方驼峰/下划线/历史名及连字符形式(parseName)。
    pub fn setPermModeNamed(self: *SessionService, name: []const u8) CommandOutcome {
        const mode = @import("permission_names.zig").parseName(name) orelse {
            return .{ .kind = .err, .ok = false, .data = .{ .text = "unknown mode (try: default, accept-edits, auto, dont-ask, bypass)" } };
        };
        return self.setPermMode(mode);
    }

    pub fn currentMode(self: *const SessionService) PermissionMode {
        return self.config.current_mode(self.config.ctx);
    }

    pub fn showPermMode(self: *SessionService) CommandOutcome {
        return .{ .kind = .noop, .ok = true, .data = .{ .mode = self.currentMode() } };
    }

    /// The refusal for a mode the settings disable (`disableBypassPermissionsMode`,
    /// `disableAutoMode`; PermissionContext.modeAllowed), or null when `mode` may be
    /// set. Changes nothing. Every mode switch on every surface goes through
    /// `setPermMode`, which asks this first; the web/daemon message asks it before
    /// applying anything else (web/session.zig startAbiSubmission).
    pub fn checkPermMode(self: *SessionService, mode: PermissionMode) ?CommandOutcome {
        const reason = self.config.mode_refusal(self.config.ctx, mode) orelse return null;
        return .{ .kind = .err, .ok = false, .data = .{ .text = reason } };
    }

    /// Set the permission mode; a mode the settings disable is refused and
    /// nothing changes (no config_changed).
    pub fn setPermMode(self: *SessionService, mode: PermissionMode) CommandOutcome {
        return switch (self.config.set_mode(self.config.ctx, mode)) {
            .applied => |current| .{ .kind = .mode_changed, .ok = true, .data = .{ .mode = current } },
            .refused => |reason| .{ .kind = .err, .ok = false, .data = .{ .text = reason } },
        };
    }

    pub fn compact(self: *SessionService) CommandOutcome {
        const r = self.config.compact(self.config.ctx);
        return .{ .kind = .compacted, .ok = true, .data = .{ .compact = r } };
    }

    pub fn addDirectory(self: *SessionService, dir: []const u8) CommandOutcome {
        self.config.add_directory(self.config.ctx, dir) catch |e| {
            return .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(e) } };
        };
        return .{ .kind = .dirs_changed, .ok = true, .data = .{ .dir = dir } };
    }

    pub fn clearReasoningEffort(self: *SessionService) CommandOutcome {
        return self.applyEffort(null);
    }

    pub fn setReasoningEffort(self: *SessionService, effort: ReasoningEffort) CommandOutcome {
        return self.applyEffort(effort);
    }

    fn applyEffort(self: *SessionService, effort: ?ReasoningEffort) CommandOutcome {
        self.config.set_effort(self.config.ctx, effort) catch |err| switch (err) {
            error.NoReasoningLevels => return .{ .kind = .err, .ok = false, .data = .{ .text = "the current model takes no reasoning level to choose" } },
            error.UnsupportedReasoningLevel => return .{ .kind = .err, .ok = false, .data = .{ .text = "the current model does not take this reasoning level" } },
            else => return .{ .kind = .err, .ok = false, .data = .{ .err_name = @errorName(err) } },
        };
        return .{ .kind = .reasoning_changed, .ok = true, .data = .{ .text = if (effort) |level| level.name() else "default" } };
    }

    pub fn setTheme(self: *SessionService, variant_name: []const u8) CommandOutcome {
        const variant = theme_config.parseVariant(variant_name) orelse {
            return .{ .kind = .err, .ok = false, .data = .{ .text = "unknown theme (try: auto, dark, light, mono)" } };
        };
        const persisted = theme_config.store(variant, self.config.state_root(self.config.ctx)) catch |e| {
            return .{ .kind = .theme_changed, .ok = false, .data = .{ .err_name = @errorName(e) } };
        };
        return .{ .kind = .theme_changed, .ok = true, .data = .{ .theme = .{ .variant = variant, .persisted = persisted } } };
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
    position: usize,
    text: []const u8,

    pub const ParseError = error{ MissingEditText, InvalidPosition, PositionOutOfRange };

    pub fn parse(args: []const u8) ParseError!EditArgs {
        const trimmed = std.mem.trim(u8, args, " \t\r\n");
        const split = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse return error.MissingEditText;
        const text = std.mem.trim(u8, trimmed[split..], " \t\r\n");
        if (text.len == 0) return error.MissingEditText;
        const position = std.fmt.parseUnsigned(usize, trimmed[0..split], 10) catch |err| switch (err) {
            error.Overflow => return error.PositionOutOfRange,
            error.InvalidCharacter => return error.InvalidPosition,
        };
        if (position == 0) return error.PositionOutOfRange;
        return .{ .position = position, .text = text };
    }
};

pub const EDIT_USAGE = "usage: /edit <message number> <new text> (`/edit` alone lists the messages you can edit)";

pub const EditError = error{ MissingEditText, InvalidPosition, PositionOutOfRange, NotUserMessage, PositionCompacted, Busy, Refused, OutOfMemory };

pub fn editRefusal(err: EditError) []const u8 {
    return switch (err) {
        error.MissingEditText => EDIT_USAGE,
        error.InvalidPosition => "edit refused: the message number must be a positive whole number (InvalidPosition)",
        error.PositionOutOfRange => "edit refused: there is no message at that position (PositionOutOfRange)",
        error.NotUserMessage => "edit refused: that message is not one you wrote; only your own messages can be edited (NotUserMessage)",
        error.PositionCompacted => "edit refused: that message was compacted into a summary, so the context before it cannot be reconstructed (PositionCompacted)",
        error.Busy => "edit refused: the session is busy (Busy)",
        error.Refused => "edit refused by the session (Refused)",
        error.OutOfMemory => "edit refused: out of memory (OutOfMemory)",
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

// ============================================================================
// Tests
// ============================================================================
const testing = std.testing;

test "SessionService.exec: 未知动词 → unhandled(caller 兜底)" {
    var svc = SessionService.init(undefined);
    const o = svc.exec(testing.allocator, "doctor", "");
    try testing.expectEqual(CommandOutcome.Kind.unhandled, o.kind);
}

test "SessionService: add-dir 无参 → noop + usage 提示" {
    var svc = SessionService.init(undefined);
    const o = svc.exec(testing.allocator, "add-dir", "");
    try testing.expectEqual(CommandOutcome.Kind.noop, o.kind);
    try testing.expect(!o.ok);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("usage: /add-dir <path>", o.render(&buf));
}

test "CommandOutcome: a reported mode is worded apart from a changed one (#1073)" {
    var buf: [64]u8 = undefined;
    const shown = CommandOutcome{ .kind = .noop, .ok = true, .data = .{ .mode = .accept_edits } };
    const changed = CommandOutcome{ .kind = .mode_changed, .ok = true, .data = .{ .mode = .accept_edits } };
    try testing.expectEqualStrings("permission mode: accept_edits", shown.render(&buf));
    try testing.expectEqualStrings("permission mode → accept_edits", changed.render(&buf));
}

test "U11: 无参动词带参 → err(不静默吞参执行)" {
    var svc = SessionService.init(undefined);
    const d = configOutcome(&svc, testing.allocator, session_intent.parse("/compact now"));
    try testing.expectEqual(CommandOutcome.Kind.err, d.kind);
    const d2 = configOutcome(&svc, testing.allocator, session_intent.parse("/retry please"));
    try testing.expectEqual(CommandOutcome.Kind.err, d2.kind);
}

test "SessionService: model 无参 → unhandled(列候选归 caller)" {
    var svc = SessionService.init(undefined);
    const o = svc.exec(testing.allocator, "model", "");
    try testing.expectEqual(CommandOutcome.Kind.unhandled, o.kind);
}

test "SessionService.setTheme: a known theme is saved in the state root's config.json, an empty root saves nothing, an unknown one is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const StateRoot = struct {
        path: []const u8,
        fn get(ctx: *anyopaque) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.path;
        }
    };
    var state: StateRoot = .{ .path = root };
    var config: commands.Commands = undefined;
    config.ctx = &state;
    config.state_root = StateRoot.get;
    var svc = SessionService.init(config);

    const saved = svc.setTheme("light");
    try testing.expectEqual(CommandOutcome.Kind.theme_changed, saved.kind);
    try testing.expect(saved.ok);
    try testing.expectEqual(theme_config.Variant.light, saved.data.theme.variant);
    try testing.expect(saved.data.theme.persisted);
    try testing.expectEqual(theme_config.Variant.light, theme_config.loadTheme(testing.allocator, root).?);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("theme → light", saved.render(&buf));

    state.path = "";
    const unsaved = svc.setTheme("mono");
    try testing.expectEqual(CommandOutcome.Kind.theme_changed, unsaved.kind);
    try testing.expect(!unsaved.data.theme.persisted);
    try testing.expectEqual(theme_config.Variant.light, theme_config.loadTheme(testing.allocator, root).?);

    const refused = svc.setTheme("rainbow");
    try testing.expectEqual(CommandOutcome.Kind.err, refused.kind);
    try testing.expectEqualStrings("unknown theme (try: auto, dark, light, mono)", refused.render(&buf));
}
