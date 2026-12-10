import json
import os
import shutil
import subprocess
import sys

from screen import Screen
from tty_driver import READY, _build_env, case_tmpdir, run, submit, wait_for

try:
    from e2e_helpers import SkipTest
except Exception:  # noqa: BLE001
    class SkipTest(Exception):
        pass

IS_WINDOWS = sys.platform == "win32"
QUESTION = "Shift+Enter does not insert a newline in Cursor yet."
CHOICE = "Choice [1]:"
DONE = "Done. Shift+Enter inserts a newline in this terminal now."
ASKED_WORDS = ("Shift+Enter does not insert", "metacodes can add", "ndo with:", "Set it up", "Not now",
               "Don't ask again", "Choice [", "Done.", "not asking again")
SHIFT_HINT = "shift + ⏎ for newline"
UNBOUND_HINT = "ctrl + j for newline" if sys.platform == "darwin" else "\\ + ⏎ for newline"
HOST = "vscode:cursor"
UNSET = ("TMUX", "STY", "ZELLIJ", "LC_TERMINAL", "KITTY_WINDOW_ID", "XTERM_VERSION", "TERM_PROGRAM_VERSION",
         "VSCODE_PORTABLE", "VSCODE_GIT_ASKPASS_MAIN", "__CFBundleIdentifier", "CODESPACES", "REMOTE_CONTAINERS",
         "WSL_DISTRO_NAME", "SSH_CONNECTION", "SSH_TTY", "METACODES_NO_PROBE", "METACODES_NO_TERMINAL_SETUP_OFFER",
         "METACODES_TUI")
DRAFT = ["type:a\\", "raw:\\x0d", "type:b", "sleep:0.3"]
DEAD_PORT = "http://127.0.0.1:1/v1/messages"
PLACEHOLDER = 'Try "fix typecheck errors"'
SIZE = (50, 160)
EXITED = "strictsleep:30"
TAKEN = '[{"key": "shift+enter", "command": "other", "when": "terminalFocus"}]'


class Cursor:
    def __init__(self):
        self.home = case_tmpdir("cc-tty-offer-home-")
        self.data = case_tmpdir("cc-tty-offer-data-")
        self.cwd = case_tmpdir("cc-tty-offer-cwd-")
        self.state = os.path.join(self.home, "state")
        self.keybindings = os.path.join(self.data, "Cursor", "User", "keybindings.json")
        self.offer = os.path.join(self.state, "terminal-setup", "offer.json")
        os.makedirs(os.path.dirname(self.keybindings))

    def env(self, extra=None):
        env = {**dict.fromkeys(UNSET), "TERM_PROGRAM": "vscode", "CURSOR_TRACE_ID": "tty", "VSCODE_APPDATA": self.data,
               "HOME": self.home, "METACODES_HOME": self.state, "METACODES_NO_UPDATE_CHECK": "1"}
        if not IS_WINDOWS:
            env["TERM"] = "xterm-256color"
        env.update(extra or {})
        return env

    def start(self, bin_path, events, extra=None):
        return run(bin_path, events, term_size=SIZE, env=self.env(extra), cwd=self.cwd)

    def start_without_interface(self, bin_path, events, extra=None):
        return run(bin_path, events, term_size=SIZE, env=self.env(extra), cwd=self.cwd, await_first_frame=False)

    def at_the_question(self, bin_path, events, extra=None):
        return self.start_without_interface(bin_path, [wait_for(CHOICE), *events], extra)

    def command(self, bin_path, args, extra=None):
        return run(bin_path, [EXITED], term_size=SIZE, env=self.env(extra), cwd=self.cwd, permission=None,
                   base_url=None, extra_args=args, await_first_frame=False)

    def piped(self, bin_path, args, extra=None, typed=b""):
        full_env, ephemeral_home = _build_env(DEAD_PORT, self.env(extra))
        if ephemeral_home:
            shutil.rmtree(ephemeral_home, ignore_errors=True)
        done = subprocess.run([os.path.abspath(bin_path), *args], input=typed, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=full_env, cwd=self.cwd, timeout=120, check=False)
        return done.stdout + done.stderr

    def answer(self):
        if not os.path.exists(self.offer):
            return None
        with open(self.offer, encoding="utf-8") as f:
            return json.load(f)["hosts"].get(HOST)

    def bound(self):
        if not os.path.exists(self.keybindings):
            return False
        with open(self.keybindings, encoding="utf-8") as f:
            return "workbench.action.terminal.sendSequence" in f.read()

    def untouched(self):
        return not os.path.exists(os.path.join(self.state, "terminal-setup")) and not os.path.exists(self.keybindings)


