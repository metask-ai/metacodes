#!/usr/bin/env python3
"""Loopback stand-in for the Anthropic Messages API, for the daemon e2e scripts.

Every POST is answered with one `end_turn` stream whose text is DAEMON_OK. A
request whose newest user text block contains SLOWGEN is held until the client
disconnects, so a script can interrupt a run while it is generating; after
60 s it is answered with HTTP 400 instead, so a lost interrupt never looks
like a finished run. Requests are served concurrently (one
daemon may drive several sessions at once). Listens on 127.0.0.1 only, on a
port the kernel picks, and writes the base URL to <url-file> once listening.

Two markers make the model call a tool, so a script can drive UI requests
(tests/e2e/frontend_capabilities_e2e.py): when the newest message is the
user's text and contains CAPS_ASK, the answer is one AskUserQuestion call;
CAPS_WRITE:<path> is one Write of <path>. The tool's result, the next
request, is answered with DAEMON_OK as usual.
"""

from __future__ import annotations

import http.server
import json
import re
import select
import socket
import socketserver
import sys
import time
from pathlib import Path

SSE = (
    b'data: {"type":"message_start","message":{"id":"m","role":"assistant","model":"x",'
    b'"usage":{"input_tokens":1,"output_tokens":0}}}\n\n'
    b'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n'
    b'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"DAEMON_OK"}}\n\n'
    b'data: {"type":"content_block_stop","index":0}\n\n'
    b'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}\n\n'
    b'data: {"type":"message_stop"}\n\n'
)

ASK_INPUT = {
    "questions": [
        {
            "question": "Favorite color?",
            "header": "Color",
            "options": [
                {"label": "Red", "description": "r"},
                {"label": "Blue", "description": "b"},
            ],
            "multiSelect": False,
        }
    ]
}

WRITE_MARKER = re.compile(r"CAPS_WRITE:(\S+)")
SLOWGEN_HOLD_S = 60.0
SLOWGEN_EXPIRED = b'{"type":"error","error":{"type":"invalid_request_error","message":"SLOWGEN hold expired"}}'


def tool_use_sse(name: str, tool_input: dict) -> bytes:
    """One assistant turn that calls `name` with `tool_input`."""
    partial = json.dumps(tool_input, separators=(",", ":"))
    events = [
        {"type": "message_start", "message": {"id": "m_tool", "role": "assistant", "model": "x",
                                               "usage": {"input_tokens": 1, "output_tokens": 0}}},
        {"type": "content_block_start", "index": 0,
         "content_block": {"type": "tool_use", "id": "tu_" + name.lower(), "name": name, "input": {}}},
        {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": partial}},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 3}},
        {"type": "message_stop"},
    ]
    return b"".join(b"data: " + json.dumps(event, separators=(",", ":")).encode() + b"\n\n" for event in events)


def newest_user_text(body: bytes) -> str:
    """The newest message's text when it is the user's own words, else ""."""
    try:
        messages = json.loads(body).get("messages") or []
    except ValueError:
        return ""
    if not messages or messages[-1].get("role") != "user":
        return ""
    content = messages[-1].get("content")
    if isinstance(content, str):
        return content
    if not isinstance(content, list) or any(block.get("type") == "tool_result" for block in content):
        return ""
    return " ".join(block.get("text", "") for block in content if block.get("type") == "text")


def newest_user_block(body: bytes) -> str:
    try:
        messages = json.loads(body).get("messages") or []
    except ValueError:
        return ""
    if not messages or messages[-1].get("role") != "user":
        return ""
    content = messages[-1].get("content")
    if isinstance(content, str):
        return content
    if not isinstance(content, list) or any(block.get("type") == "tool_result" for block in content):
        return ""
    texts = [block.get("text", "") for block in content if block.get("type") == "text"]
    return texts[-1] if texts else ""


def answer(body: bytes) -> bytes:
    text = newest_user_text(body)
    if "CAPS_ASK" in text:
        return tool_use_sse("AskUserQuestion", ASK_INPUT)
    write = WRITE_MARKER.search(text)
    if write:
        return tool_use_sse("Write", {"file_path": write.group(1), "content": "capabilities e2e\n"})
    return SSE


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self) -> None:  # noqa: N802 - stdlib callback name
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if "SLOWGEN" in newest_user_block(body):
            self.hold_until_disconnect()
            return
        stream = answer(body)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(stream)))
        self.end_headers()
        self.wfile.write(stream)

    def hold_until_disconnect(self) -> None:
        deadline = time.monotonic() + SLOWGEN_HOLD_S
        while time.monotonic() < deadline:
            readable, _, _ = select.select([self.connection], [], [], 0.1)
            if not readable:
                continue
            try:
                if not self.connection.recv(1, socket.MSG_PEEK):
                    self.close_connection = True
                    return
            except OSError:
                self.close_connection = True
                return
            time.sleep(0.1)
        self.send_response(400)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(SLOWGEN_EXPIRED)))
        self.end_headers()
        self.wfile.write(SLOWGEN_EXPIRED)

    def log_message(self, _format: str, *args: object) -> None:
        del args


class _LoopbackHTTPServer(http.server.ThreadingHTTPServer):
    def server_bind(self) -> None:
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = str(host)
        self.server_port = int(port)


def main() -> int:
    if len(sys.argv) != 2:
        raise SystemExit("usage: daemon_mock_provider.py <url-file>")
    url_file = Path(sys.argv[1])
    server = _LoopbackHTTPServer(("127.0.0.1", 0), Handler)
    pending = url_file.with_name(url_file.name + ".tmp")
    pending.write_text(f"http://127.0.0.1:{server.server_port}/v1/messages\n", encoding="utf-8")
    pending.replace(url_file)  # readers never see a partial line
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
