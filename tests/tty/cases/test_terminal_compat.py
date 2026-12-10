"""终端兼容性:Kitty 协议按 TERM_PROGRAM 分流 + Apple Terminal backslash 换行。

背景:cc-zig 曾无条件发 Kitty 协议(\x1b[>1u),Apple Terminal 不支持 → honor 后发回
乱码/键失常。改成按终端 gate(对齐真 cc terminal.ts:167):认得出的直接发,deny-list
(Apple Terminal 等)不发,认不出的启动时探测(test_keyboard_probe.py)。这些 case 验
cc-zig **发什么字节**(pty 能测);真终端如何响应需用户真机抓。

每个 case 先等空输入框画出(READY)再发键、再收尾断言,不靠固定的启动 sleep:首个输入框出现
之前敲的键整段作为一次粘贴进第一个输入框(input.collectStartupInput,测在 test_startup_splash /
test_keyboard_probe),换行是文本、Enter 不提交、Ctrl+R/Esc 被丢掉,测的就不是输入框里的按键了。
macos-26 runner 上首个输入框实测晚到过 2.2 s(启动后 0.8 + 0.8 s 就开始打字)。
"""
import os
import re
import sys

from tty_driver import READY, case_tmpdir, run, wait_for
from asserts import TTYAssert
from screen import Screen

try:
    from e2e_helpers import SkipTest
except Exception:  # noqa: BLE001
    class SkipTest(Exception):
        pass


def _skip_if_conpty():
    """Windows/ConPTY 重合成输出流:应用发出的私有模式(?2004h、kitty >1u/=4;2m)被
    conhost 消费不透传,此层观测不到"发了什么字节"——这些断言是 POSIX-pty 专属。
    (Windows 上 paste/键协议功能本身由 console 模式 + VT input 提供,另有用例覆盖。)"""
    if sys.platform == "win32":
        raise SkipTest("ConPTY 不透传应用私有模式序列,字节级断言仅 POSIX-pty 可测")


def test_apple_terminal_no_kitty(bin_path):
    _skip_if_conpty()
    # Apple Terminal:不发 Kitty 协议(\x1b[>1u / >4;2m),但 bracketed paste 仍发。
    raw = run(bin_path, [READY], env={"TERM_PROGRAM": "Apple_Terminal", "TERM": "xterm-256color"})
    assert b"\x1b[>1u" not in raw, "Apple Terminal 不应发 Kitty enable \\x1b[>1u"
    assert b"\x1b[>4;2m" not in raw, "Apple Terminal 不应发 modifyOtherKeys level 2"
    assert b"\x1b[?2004h" in raw, "bracketed paste 应始终发(兼容性好)"


def test_warp_sends_kitty(bin_path):
    _skip_if_conpty()
    # Warp(白名单):发 Kitty enable —— 实测其默认未开,需 cc-zig 主动发才能 Shift+Enter 换行。
    raw = run(bin_path, [READY], env={"TERM_PROGRAM": "WarpTerminal", "TERM": "xterm-256color"})
    assert b"\x1b[>1u" in raw, "Warp 应发 Kitty enable \\x1b[>1u"


def test_iterm_sends_kitty(bin_path):
    _skip_if_conpty()
    raw = run(bin_path, [READY], env={"TERM_PROGRAM": "iTerm.app", "TERM": "xterm-256color"})
    assert b"\x1b[>1u" in raw, "iTerm 应发 Kitty enable"


def test_sigstop_sigcont_reapplies_terminal_modes(bin_path):
    _skip_if_conpty()
    # A stopped foreground process can come back with shell-modified termios
    # and private-mode flags.  The SIGCONT path must re-emit the full intended
    # state, including Kitty/modifyOtherKeys and bracketed paste.
    raw = run(
        bin_path,
        [READY, "signal:stopcont", "sleep:0.8"],
        env={"TERM_PROGRAM": "WarpTerminal", "TERM": "xterm-256color"},
    )
    assert raw.count(b"\x1b[>1u") >= 2, "SIGCONT should re-enable Kitty keyboard"
    assert raw.count(b"\x1b[>4;2m") >= 2, "SIGCONT should re-enable modifyOtherKeys"
    assert raw.count(b"\x1b[?2004h") >= 2, "SIGCONT should re-enable bracketed paste"


