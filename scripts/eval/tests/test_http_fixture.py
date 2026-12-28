"""Tests for bounded accept() timeouts on evaluation HTTP fixtures."""

from __future__ import annotations

import socket
import threading
import time
import unittest
import urllib.request
from http.server import BaseHTTPRequestHandler
from unittest import mock

from scripts.eval.tests.http_fixture import BoundedThreadingHTTPServer, DEFAULT_ACCEPT_TIMEOUT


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

    def test_server_bind_skips_reverse_dns_lookup(self):
        with mock.patch("socket.getfqdn", side_effect=AssertionError("unexpected reverse DNS lookup")):
            http = BoundedThreadingHTTPServer(("127.0.0.1", 0), _OkHandler)
            self.addCleanup(http.server_close)
            self.assertEqual(http.server_name, "127.0.0.1")
            self.assertEqual(http.server_port, http.server_address[1])


if __name__ == "__main__":
    unittest.main()
