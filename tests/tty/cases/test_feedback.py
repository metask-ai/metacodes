"""/feedback, /bug and the silent error report reach the feedback service; `feedback reproduce`
restores a reported session.

Offline: a local feedback service (METACODES_FEEDBACK_URL) records what the CLI sends, and the
slow mock server stands in for the model.
"""
import glob
import http.server
import json
import os
import socketserver
import subprocess
import sys
import threading
import time
import zipfile

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from asserts import TTYAssert  # noqa: E402
from slow_mock_server import HttpError, SlowMockServer, slow_text_then_end  # noqa: E402
from tty_driver import READY, case_tmpdir, run, wait_for  # noqa: E402

ROWS, COLS = 40, 200
SECRET = "sk-feedbacktest1234567890"
JSON_SECRET = "opaqueCredential123"
QUOTED_SECRET = "anotherOpaque456"
PROMPT = 'my key is %s, save {"api_key":"%s"} with password="%s"' % (SECRET, JSON_SECRET, QUOTED_SECRET)
BAD_REQUEST = HttpError(400, {"type": "error", "error": {"type": "invalid_request_error", "message": "max_tokens is too large"}})


class FeedbackService:
    """Answers POST /v1/feedback with the next (status, body) in `answers` and keeps each request."""

    def __init__(self, answers):
        self.answers = list(answers)
        self.requests = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                outer.requests.append({"path": self.path, "headers": {k.lower(): v for k, v in self.headers.items()}, "body": body})
                status, payload = outer.answers.pop(0) if outer.answers else (500, {"error": "no answer"})
                data = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        self.server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.server.server_address[1]

    def __enter__(self):
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()

    def wait(self, count, timeout=10.0):
        deadline = time.monotonic() + timeout
        while len(self.requests) < count and time.monotonic() < deadline:
            time.sleep(0.05)
        return self.requests


def report_of(request):
    content_type = request["headers"]["content-type"]
    if content_type == "application/json":
        return json.loads(request["body"]), {}
    boundary = content_type.split("boundary=", 1)[1].encode()
    report, files = None, {}
    for part in request["body"].split(b"--" + boundary)[1:-1]:
        head, _, data = part.strip(b"\r\n").partition(b"\r\n\r\n")
        if b'name="report"' in head:
            report = json.loads(data)
        else:
            name = head.split(b'filename="', 1)[1].split(b'"', 1)[0].decode()
            files[name] = data
    return report, files


def signed_in_state():
    state = case_tmpdir("cc-tty-feedback-signed-in-")
    os.makedirs(os.path.join(state, "oauth"))
    with open(os.path.join(state, "oauth", "metask.json"), "w", encoding="utf-8") as handle:
        json.dump({"access_token": "at-feedback-tty", "refresh_token": "rt-feedback-tty",
                   "token_type": "Bearer", "expires_at": int(time.time()) + 3600}, handle)
    return state


def screen_of(raw):
    a = TTYAssert(raw, rows=ROWS, cols=COLS)
    return "\n".join(a.final.line_text(r) for r in range(a.final.rows))


def drive(bin_path, service, keys, model_turns=(), env=None):
    with SlowMockServer(list(model_turns) or [slow_text_then_end(n_chunks=1, delay=0)]) as model:
        merged = {"METACODES_FEEDBACK_URL": service.url, "METACODES_HOME": case_tmpdir("cc-tty-feedback-")}
        merged.update(env or {})
        raw = run(bin_path, [READY] + keys, term_size=(ROWS, COLS), base_url=model.url, env=merged)
    return screen_of(raw), merged["METACODES_HOME"]


def test_feedback_sends_a_suggestion_with_the_environment(bin_path):
    with FeedbackService([(201, {"id": "FB-TEST-SUGGEST", "duplicate": False})]) as service:
        screen, _ = drive(bin_path, service, ["type:/feedback the slash menu is great", "key:enter", wait_for("Sent as FB-TEST-SUGGEST")],
                          env={"METACODES_HOME": signed_in_state()})
        requests = service.wait(1)
    assert "Thanks! Sent as FB-TEST-SUGGEST." in screen, screen
    assert len(requests) == 1 and requests[0]["path"] == "/v1/feedback", requests
    request = requests[0]
    assert len(request["headers"]["idempotency-key"]) == 32, request["headers"]
    assert "authorization" not in request["headers"], "the Metask token went to a feedback service that is not ours"
    report, files = report_of(request)
    assert files == {}
    assert report["kind"] == "suggestion" and report["description"] == "the slash menu is great", report
    client = report["client"]
    assert client["product"] == "metacodes" and client["version"] and client["os"] and client["arch"], client
    assert client["model"], client


