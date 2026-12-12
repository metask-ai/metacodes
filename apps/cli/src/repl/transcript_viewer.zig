//! Transcript viewer:Ctrl+O 打开的对话浏览器。
//!
//! **alt-screen 全屏模式(2026-06-13,根治多 agent"显两份"/footer 堆叠/几何漂移)**:进 `ESC[?1049h`
//! 切独立缓冲(主屏 grid+光标整屏保存)→ 全帧绝对定位画 transcript + 末2行 footer → 退出 `ESC[?1049l`
//! 由终端**自动逐字节恢复主缓冲**(banner+对话+输入框原样回来,零工作、零漂移、零 scrollback 污染)。
//! 空缓冲 + 绝对定位 → 天然无两份、无滚动。早期试过 inline(不进 alt-screen)既要覆盖滚进可视区的对话、
//! 又要退出不滚动,本质矛盾无法兼得(DIFF#6/#7 的"对齐 cc 不进 alt-screen"满足不了长对话),故改 alt-screen。
//!
//! 键(对齐 cc:↑↓ 主滚动 + ctrl+o toggle;保留 vim 键作增强):
//!   ↓ / j / Space   向下滚一行       ↑ / k   向上滚一行
//!   { / }           上/下一条 user prompt
//!   g / G           顶 / 底
//!   q / Esc / Ctrl+O 退出(ctrl+o 对称开关;白名单终端 Ctrl+O=CSI-u ESC[111;5u 也认)

const std = @import("std");
const pfs = @import("platform").fs;
const input = @import("input.zig");
const Overlay = @import("tui/overlay.zig").Overlay;
const remote = @import("tui/remote.zig");
const transcript = @import("../transcript.zig");

