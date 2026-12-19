import json
import os
import select
import shutil
import subprocess
import sys

from pty_cli import IS_WINDOWS, SkipTest, case_tmpdir, cli, cli_leaving_input, isolated_env, screen_text

QUESTION = "Shift+Enter does not insert a newline in Cursor yet."
CHOICE = "Choice [1]:"
DONE = "Done. Shift+Enter inserts a newline in this terminal now."
ASKED_WORDS = ("Shift+Enter does not insert", "metacodes can add", "ndo with:", "Set it up", "Not now",
               "Don't ask again", "Choice [", "Done.", "not asking again")
UNBOUND_KEY = "ctrl-j" if sys.platform == "darwin" else "backslash"
HOST = "vscode:cursor"
UNSET = ("TMUX", "STY", "ZELLIJ", "LC_TERMINAL", "KITTY_WINDOW_ID", "XTERM_VERSION", "TERM_PROGRAM_VERSION",
         "VSCODE_PORTABLE", "VSCODE_GIT_ASKPASS_MAIN", "__CFBundleIdentifier", "CODESPACES", "REMOTE_CONTAINERS",
         "WSL_DISTRO_NAME", "SSH_CONNECTION", "SSH_TTY", "METACODES_NO_PROBE", "METACODES_NO_TERMINAL_SETUP_OFFER",
         "METACODES_TUI")
DEAD_PORT = "http://127.0.0.1:1/v1/messages"
DEAD_RELEASES = "http://127.0.0.1:1/metacodes/releases"
SIZE = (50, 160)
TAKEN = '[{"key": "shift+enter", "command": "other", "when": "terminalFocus"}]'
OFF = {"METACODES_NO_TERMINAL_SETUP_OFFER": "1"}
EXE = ".exe" if IS_WINDOWS else ""


class Cursor:
    def __init__(self, bin_path):
        self.home = case_tmpdir("cc-cli-offer-home-")
        self.data = case_tmpdir("cc-cli-offer-data-")
        self.cwd = case_tmpdir("cc-cli-offer-cwd-")
        self.state = os.path.join(self.home, "state")
        self.keybindings = os.path.join(self.data, "Cursor", "User", "keybindings.json")
        self.offer = os.path.join(self.state, "terminal-setup", "offer.json")
        os.makedirs(os.path.dirname(self.keybindings))
        beside = os.path.dirname(os.path.abspath(bin_path))
        install = case_tmpdir("cc-cli-offer-bin-")
        self.launcher = os.path.join(install, "metacodes" + EXE)
        shutil.copy2(os.path.abspath(bin_path), self.launcher)
        shutil.copy2(os.path.join(beside, "metacodes-runner" + EXE), os.path.join(install, "metacodes-runner" + EXE))
        shutil.copy2(os.path.join(beside, "tui_stub" + EXE), os.path.join(install, "metacodes-tui" + EXE))
        self.log = os.path.join(install, "tui.log")

    def env(self, extra=None):
        env = {**dict.fromkeys(UNSET), "TERM_PROGRAM": "vscode", "CURSOR_TRACE_ID": "tty", "VSCODE_APPDATA": self.data,
               "HOME": self.home, "METACODES_HOME": self.state, "METACODES_NO_UPDATE_CHECK": "1",
               "METACODES_JEV_URL": "off", "METACODES_TUI_STUB_LOG": self.log,
               "METACODES_TUI_STUB_NEWLINE": "1", "METACODES_TUI_STUB_EXIT": "0"}
        if not IS_WINDOWS:
            env["TERM"] = "xterm-256color"
        env.update(extra or {})
        return isolated_env(None, env)

    def _fresh_log(self):
        if os.path.exists(self.log):
            os.remove(self.log)

    def start(self, args=(), answers=(), extra=None, hang_up_on=None):
        self._fresh_log()
        code, out = cli(self.launcher, list(args), self.env(extra), list(answers), cwd=self.cwd, size=SIZE,
                        hang_up_on=hang_up_on)
        return code, _said(out)

    def start_leaving_input(self, answers):
        self._fresh_log()
        code, out, left = cli_leaving_input(self.launcher, [], self.env(), list(answers), cwd=self.cwd, size=SIZE)
        return code, _said(out), left

    def handed(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log, encoding="utf-8") as f:
            return f.read().splitlines()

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


def _said(out):
    if IS_WINDOWS:
        return screen_text(out, *SIZE)
    return out.decode("utf-8", "replace")