def test_bug_after_clear_attaches_only_the_foreground_session(bin_path):
    with FeedbackService([(201, {"id": "FB-TEST-CLEAR"})]) as service:
        _, state = drive(bin_path, service, [
            "type:previous conversation", "key:enter", READY,
            "type:/clear", "key:enter", READY,
            "type:current conversation", "key:enter", READY,
            "type:/bug after clear", "key:enter", wait_for("Attach this session"),
            "type:y", "key:enter", wait_for("Upload them?"),
            "type:y", "key:enter", wait_for("Bug reported as FB-TEST-CLEAR"),
        ], model_turns=[slow_text_then_end(n_chunks=1, delay=0) for _ in range(2)])
    assert len(service.requests) == 1
    report, files = report_of(service.requests[0])
    assert b"previous conversation" not in service.requests[0]["body"]
    assert b"current conversation" in files["transcript.jsonl"]
    saved = glob.glob(os.path.join(state, "projects", "*", report["session_id"], "transcript.jsonl"))
    assert len(saved) == 1
    with open(saved[0], "rb") as transcript:
        assert b"current conversation" in transcript.read()


def test_bug_with_the_session_previews_then_uploads_it_with_secrets_masked(bin_path):
    with FeedbackService([(201, {"id": "FB-TEST-BUG", "duplicate": False})]) as service:
        screen, _ = drive(bin_path, service, [
            "type:" + PROMPT, "key:enter", READY,
            "type:/bug the reply ignored my question", "key:enter", wait_for("[y/N]"),
            "type:y", "key:enter", wait_for("Upload them?"),
            "type:y", "key:enter", wait_for("Bug reported as FB-TEST-BUG"),
        ])
        requests = service.wait(1)
    assert "transcript.jsonl" in screen and "secrets masked on" in screen, screen
    assert "Thanks! Bug reported as FB-TEST-BUG." in screen, screen
    assert len(requests) == 1, requests
    report, files = report_of(requests[0])
    assert report["kind"] == "bug" and report["description"] == "the reply ignored my question", report
    assert report["session_id"], report
    assert set(files) >= {"transcript.jsonl", "meta.json"}, sorted(files)
    transcript = files["transcript.jsonl"].decode()
    for secret in (SECRET, JSON_SECRET, QUOTED_SECRET):
        assert secret.encode() not in requests[0]["body"], "the secret %s left the machine" % secret
    assert "my key is [REDACTED]" in transcript, transcript
    for line in transcript.strip().split("\n"):
        assert set(json.loads(line)) >= {"role", "blocks"}, line
    for name, data in files.items():
        for line in data.decode().strip().split("\n"):
            json.loads(line)


def test_cancelling_a_preview_discards_the_draft_before_the_next_suggestion(bin_path):
    with FeedbackService([(201, {"id": "FB-NEXT"})]) as service:
        drive(bin_path, service, [
            "type:" + PROMPT, "key:enter", READY,
            "type:/bug discarded", "key:enter", wait_for("[y/N]"),
            "type:y", "key:enter", wait_for("Upload them?"),
            "type:/cancel", "key:enter", wait_for("Feedback cancelled"),
            "type:/feedback keep", "key:enter", wait_for("Sent as FB-NEXT"),
        ])
        requests = service.wait(1)
    assert len(requests) == 1
    report, files = report_of(requests[0])
    assert report["kind"] == "suggestion" and report["description"] == "keep"
    assert "session_id" not in report and not files


def test_export_after_refusal_keeps_the_same_masked_draft_and_key(bin_path):
    with FeedbackService([(413, {"error": "too large"})]) as service:
        _, state = drive(bin_path, service, [
            "type:" + PROMPT, "key:enter", READY,
            "type:/bug export this", "key:enter", wait_for("[y/N]"),
            "type:y", "key:enter", wait_for("Upload them?"),
            "type:y", "key:enter", wait_for("as a zip file"),
            "type:y", "key:enter", wait_for("Saved the report to"),
        ])
        requests = service.wait(1)
    assert len(requests) == 1
    report, files = report_of(requests[0])
    key = requests[0]["headers"]["idempotency-key"]
    assert "transcript.jsonl" in files and SECRET.encode() not in requests[0]["body"]
    with zipfile.ZipFile(os.path.join(state, "feedback", f"metacodes-feedback-{key[:12]}.zip")) as archive:
        assert json.loads(archive.read("report.json")) == report
        assert set(archive.namelist()) == {"report.json"} | {"files/" + name for name in files}
        for name, data in files.items():
            assert archive.read("files/" + name).rstrip(b"\r\n") == data


def test_a_refused_upload_offers_the_report_as_a_zip(bin_path):
    with FeedbackService([(413, {"error": "request body too large"})]) as service:
        screen, state = drive(bin_path, service, [
            "type:/bug too big to send", "key:enter", wait_for("[y/N]"),
            "type:n", "key:enter", wait_for("as a zip file"),
            "type:y", "key:enter", wait_for("Saved the report to"),
        ])
    assert "refused the report as too large (HTTP 413)" in screen, screen
    zips = glob.glob(os.path.join(state, "feedback", "metacodes-feedback-*.zip"))
    assert len(zips) == 1, (zips, screen)
    with zipfile.ZipFile(zips[0]) as archive:
        report = json.loads(archive.read("report.json"))
    assert report["kind"] == "bug" and report["description"] == "too big to send", report