pub fn renderMessagesToLines(allocator: std.mem.Allocator, messages: []const transcript.Message, th: @import("tui/theme.zig").Theme) ![][]u8 {
    const tool_card = @import("tui/widget/tool_card.zig");
    var lines = std.ArrayList([]u8).empty;
    errdefer {
        for (lines.items) |l| allocator.free(l);
        lines.deinit(allocator);
    }

    // 先建 tool_use_id → {name,input} 查表,供 tool_result 用 renderResult 走逐工具渲染器
    // (Edit diff 着色 / 搜索摘要 / Read 摘要)。borrow 自 conversation,无需 free。
    const ToolMeta = struct { name: []const u8, input: []const u8 };
    var tool_meta = std.StringHashMap(ToolMeta).init(allocator);
    defer tool_meta.deinit();
    for (messages) |m| {
        for (m.blocks) |b| {
            if (b == .tool_use) try tool_meta.put(b.tool_use.id, .{ .name = b.tool_use.name, .input = b.tool_use.input });
        }
    }

    for (messages) |m| {
        // cc 风格 transcript:**不画 ▶ user/◀ assistant 角色头**(对齐 napicc v2.1.170 实拍:viewer
        // 内容与主区同款渲染,assistant=⏺+markdown / user=❯+原文,无角色标签)。这保证 Ctrl+O 进出
        // 渲染等效——退出重绘的行 == 主区已渲染的行,markdown 不会"变源码"、无 ▶/◀ 残留。
        for (m.blocks) |b| {
            switch (b) {
                .text => |t| switch (m.role) {
                    // assistant 文本:逐行过 markdown(渲染等效主区 emitAssistantLine),段首 ⏺ 续行 2 空格。
                    .assistant => try appendAssistantMarkdown(allocator, &lines, t.text, th),
                    // user 文本:❯ 前缀 + 原文(不渲 markdown,对齐主区 user 回显)。host 注入的
                    // 记录(进度提醒等)主区从不回显,回放也不画——那不是用户敲的。
                    .user => if (!t.host_injected) try appendUserText(allocator, &lines, t.text, th),
                },
                .tool_use => |tu| {
                    // tool_card.renderStart 输出多行字符串(2 行带 ANSI);split 进 lines。
                    const card = try tool_card.renderStart(allocator, th, tu.name, tu.input);
                    defer allocator.free(card);
                    var pos: usize = 0;
                    while (pos < card.len) {
                        const eol = std.mem.indexOfScalarPos(u8, card, pos, '\n') orelse card.len;
                        if (eol > pos) {
                            // 加 2 空格缩进
                            const indented = try std.fmt.allocPrint(allocator, "  {s}", .{card[pos..eol]});
                            try lines.append(allocator, indented);
                        }
                        pos = eol + 1;
                    }
                },
                .tool_result => |tr| {
                    // 用 renderResult 走逐工具渲染器(Edit diff 着色 / 搜索摘要 / Read 摘要);
                    // transcript 视图展开(verbose 语义)。查不到 tool_use 则用空名走通用折叠。
                    const meta = tool_meta.get(tr.tool_use_id);
                    const t_name: []const u8 = if (meta) |mm| mm.name else "";
                    const t_input: []const u8 = if (meta) |mm| mm.input else "{}";
                    const kind: tool_card.ResultKind = if (tr.is_error) .err else .ok;
                    const card = try tool_card.renderResult(allocator, th, t_name, t_input, tr.content, kind, 0, .{ .transcript = true });
                    defer allocator.free(card);
                    var pos: usize = 0;
                    while (pos < card.len) {
                        const eol = std.mem.indexOfScalarPos(u8, card, pos, '\n') orelse card.len;
                        if (eol > pos) {
                            const indented = try std.fmt.allocPrint(allocator, "  {s}", .{card[pos..eol]});
                            try lines.append(allocator, indented);
                        }
                        pos = eol + 1;
                    }
                },
                .thinking => |t| {
                    const head = try std.fmt.allocPrint(allocator, "  {s}{s} thinking{s}", .{ th.role_thinking, th.icon_thinking, th.reset });
                    try lines.append(allocator, head);
                    try appendDimLines(allocator, &lines, t, "    ", th.dim, th.reset);
                },
                .image => |img| {
                    // 终端不内联渲图:显示元信息行(类型 + base64 字节数)。
                    const head = try std.fmt.allocPrint(allocator, "  {s}❯ [image {s}, {d} bytes base64]{s}", .{ th.dim, img.media_type, img.data.len, th.reset });
                    try lines.append(allocator, head);
                },
                // provider 私有的加密推理续传项:不可读也不是会话内容,transcript
                // 视图不显示它(显示密文只会污染 Ctrl+O 的"渲染等效"契约)。
                .reasoning_item, .unknown => {},
            }
        }
        try lines.append(allocator, try allocator.dupe(u8, "")); // 空行分隔
    }

    return try lines.toOwnedSlice(allocator);
}

/// assistant 文本:逐行过 markdown(复用主区 render.renderLineStreaming,渲染等效),段首 `⏺ `(accent)
/// 续行 `  `(2 空格,对齐主区 emitAssistantLine 前缀)。一个 text block 用一个 StreamState(代码块跨行)。
/// 不做列宽软折(transcript 终端自己软换行;主区软折是为固定区,viewer 全屏可不折)。
fn appendAssistantMarkdown(allocator: std.mem.Allocator, lines: *std.ArrayList([]u8), text: []const u8, th: @import("tui/theme.zig").Theme) !void {
    const md_render = @import("render.zig");
    var st: md_render.StreamState = .{ .file_host = remote.linkHost() };
    var first = true;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |seg| {
        var rendered: std.ArrayList(u8) = .empty;
        defer rendered.deinit(allocator);
        md_render.renderLineStreaming(seg, &st, &rendered, allocator, th.syntax) catch {
            rendered.clearRetainingCapacity();
            rendered.appendSlice(allocator, seg) catch {};
        };
        // 段首 `⏺ `(accent),续行 `  `。代码块围栏行 renderLineStreaming 输出空 → 仍占一行(对齐主区)。
        const prefix: []const u8 = if (first) "⏺ " else "  ";
        const color: []const u8 = if (first) th.accent else "";
        const line = try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}{s}", .{ color, prefix, th.reset, rendered.items, "\x1b[0m" });
        try lines.append(allocator, line);
        first = false;
    }
}

