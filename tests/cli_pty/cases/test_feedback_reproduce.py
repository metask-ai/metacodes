import glob
import http.server
import json
import os
import shutil
import socketserver
import subprocess
import threading
import time
import zipfile

from pty_cli import IS_WINDOWS, SkipTest, case_tmpdir, cli, isolated_env

EXE = ".exe" if IS_WINDOWS else ""


def _install_with_stub(bin_path):
    beside = os.path.dirname(os.path.abspath(bin_path))
    install = case_tmpdir("cc-cli-feedback-bin-")
    launcher = os.path.join(install, "metacodes" + EXE)
    shutil.copy2(os.path.abspath(bin_path), launcher)
    shutil.copy2(os.path.join(beside, "metacodes-runner" + EXE), os.path.join(install, "metacodes-runner" + EXE))
    shutil.copy2(os.path.join(beside, "tui_stub" + EXE), os.path.join(install, "metacodes-tui" + EXE))
    return launcher, os.path.join(install, "tui.log")


def test_reproduce_restores_a_reported_session_and_hands_it_to_the_interface(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the hand-over is driven over a POSIX pty here")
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
    session_id = done.stderr.split("Restored as session ", 1)[1].split(" ", 1)[0]
    restored = glob.glob(os.path.join(state, "projects", "*", session_id, "transcript.jsonl"))
    assert len(restored) == 1, done.stderr
    with open(restored[0], encoding="utf-8") as handle:
        assert handle.read() == transcript

    launcher, log = _install_with_stub(bin_path)
    handoff = case_tmpdir("cc-cli-feedback-handoff-")
    handed = isolated_env(None, {
        "HOME": state, "METACODES_HOME": state, "METASK_API_KEY": "tty-dummy-key", "METACODES_NO_UPDATE_CHECK": "1",
        "TMPDIR": handoff, "TEMP": handoff, "TMP": handoff,
        "METACODES_TUI_STUB_LOG": log, "METACODES_TUI_STUB_EXIT": "0", "METACODES_TUI": None,
    })
    code, out = cli(launcher, ["feedback", "reproduce", bundle], handed, [], cwd=project)
    text = out.decode("utf-8", "replace")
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


def test_failed_reproduce_does_not_open_an_unwritten_handoff_fifo(bin_path):
    if os.name != "posix":
        return
    import signal
    state = case_tmpdir("cc-cli-feedback-failed-")
    handoff = case_tmpdir("cc-cli-feedback-failed-handoff-")
    arrived = threading.Event()
    reply = threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            arrived.set()
            if reply.wait(15):
                self.send_error(404)

        def log_message(self, *args):
            pass

    with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler) as service:
        service.daemon_threads = True
        worker = threading.Thread(target=service.serve_forever, daemon=True)
        worker.start()
        env = dict(os.environ, METACODES_HOME=state, HOME=state, TMPDIR=handoff,
                   METACODES_FEEDBACK_URL="http://127.0.0.1:%d" % service.server_address[1],
                   METACODES_FEEDBACK_TOKEN="test-token")
        proc = None
        try:
            proc = subprocess.Popen([os.path.abspath(bin_path), "feedback", "reproduce", "FB-20261203-ABCDEFGH"],
                                    env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
            path = os.path.join(handoff, "metacodes-restored-%d.json" % proc.pid)
            assert arrived.wait(15), "the runner never requested the report"
            os.mkfifo(path)
            reply.set()
            _, stderr = proc.communicate(timeout=10)
            assert proc.returncode != 0, stderr.decode(errors="replace")
            assert not os.path.exists(path), "failed reproduce left its handoff behind"
        finally:
            reply.set()
            if proc is not None and proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.communicate(timeout=10)
            service.shutdown()
            worker.join()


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
                if len(fields) > 3 and os.path.basename(fields[1]) in ("metacodes", "metacodes-runner") \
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
