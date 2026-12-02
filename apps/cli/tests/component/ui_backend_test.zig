//! L2 组件测试:UI 解耦协议 + backend(阶段 A)。
//!
//! 两部分:
//! 1. **Mock backend**(收 CoreEvent 进 ArrayList)+ 事件序列断言——证明"换 UI
//!    后端"真可行(plan §可测试性:agent_loop 未来能用 mock backend 纯测)。
//! 2. **TuiBackend 适配**:emit(CoreEvent) → 断言 RenderRegion 状态变化;
//!    poll(MsgQueue/AbortSignal) → 断言产出对应 UiEvent。
//!
//! 全内存级:RenderRegion 用 /dev/null fd 构造,generating=false 故 emit 不触发
//! 终端 IO(只改 ui 状态)。

const std = @import("std");
const testing = std.testing;
const cc = @import("cc");
const core = @import("test_core");
const pfs = @import("platform").fs; // 可移植文件 IO(std.c.open 的 O 在 Windows 是 void)
const ppaths = @import("platform").paths;

const ui_event = core.ui_event;
const ui_backend = core.ui_backend;
const tui_backend = cc.tui_backend;
const render_region = cc.tui_render_region;
const theme_mod = cc.tui_theme;
const msg_queue = cc.repl_msg_queue;
const history_mod = cc.repl_history;
const abort = core.util_abort;

const CoreEvent = ui_event.CoreEvent;
const UiEvent = ui_event.UiEvent;
const UiBackend = ui_backend.UiBackend;
const SessionId = ui_backend.SessionId;

// ---------------------------------------------------------------------------
// Part 1:Mock backend —— 收 CoreEvent 进 ArrayList,证明 vtable 契约可换实现。
// ---------------------------------------------------------------------------

const MockBackend = struct {
    events: std.ArrayList(CoreEvent) = .empty,
    allocator: std.mem.Allocator,
    /// poll 预置事件队列(测 UI→core 方向)。
    pending: std.ArrayList(UiEvent) = .empty,
    poll_idx: usize = 0,

    fn init(allocator: std.mem.Allocator) MockBackend {
        return .{ .allocator = allocator };
    }
    fn deinit(self: *MockBackend) void {
        self.events.deinit(self.allocator);
        self.pending.deinit(self.allocator);
    }

    fn backend(self: *MockBackend) UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emitThunk, .poll = pollThunk };
    }

    fn emitThunk(ctx: *anyopaque, _: SessionId, ev: CoreEvent) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        // 注:mock 直接存 CoreEvent(含 borrow slice)。测试里 slice 指向静态字面量,
        // 生命周期覆盖整个测试,安全。真实后端必须同步拷贝。
        self.events.append(self.allocator, ev) catch unreachable;
    }
    fn pollThunk(ctx: *anyopaque, _: SessionId) ?UiEvent {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.poll_idx >= self.pending.items.len) return null;
        defer self.poll_idx += 1;
        return self.pending.items[self.poll_idx];
    }
};

/// 测试用的占位 session(N=1,所有调用都用它)。
const S: SessionId = SessionId.single;

test "mock backend: emit 序列被完整记录" {
    var mb = MockBackend.init(testing.allocator);
    defer mb.deinit();
    const be = mb.backend();

    be.emitEvent(S, .{ .text_chunk = "hi" });
    be.emitEvent(S, .{ .tool_start = .{ .id = "t1", .name = "Bash", .input = "{}" } });
    be.emitEvent(S, .{ .tool_progress = .{ .id = "t1", .text = "running" } });
    be.emitEvent(S, .{ .tool_result = .{ .id = "t1", .name = "Bash", .input = "{}", .content = "ok", .is_error = false } });
    be.emitEvent(S, .stream_done);

    try testing.expectEqual(@as(usize, 5), mb.events.items.len);
    try testing.expectEqualStrings("hi", mb.events.items[0].text_chunk);
    try testing.expectEqualStrings("Bash", mb.events.items[1].tool_start.name);
    try testing.expectEqualStrings("running", mb.events.items[2].tool_progress.text);
    try testing.expect(!mb.events.items[3].tool_result.is_error);
    try testing.expectEqual(CoreEvent.stream_done, mb.events.items[4]);
}

