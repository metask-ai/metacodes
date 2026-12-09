//! 终端能力检测 + 显示宽度。
//!
//! 用途:
//! - 启动时检测颜色支持(NO_COLOR/FORCE_COLOR/COLORTERM/TERM)→ 选合适主题
//! - 检测是否 TTY → 决定是否打 ANSI(管道输出走 monochrome 即可)
//! - 终端尺寸(TIOCGWINSZ)→ 布局/边框宽度
//! - UTF-8 + CJK 全角的显示宽度计算(从 loop.zig 抽出来共享给所有组件)

const std = @import("std");
const char_width = @import("char_width.zig");

pub const EnvLookup = *const fn (name: [*:0]const u8) ?[]const u8;

pub fn processEnv(name: [*:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name)) |raw| std.mem.span(raw) else null;
}

fn nonEmpty(value: ?[]const u8) bool {
    return if (value) |raw| raw.len > 0 else false;
}

pub const TerminalEnv = struct {
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    lc_terminal: ?[]const u8 = null,
    tmux: bool = false,
    sty: bool = false,
    zellij: bool = false,
    xterm: bool = false,
    kitty_window: bool = false,

    pub const Multiplexer = enum { none, tmux, gnu_screen, zellij, remote_tmux };

    pub fn fromProcess() TerminalEnv {
        return fromLookup(processEnv);
    }

    pub fn fromLookup(lookup: EnvLookup) TerminalEnv {
        return .{
            .term = lookup("TERM"),
            .term_program = lookup("TERM_PROGRAM"),
            .lc_terminal = lookup("LC_TERMINAL"),
            .tmux = nonEmpty(lookup("TMUX")),
            .sty = nonEmpty(lookup("STY")),
            .zellij = lookup("ZELLIJ") != null,
            .xterm = nonEmpty(lookup("XTERM_VERSION")),
            .kitty_window = nonEmpty(lookup("KITTY_WINDOW_ID")),
        };
    }

    pub fn innerMultiplexer(self: TerminalEnv) Multiplexer {
        if (self.tmux) return .tmux;
        if (self.wrappedByGnuScreen()) return .gnu_screen;
        if (self.zellij) return .zellij;
        if (self.term) |term| if (std.mem.startsWith(u8, term, "tmux")) return .remote_tmux;
        return .none;
    }

    pub fn insideTmux(self: TerminalEnv) bool {
        return self.innerMultiplexer() == .tmux;
    }

    pub fn insideGnuScreen(self: TerminalEnv) bool {
        return self.innerMultiplexer() == .gnu_screen;
    }

    pub fn wrappedByGnuScreen(self: TerminalEnv) bool {
        if (self.sty) return true;
        const term = self.term orelse return false;
        return !self.tmux and std.mem.startsWith(u8, term, "screen");
    }

    pub fn resolvedTermProgram(self: TerminalEnv) ?[]const u8 {
        if (self.term_program) |program| if (program.len > 0) return program;
        if (self.lc_terminal) |terminal| if (std.mem.eql(u8, terminal, "iTerm2")) return "iTerm.app";
        return null;
    }
};

test "multiplexer layers and terminal program resolution" {
    const screen: TerminalEnv = .{ .term = "screen-256color" };
    try testing.expect(screen.insideGnuScreen());
    try testing.expect(screen.wrappedByGnuScreen());
    const nested: TerminalEnv = .{ .tmux = true, .sty = true, .term = "tmux-256color" };
    try testing.expect(nested.insideTmux());
    try testing.expect(!nested.insideGnuScreen());
    try testing.expect(nested.wrappedByGnuScreen());
    try testing.expectEqual(TerminalEnv.Multiplexer.zellij, (TerminalEnv{ .zellij = true }).innerMultiplexer());
    try testing.expectEqual(TerminalEnv.Multiplexer.remote_tmux, (TerminalEnv{ .term = "tmux-256color" }).innerMultiplexer());
    try testing.expectEqualStrings("iTerm.app", (TerminalEnv{ .lc_terminal = "iTerm2" }).resolvedTermProgram().?);
    try testing.expectEqualStrings("vscode", (TerminalEnv{ .term_program = "vscode", .lc_terminal = "iTerm2" }).resolvedTermProgram().?);
    try testing.expectEqualStrings("iTerm.app", (TerminalEnv{ .term_program = "", .lc_terminal = "iTerm2" }).resolvedTermProgram().?);
}

