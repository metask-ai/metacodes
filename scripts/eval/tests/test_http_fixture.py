"""Tests for bounded accept() timeouts on evaluation HTTP fixtures."""

from __future__ import annotations

import socket
import tempfile
import threading
import time
import unittest
import urllib.request
from http.server import BaseHTTPRequestHandler
from pathlib import Path

from scripts.eval.harbor import download_cache
from scripts.eval.harbor.bench import data
from scripts.eval.harbor.bench.runner import RunManager
from scripts.eval.harbor.bench.workbench import Workbench
from scripts.eval.harbor.viewer import server as viewer_server
from scripts.eval.tests.http_fixture import BoundedThreadingHTTPServer, DEFAULT_ACCEPT_TIMEOUT
from scripts.eval.tests.test_bench_setup import release_fixture


class _OkHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"ok"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


class BoundedHttpFixtureTest(unittest.TestCase):
    def test_listening_socket_has_finite_timeout_and_accepted_socket_is_blocking(self):
        accepted_timeouts: list[float | None] = []

        class RecordingServer(BoundedThreadingHTTPServer):
            def get_request(self):
                conn, addr = super().get_request()
                accepted_timeouts.append(conn.gettimeout())
                return conn, addr

        http = RecordingServer(("127.0.0.1", 0), _OkHandler)
        threading.Thread(target=http.serve_forever, daemon=True).start()
        self.addCleanup(http.server_close)
        self.addCleanup(http.shutdown)

        self.assertEqual(http.socket.gettimeout(), DEFAULT_ACCEPT_TIMEOUT)
        with urllib.request.urlopen(f"http://127.0.0.1:{http.server_port}/", timeout=5) as resp:
            self.assertEqual(resp.read(), b"ok")
        self.assertEqual(accepted_timeouts, [None])

    def test_shutdown_exits_promptly_after_accept_timeout_or_abrupt_client_close(self):
        accept_entered = threading.Event()
        real_socket_timeout = 0.05

        class SpuriousWakeupServer(BoundedThreadingHTTPServer):
            accept_timeout = real_socket_timeout

            def get_request(self):
                accept_entered.set()
                return super().get_request()

        http = SpuriousWakeupServer(("127.0.0.1", 0), _OkHandler)
        thread = threading.Thread(target=http.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        self.addCleanup(http.server_close)

        # Simulate an aborted client connection (connect + immediate close without HTTP request).
        sock = socket.create_connection(("127.0.0.1", http.server_port), timeout=5)
        sock.close()
        self.assertTrue(accept_entered.wait(timeout=2.0))

        # Also directly simulate selector returning readable with no pending connection:
        # _handle_request_noblock() must time out cleanly instead of blocking forever.
        start = time.monotonic()
        http._handle_request_noblock()
        self.assertLess(time.monotonic() - start, 2.0)

        shutdown_start = time.monotonic()
        http.shutdown()
        thread.join(timeout=2.0)
        self.assertFalse(thread.is_alive())
        self.assertLess(time.monotonic() - shutdown_start, 2.0)

    def test_release_viewer_and_download_cache_servers_bound_accept_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rel, _ = release_fixture(root / "release")
            self.addCleanup(rel.server_close)
            self.addCleanup(rel.shutdown)
            self.assertIsNotNone(rel.socket.gettimeout())
            self.assertGreater(rel.socket.gettimeout(), 0)

            cfg = root / "workbench.json"
            cfg.write_text("{}", encoding="utf-8")
            manager = RunManager(root / "jobs", cfg)
            viewer = viewer_server.make_server(Workbench(data.Library([manager.jobs_dir]), manager), "127.0.0.1", 0)
            self.addCleanup(viewer.server_close)
            self.assertIsNotNone(viewer.socket.gettimeout())
            self.assertGreater(viewer.socket.gettimeout(), 0)

            cache = download_cache.DownloadCache(root / "cache", {})
            self.addCleanup(cache.server.server_close)
            self.assertIsNotNone(cache.server.socket.gettimeout())
            self.assertGreater(cache.server.socket.gettimeout(), 0)

    def test_stop_listening_joins_accept_thread_before_closing_fd(self):
        from scripts.eval.harbor.bench.egress import stop_listening

        listener = socket.socket()
        listener.bind(("127.0.0.1", 0))
        listener.listen(4)
        listener.settimeout(0.05)
        stop = threading.Event()
        exited_while_fd_open: list[bool] = []

        def serve():
            while not stop.is_set():
                try:
                    conn, _ = listener.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                conn.close()
            exited_while_fd_open.append(listener.fileno() != -1)

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        stop_listening(listener, stop, thread)
        self.assertFalse(thread.is_alive())
        self.assertEqual(listener.fileno(), -1)
        self.assertEqual(exited_while_fd_open, [True])


if __name__ == "__main__":
    unittest.main()