test "mock backend: poll 按序产出 UiEvent" {
    var mb = MockBackend.init(testing.allocator);
    defer mb.deinit();
    try mb.pending.append(testing.allocator, .{ .interrupt = .user_ctrl_c });
    try mb.pending.append(testing.allocator, .{ .queue_message = "next" });
    const be = mb.backend();

    const e1 = be.pollEvent(S) orelse return error.NoEvent;
    try testing.expectEqual(abort.Reason.user_ctrl_c, e1.interrupt);
    const e2 = be.pollEvent(S) orelse return error.NoEvent;
    try testing.expectEqualStrings("next", e2.queue_message);
    try testing.expect(be.pollEvent(S) == null); // 耗尽返 null
}

// ---------------------------------------------------------------------------
// Part 2:TuiBackend 适配 —— emit → RenderRegion 状态,poll → UiEvent。
// ---------------------------------------------------------------------------

fn makeRegion(allocator: std.mem.Allocator) !render_region.RenderRegion {
    // /dev/null fd:getSize 失败回退 24x80。固定区从未画过(无 gen_app),emit 不重画区。
    const fd = pfs.open(ppaths.null_device, .{ .ACCMODE = .WRONLY }, 0);
    if (fd < 0) return error.OpenDevNull;
    const th = theme_mod.select(.dark, .none);
    var region = render_region.RenderRegion.init(allocator, fd, th, .none);
    // 工具事件只在回复期间到达,工具状态归生成期所有(#330):进入一个回复阶段,
    // 走公开的 phase_change 事件(enterGenerating 需要真 App)。
    _ = cc.tui_ui.dispatch(&region.ui, .{ .phase_change = .{ .generating = .{} } });
    return region;
}

fn tools(region: *render_region.RenderRegion) *cc.tui_ui_state.ToolsState {
    return &region.ui.phase.generating.tools;
}

test "TuiBackend.emit: set_current_tool / clear_current_tool → spinner 状态" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var tb = tui_backend.TuiBackend.init(&region);
    const be = tb.backend();

    be.emitEvent(S, .{ .set_current_tool = .{ .name = "Grep" } });
    try testing.expectEqualStrings("Grep", tools(&region).currentSlice());

    be.emitEvent(S, .clear_current_tool);
    try testing.expectEqual(@as(usize, 0), tools(&region).currentSlice().len);
}

test "TuiBackend.emit: tool_start(普通工具)→ backend 自决喂 spinner(spinner_fed)" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var tb = tui_backend.TuiBackend.init(&region);
    const be = tb.backend();
    be.emitEvent(S, .{ .tool_start = .{ .id = "x", .name = "Grep", .input = "{}" } });
    // 层泄漏修复后:spinner 喂归 backend。普通工具(showStartCard,非进度卡)→ 喂第一个。
    try testing.expectEqualStrings("Grep", tools(&region).currentSlice());
    // clear_current_tool 重置 spinner_fed,清当前工具。
    be.emitEvent(S, .clear_current_tool);
    try testing.expectEqual(@as(usize, 0), tools(&region).currentSlice().len);
}

test "TuiBackend.emit: tool_start(WebSearch) → backend 自决进度卡 addToolCard + progress + clear" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var tb = tui_backend.TuiBackend.init(&region);
    const be = tb.backend();

    be.emitEvent(S, .{ .tool_start = .{ .id = "ws1", .name = "WebSearch", .input = "{}" } });
    try testing.expectEqual(@as(u8, 1), tools(&region).cards_len);
    try testing.expectEqualStrings("WebSearch", tools(&region).cards[0].nameSlice());

    be.emitEvent(S, .{ .tool_progress = .{ .id = "ws1", .text = "Found 3" } });
    try testing.expectEqualStrings("Found 3", tools(&region).cards[0].progressSlice());

    be.emitEvent(S, .{ .tool_result = .{ .id = "ws1", .name = "WebSearch", .input = "{}", .content = "", .is_error = false } });
    try testing.expectEqual(@as(u8, 0), tools(&region).cards_len);
}