// ============================================================================
// 颜色能力
// ============================================================================

pub const ColorCapability = enum {
    /// 不输出任何 ANSI 颜色(NO_COLOR 环境变量 / 非 TTY / TERM=dumb)
    none,
    /// 基础 8/16 色(\x1b[3xm / \x1b[9xm)
    basic_16,
    /// 256 色(\x1b[38;5;Nm)
    extended_256,
    /// 24-bit true color(\x1b[38;2;R;G;Bm)
    truecolor,
};

pub const truecolor_conhost_build: u32 = 15063;

pub const WindowsConsole = struct {
    vt: bool,
    build: ?u32,
};

pub const ColorEnv = struct {
    tty: bool,
    no_color: bool = false,
    force_color: ?u8 = null,
    term: ?[]const u8 = null,
    colorterm: ?[]const u8 = null,
    wt_session: bool = false,
    term_program: ?[]const u8 = null,
    conemu_ansi: ?[]const u8 = null,
    console: ?WindowsConsole = null,

    pub fn fromLookup(tty: bool, lookup: EnvLookup, console: ?WindowsConsole) ColorEnv {
        const terminal = TerminalEnv.fromLookup(lookup);
        return .{
            .tty = tty,
            .no_color = nonEmpty(lookup("NO_COLOR")),
            .force_color = forceColorLevel(lookup("FORCE_COLOR")),
            .term = terminal.term,
            .colorterm = if (terminal.wrappedByGnuScreen()) null else lookup("COLORTERM"),
            .wt_session = nonEmpty(lookup("WT_SESSION")),
            .term_program = terminal.term_program,
            .conemu_ansi = lookup("ConEmuANSI"),
            .console = console,
        };
    }

    fn forceColorLevel(value: ?[]const u8) ?u8 {
        const raw = value orelse return null;
        if (raw.len == 0) return null;
        return std.fmt.parseInt(u8, raw, 10) catch 1;
    }
};

/// 检测当前终端的颜色能力。
/// 优先级:NO_COLOR(强制 none)→ 非 TTY(none)→ COLORTERM=truecolor →
/// TERM 含 "256color" → TERM=xterm/screen/tmux(basic_16)→ Windows 控制台(VT 开着:
/// WT_SESSION / TERM_PROGRAM=vscode → truecolor,ConEmuANSI=ON → 256,conhost build ≥ 15063 →
/// truecolor,更旧或未知 → basic_16)→ none。
/// FORCE_COLOR=1/2/3 可强制对应级别(对齐 https://no-color.org / FORCE_COLOR 约定)。
pub fn detectColor(env: ColorEnv) ColorCapability {
    // FORCE_COLOR 优先级最高(对齐 no-color.org / chalk:FORCE_COLOR 显式压过 NO_COLOR)。
    // 必须在 NO_COLOR 之前判——否则 NO_COLOR 短路,用户用 FORCE_COLOR 强开颜色无效。
    if (env.force_color) |level| {
        return switch (level) {
            0 => .none,
            1 => .basic_16,
            2 => .extended_256,
            3 => .truecolor,
            else => .basic_16,
        };
    }

    // NO_COLOR 强制关闭(规范:任何非空值即关)。
    if (env.no_color) return .none;

    if (!env.tty) return .none;

    if (env.term) |t| {
        if (std.mem.eql(u8, t, "dumb")) return .none;
    }

    if (env.colorterm) |ct| {
        if (std.mem.eql(u8, ct, "truecolor") or std.mem.eql(u8, ct, "24bit")) return .truecolor;
    }

    if (env.term) |t| {
        if (std.mem.indexOf(u8, t, "256color") != null) return .extended_256;
        // 常见 TERM 值默认 basic_16
        if (std.mem.startsWith(u8, t, "xterm") or
            std.mem.startsWith(u8, t, "screen") or
            std.mem.startsWith(u8, t, "tmux") or
            std.mem.startsWith(u8, t, "rxvt") or
            std.mem.eql(u8, t, "linux") or
            std.mem.eql(u8, t, "ansi")) return .basic_16;
    }

    return if (env.console) |console| windowsConsoleColor(env, console) else .none;
}

