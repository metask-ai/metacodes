"""Loopback ThreadingHTTPServer with a bounded accept() timeout.

On Linux, ``selector.select()`` can report a listening socket readable for a
client connection that aborts (RST) before ``accept()`` runs. When the
listening socket is in default blocking mode, ``accept()`` inside
``serve_forever()`` blocks indefinitely and deadlocks ``server.shutdown()``
during ``unittest.TestCase.doCleanups()``.

Setting a non-zero timeout on the listening socket bounds ``accept()``: on a
spurious wakeup or aborted handshake, ``accept()`` raises ``TimeoutError`` (an
``OSError``), ``BaseServer._handle_request_noblock()`` returns to
``serve_forever()``, and ``shutdown()`` completes promptly. Because the timeout
is non-zero, Python's ``socket.accept()`` still returns accepted client sockets
in blocking mode.
"""

from __future__ import annotations

from http.server import ThreadingHTTPServer

DEFAULT_ACCEPT_TIMEOUT = 0.5


class BoundedThreadingHTTPServer(ThreadingHTTPServer):
    """ThreadingHTTPServer whose listening socket has a bounded accept timeout."""

    daemon_threads = True
    accept_timeout = DEFAULT_ACCEPT_TIMEOUT

    def server_bind(self) -> None:
        super().server_bind()
        self.socket.settimeout(self.accept_timeout)