test "TuiBackend.emit: 类A(Bash)live card 两态 + 单条 tool_result 即 commit(P2.1 收敛)" {
    // 对齐 cc 2.1.165:Bash 执行期动态卡,完成 commit 进 scrollback(过去式标题)。
    // P2.1:agent_loop 每工具只发**一条**真 content 的 tool_result(不再空+实双发),backend
    // 无需 content.len>0 去重——每条 tool_result 都 commit 一次。本测守卫"单发即 commit"。
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var tb = tui_backend.TuiBackend.init(&region);
    // commitToolCard 需 theme+alloc(production 在 loop.zig 构造时设);测试显式设上。
    tb.theme = &region.theme;
    tb.alloc = testing.allocator;
    const be = tb.backend();

    // tool_start:类A 占动态卡 + 喂底部 spinner(卡 + spinner 并存)。
    be.emitEvent(S, .{ .tool_start = .{ .id = "b1", .name = "Bash", .input =
        \\{"command":"echo hi"}
    } });
    try testing.expectEqual(@as(u8, 1), tools(&region).cards_len);
    try testing.expectEqualStrings("Bash", tools(&region).cards[0].nameSlice());
    try testing.expectEqualStrings("Bash", tools(&region).currentSlice()); // spinner 也喂了

    // 单条 tool_result(真 content)→ commit + 清卡。
    be.emitEvent(S, .{ .tool_result = .{ .id = "b1", .name = "Bash", .input =
        \\{"command":"echo hi"}
    , .content =
        \\{"stdout":"hi\n","exit_code":0}
    , .is_error = false, .elapsed_ms = 100 } });
    try testing.expectEqual(@as(u8, 0), tools(&region).cards_len); // 卡已 commit 移除
}

test "TuiBackend.emit: 空 content 的类A tool_result 也 commit(P2.1 修空输出工具不渲染的潜藏坑)" {
    // 旧的 content.len>0 门槛会把"空输出工具"(如 echo 无输出)的结果卡吞掉不 commit。
    // P2.1 去门槛后,空 content 也 commit——空输出工具的卡也进 scrollback(两侧齐全)。
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var tb = tui_backend.TuiBackend.init(&region);
    tb.theme = &region.theme;
    tb.alloc = testing.allocator;
    const be = tb.backend();

    be.emitEvent(S, .{ .tool_start = .{ .id = "b2", .name = "Bash", .input =
        \\{"command":"true"}
    } });
    try testing.expectEqual(@as(u8, 1), tools(&region).cards_len);

    // 空 content 的单条 tool_result 也应 commit(不再被吞)。
    be.emitEvent(S, .{ .tool_result = .{ .id = "b2", .name = "Bash", .input =
        \\{"command":"true"}
    , .content = "", .is_error = false, .elapsed_ms = 5 } });
    try testing.expectEqual(@as(u8, 0), tools(&region).cards_len); // 空输出也 commit 移除
}

test "TuiBackend.emit: usage 累加进 usage_acc" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var acc = cc.app_module.UsageTotals{};
    var tb = tui_backend.TuiBackend.init(&region);
    tb.usage_acc = &acc;
    const be = tb.backend();

    be.emitEvent(S, .{ .usage = .{ .input_tokens = 100, .output_tokens = 20 } });
    be.emitEvent(S, .{ .usage = .{ .input_tokens = 5, .output_tokens = 3, .cache_read_input_tokens = 50 } });

    try testing.expectEqual(@as(u64, 105), acc.input_tokens);
    try testing.expectEqual(@as(u64, 23), acc.output_tokens);
    try testing.expectEqual(@as(u64, 50), acc.cache_read_input_tokens);
}

