//! 权限对话框(替代 permission/prompt.zig 的 13 行 stdin print)。
//!
//! TUI_COMPONENTS.md §5.1。
//!
//! 功能:
//! - 边框 + 标题 "Permission required"
//! - 工具名 + 参数(按框宽折行,超过 10 行折叠,Tab 展开/收起)
//! - 选项:[y] 允许一次 / [a] 以后都允许这个工具(只在规则下次启动读得回时给) / [n] 拒绝 /
//!   [d] 本会话里一律拒绝这个工具;
//!   内核标为难回滚(hard_to_undo)的调用不给 [a],默认停在 [n]
//! - 键盘选择(y/a/n/d 直接选 + ↑↓ 移动高亮 + Enter 确认)
//! - 返回 PermissionChoice
//!
//! 分层:
//! - render():纯渲染 → []u8(可 snapshot 测试)
//! - promptLoop():render + 读键循环(调用方负责 raw mode 与终端接管,见 TuiBackend)

const std = @import("std");
const pfs = @import("platform").fs;
const platform_term = @import("platform").terminal;
const ansi = @import("../ansi.zig");
const theme_mod = @import("../theme.zig");
const layout = @import("../layout.zig");
const term = @import("../term.zig");
const reflow = @import("../reflow.zig");
const input_mod = @import("../../input.zig");
const util_time = @import("metacodes-base").util.time;
const answer_gate = @import("answer_gate.zig");
const Theme = theme_mod.Theme;

pub const PermissionChoice = @import("../../../permission_choice.zig").PermissionChoice;

pub const Option = struct {
    key: u8,
    choice: PermissionChoice,
};

const every_option = [_]Option{
    .{ .key = 'y', .choice = .allow_once },
    .{ .key = 'a', .choice = .allow_always },
    .{ .key = 'n', .choice = .deny_once },
    .{ .key = 'd', .choice = .deny_tool_session },
};

const options_without_always = [_]Option{
    .{ .key = 'y', .choice = .allow_once },
    .{ .key = 'n', .choice = .deny_once },
    .{ .key = 'd', .choice = .deny_tool_session },
};

pub fn optionsFor(always_offered: bool) []const Option {
    return if (always_offered) &every_option else &options_without_always;
}

pub fn firstSelected(options: []const Option, hard_to_undo_call: bool) usize {
    if (!hard_to_undo_call) return 0;
    for (options, 0..) |opt, i| {
        if (opt.choice == .deny_once) return i;
    }
    return 0;
}

pub fn optionLabel(buf: []u8, choice: PermissionChoice, tool_name: []const u8) []const u8 {
    return switch (choice) {
        .allow_once => "Yes, once",
        .allow_always => std.fmt.bufPrint(buf, "Yes, and allow {s} in this project from now on", .{tool_name}) catch "Yes, and allow it in this project from now on",
        .deny_once => "No",
        .deny_tool_session => std.fmt.bufPrint(buf, "No, and deny {s} for the rest of this session", .{tool_name}) catch "No, and deny it for the rest of this session",
    };
}

pub const max_folded_arg_lines = 10;

const widest_content = 64;
const narrowest_content = 20;
const box_edges = 4;

pub const View = struct {
    selected: usize = 0,
    expanded: bool = false,
    first_line: usize = 0,
    always_offered: bool = true,
    rows: u16 = 24,
    cols: u16 = 80,
    reason: ?[]const u8 = null,
};

pub fn reasonText(code: ?[]const u8) ?[]const u8 {
    const value = code orelse return null;
    if (std.mem.eql(u8, value, "credential_to_file")) return "Writes a stored password to a file or exports a keychain, so it asks in every mode.";
    return null;
}

fn contentWidth(cols: u16) usize {
    return std.math.clamp(@as(usize, cols) -| box_edges, narrowest_content, widest_content);
}

pub fn frameRows(frame: []const u8, cols: u16) usize {
    return reflow.Anchor.atEnd(frame, cols).climb(cols, true);
}

/// 渲染权限对话框为字符串。caller free。
pub fn render(alloc: std.mem.Allocator, th: Theme, tool_name: []const u8, args: []const u8, view: View) ![]u8 {
    return (try renderPage(alloc, th, tool_name, args, view)).bytes;
}

const Page = struct {
    bytes: []u8,
    first: usize,
    count: usize,
    arguments_only: bool,
    has_hidden_lines: bool,
};

