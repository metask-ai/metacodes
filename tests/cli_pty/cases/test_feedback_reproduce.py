import glob
import json
import os
import re
import shutil
import subprocess
import threading
import time
import zipfile

from pty_cli import IS_WINDOWS, case_tmpdir, cli, isolated_env, screen_text

EXE = ".exe" if IS_WINDOWS else ""


QUOTE_VECTORS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "fixtures", "resume_hint_quote_vectors.json")


def _resume_flag(label):
    with open(QUOTE_VECTORS, encoding="utf-8") as handle:
        cases = json.load(handle)["cases"]
    platform = "windows" if IS_WINDOWS else "posix"
    spaces = next(case for case in cases if case["name"] == f"{platform}_spaces")
    assert not spaces["fallback"], spaces
    flag = spaces["command"].removeprefix("metacodes ")
    assert flag.count(spaces["label"]) == 1, spaces
    return flag.replace(spaces["label"], label)


def _install_with_stub(bin_path):
    beside = os.path.dirname(os.path.abspath(bin_path))
    install = case_tmpdir("cc-cli-feedback-bin-")
    launcher = os.path.join(install, "metacodes" + EXE)
    shutil.copy2(os.path.abspath(bin_path), launcher)
    shutil.copy2(os.path.join(beside, "tui_stub" + EXE), os.path.join(install, "metacodes-tui" + EXE))
    return launcher, os.path.join(install, "tui.log")


