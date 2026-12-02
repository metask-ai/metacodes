//! RenderRegion —— 底部锚定固定重绘区(复刻 Claude Code 观感,不进 alt-screen)。
//!
//! 见 doc/TUI_STATE_ARCHITECTURE.md。核心:屏幕底部维护固定高度的几行(StatusBar +
//! InputBox + 占位),只在变化时光标上移+逐行清+重画那几行,**绝不碰 scrollback**
//! (绝不用 \x1b[2J)。上方消息正常流入终端原生 scrollback。
//!
//! 阶段 1:
//! - 输入期:StatusBar(idle) + InputBox(单行) 两行区。
//! - 生成期:单行 spinner 形态(StatusBar generating),消息穿过协议简化为 1 行。
//! - 切换:enterGenerating / leaveGenerating。
//!
//! 关键约束(双锁陷阱):所有 fd=2 输出统一走 std.debug.print(间接拿 lockStdErr),
//! mutex 只管"擦/画"这组动作的逻辑原子性,不用裸 writeAll(2) 绕过。

const std = @import("std");
const sync = @import("metacodes-internal").platform.sync;
const screen_mirror = @import("screen_mirror.zig");
const app_mod = @import("metacodes-runner").app_root;
const types = @import("metacodes-internal").types;
const ansi = @import("ansi.zig");
const term = @import("term.zig");
const remote = @import("remote.zig");
const reflow = @import("reflow.zig");
const theme_mod = @import("theme.zig");
const session_theme = @import("session_theme.zig");
const verbs = @import("verbs.zig");
const StatusBar = @import("widget/status_bar.zig").StatusBar;
const thinking_view = @import("widget/thinking.zig");
const util_time = @import("metacodes-internal").util.time;
const complete = @import("../complete.zig");
/// `/` 菜单最多同时显示的行数(超出时按选中项滚动)。
const SLASH_MENU_MAX_ROWS: usize = 10;
const model_command = @import("../model_command.zig");
const msg_queue = @import("../msg_queue.zig");
const agent_tree = @import("widget/agent_tree.zig");
const teamwork_progress = @import("metacodes-internal").teamwork.progress;
const agent_job_registry = @import("metacodes-internal").core.agent_job_registry;
const task_store = @import("metacodes-internal").core.task_store;
const ui_mod = @import("ui.zig");
const frame_scheduler = @import("frame_scheduler.zig");
const model_picker_view = @import("../model_picker_view.zig");
const event_mod = @import("event.zig");
const input = @import("../input.zig");
const ui_state_mod = @import("ui_state.zig");
const transcript_viewer = @import("../transcript_viewer.zig");
const Conversation = @import("metacodes-internal").core.conversation.Conversation;

const Theme = theme_mod.Theme;
const ColorCapability = term.ColorCapability;

/// The session region (the one with the merge window on, so the only one that
/// can hold text it has not written yet). The panic hook finds it here.
var panic_target: std.atomic.Value(?*RenderRegion) = .init(null);

/// Called by the root panic handler (main.zig) before the default one prints
/// the panic: write what the merge window still holds (`flushForPanic`).
/// True when the region's lock was taken, and is still held.
pub fn flushPendingOnPanic() bool {
    const region = panic_target.load(.acquire) orelse return false;
    return region.flushForPanic();
}