fn renderPage(alloc: std.mem.Allocator, th: Theme, tool_name: []const u8, args: []const u8, view: View) !Page {
    const width = contentWidth(view.cols);
    const arg_lines = try layout.wrapLines(alloc, args, @min(width, @max(view.cols, 1)));
    defer alloc.free(arg_lines);
    const limit = @max(@as(usize, view.rows) -| 1, 1);
    const unfolded = if (view.expanded) arg_lines.len else @min(arg_lines.len, max_folded_arg_lines);
    var shown = @min(unfolded, limit);
    var arguments_only = false;
    while (true) {
        const first = if (view.expanded) @min(view.first_line, arg_lines.len - shown) else 0;
        const frame = try renderShowing(alloc, th, tool_name, arg_lines[first..][0..shown], first, arg_lines.len, view, width, arguments_only);
        const height = frameRows(frame, view.cols);
        if (view.expanded and !arguments_only and shown == 0 and arg_lines.len > 0) {
            alloc.free(frame);
            arguments_only = true;
            shown = @min(unfolded, limit);
            continue;
        }
        if (shown == 0 and (height > limit or arguments_only)) {
            alloc.free(frame);
            const hint = if (view.expanded) "Resize to read arguments\n" else "Resize or tab to read\n";
            return .{ .bytes = try alloc.dupe(u8, hint), .first = 0, .count = 0, .arguments_only = true, .has_hidden_lines = arg_lines.len > 0 };
        }
        if (height <= limit) return .{ .bytes = frame, .first = first, .count = shown, .arguments_only = arguments_only, .has_hidden_lines = shown < arg_lines.len };
        alloc.free(frame);
        shown -|= @max(height - limit, 1);
    }
}

fn renderShowing(alloc: std.mem.Allocator, th: Theme, tool_name: []const u8, lines: []const []const u8, first: usize, total: usize, view: View, width: usize, arguments_only: bool) ![]u8 {
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);

    if (!arguments_only) {
        try content.appendSlice(alloc, th.role_tool);
        try content.appendSlice(alloc, tool_name);
        try content.appendSlice(alloc, th.reset);
        try content.append(alloc, '\n');
        if (view.reason) |reason| {
            const reason_lines = try layout.wrapLines(alloc, reason, width);
            defer alloc.free(reason_lines);
            for (reason_lines) |line| {
                try content.appendSlice(alloc, th.dim);
                try content.appendSlice(alloc, line);
                try content.appendSlice(alloc, th.reset);
                try content.append(alloc, '\n');
            }
        }
    }

    for (lines) |line| {
        try content.appendSlice(alloc, th.dim);
        try content.appendSlice(alloc, line);
        try content.appendSlice(alloc, th.reset);
        try content.append(alloc, '\n');
    }
    const hidden = total - lines.len;
    if (hidden > 0 or view.expanded) {
        try content.appendSlice(alloc, th.dim);
        if (arguments_only) {
            try content.appendSlice(alloc, if (view.cols >= 19) "←/→ page · tab back" else "←/→ Tab");
        } else if (view.expanded and hidden > 0) {
            try content.print(alloc, "{d}–{d}/{d} · ←/→ page · tab to show less", .{ first + @intFromBool(lines.len > 0), first + lines.len, total });
        } else if (!view.expanded and lines.len < @min(total, max_folded_arg_lines)) {
            try content.print(alloc, "… {d} more {s} · tab to read", .{ hidden, lineWord(hidden) });
        } else if (!view.expanded) {
            try content.print(alloc, "tab to show all {d} {s}", .{ total, lineWord(total) });
        } else {
            try content.appendSlice(alloc, "tab to show less");
        }
        try content.appendSlice(alloc, th.reset);
        try content.append(alloc, '\n');
    }
    if (arguments_only) return try content.toOwnedSlice(alloc);
    try content.append(alloc, '\n');
    const opts = optionsFor(view.always_offered);
    for (opts, 0..) |opt, i| {
        var label_buf: [192]u8 = undefined;
        try appendAnswer(alloc, &content, th, opt.key, optionLabel(&label_buf, opt.choice, tool_name), i == view.selected, width);
        if (i + 1 < opts.len) try content.append(alloc, '\n');
    }

    return try layout.drawBox(alloc, th, content.items, .{
        .title = "Permission required",
        .width = width,
        .padding = 1,
    });
}

fn appendAnswer(alloc: std.mem.Allocator, content: *std.ArrayList(u8), th: Theme, key: u8, label: []const u8, selected: bool, width: usize) !void {
    const arrow_w = term.displayWidth(th.icon_arrow);
    const indent = arrow_w + 1 + "[k] ".len;
    const room = @max(width -| indent, 1);
    if (selected) {
        try content.appendSlice(alloc, th.accent);
        try content.appendSlice(alloc, th.icon_arrow);
        try content.append(alloc, ' ');
    } else {
        try content.appendNTimes(alloc, ' ', arrow_w + 1);
    }
    try content.print(alloc, "[{c}] ", .{key});
    var used: usize = 0;
    var words = std.mem.tokenizeScalar(u8, label, ' ');
    while (words.next()) |word| {
        const pieces = try layout.wrapLines(alloc, word, room);
        defer alloc.free(pieces);
        for (pieces, 0..) |piece, p| {
            const piece_w = term.displayWidth(piece);
            if (used > 0 and (p > 0 or used + 1 + piece_w > room)) {
                if (selected) try content.appendSlice(alloc, th.reset);
                try content.append(alloc, '\n');
                if (selected) try content.appendSlice(alloc, th.accent);
                try content.appendNTimes(alloc, ' ', indent);
                used = 0;
            } else if (used > 0) {
                try content.append(alloc, ' ');
                used += 1;
            }
            try content.appendSlice(alloc, piece);
            used += piece_w;
        }
    }
    if (selected) try content.appendSlice(alloc, th.reset);
}

