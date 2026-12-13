import base64
import os
import shlex
import sys

from tty_driver import IS_WINDOWS, READY, case_tmpdir, run, wait_for
from asserts import TTYAssert

MOUSE_ON = b"\x1b[?1002h\x1b[?1006h"
CURSOR_QUERY = b"\x1b[6n"
ENV = {"TERM": "xterm-256color", "SSH_CONNECTION": "10.0.0.1 22 10.0.0.2 22"}
PROBE_WAIT = (
    "import os, sys, time\n"
    "pid_file, deadline = sys.argv[1], time.monotonic() + 20.0\n"
    "pid = None\n"
    "while time.monotonic() < deadline:\n"
    "    try:\n"
    "        with open(pid_file) as f:\n"
    "            text = f.read().strip()\n"
    "        if text:\n"
    "            pid = int(text)\n"
    "            break\n"
    "    except FileNotFoundError:\n"
    "        pass\n"
    "    time.sleep(0.02)\n"
    "if pid is None:\n"
    "    print('tmux probe did not run')\n"
    "    sys.exit(1)\n"
    "while time.monotonic() < deadline:\n"
    "    try:\n"
    "        os.kill(pid, 0)\n"
    "    except (ProcessLookupError, PermissionError):\n"
    "        print('SELECTME-43')\n"
    "        sys.exit(0)\n"
    "    time.sleep(0.02)\n"
    "print('tmux probe was not reaped')\n"
    "sys.exit(1)\n"
)


def _osc52(text):
    return b"\x1b]52;c;" + base64.b64encode(text.encode()) + b"\x07"


def _mouse_on(env):
    home = case_tmpdir("cc-tty-mouse-home-")
    os.makedirs(os.path.join(home, ".metacodes"), exist_ok=True)
    with open(os.path.join(home, ".metacodes", "config.json"), "w") as f:
        f.write('{"mouse": true}')
    return {**env, "HOME": home, "METACODES_HOME": None, "METACODES_NO_MOUSE": None}


def test_dragging_over_text_copies_it_to_the_clipboard(bin_path):
    if IS_WINDOWS:
        return
    raw = run(bin_path, [
        READY, "type:!echo SELECTME-42", "key:enter", "waitline:⎿  SELECTME-42:30",
        "select:SELECTME-42:20", wait_for("Sent 11 chars to the terminal's clipboard", 10),
    ], env=_mouse_on(ENV))
    assert MOUSE_ON in raw
    assert _osc52("SELECTME-42") in raw, raw[-2000:]


def test_the_mouse_setting_turns_mouse_reporting_on_without_any_preview_flag(bin_path):
    if IS_WINDOWS:
        return
    for args in ([], ["--no-preview"]):
        raw = run(bin_path, [READY, "raw:\\x1b[<0;3;2M", "strictsleep:0.3"], extra_args=args, env=_mouse_on(ENV))
        assert MOUSE_ON in raw, args
        assert CURSOR_QUERY in raw, args


def _fake_tmux(set_clipboard):
    tools = case_tmpdir("cc-tty-fake-tmux-")
    pid_file = os.path.join(tools, "tmux.pid")
    tmp_file = pid_file + ".tmp"
    tmux = os.path.join(tools, "tmux")
    with open(tmux, "w") as f:
        f.write(
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$$\" > {shlex.quote(tmp_file)} && mv {shlex.quote(tmp_file)} {shlex.quote(pid_file)}\n"
            f"echo {shlex.quote(set_clipboard)}\n"
        )
    os.chmod(tmux, 0o755)
    wait = os.path.join(tools, "wait-tmux-probe")
    with open(wait, "w") as f:
        f.write(
            "#!/bin/sh\n"
            f"exec {shlex.quote(sys.executable)} -I -c {shlex.quote(PROBE_WAIT)} {shlex.quote(pid_file)}\n"
        )
    os.chmod(wait, 0o755)
    return _mouse_on({**ENV, "TMUX": "/tmp/cc-tty-fake-tmux,1,0", "PATH": tools + os.pathsep + os.environ.get("PATH", "")})


def test_inside_a_tmux_that_drops_osc_52_the_copy_notice_says_how_to_let_it_through(bin_path):
    if IS_WINDOWS:
        return
    for set_clipboard, notice in (("external", "! tmux did not pass it on: set-clipboard on"),
                                  ("on", "Sent 11 chars to the terminal's clipboard")):
        raw = run(bin_path, [
            READY, "type:!wait-tmux-probe", "key:enter", "waitline:⎿  SELECTME-43:30",
            "select:SELECTME-43:20", wait_for(notice, 10),
        ], env=_fake_tmux(set_clipboard))
        a = TTYAssert(raw)
        if a.final.find_row(notice) is None:
            a._fail(f"set-clipboard {set_clipboard}: the copy notice is not {notice!r}")
        assert _osc52("SELECTME-43") in raw, set_clipboard