pub const RenderRegion = struct {
    /// 生成期重画的合并窗口(#328,见 frame_scheduler.zig)。`merge` 非 null 时生效。
    pub const MergeWindow = struct {
        sched: frame_scheduler.Scheduler = .{},
        /// 单调毫秒时钟(测试注入假时钟)。
        now_ms: *const fn () i64 = util_time.nowMs,
        /// 到期由定时线程画;false 时由调用方 pumpFrame(测试按假时钟逐步推进)。
        timer: bool = true,
        thread: ?std.Thread = null,
        stop: bool = false,
        wake: sync.Condition = .{},
    };

    /// Ctrl+O 重开去抖窗口(ms)。键盘 auto-repeat 通常 ≤66ms/次(>15/s),故 120ms 能折叠
    /// "按住"连发,又远小于人为"开→关→再开"的有意间隔 → 不误伤故意快速 toggle。见 noteCtrloAndShouldSuppressReopen。
    const OVERLAY_REOPEN_DEBOUNCE_MS: i64 = 120;

    pub const resize_settle_ms: i64 = 300;
    pub const cursor_report_wait_ms: i64 = 200;
    pub const cursor_report_lost_ms: i64 = 2000;
    pub const box_floor_headroom: u16 = 3;

    const CursorQuestions = struct {
        owed: u8 = 0,
        last_asked_ms: i64 = 0,

        const Report = enum { not_ours, stale, last };

        fn owedAt(self: CursorQuestions, now: i64) u8 {
            return if (now - self.last_asked_ms >= cursor_report_lost_ms) 0 else self.owed;
        }

        fn mayAsk(self: CursorQuestions, now: i64) bool {
            return self.owedAt(now) == 0 or now - self.last_asked_ms < cursor_report_wait_ms;
        }

        fn ask(self: *CursorQuestions, now: i64) void {
            self.owed = self.owedAt(now) +| 1;
            self.last_asked_ms = now;
        }

        fn take(self: *CursorQuestions, now: i64) Report {
            self.owed = self.owedAt(now);
            if (self.owed == 0) return .not_ours;
            self.owed -= 1;
            return if (self.owed == 0) .last else .stale;
        }
    };

    fd: c_int,
    cols: u16 = 80,
    rows: u16 = 24,
    prev_rows: u16 = 0, // 上一帧固定区总行数;0=未画。eraseRegion 用它擦旧区。
    above_box_floor: u16 = 0,
    text_since_top: reflow.Advance = .{},
    text_from_half_line: bool = false,
    overlay_region_height: u16 = 0, // enterExclusiveOverlay 捕获的 erase 前区高(viewer anchor 兜底用)
    // 回顶支点:上帧结束时光标在区内第几行、第几列,以及它上方每行的显示宽度(两期共用,
    // 两期时间互斥)。输入期 renderFrameInner/clearInner、生成期 eraseRegion 都从光标相对上移
    // anchor.climb() 行回区顶:区画在屏底时帧内 \r\n 会滚屏,DECSC 保存的绝对位置不跟着滚
    // (且 Warp 不还原 DECRC),故不用 ESC 7/ESC 8。终端变窄会把宽行重排成多行,climb 按
    // 新宽度数行(见 reflow.zig)。
    anchor: reflow.Anchor = .{},
    // 终端变窄时是否重排已显示的行(term.detectReflow;xterm/GNU screen 裁剪不重排)。
    reflows: bool = true,
    reflow_lowers_cursor: bool = false,
    cursor_questions: CursorQuestions = .{},
    visible: bool = false,
    theme: Theme,
    color_cap: ColorCapability,
    use_unicode: bool,
    scratch: std.Io.Writer.Allocating,
    allocator: std.mem.Allocator, // queued buffer 用

    // 阶段(输入期/生成期/idle)和阶段内的逻辑态——输入框内容、spinner、工具卡、help、菜单……——
    // 只在 self.ui 里(#330:阶段是唯一真相源,见 inGeneration)。下面是生成期的**机制态**。
    text_pending_newline: bool = false,
    pending_col: u16 = 0, // 半行 chunk 累计显示列(消息穿过续接用)
    // 终端在生成期 resize 后会重排 scrollback。此时旧的半行列已经没有
    // 物理意义；在下一次区重画/文本输出前补一个换行，把续接点封口。
    resize_seal_pending: bool = false,
    region_drawn: bool = false, // 生成期固定区当前是否画在屏上(true ⟹ 光标钉区顶行首)
    /// 帧内标志:true 时 eraseRegion/drawGenRegion 不各自 reset/flush,由外层 frame 统一
    /// 一次 flush(并用 DEC 2026 同步输出包裹)→ 擦除+重画成原子帧,消除 Windows 闪烁。
    frame_active: bool = false,
    // Ctrl+O alt-screen toggle 去抖时戳(单调 ms;0=从未)。见 noteCtrloAndShouldSuppressReopen。
    last_overlay_ctrlo_ms: i64 = 0,
    // 上次 Ctrl+O 活动(开、关、被抑制)之后,读循环是否等到过一次 poll 超时(输入静默)。
    // 见 noteCtrloAndShouldSuppressReopen / noteInputIdle。
    ctrlo_input_idle: bool = true,
    // 画区时对续接点的快照:eraseRegion 必须按"画区那一刻"的半行状态还原,
    // 而非用 live 的 text_pending_newline/pending_col——后者会被 writeGenText.updatePendingTail
    // 在一对 draw/erase 之间改掉,导致 erase 选错分支 → 光标错位一行 → print 落到 scrollback。
    region_drawn_pending_nl: bool = false,
    region_drawn_pending_col: u16 = 0,
    // 生成期 app 指针(enterGenerating 存),供 writeGenText 在 print 后重画区(无需经 RegionWriter 传)。
    gen_app: ?*const app_mod.App = null,
    // 生成期待发送队列指针(渲染预览用;watcher 入队后重画)。
    gen_queue: ?*msg_queue.MsgQueue = null,
    // 生成期行缓冲:LLM 文本逐 token 来,攒到遇 \n 才整行输出(避免逐字闪烁)。
    // 末尾残行在 leaveGenerating 时 flush。
    line_buf: std.ArrayList(u8) = .empty,

    // 助手文本(text_chunk)专用流式缓冲 + markdown 跨行状态。与 line_buf(裸 writeGenText,
    // 工具卡用)分开:助手文本要逐行过 markdown + 缩进 + 段首 ⏺,工具卡不能动。
    md_buf: std.ArrayList(u8) = .empty,
    md_state: @import("../render.zig").StreamState = .{},
    md_at_segment_start: bool = true, // 段首行用 ⏺ 前缀,续行用缩进

    // markdown 表格累积(GFM):流式逐行到达,需缓冲整块再渲染(对齐 cc 框线)。
    tbl_rows: std.ArrayList([]u8) = .empty, // 原始行 owned dup(含分隔行)
    in_table: bool = false,
    tbl_unconfirmed: bool = false, // 表头已缓冲、分隔行未到(暂定,可回滚)

    // 阶段1:overlay 逻辑态(help/transcript)由 UiState 承载;机制态(prev_rows 等)仍在上面。
    ui: ui_state_mod.UiState = .{},

    // ---- 生成期重画合并窗口(#328)----
    /// null = 每个重画请求当场画(默认:离线测试、/agent-churn-test 这类直接驱动区的用法)。
    /// REPL 的会话 region 由 loop.zig 经 enableMergeWindow 打开。
    merge: ?MergeWindow = null,
    /// 合并窗口里攒下、还没写到终端的 scrollback 文本,按到达顺序;下一帧与区重画一起写出。
    /// UiState/续接态照常同步更新,只有写终端被推迟(写出时才 updatePendingTail)。
    pending_scroll: std.ArrayList(u8) = .empty,
    /// 区内容变了(spinner、工具进度、输入框、help……),下一帧要重画区。
    region_dirty: bool = false,
    /// 边界(endScrollLine、leaveGenerating)收集缓冲残行时置位:emitToScroll 只攒不画,
    /// 边界自己画一帧。
    hold_paint: bool = false,
    /// 生成期输入框内容的 region 自有副本。草稿(TuiBackend 的 `draft`)的缓冲会在下一个键时重分配,
    /// 而区可能由别的线程(agent 主线程的文本帧、合并窗口的定时线程)在那之前画:借用它就会
    /// 读到已释放的内存。生成期的 Interaction.editor 借用的是这份副本(持锁写)。
    gen_editor: std.ArrayList(u8) = .empty,

    mutex: sync.Mutex = .{},

    /// Where flushed bytes go. Null in the product: stderr through
    /// std.debug.print (the stderr lock, see the module header). Component
    /// tests point it at a buffer and replay the bytes through a virtual
    /// terminal (apps/cli/tests/component/vterm.zig).
    sink: ?*std.Io.Writer = null,
    /// Test seam: the size `measureSize` reports instead of asking the fd.
    /// Component tests run the region on fd -1, which has no size, so this is
    /// how they resize it. Null in the product.
    size_override: ?term.TermSize = null,
    resize_settles_at: ?i64 = null,
    clock_ms: *const fn () i64 = util_time.nowMs,
    teamwork_board: ?*teamwork_progress.Board = null,
    teamwork_revision: u64 = 0,
    input_marks: bool = false,

    fn lock(self: *RenderRegion) void {
        _ = self.mutex.lock();
    }
    fn unlock(self: *RenderRegion) void {
        _ = self.mutex.unlock();
    }

    /// The region lock, for a writer of state that frames read but the region
    /// does not own (`app.model_picker`, see picker_host.Guard). Hold it for
    /// the in-memory write only: never across IO, never with another lock
    /// taken inside, never around a call into the region (it is not
    /// recursive).
    pub fn lockUi(self: *RenderRegion) void {
        self.lock();
    }
    pub fn unlockUi(self: *RenderRegion) void {
        self.unlock();
    }

    /// 生成期 overlay(全屏 transcript viewer,alt-screen)用:持渲染锁,使 agent_loop emit 线程
    /// 阻塞在锁上、不与 viewer 抢 stdout。enter/exit 必须配对。viewer 自身不请求本锁(无死锁)。
    /// viewer 自己进/出 alt-screen 独立缓冲(ESC[?1049h/l)全屏画 transcript,退出由终端**自动恢复主
    /// 缓冲**;exit 持锁 drawGenRegion 在恢复后的主缓冲上重画固定区 → 释放锁。
    /// 注:enter 里的 eraseRegion / overlay_region_height / 半行封口是旧 inline(DECSC)模式遗留,
    /// alt-screen 下不再被 viewer 依赖(独立缓冲全屏绝对定位);保留仅遵守"其他保持不变"scope,
    /// overlay_region_height 已是死量(viewer 丢弃 anchor_hint),后续清理时一并删。
    /// Ctrl+O alt-screen toggle 去抖。键盘 auto-repeat(按住 Ctrl+O / "不断 Ctrl+O")会发一连串
    /// CSI-u(`ESC[111;5u`,白名单终端如 Warp)或裸 0x0f → 每个都 toggle 一次 transcript viewer
    /// 的 alt-screen(`ESC[?1049h`/`l`)。真终端(用户实测 Warp)跟不上这种高频 alt-screen 切换 →
    /// footer 多行堆叠 + 退出后输入框不幂等(偏移/残留)。离线 pty 复现不出(Screen 模型如实
    /// 模拟 alt-screen 存/复原,1049h/l 配对即干净),但真机抖动是确凿的。
    ///
    /// 修法:open 前调本函数,**记下本次 Ctrl+O 时戳**(故名 note...),并返回是否抑制,使"按住一次"
    /// 只产生一对 open/close(viewer 自身的 close 仍正常,只压住紧随其后的 reopen)。
    ///
    /// 判定看**输入是否静默过**,不只看处理时刻的间隔(shouldSuppressReopen)。只看间隔时,一串
    /// 早已到齐的连发会被处理侧的停顿劈开:生成期每个键都要拿渲染锁(applyGenKey),emit 线程持锁
    /// 画帧时 watcher 就等;viewer 本身开一次也要时间。任何一处停顿超过窗口,下一个连发就被当成新
    /// 的一下 → 重开;落在一串的最后一个键上,viewer 就悬挂在那(离线 TTY 用例在 hosted Windows 上
    /// 两次 h/l=3/2。旧判定分不出停顿和间隔:本地在末键前插 150ms 间隔即复现同一签名;viewer 每次
    /// 开 150ms,20 下全部 toggle;按住时系统连发延迟本身就超过窗口,恒得两对)。
    /// 现在:上次 Ctrl+O 活动(开、关 —— noteOverlayClosed、被抑制)之后,读循环没等到过一次 poll
    /// 超时(noteInputIdle),说明这个键在缓冲里排着,属于同一串 → 抑制,处理再慢也一样;等到过
    /// 静默且距上次活动超过窗口,才是有意的再按一下。输入本身停顿超过一个 poll 周期(生成期
    /// 100ms、输入期 200ms)仍算新的一下——那与人有意再按无从区分,是有意的。
    /// 返回 true = 本次应被抑制(调用方不开 viewer)。**有副作用**(写时戳、清静默标志),名字已点明。
    ///
    /// 线程安全:这几个字段只被 Ctrl+O 处理路径和读循环碰。生成期由 watcher 线程调(tui_backend),
    /// 输入期由主线程调(loop.zig)——两期**时间互斥**(要么在生成、要么在输入提示符,绝不并发),
    /// 故无并发读写,不需锁。即便退一万步有 torn read:aligned i64 在 arm64/x86-64 上读写本就原子,
    /// 且值是单调时戳,最坏结果只是去抖窗口偏一下,绝不崩。
    pub fn noteCtrloAndShouldSuppressReopen(self: *RenderRegion) bool {
        const now = util_time.nowMs();
        const suppress = shouldSuppressReopen(self.last_overlay_ctrlo_ms, now, self.ctrlo_input_idle);
        self.last_overlay_ctrlo_ms = now;
        self.ctrlo_input_idle = false;
        return suppress;
    }

    /// viewer 关闭也算一次 Ctrl+O 活动(关它的那个键被 viewer 自己读走,不经 noteCtrlo…)。
    /// 不记的话窗口从"开"算起,viewer 开得越久,紧跟着的连发越容易被当成新的一下。
    pub fn noteOverlayClosed(self: *RenderRegion) void {
        self.last_overlay_ctrlo_ms = util_time.nowMs();
        self.ctrlo_input_idle = false;
    }

    /// 读循环的 poll 超时(一个周期内没有输入)时调:此后再来的 Ctrl+O 不再算上一串的连发。
    pub fn noteInputIdle(self: *RenderRegion) void {
        self.ctrlo_input_idle = true;
    }

    /// 去抖判定(纯函数,便于单测)。prev_ms=0 表示从未按过。没等到过输入静默 → 同一串,抑制;
    /// 等到过但离上次活动不到窗口 → 仍抑制(保留原 120ms 窗口)。
    pub fn shouldSuppressReopen(prev_ms: i64, now_ms: i64, input_idle: bool) bool {
        if (prev_ms == 0) return false;
        return !input_idle or (now_ms - prev_ms) < OVERLAY_REOPEN_DEBOUNCE_MS;
    }

    pub const OverlayScreen = enum { main, alternate };

    pub fn enterExclusiveOverlay(self: *RenderRegion, screen: OverlayScreen) void {
        self.lock();
        _ = self.observeResize();
        // 立即边界:攒着的文本先写出(在对话框/查看器之前),区随后擦掉。
        self.paintLocked(.hidden, "");
        // 半行封口(text_pending_newline 时补 \n):旧 inline 模式为对齐 DECSC 存档点在行首。alt-screen 下
        // 不再用 DECSC,但补 \n 仍无害(保 scrollback 末行干净),保留不动。
        if (self.inGeneration() and self.text_pending_newline) {
            const w = &self.scratch.writer;
            self.resetScratch();
            w.writeAll("\n") catch {};
            self.flushScratch();
            self.text_since_top = self.text_since_top.through("\n", self.cols);
            self.text_pending_newline = false;
            self.pending_col = 0;
        }
        // overlay_region_height:DEAD(viewer 丢弃 anchor_hint),保留不动,见上注。
        self.overlay_region_height = self.prev_rows;
        if (self.inGeneration() and self.region_drawn) self.eraseRegion();
        self.sealResizedLine();
        // 区状态清零:exit 从干净态 drawGenRegion 重画(对话由 alt-screen 退出自动恢复)。
        self.region_drawn = false;
        self.prev_rows = 0;
        self.anchor = .{};
        if (screen == .main) self.above_box_floor = 0;
    }

    /// **DEAD since 2026-06-13 alt-screen 切换**:旧 inline 模式的区顶 anchor 兜底(DSR 不可用时用)。
    /// viewer 现已 `_ = anchor_hint;` 丢弃(独立缓冲全屏绝对定位,不需 anchor)。保留仅遵守"其他保持
    /// 不变"scope,后续清理一并删。
    pub fn overlayAnchorHint(self: *const RenderRegion, rows: usize) usize {
        const h: usize = self.overlay_region_height;
        if (h == 0 or h > rows) return 1;
        return rows - h + 1;
    }
    pub fn exitExclusiveOverlay(self: *RenderRegion, app: *const app_mod.App) void {
        if (self.inGeneration()) {
            // footer 残影根因(真机 Warp + DSR 诊断坐实):alt-screen 退出 `?1049l` 主缓冲恢复**不精确**
            // (游标列不还原、偶尔行偏 1),旧版"假设恢复干净直接重画"→ 旧固定区行残留。
            // 修复点不在这里特判,而在 drawGenRegion 开头的 `ESC[0J`(每次区重画都把区下方主动清净)——
            // 单一机制、不依赖 ?1049/DECRC 的恢复精度(DSR 证明 Warp 对 DECSC/DECRC 也不还原列,已删那条死路)。
            // overlay 期间的 resize 由 paintLocked 开头量。
            _ = app;
            self.region_dirty = true;
            self.paintLocked(.as_needed, "");
        }
        self.unlock();
    }

    /// 设置当前执行中的工具(普通工具,spinner 段 `⚒ <tool>`)。持锁。
    pub fn setCurrentTool(self: *RenderRegion, name: []const u8, start_ms: i64) void {
        self.lock();
        defer self.unlock();
        ui_state_mod.setCurrentTool(&self.ui, name, start_ms);
    }

    /// 清除当前工具(普通工具 spinner 段)。持锁。
    pub fn clearCurrentTool(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        ui_state_mod.clearCurrentTool(&self.ui);
    }

    /// 新增一张 per-toolUse 进度卡(hasProgressCard 工具如 WebSearch 执行前调)。
    /// 按 id 去重;满则丢弃(MAX_TOOL_CARDS 够并发批)。持锁。
    pub fn addToolCard(self: *RenderRegion, id: []const u8, name: []const u8, input_json: []const u8, start_ms: i64) void {
        self.lock();
        defer self.unlock();
        ui_state_mod.addCard(&self.ui, id, name, input_json, start_ms);
    }

    /// 移除一张 per-toolUse 卡(工具完成调)。持锁。数组紧凑(前移补位)。
    pub fn clearToolCard(self: *RenderRegion, id: []const u8) void {
        self.lock();
        defer self.unlock();
        // 卡离场前先画掉还在等的那帧:它可能带着这张卡还没上屏的进度(9016b64a:`Found N`
        // 在被完成态覆盖前至少要画出一帧)。合并只吞掉同一张卡被后续进度覆盖的中间态。
        if (self.region_dirty and self.paintPending()) self.paintLocked(.as_needed, "");
        ui_state_mod.clearCard(&self.ui, id);
        self.region_dirty = true; // 工具完成随后走立即通道(TuiBackend → flushGen)
    }

    /// 设置某张 per-toolUse 卡的进度第二行(对齐 cc onProgress→renderToolUseProgressMessage)。
    /// 工具执行线程经 progress 回调按 id 调用 → 写对应卡 + **立即重画一帧**(不等下个 tick,
    /// 否则 Found N 会被 Did N 秒覆盖渲不出)。持锁:与 spinner 线程读/画互斥。
    pub fn setToolProgress(self: *RenderRegion, id: []const u8, text: []const u8) void {
        self.lock();
        defer self.unlock();
        // 普通通道(#328):孤立的进度当场画(与以前的立即重画同帧);窗口内接连到达的合并成一帧,
        // 画的是最新那条。卡被移除前 clearToolCard 会先画掉待画帧,进度不会一帧都没画就消失。
        self.requestRedrawLocked(ui_mod.dispatch(&self.ui, .{ .tool_progress = .{ .id = id, .text = text } }));
    }

    pub fn init(allocator: std.mem.Allocator, fd: c_int, theme: Theme, cap: ColorCapability) RenderRegion {
        const sz = term.getSize(fd) orelse term.TermSize{ .rows = 24, .cols = 80 };
        return .{
            .fd = fd,
            .cols = sz.cols,
            .rows = sz.rows,
            .reflows = term.reflowFromEnv(),
            .reflow_lowers_cursor = term.reflowLowersCursorFromEnv(),
            .theme = theme,
            .color_cap = cap,
            .use_unicode = themeUsesUnicode(theme),
            .scratch = std.Io.Writer.Allocating.init(allocator),
            .allocator = allocator,
            .input_marks = std.c.getenv("METACODES_TTY_INPUT_MARKS") != null,
        };
    }

    pub fn markInputTaken(self: *RenderRegion) void {
        if (!self.input_marks) return;
        self.lock();
        defer self.unlock();
        if (self.frame_active or self.hold_paint or self.paintPending() or self.pending_scroll.items.len > 0) return;
        if (self.resize_settles_at != null or self.anchor.awaiting != null) return;
        var buf: [64]u8 = undefined;
        const taken = @import("metacodes-internal").platform.terminal.inputBytesTaken();
        self.flush(std.fmt.bufPrint(&buf, "\x1b]7717;input-taken;{d};{d};{d}\x07", .{ taken, self.rows, self.cols }) catch return);
    }

    /// Color capability and glyph capability are independent. Windows ConPTY
    /// commonly has no TERM/COLORTERM, so cap is `.none` even though it renders
    /// UTF-8 box drawing and spinner glyphs fine. Only the explicit monochrome
    /// theme (ASCII `-` rules) selects ASCII glyphs.
    fn themeUsesUnicode(theme: Theme) bool {
        return theme.box_h.len > 1;
    }

    /// The REPL keeps one region for the whole session, so `/theme` (which
    /// replaces `App.theme`) only reaches the box, footer and spinner if every
    /// phase re-reads it. Called when an input read starts and inside
    /// enterGenerating.
    pub fn syncTheme(self: *RenderRegion, theme: Theme) void {
        self.lock();
        defer self.unlock();
        self.applyThemeLocked(theme);
    }

    fn applyThemeLocked(self: *RenderRegion, theme: Theme) void {
        self.theme = theme;
        self.use_unicode = themeUsesUnicode(theme);
    }

    /// 生成期 ⟺ UiState 处于 generating 阶段。阶段只有一份真相(self.ui.phase),不另存 bool。
    fn inGeneration(self: *const RenderRegion) bool {
        return self.ui.phase == .generating;
    }

    /// 打开生成期重画合并窗口(#328)。REPL 的会话 region 调一次;此后 region 的地址不能再变
    /// (定时线程持有它,panic 钩子也记着它),deinit 时 join 并注销。
    pub fn enableMergeWindow(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        if (self.merge == null) self.merge = .{};
        panic_target.store(self, .release);
    }

    /// 合并窗口最多压着一个窗口(~16 ms)已经发出、还没写到终端的文本。进程 panic 时它们随进程
    /// 一起丢掉,而它们常常正是 panic 之前最后发生的事。panic 钩子(main.zig)先调这里:
    /// 拿得到锁才写——锁被占着(panic 的正是持锁画帧的线程,或别的线程正画到一半)时帧状态
    /// 不可信,放弃,宁可少几行也不把屏幕写乱。写的是擦掉固定区、再按序写出攒着的文本,
    /// 不再画区,panic 信息接着打在文本下面。
    /// **不分配**:panic 可能正来自分配器——Zig 的 DebugAllocator 持着自己的锁报 invalid free /
    /// double free——这时让 scratch 扩容会永远等那把锁,崩溃变成挂死。擦除字节拼在栈上的固定
    /// 缓冲里(装不下就整个放弃),文本原样写出。这条路径上若再 panic,默认 handler 只报"panic
    /// 期间又 panic",原来的信息就丢了;所以这里只做 tryLock、量尺寸、拼固定字节、写。
    /// 擦前先量终端(与 paintLocked 开头同一步 observeResize:一次 ioctl / 控制台查询,不分配,
    /// 量不到沿用旧值):最后一个窗口里 resize 过,climb 要按现在的宽度数行,否则重排后的区行
    /// 留在屏上;画区时记的半行续接列也随重排失效,作废后按 paintLocked 的规矩封口。
    /// 返回 true 时锁**仍被持有**:panic 信息打完之前,定时线程和别的线程不会再画区盖住它
    /// (进程随后 abort,不放)。
    pub fn flushForPanic(self: *RenderRegion) bool {
        if (!self.mutex.tryLock()) return false;
        const text = self.pending_scroll.items;
        if (text.len == 0) return true;
        _ = self.observeResize();
        var head_buf: [128]u8 = undefined;
        var head: std.Io.Writer = .fixed(&head_buf);
        if (self.region_drawn and self.prev_rows > 0) {
            self.writeErase(&head) catch return true;
            self.region_drawn = false;
        }
        if (self.resize_seal_pending) {
            head.writeAll("\n") catch return true;
            self.resize_seal_pending = false;
        }
        self.flush(head.buffered());
        self.flush(text);
        return true;
    }

    fn paintPending(self: *const RenderRegion) bool {
        const m = self.merge orelse return false;
        return m.sched.isPending();
    }

    /// dispatch 要求重画区 → 普通通道。立即通道不经 dispatch:它由事件来源决定(提交、工具完成、
    /// 中断各自调 redrawGen/flushGen),同一个 redraw_region 来自按键时就是普通的。须已持锁。
    fn requestRedrawLocked(self: *RenderRegion, eff: event_mod.Effect) void {
        if (!eff.redraw_region or !self.inGeneration()) return;
        self.region_dirty = true;
        self.requestPaintLocked();
    }

    /// 一次普通重画请求:窗口内的请求合并成一帧,画的是到点那一刻的状态;没开合并窗口时当场画。
    /// 须已持锁。
    fn requestPaintLocked(self: *RenderRegion) void {
        if (self.merge) |*m| {
            if (m.sched.request(m.now_ms()) == .deferred) {
                self.armTimerLocked();
                return;
            }
        }
        self.paintLocked(.as_needed, "");
    }

    /// 画一帧——生成期所有写终端的绘制都经这里,也是合并窗口的 flush:攒下的 scrollback 文本
    /// (+ extra)写出(擦区 → 封口 → 文本 → 续接点),再按需重画区;一次 flush,区在屏时包成一个
    /// DEC 2026 同步帧。`.as_needed`:区原本在屏或被请求重画就重画,终端宽度还没停稳时只擦不画、
    /// 留到停稳后的那一帧;`.hidden`:只写文本,区擦掉不重画(马上要收起区的边界:leaveGenerating、
    /// 独占 overlay)。任一帧都满足待画请求。须已持锁。
    fn paintLocked(self: *RenderRegion, region: enum { as_needed, hidden }, extra: []const u8) void {
        const resized = self.observeResize();
        if (region == .as_needed and extra.len == 0) {
            if (self.resizedAwaitingCursor(resized)) {
                if (self.merge) |*m| m.sched.cancel();
                return;
            }
        } else {
            self.anchor.awaiting = null;
        }
        const wanted = region == .as_needed and (self.region_dirty or self.region_drawn) and
            self.gen_app != null and self.inGeneration();
        const draw = wanted and !self.resizeSettling();
        const held_off = wanted and !draw;
        self.region_dirty = held_off;
        const text = self.pending_scroll.items;
        if (text.len == 0 and extra.len == 0 and !draw and !(held_off and self.region_drawn)) {
            // 没有可画的(区不在、也没有文本):请求作废,但这不算一帧,不推后下一个窗口。
            if (self.merge) |*m| m.sched.cancel();
            return;
        }
        if (self.merge) |*m| m.sched.painted(m.now_ms());
        const w = &self.scratch.writer;
        self.resetScratch();
        // 擦/封口/画都写进这一份 scratch(frame_active 下它们不各自 flush),末尾一次呈现。
        self.frame_active = true;
        const framed = draw or self.region_drawn;
        if (framed) w.writeAll(ansi.sync.begin) catch {};
        if (held_off) self.eraseForResize() else if (self.region_drawn) self.eraseRegion();
        self.sealResizedLine();
        for ([_][]const u8{ text, extra }) |part| {
            if (part.len == 0) continue;
            w.writeAll(part) catch {};
            self.updatePendingTail(part);
            self.text_since_top = self.text_since_top.through(part, self.cols);
        }
        if (draw) self.drawGenRegion(self.gen_app.?);
        if (framed) w.writeAll(ansi.sync.end) catch {};
        self.frame_active = false;
        self.flushScratch();
        self.pending_scroll.clearRetainingCapacity();
    }

    /// 待画帧交给定时线程(首次推迟时惰性启动)。起不了线程就关掉合并窗口当场画:宁可多画,
    /// 不能让一帧永远等下去。须已持锁。
    fn armTimerLocked(self: *RenderRegion) void {
        const m = &(self.merge orelse return);
        if (!m.timer) return;
        if (m.thread == null) {
            m.thread = @import("metacodes-internal").platform.thread.spawn(.full, timerMain, .{self}) catch {
                self.merge = null;
                self.paintLocked(.as_needed, "");
                return;
            };
        }
        m.wake.signal();
    }

    /// 定时线程:睡到待画帧的期限,到点画掉。持锁运行,等待时经条件变量放锁。
    fn timerMain(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        while (self.merge) |*m| {
            if (m.stop) return;
            const deadline = m.sched.deadline() orelse {
                m.wake.wait(&self.mutex);
                continue;
            };
            const now = m.now_ms();
            if (now < deadline) {
                _ = m.wake.timedWait(&self.mutex, @intCast((deadline - now) * std.time.ns_per_ms));
                continue;
            }
            self.paintLocked(.as_needed, "");
        }
    }

    fn stopTimer(self: *RenderRegion) void {
        self.lock();
        var thread: ?std.Thread = null;
        if (self.merge) |*m| {
            m.stop = true;
            m.wake.signal();
            thread = m.thread;
            m.thread = null;
        }
        self.unlock();
        if (thread) |t| t.join();
    }

    /// 定时线程做的事:待画帧到期就画掉。返回是否画了(测试关掉线程、按假时钟手动推进)。
    pub fn pumpFrame(self: *RenderRegion) bool {
        self.lock();
        defer self.unlock();
        const m = &(self.merge orelse return false);
        if (!m.sched.due(m.now_ms())) return false;
        self.paintLocked(.as_needed, "");
        return true;
    }

    /// 立即通道(工具完成、中断):攒下的文本与区当场一帧画掉,窗口从这一帧重新算。
    pub fn flushGen(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        if (!self.inGeneration()) return;
        self.region_dirty = true;
        self.paintLocked(.as_needed, "");
    }

    /// 阶段切换的唯一入口(#330):经 dispatch 的 `.phase_change` 事件,旧阶段拥有的全部
    /// UiState——agent 列表、help、slash 高亮、Ctrl+X 前缀、粘贴提示、双击窗口、菜单关闭记录、
    /// picker、输入框投影、spinner、工具卡——随它的 payload 一起销毁。以前每个边界各自重置一份
    /// 清单(resetPhaseUi,#298),新加的状态得记得登记;现在状态放进阶段 payload 就归阶段所有。
    /// 须已持锁。
    fn changePhaseLocked(self: *RenderRegion, entry: ui_state_mod.PhaseEntry) void {
        _ = ui_mod.dispatch(&self.ui, .{ .phase_change = entry });
    }

    /// 一次输入读取开始。`catalog` 借用这次读取的 arena,在 endInput 时随阶段一起失效。
    /// 上一阶段(回复或上一次读取)打开的东西都已在它结束时关闭,不会吞掉这次读取的按键。
    pub fn beginInput(self: *RenderRegion, catalog: complete.SlashCatalog) void {
        self.lock();
        defer self.unlock();
        self.changePhaseLocked(.{ .input = .{ .slash_catalog = catalog } });
    }

    /// 一次输入读取结束:回 idle。幂等——不在输入期时(例如已经结束)什么也不做。
    pub fn endInput(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        if (self.ui.phase != .input) return;
        self.changePhaseLocked(.idle);
    }

    /// The model picker is the one widget the loop hands across a boundary
    /// (#220, through `app.pending_overlay`); it asks here just before the
    /// phase that owns the picker ends.
    pub fn pickerOpen(self: *RenderRegion) bool {
        self.lock();
        defer self.unlock();
        return self.pickerOpenLocked();
    }

    fn pickerOpenLocked(self: *const RenderRegion) bool {
        const ix = self.ui.interactionConst() orelse return false;
        return ix.picker_open;
    }

    pub fn escapeClosesOverlay(self: *RenderRegion) bool {
        self.lock();
        defer self.unlock();
        if (self.pickerOpenLocked() or self.helpOpen() or self.agentView() != .closed) return true;
        return ui_mod.suggestionMenuOpen(&self.ui) and !self.menusDismissed(self.editorView());
    }

    pub fn overlayTakesKeys(self: *RenderRegion) bool {
        self.lock();
        defer self.unlock();
        return self.pickerOpenLocked() or self.agentView() != .closed;
    }

    pub fn cancelCtrlXPrefix(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        const ix = self.ui.interaction() orelse return;
        ix.ctrl_x_armed = false;
    }

    fn helpOpen(self: *const RenderRegion) bool {
        const ix = self.ui.interactionConst() orelse return false;
        return ix.help_open;
    }

    fn agentView(self: *const RenderRegion) ui_state_mod.AgentView {
        const ix = self.ui.interactionConst() orelse return .closed;
        return ix.agents.view;
    }

    /// 当前阶段输入框的内容(输入期是 readLineRaw 的编辑器,生成期是 watcher 的);idle 时为空。
    fn editorView(self: *const RenderRegion) []const u8 {
        const ix = self.ui.interactionConst() orelse return "";
        return ix.editor.view;
    }

    fn slashCatalog(self: *const RenderRegion) complete.SlashCatalog {
        const ip = self.ui.inputPhaseConst() orelse return .builtin;
        return ip.slash_catalog;
    }

    fn slashSel(self: *const RenderRegion) usize {
        const ip = self.ui.inputPhaseConst() orelse return 0;
        return ip.slash_sel;
    }

    /// Esc 关掉的建议菜单(按草稿记)。建议菜单只在输入期存在,其它阶段一律视为关着。
    fn menusDismissed(self: *const RenderRegion, content: []const u8) bool {
        const ip = self.ui.inputPhaseConst() orelse return true;
        return ip.menu_dismissal.covers(content);
    }

    /// Idle tick: drop a double-press window that has run out. True when its
    /// hint was on screen and the frame must be redrawn without it.
    pub fn expirePress(self: *RenderRegion, now_ms: i64) bool {
        self.lock();
        defer self.unlock();
        const ip = self.ui.inputPhase() orelse return false;
        return ip.press.expire(now_ms);
    }

    fn exitHint(self: *const RenderRegion) ?[]const u8 {
        return ui_mod.exitHint(&self.ui);
    }

    fn aboveBoxNotice(self: *const RenderRegion) ?[]const u8 {
        return ui_mod.aboveBoxNotice(&self.ui);
    }

    pub fn deinit(self: *RenderRegion) void {
        _ = panic_target.cmpxchgStrong(self, null, .acq_rel, .acquire);
        self.stopTimer();
        self.pending_scroll.deinit(self.allocator);
        self.gen_editor.deinit(self.allocator);
        self.scratch.deinit();
        self.line_buf.deinit(self.allocator);
        self.md_buf.deinit(self.allocator);
        for (self.tbl_rows.items) |r| self.allocator.free(r);
        self.tbl_rows.deinit(self.allocator);
    }

    /// 设置输入态(loop 每次按键后调,再调 render):写当前阶段的编辑器投影。
    pub fn setInput(self: *RenderRegion, view: []const u8, cursor: usize) void {
        const ix = self.ui.interaction() orelse return;
        ix.editor = .{ .view = view, .cursor = cursor };
    }

    fn resetScratch(self: *RenderRegion) void {
        self.scratch.writer.end = 0;
    }

    /// 把 scratch 已写字节一次性输出。
    fn flushScratch(self: *RenderRegion) void {
        self.flush(self.scratch.written());
    }

    /// 写终端的唯一出口(走 std.debug.print → lockStdErr;设了 sink 则写 sink)。不分配:
    /// panic 钩子也经这里写(flushForPanic)。
    fn flush(self: *RenderRegion, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (self.sink) |out| {
            out.writeAll(bytes) catch {};
            return;
        }
        screen_mirror.feed(self.fd, bytes);
        std.debug.print("{s}", .{bytes});
    }

    /// 将终端字节交给唯一 Renderer 输出。
    /// TUI 路径不得绕过这里直接写 fd=2，否则固定区清理和正文会失去顺序保证。
    /// 调用方负责保证这不是一个未完成的固定区帧；若帧已打开，字节会并入当前帧。
    pub fn emitTerminal(self: *RenderRegion, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.lock();
        defer self.unlock();
        if (!self.frame_active and self.pending_scroll.items.len > 0) self.paintNowLocked();
        if (!self.frame_active) self.resetScratch();
        self.scratch.writer.writeAll(bytes) catch return;
        self.noteTextBelowTop(bytes);
        if (!self.frame_active) self.flushScratch();
    }

    /// 将格式化后的终端字节交给唯一 Renderer 输出，避免 TUI 调用点旁路
    /// std.debug.print。普通命令输出仍由 REPL 的非 TTY backend 负责。
    pub fn emitTerminalFmt(self: *RenderRegion, comptime fmt: []const u8, args: anytype) void {
        self.lock();
        defer self.unlock();
        if (!self.frame_active and self.pending_scroll.items.len > 0) self.paintNowLocked();
        if (!self.frame_active) self.resetScratch();
        const start = self.scratch.writer.end;
        self.scratch.writer.print(fmt, args) catch return;
        self.noteTextBelowTop(self.scratch.written()[start..]);
        if (!self.frame_active) self.flushScratch();
    }

    fn paintNowLocked(self: *RenderRegion) void {
        _ = self.observeResize();
        self.anchor.awaiting = null;
        self.paintLocked(.as_needed, "");
    }

    /// 将已经排版好的 scrollback 文本交给唯一 Renderer 输出。
    pub fn emitScrollback(self: *RenderRegion, bytes: []const u8) void {
        self.emitTerminal(bytes);
    }

    fn measureSize(self: *RenderRegion) bool {
        if (self.size_override orelse term.getSize(self.fd)) |sz| {
            const changed = sz.cols != self.cols or sz.rows != self.rows;
            self.cols = sz.cols;
            self.rows = sz.rows;
            if (changed) self.above_box_floor = 0;
            return changed;
        }
        return false;
    }

    fn observeSize(self: *RenderRegion) bool {
        const cols = self.cols;
        if (!self.measureSize()) return false;
        if (self.resize_settles_at != null or self.cols != cols) self.resize_settles_at = self.clock_ms() + resize_settle_ms;
        return true;
    }

    fn resizeSettling(self: *RenderRegion) bool {
        const settles_at = self.resize_settles_at orelse return false;
        if (self.clock_ms() < settles_at) return true;
        self.resize_settles_at = null;
        return false;
    }

    pub fn takeResizeSettled(self: *RenderRegion) bool {
        self.lock();
        defer self.unlock();
        const settles_at = self.resize_settles_at orelse return false;
        if (self.clock_ms() < settles_at) return false;
        self.resize_settles_at = null;
        return true;
    }

    pub fn resizeWaitMs(self: *RenderRegion, idle_ms: i32) i32 {
        self.lock();
        defer self.unlock();
        const now = self.clock_ms();
        var wait: i64 = idle_ms;
        if (self.resize_settles_at) |settles_at| wait = @min(wait, settles_at - now);
        if (self.anchor.awaiting) |asked| wait = @min(wait, asked.due_ms - now);
        return @intCast(std.math.clamp(wait, 0, idle_ms));
    }

    fn eraseForResize(self: *RenderRegion) void {
        if (self.inGeneration()) self.eraseRegion() else self.clearInner();
    }

    pub fn followResize(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        if (!self.inGeneration()) return;
        if (self.resizedAwaitingCursor(self.observeResize())) return;
        if (self.region_drawn and self.resizeSettling()) self.paintLocked(.as_needed, "");
    }

    fn resizedAwaitingCursor(self: *RenderRegion, resized: bool) bool {
        if (resized) self.askCursorAfterResize();
        return self.awaitingCursor();
    }

    fn askCursorAfterResize(self: *RenderRegion) void {
        if (!self.reflow_lowers_cursor or !(self.visible or self.region_drawn)) return;
        if (self.anchor.rowsBelow(self.cols, self.reflows) == 0) return;
        const now = self.clock_ms();
        if (!self.cursor_questions.mayAsk(now)) return;
        self.anchor.awaiting = .{ .due_ms = now + cursor_report_wait_ms, .rows = self.rows, .cols = self.cols };
        self.cursor_questions.ask(now);
        self.flush(ansi.cursor.query_position);
    }

    pub fn takeCursorReport(self: *RenderRegion, row: u16) bool {
        self.lock();
        defer self.unlock();
        switch (self.cursor_questions.take(self.clock_ms())) {
            .not_ours => return false,
            .stale => return true,
            .last => {},
        }
        const asked = self.anchor.awaiting orelse return true;
        const size = (self.size_override orelse term.getSize(self.fd)) orelse return true;
        if (size.rows != asked.rows or size.cols != asked.cols) return true;
        self.anchor.awaiting = null;
        self.anchor.lowered = self.anchor.lowering(size.cols, self.reflows, size.rows, row);
        self.paintAfterCursorWaitLocked();
        return true;
    }

    pub fn takeCursorReportTimeout(self: *RenderRegion) bool {
        self.lock();
        defer self.unlock();
        const asked = self.anchor.awaiting orelse return false;
        if (self.clock_ms() < asked.due_ms) return false;
        self.anchor.awaiting = null;
        self.paintAfterCursorWaitLocked();
        return true;
    }

    fn paintAfterCursorWaitLocked(self: *RenderRegion) void {
        if (!self.inGeneration()) return;
        if (self.region_drawn or self.region_dirty or self.pending_scroll.items.len > 0) self.paintLocked(.as_needed, "");
    }

    fn awaitingCursor(self: *RenderRegion) bool {
        const asked = self.anchor.awaiting orelse return false;
        if (self.clock_ms() < asked.due_ms) return true;
        self.anchor.awaiting = null;
        return false;
    }

    /// Move from the cursor of the last frame to column 1 of the region's top
    /// row. Callers measure the terminal first: the climb counts the rows the
    /// last frame takes at the current width (reflow.zig).
    fn climbToTop(self: *const RenderRegion, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var nbuf: [16]u8 = undefined;
        const up = self.anchor.climb(self.cols, self.reflows);
        if (up > 0) try w.writeAll(ansi.cursor.up(up, &nbuf));
        try w.writeAll("\r");
    }

    pub fn forgetKeptRows(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        self.above_box_floor = 0;
    }

    pub fn noteOutsideText(self: *RenderRegion, bytes: []const u8) void {
        self.lock();
        defer self.unlock();
        self.noteTextBelowTop(bytes);
    }

    fn noteTextBelowTop(self: *RenderRegion, bytes: []const u8) void {
        if (self.visible or self.region_drawn) return;
        self.text_since_top = self.text_since_top.through(bytes, self.cols);
    }

    fn takeTopDrop(self: *RenderRegion, sealed: bool) u16 {
        const down = self.text_since_top.rows +| @intFromBool(sealed);
        const drop = down -| @intFromBool(self.text_from_half_line);
        self.text_since_top = .{};
        self.text_from_half_line = false;
        return @intCast(@min(drop, std.math.maxInt(u16)));
    }

    fn padAboveBox(self: *RenderRegion, rows_start: usize, drop: u16, above_box: u16, rows: u16) u16 {
        const wanted = @min((self.above_box_floor -| drop) -| above_box, (self.rows -| box_floor_headroom) -| rows);
        const added = self.insertBlankRows(rows_start, wanted);
        self.above_box_floor = above_box +| added;
        return added;
    }

    fn insertBlankRows(self: *RenderRegion, at: usize, count: u16) u16 {
        if (count == 0) return 0;
        const w = &self.scratch.writer;
        const end = w.end;
        var added: u16 = 0;
        while (added < count) : (added += 1) {
            w.writeAll("\r\n") catch {
                w.end = end;
                return 0;
            };
        }
        std.mem.rotate(u8, w.buffer[at..w.end], end - at);
        return added;
    }

    /// Detect a terminal resize before any operation that relies on the
    /// cursor's pre-resize position. Scrollback reflow makes the saved
    /// `pending_col` stale; discard that continuation and seal the old line
    /// after the fixed region has been erased.
    fn observeResize(self: *RenderRegion) bool {
        if (!self.observeSize()) return false;
        if (self.inGeneration()) self.invalidateContinuationForResize();
        return true;
    }

    fn invalidateContinuationForResize(self: *RenderRegion) void {
        const had_pending = self.text_pending_newline or self.region_drawn_pending_nl;
        self.region_drawn_pending_nl = false;
        self.region_drawn_pending_col = 0;
        if (had_pending) {
            self.text_pending_newline = false;
            self.pending_col = 0;
            // A drawn region sits on the row after the half-line, and erasing
            // it without the snapshot leaves the cursor at that row's start:
            // the line is already sealed. Only a cursor still parked at the
            // half-line's end needs the deferred newline.
            self.resize_seal_pending = !self.region_drawn;
        }
    }

    /// Consume the newline deferred by observeResize. Callers invoke this only
    /// after eraseRegion has returned the cursor to the text stream, so the
    /// line is sealed without using the stale continuation column.
    fn sealResizedLine(self: *RenderRegion) void {
        if (!self.resize_seal_pending) return;
        if (!self.frame_active) self.resetScratch();
        self.scratch.writer.writeAll("\n") catch {};
        self.text_since_top = self.text_since_top.through("\n", self.cols);
        self.resize_seal_pending = false;
        if (!self.frame_active) self.flushScratch();
    }

    // =====================================================================
    // 输入期:cc 形态多行输入框(上边框 + ❯ 多行内容 + 下边框 + footer)
    // =====================================================================

    /// 重画固定区(输入期形态,复刻 Claude Code):
    ///   ╭──────────────────────────────╮   ← 上边框(round,mode 决定色)
    ///    ❯ 用户输入(可多行)                 ← 内容行,无左右竖线
    ///   ╰──────────────────────────────╯   ← 下边框
    ///    ? for shortcuts · shift+tab to cycle (mode)        N tokens   ← footer(dim)
    /// 不持锁版本(内部用);公开 render 持锁。输入期 wrapper。
    fn renderInner(self: *RenderRegion, app: *const app_mod.App) void {
        // 固定区的输入形态只属于输入期:idle 时没有输入框可画。
        const ip = self.ui.inputPhaseConst() orelse return;
        self.renderFrameInner(app, ip.interaction.editor.view, ip.interaction.editor.cursor);
    }

    /// 【仅输入期】重画输入框:上边框 + ❯content(多行)+ 下边框 + [slash 菜单] + footer。
    /// 输入期无 print(text) 滚动,故可安全用 anchor(光标实际所在区内行)回顶。
    /// 末尾把光标停在 content 供编辑,并记 anchor。
    /// TaskTab:输入框上方的面板(drawPanel):后台 subagent 进度树 + Task 清单。
    /// 无内容 → 不画,返回 0 行。
    fn drawTaskTab(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App) u16 {
        return self.drawPanel(w, app);
    }

    /// 输入框上方的多行面板(对齐 cc):agent 进度树(上)+ Task 清单(下)。
    /// 返回画出的行数。无内容 → 0 行。height_budget 限制总行数,绝不挤掉输入框。
    fn drawPanel(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App) u16 {
        // 行预算:终端高度留给 spinner/队列/边框/输入/footer(~8 行)后剩余给面板。
        const reserved: u16 = 8;
        const budget: u16 = if (self.rows > reserved) @min(self.rows - reserved, 12) else 0;
        if (budget == 0) return 0;
        var used: u16 = 0;

        // ---- Agent viewing(持久查看):view==.viewing 时主区(框上方 panel 位)换被查看 agent 的
        // **完整对话历史(output_buf 视口,可 PageUp/Dn 滚)** + 分隔线,替代进度树/task。
        // 下方 drawAgentSwitcher 列表仍画(共存)。viewing 视口预算独立放宽(不受上面 12 行限制):
        // 扣死 框(3) + footer(1) + switcher(空行1+main1+agent_count) + 分隔头(1) + 余量后,剩给视口。
        if (self.agentView() == .viewing) {
            // viewing 时回写 agent_count(供 dispatch ↑↓ 钳制 + 下面预算计算)。
            if (app.agentJobsPtr()) |reg| {
                const snaps = reg.snapshotJobsInScope(self.allocator, app.agentJobScope()) catch null;
                if (snaps) |s| {
                    self.ui.agent_count = s.len;
                    agent_job_registry.AgentJobRegistry.freeSnapshots(self.allocator, s);
                }
            }
            // viewing 视口预算:总行 rows - 框3 - footer1 - switcher(2+agent_count) - 分隔头1 - 余量1。
            const switcher_rows: u16 = 2 + @as(u16, @intCast(@min(self.ui.agent_count, 200)));
            const fixed_below: u16 = 3 + 1 + switcher_rows + 1 + 1; // 框+footer+switcher+分隔头+余量
            const view_budget: u16 = if (self.rows > fixed_below) self.rows - fixed_below else 0;
            used += self.drawAgentViewing(w, app, view_budget);
            return used;
        }

        used += self.drawTeamwork(w, budget - used);

        // ---- agent 进度树 ----
        // 用 App.agentJobsPtr()(指向 App 字段本身),不要 `if (app.agent_jobs) |reg|`
        // 捕获——那是值拷贝,listLock 会锁栈副本的 mutex 而非真 registry 的(race)。
        if (app.agentJobsPtr()) |reg| {
            const snaps = reg.snapshotJobsInScope(self.allocator, app.agentJobScope()) catch null;
            if (snaps) |s| {
                defer agent_job_registry.AgentJobRegistry.freeSnapshots(self.allocator, s);
                // agent_count 镜像回写(dispatch ↓/← 入口 + 选择钳制用,switcher 关闭时也更新)。
                self.ui.agent_count = s.len;
                if (s.len > 0) {
                    const tree = agent_tree.render(self.allocator, self.theme, s, util_time.nowMs()) catch null;
                    if (tree) |t| {
                        defer self.allocator.free(t);
                        used += self.writePanelLines(w, t, budget - used);
                    }
                }
            } else {
                self.ui.agent_count = 0;
            }
        }

        // ---- Task 清单 ----
        if (used < budget) {
            used += self.drawTaskList(w, app, budget - used);
        }
        return used;
    }

    fn drawTeamwork(self: *RenderRegion, w: *std.Io.Writer, max_lines: u16) u16 {
        const board = self.teamwork_board orelse return 0;
        self.teamwork_revision = board.currentRevision();
        var copy = (board.read(self.allocator) catch return 0) orelse return 0;
        defer copy.deinit();
        const snapshot = copy.snapshot();
        if (snapshot.phase.isTerminal()) return 0;
        const text = agent_tree.renderTeamwork(self.allocator, self.theme, snapshot, self.cols -| 1) catch return 0;
        defer self.allocator.free(text);
        return self.writePanelLines(w, text, max_lines);
    }

    pub fn teamworkChanged(self: *RenderRegion) bool {
        self.lock();
        defer self.unlock();
        const board = self.teamwork_board orelse return false;
        return board.currentRevision() != self.teamwork_revision;
    }

    /// 把多行文本(已含 ANSI)逐行写入区,每行前 clear.line + \r\n。最多 max_lines 行。
    fn writePanelLines(self: *RenderRegion, w: *std.Io.Writer, text: []const u8, max_lines: u16) u16 {
        _ = self;
        var n: u16 = 0;
        var pos: usize = 0;
        while (pos < text.len and n < max_lines) {
            const eol = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
            w.writeAll(ansi.clear.line) catch {};
            w.writeAll(text[pos..eol]) catch {};
            w.writeAll("\r\n") catch {};
            n += 1;
            pos = eol + 1;
        }
        return n;
    }

    /// Task 清单(◼ in_progress / ◻ pending / ✓ completed,completed 过 TTL 不显)。
    /// 超预算折叠为 `… +N more`,折叠时按 pickTaskRows 的优先级挑行。返回行数。
    fn drawTaskList(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App, max_lines: u16) u16 {
        if (max_lines == 0) return 0;
        if (!self.ui.panel.task_list_visible) return 0; // Ctrl+T 隐藏:不画 task 清单
        const tasks = app.tasks.tasks.items;
        const now = util_time.nowMs();

        var visible: usize = 0;
        for (tasks) |t| {
            if (taskRowVisible(t, now)) visible += 1;
        }
        if (visible == 0) return 0;

        // 行预算分配:可全显则全显(无省略号);否则留 1 行给省略号显 max_lines-1 条。
        // 边界:max_lines==1 且溢出 → 不留省略号行,直接显 1 条真任务(省略号吃掉唯一一行
        // 却 0 任务是信息量为零的退化,不可取)。
        const overflow = visible > max_lines;
        const cap: usize = if (!overflow) visible else if (max_lines >= 2) max_lines - 1 else 1;
        var pick_buf: [PANEL_TASK_ROWS_MAX]usize = undefined;
        const rows = pickTaskRows(tasks, now, cap, &pick_buf);

        var n: u16 = 0;
        const max_w: usize = if (self.cols > 6) self.cols - 6 else 8;
        for (rows) |index| {
            self.drawTaskRow(w, tasks[index], max_w);
            n += 1;
        }
        // 折叠提示:仅当还有预算行(n < max_lines)且确有未显条目时才画,
        // 否则会超预算(max_lines==1 时已显 1 条真任务,不再挤省略号行)。
        if (visible > rows.len and n < max_lines) {
            w.writeAll(ansi.clear.line) catch {};
            w.print("  {s}… +{d} more{s}", .{ self.theme.dim, visible - rows.len, self.theme.reset }) catch {};
            w.writeAll("\r\n") catch {};
            n += 1;
        }
        return n;
    }

    fn drawTaskRow(self: *RenderRegion, w: *std.Io.Writer, t: *const task_store.Task, max_w: usize) void {
        const icon: []const u8 = switch (t.status) {
            .in_progress => if (self.use_unicode) "◼" else "[*]",
            .pending => if (self.use_unicode) "◻" else "[ ]",
            .completed => if (self.use_unicode) "✓" else "[x]", // 勾:完成(对齐用户预期/真 cc todo done)
            .deleted => "",
        };
        const color: []const u8 = switch (t.status) {
            .in_progress => self.theme.warn,
            .pending => self.theme.dim,
            .completed => self.theme.success,
            .deleted => self.theme.dim,
        };
        const label = t.active_form orelse t.subject;
        const end = truncateToWidth(label, max_w);
        w.writeAll(ansi.clear.line) catch {};
        w.print("  {s}{s}{s} {s}", .{ color, icon, self.theme.reset, label[0..end] }) catch {};
        if (end < label.len) w.writeAll("…") catch {};
        w.writeAll("\r\n") catch {};
    }

    fn renderFrameInner(self: *RenderRegion, app: *const app_mod.App, content: []const u8, cursor: usize) void {
        if (self.resizedAwaitingCursor(self.observeSize())) return;
        if (self.resizeSettling()) return self.eraseForResize();
        const drop = self.takeTopDrop(false);
        const w = &self.scratch.writer;
        const own_frame = !self.frame_active;
        if (own_frame) {
            self.resetScratch();
            self.scratch.writer.writeAll(ansi.sync.begin) catch {};
            self.frame_active = true;
        }
        var nbuf: [16]u8 = undefined;

        // 1. hide + 回区顶 + 行首 + 清到屏底。相对上移 anchor.climb() 行:框画在屏底时帧内 \r\n
        // 会滚屏,相对位移随之滚动仍指向框顶;DECSC 存的绝对行不随滚屏移动,恢复会落在框顶下方
        // → 框叠框。终端变窄后上一帧的宽行已被重排成多行,climb 按新宽度数(reflow.zig),否则
        // 停在旧框里:框上方留旧横线、下方留旧 footer,每次 resize 各多一条。区是屏上最后的内容,
        // 区顶起一次 ED 0 清掉旧帧在新帧下方多出的行(收缩、重排都会多出来),不碰 scrollback。
        w.writeAll(ansi.cursor.hide) catch {};
        self.climbToTop(w) catch {};
        w.writeAll(ansi.clear.to_end_of_screen) catch {};
        const rows_start = self.scratch.writer.end;

        const inner_w: usize = self.innerWidth();
        const border_color = self.borderColor(app.permMode());

        // shell 模式(对齐 cc DIFF#3):buffer 以 `!` 开头 → 前缀 `!`(替 ❯),内容去掉 `!`、footer
        // 变 `! for shell mode`、placeholder 变。`! ` 与 `❯ ` 同宽(2 列),layout 用 body 不偏移。
        const shell = isShellMode(content);
        const body: []const u8 = if (shell) content[1..] else content;

        var vlines = VisualLines.init();
        layoutInput(body, &vlines, inner_w);

        var new_rows: u16 = 0;

        // -- TaskTab(可选,输入框上方 1 行)--
        const task_tab_rows = self.drawTaskTab(w, app);
        new_rows += task_tab_rows;

        // -- 框上方右对齐提示(对齐 cc):`Esc again to clear` / DIFF#9 `Ctrl+Y to paste deleted text`--
        if (self.aboveBoxNotice()) |hint| {
            w.writeAll(ansi.clear.line) catch {};
            const hw = displayWidth(hint);
            if (self.cols > hw) {
                var g: usize = 0;
                while (g < self.cols - hw) : (g += 1) w.writeAll(" ") catch {};
            }
            w.print("{s}{s}{s}", .{ self.theme.dim, hint, self.theme.reset }) catch {};
            w.writeAll("\r\n") catch {};
            new_rows += 1;
        }

        // -- 上边框 --
        w.writeAll(ansi.clear.line) catch {};
        self.drawBorderLine(w, border_color, true, inner_w);
        new_rows += 1;
        w.writeAll("\r\n") catch {};

        // -- 内容行(至少 1 行)--
        const content_rows = if (vlines.count == 0) 1 else vlines.count;
        var li: usize = 0;
        while (li < content_rows) : (li += 1) {
            w.writeAll(ansi.clear.line) catch {};
            if (li == 0) {
                // 前缀:shell 模式 `!`(warn 色,对齐 cc),否则 `❯`(accent)。
                if (shell) {
                    w.print("{s}{s} {s}", .{ self.theme.warn, "!", self.theme.reset }) catch {};
                } else {
                    w.print("{s}{s} {s}", .{ self.theme.accent, PROMPT_POINTER, self.theme.reset }) catch {};
                }
            } else {
                w.writeAll("  ") catch {};
            }
            if (li == 0 and body.len == 0) {
                // 空 body → 灰色 placeholder(对齐 cc:普通 `Try "fix typecheck errors"`,shell `Try "fix lint errors"`)。
                // (layoutInput 对空串也 push 一个 (0,0) 段 → vlines.count==1,故不能靠 li<vlines.count 判空。)
                const ph = if (shell) "Try \"fix lint errors\"" else "Try \"fix typecheck errors\"";
                w.print("{s}{s}{s}", .{ self.theme.dim, ph, self.theme.reset }) catch {};
            } else if (li < vlines.count) {
                const seg = vlines.slices[li];
                w.writeAll(body[seg.start..seg.end]) catch {};
            }
            new_rows += 1;
            w.writeAll("\r\n") catch {};
        }

        // -- 下边框 --
        w.writeAll(ansi.clear.line) catch {};
        self.drawBorderLine(w, border_color, false, inner_w);
        new_rows += 1;
        w.writeAll("\r\n") catch {};

        // -- issue #16 model picker:开着时独占菜单区。旧的 /model 与 /models 菜单
        //    占同一块屏幕位置,同时画会互相盖掉。--
        const picker_top: u16 = new_rows;
        const picker_rows: u16 = if (self.pickerOpenLocked())
            model_picker_view.render(&app.model_picker, w, self.theme, self.cols)
        else
            0;
        new_rows += picker_rows;
        // Menus the draft opens stay closed after Esc until the draft changes.
        const menus = picker_rows == 0 and !self.menusDismissed(content);
        // -- /models 两级菜单:账号 API key → 该 key 可用模型 --
        const models_menu_rows = if (menus) self.drawModelsPickerMenu(w, app, content) else 0;
        new_rows += models_menu_rows;
        // -- /model 服务端 catalog 菜单(输入 `/model` 后立即在底部显示候选,不等提交)--
        const model_menu_rows = if (menus and models_menu_rows == 0)
            self.drawModelCatalogMenu(w, app, content)
        else
            0;
        new_rows += model_menu_rows;
        // -- slash 命令菜单(`/` 前缀,在下边框与 footer 之间垂直列出)--
        if (menus and models_menu_rows == 0 and model_menu_rows == 0) new_rows += self.drawSlashMenu(w, content);
        // -- @-mention 文件菜单(`@token`,同位置;对齐 cc DIFF#5)--
        if (menus) new_rows += self.drawAtMenu(w, content, cursor);

        // -- footer 区:help_open 时原地展开快捷键菜单(非模态,对齐 cc);否则正常 footer 行 --
        if (self.helpOpen()) {
            // renderHelpLines 每行末尾 \r\n;行首 clear.line 由下方 RegionLineWriter 注入。
            var hlw = RegionLineWriter{ .inner = w };
            const hrows = ui_mod.renderHelpLines(&hlw, self.theme, self.cols) catch 0;
            new_rows += hrows;
            // renderHelpLines 末行也带 \r\n → 光标停在末行下一行行首,比 footer 分支多下移 1 行。
            // 补 up(1) 把光标拉回区内最后一行,与 footer 分支"光标停在区内最后一行"约定一致——
            // 否则下方 footer_row/anchor 全部偏移 1,下一帧回区顶少 1 行 → 顶边框残留。
            if (hrows > 0) w.writeAll(ansi.cursor.up(1, &nbuf)) catch {};
        } else {
            w.writeAll(ansi.clear.line) catch {};
            if (shell and self.exitHint() == null) {
                // shell 模式 footer:`! for bash mode`(对齐 cc PromptInputFooterLeftSide ModeIndicator,
                // mode==='bash' → `! for bash mode`;无 mode part / token)。
                w.print("{s}  ! for bash mode{s}", .{ self.theme.dim, self.theme.reset }) catch {};
            } else {
                self.drawFooter(w, app);
            }
            new_rows += 1;
        }

        // Agent switcher(区域2):footer 下方,占额外行。
        new_rows += self.drawAgentSwitcher(w, app);
        const padded = self.padAboveBox(rows_start, drop, 0, new_rows);
        // 此刻光标在 footer 行末 = 区内最后一行(行号 new_rows+padded-1)。比上一帧矮时下方的旧行
        // 已由开头的 ED 0 清掉。

        // 3. 光标移到内容行(区内行号:补白(padded) + TaskTab(0/1) + paste提示(0/1) + 上边框(1) + loc.vline)。
        // shell 模式:cursor 是相对完整 content(含 `!`)的;body 去掉了 `!` → body_cursor = cursor-1。
        const body_cursor: usize = if (shell and cursor > 0) cursor - 1 else cursor;
        const loc = RenderRegion.locateCursor(body, body_cursor, &vlines);
        const hint_rows: u16 = if (self.aboveBoxNotice() != null) 1 else 0;
        const caret = if (picker_rows > 0) model_picker_view.filterCaret(&app.model_picker, self.cols) else null;
        const target_row: u16 = if (caret) |c| picker_top + c.row else task_tab_rows + hint_rows + 1 + @as(u16, @intCast(loc.vline));
        // 最底行 = new_rows-1(footer + 可能的 agent switcher 行)。光标从最底回输入行,model picker 开着时回它的过滤框。
        const footer_row: u16 = new_rows - 1;
        if (footer_row > target_row) {
            w.writeAll(ansi.cursor.up(footer_row - target_row, &nbuf)) catch {};
        }
        w.writeAll(ansi.cursor.column(1, &nbuf)) catch {};
        const prefix_w: u32 = 2;
        const cursor_col: u16 = if (caret) |c| c.col else @intCast(prefix_w + loc.vcol);
        w.writeAll(ansi.cursor.forward(cursor_col, &nbuf)) catch {};

        // 4. show + 记不变式
        w.writeAll(ansi.cursor.show) catch {};

        self.prev_rows = new_rows + padded;
        self.anchor = reflow.Anchor.measure(self.scratch.written()[rows_start..], target_row + padded, cursor_col, self.cols);
        self.visible = true;
        if (own_frame) {
            self.frame_active = false;
            w.writeAll(ansi.sync.end) catch {};
            self.flushScratch();
        }
    }

    /// 边框色:恒 accent(bash 模式留待 → danger)。
    fn borderColor(self: *RenderRegion, mode: types.PermissionMode) []const u8 {
        // cc 输入框边框色恒为 promptBorder,不随 permission mode 变(仅 bash 模式例外,cc-zig 暂无)。
        // mode 的视觉区分全交给 footer 的 mode part(drawFooter + status_bar.modeColor)。
        _ = mode;
        return self.theme.accent;
    }

    /// 画一条横边框线。对齐 cc 2.1.x:输入框是上下两条**全宽水平线**(无圆角、无左右竖线),
    /// 内容行 `❯ text` 本就无侧竖线。top 参数保留(两条线视觉相同,语义上区分上/下)。
    fn drawBorderLine(self: *RenderRegion, w: *std.Io.Writer, color: []const u8, top: bool, inner_w: usize) void {
        _ = top;
        const th = self.theme;
        w.writeAll(color) catch {};
        var i: usize = 0;
        while (i < inner_w) : (i += 1) w.writeAll(th.box_h) catch {};
        w.writeAll(th.reset) catch {};
    }

    /// 画 slash 命令菜单(`/` 前缀且无空格时)。每行 `  /cmd [hint]   描述`。
    /// 选中项(输入期 slash_sel)命令名用 accent 高亮,其余 dim(对齐 cc:↑↓ 移高亮)。
    /// 匹配项多于 SLASH_MENU_MAX_ROWS 时按选中项滚动窗口,选中项永远可见;每行按终端宽截断,
    /// 保证"一项一行"(行数是导航与重画的前提)。skill 项在描述后标出来源层级 `(user)`。
    /// 返回新增行数(每行末尾 \r\n,光标停下一行行首供 footer 续画)。调用前光标停下边框下一行行首。
    fn drawSlashMenu(self: *RenderRegion, w: *std.Io.Writer, content: []const u8) u16 {
        const catalog = self.slashCatalog();
        const total = complete.slashFilterCount(catalog, content);
        if (total == 0) return 0;

        const th = self.theme;
        const max_rows: usize = SLASH_MENU_MAX_ROWS;
        const selected_idx = @min(self.slashSel(), total - 1);
        const first = if (selected_idx < max_rows) 0 else selected_idx + 1 - max_rows;
        const last = @min(total, first + max_rows);
        const cols: usize = if (self.cols > 4) self.cols else 80;

        // 名字列宽:可见窗口内最宽的 `/name [hint]`,封顶 32 列,至少 14 列(对齐旧布局)。
        var name_col: usize = 14;
        var index = first;
        while (index < last) : (index += 1) {
            const cmd = complete.slashNthMatch(catalog, content, index) orelse break;
            const width = displayWidth(cmd.name) + (if (cmd.hint.len != 0) 1 + displayWidth(cmd.hint) else 0) + 2;
            name_col = @max(name_col, @min(width, 32));
        }

        var rows: u16 = 0;
        index = first;
        while (index < last) : (index += 1) {
            const cmd = complete.slashNthMatch(catalog, content, index) orelse break;
            const selected = index == selected_idx;
            w.writeAll(ansi.clear.line) catch {};
            // 对齐 cc:固定 2 空格缩进,选中项命令名 accent,非选中 dim gray(仅颜色区分,不移位)。
            const name_color = if (selected) th.accent else th.dim;
            const desc_col = 2 + name_col;
            var used: usize = 2;
            w.print("  {s}", .{name_color}) catch {};
            used += writeClippedWidth(w, cmd.name, 30);
            w.writeAll(th.reset) catch {};
            if (cmd.hint.len != 0 and used + 2 < desc_col) {
                w.print(" {s}", .{th.dim}) catch {};
                used += 1;
                used += writeClippedWidth(w, cmd.hint, desc_col - used - 1);
                w.writeAll(th.reset) catch {};
            }
            if (used >= desc_col) {
                w.writeAll(" ") catch {};
                used += 1;
            }
            while (used < desc_col) : (used += 1) w.writeAll(" ") catch {};
            if (cols > used + 4) {
                var room = cols - used - 2;
                w.writeAll(th.dim) catch {};
                // A Skill names its tier after the description (Claude Code:
                // `Summarize a file (user)`); the tag is kept when the
                // description has to be cut.
                var tag_buf: [32]u8 = undefined;
                const tag = if (cmd.kind != .skill)
                    ""
                else
                    std.fmt.bufPrint(&tag_buf, " ({s})", .{if (cmd.source.len != 0) cmd.source else "skill"}) catch " (skill)";
                const tag_w = displayWidth(tag);
                if (room > tag_w + 4) room -= tag_w;
                _ = writeClippedWidth(w, cmd.desc, room);
                w.writeAll(tag) catch {};
                w.writeAll(th.reset) catch {};
            }
            w.writeAll("\r\n") catch {};
            rows += 1;
        }
        return rows;
    }

    fn drawModelsPickerMenu(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App, content: []const u8) u16 {
        if (!complete.modelsPickerLine(content)) return 0;
        if (app.models_picker_key_index == null) return self.drawApiKeyMenu(w, app);
        if (app.models_picker_model_index != null) return self.drawReasoningMenu(w, app);
        return self.drawModelCatalogMenuForTitle(w, app, "Models for selected API key");
    }

    fn drawReasoningMenu(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App) u16 {
        const th = self.theme;
        const entries = app.api_client.catalog.entries.items;
        const model_idx = app.models_picker_model_index orelse 0;
        const mask = if (model_idx < entries.len) entries[model_idx].reasoning_mask else 0;
        var efforts_buf: @import("metacodes-internal").api.catalog.ReasoningOptions = undefined;
        const efforts = @import("metacodes-internal").api.catalog.reasoningOptions(mask, &efforts_buf);
        var rows: u16 = 0;

        w.writeAll(ansi.clear.line) catch {};
        w.print("  {s}Reasoning effort{s}", .{ th.accent, th.reset }) catch {};
        if (model_idx < entries.len) {
            w.print(" {s}for {s}{s}", .{ th.dim, entries[model_idx].model_id, th.reset }) catch {};
        }
        w.writeAll("\r\n") catch {};
        rows += 1;

        // 标签用这条路由自己的词汇:目录只声明 max 的(Metask 网关 / GLM)顶档显示 max,
        // 不是内部枚举名 xhigh——用户选的是 provider 的档位。
        const vocabulary = if (model_idx < entries.len) entries[model_idx].effort_vocabulary else .neutral;
        const selected_idx = @min(self.slashSel(), efforts.len - 1);
        for (efforts, 0..) |effort, i| {
            const selected = i == selected_idx;
            const color = if (selected) th.accent else th.dim;
            w.writeAll(ansi.clear.line) catch {};
            w.print("  {s}{s} {s}{s}", .{ color, if (selected) ">" else " ", @import("metacodes-internal").api.catalog.effortLabel(vocabulary, effort), th.reset }) catch {};
            w.writeAll("\r\n") catch {};
            rows += 1;
        }
        return rows;
    }

    fn drawApiKeyMenu(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App) u16 {
        const th = self.theme;
        const entries = app.api_key_catalog.entries.items;
        var rows: u16 = 0;

        w.writeAll(ansi.clear.line) catch {};
        w.print("  {s}API keys for this account{s}", .{ th.accent, th.reset }) catch {};
        if (entries.len > 0) {
            w.print(" {s}({d}){s}", .{ th.dim, entries.len, th.reset }) catch {};
        } else if (app.apiKeyCatalogLoading()) {
            w.print(" {s}(loading){s}", .{ th.dim, th.reset }) catch {};
        } else {
            w.print(" {s}(unavailable){s}", .{ th.dim, th.reset }) catch {};
        }
        w.writeAll("\r\n") catch {};
        rows += 1;

        if (entries.len == 0 and app.apiKeyCatalogLoading()) {
            w.writeAll(ansi.clear.line) catch {};
            w.print("  {s}asking the account for its keys · esc closes{s}", .{ th.dim, th.reset }) catch {};
            w.writeAll("\r\n") catch {};
            return rows + 1;
        }

        if (entries.len == 0) {
            w.writeAll(ansi.clear.line) catch {};
            w.print("  {s}login with OAuth, or set {s} to the account API-key endpoint{s}", .{ th.dim, @import("metacodes-internal").api.api_keys.API_KEYS_URL_ENV, th.reset }) catch {};
            w.writeAll("\r\n") catch {};
            return rows + 1;
        }

        const selected_idx = @min(self.slashSel(), entries.len - 1);
        const window = complete.menuWindow(entries.len, selected_idx, complete.MODEL_MENU_MAX_ROWS);
        for (entries[window.top..window.end], window.top..) |entry, i| {
            const selected = i == selected_idx;
            const color = if (selected) th.accent else th.dim;
            w.writeAll(ansi.clear.line) catch {};
            w.print("  {s}{s} ", .{ color, if (selected) ">" else " " }) catch {};
            const reserve = if (entry.group.len > 0) @as(usize, 34) else @as(usize, 28);
            writeTruncatedWidth(w, entry.label, if (self.cols > reserve) self.cols - reserve else 16);
            if (entry.group.len > 0) {
                w.print("{s} {s}[", .{ th.reset, th.dim }) catch {};
                writeTruncatedWidth(w, entry.group, 24);
                w.writeAll("]") catch {};
            }
            w.print("{s} {s}...{s}{s}", .{ th.reset, th.dim, entry.suffix, th.reset }) catch {};
            w.writeAll("\r\n") catch {};
            rows += 1;
        }
        return rows + self.drawMenuPosition(w, selected_idx, entries.len);
    }

    /// `[n/m]` under a list menu longer than its window. Nothing for a list
    /// that fits. Returns the rows drawn.
    fn drawMenuPosition(self: *RenderRegion, w: *std.Io.Writer, selected: usize, len: usize) u16 {
        if (len <= complete.MODEL_MENU_MAX_ROWS) return 0;
        const th = self.theme;
        w.writeAll(ansi.clear.line) catch {};
        w.print("  {s}[{d}/{d}]{s}", .{ th.dim, selected + 1, len, th.reset }) catch {};
        w.writeAll("\r\n") catch {};
        return 1;
    }

    /// 输入框里正好是 `/model` 时,在下边框与 footer 之间显示启动期从服务端 `/v1/models`
    /// probe 到的模型列表。这里故意只读 server catalog,不把内置 fallback 伪装成服务端结果。
    fn drawModelCatalogMenu(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App, content: []const u8) u16 {
        const trimmed = std.mem.trim(u8, content, " \t\r\n");
        if (!std.mem.eql(u8, trimmed, "/model")) return 0;
        return self.drawModelCatalogMenuForTitle(w, app, "Models from server");
    }

    fn drawModelCatalogMenuForTitle(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App, title: []const u8) u16 {
        const th = self.theme;
        const entries = app.api_client.catalog.entries.items;
        var rows: u16 = 0;

        w.writeAll(ansi.clear.line) catch {};
        w.print("  {s}{s}{s}", .{ th.accent, title, th.reset }) catch {};
        if (entries.len > 0) {
            w.print(" {s}({d}){s}", .{ th.dim, entries.len, th.reset }) catch {};
        } else if (app.modelsRefreshRunning()) {
            w.print(" {s}(loading){s}", .{ th.dim, th.reset }) catch {};
        } else {
            w.print(" {s}(unavailable){s}", .{ th.dim, th.reset }) catch {};
        }
        w.writeAll("\r\n") catch {};
        rows += 1;

        if (entries.len == 0) {
            w.writeAll(ansi.clear.line) catch {};
            w.print("  {s}server model list unavailable; press Enter for local model groups{s}", .{ th.dim, th.reset }) catch {};
            w.writeAll("\r\n") catch {};
            return rows + 1;
        }

        const id_max: usize = if (self.cols > 42) self.cols - 42 else 24;
        const selected_idx = @min(self.slashSel(), entries.len - 1);
        const window = complete.menuWindow(entries.len, selected_idx, complete.MODEL_MENU_MAX_ROWS);
        for (entries[window.top..window.end], window.top..) |entry, i| {
            const selected = i == selected_idx;
            const current = std.mem.eql(u8, entry.model_id, app.activeModel());
            const color = if (selected or current) th.accent else th.dim;
            var caps_buf: [96]u8 = undefined;
            const caps = capabilityChips(app.config.provider_kind, entry.model_id, &caps_buf);

            w.writeAll(ansi.clear.line) catch {};
            w.print("  {s}{s}{s} ", .{ color, if (selected) ">" else " ", if (current) "*" else " " }) catch {};
            writeTruncatedWidth(w, entry.model_id, id_max);
            w.print("{s} {s}{s}", .{ th.reset, th.dim, model_command.groupForModel(entry.model_id) }) catch {};
            if (entry.max_input_tokens) |ctx| w.print(" ctx={d}", .{ctx}) catch {};
            if (entry.max_tokens) |out| w.print(" out={d}", .{out}) catch {};
            w.print(" {s}{s}", .{ caps, th.reset }) catch {};
            w.writeAll("\r\n") catch {};
            rows += 1;
        }
        return rows + self.drawMenuPosition(w, selected_idx, entries.len);
    }

    /// 画 @-mention 文件菜单(`@token`,下边框与 footer 之间)。每行 `+ <path>`(对齐 cc),
    /// 选中项(输入期 slash_sel)accent 高亮,其余 dim。候选来自 complete.atCandidates(文件路径)。
    /// 返回新增行数。alloc 失败/无候选返回 0(不弹)。
    fn drawAtMenu(self: *RenderRegion, w: *std.Io.Writer, content: []const u8, cursor: usize) u16 {
        if (!complete.atMenuActive(content, cursor)) return 0;
        var r = complete.atCandidates(self.allocator, content, cursor) catch return 0;
        defer r.deinit(self.allocator);
        if (r.candidates.len == 0) return 0;

        const th = self.theme;
        var rows: u16 = 0;
        const MAX_ROWS: u16 = 10;
        for (r.candidates, 0..) |cand, i| {
            if (rows >= MAX_ROWS) break;
            const selected = i == self.slashSel();
            w.writeAll(ansi.clear.line) catch {};
            // cc 文件项前缀 `+ `;选中 accent,非选中 dim。
            const color = if (selected) th.accent else th.dim;
            w.print("  {s}+ {s}{s}", .{ color, cand, th.reset }) catch {};
            w.writeAll("\r\n") catch {};
            rows += 1;
        }
        return rows;
    }

    /// footer(纯左对齐,对齐 cc:无右侧 token):
    ///   非 default → `{symbol} {title} on (shift+tab to cycle)`[生成期 ` · esc to interrupt`]
    ///   default → 生成期 `esc to interrupt` / 输入期 `? for shortcuts`
    /// mode part 用 modeColor 单独着色(acceptEdits→magenta/bypass·dontAsk→red/auto→yellow);
    /// 其余文字 dim。token 用量走 /cost,不进 footer。
    fn drawFooter(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App) void {
        const th = self.theme;
        // The footer is the region's last row and must never wrap: an
        // autowrapping terminal (every real one) spills a longer line onto rows
        // the region does not count, and at the bottom of the screen that
        // scroll pushes the region's top rows into the scrollback for good.
        // Everything stays inside cols - 1, like the MCP notice below.
        var room: usize = if (self.cols > 1) self.cols - 1 else 0;
        // An armed exit press takes the whole footer line (Claude Code).
        if (self.exitHint()) |text| {
            w.writeAll(th.dim) catch {};
            if (room > 0) {
                w.writeAll(" ") catch {};
                _ = writeClippedWidth(w, text, room - 1);
            }
            w.writeAll(th.reset) catch {};
            return;
        }
        const sb = @import("widget/status_bar.zig");
        // mode 真相源 = app.permission_ctx.mode(live):输入期与 config 同步,生成期 watcher
        // (Shift+Tab)直接写它 → spinner tick 重画即反映(修 #11 生成期不联动)。
        // self.ui.footer.mode 仅当 ctx 为 default 但 footer 被 .usage 喂过非默认值时兜底(罕见)。
        const live = app.permission_ctx.modeValue();
        const mode_pm = if (live != .default) live else self.ui.footer.mode;
        const sym = sb.modeSymbol(mode_pm);
        const title = sb.modeTitle(mode_pm);
        // 缓冲含粘贴占位符 `[Pasted text #N +M lines]`(空闲期)→ footer 整条换成
        // `paste again to expand`(对齐真 cc v2.1.172:连 mode part 一起替换),占位符删后自动复原。
        const paste_placeholder = !self.inGeneration() and
            std.mem.indexOf(u8, self.editorView(), "[Pasted text #") != null;
        const show_mode = title.len != 0 and !paste_placeholder; // default/prompt 或占位符态 → 不显 mode part

        // mode part 纯文本(用于宽度计算,不含 SGR)。cc 格式:非 default → `{sym} {title} on (shift+tab to cycle)`;
        // default → 无 mode part(下方 hint 显 `? for shortcuts`)。对齐 cc 真实 footer。
        var mode_buf: [96]u8 = undefined;
        const mode_plain = if (show_mode)
            (std.fmt.bufPrint(&mode_buf, " {s} {s} on (shift+tab to cycle)", .{ sym, title }) catch "")
        else
            "";
        // default 态显 `? for shortcuts`;非 default 已在 mode part 含 cycle 提示,hint 留空。
        // 生成期(self.inGeneration()):右接 `esc to interrupt`(对齐 cc:中断提示在 footer 非 spinner 行)。
        // cc 实测:非 default → `{mode part} · esc to interrupt`(有 `· ` 分隔);default → `esc to interrupt`。
        // agent 区域(对齐实拍 v2.1.168):
        //   生成期 + 有 running agent → 追加 ` · ↓ to manage`(进 switcher 选择)。
        //   空闲期 + 有 agent(running/done 均可查看)→ 追加 ` · ← for agents`。
        var has_running_agents = false;
        var has_any_agents = false;
        if (app.agentJobsPtr()) |reg| {
            // Same scope as the tree and switcher, so a main session handed
            // off with Ctrl+B keeps its `← for agents` entry (#219).
            const scope = app.agentJobScope();
            has_running_agents = reg.runningCountInScope(scope) > 0;
            has_any_agents = reg.totalCountInScope(scope) > 0;
        }
        var hint_buf: [96]u8 = undefined;
        const hint: []const u8 = blk: {
            if (self.inGeneration()) {
                const base = if (show_mode) " · esc to interrupt" else " esc to interrupt";
                if (has_running_agents) {
                    break :blk std.fmt.bufPrint(&hint_buf, "{s} · ↓ to manage", .{base}) catch base;
                }
                break :blk base;
            }
            // 空闲期。
            // 占位符态:整条 footer = `paste again to expand`(show_mode 已被置 false)。
            if (paste_placeholder) break :blk " paste again to expand";
            // 多行编辑中:显示当前终端的换行方式(对齐真 cc getNewlineInstructions,按 cc-zig 实际能力:
            // 白名单终端 shift+⏎,Apple Terminal 等 \+⏎)。提示最有用时=正在组多行。
            const multiline = std.mem.indexOfScalar(u8, self.editorView(), '\n') != null;
            if (multiline) {
                break :blk std.fmt.bufPrint(&hint_buf, "  {s}", .{input.newlineHint()}) catch " ? for shortcuts";
            }
            // `?` and `←` only act on an empty prompt, so a draft hides both
            // hints (Claude Code).
            if (self.editorView().len != 0) break :blk "";
            const base = if (show_mode) "" else " ? for shortcuts";
            if (has_any_agents) {
                break :blk std.fmt.bufPrint(&hint_buf, "{s} · ← for agents", .{base}) catch base;
            }
            break :blk base;
        };

        // 写:mode part 用 modeColor 着色,其余 dim。cc footer 纯左对齐快捷键,**无右侧 token**
        // (对齐 cc:footer 行只左对齐文案;token 用量走 /cost)。
        if (show_mode) {
            w.writeAll(sb.modeColor(th, mode_pm)) catch {};
            room -= writeClippedWidth(w, mode_plain, room);
            w.writeAll(th.reset) catch {};
        }
        w.writeAll(th.dim) catch {};
        room -= writeClippedWidth(w, hint, room);
        w.writeAll(th.reset) catch {};

        // MCP servers connecting in the background, then the ones that
        // failed (Claude Code's "1 MCP server failed · /mcp"). It is not a
        // key hint, so a draft keeps it; it is dropped when it does not fit
        // on the line, which must never wrap.
        var notice_buf: [96]u8 = undefined;
        const mcp_startup = @import("metacodes-runner").app.mcp_startup;
        if (mcp_startup.notice(app.mcp_status.snapshot(), &notice_buf)) |n| {
            const lead: []const u8 = if (mode_plain.len == 0 and hint.len == 0) " " else " · ";
            const used = term.displayWidth(mode_plain) + term.displayWidth(hint);
            const need = term.displayWidth(lead) + term.displayWidth(n.text);
            if (used + need < self.cols) {
                w.writeAll(th.dim) catch {};
                w.writeAll(lead) catch {};
                w.writeAll(switch (n.tone) {
                    .progress => th.dim,
                    .warning => th.warn,
                    .failure => th.danger,
                }) catch {};
                w.writeAll(n.text) catch {};
                w.writeAll(th.reset) catch {};
            }
        }
    }

    /// Replace the generating spinner's verb (a turn that first waits on
    /// something names it); returns the verb it replaced.
    pub fn setSpinnerVerb(self: *RenderRegion, verb: []const u8) []const u8 {
        self.lock();
        defer self.unlock();
        const g = self.ui.generatingPhase() orelse return ""; // 只有生成期有 spinner
        const previous = g.spinner.verb;
        g.spinner.verb = verb;
        return previous;
    }

    /// Agent viewing 帧(区域2 持久查看):view==.viewing 时画在**输入框上方**(替代 panel 位置)——
    /// 一行右对齐分隔 label `──── <desc> ──` + **被查看 subagent 的完整对话历史视口**(output_buf,
    /// 可 PageUp/Dn 滚)。对齐真 cc v2.1.169/170 实拍金标准:viewing 主区整体换成被查看 subagent
    /// 的对话(prompt + 助手文本 + 工具行)。被查看对象由 viewing_id 解析(Enter 提交,↑↓ 不动)。
    /// viewing_committed=false 时落定 viewing_id;view_top_at_bottom/越界由本函数 clamp。返回画的行数。
    fn drawAgentViewing(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App, budget: u16) u16 {
        const ix = self.ui.interaction() orelse return 0;
        const ag = &ix.agents;
        if (ag.view != .viewing) return 0;
        if (budget == 0) return 0;
        const reg = app.agentJobsPtr() orelse return 0;
        const sel = ag.sel;
        const th = self.theme;
        const snaps = reg.snapshotJobsInScope(self.allocator, app.agentJobScope()) catch return 0;
        defer agent_job_registry.AgentJobRegistry.freeSnapshots(self.allocator, snaps);

        // viewing_id 落定(Enter 触发的 reconcile):未 committed 时把当前 sel 对应 agent 的 id 拷入。
        if (!ag.viewing_committed and sel > 0 and sel - 1 < snaps.len) {
            ag.commitViewingId(snaps[sel - 1].id);
        }
        // 按已落定的 viewing_id 找被查看 agent 的 desc + id(非 sel —— ↑↓ 移光标不切被查看对象)。
        const vid = ag.viewingIdSlice();
        if (vid.len == 0) return 0;
        var desc: []const u8 = "";
        var found = false;
        for (snaps) |s| {
            if (std.mem.eql(u8, s.id, vid)) {
                desc = s.desc;
                found = true;
                break;
            }
        }
        if (!found) return 0; // 被查看 agent 已消失(完成/停止移除)→ 不画

        const cols: usize = if (self.ui.cols > 4) self.ui.cols else 80;
        // ── 分隔线头:`──────── <desc> ──`(右对齐 desc)。
        w.writeAll(ansi.clear.line) catch {};
        w.writeAll(th.dim) catch {};
        {
            const dw = displayWidth(desc);
            const pad = if (cols > dw + 4) cols - dw - 4 else 0;
            var i: usize = 0;
            while (i < pad) : (i += 1) w.writeAll("─") catch {};
            w.print(" {s} ──", .{desc}) catch {};
        }
        w.writeAll(th.reset) catch {};
        w.writeAll("\r\n") catch {};
        var rows: u16 = 1;

        // ── output_buf 对话视口(budget-1 行,分隔头占 1 行)。
        const view_rows: u16 = if (budget > 1) budget - 1 else 0;
        if (view_rows == 0) return rows;

        const out = (reg.copyOutputBufInScope(vid, self.allocator, app.agentJobScope()) catch null) orelse {
            // 无 output_buf(刚起未产出)→ 占位一行。
            w.writeAll(ansi.clear.line) catch {};
            w.print("  {s}(no output yet){s}", .{ th.dim, th.reset }) catch {};
            w.writeAll("\r\n") catch {};
            return rows + 1;
        };
        defer self.allocator.free(out);

        // view_top clamp:max_top = max(0, total_lines - view_rows)。at_bottom 落定到 max_top。
        const total = countOutputLines(out);
        const max_top: usize = if (total > view_rows) total - view_rows else 0;
        if (ag.view_top_at_bottom) {
            ag.view_top = max_top;
            ag.view_top_at_bottom = false;
        } else if (ag.view_top > max_top) {
            ag.view_top = max_top; // PageDn 越界自愈
        }
        rows += drawOutputWindow(w, out, ag.view_top, view_rows, cols, th);
        return rows;
    }

    /// Agent switcher 列表(区域2,footer 下方)。对齐 cc v2.1.168 实拍:
    ///   <空行>
    ///   ⏺ main                              ↑/↓ to select · Enter to view
    ///   ◯ Explore  Summarize mod0.py                                  3s
    /// 仅当 ui.agents.view != .closed 时画。返回画的行数(供 new_rows 累加)。
    /// 每行前置 `\r\n` + clear(承接 footer 行末光标);caller 据返回行数算几何。
    fn drawAgentSwitcher(self: *RenderRegion, w: *std.Io.Writer, app: *const app_mod.App) u16 {
        const ix = self.ui.interaction() orelse return 0;
        if (ix.agents.view == .closed) return 0;
        const reg = app.agentJobsPtr() orelse return 0;
        const th = self.theme;
        const snaps = reg.snapshotJobsInScope(self.allocator, app.agentJobScope()) catch return 0;
        defer agent_job_registry.AgentJobRegistry.freeSnapshots(self.allocator, snaps);

        const cols: usize = if (self.ui.cols > 4) self.ui.cols else 80;
        const ag = &ix.agents;
        var rows: u16 = 0;

        // 空行分隔(footer 与 switcher 间)。
        w.writeAll("\r\n") catch {};
        w.writeAll(ansi.clear.line) catch {};
        rows += 1;

        // 行 0:main。marker ⏺(在 main 视图)/◯(在看 agent)。右对齐 hint 随选择目标变。
        const main_selected = ag.selection_active and ag.sel == 0;
        const viewing = ag.view == .viewing;
        {
            w.writeAll("\r\n") catch {};
            w.writeAll(ansi.clear.line) catch {};
            // 选择光标 ❯(选中行左侧)。
            if (main_selected) {
                w.print("{s}❯ {s}", .{ th.accent, th.reset }) catch {};
            } else {
                w.writeAll("  ") catch {};
            }
            const marker = if (viewing) "◯" else "⏺";
            const mc = if (viewing) th.dim else th.accent;
            w.print("{s}{s}{s} main", .{ mc, marker, th.reset }) catch {};
            // 右对齐 hint。
            const hint = if (ag.selection_active and ag.sel > 0)
                "Enter to view · x to stop · ctrl+x ctrl+k to stop all agents"
            else
                "↑/↓ to select · Enter to view";
            const left_w: usize = (if (main_selected) @as(usize, 4) else 2) + 1 + 5; // ❯/space + marker + " main"
            const hint_w = displayWidth(hint);
            if (cols > left_w + hint_w + 1) {
                const pad = cols - left_w - hint_w;
                var i: usize = 0;
                while (i < pad) : (i += 1) w.writeAll(" ") catch {};
            } else {
                w.writeAll(" ") catch {};
            }
            w.print("{s}{s}{s}", .{ th.dim, hint, th.reset }) catch {};
            rows += 1;
        }

        // 行 1..N:每个 agent。marker ◯(普通)/⏺(被查看)。`<Type>  <desc>` + 右对齐 `Ns`。
        const now = util_time.nowMs();
        for (snaps, 0..) |s, idx| {
            const sel_row = idx + 1;
            const is_selected = ag.selection_active and ag.sel == sel_row;
            // viewing 时被查看 agent(marker ⏺)= viewing_id 命中(Enter 提交,非 sel)。
            // ↑↓ 移 ❯(is_selected)不改 ⏺;只有 Enter 重新落定 viewing_id 才切 ⏺。
            const is_viewed = viewing and std.mem.eql(u8, s.id, ag.viewingIdSlice());
            w.writeAll("\r\n") catch {};
            w.writeAll(ansi.clear.line) catch {};
            if (is_selected) {
                w.print("{s}❯ {s}", .{ th.accent, th.reset }) catch {};
            } else {
                w.writeAll("  ") catch {};
            }
            const marker = if (is_viewed) "⏺" else "◯";
            w.print("{s}{s}{s} ", .{ th.dim, marker, th.reset }) catch {};
            // <Type>  <desc>。
            const elapsed_s: i64 = if (s.started_ms != 0) @divTrunc(@max(now - s.started_ms, 0), 1000) else 0;
            var es_buf: [16]u8 = undefined;
            const es = std.fmt.bufPrint(&es_buf, "{d}s", .{elapsed_s}) catch "0s";
            // 左侧文本宽度估算(marker 2 + cursor 2 + type + 2sp + desc)。
            const type_w = displayWidth(s.agent_type);
            const desc_w = displayWidth(s.desc);
            w.print("{s}{s}{s}  {s}", .{ th.accent, s.agent_type, th.reset, s.desc }) catch {};
            const left_w: usize = 2 + 2 + type_w + 2 + desc_w;
            const es_w = displayWidth(es);
            if (cols > left_w + es_w + 1) {
                const pad = cols - left_w - es_w;
                var i: usize = 0;
                while (i < pad) : (i += 1) w.writeAll(" ") catch {};
            } else {
                w.writeAll(" ") catch {};
            }
            w.print("{s}{s}{s}", .{ th.dim, es, th.reset }) catch {};
            rows += 1;
        }

        // agent_count 镜像回写(dispatch ↓ 选择钳制用)。
        self.ui.agent_count = snaps.len;
        return rows;
    }

    /// 把 view 切成 visual lines(逻辑行按 \n,再按 inner_w 软折行)。纯函数(不读 self 字段)。
    fn layoutInput(view: []const u8, out: *VisualLines, inner_w: usize) void {
        const avail: usize = if (inner_w > 3) inner_w - 3 else 1; // 减去 "❯ " 前缀宽 + 余量
        var line_start: usize = 0;
        var col: usize = 0;
        var i: usize = 0;
        while (i < view.len) {
            if (view[i] == '\n') {
                out.push(line_start, i);
                i += 1;
                line_start = i;
                col = 0;
                continue;
            }
            const nb = nextCharBytes(view, i);
            const cw = displayWidth(view[i .. i + nb]);
            if (col + cw > avail and i > line_start) {
                out.push(line_start, i);
                line_start = i;
                col = 0;
            }
            col += cw;
            i += nb;
        }
        out.push(line_start, view.len);
    }

    const CursorLoc = struct { vline: usize, vcol: usize };

    /// 算光标(byte offset)落在第几 visual line、该行第几显示列。纯函数。
    fn locateCursor(view: []const u8, cursor: usize, vlines: *const VisualLines) CursorLoc {
        const cur = cursor;
        var vi: usize = 0;
        while (vi < vlines.count) : (vi += 1) {
            const seg = vlines.slices[vi];
            // 光标在本段内(含段末;最后一段含 view.len)。
            // 非末段:若段末是 \n(逻辑换行),cur==seg.end 归本段(=行尾,光标在 \n 前);
            // 若段末是软折点(无 \n,下段从同 byte 起),cur==seg.end 归下段行首(col 0),故不含。
            const ends_in_nl = seg.end < view.len and view[seg.end] == '\n';
            const seg_end_incl = if (vi == vlines.count - 1 or ends_in_nl) seg.end + 1 else seg.end;
            if (cur >= seg.start and cur < seg_end_incl) {
                const vcol = displayWidth(view[seg.start..@min(cur, seg.end)]);
                return .{ .vline = vi, .vcol = vcol };
            }
        }
        return .{ .vline = 0, .vcol = 0 };
    }

    /// locateCursor 的逆:给定目标 visual line + 目标显示列(goal_vcol),返回落点 byte offset。
    /// 纯函数。竖移(up/down)用——保 goal column,clamp 到目标行宽,返回恒为字符边界。
    /// 约定与 locateCursor 一致:返回「光标所在字符左缘列 >= goal_vcol」的首个字符的 byte index;
    /// 走到段末未达 goal → 返段末(seg.end)= 该可视行尾(\n 前 / 软折点)。
    fn offsetForVisualPos(view: []const u8, vlines: *const VisualLines, target_vline: usize, goal_vcol: usize) usize {
        if (vlines.count == 0) return 0;
        const vi = @min(target_vline, vlines.count - 1);
        const seg = vlines.slices[vi];
        var i = seg.start;
        var col: usize = 0;
        while (i < seg.end) {
            if (col >= goal_vcol) return i;
            const nb = nextCharBytes(view, i);
            col += displayWidth(view[i .. i + nb]);
            i += nb;
        }
        return seg.end; // clamp 到可视行尾
    }

    /// 输入框内宽(单一真相源:与 renderInput/renderGenerating 的 inner_w 完全一致)。
    fn innerWidth(self: *const RenderRegion) usize {
        return if (self.cols > 4) self.cols - 1 else 40;
    }

    pub const VMoveResult = struct { moved: bool, cursor: usize, goal_vcol: usize };

    /// up/down 在多行/软折缓冲里做【可视行】竖移(对齐真 cc v2.1.172)。
    /// moved=false 表示光标已在首/末可视行边界(调用方据此回退历史导航)。
    /// 否则返回新 cursor(byte offset)+ 保留/初始化的 goal_vcol。
    /// 用 self.cols 算 inner_w(故须在 RenderRegion 上而非纯 dispatch);持锁读 cols。
    pub fn tryVerticalMove(self: *RenderRegion, input_view: []const u8, cursor: usize, cur_goal: ?usize, dir_down: bool) VMoveResult {
        self.lock();
        const inner_w = self.innerWidth();
        self.unlock();
        var vlines = VisualLines.init();
        layoutInput(input_view, &vlines, inner_w);
        const loc = locateCursor(input_view, cursor, &vlines);
        // 边界:末行 down / 首行 up → 不动,回退历史。
        if (dir_down and loc.vline + 1 >= vlines.count) return .{ .moved = false, .cursor = cursor, .goal_vcol = loc.vcol };
        if (!dir_down and loc.vline == 0) return .{ .moved = false, .cursor = cursor, .goal_vcol = loc.vcol };
        const goal = cur_goal orelse loc.vcol;
        const target = if (dir_down) loc.vline + 1 else loc.vline - 1;
        const new_cursor = offsetForVisualPos(input_view, &vlines, target, goal);
        return .{ .moved = true, .cursor = new_cursor, .goal_vcol = goal };
    }

    /// 公开重画(持锁)。输入期调用。
    pub fn render(self: *RenderRegion, app: *const app_mod.App) void {
        self.lock();
        defer self.unlock();
        if (self.inGeneration()) return; // 生成期不画多行区
        self.renderInner(app);
    }

    /// 阶段1:输入期按键先经 dispatch(锁内改 UiState + 据 Effect 重画)。
    /// 调用方(readLineRaw)在调用前应经 setInput 同步编辑器投影(供 dispatch 判断"空 buffer + ?")。
    /// conv 供 transcript overlay 生成 lines。返回 Effect.action 供主循环决定是否喂 LineEditor。
    pub fn applyEvent(
        self: *RenderRegion,
        app: *const app_mod.App,
        conv: *const Conversation,
        ev: event_mod.Event,
    ) event_mod.Effect {
        self.lock();
        defer self.unlock();
        _ = conv;
        const eff = ui_mod.dispatch(&self.ui, ev);
        // transcript 现走 alt-screen viewer(Ctrl+O → dispatch 上抛 .open_transcript,
        // 调用方进 alt-screen),不再嵌入式渲染。此处只处理输入框固定区重画。
        if (eff.redraw_region and self.ui.phase == .input) {
            self.renderInner(app);
        }
        return eff;
    }

    /// 生成期按键分流(对应输入期 applyEvent,持锁)。watcher 线程调:同步 editor 投影 →
    /// dispatch(复用输入期同一份 `?`/help/Ctrl+O 语义)→ 重画走 drawGenRegion。
    /// 返回 Effect 供 watcher 决定是否喂 LineEditor / 执行 .open_transcript 等上抛动作。
    pub fn applyGenKey(
        self: *RenderRegion,
        app: *const app_mod.App,
        conv: *const Conversation,
        key: input.Key,
        pasted: bool,
        ed_view: []const u8,
        ed_cursor: usize,
    ) event_mod.Effect {
        self.lock();
        defer self.unlock();
        if (!self.inGeneration()) return .{};
        _ = conv;
        // dispatch 判"空 buffer + ?"依赖 editor 投影,调前同步 watcher 的 LineEditor 视图。
        self.setGenEditorLocked(ed_view, ed_cursor);
        _ = app;
        const eff = ui_mod.dispatch(&self.ui, .{ .key = .{ .key = key, .pasted = pasted } });
        self.requestRedrawLocked(eff);
        return eff;
    }

    /// 否则收缩时新帧短行会留旧帧残字。薄 writer 适配 ui.render 的 anytype 接口。
    const RegionLineWriter = struct {
        inner: *std.Io.Writer,
        at_line_start: bool = true,
        pub fn writeAll(self: *RegionLineWriter, bytes: []const u8) !void {
            if (self.at_line_start and bytes.len > 0) {
                try self.inner.writeAll(ansi.clear.line);
                self.at_line_start = false;
            }
            try self.inner.writeAll(bytes);
            if (bytes.len > 0 and bytes[bytes.len - 1] == '\n') self.at_line_start = true;
        }
        pub fn print(self: *RegionLineWriter, comptime fmt: []const u8, args: anytype) !void {
            var buf: [4096]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
            try self.writeAll(s);
        }
    };

    /// 擦掉固定区,光标回区顶第一行行首,prev_rows=0。
    /// 供"消息穿过协议"的 beginMessage 及退出清理用。
    pub fn clear(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        self.clearInner();
    }

    fn clearInner(self: *RenderRegion) void {
        if (self.prev_rows == 0 and !self.visible) return;
        const w = &self.scratch.writer;
        const own_frame = !self.frame_active;
        if (own_frame) {
            self.resetScratch();
            w.writeAll(ansi.sync.begin) catch {};
            self.frame_active = true;
        }
        w.writeAll(ansi.cursor.hide) catch {};
        // 回区顶:光标当前在区内第 anchor.rows_above 行(不一定最后一行)。相对上移,随滚屏有效。
        // 提交可能紧跟在 resize 之后、重画之前:先量尺寸,climb 才按终端现在的宽度数行。
        _ = self.observeSize();
        self.climbToTop(w) catch {};
        // 光标已在固定区顶行。一次 ED 0 清到屏底,不逐行用 \r\n/CUU 穿过屏幕底部;
        // Windows Console 在逐行移动时可能把旧顶线脱离固定区,进入后续 scrollback。
        // ED 0 不写换行,也不会清除 scrollback。光标留在区顶第一行行首——后续消息从这里打。
        w.writeAll(ansi.clear.to_end_of_screen) catch {};
        w.writeAll(ansi.cursor.show) catch {};

        self.prev_rows = 0;
        self.anchor = .{};
        self.visible = false;
        self.text_since_top = .{};
        self.text_from_half_line = false;
        if (own_frame) {
            self.frame_active = false;
            w.writeAll(ansi.sync.end) catch {};
            self.flushScratch();
        }
    }

    /// Ctrl+L, `/clear` and `/resume` start the visible screen over: erase the
    /// region the way its phase drew it, then ED 2 and home, in one DEC 2026
    /// frame. A generating region is drawn again in the same frame; the input
    /// box stays erased until the caller renders it (Ctrl+L) or the next read
    /// does (`/clear`, `/resume` print first). ED 2 clears the screen and
    /// leaves the scrollback in place; ED 3 would wipe it, the user's history
    /// from before the session included, and is never sent. This is the one
    /// place in apps/cli/src/repl that erases more than ED 0 (doc/TUI_VIEWPORT_OWNERSHIP.md).
    pub fn resetScreen(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        // Text the merge window still holds arrived before the reset: it goes
        // out first (with the region hidden), not onto the cleared screen (#328).
        self.paintLocked(.hidden, "");
        self.resetScratch();
        self.scratch.writer.writeAll(ansi.sync.begin) catch {};
        self.frame_active = true;
        self.resetScreenInFrame();
        self.frame_active = false;
        self.scratch.writer.writeAll(ansi.sync.end) catch {};
        self.flushScratch();
        // The reset redrew the generating region with the current state, which
        // is what a pending frame would have shown, unless a resize that has
        // not settled held it off.
        if (self.inGeneration()) {
            self.region_dirty = !self.region_drawn;
            if (self.merge) |*m| m.sched.painted(m.now_ms());
        }
    }

    fn resetScreenInFrame(self: *RenderRegion) void {
        if (self.inGeneration()) {
            _ = self.observeResize(); // the climb counts rows at the current width
            self.eraseRegion();
        } else {
            self.clearInner();
        }
        self.scratch.writer.writeAll(ansi.clear.screen_and_home) catch {};
        self.above_box_floor = 0;
        self.text_since_top = .{};
        self.text_from_half_line = false;
        // The half-line went with the screen. Continuing it would start the
        // next text at the old column of an empty top row.
        self.text_pending_newline = false;
        self.pending_col = 0;
        self.region_drawn_pending_nl = false;
        self.region_drawn_pending_col = 0;
        self.resize_seal_pending = false;
        if (self.inGeneration() and !self.resizeSettling()) {
            if (self.gen_app) |a| self.drawGenRegion(a);
        }
    }

    // =====================================================================
    // 生成期:文本零重绘 + 区(spinner+输入框+footer)按事件节流重画
    // =====================================================================

    /// 进入生成期:擦掉输入期框,选 verb,绑定待发送队列。不立即画(等首个 tick / 文本)。
    pub fn enterGenerating(self: *RenderRegion, app: *const app_mod.App, queue: ?*msg_queue.MsgQueue) void {
        self.lock();
        defer self.unlock();
        self.clearInner(); // 擦掉输入期框,光标回区顶行首(文本续接点)
        self.applyThemeLocked(session_theme.theme); // 共享 region:/theme 可能在上一轮输入期间换过主题
        // 新的回复阶段:spinner、工具卡、输入框、help、agent 列表都从零开始(上一阶段的已随它关闭)。
        const now = util_time.nowMs();
        self.changePhaseLocked(.{ .generating = .{ .verb = verbs.pick(@intCast(now & 0xffff)), .start_ms = now } });
        self.gen_app = app; // 供 writeGenText print 后重画区
        self.gen_queue = queue;
        self.line_buf.clearRetainingCapacity(); // 新一轮:清行缓冲
        self.pending_scroll.clearRetainingCapacity();
        self.gen_editor.clearRetainingCapacity();
        self.region_dirty = false;
        if (self.merge) |*m| m.sched.reset(); // 新阶段:没有待画帧,也不用等上一阶段的窗口
        self.region_drawn = false; // 区不在屏:首个 tick 才画区
        self.prev_rows = 0; // 生成期 prev_rows = 上次 drawGenRegion 画的 R(eraseRegion 用)
        self.anchor = .{};
        self.text_pending_newline = false;
        self.pending_col = 0;
        self.resize_seal_pending = false;
        self.region_drawn_pending_nl = false;
        self.region_drawn_pending_col = 0;
    }

    /// 离开生成期:擦掉固定区(若在)+ 提交完成态 spinner 行进 scrollback + 补半行换行 + 收尾。
    /// 完成态(对齐 cc DIFF#2):`✻ <Verb过去式> for Ns · ↓ N tokens`,提交进 scrollback 留痕。
    /// 不再返回 carryover(待发送队列由主循环消费,见 loop.zig)。
    /// 幂等:不在生成期时 no-op。REPL 整个会话共享一个 region,生成期只要有一条出口漏掉
    /// leaveGenerating,render() 就永远被 `generating` 挡住、输入框不再画——故 loop 在
    /// enterGenerating 后立刻 defer 一次兜底,显式调用点(stopInput 之后)与兜底不会重复收尾。
    pub fn leaveGenerating(self: *RenderRegion, app: *const app_mod.App) void {
        _ = app; // 完成态 spinner 不再读 usage(去 token);签名保留供 callers 稳定。
        self.lock();
        defer self.unlock();
        if (!self.inGeneration()) return;
        _ = self.observeResize();
        self.hold_paint = true;
        self.flushGenAssistantLocked(); // 助手文本残行(markdown)先 flush
        self.flushLineBuf(); // 再把行缓冲残行(无尾随 \n 的末行)输出,别丢
        self.endGenThinkingLocked(util_time.nowMs());
        self.hold_paint = false;
        self.paintLocked(.hidden, ""); // 立即边界:攒下的文本写出,区擦掉不重画
        self.eraseRegion(); // 擦掉固定区(若在),光标回文本续接点
        if (self.text_pending_newline) {
            const w = &self.scratch.writer;
            self.resetScratch();
            w.writeAll("\n") catch {}; // 半行文本尾补换行,下一轮从干净行起
            self.flushScratch();
            self.text_since_top = self.text_since_top.through("\n", self.cols);
            self.text_pending_newline = false;
            self.pending_col = 0;
        }
        self.sealResizedLine();
        // -- 完成态 spinner:**不**提交进 scrollback(产品决策)--
        // spinner 是纯瞬态指示器,生成结束即随固定区一起擦掉(上面 eraseRegion 已抹掉),不留任何
        // `✻ Verb for Ns` 进历史消息区。旧版每轮(≥0.5s)都 commit 一行 → 1~2s 琐碎短轮也堆噪声
        // (用户实测 bug)。注:cc 默认有 turn_duration 系统消息(REPL.tsx:2970,仅 >30s 长轮),
        // 但用户明确要求 cc-zig 不要它 → 此处不对齐 cc,彻底不提交。
        // 回复结束:它打开的一切(agent 列表、help、picker、spinner、工具卡、输入框投影)随之关闭。
        self.changePhaseLocked(.idle);
        self.region_dirty = false;
        if (self.merge) |*m| m.sched.reset();
        self.region_drawn = false;
        self.gen_app = null;
        self.gen_queue = null;
        self.prev_rows = 0;
        self.anchor = .{};
        self.region_drawn_pending_nl = false;
        self.region_drawn_pending_col = 0;
        self.resize_seal_pending = false;
        self.visible = false;
    }

    /// 是否处于生成期(持锁读)。
    pub fn isGenerating(self: *RenderRegion) bool {
        self.lock();
        defer self.unlock();
        return self.inGeneration();
    }

    /// 设置生成期输入框内容(watcher 线程每次按键后调,再重画)。拷进 region 自有缓冲,不借用。
    pub fn setGenInput(self: *RenderRegion, view: []const u8, cursor: usize) void {
        self.lock();
        defer self.unlock();
        self.setGenEditorLocked(view, cursor);
    }

    /// 生成期输入框投影 = region 自有的一份拷贝(见 gen_editor)。须已持锁。
    fn setGenEditorLocked(self: *RenderRegion, view: []const u8, cursor: usize) void {
        const g = self.ui.generatingPhase() orelse return;
        self.gen_editor.clearRetainingCapacity();
        self.gen_editor.appendSlice(self.allocator, view) catch {
            // OOM:宁可画一个空框,也不借用别的线程随时会释放的缓冲。
            g.interaction.editor = .{};
            return;
        };
        g.interaction.editor = .{ .view = self.gen_editor.items, .cursor = @min(cursor, view.len) };
    }

    /// 生成期立即重画(提交入队、权限模式、picker、杀后台……用户必须当场看到的变化):攒下的
    /// 文本与区一帧画掉。擦除+重画包成一帧(DEC 2026 同步输出),消除 Windows Terminal 在
    /// erase→draw 两步之间呈现"空白帧"导致的输入框闪烁 + 分隔线分段。
    pub fn redrawGen(self: *RenderRegion, app: *const app_mod.App) void {
        _ = app;
        self.lock();
        defer self.unlock();
        if (!self.inGeneration()) return;
        self.region_dirty = true;
        self.paintLocked(.as_needed, "");
    }

    /// 生成期普通重画请求(打字回显):窗口内合并,≤ 一个窗口后画最新的输入框。
    pub fn requestGenRedraw(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        if (!self.inGeneration()) return;
        self.region_dirty = true;
        self.requestPaintLocked();
    }

    /// spinner tick(watcher 每 ~100ms)——推进帧 + 普通重画请求。
    pub fn tickSpinner(self: *RenderRegion, app: *const app_mod.App) void {
        _ = app;
        self.lock();
        defer self.unlock();
        if (!self.inGeneration()) return;
        self.requestRedrawLocked(ui_mod.dispatch(&self.ui, .spinner_tick));
    }

    /// 生成期文本输出(RegionWriter 经此):**按行缓冲**——逐 token 攒进 line_buf,
    /// 每遇 `\n` 把"到该 \n 为止"的整段一次性输出(整行出现,不逐字闪烁);末尾残行
    /// 留在 line_buf,由 leaveGenerating(或 flushLineBuf)在轮末输出。
    pub fn writeGenText(self: *RenderRegion, text: []const u8) void {
        self.lock();
        defer self.unlock();
        if (text.len == 0) return;
        self.line_buf.appendSlice(self.allocator, text) catch {
            // OOM 兜底:缓冲失败就直接发,别丢字。
            self.emitToScroll(text);
            return;
        };
        // 找最后一个 \n:把 [0, last_nl] 整段(含末尾 \n)一次发,残余留缓冲。
        const items = self.line_buf.items;
        var last_nl: ?usize = null;
        var i: usize = items.len;
        while (i > 0) {
            i -= 1;
            if (items[i] == '\n') {
                last_nl = i;
                break;
            }
        }
        if (last_nl) |p| {
            self.emitToScroll(items[0 .. p + 1]);
            // 删掉已发部分,残行前移到缓冲头。
            const rest_len = items.len - (p + 1);
            std.mem.copyForwards(u8, self.line_buf.items[0..rest_len], items[p + 1 ..]);
            self.line_buf.shrinkRetainingCapacity(rest_len);
        }
    }

    /// flush 行缓冲里的残行(无尾随 \n 的最后一行)。leaveGenerating 调,确保末行不丢。
    fn flushLineBuf(self: *RenderRegion) void {
        if (self.line_buf.items.len == 0) return;
        self.emitToScroll(self.line_buf.items);
        self.line_buf.clearRetainingCapacity();
    }

    /// 结束当前 scrollback 行:若末尾是半行(text_pending_newline)补一个 \n;已在行首则 no-op。
    /// 幂等——连调多次只补一次。供 stream_done 用,替代旧的无条件 writeGenText("\n")(后者在
    /// 助手文本已以 \n 结尾时多吐空行 → 多批次 tool 卡间冒空行 bug 的根因)。
    /// 先 flush 两个缓冲(助手 markdown 残行 + 普通行缓冲残行),否则 text_pending_newline 不含缓冲态。
    pub fn endScrollLine(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        _ = self.observeResize();
        self.hold_paint = true;
        self.flushGenAssistantLocked();
        self.flushLineBuf();
        self.hold_paint = false;
        // 末尾是半行 → 补 \n;已在行首 → 幂等 no-op。看的是"全部写出后"的末尾:攒着的文本优先。
        const pending = self.pending_scroll.items;
        const half_line = if (pending.len > 0) pending[pending.len - 1] != '\n' else self.text_pending_newline;
        if (!half_line and pending.len == 0) return;
        // 一次 provider 回复结束是立即边界:文本、换行、区一帧画掉(以前擦区/换行/重画是三次 flush)。
        self.paintLocked(.as_needed, if (half_line) "\n" else "");
    }

    /// 助手文本段开始(stream_begin):重置 markdown 流式状态 + 标记段首(下一行用 ⏺ 前缀)。
    pub fn beginGenAssistant(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        self.md_buf.clearRetainingCapacity();
        self.md_state = .{ .file_host = remote.linkHost() };
        self.md_at_segment_start = true;
        self.resetTableLocked();
    }

    /// 清空表格累积态(free 每行 dup)。调用方持锁。
    fn resetTableLocked(self: *RenderRegion) void {
        for (self.tbl_rows.items) |r| self.allocator.free(r);
        self.tbl_rows.clearRetainingCapacity();
        self.in_table = false;
        self.tbl_unconfirmed = false;
    }

    pub fn writeGenThinking(self: *RenderRegion, text: []const u8, now_ms: i64) void {
        self.lock();
        defer self.unlock();
        if (text.len == 0) return;
        const g = self.ui.generatingPhase() orelse return;
        if (g.thinking == null) g.thinking = .{ .start_ms = now_ms };
        g.thinking.?.append(text);
        self.region_dirty = true;
        self.requestPaintLocked();
    }

    pub fn endGenThinking(self: *RenderRegion, now_ms: i64) void {
        self.lock();
        defer self.unlock();
        self.endGenThinkingLocked(now_ms);
    }

    fn endGenThinkingLocked(self: *RenderRegion, now_ms: i64) void {
        const g = self.ui.generatingPhase() orelse return;
        const live = if (g.thinking) |*l| l else return;
        const elapsed = now_ms - live.start_ms;
        g.thinking = null;
        self.region_dirty = true;
        self.writeThinkingSummaryLocked(elapsed);
    }

    pub fn writeThinkingSummary(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        self.writeThinkingSummaryLocked(null);
    }

    fn writeThinkingSummaryLocked(self: *RenderRegion, elapsed_ms: ?i64) void {
        const held = self.hold_paint;
        self.hold_paint = true;
        self.flushGenAssistantLocked();
        self.flushLineBuf();
        self.hold_paint = held;
        var buf: [160]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const pending = self.pending_scroll.items;
        const half_line = if (pending.len > 0) pending[pending.len - 1] != '\n' else self.text_pending_newline;
        if (half_line) w.writeByte('\n') catch return;
        thinking_view.writeSummary(&w, self.theme, elapsed_ms) catch return;
        self.emitToScroll(w.buffered());
    }

    /// 写助手文本(text_chunk):逐行过 markdown(render.renderLineStreaming)+ 段首 ⏺ / 续行
    /// 2 空格缩进,对齐 cc。残行留缓冲,下个 chunk 续接;stream_done 时 flushGenAssistant。
    pub fn writeGenAssistantText(self: *RenderRegion, text: []const u8) void {
        self.lock();
        defer self.unlock();
        if (text.len == 0) return;
        self.md_buf.appendSlice(self.allocator, text) catch {
            self.emitToScroll(text); // OOM 兜底裸发
            return;
        };
        // 逐个完整行(到 \n)渲染输出;残行留缓冲。
        while (std.mem.indexOfScalar(u8, self.md_buf.items, '\n')) |nl| {
            const line = self.md_buf.items[0..nl];
            self.handleAssistantLine(line);
            // 删已发行(含 \n)
            const rest = self.md_buf.items.len - (nl + 1);
            std.mem.copyForwards(u8, self.md_buf.items[0..rest], self.md_buf.items[nl + 1 ..]);
            self.md_buf.shrinkRetainingCapacity(rest);
        }
    }

    /// 处理一条完整助手文本行:表格检测/缓冲(对齐 cc 框线),否则普通 emit。
    /// 表格识别须前瞻分隔行,但流式逐行到达 → pipe 行先当暂定表头,下行确认或回滚。
    fn handleAssistantLine(self: *RenderRegion, line: []const u8) void {
        const md_render = @import("../render.zig");

        if (self.in_table) {
            if (self.tbl_unconfirmed) {
                // 等分隔行确认。
                if (md_render.isTableSeparator(line)) {
                    self.appendTableRow(line);
                    self.tbl_unconfirmed = false;
                    return;
                }
                // 回滚:暂定表头其实是普通行。
                const header = self.tbl_rows.items[0];
                self.emitAssistantLine(header, true);
                self.resetTableLocked();
                // 继续把本行当普通行处理(可能又是新表头)。
            } else {
                // 已确认表格:含 pipe 非空行续入,否则块结束。
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len > 0 and md_render.lineHasPipe(line)) {
                    self.appendTableRow(line);
                    return;
                }
                self.flushTableBlock();
                // 落本行(普通处理)。
            }
        }

        // 非 code-block 且非表格中 且行含 pipe → 暂定表头。
        if (!self.md_state.in_code_block and !self.in_table and md_render.lineHasPipe(line)) {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len > 0) {
                self.appendTableRow(line);
                self.in_table = true;
                self.tbl_unconfirmed = true;
                return;
            }
        }

        self.emitAssistantLine(line, true);
    }

    /// 把一行原始文本 dup 进 tbl_rows;OOM 兜底直接 emit 并清表格态。
    fn appendTableRow(self: *RenderRegion, line: []const u8) void {
        const dup = self.allocator.dupe(u8, line) catch {
            self.emitAssistantLine(line, true);
            return;
        };
        self.tbl_rows.append(self.allocator, dup) catch {
            self.allocator.free(dup);
            self.emitAssistantLine(line, true);
        };
    }

    /// flush 表格块:确认的渲框线整块 emit;未确认的各行 verbatim;空则 noop。
    fn flushTableBlock(self: *RenderRegion) void {
        const md_render = @import("../render.zig");
        if (self.tbl_rows.items.len == 0) {
            self.resetTableLocked();
            return;
        }
        if (self.tbl_unconfirmed) {
            for (self.tbl_rows.items) |r| self.emitAssistantLine(r, true);
            self.resetTableLocked();
            return;
        }
        const avail: usize = if (self.cols > 2) self.cols - 2 else 0;
        if (avail == 0) {
            for (self.tbl_rows.items) |r| self.emitAssistantLine(r, true);
            self.resetTableLocked();
            return;
        }
        const tbl = md_render.renderTable(self.tbl_rows.items, avail, .{ .syn = self.theme.syntax, .file_host = self.md_state.file_host.slice() }, self.allocator) catch {
            for (self.tbl_rows.items) |r| self.emitAssistantLine(r, true);
            self.resetTableLocked();
            return;
        };
        defer self.allocator.free(tbl);
        self.emitTableBlock(tbl);
        self.resetTableLocked();
    }

    /// 把渲好的多行框表 emit 进 scrollback:首物理行用段前缀(⏺/续行),其余全 2 空格。
    /// 整块一次 emitToScroll(含 \n 安全,见 emitToScroll/updatePendingTail)。
    fn emitTableBlock(self: *RenderRegion, tbl: []const u8) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        var first = true;
        var it = std.mem.splitScalar(u8, tbl, '\n');
        while (it.next()) |pline| {
            if (first) {
                self.appendAssistantPrefix(&buf, self.md_at_segment_start);
                self.md_at_segment_start = false;
                first = false;
            } else {
                buf.appendSlice(self.allocator, "  ") catch {};
            }
            buf.appendSlice(self.allocator, pline) catch {};
            buf.append(self.allocator, '\n') catch {};
        }
        self.emitToScroll(buf.items);
    }

    /// flush 助手文本残行(stream_done / leaveGenerating)。public:持锁。
    pub fn flushGenAssistant(self: *RenderRegion) void {
        self.lock();
        defer self.unlock();
        self.flushGenAssistantLocked();
    }

    /// flush 助手文本残行(内部,调用方已持锁)。
    fn flushGenAssistantLocked(self: *RenderRegion) void {
        // 先 flush 待定表格块(确认的渲框线;未确认/不完整的 verbatim)。
        if (self.in_table) self.flushTableBlock();
        if (self.md_buf.items.len == 0) return;
        // 残行可能本身是表格头(pipe 行无后续分隔)→ handleAssistantLine 暂存,再 flush。
        self.handleAssistantLine(self.md_buf.items);
        if (self.in_table) self.flushTableBlock();
        self.md_buf.clearRetainingCapacity();
    }

    /// 渲染一行助手文本(markdown + 前缀)到 scrollback。with_nl=true 行尾加 \n。
    /// 长行按终端宽 SGR-aware 软折 + 悬挂缩进(对齐 cc:续行缩进 2 列对齐 `⏺ ` 后内容,不回第 0 列)。
    fn emitAssistantLine(self: *RenderRegion, line: []const u8, with_nl: bool) void {
        const md_render = @import("../render.zig");
        // 先把 markdown 渲染到临时 buf(不含前缀),再 SGR-aware 软折到带前缀/缩进的输出。
        var rendered: std.ArrayList(u8) = .empty;
        defer rendered.deinit(self.allocator);
        md_render.renderLineStreaming(line, &self.md_state, &rendered, self.allocator, self.theme.syntax) catch {
            rendered.clearRetainingCapacity();
            rendered.appendSlice(self.allocator, line) catch {};
        };

        const seg_start = self.md_at_segment_start;
        self.md_at_segment_start = false;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        // 前缀:段首行 `⏺ `(accent),续行(逻辑续行 + 软折)`  `(2 空格,对齐 cc)。
        const prefix_w: usize = 2; // `⏺ ` 与 `  ` 同显示宽 = 2
        const avail: usize = if (self.cols > prefix_w + 4) self.cols - prefix_w else 0; // 0 = 不折
        self.appendAssistantPrefix(&buf, seg_start);
        if (avail == 0) {
            buf.appendSlice(self.allocator, rendered.items) catch {};
        } else {
            // SGR-aware 软折:转义序列原子零宽,可见字符按显示宽累计;到 avail 换行 + 2 空格缩进。
            var vis_w: usize = 0;
            var i: usize = 0;
            const s = rendered.items;
            var carried: md_render.CarriedStyle = .{};
            defer carried.deinit(self.allocator);
            while (i < s.len) {
                if (s[i] == 0x1b) {
                    const esc_end = ansi.escapeEnd(s, i);
                    buf.appendSlice(self.allocator, s[i..esc_end]) catch {};
                    carried.observe(s[i..esc_end], self.allocator) catch {};
                    i = esc_end;
                    continue;
                }
                const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
                const end = @min(i + cp_len, s.len);
                const cw = term.displayWidth(s[i..end]);
                if (vis_w + cw > avail and vis_w > 0) {
                    // 软折:换行 + 2 空格悬挂缩进,重置可见宽。
                    carried.appendSuspend(&buf, self.allocator) catch {};
                    buf.append(self.allocator, '\n') catch {};
                    buf.appendSlice(self.allocator, "  ") catch {};
                    carried.appendResume(&buf, self.allocator) catch {};
                    vis_w = 0;
                }
                buf.appendSlice(self.allocator, s[i..end]) catch {};
                vis_w += cw;
                i = end;
            }
        }
        if (with_nl) buf.append(self.allocator, '\n') catch {};
        self.emitToScroll(buf.items);
    }

    /// 助手行前缀:段首 `⏺ `(accent),续行 `  `(2 空格)。
    fn appendAssistantPrefix(self: *RenderRegion, buf: *std.ArrayList(u8), seg_start: bool) void {
        if (seg_start) {
            buf.appendSlice(self.allocator, self.theme.accent) catch {};
            buf.appendSlice(self.allocator, self.theme.icon_act) catch {};
            buf.appendSlice(self.allocator, self.theme.reset) catch {};
            buf.append(self.allocator, ' ') catch {};
        } else {
            buf.appendSlice(self.allocator, "  ") catch {};
        }
    }

    /// 一段文本进 scrollback(#328):攒进 pending_scroll,经普通通道成帧——下一帧按到达顺序写出,
    /// 擦区 → 文本 → 区在屏则重画区,一个同步帧。孤立的文本当场写出;窗口内接连到达的多段
    /// (一个 chunk 里的多行 markdown、并发工具卡)合成一帧,区只擦画一次。文本从不丢,只合并。
    fn emitToScroll(self: *RenderRegion, text: []const u8) void {
        if (text.len == 0) return;
        self.pending_scroll.appendSlice(self.allocator, text) catch {
            // OOM:攒不下就连同已攒的当场写出,别丢字。
            self.paintLocked(.as_needed, text);
            return;
        };
        if (self.hold_paint) return;
        if (self.inGeneration()) self.requestPaintLocked() else self.paintLocked(.as_needed, "");
    }

    /// 擦掉固定区(R 行),光标回"文本续接点"。
    /// **不变式**:drawGenRegion 末尾把光标停在 editor 编辑点(model picker 开着时停在它的过滤框),并记 anchor(距区顶行数 + 上方各行宽);
    /// 此处先 UP(anchor.climb())+\r 回区顶,再 ED0 一次清到屏底。draw/erase 之间无 print 滚动
    /// → anchor 不失效(只 writeGenText 的 print 滚动,且发生在 erase 之后,区已不在屏)。resize 不滚动
    /// 但会把宽行重排成多行:climb 按终端现在的宽度数(调用方先 observeResize 量过)。
    /// 画区本身在屏底 \r\n 滚屏时相对行数随之滚动仍有效;DECSC/DECRC 存的是绝对屏幕行,不随滚屏
    /// 移动(Warp 也不还原 DECRC),故不用。
    fn eraseRegion(self: *RenderRegion) void {
        if (!self.region_drawn) return;
        const R = self.prev_rows;
        if (R == 0) {
            self.region_drawn = false;
            return;
        }
        if (!self.frame_active) self.resetScratch(); // 帧内:接续 frame 已写的 sync_begin,勿清
        self.writeErase(&self.scratch.writer) catch {};
        if (!self.frame_active) self.flushScratch(); // 帧内:由外层 frame 统一 flush(原子帧)
        self.region_drawn = false;
        self.text_since_top = .{ .col = if (self.region_drawn_pending_nl) @min(self.region_drawn_pending_col, self.cols -| 1) else 0 };
        self.text_from_half_line = self.region_drawn_pending_nl;
    }

    /// eraseRegion 的字节,写进调用方给的 writer:不分配,panic 钩子给的是栈上的固定缓冲。
    fn writeErase(self: *const RenderRegion, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var nb: [16]u8 = undefined;
        try w.writeAll(ansi.cursor.hide);
        // 光标当前在区内 anchor.rows_above 行(编辑点)→ 先回区顶行首。
        try self.climbToTop(w);
        // 区顶起一次 ED 0 清到屏底:不逐行 \r\n 穿过屏幕底部,不改变 scrollback。
        // 光标留在区顶行首(= 文本末尾的下一行)。
        try w.writeAll(ansi.clear.to_end_of_screen);
        // 半行续接:按"画区那一刻"的快照还原(不读 live flag)。区顶上一行是文本末尾半行,回其末尾列。
        if (self.region_drawn_pending_nl) {
            try w.writeAll(ansi.cursor.up(1, &nb));
            try w.writeAll("\r");
            if (self.region_drawn_pending_col > 0) try w.writeAll(ansi.cursor.forward(self.region_drawn_pending_col, &nb));
        }
        try w.writeAll(ansi.cursor.show);
    }

    /// 画生成期固定区(spinner + 队列预览 + 上框 + ❯editor(多行) + 下框 + footer),文本流末尾下方。
    /// 前置 region_drawn=false;后置 region_drawn=true,**光标停在 editor 编辑点**(model picker 开着时停在它的过滤框;供 IME 候选窗对齐),
    /// 并记 anchor(距区顶行数 + 上方各行宽)供 eraseRegion 回顶。半行文本尾先 \n 封口让区独占整行。
    fn drawGenRegion(self: *RenderRegion, app: *const app_mod.App) void {
        // 固定区的生成形态只属于生成期:离开生成期后不再有它可画(region_drawn 保持 false)。
        const g = self.ui.generatingPhaseConst() orelse return;
        const w = &self.scratch.writer;
        if (!self.frame_active) self.resetScratch(); // 帧内:接续 frame(sync_begin + erase),勿清
        var nb: [16]u8 = undefined;

        const drop = self.takeTopDrop(self.text_pending_newline);
        w.writeAll(ansi.cursor.hide) catch {};
        // 封口 + 快照续接点(供 eraseRegion 精确还原,不读 live flag)。
        self.region_drawn_pending_nl = self.text_pending_newline;
        self.region_drawn_pending_col = self.pending_col;
        if (self.text_pending_newline) {
            w.writeAll("\n") catch {};
        } else {
            w.writeAll("\r") catch {};
        }
        // 区重画自清:此刻光标在区顶行首,且在已提交文本**下方**(上面 \r/\n 已让过半行文本)。
        // 从这里 `ESC[0J` 清到屏末,吃掉区**下方**的任何陈旧尾行(工具卡完成/队列变化致区收缩遗留),
        // **单一机制**取代旧的 per-shrink 尾行擦除。只清光标下方,绝不碰上方 scrollback、不滚动、
        // 不清 scrollback(区别于禁用的 ESC[2J),offline 区已干净 → 无副作用。
        // (注:曾试图用它修 Warp 的 alt-screen `?1049l` footer 残影,但真机诊断证明那是 Warp 渲染 bug,
        //  ESC[0J 治不了——见 commit message 的根因诊断;此处保留仅因它是正确的区收缩自清单一机制。)
        w.writeAll(ansi.clear.to_end_of_screen) catch {};
        const rows_start = self.scratch.writer.end;

        const inner_w: usize = self.innerWidth();
        const border_color = self.borderColor(app.permMode());
        const content = g.interaction.editor.view;

        var vlines = VisualLines.init();
        layoutInput(content, &vlines, inner_w);

        var R: u16 = 0;

        if (g.thinking) |*live| R += self.drawThinkingRows(w, live.text());

        // -- spinner 行 --(读 g.spinner/tools 单一真相源,不再读旧双写字段)
        w.writeAll(ansi.clear.line) catch {};
        const elapsed: u64 = @intCast(@max(util_time.nowMs() - g.spinner.start_ms, 0));
        const cur_tool = g.tools.currentSlice();
        const tool_ms: u64 = if (g.tools.current_len > 0)
            @intCast(@max(util_time.nowMs() - g.tools.current_start_ms, 0))
        else
            0;
        // spinner 行只显普通工具段 `⚒ <tool>`(current)。hasProgressCard 工具(WebSearch)
        // 不进 current、改走下方 per-toolUse 多卡 → spinner 不显它们(对齐 cc)。
        _ = StatusBar.renderGenerating(w, app, self.theme, self.use_unicode, g.spinner.frame, g.spinner.verb, elapsed, cur_tool, tool_ms, inner_w) catch {};
        R += 1;
        w.writeAll("\r\n") catch {};

        // -- 执行中 per-toolUse 进度卡(读 g.tools.cards 单一真相源)--
        {
            var ci: usize = 0;
            while (ci < g.tools.cards_len) : (ci += 1) {
                R += self.drawToolProgressCard(w, &g.tools.cards[ci]);
            }
        }
        const gap_at = self.scratch.writer.end;

        // -- 待发送队列预览(每条 dim 灰,最多 3 条 + "+N more")--
        R += self.drawQueuePreview(w);
        const live_rows = R;

        // -- agent 进度树 + Task 清单面板(输入框上方)--
        R += self.drawPanel(w, app);

        // -- 上边框 --
        w.writeAll(ansi.clear.line) catch {};
        self.drawBorderLine(w, border_color, true, inner_w);
        const top_border_rownum = R; // 上边框在区内的行号(0-based)
        R += 1;
        w.writeAll("\r\n") catch {};

        // -- 内容行(❯ editor view;至少 1 行)--
        const content_rows = if (vlines.count == 0) 1 else vlines.count;
        var li: usize = 0;
        while (li < content_rows) : (li += 1) {
            w.writeAll(ansi.clear.line) catch {};
            if (li == 0) {
                w.print("{s}{s} {s}", .{ self.theme.accent, PROMPT_POINTER, self.theme.reset }) catch {};
            } else {
                w.writeAll("  ") catch {};
            }
            if (li < vlines.count) {
                const seg = vlines.slices[li];
                w.writeAll(content[seg.start..seg.end]) catch {};
            }
            R += 1;
            w.writeAll("\r\n") catch {};
        }

        // -- 下边框 --
        w.writeAll(ansi.clear.line) catch {};
        self.drawBorderLine(w, border_color, false, inner_w);
        R += 1;
        w.writeAll("\r\n") catch {};

        // -- issue #16 model picker(生成期也可用:改选择只影响下一轮)--
        const picker_top: u16 = R;
        const picker_rows: u16 = if (g.interaction.picker_open)
            model_picker_view.render(&app.model_picker, w, self.theme, self.cols)
        else
            0;
        R += picker_rows;

        // -- footer(末行不 \r\n)或 help 菜单(help_open 时原地展开,对齐输入期 renderFrameInner)--
        if (g.interaction.help_open) {
            // renderHelpLines 末行也带 \r\n → 光标多下移 1 行,补 up(1) 与 footer 分支对齐
            // (否则 footer_rownum 偏移 1 → 下帧回区顶少 1 行 → 顶边框残留;本会话输入期已踩过)。
            var hlw = RegionLineWriter{ .inner = w };
            const hrows = ui_mod.renderHelpLines(&hlw, self.theme, self.cols) catch 0;
            R += hrows;
            if (hrows > 0) w.writeAll(ansi.cursor.up(1, &nb)) catch {};
        } else {
            w.writeAll(ansi.clear.line) catch {};
            self.drawFooter(w, app);
            R += 1;
        }

        // Agent switcher(区域2):footer 下方,占额外行(生成期 `↓ to manage` 进入)。
        R += self.drawAgentSwitcher(w, app);
        const padded = self.padAboveBox(gap_at, drop, live_rows, R);

        // 光标在 footer 行末 = 区最后一行(第 R+padded-1 行)。区下方的陈旧尾行已由开头的 ESC[0J 清净
        // (单一机制),不再需要旧的 per-shrink 尾行擦除。

        // -- 光标落在 editor 编辑点,model picker 开着时落在它的过滤框(供 IME 候选窗对齐)--
        // 编辑点区内行号 = 上边框行号 + 1(❯ 行)+ loc.vline(插入补白后再加 padded);列 = 2(prefix)+ loc.vcol。
        const loc = RenderRegion.locateCursor(content, g.interaction.editor.cursor, &vlines);
        const caret = if (picker_rows > 0) model_picker_view.filterCaret(&app.model_picker, self.cols) else null;
        const edit_row: u16 = if (caret) |c| picker_top + c.row else top_border_rownum + 1 + @as(u16, @intCast(loc.vline));
        const footer_rownum: u16 = R - 1;
        if (footer_rownum > edit_row) {
            w.writeAll(ansi.cursor.up(footer_rownum - edit_row, &nb)) catch {};
        }
        w.writeAll(ansi.cursor.column(1, &nb)) catch {};
        const prefix_w: u32 = 2;
        const cursor_col: u16 = if (caret) |c| c.col else @intCast(prefix_w + loc.vcol);
        w.writeAll(ansi.cursor.forward(cursor_col, &nb)) catch {};

        w.writeAll(ansi.cursor.show) catch {};

        self.prev_rows = R + padded;
        self.anchor = reflow.Anchor.measure(self.scratch.written()[rows_start..], edit_row + padded, cursor_col, self.cols);
        self.region_drawn = true;
        if (!self.frame_active) self.flushScratch(); // 帧内:由外层 frame 统一 flush(原子帧)
    }

    fn drawThinkingRows(self: *RenderRegion, w: *std.Io.Writer, text: []const u8) u16 {
        if (self.cols < 12) return 0;
        var rows_buf: [thinking_view.live_rows]thinking_view.Row = undefined;
        const rows = thinking_view.lastRows(text, self.cols - 4, &rows_buf);
        for (rows, 0..) |row, k| {
            w.writeAll(ansi.clear.line) catch {};
            w.print("{s}{s} ", .{ self.theme.dim, if (k == 0) self.theme.icon_thinking else " " }) catch {};
            thinking_view.writeRow(w, text, row) catch {};
            w.writeAll(self.theme.reset) catch {};
            w.writeAll("\r\n") catch {};
        }
        return @intCast(rows.len);
    }

    /// 执行中 per-toolUse 进度卡(动态区,可刷新):⏺ <Tool> / ⎿ <progress>。对齐 cc 双段卡。
    /// 随每次 tickSpinner 重画。card 是某张 tool_cards 条目。
    fn drawToolProgressCard(self: *RenderRegion, w: *std.Io.Writer, card: *const ui_state_mod.ToolCardState) u16 {
        const th = self.theme;
        const tool_card = @import("widget/tool_card.zig");
        const inner_w: usize = if (self.cols > 8) self.cols - 8 else 30;
        const name = card.name[0..card.name_len];
        const is_live = tool_card.usesLiveCard(name);
        var rows: u16 = 0;

        // 第 1 行:⏺ <标题>。WebSearch → displayName(旧);类A → 自然语言进行时(Running 1 shell command…)。
        w.writeAll(ansi.clear.line) catch {};
        if (is_live) {
            const title = tool_card.toolRunningTitle(self.allocator, name, card.inputSlice()) catch null;
            defer if (title) |t| self.allocator.free(t);
            w.print("{s}{s}{s} {s}", .{ th.accent, th.icon_act, th.reset, title orelse tool_card.displayName(name) }) catch {};
        } else {
            w.print("{s}{s}{s} {s}", .{ th.accent, th.icon_act, th.reset, tool_card.displayName(name) }) catch {};
        }
        rows += 1;
        w.writeAll("\r\n") catch {};

        // 第 2 行:⎿ <内容>。WebSearch → progress(Found N…)/「Searching…」占位;
        // 类A → 输入预览($ cmd / 📄 path / /pat/),与完成态一致(只标题变)。
        w.writeAll(ansi.clear.line) catch {};
        w.print("  {s}{s}{s} ", .{ th.dim, th.gutter, th.reset }) catch {};
        if (is_live) {
            const preview = tool_card.toolPreviewPub(self.allocator, name, card.inputSlice()) catch null;
            defer if (preview) |p| self.allocator.free(p);
            writeTruncatedWidth(w, preview orelse "", inner_w);
        } else {
            const prog: []const u8 = if (card.progress_len > 0)
                card.progress[0..card.progress_len]
            else
                "Searching…";
            writeTruncatedWidth(w, prog, inner_w);
        }
        w.writeAll(th.reset) catch {};
        rows += 1;
        w.writeAll("\r\n") catch {};
        return rows;
    }

    fn drawQueuePreview(self: *RenderRegion, w: *std.Io.Writer) u16 {
        const q = self.gen_queue orelse return 0;
        const MAX = 3;
        // 持锁画:agent_loop 线程会在 turn 边界 popFront 并释放字节(#115),借用的 slice 只在
        // 守卫期间有效;总数与展示条数也来自同一份视图,不再出现"+1 more"的瞬时错位。
        const held = q.hold();
        defer held.release();
        const items = held.items();
        const total = items.len;
        if (total == 0) return 0;
        const shown = @min(total, MAX);
        var rows: u16 = 0;
        const th = self.theme;
        const inner_w: usize = if (self.cols > 6) self.cols - 6 else 30;
        var i: usize = 0;
        while (i < shown) : (i += 1) {
            w.writeAll(ansi.clear.line) catch {};
            // 取首行(\n 前)+ 按 inner_w 截断(显示宽)。
            const msg = items[i];
            const first_line = if (std.mem.indexOfScalar(u8, msg, '\n')) |p| msg[0..p] else msg;
            w.print("{s} ⏳ ", .{th.dim}) catch {};
            writeTruncatedWidth(w, first_line, inner_w);
            w.writeAll(th.reset) catch {};
            rows += 1;
            w.writeAll("\r\n") catch {};
        }
        if (total > shown) {
            w.writeAll(ansi.clear.line) catch {};
            w.print("{s}    +{d} more{s}", .{ th.dim, total - shown, th.reset }) catch {};
            rows += 1;
            w.writeAll("\r\n") catch {};
        }
        return rows;
    }

    /// 更新 text_pending_newline / pending_col(半行 chunk 续接用)。
    fn updatePendingTail(self: *RenderRegion, text: []const u8) void {
        if (text.len == 0) return;
        if (text[text.len - 1] == '\n') {
            self.text_pending_newline = false;
            self.pending_col = 0;
            return;
        }
        var last_nl: ?usize = null;
        var i: usize = text.len;
        while (i > 0) {
            i -= 1;
            if (text[i] == '\n') {
                last_nl = i;
                break;
            }
        }
        const tail = if (last_nl) |p| text[p + 1 ..] else text;
        const tail_w: u16 = @intCast(@min(displayWidth(tail), 65535));
        if (last_nl != null) {
            self.pending_col = tail_w; // 本 chunk 内换行了 → 重置为换行后部分
        } else {
            self.pending_col +%= tail_w; // 接续上一半行
        }
        self.text_pending_newline = true;
    }
};