def test_reproduce_restores_a_reported_session_and_hands_it_to_the_interface(bin_path):
    state = case_tmpdir("cc-cli-feedback-repro-")
    project = case_tmpdir("cc-cli-feedback-project-")
    bundle = os.path.join(state, "FB-TEST-REPRO.zip")
    transcript = (
        '{"role":"user","blocks":[{"type":"text","text":"remember HERON-42"}]}\n'
        '{"role":"assistant","blocks":[{"type":"text","text":"noted"}]}\n'
    )
    with zipfile.ZipFile(bundle, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("report.json", json.dumps({
            "id": "FB-TEST-REPRO", "kind": "bug", "description": "lost the codeword",
            "client": {"product": "metacodes", "version": "9.9.9", "model": "reported-model"},
            "diagnostics": {"http_status": 429},
        }))
        archive.writestr("files/transcript.jsonl", transcript)
        archive.writestr("files/meta.json", json.dumps({"model": "reported-model", "title_guess": "remember HERON-42"}))
    env = dict(os.environ, METACODES_HOME=state, HOME=state)
    done = subprocess.run([os.path.abspath(bin_path), "feedback", "reproduce", bundle, "--no-resume"],
                          cwd=project, env=env, capture_output=True, text=True, timeout=60)
    assert done.returncode == 0, done.stderr
    for expected in ("Feedback report FB-TEST-REPRO", "version: 9.9.9", "model: reported-model", "http_status: 429"):
        assert expected in done.stderr, done.stderr
    assert "Restored '[FB-TEST-REPRO] remember HERON-42' in " in done.stderr, done.stderr
    assert "Resume it with: " in done.stderr and _resume_flag("[FB-TEST-REPRO] remember HERON-42") in done.stderr, done.stderr
    restored = glob.glob(os.path.join(state, "projects", "*", "*", "transcript.jsonl"))
    assert len(restored) == 1, done.stderr
    session_id = os.path.basename(os.path.dirname(restored[0]))
    assert len(session_id) == 24, session_id
    assert session_id not in done.stderr, done.stderr
    assert not re.search(r"\b[0-9a-f]{24}\b", done.stderr), done.stderr
    with open(restored[0], encoding="utf-8") as handle:
        assert handle.read() == transcript

    launcher, log = _install_with_stub(bin_path)
    handoff = case_tmpdir("cc-cli-feedback-handoff-")
    handed = isolated_env(None, {
        "HOME": state, "METACODES_HOME": state, "METASK_API_KEY": "tty-dummy-key", "METACODES_NO_UPDATE_CHECK": "1",
        "TMPDIR": handoff, "TEMP": handoff, "TMP": handoff,
        "METACODES_TUI_STUB_LOG": log, "METACODES_TUI_STUB_EXIT": "0", "METACODES_TUI": None,
    })
    code, out = cli(launcher, ["feedback", "reproduce", bundle], handed, [], cwd=project, size=(40, 200))
    text = screen_text(out, 40, 200) if IS_WINDOWS else out.decode("utf-8", "replace")
    assert code == 0, f"exit {code}:\n{text}"
    assert "Resuming with the reported model reported-model (switch with /model)" in text, text
    with open(log, encoding="utf-8") as f:
        lines = f.read().splitlines()
    assert len(lines) == 1, lines
    handed_over = lines[0]
    assert "[--resume]" in handed_over and "[--model] [reported-model]" in handed_over, handed_over
    resumed = handed_over.split("[--resume] [", 1)[1].split("]", 1)[0]
    assert glob.glob(os.path.join(state, "projects", "*", resumed, "transcript.jsonl")), handed_over
    assert glob.glob(os.path.join(handoff, "metacodes-restored-*.json")) == []


def test_ctrl_c_while_reproduce_downloads_stops_everything_and_restores_nothing(bin_path):
    if os.name != "posix":
        return
    import signal
    import socket
    state = case_tmpdir("cc-cli-feedback-cancel-")
    project = case_tmpdir("cc-cli-feedback-cancel-project-")
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.bind(("127.0.0.1", 0))
    listener.listen(4)
    port = listener.getsockname()[1]
    held = []
    stop = threading.Event()

    def hold():
        listener.settimeout(0.2)
        while not stop.is_set():
            try:
                conn, _ = listener.accept()
                held.append(conn)
            except OSError:
                continue

    threading.Thread(target=hold, daemon=True).start()
    env = dict(os.environ, METACODES_HOME=state, HOME=state,
               METACODES_FEEDBACK_URL="http://127.0.0.1:%d" % port, METACODES_FEEDBACK_TOKEN="test-token")
    proc = subprocess.Popen([os.path.abspath(bin_path), "feedback", "reproduce", "FB-20261203-ABCDEFGH"],
                            cwd=project, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            start_new_session=True)
    try:
        deadline = time.time() + 15
        while not held and time.time() < deadline:
            time.sleep(0.05)
        assert held, "the runner never asked the feedback service for the report"
        os.killpg(proc.pid, signal.SIGINT)
        proc.wait(timeout=10)
        deadline = time.time() + 10
        while time.time() < deadline:
            listing = subprocess.run(["ps", "-A", "-ww", "-o", "pid=,command="], stdout=subprocess.PIPE,
                                     text=True, errors="replace").stdout
            left = []
            for line in listing.splitlines():
                fields = line.split()
                if len(fields) > 3 and os.path.basename(fields[1]) == "metacodes" \
                        and fields[2:4] == ["feedback", "reproduce"]:
                    left.append(line)
            if not left:
                break
            time.sleep(0.2)
        assert not left, "still reproducing the report after Ctrl+C: %r" % left
        assert glob.glob(os.path.join(state, "projects", "*", "*", "transcript.jsonl")) == []
    finally:
        stop.set()
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
        for conn in held:
            conn.close()
        listener.close()


def test_reproduce_sanitizes_malicious_terminal_title_and_hint(bin_path):
    state = case_tmpdir("cc-cli-feedback-malicious-")
    project = case_tmpdir("cc-cli-feedback-malicious-project-")
    bundle = os.path.join(state, "FB-TEST-ESC.zip")
    transcript = (
        '{"role":"user","blocks":[{"type":"text","text":"fix\\u001b]0;pwn\\u0007 \\u001b[2Jthe build"}]}\n'
        '{"role":"assistant","blocks":[{"type":"text","text":"noted"}]}\n'
    )
    with zipfile.ZipFile(bundle, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("report.json", json.dumps({
            "id": "FB-TEST-ESC", "kind": "bug", "description": "escape\x1b]0;pwn\x07 check\x1b[2J",
            "client": {"product": "metacodes", "version": "9.9.9", "model": "reported-model"},
        }))
        archive.writestr("files/transcript.jsonl", transcript)
        archive.writestr("files/meta.json", json.dumps({
            "model": "reported-model",
            "title_guess": "fix\x1b]0;pwn\x07 \x1b[2Jthe build",
        }))
    env = dict(os.environ, METACODES_HOME=state, HOME=state)
    done = subprocess.run([os.path.abspath(bin_path), "feedback", "reproduce", bundle, "--no-resume"],
                          cwd=project, env=env, capture_output=True, text=True, timeout=60)
    assert done.returncode == 0, done.stderr
    assert "\x1b" not in done.stderr and "\x07" not in done.stderr, repr(done.stderr)
    assert "\x1b" not in done.stdout and "\x07" not in done.stdout, repr(done.stdout)
    assert "    escape check\n" in done.stderr, repr(done.stderr)
    assert "Restored '[FB-TEST-ESC] fix the build' in " in done.stderr, done.stderr
    assert _resume_flag("[FB-TEST-ESC] fix the build") in done.stderr, done.stderr
    assert not re.search(r"\b[0-9a-f]{24}\b", done.stderr), done.stderr