def _assert_not_asked(said, what):
    for words in ASKED_WORDS:
        assert words not in said, f"{what}: the output holds {words!r}:\n{said}"


def _assert_handed(cursor, what, newline=None):
    lines = cursor.handed()
    assert len(lines) == 1, f"{what}: the interface should start once: {lines!r}"
    if newline is not None:
        assert f" newline={newline}" in lines[0] + " ", f"{what}: the interface was handed: {lines!r}"
    return lines[0]


def _assert_asked_then_set_up(cursor, code, said, left):
    assert code == 0, f"exit {code}:\n{said}"
    assert QUESTION in said, f"the question should be asked before the interface starts:\n{said}"
    assert DONE in said, f"the answer should be confirmed in one line:\n{said}"
    assert said.index(QUESTION) < said.index(DONE), said
    assert cursor.bound(), "keybindings.json on disk should hold the Shift+Enter binding"
    answer = cursor.answer()
    assert answer and answer["answer"] == "yes" and answer["asked"] == 1, f"offer.json should record yes: {answer!r}"
    _assert_handed(cursor, "after the answer", "shift-enter ")
    assert left in (0, None), f"the answer left {left} bytes of input for the interface"


def _assert_quiet_start(cursor, what):
    code, said = cursor.start()
    assert code == 0, f"{what}: exit {code}:\n{said}"
    _assert_not_asked(said, what)
    _assert_handed(cursor, what)


def test_answer_1_adds_the_binding_records_yes_and_is_not_asked_again(bin_path):
    cursor = Cursor(bin_path)
    _assert_asked_then_set_up(cursor, *cursor.start_leaving_input([(CHOICE, "1\r")]))
    _assert_quiet_start(cursor, "the second start")
    assert cursor.answer()["asked"] == 1


def test_a_bare_enter_is_answer_1(bin_path):
    cursor = Cursor(bin_path)
    _assert_asked_then_set_up(cursor, *cursor.start_leaving_input([(CHOICE, "\r")]))
    _assert_quiet_start(cursor, "the second start")


def test_answer_3_changes_nothing_records_never_and_is_not_asked_again(bin_path):
    cursor = Cursor(bin_path)
    code, said, left = cursor.start_leaving_input([(CHOICE, "3\r")])
    assert code == 0, f"exit {code}:\n{said}"
    assert QUESTION in said and "not asking again" in said, said
    assert left in (0, None), f"the answer left {left} bytes of input for the interface"
    handed = _assert_handed(cursor, "after answer 3")
    assert f" newline={UNBOUND_KEY}" in handed and "newline=shift-enter" not in handed, \
        f"without the binding the interface is handed {UNBOUND_KEY}: {handed!r}"
    assert not os.path.exists(cursor.keybindings), "answer 3 must not create keybindings.json"
    answer = cursor.answer()
    assert answer and answer["answer"] == "never" and answer["asked"] == 1, f"offer.json should record never: {answer!r}"
    _assert_quiet_start(cursor, "the second start")
    assert not os.path.exists(cursor.keybindings)


def test_answer_2_is_asked_once_more_and_then_no_more(bin_path):
    cursor = Cursor(bin_path)
    for asked in (1, 2):
        code, said, left = cursor.start_leaving_input([(CHOICE, "2\r")])
        assert code == 0, f"start {asked}: exit {code}:\n{said}"
        assert QUESTION in said, f"start {asked} should ask:\n{said}"
        assert left in (0, None), f"start {asked}: the answer left {left} bytes of input for the interface"
        _assert_handed(cursor, f"start {asked}")
        assert "Done." not in said and "not asking again" not in said, said
        answer = cursor.answer()
        assert answer and answer["answer"] == "later" and answer["asked"] == asked, f"start {asked}: {answer!r}"
        assert not os.path.exists(cursor.keybindings)
    _assert_quiet_start(cursor, "the third start")
    assert cursor.answer()["asked"] == 2


def test_closing_the_terminal_at_the_question_counts_as_not_now(bin_path):
    cursor = Cursor(bin_path)
    _, said = cursor.start(hang_up_on=CHOICE)
    assert QUESTION in said, said
    answer = cursor.answer()
    assert answer and answer["answer"] == "later" and answer["asked"] == 1, f"{answer!r}"
    assert not os.path.exists(cursor.keybindings)