fn windowsConsoleColor(env: ColorEnv, console: WindowsConsole) ColorCapability {
    if (!console.vt) return .none;
    if (env.wt_session) return .truecolor;
    if (env.term_program) |program| {
        if (std.mem.eql(u8, program, "vscode")) return .truecolor;
    }
    if (env.conemu_ansi) |state| {
        if (std.ascii.eqlIgnoreCase(state, "on")) return .extended_256;
    }
    const build = console.build orelse return .basic_16;
    return if (build >= truecolor_conhost_build) .truecolor else .basic_16;
}

pub fn effectiveColorterm(colorterm: ?[]const u8, sty: bool, tmux: bool, term: ?[]const u8) ?[]const u8 {
    return if (insideScreen(sty, tmux, term)) null else colorterm;
}

pub fn insideScreen(sty: bool, tmux: bool, term: ?[]const u8) bool {
    return (TerminalEnv{ .sty = sty, .tmux = tmux, .term = term }).wrappedByGnuScreen();
}

// ============================================================================
// TTY 检测 + 终端尺寸
// ============================================================================

const platform_term = @import("platform").terminal;

pub fn isatty(fd: c_int) bool {
    return platform_term.isatty(fd);
}

pub const TermSize = struct {
    rows: u16,
    cols: u16,
};

/// 查终端尺寸。非 TTY / 失败 / 0 尺寸 → null。可移植:POSIX ioctl(TIOCGWINSZ)/
/// Windows GetConsoleScreenBufferInfo(见 platform/terminal.zig)。
pub fn getSize(fd: c_int) ?TermSize {
    const sz = platform_term.windowSize(fd) orelse return null;
    if (sz.rows == 0 or sz.cols == 0) return null;
    return .{ .rows = sz.rows, .cols = sz.cols };
}

// ============================================================================
// resize 重排
// ============================================================================

/// Whether the terminal re-wraps the lines it shows when the window narrows.
/// Most POSIX terminals do (iTerm2, Terminal.app, kitty, Ghostty, WezTerm,
/// Alacritty, VTE, xterm.js, rxvt-unicode, tmux); xterm, GNU screen, st, PuTTY
/// and the Linux console clip instead. tmux re-wraps whatever runs inside it,
/// so its marker wins over the outer terminal's. A terminal nothing names
/// counts as re-wrapping. See reflow.zig for what the answer changes.
pub fn detectReflow(tmux: bool, screen: bool, xterm: bool, term: ?[]const u8) bool {
    if (tmux) return true;
    if (screen or xterm) return false;
    if (term) |t| if (termClips(t)) return false;
    return true;
}

fn termClips(term: []const u8) bool {
    return std.mem.eql(u8, term, "linux") or std.mem.eql(u8, term, "st") or std.mem.startsWith(u8, term, "st-") or
        std.mem.startsWith(u8, term, "stterm") or std.mem.startsWith(u8, term, "putty");
}

pub fn answersNameClippingTerminal(xtversion: []const u8, da2: []const u8) bool {
    return std.mem.startsWith(u8, xtversion, "XTerm(") or std.mem.eql(u8, da2, "0;136;0");
}

var g_answers_name_clipping_terminal = false;

pub const ProbedName = enum { unanswered, kitty, other };

pub fn probedName(xtversion: []const u8) ProbedName {
    if (xtversion.len == 0) return .unanswered;
    return if (std.mem.startsWith(u8, xtversion, "kitty(")) .kitty else .other;
}

var g_probed_name: ProbedName = .unanswered;

pub fn recordProbeAnswers(xtversion: []const u8, da2: []const u8) void {
    g_answers_name_clipping_terminal = answersNameClippingTerminal(xtversion, da2);
    g_probed_name = probedName(xtversion);
}

pub fn reflowLowersCursorFromEnv() bool {
    return reflowLowersCursorFor(TerminalEnv.fromProcess(), g_probed_name);
}

pub fn reflowLowersCursorFor(env: TerminalEnv, named: ProbedName) bool {
    if (env.innerMultiplexer() != .none) return false;
    return switch (named) {
        .kitty => true,
        .other => false,
        .unanswered => env.kitty_window or (if (env.term) |t| std.mem.eql(u8, t, "xterm-kitty") else false),
    };
}

pub fn reflowNeedsProbe() bool {
    if (platform_term.console_reflows != null) return false;
    return reflowNeedsProbeFor(TerminalEnv.fromProcess());
}