def _screen(raw):
    sc = Screen(*SIZE)
    sc.feed(raw)
    return "\n".join(sc.line_text(r) for r in range(sc.rows))


def _text(raw):
    return raw.decode("utf-8", "replace")


def _assert_not_asked(raw, what):
    said = _text(raw)
    for words in ASKED_WORDS:
        assert words not in said, f"{what}: the output holds {words!r}:\n{_screen(raw)}"


def _assert_asked_then_set_up(cursor, raw):
    screen = _screen(raw)
    assert QUESTION in screen, f"the question should be asked before the interface starts:\n{screen}"
    assert DONE in screen, f"the answer should be confirmed in one line:\n{screen}"
    assert screen.index(QUESTION) < screen.index(DONE) < screen.index("metacodes v"), screen
    assert cursor.bound(), "keybindings.json on disk should hold the Shift+Enter binding"
    answer = cursor.answer()
    assert answer and answer["answer"] == "yes" and answer["asked"] == 1, f"offer.json should record yes: {answer!r}"
    assert SHIFT_HINT in screen, f"the interface that follows should name shift + enter:\n{screen}"
    assert "❯ a" in screen, f"the draft should start on the prompt's first line, nothing left over from the answer:\n{screen}"


def _assert_quiet_start(cursor, bin_path, what):
    raw = cursor.start(bin_path, [READY])
    _assert_not_asked(raw, what)
    assert PLACEHOLDER in _screen(raw), f"{what}: the interface should start:\n{_screen(raw)}"


def test_answer_1_adds_the_binding_records_yes_and_is_not_asked_again(bin_path):
    cursor = Cursor()
    raw = cursor.at_the_question(bin_path, ["raw:1\\x0d", READY, *DRAFT])
    _assert_asked_then_set_up(cursor, raw)
    _assert_quiet_start(cursor, bin_path, "the second start")
    assert cursor.answer()["asked"] == 1


def test_a_bare_enter_is_answer_1(bin_path):
    cursor = Cursor()
    raw = cursor.at_the_question(bin_path, ["raw:\\x0d", READY, *DRAFT])
    _assert_asked_then_set_up(cursor, raw)
    _assert_quiet_start(cursor, bin_path, "the second start")


def test_answer_3_changes_nothing_records_never_and_is_not_asked_again(bin_path):
    cursor = Cursor()
    raw = cursor.at_the_question(bin_path, ["raw:3\\x0d", READY, *DRAFT])
    screen = _screen(raw)
    assert QUESTION in screen and "not asking again" in screen, screen
    assert "❯ a" in screen, f"the draft should start on the prompt's first line:\n{screen}"
    assert UNBOUND_HINT in screen and SHIFT_HINT not in screen, f"without the binding the footer names {UNBOUND_HINT!r}:\n{screen}"
    assert not os.path.exists(cursor.keybindings), "answer 3 must not create keybindings.json"
    answer = cursor.answer()
    assert answer and answer["answer"] == "never" and answer["asked"] == 1, f"offer.json should record never: {answer!r}"
    _assert_quiet_start(cursor, bin_path, "the second start")
    assert not os.path.exists(cursor.keybindings)