def test_no_keyboard_enhancement_env_sends_no_protocol_sequence_through_stop_and_exit(bin_path):
    _skip_if_conpty()
    raw = run(
        bin_path,
        [READY, "signal:stopcont", "sleep:0.8", "key:ctrl_c", "key:ctrl_c", "strictsleep:1.0"],
        env={"TERM_PROGRAM": "WarpTerminal", "TERM": "xterm-kitty", "METACODES_NO_KEYBOARD_ENHANCEMENT": "1"},
    )
    for sequence in (b"\x1b[<u", b"\x1b[>1u", b"\x1b[>4;2m", b"\x1b[>4m", b"\x1b[?u"):
        assert sequence not in raw, f"METACODES_NO_KEYBOARD_ENHANCEMENT still sent {sequence!r}"
    assert raw.count(b"\x1b[?2004h") >= 2, "SIGCONT should still re-enable bracketed paste"
    assert b"\x1b[?2004l" in raw, "leaving should still turn bracketed paste off"


def test_sigcont_restores_raw_input_after_shell_cooked_the_tty(bin_path):
    _skip_if_conpty()
    # While stopped, the tty goes back to canonical mode (no echo). Without the
    # SIGCONT reconciliation the typed bytes wait in the line discipline for a
    # newline and the input box stays empty.
    raw = run(
        bin_path,
        [READY, "signal:stopcont:cooked", "sleep:0.5", "type:ab", "sleep:0.6"],
    )
    a = TTYAssert(raw)
    a.assert_input_echo("ab")
    a.assert_box_at_bottom()


def test_apple_terminal_backslash_newline_no_exit(bin_path):
    # Apple Terminal 无 Kitty 协议,Shift+Enter 发裸 \r 无法区分 → 换行靠 backslash+return:
    # 行尾 \ + 回车 → 删 \ 插 \n,留在输入框(不提交、不退出)。用 raw:\x0d 发裸回车。
    raw = run(
        bin_path,
        [READY, "type:abc\\", "raw:\\x0d", "sleep:0.3"],
        env={"TERM_PROGRAM": "Apple_Terminal", "TERM": "xterm-256color"},
    )
    assert b"Goodbye" not in raw, "backslash 续行不应退出程序"
    a = TTYAssert(raw)
    a.assert_box_height(2)  # 换行后输入框两行(abc + 空续行)
    a.assert_input_echo("abc")  # 第一行恰是 abc:\ 已删(只"含 abc"的话 abc\ 也算过)


def test_esc_cr_inserts_a_newline(bin_path):
    # /terminal-setup (#386) makes Apple Terminal's Shift+Return and VS Code's shift+enter send
    # ESC CR (Meta+Return): a newline that stays in the input box, where a bare CR submits.
    raw = run(
        bin_path,
        [READY, "type:abc", "raw:\\x1b\\x0d", "type:def", "sleep:0.4"],
        env={"TERM_PROGRAM": "Apple_Terminal", "TERM": "xterm-256color"},
    )
    assert b"Goodbye" not in raw, "ESC CR must not submit or exit"
    a = TTYAssert(raw)
    a.assert_box_height(2)
    top = a.box_top_row()
    a.assert_line_contains(top + 1, "abc")
    a.assert_line_contains(top + 2, "def")


# A person's Esc, then Enter, inside the ESC wait (200 ms) but in two writes: two keys.
# Only an ESC CR that arrives in one write (a terminal's Meta+Return) is a newline.
SEPARATE_ESC_ENTER = ["raw:\\x1b", "strictsleep:0.06", "raw:\\x0d"]
APPLE = {"TERM_PROGRAM": "Apple_Terminal", "TERM": "xterm-256color"}


def _screen_text(raw):
    sc = Screen(24, 80)
    sc.feed(raw)
    return "\n".join(sc.line_text(r) for r in range(sc.rows))


