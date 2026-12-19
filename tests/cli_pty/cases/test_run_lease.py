import glob
import json
import os
import re
import signal
import subprocess
import time

from pty_cli import SkipTest, case_tmpdir, isolated_env
from slow_mock_server import SlowMockServer, slow_text_then_end


JOURNAL = "tool-observations.jsonl"


def _require_posix():
    if os.name == "nt":
        raise SkipTest("signals and flock are POSIX; Windows has its own console-close path")


def _workspace(tag):
    home = case_tmpdir(f"cc-cli-lease-{tag}-home-")
    cwd = case_tmpdir(f"cc-cli-lease-{tag}-cwd-")
    return {"HOME": home, "METACODES_HOME": os.path.join(home, ".metacodes")}, cwd


def _session_dir(env):
    home = env["METACODES_HOME"]
    candidates = glob.glob(os.path.join(home, "agentcore", "sessions", "*")) + glob.glob(os.path.join(home, "projects", "*", "*"))
    dirs = [d for d in candidates
            if re.fullmatch(r"[0-9a-f]{24}", os.path.basename(d))
            and os.path.exists(os.path.join(d, JOURNAL))]
    assert len(dirs) == 1, f"expected one session with a journal: {dirs}"
    return dirs[0]


def _events(session_dir):
    with open(os.path.join(session_dir, JOURNAL), encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


def test_nohup_keeps_a_headless_run_through_a_hangup(bin_path):
    _require_posix()
    env, cwd = _workspace("nohup")
    with SlowMockServer([slow_text_then_end(n_chunks=6, delay=0.5)]) as srv:
        full_env = isolated_env(srv.url, env)
        proc = subprocess.Popen(
            [os.path.abspath(bin_path), "--permission", "bypassPermissions", "--base-url", srv.url,
             "-p", "count slowly"],
            cwd=cwd, env=full_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            preexec_fn=lambda: signal.signal(signal.SIGHUP, signal.SIG_IGN),
        )
        try:
            time.sleep(1.5)
            proc.send_signal(signal.SIGHUP)
            out, err = proc.communicate(timeout=30)
        finally:
            if proc.poll() is None:
                proc.kill()
    assert proc.returncode == 0, (proc.returncode, err.decode("utf-8", "replace"))
    assert b"tok5" in out, out
    finished = _events(_session_dir(env))[-1]["event"]["run_finished"]
    assert finished["stop_reason"] == "end_turn", finished