def test_answer_2_is_asked_once_more_and_then_no_more(bin_path):
    cursor = Cursor()
    for asked in (1, 2):
        raw = cursor.at_the_question(bin_path, ["raw:2\\x0d", READY])
        screen = _screen(raw)
        assert QUESTION in screen, f"start {asked} should ask:\n{screen}"
        assert PLACEHOLDER in screen, f"start {asked}: the prompt should be empty after the answer:\n{screen}"
        assert "Done." not in screen and "not asking again" not in screen, screen
        answer = cursor.answer()
        assert answer and answer["answer"] == "later" and answer["asked"] == asked, f"start {asked}: {answer!r}"
        assert not os.path.exists(cursor.keybindings)
    _assert_quiet_start(cursor, bin_path, "the third start")
    assert cursor.answer()["asked"] == 2


def test_closing_the_terminal_at_the_question_counts_as_not_now(bin_path):
    cursor = Cursor()
    raw = cursor.at_the_question(bin_path, [])
    assert QUESTION in _screen(raw), _screen(raw)
    answer = cursor.answer()
    assert answer and answer["answer"] == "later" and answer["asked"] == 1, f"{answer!r}"
    assert not os.path.exists(cursor.keybindings)


def test_a_setup_that_is_refused_says_why_and_is_not_asked_again(bin_path):
    cursor = Cursor()
    with open(cursor.keybindings, "w", encoding="utf-8") as f:
        f.write(TAKEN)
    raw = cursor.at_the_question(bin_path, ["raw:1\\x0d", READY])
    screen = _screen(raw)
    assert QUESTION in screen and "Left unchanged." in screen, screen
    assert PLACEHOLDER in screen, f"the prompt should be empty after the answer:\n{screen}"
    assert DONE not in screen, screen
    with open(cursor.keybindings, encoding="utf-8") as f:
        assert f.read() == TAKEN
    assert cursor.answer()["answer"] == "yes"
    _assert_quiet_start(cursor, bin_path, "the second start")


def test_sessions_that_are_not_asked_start_as_they_do_with_the_question_switched_off(bin_path):
    quiet = {
        "SSH_CONNECTION": {"SSH_CONNECTION": "192.0.2.1 50000 192.0.2.2 22"},
        "SSH_TTY": {"SSH_TTY": "/dev/ttys009"},
        "METACODES_NO_PROBE": {"METACODES_NO_PROBE": "1"},
        "METACODES_NO_TERMINAL_SETUP_OFFER=1": {"METACODES_NO_TERMINAL_SETUP_OFFER": "1"},
        "METACODES_NO_TERMINAL_SETUP_OFFER=0": {"METACODES_NO_TERMINAL_SETUP_OFFER": "0"},
    }
    for what, extra in quiet.items():
        cursor = Cursor()
        raw = cursor.start(bin_path, [READY], extra)
        _assert_not_asked(raw, what)
        assert cursor.untouched(), f"{what}: nothing may be written"
        off = cursor.start(bin_path, [READY], {**extra, "METACODES_NO_TERMINAL_SETUP_OFFER": "1"})
        assert _screen(raw) == _screen(off), f"{what}: the screen differs from a start with the question off:\n{_screen(raw)}\n---\n{_screen(off)}"
        assert PLACEHOLDER in _screen(raw), _screen(raw)


def test_a_dumb_terminal_is_not_asked(bin_path):
    if IS_WINDOWS:
        raise SkipTest("TERM names nothing on a Windows console")
    cursor = Cursor()
    raw = cursor.start(bin_path, ["sleep:3"], {"TERM": "dumb", "FORCE_COLOR": None})
    _assert_not_asked(raw, "TERM=dumb")
    assert cursor.untouched()
    off = cursor.start(bin_path, ["sleep:3"], {"TERM": "dumb", "FORCE_COLOR": None, "METACODES_NO_TERMINAL_SETUP_OFFER": "1"})
    assert _text(raw) == _text(off), f"TERM=dumb prints more than with the question off:\n{_text(raw)}\n---\n{_text(off)}"