/// RegionWriter —— 包装给 agent_loop 的 stdout_writer。
/// 实现 `print(fmt,args) !void`(与 DebugWriter 同签名),把文本经
/// RenderRegion.writeGenText 输出(生成期单行协议)。用 `&region_writer` 传入。
pub const RegionWriter = struct {
    region: *RenderRegion,

    pub fn print(self: *RegionWriter, comptime fmt: []const u8, args: anytype) !void {
        // 用栈 buffer 格式化(避免 alloc);超长截断。
        var buf: [4096]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..buf.len];
        self.region.writeGenText(s);
    }

    /// agent_loop 经 comptime 探测调用:把当前工具喂给底部 spinner(普通工具)。
    pub fn setCurrentTool(self: *RegionWriter, name: []const u8, start_ms: i64) void {
        self.region.setCurrentTool(name, start_ms);
    }
    pub fn clearCurrentTool(self: *RegionWriter) void {
        self.region.clearCurrentTool();
    }
    /// per-toolUse 进度卡(WebSearch):建/删/刷新进度,按 tool_use id 路由。
    pub fn addToolCard(self: *RegionWriter, id: []const u8, name: []const u8, input_json: []const u8, start_ms: i64) void {
        self.region.addToolCard(id, name, input_json, start_ms);
    }
    pub fn clearToolCard(self: *RegionWriter, id: []const u8) void {
        self.region.clearToolCard(id);
    }
    pub fn setToolProgress(self: *RegionWriter, id: []const u8, text: []const u8) void {
        self.region.setToolProgress(id, text);
    }
};

