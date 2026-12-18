const std = @import("std");
const pfs = @import("platform").fs;
const platform_term = @import("platform").terminal;
const render_region = @import("render_region.zig");
const resize_wake = @import("resize_wake.zig");
const msg_queue = @import("../msg_queue.zig");
const history_mod = @import("../history.zig");
const user_echo = @import("../user_echo.zig");
const abort = @import("metacodes-base").util.abort;
const util_time = @import("metacodes-base").util.time;
const tool_card = @import("widget/tool_card.zig");
const theme_mod = @import("theme.zig");
const input = @import("../input.zig");
const copy_select = @import("copy_select.zig");
const transcript_viewer = @import("../transcript_viewer.zig");
const model_picker = @import("../model_picker.zig");
const paste_mod = @import("../paste.zig");
const term = @import("term.zig");
const ask_dialog = @import("dialog/ask_question.zig");
const perm_dialog = @import("dialog/permission.zig");
const sdk = @import("agentcore-sdk");
const terminal_title = @import("terminal_title.zig");

const RenderRegion = render_region.RenderRegion;
const Theme = theme_mod.Theme;
pub const PermissionChoice = perm_dialog.PermissionChoice;

pub const PickerAction = union(enum) {
    open,
    refresh,
    key: model_picker.Key,
    paste: []const u8,
};

pub const InputHost = struct {
    fd: c_int,
    allocator: std.mem.Allocator,
    cwd: ?[]const u8,
    ctx: *anyopaque,
    picker: *const fn (*anyopaque, *RenderRegion, PickerAction) ?[]const u8,
    persists: bool,
    permission_memory: @import("../../permission_choice.zig").Memory,
    fallback: InputControl,
};

const Keyboard = struct {
    fd: c_int,
    alloc: std.mem.Allocator,
    control: ?InputControl = null,
};

const ReplyPaste = union(enum) {
    picker: model_picker.PastedLine,
    draft: Draft,

    const Draft = struct {
        allocator: std.mem.Allocator,
        text: std.ArrayList(u8) = .empty,
    };

    fn add(self: *ReplyPaste, byte: u8) void {
        switch (self.*) {
            .picker => |*line| line.add(byte),
            .draft => |*draft| draft.text.append(draft.allocator, byte) catch {},
        }
    }

    fn deinit(self: *ReplyPaste) void {
        switch (self.*) {
            .picker => {},
            .draft => |*draft| draft.text.deinit(draft.allocator),
        }
    }
};

pub const InputControl = struct {
    ctx: *anyopaque,
    abort: *const fn (*anyopaque) void,
    background: *const fn (*anyopaque) void,
};

pub const KG_WAIT_VERB = "Starting TinyKG";