def test_esc_then_enter_pressed_apart_still_submits(bin_path):
    raw = run(bin_path, [READY, "type:abc"] + SEPARATE_ESC_ENTER + ["sleep:0.8"],
              env=APPLE, per_key_drain=0.02)
    a = TTYAssert(raw)
    a.assert_box_present()
    a.assert_input_echo("")  # submitted: the box is empty again
    assert "abc" in _screen_text(raw), "the submitted prompt should be echoed above the box"


def _reverse_search_hel(bin_path, keys):
    # A history with "hello" (seeded, so no turn runs), Ctrl+R, "hel", then `keys`.
    state = case_tmpdir("cc-tty-revsearch-")
    with open(os.path.join(state, "history"), "w", encoding="utf-8") as f:
        f.write('"hello"\n')
    events = [READY, "key:ctrl_r", "wait:(reverse-search)`hel:3", "type:hel", "wait:hello:3", "sleep:0.3"]
    raw = run(bin_path, events + keys + ["sleep:0.8"], env=APPLE, per_key_drain=0.02,
              extra_args=["--state-dir", state])
    assert b"(reverse-search)`hel': hello" in raw, "reverse search did not find the seeded history entry"
    return raw


def test_reverse_search_esc_then_enter_apart_cancels(bin_path):
    raw = _reverse_search_hel(bin_path, SEPARATE_ESC_ENTER)
    # Esc cancelled the search: the prompt keeps its empty input. Accepting would
    # have put "hello" in the box.
    TTYAssert(raw).assert_input_echo("")


def test_reverse_search_esc_cr_in_one_write_accepts(bin_path):
    # The terminal's Shift+Enter binding (ESC CR in one write) is Shift+Enter, which
    # reverse search takes as Enter: the match goes into the box.
    raw = _reverse_search_hel(bin_path, ["raw:\\x1b\\x0d"])
    TTYAssert(raw).assert_input_echo("hello")


def test_paste_keeps_esc_cr_as_a_line_break(bin_path):
    raw = run(bin_path, [READY, "raw:\\x1b[200~a\\x1b\\x0db\\x1b[201~", "sleep:0.5"], env=APPLE)
    a = TTYAssert(raw)
    a.assert_box_height(2)
    top = a.box_top_row()
    a.assert_line_contains(top + 1, "a")
    a.assert_line_contains(top + 2, "b")


def _multiline_footer(bin_path, term_program):
    # 组多行(backslash 续行)后抓 footer 文案。Apple 用裸回车续行,Kitty 终端用 shift_enter。
    if term_program == "Apple_Terminal":
        events = [READY, "type:a\\", "raw:\\x0d", "type:b", "sleep:0.3"]
    else:
        events = [READY, "type:a", "key:shift_enter", "type:b", "sleep:0.3"]
    raw = run(bin_path, events, env={"TERM_PROGRAM": term_program, "TERM": "xterm-256color", "TMUX": None})
    sc = Screen(24, 80)
    sc.feed(raw)
    return "\n".join(sc.line_text(r) for r in range(sc.rows))


def test_newline_hint_per_terminal(bin_path):
    # 多行编辑时 footer 显当前终端的换行方式(对齐真 cc getNewlineInstructions,按 cc-zig 能力)。
    # Windows 上这正是只发 VT 字节的终端经 ConPTY:字原样到,单独的 CR 被做成记录,
    # 没有一条记录打出过字 → 分不出 Shift+Enter,照旧显 backslash。
    apple = _multiline_footer(bin_path, "Apple_Terminal")
    assert "\\ + " in apple and "for newline" in apple, \
        f"Apple Terminal 应显 backslash 换行提示,实际 footer 区:{apple!r}"
    assert "shift + " not in apple, "Apple Terminal 不应显 shift+⏎(它区分不了,会误导)"

    warp = _multiline_footer(bin_path, "WarpTerminal")
    assert "shift + " in warp and "for newline" in warp, \
        f"Warp(白名单)应显 shift+⏎ 换行提示,实际:{warp!r}"


CTRL_J_HINT = "ctrl + j for newline"
SHIFT_HINT = "shift + \u23ce for newline"
BACKSLASH_HINT = "\\ + \u23ce for newline"
SHIFT_ENTER_BINDING = (
    '[{"key": "shift+enter", "command": "workbench.action.terminal.sendSequence", '
    '"args": {"text": "\\u001b\\r"}, "when": "terminalFocus"}]'
)