test "TuiBackend.poll: AbortSignal → interrupt(优先于 queue)" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var q = msg_queue.MsgQueue.init(testing.allocator);
    defer q.deinit();
    var sig = abort.AbortSignal.init();

    var tb = tui_backend.TuiBackend.init(&region);
    tb.queue = &q;
    tb.abort_signal = &sig;
    const be = tb.backend();

    // 未中断 + 空队列 → null
    try testing.expect(be.pollEvent(S) == null);

    // 入队一条 + 触发中断:interrupt 优先,消息留在队列(Run 结束后 REPL 续发)
    _ = q.push("queued");
    sig.abort(.timeout);
    const e = be.pollEvent(S) orelse return error.NoEvent;
    try testing.expectEqual(abort.Reason.timeout, e.interrupt);
    try testing.expectEqual(@as(usize, 1), q.len());
}

test "TuiBackend.poll: 仅队列有消息 → queue_message" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var q = msg_queue.MsgQueue.init(testing.allocator);
    defer q.deinit();

    var tb = tui_backend.TuiBackend.init(&region);
    tb.queue = &q;
    const be = tb.backend();

    _ = q.push("hello");
    const e = be.pollEvent(S) orelse return error.NoEvent;
    try testing.expectEqualStrings("hello", e.queue_message);
    testing.allocator.free(e.queue_message); // poll 转移所有权,调用方 free
    try testing.expect(be.pollEvent(S) == null); // 取完返 null
}

test "TuiBackend.poll: 队首是 REPL 命令 → 留在队列,后面的普通消息一起等(FIFO 不重排)" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var q = msg_queue.MsgQueue.init(testing.allocator);
    defer q.deinit();

    var tb = tui_backend.TuiBackend.init(&region);
    tb.queue = &q;
    const be = tb.backend();

    // `/model`、`!shell`、裸 `exit` 都归 REPL:Core 不认识它们,不能当 prompt 喂给模型(#115 review)。
    _ = q.push("/model claude-x");
    _ = q.push("plain steer");
    try testing.expect(be.pollEvent(S) == null);
    try testing.expectEqual(@as(usize, 2), q.len()); // 一条都没动

    // REPL 在 Run 结束后按老规矩取走命令,下一轮 poll 才轮到普通消息。
    const cmd = q.popFront() orelse return error.NoEvent;
    testing.allocator.free(cmd);
    const e = be.pollEvent(S) orelse return error.NoEvent;
    try testing.expectEqualStrings("plain steer", e.queue_message);
    testing.allocator.free(e.queue_message);

    _ = q.push("!ls");
    try testing.expect(be.pollEvent(S) == null);
    _ = q.push("exit");
    try testing.expect(be.pollEvent(S) == null);
    try testing.expectEqual(@as(usize, 2), q.len());
}

test "TuiBackend.poll: 取走的消息进 readline 历史(与 Run 之间消费队列时对齐)" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var q = msg_queue.MsgQueue.init(testing.allocator);
    defer q.deinit();
    var hist = history_mod.History.init(testing.allocator);
    defer hist.deinit();

    var tb = tui_backend.TuiBackend.init(&region);
    tb.queue = &q;
    tb.history = &hist;
    const be = tb.backend();

    _ = q.push("remember me");
    const e = be.pollEvent(S) orelse return error.NoEvent;
    testing.allocator.free(e.queue_message);
    try testing.expectEqual(@as(usize, 1), hist.len());
    const back = (try hist.prev("")) orelse return error.NoEvent;
    try testing.expectEqualStrings("remember me", back);
}