pub const TuiBackend = struct {
    region: *RenderRegion,
    verb_before_wait: ?[]const u8 = null,
    /// 工具卡渲染所需(renderStart/renderResult)。null → 卡渲染跳过(等价无 theme)。
    theme: ?*const Theme = null,
    alloc: ?std.mem.Allocator = null,
    /// 颜色括号(stream_begin/stream_done)+ retry 着色。
    colorize: bool = false,
    /// verbose:tool_start 前打 `[Tool: name]` 行(对齐旧 agent_loop:387)。
    verbose: bool = false,
    /// retry 提示是否显示(前台 agent_depth==0 才 true;门控见 .retry_notice)。
    show_retry: bool = false,
    continue_assistant: bool = false,
    discarded_segment: bool = false,
    queue: ?*msg_queue.MsgQueue = null,
    history: ?*history_mod.History = null,
    state_root: []const u8 = "",
    input_host: ?InputHost = null,

    // ── 生成期输入子系统(阶段 C:watcher 归属 backend)──────────────────────
    // 旧 loop.zig 硬编码的 stdinAbortWatcher 线程移到这里。TuiBackend owns 键盘输入:
    // 生成期边等边打字 / 回车入队(queue) / esc 中断(直戳 AbortSignal)/ 超时 tickSpinner。
    // AbortSignal 机制不变(SIGINT handler 仍直戳;stream.next 仍 throwIfAborted)。
    //
    // 阶段 D(定期激活归 UI 后端)由此**一并满足**:spinner tick 在 watcherMain 的 poll
    // 超时分支驱动(单线程 poll-timeout 模式,无需第二个 tick 线程——避免双线程争
    // RenderRegion 锁)。agent_loop 完全不管 tick。GUI/语音后端各自实现 startInput 时
    // 自决动画驱动(GUI=requestAnimationFrame,语音=无 tick),不依赖 stdin poll。
    keyboard: ?Keyboard = null,
    input_abort: ?*abort.AbortSignal = null,
    input_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    input_thread: ?std.Thread = null,
    /// 本轮已对在飞请求调过 provider.cancel(SIGINT 桥:handler 只能置原子标志,watcher 的
    /// 100ms tick 看到标志后代它 shutdown 连接;只做一次)。startInput 复位。
    cancel_sent: bool = false,

    /// 本轮 spinner 是否已喂工具(从 tool_start 自决喂第一个普通工具;clear_current_tool 重置)。
    /// agent_loop 不再预算"喂哪个工具"——backend 据 tool_card 分类自决,层泄漏修复。
    spinner_fed: bool = false,

    /// 生成期输入框里的草稿。归 backend(= 这一轮回复)所有,不归 watcher:权限/提问对话框会
    /// stopInput 再 startInput,换一个 watcher 线程,而回复(生成阶段)还在继续——草稿、光标和
    /// region 上它的投影都得跨过这次重启。首次 startInput 时建(接过 unsent_draft 里上一阶段没发出的
    /// 草稿),deinit 时交回 unsent_draft。
    /// 只由存活的 watcher 线程读写;stopInput 与 startInput 之间没有 watcher,主线程也不碰它。
    draft: ?input.LineEditor = null,
    unsent_draft: ?*?input.LineEditor = null,

    pub fn init(region: *RenderRegion) TuiBackend {
        return .{ .region = region };
    }

    pub fn finishToolRound(self: *TuiBackend) void {
        self.region.clearCurrentTool();
        self.spinner_fed = false;
    }

    pub fn beginStream(self: *TuiBackend) void {
        // 助手文本走 markdown 渲染路径(beginGenAssistant 重置状态 + 标记段首)。
        // markdown 渲染器自带颜色,故不再裹 colorize 绿色括号。
        if (self.continue_assistant) {
            self.continue_assistant = false;
        } else self.region.beginGenAssistant();
    }

    pub fn startTool(self: *TuiBackend, s: anytype) void {
        self.region.endGenThinking(util_time.nowMs());
        // backend 据 tool_card 分类自决渲染(层泄漏修复:agent_loop 无条件发,不碰 tool_card)。
        if (tool_card.usesDynamicCard(s.name)) {
            // WebSearch(progress 卡)+ 类A(Bash/Read/Grep/Glob,执行期动态卡):
            // 整张卡活在动态区。存 input 供动态卡第二行 `$ cmd` 预览。
            self.region.addToolCard(s.id, s.name, s.input, util_time.nowMs());
            // 类A 仍喂底部 spinner(卡 + spinner 并存,对齐 cc);WebSearch 不喂(沿用旧)。
            if (tool_card.usesLiveCard(s.name) and !self.spinner_fed) {
                self.region.setCurrentTool(s.name, util_time.nowMs());
                self.spinner_fed = true;
            }
        } else if (tool_card.showStartCard(s.name)) {
            if (self.verbose) {
                var buf: [256]u8 = undefined;
                const v = std.fmt.bufPrint(&buf, "\n\x1b[35m[Tool: {s}]\x1b[0m", .{s.name}) catch null;
                if (v) |line| self.region.writeGenText(line);
            }
            // 滚动历史起始卡(renderStart)。
            self.renderCardStart(s.name, s.input);
            // 本轮第一个普通工具喂底部 spinner(取代旧 agent_loop 预算的 set_current_tool)。
            if (!self.spinner_fed) {
                self.region.setCurrentTool(s.name, util_time.nowMs());
                self.spinner_fed = true;
            }
        }
        // showStartCard=false(AskUserQuestion/plan/Skill)→ 跳过(走专门 UI)。
    }

    pub fn finishTool(self: *TuiBackend, r: anytype) void {
        // P2.1:agent_loop 每工具只发一条真 content 的 tool_result,无需 content.len>0 去重。
        // backend 自决三分支:
        //  ① 类A(usesLiveCard):commit 动态卡进 scrollback(过去式标题)。
        //  ② WebSearch(hasProgressCard):完成只移除动态卡(结果走助手文本)。
        //  ③ 其余(类B 等):renderResult 写 scrollback(不变)。
        if (tool_card.usesLiveCard(r.name)) {
            self.commitToolCard(r);
        } else if (tool_card.hasProgressCard(r.name)) {
            self.region.clearToolCard(r.id);
        } else {
            self.renderCardResult(r);
        }
        // 工具完成走立即通道(#328):结果卡与收掉的动态卡当场一帧画出,不等合并窗口。
        self.region.flushGen();
    }

    pub fn noteAutoCompact(self: *TuiBackend, c: anytype) void {
        // Same split as writer_backend: recovery is not compaction and
        // must not read like it (2026-09-22: 75 rejections looked like
        // "frequent auto-compact").
        var buf: [320]u8 = undefined;
        const s = if (std.mem.startsWith(u8, c.cause, "context_window_exceeded"))
            std.fmt.bufPrint(
                &buf,
                "\x1b[33m[context-window recovery ({s}): dropped {d} oldest messages, kept {d}]\x1b[0m\n",
                .{ c.cause, c.dropped, c.kept },
            ) catch return
        else
            std.fmt.bufPrint(
                &buf,
                "\x1b[33m[auto-compacted {d} old messages, kept last {d}; cause={s}]\x1b[0m\n",
                .{ c.dropped, c.kept, c.cause },
            ) catch return;
        self.region.writeGenText(s);
    }

    pub fn noteContextWarning(self: *TuiBackend, w: anytype) void {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(
            &buf,
            "\x1b[33m[context warning: {d}/{d} tokens, auto-compact at {d}, blocking at {d}]\x1b[0m\n",
            .{ w.current_tokens, w.warning_threshold, w.auto_compact_threshold, w.blocking_limit },
        ) catch return;
        self.region.writeGenText(s);
    }

    pub fn noteRetry(self: *TuiBackend, r: anytype) void {
        // 门控对齐旧 RetryUi(agent_loop:312-314):仅前台显示;建连重试前 3 次隐藏,
        // 已出字的那段作废后的重发每次都提示。
        if (!self.show_retry) return;
        if (self.discarded_segment) {
            self.discarded_segment = false;
            self.writeDiscardedNotice(r.attempt, r.max, r.delay_ms);
            return;
        }
        if (r.attempt < 3) return;
        const secs = (r.delay_ms + 999) / 1000;
        var buf: [256]u8 = undefined;
        const s = if (self.colorize)
            std.fmt.bufPrint(&buf, "\x1b[2mRetrying in {d}s… (attempt {d}/{d})\x1b[0m\n", .{ secs, r.attempt, r.max }) catch return
        else
            std.fmt.bufPrint(&buf, "Retrying in {d}s… (attempt {d}/{d})\n", .{ secs, r.attempt, r.max }) catch return;
        self.region.writeGenText(s);
    }

    pub fn noteEnvironmentFault(self: *TuiBackend, f: anytype) void {
        // 环境故障:每次出现都明确告诉用户,不只靠一张红色工具卡;第 limit 次是本 run 的最后一次。
        var buf: [768]u8 = undefined;
        const detail = f.detail[0..@min(f.detail.len, 400)];
        const tail: []const u8 = if (f.count >= f.limit) " — stopping this run; fix the environment, then continue." else "";
        const s = if (self.colorize)
            std.fmt.bufPrint(&buf, "\x1b[33m⚠ environment fault {d}/{d} [{s} · {s}]: {s}{s}\x1b[0m\n", .{ f.count, f.limit, f.tool, f.code, detail, tail }) catch return
        else
            std.fmt.bufPrint(&buf, "environment fault {d}/{d} [{s} · {s}]: {s}{s}\n", .{ f.count, f.limit, f.tool, f.code, detail, tail }) catch return;
        self.region.writeGenText(s);
    }

    pub fn endSegment(self: *TuiBackend, e: anytype) void {
        self.continue_assistant = e.disposition == .continued;
        if (e.disposition == .discarded) self.discarded_segment = true;
    }

    pub fn endStream(self: *TuiBackend) void {
        self.region.endGenThinking(util_time.nowMs());
        // 结束助手文本行(幂等):半行补 \n,已在行首 no-op。
        // 旧版无条件 writeGenText("\n") 在文本已以 \n 结尾时多吐空行 → 多批次 tool 卡间冒空行。
        self.region.endScrollLine();
    }

    pub fn emitAbi(self: *TuiBackend, ev: *const sdk.CoreEvent) void {
        switch (ev.*) {
            .output_segment_begin => self.beginStream(),
            .text_chunk => |t| {
                self.region.endGenThinking(util_time.nowMs());
                self.region.writeGenAssistantText(t);
            },
            .thinking_chunk => |t| self.region.writeGenThinking(t, util_time.nowMs()),
            .tool_start => |s| self.startTool(s),
            .set_current_tool => |s| self.region.setCurrentTool(s.name, util_time.nowMs()),
            .clear_current_tool => self.finishToolRound(),
            .tool_progress => |p| self.region.setToolProgress(p.id, p.text),
            .tool_result => |r| self.finishTool(r),
            .auto_compact => |c| self.noteAutoCompact(c),
            .context_warning => |w| self.noteContextWarning(w),
            .retry_notice => |r| self.noteRetry(r),
            .environment_fault => |f| self.noteEnvironmentFault(f),
            .output_segment_end => |e| self.endSegment(e),
            .stream_done => self.endStream(),
            .run_state => |state| self.noteRunState(state),
            .progress, .usage, .file_changes, .thinking_discarded, .input_adopted, .model_error, .permission_provenance, .prompt_manifest, .goal_updated, .notification => {},
            .stream_begin, .ui_request_pending, .ui_request_resolved, .config_changed, .session_lifecycle, .agent_lifecycle, .tasks_changed, .teamwork_snapshot, .teamwork_event => {},
            .diag_turn_begin, .diag_turn_end, .diag_model_request, .diag_compact_request, .diag_compact_begin, .diag_compact_end, .diag_tool_stage, .diag_breaker_tripped, .diag_cache_break, .diag_continuation, .context_projection, .policy_decision, .diag_run_end => {},
        }
    }

    fn noteRunState(self: *TuiBackend, state: sdk.protocol.RunState) void {
        const waiting_on_graph = state.phase == .waiting and state.waiting_for == .knowledge_graph;
        if (waiting_on_graph and self.verb_before_wait == null) {
            self.verb_before_wait = self.region.setSpinnerVerb(KG_WAIT_VERB);
        } else if (!waiting_on_graph) {
            if (self.verb_before_wait) |previous| _ = self.region.setSpinnerVerb(previous);
            self.verb_before_wait = null;
        }
    }

    fn writeDiscardedNotice(self: *TuiBackend, attempt: u32, max: u32, delay_ms: u64) void {
        const secs = (delay_ms + 999) / 1000;
        var buf: [256]u8 = undefined;
        const line = if (self.colorize)
            std.fmt.bufPrint(&buf, "  \x1b[2m⎿  The reply above broke off and is discarded. Retrying in {d}s… (attempt {d}/{d})\x1b[0m\n", .{ secs, attempt, max }) catch return
        else
            std.fmt.bufPrint(&buf, "  ⎿  The reply above broke off and is discarded. Retrying in {d}s… (attempt {d}/{d})\n", .{ secs, attempt, max }) catch return;
        self.region.writeGenText(line);
    }

    /// 渲染起始卡到滚动历史(tool_card.renderStart)。需 theme+alloc;缺则跳过。
    fn renderCardStart(self: *TuiBackend, name: []const u8, input_json: []const u8) void {
        const th = self.theme orelse return;
        const a = self.alloc orelse return;
        const card = tool_card.renderStart(a, th.*, name, input_json) catch return;
        defer a.free(card);
        self.region.writeGenText(card); // 空串(hidden) → writeGenText no-op
    }

    /// 结果卡 RenderOpts(cols + verbose)。抽成 helper 便于回归测试:
    /// cols 必须来自 region(漏传=0 → diff 背景块不 padEnd → 右缘参差,非矩形)。
    fn cardResultOpts(self: *const TuiBackend) tool_card.RenderOpts {
        return .{
            .cols = self.region.cols,
            .verbose = self.verbose,
        };
    }

    /// 渲染结果卡到滚动历史(tool_card.renderResult)。需 theme+alloc;缺则跳过。
    fn renderCardResult(self: *TuiBackend, r: anytype) void {
        const th = self.theme orelse return;
        const a = self.alloc orelse return;
        const kind: tool_card.ResultKind = if (r.is_error) .err else .ok;
        const card = tool_card.renderResult(a, th.*, r.name, r.input, r.content, kind, r.elapsed_ms, self.cardResultOpts()) catch return;
        defer a.free(card);
        self.region.writeGenText(card); // 空串(hidden 成功结果) → writeGenText no-op
    }

    /// 类A 工具完成:把动态卡 commit 进 scrollback(过去式标题 + ⎿ 输入预览)。
    /// **先 clearToolCard 从动态区移除,再 writeGenText 写 scrollback**——writeGenText→emitToScroll
    /// 内部 erase→print→redraw,此时卡已不在动态区,故无残影/重影,无需新原子操作。
    fn commitToolCard(self: *TuiBackend, r: anytype) void {
        const th = self.theme orelse return;
        const a = self.alloc orelse return;
        const kind: tool_card.ResultKind = if (r.is_error) .err else .ok;
        const card = tool_card.renderLiveDone(a, th.*, r.name, r.input, r.content, kind, r.elapsed_ms, self.cardResultOpts()) catch return;
        defer a.free(card);
        self.region.clearToolCard(r.id); // 先移除动态卡
        self.region.writeGenText(card); // 再 commit 进 scrollback
    }

    pub fn showQueuedInput(self: *TuiBackend, text: []const u8) void {
        self.echoQueuedSubmission(text);
        if (self.history) |history| history.append(text) catch {};
    }

    pub fn expandQueuedInput(self: *const TuiBackend, allocator: std.mem.Allocator, text: []const u8) ?[]u8 {
        if (self.state_root.len == 0) return null;
        return paste_mod.expandPlaceholders(allocator, self.state_root, text) catch null;
    }

    fn echoQueuedSubmission(self: *TuiBackend, msg: []const u8) void {
        if (std.mem.trim(u8, msg, " \t\r\n").len == 0) return;
        const a = self.alloc orelse return;
        var out = std.ArrayList(u8).empty;
        defer out.deinit(a);
        const accent: []const u8 = if (self.theme) |th| th.accent else "";
        const reset: []const u8 = if (self.theme) |th| th.reset else "";
        user_echo.render(&out, a, accent, reset, self.region.cols, msg) catch return;
        self.region.writeGenText(out.items);
    }

    // ── 生成期输入子系统 ────────────────────────────────────────────────────

    pub fn startInput(self: *TuiBackend, control: ?InputControl) !void {
        const host = self.input_host orelse return;
        try self.startWatcher(.{ .fd = host.fd, .alloc = host.allocator, .control = control orelse host.fallback });
    }

    fn startWatcher(self: *TuiBackend, snap: Keyboard) !void {
        if (self.input_thread != null) return error.AlreadyListening;
        if (self.draft == null) self.draft = self.takeUnsentDraft() orelse input.LineEditor.init(snap.alloc);
        self.input_stop.store(false, .release);
        self.cancel_sent = false;
        self.keyboard = snap;
        self.input_thread = try @import("platform").thread.spawn(.full, watcherMain, .{ self, snap });
    }

    fn cancelInFlightIfAborted(self: *TuiBackend, control: InputControl) void {
        if (self.cancel_sent) return;
        const ab = self.input_abort orelse return;
        if (!ab.isAborted()) return;
        control.abort(control.ctx);
        self.cancel_sent = true;
    }

    pub fn stopInput(self: *TuiBackend) void {
        if (self.input_thread) |t| {
            self.input_stop.store(true, .release);
            t.join();
            self.input_thread = null;
        }
        self.keyboard = null;
    }

    pub fn hasDraft(self: *const TuiBackend) bool {
        return if (self.draft) |d| d.view().len > 0 else false;
    }

    /// 回复结束:停 watcher(若还在),草稿交回 unsent_draft(交不回就释放)。持有 backend 的一方
    /// defer 调它,任何出口都走得到。
    /// 出错返回时 defer 先跑这里、后离开生成阶段,所以释放前先撤掉 region 上的投影(持锁)。
    /// 投影是 region 自己的副本(gen_editor),不会读到释放的缓冲;撤掉它是让这之间画出的帧
    /// 不再显示一份已经没有回复接收的草稿。
    pub fn deinit(self: *TuiBackend) void {
        self.stopInput();
        if (self.draft) |draft| {
            self.region.setGenInput("", 0);
            self.handBackDraft(draft);
        }
        self.draft = null;
    }

    fn takeUnsentDraft(self: *TuiBackend) ?input.LineEditor {
        const slot = self.unsent_draft orelse return null;
        const draft = slot.*;
        slot.* = null;
        return draft;
    }

    fn handBackDraft(self: *TuiBackend, draft: input.LineEditor) void {
        var unsent = draft;
        const slot = self.unsent_draft orelse return unsent.deinit();
        if (unsent.view().len == 0 or slot.* != null) return unsent.deinit();
        slot.* = unsent;
    }

    fn takeTerminal(self: *TuiBackend, cwd: ?[]const u8) ?Keyboard {
        const snap = self.keyboard orelse return null;
        if (!term.isatty(snap.fd)) return null;
        terminal_title.setPhase(cwd, .action_required);
        self.stopInput();
        self.region.enterExclusiveOverlay(.main);
        return snap;
    }

    fn releaseTerminal(self: *TuiBackend, snap: Keyboard, cwd: ?[]const u8) void {
        self.startWatcher(snap) catch {};
        self.region.exitExclusiveOverlay();
        terminal_title.setPhase(cwd, .working);
    }

    pub fn askPermission(self: *TuiBackend, tool: []const u8, args: []const u8, hard: bool, reason: ?[]const u8) PermissionChoice {
        const host = self.input_host orelse return .deny_once;
        const choice = prompt: {
            const snap = self.takeTerminal(host.cwd) orelse return .deny_once;
            defer self.releaseTerminal(snap, host.cwd);
            const th = if (self.theme) |t| t.* else theme_mod.dark;
            break :prompt perm_dialog.promptLoop(snap.alloc, th, snap.fd, 2, tool, args, hard, host.persists, perm_dialog.reasonText(reason)) orelse .deny_once;
        };
        host.permission_memory.remember(host.permission_memory.ctx, tool, choice);
        return choice;
    }

    pub fn askQuestionsAbi(self: *TuiBackend, arena: std.mem.Allocator, questions: []const sdk.protocol.AskQuestion) ![]const sdk.protocol.Answer {
        const host = self.input_host orelse return error.NotATty;
        const snap = self.takeTerminal(host.cwd) orelse return error.NotATty;
        defer self.releaseTerminal(snap, host.cwd);
        const th = if (self.theme) |t| t.* else theme_mod.dark;
        var answers: std.ArrayList(sdk.protocol.Answer) = .empty;
        try ask_dialog.runAnswers(arena, th, snap.fd, questions, &answers, self.region.cols);
        return try answers.toOwnedSlice(arena);
    }

    fn watcherMain(self: *TuiBackend, snap: Keyboard) void {
        const host = self.input_host orelse return;
        const control = snap.control orelse return;
        const fd = snap.fd;
        var parser = input.KeyParser{}; // 本线程独占,不持锁
        // 草稿归 backend:对话框之后重启的 watcher 接着用同一个 editor(startInput 已建好)。
        const editor = &self.draft.?;
        // 重启后先把草稿重新交给 region:对话框期间没人动它,框里应该照旧是这份草稿和光标。
        self.region.setGenInput(editor.view(), editor.cursor);
        var dead_reads: u32 = 0; // 连续"poll 可读却读不到字节"计数(终端 hangup 检测)
        var paste: ?ReplyPaste = null;
        defer if (paste) |*open| open.deinit();

        while (!self.input_stop.load(.acquire)) {
            _ = input.reconcileAfterResume(fd);
            _ = input.adoptLateKeyboardAnswer(fd);
            _ = self.region.takeCursorReportTimeout();
            // ESC 待决时用短超时(40ms)→ 孤立 ESC 快速兑现为中断;否则常规 100ms tick。
            if (!parser.pendingEsc() and paste == null) self.region.markInputTaken();
            const timeout_ms: i32 = if (parser.pendingEsc()) 40 else self.region.resizeWaitMs(100);
            const rc: i32 = switch (resize_wake.wait(fd, timeout_ms)) {
                .resized => {
                    _ = resize_wake.take();
                    self.region.followResize();
                    continue;
                },
                .input => 1,
                .timeout => 0,
                .interrupted => -1,
            };
            // 一个周期没有输入 = 输入静默过:此后的 Ctrl+O 不再算上一串的连发(Ctrl+O 去抖)。
            if (rc == 0) self.region.noteInputIdle();
            if (rc <= 0) {
                // 超时:孤立 ESC 兑现 → 处理(可能中断);否则推进 spinner。
                if (parser.flushEsc()) |k| {
                    self.routeKey(snap, k, parser.pasting(), editor, &paste);
                    // Alt+] 兑现成 ESC 后,']'(和其后的数字)在 pending 里。
                    while (parser.drain()) |k2| self.routeKey(snap, k2, parser.pasting(), editor, &paste);
                } else {
                    // Ctrl+C 走 SIGINT handler,只能置原子标志;标志只在流事件之间被检查,
                    // 卡在 readv 里的读醒不了。这里代它 shutdown 在飞连接(一次)。
                    self.cancelInFlightIfAborted(control);
                    if (self.region.pickerOpen()) _ = host.picker(host.ctx, self.region, .refresh);
                    self.region.tickSpinner();
                }
                continue;
            }

            var b: [1]u8 = undefined;
            const n = platform_term.readInput(fd, &b); // console 宽读统一入口(review-2 F4)
            if (n <= 0) {
                if (n < 0 and input.retryInterruptedRead(fd)) continue;
                // poll 报可读却无字节:stdin EOF(pty master 已关,n==0)或死终端读错误
                // (Linux EIO,n<0)。continue 会让 poll 立即再报可读 → 忙转:终端已死,
                // 进程整核空转且 agent 继续烧 turn(SIGHUP 被忽略的环境——nohup/CI 驱动
                // ——离线 tty 套件必现挂死)。偶发 EINTR 同落 n<0,故用连续计数区分:
                // 活终端不会持续"可读零字节"。达阈值视作 hangup:等价 esc 中断当前推理
                // (abort + 停全部 agent job)并退出 watcher;主线程收尾后回主输入循环,
                // 读 stdin 同见 EOF → 走既有 Ctrl+D 退出路径。
                dead_reads += 1;
                if (dead_reads >= 8) {
                    self.interruptCurrentRun(control);
                    return;
                }
                continue;
            }
            dead_reads = 0;

            const key = (if (self.region.overlayTakesKeys()) parser.feedRead(fd, b[0]) else parser.feedEditorRead(fd, b[0])) orelse continue; // 多字节(UTF-8/CSI)攒够再出 Key
            self.routeKey(snap, key, parser.pasting(), editor, &paste);
            // ESC + 普通字符:feed 吐 .esc 后第二个键在 pending,排空(否则字符被吞)。
            while (parser.drain()) |k2| self.routeKey(snap, k2, parser.pasting(), editor, &paste);
        }
    }

    fn routeKey(self: *TuiBackend, snap: Keyboard, key: input.Key, from_paste: bool, ed: *input.LineEditor, paste: *?ReplyPaste) void {
        if (key == .cursor_position and self.region.takeCursorReport(key.cursor_position.row)) return;
        if (paste.*) |*open| {
            if (key != .paste_end) {
                if (input.pastedByte(key)) |byte| open.add(byte);
                return;
            }
            var pasted = open.*;
            paste.* = null;
            defer pasted.deinit();
            switch (pasted) {
                .picker => |*line| self.pasteIntoPicker(line.text()),
                .draft => |*draft| self.pasteIntoDraft(draft.allocator, ed, draft.text.items),
            }
            return;
        }
        if (copy_select.handle(snap.alloc, self.region, key) != .not_mine) return;
        if (key == .paste_begin) {
            if (self.region.pickerOpen()) {
                paste.* = .{ .picker = .{} };
            } else {
                paste.* = .{ .draft = .{ .allocator = snap.alloc } };
            }
            return;
        }
        self.handleKey(snap, key, from_paste, ed);
    }

    fn pasteIntoPicker(self: *TuiBackend, text: []const u8) void {
        const host = self.input_host orelse return;
        if (!self.region.pickerOpen()) return;
        _ = host.picker(host.ctx, self.region, .{ .paste = text });
        self.region.redrawGen();
    }

    fn pasteIntoDraft(self: *TuiBackend, allocator: std.mem.Allocator, ed: *input.LineEditor, text: []const u8) void {
        paste_mod.insert(ed, allocator, self.state_root, text) catch return;
        self.region.setGenInput(ed.view(), ed.cursor);
        self.region.requestGenRedraw();
    }

    /// 中断当前推理(Esc / 原始字节 Ctrl+C 共用):置 abort + 真的 shutdown 在飞连接 + 停 agent job。
    fn interruptCurrentRun(self: *TuiBackend, control: InputControl) void {
        if (self.input_abort) |ab| ab.abort(.user_ctrl_c);
        control.abort(control.ctx);
        self.cancel_sent = true;
        self.region.cancelRunningAgents();
    }

    /// 处理一个已解析出的 Key(feed 出的 or flushEsc 出的孤立 ESC)。
    ///
    /// 统一分流:所有键先走 applyGenKey→dispatch(复用输入期 `?`/help/Ctrl+O/transcript 滚动
    /// 全部语义)。watcher 据返回 Effect:
    ///   · action != .pass_to_editor → dispatch 已消费(开关 help/overlay/滚动),内部已重画,不动 editor;
    ///   · action == .pass_to_editor → dispatch 未消费,按键类型决定生成期独有语义:
    ///       - enter   → 行尾 `\` 时续行(同输入期),否则入待发送队列 + clear(dispatch 无"入队"概念,
    ///                   故落 pass_to_editor 由此接);
    ///       - esc     → 无弹层,中断推理(入队已打的字 + abort);
    ///       - 其余     → 普通编辑键喂 LineEditor(含 Shift+Enter:插换行,同输入期,#456)。
    /// 关键:enter/esc 也经 dispatch 先过一遍 → overlay/help 开着时它们被 dispatch 路由消费
    /// (transcript 期 enter 被 dispatchTranscriptKey 忽略,不会误入队;help 期 esc 只关 help)。
    /// esc 优先级:overlay 开→关 overlay;help 开→关 help;都关→中断(先关弹层再中断)。
    fn handleKey(self: *TuiBackend, snap: Keyboard, key: input.Key, pasted: bool, ed: *input.LineEditor) void {
        const host = self.input_host orelse return;
        const control = snap.control orelse return;
        const eff = self.region.applyGenKey(key, pasted, ed.view(), ed.cursor);

        // dispatch 上抛的全局 LoopAction:生成期能执行的(两期共享:cycle_perm_mode/redraw_screen/
        // kill_background)在此处理,IO 体属生成期调用方。dispatch 已 gate 掉生成期无意义的键
        // (history/complete/reverse_search/external_edit → action=.none,不会到这)。
        switch (eff.action) {
            .pass_to_editor => {}, // 落下面 key switch(生成期编辑/入队/中断)
            .cycle_perm_mode => {
                self.region.cyclePermissionMode();
                self.region.redrawGen();
                return;
            },
            .suspend_process => {
                if (@import("builtin").os.tag == .windows) return;
                self.region.enterExclusiveOverlay(.main);
                input.stopSelf();
                _ = input.reconcileAfterResume(snap.fd);
                self.region.exitExclusiveOverlay();
                return;
            },
            .redraw_screen => {
                self.region.resetScreen(); // draws the region again in the same frame
                return;
            },
            .kill_background => {
                _ = self.region.killBackground();
                self.region.redrawGen();
                return;
            },
            .background_main => {
                control.background(control.ctx);
                return;
            },
            .open_model_picker => {
                // 生成期也能开(要求:picker 在流式回复期间可用)。不碰 alt-screen:
                // picker 画在固定区内,回复继续往 scrollback 走;改动只影响下一轮。
                // picker 的写者是本线程;agent 线程的帧、合并窗口的定时线程同时在读它。
                // picker_host 只在内存修改时持 region 锁(Guard),IO 在锁外(§9.2「picker」)。
                _ = host.picker(host.ctx, self.region, .open);
                self.region.redrawGen();
                return;
            },
            .picker_key => {
                if (host.picker(host.ctx, self.region, .{ .key = eff.picker_key })) |notice| {
                    self.region.writeGenText(notice);
                    self.region.writeGenText("\n");
                }
                self.region.redrawGen();
                return;
            },
            .open_transcript => {
                // Ctrl+O 去抖:按住("不断 Ctrl+O")的 auto-repeat 连发会高频 toggle alt-screen,
                // 真终端(Warp)跟不上 → footer 多行堆叠 + 退出后框不幂等。抑制紧随的 reopen,
                // 使按住一次只产生一对 open/close(单次 toggle 干净路径)。见 RenderRegion.noteCtrloAndShouldSuppressReopen。
                if (self.region.noteCtrloAndShouldSuppressReopen()) return;
                // 生成期 Ctrl+O → 全屏 transcript viewer(alt-screen,2026-06-13 根治多 agent"显两份")。
                // enterExclusiveOverlay 持渲染锁(emit 线程阻塞在锁上、不抢 stdout);viewer 自己进/出
                // alt-screen 独立缓冲(ESC[?1049h/l)全屏画 transcript,退出由终端**自动恢复主缓冲**;
                // exitExclusiveOverlay 锁内 drawGenRegion 在恢复后的主缓冲上从锚定行重画固定区 + 释放锁。
                const a = snap.alloc;
                const sz = term.getSize(snap.fd);
                const rows: usize = if (sz) |s| s.rows else 24;
                const th = if (self.theme) |t| t.* else theme_mod.dark;
                self.region.enterExclusiveOverlay(.alternate);
                if (self.region.transcriptLines(a, th)) |lines| transcript_viewer.runLines(snap.fd, a, lines, rows, th) catch {};
                self.region.noteOverlayClosed();
                self.region.exitExclusiveOverlay();
                return;
            },
            // 其余(none/help/overlay/滚动/生成期被吞的键)→ dispatch/applyGenKey 已消费,不动 editor。
            else => return,
        }

        // 走到这:dispatch 未消费该键(pass_to_editor,无弹层激活)。按键类型决定生成期语义。
        switch (key) {
            // 只有 Enter 入队,行尾是 `\` 时和输入期一样续行(LineEditor.handle)。Shift+Enter(CSI-u
            // 13;2u、Ctrl+Enter、同批到达的 ESC CR、Windows 带 Shift 的 Enter 记录)落到 else,由 LineEditor 插换行,
            // 和输入期一样(#456)。
            .enter => {
                if ((ed.handle(.enter) catch return) != .commit) {
                    self.region.setGenInput(ed.view(), ed.cursor);
                    self.region.requestGenRedraw();
                    return;
                }
                // 回车 → 入待发送队列(非空才入)+ clear。不立即发。
                const v = ed.view();
                const trimmed = std.mem.trim(u8, v, " \t\r\n");
                if (trimmed.len > 0) {
                    if (self.queue) |qq| _ = qq.push(v);
                }
                ed.clear();
                self.region.setGenInput(ed.view(), ed.cursor);
                self.region.redrawGen();
                return;
            },
            .esc => {
                self.interruptCurrentRun(control);
                const v = ed.view();
                const trimmed = std.mem.trim(u8, v, " \t\r\n");
                if (trimmed.len > 0) {
                    if (self.queue) |qq| _ = qq.push(v);
                }
                ed.clear();
                // 中断走立即通道(#328):合并窗口里还在等的文本与清空的输入框当场画出,不排在窗口后。
                self.region.setGenInput(ed.view(), ed.cursor);
                self.region.flushGen();
                return;
            },
            .ctrl_c => {
                ed.clear();
                self.interruptCurrentRun(control);
                self.region.setGenInput(ed.view(), ed.cursor);
                self.region.flushGen();
                return;
            },
            else => {
                // 普通编辑键 → 喂 LineEditor,重画生成区输入框。普通通道:连打/粘贴/按住键在一个
                // 窗口内只画一帧(以前每个键一帧)。
                _ = ed.handle(key) catch {};
                self.region.setGenInput(ed.view(), ed.cursor);
                self.region.requestGenRedraw();
            },
        }
    }
};