fn lineWord(n: usize) []const u8 {
    return if (n == 1) "line" else "lines";
}

/// 渲染 + 读键循环(不管 raw mode / 终端接管——调用方负责)。
/// TuiBackend 终端接管(停 watcher+持锁)后调,生成期的 raw mode 由 loop 进好:对话框自己不再进
/// 一层 raw mode(嵌套的 restoreMode 会把外层开着的括号粘贴、win32-input-mode 一起关掉)。
/// out_fd 输出(TuiBackend 接管用 stderr=2 与 region 同流)。
/// 重画用 render 实际行数(不再硬编码 8——参数长会折行变多行,硬编码会错位)。
/// 回顶按终端现在的宽度数上一帧占的行:框比终端宽时画的那一刻就折了行,终端变窄后
/// 又会把每行重排成多行(reflow.zig);回顶后 ED 0 清掉旧帧多出的行。
pub fn promptLoop(alloc: std.mem.Allocator, th: Theme, in_fd: c_int, out_fd: c_int, tool_name: []const u8, args: []const u8, hard_to_undo_call: bool, always_comes_back: bool, reason: ?[]const u8) ?PermissionChoice {
    return answerLoop(alloc, th, in_fd, out_fd, tool_name, args, hard_to_undo_call, always_comes_back, .interactive, reason);
}

fn promptLoopTimed(alloc: std.mem.Allocator, th: Theme, in_fd: c_int, out_fd: c_int, tool_name: []const u8, args: []const u8, hard: bool, timing: answer_gate.Timing) ?PermissionChoice {
    return answerLoop(alloc, th, in_fd, out_fd, tool_name, args, hard, true, timing, null);
}

fn answerLoop(alloc: std.mem.Allocator, th: Theme, in_fd: c_int, out_fd: c_int, tool_name: []const u8, args: []const u8, hard: bool, always_comes_back: bool, timing: answer_gate.Timing, reason: ?[]const u8) ?PermissionChoice {
    const always_offered = always_comes_back and !hard;
    const choices = optionsFor(always_offered);
    var view: View = .{ .selected = firstSelected(choices, hard), .always_offered = always_offered, .reason = reason };
    var drawn: ?reflow.Anchor = null;
    const reflows = term.reflowFromEnv();
    var parser = input_mod.KeyParser{};
    var gate = answer_gate.Gate.init(timing);
    prompt: while (true) {
        const size = term.getSize(out_fd);
        const cols: u16 = if (size) |known| known.cols else 80;
        view.rows = if (size) |known| known.rows else 24;
        view.cols = cols;
        if (drawn) |anchor| {
            var up_buf: [16]u8 = undefined;
            writeAll(out_fd, ansi.cursor.up(anchor.climb(cols, reflows), &up_buf));
            writeAll(out_fd, "\r");
            writeAll(out_fd, ansi.clear.to_end_of_screen);
        }
        const page = renderPage(alloc, th, tool_name, args, view) catch return .deny_once;
        defer alloc.free(page.bytes);
        writeAll(out_fd, page.bytes);
        drawn = reflow.Anchor.atEnd(page.bytes, cols);
        gate.shown(util_time.nowNs());

        if (@import("builtin").os.tag == .windows and parser.queued_len == 0) {
            while (platform_term.waitReadable(in_fd, 100) == 0) {
                if (!std.meta.eql(size, term.getSize(out_fd))) continue :prompt;
            }
        }
        const key = switch (input_mod.readKey(in_fd, &parser)) {
            .key => |key| key,
            .interrupted => continue,
            .closed => return .deny_once,
        };
        switch (key) {
            .ctrl_c => return .deny_once,
            .paste_begin => {
                if (skipPaste(in_fd, &parser)) |choice| return choice;
                gate.close(util_time.nowNs());
                continue;
            },
            .mouse, .cursor_position => continue,
            else => {},
        }
        if (!std.meta.eql(size, term.getSize(out_fd))) {
            gate.close(util_time.nowNs());
            continue;
        }
        if (!gate.admits(util_time.nowNs())) continue;
        if (gate.pasteFollows(in_fd, &parser)) {
            if (skipUnmarkedPaste(in_fd, &parser, &gate)) |choice| return choice;
            gate.close(util_time.nowNs());
            continue;
        }
        switch (key) {
            .left, .page_up => if (view.expanded) {
                view.first_line = page.first -| page.count;
                continue;
            },
            .right, .page_down => if (view.expanded) {
                view.first_line = page.first + page.count;
                continue;
            },
            .tab => {
                view.expanded = !view.expanded and page.has_hidden_lines;
                view.first_line = 0;
                continue;
            },
            else => {},
        }
        if (page.arguments_only) {
            gate.close(util_time.nowNs());
            continue;
        }
        switch (key) {
            .char => |c| switch (c) {
                'y', 'Y' => return .allow_once,
                'a', 'A' => if (always_offered) return .allow_always else gate.close(util_time.nowNs()),
                'n', 'N' => return .deny_once,
                'd', 'D' => return .deny_tool_session,
                else => gate.close(util_time.nowNs()),
            },
            .backspace => gate.close(util_time.nowNs()),
            .enter => return choices[view.selected].choice,
            .up => view.selected = if (view.selected == 0) choices.len - 1 else view.selected - 1,
            .down => view.selected = (view.selected + 1) % choices.len,
            else => {},
        }
    }
}