// ---------------------------------------------------------------------------
// 显示宽度 helpers(收敛自 loop.zig / term.zig)
// ---------------------------------------------------------------------------

/// 输入框 prompt 指针(复刻 Claude Code 的 figures.pointer)。
const PROMPT_POINTER = "❯";

/// shell 模式判定(对齐 cc DIFF#3):buffer 以 `!` 开头 → shell 模式。
/// 与 loop.zig 提交期 `!cmd` 执行路径一致(同一 sigil),输入期只改 UI 表达。
fn isShellMode(content: []const u8) bool {
    return content.len > 0 and content[0] == '!';
}

/// visual line 切分结果(逻辑行 \n + 软折行后的各段 byte 区间)。
/// 固定上限避免 alloc;超出上限的行不再记录(极长输入降级)。
const VisualLines = struct {
    const MAX = 256;
    const Seg = struct { start: usize, end: usize };
    slices: [MAX]Seg = undefined,
    count: usize = 0,

    fn init() VisualLines {
        return .{};
    }
    fn push(self: *VisualLines, start: usize, end: usize) void {
        if (self.count >= MAX) return;
        self.slices[self.count] = .{ .start = start, .end = end };
        self.count += 1;
    }
};

/// 一个 UTF-8 字符占几字节(首字节决定)。非法/截断 → 1。
fn nextCharBytes(s: []const u8, i: usize) usize {
    if (i >= s.len) return 1;
    const b = s[i];
    const n: usize = if (b < 0x80) 1 else if (b >= 0xF0) 4 else if (b >= 0xE0) 3 else if (b >= 0xC0) 2 else 1;
    return if (n <= s.len - i) n else 1;
}