/// Hands every allocation to `backing`; on each free, counts whether the
/// region's generating input box was still showing a draft at that moment.
const DraftFreeProbe = struct {
    backing: std.mem.Allocator,
    region: *render_region.RenderRegion,
    frees: usize = 0,
    freed_while_shown: usize = 0,

    fn allocator(self: *DraftFreeProbe) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *DraftFreeProbe = @ptrCast(@alignCast(ctx));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *DraftFreeProbe = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *DraftFreeProbe = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *DraftFreeProbe = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        if (self.region.ui.phase.generating.interaction.editor.view.len != 0) self.freed_while_shown += 1;
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

// On an error return the turn's deferred TuiBackend.deinit runs before the
// generating phase is left, so the box may still be drawn after it. deinit
// must take the draft off the box before freeing it: the probe sees every
// free of the draft's buffers and checks the box at that moment. (A dialog's
// stop and restart of the watcher is the pty case
// test_reply_draft_survives_a_permission_dialog.)
test "TuiBackend.deinit: the box no longer shows the draft when its buffers are freed" {
    var region = try makeRegion(testing.allocator);
    defer region.deinit();
    var probe: DraftFreeProbe = .{ .backing = testing.allocator, .region = &region };
    var tb = tui_backend.TuiBackend.init(&region);
    // What startInput creates and a watcher publishes after typing.
    tb.draft = cc.repl_input.LineEditor.init(probe.allocator());
    try tb.draft.?.setLine("keep me");
    region.setGenInput(tb.draft.?.view(), tb.draft.?.cursor);
    try testing.expectEqualStrings("keep me", region.ui.phase.generating.interaction.editor.view);
    const frees_before = probe.frees;

    tb.deinit();
    try testing.expect(tb.draft == null);
    try testing.expect(probe.frees > frees_before); // the draft really went through the probe
    try testing.expectEqual(@as(usize, 0), probe.freed_while_shown);
}

// ---------------------------------------------------------------------------
// Part 3:WriterBackend 字节锁 —— 喂 CoreEvent,断言 sink 收到的字节 == legacy 串。
// 这是阶段 B1 原子切换前的字节精确保险:print-only 路径(DebugWriter/Sink)的输出
// 必须和旧 agent_loop 直 print 逐字节一致。
// ---------------------------------------------------------------------------

const writer_backend = core.writer_backend;

const CaptureSink = struct {
    buf: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    fn init(a: std.mem.Allocator) CaptureSink {
        return .{ .allocator = a };
    }
    fn deinit(self: *CaptureSink) void {
        self.buf.deinit(self.allocator);
    }
    fn sink(ctx: *anyopaque, bytes: []const u8) void {
        const self: *CaptureSink = @ptrCast(@alignCast(ctx));
        self.buf.appendSlice(self.allocator, bytes) catch unreachable;
    }
};

test "WriterBackend 字节锁: stream_begin/text/stream_done(colorize) == legacy 括号" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink, .colorize = true };
    const be = wb.backend();

    be.emitEvent(S, .stream_begin);
    be.emitEvent(S, .{ .text_chunk = "hello world" });
    be.emitEvent(S, .stream_done);
    // legacy:print("\x1b[32m") + print("{s}",text) + print("\x1b[0m\n")
    try testing.expectEqualStrings("\x1b[32mhello world\x1b[0m\n", cap.buf.items);
}

test "WriterBackend 字节锁: !colorize → 无括号,stream_done 仍发 \\n" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink, .colorize = false };
    const be = wb.backend();

    be.emitEvent(S, .stream_begin); // 无 colorize → 不发
    be.emitEvent(S, .{ .text_chunk = "abc" });
    be.emitEvent(S, .stream_done); // 仍发 \n(legacy :422)
    try testing.expectEqualStrings("abc\n", cap.buf.items);
}

test "WriterBackend 字节锁: auto_compact == legacy 行" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink };
    const be = wb.backend();

    be.emitEvent(S, .{ .auto_compact = .{ .dropped = 5, .kept = 12 } });
    try testing.expectEqualStrings("\x1b[33m[auto-compacted 5 old messages, kept last 12; cause=trigger]\x1b[0m\n", cap.buf.items);
}

test "WriterBackend 字节锁: context-window recovery is not printed as a compaction" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink };
    const be = wb.backend();

    be.emitEvent(S, .{ .auto_compact = .{ .dropped = 2, .kept = 3344, .cause = "context_window_exceeded_trim" } });
    try testing.expectEqualStrings("\x1b[33m[context-window recovery (context_window_exceeded_trim): dropped 2 oldest messages, kept 3344]\x1b[0m\n", cap.buf.items);
    cap.buf.clearRetainingCapacity();
    be.emitEvent(S, .{ .auto_compact = .{ .dropped = 3300, .kept = 10, .cause = "context_window_exceeded_recovery" } });
    try testing.expectEqualStrings("\x1b[33m[context-window recovery (context_window_exceeded_recovery): dropped 3300 oldest messages, kept 10]\x1b[0m\n", cap.buf.items);
}

