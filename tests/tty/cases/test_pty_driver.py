import json
import os
import shlex
import subprocess
import sys

from tty_driver import IS_WINDOWS, case_tmpdir

try:
    from e2e_helpers import SkipTest
except ImportError:
    class SkipTest(Exception):
        pass

TTY_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PASTE_BYTES = 256 * 1024
WRITTEN_BEFORE_READING = 256 * 1024
DRIVER_LIMIT_S = 60
PROGRAM_LIMIT_S = 90

PROGRAM = r"""
import os, select, signal, sys, time, tty
mode, paste, before, limit = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
signal.alarm(limit)
signal.signal(signal.SIGHUP, signal.SIG_IGN)
tty.setraw(0)
os.write(1, b"ready\r\n")
if mode == "writes-before-reading":
    select.select([0], [], [])
    os.write(1, b"." * before)
    got = 0
    while got < paste:
        chunk = os.read(0, 65536)
        if not chunk:
            sys.exit(1)
        got += len(chunk)
    os.write(1, b"\r\ngot %d\r\n" % got)
    sys.exit(0)
while mode == "floods":
    os.write(1, b"." * 65536)
while True:
    if mode == "chatters":
        os.write(1, b".")
    time.sleep(0.05)
"""

DRIVER = r"""
import json, os, signal, sys
sys.path.insert(0, sys.argv[1])
import tty_driver
program, events, arm = sys.argv[2], json.load(sys.stdin), sys.argv[3]
alarm, wait_s = float(sys.argv[4]), float(sys.argv[5])
if wait_s:
    tty_driver.WAIT_S = wait_s


class Interrupted(BaseException):
    pass


def interrupt(signum, frame):
    raise Interrupted()


def alarm_on_entry(owner, name):
    real = getattr(owner, name)

    def armed(*args, **kwargs):
        signal.setitimer(signal.ITIMER_REAL, alarm)
        return real(*args, **kwargs)
    setattr(owner, name, armed)


if arm == "finish":
    alarm_on_entry(tty_driver._Capture, "finish")
elif arm == "reap":
    alarm_on_entry(tty_driver, "_reap")
signal.signal(signal.SIGALRM, interrupt)
before = len(os.listdir("/dev/fd"))
result = {"error": ""}
try:
    result["output"] = tty_driver.run(program, events, startup_drain=0).decode("latin-1")
    result["outcome"] = "returned"
except Interrupted:
    result["outcome"] = "interrupted"
except AssertionError as e:
    result["outcome"] = "failed"
    result["error"] = str(e)
signal.setitimer(signal.ITIMER_REAL, 0)
try:
    pid, _ = os.waitpid(-1, os.WNOHANG)
    result["program"] = "running" if pid == 0 else "exited, not reaped"
except ChildProcessError:
    result["program"] = "reaped"
result["fds_left_open"] = len(os.listdir("/dev/fd")) - before
print(json.dumps(result))
"""

INHERITED_IGNORED = ["SIGHUP", "SIGINT", "SIGQUIT", "SIGTERM", "SIGPIPE", "SIGTSTP", "SIGTTIN", "SIGTTOU",
                     "SIGALRM", "SIGUSR1", "SIGUSR2"]
INHERITED_BLOCKED = ["SIGHUP", "SIGINT", "SIGQUIT", "SIGTERM", "SIGPIPE", "SIGCONT", "SIGTSTP", "SIGWINCH",
                     "SIGCHLD", "SIGALRM", "SIGUSR1"]

SIGNAL_PROBE = r"""
import signal, sys
ignored = [name for name in sys.argv[1:] if signal.getsignal(getattr(signal, name)) == signal.SIG_IGN]
blocked = sorted(sig.name for sig in signal.pthread_sigmask(signal.SIG_BLOCK, []))
print("ignored=%s blocked=%s probe-done" % (ignored, blocked), flush=True)
"""