fn displayWidth(s: []const u8) usize {
    return term.displayWidth(s);
}

/// 数 output_buf 的行数(\n 分隔;末行无 \n 也计 1)。空 buf = 0 行。
/// agent viewing 视口滚动几何用(max_top = max(0, total - view_rows))。
fn countOutputLines(buf: []const u8) usize {
    if (buf.len == 0) return 0;
    var n: usize = 0;
    var pos: usize = 0;
    while (pos < buf.len) {
        const eol = std.mem.indexOfScalarPos(u8, buf, pos, '\n') orelse {
            n += 1; // 末行无 \n
            break;
        };
        n += 1;
        pos = eol + 1;
        if (pos == buf.len) break; // 末尾恰好 \n,不算额外空行
    }
    return n;
}

/// 画 output_buf 的窗口 [top, top+view_rows):每行前 ESC[2K + 截断到 cols + \r\n。
/// 返回实际画的行数(≤ view_rows;buf 行不够则少画)。agent viewing 主区视口用。
/// 纯渲染(无 self),便于单测。dim 包裹(subagent 对话区视觉弱化,对齐 cc viewing)。
fn drawOutputWindow(w: *std.Io.Writer, buf: []const u8, top: usize, view_rows: u16, cols: usize, th: Theme) u16 {
    if (view_rows == 0) return 0;
    const max_w: usize = if (cols > 2) cols - 1 else 40;
    var line_idx: usize = 0;
    var pos: usize = 0;
    var drawn: u16 = 0;
    while (pos <= buf.len and drawn < view_rows) {
        const eol = std.mem.indexOfScalarPos(u8, buf, pos, '\n') orelse buf.len;
        if (line_idx >= top) {
            w.writeAll(ansi.clear.line) catch {};
            w.writeAll(th.dim) catch {};
            writeTruncatedWidth(w, buf[pos..eol], max_w);
            w.writeAll(th.reset) catch {};
            w.writeAll("\r\n") catch {};
            drawn += 1;
        }
        line_idx += 1;
        if (eol >= buf.len) break;
        pos = eol + 1;
    }
    return drawn;
}