fn skipUnmarkedPaste(in_fd: c_int, parser: *input_mod.KeyParser, gate: *const answer_gate.Gate) ?PermissionChoice {
    while (gate.pasteFollows(in_fd, parser)) {
        switch (input_mod.readKey(in_fd, parser)) {
            .key => |key| switch (key) {
                .ctrl_c => return .deny_once,
                .paste_begin => if (skipPaste(in_fd, parser)) |choice| return choice,
                else => {},
            },
            .interrupted => {},
            .closed => return .deny_once,
        }
    }
    return null;
}

fn skipPaste(in_fd: c_int, parser: *input_mod.KeyParser) ?PermissionChoice {
    while (true) {
        switch (input_mod.readKey(in_fd, parser)) {
            .key => |key| switch (key) {
                .paste_end => return null,
                .ctrl_c => return .deny_once,
                else => {},
            },
            .interrupted => {},
            .closed => return .deny_once,
        }
    }
}

fn writeAll(fd: c_int, bytes: []const u8) void {
    @import("../screen_mirror.zig").feed(fd, bytes);
    _ = pfs.writeAll(fd, bytes); // resize 打断(EINTR)重试,不丢半帧
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const capture = @import("../test_capture.zig");

test "render: the title, the tool, its arguments and the four answers saying what they allow, with no ANSI in monochrome" {
    const th = theme_mod.monochrome;
    const s = try render(testing.allocator, th, "Bash", "{\"command\":\"git status\"}", .{});
    defer testing.allocator.free(s);

    try capture.expectContains(s, "Permission required");
    try capture.expectContains(s, "Bash");
    try capture.expectContains(s, "git status");
    try capture.expectContains(s, "[y] Yes, once");
    try capture.expectContains(s, "[a] Yes, and allow Bash in this project from now on");
    try capture.expectContains(s, "[n] No");
    try capture.expectContains(s, "[d] No, and deny Bash for the rest of this session");
    try testing.expect(std.mem.indexOf(u8, s, "tab to show") == null);
    try capture.expectNoAnsi(s);
}

test "always is offered only where guard writes the rule to the project settings the next start reads" {
    const alwaysComesBack = @import("metacodes-base").app.session_inputs.Permissions.alwaysComesBack;
    try testing.expect(alwaysComesBack(true, "/home/u", "/repo", "/repo"));
    try testing.expect(!alwaysComesBack(true, "/home/u", "/tmp/not-a-repo", null));
    try testing.expect(!alwaysComesBack(true, "/home/u", "/home/u", null));
    try testing.expect(!alwaysComesBack(true, "/home/u", "/repo/.worktrees/topic", "/repo"));
    try testing.expect(!alwaysComesBack(false, "/home/u", "/repo", "/repo"));
    try testing.expect(!alwaysComesBack(true, "", "/repo", "/repo"));
}

test "render: dark 含 ANSI + 高亮箭头" {
    const th = theme_mod.dark;
    const s = try render(testing.allocator, th, "Write", "{\"file_path\":\"/x\"}", .{});
    defer testing.allocator.free(s);
    try testing.expect(std.mem.indexOf(u8, s, "\x1b") != null);
    try capture.expectContains(s, "→ [y]");
}

test "render: selected=2 高亮第三项 No" {
    const th = theme_mod.monochrome;
    const s = try render(testing.allocator, th, "Bash", "rm", .{ .selected = 2 });
    defer testing.allocator.free(s);
    try capture.expectContains(s, "-> [n] No");
}

test "render: long arguments are shown whole, wrapped at the box width" {
    const th = theme_mod.monochrome;
    const long = "{\"command\":\"this is a very long command that definitely exceeds sixty columns for sure yes, and then some more\"}";
    const s = try render(testing.allocator, th, "Bash", long, .{});
    defer testing.allocator.free(s);
    try testing.expect(std.mem.indexOf(u8, s, "…") == null);
    try capture.expectContains(s, "for sure yes");
    try capture.expectContains(s, "then some more");
}

fn argsOfLines(buf: []u8, n: usize) []const u8 {
    var len: usize = 0;
    for (0..n) |i| {
        const line = std.fmt.bufPrint(buf[len..], "{d:0>2}{s}\n", .{ i, "-" ** 38 }) catch unreachable;
        len += line.len;
    }
    return buf[0 .. len - 1];
}

test "render: more than ten lines of arguments fold behind a tab hint, and expanding shows them all when the screen holds them" {
    const th = theme_mod.monochrome;
    var buf: [60 * 30]u8 = undefined;
    const args = argsOfLines(&buf, 25);
    const folded = try render(testing.allocator, th, "Bash", args, .{ .rows = 50 });
    defer testing.allocator.free(folded);
    try capture.expectContains(folded, "09-");
    try testing.expect(std.mem.indexOf(u8, folded, "10-") == null);
    try capture.expectContains(folded, "tab to show all 25 lines");

    const expanded = try render(testing.allocator, th, "Bash", args, .{ .rows = 50, .expanded = true });
    defer testing.allocator.free(expanded);
    try capture.expectContains(expanded, "24-");
    try capture.expectContains(expanded, "tab to show less");
    try testing.expect(std.mem.indexOf(u8, expanded, "more lines") == null);

    const short_screen = try render(testing.allocator, th, "Bash", args, .{ .rows = 24, .expanded = true });
    defer testing.allocator.free(short_screen);
    try capture.expectContains(short_screen, "13-");
    try testing.expect(std.mem.indexOf(u8, short_screen, "14-") == null);
    try capture.expectContains(short_screen, "1–14/25 · ←/→ page · tab to show less");

    const tail = try render(testing.allocator, th, "Bash", args, .{ .rows = 24, .expanded = true, .first_line = 14 });
    defer testing.allocator.free(tail);
    try capture.expectContains(tail, "11-");
    try capture.expectContains(tail, "24-");
    try capture.expectContains(tail, "12–25/25");

    var one_buf: [40 * 12]u8 = undefined;
    const one_hidden = try render(testing.allocator, th, "Bash", argsOfLines(&one_buf, 11), .{ .rows = 20, .expanded = true });
    defer testing.allocator.free(one_hidden);
    try capture.expectContains(one_hidden, "1–10/11");
}

test "render: the whole frame, wrapped rows included, fits in a short or narrow terminal and says what it left out" {
    const th = theme_mod.monochrome;
    var buf: [40 * 30]u8 = undefined;
    const args = argsOfLines(&buf, 25);
    const long_tool = "mcp__a_rather_long_server_name__and_an_even_longer_tool_name_here";
    const Case = struct { cols: u16, rows: u16, tool: []const u8 };
    const cases = [_]Case{
        .{ .cols = 80, .rows = 15, .tool = "Bash" }, .{ .cols = 80, .rows = 15, .tool = long_tool },
        .{ .cols = 60, .rows = 24, .tool = "Bash" }, .{ .cols = 60, .rows = 24, .tool = long_tool },
        .{ .cols = 40, .rows = 12, .tool = "Bash" },
    };
    for (cases) |c| {
        for ([_]bool{ false, true }) |expanded| {
            errdefer std.debug.print("{d}x{d} expanded={} tool={s}\n", .{ c.cols, c.rows, expanded, c.tool });
            const s = try render(testing.allocator, th, c.tool, args, .{ .cols = c.cols, .rows = c.rows, .expanded = expanded });
            defer testing.allocator.free(s);
            try testing.expect(frameRows(s, c.cols) <= c.rows - 1);
            var lines = std.mem.splitScalar(u8, s, '\n');
            while (lines.next()) |line| try testing.expect(term.displayWidth(line) <= c.cols);
            try testing.expect(std.mem.indexOf(u8, s, "tab") != null);
        }
    }

    const short = try render(testing.allocator, th, "Bash", args, .{ .cols = 80, .rows = 15 });
    defer testing.allocator.free(short);
    try capture.expectContains(short, "04-");
    try testing.expect(std.mem.indexOf(u8, short, "05-") == null);
    try capture.expectContains(short, "… 20 more lines");
    try capture.expectContains(short, "tab to read");
}

test "a short screen can page through the arguments alone and never offers an unseen answer" {
    var buf: [60 * 30]u8 = undefined;
    const args = argsOfLines(&buf, 25);
    var view: View = .{ .rows = 3, .cols = 80, .expanded = true };
    for (0..25) |i| {
        const page = try renderPage(testing.allocator, theme_mod.monochrome, "Write", args, view);
        defer testing.allocator.free(page.bytes);
        try testing.expect(page.arguments_only);
        try testing.expectEqual(i, page.first);
        try testing.expectEqual(@as(usize, 1), page.count);
        try testing.expect(frameRows(page.bytes, view.cols) <= view.rows - 1);
        try capture.expectContains(page.bytes, args[i * 41 ..][0..40]);
        view.first_line = page.first + page.count;
    }
    view.rows = 2;
    const tiny = try renderPage(testing.allocator, theme_mod.monochrome, "Write", args, view);
    defer testing.allocator.free(tiny.bytes);
    try testing.expect(tiny.arguments_only);
    try testing.expectEqual(@as(usize, 0), tiny.count);
    try capture.expectContains(tiny.bytes, "Resize to read arguments");
}

test "render: an answer too long for the box wraps between words, splits a word longer than a row, and keeps its highlight on every row" {
    const tool = "mcp__a_rather_long_server_name__and_an_even_longer_tool_name_here";
    const mono = try render(testing.allocator, theme_mod.monochrome, tool, "{}", .{ .cols = 60, .selected = 1 });
    defer testing.allocator.free(mono);
    var rows = std.mem.splitScalar(u8, mono, '\n');
    while (rows.next()) |row| try testing.expect(term.displayWidth(row) <= 60);
    try capture.expectContains(mono, "-> [a] Yes, and allow ");
    try capture.expectContains(mono, tool[0..49]);
    try capture.expectContains(mono, tool[49..] ++ " in this project from now on");

    const th = theme_mod.dark;
    const dark = try render(testing.allocator, th, tool, "{}", .{ .cols = 60, .selected = 1 });
    defer testing.allocator.free(dark);
    const first = std.mem.indexOf(u8, dark, "[a] Yes, and allow") orelse return error.TestUnexpectedResult;
    const last = std.mem.indexOf(u8, dark, "from now on") orelse return error.TestUnexpectedResult;
    const from = std.mem.lastIndexOfScalar(u8, dark[0..first], '\n') orelse return error.TestUnexpectedResult;
    var answer_rows = std.mem.splitScalar(u8, dark[from + 1 .. last], '\n');
    var count: usize = 0;
    while (answer_rows.next()) |row| : (count += 1) try testing.expect(std.mem.indexOf(u8, row, th.accent) != null);
    try testing.expectEqual(@as(usize, 3), count);
}

test "render: a call that is hard to undo offers no always and starts on No" {
    const th = theme_mod.monochrome;
    const s = try render(testing.allocator, th, "Bash", "{\"command\":\"rm -rf build\"}", .{ .always_offered = false, .selected = firstSelected(optionsFor(false), true) });
    defer testing.allocator.free(s);
    try testing.expect(std.mem.indexOf(u8, s, "[a]") == null);
    try capture.expectContains(s, "-> [n] No");
    try capture.expectContains(s, "[d] No, and deny Bash for the rest of this session");
}

test "options: four answers, or three without always, each with its choice" {
    try testing.expectEqual(@as(usize, 4), optionsFor(true).len);
    try testing.expectEqual(PermissionChoice.allow_once, optionsFor(true)[0].choice);
    try testing.expectEqual(PermissionChoice.allow_always, optionsFor(true)[1].choice);
    try testing.expectEqual(PermissionChoice.deny_once, optionsFor(true)[2].choice);
    try testing.expectEqual(PermissionChoice.deny_tool_session, optionsFor(true)[3].choice);
    try testing.expectEqual(@as(usize, 3), optionsFor(false).len);
    for (optionsFor(false)) |opt| try testing.expect(opt.choice != .allow_always);
    try testing.expectEqual(PermissionChoice.deny_once, optionsFor(false)[firstSelected(optionsFor(false), true)].choice);
    try testing.expectEqual(PermissionChoice.allow_once, optionsFor(false)[firstSelected(optionsFor(false), false)].choice);
    try testing.expectEqual(PermissionChoice.allow_once, optionsFor(true)[firstSelected(optionsFor(true), false)].choice);
}

test "VISUAL demo (打印到 stderr,看真实渲染)" {
    if (std.c.getenv("TUI_DEMO") == null) return error.SkipZigTest;
    const s = try render(testing.allocator, theme_mod.dark, "Bash", "{\"command\":\"rm -rf /tmp/build\",\"timeout\":30000}", .{});
    defer testing.allocator.free(s);
    std.debug.print("\n{s}\n", .{s});
}

test "promptLoop: a call that is hard to undo answers Enter with No, has no a, and Up reaches Yes, once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const sink = pfs.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    try testing.expect(sink >= 0);
    defer _ = pfs.close(sink);
    const Later = struct {
        fn send(fd: c_int, bytes: []const u8) void {
            @import("platform").sync.sleepMs(300);
            _ = pfs.writeAll(fd, bytes);
            _ = std.c.close(fd);
        }
    };
    const cases = [_]struct { now: []const u8, later: []const u8, choice: PermissionChoice }{
        .{ .now = "\r", .later = "", .choice = .deny_once },
        .{ .now = "a", .later = "y", .choice = .allow_once },
        .{ .now = "\x1b[A\r", .later = "", .choice = .allow_once },
        .{ .now = "\x1b[B\r", .later = "", .choice = .deny_tool_session },
    };
    for (cases) |c| {
        var fds: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        try testing.expect(pfs.writeAll(fds[1], c.now));
        const thread = try std.Thread.spawn(.{}, Later.send, .{ fds[1], c.later });
        const got = promptLoopTimed(testing.allocator, theme_mod.monochrome, fds[0], sink, "Bash", "{\"command\":\"git push origin main\"}", true, .immediate);
        thread.join();
        try testing.expectEqual(c.choice, got.?);
    }
}