/// user 文本:`❯ ` 前缀(accent)+ 原文(不渲 markdown,对齐主区 user 回显)。续行 2 空格缩进。
fn appendUserText(allocator: std.mem.Allocator, lines: *std.ArrayList([]u8), text: []const u8, th: @import("tui/theme.zig").Theme) !void {
    var first = true;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |seg| {
        const prefix: []const u8 = if (first) "❯ " else "  ";
        const color: []const u8 = if (first) th.accent else "";
        const line = try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}\x1b[0m", .{ color, prefix, th.reset, seg });
        try lines.append(allocator, line);
        first = false;
    }
}

fn appendDimLines(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList([]u8),
    text: []const u8,
    prefix: []const u8,
    color: []const u8,
    reset: []const u8,
) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |seg| {
        const line = try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{ prefix, color, seg, reset });
        try lines.append(allocator, line);
    }
}

/// 找所有 user prompt 在 lines 里的行号(用于 { } 跳转)。
/// 找 user prompt 行的行号({/} 跳转用)。user 文本段首前缀 `❯ `(appendUserText)。
/// (旧版认 `▶ user` 角色头,已去;改认 ❯ 前缀。assistant/tool 行不含 ❯,无误匹配。)
pub fn userPromptLineIndices(allocator: std.mem.Allocator, lines: []const []const u8) ![]usize {
    var idx = std.ArrayList(usize).empty;
    errdefer idx.deinit(allocator);
    for (lines, 0..) |l, i| {
        if (std.mem.indexOf(u8, l, "❯ ") != null) try idx.append(allocator, i);
    }
    return try idx.toOwnedSlice(allocator);
}

pub fn freeLines(allocator: std.mem.Allocator, lines: [][]u8) void {
    for (lines) |l| allocator.free(l);
    allocator.free(lines);
}