def _footer_from_settings(bin_path, env, before_draft=()):
    events = [READY, *before_draft, "type:a\\", "raw:\\x0d", "type:b", "sleep:0.3"]
    unset = ("TMUX", "STY", "ZELLIJ", "LC_TERMINAL", "KITTY_WINDOW_ID", "XTERM_VERSION", "TERM_PROGRAM_VERSION",
             "VSCODE_PORTABLE", "VSCODE_GIT_ASKPASS_MAIN", "CURSOR_TRACE_ID", "__CFBundleIdentifier", "CODESPACES",
             "REMOTE_CONTAINERS", "WSL_DISTRO_NAME", "METACODES_HOME", "METACODES_NO_PROBE")
    raw = run(bin_path, events, env={**dict.fromkeys(unset), "TERM": "xterm-256color", **env})
    TTYAssert(raw).assert_box_height(2)
    sc = Screen(24, 80)
    sc.feed(raw)
    return "\n".join(sc.line_text(r) for r in range(sc.rows))


def test_newline_hint_is_ctrl_j_where_shift_enter_is_not_set_up(bin_path):
    if sys.platform == "win32":
        raise SkipTest("on a Windows console the hint comes from its key records")
    for term_program in ("Apple_Terminal", "Hyper"):
        footer = _footer_from_settings(bin_path, {"TERM_PROGRAM": term_program})
        assert CTRL_J_HINT in footer, f"{term_program}: the footer should name ctrl + j, got {footer!r}"
    tmux = _footer_from_settings(bin_path, {"TERM_PROGRAM": "WarpTerminal", "TMUX": "/tmp/tmux-0/default,1,0"})
    assert CTRL_J_HINT in tmux, f"inside tmux the footer should name ctrl + j, got {tmux!r}"
    quiet = _footer_from_settings(bin_path, {"TERM_PROGRAM": "Hyper", "METACODES_NO_PROBE": "1"})
    assert BACKSLASH_HINT in quiet, f"with METACODES_NO_PROBE nothing is looked up: \\ + enter, got {quiet!r}"


def test_newline_hint_follows_a_vscode_shift_enter_binding(bin_path):
    if sys.platform == "win32":
        raise SkipTest("on a Windows console the hint comes from its key records")
    data = case_tmpdir("cc-tty-vscode-data-")
    user = os.path.join(data, "Code", "User")
    os.makedirs(user)
    env = {"TERM_PROGRAM": "vscode", "VSCODE_APPDATA": data, "PATH": "/usr/bin:/bin"}
    unbound = _footer_from_settings(bin_path, env)
    fallback = CTRL_J_HINT if sys.platform == "darwin" else BACKSLASH_HINT
    assert fallback in unbound, f"VS Code without the binding should show {fallback!r}, got {unbound!r}"
    with open(os.path.join(user, "keybindings.json"), "w", encoding="utf-8") as f:
        f.write(SHIFT_ENTER_BINDING)
    bound = _footer_from_settings(bin_path, env)
    assert SHIFT_HINT in bound, f"VS Code with the binding should show shift + enter, got {bound!r}"


def test_terminal_setup_in_vscode_turns_the_newline_hint_to_shift_enter_at_once(bin_path):
    if sys.platform == "win32":
        raise SkipTest("on a Windows console the hint comes from its key records")
    data = case_tmpdir("cc-tty-vscode-data-")
    user = os.path.join(data, "Code", "User")
    os.makedirs(user)
    env = {"TERM_PROGRAM": "vscode", "VSCODE_APPDATA": data, "PATH": "/usr/bin:/bin",
           "HOME": case_tmpdir("cc-tty-vscode-home-")}
    set_up = ["type:/terminal-setup", "key:enter", wait_for("Undo: /terminal-setup restore", 15)]
    footer = _footer_from_settings(bin_path, env, before_draft=set_up)
    assert SHIFT_HINT in footer, f"after /terminal-setup the footer should show shift + enter, got {footer!r}"
    with open(os.path.join(user, "keybindings.json"), encoding="utf-8") as f:
        assert "workbench.action.terminal.sendSequence" in f.read()
    undo = ["type:/terminal-setup restore", "key:enter", wait_for("removed.", 15)]
    footer = _footer_from_settings(bin_path, env, before_draft=undo)
    fallback = CTRL_J_HINT if sys.platform == "darwin" else BACKSLASH_HINT
    assert fallback in footer, f"after /terminal-setup restore the footer should show {fallback!r}, got {footer!r}"


