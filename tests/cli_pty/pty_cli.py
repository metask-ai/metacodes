import atexit
import errno
import os
import re
import select
import shutil
import signal
import sys
import tempfile
import time

IS_WINDOWS = sys.platform == "win32"
if not IS_WINDOWS:
    import fcntl
    import struct
    import termios

WAIT_S = 20
SUPPORT = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "apps", "cli", "tui-rs", "tests", "support")
CHILD_EXEC_FAILED = 127
CHILD_DRAIN_S = 0.5


class SkipTest(Exception):
    pass


_CASE_DIRS = []


def case_tmpdir(prefix):
    path = tempfile.mkdtemp(prefix=prefix)
    _CASE_DIRS.append(path)
    return path


def release_case_dirs():
    while _CASE_DIRS:
        shutil.rmtree(_CASE_DIRS.pop(), ignore_errors=True)


atexit.register(release_case_dirs)


def require_posix(reason):
    if IS_WINDOWS:
        raise SkipTest(reason)


def isolated_env(base_url, env):
    full_env = dict(os.environ)
    full_env["METACODES_LOG"] = "*:warn"
    full_env["METACODES_NO_PROBE"] = "1"
    full_env["METACODES_NO_STARTUP_ANIMATION"] = "1"
    full_env["METACODES_NO_TERMINAL_SETUP_OFFER"] = "1"
    if base_url:
        full_env.setdefault("METASK_API_KEY", "tty-dummy-key")
    ephemeral_home = None
    if not (env and env.get("HOME")):
        ephemeral_home = case_tmpdir("cc-cli-home-")
        full_env["HOME"] = ephemeral_home
    full_env.pop("CODEX_HOME", None)
    full_env["METACODES_KG_AUTOSTART"] = "0"
    full_env["METACODES_ERROR_REPORTS"] = "off"
    full_env["BROWSER"] = "true"
    full_env["METACODES_TEST_HOOKS"] = "1"
    for name, value in (env or {}).items():
        if value is None:
            full_env.pop(name, None)
        else:
            full_env[name] = value
    if IS_WINDOWS and full_env.get("HOME"):
        full_env["USERPROFILE"] = os.path.abspath(full_env["HOME"])
    return full_env


def reset_inherited_signals():
    for sig in signal.valid_signals():
        if sig in (signal.SIGKILL, signal.SIGSTOP):
            continue
        try:
            signal.signal(sig, signal.SIG_DFL)
        except (OSError, ValueError):
            continue
    signal.pthread_sigmask(signal.SIG_SETMASK, [])


def exec_child(argv, env, cwd=None, before_exec=None):
    program = argv[0] if argv else ""
    try:
        os.environ.clear()
        os.environ.update(env)
        if cwd:
            os.chdir(cwd)
        reset_inherited_signals()
        if before_exec is not None:
            before_exec()
        os.execv(program, argv)
    except BaseException as failure:
        _exit_child(program, failure)


def _exit_child(program, failure):
    try:
        os.write(2, f"cannot start {program}: {failure}\n".encode("utf-8", "replace"))
        _drain_terminal(2)
    finally:
        os._exit(CHILD_EXEC_FAILED)


def _drain_terminal(fd):
    def ignore(signum, frame):
        pass
    signal.signal(signal.SIGALRM, ignore)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGALRM])
    signal.setitimer(signal.ITIMER_REAL, CHILD_DRAIN_S)
    try:
        termios.tcdrain(fd)
    except (termios.error, OSError):
        pass
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)


def _spawn(argv, env, cwd, before_exec, size, keep_terminal):
    master, terminal = os.openpty()
    if size:
        fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", size[0], size[1], 0, 0))
    pid = os.fork()
    if pid == 0:
        try:
            os.close(master)
            os.setsid()
            fcntl.ioctl(terminal, termios.TIOCSCTTY, 0)
            for fd in (0, 1, 2):
                os.dup2(terminal, fd)
            if terminal > 2:
                os.close(terminal)
        except BaseException as failure:
            _exit_child(argv[0], failure)
        exec_child(argv, env, cwd, before_exec)
    if not keep_terminal:
        os.close(terminal)
        terminal = None
    return pid, master, terminal


def _read(fd, wait):
    ready, _, _ = select.select([fd], [], [], wait)
    if not ready:
        return None
    try:
        return os.read(fd, 4096)
    except OSError:
        return b""


def _waiting_input(terminal):
    try:
        found = fcntl.ioctl(terminal, termios.FIONREAD, struct.pack("i", 0))
    except OSError as failure:
        if failure.errno in (errno.ENOTTY, errno.EIO, errno.ENXIO):
            return None
        raise
    return struct.unpack("i", found)[0]