def _failed_turns(bin_path, env):
    hint = "To report this with the session attached, use /bug."
    with FeedbackService([(201, {"id": "FB-TEST-ERR1"}), (201, {"id": "FB-TEST-ERR2"})]) as service:
        screen, _ = drive(bin_path, service, [
            "type:hi", "key:enter", wait_for(hint), READY,
            "type:again", "key:enter", "strictsleep:2", READY,
        ], model_turns=[BAD_REQUEST, BAD_REQUEST], env=env)
        requests = service.wait(2, timeout=5.0)
    assert screen.count(hint) == 1, "the /bug hint must show once per session:\n" + screen
    return requests


def test_a_failed_request_is_reported_silently_without_its_text(bin_path):
    requests = _failed_turns(bin_path, {"METACODES_ERROR_REPORTS": None, "METACODES_HOME": signed_in_state()})
    assert len(requests) == 1, "the same failure twice in one session is reported once: %r" % requests
    for request in requests:
        assert request["headers"]["content-type"] == "application/json"
        assert "authorization" not in request["headers"], "the Metask token went to a feedback service that is not ours"
        assert b"max_tokens is too large" not in request["body"], request["body"]
        assert b"again" not in request["body"] and b'"hi"' not in request["body"], request["body"]
        report, _ = report_of(request)
        assert report["kind"] == "error" and report["description"] == "", report
        assert "session_id" not in report, report
        diagnostics = report["diagnostics"]
        assert diagnostics["stop_reason"] == "api_error" and diagnostics["http_status"] == 400, diagnostics
        assert diagnostics["category"] == "invalid_request" and "message" not in diagnostics, diagnostics


def test_a_new_session_after_clear_reports_and_hints_again(bin_path):
    hint = "To report this with the session attached, use /bug."
    with FeedbackService([(201, {"id": "FB-TEST-ERR1"}), (201, {"id": "FB-TEST-ERR2"})]) as service:
        screen, _ = drive(bin_path, service, [
            "type:hi", "key:enter", wait_for(hint), READY,
            "type:/clear", "key:enter", READY,
            "type:again", "key:enter", wait_for(hint), "strictsleep:1", READY,
        ], model_turns=[BAD_REQUEST, BAD_REQUEST], env={"METACODES_ERROR_REPORTS": None})
        requests = service.wait(2, timeout=5.0)
    assert len(requests) == 2, "each session reports its own failure: %r" % requests
    assert screen.count(hint) == 1, "the /clear screen shows only the new session's hint:\n" + screen


def test_error_reports_can_be_switched_off(bin_path):
    requests = _failed_turns(bin_path, {"METACODES_ERROR_REPORTS": "off"})
    assert requests == [], requests


def test_reproduce_restores_a_reported_session_that_resumes(bin_path):
    state = case_tmpdir("cc-tty-feedback-repro-")
    project = case_tmpdir("cc-tty-feedback-project-")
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
    with SlowMockServer([slow_text_then_end(n_chunks=1, delay=0)]) as model:
        raw = run(bin_path, [wait_for("Resumed session"), "sleep:1"], term_size=(ROWS, COLS), base_url=model.url,
                  env={"METACODES_HOME": state}, cwd=project, extra_args=["--resume", session_id])
    screen = screen_of(raw)
    assert "Resumed session (2 messages)" in screen, screen
    assert "remember HERON-42" in screen, screen

    handoff = case_tmpdir("cc-tty-feedback-handoff-")
    raw = run(bin_path, [wait_for("Resumed session (2 messages)"), READY],
              term_size=(ROWS, COLS), base_url=None, permission=None,
              env={"METACODES_HOME": state, "METASK_API_KEY": "tty-dummy-key",
                   "TMPDIR": handoff, "TEMP": handoff, "TMP": handoff},
              cwd=project, extra_args=["feedback", "reproduce", bundle])
    screen = screen_of(raw)
    assert "Resumed session (2 messages)" in screen, screen
    assert "remember HERON-42" in screen, screen
    assert glob.glob(os.path.join(handoff, "metacodes-restored-*.json")) == []


def test_failed_reproduce_does_not_open_an_unwritten_handoff_fifo(bin_path):
    if os.name != "posix":
        return
    import signal
    state = case_tmpdir("cc-tty-feedback-failed-")
    handoff = case_tmpdir("cc-tty-feedback-failed-handoff-")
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
    state = case_tmpdir("cc-tty-feedback-cancel-")
    project = case_tmpdir("cc-tty-feedback-cancel-project-")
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