pub fn runLines(fd: c_int, allocator: std.mem.Allocator, lines: [][]u8, rows: usize, th: @import("tui/theme.zig").Theme) !void {
    defer freeLines(allocator, lines);
    const prompts = try userPromptLineIndices(allocator, lines);
    defer allocator.free(prompts);

    const cols = blk: {
        const sz = @import("tui/term.zig").getSize(fd) orelse break :blk @as(usize, 80);
        break :blk @as(usize, sz.cols);
    };

    // **alt-screen 全屏 transcript**(用户实测:多 agent 长跑时 inline 重画会显两份/footer 堆叠/几何
    // 漂移——根因是 inline 既要覆盖滚进可视区的对话、又要退出不滚动,无法兼得)。改用 alt-screen:进
    // 独立缓冲全屏画 transcript(空缓冲 → 绝对定位天然无两份),退出由终端**自动逐字节恢复主缓冲**
    // (banner+对话+输入框原样回来,零漂移)。只此 Ctrl+O 进全屏,其它一切不变。
    var ov = Overlay{};
    ov.enter(); // \x1b[?1049h + hide cursor + home
    defer ov.exit(); // \x1b[?1049l → 终端自动恢复主缓冲

    // 视口:rows 1..rows-2 全部给内容,末 2 行 footer。alt 缓冲空,全屏绝对定位画无两份、无滚动。
    const footer_rows: usize = 2;
    const view_rows: usize = if (rows > footer_rows) rows - footer_rows else 1;
    var top: usize = 0;
    const max_top = if (lines.len > view_rows) lines.len - view_rows else 0;
    top = max_top; // 对齐 cc:打开时定位到底部(最新)

    // 键经 input.readKey 拼出(KeyParser:↑↓、PgUp/PgDn、Kitty CSI-u 的 Ctrl+O/Esc 都还原成键)。
    // resize 打断在 ESC 与 `[` 之间时序列留在 parser 里接着读——旧版逐字节读,第二字节被
    // EINTR 打断就当裸 Esc 退出;裸 Esc 等满一个 tick 即退出,不再等下一个键。
    var parser = input.KeyParser{};
    while (true) {
        drawScreen(lines, top, view_rows, rows, cols, th);
        const key = switch (input.readKey(fd, &parser)) {
            .key => |key| key,
            .interrupted => continue,
            .closed => break,
        };
        switch (key) {
            .esc, .ctrl_c, .ctrl_o => break, // Esc / Ctrl+C / Ctrl+O(对称开关)
            .up => top = if (top > 0) top - 1 else 0,
            .down => top = @min(top + 1, max_top),
            .page_up => top = if (top > view_rows) top - view_rows else 0,
            .page_down => top = @min(top + view_rows, max_top),
            .mouse => |m| if (m.wheel()) |direction| switch (direction) {
                .up => top -|= 3,
                .down => top = @min(top + 3, max_top),
            },
            .char => |c| switch (c) {
                'q' => break,
                'j', ' ' => top = @min(top + 1, max_top),
                'k' => top = if (top > 0) top - 1 else 0,
                'g' => top = 0,
                'G' => top = max_top,
                'd' => top = @min(top + view_rows / 2, max_top),
                'u' => top = if (top > view_rows / 2) top - view_rows / 2 else 0,
                '}' => top = @min(nextPrompt(prompts, top), max_top),
                '{' => top = prevPrompt(prompts, top),
                else => {},
            },
            else => {},
        }
    }

    // 退出:alt-screen(defer ov.exit() → \x1b[?1049l)由终端**自动逐字节恢复主缓冲**——banner+对话+
    // 输入框原样回来,零工作、零漂移。不再手动 \x1b[2J 清屏 + \n 重发对话尾(那是 inline 模式产物,
    // 会把框推走、重引 box_top 漂移)。caller(tui_backend/loop)在 ov.exit() 后 redraw 画固定区/输入框。
}

fn nextPrompt(prompts: []const usize, cur: usize) usize {
    for (prompts) |p| {
        if (p > cur) return p;
    }
    return cur;
}

fn prevPrompt(prompts: []const usize, cur: usize) usize {
    var result: usize = 0;
    for (prompts) |p| {
        if (p < cur) result = p else break;
    }
    return result;
}

/// 在 alt-screen 独立缓冲里全屏重绘 transcript:内容画屏顶 rows 1..rows-2(每行 `\x1b[{r};1H` 绝对
/// 定位 + `\x1b[2K` 清行 + 内容)、footer 画屏底末2行(分隔线 rows-1 + 提示 rows)。缓冲是空的,
/// 绝对定位天然无两份、无滚动。退出由 caller 的 `Overlay.exit()`(ESC[?1049l)自动恢复主缓冲。
fn drawScreen(lines: []const []const u8, top: usize, view_rows: usize, rows: usize, cols: usize, th: @import("tui/theme.zig").Theme) void {
    var nbuf: [16]u8 = undefined;
    // alt-screen 独立缓冲内全帧绝对定位:内容画 rows 1..view_rows(=rows-2),每行 \x1b[{r};1H + 清行 +
    // 内容。缓冲是空的 → 绝对定位天然无两份、无滚动。空行也清(覆盖上一帧滚动后的残留)。
    var r: usize = 0;
    var i: usize = top;
    while (r < view_rows) : (r += 1) {
        const screen_row = r + 1; // 1-based,从屏顶画
        writeAll(1, std.fmt.bufPrint(&nbuf, "\x1b[{d};1H\x1b[2K", .{screen_row}) catch "");
        if (i < lines.len) {
            writeAll(1, lines[i]);
            i += 1;
        }
    }
    // footer(固定屏底末2行):分隔线(rows-1)+ 提示(rows)。绝对行 → 不堆叠成多行。
    const sep_row = if (rows >= 2) rows - 1 else 1;
    writeAll(1, std.fmt.bufPrint(&nbuf, "\x1b[{d};1H\x1b[2K", .{sep_row}) catch "");
    writeAll(1, th.dim);
    var k: usize = 0;
    const sep_w = if (cols > 0) cols else 80;
    while (k < sep_w) : (k += 1) writeAll(1, "\xe2\x94\x80"); // ─
    writeAll(1, th.reset);
    // footer 提示行(对齐 napicc v2.1.170 金标准全文)。
    writeAll(1, std.fmt.bufPrint(&nbuf, "\x1b[{d};1H\x1b[2K", .{rows}) catch "");
    writeAll(1, th.dim);
    writeAll(1, "  Showing detailed transcript · ctrl+x ctrl+o to toggle · ↑↓ scroll · q quit");
    writeAll(1, th.reset);
}