def _drive(bin_path, args, env, answers, timeout, before_exec, cwd, size, hang_up_on, keep_terminal):
    pid, fd, terminal = _spawn([bin_path] + list(args), env, cwd, before_exec, size, keep_terminal)
    out = b""
    pending = list(answers)
    deadline = time.monotonic() + timeout
    status = None
    killed = False
    output_open = True
    try:
        while True:
            reaped, raw = os.waitpid(pid, os.WNOHANG)
            if reaped == pid:
                status = raw
                break
            if time.monotonic() >= deadline:
                os.kill(pid, signal.SIGKILL)
                killed = True
                _, status = os.waitpid(pid, 0)
                break
            if not output_open:
                time.sleep(0.05)
                continue
            if hang_up_on is not None and hang_up_on.encode() in out:
                os.close(fd)
                fd = None
                output_open = False
                continue
            if pending and pending[0][0].encode() in out:
                reply = pending.pop(0)[1]
                os.write(fd, (reply(out) if callable(reply) else reply).encode())
            chunk = _read(fd, 0.1)
            if chunk:
                out += chunk
            elif chunk == b"":
                output_open = False
        while output_open:
            chunk = _read(fd, 0.5)
            if not chunk:
                break
            out += chunk
        left = _waiting_input(terminal) if terminal is not None else None
    finally:
        if status is None:
            try:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            except OSError:
                pass
        if fd is not None:
            os.close(fd)
        if terminal is not None:
            os.close(terminal)
    if killed:
        raise AssertionError(f"still running after {timeout}s, killed: {args}\n{out.decode('utf-8', 'replace')}")
    return os.waitstatus_to_exitcode(status), out, left


KEEPALIVE = b"0011Ignore"
CONSOLE_STOP_S = 15.0
ANSI = re.compile(rb"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\\\)|\x1b[()][0-9A-Za-z]|\x1b[=>78]")


class _KeepaliveFilter:
    def __init__(self):
        self._carry = b""

    def feed(self, data):
        buf = (self._carry + data).replace(KEEPALIVE, b"")
        self._carry = b""
        for k in range(min(len(KEEPALIVE) - 1, len(buf)), 0, -1):
            if buf.endswith(KEEPALIVE[:k]):
                self._carry = buf[-k:]
                buf = buf[:-k]
                break
        return buf

    def flush(self):
        carry, self._carry = self._carry, b""
        return carry


def _seen(marker, out):
    return marker.encode() in out or marker.encode() in ANSI.sub(b"", out)


def _stop_console(proc):
    try:
        if proc.terminate(force=True):
            return
        deadline = time.monotonic() + CONSOLE_STOP_S
        while proc.isalive() and time.monotonic() < deadline:
            time.sleep(0.05)
    except Exception:  # noqa: BLE001
        pass


def _drive_console(bin_path, args, env, answers, timeout, cwd, size, hang_up_on):
    from winpty.ptyprocess import PtyProcess

    rows, cols = size or (24, 80)
    proc = PtyProcess.spawn([bin_path] + list(args), cwd=cwd or None, env=env, dimensions=(rows, cols))
    sock = proc.fileobj
    keepalive = _KeepaliveFilter()
    out = b""
    pending = list(answers)
    deadline = time.monotonic() + timeout
    killed = False
    hung_up = False
    try:
        while proc.isalive():
            if time.monotonic() >= deadline:
                killed = True
                break
            if hang_up_on is not None and not hung_up and _seen(hang_up_on, out):
                hung_up = True
                _stop_console(proc)
                continue
            if pending and _seen(pending[0][0], out):
                reply = pending.pop(0)[1]
                proc.write(reply(out) if callable(reply) else reply)
            ready, _, _ = select.select([sock], [], [], 0.1)
            if not ready:
                continue
            try:
                data = sock.recv(8192)
            except OSError:
                data = b""
            if data:
                out += keepalive.feed(data)
        while True:
            ready, _, _ = select.select([sock], [], [], 0.5)
            if not ready:
                break
            try:
                data = sock.recv(8192)
            except OSError:
                break
            if not data:
                break
            out += keepalive.feed(data)
        out += keepalive.flush()
    finally:
        if proc.isalive():
            _stop_console(proc)
    if killed:
        raise AssertionError(f"still running after {timeout}s, killed: {args}\n{out.decode('utf-8', 'replace')}")
    return proc.exitstatus if proc.exitstatus is not None else -1, out, None


def cli(bin_path, args, env, answers, timeout=WAIT_S, before_exec=None, cwd=None, size=None, hang_up_on=None):
    if IS_WINDOWS:
        code, out, _ = _drive_console(bin_path, args, env, answers, timeout, cwd, size, hang_up_on)
        return code, out
    code, out, _ = _drive(bin_path, args, env, answers, timeout, before_exec, cwd, size, hang_up_on, False)
    return code, out