test "promptLoop: Tab shows the rest of long arguments, and Tab again folds them" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const sync = @import("platform").sync;
    const Screen = struct {
        bytes: std.ArrayList(u8) = .empty,
        fn take(self: *@This(), fd: c_int) void {
            var chunk: [4096]u8 = undefined;
            while (true) {
                const n = pfs.read(fd, &chunk);
                if (n == 0) return;
                if (n < 0) continue;
                self.bytes.appendSlice(testing.allocator, chunk[0..@intCast(n)]) catch return;
            }
        }
        fn typeKeys(fd: c_int) void {
            for ([_][]const u8{ "\t", "\t", "n" }) |key| {
                sync.sleepMs(150);
                _ = pfs.writeAll(fd, key);
            }
            sync.sleepMs(300);
            _ = std.c.close(fd);
        }
    };
    var out: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&out));
    defer _ = std.c.close(out[0]);
    var keys: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&keys));
    defer _ = std.c.close(keys[0]);
    var screen: Screen = .{};
    defer screen.bytes.deinit(testing.allocator);
    const reader = try std.Thread.spawn(.{}, Screen.take, .{ &screen, out[0] });
    const typist = try std.Thread.spawn(.{}, Screen.typeKeys, .{keys[1]});
    var buf: [60 * 30]u8 = undefined;
    const got = promptLoopTimed(testing.allocator, theme_mod.monochrome, keys[0], out[1], "Write", argsOfLines(&buf, 25), false, .immediate);
    _ = std.c.close(out[1]);
    typist.join();
    reader.join();
    try testing.expectEqual(PermissionChoice.deny_once, got.?);
    const written = screen.bytes.items;
    const first = std.mem.indexOf(u8, written, "tab to show all") orelse return error.TestUnexpectedResult;
    const shown = std.mem.indexOfPos(u8, written, first, "tab to show less") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOfPos(u8, written, shown, "tab to show all") != null);
    try testing.expect(std.mem.indexOfPos(u8, written, first, "11-") != null);
}

