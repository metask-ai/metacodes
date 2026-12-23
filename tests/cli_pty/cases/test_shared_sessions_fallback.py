import glob
import http.client
import json
import os
import re
import socket
import subprocess
import sys
import time

from pty_cli import IS_WINDOWS, SUPPORT, SkipTest, case_tmpdir, isolated_env, tui
from slow_mock_server import SlowMockServer, text_turn
from test_first_model_choice import _install_with_tui

EMBEDDED_BIN_ENV = "METACODES_TEST_EMBEDDED_BIN"
WARNING_HEAD = "warning: shared sessions directory"
WARNING_TAIL = "is not writable; falling back to"
SIZE = (30, 140)
PROMPT = "remember PELICAN"
ANSWER = "noted the bird"
ARGS = ["--permission", "bypassPermissions", "--model", "claude-test"]
SERVE_SESSION = "00000000000000aa000000f1"
WAIT_S = 30


def _require_posix():
    if IS_WINDOWS:
        raise SkipTest("permission bits are POSIX; the Windows read-only ACL is not driven over this pty")
    if os.geteuid() == 0:
        raise SkipTest("root ignores the permission bits these cases rely on")


def _launchers(bin_path):
    found = [("external", _install_with_tui(bin_path))]
    embedded = os.environ.get(EMBEDDED_BIN_ENV)
    if embedded:
        if not os.path.isfile(embedded):
            raise AssertionError(f"{EMBEDDED_BIN_ENV}={embedded} is not a file")
        found.append(("embedded", os.path.abspath(embedded)))
    return found


class _Home:
    def __init__(self, kind):
        self.home = case_tmpdir(f"cc-cli-shared-{kind}-")
        self.state = os.path.join(self.home, ".metacodes")
        self.sessions = os.path.join(self.home, ".metask", "sessions")
        self.work = os.path.join(self.home, "work")
        os.makedirs(self.state)
        os.makedirs(self.sessions)
        os.makedirs(self.work)
        self.locked = []
        lock = os.path.join(self.sessions, ".migration.lock")
        if kind == "read_only":
            self._lock(self.sessions, 0o500)
        elif kind == "lock_unopenable":
            open(lock, "w").close()
            self._lock(lock, 0o000)
        elif kind == "lock_kept_read_only":
            open(lock, "w").close()
            os.chmod(lock, 0o600)
            self._lock(self.sessions, 0o500)
        elif kind != "writable":
            raise ValueError(kind)

    def _lock(self, path, mode):
        os.chmod(path, mode)
        self.locked.append(path)

    def release(self):
        for path in reversed(self.locked):
            os.chmod(path, 0o700)

    def env(self, extra=None):
        env = {
            "HOME": self.home,
            "METACODES_HOME": None,
            "METASK_HOME": None,
            "METACODES_SESSIONS_DIR": None,
            "METACODES_TUI_SESSIONS_ROOT": None,
            "METASK_API_KEY": "tty-dummy-key",
            "TTY_SKIP_MODEL": "1",
        }
        env.update(extra or {})
        return env

    def transcripts(self, root):
        return glob.glob(os.path.join(root, "projects", "*", "*", "transcript.jsonl"))


def _text(raw):
    sys.path.insert(0, SUPPORT)
    from screen import Screen
    screen = Screen(*SIZE)
    screen.feed(raw)
    return re.sub(r"\s+", " ", " ".join(screen.line_text(row) for row in range(screen.rows)))


def _first_run(launcher, home):
    with SlowMockServer([text_turn(ANSWER)]) as srv:
        return tui(launcher, ARGS + ["--base-url", srv.url], home.env(), [
            "ready",
            f"type:{PROMPT}",
            "key:enter",
            f"wait:{ANSWER}:{WAIT_S}",
            "ready",
        ], cwd=home.work, size=SIZE)


def _resume_run(launcher, home):
    with SlowMockServer([]) as srv:
        return tui(launcher, ARGS + ["--base-url", srv.url], home.env(), [
            "ready",
            "type:/resume",
            "key:enter",
            f"wait:{PROMPT}:{WAIT_S}",
        ], cwd=home.work, size=SIZE)


def _holds_prompt(paths):
    for path in paths:
        with open(path, encoding="utf-8") as f:
            if PROMPT in f.read():
                return True
    return False