UNDER_INHERITED_SIGNALS = r"""
import json, os, signal, sys, time
sys.path[:0] = [sys.argv[1], os.path.join(sys.argv[1], "cases")]
import tty_driver
what, subject, ignored, blocked = sys.argv[2], sys.argv[3], json.loads(sys.argv[4]), json.loads(sys.argv[5])
for name in ignored:
    signal.signal(getattr(signal, name), signal.SIG_IGN)
signal.pthread_sigmask(signal.SIG_BLOCK, [getattr(signal, name) for name in blocked])
result = {"outcome": "returned", "error": "", "output": ""}
started = time.monotonic()
try:
    if what == "probe":
        seen_by_python = [name for name in ignored if name != "SIGPIPE"]
        dispositions = tty_driver.run(
            sys.executable, ["waitbytes:probe-done:10"], startup_drain=0, permission=None, base_url=None,
            extra_args=["-I", subject] + seen_by_python)
        broken_pipe = tty_driver.run(
            "/bin/sh", ["waitbytes:pipe-probe:10"], startup_drain=0, permission=None, base_url=None,
            extra_args=["-c", "echo pipe-probe; kill -s PIPE $$; echo pipe=kept"])
        result["output"] = (dispositions + broken_pipe).decode("latin-1")
    elif what == "headless":
        tty_driver.run(subject, [], extra_args=["-p", "hi"])
    elif what == "sigcont":
        import test_terminal_compat
        test_terminal_compat.test_sigcont_restores_raw_input_after_shell_cooked_the_tty(subject)
except (AssertionError, RuntimeError) as e:
    result["outcome"] = "failed"
    result["error"] = str(e)
result["seconds"] = round(time.monotonic() - started, 1)
print(json.dumps(result))
"""


def _program(mode):
    if IS_WINDOWS:
        raise SkipTest("the POSIX pty driver; ConPTY has its own")
    d = case_tmpdir("cc-tty-program-")
    script = os.path.join(d, "program.py")
    with open(script, "w", encoding="utf-8") as f:
        f.write(PROGRAM)
    path = os.path.join(d, "program")
    with open(path, "w", encoding="utf-8") as f:
        f.write(f"#!/bin/sh\nexec {shlex.quote(sys.executable)} -I {shlex.quote(script)} {mode} "
                f"{PASTE_BYTES} {WRITTEN_BEFORE_READING} {PROGRAM_LIMIT_S}\n")
    os.chmod(path, 0o755)
    return path


def _run_in_a_fresh_process(mode, events, arm="", alarm=0.0, wait_s=0.0):
    argv = [sys.executable, "-I", "-c", DRIVER, TTY_DIR, _program(mode), arm, str(alarm), str(wait_s)]
    try:
        out = subprocess.run(argv, input=json.dumps(events), capture_output=True, text=True, timeout=DRIVER_LIMIT_S)
    except subprocess.TimeoutExpired:
        raise AssertionError(f"the driver hung: it did not return within {DRIVER_LIMIT_S}s (#569)") from None
    assert out.returncode == 0, out.stderr
    return json.loads(out.stdout)


def _signal_probe():
    script = os.path.join(case_tmpdir("cc-tty-signal-probe-"), "probe.py")
    with open(script, "w", encoding="utf-8") as f:
        f.write(SIGNAL_PROBE)
    return script


def _run_under_inherited_signals(what, subject):
    if IS_WINDOWS:
        raise SkipTest("signal dispositions and masks are inherited by POSIX children only")
    argv = [sys.executable, "-I", "-c", UNDER_INHERITED_SIGNALS, TTY_DIR, what, subject,
            json.dumps(INHERITED_IGNORED), json.dumps(INHERITED_BLOCKED)]
    try:
        out = subprocess.run(argv, capture_output=True, text=True, timeout=DRIVER_LIMIT_S)
    except subprocess.TimeoutExpired:
        raise AssertionError(f"the driver did not return within {DRIVER_LIMIT_S}s") from None
    assert out.returncode == 0, out.stderr
    return json.loads(out.stdout)