/// 任务清单面板一次最多画的任务行(drawPanel 的总预算 ≤ 12 行)。
const PANEL_TASK_ROWS_MAX: usize = 16;
/// 完成的任务在面板停留的时长。
const TASK_DONE_TTL_MS: i64 = 30_000;

/// 完成时戳是否仍在停留期内。completed_ms 是开机相对时钟,又随降级镜像跨会话落盘:
/// 上一次开机写下的值可能比 now 大,差值为负——不能当成"刚完成",否则这些行永不淡出。
pub fn completedWithinTtl(completed_ms: i64, now: i64) bool {
    return completed_ms != 0 and now >= completed_ms and now - completed_ms <= TASK_DONE_TTL_MS;
}

fn taskRowVisible(t: *const task_store.Task, now: i64) bool {
    return switch (t.status) {
        .pending, .in_progress => true,
        .completed => completedWithinTtl(t.completed_ms, now),
        .deleted => false,
    };
}

/// 挑出要画的任务行,写入 out 并返回(清单下标升序 = 清单顺序;最多 min(cap, out.len) 行)。
/// 放不下时按优先级挑:进行中(最近认领优先)> 待办(清单序)> 刚完成(最近优先)——
/// 当前在做的任务不能被折进 "+N more",却让开了没关的旧任务占着位置。纯函数,可单测。
pub fn pickTaskRows(tasks: []const *task_store.Task, now: i64, cap: usize, out: []usize) []usize {
    const limit = @min(cap, out.len);
    var n: usize = 0;
    while (n < limit) : (n += 1) {
        var best: ?usize = null;
        for (tasks, 0..) |t, i| {
            if (t.status != .in_progress or isPicked(out[0..n], i)) continue;
            if (best) |b| {
                if (!task_store.claimedMoreRecently(t.claim_seq, i, tasks[b].claim_seq, b)) continue;
            }
            best = i;
        }
        out[n] = best orelse break;
    }
    for (tasks, 0..) |t, i| {
        if (n == limit) break;
        if (t.status != .pending) continue;
        out[n] = i;
        n += 1;
    }
    while (n < limit) : (n += 1) {
        var best: ?usize = null;
        for (tasks, 0..) |t, i| {
            if (t.status != .completed or !completedWithinTtl(t.completed_ms, now) or isPicked(out[0..n], i)) continue;
            if (best) |b| {
                if (t.completed_ms <= tasks[b].completed_ms) continue;
            }
            best = i;
        }
        out[n] = best orelse break;
    }
    std.mem.sort(usize, out[0..n], {}, std.sort.asc(usize));
    return out[0..n];
}