def _win32_records(*records):
    """win32-input-mode 键记录 `CSI Vk;Sc;Uc;Kd;Cs;Rc _`,写成 raw: 事件。"""
    return "raw:" + "".join(f"\\x1b[{r}_" for r in records)


def test_windows_console_shift_enter_record_is_a_newline(bin_path):
    """Windows 控制台:Shift+Enter 是带 SHIFT_PRESSED 的 Enter 记录 → 换行;不带修饰的 Enter
    记录照旧提交。伪控制台收得下宿主侧写的键记录(Windows Terminal 就这么发),走一遍
    ConPTY → win32-input-mode → 读控制台时还原 → KeyParser,不是 key:shift_enter 的 CSI-u 捷径。
    字也按记录敲(Windows Terminal 就这么送):有记录打出过字,footer 才说 shift+⏎。"""
    if sys.platform != "win32":
        raise SkipTest("win32-input-mode 只在 Windows 控制台上开")
    a_key = _win32_records("65;30;97;1;32;1", "65;30;97;0;32;1")
    b_key = _win32_records("66;48;98;1;32;1", "66;48;98;0;32;1")
    shift_enter = _win32_records("16;42;0;1;16;1", "13;28;13;1;16;1", "13;28;13;0;16;1", "16;42;0;0;0;1")
    raw = run(bin_path, [READY, a_key, a_key, shift_enter, b_key, b_key, "sleep:0.6"])
    a = TTYAssert(raw)
    a.assert_box_height(2)
    top = a.box_top_row()
    a.assert_line_contains(top + 1, "aa")
    a.assert_line_contains(top + 2, "bb")
    a.assert_line_contains(a.footer_row(), "shift + ")

    enter = _win32_records("13;28;13;1;0;1", "13;28;13;0;0;1")
    raw = run(bin_path, [READY, "type:aa", enter, wait_for("esc to interrupt", 15)])
    a = TTYAssert(raw)
    a.assert_input_echo("")
    sc = Screen(24, 80)
    sc.feed(raw)
    assert sc.find_last_row("❯ aa") is not None, "Enter 记录应提交,❯ aa 进对话区"


def test_windows_console_ctrl_j_record_is_a_newline(bin_path):
    if sys.platform != "win32":
        raise SkipTest("win32-input-mode 只在 Windows 控制台上开")
    a_key = _win32_records("65;30;97;1;32;1", "65;30;97;0;32;1")
    b_key = _win32_records("66;48;98;1;32;1", "66;48;98;0;32;1")
    ctrl_j = _win32_records("17;29;0;1;8;1", "74;36;10;1;8;1", "74;36;10;0;8;1", "17;29;0;0;0;1")
    raw = run(bin_path, [READY, a_key, a_key, ctrl_j, b_key, b_key, "sleep:0.6"])
    a = TTYAssert(raw)
    a.assert_box_height(2)
    top = a.box_top_row()
    a.assert_line_contains(top + 1, "aa")
    a.assert_line_contains(top + 2, "bb")


def test_colorless_conpty_keeps_unicode_frame(bin_path):
    """A terminal without color must keep the Unicode TUI glyphs."""
    raw = run(
        bin_path,
        [READY],
        env={"FORCE_COLOR": None, "TERM": None, "COLORTERM": None, "NO_COLOR": "1"},
    )
    assert "╭".encode("utf-8") in raw, "no-color TTY must keep the banner's rounded top corner"
    assert "╰".encode("utf-8") in raw, "no-color TTY must keep the banner's rounded bottom corner"
    a = TTYAssert(raw)
    if a.box_top_row() is None or a.box_bottom_row() is None:
        a._fail("no-color TTY must draw the input box with full-width ─ rules")
    assert b"+-" not in raw, "ASCII box is reserved for explicit /theme mono"


