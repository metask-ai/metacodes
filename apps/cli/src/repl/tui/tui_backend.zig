//! TuiBackend:把 UiBackend vtable 接到现有 RenderRegion。
//!
//! 阶段 B 定位:agent_loop 只发语义 CoreEvent,**所有表达(ANSI 颜色 + 工具卡渲染)
//! 在此 backend 完成**。TuiBackend 持 theme+alloc,emit(.tool_start/.tool_result) 内部
//! 调 tool_card.renderStart/renderResult 渲染到 scrollback;颜色括号由 stream_begin/
//! stream_done 决定。字节序与旧 agent_loop 直 print 逐字节一致(pty 测试守)。
//!
//! emit 映射(CoreEvent → RenderRegion/tool_card):
//!   .stream_begin       → colorize ? writeGenText("\x1b[32m")
//!   .text_chunk         → region.writeGenText(纯文本)
//!   .tool_start{card=t} → region.addToolCard(WebSearch 进度卡)
//!   .tool_start{card=f} → [verbose] + tool_card.renderStart → writeGenText
//!   .set_current_tool   → region.setCurrentTool(spinner 喂)
//!   .tool_progress      → region.setToolProgress
//!   .clear_current_tool → region.clearCurrentTool
//!   .tool_result{card=t}→ region.clearToolCard
//!   .tool_result{card=f}→ tool_card.renderResult → writeGenText
//!   .usage              → 累加进 usage_acc(主路径置 null,走 usage_sink)
//!   .auto_compact       → writeGenText(格式化提示行)
//!   .retry_notice       → [门控] writeGenText("Retrying in Ns…")
//!   .stream_done        → writeGenText(colorize ? "\x1b[0m\n" : "\n")
//!
//! poll 映射(UiEvent ← MsgQueue/AbortSignal):
//!   AbortSignal.isAborted() → .interrupt(reason)
//!   MsgQueue.popFront()     → .queue_message(所有权转移给 poll 调用方,须 free)
//! 优先返回 interrupt(打断比入队紧急)。
//!
//! emit 同步消费 borrow slice:RenderRegion 方法内部立即拷进定长卡/写 scrollback;
//! 卡渲染用 alloc(堆),渲染完即 free,TuiBackend 不持有跨调用。

const std = @import("std");
const pfs = @import("platform").fs;
const sync = @import("platform").sync;
const platform_term = @import("platform").terminal;
const render_region = @import("render_region.zig");
const resize_wake = @import("resize_wake.zig");
const ui_backend = @import("metacodes-internal").core.protocol.ui_backend;
const ui_event = @import("metacodes-internal").core.protocol.ui_event;
const msg_queue = @import("../msg_queue.zig");
const history_mod = @import("../history.zig");
const user_echo = @import("../user_echo.zig");
const session_intent = @import("../../session_intent.zig");
const abort = @import("metacodes-base").util.abort;
const util_time = @import("metacodes-base").util.time;
const api_stream = @import("metacodes-internal").api.stream;
const tool_card = @import("widget/tool_card.zig");
const theme_mod = @import("theme.zig");
const input = @import("../input.zig");
const copy_select = @import("copy_select.zig");
const app_mod = @import("metacodes-runner").app_root;
const transcript_viewer = @import("../transcript_viewer.zig");
const picker_host = @import("../picker_host.zig");
const model_picker = @import("metacodes-runner").model_picker;
const paste_mod = @import("../paste.zig");
const term = @import("term.zig");
const ask_dialog = @import("dialog/ask_question.zig");
const perm_dialog = @import("dialog/permission.zig");
const ui_request = @import("metacodes-internal").core.protocol.ui_request;
const sdk = @import("agentcore-sdk");
const hard_to_undo = @import("metacodes-internal").permission.hard_to_undo;
const terminal_title = @import("terminal_title.zig");

const RenderRegion = render_region.RenderRegion;
const Theme = theme_mod.Theme;
const CoreEvent = ui_event.CoreEvent;
const UiEvent = ui_event.UiEvent;
const UiBackend = ui_backend.UiBackend;
const SessionId = ui_backend.SessionId;