fn writeAll(fd: c_int, bytes: []const u8) void {
    _ = pfs.writeAll(fd, bytes); // resize 打断(EINTR)重试,不丢半帧
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn viewerMessage(index: usize, role: @FieldType(transcript.Message, "role"), blocks: []const transcript.Block) transcript.Message {
    return .{ .index = index, .role = role, .origin = .participant, .blocks = blocks };
}

fn textBlock(value: []const u8) transcript.Block {
    return .{ .text = .{ .text = value, .host_injected = false } };
}

test "renderToLines: user=❯前缀 / assistant=⏺前缀+markdown(无角色头,渲染等效主区)" {
    const a = testing.allocator;
    const lines = try renderMessagesToLines(a, &.{
        viewerMessage(0, .user, &.{textBlock("fix the bug")}),
        viewerMessage(1, .assistant, &.{textBlock("Looking at it.\nFound it.")}),
    }, @import("tui/theme.zig").dark);
    defer freeLines(a, lines);

    var has_user_prefix = false; // user 文本 ❯ 前缀
    var has_asst_prefix = false; // assistant 段首 ⏺ 前缀
    var has_found = false;
    var has_role_header = false; // 不应再有 ▶ user / ◀ assistant 角色头
    for (lines) |l| {
        if (std.mem.indexOf(u8, l, "❯ ") != null and std.mem.indexOf(u8, l, "fix the bug") != null) has_user_prefix = true;
        if (std.mem.indexOf(u8, l, "⏺ ") != null and std.mem.indexOf(u8, l, "Looking at it") != null) has_asst_prefix = true;
        if (std.mem.indexOf(u8, l, "Found it") != null) has_found = true;
        if (std.mem.indexOf(u8, l, "▶ user") != null or std.mem.indexOf(u8, l, "◀ assistant") != null) has_role_header = true;
    }
    try testing.expect(has_user_prefix);
    try testing.expect(has_asst_prefix);
    try testing.expect(has_found);
    try testing.expect(!has_role_header); // 关键:无角色头(对齐 cc,渲染等效主区)
}

test "renderToLines: a thinking block is shown whole, every line of it" {
    const a = testing.allocator;
    const lines = try renderMessagesToLines(a, &.{
        viewerMessage(0, .assistant, &.{
            .{ .thinking = "step one\nstep two\nstep three\nstep four\nstep five" },
            textBlock("Done."),
        }),
    }, @import("tui/theme.zig").dark);
    defer freeLines(a, lines);
    for ([_][]const u8{ "step one", "step two", "step three", "step four", "step five", "Done." }) |want| {
        var found = false;
        for (lines) |l| {
            if (std.mem.indexOf(u8, l, want) != null) found = true;
        }
        try testing.expect(found);
    }
    for (lines) |l| try testing.expect(std.mem.indexOf(u8, l, "more lines") == null);
}

test "renderToLines: assistant markdown 渲染(粗体→SGR,非源码)" {
    const a = testing.allocator;
    const lines = try renderMessagesToLines(a, &.{
        viewerMessage(0, .assistant, &.{textBlock("this is **bold** text")}),
    }, @import("tui/theme.zig").dark);
    defer freeLines(a, lines);
    // markdown 渲染后:`**bold**` 字面源码不应出现(应渲成 SGR 加粗);"bold" 文字仍在。
    var has_literal_stars = false;
    var has_bold_word = false;
    for (lines) |l| {
        if (std.mem.indexOf(u8, l, "**bold**") != null) has_literal_stars = true;
        if (std.mem.indexOf(u8, l, "bold") != null) has_bold_word = true;
    }
    try testing.expect(!has_literal_stars); // 关键:不显源码 `**bold**`(bug#1 根治)
    try testing.expect(has_bold_word);
}

test "renderToLines: Edit tool_result 经 renderResult 出 diff 着色" {
    const a = testing.allocator;
    const lines = try renderMessagesToLines(a, &.{
        viewerMessage(0, .assistant, &.{.{ .tool_use = .{
            .id = "tu_1",
            .name = "Edit",
            .input = "{\"file_path\":\"/x.zig\"}",
        } }}),
        viewerMessage(1, .user, &.{.{ .tool_result = .{
            .tool_use_id = "tu_1",
            .content = "{\"success\":true,\"path\":\"/x.zig\",\"gitDiff\":\"--- a/x.zig\\n+++ b/x.zig\\n@@ -1,1 +1,1 @@\\n-const b = 2;\\n+const b = 20;\\n\"}",
            .is_error = false,
        } }}),
    }, @import("tui/theme.zig").dark);
    defer freeLines(a, lines);

    var has_new = false;
    var has_old = false;
    var has_green = false;
    var has_red = false;
    const th = @import("tui/theme.zig").dark;
    for (lines) |l| {
        // 内容现经行内语法高亮(const→magenta、20→yellow),整句被 ANSI 切碎,
        // 故断言高亮无法拆开的片段:数字 20(+行)/ 行内 "b = "。
        if (std.mem.indexOf(u8, l, "20") != null) has_new = true;
        if (std.mem.indexOf(u8, l, "b = ") != null) has_old = true;
        if (std.mem.indexOf(u8, l, th.success) != null) has_green = true;
        if (std.mem.indexOf(u8, l, th.danger) != null) has_red = true;
    }
    try testing.expect(has_new); // + 行内容(数字 20)
    try testing.expect(has_old); // 行内 "b = " 片段
    try testing.expect(has_green); // + 行 success 着色
    try testing.expect(has_red); // - 行 danger 着色
}

test "userPromptLineIndices: finds user lines" {
    const a = testing.allocator;
    const lines = try renderMessagesToLines(a, &.{
        viewerMessage(0, .user, &.{textBlock("first")}),
        viewerMessage(1, .assistant, &.{textBlock("reply")}),
        viewerMessage(2, .user, &.{textBlock("second")}),
    }, @import("tui/theme.zig").dark);
    defer freeLines(a, lines);
    const prompts = try userPromptLineIndices(a, lines);
    defer a.free(prompts);
    try testing.expectEqual(@as(usize, 2), prompts.len);
    try testing.expect(prompts[0] < prompts[1]);
}

test "nextPrompt / prevPrompt navigation" {
    const prompts = [_]usize{ 0, 5, 12 };
    try testing.expectEqual(@as(usize, 5), nextPrompt(&prompts, 0));
    try testing.expectEqual(@as(usize, 12), nextPrompt(&prompts, 5));
    try testing.expectEqual(@as(usize, 12), nextPrompt(&prompts, 12)); // 末尾不动
    try testing.expectEqual(@as(usize, 5), prevPrompt(&prompts, 12));
    try testing.expectEqual(@as(usize, 0), prevPrompt(&prompts, 5));
    try testing.expectEqual(@as(usize, 0), prevPrompt(&prompts, 0));
}