def test_a_setup_that_is_refused_says_why_and_is_not_asked_again(bin_path):
    cursor = Cursor(bin_path)
    with open(cursor.keybindings, "w", encoding="utf-8") as f:
        f.write(TAKEN)
    code, said, left = cursor.start_leaving_input([(CHOICE, "1\r")])
    assert code == 0, f"exit {code}:\n{said}"
    assert QUESTION in said and "Left unchanged." in said, said
    assert left in (0, None), f"the answer left {left} bytes of input for the interface"
    _assert_handed(cursor, "after a refused setup")
    assert DONE not in said, said
    with open(cursor.keybindings, encoding="utf-8") as f:
        assert f.read() == TAKEN
    assert cursor.answer()["answer"] == "yes"
    _assert_quiet_start(cursor, "the second start")


def test_sessions_that_are_not_asked_start_as_they_do_with_the_question_switched_off(bin_path):
    quiet = {
        "SSH_CONNECTION": {"SSH_CONNECTION": "192.0.2.1 50000 192.0.2.2 22"},
        "SSH_TTY": {"SSH_TTY": "/dev/ttys009"},
        "METACODES_NO_PROBE": {"METACODES_NO_PROBE": "1"},
        "METACODES_NO_TERMINAL_SETUP_OFFER=1": {"METACODES_NO_TERMINAL_SETUP_OFFER": "1"},
        "METACODES_NO_TERMINAL_SETUP_OFFER=0": {"METACODES_NO_TERMINAL_SETUP_OFFER": "0"},
    }
    for what, extra in quiet.items():
        cursor = Cursor(bin_path)
        code, said = cursor.start(extra=extra)
        assert code == 0, f"{what}: exit {code}:\n{said}"
        _assert_not_asked(said, what)
        assert cursor.untouched(), f"{what}: nothing may be written"
        handed = _assert_handed(cursor, what)
        _, off = cursor.start(extra={**extra, **OFF})
        assert said == off, f"{what}: the output differs from a start with the question off:\n{said}\n---\n{off}"
        assert cursor.handed() == [handed], f"{what}: the interface is handed something else with the question off"


def test_a_dumb_terminal_is_not_asked(bin_path):
    if IS_WINDOWS:
        raise SkipTest("TERM names nothing on a Windows console")
    cursor = Cursor(bin_path)
    dumb = {"TERM": "dumb", "FORCE_COLOR": None}
    code, said = cursor.start(extra=dumb)
    assert code == 0, f"exit {code}:\n{said}"
    _assert_not_asked(said, "TERM=dumb")
    assert cursor.untouched()
    handed = _assert_handed(cursor, "TERM=dumb")
    _, off = cursor.start(extra={**dumb, **OFF})
    assert said == off, f"TERM=dumb prints more than with the question off:\n{said}\n---\n{off}"
    assert cursor.handed() == [handed]


def test_subcommands_are_not_asked_and_print_what_they_print_with_the_question_off(bin_path):
    commands = (["terminal-setup", "--newline-state"], ["terminal-setup", "--dry-run"], ["login", "--help"],
                ["update", "--check", "--release-base", DEAD_RELEASES], ["mcp", "list"], ["--version"])
    for args in commands:
        cursor = Cursor(bin_path)
        _, said = cursor.start(args)
        _assert_not_asked(said, " ".join(args))
        assert cursor.untouched(), f"{' '.join(args)}: nothing may be written"
        assert cursor.handed() == [], f"{' '.join(args)}: a subcommand starts no interface"
        _, off = cursor.start(args, extra=OFF)
        assert said == off, f"{' '.join(args)}: differs from a run with the question off:\n{said}\n---\n{off}"
        assert said.strip(), f"{' '.join(args)}: the command should print something"


def test_doctor_and_print_mode_are_not_asked(bin_path):
    for args in (["doctor"], ["-p", "hi", "--provider", "nobody"], ["--print", "hi", "--provider", "nobody"]):
        cursor = Cursor(bin_path)
        _, said = cursor.start(args)
        _assert_not_asked(said, " ".join(args))
        assert cursor.untouched(), f"{' '.join(args)}: nothing may be written"
        assert cursor.handed() == [], f"{' '.join(args)}: no interface starts"
        assert said.strip(), f"{' '.join(args)}: the command should print something"


def _piped(cursor, args, extra=None, typed=b""):
    cursor._fresh_log()
    done = subprocess.run([cursor.launcher, *args], input=typed, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=cursor.env(extra), cwd=cursor.cwd, timeout=120, check=False)
    return done.stdout + done.stderr