/// watcher 线程注入态(fd/app/alloc)的持锁聚合。**严格 leaf lock**:
/// - mutex 只罩这三个标量字段的读写,临界区内**绝不**调任何会阻塞/IO/取 RenderRegion 锁的函数;
/// - mutex **绝不**跨 poll/read/handleKey/tickSpinner/enterExclusiveOverlay/viewer/join 持有;
/// - 与 RenderRegion 锁(R)永不嵌套(I 先取先放,再单独取 R)→ 无锁序倒置、无死锁。
/// 读者(watcher / 主线程接管前)统一 `snapshot()` 拷出栈局部后立即放锁,后续全用局部(对齐 L1
/// "syscall 参数先快照")。详见 TuiBackend.input_ctx 字段上的并发不变量 + 半截真相注释。
const InputCtx = struct {
    mutex: sync.Mutex = .{},
    fd: c_int = 0,
    app: ?*app_mod.App = null,
    alloc: ?std.mem.Allocator = null,

    const Snapshot = struct { fd: c_int, app: ?*app_mod.App, alloc: ?std.mem.Allocator };

    /// 持锁拷出三字段到栈,立即放锁返回。leaf-lock:调用方拿到 Snapshot 后才做 IO/取 R 锁。
    fn snapshot(self: *InputCtx) Snapshot {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        return .{ .fd = self.fd, .app = self.app, .alloc = self.alloc };
    }

    /// 持锁写三字段(startInput 注入)。
    fn set(self: *InputCtx, fd: c_int, app: *app_mod.App, alloc: std.mem.Allocator) void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        self.fd = fd;
        self.app = app;
        self.alloc = alloc;
    }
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
    /// usage 累加目标(L1:usage 走 CoreEvent.usage 总线;TuiBackend 累加进 app.usage)。
    /// 指向 &app.usage(core UsageTotals)。null = 不累加(测试/无 App)。
    usage_acc: ?*@import("metacodes-internal").core.usage.UsageTotals = null,
    /// poll 输入源(可选)。
    queue: ?*msg_queue.MsgQueue = null,
    /// 生成期被 agent_loop 取走的消息也要进 readline 历史(与 REPL 在两个 Run 之间消费队列时
    /// `history.append` 对齐)。loop.zig 注入;与 poll 同在 driver 线程,无并发。
    history: ?*history_mod.History = null,
    abort_signal: ?*const abort.AbortSignal = null,
    state_root: []const u8 = "",
    run_control: ?InputControl = null,

    // ── 生成期输入子系统(阶段 C:watcher 归属 backend)──────────────────────
    // 旧 loop.zig 硬编码的 stdinAbortWatcher 线程移到这里。TuiBackend owns 键盘输入:
    // 生成期边等边打字 / 回车入队(queue) / esc 中断(直戳 AbortSignal)/ 超时 tickSpinner。
    // AbortSignal 机制不变(SIGINT handler 仍直戳;stream.next 仍 throwIfAborted)。
    //
    // 阶段 D(定期激活归 UI 后端)由此**一并满足**:spinner tick 在 watcherMain 的 poll
    // 超时分支驱动(单线程 poll-timeout 模式,无需第二个 tick 线程——避免双线程争
    // RenderRegion 锁)。agent_loop 完全不管 tick。GUI/语音后端各自实现 startInput 时
    // 自决动画驱动(GUI=requestAnimationFrame,语音=无 tick),不依赖 stdin poll。
    /// 输入线程的 fd / app / allocator(startInput 注入)。收进 InputCtx 持锁访问。
    ///
    /// **并发不变量(当前)**:三字段仅 `startInput` 写,而 `startInput` 仅在 watcher 不存活时调
    /// (初始 / `stopInput` join 之后)→ watcher 存活期 lifetime-immutable,初值经 spawn 的 release
    /// happens-before 对 watcher 可见。今天**无 live data race**。
    ///
    /// `input_ctx.mutex`(I 锁)罩这三字段的读写。今天它真正消除的并发读是**主线程接管前的读**
    /// (`withTerminalTakeover`/`handleUiRequest` 在 `stopInput` 之前 snapshot,此刻 watcher 仍存活
    /// →真并发);watcher 侧入口 snapshot 一次后字段对它 immutable(见 watcherMain),I 锁对 watcher
    /// 而言与 spawn release 等效,取之仅为统一纪律。
    ///
    /// **⚠ 半截真相(多 session 落地前必读)**:I 锁只能保护**指针发布**(谁读到的是完整、最新的 `app`
    /// 指针)。它**不保护指针指向的 App 的 lifetime**——若未来某线程在 watcher 存活期把 `app` 换走 /
    /// 析构旧 App,watcher 仍在 `tickSpinner(app)` / `app.conversation` 解引用旧 App = use-after-free,
    /// 这把锁救不了。且 watcher 现在入口只 snapshot 一次,mid-life swap 它根本看不见(这是有意的:swap 的
    /// lifetime 半边没解,看见反而危险)。真正安全的 app-swap 必须保证"旧 App 活过所有在飞 watcher 解引用"
    /// (refcount,或 stop-swap-restart——后者正是 stopInput/startInput 已提供的)。多 session 真做 swap
    /// 时,连 lifetime 带 publication + 是否每轮重读一并设计,别只看这把锁。
    input_ctx: InputCtx = .{},
    /// 写入端的 AbortSignal(watcher esc 调 .abort)。与只读的 abort_signal 同一对象。
    input_abort: ?*abort.AbortSignal = null,
    /// 线程停止标志 + 句柄。**故意留在 InputCtx 外**:input_stop 是 watcher 循环条件(不能为读它而取
    /// I 锁,会无谓扩大临界区);input_thread 仅主线程 start 写 / stop 读清(无 watcher 读)。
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

    /// 包成 vtable。返回值持有 *TuiBackend——self 必须比 backend 活得久。
    pub fn backend(self: *TuiBackend) UiBackend {
        return .{
            .ctx = @ptrCast(self),
            .emit = emitThunk,
            .poll = pollThunk,
        };
    }

    // TuiBackend 是 N=1(单全屏终端),忽略 session——所有事件都归这一个会话视图。
    // GUI 多视图 backend 才需按 session 分流(M6+)。
    fn emitThunk(ctx: *anyopaque, _: SessionId, ev: CoreEvent) void {
        const self: *TuiBackend = @ptrCast(@alignCast(ctx));
        self.emitImpl(ev);
    }

    fn pollThunk(ctx: *anyopaque, _: SessionId) ?UiEvent {
        const self: *TuiBackend = @ptrCast(@alignCast(ctx));
        return self.pollImpl();
    }

    fn emitImpl(self: *TuiBackend, ev: CoreEvent) void {
        switch (ev) {
            .stream_begin => self.beginStream(),
            .text_chunk => |t| {
                self.region.endGenThinking(util_time.nowMs());
                self.region.writeGenAssistantText(t);
            },
            .thinking_chunk => |t| self.region.writeGenThinking(t, util_time.nowMs()),
            .tool_start => |s| self.startTool(s),
            .set_current_tool => |s| self.region.setCurrentTool(s.name, util_time.nowMs()),
            .tool_progress => |p| self.region.setToolProgress(p.id, p.text),
            .clear_current_tool => self.finishToolRound(),
            .tool_result => |r| self.finishTool(r),
            .usage => |u| {
                if (self.usage_acc) |acc| acc.apply(u);
            },
            // L1:轮/工具级进度事件——顶层 TUI 进度走 spinner + set_current_tool,不消费 .progress
            // (它是 subagent 进度树用,由 JobEntry 后端消费)。顶层 no-op。
            .progress => {},
            .session_lifecycle => {
                // U5:TUI 单 session,生命周期由 loop 编排(banner/resume 提示),此处 no-op。
            },
            .agent_lifecycle => {
                // U6:TUI 的 agent roster/进度树走 snapshotJobs 轮询路径,不消费此外层事件。no-op。
            },
            .tasks_changed => {
                // U6:TUI 看板走既有 task frontier 注入路径,不消费此信号。no-op。
            },
            .config_changed => {
                // U4 A1a:变体就位。A4 接 TUI statusline 重绘(config 变更反映到状态行)。
                // 当前 no-op(TUI config 变更本就走各自 handler 的直接重绘;A4 统一到 sink)。
            },
            .auto_compact => |c| self.noteAutoCompact(c),
            .context_warning => |w| self.noteContextWarning(w),
            .retry_notice => |r| self.noteRetry(r),
            .environment_fault => |f| self.noteEnvironmentFault(f),
            .stream_done => {
                self.endStream();
                // 每个 provider 回合结束就把新消息刷进 transcript(以前只在整个用户轮结束后刷:
                // 一次 40 分钟的冻结 + 强杀丢掉了 17 个回合的上下文)。emitEvent 在主线程,
                // 与 conversation 同线程,读它是安全的。
                if (self.input_ctx.snapshot().app) |app| app.persistTranscript();
            },
            .ui_request_pending => {
                // TUI 是同步前端(走阻塞 requestUi,恒 .answered,从不挂起)→ 此事件不会发给它,no-op。
            },
            .ui_request_resolved => {},
            // 提示词 manifest 只在 AgentSession 的 Run 里发,TUI 不渲染。
            .prompt_manifest => {},
            // #277: goal.json is written by App's Meter observer; /goal shows it.
            .goal_updated => {},
            .notification => {},
            // 文件修改契约:TUI 的 diff 工具卡走既有 tool_result 渲染路径(见 tool_card),
            // 这条是给进程外/程序化消费者的证据流,TUI no-op。
            .file_changes => {},
            // 输出语义定性:TUI 边流边渲染,已把文字写进 scrollback,不事后重标;只用
            // output_segment_end 的 continued(续写接在同一个 ⏺ 里)和 discarded(重发时在
            // 作废那段下面补一行说明)。区分 commentary/final 的是 web/headless/评测。
            .output_segment_begin => {},
            .output_segment_end => |e| self.endSegment(e),
            // #452: only a Run with retractable re-issues emits it; the REPL
            // never sets them (output already in scrollback cannot be taken back).
            .thinking_discarded => {},
            // L4 诊断事件:DiagnosticsBackend 专属(经 TeeBackend 旁挂),TUI 不渲染,no-op。
            .diag_turn_begin, .diag_turn_end, .diag_model_request, .diag_compact_request, .diag_compact_begin, .diag_compact_end, .diag_tool_stage, .diag_breaker_tripped, .diag_cache_break, .diag_continuation, .context_projection, .policy_decision, .diag_run_end => {},
            // Session-only (AgentSession run inputs); the REPL steers through queue_message.
            .input_adopted => {},
        }
    }

    fn finishToolRound(self: *TuiBackend) void {
        self.region.clearCurrentTool();
        self.spinner_fed = false;
    }

    fn beginStream(self: *TuiBackend) void {
        // 助手文本走 markdown 渲染路径(beginGenAssistant 重置状态 + 标记段首)。
        // markdown 渲染器自带颜色,故不再裹 colorize 绿色括号。
        if (self.continue_assistant) {
            self.continue_assistant = false;
        } else self.region.beginGenAssistant();
    }

    fn startTool(self: *TuiBackend, s: anytype) void {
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

    fn finishTool(self: *TuiBackend, r: anytype) void {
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

    fn noteAutoCompact(self: *TuiBackend, c: anytype) void {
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

    fn noteContextWarning(self: *TuiBackend, w: anytype) void {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(
            &buf,
            "\x1b[33m[context warning: {d}/{d} tokens, auto-compact at {d}, blocking at {d}]\x1b[0m\n",
            .{ w.current_tokens, w.warning_threshold, w.auto_compact_threshold, w.blocking_limit },
        ) catch return;
        self.region.writeGenText(s);
    }

    fn noteRetry(self: *TuiBackend, r: anytype) void {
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

    fn noteEnvironmentFault(self: *TuiBackend, f: anytype) void {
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

    fn endSegment(self: *TuiBackend, e: anytype) void {
        self.continue_assistant = e.disposition == .continued;
        if (e.disposition == .discarded) self.discarded_segment = true;
    }

    fn endStream(self: *TuiBackend) void {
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
            .stream_begin, .ui_request_pending, .ui_request_resolved, .config_changed, .session_lifecycle, .agent_lifecycle, .tasks_changed => {},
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

    fn pollImpl(self: *TuiBackend) ?UiEvent {
        // interrupt 优先于 queue_message(打断更紧急)。
        if (self.abort_signal) |sig| {
            if (sig.isAborted()) return .{ .interrupt = sig.reason() };
        }
        const q = self.queue orelse return null;
        // 只交出普通 prompt(和空白):`/命令`、`!shell`、`exit` 留在队列,Run 结束后由 REPL 按老
        // 规矩派发——Core 不认识 REPL 命令,直接喂给模型会把 `/model x` 变成一句聊天(#115 review)。
        // 队首是命令时后面的普通消息也一起等:FIFO 不重排,用户敲的顺序就是生效顺序。
        const msg = q.popFrontIf(isSteerable) orelse return null;
        // 取出后再看一次中断:Esc 处理是"先把草稿入队、再 abort",若 abort 恰好落在上面的检查与
        // popFront 之间,这条本该"中断后自动续发"的草稿会被当成本 Run 的转向。放回队首,按中断处理。
        if (self.abort_signal) |sig| if (sig.isAborted()) {
            if (!q.pushFront(msg)) q.allocator.free(msg);
            return .{ .interrupt = sig.reason() };
        };
        // popFront 转移所有权 → 调用方(agent_loop)用 run 的 allocator free(见 ui_event.zig)。
        // agent_loop 在 turn 边界把它追加进对话(#115);这里同步回显 + 记历史,用户看得到它去了哪、
        // ↑ 也翻得到它——与 Run 之间消费队列时的 echoUserSubmission/history.append 对齐。
        self.showQueuedInput(msg);
        return .{ .queue_message = self.withPastesExpanded(q.allocator, msg) };
    }

    pub fn showQueuedInput(self: *TuiBackend, text: []const u8) void {
        self.echoQueuedSubmission(text);
        if (self.history) |history| history.append(text) catch {};
    }

    fn withPastesExpanded(self: *const TuiBackend, allocator: std.mem.Allocator, msg: []u8) []u8 {
        if (self.state_root.len == 0) return msg;
        const expanded = paste_mod.expandPlaceholders(allocator, self.state_root, msg) catch return msg;
        allocator.free(msg);
        return expanded;
    }

    /// 生成期队列里能在 turn 边界交给 agent_loop 的条目:普通 prompt(空白也交出去,让 loop 丢弃)。
    fn isSteerable(text: []const u8) bool {
        return switch (session_intent.parse(text)) {
            .prompt, .empty => true,
            .shell, .command, .skill => false,
        };
    }

    /// 生成期入队的消息被 agent_loop 在 turn 边界取走时,回显 `❯ <msg>` 进 scrollback。排版与
    /// REPL 在两个 Run 之间消费队列时的 `echoUserSubmission` 同源(user_echo.zig:软折 + 悬挂缩进)。
    /// 不回显的话它会从队列预览里静默消失,用户无从知道转向指令已经进了对话。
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

    /// 启动生成期键盘监听线程(loop.zig 在 HostedSession 运行前调)。
    /// fd=stdin;app 供 spinner 重画;queue/input_abort 须已在 backend 上设好。
    /// 非 tty / 无 region 时不应调用(loop.zig 已门控)。
    pub fn startInput(self: *TuiBackend, fd: c_int, app: *app_mod.App, allocator: std.mem.Allocator) !void {
        // 护栏:start 前必须已 stop+join 上一个 watcher。**debug-only 安全网**——release 里 assert 蒸发,
        // 不是不变量的真正强制者(真正强制靠 input_thread 这个 optional 的存在性 + 调用纪律)。多 session
        // 若要硬保证,得让 start 在 input_thread!=null 时返回 error 或先内部 stop(Linus #3 认知项)。
        std.debug.assert(self.input_thread == null);
        if (self.draft == null) self.draft = self.takeUnsentDraft() orelse input.LineEditor.init(allocator);
        self.input_ctx.set(fd, app, allocator); // 持 I 锁写;spawn 的 release 另给初值可见性
        self.input_stop.store(false, .release);
        self.cancel_sent = false;
        self.input_thread = try @import("platform").thread.spawn(.full, watcherMain, .{self});
    }

    /// SIGINT 桥:abort 标志已置但连接还没被 shutdown → 代 handler 调 provider.cancel(一次)。
    fn cancelInFlightIfAborted(self: *TuiBackend, app: *app_mod.App) void {
        if (self.cancel_sent) return;
        const ab = self.input_abort orelse return;
        if (!ab.isAborted()) return;
        if (self.run_control) |control| control.abort(control.ctx) else app.provider().cancel(ab);
        self.cancel_sent = true;
    }

    /// 停止并 join 输入线程(loop.zig 在 HostedSession 运行返回后调,成功/错误路径都要)。
    pub fn stopInput(self: *TuiBackend) void {
        if (self.input_thread) |t| {
            self.input_stop.store(true, .release);
            t.join(); // **绝不持 I 锁跨 join**:否则与阻塞在 I.snapshot 的 watcher 死锁
            self.input_thread = null;
            // 不 clear 三字段:join 后无 watcher 读,stale 值无害(下次 startInput 覆写)。曾加 clear 为
            // 保"字段只在 I 内变"审美,反给 join 后的 self 读刨 null 窗口(ask_question defer 重启被迫绕)
            // → 自找复杂度,删之(Linus #1)。
        }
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

    /// 统一的终端接管骨架(三套 UI 请求曾各写一遍,现合一)。
    /// 顺序铁律:① stopInput(主线程接管 fd0,此刻不持锁)② enterExclusiveOverlay(持渲染锁+擦固定区)
    /// ③ 调 body(独占 fd0 跑对话框,绝不碰 region 渲染方法——非递归 mutex 自死锁)
    /// ④ defer exitExclusiveOverlay(重画固定区+退锁)+ startInput(重启 watcher)。
    /// body 收到 fd(stdin)+ theme + allocator,返回 R。非 tty/无 app → 返回 null(调用方兜底)。
    fn withTerminalTakeover(
        self: *TuiBackend,
        comptime R: type,
        body: *const fn (fd: c_int, th: Theme, a: std.mem.Allocator) R,
    ) ?R {
        // 此读在 stopInput(join watcher)**之前** → 与存活 watcher 真并发,必须经 I 锁 snapshot。
        const snap = self.input_ctx.snapshot();
        const fd = snap.fd;
        if (!term.isatty(fd)) return null;
        const app = snap.app orelse return null;
        const th = if (self.theme) |t| t.* else theme_mod.dark;
        const a = snap.alloc orelse return null;

        self.stopInput();
        self.region.enterExclusiveOverlay(.main);
        defer {
            self.region.exitExclusiveOverlay(app);
            self.startInput(fd, app, a) catch {};
        }
        return body(fd, th, a);
    }

    /// 统一 UI 请求入口:按 req tag 分派到对应对话框(终端接管共享)。
    /// 替代旧 askQuestion/promptPermission/exitPlanPrompt 三套独立实现。
    /// 非 tty / 无 app → 安全默认(plan→reject;permission→deny_once;ask→error.NotATty)。
    fn handleUiRequest(
        self: *TuiBackend,
        allocator: std.mem.Allocator,
        req: *const ui_request.UiRequest,
        out: *ui_request.UiResponse,
    ) anyerror!void {
        switch (req.*) {
            .ask_question => |questions| {
                var answers: std.ArrayList([]const u8) = .empty;
                errdefer {
                    for (answers.items) |it| allocator.free(@constCast(it));
                    answers.deinit(allocator);
                }
                try self.askQuestions(allocator, questions, &answers);
                out.* = .{ .answers = try answers.toOwnedSlice(allocator) };
            },
            .permission => |p| {
                const app = self.input_ctx.snapshot().app;
                out.* = .{ .permission = self.askPermission(p.tool, p.args, hard_to_undo.isHardToUndo(allocator, p.tool, p.args), if (app) |a| alwaysComesBack(a) else false) };
            },
            .custom => {
                // L2:同步终端 backend 无法渲染任意动态 UI(它只会画固定对话框)。custom 信封
                // 是给未来 GUI/web 后端的——TUI 返 error,工具据此兜底(对齐 ask→NotATty)。
                // 真正的 custom 渲染走异步前端(L3 挂起路径)或带 UI runtime 的 backend。
                return error.CustomUiUnsupported;
            },
        }
    }

    pub fn askPermission(self: *TuiBackend, tool: []const u8, args: []const u8, hard: bool, always_comes_back: bool) perm_dialog.PermissionChoice {
        const app = self.input_ctx.snapshot().app;
        if (app) |a| terminal_title.setFromApp(a, .action_required);
        defer if (app) |a| terminal_title.setFromApp(a, .working);
        const Prompt = struct {
            threadlocal var tool_name: []const u8 = "";
            threadlocal var arguments: []const u8 = "";
            threadlocal var hard_to_undo_call: bool = false;
            threadlocal var persists: bool = false;

            fn run(fd: c_int, th: Theme, a: std.mem.Allocator) perm_dialog.PermissionChoice {
                return perm_dialog.promptLoop(a, th, fd, 2, tool_name, arguments, hard_to_undo_call, persists) orelse .deny_once;
            }
        };
        Prompt.tool_name = tool;
        Prompt.arguments = args;
        Prompt.hard_to_undo_call = hard;
        Prompt.persists = always_comes_back;
        return self.withTerminalTakeover(perm_dialog.PermissionChoice, &Prompt.run) orelse .deny_once;
    }

    fn askQuestions(self: *TuiBackend, allocator: std.mem.Allocator, questions: []const ui_request.AskQuestion, out: anytype) !void {
        const snap = self.input_ctx.snapshot();
        const fd = snap.fd;
        if (!term.isatty(fd)) return error.NotATty;
        const app = snap.app orelse return error.NotATty;
        const th = if (self.theme) |t| t.* else theme_mod.dark;
        terminal_title.setFromApp(app, .action_required);
        defer terminal_title.setFromApp(app, .working);
        self.stopInput();
        self.region.enterExclusiveOverlay(.main);
        defer {
            self.region.exitExclusiveOverlay(app);
            if (snap.alloc) |a| self.startInput(fd, app, a) catch {};
        }
        if (comptime @TypeOf(out) == *std.ArrayList(sdk.protocol.Answer)) {
            try ask_dialog.runAnswers(allocator, th, fd, questions, out, self.region.cols);
        } else try ask_dialog.run(allocator, th, fd, questions, out, self.region.cols);
    }

    pub fn askQuestionsAbi(self: *TuiBackend, arena: std.mem.Allocator, questions: []const sdk.protocol.AskQuestion) ![]const sdk.protocol.Answer {
        const copied = try arena.alloc(ui_request.AskQuestion, questions.len);
        for (questions, copied) |question, *dest| {
            const options = try arena.alloc(ui_request.AskOption, question.options.len);
            for (question.options, options) |option, *slot| slot.* = .{ .label = option.label, .description = option.description, .preview = option.preview };
            dest.* = .{ .question = question.question, .header = question.header, .multi = question.multi, .options = options };
        }
        var answers: std.ArrayList(sdk.protocol.Answer) = .empty;
        try self.askQuestions(arena, copied, &answers);
        return try answers.toOwnedSlice(arena);
    }

    pub fn currentApp(self: *TuiBackend) ?*app_mod.App {
        return self.input_ctx.snapshot().app;
    }

    pub fn alwaysComesBack(app: *const app_mod.App) bool {
        const ctx = &app.permission_ctx;
        return perm_dialog.alwaysComesBack(ctx.always_allow == .settings_file, ctx.match_ctx.home, ctx.match_ctx.project_root, app.project_dir);
    }

    /// trampoline:ToolContext.ui_request_fn 的 *anyopaque state → *TuiBackend。
    pub fn uiRequestTrampoline(
        state: *anyopaque,
        _: SessionId, // TUI N=1:单终端,忽略 session(GUI 多视图 backend 才据它路由)
        allocator: std.mem.Allocator,
        req: *const ui_request.UiRequest,
        out: *ui_request.UiResponse,
    ) anyerror!ui_request.RequestOutcome {
        const self: *TuiBackend = @ptrCast(@alignCast(state));
        try self.handleUiRequest(allocator, req, out);
        // TUI 同步前端:对话框已阻塞收到响应,out 已写 → 恒 .answered(从不挂起)。
        return .answered;
    }

    /// 生成期 stdin 监听主循环(从旧 loop.zig stdinAbortWatcher 原样搬入)。
    /// 行为不变:回车→入队(queue);esc→已打字先入队再 abort(直戳 AbortSignal);
    /// 超时→孤立 ESC 兑现 or tickSpinner。AbortSignal 机制完全不动。
    fn watcherMain(self: *TuiBackend) void {
        // 入口快照一次:三字段在 watcher 生命周期内 immutable(仅 startInput 写,且仅在无 watcher 时调
        // ——见 input_ctx 注释)。故入口经 I 锁拷出 (fd, app, alloc) 即够,无需每轮重读(那是为"未来
        // mid-life swap"加的 speculative 热路径锁,但 swap 的 lifetime 半边本就没解,半截能力不值热路径
        // 开销 → 退回入口一次,Linus #2)。多 session 真做 swap 时连 lifetime 带 publication 一并设计。
        const snap = self.input_ctx.snapshot();
        const app = snap.app orelse return;
        const fd = snap.fd;
        _ = snap.alloc orelse return;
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
                    self.cancelInFlightIfAborted(app);
                    if (self.region.pickerOpen()) _ = picker_host.renote(app, .of(self.region));
                    self.region.tickSpinner(app);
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
                    self.interruptCurrentRun(app);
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

    fn routeKey(self: *TuiBackend, snap: InputCtx.Snapshot, key: input.Key, from_paste: bool, ed: *input.LineEditor, paste: *?ReplyPaste) void {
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
                .picker => |*line| self.pasteIntoPicker(snap, line.text()),
                .draft => |*draft| self.pasteIntoDraft(draft.allocator, ed, draft.text.items),
            }
            return;
        }
        if (snap.alloc) |allocator| {
            if (copy_select.handle(allocator, self.region, key) != .not_mine) return;
        }
        if (key == .paste_begin) {
            if (self.region.pickerOpen()) {
                paste.* = .{ .picker = .{} };
            } else if (snap.alloc) |allocator| {
                paste.* = .{ .draft = .{ .allocator = allocator } };
            }
            return;
        }
        self.handleKey(snap, key, from_paste, ed);
    }

    fn pasteIntoPicker(self: *TuiBackend, snap: InputCtx.Snapshot, text: []const u8) void {
        const app = snap.app orelse return;
        if (!self.region.pickerOpen()) return;
        picker_host.onPaste(app, &self.region.ui, text, .of(self.region));
        self.region.redrawGen(app);
    }

    fn pasteIntoDraft(self: *TuiBackend, allocator: std.mem.Allocator, ed: *input.LineEditor, text: []const u8) void {
        paste_mod.insert(ed, allocator, self.state_root, text) catch return;
        self.region.setGenInput(ed.view(), ed.cursor);
        self.region.requestGenRedraw();
    }

    /// 中断当前推理(Esc / 原始字节 Ctrl+C 共用):置 abort + 真的 shutdown 在飞连接 + 停 agent job。
    fn interruptCurrentRun(self: *TuiBackend, app: *app_mod.App) void {
        if (self.run_control) |control| {
            if (self.input_abort) |ab| ab.abort(.user_ctrl_c);
            control.abort(control.ctx);
            self.cancel_sent = true;
            self.region.cancelRunningAgents();
            return;
        }
        if (self.input_abort) |ab| {
            ab.abort(.user_ctrl_c);
            // 标志之外还要真的 shutdown 连接:对端沉默时主线程卡在 readv,标志永远没人看。
            app.provider().cancel(ab);
            self.cancel_sent = true;
        }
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
    fn handleKey(self: *TuiBackend, snap: InputCtx.Snapshot, key: input.Key, pasted: bool, ed: *input.LineEditor) void {
        const app = snap.app orelse return;
        const eff = self.region.applyGenKey(app, key, pasted, ed.view(), ed.cursor);

        // dispatch 上抛的全局 LoopAction:生成期能执行的(两期共享:cycle_perm_mode/redraw_screen/
        // kill_background)在此处理,IO 体属生成期调用方。dispatch 已 gate 掉生成期无意义的键
        // (history/complete/reverse_search/external_edit → action=.none,不会到这)。
        switch (eff.action) {
            .pass_to_editor => {}, // 落下面 key switch(生成期编辑/入队/中断)
            .cycle_perm_mode => {
                self.region.cyclePermissionMode(app);
                self.region.redrawGen(app);
                return;
            },
            .suspend_process => {
                if (@import("builtin").os.tag == .windows) return;
                self.region.enterExclusiveOverlay(.main);
                input.stopSelf();
                _ = input.reconcileAfterResume(snap.fd);
                self.region.exitExclusiveOverlay(app);
                return;
            },
            .redraw_screen => {
                self.region.resetScreen(); // draws the region again in the same frame
                return;
            },
            .kill_background => {
                _ = self.region.killBackground();
                self.region.redrawGen(app);
                return;
            },
            .background_main => {
                // Ctrl+B 生成期:置位转后台请求信号。agent_loop 在下个 turn 边界 load 到 → 返回
                // .backgrounded;loop.zig 据此深拷贝 conversation 转后台 + reset 前台。watcher 这里
                // 只 store 信号(对齐 esc 直戳 abort),不碰 conversation/IO(那是主线程 run 返回后的事)。
                if (self.run_control) |control| control.background(control.ctx) else app.background_request.store(true, .release);
                return;
            },
            .open_model_picker => {
                // 生成期也能开(要求:picker 在流式回复期间可用)。不碰 alt-screen:
                // picker 画在固定区内,回复继续往 scrollback 走;改动只影响下一轮。
                // picker 的写者是本线程;agent 线程的帧、合并窗口的定时线程同时在读它。
                // picker_host 只在内存修改时持 region 锁(Guard),IO 在锁外(§9.2「picker」)。
                picker_host.open(app, &self.region.ui, .of(self.region));
                self.region.redrawGen(app);
                return;
            },
            .picker_key => {
                switch (picker_host.onKey(app, &self.region.ui, eff.picker_key, .of(self.region))) {
                    // Mid-stream the confirmation goes into scrollback through
                    // the same path streamed text uses, so it survives the
                    // overlay closing without fighting the region for stdout.
                    .committed, .cancelled => {
                        self.region.writeGenText(picker_host.lastNotice(app));
                        self.region.writeGenText("\n");
                    },
                    .ignored, .redraw => {},
                }
                self.region.redrawGen(app);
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
                const a = snap.alloc orelse return;
                const sz = term.getSize(snap.fd);
                const rows: usize = if (sz) |s| s.rows else 24;
                const th = if (self.theme) |t| t.* else theme_mod.dark;
                self.region.enterExclusiveOverlay(.alternate);
                if (self.region.transcriptLines(a, th)) |lines| transcript_viewer.runLines(snap.fd, a, lines, rows, th) catch {};
                self.region.noteOverlayClosed();
                self.region.exitExclusiveOverlay(app);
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
                self.region.redrawGen(app);
                return;
            },
            .esc => {
                // 无弹层的 esc → 中断推理。框里已打的字先入队(不丢,中断后自动续发),再 abort。
                const v = ed.view();
                const trimmed = std.mem.trim(u8, v, " \t\r\n");
                if (trimmed.len > 0) {
                    if (self.queue) |qq| _ = qq.push(v);
                }
                ed.clear();
                self.interruptCurrentRun(app);
                // 中断走立即通道(#328):合并窗口里还在等的文本与清空的输入框当场画出,不排在窗口后。
                self.region.setGenInput(ed.view(), ed.cursor);
                self.region.flushGen();
                return;
            },
            .ctrl_c => {
                ed.clear();
                self.interruptCurrentRun(app);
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
    const snap: InputCtx.Snapshot = .{ .fd = 0, .app = null, .alloc = a };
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
    const snap: InputCtx.Snapshot = .{ .fd = 0, .app = null, .alloc = a };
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
    const snap: InputCtx.Snapshot = .{ .fd = 0, .app = null, .alloc = a };
    var paste: ?ReplyPaste = null;
    defer if (paste) |*open| open.deinit();

    const text = "l1\nl2\nl3\nl4\nl5";
    backend.routeKey(snap, .paste_begin, false, &editor, &paste);
    for (text) |byte| backend.routeKey(snap, if (byte == '\n') .enter else .{ .char = byte }, false, &editor, &paste);
    backend.routeKey(snap, .paste_end, false, &editor, &paste);
    try std.testing.expect(std.mem.startsWith(u8, editor.view(), "[Pasted text #"));
    try std.testing.expect(std.mem.endsWith(u8, editor.view(), " +4 lines]"));

    _ = queue.push(editor.view());
    const event = backend.pollImpl() orelse return error.TestUnexpectedResult;
    defer a.free(event.queue_message);
    try std.testing.expectEqualStrings(text, event.queue_message);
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

fn renderedBy(comptime path: enum { internal, abi }) ![]u8 {
    const a = std.testing.allocator;
    var region = RenderRegion.init(a, -1, theme_mod.monochrome, .none);
    defer region.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    region.sink = &out.writer;
    region.cols = 80;
    var backend = TuiBackend.init(&region);
    backend.theme = &theme_mod.monochrome;
    backend.alloc = a;
    const bash_input = "{\"command\":\"echo hi\"}";
    switch (path) {
        .internal => for ([_]CoreEvent{
            .stream_begin,
            .{ .output_segment_begin = .{ .index = 0, .turn = 1, .group = 0 } },
            .{ .text_chunk = "Running it now.\n" },
            .{ .tool_start = .{ .id = "t1", .name = "Bash", .input = bash_input } },
            .{ .set_current_tool = .{ .name = "Bash" } },
            .{ .tool_result = .{ .id = "t1", .name = "Bash", .input = bash_input, .content = "hi\n", .is_error = false, .elapsed_ms = 12 } },
            .{ .tool_start = .{ .id = "t2", .name = "Write", .input = "{\"file_path\":\"a.txt\",\"content\":\"x\"}" } },
            .{ .tool_result = .{ .id = "t2", .name = "Write", .input = "{\"file_path\":\"a.txt\",\"content\":\"x\"}", .content = "ok", .is_error = true } },
            .clear_current_tool,
            .{ .environment_fault = .{ .tool = "Bash", .code = "missing_executable", .detail = "command unavailable", .count = 1, .limit = 1 } },
            .{ .auto_compact = .{ .dropped = 4, .kept = 2, .cause = "trigger" } },
            .{ .context_warning = .{ .current_tokens = 9, .warning_threshold = 8, .auto_compact_threshold = 10, .blocking_limit = 12, .level = "warning" } },
            .{ .output_segment_end = .{ .index = 0, .turn = 1, .group = 0, .disposition = .continued, .bytes = 16 } },
            .stream_done,
            .stream_begin,
            .{ .output_segment_begin = .{ .index = 1, .turn = 2, .group = 0 } },
            .{ .text_chunk = "Done." },
            .stream_done,
        }) |event| backend.emitImpl(event),
        .abi => for ([_]sdk.CoreEvent{
            .{ .stream_begin = null },
            .{ .output_segment_begin = .{ .index = 0, .turn = 1, .group = 0 } },
            .{ .text_chunk = "Running it now.\n" },
            .{ .tool_start = .{ .id = "t1", .name = "Bash", .input = bash_input } },
            .{ .set_current_tool = .{ .name = "Bash" } },
            .{ .tool_result = .{ .id = "t1", .name = "Bash", .input = bash_input, .content = "hi\n", .is_error = false, .elapsed_ms = 12 } },
            .{ .tool_start = .{ .id = "t2", .name = "Write", .input = "{\"file_path\":\"a.txt\",\"content\":\"x\"}" } },
            .{ .tool_result = .{ .id = "t2", .name = "Write", .input = "{\"file_path\":\"a.txt\",\"content\":\"x\"}", .content = "ok", .is_error = true } },
            .{ .clear_current_tool = null },
            .{ .environment_fault = .{ .tool = "Bash", .code = "missing_executable", .detail = "command unavailable", .count = 1, .limit = 1 } },
            .{ .auto_compact = .{ .dropped = 4, .kept = 2, .cause = "trigger" } },
            .{ .context_warning = .{ .current_tokens = 9, .warning_threshold = 8, .auto_compact_threshold = 10, .blocking_limit = 12, .level = "warning" } },
            .{ .output_segment_end = .{ .index = 0, .turn = 1, .group = 0, .disposition = .continued, .bytes = 16 } },
            .stream_done,
            .{ .stream_begin = null },
            .{ .output_segment_begin = .{ .index = 1, .turn = 2, .group = 0 } },
            .{ .text_chunk = "Done." },
            .stream_done,
        }) |event| backend.emitAbi(&event),
    }
    region.endScrollLine();
    return out.toOwnedSlice();
}

test "over ABI: a reply draws the same bytes as the same reply delivered as kernel events" {
    const kernel = try renderedBy(.internal);
    defer std.testing.allocator.free(kernel);
    const abi = try renderedBy(.abi);
    defer std.testing.allocator.free(abi);
    try std.testing.expect(std.mem.indexOf(u8, kernel, "Done.") != null);
    try std.testing.expect(std.mem.indexOf(u8, kernel, "auto-compacted 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, kernel, "command unavailable") != null);
    try std.testing.expectEqualStrings(kernel, abi);
}