def _assert_nothing_left(result):
    assert result["program"] == "reaped", result
    assert result["fds_left_open"] == 0, result


def test_a_write_keeps_reading_what_the_program_writes_before_its_first_read(bin_path):
    result = _run_in_a_fresh_process(
        "writes-before-reading", ["waitbytes:ready:10", "raw:" + "y" * PASTE_BYTES, f"waitbytes:got {PASTE_BYTES}:10"])
    assert result["outcome"] == "returned", result
    assert result["output"].count(".") == WRITTEN_BEFORE_READING, result["output"][-200:]
    _assert_nothing_left(result)


def test_a_write_the_program_never_reads_fails_the_case_instead_of_hanging(bin_path):
    result = _run_in_a_fresh_process("lingers", ["waitbytes:ready:10", "raw:" + "y" * PASTE_BYTES], wait_s=1.0)
    assert result["outcome"] == "failed", result
    assert f"of {PASTE_BYTES} bytes written to its terminal within 1.0s" in result["error"], result
    _assert_nothing_left(result)


def test_a_case_that_fails_while_the_program_waits_to_write_leaves_nothing_behind(bin_path):
    result = _run_in_a_fresh_process("floods", ["waitbytes:ready:10", "waitbytes:never printed:0.3"])
    assert result["outcome"] == "failed", result
    _assert_nothing_left(result)


def test_a_case_interrupted_while_the_last_output_is_collected_leaves_nothing_behind(bin_path):
    result = _run_in_a_fresh_process("chatters", ["waitbytes:ready:10"], arm="finish", alarm=0.5)
    assert result["outcome"] == "interrupted", result
    _assert_nothing_left(result)


def test_a_case_interrupted_while_the_program_is_given_time_to_exit_leaves_nothing_behind(bin_path):
    result = _run_in_a_fresh_process("lingers", ["waitbytes:ready:10"], arm="reap", alarm=0.5)
    assert result["outcome"] == "interrupted", result
    _assert_nothing_left(result)


def test_input_marks_leave_the_output_and_are_found_when_split_across_reads(bin_path):
    from tty_driver import _InputMarks
    stream = b"ab\x1b]7717;input-taken;12;24;80\x07cd\x1b]0;title\x07\x1b]7717;input-taken;345;24;60\x07"
    for cut in range(len(stream) + 1):
        marks = _InputMarks()
        out = marks.feed(stream[:cut], 0)
        out += marks.feed(stream[cut:], len(out))
        out += marks.flush()
        assert out == b"abcd\x1b]0;title\x07", (cut, out)
        assert marks.seen == [(2, 12, (24, 80)), (14, 345, (24, 60))], (cut, marks.seen)
        assert marks.caught_up(345, (24, 60), 14), cut
        assert not marks.caught_up(346, (24, 60)) and not marks.caught_up(0, (24, 60), 15), cut
        assert not marks.caught_up(0, (24, 80)), cut


def test_the_program_starts_with_default_signals_whatever_the_runner_inherited(bin_path):
    result = _run_under_inherited_signals("probe", _signal_probe())
    assert result["outcome"] == "returned", result
    assert "ignored=[] blocked=[] probe-done" in result["output"], result["output"]
    assert "pipe-probe" in result["output"] and "pipe=kept" not in result["output"], result["output"]


def test_sigcont_reaches_the_program_when_the_runner_inherited_it_blocked(bin_path):
    result = _run_under_inherited_signals("sigcont", os.path.abspath(bin_path))
    assert result["outcome"] == "returned", result


def test_closing_the_terminal_ends_a_headless_run_when_the_runner_inherited_sighup_ignored(bin_path):
    result = _run_under_inherited_signals("headless", os.path.abspath(bin_path))
    assert result["outcome"] == "returned", result