fn isPicked(picked: []const usize, index: usize) bool {
    return std.mem.indexOfScalar(usize, picked, index) != null;
}

/// TaskTab 文本选择(纯函数,可单测):最近认领的 in_progress 任务的 active_form(无则 subject)。
/// 不取首个:开了没关的旧任务总在清单最前。无 in_progress → null。
pub fn taskTabLabel(tasks: *const task_store.TaskStore) ?[]const u8 {
    const t = tasks.latestInProgress() orelse return null;
    return t.active_form orelse t.subject;
}

/// 把 text 截断到不超过 max_w 显示列(CJK=2),为省略号留 1 列。返回 byte 终点。
/// 整体宽度 ≤ max_w 时返回 text.len(不截)。纯函数,可单测。
pub fn truncateToWidth(text: []const u8, max_w: usize) usize {
    if (displayWidth(text) <= max_w) return text.len;
    var cur: usize = 0;
    var i: usize = 0;
    var end: usize = 0;
    while (i < text.len) {
        const nb = nextCharBytes(text, i);
        const cw = displayWidth(text[i .. i + nb]);
        if (cur + cw > max_w - 1) break;
        cur += cw;
        i += nb;
        end = i;
    }
    return end;
}

/// 把纯文本(无 SGR)按显示宽 max_w 截断写出(CJK=2);超长尾部省略。
fn writeTruncatedWidth(w: *std.Io.Writer, s: []const u8, max_w: usize) void {
    var vis: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const nb = nextCharBytes(s, i);
        const end = @min(i + nb, s.len);
        const cw = displayWidth(s[i..end]);
        if (vis + cw > max_w) {
            w.writeAll("…") catch {};
            return;
        }
        w.writeAll(s[i..end]) catch {};
        vis += cw;
        i = end;
    }
}

/// Write at most `max_w` display columns of `s` (an ellipsis included when it
/// is cut) and return the columns written.
fn writeClippedWidth(w: *std.Io.Writer, s: []const u8, max_w: usize) usize {
    if (max_w == 0) return 0;
    if (displayWidth(s) <= max_w) {
        w.writeAll(s) catch {};
        return displayWidth(s);
    }
    var vis: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const nb = nextCharBytes(s, i);
        const end = @min(i + nb, s.len);
        const cw = displayWidth(s[i..end]);
        if (vis + cw > max_w - 1) break;
        w.writeAll(s[i..end]) catch {};
        vis += cw;
        i = end;
    }
    w.writeAll("…") catch {};
    return vis + 1;
}

fn capabilityChips(provider: types.ProviderKind, model: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    appendCapabilityChip(buf, &len, provider, model, .extended_thinking, "think");
    appendCapabilityChip(buf, &len, provider, model, .structured_output, "json");
    appendCapabilityChip(buf, &len, provider, model, .web_search, "web");
    appendCapabilityChip(buf, &len, provider, model, .prompt_cache, "cache");
    appendCapabilityChip(buf, &len, provider, model, .server_tool, "tool");
    return if (len == 0) "basic" else buf[0..len];
}

fn appendCapabilityChip(
    buf: []u8,
    len: *usize,
    provider: types.ProviderKind,
    model: []const u8,
    cap: model_command.Capability,
    label: []const u8,
) void {
    if (!model_command.supports(provider, model, cap)) return;
    const sep: []const u8 = if (len.* == 0) "" else ",";
    if (len.* + sep.len + label.len > buf.len) return;
    @memcpy(buf[len.*..][0..sep.len], sep);
    len.* += sep.len;
    @memcpy(buf[len.*..][0..label.len], label);
    len.* += label.len;
}

fn displayWidthUpTo(s: []const u8, byte_off: usize) usize {
    const end = @min(byte_off, s.len);
    return term.displayWidth(s[0..end]);
}

test "RenderRegion init/deinit no leak" {
    // 非 tty 环境 getSize 返 null → 用默认 24x80
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    try std.testing.expect(r.cols >= 1);
}

test "Ctrl+O 去抖判定:没等到输入静默就是同一串,隔多久都抑制" {
    const S = RenderRegion.shouldSuppressReopen;
    // 从未按过:第一下必开。
    try std.testing.expect(!S(0, 5, false));
    try std.testing.expect(!S(0, 5, true));
    // 处理侧停顿(拿渲染锁 / viewer 开得慢)把同一串连发隔开 5s:输入没静默过 → 仍抑制。
    // 旧判定只看间隔,这里会重开(hosted Windows 上 h/l=3/2 的那种悬挂 viewer)。
    try std.testing.expect(S(1000, 6000, false));
    // 等到过静默、离上次活动超过窗口:有意的再按一下 → 开。
    try std.testing.expect(!S(1000, 1000 + RenderRegion.OVERLAY_REOPEN_DEBOUNCE_MS, true));
    // 等到过静默但还在窗口内:仍抑制(保留原窗口)。
    try std.testing.expect(S(1000, 1000 + RenderRegion.OVERLAY_REOPEN_DEBOUNCE_MS - 1, true));
}

test "Ctrl+O 去抖状态:开/关/抑制清掉静默标志,poll 超时置上" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    try std.testing.expect(r.ctrlo_input_idle);
    try std.testing.expect(!r.noteCtrloAndShouldSuppressReopen()); // 第一下:开
    try std.testing.expect(!r.ctrlo_input_idle);
    r.noteInputIdle();
    r.noteOverlayClosed(); // viewer 读走了关它的键:也是一次活动
    try std.testing.expect(!r.ctrlo_input_idle);
    try std.testing.expect(r.last_overlay_ctrlo_ms != 0);
    try std.testing.expect(r.noteCtrloAndShouldSuppressReopen()); // 缓冲里排着的连发:抑制
    r.noteInputIdle();
    try std.testing.expect(r.ctrlo_input_idle);
}

test "RenderRegion keeps Unicode glyphs when color capability is unavailable" {
    var auto = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.auto, .none), .none);
    defer auto.deinit();
    try std.testing.expect(auto.use_unicode);

    var mono = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer mono.deinit();
    try std.testing.expect(!mono.use_unicode);
}

test "syncTheme: a /theme switch reaches the shared region's glyphs" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .basic_16), .basic_16);
    defer r.deinit();
    try std.testing.expect(r.use_unicode);
    r.syncTheme(theme_mod.select(.monochrome, .basic_16));
    try std.testing.expect(!r.use_unicode);
    try std.testing.expectEqualStrings("-", r.theme.box_h);
    r.syncTheme(theme_mod.select(.light, .basic_16));
    try std.testing.expect(r.use_unicode);
    try std.testing.expectEqualStrings("─", r.theme.box_h);
}

// #298 parity (#330): the boundary resets are gone; what used to be reset at
// each boundary now cannot survive one, because it lives in the phase payload.
// These replay the three boundaries the region crosses.

test "#298 parity: nothing a reply opened survives into the next read" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .basic_16), .basic_16);
    defer r.deinit();
    // A reply ended with the agent list open, help showing, a Ctrl+X armed,
    // the picker up, a draft in the watcher's box and a tool card on screen.
    r.changePhaseLocked(.{ .generating = .{ .verb = "Thinking", .start_ms = 5 } });
    r.ui.agent_count = 3;
    const gen_ix = r.ui.interaction().?;
    gen_ix.agents.view = .list;
    gen_ix.agents.selection_active = true;
    gen_ix.agents.sel = 2;
    gen_ix.help_open = true;
    gen_ix.ctrl_x_armed = true;
    gen_ix.picker_open = true;
    gen_ix.editor = .{ .view = "queued draft", .cursor = 6 };
    r.addToolCard("t1", "Bash", "{}", 0);
    r.setCurrentTool("Bash", 0);

    r.changePhaseLocked(.idle); // leaveGenerating
    try std.testing.expect(r.ui.interaction() == null);
    // A tool event that arrives after the reply has nothing to update.
    r.addToolCard("late", "Bash", "{}", 0);
    try std.testing.expect(ui_state_mod.findCard(&r.ui, "late") == null);

    r.beginInput(.builtin);
    const ix = r.ui.interaction().?;
    try std.testing.expectEqual(ui_state_mod.AgentView.closed, ix.agents.view);
    try std.testing.expect(!ix.agents.selection_active);
    try std.testing.expectEqual(@as(usize, 0), ix.agents.sel);
    try std.testing.expect(!ix.help_open);
    try std.testing.expect(!ix.ctrl_x_armed);
    try std.testing.expectEqualStrings("", ix.editor.view);
    // The picker crosses only through the loop's hand-off (#220), never by
    // being left in the region.
    try std.testing.expect(!ix.picker_open);
    try std.testing.expect(r.ui.generatingPhase() == null);
    // The session-owned mirror is untouched.
    try std.testing.expectEqual(@as(usize, 3), r.ui.agent_count);
    // The #298 symptom: an agent list left open swallowed the prompt's typing.
    const typed = ui_mod.dispatch(&r.ui, .{ .key = .{ .key = .{ .char = 'a' } } });
    try std.testing.expectEqual(event_mod.LoopAction.pass_to_editor, typed.action);
}

test "#298 parity: nothing a read opened survives into the reply or the next read" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .basic_16), .basic_16);
    defer r.deinit();
    const catalog_entries = [_]complete.SlashCmd{.{ .name = "/only", .desc = "", .kind = .skill }};
    for ([_]ui_state_mod.PhaseEntry{ .{ .generating = .{} }, .{ .input = .{} } }) |next| {
        r.beginInput(.{ .entries = &catalog_entries });
        r.ui.agent_count = 1;
        const ip = r.ui.inputPhase().?;
        ip.interaction.agents.view = .viewing;
        ip.interaction.agents.view_top = 9;
        ip.interaction.help_open = true;
        ip.interaction.ctrl_x_armed = true;
        ip.slash_sel = 3;
        ip.paste_hint = true;
        _ = ip.press.press(.exit_ctrl_c, 100);
        ip.menu_dismissal.dismiss("/he");
        r.setInput("/he", 3);

        r.endInput();
        r.endInput(); // the read's defer may run after an explicit end
        try std.testing.expect(r.ui.phase == .idle);
        r.changePhaseLocked(next);
        const ix = r.ui.interaction().?;
        try std.testing.expectEqual(ui_state_mod.AgentView.closed, ix.agents.view);
        try std.testing.expectEqual(@as(usize, 0), ix.agents.view_top);
        try std.testing.expect(!ix.help_open);
        try std.testing.expect(!ix.ctrl_x_armed);
        try std.testing.expectEqualStrings("", ix.editor.view);
        // The catalog borrowed the read's arena; it does not outlive the read.
        try std.testing.expectEqual(complete.SlashCatalog.builtin.entries.ptr, r.slashCatalog().entries.ptr);
        try std.testing.expectEqual(@as(usize, 0), r.slashSel());
        try std.testing.expect(r.exitHint() == null);
        try std.testing.expect(r.aboveBoxNotice() == null);
        if (r.ui.inputPhase()) |fresh| {
            try std.testing.expect(!fresh.menu_dismissal.covers("/he"));
            r.endInput();
        } else {
            r.changePhaseLocked(.idle);
        }
    }
}

test "escapeClosesOverlay holds exactly where Esc does not reach the prompt's own double press (#660)" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .basic_16), .basic_16);
    defer r.deinit();
    const Setup = enum { draft, help, slash_menu, dismissed_menu, at_menu, agent_list, agent_viewing, picker };
    for (std.enums.values(Setup)) |setup| {
        r.beginInput(.builtin);
        defer r.endInput();
        const ip = r.ui.inputPhase().?;
        r.setInput("draft", 5);
        switch (setup) {
            .draft => {},
            .help => ip.interaction.help_open = true,
            .slash_menu => r.setInput("/he", 3),
            .dismissed_menu => {
                r.setInput("/he", 3);
                ip.menu_dismissal.dismiss("/he");
            },
            .at_menu => r.setInput("see @src", 8),
            .agent_list => ip.interaction.agents.view = .list,
            .agent_viewing => ip.interaction.agents.view = .viewing,
            .picker => ip.interaction.picker_open = true,
        }
        const closes = r.escapeClosesOverlay();
        try std.testing.expectEqual(setup != .draft and setup != .dismissed_menu, closes);
        _ = ui_mod.dispatch(&r.ui, .{ .key = .{ .key = .esc, .now_ms = 1_000 } });
        try std.testing.expectEqual(!closes, r.ui.inputPhase().?.press.kind == .clear_input);
    }
}

test "cancelCtrlXPrefix ends a pending Ctrl+X the way any key through dispatch does (#660)" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .basic_16), .basic_16);
    defer r.deinit();
    r.beginInput(.builtin);
    defer r.endInput();
    _ = ui_mod.dispatch(&r.ui, .{ .key = .{ .key = .ctrl_x } });
    try std.testing.expect(r.ui.interaction().?.ctrl_x_armed);
    r.cancelCtrlXPrefix();
    try std.testing.expect(!r.ui.interaction().?.ctrl_x_armed);
    const after = ui_mod.dispatch(&r.ui, .{ .key = .{ .key = .ctrl_k } });
    try std.testing.expectEqual(event_mod.LoopAction.pass_to_editor, after.action);
}

test "input box border is a full-width rule without corners" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    r.drawBorderLine(&out.writer, "", true, 12);
    try std.testing.expectEqualStrings("─" ** 12, out.written());
    out.clearRetainingCapacity();
    r.drawBorderLine(&out.writer, "", false, 12);
    try std.testing.expectEqualStrings("─" ** 12, out.written());
}

// The fixed region is often drawn on the last screen row, where the frame's
// own \r\n scrolls the terminal. A DECSC anchor stays on the absolute row and
// lands below the real box top after the scroll (and Warp ignores DECRC), so
// both erase paths walk back by the tracked row count and clear with one ED0.
test "input-phase clear walks up the tracked rows and erases with ED0" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    r.prev_rows = 5;
    r.anchor = .{ .rows_above = 2 };
    r.visible = true;
    // Caller-owned frame: clearInner neither resets nor flushes the scratch.
    r.frame_active = true;
    r.clearInner();
    const out = r.scratch.written();
    const up_at = std.mem.indexOf(u8, out, "\x1b[2A") orelse return error.TestExpectedEqual;
    const ed_at = std.mem.indexOf(u8, out, ansi.clear.to_end_of_screen) orelse return error.TestExpectedEqual;
    try std.testing.expect(up_at < ed_at);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b7") == null); // DECSC
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b8") == null); // DECRC
    try std.testing.expect(std.mem.indexOfScalar(u8, out, '\n') == null);
    try std.testing.expectEqual(@as(u16, 0), r.anchor.rows_above);
    try std.testing.expectEqual(@as(u16, 0), r.prev_rows);
    try std.testing.expect(!r.visible);
}

test "generation erase walks up from the edit row, clears with ED0, returns to the half line" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    r.region_drawn = true;
    r.prev_rows = 6;
    r.anchor = .{ .rows_above = 3 };
    r.region_drawn_pending_nl = true;
    r.region_drawn_pending_col = 7;
    r.frame_active = true;
    r.eraseRegion();
    const out = r.scratch.written();
    const up_at = std.mem.indexOf(u8, out, "\x1b[3A") orelse return error.TestExpectedEqual;
    const ed_at = std.mem.indexOf(u8, out, ansi.clear.to_end_of_screen) orelse return error.TestExpectedEqual;
    const back_at = std.mem.indexOf(u8, out, "\x1b[1A\r\x1b[7C") orelse return error.TestExpectedEqual;
    try std.testing.expect(up_at < ed_at and ed_at < back_at);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b7") == null); // DECSC
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b8") == null); // DECRC
    try std.testing.expect(std.mem.indexOfScalar(u8, out, '\n') == null);
    try std.testing.expect(!r.region_drawn);
}

// Ctrl+L while a reply streams used to send ED 2 straight to fd 2, outside the
// render lock, and keep the half-line: the next text started at the old column
// of an empty top row. The reset now erases the region first, clears in the
// same frame, and drops the continuation with the text it pointed at.
test "a screen reset during generation erases the region, then ED2, and drops the half line" {
    var r = RenderRegion.init(std.testing.allocator, -1, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    r.changePhaseLocked(.{ .generating = .{} });
    r.region_drawn = true;
    r.prev_rows = 6;
    r.anchor = .{ .rows_above = 3 };
    r.text_pending_newline = true;
    r.pending_col = 9;
    r.region_drawn_pending_nl = true;
    r.region_drawn_pending_col = 9;
    r.frame_active = true;
    r.resetScreenInFrame();
    const out = r.scratch.written();
    const up_at = std.mem.indexOf(u8, out, "\x1b[3A") orelse return error.TestExpectedEqual;
    const ed0_at = std.mem.indexOf(u8, out, ansi.clear.to_end_of_screen) orelse return error.TestExpectedEqual;
    try std.testing.expect(up_at < ed0_at);
    try std.testing.expect(std.mem.endsWith(u8, out, "\x1b[2J\x1b[H"));
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[3J") == null); // never the scrollback
    try std.testing.expect(!r.region_drawn);
    try std.testing.expect(!r.text_pending_newline);
    try std.testing.expectEqual(@as(u16, 0), r.pending_col);
    try std.testing.expect(!r.region_drawn_pending_nl);
    try std.testing.expectEqual(@as(u16, 0), r.region_drawn_pending_col);
    try std.testing.expect(!r.resize_seal_pending);
}

test "a screen reset at the input box erases it like clear, then ED2" {
    var r = RenderRegion.init(std.testing.allocator, -1, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    r.prev_rows = 5;
    r.anchor = .{ .rows_above = 2 };
    r.visible = true;
    r.frame_active = true;
    r.resetScreenInFrame();
    const out = r.scratch.written();
    const up_at = std.mem.indexOf(u8, out, "\x1b[2A") orelse return error.TestExpectedEqual;
    const ed0_at = std.mem.indexOf(u8, out, ansi.clear.to_end_of_screen) orelse return error.TestExpectedEqual;
    try std.testing.expect(up_at < ed0_at);
    try std.testing.expect(std.mem.endsWith(u8, out, "\x1b[2J\x1b[H"));
    try std.testing.expectEqual(@as(u16, 0), r.prev_rows);
    try std.testing.expect(!r.visible);
    // Already erased (a command ran after the read): only the screen is cleared.
    r.resetScratch();
    r.resetScreenInFrame();
    try std.testing.expectEqualStrings("\x1b[2J\x1b[H", r.scratch.written());
}

// A frame drawn at 100 columns: its top rule is 99 wide. At 60 columns a
// re-wrapping terminal holds that rule on two rows, so a climb by the frame's
// own row count stops on the rule's second half and every resize leaves the
// first half above the box (and the old footer below it).
test "after the terminal narrows, both erase paths climb the rows it re-wrapped the last frame into" {
    var r = RenderRegion.init(std.testing.allocator, -1, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    const frame = "\x1b[2K\x1b[36m" ++ "─" ** 99 ++ "\x1b[0m\r\n\x1b[2K\x1b[36m❯ \x1b[0mhi\r\n";
    r.cols = 60;

    r.reflows = true;
    r.prev_rows = 4;
    r.visible = true;
    r.anchor = reflow.Anchor.measure(frame, 1, 4, 100);
    r.frame_active = true;
    r.clearInner();
    try std.testing.expect(std.mem.indexOf(u8, r.scratch.written(), "\x1b[2A\r" ++ ansi.clear.to_end_of_screen) != null);

    r.resetScratch();
    r.region_drawn = true;
    r.prev_rows = 4;
    r.anchor = reflow.Anchor.measure(frame, 1, 4, 100);
    r.eraseRegion();
    try std.testing.expect(std.mem.indexOf(u8, r.scratch.written(), "\x1b[2A\r" ++ ansi.clear.to_end_of_screen) != null);

    // A terminal that clips (xterm, GNU screen) keeps the rule on one row:
    // climbing two would erase a line of the conversation above the box.
    r.resetScratch();
    r.reflows = false;
    r.prev_rows = 4;
    r.visible = true;
    r.anchor = reflow.Anchor.measure(frame, 1, 4, 100);
    r.clearInner();
    try std.testing.expect(std.mem.indexOf(u8, r.scratch.written(), "\x1b[1A\r" ++ ansi.clear.to_end_of_screen) != null);
}

test "a generation resize invalidates the saved half-line cursor before erase" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    // Region drawn below a half-line: the snapshot is dropped, so erase
    // returns to the start of the region's top row, which is already a fresh
    // line. No forward move to the stale column, and no extra newline.
    r.text_pending_newline = true;
    r.pending_col = 37;
    r.region_drawn = true;
    r.region_drawn_pending_nl = true;
    r.region_drawn_pending_col = 37;
    r.prev_rows = 2;
    r.anchor = .{ .rows_above = 1 };

    r.invalidateContinuationForResize();

    try std.testing.expect(!r.text_pending_newline);
    try std.testing.expectEqual(@as(u16, 0), r.pending_col);
    try std.testing.expect(!r.region_drawn_pending_nl);
    try std.testing.expectEqual(@as(u16, 0), r.region_drawn_pending_col);
    try std.testing.expect(!r.resize_seal_pending);

    r.frame_active = true;
    r.eraseRegion();
    var nb: [16]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, r.scratch.written(), ansi.cursor.forward(37, &nb)) == null);
    try std.testing.expect(std.mem.indexOf(u8, r.scratch.written(), ansi.cursor.up(1, &nb)) != null);
    const after_erase = r.scratch.written().len;
    r.sealResizedLine();
    try std.testing.expectEqual(after_erase, r.scratch.written().len);
}

test "a generation resize with the cursor on the half-line seals it exactly once" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    // Region not on screen: the cursor still sits at the half-line's end, so
    // the next write must start on a new line instead of the stale column.
    r.text_pending_newline = true;
    r.pending_col = 37;

    r.invalidateContinuationForResize();

    try std.testing.expect(!r.text_pending_newline);
    try std.testing.expectEqual(@as(u16, 0), r.pending_col);
    try std.testing.expect(r.resize_seal_pending);

    r.frame_active = true;
    const before_seal = r.scratch.written().len;
    r.sealResizedLine();
    try std.testing.expect(!r.resize_seal_pending);
    try std.testing.expectEqualStrings("\n", r.scratch.written()[before_seal..]);
    const after_seal = r.scratch.written().len;
    r.sealResizedLine();
    try std.testing.expectEqual(after_seal, r.scratch.written().len);
}

test "leaveGenerating is idempotent so a deferred fallback cannot double-finish" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.dark, .none), .none);
    defer r.deinit();
    r.changePhaseLocked(.{ .generating = .{} });
    r.prev_rows = 4;
    r.anchor = .{ .rows_above = 2 };
    // leaveGenerating ignores its App argument; the region is not drawn, so
    // nothing reaches the terminal.
    r.leaveGenerating(undefined);
    try std.testing.expect(!r.isGenerating());
    try std.testing.expect(r.ui.phase == .idle);
    try std.testing.expectEqual(@as(u16, 0), r.prev_rows);
    try std.testing.expectEqual(@as(u16, 0), r.anchor.rows_above);
    // A second call (the loop's defer after the explicit hand-off) is a no-op.
    r.text_pending_newline = true;
    r.leaveGenerating(undefined);
    try std.testing.expect(r.text_pending_newline);
}