test "promptLoop 读 Windows 控制台送来的按键记录:y、n、Ctrl+C 各是一个回答" {
    // win32-input-mode 开着时每个键都是一条记录(控制台逐字符排进队列,sendChars)。对话框读的是
    // 还原后的键;读原始字节时一个也认不出,工具调用一直等着(#388 审查)。
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var console = try @import("platform").test_support.PrivateConsole.begin();
    defer console.end();
    defer platform_term.resetConsoleInputForTesting();
    platform_term.decodeKeyRecords();
    const sink = pfs.open("NUL", .{ .ACCMODE = .WRONLY }, 0);
    try testing.expect(sink >= 0);
    defer _ = pfs.close(sink);
    const cases = [_]struct { records: []const u8, choice: PermissionChoice }{
        .{ .records = "\x1b[89;21;121;1;32;1_\x1b[89;21;121;0;32;1_", .choice = .allow_once },
        .{ .records = "\x1b[78;49;110;1;32;1_\x1b[78;49;110;0;32;1_", .choice = .deny_once },
        .{ .records = "\x1b[17;29;0;1;40;1_\x1b[67;46;3;1;40;1_\x1b[67;46;3;0;40;1_\x1b[17;29;0;0;32;1_", .choice = .deny_once },
    };
    for (cases) |c| {
        try console.sendChars(c.records);
        try testing.expectEqual(c.choice, promptLoopTimed(testing.allocator, theme_mod.dark, 0, sink, "Write", "{}", false, .immediate).?);
    }
}