pub fn reflowNeedsProbeFor(env: TerminalEnv) bool {
    if (env.insideTmux() or env.insideGnuScreen() or env.xterm) return false;
    return if (env.term) |t| !termClips(t) else true;
}

/// detectReflow over the process environment (`TMUX`, GNU screen's `STY`,
/// xterm's `XTERM_VERSION`, `TERM`) and the startup probe's XTVERSION and DA2
/// answers, which name xterm and PuTTY where an SSH login dropped the rest.
/// Where the platform's console decides (Windows: conhost clips,
/// platform.terminal.console_reflows), neither is consulted.
pub fn reflowFromEnv() bool {
    if (platform_term.console_reflows) |reflows| return reflows;
    return reflowFor(TerminalEnv.fromProcess(), g_answers_name_clipping_terminal);
}

pub fn reflowFor(env: TerminalEnv, probe_clips: bool) bool {
    return detectReflow(env.insideTmux(), env.insideGnuScreen(), env.xterm or probe_clips, env.term);
}

// ============================================================================
// UTF-8 + CJK 显示宽度(从 loop.zig 抽出,共享)
// ============================================================================

/// 字符串在终端的显示列数(ASCII=1,CJK 全角=2,控制字符=0)。
/// 非法 UTF-8 字节按 1 列保底。
pub fn displayWidth(bytes: []const u8) usize {
    return displayWidthUpTo(bytes, bytes.len);
}

/// 计算 bytes[0..byte_pos] 的显示列数(loop.zig 行编辑用)。
pub fn displayWidthUpTo(bytes: []const u8, byte_pos: usize) usize {
    const end = @min(byte_pos, bytes.len);
    var cols: usize = 0;
    var i: usize = 0;
    while (i < end) {
        const b = bytes[i];
        if (b < 0x80) {
            // ASCII:控制字符(< 0x20 或 0x7F DEL)显示宽度 0,其它 1。
            if (b < 0x20 or b == 0x7F) {
                i += 1;
                continue;
            }
            cols += 1;
            i += 1;
            continue;
        }
        const cp_len: usize = if (b & 0b1110_0000 == 0b1100_0000) 2 else if (b & 0b1111_0000 == 0b1110_0000) 3 else if (b & 0b1111_1000 == 0b1111_0000) 4 else 1;
        if (i + cp_len > end) break;
        const cp = decodeCodepoint(bytes[i .. i + cp_len]) orelse {
            cols += 1;
            i += 1;
            continue;
        };
        cols += codepointDisplayWidth(cp);
        i += cp_len;
    }
    return cols;
}

fn decodeCodepoint(s: []const u8) ?u21 {
    return switch (s.len) {
        2 => @as(u21, s[0] & 0x1F) << 6 | @as(u21, s[1] & 0x3F),
        3 => @as(u21, s[0] & 0x0F) << 12 | @as(u21, s[1] & 0x3F) << 6 | @as(u21, s[2] & 0x3F),
        4 => @as(u21, s[0] & 0x07) << 18 | @as(u21, s[1] & 0x3F) << 12 | @as(u21, s[2] & 0x3F) << 6 | @as(u21, s[3] & 0x3F),
        else => null,
    };
}

pub fn codepointDisplayWidth(cp: u21) usize {
    if (cp < 0xA0) return if (cp < 0x20 or cp == 0x7F) 0 else 1;
    if (inRanges(&char_width.zero, cp)) return 0;
    if (inRanges(&char_width.wide, cp)) return 2;
    return 1;
}