test "WriterBackend 字节锁: context_warning visible" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink };
    const be = wb.backend();

    be.emitEvent(S, .{ .context_warning = .{
        .current_tokens = 160_000,
        .warning_threshold = 160_000,
        .auto_compact_threshold = 167_000,
        .blocking_limit = 177_000,
        .level = "medium",
    } });
    try testing.expectEqualStrings("\x1b[33m[context warning: 160000/160000 tokens, auto-compact at 167000, blocking at 177000]\x1b[0m\n", cap.buf.items);
}

test "WriterBackend 字节锁: retry 门控 + legacy 格式" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink, .colorize = true, .show_retry = true };
    const be = wb.backend();

    // attempt < 3 → 隐藏(降噪)
    be.emitEvent(S, .{ .retry_notice = .{ .attempt = 1, .max = 10, .delay_ms = 500 } });
    be.emitEvent(S, .{ .retry_notice = .{ .attempt = 2, .max = 10, .delay_ms = 500 } });
    try testing.expectEqual(@as(usize, 0), cap.buf.items.len);

    // attempt >= 3 → 显示(secs=ceil(2000/1000)=2)
    be.emitEvent(S, .{ .retry_notice = .{ .attempt = 3, .max = 10, .delay_ms = 2000 } });
    try testing.expectEqualStrings("\x1b[2mRetrying in 2s… (attempt 3/10)\x1b[0m\n", cap.buf.items);
}

test "WriterBackend 字节锁: !show_retry → 完全静默" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink, .show_retry = false };
    const be = wb.backend();
    be.emitEvent(S, .{ .retry_notice = .{ .attempt = 5, .max = 10, .delay_ms = 1000 } });
    try testing.expectEqual(@as(usize, 0), cap.buf.items.len);
}

test "WriterBackend 字节锁: verbose tool_start(card=false) == legacy [Tool: name]" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink, .verbose = true };
    const be = wb.backend();
    be.emitEvent(S, .{ .tool_start = .{ .id = "t", .name = "Bash", .input = "{}" } });
    try testing.expectEqualStrings("\n\x1b[35m[Tool: Bash]\x1b[0m", cap.buf.items);
}

test "WriterBackend: 卡/spinner/progress/usage 事件全 no-op(print-only 不收卡字节)" {
    var cap = CaptureSink.init(testing.allocator);
    defer cap.deinit();
    var wb = writer_backend.WriterBackend{ .sink_ctx = @ptrCast(&cap), .sink = CaptureSink.sink, .verbose = false };
    const be = wb.backend();

    be.emitEvent(S, .{ .tool_start = .{ .id = "t", .name = "WebSearch", .input = "{}" } });
    be.emitEvent(S, .{ .set_current_tool = .{ .name = "Bash" } });
    be.emitEvent(S, .{ .tool_progress = .{ .id = "t", .text = "Found 3" } });
    be.emitEvent(S, .clear_current_tool);
    be.emitEvent(S, .{ .tool_result = .{ .id = "t", .name = "Bash", .input = "{}", .content = "ok", .is_error = false, .elapsed_ms = 10 } });
    be.emitEvent(S, .{ .usage = .{ .input_tokens = 5 } });
    // verbose=false tool_start(card=false) 也不发 → 全程零字节。
    try testing.expectEqual(@as(usize, 0), cap.buf.items.len);
}

test "WriterBackend.initNull: 丢弃一切 + poll 恒 null" {
    var wb = writer_backend.WriterBackend.initNull();
    const be = wb.backend();
    be.emitEvent(S, .{ .text_chunk = "discarded" });
    be.emitEvent(S, .stream_done);
    try testing.expect(be.pollEvent(S) == null);
}