test "promptLoop with no answer delay reads whole keys: Ctrl+C sent as CSI u refuses, keys written together each count, a paste never answers" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const sink = pfs.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    try testing.expect(sink >= 0);
    defer _ = pfs.close(sink);
    const Later = struct {
        fn send(fd: c_int, bytes: []const u8) void {
            @import("platform").sync.sleepMs(300);
            _ = pfs.writeAll(fd, bytes);
            _ = std.c.close(fd);
        }
    };
    const cases = [_]struct { now: []const u8, later: []const u8, choice: PermissionChoice }{
        .{ .now = "\x1b[99;5u", .later = "y", .choice = .deny_once },
        .{ .now = "\x1b[27u", .later = "d", .choice = .deny_tool_session },
        .{ .now = "\x1b[B\x1b[B\x1b[B\r", .later = "y", .choice = .deny_tool_session },
        .{ .now = "\x1b[200~yes\x1b[201~", .later = "d", .choice = .deny_tool_session },
        .{ .now = "\x1b[200~a\x03", .later = "\x1b[201~d", .choice = .deny_once },
    };
    for (cases) |c| {
        var fds: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        try testing.expect(pfs.writeAll(fds[1], c.now));
        const thread = try std.Thread.spawn(.{}, Later.send, .{ fds[1], c.later });
        const got = promptLoopTimed(testing.allocator, theme_mod.monochrome, fds[0], sink, "Write", "{}", false, .immediate);
        thread.join();
        try testing.expectEqual(c.choice, got.?);
    }
}

