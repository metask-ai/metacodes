"""Capture actual provider POST bodies for serve and --web using the repository's offline cassette."""

import argparse
import contextlib
from datetime import datetime, timezone
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import queue
import re
import shutil
import signal
import subprocess
import threading
import time

import daemon_mock_provider as mock


class Recorder(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.requests.put((self.path, body))
        stream = mock.answer(body)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(stream)))
        self.end_headers()
        self.wfile.write(stream)

    def log_message(self, *args):
        pass


@contextlib.contextmanager
def fixture(path):
    path.mkdir(mode=0o700, exist_ok=False)
    try:
        for child in ("home", "state", "project"):
            (path / child).mkdir()
        (path / "project" / "CLAUDE.md").write_text("Use the fixture project conventions.\n")
        yield
    finally:
        shutil.rmtree(path)


def wait_until(check, process, name):
    deadline = time.monotonic() + 45
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"host exited while waiting for {name}: {process.returncode}")
        result = check()
        if result:
            return result
        time.sleep(0.05)
    raise TimeoutError(name)


def call(port, method, route, value=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request(method, route, json.dumps(value) if value is not None else None,
                     {"Content-Type": "application/json", "Origin": f"http://127.0.0.1:{port}"})
        res = conn.getresponse()
        body = res.read()
        if res.status != 200:
            raise RuntimeError(f"{route} returned {res.status}: {body!r}")
        return json.loads(body)
    finally:
        conn.close()


def capture(binary, surface, root, output, server):
    output.mkdir(parents=True, exist_ok=False)
    with fixture(root):
        staged = root / "metacodes"
        shutil.copy2(binary, staged)
        env = {"PATH": os.environ["PATH"], "TZ": "UTC", "LC_ALL": "C",
               "HOME": str(root / "home"), "METACODES_HOME": str(root / "state"),
               "METACODES_NO_PROBE": "1", "METACODES_KG_AUTOSTART": "0",
               "METACODES_JEV_URL": "off", "OTEL_SDK_DISABLED": "true"}
        base_url = f"http://127.0.0.1:{server.server_port}/v1/messages"
        argv = [str(staged), surface, "0", "--api-key", "test", "--base-url", base_url]
        log_file = output / "host.log"
        with log_file.open("wb") as log:
            process = subprocess.Popen(argv, cwd=root / "project", env=env, stdin=subprocess.DEVNULL,
                                       stdout=log, stderr=subprocess.STDOUT)
            try:
                match = wait_until(lambda: re.search(rb"http://127\.0\.0\.1:(\d+)  \(Ctrl\+C to quit\)",
                                                     log_file.read_bytes()), process, "loopback listener")
                port = int(match.group(1))
                prompt = "CAPS_ASK about this fixture"
                if call(port, "POST", "/message", {"text": prompt}).get("ok") is not True:
                    raise RuntimeError("message was not accepted")
                pending = wait_until(lambda: call(port, "GET", "/state").get("pending_request_id"),
                                     process, "question")
                call(port, "POST", "/respond", {"id": pending, "answers": ["Blue"]})
                for index in (1, 2):
                    endpoint, body = server.requests.get(timeout=45)
                    if "/messages" not in endpoint or prompt.encode() not in body:
                        raise ValueError(f"unexpected provider request {index}: {endpoint}")
                    (output / f"{index}.body").write_bytes(body)
                wait_until(lambda: not call(port, "GET", "/state").get("generating", True),
                           process, "turn completion")
            finally:
                if process.poll() is None:
                    process.send_signal(signal.SIGINT)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
        if process.returncode != 0:
            raise RuntimeError(f"{surface} failed to stop cleanly: {process.returncode}")
        if not server.requests.empty():
            raise ValueError(f"unexpected extra provider request on {surface}")
        return [(output / f"{i}.body").read_bytes() for i in (1, 2)]


def compare(bins, dest, root, server):
    expected = {}
    for label, binary in bins:
        for surface in ("serve", "--web"):
            name = surface.lstrip("-")
            bodies = capture(binary, surface, root, dest / label / name, server)
            print(label, name, [hashlib.sha256(b).hexdigest() for b in bodies], flush=True)
            if label == "baseline":
                expected[name] = bodies
            elif expected[name] != bodies:
                for index, (before, after) in enumerate(zip(expected[name], bodies), 1):
                    if before != after:
                        offset = next((n for n, pair in enumerate(zip(before, after)) if pair[0] != pair[1]), min(len(before), len(after)))
                        return f"{surface} request {index} differs at byte {offset} (lengths {len(before)} and {len(after)})"
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--candidate", type=Path)
    parser.add_argument("--fixture", required=True, type=Path, help="unused absolute fixture path with an existing parent")
    args = parser.parse_args()
    output = args.output.resolve()
    root = args.fixture.resolve()
    if root.exists() or root == output or root in output.parents or output in root.parents:
        parser.error("fixture must be unused and separate from the output")
    bins = [("baseline", args.baseline.resolve(strict=True))]
    if args.candidate:
        bins.append(("candidate", args.candidate.resolve(strict=True)))
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Recorder) as server:
        server.requests = queue.Queue()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            start_date = datetime.now(timezone.utc).date()
            difference = compare(bins, output, root, server)
            if difference and datetime.now(timezone.utc).date() != start_date:
                # Current date is part of the real prompt. Retain both captures
                # and repeat the entire pair in the new UTC day.
                difference = compare(bins, output / "after-midnight", root, server)
            if difference:
                raise ValueError(difference)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main()