fn inRanges(ranges: []const [2]u21, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid][0]) {
            hi = mid;
        } else if (cp > ranges[mid][1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "detectColor: NO_COLOR 强制关闭" {
    try testing.expectEqual(ColorCapability.none, detectColor(.{ .tty = true, .no_color = true, .term = "xterm-256color", .colorterm = "truecolor" }));
}

test "detectColor: 非 TTY → none" {
    try testing.expectEqual(ColorCapability.none, detectColor(.{ .tty = false, .term = "xterm-256color" }));
}

test "detectColor: FORCE_COLOR 优先" {
    try testing.expectEqual(ColorCapability.truecolor, detectColor(.{ .tty = false, .force_color = 3 }));
    try testing.expectEqual(ColorCapability.extended_256, detectColor(.{ .tty = false, .force_color = 2 }));
    try testing.expectEqual(ColorCapability.basic_16, detectColor(.{ .tty = false, .force_color = 1 }));
    try testing.expectEqual(ColorCapability.none, detectColor(.{ .tty = false, .force_color = 0 }));
}

test "detectColor: FORCE_COLOR 压过 NO_COLOR(no-color.org 优先级)" {
    // FORCE_COLOR=3 + NO_COLOR=1 → 仍 truecolor(FORCE_COLOR 更高,显式压过 NO_COLOR)。
    try testing.expectEqual(ColorCapability.truecolor, detectColor(.{ .tty = true, .no_color = true, .force_color = 3, .term = "xterm-256color" }));
    // FORCE_COLOR=0 + NO_COLOR=1 → none(两者都要关,一致)。
    try testing.expectEqual(ColorCapability.none, detectColor(.{ .tty = true, .no_color = true, .force_color = 0, .term = "xterm-256color" }));
}

test "insideScreen: STY, or a screen TERM outside tmux" {
    try testing.expect(insideScreen(true, false, "screen.xterm-256color"));
    try testing.expect(insideScreen(true, false, null));
    try testing.expect(insideScreen(true, true, "tmux-256color"));
    try testing.expect(insideScreen(false, false, "screen"));
    try testing.expect(insideScreen(false, false, "screen-256color"));
    try testing.expect(!insideScreen(false, true, "screen-256color"));
    try testing.expect(!insideScreen(false, false, "xterm-256color"));
    try testing.expect(!insideScreen(false, false, null));
}

fn envTable(comptime pairs: []const [2][]const u8) EnvLookup {
    return struct {
        fn lookup(name: [*:0]const u8) ?[]const u8 {
            for (pairs) |pair| {
                if (std.mem.eql(u8, pair[0], std.mem.span(name))) return pair[1];
            }
            return null;
        }
    }.lookup;
}

fn colorOn(comptime pairs: []const [2][]const u8, console: ?WindowsConsole) ColorCapability {
    return detectColor(ColorEnv.fromLookup(true, envTable(pairs), console));
}

fn conhost(build: ?u32) WindowsConsole {
    return .{ .vt = true, .build = build };
}

test "detectColor: inside GNU screen the inherited COLORTERM is dropped and the TERM screen set decides; FORCE_COLOR still wins" {
    const screen_256 = "screen.xterm-256color";
    const sty: [2][]const u8 = .{ "STY", "4242.pts-0.host" };
    const truecolor: [2][]const u8 = .{ "COLORTERM", "truecolor" };
    try testing.expectEqual(ColorCapability.extended_256, colorOn(&.{ .{ "TERM", screen_256 }, truecolor, sty }, null));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{ .{ "TERM", "screen" }, truecolor, sty }, null));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{ .{ "TERM", "screen" }, .{ "COLORTERM", "24bit" } }, null));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{ .{ "TERM", "screen" }, truecolor, sty, .{ "FORCE_COLOR", "3" } }, null));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{ .{ "TERM", screen_256 }, truecolor, sty, .{ "NO_COLOR", "1" } }, null));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{ .{ "TERM", "screen-256color" }, truecolor, .{ "TMUX", "/tmp/tmux-501/default,1,0" } }, null));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{ .{ "TERM", "xterm-256color" }, truecolor }, null));
}

test "detectColor: COLORTERM=truecolor" {
    try testing.expectEqual(ColorCapability.truecolor, detectColor(.{ .tty = true, .term = "xterm", .colorterm = "truecolor" }));
    try testing.expectEqual(ColorCapability.truecolor, detectColor(.{ .tty = true, .colorterm = "24bit" }));
}

test "detectColor: TERM 含 256color" {
    try testing.expectEqual(ColorCapability.extended_256, detectColor(.{ .tty = true, .term = "xterm-256color" }));
    try testing.expectEqual(ColorCapability.extended_256, detectColor(.{ .tty = true, .term = "screen-256color" }));
}

test "detectColor: TERM=dumb / 无 TERM → none" {
    try testing.expectEqual(ColorCapability.none, detectColor(.{ .tty = true, .term = "dumb" }));
    try testing.expectEqual(ColorCapability.none, detectColor(.{ .tty = true }));
}