def cli_leaving_input(bin_path, args, env, answers, timeout=WAIT_S, cwd=None, size=None):
    if IS_WINDOWS:
        return _drive_console(bin_path, args, env, answers, timeout, cwd, size, None)
    return _drive(bin_path, args, env, answers, timeout, None, cwd, size, None, True)


def screen_text(raw, rows, cols):
    sys.path.insert(0, SUPPORT)
    from screen import Screen
    sc = Screen(rows, cols)
    sc.feed(raw)
    return "\n".join(sc.line_text(r) for r in range(sc.rows))


TUI_MARKS_ENV = "METACODES_TUI_TEST_MARKS"
TUI_MARK = b"\x1b]7717;"
TUI_KEYS = {"enter": b"\r", "esc": b"\x1b", "down": b"\x1b[B"}
TUI_KEY_SETTLE_S = 0.25
TUI_QUIET_S = 0.8
TUI_HANG_UP_GRACE_S = 15.0


class _Tui:
    def __init__(self, argv, env, cwd, size):
        sys.path.insert(0, SUPPORT)
        from screen import Screen
        self.screen = Screen(*size)
        self.out = b""
        self.open = True
        self.pid, self.fd, _ = _spawn(argv, env, cwd, None, size, False)

    def pump(self, wait):
        if not self.open:
            time.sleep(wait)
            return False
        chunk = _read(self.fd, wait)
        if chunk is None:
            return False
        if chunk == b"":
            self.open = False
            return False
        self.out += chunk
        self.screen.feed(chunk)
        return True

    def screen_has(self, text):
        return any(text in self.screen.line_text(row) for row in range(self.screen.rows))

    def shown(self):
        return "\n".join(self.screen.line_text(row) for row in range(self.screen.rows))

    def phase(self):
        at = self.out.rfind(TUI_MARK)
        if at < 0:
            return None
        end = self.out.find(b"\x07", at)
        if end < 0:
            return None
        return self.out[at + len(TUI_MARK):end].rsplit(b";", 1)[-1].decode("ascii", "replace")

    def settle(self, limit, quiet):
        end = time.monotonic() + limit
        last = time.monotonic()
        while self.open and time.monotonic() < end and time.monotonic() - last < quiet:
            if self.pump(0.05):
                last = time.monotonic()

    def write(self, data):
        os.write(self.fd, data)
        self.settle(TUI_KEY_SETTLE_S, TUI_KEY_SETTLE_S)

    def wait_text(self, text, limit):
        end = time.monotonic() + limit
        while not self.screen_has(text) and self.open and time.monotonic() < end:
            self.pump(0.1)

    def wait_ready(self, limit):
        end = time.monotonic() + limit
        while self.phase() != "input":
            if not self.open or time.monotonic() >= end:
                raise AssertionError(f"metacodes-tui showed no empty input within {limit}s (it marks each frame "
                                     f"through {TUI_MARKS_ENV}):\n{self.shown()}")
            self.pump(0.1)

    def hang_up(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None
        end = time.monotonic() + TUI_HANG_UP_GRACE_S
        while time.monotonic() < end:
            reaped, _ = os.waitpid(self.pid, os.WNOHANG)
            if reaped == self.pid:
                return True
            time.sleep(0.05)
        os.kill(self.pid, signal.SIGKILL)
        os.waitpid(self.pid, 0)
        return False


def tui(bin_path, args, env, steps, cwd=None, size=(30, 140)):
    if IS_WINDOWS:
        raise SkipTest("the TUI is driven over a POSIX pty here")
    full_env = isolated_env(None, dict(env or {}, **{TUI_MARKS_ENV: "1"}))
    session = _Tui([os.path.abspath(bin_path)] + list(args), full_env, cwd, size)
    exited = None
    try:
        session.settle(TUI_QUIET_S, TUI_QUIET_S)
        for step in steps:
            kind, _, rest = step.partition(":")
            if kind == "ready":
                session.wait_ready(WAIT_S)
            elif kind == "wait":
                text, _, limit = rest.rpartition(":")
                session.wait_text(text, float(limit))
            elif kind == "key":
                session.write(TUI_KEYS[rest])
            elif kind == "type":
                for ch in rest:
                    session.write(ch.encode("utf-8"))
            elif kind == "sleep":
                session.settle(float(rest), TUI_QUIET_S)
            else:
                raise ValueError(f"unknown step {step!r}")
        exited = session.hang_up()
    finally:
        if exited is None:
            session.hang_up()
    if not exited:
        raise AssertionError(f"metacodes-tui still ran {TUI_HANG_UP_GRACE_S:.0f}s after its terminal closed, killed")
    return session.out