test {
    std.testing.refAllDecls(@This());
    // 显式收录子模块 test(refAllDecls 非递归):ask_question dialog 的 render/joinChecked 单测。
    _ = ask_dialog;
}

test "tool_result(Edit): renderCardResult 用 region.cols(回归:diff 矩形填充)" {
    // 回归:renderCardResult 曾用 `.{}`(cols=0),appendDiffLine 跳过行尾填充 → 背景块
    // 右缘参差(非矩形)。修复后 opts.cols 取自 region.cols → diff 行 padEnd 到列宽成矩形。
    const a = std.testing.allocator;
    // RenderRegion 写 fd=2(std.debug.print),无法经 fd 捕获;故验"opts 携带 region.cols"
    // 这一接线点(真正的 bug 在此),叠加 tool_card 已有的"cols→padEnd 矩形"单测,端到端闭合。
    var region = RenderRegion.init(a, 2, theme_mod.monochrome, .none);
    defer region.deinit();
    region.cols = 123; // 哨兵宽
    var backend = TuiBackend.init(&region);
    backend.verbose = true;

    const opts = backend.cardResultOpts();
    try std.testing.expectEqual(@as(u16, 123), opts.cols); // cols 必须从 region 流入(非 0)
    try std.testing.expectEqual(true, opts.verbose);
}

