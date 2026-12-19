import os
import re
import signal
import sys
import time

from pty_cli import IS_WINDOWS, SkipTest, case_tmpdir, cli


def _python(code):
    return sys.executable, ["-I", "-c", code], {"PATH": os.environ.get("PATH", "/usr/bin:/bin")}


def _helper_pid(data):
    found = re.search(rb"helper-pid (\d+)", data)
    assert found, f"the child did not print its pid: {data!r}"
    return int(found.group(1))


def test_cli_helper_reports_an_exit_0_with_the_whole_output(bin_path):
    if IS_WINDOWS:
        raise SkipTest("cli drives a POSIX pty")
    code, out = cli(*_python("print('helper says ok')"), [])
    assert code == 0, f"exit {code}: {out!r}"
    assert b"helper says ok" in out, out


def test_cli_helper_starts_the_child_with_default_signals_whatever_the_runner_inherited(bin_path):
    if IS_WINDOWS:
        raise SkipTest("cli drives a POSIX pty")
    probe = _python(
        "import signal\n"
        "print('hup-ignored=%s blocked=%s' % (signal.getsignal(signal.SIGHUP) == signal.SIG_IGN,\n"
        "                                    sorted(signal.pthread_sigmask(signal.SIG_BLOCK, []))))\n")
    disposition = signal.signal(signal.SIGHUP, signal.SIG_IGN)
    mask = signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGUSR1])
    try:
        code, out = cli(*probe, [])
        assert code == 0, f"exit {code}: {out!r}"
        assert b"hup-ignored=False blocked=[]" in out, out
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
        signal.signal(signal.SIGHUP, disposition)


def test_cli_helper_reports_a_nonzero_exit_that_comes_after_the_last_line(bin_path):
    if IS_WINDOWS:
        raise SkipTest("cli drives a POSIX pty")
    code, out = cli(*_python("import sys, time\nprint('helper fails', flush=True)\ntime.sleep(0.3)\nsys.exit(7)"), [])
    assert code == 7, f"exit {code}: {out!r}"
    assert b"helper fails" in out, out


def test_cli_helper_reaps_a_child_that_outlives_its_pty(bin_path):
    if IS_WINDOWS:
        raise SkipTest("cli drives a POSIX pty")
    code, out = cli(*_python(
        "import os, time\n"
        "print('closing the pty', flush=True)\n"
        "time.sleep(0.3)\n"
        "for fd in (0, 1, 2):\n"
        "    os.close(fd)\n"
        "time.sleep(1.0)\n"
        "os._exit(3)\n"), [])
    assert code == 3, f"exit {code}: {out!r}"
    assert b"closing the pty" in out, out


def test_cli_helper_fails_a_child_still_running_at_the_deadline_and_reaps_it(bin_path):
    if IS_WINDOWS:
        raise SkipTest("cli drives a POSIX pty")
    started = time.monotonic()
    try:
        code, out = cli(*_python("import os, time\nprint('helper-pid', os.getpid(), flush=True)\ntime.sleep(60)"), [], timeout=2.0)
    except AssertionError as failure:
        message = str(failure)
    else:
        try:
            os.waitpid(_helper_pid(out), 0)
        except (AssertionError, OSError):
            pass
        raise AssertionError(f"a child still running at the deadline came back as exit {code}: {out!r}")
    assert time.monotonic() - started < 10, "the deadline did not end the wait"
    assert "still running after 2.0s, killed" in message, message
    try:
        left = os.waitpid(_helper_pid(message.encode()), os.WNOHANG)
    except ChildProcessError:
        left = None
    assert left is None, f"the killed child was not reaped: waitpid gave {left}"


def test_cli_helper_ends_a_child_whose_binary_cannot_start_and_reports_why(bin_path):
    if IS_WINDOWS:
        raise SkipTest("cli drives a POSIX pty")
    missing = os.path.join(case_tmpdir("cli-missing-"), "no-such-metacodes")
    code, out = cli(missing, [], {"PATH": os.environ.get("PATH", "/usr/bin:/bin")}, [])
    lines = out.replace(b"\r\n", b"\n").splitlines()
    assert code == 127, f"exit {code}: {out!r}"
    assert len(lines) == 1 and lines[0].startswith(b"cannot start ") and b"No such file or directory" in lines[0], \
        f"the child wrote more than its exec error, so it went on running the harness: {out!r}"


def test_cli_helper_ends_a_child_whose_setup_fails_before_exec_and_reports_why(bin_path):
    if IS_WINDOWS:
        raise SkipTest("cli drives a POSIX pty")

    def refuse():
        raise RuntimeError("setup refused")
    code, out = cli(sys.executable, ["-I", "-c", "print('ran')"], {"PATH": os.environ.get("PATH", "/usr/bin:/bin")},
                    [], before_exec=refuse)
    lines = out.replace(b"\r\n", b"\n").splitlines()
    assert code == 127, f"exit {code}: {out!r}"
    assert lines == [f"cannot start {sys.executable}: setup refused".encode()], \
        f"the child went on past its failed setup: {out!r}"