def test_subcommands_are_not_asked_and_print_what_they_print_with_the_question_off(bin_path):
    commands = (["terminal-setup", "--newline-state"], ["terminal-setup", "--dry-run"], ["login", "--help"],
                ["update", "--check"], ["mcp", "list"], ["--version"])
    for args in commands:
        cursor = Cursor()
        raw = cursor.command(bin_path, args)
        _assert_not_asked(raw, " ".join(args))
        assert cursor.untouched(), f"{' '.join(args)}: nothing may be written"
        off = cursor.command(bin_path, args, {"METACODES_NO_TERMINAL_SETUP_OFFER": "1"})
        assert _screen(raw) == _screen(off), f"{' '.join(args)}: differs from a run with the question off:\n{_screen(raw)}\n---\n{_screen(off)}"
        assert _screen(raw).strip(), f"{' '.join(args)}: the command should print something"


def test_doctor_and_print_mode_are_not_asked(bin_path):
    for args in (["doctor"], ["-p", "hi", "--provider", "nobody"], ["--print", "hi", "--provider", "nobody"]):
        cursor = Cursor()
        raw = cursor.command(bin_path, args)
        _assert_not_asked(raw, " ".join(args))
        assert cursor.untouched(), f"{' '.join(args)}: nothing may be written"
        assert _screen(raw).strip(), f"{' '.join(args)}: the command should print something"


def test_piped_stdin_is_not_asked_and_nothing_is_written(bin_path):
    cursor = Cursor()
    args = ["--permission", "bypassPermissions", "--base-url", DEAD_PORT]
    said = cursor.piped(bin_path, args, typed=b"/exit\n")
    _assert_not_asked(said, "stdin, stdout and stderr are pipes")
    assert cursor.untouched(), "a start through pipes may write nothing"
    off = cursor.piped(bin_path, args, {"METACODES_NO_TERMINAL_SETUP_OFFER": "1"}, typed=b"/exit\n")
    assert said == off, f"a start through pipes prints more than with the question off:\n{_text(said)}\n---\n{_text(off)}"


def _with_one_pipe(bin_path, cursor, piped_fd, extra=None):
    import pty
    import select
    full_env, ephemeral_home = _build_env(DEAD_PORT, cursor.env(extra))
    if ephemeral_home:
        shutil.rmtree(ephemeral_home, ignore_errors=True)
    master, slave = pty.openpty()
    stdio = [slave, slave, slave]
    stdio[piped_fd] = subprocess.PIPE
    proc = subprocess.Popen([os.path.abspath(bin_path), "--permission", "bypassPermissions", "--base-url",
                             DEAD_PORT], stdin=stdio[0], stdout=stdio[1], stderr=stdio[2],
                            env=full_env, cwd=cursor.cwd, start_new_session=True)
    os.close(slave)
    pipe = (proc.stdin, proc.stdout, proc.stderr)[piped_fd]
    seen = bytearray()
    try:
        watched = [master] if piped_fd == 0 else [master, pipe.fileno()]
        end_at = 4.0
        while end_at > 0:
            ready, _, _ = select.select(watched, [], [], 0.2)
            end_at -= 0.2
            for fd in ready:
                try:
                    chunk = os.read(fd, 8192)
                except OSError:
                    chunk = b""
                if chunk:
                    seen += chunk
                else:
                    watched.remove(fd)
            if not watched:
                break
    finally:
        proc.kill()
        proc.wait()
        os.close(master)
        if pipe:
            pipe.close()
    return bytes(seen)


def test_one_standard_stream_that_is_not_a_terminal_is_enough_not_to_ask(bin_path):
    if IS_WINDOWS:
        raise SkipTest("needs a POSIX pty beside the pipe")
    for piped_fd, name in ((0, "stdin"), (1, "stdout"), (2, "stderr")):
        cursor = Cursor()
        said = _with_one_pipe(bin_path, cursor, piped_fd)
        _assert_not_asked(said, f"{name} is a pipe")
        assert cursor.untouched(), f"{name} is a pipe: nothing may be written"