test "a paste during a reply reaches an open picker as one event: no key of it, a line break included, is fed on its own (#650)" {
    const a = std.testing.allocator;
    var region = RenderRegion.init(a, 2, theme_mod.monochrome, .none);
    defer region.deinit();
    region.beginInput(.builtin);
    var backend = TuiBackend.init(&region);
    var editor = input.LineEditor.init(a);
    defer editor.deinit();
    try editor.setLine("queued draft");
    const snap: Keyboard = .{ .fd = 0, .alloc = a };
    var paste: ?ReplyPaste = null;
    defer if (paste) |*open| open.deinit();

    region.ui.interaction().?.picker_open = true;
    backend.routeKey(snap, .paste_begin, false, &editor, &paste);
    try std.testing.expect(paste != null and paste.? == .picker);
    for ("zai") |byte| backend.routeKey(snap, .{ .char = byte }, false, &editor, &paste);
    backend.routeKey(snap, .enter, false, &editor, &paste);
    backend.routeKey(snap, .{ .char = 'x' }, false, &editor, &paste);
    try std.testing.expectEqualStrings("zai", paste.?.picker.text());
    try std.testing.expect(paste.?.picker.ended);
    backend.routeKey(snap, .paste_end, false, &editor, &paste);
    try std.testing.expect(paste == null);
    try std.testing.expectEqualStrings("queued draft", editor.view());

    region.ui.interaction().?.picker_open = false;
    backend.routeKey(snap, .paste_begin, false, &editor, &paste);
    try std.testing.expect(paste != null and paste.? == .draft);
}