COLOR_SGR = re.compile(rb"\x1b\[([0-9;]*)m")


def _color_sgrs(raw):
    found = []
    for match in COLOR_SGR.finditer(raw):
        params = [int(p) for p in match.group(1).split(b";") if p]
        if any(30 <= n <= 38 or 90 <= n <= 97 for n in params):
            found.append(params)
    return found


def test_a_windows_console_without_term_gets_color(bin_path):
    if sys.platform != "win32":
        raise SkipTest("only a Windows console decides its color without TERM")
    raw = run(
        bin_path,
        [READY],
        env={"FORCE_COLOR": None, "TERM": None, "COLORTERM": None, "NO_COLOR": None},
    )
    assert _color_sgrs(raw), "a Windows console with VT output must get color without TERM or COLORTERM"


MODE_PAIRS = {
    "Kitty keyboard": (b"\x1b[>1u", b"\x1b[<u"),
    "modifyOtherKeys": (b"\x1b[>4;2m", b"\x1b[>4m"),
    "bracketed paste": (b"\x1b[?2004h", b"\x1b[?2004l"),
    "mouse reporting": (b"\x1b[?1002h", b"\x1b[?1002l"),
}
WARP = {"TERM_PROGRAM": "WarpTerminal", "TERM": "xterm-256color"}


def _left_on(raw):
    return [name for name, (on, off) in MODE_PAIRS.items() if raw.rfind(on) > raw.rfind(off)]


def _mouse_on(env):
    home = case_tmpdir("cc-tty-mouse-home-")
    os.makedirs(os.path.join(home, ".metacodes"), exist_ok=True)
    with open(os.path.join(home, ".metacodes", "config.json"), "w") as f:
        f.write('{"mouse": true}')
    return {**env, "HOME": home, "METACODES_HOME": None, "METACODES_NO_MOUSE": None}


def test_gnu_screen_gets_no_kitty_or_mouse_and_x10_mouse_reports_type_nothing(bin_path):
    _skip_if_conpty()
    raw = run(bin_path, [READY, "type:ab", "raw:\\x1b[M *,\\x1b[M@4,\\x1b[M#4,", "type:c", "sleep:0.5"],
              env=_mouse_on({"STY": "4242.pts-1.host", "TERM": "screen-256color", "TERM_PROGRAM": "ghostty",
                             "TMUX": None, "ZELLIJ": None}))
    for sequence in (b"\x1b[>1u", b"\x1b[>4;2m", b"\x1b[?1002", b"\x1b[?1006"):
        assert sequence not in raw, f"inside GNU screen {sequence!r} should not be sent"
    TTYAssert(raw).assert_input_echo("abc")


def test_a_fatal_signal_turns_the_terminal_modes_off_before_the_process_dies(bin_path):
    _skip_if_conpty()
    for name in ("QUIT", "ABRT", "ALRM", "SEGV"):
        raw = run(bin_path, [READY, f"signal:{name}", "sleep:0.8"], env=_mouse_on(WARP))
        assert b"\x1b[>1u" in raw and b"\x1b[?2004h" in raw and b"\x1b[?1002h" in raw, \
            f"SIG{name}: the modes were never turned on"
        left = _left_on(raw)
        assert not left, f"SIG{name} left {left} on for the shell"


def test_sigtstp_turns_the_modes_off_and_sigcont_turns_them_on_again(bin_path):
    _skip_if_conpty()
    raw = run(bin_path, [READY, "signal:TSTP", "sleep:0.5", "signal:CONT", "sleep:0.8"], env=WARP)
    first_on = raw.find(b"\x1b[?2004h")
    off = raw.find(b"\x1b[?2004l", first_on + 1)
    assert first_on >= 0 and off > first_on, "SIGTSTP should turn bracketed paste off before stopping"
    assert raw.find(b"\x1b[<u", first_on) > first_on, "SIGTSTP should pop the Kitty keyboard flags"
    assert raw.find(b"\x1b[>1u", off) > off and raw.find(b"\x1b[?2004h", off) > off, \
        "after SIGCONT the modes should be on again"