test "detectColor: TERM=xterm → basic_16" {
    try testing.expectEqual(ColorCapability.basic_16, detectColor(.{ .tty = true, .term = "xterm" }));
    try testing.expectEqual(ColorCapability.basic_16, detectColor(.{ .tty = true, .term = "tmux-direct" }));
}

test "ColorEnv.fromLookup: empty NO_COLOR, FORCE_COLOR and WT_SESSION count as unset; a FORCE_COLOR that is not a number is level 1" {
    const empty = ColorEnv.fromLookup(true, envTable(&.{ .{ "NO_COLOR", "" }, .{ "FORCE_COLOR", "" }, .{ "WT_SESSION", "" } }), null);
    try testing.expect(!empty.no_color);
    try testing.expectEqual(@as(?u8, null), empty.force_color);
    try testing.expect(!empty.wt_session);
    const set = ColorEnv.fromLookup(true, envTable(&.{ .{ "NO_COLOR", "0" }, .{ "FORCE_COLOR", "true" }, .{ "WT_SESSION", "8f1c" }, .{ "ConEmuANSI", "ON" }, .{ "TERM_PROGRAM", "vscode" } }), conhost(19045));
    try testing.expect(set.no_color);
    try testing.expectEqual(@as(?u8, 1), set.force_color);
    try testing.expect(set.wt_session);
    try testing.expectEqualStrings("ON", set.conemu_ansi.?);
    try testing.expectEqualStrings("vscode", set.term_program.?);
    try testing.expectEqual(@as(?WindowsConsole, conhost(19045)), set.console);
    try testing.expectEqual(@as(?u8, 2), ColorEnv.fromLookup(true, envTable(&.{.{ "FORCE_COLOR", "2" }}), null).force_color);
}

test "detectColor: Windows Terminal and the VS Code terminal get truecolor whatever the build" {
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{.{ "WT_SESSION", "8f1c" }}, conhost(null)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{.{ "WT_SESSION", "8f1c" }}, conhost(14393)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{.{ "TERM_PROGRAM", "vscode" }}, conhost(14393)));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{.{ "TERM_PROGRAM", "mintty" }}, conhost(14393)));
}

test "detectColor: ConEmuANSI=ON gets 256 colors, below Windows Terminal and VS Code" {
    try testing.expectEqual(ColorCapability.extended_256, colorOn(&.{.{ "ConEmuANSI", "ON" }}, conhost(14393)));
    try testing.expectEqual(ColorCapability.extended_256, colorOn(&.{.{ "ConEmuANSI", "on" }}, conhost(22631)));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{.{ "ConEmuANSI", "OFF" }}, conhost(14393)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{.{ "ConEmuANSI", "OFF" }}, conhost(22631)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{ .{ "ConEmuANSI", "ON" }, .{ "WT_SESSION", "8f1c" } }, conhost(14393)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{ .{ "ConEmuANSI", "ON" }, .{ "TERM_PROGRAM", "vscode" } }, conhost(14393)));
}

test "detectColor: conhost with VT on gets truecolor from build 15063, 16 colors below it or when the build is unknown" {
    try testing.expectEqual(@as(u32, 15063), truecolor_conhost_build);
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{}, conhost(truecolor_conhost_build - 1)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{}, conhost(truecolor_conhost_build)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{}, conhost(truecolor_conhost_build + 1)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{}, conhost(22631)));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{}, conhost(14393)));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{}, conhost(null)));
}

test "detectColor: a Windows console with VT off gets no color whatever names it" {
    const legacy: WindowsConsole = .{ .vt = false, .build = 22631 };
    try testing.expectEqual(ColorCapability.none, colorOn(&.{}, legacy));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{.{ "WT_SESSION", "8f1c" }}, legacy));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{.{ "TERM_PROGRAM", "vscode" }}, legacy));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{.{ "ConEmuANSI", "ON" }}, legacy));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{ .{ "WT_SESSION", "8f1c" }, .{ "FORCE_COLOR", "1" } }, legacy));
}