test "a paste during a reply with no picker open goes into the draft whole, its line breaks kept (#755)" {
    const a = std.testing.allocator;
    var region = RenderRegion.init(a, 2, theme_mod.monochrome, .none);
    defer region.deinit();
    region.beginInput(.builtin);
    var backend = TuiBackend.init(&region);
    var editor = input.LineEditor.init(a);
    defer editor.deinit();
    try editor.setLine("draft: ");
    const snap: Keyboard = .{ .fd = 0, .alloc = a };
    var paste: ?ReplyPaste = null;
    defer if (paste) |*open| open.deinit();

    backend.routeKey(snap, .paste_begin, false, &editor, &paste);
    for ("one") |byte| backend.routeKey(snap, .{ .char = byte }, false, &editor, &paste);
    backend.routeKey(snap, .enter, false, &editor, &paste);
    for ("two") |byte| backend.routeKey(snap, .{ .char = byte }, false, &editor, &paste);
    try std.testing.expectEqualStrings("draft: ", editor.view());
    backend.routeKey(snap, .paste_end, false, &editor, &paste);
    try std.testing.expect(paste == null);
    try std.testing.expectEqualStrings("draft: one\ntwo", editor.view());
    try std.testing.expectEqual(editor.view().len, editor.cursor);
}

test "a long paste during a reply is held as a placeholder, and the queued message reaches the model whole (#755)" {
    const a = std.testing.allocator;
    const test_fs = @import("metacodes-base").util.fs.testing;
    var root_buf: [512]u8 = undefined;
    const state_root = test_fs.perPidDir(&root_buf, "cc-zig-reply-paste-root");
    _ = pfs.mkdir(state_root.ptr, 0o700);
    defer test_fs.rmrfBestEffort(state_root);
    var region = RenderRegion.init(a, 2, theme_mod.monochrome, .none);
    defer region.deinit();
    region.beginInput(.builtin);
    var queue = msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var history = history_mod.History.init(a);
    defer history.deinit();
    var backend = TuiBackend.init(&region);
    backend.state_root = state_root;
    backend.queue = &queue;
    backend.history = &history;
    var editor = input.LineEditor.init(a);
    defer editor.deinit();
    const snap: Keyboard = .{ .fd = 0, .alloc = a };
    var paste: ?ReplyPaste = null;
    defer if (paste) |*open| open.deinit();

    const text = "l1\nl2\nl3\nl4\nl5";
    backend.routeKey(snap, .paste_begin, false, &editor, &paste);
    for (text) |byte| backend.routeKey(snap, if (byte == '\n') .enter else .{ .char = byte }, false, &editor, &paste);
    backend.routeKey(snap, .paste_end, false, &editor, &paste);
    try std.testing.expect(std.mem.startsWith(u8, editor.view(), "[Pasted text #"));
    try std.testing.expect(std.mem.endsWith(u8, editor.view(), " +4 lines]"));

    try std.testing.expect(queue.push(editor.view()));
    const msg = queue.popPrompt(null) orelse return error.TestUnexpectedResult;
    defer a.free(msg);
    const expanded = backend.expandQueuedInput(a, msg) orelse return error.TestUnexpectedResult;
    defer a.free(expanded);
    try std.testing.expectEqualStrings(text, expanded);
    backend.showQueuedInput(msg);
    const kept = (try history.prev("")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(editor.view(), kept);
}

test "the end of a reply hands an unsent draft and its cursor on, the next phase takes it, and an empty one is freed (#756)" {
    const a = std.testing.allocator;
    var region = RenderRegion.init(a, 2, theme_mod.monochrome, .none);
    defer region.deinit();
    _ = @import("ui.zig").dispatch(&region.ui, .{ .phase_change = .{ .generating = .{} } });
    var unsent: ?input.LineEditor = null;
    defer if (unsent) |*draft| draft.deinit();

    var reply = TuiBackend.init(&region);
    reply.unsent_draft = &unsent;
    reply.draft = input.LineEditor.init(a);
    try reply.draft.?.setLine("keep me");
    reply.draft.?.cursor = 4;
    region.setGenInput(reply.draft.?.view(), reply.draft.?.cursor);
    reply.deinit();
    try std.testing.expect(reply.draft == null);
    try std.testing.expectEqualStrings("", region.ui.phase.generating.interaction.editor.view);
    try std.testing.expectEqualStrings("keep me", unsent.?.view());
    try std.testing.expectEqual(@as(usize, 4), unsent.?.cursor);

    var next = TuiBackend.init(&region);
    next.unsent_draft = &unsent;
    next.draft = next.takeUnsentDraft();
    try std.testing.expect(unsent == null);
    try std.testing.expectEqualStrings("keep me", next.draft.?.view());
    next.draft.?.clear();
    next.deinit();
    try std.testing.expect(unsent == null);
}
