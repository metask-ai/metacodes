//! ANSI 转义序列原语(集中所有 SGR/cursor/clear/screen 编码)。
//!
//! 用途:替代 cc-zig 现有 18+ 处散落的 `\x1b[...]` 硬编码。
//!
//! 设计:**纯生成,无状态**。组件不直接调 ansi.zig,而是通过 theme 引用语义色;
//! ansi.zig 提供给 theme 和直接需要光标控制的代码(transcript_viewer / fullscreen)。
//!
//! 参考:
//! - ECMA-48 标准
//! - https://en.wikipedia.org/wiki/ANSI_escape_code
//! - cc-zig 现有用法:render.zig:21-31 颜色常量 / transcript_viewer.zig:90-91 alt screen
//!
//! 关键约定:
//! - 所有常量都是 `[]const u8`(comptime 字符串),适合 writeAll
//! - 运行时构造的(fg256/fgRgb/move 等)接收 caller 提供的 buf,返回 slice
//! - 调用方负责终端兼容(详见 term.zig 的能力检测;不在本模块决策)

const std = @import("std");

// ============================================================================
// 同步输出(DEC 2026)——把一帧的多条序列包成原子更新
// ============================================================================
// begin..end 之间的输出被终端缓冲、不逐条呈现,end 时一次性合成。消除"擦除→重画"
// 两步之间的中间空白帧闪烁(Windows Terminal 无同步标记时会即时逐块刷,故闪得明显;
// mac 终端合成掩盖了它)。不支持 2026 的终端会忽略这两个私有模式,退化为原逐条行为
// (无害)。参考:https://gist.github.com/christianparpart/d8a62cc1ab659194337d73e399004036
pub const sync = struct {
    pub const begin = "\x1b[?2026h";
    pub const end = "\x1b[?2026l";
};

// ============================================================================
// SGR(Select Graphic Rendition)— 文字属性 + 颜色
// ============================================================================