test "detectColor: NO_COLOR, TERM=dumb and a non-tty turn color off on a Windows console; FORCE_COLOR and an explicit TERM or COLORTERM decide before it" {
    const recent = conhost(22631);
    try testing.expectEqual(ColorCapability.none, colorOn(&.{ .{ "WT_SESSION", "8f1c" }, .{ "NO_COLOR", "1" } }, recent));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{ .{ "TERM_PROGRAM", "vscode" }, .{ "NO_COLOR", "1" } }, recent));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{ .{ "ConEmuANSI", "ON" }, .{ "NO_COLOR", "1" } }, recent));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{.{ "NO_COLOR", "1" }}, recent));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{ .{ "WT_SESSION", "8f1c" }, .{ "TERM", "dumb" } }, recent));
    try testing.expectEqual(ColorCapability.none, colorOn(&.{.{ "TERM", "dumb" }}, recent));
    try testing.expectEqual(ColorCapability.none, detectColor(ColorEnv.fromLookup(false, envTable(&.{.{ "WT_SESSION", "8f1c" }}), recent)));
    try testing.expectEqual(ColorCapability.none, detectColor(ColorEnv.fromLookup(false, envTable(&.{}), recent)));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{ .{ "WT_SESSION", "8f1c" }, .{ "FORCE_COLOR", "1" } }, recent));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{ .{ "WT_SESSION", "8f1c" }, .{ "NO_COLOR", "1" }, .{ "FORCE_COLOR", "3" } }, recent));
    try testing.expectEqual(ColorCapability.extended_256, colorOn(&.{.{ "TERM", "xterm-256color" }}, recent));
    try testing.expectEqual(ColorCapability.basic_16, colorOn(&.{ .{ "TERM", "xterm" }, .{ "WT_SESSION", "8f1c" } }, recent));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{.{ "COLORTERM", "truecolor" }}, conhost(14393)));
    try testing.expectEqual(ColorCapability.truecolor, colorOn(&.{.{ "TERM", "cygwin" }}, recent));
}

test "detectColor: without a Windows console the Windows names decide nothing" {
    try testing.expectEqual(ColorCapability.none, colorOn(&.{ .{ "WT_SESSION", "8f1c" }, .{ "TERM_PROGRAM", "vscode" }, .{ "ConEmuANSI", "ON" } }, null));
}

test "detectReflow: xterm, GNU screen and the Linux console clip; tmux re-wraps inside them" {
    try testing.expect(detectReflow(false, false, false, "xterm-256color"));
    try testing.expect(detectReflow(false, false, false, null));
    try testing.expect(!detectReflow(false, false, true, "xterm-256color"));
    try testing.expect(!detectReflow(false, true, false, "screen-256color"));
    try testing.expect(!detectReflow(false, false, false, "linux"));
    // tmux running in xterm or in screen still re-wraps its own panes.
    try testing.expect(detectReflow(true, false, true, "tmux-256color"));
    try testing.expect(detectReflow(true, true, false, "screen-256color"));
}

test "detectReflow: st and PuTTY clip, rxvt-unicode and an unnamed terminal re-wrap" {
    for ([_][]const u8{ "st", "st-256color", "stterm-256color", "putty", "putty-256color" }) |t| try testing.expect(!detectReflow(false, false, false, t));
    for ([_][]const u8{ "rxvt-unicode-256color", "xterm-256color", "xterm-kitty", "xterm-ghostty", "wezterm", "stx" }) |t| try testing.expect(detectReflow(false, false, false, t));
    try testing.expect(detectReflow(true, false, false, "st-256color"));
}

test "answersNameClippingTerminal: xterm's XTVERSION and PuTTY's DA2" {
    try testing.expect(answersNameClippingTerminal("XTerm(390)", ""));
    try testing.expect(answersNameClippingTerminal("", "0;136;0"));
    try testing.expect(!answersNameClippingTerminal("tmux 3.5a", "84;0;0"));
    try testing.expect(!answersNameClippingTerminal("iTerm2 3.5.10", "0;95;0"));
    try testing.expect(!answersNameClippingTerminal("", "41;390;0"));
    try testing.expect(!answersNameClippingTerminal("", ""));
}

test "probedName: kitty names itself in its XTVERSION answer" {
    try testing.expectEqual(ProbedName.kitty, probedName("kitty(0.51.1)"));
    try testing.expectEqual(ProbedName.other, probedName("WezTerm 20240203-110809-5046fc22"));
    try testing.expectEqual(ProbedName.other, probedName("XTerm(390)"));
    try testing.expectEqual(ProbedName.other, probedName("tmux 3.5a"));
    try testing.expectEqual(ProbedName.unanswered, probedName(""));
}