def _check_falls_back(bin_path, kind):
    _require_posix()
    for label, launcher in _launchers(bin_path):
        home = _Home(kind)
        try:
            first = _first_run(launcher, home)
            shown = _text(first)
            assert shown.count(WARNING_HEAD) == 1 and WARNING_TAIL in shown, f"{label}: expected the fallback warning once:\n{shown}"
            assert b"sessions_dir differs" not in first, f"{label}: {shown}"
            assert _holds_prompt(home.transcripts(home.state)), f"{label}: the new session was not saved under {home.state}:\n{_text(first)}"
            again = _resume_run(launcher, home)
            assert PROMPT in _text(again), f"{label}: /resume did not list the saved session:\n{_text(again)}"
        finally:
            home.release()
        assert not home.transcripts(home.sessions), f"{label}: a transcript landed in the unwritable shared root"


def test_an_interactive_start_with_a_read_only_shared_sessions_root_falls_back_and_says_so(bin_path):
    _check_falls_back(bin_path, "read_only")


def test_an_interactive_start_whose_migration_lock_cannot_be_opened_falls_back_and_says_so(bin_path):
    _check_falls_back(bin_path, "lock_unopenable")


def test_an_interactive_start_with_a_read_only_shared_root_that_kept_its_lock_falls_back_and_says_so(bin_path):
    _check_falls_back(bin_path, "lock_kept_read_only")


def test_an_interactive_start_with_a_writable_shared_sessions_root_keeps_it_and_warns_nothing(bin_path):
    _require_posix()
    for label, launcher in _launchers(bin_path):
        home = _Home("writable")
        first = _first_run(launcher, home)
        assert WARNING_TAIL not in _text(first), f"{label}: {_text(first)}"
        assert _holds_prompt(home.transcripts(home.sessions)), f"{label}: the new session was not saved under {home.sessions}"
        assert not home.transcripts(home.state), f"{label}: a transcript landed in the legacy state root"
        again = _resume_run(launcher, home)
        assert PROMPT in _text(again), f"{label}: /resume did not list the saved session:\n{_text(again)}"


def _free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _call(port, method, path, body=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        payload = json.dumps(body).encode() if body is not None else b""
        conn.request(method, path, body=payload, headers={"Content-Type": "application/json"})
        response = conn.getresponse()
        return response.status, response.read().decode("utf-8", "replace")
    finally:
        conn.close()


def _until(what, check, limit=WAIT_S):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        try:
            result = check()
        except OSError:
            result = None
        if result:
            return result
        time.sleep(0.1)
    raise AssertionError(f"{what} within {limit}s")


def _serve_binaries(bin_path):
    found = [("runner", os.path.abspath(bin_path))]
    embedded = os.environ.get(EMBEDDED_BIN_ENV)
    if embedded:
        found.append(("embedded", os.path.abspath(embedded)))
    return found


def test_serve_with_a_read_only_shared_sessions_root_falls_back_saves_and_resumes(bin_path):
    _require_posix()
    for label, binary in _serve_binaries(bin_path):
        home = _Home("read_only")
        try:
            with SlowMockServer([text_turn(ANSWER)]) as srv:
                port = _free_port()
                proc = subprocess.Popen(
                    [binary] + ARGS + ["--base-url", srv.url, "serve", str(port), "--sessions", "0"],
                    cwd=home.work, env=isolated_env(srv.url, home.env()),
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                try:
                    _until(f"{label}: serve answered /health", lambda: _call(port, "GET", "/health")[0] == 200)
                    status, body = _call(port, "POST", "/sessions/create", {"session_id": SERVE_SESSION})
                    assert status == 201, f"{label}: create {status} {body}"
                    status, body = _call(port, "POST", f"/s/{SERVE_SESSION}/message", {"text": PROMPT})
                    assert status == 200, f"{label}: message {status} {body}"
                    _until(f"{label}: the turn was saved under {home.state}",
                           lambda: any(ANSWER in open(p, encoding="utf-8").read() for p in home.transcripts(home.state)))
                    status, body = _call(port, "POST", f"/sessions/{SERVE_SESSION}/destroy")
                    assert status == 200, f"{label}: destroy {status} {body}"
                    resumed = _until(f"{label}: the saved session was restored",
                                     lambda: (lambda r: r if r[0] == 201 else None)(
                                         _call(port, "POST", "/sessions/create", {"session_id": SERVE_SESSION, "resume": True})))
                    assert json.loads(resumed[1]) == {"session_id": SERVE_SESSION, "messages": 2}, f"{label}: {resumed}"
                finally:
                    proc.terminate()
                    _, err = proc.communicate(timeout=WAIT_S)
            text = err.decode("utf-8", "replace")
            assert text.count(WARNING_TAIL) == 1, f"{label}: expected one fallback warning:\n{text}"
        finally:
            home.release()
        assert not home.transcripts(home.sessions), f"{label}: a transcript landed in the unwritable shared root"