pub const sgr = struct {
    pub const reset = "\x1b[0m";

    // 文字属性
    pub const bold = "\x1b[1m";
    pub const dim = "\x1b[2m";
    pub const italic = "\x1b[3m";
    pub const underline = "\x1b[4m";
    pub const reverse = "\x1b[7m";
    pub const strike = "\x1b[9m";

    // 8 标准前景色
    pub const fg_black = "\x1b[30m";
    pub const fg_red = "\x1b[31m";
    pub const fg_green = "\x1b[32m";
    pub const fg_yellow = "\x1b[33m";
    pub const fg_blue = "\x1b[34m";
    pub const fg_magenta = "\x1b[35m";
    pub const fg_cyan = "\x1b[36m";
    pub const fg_white = "\x1b[37m";

    // 8 高亮前景色(bright/light)
    pub const fg_bright_black = "\x1b[90m"; // 通常显示为灰
    pub const fg_bright_red = "\x1b[91m";
    pub const fg_bright_green = "\x1b[92m";
    pub const fg_bright_yellow = "\x1b[93m";
    pub const fg_bright_blue = "\x1b[94m";
    pub const fg_bright_magenta = "\x1b[95m";
    pub const fg_bright_cyan = "\x1b[96m";
    pub const fg_bright_white = "\x1b[97m";

    // 默认前景(取消颜色但保持属性)
    pub const fg_default = "\x1b[39m";

    /// 256 色前景。`\x1b[38;5;{N}m`,N=0..255。写 buf,返回 slice。
    pub fn fg256(idx: u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[38;5;{d}m", .{idx}) catch return "";
    }

    /// RGB 24-bit 前景。`\x1b[38;2;{R};{G};{B}m`。
    pub fn fgRgb(r: u8, g: u8, b: u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[38;2;{d};{d};{d}m", .{ r, g, b }) catch return "";
    }

    /// 256 色背景。`\x1b[48;5;{N}m`。
    pub fn bg256(idx: u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[48;5;{d}m", .{idx}) catch return "";
    }

    /// RGB 24-bit 背景。`\x1b[48;2;{R};{G};{B}m`。
    pub fn bgRgb(r: u8, g: u8, b: u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[48;2;{d};{d};{d}m", .{ r, g, b }) catch return "";
    }
};

/// diff 行背景调色板(对齐 metacode diff_render.rs)。静态转义串,theme.select 按
/// ColorCapability 选。truecolor 用 RGB,256 用索引;basic_16/none **不画背景**
/// (留空——对齐 metacode "ANSI16 背景太饱和盖语法色,退回纯前景")。
pub const diff_bg = struct {
    // truecolor(dark muted / light GitHub pastel)
    pub const tc_add_dark = "\x1b[48;2;33;58;43m"; // #213A2B
    pub const tc_del_dark = "\x1b[48;2;74;34;29m"; // #4A221D
    pub const tc_add_light = "\x1b[48;2;218;251;225m"; // #dafbe1
    pub const tc_del_light = "\x1b[48;2;255;235;233m"; // #ffebe9
    // 256 色降级
    pub const idx_add_dark = "\x1b[48;5;22m";
    pub const idx_del_dark = "\x1b[48;5;52m";
    pub const idx_add_light = "\x1b[48;5;194m";
    pub const idx_del_light = "\x1b[48;5;224m";
};

/// 语法高亮语义色调色板(对齐 VS Code Dark+/Light+;参考 metacode syntect 设计)。
/// theme.select 按 ColorCapability 选一套填进 Theme.syntax。**fg-only,无 bold/italic/
/// underline**——终端对斜体/下划线渲染参差(metacode 经验);只用前景色保证一致。
/// 每套含 10 个语义组,外加 markdown 的标题、链接和代码块底色;空串 = 不上色(走 base 底色)。
pub const syntax_palette = struct {
    /// basic_16(dark/light 共用;16 色分不出明暗)。**字节须 == 历史硬编码值**,
    /// 保证 16 色终端零回归(keyword=magenta/string=green/number=yellow/function=cyan/type=blue)。
    pub const b16 = Syntax{
        .keyword = sgr.fg_magenta,
        .string = sgr.fg_green,
        .number = sgr.fg_yellow,
        .constant = sgr.fg_yellow,
        .function = sgr.fg_cyan,
        .type = sgr.fg_blue,
        .comment = "", // 渲染层回退 th.dim
        .variable = "",
        .operator = "",
        .punctuation = "",
        .heading = sgr.fg_cyan,
        .link = sgr.fg_blue,
        .code = sgr.fg_bright_black,
    };
    /// 256 色 dark(VS Code Dark+ 近似索引)。
    pub const idx_dark = Syntax{
        .keyword = "\x1b[38;5;176m",
        .string = "\x1b[38;5;173m",
        .number = "\x1b[38;5;151m",
        .constant = "\x1b[38;5;151m",
        .function = "\x1b[38;5;187m",
        .type = "\x1b[38;5;79m", // teal
        .comment = "\x1b[38;5;65m",
        .variable = "\x1b[38;5;153m",
        .operator = "",
        .punctuation = "",
        .heading = sgr.fg_cyan,
        .link = sgr.fg_blue,
        .code = sgr.fg_bright_black,
    };
    /// 256 色 light(深墨)。
    pub const idx_light = Syntax{
        .keyword = "\x1b[38;5;127m",
        .string = "\x1b[38;5;124m",
        .number = "\x1b[38;5;28m",
        .constant = "\x1b[38;5;28m",
        .function = "\x1b[38;5;136m",
        .type = "\x1b[38;5;30m",
        .comment = "\x1b[38;5;102m",
        .variable = "\x1b[38;5;25m",
        .operator = "",
        .punctuation = "",
        .heading = sgr.fg_cyan,
        .link = sgr.fg_blue,
        .code = sgr.fg_bright_black,
    };
    /// truecolor dark(VS Code Dark+ 原色)。
    pub const tc_dark = Syntax{
        .keyword = "\x1b[38;2;197;134;192m", // #C586C0
        .string = "\x1b[38;2;206;145;120m", // #CE9178
        .number = "\x1b[38;2;181;206;168m", // #B5CEA8
        .constant = "\x1b[38;2;181;206;168m",
        .function = "\x1b[38;2;220;220;170m", // #DCDCAA
        .type = "\x1b[38;2;78;201;176m", // #4EC9B0 teal
        .comment = "\x1b[38;2;106;153;85m", // #6A9955
        .variable = "\x1b[38;2;156;220;254m", // #9CDCFE
        .operator = "",
        .punctuation = "",
        .heading = sgr.fg_cyan,
        .link = sgr.fg_blue,
        .code = sgr.fg_bright_black,
    };
    /// truecolor light(VS Code Light+ 原色)。
    pub const tc_light = Syntax{
        .keyword = "\x1b[38;2;175;0;219m", // #AF00DB
        .string = "\x1b[38;2;163;21;21m", // #A31515
        .number = "\x1b[38;2;9;134;88m", // #098658
        .constant = "\x1b[38;2;9;134;88m",
        .function = "\x1b[38;2;121;94;38m", // #795E26
        .type = "\x1b[38;2;38;127;153m", // #267F99
        .comment = "\x1b[38;2;0;128;0m", // #008000
        .variable = "\x1b[38;2;0;16;128m", // #001080
        .operator = "",
        .punctuation = "",
        .heading = sgr.fg_cyan,
        .link = sgr.fg_blue,
        .code = sgr.fg_bright_black,
    };

    /// 调色板单元(与 theme.SyntaxTheme 同形;此处定义避免循环 import)。
    pub const Syntax = struct {
        keyword: []const u8 = "",
        string: []const u8 = "",
        comment: []const u8 = "",
        number: []const u8 = "",
        function: []const u8 = "",
        type: []const u8 = "",
        constant: []const u8 = "",
        variable: []const u8 = "",
        operator: []const u8 = "",
        punctuation: []const u8 = "",
        heading: []const u8 = "",
        link: []const u8 = "",
        code: []const u8 = "",
    };
};

pub const hyperlink = struct {
    pub const open_prefix = "\x1b]8;;";
    pub const open_suffix = "\x1b\\";
    pub const close = "\x1b]8;;\x1b\\";
};

pub fn escapeEnd(s: []const u8, i: usize) usize {
    var j = i + 1;
    if (j >= s.len) return s.len;
    switch (s[j]) {
        '[' => {
            j += 1;
            while (j < s.len and !std.ascii.isAlphabetic(s[j])) : (j += 1) {}
            return @min(j + 1, s.len);
        },
        ']' => {
            j += 1;
            while (j < s.len) : (j += 1) {
                if (s[j] == 0x07) return j + 1;
                if (s[j] == 0x1b and j + 1 < s.len and s[j + 1] == '\\') return j + 2;
            }
            return s.len;
        },
        else => return j + 1,
    }
}

// ============================================================================
// 光标控制
// ============================================================================

pub const cursor = struct {
    pub const hide = "\x1b[?25l";
    pub const show = "\x1b[?25h";
    pub const home = "\x1b[H"; // (1, 1)
    pub const query_position = "\x1b[6n";
    // 无 save/restore(DECSC/DECRC、SCO 的 CSI s/u):保存的是绝对屏幕行,区画在屏底时帧内
    // \r\n 滚屏后它不跟着滚(Warp 也不还原 DECRC)。回区顶用相对上移(reflow.Anchor),见
    // doc/TUI_VIEWPORT_OWNERSHIP.md;`zig build test:scrollback` 禁止它们回到 apps/cli/src/repl。

    /// 移动到 (row, col),1-based。`\x1b[{R};{C}H`。
    pub fn move(row: u32, col: u32, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[{d};{d}H", .{ row, col }) catch return "";
    }

    /// 上移 n 行(不滚屏)。`\x1b[{N}A`。
    pub fn up(n: u32, buf: []u8) []const u8 {
        if (n == 0) return "";
        return std.fmt.bufPrint(buf, "\x1b[{d}A", .{n}) catch return "";
    }
    pub fn down(n: u32, buf: []u8) []const u8 {
        if (n == 0) return "";
        return std.fmt.bufPrint(buf, "\x1b[{d}B", .{n}) catch return "";
    }
    pub fn forward(n: u32, buf: []u8) []const u8 {
        if (n == 0) return "";
        return std.fmt.bufPrint(buf, "\x1b[{d}C", .{n}) catch return "";
    }
    pub fn back(n: u32, buf: []u8) []const u8 {
        if (n == 0) return "";
        return std.fmt.bufPrint(buf, "\x1b[{d}D", .{n}) catch return "";
    }

    /// 移到当前行第 col 列。1-based。`\x1b[{C}G`。
    pub fn column(col: u32, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[{d}G", .{col}) catch return "";
    }
};

// ============================================================================
// 清屏 / 清行
// ============================================================================

// 区只用 ED 0(to_end_of_screen)。ED 2 只在 RenderRegion.resetScreen 用(用户要求的
// Ctrl+L、/clear、/resume),ED 1 不用;ED 3(清 scrollback)不定义。
// 见 doc/TUI_VIEWPORT_OWNERSHIP.md,`zig build test:scrollback` 执行。
pub const clear = struct {
    pub const screen = "\x1b[2J"; // 全屏(不动光标)
    pub const screen_and_home = "\x1b[2J\x1b[H";
    pub const to_end_of_screen = "\x1b[0J";
    pub const to_start_of_screen = "\x1b[1J";

    pub const line = "\x1b[2K"; // 整行
    pub const to_end_of_line = "\x1b[0K";
    pub const to_start_of_line = "\x1b[1K";
};

// ============================================================================
// 屏幕模式 / 输入特性
// ============================================================================

pub const screen = struct {
    /// Alternate screen buffer(进入 = vim/htop 全屏;退出恢复原终端)
    pub const alt_enter = "\x1b[?1049h";
    pub const alt_exit = "\x1b[?1049l";

    /// Bracketed paste:粘贴时终端用 ESC[200~ ... ESC[201~ 包裹
    pub const bracketed_paste_on = "\x1b[?2004h";
    pub const bracketed_paste_off = "\x1b[?2004l";

    /// 鼠标 SGR 模式(支持 1000+ 列,坐标 1-based)
    pub const mouse_enable = "\x1b[?1000h\x1b[?1006h"; // 基础 + SGR
    pub const mouse_disable = "\x1b[?1000l\x1b[?1006l";

    /// 自动换行(默认开),关闭后写超过行宽不换行而是覆盖
    pub const wrap_on = "\x1b[?7h";
    pub const wrap_off = "\x1b[?7l";
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "sgr 常量正确" {
    try testing.expectEqualStrings("\x1b[0m", sgr.reset);
    try testing.expectEqualStrings("\x1b[2m", sgr.dim);
    try testing.expectEqualStrings("\x1b[31m", sgr.fg_red);
    try testing.expectEqualStrings("\x1b[90m", sgr.fg_bright_black);
}

test "sgr.fg256 编码" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("\x1b[38;5;240m", sgr.fg256(240, &buf));
    try testing.expectEqualStrings("\x1b[38;5;0m", sgr.fg256(0, &buf));
    try testing.expectEqualStrings("\x1b[38;5;255m", sgr.fg256(255, &buf));
}

test "sgr.fgRgb 编码" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("\x1b[38;2;255;128;0m", sgr.fgRgb(255, 128, 0, &buf));
    try testing.expectEqualStrings("\x1b[38;2;0;0;0m", sgr.fgRgb(0, 0, 0, &buf));
}

test "cursor 常量" {
    try testing.expectEqualStrings("\x1b[?25l", cursor.hide);
    try testing.expectEqualStrings("\x1b[?25h", cursor.show);
    try testing.expectEqualStrings("\x1b[H", cursor.home);
}

test "cursor.move 编码" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("\x1b[1;1H", cursor.move(1, 1, &buf));
    try testing.expectEqualStrings("\x1b[24;80H", cursor.move(24, 80, &buf));
}

test "cursor.up/down/forward/back" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("", cursor.up(0, &buf)); // 0 → 空(避免无效转义)
    try testing.expectEqualStrings("\x1b[1A", cursor.up(1, &buf));
    try testing.expectEqualStrings("\x1b[5B", cursor.down(5, &buf));
    try testing.expectEqualStrings("\x1b[10C", cursor.forward(10, &buf));
    try testing.expectEqualStrings("\x1b[3D", cursor.back(3, &buf));
}

test "cursor.column 编码" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("\x1b[1G", cursor.column(1, &buf));
    try testing.expectEqualStrings("\x1b[40G", cursor.column(40, &buf));
}

test "clear 常量" {
    try testing.expectEqualStrings("\x1b[2J", clear.screen);
    try testing.expectEqualStrings("\x1b[2K", clear.line);
    try testing.expectEqualStrings("\x1b[2J\x1b[H", clear.screen_and_home);
}

test "screen alt screen + bracketed paste" {
    try testing.expectEqualStrings("\x1b[?1049h", screen.alt_enter);
    try testing.expectEqualStrings("\x1b[?1049l", screen.alt_exit);
    try testing.expectEqualStrings("\x1b[?2004h", screen.bracketed_paste_on);
}

test "escapeEnd spans CSI, OSC 8 with either terminator, and two-byte escapes" {
    try testing.expectEqual(@as(usize, 4), escapeEnd("\x1b[0mx", 0));
    const st = hyperlink.open_prefix ++ "file:///a" ++ hyperlink.open_suffix ++ "x";
    try testing.expectEqual(st.len - 1, escapeEnd(st, 0));
    try testing.expectEqual(@as(usize, 11), escapeEnd("\x1b]8;;https\x07x", 0));
    try testing.expectEqual(@as(usize, 2), escapeEnd("\x1b7x", 0));
    try testing.expectEqual(@as(usize, 5), escapeEnd("\x1b]8;;", 0));
}
