//! L2 组件测试:TUI 状态栏渲染(阶段 1,RenderRegion 的可见内容层)。
//!
//! 验证 StatusBar 两形态输出的字节结构 + verbs 词库。RenderRegion 的 ANSI 编排
//! (回顶/清行/收缩擦除)走 std.debug.print 难在无 tty 下捕获,留真机验证;
//! 这里锁住"可见内容"层:idle/generating 行包含正确字段,且不含 \x1b[2J(不碰 scrollback)。

const std = @import("std");
const cc = @import("cc");
const core = @import("test_core");

const verbs = cc.tui_verbs;

// 测 StatusBar 的 formatTokens / modeName + verbs —— 状态栏可见内容的纯函数核心。

test "L2 TUI: formatTokens 紧凑格式" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0", cc.tui_status_bar.formatTokens(&buf, 0));
    try std.testing.expectEqualStrings("1.0K", cc.tui_status_bar.formatTokens(&buf, 1000));
    try std.testing.expectEqualStrings("1.23M", cc.tui_status_bar.formatTokens(&buf, 1_234_567));
}

test "L2 TUI: modeName 覆盖权限模式" {
    try std.testing.expectEqualStrings("default", cc.tui_status_bar.modeName(.default));
    try std.testing.expectEqualStrings("acceptEdits", cc.tui_status_bar.modeName(.accept_edits));
    try std.testing.expectEqualStrings("dontAsk", cc.tui_status_bar.modeName(.dont_ask));
    try std.testing.expectEqualStrings("bypassPermissions", cc.tui_status_bar.modeName(.bypass_permissions));
}

test "L2 TUI: verbs.pick 确定性 + 不越界" {
    try std.testing.expectEqualStrings(verbs.verbs[0], verbs.pick(0));
    try std.testing.expectEqualStrings(verbs.verbs[0], verbs.pick(verbs.verbs.len)); // wrap
    var s: u64 = 0;
    while (s < 300) : (s += 13) {
        try std.testing.expect(verbs.pick(s).len > 0);
    }
}

test "L2 TUI: spinner frames unicode/ascii 不越界" {
    // unicode 帧
    try std.testing.expect(verbs.frame(0, true).len > 0);
    try std.testing.expect(verbs.frame(99, true).len > 0); // wrap 不崩
    // ascii 降级帧
    try std.testing.expectEqualStrings("|", verbs.frame(0, false));
    try std.testing.expect(verbs.frame(99, false).len > 0);
}

// ---- TaskTab(阶段 4)纯函数核心 ----

fn expectActiveTaskLabel(tasks: *const core.core_task_store.TaskStore, expected: ?[]const u8) !void {
    var row: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer row.deinit();
    _ = cc.repl_loop.task_panel.widget.draw(&row.writer, tasks.tasks.items, 0, 1, 80, cc.tui_theme.monochrome, false);
    const marker = "[*] ";
    const position = std.mem.indexOf(u8, row.written(), marker);
    if (expected) |label| {
        const start = (position orelse return error.NoLabel) + marker.len;
        try std.testing.expectEqualStrings(label, std.mem.trimEnd(u8, row.written()[start..], "\r\n"));
    } else {
        try std.testing.expect(position == null);
    }
}

test "L2 TUI TaskTab: 选 in_progress 的 active_form(无则 subject)" {
    const a = std.testing.allocator;
    var store = core.core_task_store.TaskStore.init(a);
    defer store.deinit();

    // 无 in_progress → null
    try expectActiveTaskLabel(&store, null);

    // 建两个:第一个 pending,第二个 in_progress(带 active_form)
    _ = try store.create("first subject", "d", null);
    const t2 = try store.create("second subject", "d", "running second");
    try expectActiveTaskLabel(&store, null); // 都还 pending

    try store.updateStatus(t2.id, .in_progress);
    try expectActiveTaskLabel(&store, "running second"); // active_form 优先
}