test "promptLoop answers only a key that follows a quiet spell: keys typed as the box opens, typing that goes on and a paste without markers never answer" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const sink = pfs.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    try testing.expect(sink >= 0);
    defer _ = pfs.close(sink);
    const Step = struct { after_ms: u32, bytes: []const u8 };
    const Script = struct {
        fn play(fd: c_int, steps: []const Step) void {
            for (steps) |step| {
                @import("platform").sync.sleepMs(step.after_ms);
                _ = pfs.writeAll(fd, step.bytes);
            }
            @import("platform").sync.sleepMs(300);
            _ = std.c.close(fd);
        }
    };
    const timing: answer_gate.Timing = .interactive;
    const after_quiet_ms = timing.quiet_ms + 250;
    const cases = [_]struct { steps: []const Step, choice: PermissionChoice }{
        .{ .steps = &.{ .{ .after_ms = 0, .bytes = "a" }, .{ .after_ms = after_quiet_ms, .bytes = "d" } }, .choice = .deny_tool_session },
        .{ .steps = &.{ .{ .after_ms = 0, .bytes = "\r" }, .{ .after_ms = after_quiet_ms, .bytes = "d" } }, .choice = .deny_tool_session },
        .{ .steps = &.{
            .{ .after_ms = 0, .bytes = "t" },              .{ .after_ms = 20, .bytes = "e" }, .{ .after_ms = 20, .bytes = "a" },
            .{ .after_ms = 20, .bytes = "y" },             .{ .after_ms = 20, .bytes = "n" }, .{ .after_ms = 20, .bytes = "\r" },
            .{ .after_ms = after_quiet_ms, .bytes = "d" },
        }, .choice = .deny_tool_session },
        .{ .steps = &.{ .{ .after_ms = after_quiet_ms, .bytes = "say hi\r" }, .{ .after_ms = after_quiet_ms, .bytes = "d" } }, .choice = .deny_tool_session },
        .{ .steps = &.{ .{ .after_ms = after_quiet_ms, .bytes = "yes\r" }, .{ .after_ms = after_quiet_ms, .bytes = "d" } }, .choice = .deny_tool_session },
        .{ .steps = &.{ .{ .after_ms = after_quiet_ms, .bytes = "t" }, .{ .after_ms = 20, .bytes = "y" }, .{ .after_ms = after_quiet_ms, .bytes = "d" } }, .choice = .deny_tool_session },
        .{ .steps = &.{.{ .after_ms = after_quiet_ms, .bytes = "y" }}, .choice = .allow_once },
        .{ .steps = &.{ .{ .after_ms = after_quiet_ms, .bytes = "\x1b[B" }, .{ .after_ms = 60, .bytes = "\r" } }, .choice = .allow_always },
        .{ .steps = &.{ .{ .after_ms = 0, .bytes = "\x1b[99;5u" }, .{ .after_ms = after_quiet_ms, .bytes = "y" } }, .choice = .deny_once },
    };
    for (cases) |c| {
        var fds: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        const thread = try std.Thread.spawn(.{}, Script.play, .{ fds[1], c.steps });
        const got = promptLoopTimed(testing.allocator, theme_mod.monochrome, fds[0], sink, "Write", "{}", false, timing);
        thread.join();
        try testing.expectEqual(c.choice, got.?);
    }
}

test "promptLoop counts the quiet spell from when the box is on screen: a key typed while a slow terminal takes the first frame does not answer" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const sync = @import("platform").sync;
    var screen: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&screen));
    defer _ = std.c.close(screen[0]);
    const blocking = std.c.fcntl(screen[1], std.c.F.GETFL);
    try testing.expect(blocking >= 0);
    const nonblocking_bit: c_int = @bitCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    try testing.expect(std.c.fcntl(screen[1], std.c.F.SETFL, blocking | nonblocking_bit) >= 0);
    try testing.expect(std.c.fcntl(screen[1], std.c.F.GETFL) & nonblocking_bit != 0);
    const filler = [_]u8{'.'} ** 512;
    while (pfs.write(screen[1], &filler) > 0) {}
    while (pfs.write(screen[1], filler[0..1]) > 0) {}
    try testing.expect(std.c.fcntl(screen[1], std.c.F.SETFL, blocking) >= 0);
    const Terminal = struct {
        fn takeFramesAfter(fd: c_int, stall_ms: u32) void {
            sync.sleepMs(stall_ms);
            var taken: [4096]u8 = undefined;
            while (pfs.read(fd, &taken) != 0) {}
        }
        fn typeKeys(fd: c_int) void {
            sync.sleepMs(300);
            _ = pfs.writeAll(fd, "y");
            sync.sleepMs(answer_gate.Timing.interactive.quiet_ms + 500);
            _ = pfs.writeAll(fd, "n");
            sync.sleepMs(300);
            _ = std.c.close(fd);
        }
    };
    var keys: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&keys));
    defer _ = std.c.close(keys[0]);
    const terminal = try std.Thread.spawn(.{}, Terminal.takeFramesAfter, .{ screen[0], 600 });
    const typist = try std.Thread.spawn(.{}, Terminal.typeKeys, .{keys[1]});
    const timing: answer_gate.Timing = .interactive;
    const got = promptLoopTimed(testing.allocator, theme_mod.monochrome, keys[0], screen[1], "Write", "{}", false, timing);
    _ = std.c.close(screen[1]);
    terminal.join();
    typist.join();
    try testing.expectEqual(PermissionChoice.deny_once, got.?);
}

test {
    _ = answer_gate;
}

test "a credential-to-file prompt says why it asks under the tool name" {
    const s = try render(std.testing.allocator, theme_mod.monochrome, "Bash", "{\"command\":\"security find-generic-password -s x -w > pw.txt\"}", .{ .reason = reasonText("credential_to_file") });
    defer std.testing.allocator.free(s);
    try std.testing.expect(std.mem.indexOf(u8, s, "Writes a stored password to a file") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), reasonText("something_else"));
}