def test_piped_stdin_is_not_asked_and_nothing_is_written(bin_path):
    cursor = Cursor(bin_path)
    args = ["--permission", "bypassPermissions", "--base-url", DEAD_PORT]
    said = _piped(cursor, args, typed=b"/exit\n")
    _assert_not_asked(said.decode("utf-8", "replace"), "stdin, stdout and stderr are pipes")
    assert cursor.untouched(), "a start through pipes may write nothing"
    handed = _assert_handed(cursor, "a start through pipes")
    off = _piped(cursor, args, OFF, typed=b"/exit\n")
    assert said == off, f"a start through pipes prints more than with the question off:\n{said!r}\n---\n{off!r}"
    assert cursor.handed() == [handed]


def _with_one_pipe(cursor, piped_fd):
    import pty
    master, slave = pty.openpty()
    stdio = [slave, slave, slave]
    stdio[piped_fd] = subprocess.PIPE
    cursor._fresh_log()
    proc = subprocess.Popen([cursor.launcher, "--permission", "bypassPermissions", "--base-url", DEAD_PORT],
                            stdin=stdio[0], stdout=stdio[1], stderr=stdio[2], env=cursor.env(), cwd=cursor.cwd,
                            start_new_session=True)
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
    return bytes(seen).decode("utf-8", "replace")


def test_one_standard_stream_that_is_not_a_terminal_is_enough_not_to_ask(bin_path):
    if IS_WINDOWS:
        raise SkipTest("needs a POSIX pty beside the pipe")
    for piped_fd, name in ((0, "stdin"), (1, "stdout"), (2, "stderr")):
        cursor = Cursor(bin_path)
        said = _with_one_pipe(cursor, piped_fd)
        _assert_not_asked(said, f"{name} is a pipe")
        assert cursor.untouched(), f"{name} is a pipe: nothing may be written"
        _assert_handed(cursor, f"{name} is a pipe")


def test_terminal_setup_run_by_hand_settles_the_question(bin_path):
    cursor = Cursor(bin_path)
    code, said = cursor.start(["terminal-setup"], extra=OFF)
    assert code == 0, f"exit {code}:\n{said}"
    assert "Undo: " in said and "terminal-setup --restore" in said, said
    assert cursor.bound(), "terminal-setup should add the binding"
    by_hand = cursor.answer()
    assert by_hand and by_hand["answer"] == "yes" and by_hand["asked"] == 0, f"{by_hand!r}"
    with open(cursor.keybindings, "w", encoding="utf-8") as f:
        f.write("[]")
    _assert_quiet_start(cursor, "a start after terminal-setup, with the binding taken out again")

    refused = Cursor(bin_path)
    with open(refused.keybindings, "w", encoding="utf-8") as f:
        f.write(TAKEN)
    _, said = refused.start(["terminal-setup"], extra=OFF)
    assert "Left unchanged." in said, said
    assert refused.answer()["answer"] == "yes"
    _assert_quiet_start(refused, "a start after a terminal-setup that was refused")


def test_restore_records_never_and_ask_again_brings_the_question_back(bin_path):
    cursor = Cursor(bin_path)
    code, said = cursor.start(answers=[(CHOICE, "1\r")])
    assert cursor.bound(), said
    cursor.start(["terminal-setup", "--restore"])
    assert not cursor.bound(), "--restore should take the binding out"
    answer = cursor.answer()
    assert answer and answer["answer"] == "never" and answer["asked"] == 1, f"{answer!r}"
    _assert_quiet_start(cursor, "a start after --restore")

    _, status = cursor.start(["terminal-setup", "--dry-run"])
    assert "Startup question: switched off for this terminal." in status, status
    cursor.start(["terminal-setup", "--ask-again"])
    assert cursor.answer() is None
    _, said = cursor.start(answers=[(CHOICE, "2\r")])
    assert QUESTION in said, f"after --ask-again the question comes back:\n{said}"


def test_the_new_interface_is_handed_the_state_the_answer_left(bin_path):
    cursor = Cursor(bin_path)
    code, said = cursor.start(answers=[(CHOICE, "1\r")])
    assert code == 0 and DONE in said, said
    assert cursor.bound()
    _assert_handed(cursor, "the first start", "shift-enter ")

    code, said = cursor.start()
    _assert_not_asked(said, "the second start")
    _assert_handed(cursor, "the second start", "shift-enter ")