test "reflowLowersCursorFor: kitty by its answer, else by its TERM or window id, never inside a multiplexer" {
    try testing.expect(reflowLowersCursorFor(.{ .term = "xterm-256color" }, .kitty));
    try testing.expect(reflowLowersCursorFor(.{ .term = "xterm-kitty" }, .unanswered));
    try testing.expect(reflowLowersCursorFor(.{ .term = "xterm-256color", .kitty_window = true }, .unanswered));
    try testing.expect(!reflowLowersCursorFor(.{ .term = "xterm-kitty" }, .other));
    try testing.expect(!reflowLowersCursorFor(.{ .term = "xterm-kitty", .kitty_window = true }, .other));
    try testing.expect(!reflowLowersCursorFor(.{ .term = "xterm-256color" }, .unanswered));
    try testing.expect(!reflowLowersCursorFor(.{}, .unanswered));
    try testing.expect(!reflowLowersCursorFor(.{ .term = "tmux-256color", .tmux = true, .kitty_window = true }, .kitty));
    try testing.expect(!reflowLowersCursorFor(.{ .term = "screen-256color", .kitty_window = true }, .unanswered));
    try testing.expect(!reflowLowersCursorFor(.{ .term = "xterm-kitty", .zellij = true }, .unanswered));
    try testing.expect(!reflowLowersCursorFor(.{ .term = "tmux-256color", .kitty_window = true }, .unanswered));
}

test "reflowFromEnv: the platform's console answer wins over the environment" {
    const reflows = platform_term.console_reflows orelse return error.SkipZigTest;
    // Windows: no TMUX, STY, XTERM_VERSION or TERM=linux is set by a console,
    // so detectReflow alone would answer true.
    try testing.expectEqual(reflows, reflowFromEnv());
    try testing.expect(!reflows);
}

test "displayWidth: ASCII" {
    try testing.expectEqual(@as(usize, 5), displayWidth("hello"));
    try testing.expectEqual(@as(usize, 0), displayWidth(""));
}

test "displayWidth: CJK 全角 = 2" {
    // "你好" = 2 个汉字 = 4 列
    try testing.expectEqual(@as(usize, 4), displayWidth("你好"));
    // 混合:ASCII + 汉字
    try testing.expectEqual(@as(usize, 7), displayWidth("hi 你好"));
}

test "displayWidth: emoji = 2" {
    // ✻ U+273B 不在 CJK / 标记的 emoji 区段(0x1F300..) → 1 列
    try testing.expectEqual(@as(usize, 1), displayWidth("✻"));
    // 真 emoji 在 0x1F300..0x1FAFF → 2 列
    try testing.expectEqual(@as(usize, 2), displayWidth("🎯"));
}

test "displayWidth: 控制字符 = 0" {
    try testing.expectEqual(@as(usize, 0), displayWidth("\x01\x02"));
    try testing.expectEqual(@as(usize, 5), displayWidth("\x01hello"));
}

test "displayWidth: wide emoji outside the U+1F300 block take two columns" {
    for ([_][]const u8{ "✅", "❌", "⭐", "⚡", "⌛", "⏳", "☕", "✨" }) |emoji| try testing.expectEqual(@as(usize, 2), displayWidth(emoji));
}

test "displayWidth: combining marks take no column, joiners and zero width spaces one as Terminal.app draws them" {
    try testing.expectEqual(@as(usize, 1), displayWidth("e\u{301}"));
    try testing.expectEqual(@as(usize, 1), displayWidth("\u{200B}"));
    try testing.expectEqual(@as(usize, 5), displayWidth("\u{1F468}\u{200D}\u{1F4BB}"));
    try testing.expectEqual(@as(usize, 8), displayWidth("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"));
}

test "displayWidth: emoji presentation, flags and decomposed Hangul count at least what a terminal draws" {
    try testing.expectEqual(@as(usize, 2), displayWidth("\u{26A0}\u{FE0F}"));
    try testing.expectEqual(@as(usize, 2), displayWidth("1\u{FE0F}\u{20E3}"));
    try testing.expectEqual(@as(usize, 4), displayWidth("\u{1F1E8}\u{1F1F3}"));
    try testing.expectEqual(@as(usize, 4), displayWidth("\u{1112}\u{1161}\u{11AB}"));
    try testing.expectEqual(@as(usize, 1), displayWidth("\u{1F321}"));
}