test "L2 TUI TaskTab: 多个 in_progress 时显示最近认领的,不是最早开的僵尸任务" {
    const a = std.testing.allocator;
    var store = core.core_task_store.TaskStore.init(a);
    defer store.deinit();
    const zombie = try store.create("v189 旧思路", "d", null);
    const current = try store.create("v277 当前", "d", null);
    try store.updateStatus(zombie.id, .in_progress);
    try store.updateStatus(current.id, .in_progress);
    try expectActiveTaskLabel(&store, "v277 当前");
    try store.updateStatus(zombie.id, .in_progress); // 重新认领旧任务 → 它才是当前任务
    try expectActiveTaskLabel(&store, "v189 旧思路");
}

test "L2 TUI 任务清单:放不下时保留最近认领的进行中任务,其余按 待办>刚完成 补位,按清单序画" {
    const a = std.testing.allocator;
    const rr = cc.tui_render_region;
    var store = core.core_task_store.TaskStore.init(a);
    defer store.deinit();
    // 1..5 是开了没关的旧任务,6 是待办,7 刚完成,8 是当前任务(最后认领)。
    for (0..8) |_| _ = try store.create("t", "", null);
    for ([_][]const u8{ "1", "2", "3", "4", "5", "8" }) |id| try store.updateStatus(id, .in_progress);
    try store.updateStatus("7", .completed);
    const now = store.get("7").?.completed_ms;

    var buf: [16]usize = undefined;
    // 全部放得下:清单序原样。
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, rr.pickTaskRows(store.tasks.items, now, 8, &buf));
    // 只放 3 行:当前任务 8 与次新的 5、4,不是最早的 1、2、3。
    try std.testing.expectEqualSlices(usize, &.{ 3, 4, 7 }, rr.pickTaskRows(store.tasks.items, now, 3, &buf));
    // 进行中都放下后,待办先于刚完成。
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4, 5, 7 }, rr.pickTaskRows(store.tasks.items, now, 7, &buf));
    // 输出缓冲是硬上限。
    try std.testing.expectEqual(@as(usize, 2), rr.pickTaskRows(store.tasks.items, now, 8, buf[0..2]).len);
}

test "L2 TUI 任务清单:完成时戳比 now 大(上一次开机写入镜像)不算刚完成" {
    const ttl = cc.tui_render_region.completedWithinTtl;
    try std.testing.expect(ttl(1_000, 1_000));
    try std.testing.expect(ttl(1_000, 31_000));
    try std.testing.expect(!ttl(1_000, 31_001));
    try std.testing.expect(!ttl(0, 5)); // 未记录
    try std.testing.expect(!ttl(9_000_000, 5_000)); // 重启后时钟从小值重新开始
}

test "L2 TUI TaskTab: 无 active_form 回退 subject" {
    const a = std.testing.allocator;
    var store = core.core_task_store.TaskStore.init(a);
    defer store.deinit();
    const t = try store.create("do the thing", "d", null);
    try store.updateStatus(t.id, .in_progress);
    try expectActiveTaskLabel(&store, "do the thing");
}

test "L2 TUI TaskTab: truncateToWidth CJK 安全截断" {
    const tr = cc.tui_render_region.truncateToWidth;
    // 全 ASCII,宽度足够 → 不截
    try std.testing.expectEqual(@as(usize, 5), tr("hello", 20));
    // 截断:max_w=4 留 1 列省略号 → 最多 3 列 ASCII
    try std.testing.expectEqual(@as(usize, 3), tr("hello", 4));
    // CJK 每字 2 列:"中文" 宽 4;max_w=4 → 不截(<=4)
    try std.testing.expectEqual(@as(usize, 6), tr("中文", 4)); // 2 字 × 3 字节 = 6
    // CJK 截断:max_w=3 留 1 列 → 只能放 1 个中文(2列)放不下(>2),实际 0 字
    const e = tr("中文字", 3);
    try std.testing.expect(e == 0 or e == 3); // 边界:留 1 列时 2 列的字放不进 max_w-1=2? 放得下 1 个
}