test "setCurrentTool/clearCurrentTool: 存取 + 截断 + 归零(读 ui.tools 真相源)" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    r.changePhaseLocked(.{ .generating = .{} });
    const tools = &r.ui.phase.generating.tools;
    try std.testing.expectEqual(@as(u8, 0), tools.current_len);

    r.setCurrentTool("Bash", 1000);
    try std.testing.expectEqualStrings("Bash", tools.currentSlice());
    try std.testing.expectEqual(@as(i64, 1000), tools.current_start_ms);

    // 超 48B 的工具名应截断到 48,不越界。
    const long = "ThisIsAnAbsurdlyLongToolNameThatExceedsFortyEightBytesForSure";
    r.setCurrentTool(long, 2000);
    try std.testing.expectEqual(@as(u8, 48), tools.current_len);
    try std.testing.expectEqualStrings(long[0..48], tools.currentSlice());

    r.clearCurrentTool();
    try std.testing.expectEqual(@as(u8, 0), tools.current_len);
}

test "per-toolUse 多卡:按 id 各写各卡不互盖 + 增删(读 ui.tools 真相源)" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    r.changePhaseLocked(.{ .generating = .{} });
    const tools = &r.ui.phase.generating.tools;
    try std.testing.expectEqual(@as(u8, 0), tools.cards_len);

    // 两个并发 WebSearch:各一张卡。
    r.addToolCard("id_a", "WebSearch", "{\"query\":\"alpha\"}", 100);
    r.addToolCard("id_b", "WebSearch", "{\"query\":\"beta\"}", 200);
    try std.testing.expectEqual(@as(u8, 2), tools.cards_len);

    // 各写各的 progress,不互盖。
    r.setToolProgress("id_a", "Searching: alpha");
    r.setToolProgress("id_b", "Searching: beta");
    const ia = ui_state_mod.findCard(&r.ui, "id_a").?;
    const ib = ui_state_mod.findCard(&r.ui, "id_b").?;
    try std.testing.expectEqualStrings("Searching: alpha", tools.cards[ia].progressSlice());
    try std.testing.expectEqualStrings("Searching: beta", tools.cards[ib].progressSlice());

    // 重复 addToolCard 同 id 不新增。
    r.addToolCard("id_a", "WebSearch", "{\"query\":\"alpha\"}", 300);
    try std.testing.expectEqual(@as(u8, 2), tools.cards_len);

    // 删一张,另一张保留且 progress 不丢。
    r.clearToolCard("id_a");
    try std.testing.expectEqual(@as(u8, 1), tools.cards_len);
    try std.testing.expect(ui_state_mod.findCard(&r.ui, "id_a") == null);
    const ib2 = ui_state_mod.findCard(&r.ui, "id_b").?;
    try std.testing.expectEqualStrings("Searching: beta", tools.cards[ib2].progressSlice());

    r.clearToolCard("id_b");
    try std.testing.expectEqual(@as(u8, 0), tools.cards_len);
}

test "nextCharBytes UTF-8 宽度" {
    try std.testing.expectEqual(@as(usize, 1), nextCharBytes("a", 0));
    try std.testing.expectEqual(@as(usize, 3), nextCharBytes("中", 0)); // 中文 3 字节
    try std.testing.expectEqual(@as(usize, 1), nextCharBytes("", 0)); // 越界保底
}

test "countOutputLines:空/单行/多行/末尾换行" {
    try std.testing.expectEqual(@as(usize, 0), countOutputLines(""));
    try std.testing.expectEqual(@as(usize, 1), countOutputLines("abc")); // 无 \n
    try std.testing.expectEqual(@as(usize, 2), countOutputLines("a\nb"));
    try std.testing.expectEqual(@as(usize, 2), countOutputLines("a\nb\n")); // 末尾 \n 不算空行
    try std.testing.expectEqual(@as(usize, 3), countOutputLines("a\nb\nc"));
}

test "drawOutputWindow:窗口切片 + 截断 + 行数" {
    const a = std.testing.allocator;
    const buf = "line0\nline1\nline2\nline3";
    // top=1, view_rows=2 → 画 line1, line2。
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const n = drawOutputWindow(&aw.writer, buf, 1, 2, 80, theme_mod.dark);
    try std.testing.expectEqual(@as(u16, 2), n);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "line1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "line2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "line0") == null); // top 之上不画
    try std.testing.expect(std.mem.indexOf(u8, out, "line3") == null); // 超 view_rows 不画
    // 行不够:top=3,view_rows=5 → 只剩 line3 一行。
    var aw2: std.Io.Writer.Allocating = .init(a);
    defer aw2.deinit();
    try std.testing.expectEqual(@as(u16, 1), drawOutputWindow(&aw2.writer, buf, 3, 5, 80, theme_mod.dark));
}

test "layoutInput:逻辑行 \\n 切分" {
    const view = "abc\ndef";
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 80);
    try std.testing.expectEqual(@as(usize, 2), vl.count);
    try std.testing.expectEqualStrings("abc", view[vl.slices[0].start..vl.slices[0].end]);
    try std.testing.expectEqualStrings("def", view[vl.slices[1].start..vl.slices[1].end]);
}

test "layoutInput:软折行(窄宽)" {
    const view = "aaaaaaaa"; // 8 个 a
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 6); // inner_w=6 → avail=3 → 应折成多行
    try std.testing.expect(vl.count >= 2);
}

test "locateCursor:多行光标定位" {
    const view = "abc\ndef";
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 80);
    // 光标在第二逻辑行的 'e' 后(byte offset 5 = "abc\nd|ef")
    const loc = RenderRegion.locateCursor(view, 5, &vl);
    try std.testing.expectEqual(@as(usize, 1), loc.vline); // 第 2 行
    try std.testing.expectEqual(@as(usize, 1), loc.vcol); // 'd' 后 1 列
}

test "locateCursor:中文显示列宽" {
    const view = "中文x"; // 中(2)文(2)x(1)
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 80);
    // "中文|x" → 6 字节(2 个中文各 3 字节)
    const loc = RenderRegion.locateCursor(view, 6, &vl);
    try std.testing.expectEqual(@as(usize, 0), loc.vline);
    try std.testing.expectEqual(@as(usize, 4), loc.vcol); // 2+2 列
}

test "offsetForVisualPos:精确列" {
    const view = "aaa\nbb\ncccc";
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 80); // 3 逻辑行
    // 目标 vline=0, goal=2 → "aa|a" offset 2
    try std.testing.expectEqual(@as(usize, 2), RenderRegion.offsetForVisualPos(view, &vl, 0, 2));
}

test "offsetForVisualPos:goal 超行宽 clamp 到行尾" {
    const view = "aaa\nbb\ncccc";
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 80);
    // vline=1 是 "bb"(seg 4..6),goal=99 → clamp 到 seg.end=6(\n 前=行尾)
    try std.testing.expectEqual(@as(usize, 6), RenderRegion.offsetForVisualPos(view, &vl, 1, 99));
}

test "offsetForVisualPos:软折段落点(可视行非逻辑行)" {
    // 24 个 a,inner_w=10 → avail=7 → 软折成多段。
    const view = "a" ** 24;
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 10);
    try std.testing.expect(vl.count >= 2);
    // 第 2 可视行 goal=5 → 该段 start + 5
    const seg1 = vl.slices[1];
    try std.testing.expectEqual(seg1.start + 5, RenderRegion.offsetForVisualPos(view, &vl, 1, 5));
}

test "offsetForVisualPos:UTF-8 不落 mid-char" {
    const view = "你好世界"; // 每字 3 字节,显示宽 2
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 80);
    // goal=3(落在「好」中间显示列):约定取左缘 >= goal 的首字符 → 「世」起点 offset 6
    const off = RenderRegion.offsetForVisualPos(view, &vl, 0, 3);
    try std.testing.expectEqual(@as(usize, 0), off % 3); // 恒为字符边界(3 倍数)
    try std.testing.expectEqual(@as(usize, 6), off);
}

test "offsetForVisualPos:空 vlines 返 0" {
    const view = "";
    var vl = VisualLines.init();
    RenderRegion.layoutInput(view, &vl, 80); // push 一个空段 0..0
    try std.testing.expectEqual(@as(usize, 0), RenderRegion.offsetForVisualPos(view, &vl, 0, 5));
}

test "tryVerticalMove:多行竖移 + 边界回退 + goal 保持" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    r.cols = 80; // 宽够,3 逻辑行各成一可视行
    const view = "aaa\nbb\ncccc"; // seg: aaa(0..3) bb(4..6) cccc(7..11)

    // 末行尾(cursor=11)up → 落 bb 行,goal=4(cccc 末列)clamp 到 bb 行尾(offset 6)
    const up1 = r.tryVerticalMove(view, 11, null, false);
    try std.testing.expect(up1.moved);
    try std.testing.expectEqual(@as(usize, 6), up1.cursor); // bb 行尾(\n 前)
    try std.testing.expectEqual(@as(usize, 4), up1.goal_vcol); // goal=cccc 末列 4

    // 继续 up(带 goal=4)→ 落 aaa 行,clamp 到 aaa 尾(offset 3)
    const up2 = r.tryVerticalMove(view, up1.cursor, up1.goal_vcol, false);
    try std.testing.expect(up2.moved);
    try std.testing.expectEqual(@as(usize, 3), up2.cursor); // aaa 行尾
    try std.testing.expectEqual(@as(usize, 4), up2.goal_vcol); // goal 不变

    // 首行 up → moved=false(回退历史)
    const up3 = r.tryVerticalMove(view, up2.cursor, up2.goal_vcol, false);
    try std.testing.expect(!up3.moved);

    // 末行 down → moved=false
    const down_end = r.tryVerticalMove(view, 11, null, true);
    try std.testing.expect(!down_end.moved);

    // 中间行 down:从 bb 行尾(6)down → cccc 行 clamp goal=2 → offset 7+2=9
    const down1 = r.tryVerticalMove(view, 6, 2, true);
    try std.testing.expect(down1.moved);
    try std.testing.expectEqual(@as(usize, 9), down1.cursor);
}

test "tryVerticalMove:软折单行 up 落软折续行(可视行非逻辑行)" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    r.cols = 11; // inner_w=10 → avail=7 → 长行软折
    // 24 个 a(软折多段)+ \n + short:光标在 short 尾,up 应落到 a 的最后一个软折段
    const view = "a" ** 24 ++ "\nshort";
    const cursor = view.len; // short 尾
    const up1 = r.tryVerticalMove(view, cursor, null, false);
    try std.testing.expect(up1.moved);
    // 落点必须落在 a 行的【最后一个软折段】(21..24)内,即软折续行而非逻辑行首(0),
    // 证明竖移按可视行(软折段)而非逻辑行。goal=width("short")=5 > 3 → clamp 到段尾 24。
    try std.testing.expect(up1.cursor >= 21 and up1.cursor <= 24);
}

test "slash menu: skills appear, the window follows the selection, rows fit the terminal" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    r.cols = 40;
    var entries: [15]complete.SlashCmd = undefined;
    var names: [15][8]u8 = undefined;
    for (&entries, &names, 0..) |*entry, *name, index| {
        const text = std.fmt.bufPrint(name, "/s{d:0>2}", .{index}) catch unreachable;
        entry.* = .{
            .name = text,
            .desc = "a long description that has to be cut to the terminal width",
            .kind = .skill,
            .hint = if (index == 12) "[file]" else "",
            .source = if (index == 12) "user" else "",
        };
    }
    r.beginInput(.{ .entries = &entries });
    r.ui.phase.input.slash_sel = 12;

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const rows = r.drawSlashMenu(&out.writer, "/s");
    try std.testing.expectEqual(@as(u16, SLASH_MENU_MAX_ROWS), rows);
    const text = out.written();
    // Selection 12 of 15 with 10 rows: entries 3..12 are drawn.
    try std.testing.expect(std.mem.indexOf(u8, text, "/s12 [file]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "/s03") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "/s02") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "/s13") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "(skill)") != null); // tier unknown
    try std.testing.expect(std.mem.indexOf(u8, text, "(user)") != null); // the tier, kept when the description is cut
    var lines = std.mem.splitSequence(u8, text, "\r\n");
    while (lines.next()) |line| {
        // Strip the clear-line escape and measure the visible part.
        const visible = if (std.mem.lastIndexOfScalar(u8, line, 'K')) |k| line[k + 1 ..] else line;
        try std.testing.expect(displayWidth(visible) <= 40);
    }
}

// ---- #328: the generating region's merge window ----
// Driven by a fake clock with the timer thread off (pumpFrame stands in for
// it), bytes captured through `sink`. A real App, because drawing the region
// reads it (footer mode, agent registry, task panel).

const MergeFixture = struct {
    var now: i64 = 0;
    fn clock() i64 {
        return now;
    }

    home_buf: [512]u8 = undefined,
    home: [:0]const u8 = "",
    old_home: ?[*:0]const u8 = null,
    app_arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    app: *app_mod.App,
    out: std.Io.Writer.Allocating,
    r: RenderRegion,

    /// `merge` false keeps the default paint-through region.
    fn init(f: *MergeFixture, merge: bool) !void {
        const a = std.testing.allocator;
        const ppaths = @import("metacodes-internal").platform.paths;
        const util_fs = @import("metacodes-internal").util.fs;
        f.home = util_fs.testing.perPidDir(&f.home_buf, "cc-zig-merge-window");
        _ = @import("metacodes-internal").platform.fs.mkdir(f.home.ptr, 0o755);
        f.old_home = std.c.getenv("HOME");
        ppaths.setEnv("HOME", f.home.ptr);
        ppaths.setEnv("METACODES_NO_PROBE", "1");
        f.app_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        f.io_rt = @import("metacodes-internal").platform.signal.threadedIo(a, .{});
        f.app = try app_mod.App.init(f.app_arena.allocator(), f.io_rt.io(), .{ .model = "claude-sonnet-4-20250514" }, "test-key");
        f.out = .init(a);
        f.r = RenderRegion.init(a, -1, theme_mod.select(.monochrome, .none), .none);
        f.r.sink = &f.out.writer;
        if (merge) f.r.merge = .{ .now_ms = clock, .timer = false };
        now = 10_000;
        f.r.enterGenerating(f.app, null);
    }

    fn deinit(f: *MergeFixture) void {
        f.r.deinit();
        f.out.deinit();
        f.app.deinit();
        f.io_rt.deinit();
        f.app_arena.deinit();
        const ppaths = @import("metacodes-internal").platform.paths;
        if (f.old_home) |h| ppaths.setEnv("HOME", h) else ppaths.unsetEnv("HOME");
        @import("metacodes-internal").util.fs.testing.rmrfBestEffort(f.home);
    }

    /// Frames that drew the region (each is one DEC 2026 synchronized update).
    fn frames(f: *MergeFixture) usize {
        return std.mem.count(u8, f.out.written(), ansi.sync.begin);
    }
};

test "merge window: an isolated tick paints at once, ticks inside the window share one frame" {
    var f: MergeFixture = undefined;
    try f.init(true);
    defer f.deinit();
    f.r.tickSpinner(f.app);
    try std.testing.expectEqual(@as(usize, 1), f.frames()); // nothing in the last window: same call
    MergeFixture.now += 4;
    f.r.tickSpinner(f.app);
    MergeFixture.now += 4;
    f.r.tickSpinner(f.app);
    try std.testing.expectEqual(@as(usize, 1), f.frames()); // both wait for the window to end
    MergeFixture.now += 7; // 15 ms after the first frame
    try std.testing.expect(!f.r.pumpFrame());
    MergeFixture.now += 1;
    try std.testing.expect(f.r.pumpFrame());
    try std.testing.expectEqual(@as(usize, 2), f.frames());
    // The frame shows the latest state: three ticks advanced the spinner three times.
    try std.testing.expectEqual(@as(u8, 3), f.r.ui.phase.generating.spinner.frame);
    try std.testing.expect(!f.r.pumpFrame()); // nothing left
}

test "merge window: lines inside the window reach the terminal once, in order, with one region redraw" {
    var f: MergeFixture = undefined;
    try f.init(true);
    defer f.deinit();
    f.r.tickSpinner(f.app); // region on screen
    const before = f.out.written().len;
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        MergeFixture.now += 1;
        var buf: [16]u8 = undefined;
        f.r.writeGenText(std.fmt.bufPrint(&buf, "line {d}\n", .{i}) catch unreachable);
    }
    try std.testing.expectEqual(before, f.out.written().len); // all ten wait for the window
    MergeFixture.now += 6;
    try std.testing.expect(f.r.pumpFrame());
    const frame = f.out.written()[before..];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, ansi.sync.begin));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, frame, ansi.clear.to_end_of_screen)); // one erase, one redraw
    var at: usize = 0;
    i = 0;
    while (i < 10) : (i += 1) {
        var buf: [16]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "line {d}\n", .{i}) catch unreachable;
        const idx = std.mem.indexOfPos(u8, frame, at, line) orelse return error.TestExpectedEqual;
        at = idx + line.len;
    }
}

test "merge window: without it every request paints at once (the default)" {
    var f: MergeFixture = undefined;
    try f.init(false);
    defer f.deinit();
    f.r.tickSpinner(f.app);
    f.r.tickSpinner(f.app);
    f.r.writeGenText("a\n");
    f.r.writeGenText("b\n");
    try std.testing.expectEqual(@as(usize, 4), f.frames());
}

test "merge window: an immediate transition paints at once and satisfies the pending frame" {
    var f: MergeFixture = undefined;
    try f.init(true);
    defer f.deinit();
    f.r.tickSpinner(f.app);
    MergeFixture.now += 2;
    f.r.writeGenText("tool output\n");
    try std.testing.expect(std.mem.indexOf(u8, f.out.written(), "tool output") == null);
    f.r.flushGen(); // tool completion / interrupt
    try std.testing.expect(std.mem.indexOf(u8, f.out.written(), "tool output\n") != null);
    try std.testing.expectEqual(@as(usize, 2), f.frames());
    MergeFixture.now += 100;
    try std.testing.expect(!f.r.pumpFrame()); // nothing was left for the timer
}

test "merge window: a card's last progress is painted before the card is removed" {
    var f: MergeFixture = undefined;
    try f.init(true);
    defer f.deinit();
    f.r.addToolCard("ws", "WebSearch", "{\"query\":\"q\"}", 0);
    f.r.tickSpinner(f.app);
    MergeFixture.now += 1;
    f.r.setToolProgress("ws", "Searching: q");
    MergeFixture.now += 1;
    f.r.setToolProgress("ws", "Found 5 results for \"q\"");
    const before = f.out.written().len;
    MergeFixture.now += 1;
    f.r.clearToolCard("ws"); // the tool completed inside the window
    const shown = f.out.written()[before..];
    // 9016b64a: the result line reaches the screen before the card goes; the
    // superseded query line is the intermediate state the window drops.
    try std.testing.expect(std.mem.indexOf(u8, shown, "Found 5 results") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.out.written(), "Searching: q") == null);
    try std.testing.expect(ui_state_mod.findCard(&f.r.ui, "ws") == null);
}

test "merge window: leaveGenerating writes what is pending and leaves the timer nothing" {
    var f: MergeFixture = undefined;
    try f.init(true);
    defer f.deinit();
    f.r.tickSpinner(f.app);
    MergeFixture.now += 1;
    f.r.writeGenText("last words\n");
    f.r.leaveGenerating(f.app);
    try std.testing.expect(std.mem.indexOf(u8, f.out.written(), "last words\n") != null);
    try std.testing.expect(!f.r.paintPending());
    MergeFixture.now += 100;
    try std.testing.expect(!f.r.pumpFrame());
}

test "endScrollLine: erase, the closing newline and the redraw are one frame" {
    var f: MergeFixture = undefined;
    try f.init(false);
    defer f.deinit();
    f.r.tickSpinner(f.app);
    f.r.writeGenText("half"); // stays in the line buffer
    const before = f.out.written().len;
    f.r.endScrollLine();
    const frame = f.out.written()[before..];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, ansi.sync.begin));
    try std.testing.expect(std.mem.indexOf(u8, frame, "half\n") != null);
    try std.testing.expect(!f.r.text_pending_newline);
    // At a line start it is idempotent: nothing more is written.
    const after = f.out.written().len;
    f.r.endScrollLine();
    try std.testing.expectEqual(after, f.out.written().len);
}

test "a seal after a generation resize is written once when the region is not drawn" {
    var r = RenderRegion.init(std.testing.allocator, -1, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    r.sink = &out.writer;
    r.changePhaseLocked(.{ .generating = .{} });
    r.resize_seal_pending = true;
    r.writeGenText("next\n");
    // Before #328 the seal flushed its newline and stayed in the scratch, so it
    // went out twice: a blank line after a resize.
    try std.testing.expectEqualStrings("\nnext\n", out.written());
}

// The panic flush handles a resize the way a frame does: the half-line column
// saved when the region was drawn is stale once the line re-wraps, and a half
// line with no region under it is sealed before the pending text.
test "the panic flush measures a resize before it erases" {
    var nb: [16]u8 = undefined;
    for ([_]bool{ true, false }) |drawn| {
        var r = RenderRegion.init(std.testing.allocator, -1, theme_mod.select(.monochrome, .none), .none);
        defer r.deinit();
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        r.sink = &out.writer;
        r.changePhaseLocked(.{ .generating = .{} });
        r.cols = 80;
        r.rows = 24;
        r.reflows = true;
        r.text_pending_newline = true;
        r.pending_col = 70;
        if (drawn) {
            r.region_drawn = true;
            r.region_drawn_pending_nl = true;
            r.region_drawn_pending_col = 70;
            r.prev_rows = 2;
            r.anchor = .{ .rows_above = 1 };
        }
        try r.pending_scroll.appendSlice(std.testing.allocator, "rest\n");
        r.size_override = .{ .rows = 24, .cols = 50 }; // narrowed inside the window

        try std.testing.expect(r.flushForPanic());
        defer r.unlock();
        try std.testing.expectEqual(@as(u16, 50), r.cols);
        if (drawn) {
            // Erased back to the region's top row, a fresh line: no move to
            // the stale column, no extra newline.
            try std.testing.expect(std.mem.indexOf(u8, out.written(), ansi.cursor.forward(70, &nb)) == null);
            try std.testing.expect(std.mem.endsWith(u8, out.written(), ansi.cursor.show ++ "rest\n"));
        } else {
            try std.testing.expectEqualStrings("\nrest\n", out.written());
        }
    }
}

test "merge window: the timer thread paints a deferred frame and deinit joins it" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var r = RenderRegion.init(std.testing.allocator, -1, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit(); // joins the timer thread
    r.sink = &out.writer;
    r.enableMergeWindow();
    r.merge.?.sched.window_ms = 200; // wide enough that two back-to-back calls share it on a loaded host
    r.changePhaseLocked(.{ .generating = .{} });
    r.writeGenText("first\n"); // isolated: written in this call
    r.writeGenText("second\n"); // inside the window: the timer writes it
    r.lock();
    const deferred = std.mem.indexOf(u8, out.written(), "second") == null;
    r.unlock();
    try std.testing.expect(deferred);
    var waited: u32 = 0;
    while (waited < 2000) : (waited += 5) {
        r.lock();
        const done = std.mem.indexOf(u8, out.written(), "second\n") != null;
        r.unlock();
        if (done) break;
        util_time.sleepMs(5);
    }
    r.lock();
    defer r.unlock();
    try std.testing.expectEqualStrings("first\nsecond\n", out.written());
}

test "the generating input box is the region's own copy, not the watcher's buffer" {
    var r = RenderRegion.init(std.testing.allocator, -1, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    r.changePhaseLocked(.{ .generating = .{} });
    var watcher_buf = [_]u8{ 'd', 'r', 'a', 'f', 't' };
    r.setGenInput(&watcher_buf, 5);
    // The watcher's next key reallocates (here: overwrites) its buffer before
    // anyone repaints; the region still shows what it was given.
    @memset(&watcher_buf, 'X');
    try std.testing.expectEqualStrings("draft", r.ui.phase.generating.interaction.editor.view);
    try std.testing.expectEqual(@as(usize, 5), r.ui.phase.generating.interaction.editor.cursor);
}

test "soft-wrapping an assistant line keeps a file hyperlink escape whole" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    r.cols = 20;
    r.hold_paint = true;
    r.writeGenAssistantText("see [notes.txt](/tmp/a/very/long/directory/name/notes.txt) now\n");
    const open = ansi.hyperlink.open_prefix ++ "file:///tmp/a/very/long/directory/name/notes.txt" ++ ansi.hyperlink.open_suffix;
    try std.testing.expect(std.mem.indexOf(u8, r.pending_scroll.items, open) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.pending_scroll.items, "\n") == r.pending_scroll.items.len - 1);
}

test "soft-wrapping a long link label closes the link before the indent and reopens it after" {
    var r = RenderRegion.init(std.testing.allocator, 2, theme_mod.select(.monochrome, .none), .none);
    defer r.deinit();
    r.cols = 20;
    r.hold_paint = true;
    r.writeGenAssistantText("[a label far too long for one row](/tmp/n.txt)\n");
    const open = ansi.hyperlink.open_prefix ++ "file:///tmp/n.txt" ++ ansi.hyperlink.open_suffix;
    const wrap = ansi.sgr.reset ++ ansi.hyperlink.close ++ "\n  " ++ open;
    try std.testing.expect(std.mem.indexOf(u8, r.pending_scroll.items, wrap) != null);
}