def test_terminal_setup_run_by_hand_settles_the_question(bin_path):
    cursor = Cursor()
    off = {"METACODES_NO_TERMINAL_SETUP_OFFER": "1"}
    cursor.start(bin_path, [*submit("/terminal-setup", "Undo: /terminal-setup restore")], off)
    assert cursor.bound(), "/terminal-setup should add the binding"
    by_hand = cursor.answer()
    assert by_hand and by_hand["answer"] == "yes" and by_hand["asked"] == 0, f"{by_hand!r}"
    with open(cursor.keybindings, "w", encoding="utf-8") as f:
        f.write("[]")
    _assert_quiet_start(cursor, bin_path, "a start after /terminal-setup, with the binding taken out again")

    refused = Cursor()
    with open(refused.keybindings, "w", encoding="utf-8") as f:
        f.write(TAKEN)
    refused.start(bin_path, [*submit("/terminal-setup", "Left unchanged.")], off)
    assert refused.answer()["answer"] == "yes"
    _assert_quiet_start(refused, bin_path, "a start after a /terminal-setup that was refused")


def test_restore_records_never_and_ask_again_brings_the_question_back(bin_path):
    cursor = Cursor()
    raw = cursor.at_the_question(bin_path, ["raw:1\\x0d", READY])
    assert cursor.bound(), _screen(raw)
    cursor.command(bin_path, ["terminal-setup", "--restore"])
    assert not cursor.bound(), "--restore should take the binding out"
    answer = cursor.answer()
    assert answer and answer["answer"] == "never" and answer["asked"] == 1, f"{answer!r}"
    _assert_quiet_start(cursor, bin_path, "a start after --restore")

    status = _screen(cursor.command(bin_path, ["terminal-setup", "--dry-run"]))
    assert "Startup question: switched off for this terminal." in status, status
    cursor.command(bin_path, ["terminal-setup", "--ask-again"])
    assert cursor.answer() is None
    raw = cursor.at_the_question(bin_path, ["raw:2\\x0d", READY])
    assert QUESTION in _screen(raw), f"after --ask-again the question comes back:\n{_screen(raw)}"


def test_the_new_interface_is_handed_the_state_the_answer_left(bin_path):
    stub = os.path.join(os.path.dirname(os.path.abspath(bin_path)), "tui_stub.exe" if IS_WINDOWS else "tui_stub")
    if not os.path.exists(stub):
        raise SkipTest("tui_stub is not built (zig build test:harness)")
    cursor = Cursor()
    install = case_tmpdir("cc-tty-offer-bin-")
    launcher = os.path.join(install, "metacodes.exe" if IS_WINDOWS else "metacodes")
    shutil.copy2(os.path.abspath(bin_path), launcher)
    shutil.copy2(stub, os.path.join(install, "metacodes-tui.exe" if IS_WINDOWS else "metacodes-tui"))
    log = os.path.join(install, "tui.log")
    handed = {"METACODES_TUI_STUB_LOG": log, "METACODES_TUI_STUB_NEWLINE": "1", "METACODES_TUI_STUB_EXIT": "0"}
    raw = cursor.at_the_question(launcher, ["raw:1\\x0d", wait_for(DONE), EXITED], handed)
    assert DONE in _screen(raw), _screen(raw)
    assert cursor.bound()
    with open(log, encoding="utf-8") as f:
        lines = f.read().splitlines()
    assert len(lines) == 1 and " newline=shift-enter " in lines[0] + " ", f"the interface was handed: {lines!r}"

    os.remove(log)
    raw = cursor.start_without_interface(launcher, [EXITED], handed)
    _assert_not_asked(raw, "the second start")
    with open(log, encoding="utf-8") as f:
        assert " newline=shift-enter " in f.read().splitlines()[0] + " "
